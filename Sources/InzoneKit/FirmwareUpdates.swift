import CommonCrypto
import CryptoKit
import Foundation

/// A firmware build Sony offers for the mouse or its dongle.
public struct FirmwareRelease {
    public let version: FirmwareVersion
    public let url: URL
    public let size: Int
    public let sha1: String
    /// The device version range this release applies to, as Sony's rules state it.
    public let appliesFrom: FirmwareVersion?
    public let appliesBelow: FirmwareVersion?

    public func applies(to installed: FirmwareVersion) -> Bool {
        if let appliesFrom, installed < appliesFrom { return false }
        if let appliesBelow, !(installed < appliesBelow) { return false }
        return installed < version
    }
}

/// Reads the update feed the Windows INZONE Hub polls.
/// The feed is `info.xml`, a short text header followed by an AES-128-ECB body whose key is itself
/// AES-wrapped with a key derived from a constant table.
public enum FirmwareUpdates {
    public enum Part: String, CaseIterable {
        case mouse = "MDRID299100"   // .sfw file
        case dongle = "MDRID299400"  // .sfp file
    }

    private static let category = "HP002"

    public static func latest(for part: Part) async throws -> FirmwareRelease? {
        let url = URL(string: "https://info.update.sony.net/\(category)/\(part.rawValue)/info/info.xml")!
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let xml = try decryptInfo(data, serviceID: part.rawValue)
        return try parse(xml)
    }

    /// Downloads a release into `directory` (reusing an earlier download) and checks its size and SHA-1.
    public static func download(_ release: FirmwareRelease, to directory: URL) async throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(release.url.lastPathComponent)
        if let data = try? Data(contentsOf: file), verify(data, release) == nil { return file }

        let (data, response) = try await URLSession.shared.data(from: release.url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw FeedError.download("HTTP error") }
        if let problem = verify(data, release) { throw FeedError.download(problem) }
        try data.write(to: file, options: .atomic)
        return file
    }

    /// Returns nil when the file matches the size and SHA-1 the feed lists.
    public static func verify(_ data: Data, _ release: FirmwareRelease) -> String? {
        if release.size > 0, data.count != release.size { return "size \(data.count), expected \(release.size)" }
        if !release.sha1.isEmpty, sha1Hex(data) != release.sha1.lowercased() { return "SHA-1 mismatch" }
        return nil
    }

    // MARK: - info.xml envelope

    public enum FeedError: Error { case malformed, digestMismatch, unsupported(String), download(String) }

    public static func decryptInfo(_ file: Data, serviceID: String) throws -> Data {
        guard let split = file.range(of: Data("\n\n".utf8)),
              let header = String(data: file[..<split.lowerBound], encoding: .ascii) else { throw FeedError.malformed }
        let fields = Dictionary(header.split(separator: "\n").compactMap { line -> (String, String)? in
            let kv = line.split(separator: ":", maxSplits: 1)
            return kv.count == 2 ? (String(kv[0]), String(kv[1])) : nil
        }, uniquingKeysWith: { a, _ in a })
        guard fields["eaid"] == "ENC0003" else { throw FeedError.unsupported(fields["eaid"] ?? "none") }
        guard fields["daid"] == "HAS0003" else { throw FeedError.unsupported(fields["daid"] ?? "none") }

        let body = try aes128ECBDecrypt(Data(file[split.upperBound...]), key: bodyKey())
        // The digest is SHA-1(hex(SHA-1(body)) + serviceID + category), over the zero-padded body.
        let inner = sha1Hex(body) + serviceID + category
        guard sha1Hex(Data(inner.utf8)) == fields["digest"] else { throw FeedError.digestMismatch }

        var end = body.endIndex
        while end > body.startIndex, body[end - 1] == 0 { end -= 1 }
        return body[..<end]
    }

    private static let keyTable: [UInt8] = [
        171, 115, 122, 5, 27, 33, 50, 199, 16, 6, 97, 110, 29, 8, 149, 217, 137, 138, 184, 113,
        170, 145, 192, 1, 36, 157, 31, 175, 226, 8, 22, 141, 114, 168, 13, 250, 129, 45, 121, 17,
        194, 242, 119, 206, 82, 8, 69, 151, 151, 2, 34, 230, 170, 184, 215, 242, 53, 52, 1, 177,
        208, 137, 105, 68, 63, 220, 123, 16, 220, 116, 79, 201, 182, 45, 114, 184, 69, 205, 225, 219,
        244, 255, 253, 95, 250, 31, 132, 218, 91, 93, 104, 22, 10, 142, 233, 35, 138, 221, 205, 109,
        49, 142, 251, 16, 49, 82, 96, 10, 228, 121, 148, 246, 13, 112, 59, 56, 198, 182, 246, 83,
        152, 64, 9, 98, 222, 25, 13, 203,
    ]
    private static let wrappedKey: [UInt8] = [
        0xD5, 0x46, 0xCC, 0x8D, 0x61, 0x18, 0x99, 0x24, 0x57, 0xBC, 0x3D, 0x69, 0x11, 0x3A, 0xC3, 0x19,
    ]

    /// Invert each byte of the table, rotate it left by (i mod 8), then take two 8-byte runs at the
    /// offsets given by bytes 1 and 4 of the result. That key unwraps the body key.
    private static func bodyKey() throws -> Data {
        let mixed = keyTable.enumerated().map { i, value -> UInt8 in
            let b = ~value
            let n = UInt8(i % 8)
            return n == 0 ? b : (b << n) | (b >> (8 - n))
        }
        let a = Int(mixed[1]), b = Int(mixed[4])
        let wrapping = Data(mixed[a..<a + 8] + mixed[b..<b + 8])
        return try aes128ECBDecrypt(Data(wrappedKey), key: wrapping)
    }

    private static func aes128ECBDecrypt(_ data: Data, key: Data) throws -> Data {
        guard data.count % kCCBlockSizeAES128 == 0 else { throw FeedError.malformed }
        var out = Data(count: data.count)
        var moved = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                            keyPtr.baseAddress, key.count, nil,
                            inPtr.baseAddress, data.count, outPtr.baseAddress, data.count, &moved)
                }
            }
        }
        guard status == kCCSuccess else { throw FeedError.malformed }
        return out
    }

    private static func sha1Hex(_ data: Data) -> String {
        Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - InformationFile XML

    public static func parse(_ xml: Data) throws -> FirmwareRelease? {
        let doc = try XMLDocument(data: xml)
        guard let condition = try doc.nodes(forXPath: "//ApplyCondition").first as? XMLElement,
              let fw = try condition.nodes(forXPath: "Distributions/Distribution[@ID='FW']").first as? XMLElement,
              let version = fw.attribute(forName: "Version")?.stringValue.flatMap(FirmwareVersion.init),
              let url = fw.attribute(forName: "URI")?.stringValue.flatMap(URL.init(string:)) else { return nil }

        var from: FirmwareVersion?, below: FirmwareVersion?
        for case let rule as XMLElement in try condition.nodes(forXPath: "Rules/Rule[@Key='FirmwareVersion']") {
            let value = rule.attribute(forName: "Value")?.stringValue.flatMap(FirmwareVersion.init)
            switch rule.attribute(forName: "Operator")?.stringValue {
            case "GreaterThanEqual": from = value
            case "LessThan": below = value
            default: break
            }
        }
        return FirmwareRelease(
            version: version, url: url,
            size: Int(fw.attribute(forName: "Size")?.stringValue ?? "") ?? 0,
            sha1: fw.attribute(forName: "MAC")?.stringValue ?? "",
            appliesFrom: from, appliesBelow: below
        )
    }
}
