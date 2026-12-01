import AppKit
import Foundation
import InzoneKit

// `inzone`: command-line companion to the menu bar app. Settings, LED and persistence tests,
// and the firmware updater. Run `inzone help` for the commands.

let usage = """
usage: inzone <command> [options]

Mouse
  status                     versions, battery, profile and settings of every profile
  watch [seconds]            print every report the device sends (Ctrl-C to stop)
  dpi <value>                set DPI on the active profile and save it
  rate <hz>                  set polling rate (500, 1000, 2000, 4000, 8000) and save it
  led <RRGGBB> [--alpha N] [--save]
                             set the LED colour of the active profile (live only unless --save)
  led-test [--no-ask]        step through LED experiments and record which ones are visible
  persist-test               save a test DPI, ask for a power cycle, check it survived, restore

Firmware
  firmware                   compare installed firmware with what Sony's server offers
  download [dir]             download the latest files (default ~/Library/Caches/inzone/firmware)
  inspect <file> [--dump D]  decode a .sfw/.sfp file; --dump writes the exact images to D
  flash mouse  [--file F] [--dry-run] [--yes] [--force]
                             update the mouse; it must be on the USB-C cable
  flash dongle [--file F] [--dry-run] [--yes] [--force]
                             update the dongle (radio chip, then USB chip)

Other
  devices                    list Sony HID interfaces and their report descriptors
  raw <hex.hex...|wMS>...    send raw 64-byte reports (dot-separated hex) and print the replies

Every flash run writes a full log to ~/Library/Logs/INZONE/.
"""

// MARK: - Output

var progressActive = false

func say(_ text: String) {
    if progressActive { FileHandle.standardError.write("\n".data(using: .utf8)!); progressActive = false }
    print(text)
    fflush(stdout)
}

/// Set while the menu bar app is closed for an update, so every exit path reopens it.
var menuBarAppToReopen: URL?

func fail(_ text: String) -> Never {
    say("error: \(text)")
    relaunch(menuBarAppToReopen)
    exit(1)
}

func ask(_ question: String) -> String {
    print(question, terminator: " ")
    fflush(stdout)
    return readLine()?.trimmingCharacters(in: .whitespaces) ?? ""
}

final class LogFile {
    let url: URL
    private let handle: FileHandle?

    init(name: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/INZONE")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        url = dir.appendingPathComponent("\(stamp)-\(name).log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
    }

    func write(_ line: String) {
        let stamp = String(format: "%.3f", Date().timeIntervalSince1970)
        handle?.write("\(stamp) \(line)\n".data(using: .utf8)!)
    }
}

// MARK: - Arguments

var arguments = Array(CommandLine.arguments.dropFirst())

func flag(_ name: String) -> Bool {
    guard let i = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: i)
    return true
}

func option(_ name: String) -> String? {
    guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
    let value = arguments[i + 1]
    arguments.removeSubrange(i...(i + 1))
    return value
}

// MARK: - Talking to the mouse

/// The normal vendor interface: the mouse on its cable if present, otherwise the dongle.
final class Session {
    let link: HIDLink
    var onNotification: (([UInt8]) -> Void)?

    var isWired: Bool { link.productID == SonyUSB.mouseWired }

    init() throws {
        guard let info = HIDLink.vendorInterface(productID: SonyUSB.mouseWired, preferredPage: 0xFF00)
                ?? HIDLink.vendorInterface(productID: SonyUSB.dongle, preferredPage: 0xFF90) else {
            throw HIDErrorText("no INZONE Mouse-A or dongle found")
        }
        link = try HIDLink(info, exclusive: false)
    }

    /// Sends a report and waits for the reply with the same command and index (and profile, for GETs).
    func request(_ report: [UInt8], timeout: TimeInterval = 1, tries: Int = 3) -> [UInt8]? {
        for _ in 0..<tries {
            guard (try? link.send(report)) != nil else { return nil }
            let deadline = Date().addingTimeInterval(timeout)
            while let reply = link.receive(timeout: max(0, deadline.timeIntervalSinceNow), includeNotifications: true) {
                if reply.first == Command.notification.rawValue { onNotification?(reply); continue }
                guard reply.count >= 4, reply[0] == report[0], reply[1] == report[1] else { continue }
                if report[0] == Command.get.rawValue, reply[2] >> 4 != report[2] >> 4 { continue }
                return reply
            }
        }
        return nil
    }

    func get(_ index: GetIndex, profile: UInt8 = 0) -> ArraySlice<UInt8>? {
        request(vendorReport(.get, index.rawValue, packet: profile << 4)).map { $0[4...] }
    }

    @discardableResult
    func set(_ index: SetIndex, packet: UInt8, _ data: [UInt8]) -> Bool {
        guard let reply = request(vendorReport(.set, index.rawValue, packet: packet, data: data)) else {
            say(String(format: "    no reply to SET 0x%02X", index.rawValue))
            return false
        }
        if Array(reply[4..<6]) == statusOK { return true }
        // Error codes: 0 command, 1 key, 2 index, 3 length, 4 data, 10 send again.
        say(String(format: "    SET 0x%02X refused: %@", index.rawValue, HIDLink.hex(reply[4..<7])))
        return false
    }

