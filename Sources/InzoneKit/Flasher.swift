import Foundation

/// A flashing failure. `code` matches the error Sony's updater reports for the same step.
public struct FlashError: Error, CustomStringConvertible {
    public let code: Int
    public let message: String
    public var description: String { String(format: "%@ (error 0x%04X)", message, code) }
    init(_ code: Int, _ message: String) { self.code = code; self.message = message }
}

/// The two update flows of the INZONE Mouse-A, on IOKit:
/// - the A1 protocol for the mouse and the dongle's radio chip,
/// - the Sonix feature-report flow for the dongle's USB chip.
/// The report bytes and their order are copied exactly; docs/FIRMWARE.md lists them.
/// Compared with Sony's Windows updater: replies are matched past unsolicited 0x99 notifications, timeouts are
/// longer, the first handshake must be acknowledged, and HEX checksum errors are fatal.
public final class Flasher {
    public struct A1Target {
        public let name: String
        public let normalPID: Int
        public let normalPage: Int
        public let bootPID: Int?       // nil: the chip updates in place without re-enumerating
        public let bootPage: Int?

        public static let mouse = A1Target(name: "mouse", normalPID: SonyUSB.mouseWired, normalPage: 0xFF00,
                                           bootPID: SonyUSB.mouseBootloader, bootPage: 0xFF13)
        public static let dongleRadio = A1Target(name: "dongle radio", normalPID: SonyUSB.dongle, normalPage: 0xFF90,
                                                 bootPID: nil, bootPage: nil)
    }

    public let log: (String) -> Void
    public let progress: (String, Int, Int) -> Void

    public init(log: @escaping (String) -> Void, progress: @escaping (String, Int, Int) -> Void) {
        self.log = log
        self.progress = progress
    }

    // MARK: - A1 protocol

    static let softwareControlOn: [UInt8] = [0xAF, 0xEA, 0x5A, 0xA5]
    static let softwareControlOff: [UInt8] = [0xAF, 0xDA, 0x5A, 0xA5]
    static let enterBootloader: [UInt8] = [0xA1, 0x00, 0x4B, 0xB4, 0x94, 0x10, 0x98, 0x27, 0x24, 0x10, 0x00, 0x01]
    static let resetDevice: [UInt8] = [0xA1, 0x02, 0x69, 0x96, 0x77, 0x66, 0x22, 0x33, 0x88, 0x99, 0xDD, 0xCC]
    public static let blockSize = 60

    public static func blockSet(_ count: Int) -> [UInt8] {
        [0xA1, 0x03, 0x06, 0x00, 0x01, 0x03, 0x02, 0x01, UInt8(count & 0xFF), UInt8(count >> 8 & 0xFF)]
    }

    public static func blockWrite(_ index: Int, _ chunk: ArraySlice<UInt8>) -> [UInt8] {
        [0xA1, 0x04, UInt8(index & 0xFF), UInt8(index >> 8 & 0xFF)] + chunk
    }

    public static func checksum(_ crc: UInt16) -> [UInt8] {
        [0xA1, 0x07, 0x02, 0x00, UInt8(crc & 0xFF), UInt8(crc >> 8)]
    }

    private static func acknowledged(_ reply: [UInt8]?) -> Bool {
        guard let reply, reply.count >= 6 else { return false }
        return reply[4] == 0xEC && reply[5] == 0xAC
    }

    /// Whether the A1 target is currently in its bootloader only (an earlier update was interrupted).
    public static func inRecovery(_ target: A1Target) -> Bool {
        guard let bootPID = target.bootPID else { return false }
        return HIDLink.vendorInterface(productID: target.normalPID, preferredPage: target.normalPage) == nil
            && HIDLink.vendorInterface(productID: bootPID, preferredPage: target.bootPage) != nil
    }

