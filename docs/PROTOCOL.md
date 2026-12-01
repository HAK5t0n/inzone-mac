# INZONE Mouse-A (MSE-G500) protocol notes

Worked out from how Sony's INZONE Hub apps (web and Windows) talk to the mouse, and tested against
the hardware. Internal model name: HDX2991 / YY2991.

## USB IDs

| Device | VID | PID |
| --- | --- | --- |
| Mouse on USB-C cable | 0x054C | 0x0FAE (4014) |
| Wireless dongle | 0x054C | 0x0FAF (4015) |
| Mouse in bootloader | 0x054C | 0x0FB1 (4017) |
| Dongle in bootloader | 0x054C | 0x0FB2 (4018) |

## Reports

Vendor HID collection (usage page >= 0xFF00), one 64-byte output and input report, no report ID.

```
[0] command   0xA0 get, 0x20 set, 0x99 notification (device -> host)
[1] index
[2] packet    high nibble: profile 1-4, low nibble: sub-packet number
[3] length    of data
[4...] data
```

A SET is answered with the same command/index and data `[status lo, status hi, error]`.
Status 0xACEC (`EC AC`) is OK, 0xFAEC (`EC FA`) is rejected; error is 0 command, 1 key, 2 index,
3 length, 4 data, 10 send again.

### GET (0xA0)

| Index | Name | Reply data |
| --- | --- | --- |
| 0x00 | deviceInformation | `pid(2) vid(2) mouseFw(4) usbDongleFw(4) rfDongleFw(4) currentProfile(1) colorSku(1)`. Versions are little-endian, and the Windows hub prints each byte in hex (`00 12 01 01` = 1.1.12.0, read from a mouse after the update). A version of all zeros means that part isn't reachable. |
| 0x01 | profileEnable | bitmask of enabled profiles |
| 0x02 | profileName | packet high nibble = profile |
| 0x03 | wirelessMouseStatus | `[0] rf: 0xCC connected, 0xDD disconnected` |
| 0x04 | currentBatteryInfo | `[0] 0 low, 1 moderate, 2 good, 3 high` |
| 0x05 | profileFunction | packet high nibble = profile; 10 bytes, see below |
| 0x06-0x08 | button redefinitions, types, defaults | |
| 0x09 | chargeStatus | `[0] 1 charging` |

### Profile function (10 bytes)

```
[0] reportRate   0 500 Hz, 1 1000, 2 2000, 3 4000, 4 8000
[1] angleSnap    0/1
[2] liftOff      0 0.7 mm, 1 1 mm, 2 2 mm
[3..4] dpi       little-endian, dpi / 50 - 1   (100-30000 in steps of 50)
[5] motionSync   0/1
[6] led alpha    brightness 0-100
[7..9] led RGB   the colour the mouse flashes when switching to this profile
```

### SET (0x20)

| Index | Name | Data |
| --- | --- | --- |
| 0x00 | profileNumber | switch active profile |
| 0x01 | profileEnable | |
| 0x02 | profileName | |
| 0x03 | lodLevel | 1 byte |
| 0x04 | donglePairing | |
| 0x05 | ledLighting | alpha, R, G, B |
| 0x06 | sensorSnap | 1 byte |
| 0x07 | dpiLevel | 2 bytes, dpi / 50 - 1 |
| 0x08 | motionSync | 1 byte |
| 0x09 | buttons | |
| 0x10 | reportRate | 1 byte |
| 0x50 | saveToProfile | sub-packet 0: the 10-byte profile function; 1: button types (5); 2: key redefinitions (15) |
| 0x62 | resetToDefault | Windows hub only |
| 0x6E | firmwareUpdate | named in the web hub, never sent by it |

Both hubs apply a change with its SET index for a live preview, then store it with `saveToProfile`.
GET 0x05 reflects only saved values; a live SET alone leaves it unchanged.

Tested on 2026-12-01 over the dongle with firmware 1.1.1.0. The device acknowledged each of these with `EC AC`:
- DPI (0x07), report rate (0x10) and saveToProfile (0x50); read-back showed the new values.
- ledLighting (0x05) with packet `profile << 4` and data `alpha R G B`. The reply carries packet 0x00.
- profileNumber (0x00) with packet 0x00 and data `[profile]`.
GET 0x05 with packet 0x00 is rejected with `EC FA 04`; the profile must be in the high nibble.

### Notifications (0x99)

| Index | Meaning |
| --- | --- |
| 0x00 | current profile number |
| 0x01 | wireless status (0 = link lost) |
| 0x02 | charge status |
| 0x03 | battery level |

## What the mouse does not have

Neither hub has a vibration, haptic or rumble command, and Sony's spec sheets list no motor.
The only output the host can drive is the per-profile RGB LED.

## Firmware updates

Sony publishes firmware only through the Windows INZONE Hub. The hub polls an encrypted feed:

```
https://info.update.sony.net/HP002/MDRID299100/info/info.xml   mouse  (.sfw)
https://info.update.sony.net/HP002/MDRID299400/info/info.xml   dongle (.sfp)
```

The file is a text header (`eaid:ENC0003`, `daid:HAS0003`, `digest:<sha1>`), a blank line, then an
AES-128-ECB body, followed by a SHA-1 digest check. `Sources/InzoneKit/FirmwareUpdates.swift`
decrypts and verifies it. The decrypted XML lists the firmware URL, size, SHA-1 and the version range it
applies to. As of 2026-11-30 both parts are at 1.1.12.0 (applies to 1.1.1.0 up to, not including, 1.1.12.0):

```
https://info.update.sony.net/HP002/MDRID299100/contents/0001/sony_mouse_01011200_20260130.sfw   274961 B
https://info.update.sony.net/HP002/MDRID299400/contents/0001/sony_dongle_01011200_20260130.sfp  214448 B
```

File formats and the transfer protocol are in [FIRMWARE.md](FIRMWARE.md).