    func information() -> DeviceInformation? { get(.deviceInformation).flatMap(DeviceInformation.init) }

    func settings(_ profile: UInt8) -> ProfileFunction? { get(.profileFunction, profile: profile).flatMap(ProfileFunction.init) }

    func activeProfile() -> UInt8? { information()?.profile }

    /// Live SET followed by saveToProfile, the same two steps as the hubs and the menu bar app.
    func apply(_ index: SetIndex, profile: UInt8, live: [UInt8], settings: ProfileFunction) -> Bool {
        set(index, packet: profile << 4, live) && set(.saveToProfile, packet: profile << 4, settings.bytes)
    }
}

struct HIDErrorText: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Asks the dongle itself for device information, also while the mouse is on its cable.
func dongleInformation() -> DeviceInformation? {
    guard let info = HIDLink.vendorInterface(productID: SonyUSB.dongle, preferredPage: 0xFF90),
          let link = try? HIDLink(info, page: 0xFF90, exclusive: false) else { return nil }
    defer { link.close() }
    try? link.send(vendorReport(.get, GetIndex.deviceInformation.rawValue))
    let deadline = Date().addingTimeInterval(2)
    while let reply = link.receive(timeout: max(0, deadline.timeIntervalSinceNow)) {
        if reply.first == Command.get.rawValue, reply[1] == GetIndex.deviceInformation.rawValue { return DeviceInformation(reply[4...]) }
    }
    return nil
}

func openSession() -> Session {
    do { return try Session() } catch { fail("\(error)") }
}

func describe(_ report: [UInt8]) -> String {
    guard report.count >= 5 else { return HIDLink.hex(report) }
    if report[0] == Command.notification.rawValue {
        let value = report[4]
        switch NotificationIndex(rawValue: report[1]) {
        case .currentProfileNumber: return "profile changed to \(value)"
        case .wirelessStatus: return value == 0 ? "mouse link lost" : "mouse link up (\(value))"
        case .chargeStatus: return value == 1 ? "charging" : "not charging"
        case .currentBattery: return "battery \(BatteryLevel(rawValue: value)?.label ?? "\(value)")"
        case nil: return "notification \(HIDLink.hex(report, limit: 8))"
        }
    }
    return HIDLink.hex(report, limit: 16)
}

// MARK: - Mouse commands

func status() {
    let session = openSession()
    say("Connected through \(session.isWired ? "the USB-C cable (054C:0FAE)" : "the dongle (054C:0FAF)")")
    guard let info = session.information() else { fail("no reply to GET device information") }
    say("Mouse firmware:       \(info.mouseFirmware.map { "\($0)" } ?? "unknown (mouse not reachable)")")
    if session.isWired, let dongle = dongleInformation() {
        say("Dongle USB firmware:  \(dongle.usbDongleFirmware.map { "\($0)" } ?? "unknown")")
        say("Dongle radio firmware: \(dongle.rfDongleFirmware.map { "\($0)" } ?? "unknown")")
    }
    if !session.isWired {
        say("Dongle USB firmware:  \(info.usbDongleFirmware.map { "\($0)" } ?? "unknown")")
        say("Dongle radio firmware: \(info.rfDongleFirmware.map { "\($0)" } ?? "unknown")")
        if let link = session.get(.wirelessMouseStatus) {
            say("Wireless link:        \(link.first == 0xCC ? "connected" : "disconnected")")
        }
    }
    if let battery = session.get(.currentBatteryInfo)?.first.flatMap(BatteryLevel.init) {
        say("Battery:              \(battery.label)")
    }
    if let charge = session.get(.chargeStatus)?.first { say("Charging:             \(charge == 1 ? "yes" : "no")") }
    guard let profile = info.profile else { return }
    let enabled = session.get(.profileEnable)?.first ?? 0x0F
    say("Active profile:       \(profile)")
    for p in UInt8(1)...4 where enabled & (1 << (p - 1)) != 0 {
        say("  Profile \(p)\(p == profile ? " *" : "  "): \(session.settings(p).map { "\($0)" } ?? "no reply")")
    }
}

func watch(seconds: Double?) {
    let session = openSession()
    say("Listening on \(session.link.productID == SonyUSB.mouseWired ? "0FAE" : "0FAF")\(seconds.map { " for \(Int($0)) s" } ?? "; Ctrl-C to stop")")
    let end = seconds.map { Date().addingTimeInterval($0) } ?? .distantFuture
    while Date() < end {
        if let report = session.link.receive(timeout: 0.5, includeNotifications: true) {
            let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
            say("\(time)  \(describe(report))")
        }
        if session.link.removed { say("device disconnected"); return }
    }
}

func activeSettings(_ session: Session) -> (UInt8, ProfileFunction) {
    guard let profile = session.activeProfile() else { fail("the mouse isn't reachable; move it to wake it") }
    guard let settings = session.settings(profile) else { fail("could not read profile \(profile)") }
    return (profile, settings)
}

