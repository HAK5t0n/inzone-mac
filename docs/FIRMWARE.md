# INZONE Mouse-A firmware updates

How the mouse and its dongle are updated, as implemented in `Sources/InzoneKit` and used by `inzone flash`.
Report offsets below are positions in the 64-byte payload, without a report ID.

## Getting the files

Sony publishes firmware through its update feed (see [PROTOCOL.md](PROTOCOL.md)). Each `Distribution ID="FW"` element lists the file's `URI`, `Size` and SHA-1 (`MAC`). `inzone flash` downloads the file and checks both before using it.

## Overview

| Target | File | Chip | Transport |
| --- | --- | --- | --- |
| Mouse | `.sfw` | nRF52 with USB, app image at 0x39000 | USB cable only. Starts as 054C:0FAE, re-enumerates as 054C:0FB1. Output/input reports ("A1 protocol"). |
| Dongle radio | `.sfp` part 1 | Nordic without USB, app image at 0x5000 | Through the dongle's USB chip on 054C:0FAF. Same A1 protocol. No re-enumeration. |
| Dongle USB chip | `.sfp` part 2, chip "SN34F280" | Sonix Cortex-M0, image at 0x0 plus a code option at 0x7DFFC | 054C:0FAF, or 054C:0FB2 when it's in its bootloader. Feature reports, using the same commands as [SonixQMK sonix-flasher](https://github.com/SonixQMK/sonix-flasher/blob/master/src/main/python/main.py). |

The host sends plain flash bytes; the device decrypts nothing.

Integrity checks:

- a CRC-16/CCITT-FALSE over each file
- the line checksums of the Intel HEX payload
- a CRC-16 over the transferred image, which the device echoes back (A1 protocol only)

There are no signatures. `inzone` also checks the vendor and product IDs in each file, and that each image starts with a plausible ARM vector table. For the Sonix image it also checks the code option.

## File formats

### `.sfw`

| Offset | Size | Field | Mouse 1.1.12.0 |
| --- | --- | --- | --- |
| 0x000 | 3 | `"SFW"` | |
| 0x003 | 1 | format version | 02 |
| 0x004 | u16 LE | CRC-16/CCITT-FALSE (init 0xFFFF, poly 0x1021) of bytes [6, end) | 0x3B3A |
| 0x006 | 250 | random bytes, used as the XOR key | |
| 0x100 | u16, u16 | normal VID / PID | 054C / 0FAE |
| 0x104 | u32 LE | firmware version, two decimal digits per byte | 0x01011200 = 1.1.12.0 |
| 0x108 | u16, u16 | bootloader VID / PID (0000 / 0000 for the dongle radio) | 054C / 0FB1 |
| 0x10C | 6 | unknown | |
| 0x112 | u8 | 2 = Sonix flow, anything else = A1 protocol; also selects the XOR variant | 01 |
| 0x113 | UTF-16LE[32] | chip name, NUL-terminated | "" |
| 0x153 | rest | scrambled Intel HEX text, CRLF line endings | |

Descrambling, for payload index `i` starting at 0:

```
type 2:  p[i] ^= file[0x18 + i % 0xCA] ^ 0x57
other:   p[i] ^= file[0x06 + i % 0xFA] ^ 0x26
```

The HEX payload uses record types 00, 04 and 05, and ends with 01. `inzone` rejects any line with a bad checksum.

### `.sfp`

| Offset | Field |
| --- | --- |
| 0x00 | `"#SFP"` |
| 0x04 | u32 length of part 1 (radio `.sfw`) |
| 0x08 | u32 length of part 2 (USB-chip `.sfw`) |
| 0x0D | 1 = body encrypted |
| 0x10 | body |

The body is AES-128-CBC with PKCS#7 padding; `SFPFile` in `FirmwareFile.swift` decrypts it. The plaintext is part 1 followed by part 2.

### Decoded 1.1.12.0 images

| Image | Initial SP | Reset vector | Range |
| --- | --- | --- | --- |
| Mouse | 0x2000C728 | 0x000394C5 | 0x39000–0x50D4C |
| Dongle radio | 0x20002258 | 0x5235 | 0x5000–0xDE4C |
| Dongle USB chip | 0x20002268 | 0x201 | 0x0–0x9A60, plus `55 55 AA AA` at 0x7DFFC |

## A1 protocol (mouse and dongle radio)

Every report is 64 bytes. Each command gets exactly one reply.

### HID interfaces

| Device | VID:PID | Collection | Reports |
| --- | --- | --- | --- |
| Mouse, normal | 054C:0FAE | FF00 / 0001 | 64-byte input and output, no report IDs |
| Mouse, bootloader | 054C:0FB1 | FF13 / 0001 | 64-byte input and output, no report IDs |
| Dongle, normal | 054C:0FAF | FF90 / FF00 | 64-byte input, output and feature, no report IDs |
| Dongle, bootloader | 054C:0FB2 | | not seen yet |

The normal commands from `PROTOCOL.md`, the A1 flow and the Sonix flow all use the same vendor collection. On macOS one IOHIDDevice is a whole USB interface, so `HIDLink` picks the collection by usage page and takes report IDs and sizes from that collection only.

### Reports

