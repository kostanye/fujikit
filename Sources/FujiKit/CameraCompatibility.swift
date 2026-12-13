// Official app compatibility is research evidence, not permission to write camera settings.
// Sources: FUJIFILM's published compatibility charts for its phone app (XApp) and for Tether App backup/restore,
// https://www.fujifilm-x.com/en-us/support/compatibility/software/ (checked 2026-10-13).
import Foundation

public enum CameraCompatibility {
    public struct Model: Codable, Sendable, Equatable {
        public var name: String
        public var listedForXApp: Bool
        public var listedForDesktopBackup: Bool
        public var desktopBackupOnly: Bool
    }

    /// Deliberately independent of firmware/profile detection and every write gate.
    public static let models: [Model] = {
        let phoneApp: Set<String> = ["GFX100 II", "GFX100", "GFX100S II", "GFX100S", "GFX50S II", "GFX 50R", "GFX100RF",
            "X-H2S", "X-H2", "X-Pro3", "X-T5", "X-T4", "X-S20", "X-S10", "X-T50", "X-T30 III", "X-T30 II",
            "X-E5", "X-E4", "X-M5", "X100VI", "X100V"]
        let backupOnly: Set<String> = ["X-T50", "X-T30 II", "X-T30", "X-T20", "X-E5", "X-E4", "X-E3", "X100VI", "X100V", "X100F"]
        let desktopBackup = phoneApp.subtracting(["X-T30 III"]).union(backupOnly).union(["GFX 50S", "X-H1", "X-Pro2", "X-T3", "X-T2"])
        return phoneApp.union(desktopBackup).union(["X-T1"]).sorted().map {
            Model(name: $0, listedForXApp: phoneApp.contains($0), listedForDesktopBackup: desktopBackup.contains($0),
                  desktopBackupOnly: backupOnly.contains($0))
        }
    }()

    /// Formatting aliases only. Never prefix-match (X100V and X100VI must remain distinct).
    public static func modelKey(_ raw: String?) -> String {
        var text = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if text.hasPrefix("FUJIFILM") { text.removeFirst("FUJIFILM".count) }
        return text.filter { !$0.isWhitespace && $0 != "-" }
    }

    public static func model(_ raw: String?) -> Model? {
        let key = modelKey(raw)
        return models.first { modelKey($0.name) == key }
    }

    /// A decoding profile, NOT an accepted-modified-restore record. Matching size alone is insufficient: the firmware
    /// must be one a mapped layout (`FujiSettingsFile.layouts`) was mapped from.
    public static func hasSettingsDecoder(model: String?, firmware: String?) -> Bool {
        guard let firmware = BLESlotWriter.normalizeFirmware(firmware) else { return false }
        return FujiSettingsFile.layouts.contains { modelKey($0.model) == modelKey(model) && $0.firmware.contains(firmware) }
    }

    /// The current app's planner/recipe encoder describes this model only. USB discovery can remain generic,
    /// but another body must not receive X100VI recipes merely because it advertises D18C.
    public static func requireRecipeModel(_ model: String) throws {
        guard modelKey(model) == "X100VI" else {
            let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
            throw CameraError.invalid("FujiKit hasn't verified look loading for \(name.isEmpty ? "this camera" : name) yet. Nothing was written.")
        }
    }

    // MARK: Desktop USB slot writes

    /// Firmware with verified USB slot writes, per model key (`modelKey`). Adding a firmware here is a reviewed change
    /// after a native `fuji qualify-usb` record (docs/COMPATIBILITY.md), never automatic.
    public static let usbVerifiedFirmware: [String: Set<String>] = ["X100VI": ["1.10", "1.31"], "X-E5": ["1.12"],
        // GFX100S 2.13: slot block read, C6 written with `fuji set` and read back clean, other slots unchanged
        // (2026-12-13, owner's camera). D18C is not listed in GetDeviceInfo; FujiCamera.connect probes it.
        "GFX100S": ["2.13"]]