func setDPI(_ value: Int) {
    let session = openSession()
    var (profile, settings) = activeSettings(session)
    guard ProfileFunction.dpiRange.contains(value), value % ProfileFunction.dpiStep == 0 else {
        fail("DPI must be 100-30000 in steps of 50")
    }
    settings.dpi = value
    guard session.apply(.dpiLevel, profile: profile, live: Array(settings.bytes[3...4]), settings: settings) else {
        fail("the mouse rejected the change")
    }
    say("Profile \(profile): \(session.settings(profile).map { "\($0)" } ?? "saved, but read-back failed")")
}

func setRate(_ hertz: Int) {
    guard let rate = ReportRate.allCases.first(where: { $0.hertz == hertz }) else { fail("rate must be 500, 1000, 2000, 4000 or 8000") }
    let session = openSession()
    var (profile, settings) = activeSettings(session)
    settings.reportRate = rate.rawValue
    guard session.apply(.reportRate, profile: profile, live: [rate.rawValue], settings: settings) else {
        fail("the mouse rejected the change")
    }
    say("Profile \(profile): \(session.settings(profile).map { "\($0)" } ?? "saved, but read-back failed")")
}

func parseColor(_ hex: String) -> (UInt8, UInt8, UInt8)? {
    let hex = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
    guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
    return (UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF))
}

func setLED(_ hex: String, alpha: Int, save: Bool) {
    guard let (r, g, b) = parseColor(hex), (0...100).contains(alpha) else { fail("use RRGGBB and --alpha 0-100") }
    let session = openSession()
    var (profile, settings) = activeSettings(session)
    settings.led = (UInt8(alpha), r, g, b)
    let live = [UInt8(alpha), r, g, b]
    let ok = save ? session.apply(.ledLighting, profile: profile, live: live, settings: settings)
                  : session.set(.ledLighting, packet: profile << 4, live)
    say(ok ? "LED of profile \(profile) set to #\(hex.uppercased()) at \(alpha)%\(save ? ", saved" : " (live only)")"
           : "the mouse rejected the change")
}

func ledTest(interactive: Bool) {
    let session = openSession()
    let (profile, settings) = activeSettings(session)
    let original = [settings.led.alpha, settings.led.red, settings.led.green, settings.led.blue]
    let enabled = session.get(.profileEnable)?.first ?? 0x0F
    let other = (UInt8(1)...4).first { $0 != profile && enabled & (1 << ($0 - 1)) != 0 }
    var results: [(String, String)] = []
    session.onNotification = { say("    device: \(describe($0))") }

    func led(_ a: UInt8, _ r: UInt8, _ g: UInt8, _ b: UInt8) -> Bool { session.set(.ledLighting, packet: profile << 4, [a, r, g, b]) }

    var asleep = false
    func step(_ name: String, _ action: () -> Bool) {
        guard !asleep else { return }
        say("\n▶ \(name)")
        let acked = action()
        if !acked {
            say("    the mouse did not acknowledge every command")
            if session.get(.wirelessMouseStatus)?.first == 0xDD {
                asleep = true
                say("    The mouse went to sleep or lost its link. Move it and run `inzone led-test` again.")
                return
            }
        }
        let answer = interactive ? ask("    Did the LED do anything? [y/n/note]") : "not asked"
        results.append((name, answer + (acked ? "" : " (not acknowledged)")))
    }

    say("LED test on profile \(profile). Watch the mouse's LED, and nudge the mouse between steps so it doesn't fall asleep.")
    if interactive { _ = ask("Press Enter when you are watching the mouse.") }

    if let other {
        step("Switch to profile \(other) and back (the documented profile-switch flash)") {
            let a = session.set(.profileNumber, packet: 0, [other])
            HIDLink.pump(2)
            let b = session.set(.profileNumber, packet: 0, [profile])
            HIDLink.pump(2)
            return a && b
        }
    }
    step("Re-select the active profile \(profile)") {
        let ok = session.set(.profileNumber, packet: 0, [profile])
        HIDLink.pump(2)
        return ok
    }
    step("Red, green, blue for 3 seconds each (live LED colour)") {
        var ok = true
        for (r, g, b, name) in [(255, 0, 0, "red"), (0, 255, 0, "green"), (0, 0, 255, "blue")] as [(UInt8, UInt8, UInt8, String)] {
            say("    \(name)")
            ok = led(100, r, g, b) && ok
            HIDLink.pump(3)
        }
        return led(original[0], original[1], original[2], original[3]) && ok
    }
    step("Red, then switch profile \(other ?? profile) and back so the new colour flashes") {
        var ok = led(100, 255, 0, 0)
        if let other { ok = session.set(.profileNumber, packet: 0, [other]) && ok; HIDLink.pump(2) }
        ok = session.set(.profileNumber, packet: 0, [profile]) && ok
        HIDLink.pump(2)
        return led(original[0], original[1], original[2], original[3]) && ok
    }
    step("Brightness 0 for 3 seconds") {
        let a = led(0, original[1], original[2], original[3])
        HIDLink.pump(3)
        return led(original[0], original[1], original[2], original[3]) && a
    }
    step("Blink red 6 times (300 ms on, 300 ms off)") {
        var ok = true
        for _ in 0..<6 {
            ok = led(100, 255, 0, 0) && ok
            HIDLink.pump(0.3)
            ok = led(0, 255, 0, 0) && ok
            HIDLink.pump(0.3)
        }
        return led(original[0], original[1], original[2], original[3]) && ok
    }

    let color = String(format: "#%02X%02X%02X at %d%%", original[1], original[2], original[3], original[0])
    say(asleep || !led(original[0], original[1], original[2], original[3])
        ? "\nCould not restore the LED to \(color) (it was never saved, so the saved colour is unchanged)."
        : "\nRestored the LED to \(color).")
    say("\nResults:")
    for (name, answer) in results { say("  \(name): \(answer)") }
    let log = LogFile(name: "led-test")
    results.forEach { log.write("\($0.1)\t\($0.0)") }
    say("Saved to \(log.url.path)")
}

