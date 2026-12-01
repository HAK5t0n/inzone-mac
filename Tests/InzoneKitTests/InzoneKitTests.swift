import XCTest
@testable import InzoneKit

final class DescriptorTests: XCTestCase {
    /// The dongle's real vendor collection: no report IDs, 64-byte input, output and feature reports.
    func testDongleVendorCollection() {
        let d: [UInt8] = [0x06, 0x90, 0xFF, 0x0A, 0x00, 0xFF, 0xA1, 0x01, 0x15, 0x00, 0x26, 0xFF, 0x00, 0x75, 0x08,
                          0x95, 0x40, 0x09, 0x02, 0x81, 0x02, 0x09, 0x03, 0x91, 0x02, 0x0A, 0x00, 0xFF, 0xB1, 0x02, 0xC0]
        let c = HIDLink.collections(d)
        XCTAssertEqual(c.count, 1)
        XCTAssertEqual(c[0].page, 0xFF90)
        XCTAssertEqual(c[0].lastOutputID, 0)
        XCTAssertEqual(c[0].bytes[.init(kind: 0x90, id: 0)], 64)
        XCTAssertEqual(c[0].bytes[.init(kind: 0xB0, id: 0)], 64)
    }

    /// A made-up bootloader-style interface: a mouse collection (ID 1) and a vendor collection
    /// FF13 (ID 6, 64-byte reports). The vendor collection must get ID 6 and size 64.
    func testTwoCollectionsWithReportIDs() {
        let d: [UInt8] = [
            0x05, 0x01, 0x09, 0x02, 0xA1, 0x01, 0x85, 0x01, 0x75, 0x08, 0x95, 0x04, 0x81, 0x02, 0xC0,
            0x06, 0x13, 0xFF, 0x09, 0x01, 0xA1, 0x01, 0x85, 0x06, 0x75, 0x08, 0x95, 0x40,
            0x09, 0x02, 0x81, 0x02, 0x09, 0x03, 0x91, 0x02, 0xC0,
        ]
        let c = HIDLink.collections(d)
        XCTAssertEqual(c.map(\.page), [0x0001, 0xFF13])
        XCTAssertEqual(c[0].inputIDs, [1])
        XCTAssertEqual(c[1].inputIDs, [6])
        XCTAssertEqual(c[1].lastOutputID, 6)
        XCTAssertEqual(c[1].bytes[.init(kind: 0x90, id: 6)], 64)
    }
}

final class FirmwareTests: XCTestCase {
    func testCRC() {
        XCTAssertEqual(crc16CCITTFalse(Array("123456789".utf8)), 0x29B1)   // the standard check value
    }

    func testVersionField() {
        XCTAssertEqual(FirmwareVersion(sfwField: 0x0101_1200)?.description, "1.1.12.0")
        XCTAssertEqual(FirmwareVersion(deviceBytes: [0x00, 0x12, 0x01, 0x01])?.description, "1.1.12.0")   // read from the mouse after the update
    }

    func testA1Reports() {
        XCTAssertEqual(Flasher.blockSet(1627), [0xA1, 0x03, 0x06, 0x00, 0x01, 0x03, 0x02, 0x01, 0x5B, 0x06])
        XCTAssertEqual(Flasher.checksum(0x872D), [0xA1, 0x07, 0x02, 0x00, 0x2D, 0x87])
        XCTAssertEqual(Flasher.blockWrite(0x0102, [UInt8](repeating: 0xAB, count: 60)[...]).prefix(5), [0xA1, 0x04, 0x02, 0x01, 0xAB])
    }

    /// Runs against the real Sony files when INZONE_FIRMWARE_DIR points at them.
    func testRealFiles() throws {
        guard let dir = ProcessInfo.processInfo.environment["INZONE_FIRMWARE_DIR"] else { throw XCTSkip("INZONE_FIRMWARE_DIR not set") }
        let mouse = try SFWFile(Data(contentsOf: URL(fileURLWithPath: dir).appendingPathComponent("sony_mouse_01011200_20260130.sfw")))
        XCTAssertEqual(mouse.a1Image().crc, 0x872D)
        XCTAssertEqual(mouse.a1Image().image.count, 97_620)
        let dongle = try SFPFile.split(Data(contentsOf: URL(fileURLWithPath: dir).appendingPathComponent("sony_dongle_01011200_20260130.sfp")))
        XCTAssertEqual(dongle.radio.a1Image().crc, 0x9319)
        XCTAssertEqual(dongle.sonix.sonixImage().count, 516_096)
    }
}