    /// The verified firmware for a model, matched through `modelKey` on both sides: "X-E5" is keyed as written but
    /// arrives as "FUJIFILM X-E5" or "XE5", so a direct lookup with `modelKey(model)` would never find it.
    public static func verifiedFirmware(model: String?) -> Set<String> {
        let key = modelKey(model)
        return usbVerifiedFirmware.first { modelKey($0.key) == key }?.value ?? []
    }

    /// Bodies `fuji qualify-usb` may run on: the X100VI and the other X-Processor 5 bodies, which share its look
    /// settings. This opens the qualification bar only (backup, test look into C7, readback, exact restore); every
    /// other slot write stays refused until the body's firmware is in `usbVerifiedFirmware`. A body with fewer than
    /// seven slots stops at the backup, before anything is written.
    public static let qualifiableModels: [String] = [
        "X100VI", "X-T5", "X-H2", "X-H2S", "X-S20", "X-T50", "X-E5", "X-M5", "X-T30 III", "GFX100 II", "GFX100S II", "GFX100RF",
    ]

    /// Custom slots a body is known to have (hardware evidence only). For these, a camera that answers for fewer
    /// slots is a fault, never a smaller body. Other bodies are counted as they answer (`FujiCamera.readExistingSlots`).
    public static let knownSlotCounts: [String: Int] = ["X100VI": 7, "X-T5": 7, "X-E5": 7, "GFX100S": 6]

    public static func knownSlotCount(model: String?) -> Int? {
        let key = modelKey(model)
        return knownSlotCounts.first { modelKey($0.key) == key }?.value
    }

    public static func canQualify(model: String?) -> Bool {
        let key = modelKey(model)
        return qualifiableModels.contains { modelKey($0) == key }
    }

    public enum USBWriteStatus: String, Sendable, Equatable {
        /// A verified writer for this exact model and firmware.
        case verified
        /// A body the qualification bar runs on, on firmware without verified writes (X100VI 1.32, X-T5 4.32, …):
        /// reads and backups only, until it is qualified.
        case readOnly = "read_only"
        /// A body the qualification bar doesn't run on yet: reads and backups only.
        case unsupported
    }

    public static func usbWriteStatus(model: String?, firmware: String?) -> USBWriteStatus {
        if let firmware = BLESlotWriter.normalizeFirmware(firmware), verifiedFirmware(model: model).contains(firmware) {
            return .verified
        }
        return canQualify(model: model) ? .readOnly : .unsupported
    }

    /// "firmware 1.31 is not verified for writes; read-only": the same words as `camera usb info`.
    public static func readOnlyNotice(firmware: String?) -> String {
        let shown = BLESlotWriter.normalizeFirmware(firmware) ?? "\"\((firmware ?? "").trimmingCharacters(in: .whitespacesAndNewlines))\""
        return "firmware \(shown) is not verified for writes; read-only"
    }

    /// The gate for every fuji USB slot write. Verified firmware writes as before. Other firmware, and the other
    /// bodies in `qualifiableModels`, are refused unless the caller is the qualification bar (`USBQualification`),
    /// which the user starts explicitly with --qualify-unverified-firmware and which always backs up, writes only C7,
    /// reads back, restores C7 from the backup and compares all seven slots. Any other body is refused outright.
    @discardableResult
    public static func requireUSBWrite(model: String, firmware: String?, qualifying: Bool = false) throws -> USBWriteStatus {
        let status = usbWriteStatus(model: model, firmware: firmware)
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        switch status {
        case .verified:
            return status
        case .unsupported:
            throw CameraError.invalid("FujiKit has no verified slot writes for \(name.isEmpty ? "this camera" : name), and qualify-usb doesn't run on it yet. "
                + "Nothing was written. Reads and backups work: send a read-only report with fuji info --json (docs/COMPATIBILITY.md).")
        case .readOnly:
            guard qualifying else {
                let list = verifiedFirmware(model: model).sorted()
                let verified = list.isEmpty ? "none" : list.joined(separator: ", ")
                throw CameraError.invalid("\(name) \(readOnlyNotice(firmware: firmware)) (writes verified on \(verified)). "
                    + "Nothing was written. To qualify this firmware: fuji qualify-usb \(USBQualification.flag) (docs/COMPATIBILITY.md).")
            }
            return status
        }
    }
}
