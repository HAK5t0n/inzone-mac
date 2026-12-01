import Foundation
import IOKit.hid
import InzoneKit

struct MouseState: Equatable {
    var connected = false        // dongle or cable present
    var wired = false            // mouse on the USB-C cable
    var mouseReachable = false
    var battery: BatteryLevel?
    var charging = false
    var mouseFirmware: FirmwareVersion?
    var dongleFirmware: FirmwareVersion?
    var profile: UInt8?          // 1-4
    var settings: ProfileFunction?
}

/// Talks to the INZONE Mouse-A (0x0FAE, wired) or its USB dongle (0x0FAF) over the vendor HID interface.
/// When both are present the wired mouse is used, since the dongle loses its link while the cable is in.
final class InzoneMouse {
    private static let sonyVendorID = SonyUSB.vendorID
    private static let wiredProductID = SonyUSB.mouseWired
    private static let dongleProductID = SonyUSB.dongle
    private static let reportSize = 64
    private static let statusOK: [UInt8] = [0xEC, 0xAC]   // 0xACEC little-endian; 0xFAEC means rejected

    private(set) var state = MouseState() {
        didSet { if state != oldValue { onChange?(state) } }
    }
    var onChange: ((MouseState) -> Void)?

    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private var devices: [Int: IOHIDDevice] = [:]  // keyed by product ID
    private var device: IOHIDDevice? { devices[Self.wiredProductID] ?? devices[Self.dongleProductID] }

    private struct Request: Equatable {
        var command: Command
        var index: UInt8
        var packet: UInt8 = 0
        var data: [UInt8] = []

        static func get(_ index: GetIndex, profile: UInt8 = 0) -> Request {
            Request(command: .get, index: index.rawValue, packet: profile << 4)
        }

        static func set(_ index: SetIndex, profile: UInt8, _ data: [UInt8]) -> Request {
            Request(command: .set, index: index.rawValue, packet: profile << 4, data: data)
        }
    }

    // The device answers one request at a time, so requests are queued like the hub does:
    // send one, wait for its reply (1 s timeout, up to 3 tries), then send the next.
    private var queue: [Request] = []
    private var inFlight: Request?
    private var inFlightTimeout: DispatchWorkItem?
    private var attempts = 0

    func start() {
        let matching = [Self.wiredProductID, Self.dongleProductID].map {
            [kIOHIDVendorIDKey: Self.sonyVendorID, kIOHIDProductIDKey: $0] as CFDictionary
        }
        IOHIDManagerSetDeviceMatchingMultiple(manager, matching as CFArray)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, dev in
            Unmanaged<InzoneMouse>.fromOpaque(ctx!).takeUnretainedValue().deviceMatched(dev)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, dev in
            Unmanaged<InzoneMouse>.fromOpaque(ctx!).takeUnretainedValue().deviceRemoved(dev)
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    /// Asks for battery and charge state. Cheap: two 64-byte reports.
    func refresh() {
        enqueue(.get(.currentBatteryInfo))
        enqueue(.get(.chargeStatus))
    }

    // MARK: - Settings

    func setDPI(_ dpi: Int) {
        let dpi = min(max(dpi, ProfileFunction.dpiRange.lowerBound), ProfileFunction.dpiRange.upperBound)
            / ProfileFunction.dpiStep * ProfileFunction.dpiStep
        change(.dpiLevel) { $0.dpi = dpi } live: { Array($0.bytes[3...4]) }
    }

    func setReportRate(_ rate: ReportRate) {
        change(.reportRate) { $0.reportRate = rate.rawValue } live: { [$0.reportRate] }
    }

    /// Applies one setting live, then stores the whole profile so it survives a power cycle,
    /// the same two steps the hub takes. Re-reads the profile afterwards to show what the mouse kept.
    private func change(_ index: SetIndex, _ edit: (inout ProfileFunction) -> Void,
                        live: (ProfileFunction) -> [UInt8]) {
        guard let profile = state.profile, var settings = state.settings else { return }
        edit(&settings)
        enqueue(.set(index, profile: profile, live(settings)))
        enqueue(.set(.saveToProfile, profile: profile, settings.bytes))
        enqueue(.get(.profileFunction, profile: profile))
        state.settings = settings
    }

    // MARK: - Device lifecycle

    private func deviceMatched(_ dev: IOHIDDevice) {
        // The hub uses the vendor collection with one 64-byte input and output report.
        let productID = intProperty(dev, kIOHIDProductIDKey)
        guard intProperty(dev, kIOHIDPrimaryUsagePageKey) >= 0xFF00,
              intProperty(dev, kIOHIDMaxOutputReportSizeKey) == Self.reportSize,
              devices[productID] == nil else { return }
        guard IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else { return }

        devices[productID] = dev
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.reportSize)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(dev, buffer, Self.reportSize, { ctx, result, sender, _, _, report, length in
            guard result == kIOReturnSuccess else { return }
            let bytes = Array(UnsafeBufferPointer(start: report, count: length))
            Unmanaged<InzoneMouse>.fromOpaque(ctx!).takeUnretainedValue().handle(bytes, from: sender)
        }, context)
        activeDeviceChanged()
    }