    /// Writes `file` with the A1 protocol. Returns after the device acknowledged the reset.
    public func flashA1(_ target: A1Target, file: SFWFile) throws {
        let (image, crc) = file.a1Image()
        let blocks = image.count / Self.blockSize
        log(String(format: "%@: %d bytes, %d blocks of 60, CRC 0x%04X", target.name, image.count, blocks, crc))

        var link: HIDLink
        var recovery = false
        if let info = HIDLink.vendorInterface(productID: target.normalPID, preferredPage: target.normalPage) {
            link = try open(info, page: target.normalPage)
        } else if let bootPID = target.bootPID,
                  let info = HIDLink.vendorInterface(productID: bootPID, preferredPage: target.bootPage) {
            log("\(target.name) is already in its bootloader; continuing an interrupted update")
            recovery = true
            link = try open(info, page: target.bootPage)
        } else {
            throw FlashError(0x1005, "\(target.name) not found")
        }
        defer { link.close() }

        // Nothing has changed on the device until the bootloader is entered, so this step must succeed.
        try softwareControl(link, on: true, strict: !recovery)

        if !recovery {
            log("> enter bootloader: \(HIDLink.hex(Self.enterBootloader))")
            if let bootPID = target.bootPID {
                // The mouse may drop off the bus before the write returns; whether the bootloader
                // appears is what counts.
                do { try link.send(Self.enterBootloader) } catch { log("enter bootloader write returned: \(error)") }
                link.close()
                link = try openBootloader(bootPID, page: target.bootPage)
            } else {
                try link.send(Self.enterBootloader)
                guard let reply = link.receive(timeout: 1, onSkipped: skipped) else {
                    try? softwareControl(link, on: false, strict: false)
                    throw FlashError(0x100D, "\(target.name) did not answer enter-bootloader")
                }
                log("< \(HIDLink.hex(reply, limit: 16))")
                HIDLink.pump(0.1)
            }
        }

        do {
            try writeA1(target, link: link, image: image, crc: crc)
        } catch {
            // Switch software control off again after a failed radio update, so the dongle answers
            // normal requests without a replug.
            if target.bootPID == nil, !link.removed { try? softwareControl(link, on: false, strict: false) }
            if link.foreignReports > 0 { log("ignored \(link.foreignReports) report(s) from other collections") }
            throw error
        }
        if link.foreignReports > 0 { log("ignored \(link.foreignReports) report(s) from other collections") }
        if target.bootPID == nil, !link.removed {
            do { try softwareControl(link, on: false, strict: false) } catch { log("warning: software control off: \(error)") }
        }
    }

    /// Block set, block writes, checksum and reset, on a link that is in the bootloader.
    private func writeA1(_ target: A1Target, link: HIDLink, image: [UInt8], crc: UInt16) throws {
        let blocks = image.count / Self.blockSize
        guard link.outputSize == 64 else {
            throw FlashError(0x100C, "\(target.name) bootloader takes \(link.outputSize)-byte output reports, expected 64; stopping before writing")
        }

        try softwareControl(link, on: true, strict: false)   // sent again here, as Sony's updater does

        log("> block set: \(HIDLink.hex(Self.blockSet(blocks)))")
        try link.send(Self.blockSet(blocks))
        let setReply = link.receive(timeout: 6, onSkipped: skipped)
        log("< \(setReply.map { HIDLink.hex($0, limit: 16) } ?? "no reply")")
        guard Self.acknowledged(setReply) else { throw FlashError(0x100C, "block set was not acknowledged") }
        HIDLink.pump(0.2)

        let started = Date()
        for index in 0..<blocks {
            let chunk = image[(index * Self.blockSize)..<((index + 1) * Self.blockSize)]
            try link.send(Self.blockWrite(index, chunk))
            let reply = link.receive(timeout: 1, onSkipped: skipped)
            if index < 2 || index == blocks - 1 || !Self.acknowledged(reply) {
                log("block \(index): \(reply.map { HIDLink.hex($0, limit: 16) } ?? "no reply")")
            }
            guard Self.acknowledged(reply) else {
                throw FlashError(0x100B, "block \(index) of \(blocks) was not acknowledged")
            }
            progress("\(target.name): writing", index + 1, blocks)
        }
        log(String(format: "wrote %d blocks in %.1f s", blocks, Date().timeIntervalSince(started)))

        log("> checksum: \(HIDLink.hex(Self.checksum(crc)))")
        try link.send(Self.checksum(crc))
        let sumReply = link.receive(timeout: 1, onSkipped: skipped)
        log("< \(sumReply.map { HIDLink.hex($0, limit: 16) } ?? "no reply")")
        guard let sumReply, sumReply.count >= 8, sumReply[6] == UInt8(crc & 0xFF), sumReply[7] == UInt8(crc >> 8) else {
            throw FlashError(0x100A, "the device did not confirm the image checksum")
        }
        log("checksum confirmed by the device")

        log("> reset: \(HIDLink.hex(Self.resetDevice))")
        try link.send(Self.resetDevice)
        let resetReply = link.receive(timeout: 1, onSkipped: skipped)
        log("< \(resetReply.map { HIDLink.hex($0, limit: 16) } ?? "no reply")")
        if !Self.acknowledged(resetReply) {
            log("warning: the reset was not acknowledged (error 0x1009); the image itself was verified")
        }
    }