func persistTest() {
    var session = openSession()
    if session.activeProfile() == nil {
        say("Waiting for the mouse to connect; move it to wake it...")
        let deadline = Date().addingTimeInterval(180)
        while session.activeProfile() == nil, Date() < deadline { HIDLink.pump(1) }
    }
    let (profile, original) = activeSettings(session)
    var test = original
    test.dpi = original.dpi == 1650 ? 1700 : 1650
    say("Profile \(profile) now: \(original)")
    guard session.apply(.dpiLevel, profile: profile, live: Array(test.bytes[3...4]), settings: test),
          session.settings(profile)?.dpi == test.dpi else { fail("could not save the test DPI") }
    say("Saved test DPI \(test.dpi) to profile \(profile).")
    // Three green blinks tell the person at the mouse that it is time to switch it off.
    let led = original.led
    for _ in 0..<3 {
        session.set(.ledLighting, packet: profile << 4, [100, 0, 255, 0]); HIDLink.pump(0.4)
        session.set(.ledLighting, packet: profile << 4, [0, 0, 255, 0]); HIDLink.pump(0.4)
    }
    session.set(.ledLighting, packet: profile << 4, [led.alpha, led.red, led.green, led.blue])

    if session.isWired {
        say("\nUnplug the USB-C cable, wait 5 seconds, and plug it back in.")
        guard HIDLink.waitForRemoval(productIDs: [SonyUSB.mouseWired], timeout: 180) else { fail("the cable was not unplugged within 3 minutes") }
        say("Cable unplugged; waiting for it to come back...")
        guard HIDLink.waitFor(productIDs: [SonyUSB.mouseWired], timeout: 180) != nil else { fail("the mouse did not come back") }
        HIDLink.pump(2)
        session = openSession()
    } else {
        say("\nTurn the mouse off with the switch underneath, wait 5 seconds, turn it on, and move it.")
        var sawOff = false
        let deadline = Date().addingTimeInterval(300)
        session.onNotification = { report in
            if report[1] == NotificationIndex.wirelessStatus.rawValue, report[4] == 0 { sawOff = true }
        }
        while Date() < deadline {
            let link = session.get(.wirelessMouseStatus)?.first
            if link == 0xDD, !sawOff { sawOff = true; say("Mouse is off. Turn it back on.") }
            if sawOff, link == 0xCC, session.activeProfile() != nil { break }
            HIDLink.pump(1)
        }
        guard sawOff else { fail("the mouse never went off; nothing was tested. Run persist-test again.") }
        say("Mouse is back.")
        // Idle sleep also drops the link, so only a real switch-off counts.
        if isatty(0) != 0, ask("Did you turn it off and on with the switch? [y/n]").lowercased() != "y" {
            say("Then the mouse only slept; the result below doesn't prove anything about power cycles.")
        }
        HIDLink.pump(1.5)
    }

    let after = session.settings(profile)
    let passed = after?.dpi == test.dpi
    say(passed ? "PASS: profile \(profile) still has DPI \(test.dpi) after the power cycle."
               : "FAIL: profile \(profile) reads \(after.map { "\($0)" } ?? "nothing") after the power cycle.")

    let restored = session.apply(.dpiLevel, profile: profile, live: Array(original.bytes[3...4]), settings: original)
        && session.settings(profile) == original
    say(restored ? "Restored the original settings: \(original)" : "Could not restore; run `inzone dpi \(original.dpi)`.")
}

// MARK: - Firmware

final class AsyncBox<T>: @unchecked Sendable { var result: Result<T, Error>? }

/// Runs async work from this synchronous tool, keeping the main run loop turning meanwhile.
func runAsync<T>(_ operation: @escaping () async throws -> T) throws -> T {
    let box = AsyncBox<T>()
    Task { do { box.result = .success(try await operation()) } catch { box.result = .failure(error) } }
    while box.result == nil { CFRunLoopRunInMode(.defaultMode, 0.05, true) }
    return try box.result!.get()
}

let cacheDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/inzone/firmware")