    private func deviceRemoved(_ dev: IOHIDDevice) {
        guard let productID = devices.first(where: { $0.value == dev })?.key else { return }
        devices[productID] = nil
        activeDeviceChanged()
    }

    /// Drops pending requests and re-reads everything from whichever device is now active.
    private func activeDeviceChanged() {
        inFlightTimeout?.cancel()
        inFlight = nil
        queue.removeAll()

        let firmware = (state.mouseFirmware, state.dongleFirmware)
        state = MouseState()
        (state.mouseFirmware, state.dongleFirmware) = firmware
        state.connected = device != nil
        state.wired = devices[Self.wiredProductID] != nil
        state.charging = state.wired

        enqueue(.get(.deviceInformation))
        refresh()
    }

    // MARK: - Request queue

    private func enqueue(_ request: Request) {
        guard device != nil else { return }
        // Repeated reads collapse into one; writes are always sent.
        if request.command == .get, inFlight == request || queue.contains(request) { return }
        queue.append(request)
        sendNext()
    }

    private func sendNext() {
        guard inFlight == nil, device != nil, !queue.isEmpty else { return }
        inFlight = queue.removeFirst()
        attempts = 0
        transmitInFlight()
    }

    private func transmitInFlight() {
        guard let device, let request = inFlight else { return }
        var report = [UInt8](repeating: 0, count: Self.reportSize)
        report[0] = request.command.rawValue
        report[1] = request.index
        report[2] = request.packet
        report[3] = UInt8(request.data.count)
        report.replaceSubrange(4..<(4 + request.data.count), with: request.data)
        IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0, report, report.count)
        attempts += 1

        let timeout = DispatchWorkItem { [weak self] in self?.inFlightTimedOut() }
        inFlightTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: timeout)
    }

    private func inFlightTimedOut() {
        if attempts < 3 { transmitInFlight(); return }
        // The dongle stays silent when the mouse is off or out of range.
        if inFlight == .get(.currentBatteryInfo) {
            state.mouseReachable = false
            state.battery = nil
        }
        if inFlight?.command == .set { NSLog("INZONE: no reply to SET 0x%02X", inFlight!.index) }
        completeInFlight()
    }

    private func completeInFlight() {
        inFlightTimeout?.cancel()
        inFlight = nil
        sendNext()
    }

    // MARK: - Reports

    private func handle(_ report: [UInt8], from sender: UnsafeMutableRawPointer?) {
        guard let device, sender == Unmanaged.passUnretained(device).toOpaque() else { return }
        guard report.count >= 5, let command = Command(rawValue: report[0]) else { return }
        let index = report[1]
        let packet = report[2]
        let data = Array(report[4...])

        if let request = inFlight, request.command == command, request.index == index,
           command != .get || request.packet >> 4 == packet >> 4 {
            defer { completeInFlight() }
            if command == .set, Array(data.prefix(2)) != Self.statusOK {
                NSLog("INZONE: SET 0x%02X rejected, error %d", index, data.count > 2 ? data[2] : -1)
                if let profile = state.profile { enqueue(.get(.profileFunction, profile: profile)) }
            }
        }

        switch command {
        case .get:
            switch GetIndex(rawValue: index) {
            case .currentBatteryInfo: updateBattery(data[0])
            case .chargeStatus: updateCharging(data[0])
            case .deviceInformation where data.count >= 17:
                // A field is all zeros when that part isn't reachable (e.g. the dongle without its mouse).
                if let fw = FirmwareVersion(deviceBytes: data[4..<8]) { state.mouseFirmware = fw }
                if let fw = FirmwareVersion(deviceBytes: data[12..<16]) { state.dongleFirmware = fw }
                if (1...4).contains(data[16]) { profileChanged(data[16]) }
            case .profileFunction:
                if packet >> 4 == state.profile, let settings = ProfileFunction(data[0..<10]) {
                    state.settings = settings
                }
            default: break
            }
        case .notification:
            switch NotificationIndex(rawValue: index) {
            case .currentBattery: updateBattery(data[0])
            case .chargeStatus: updateCharging(data[0])
            case .currentProfileNumber where (1...4).contains(data[0]):
                profileChanged(data[0])
            case .wirelessStatus:
                // Non-zero = mouse linked to the dongle, 0 = link lost (mouse off, or moved to the cable).
                if data[0] != 0 {
                    enqueue(.get(.deviceInformation))
                    refresh()
                } else {
                    state.mouseReachable = false
                    state.battery = nil
                }
            default: break
            }
        case .set:
            break
        }
    }

    private func profileChanged(_ profile: UInt8) {
        if state.profile != profile { state.settings = nil }
        state.profile = profile
        enqueue(.get(.profileFunction, profile: profile))
    }

    private func updateBattery(_ raw: UInt8) {
        guard let level = BatteryLevel(rawValue: raw) else { return }
        state.mouseReachable = true
        state.battery = level
    }

    /// The mouse reports "not charging" on the cable when nearly full, so the cable counts as charging.
    private func updateCharging(_ raw: UInt8) {
        state.charging = state.wired || raw == 1
    }

    private func intProperty(_ dev: IOHIDDevice, _ key: String) -> Int {
        IOHIDDeviceGetProperty(dev, key as CFString) as? Int ?? -1
    }
}