    private func softwareControl(_ link: HIDLink, on: Bool, strict: Bool) throws {
        if on {
            let stale = link.drain(for: 0.3)
            if !stale.isEmpty { log("discarded \(stale.count) earlier report(s)") }
        }
        let payload = on ? Self.softwareControlOn : Self.softwareControlOff
        log("> software control \(on ? "on" : "off"): \(HIDLink.hex(payload))")
        try link.send(payload)
        guard let reply = link.receive(timeout: 1, onSkipped: skipped) else {
            throw FlashError(0x100F, "no reply to software control \(on ? "on" : "off")")
        }
        log("< \(HIDLink.hex(reply, limit: 16))")
        if strict, !Self.acknowledged(reply) {
            throw FlashError(0x100F, "software control was refused; nothing was changed")
        }
    }

    /// After enter-bootloader the mouse re-enumerates as its bootloader. Sony's updater tries 10 times, 2 s apart.
    private func openBootloader(_ productID: Int, page: Int?) throws -> HIDLink {
        log(String(format: "waiting for the bootloader (054C:%04X)", productID))
        let deadline = Date().addingTimeInterval(30)
        var lastError: Error?
        while Date() < deadline {
            guard let info = HIDLink.waitFor(productIDs: [productID], preferredPage: page,
                                             timeout: deadline.timeIntervalSinceNow) else { break }
            do {
                let link = try open(info, page: page)
                if let page, link.collectionPage != page {
                    log(String(format: "warning: no FF%02X collection; using usage page %04X", page & 0xFF, link.collectionPage))
                }
                try softwareControl(link, on: true, strict: false)
                return link
            } catch {
                lastError = error
                log("bootloader not ready: \(error)")
                HIDLink.pump(2)
            }
        }
        let interfaces = HIDLink.list(productIDs: [productID]).map(\.description).joined(separator: "; ")
        throw FlashError(0x100D, "the bootloader did not come up (\(lastError.map { "\($0)" } ?? "not found"))"
                         + (interfaces.isEmpty ? "" : "; interfaces seen: \(interfaces)"))
    }

    // MARK: - Sonix flow (dongle USB chip)