func latest(_ part: FirmwareUpdates.Part) -> FirmwareRelease {
    do {
        guard let release = try runAsync({ try await FirmwareUpdates.latest(for: part) }) else { fail("Sony's feed lists no firmware for \(part)") }
        return release
    } catch { fail("could not read Sony's update feed: \(error)") }
}

func firmwareStatus() {
    let mouse = latest(.mouse), dongle = latest(.dongle)
    say("Sony offers: mouse \(mouse.version), dongle \(dongle.version)")
    guard let session = try? Session(), let info = session.information() else { say("No device connected."); return }
    func line(_ name: String, _ installed: FirmwareVersion?, _ release: FirmwareRelease) {
        guard let installed else { say("  \(name): unknown"); return }
        say("  \(name): \(installed)" + (release.applies(to: installed) ? " -> \(release.version) available" : " (up to date)"))
    }
    line("Mouse", info.mouseFirmware, mouse)
    if let donglePart = session.isWired ? dongleInformation() : info {
        line("Dongle USB chip", donglePart.usbDongleFirmware, dongle)
        line("Dongle radio", donglePart.rfDongleFirmware, dongle)
    }
}

func download(to directory: URL) -> [URL] {
    FirmwareUpdates.Part.allCases.map { part in
        let release = latest(part)
        do {
            let file = try runAsync { try await FirmwareUpdates.download(release, to: directory) }
            say("\(part) \(release.version): \(file.path) (SHA-1 verified)")
            return file
        } catch { fail("download of \(part) failed: \(error)") }
    }
}

func describeSFW(_ name: String, _ file: SFWFile) {
    say("\(name): format \(file.formatVersion), version \(file.version.map { "\($0)" } ?? String(format: "0x%08X", file.rawVersion))")
    say(String(format: "  for 054C:%04X, bootloader %04X:%04X, %@ flow%@", file.normalProductID, file.bootloaderVendorID,
               file.bootloaderProductID, file.usesSonixFlow ? "Sonix" : "A1", file.chipName.isEmpty ? "" : ", chip \(file.chipName)"))
    say(String(format: "  file CRC 0x%04X ok, %d HEX records, 0x%X-0x%X%@", file.storedCRC, file.records.count,
               file.addressRange.lowerBound, file.addressRange.upperBound, file.isContiguous ? ", contiguous" : ", with gaps"))
    if let v = file.vectorTable { say(String(format: "  initial SP 0x%08X, reset vector 0x%08X", v.stackPointer, v.reset)) }
    if file.usesSonixFlow {
        let image = file.sonixImage()
        say("  image \(image.count) bytes = \(image.count / 64) feature reports of 64")
    } else {
        let (image, crc) = file.a1Image()
        say(String(format: "  image %d bytes = %d blocks of 60, CRC 0x%04X", image.count, image.count / 60, crc))
    }
}

/// Prints what a firmware file contains; with `--dump DIR` also writes the exact images that would be sent.
func inspect(_ path: String, dump: String?) {
    guard let data = FileManager.default.contents(atPath: path) else { fail("cannot read \(path)") }
    func write(_ name: String, _ file: SFWFile) {
        guard let dump else { return }
        let dir = URL(fileURLWithPath: (dump as NSString).expandingTildeInPath)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let image = file.usesSonixFlow ? file.sonixImage() : file.a1Image().image
        let url = dir.appendingPathComponent("\(name).bin")
        do { try Data(image).write(to: url); say("  wrote \(url.path)") } catch { fail("\(error)") }
    }
    do {
        if data.starts(with: Array("#SFP".utf8)) {
            let parts = try SFPFile.split(data)
            describeSFW("radio part", parts.radio)
            write("radio", parts.radio)
            describeSFW("USB chip part", parts.sonix)
            write("sonix", parts.sonix)
        } else {
            let file = try SFWFile(data)
            describeSFW("file", file)
            write("image", file)
        }
    } catch { fail("\(error)") }
}

/// Sanity checks on an A1 image before anything is sent: an ARM vector table inside the image.
func checkVectors(_ name: String, _ file: SFWFile) {
    guard let v = file.vectorTable, (0x2000_0000..<0x2010_0000).contains(v.stackPointer),
          v.reset & 1 == 1, file.addressRange.contains(v.reset & ~1) else {
        fail("\(name) image does not start with a plausible ARM vector table; refusing to flash")
    }
    guard file.isContiguous else { fail("\(name) image has gaps; it would be sent shifted. Refusing.") }
}

/// The USB chip's image must look like the one Sony ships: code from 0x0 with an ARM vector table,
/// and the code-option word 55 55 AA AA at 0x7DFFC. A wrong code option can lock the chip's ISP.
func checkSonix(_ file: SFWFile) {
    let image = file.sonixImage()
    guard file.records.first?.address == 0, image.count == 0x7E000, Array(image[0x7DFFC..<0x7E000]) == [0x55, 0x55, 0xAA, 0xAA] else {
        fail("dongle USB-chip image does not have the expected layout or code option; refusing to flash")
    }
    func word(_ o: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(image[o + $1]) << (8 * $1) } }
    let sp = word(0), reset = word(4)
    guard (0x2000_0000..<0x2001_0000).contains(sp), reset & 1 == 1, Int(reset & ~1) < 0x10000 else {
        fail("dongle USB-chip image does not start with a plausible vector table; refusing to flash")
    }
}

