import Foundation

// The vendor protocol the INZONE Hub apps use, tested against the hardware (docs/PROTOCOL.md).
// Every report is 64 bytes, no report ID: [command, index, packet, dataLength, data...].
// `packet` carries the profile (1-4) in its high nibble and a sub-packet number in its low nibble.

public enum SonyUSB {
    public static let vendorID = 0x054C
    public static let mouseWired = 0x0FAE
    public static let dongle = 0x0FAF
    public static let mouseBootloader = 0x0FB1
    public static let dongleBootloader = 0x0FB2
}

public enum Command: UInt8 {
    case get = 0xA0
    case set = 0x20
    case notification = 0x99 // pushed by the device
}

public enum GetIndex: UInt8 {
    case deviceInformation = 0x00
    case profileEnable = 0x01
    case profileName = 0x02
    case wirelessMouseStatus = 0x03
    case currentBatteryInfo = 0x04
    case profileFunction = 0x05
    case chargeStatus = 0x09
}

/// Write commands. A plain SET changes the live value; `saveToProfile` stores the profile in the mouse.
/// The hub also knows profileEnable 0x01, profileName 0x02, donglePairing 0x04, buttons 0x09,
/// resetToDefault 0x62 and firmwareUpdate 0x6E; nothing here sends those.
public enum SetIndex: UInt8 {
    case profileNumber = 0x00   // packet 0, data [profile]
    case lodLevel = 0x03
    case ledLighting = 0x05     // packet profile << 4, data [alpha, red, green, blue]
    case sensorSnap = 0x06
    case dpiLevel = 0x07
    case motionSync = 0x08
    case reportRate = 0x10
    case saveToProfile = 0x50
}

public enum NotificationIndex: UInt8 {
    case currentProfileNumber = 0x00
    case wirelessStatus = 0x01
    case chargeStatus = 0x02
    case currentBattery = 0x03
}

/// SET replies carry this status in data[0...1] (0xACEC little-endian); 0xFAEC means rejected.
public let statusOK: [UInt8] = [0xEC, 0xAC]

/// Builds one 64-byte vendor report.
public func vendorReport(_ command: Command, _ index: UInt8, packet: UInt8 = 0, data: [UInt8] = []) -> [UInt8] {
    var report = [UInt8](repeating: 0, count: 64)
    report[0] = command.rawValue
    report[1] = index
    report[2] = packet
    report[3] = UInt8(data.count)
    report.replaceSubrange(4..<(4 + data.count), with: data)
    return report
}

/// The device only reports four coarse levels, not a percentage.
public enum BatteryLevel: UInt8 {
    case low = 0, moderate = 1, good = 2, high = 3

    public var label: String {
        switch self {
        case .low: "Low"
        case .moderate: "Moderate"
        case .good: "Good"
        case .high: "High"
        }
    }

    public var symbolName: String {
        switch self {
        case .low: "battery.25percent"
        case .moderate: "battery.50percent"
        case .good: "battery.75percent"
        case .high: "battery.100percent"
        }
    }
}

public enum ReportRate: UInt8, CaseIterable {
    case hz500 = 0, hz1000 = 1, hz2000 = 2, hz4000 = 3, hz8000 = 4

    public var hertz: Int { [500, 1000, 2000, 4000, 8000][Int(rawValue)] }
    public var label: String { "\(hertz) Hz" }
}

/// The per-profile performance settings, in the order the device sends and stores them (10 bytes).
public struct ProfileFunction: Equatable, CustomStringConvertible {
    public static let dpiRange = 100...30000
    public static let dpiStep = 50

    public var reportRate: UInt8
    public var angleSnap: UInt8
    public var liftOffDistance: UInt8   // 0 = 0.7 mm, 1 = 1 mm, 2 = 2 mm
    public var dpi: Int
    public var motionSync: UInt8
    public var led: (alpha: UInt8, red: UInt8, green: UInt8, blue: UInt8)