| Step | Payload (hex, rest zero) | Reply |
| --- | --- | --- |
| software control on | `AF EA 5A A5` | `AF EA .. .. EC AC`. Drain stale input for 300 ms first. |
| software control off | `AF DA 5A A5` | `AF DA .. .. EC AC` |
| enter bootloader | `A1 00 4B B4 94 10 98 27 24 10 00 01` | Mouse: none, it re-enumerates. Dongle radio: the report echoed back; wait 100 ms. |
| block set | `A1 03 06 00 01 03 02 01 nL nH` (n = number of 60-byte blocks) | `[4..5] == EC AC`, then wait 200 ms. Allow several seconds. |
| block write | `A1 04 iL iH` + 60 data bytes (i from 0) | `[4..5] == EC AC` |
| checksum | `A1 07 02 00 cL cH` | `[4..5] == EC AC` and `[6..7]` echoes `cL cH` |
| reset | `A1 02 69 96 77 66 22 33 88 99 DD CC` | `[4..5] == EC AC` |

There are no flash addresses and no separate erase command; the bootloader knows the app base address. Copy the constant bytes exactly; their meaning is unknown.

While software control is on, normal GET requests go unanswered. On the dongle the mouse's radio link drops, and it stays down after software control is switched off until the mouse is moved again.

### Image build

```
records = HEX data records, in file order
size    = round_up(last.addr + last.len - first.addr, 60)
image   = size bytes of 0xFF; copy the records one after another in file order
crc     = CRC-16/CCITT-FALSE over the padded image
```

The 1.1.12.0 images are contiguous, so copying in file order and placing by address give the same bytes. `inzone` refuses an image with gaps.

| Image | Size | Blocks | CRC |
| --- | --- | --- | --- |
| Mouse 1.1.12.0 | 97,620 bytes | 1627 | 0x872D |
| Dongle radio 1.1.12.0 | 36,480 bytes | 608 | 0x9319 |

### Sequence

```
open the normal device; if only the bootloader is present, skip entering it (recovery)
software control on (must be acknowledged; nothing has changed yet)   else 0x100F
mouse:  enter bootloader, close, wait for 054C:0FB1 (up to ~20-30 s), open it, software control on
dongle: enter bootloader, read the echo, wait 100 ms, keep the handle   else 0x100D
software control on
block set                                else 0x100C
block writes                             else 0x100B
checksum                                 else 0x100A
reset                                    else 0x1009
dongle radio only: software control off (also after a failure)
```

The update counts as successful when the checksum echo matches and the reset is acknowledged.

## Sonix flow (dongle USB chip)

Feature reports on the dongle's FF90 collection, or on 054C:0FB2 when only the bootloader is present.

| # | Call | Payload | sonix-flasher name |
| --- | --- | --- | --- |
| 1 | Set | `AA 55 A5 5A FF 00 33 CC` | reboot to bootloader (eVision) |
| 2 | Set | `01 AA 55 00` | CMD_INIT |
| 3 | Get | | INIT echo |
| 4 | Set | `02 AA 55 00` | |
| 5 | Set | `03 AA 55 00 FF FF` | |
| 6 | Set | `04 AA 55 00 00000000 nL nH 00 00` | probably erase |
| 7 | Get | | |
| 8 | Set | `05 AA 55 00 00000000 nL nH 00 00` | CMD_PREPARE |
| 9 | Get | | |
| 10 | Set × n | 64 raw image bytes | |
| 11 | Get | | |
| 12 | Set | `07 AA 55 00` | CMD_REBOOT |

The Sonix image differs from the A1 image:

- It is zero-filled, with records placed by address.
- Its size is the span from the first to the last record, not rounded. n is that size divided by 64, rounded down; a trailing partial report is never sent.
- Because of the code option at 0x7DFFC, the image is 516,096 bytes, which is 8064 reports, almost all of them zeros.

If a step fails, `inzone` stops and still sends `07 AA 55` (reboot). If the chip was already erased, it comes back as 054C:0FB2, and running the update again writes it.

## Safety

- **The mouse is updated over the USB cable only**, the same as with Sony's hub.
- **Recovery:** if a part is stuck in its bootloader (0FB1 or 0FB2 present, or the dongle reports radio firmware 0.0.0.0), run the same update again. Sony's Windows hub offers the same recovery.
- **Nothing in the protocol stops a downgrade.** `inzone` refuses to install the same or an older version unless given `--force`.

## First real run (2026-12-01, macOS, `inzone flash`)

The mouse and both dongle chips went from 1.1.1.0 to 1.1.12.0.

**Mouse**

- The bootloader 054C:0FB1 is one FF13/0001 collection with 64-byte input and output reports and no report IDs.
- Every reply echoes the command and sub-command in [0..1] and has `EC AC` at [4..5]:
  - software control on: `AF EA 02 00 EC AC`
  - block set: `A1 03 02 00 EC AC`
  - checksum: `A1 07 04 00 EC AC 2D 87`
  - reset: `A1 02 02 00 EC AC`
- 1627 blocks took 6.9 s.

**Dongle radio**

- No re-enumeration.
- Enter-bootloader is echoed back unchanged.
- 608 blocks took 1.9 s.
- The checksum reply was `A1 07 02 00 EC AC 19 93`.

**Dongle USB chip**

- The dongle did not re-enumerate after `AA 55 A5 5A FF 00 33 CC`.
- GetFeature replies echo the command and add status `FA FA FA FA`:
  - init: `01 AA 55 00 FA FA FA FA 20 08 00 00 FF FF FF FF`
  - the status after the data carries `BF 02 00 00`
- 8064 reports took 5.5 s, then the `07` reboot.

The device sends its firmware version bytes as hex digits: `00 12 01 01` is 1.1.12.0.

## Open questions

1. The descriptor of 054C:0FB2 (the dongle's USB-chip bootloader); it hasn't been seen.
2. The meaning of `.sfw` bytes 0x10C–0x111, and of the constant bytes in the enter-bootloader, block-set and reset reports.