// MARK: - Flashing

final class Progress {
    private var lastPercent = -1
    func update(_ label: String, _ done: Int, _ total: Int) {
        let percent = done * 100 / max(total, 1)
        guard percent != lastPercent || done == total else { return }
        lastPercent = percent
        let bar = String(repeating: "#", count: percent / 4).padding(toLength: 25, withPad: ".", startingAt: 0)
        FileHandle.standardError.write("\r[\(bar)] \(percent)% \(label) \(done)/\(total)   ".data(using: .utf8)!)
        progressActive = true
        if done == total { lastPercent = -1 }
    }
}

/// The menu bar app polls the same interface, so it is closed during an update and reopened after.
func quitMenuBarApp() -> URL? {
    // "InzoneBattery" is the app's earlier name.
    let apps = NSWorkspace.shared.runningApplications.filter {
        ["InzoneMac", "InzoneBattery"].contains($0.executableURL?.lastPathComponent ?? "")
    }
    guard let app = apps.first else { return nil }
    let url = app.bundleURL
    apps.forEach { $0.terminate() }
    let deadline = Date().addingTimeInterval(5)
    while apps.contains(where: { !$0.isTerminated }), Date() < deadline { HIDLink.pump(0.1) }
    apps.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
    say("Closed Inzone Mac (the menu bar app) for the update.")
    menuBarAppToReopen = url
    return url
}

func relaunch(_ url: URL?) {
    guard let url else { return }
    menuBarAppToReopen = nil
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    process.arguments = [url.path]
    try? process.run()
}