    /// Writes the dongle's USB-chip firmware with feature reports (SonixQMK sonix-flasher commands).
    public func flashSonix(_ file: SFWFile) throws {
        let image = file.sonixImage()
        let count = image.count / 64
        log("dongle USB chip: \(image.count) bytes, \(count) feature reports of 64")

        guard let info = HIDLink.vendorInterface(productID: SonyUSB.dongle, preferredPage: 0xFF90)
                ?? HIDLink.vendorInterface(productID: SonyUSB.dongleBootloader) else {
            throw FlashError(0x1005, "dongle not found")
        }
        var link = try open(info, page: 0xFF90)
        defer { link.close() }
        guard link.featureSize == 64 else {
            throw FlashError(0x1005, "dongle feature reports are \(link.featureSize) bytes, expected 64; stopping before writing")
        }

        let n = [UInt8(count & 0xFF), UInt8(count >> 8 & 0xFF)]
        var erased = false
        func set(_ label: String, _ payload: [UInt8]) throws {
            log("> feature \(label): \(HIDLink.hex(payload))")
            try link.setFeature(payload)
        }
        func get(_ label: String) throws {
            let reply = try link.getFeature()
            log("< feature \(label): \(HIDLink.hex(reply, limit: 16))")
        }

        do {
            try set("reboot to bootloader", [0xAA, 0x55, 0xA5, 0x5A, 0xFF, 0x00, 0x33, 0xCC])
            HIDLink.pump(0.3)
            if link.removed {
                // Not expected (the dongle stayed put in testing); follow the device if it re-enumerates.
                log("the dongle re-enumerated; waiting for it")
                link.close()
                guard let again = HIDLink.waitFor(productIDs: [SonyUSB.dongleBootloader, SonyUSB.dongle],
                                                  preferredPage: 0xFF90, timeout: 10) else {
                    throw FlashError(0x1005, "the dongle did not come back after the bootloader request")
                }
                link = try open(again, page: 0xFF90)
                guard link.featureSize == 64 else {
                    throw FlashError(0x1005, "the re-enumerated dongle has \(link.featureSize)-byte feature reports, expected 64")
                }
            }
            try set("init", [0x01, 0xAA, 0x55, 0x00])
            try get("init")
            try set("02", [0x02, 0xAA, 0x55, 0x00])
            try set("03", [0x03, 0xAA, 0x55, 0x00, 0xFF, 0xFF])
            erased = true
            try set("04 (erase)", [0x04, 0xAA, 0x55, 0x00, 0x00, 0x00, 0x00, 0x00] + n + [0x00, 0x00])
            try get("04")
            try set("05 (prepare)", [0x05, 0xAA, 0x55, 0x00, 0x00, 0x00, 0x00, 0x00] + n + [0x00, 0x00])
            try get("05")

            let started = Date()
            for index in 0..<count {
                do {
                    try link.setFeature(Array(image[(index * 64)..<((index + 1) * 64)]))
                } catch {
                    throw FlashError(0x100B, "report \(index) of \(count) failed: \(error)")
                }
                progress("dongle USB chip: writing", index + 1, count)
            }
            log(String(format: "wrote %d reports in %.1f s", count, Date().timeIntervalSince(started)))
            do { try get("after data") } catch { throw FlashError(0x100A, "no status after the data: \(error)") }
            try set("reboot", [0x07, 0xAA, 0x55, 0x00])
        } catch {
            // Always end with the reboot command, also after a failure.
            if !link.removed { try? set("reboot", [0x07, 0xAA, 0x55, 0x00]) }
            let note = erased ? " The USB chip may be erased now; run the dongle update again, it continues from the bootloader (054C:0FB2)." : ""
            if let error = error as? FlashError { throw FlashError(error.code, error.message + note) }
            throw FlashError(0x1009, "\(error).\(note)")
        }
        HIDLink.pump(0.5)
    }

    // MARK: - Helpers

    private func open(_ info: HIDLink.Info, page: Int?) throws -> HIDLink {
        let link = try HIDLink(info, page: page)
        let inputs = link.inputReportIDs.isEmpty ? "none" : link.inputReportIDs.sorted().map { String($0) }.joined(separator: ",")
        log("opened \(info) \(link.seized ? "exclusively" : "shared"), collection \(String(format: "%04X", link.collectionPage)), "
            + "report IDs out \(link.outputReportID) feature \(link.featureReportID) in \(inputs), "
            + "sizes out \(link.outputSize) feature \(link.featureSize)")
        log("descriptor \(HIDLink.hex(info.descriptor, limit: 256))")
        return link
    }

    private func skipped(_ report: [UInt8]) {
        log("(notification \(HIDLink.hex(report, limit: 8)))")
    }
}
