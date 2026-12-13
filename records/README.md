# Hardware records

The evidence behind the compatibility table. Each file holds outcomes only: no serial number, no slot contents, no backup.

| Folder | What is in it | What it allows |
| --- | --- | --- |
| [`verified/`](verified/) | One record per model and firmware in `CameraCompatibility.usbVerifiedFirmware`, from a supervised run on the real camera with this project's own code, by the maintainer or the camera's owner. | USB slot writes on exactly that model and firmware. |
| [`community/`](community/) | Records people sent in that were not made with the `fuji` CLI, for example a port or a fork. | Nothing. They are listed in [`docs/COMPATIBILITY.md`](../docs/COMPATIBILITY.md) as reports. |

A test (`RecordsTests`) keeps the two in step: every verified firmware has a record here with all four checks passed, there is no record in `verified/` without a matching entry in the code, and no record in either folder carries a serial number.

## Records

| Record | Source |
| --- | --- |
| [`verified/X100VI-1.10.json`](verified/X100VI-1.10.json) | Maintainer's camera, 2026-12-02, `fuji qualify-usb --full` 0.2.2 with the restart check. It replaces the 2026-10-15 record, which predated `qualify-usb`. |
| [`verified/X100VI-1.31.json`](verified/X100VI-1.31.json) | The same camera after updating to 1.31, 2026-12-02, `fuji qualify-usb --full` with the restart check. |
| [`verified/X-E5-1.12.json`](verified/X-E5-1.12.json) | [Issue #14](https://github.com/maam00/fujikit/issues/14), 2026-12-03, by the camera's owner, `fuji qualify-usb --full` 0.2.4 on macOS with the restart check. Copied as posted. |
| [`verified/GFX100S-2.13.json`](verified/GFX100S-2.13.json) | Owner's camera, 2026-12-13, `fuji qualify-usb` with the restart check, without `--full`, on C6. Made with 0.2.6 plus the change that added this body, which already listed 2.13 as verified (hence `verified_before_run`); the released 0.2.6 refuses the GFX100S at connect. |
| [`community/X-T5-4.32.json`](community/X-T5-4.32.json) | [Issue #6](https://github.com/maam00/fujikit/issues/6), 2026-12-02, by its author, with a TypeScript port of `qualify-usb` over WebUSB on Linux. Copied as posted. |

## Sending one

Run `fuji qualify-usb` as described in [`docs/COMPATIBILITY.md`](../docs/COMPATIBILITY.md) and post the record in an [Add Camera](https://github.com/maam00/fujikit/issues/new?template=add_camera.yml) issue. Never post the backup file: it holds your camera's serial number.