func flash(_ target: String) {
    let dryRun = flag("--dry-run"), assumeYes = flag("--yes"), force = flag("--force")
    let path = option("--file")
    guard target == "mouse" || target == "dongle" else { fail("flash mouse or flash dongle") }
    let part: FirmwareUpdates.Part = target == "mouse" ? .mouse : .dongle

    // 1. The firmware file.
    let fileURL: URL
    if let path {
        fileURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    } else {
        let release = latest(part)
        do { fileURL = try runAsync { try await FirmwareUpdates.download(release, to: cacheDirectory) } }
        catch { fail("download failed: \(error)") }
        say("Firmware \(release.version) from Sony, SHA-1 verified: \(fileURL.lastPathComponent)")
    }
    guard let data = FileManager.default.contents(atPath: fileURL.path) else { fail("cannot read \(fileURL.path)") }

    let log = LogFile(name: "flash-\(target)")
    let logLine: (String) -> Void = { line in log.write(line); say("  \(line)") }
    log.write("file \(fileURL.path), \(data.count) bytes")

    if target == "mouse" {
        let file: SFWFile
        do { file = try SFWFile(data) } catch { fail("\(fileURL.lastPathComponent): \(error)") }
        describeSFW("Mouse firmware", file)
        let sony = UInt16(SonyUSB.vendorID)
        guard !file.usesSonixFlow, file.normalVendorID == sony, file.normalProductID == UInt16(SonyUSB.mouseWired),
              file.bootloaderVendorID == sony, file.bootloaderProductID == UInt16(SonyUSB.mouseBootloader) else {
            fail("this is not a Mouse-A mouse firmware file")
        }
        checkVectors("mouse", file)

        // 2. The device.
        let recovery = Flasher.inRecovery(.mouse)
        var installed: FirmwareVersion?
        if !recovery {
            guard HIDLink.vendorInterface(productID: SonyUSB.mouseWired, preferredPage: 0xFF00) != nil else {
                fail("connect the mouse with its USB-C cable first (it is updated over the cable only)")
            }
            installed = (try? Session())?.information()?.mouseFirmware
            guard let installed else { fail("could not read the mouse's firmware version") }
            say("Installed: \(installed)")
            if let version = file.version, !(installed < version), !force {
                fail("the mouse already runs \(installed); use --force to write \(version) anyway")
            }
        } else {
            say("The mouse is in its bootloader (054C:0FB1): an earlier update did not finish. This run finishes it.")
        }

        if dryRun {
            let (image, crc) = file.a1Image()
            say("\nDry run, nothing sent. The update would send:")
            say("  software control on  \(HIDLink.hex([0xAF, 0xEA, 0x5A, 0xA5]))")
            if !recovery { say("  enter bootloader     a1 00 4b b4 94 10 98 27 24 10 00 01, then reopen as 054C:0FB1") }
            say("  block set            \(HIDLink.hex(Flasher.blockSet(image.count / 60)))")
            say("  block write x\(image.count / 60)     \(HIDLink.hex(Flasher.blockWrite(0, image[0..<60]), limit: 12)) ...")
            say("  checksum             \(HIDLink.hex(Flasher.checksum(crc)))")
            say("  reset                a1 02 69 96 77 66 22 33 88 99 dd cc")
            return
        }
        confirm("""

        This writes firmware \(file.version.map { "\($0)" } ?? "?") to the mouse over the USB-C cable.
        Keep the cable connected and the Mac awake until it says done (about a minute).
        If it fails part-way, the mouse stays in its bootloader; run this command again to finish.
        """, assumeYes)

        let app = quitMenuBarApp()
        defer { relaunch(app) }
        runFlash(log) { flasher in try flasher.flashA1(.mouse, file: file) }

        say("\nWaiting for the mouse to restart...")
        guard HIDLink.waitFor(productIDs: [SonyUSB.mouseWired], preferredPage: 0xFF00, timeout: 60) != nil else {
            fail("the mouse did not come back as 054C:0FAE within 60 s. If 054C:0FB1 is present (`inzone devices`), run the update again. Log: \(log.url.path)")
        }
        HIDLink.pump(2)
        let now = (try? Session())?.information()?.mouseFirmware
        logLine("mouse firmware now \(now.map { "\($0)" } ?? "unknown")")
        say(now == file.version ? "\nDone: the mouse runs \(now!)." : "\nThe mouse is back but reports \(now.map { "\($0)" } ?? "no version"). Log: \(log.url.path)")
        return
    }

    // Dongle.
    let parts: (radio: SFWFile, sonix: SFWFile)
    do { parts = try SFPFile.split(data) } catch { fail("\(fileURL.lastPathComponent): \(error)") }
    describeSFW("Dongle radio", parts.radio)
    describeSFW("Dongle USB chip", parts.sonix)
    let sony = UInt16(SonyUSB.vendorID)
    guard !parts.radio.usesSonixFlow, parts.radio.normalVendorID == sony, parts.radio.normalProductID == UInt16(SonyUSB.dongle),
          parts.radio.bootloaderVendorID == 0, parts.radio.bootloaderProductID == 0,
          parts.sonix.usesSonixFlow, parts.sonix.normalVendorID == sony, parts.sonix.normalProductID == UInt16(SonyUSB.dongle),
          parts.sonix.bootloaderVendorID == sony, parts.sonix.bootloaderProductID == UInt16(SonyUSB.dongleBootloader),
          parts.sonix.chipName == "SN34F280" else { fail("this is not a Mouse-A dongle firmware file") }
    checkVectors("dongle radio", parts.radio)
    checkSonix(parts.sonix)

    let dongleNormal = HIDLink.vendorInterface(productID: SonyUSB.dongle, preferredPage: 0xFF90) != nil
    let dongleBoot = !HIDLink.list(productIDs: [SonyUSB.dongleBootloader]).isEmpty
    guard dongleNormal || dongleBoot else { fail("the dongle is not connected") }
    if dongleNormal {
        let session = try? Session()
        if session?.isWired == true { say("Note: the mouse is on its cable; the dongle is updated on its own.") }
        let info = dongleInformation()
        say("Installed: USB chip \(info?.usbDongleFirmware.map { "\($0)" } ?? "unknown"), radio \(info?.rfDongleFirmware.map { "\($0)" } ?? "unknown (0.0.0.0 means the radio needs recovery)")")
        if let version = parts.radio.version, let usb = info?.usbDongleFirmware, let rf = info?.rfDongleFirmware,
           !(usb < version), !(rf < version), !force {
            fail("the dongle already runs \(usb); use --force to write \(version) anyway")
        }
    } else {
        say("The dongle is in its USB-chip bootloader (054C:0FB2): only the USB-chip part will be written, as the Windows hub does.")
    }

    if dryRun {
        let (radioImage, crc) = parts.radio.a1Image()
        let count = parts.sonix.sonixImage().count / 64
        say("\nDry run, nothing sent. The update would send:")
        if dongleNormal {
            say("  radio:    software control on, enter bootloader (read 1 reply), software control on,")
            say("            block set \(HIDLink.hex(Flasher.blockSet(radioImage.count / 60))), \(radioImage.count / 60) block writes,")
            say("            checksum \(HIDLink.hex(Flasher.checksum(crc))), reset, software control off")
        }
        say("  USB chip: feature reports aa 55 a5 5a ff 00 33 cc / 01 / 02 / 03 / 04 (n=\(count)) / 05, \(count) data reports, 07 reboot")
        return
    }
    confirm("""

    This writes firmware to the dongle: first its radio chip, then its USB chip (about \(dongleNormal ? "1-2" : "1") minutes).
    Keep the dongle plugged in and the Mac awake until it says done. The mouse won't work through the dongle meanwhile.
    If it fails part-way, run this command again; it continues from the bootloader.
    """, assumeYes)

    let app = quitMenuBarApp()
    defer { relaunch(app) }
    runFlash(log) { flasher in
        if dongleNormal { try flasher.flashA1(.dongleRadio, file: parts.radio) }
        try flasher.flashSonix(parts.sonix)
    }

    say("\nWaiting for the dongle to restart...")
    guard HIDLink.waitFor(productIDs: [SonyUSB.dongle], preferredPage: 0xFF90, timeout: 60) != nil else {
        fail("the dongle did not come back as 054C:0FAF within 60 s. Check `inzone devices`; if 054C:0FB2 is present, run the update again. Log: \(log.url.path)")
    }
    HIDLink.pump(3)
    let info = dongleInformation()
    logLine("dongle firmware now USB \(info?.usbDongleFirmware.map { "\($0)" } ?? "?"), radio \(info?.rfDongleFirmware.map { "\($0)" } ?? "?")")
    say("\nDone. Dongle USB chip \(info?.usbDongleFirmware.map { "\($0)" } ?? "?"), radio \(info?.rfDongleFirmware.map { "\($0)" } ?? "?"). "
        + "If the mouse doesn't reconnect, turn it off and on. Log: \(log.url.path)")
}