    public init?(_ data: ArraySlice<UInt8>) {
        guard data.count >= 10 else { return nil }
        let d = Array(data)
        reportRate = d[0]
        angleSnap = d[1]
        liftOffDistance = d[2]
        dpi = ((Int(d[4]) << 8 | Int(d[3])) + 1) * Self.dpiStep   // stored as dpi / 50 - 1
        motionSync = d[5]
        led = (d[6], d[7], d[8], d[9])
    }

    public var bytes: [UInt8] {
        let raw = UInt16(dpi / Self.dpiStep - 1)
        return [reportRate, angleSnap, liftOffDistance, UInt8(raw & 0xFF), UInt8(raw >> 8), motionSync,
                led.alpha, led.red, led.green, led.blue]
    }

    public var description: String {
        let rate = ReportRate(rawValue: reportRate)?.label ?? "rate \(reportRate)"
        let lod = ["0.7 mm", "1 mm", "2 mm"].indices.contains(Int(liftOffDistance))
            ? ["0.7 mm", "1 mm", "2 mm"][Int(liftOffDistance)] : "lod \(liftOffDistance)"
        return "\(dpi) DPI, \(rate), lift-off \(lod), angle snap \(angleSnap == 1 ? "on" : "off"), "
            + "motion sync \(motionSync == 1 ? "on" : "off"), "
            + String(format: "LED #%02X%02X%02X at %d%%", led.red, led.green, led.blue, led.alpha)
    }

    public static func == (a: Self, b: Self) -> Bool { a.bytes == b.bytes }
}

/// A firmware version. The device sends four bytes, little-endian, and the Windows hub prints each
/// byte in hex (`{Major:X}`), so 0x12 reads "12": 00 12 01 01 is 1.1.12.0, as Sony's feed writes it.
public struct FirmwareVersion: Comparable, Hashable, CustomStringConvertible {
    public let parts: [Int]

    public init?(deviceBytes bytes: ArraySlice<UInt8>) {
        guard bytes.count == 4, bytes.contains(where: { $0 != 0 }) else { return nil }
        // Hex digits read as a decimal number; a byte with A-F digits (never seen) falls back to its value.
        parts = bytes.reversed().map { Int(String(format: "%X", $0)) ?? Int($0) }
    }

    /// Parses "1.1.12.0" or Sony's server notation "01.01.12.00".
    public init?(_ string: String) {
        let parts = string.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return nil }
        self.parts = parts
    }

    /// The version field of a `.sfw` header: each byte holds two decimal digits, so 0x01011200 is 1.1.12.0.
    public init?(sfwField value: UInt32) {
        let bytes = [value >> 24, value >> 16, value >> 8, value].map { UInt8(truncatingIfNeeded: $0) }
        let parts = bytes.compactMap { Int(String(format: "%02x", $0)) }
        guard parts.count == 4 else { return nil }
        self.parts = parts
    }

    public var description: String { parts.map(String.init).joined(separator: ".") }

    public static func < (a: Self, b: Self) -> Bool { a.parts.lexicographicallyPrecedes(b.parts) }
}

/// The reply to GET deviceInformation (0x00).
public struct DeviceInformation {
    public let productID: Int
    public let mouseFirmware: FirmwareVersion?      // nil when the mouse isn't reachable
    public let usbDongleFirmware: FirmwareVersion?
    public let rfDongleFirmware: FirmwareVersion?
    public let profile: UInt8?

    /// `data` is the report from byte 4 on.
    public init?(_ data: ArraySlice<UInt8>) {
        let d = Array(data)
        guard d.count >= 17 else { return nil }
        productID = Int(d[1]) << 8 | Int(d[0])
        mouseFirmware = FirmwareVersion(deviceBytes: d[4..<8])
        usbDongleFirmware = FirmwareVersion(deviceBytes: d[8..<12])
        rfDongleFirmware = FirmwareVersion(deviceBytes: d[12..<16])
        profile = (1...4).contains(d[16]) ? d[16] : nil
    }
}
