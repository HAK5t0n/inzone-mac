import Foundation
import IOKit.hid

public struct HIDError: Error, CustomStringConvertible {
    public let description: String
    init(_ description: String) { self.description = description }
}

/// One HID interface (an IOHIDDevice), driven synchronously for command-line use.
/// Input reports are queued by a callback on the current run loop; `receive` pumps that run loop.
public final class HIDLink {
    public let device: IOHIDDevice
    public let productID: Int
    public let usagePairs: [(page: Int, usage: Int)]
    public let descriptor: [UInt8]
    public let outputReportID: UInt8
    public let featureReportID: UInt8
    /// Input report IDs of the chosen collection; empty when the descriptor uses no report IDs.
    public let inputReportIDs: Set<UInt8>
    /// The usage page of the top-level collection this link talks to.
    public let collectionPage: Int
    /// Payload bytes per report, without the report ID.
    public let outputSize: Int
    public let featureSize: Int
    public private(set) var removed = false
    /// Input reports dropped because they belong to another collection of the same interface.
    public private(set) var foreignReports = 0
    public private(set) var seized = false

    private var inbox: [[UInt8]] = []
    private let buffer: UnsafeMutablePointer<UInt8>
    private let bufferSize: Int
    private var isOpen = false

    // MARK: Finding devices

    public struct Info: CustomStringConvertible {
        public let device: IOHIDDevice
        public let productID: Int
        public let usagePairs: [(page: Int, usage: Int)]
        public let maxInput: Int, maxOutput: Int, maxFeature: Int
        public let descriptor: [UInt8]

        public var isVendor: Bool { usagePairs.contains { $0.page >= 0xFF00 } }
        public func has(page: Int) -> Bool { usagePairs.contains { $0.page == page } }

        public var description: String {
            let pairs = usagePairs.map { String(format: "%04X/%04X", $0.page, $0.usage) }.joined(separator: " ")
            return String(format: "%04X:%04X ", SonyUSB.vendorID, productID)
                + "[\(pairs)] in \(maxInput) out \(maxOutput) feature \(maxFeature)"
        }
    }