func confirm(_ text: String, _ assumeYes: Bool) {
    say(text)
    if assumeYes { return }
    guard ask("Type 'flash' to start:") == "flash" else { say("Cancelled; nothing was sent."); exit(0) }
}

func runFlash(_ log: LogFile, _ body: (Flasher) throws -> Void) {
    let progress = Progress()
    let flasher = Flasher(log: { line in
        log.write(line)
        if !line.hasPrefix("block ") && !line.hasPrefix("descriptor") && !line.hasPrefix("(notification") { say("  \(line)") }
    }, progress: progress.update)

    // Ctrl-C, closing the terminal or Ctrl-Z mid-transfer would leave the device in its bootloader,
    // so those signals are ignored while writing.
    let ignored = [SIGINT, SIGHUP, SIGTERM, SIGTSTP, SIGQUIT]
    ignored.forEach { signal($0, SIG_IGN) }
    let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                         reason: "INZONE firmware update")
    defer {
        ProcessInfo.processInfo.endActivity(activity)
        ignored.forEach { signal($0, SIG_DFL) }
    }
    do {
        try body(flasher)
        say("")
    } catch {
        log.write("FAILED: \(error)")
        fail("\(error)\nFull log: \(log.url.path)")
    }
}

// MARK: - Raw reports

/// Sends reports given as dot-separated hex (`20.07.10.02.0f.00`) or waits (`w500`), printing every reply.
func raw(_ items: [String]) {
    let session = openSession()
    say("Using \(session.isWired ? "0FAE (cable)" : "0FAF (dongle)")")
    for item in items {
        if item.hasPrefix("w"), let ms = Double(item.dropFirst()) {
            while let r = session.link.receive(timeout: ms / 1000, includeNotifications: true) { say("< \(describe(r))") }
            continue
        }
        let bytes = item.split(separator: ".").compactMap { UInt8($0, radix: 16) }
        say("> \(HIDLink.hex(bytes))")
        do { try session.link.send(bytes) } catch { say("  send failed: \(error)") }
        while let r = session.link.receive(timeout: 0.8, includeNotifications: true) { say("< \(describe(r))") }
    }
}

// MARK: - Devices

func devices() {
    let all = HIDLink.list()
    if all.isEmpty { say("No Sony HID devices.") }
    for info in all {
        say(info.description)
        for c in HIDLink.collections(info.descriptor) {
            let reports = c.bytes.sorted { ($0.key.kind, $0.key.id) < ($1.key.kind, $1.key.id) }.map { key, size in
                "\([0x80: "in", 0x90: "out", 0xB0: "feature"][key.kind] ?? "?")\(key.id == 0 ? "" : "#\(key.id)") \(size)"
            }
            say("  collection \(String(format: "%04X", c.page)): \(reports.joined(separator: ", "))")
        }
        say("  descriptor \(HIDLink.hex(info.descriptor, limit: 512))")
    }
}

// MARK: - Main

func required<T>(_ value: T?, _ usageLine: String) -> T {
    guard let value else { fail("usage: inzone \(usageLine)") }
    return value
}

guard let command = arguments.first else { print(usage); exit(0) }
arguments.removeFirst()

switch command {
case "status": status()
case "watch": watch(seconds: arguments.first.flatMap(Double.init))
case "dpi": setDPI(required(arguments.first.flatMap { Int($0) }, "dpi <value>"))
case "rate": setRate(required(arguments.first.flatMap { Int($0) }, "rate <hz>"))
case "led":
    let alpha = option("--alpha").flatMap { Int($0) } ?? 100
    let save = flag("--save")
    setLED(required(arguments.first, "led <RRGGBB>"), alpha: alpha, save: save)
case "led-test": ledTest(interactive: !flag("--no-ask") && isatty(0) != 0)
case "persist-test": persistTest()
case "firmware": firmwareStatus()
case "download": _ = download(to: arguments.first.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? cacheDirectory)
case "inspect":
    let dump = option("--dump")
    inspect(required(arguments.first, "inspect <file> [--dump DIR]"), dump: dump)
case "flash": flash(required(arguments.first, "flash mouse|dongle"))
case "devices": devices()
case "raw": raw(arguments)
case "help", "-h", "--help": print(usage)
default: print(usage); exit(1)
}
