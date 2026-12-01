import CommonCrypto
import Foundation

// The firmware file formats Sony ships for the INZONE Mouse-A and its dongle. See docs/FIRMWARE.md.

public struct FirmwareFileError: Error, CustomStringConvertible {
    public let description: String
    init(_ description: String) { self.description = description }
}

/// CRC-16/CCITT-FALSE: polynomial 0x1021, initial value 0xFFFF, no reflection, no final XOR.
public func crc16CCITTFalse<C: Collection>(_ bytes: C) -> UInt16 where C.Element == UInt8 {
    var crc: UInt16 = 0xFFFF
    for byte in bytes {
        crc ^= UInt16(byte) << 8
        for _ in 0..<8 { crc = crc & 0x8000 != 0 ? (crc << 1) ^ 0x1021 : crc << 1 }
    }
    return crc
}

public struct HexRecord {
    public let address: UInt32
    public let data: [UInt8]
}

/// A `.sfw` file: a 0x153-byte header followed by XOR-scrambled Intel HEX text.
public struct SFWFile {
    public let formatVersion: UInt8
    public let storedCRC: UInt16
    public let normalVendorID: UInt16
    public let normalProductID: UInt16
    public let rawVersion: UInt32
    public let version: FirmwareVersion?
    public let bootloaderVendorID: UInt16
    public let bootloaderProductID: UInt16
    /// Byte 0x112. 2 selects the Sonix feature-report flow; anything else the A1 protocol.
    public let flowType: UInt8
    public let chipName: String
    public let records: [HexRecord]

    public var usesSonixFlow: Bool { flowType == 2 }

    public init(_ data: Data) throws {
        let b = [UInt8](data)
        guard b.count > 0x153, b[0] == 0x53, b[1] == 0x46, b[2] == 0x57 else {
            throw FirmwareFileError("not an SFW file")
        }
        func u16(_ o: Int) -> UInt16 { UInt16(b[o]) | UInt16(b[o + 1]) << 8 }
        func u32(_ o: Int) -> UInt32 { UInt32(u16(o)) | UInt32(u16(o + 2)) << 16 }

        formatVersion = b[3]
        storedCRC = u16(4)
        let computed = crc16CCITTFalse(b[6...])
        guard computed == storedCRC else {
            throw FirmwareFileError(String(format: "file CRC 0x%04X does not match header 0x%04X", computed, storedCRC))
        }
        normalVendorID = u16(0x100)
        normalProductID = u16(0x102)
        rawVersion = u32(0x104)
        version = FirmwareVersion(sfwField: rawVersion)
        bootloaderVendorID = u16(0x108)
        bootloaderProductID = u16(0x10A)
        flowType = b[0x112]
        var name: [UInt16] = []
        for o in stride(from: 0x113, to: 0x153, by: 2) {
            let c = u16(o)
            if c == 0 { break }
            name.append(c)
        }
        chipName = String(decoding: name, as: UTF16.self)

        var text = [UInt8](b[0x153...])
        for i in text.indices {
            text[i] ^= flowType == 2 ? b[0x18 + i % 0xCA] ^ 0x57 : b[0x06 + i % 0xFA] ^ 0x26
        }
        records = try Self.parseHex(text)
        guard !records.isEmpty else { throw FirmwareFileError("no data records") }
    }

    /// Intel HEX with record types 00, 04 and 05/01 (end). A bad line checksum is an error.
    static func parseHex(_ text: [UInt8]) throws -> [HexRecord] {
        var records: [HexRecord] = []
        var upper: UInt32 = 0
        var lineNumber = 0
        for line in text.split(separator: 0x0A) {
            lineNumber += 1
            var line = Array(line)
            while let last = line.last, last == 0x0D || last == 0x20 { line.removeLast() }
            if line.isEmpty { continue }
            guard line[0] == 0x3A, line.count >= 11, line.count % 2 == 1 else {
                throw FirmwareFileError("HEX line \(lineNumber) is malformed")
            }
            var bytes: [UInt8] = []
            for i in stride(from: 1, to: line.count, by: 2) {
                guard let v = UInt8(String(decoding: line[i...i + 1], as: UTF8.self), radix: 16) else {
                    throw FirmwareFileError("HEX line \(lineNumber) has a non-hex character")
                }
                bytes.append(v)
            }
            let count = Int(bytes[0])
            guard bytes.count == count + 5 else { throw FirmwareFileError("HEX line \(lineNumber) has the wrong length") }
            guard bytes.reduce(0, { $0 &+ $1 }) == 0 else {
                throw FirmwareFileError("HEX line \(lineNumber) fails its checksum")
            }
            let address = UInt32(bytes[1]) << 8 | UInt32(bytes[2])
            let payload = Array(bytes[4..<(4 + count)])
            switch bytes[3] {
            case 0x00: records.append(HexRecord(address: upper << 16 | address, data: payload))
            case 0x04 where count == 2: upper = UInt32(payload[0]) << 8 | UInt32(payload[1])
            case 0x05, 0x01: return records
            default: throw FirmwareFileError(String(format: "HEX line %d has unsupported record type %02X", lineNumber, bytes[3]))
            }
        }
        return records
    }

