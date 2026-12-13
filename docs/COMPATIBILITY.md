# Camera Compatibility & Qualification

FujiKit refuses to guess wire encodings on untested camera bodies or firmware. Read-only inspection works broadly; slot writes require an explicit, hardware-verified profile in [`CameraCompatibility.swift`](../Sources/FujiKit/CameraCompatibility.swift).

## Current Support Matrix

| Model | Firmware | USB Read & Backup | USB Slot Write (`C1`–`C7`) | BLE Backup | Wi-Fi Photo Import | BLE Modified Write |
| --- | --- | --- | --- | --- | --- | --- |
| **X100VI** | `1.10` | Verified | **Verified** | Verified (basic profile) | Verified (full-size JPEG `--last`) | Lab-only (`--lab-single-slot-trial`) |
| **X100VI** | `1.31` | Verified | **Verified** (2026-12-02) | Secure pairing implemented (needs HW check) | Hidden-SSID WPA2 implemented (needs HW check) | Blocked |
| **X100VI** | `1.30`, `1.32` and later | Read-only | Qualify via `fuji qualify-usb` | Secure pairing implemented (needs HW check) | Hidden-SSID WPA2 implemented (needs HW check) | Blocked |
| **X-E5** | `1.12` | Verified | **Verified** (2026-12-03, owner's camera, [#14](https://github.com/maam00/fujikit/issues/14)) | Untested | **Verified** (secure BLE wake + hidden-SSID WPA2 + full-size JPEG `--last`, [#21](https://github.com/maam00/fujikit/issues/21)) | Blocked |
| **X-E5** | Other firmware | Read-only | Qualify via `fuji qualify-usb` | Untested | Untested | Blocked |
| **GFX100S** | `2.13` | Verified (D18C probed: not listed in GetDeviceInfo, answers) | **Verified** (2026-12-13, owner's camera, `fuji qualify-usb` on C6 with the restart check; six slots C1–C6) | Untested | Untested | Blocked |
| **X-T5** | `4.32` | Read-only | Qualify via `fuji qualify-usb`. Community-reported: the same test passed in a third-party port (see below) | Untested | Untested | Blocked |
| **X-H2, X-H2S, X-S20, X-T50, X-M5, X-T30 III, GFX100 II, GFX100S II, GFX100RF** | Any | Read-only | Qualify via `fuji qualify-usb` | Untested | Untested | Blocked |
| **Older bodies (X-Trans IV and earlier)** | Any | Read-only (`fuji info`, `fuji settings-probe`) | Blocked | Untested | Untested | Blocked |

### Verified USB Value Coverage (X100VI 1.10)

- **Film simulations:** All 20 native X100VI simulations written to slots and read back clean (Provia through Reala Ace).
- **White balance:** Auto, Daylight, and Kelvin verified on hardware; remaining presets use cited PTP codes and strict readback.
- **Hardware session 2026-12-02 (`fuji` 0.2.2 and the fixes after it):** `qualify-usb --full` with the restart check passed; all 20 film simulations, all 9 white balances including Kelvin, 5 grain and 6 chrome values were written into `C7` and read back. A slot with D-Range Priority on Weak was restored exactly. Restore now also puts back two values a slot keeps out of sight: the black-and-white tint (`D193`/`D194`) of a slot on a colour simulation, and the Kelvin number (`D19C`) of a slot on another white balance. The camera refuses both directly, so restore selects Acros, or the Kelvin white balance, for that one write and returns to the saved setting.
- **Firmware 1.31 (2026-12-02, same camera after the update):** the seven slots read back identical to the backup taken on 1.10. `qualify-usb --full` with the restart check passed with the same 40 values, and restore needed the same Acros and Kelvin steps for the two hidden values.
- **A slot with no name (2026-12-02, [#14](https://github.com/maam00/fujikit/issues/14)):** the camera reports an unnamed slot's name as one null character (`01 00 00`), not as text. Up to 0.2.3 FujiKit read that as a different name after a restore, so `qualify-usb` and `fuji restore` reported a failure on a slot they had put back exactly. First reported from an X-E5 on firmware 1.12, reproduced on this X100VI on 1.31, fixed in 0.2.4. Records now also carry the `fuji` version that made them.
- **Tones & effects:** DR100/200/400, Highlight/Shadow (including half-steps), Color, Sharpness, Clarity, Grain (with `1 → 6/7` readback equivalence), Color Chrome, Color Chrome FX Blue, and High ISO NR `-4` verified on hardware.

### Verified USB Value Coverage (GFX100S 2.13)

Owner's camera, 2026-12-12/13, a patched `fuji` built from `becd893`. GetDeviceInfo lists 168 properties and none of
`D18C`–`D1A5`; `GetDevicePropValue(D18C)` answers anyway, so `FujiCamera.connect` now probes it before refusing. The slot
block decodes with the X100VI tables (film simulations, Auto/Daylight/Custom 1/Auto White/Auto Ambience white balance,
half-step tones, NR `0x8000`, DR Auto read as `0xFFFF`). `D18C = 7` answers DevicePropNotSupported: six slots.
`SetDevicePropValue(D18C)` often answers DeviceBusy (0x2019) for a few seconds after connect; `writeProp` retries it
(400 ms, up to 20 times). `fuji set --slot 6` wrote Classic Chrome, grain Weak Small, Color Chrome Strong, FX Blue Weak,
WB Auto R+2 B−4, H −1, S −1, Color +2, Sharpness −2, NR −4, Clarity 0: 16/16 written and read back identical, nothing
else in C6 moved, C1–C5 equal the backup. `fuji qualify-usb` with the restart check then passed on C6 (the last slot):
write, readback, exact restore and restart persistence ([record](../records/verified/GFX100S-2.13.json)). Not run: `--full`,
DR Auto writes, Kelvin, monochrome toning, the `.dat` layout (`settings-probe`: not mapped).

### Verified USB Value Coverage (X-E5 1.12)

The first body verified by someone other than the maintainer, on their own camera ([#14](https://github.com/maam00/fujikit/issues/14), 2026-12-03, `fuji` 0.2.4 on macOS 27.2). `qualify-usb --full` with the restart check passed: the test look went into `C7`, read back, survived a power cycle, and all seven slots matched the backup byte for byte after restore. All 20 film simulations, all 9 white balances including Kelvin 5600, 5 grain and 6 chrome values were written into `C7` and read back. Their `C7` had no name, which is what found the 0.2.3 restore bug above.

Wi-Fi photo import was also verified on an X-E5 on 1.12 ([#21](https://github.com/maam00/fujikit/issues/21), 2026-12-06): secure BLE wake, hidden-SSID 20-character WPA2 join, and full-size JPEG download via `GetObjectInfo` fallback (`--last 10`, fixed in [#22](https://github.com/maam00/fujikit/pull/22)). Fujifilm's Wi-Fi gallery mode serves JPEGs only; `fuji import-usb` is used for `.RAF` files (also confirmed working on X-E5 1.12 in [#21](https://github.com/maam00/fujikit/issues/21)).

Not covered on the X-E5: any other firmware, and BLE settings backup/restore.

### Community reports (not verified by FujiKit)

| Model | Firmware | Report | What it covers | What it doesn't |
| --- | --- | --- | --- | --- |
| **X-T5** | `4.32` | [#6](https://github.com/maam00/fujikit/issues/6), 2026-12-02 | The `C7` test look: write, readback, exact restore and restart persistence all passed. Run with a TypeScript port of `qualify-usb` in a FilmKit fork, over WebUSB on Linux. We compared that port with FujiKit against the same simulated camera in nine scenarios: it sends the same commands in the same order. | FujiKit's own code on a real X-T5, the macOS connection FujiKit uses, any value other than the test look. X-T5 slot writes stay blocked until a native `fuji qualify-usb` record. |

---

## How to Qualify New Firmware or a New Body

> `fuji qualify-usb` runs on the X100VI and the other X-Processor 5 bodies in the table above. Passing it doesn't switch on other slot writes: it produces the record we review before adding a firmware to the verified list. On any other body it refuses before reading or writing anything; send a read-only `fuji info --json` report in an Add Camera issue instead.
>
> A body with fewer than seven custom slots stops at the backup, before anything is written. Tell us in an Add Camera issue if yours does.

Qualification tests **only the last custom slot** (`C7` on most bodies; a body with fewer slots uses its last one). It takes a full backup of every slot first, writes a harmless test look, verifies every property on readback, checks that the other slots did not move, restores your original slot, and verifies restart persistence across a power cycle.

### Step 1: Prepare your camera

1. Set **MENU → NETWORK/USB SETTING → CONNECTION MODE → USB RAW CONV./BACKUP RESTORE**.
2. Set drive mode to **Single Shot** (Clarity writes can be refused in burst/bracketing modes).
3. Connect the camera to your Mac with a USB-C **data** cable.

### Step 2: Run the qualification bar

```sh
# 1. Run write, readback, protected-slot check, and restore on C7.
#    --full also writes and reads back every film simulation, white balance,
#    grain and chrome value in that slot (about a minute more). Leave it off for the short test.
fuji qualify-usb --qualify-unverified-firmware --full \
  --backup c7-backup.json \
  --out qualify-record.json

# 2. Power the camera OFF for 5 seconds, then back ON and reconnect

# 3. Verify persistence across restart
fuji qualify-usb --restart-check \
  --record qualify-record.json \
  --backup c7-backup.json \
  --qualify-unverified-firmware
```

### Step 3: Submit a Camera Profile PR / Issue

- **Never** upload raw `.dat` backup files or serial numbers (`.dat` files contain body identifiers and paired Wi-Fi credentials).
- Open an **[Add Camera](https://github.com/maam00/fujikit/issues/new?template=add_camera.yml)** issue with your `qualify-record.json` (which holds no serial). A maintainer reviews it and adds the firmware to `CameraCompatibility.usbVerifiedFirmware`.
- A record from another tool (a port, a fork) is welcome too: say which tool and host you used. It is listed under "Community reports" rather than as verified.
- Accepted records are kept in [`records/`](../records/), and a test keeps the verified list in the code equal to them.

`--full` covers Kelvin white balance when the camera reports the test slot's Kelvin number, as the X100VI does under every white balance, so the number can be put back afterwards. On a body that doesn't report it, Kelvin is covered only when the slot is already on a Kelvin white balance, and the record says when it was skipped.

---

## Not on a Mac?

FujiKit's `fuji` CLI runs on macOS only. Linux, Windows and ChromeOS owners have one route today, and it is not ours:

- **[FilmKit Studio (stefanovazzocell's fork of FilmKit)](https://github.com/stefanovazzocell/filmkit)** runs in Chrome over WebUSB and includes a port of `qualify-usb`. We ran that port (commit `25005b7`) against the [conformance trace](../conformance/): it sends the same commands in the same order as FujiKit in every core scenario. We have not reviewed later versions, it is a separate project by a different author, and it does not have FujiKit's model gate, so it will run on any body.
- A record made with it is welcome in an Add Camera issue. It is listed under "Community reports". It does not make a firmware verified here, because it did not exercise FujiKit's own code or the macOS connection FujiKit uses.

Writing your own port? [`conformance/`](../conformance/) has every command FujiKit sends, a description of the simulated camera, and a runner you can adapt.
