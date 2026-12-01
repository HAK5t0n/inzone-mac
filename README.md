# inzone-mac

<img src="docs/images/icon.png" width="128" alt="Inzone Mac icon" align="right">

macOS support for the Sony INZONE Mouse-A (MSE-G500): a menu bar app for battery and settings, and a command-line tool that also updates the mouse and dongle firmware.

Sony's INZONE Hub only runs on Windows, and its web version only changes settings. As far as I know, this is the only way to update the Mouse-A firmware from a Mac.

> **Unofficial.** This project is not affiliated with, endorsed by or supported by Sony. "Sony" and "INZONE" are trademarks of Sony Group Corporation. Updating firmware with this tool is at your own risk.

## Features

**Menu bar app (Inzone Mac)**

- Battery level and charging state, with a notification when the battery is low.
- Active profile, DPI and polling rate. Changes are saved to the mouse's profile, the same way Sony's hubs do it.
- Mouse and dongle firmware versions, marked when Sony has an update.
- Works over the dongle or the USB-C cable.

**Command-line tool (`inzone`)**

| Command | What it does |
| --- | --- |
| `inzone status` | Firmware versions, battery, active profile and the settings of every profile |
| `inzone dpi 1600`, `inzone rate 1000` | Set DPI or polling rate on the active profile and save it |
| `inzone led 00FF00 [--alpha 50] [--save]` | Set the LED colour of the active profile |
| `inzone watch` | Print every event the mouse sends (profile switches, battery, link) |
| `inzone firmware` | Compare the installed firmware with what Sony's update server offers |
| `inzone flash mouse` / `inzone flash dongle` | Download the latest firmware from Sony, verify it, and install it |
| `inzone inspect <file>` | Decode a `.sfw` or `.sfp` firmware file |
| `inzone led-test`, `inzone persist-test` | Hardware experiments, see [docs/TESTING.md](docs/TESTING.md) |
| `inzone devices`, `inzone raw ...` | Interface descriptors, and raw reports for protocol work |

The Mouse-A has no vibration motor. The only output the host can drive is the RGB LED.

## Install

You need macOS 13 or later and Swift 5.10 or later. The Xcode command line tools are enough: `xcode-select --install`.

```sh
git clone https://github.com/HAK5t0n/inzone-mac.git
cd inzone-mac
./build.sh
```

`build.sh` puts the app in `~/Applications/Inzone Mac.app` and the tool in `~/.local/bin/inzone`. Make sure `~/.local/bin` is on your `PATH`. The app is signed ad hoc, so open it once from Finder with right-click → Open.

## Updating firmware

Both commands download the firmware from Sony's own update server, which the Windows hub also uses. They check the file's SHA-1 against Sony's feed, then check its CRC, contents and target device. The firmware is never redistributed from this repository.

```sh
inzone firmware                 # what's installed, what's available
inzone flash mouse --dry-run    # checks everything, sends nothing
inzone flash mouse              # the mouse must be on its USB-C cable
inzone flash dongle --dry-run
inzone flash dongle             # the dongle's radio chip, then its USB chip
```

- **The mouse is updated over the USB-C cable only**, the same as with Sony's hub.
- **Don't interrupt an update.** Keep the cable or dongle connected and the Mac awake until it says done. Ctrl-C is ignored while it writes.
- **The menu bar app pauses** during an update and comes back afterwards.
- **If an update fails part-way**, the device stays in its bootloader: `054C:0FB1` for the mouse, `054C:0FB2` for the dongle. Run the same command again to finish. Sony's Windows hub can also recover a device in this state.
- **Every run writes a full log** to `~/Library/Logs/INZONE/`.

Tested on 2026-12-01: the mouse and both dongle chips were updated from 1.1.1.0 to 1.1.12.0. Each step was acknowledged by the device.

## How it works

Everything was worked out from Sony's public software: the INZONE Hub web app and the Windows INZONE Hub installer. The documents below describe the protocol in our own words, and no Sony code is included.

- [docs/PROTOCOL.md](docs/PROTOCOL.md): USB IDs, the 64-byte vendor HID reports, settings and notifications, and the update feed.
- [docs/FIRMWARE.md](docs/FIRMWARE.md): the `.sfw` and `.sfp` file formats, the bootloader protocol for the mouse and the dongle's radio chip, and the Sonix flow for the dongle's USB chip.

The code is a Swift package with three targets:

| Target | Contents |
| --- | --- |
| `InzoneKit` | Protocol, update feed, firmware formats, HID transport and flasher |
| `InzoneMac` | The menu bar app, Inzone Mac |
| `InzoneCLI` | The `inzone` tool |

Run the tests with `swift test`. To include the real firmware files, set `INZONE_FIRMWARE_DIR` to a folder that holds them.

## Other INZONE devices

Only the Mouse-A has been tested. Other INZONE mice may use the same protocol. If you have one, please open an issue with the output of `inzone devices` and `inzone status`. Don't run `flash` on a device it doesn't recognise; it refuses unless the file and device IDs match.

## License

MIT, see [LICENSE](LICENSE).