    /// The image the A1 protocol sends: records concatenated in file order, padded with 0xFF to
    /// a multiple of 60 bytes. Also returns the CRC the device must echo back.
    public func a1Image() -> (image: [UInt8], crc: UInt16) {
        let first = Int(records[0].address)
        let last = Int(records[records.count - 1].address) + records[records.count - 1].data.count
        let size = (last - first + 59) / 60 * 60
        var image = [UInt8](repeating: 0xFF, count: size)
        var offset = 0
        for record in records where offset + record.data.count <= size {
            image.replaceSubrange(offset..<(offset + record.data.count), with: record.data)
            offset += record.data.count
        }
        return (image, crc16CCITTFalse(image))
    }

    /// True when the records are in ascending order with no gaps, so concatenating them (what
    /// Sony's updater does) gives the same bytes as placing them by address.
    public var isContiguous: Bool {
        zip(records, records.dropFirst()).allSatisfy { $0.address + UInt32($0.data.count) == $1.address }
    }

    /// The image the Sonix flow sends: zero-filled, records placed by address relative to the first
    /// record, cut to whole 64-byte reports (a trailing partial report is never sent).
    public func sonixImage() -> [UInt8] {
        let first = Int(records[0].address)
        let last = Int(records[records.count - 1].address) + records[records.count - 1].data.count
        var image = [UInt8](repeating: 0, count: last - first)
        for record in records {
            let offset = Int(record.address) - first
            guard offset >= 0, offset + record.data.count <= image.count else { continue }
            image.replaceSubrange(offset..<(offset + record.data.count), with: record.data)
        }
        return Array(image.prefix(image.count / 64 * 64))
    }

    /// The first two words of an ARM image: initial stack pointer and reset vector.
    public var vectorTable: (stackPointer: UInt32, reset: UInt32)? {
        var bytes: [UInt8] = []
        for record in records {
            bytes += record.data
            if bytes.count >= 8 { break }
        }
        guard bytes.count >= 8 else { return nil }
        func word(_ o: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(bytes[o + $1]) << (8 * $1) } }
        return (word(0), word(4))
    }

    public var addressRange: ClosedRange<UInt32> {
        let last = records[records.count - 1]
        return records[0].address...(last.address + UInt32(last.data.count) - 1)
    }
}

/// A `.sfp` file holds the dongle's two `.sfw` files (radio, then Sonix USB chip), usually AES-encrypted.
public enum SFPFile {
    // The key is PBKDF2-HMAC-SHA256(password "SONYHDX", salt = IV, 1024 rounds, 16 bytes).
    private static let iv: [UInt8] = [0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF, 0xEF, 0xCD, 0xAB, 0x89, 0x67, 0x45, 0x23, 0x01]

    public static func split(_ data: Data) throws -> (radio: SFWFile, sonix: SFWFile) {
        let b = [UInt8](data)
        guard b.count > 16, b[0..<4] == [0x23, 0x53, 0x46, 0x50] else { throw FirmwareFileError("not an SFP file") }
        func u32(_ o: Int) -> Int { (0..<4).reduce(0) { $0 | Int(b[o + $1]) << (8 * $1) } }
        let radioLength = u32(4), sonixLength = u32(8)
        let body = Array(b[16...])
        let plain = b[0x0D] == 1 ? try decrypt(body) : body
        guard plain.count >= radioLength + sonixLength else { throw FirmwareFileError("SFP body is too short") }
        let radio = try SFWFile(Data(plain[0..<radioLength]))
        let sonix = try SFWFile(Data(plain[radioLength..<(radioLength + sonixLength)]))
        return (radio, sonix)
    }

    private static func decrypt(_ body: [UInt8]) throws -> [UInt8] {
        var key = [UInt8](repeating: 0, count: 16)
        let password = Array("SONYHDX".utf8)
        let derived = password.withUnsafeBufferPointer { pw in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), UnsafeRawPointer(pw.baseAddress!).assumingMemoryBound(to: Int8.self),
                                 pw.count, iv, iv.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 1024, &key, key.count)
        }
        guard derived == kCCSuccess else { throw FirmwareFileError("key derivation failed") }

        var out = [UInt8](repeating: 0, count: body.count + kCCBlockSizeAES128)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                             key, key.count, iv, body, body.count, &out, out.count, &moved)
        guard status == kCCSuccess else { throw FirmwareFileError("SFP decryption failed (\(status))") }
        return Array(out.prefix(moved))
    }
}