    /// Lists Sony HID interfaces present right now, optionally only some product IDs.
    public static func list(productIDs: [Int]? = nil) -> [Info] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        if let productIDs {
            let matching = productIDs.map { [kIOHIDVendorIDKey: SonyUSB.vendorID, kIOHIDProductIDKey: $0] as CFDictionary }
            IOHIDManagerSetDeviceMatchingMultiple(manager, matching as CFArray)
        } else {
            IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: SonyUSB.vendorID] as CFDictionary)
        }
        let devices = (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>) ?? []
        return devices.map { dev in
            let pairs = (property(dev, kIOHIDDeviceUsagePairsKey) as? [[String: Int]] ?? []).map {
                (page: $0[kIOHIDDeviceUsagePageKey] ?? 0, usage: $0[kIOHIDDeviceUsageKey] ?? 0)
            }
            return Info(device: dev, productID: property(dev, kIOHIDProductIDKey) as? Int ?? 0,
                        usagePairs: pairs,
                        maxInput: property(dev, kIOHIDMaxInputReportSizeKey) as? Int ?? 0,
                        maxOutput: property(dev, kIOHIDMaxOutputReportSizeKey) as? Int ?? 0,
                        maxFeature: property(dev, kIOHIDMaxFeatureReportSizeKey) as? Int ?? 0,
                        descriptor: [UInt8]((property(dev, kIOHIDReportDescriptorKey) as? Data) ?? Data()))
        }.sorted { ($0.productID, $0.description) < ($1.productID, $1.description) }
    }

    /// The vendor interface for a product: preferably one whose usage page is `preferredPage`,
    /// otherwise any vendor-defined interface that accepts output or feature reports.
    public static func vendorInterface(productID: Int, preferredPage: Int? = nil) -> Info? {
        let all = list(productIDs: [productID])
        let candidates = all.filter { $0.isVendor && ($0.maxOutput > 0 || $0.maxFeature > 0) }
        if let preferredPage, let match = candidates.first(where: { $0.has(page: preferredPage) }) { return match }
        // The mouse bootloader's descriptor is unknown; accept any interface that takes 64-byte reports.
        return candidates.first ?? all.first { $0.maxOutput >= 64 || $0.maxFeature >= 64 }
    }

    /// Waits until one of `productIDs` has a vendor interface, polling every 250 ms.
    public static func waitFor(productIDs: [Int], preferredPage: Int? = nil, timeout: TimeInterval) -> Info? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            for pid in productIDs {
                if let info = vendorInterface(productID: pid, preferredPage: preferredPage) { return info }
            }
            pump(0.25)
        } while Date() < deadline
        return nil
    }

    /// Waits until none of `productIDs` is present.
    public static func waitForRemoval(productIDs: [Int], timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if list(productIDs: productIDs).isEmpty { return true }
            pump(0.25)
        } while Date() < deadline
        return false
    }

    // MARK: Opening

    /// Opens the interface. Tries exclusive access first so no other app's requests can interleave.
    /// On macOS one IOHIDDevice is a whole USB interface, while Windows opens one top-level collection.
    /// The link therefore picks one collection (usage page `page`, else the first vendor-defined one)
    /// and uses only its report IDs and sizes, dropping input reports that belong to other collections.
    public init(_ info: Info, page: Int? = nil, exclusive: Bool = true) throws {
        device = info.device
        productID = info.productID
        usagePairs = info.usagePairs
        descriptor = info.descriptor
        let collections = Self.collections(info.descriptor)
        let chosen = collections.first { page != nil && $0.page == page }
            ?? collections.first { $0.page >= 0xFF00 && (!$0.outputIDs.isEmpty || !$0.featureIDs.isEmpty) }
            ?? collections.first { !$0.outputIDs.isEmpty || !$0.featureIDs.isEmpty }
        collectionPage = chosen?.page ?? 0
        outputReportID = chosen?.lastOutputID ?? 0
        featureReportID = chosen?.lastFeatureID ?? 0
        let inputs = chosen?.inputIDs ?? []
        inputReportIDs = inputs == [0] ? [] : inputs.subtracting([0])
        // Prefer the size the descriptor declares for that report; fall back to IOKit's maximum.
        let declaredOut = chosen?.bytes[.init(kind: 0x90, id: outputReportID)] ?? 0
        let declaredFeature = chosen?.bytes[.init(kind: 0xB0, id: featureReportID)] ?? 0
        outputSize = declaredOut > 0 ? declaredOut : max(0, info.maxOutput - (outputReportID != 0 ? 1 : 0))
        featureSize = declaredFeature > 0 ? declaredFeature : max(0, info.maxFeature - (featureReportID != 0 ? 1 : 0))
        bufferSize = max(info.maxInput, 65)
        buffer = .allocate(capacity: bufferSize)

        if exclusive, IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice)) == kIOReturnSuccess {
            seized = true
        } else {
            let result = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
            guard result == kIOReturnSuccess else {
                buffer.deallocate()
                throw HIDError(String(format: "could not open the device (IOReturn 0x%08X)", result))
            }
        }
        isOpen = true

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(device, buffer, bufferSize, { ctx, result, _, _, _, report, length in
            guard let ctx, result == kIOReturnSuccess else { return }
            let link = Unmanaged<HIDLink>.fromOpaque(ctx).takeUnretainedValue()
            var bytes = Array(UnsafeBufferPointer(start: report, count: length))
            if !link.inputReportIDs.isEmpty {
                guard let id = bytes.first, link.inputReportIDs.contains(id) else {
                    link.foreignReports += 1   // another collection's report
                    return
                }
                bytes.removeFirst()
            }
            link.inbox.append(bytes)
        }, context)
        IOHIDDeviceRegisterRemovalCallback(device, { ctx, _, _ in
            guard let ctx else { return }
            Unmanaged<HIDLink>.fromOpaque(ctx).takeUnretainedValue().removed = true
        }, context)
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    }

    deinit { close() }

    public func close() {
        guard isOpen else { return }
        isOpen = false
        IOHIDDeviceRegisterInputReportCallback(device, buffer, bufferSize, nil, nil)
        IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        if !removed { IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone)) }
        // The buffer is leaked on purpose: IOKit may still hold it until the close completes.
    }

    // MARK: Reports

    /// Sends an output report. The payload is zero-padded to the report size.
    public func send(_ payload: [UInt8]) throws {
        guard !removed else { throw HIDError("device disconnected") }
        guard payload.count <= outputSize else { throw HIDError("payload longer than the \(outputSize)-byte output report") }
        var report = payload + [UInt8](repeating: 0, count: outputSize - payload.count)
        if outputReportID != 0 { report.insert(outputReportID, at: 0) }
        let result = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(outputReportID), report, report.count)
        guard result == kIOReturnSuccess else { throw HIDError(String(format: "output report failed (IOReturn 0x%08X)", result)) }
    }

    /// Returns the next input report, waiting up to `timeout`. Unsolicited 0x99 notifications are
    /// skipped (and passed to `onSkipped`) unless `includeNotifications` is set.
    public func receive(timeout: TimeInterval, includeNotifications: Bool = false,
                        onSkipped: (([UInt8]) -> Void)? = nil) -> [UInt8]? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            while !inbox.isEmpty {
                let report = inbox.removeFirst()
                if !includeNotifications, report.first == Command.notification.rawValue {
                    onSkipped?(report)
                    continue
                }
                return report
            }
            if removed || Date() >= deadline { return nil }
            CFRunLoopRunInMode(.defaultMode, min(0.005, max(0, deadline.timeIntervalSinceNow)), true)
        }
    }

    /// Throws away everything that arrives during `duration`, and returns it.
    @discardableResult
    public func drain(for duration: TimeInterval) -> [[UInt8]] {
        Self.pump(duration)
        defer { inbox.removeAll() }
        return inbox
    }

    public func setFeature(_ payload: [UInt8]) throws {
        guard !removed else { throw HIDError("device disconnected") }
        guard payload.count <= featureSize else { throw HIDError("payload longer than the \(featureSize)-byte feature report") }
        var report = payload + [UInt8](repeating: 0, count: featureSize - payload.count)
        if featureReportID != 0 { report.insert(featureReportID, at: 0) }
        let result = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, CFIndex(featureReportID), report, report.count)
        guard result == kIOReturnSuccess else { throw HIDError(String(format: "set feature failed (IOReturn 0x%08X)", result)) }
    }

    public func getFeature() throws -> [UInt8] {
        guard !removed else { throw HIDError("device disconnected") }
        var report = [UInt8](repeating: 0, count: featureSize + (featureReportID != 0 ? 1 : 0))
        if featureReportID != 0 { report[0] = featureReportID }
        var length = CFIndex(report.count)
        let result = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, CFIndex(featureReportID), &report, &length)
        guard result == kIOReturnSuccess else { throw HIDError(String(format: "get feature failed (IOReturn 0x%08X)", result)) }
        var bytes = Array(report.prefix(length))
        if featureReportID != 0, bytes.first == featureReportID { bytes.removeFirst() }
        return bytes
    }

    // MARK: Helpers

    /// Runs the current run loop for `duration` so callbacks fire.
    public static func pump(_ duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            CFRunLoopRunInMode(.defaultMode, min(0.01, max(0, deadline.timeIntervalSinceNow)), false)
        }
    }

    public struct ReportCollection {
        public struct Key: Hashable { public let kind: UInt8; public let id: UInt8 }   // kind: 0x80 input, 0x90 output, 0xB0 feature
        public let page: Int
        public var inputIDs: Set<UInt8> = []
        public var outputIDs: Set<UInt8> = []
        public var featureIDs: Set<UInt8> = []
        public var lastOutputID: UInt8 = 0
        public var lastFeatureID: UInt8 = 0
        /// Payload bytes per report, from Report Size x Report Count.
        public var bytes: [Key: Int] = [:]
    }

    /// Splits a report descriptor into its top-level collections, with the report IDs and sizes of each.
    public static func collections(_ d: [UInt8]) -> [ReportCollection] {
        var page = 0, size = 0, count = 0, depth = 0
        var reportID: UInt8 = 0
        var stack: [(Int, Int, Int, UInt8)] = []
        var bits: [ReportCollection.Key: Int] = [:]
        var result: [ReportCollection] = []
        var i = 0
        func finish() {
            guard !result.isEmpty else { return }
            result[result.count - 1].bytes = bits.mapValues { ($0 + 7) / 8 }
            bits = [:]
        }
        while i < d.count {
            let prefix = d[i]
            if prefix == 0xFE {   // long item
                guard i + 1 < d.count else { break }
                i += 3 + Int(d[i + 1])
                continue
            }
            let length = [0, 1, 2, 4][Int(prefix & 0x03)]
            var value = 0
            for k in 0..<length where i + 1 + k < d.count { value |= Int(d[i + 1 + k]) << (8 * k) }
            let tag = prefix & 0xFC
            switch tag {
            case 0x04: page = value                                   // Usage Page
            case 0x74: size = value                                   // Report Size
            case 0x94: count = value                                  // Report Count
            case 0x84: reportID = UInt8(truncatingIfNeeded: value)    // Report ID
            case 0xA4: stack.append((page, size, count, reportID))    // Push
            case 0xB4: if let top = stack.popLast() { (page, size, count, reportID) = top }   // Pop
            case 0xA0:                                                // Collection
                if depth == 0 { finish(); result.append(ReportCollection(page: page)) }
                depth += 1
            case 0xC0: depth = max(0, depth - 1)                      // End Collection
            case 0x80, 0x90, 0xB0:                                    // Input, Output, Feature
                guard !result.isEmpty else { break }
                let n = result.count - 1
                switch tag {
                case 0x80: result[n].inputIDs.insert(reportID)
                case 0x90: result[n].outputIDs.insert(reportID); result[n].lastOutputID = reportID
                default: result[n].featureIDs.insert(reportID); result[n].lastFeatureID = reportID
                }
                bits[ReportCollection.Key(kind: tag, id: reportID), default: 0] += size * count
            default: break
            }
            i += 1 + length
        }
        finish()
        return result
    }

    public static func hex<C: Collection>(_ bytes: C, limit: Int = 64) -> String where C.Element == UInt8 {
        bytes.prefix(limit).map { String(format: "%02x", $0) }.joined(separator: " ")
    }
}

private func property(_ device: IOHIDDevice, _ key: String) -> Any? {
    IOHIDDeviceGetProperty(device, key as CFString)
}
