// fuji: bench tool for the X100VI on a Mac, using the same FujiKit library the iPhone app ships.
// USB goes through ImageCaptureCore (ptpcamerad), so there is no `killall ptpcamerad` dance like the libusb tools.
//
//   fuji info                      model, firmware, USB mode, whether slot editing is available
//   fuji show                      print what's in C1–C7, with each slot's stored image quality
//   fuji backup [file]             save C1–C7 (same JSON as `npm run cam backup`) — do this before any write
//   fuji write-test [--slot 7] [--recipe look.json]
//                                        back up C1–C7, then write one harmless test look into C7 and read it back
//   fuji set --slot N key=value …  back up C1–C7, change only those settings of one slot, read back (SetCommands.swift)
//   fuji restore <file> [--slot N] put a slot backup back (all slots in the file, or just N)
//   fuji settings-get [file]       download the whole-camera settings file (FUJIFILMX-BACKUP, ~33 KB)
//   fuji settings-put <file> --i-understand-this-overwrites-every-setting   (--dry-run: show what it would send)
//   fuji rename --slot 7 --name "TEST C7"   change ONLY a slot's name (for checksum experiments)
//   fuji check <expected.json>     read C1–C7 and compare with the props in a slots JSON (e.g. apply-plan --expected)
//   fuji map-codes --slot N [--dry-run]   map unconfirmed settings-file codes through one slot, put it back (MapCodesCommands.swift)
//   fuji ble-scan [--seconds 15]   list Fujifilm bodies advertising over Bluetooth
//   fuji ble-backup [--pair] [--name "Dial In"] [file]
//                                        download the settings file over Bluetooth
//   fuji ble-restore <file> --i-understand-this-is-experimental [--profile p.json] [--no-verify-after]
//                                        EXPERIMENTAL: upload a settings file over Bluetooth (profile from a capture)
//   fuji props --read [--all | --codes D001,…] [--json [file]]   READ-ONLY live-state probe (LiveCommands.swift)
//   fuji look-live <recipe.json> [--only …] [--snapshot f] [--dry-run]   apply a look to the live state, C1–C7 untouched
//   fuji look-restore <snapshot.json> [--dry-run]                         undo look-live
//   fuji develop <folder|RAFs> --recipe a.json [--recipe b.json …] --out dir   batch in-camera RAW development (DevelopCommands.swift)
//   fuji shoot [--dest dir]        take one frame over USB (tether mode) and save its files (ShootCommands.swift)
//   fuji settings-patch <in.dat> --out <out.dat> --slot N --name "X"      OFFLINE settings-file edit + checksum
//   fuji settings-probe <file.dat> [more.dat …] [--json]   OFFLINE, read-only: structure of any settings file
//   fuji settings-diff <before.dat> <after.dat> [--json]   OFFLINE, read-only: every changed byte, named from the candidate map
//   fuji settings-map <file.dat> [--json]                  OFFLINE, read-only: C1–C7 decoded through the candidate map
//   fuji settings-check-photos <folder> --settings <file.dat> [--json]   OFFLINE, read-only: what the photos say about the slots
//   fuji settings-session [--round N] [<before.dat> <after.dat>]         OFFLINE: the confirmation session, and its check
//   fuji qualify-usb --qualify-unverified-firmware          the full USB write bar on C7 for new firmware (QualifyCommands.swift)
//   fuji look-counts <folder> [--kept <folder-or-list>] [--json]   OFFLINE, read-only: frames shot (and kept) per film simulation
// Slot writes (write-test, load, set, restore, rename, map-codes) need firmware with verified USB writes
// (CameraCompatibility.usbVerifiedFirmware); other firmware of a known body is read-only until qualified.
// Options: --verbose (log every PTP transaction / BLE step), --timeout <s> (wait for the camera, default 30),
//          --catalog <s> (wait for ImageCaptureCore's catalog, default 15), --backups <dir> (default ./backups)
#if os(macOS)
import CryptoKit
import FujiKit
import Foundation

@MainActor
enum CLI {
    struct Options {
        var command = "help"
        var positional: [String] = []
        var flags: Set<String> = []
        var values: [String: String] = [:]

        init(_ args: [String]) {
            var it = args.makeIterator()
            var first = true
            let valued: Set<String> = [
                "--slot", "--seconds", "--name", "--timeout", "--backups", "--recipe", "--catalog", "--profile", "--only", "--out",
                "--record", "--backup", "--kept", "--settings", "--round",
            ]
            while let a = it.next() {
                if valued.contains(a) {
                    values[a] = it.next() ?? ""
                } else if a.hasPrefix("-") {
                    flags.insert(a == "-v" ? "--verbose" : a)
                } else if first {
                    command = a
                    first = false
                } else {
                    positional.append(a)
                }
            }
        }

        var verbose: Bool { flags.contains("--verbose") }
        var timeout: Duration { .seconds(Int(values["--timeout"] ?? "") ?? 30) }
        var backupsDir: String { values["--backups"] ?? "backups" }
        /// How long to let ImageCaptureCore list the camera after opening the session (default 15 s).
        var catalog: Duration { .seconds(Int(values["--catalog"] ?? "") ?? 15) }
    }

    /// Commands that write to the camera refuse flags they don't know, so a typo or a flag another command takes
    /// (e.g. `load plan.json --dry-run` before load had one) can never turn into a real write.
    static func rejectUnknownFlags(_ o: Options, allowed: Set<String>) throws {
        let common: Set<String> = ["--verbose", "--timeout", "--catalog", "--backups"]
        let unknown = o.flags.subtracting(allowed).subtracting(common)
            .union(Set(o.values.keys).subtracting(allowed).subtracting(common))
        if !unknown.isEmpty {
            throw CameraError.invalid("\(o.command): unknown option(s) \(unknown.sorted().joined(separator: ", ")); nothing was written")
        }
    }

    /// Distinctive but harmless: DR100 (no ISO floor), clarity 0 (no save pause), plain tones you can check in the
    /// camera's menu. Restore with the backup taken just before.
    static let testLook = Recipe(
        name: "DialIn Test", filmSim: .classicChrome, grain: .weakSmall, colorChrome: .weak, colorChromeFxBlue: .off,
        whiteBalance: .daylight, kelvin: 0, wbShiftR: 2, wbShiftB: -3, dynamicRange: .dr100, highlight: -0.5, shadow: 1,
        color: 1, sharpness: -1, noiseReduction: -2, clarity: 0, why: "fuji write-test")

    static func run(_ args: [String]) async -> Int32 {
        let o = Options(args)
        do {
            switch o.command {
            case "info": try await info(o)
            case "show", "backup": try await showOrBackup(o)
            case "diff": return try await diff(o)
            case "mcp": return await MCPCLI.run()
            case "write-test": try await writeTest(o)
            case "load": try await load(o)
            case "restore": try await restore(o)
            case "settings-get": try await settingsGet(o)
            case "settings-put": try await settingsPut(o)
            case "settings-probe": return try settingsProbe(o)
            case "rename": try await rename(o)
            case _ where SetCLI.commands.contains(o.command): return try await SetCLI.run(args)          // SetCommands.swift
            case "check": return try await check(o) ? 0 : 3
            case "map-codes": try await MapCodesCLI.run(args)                                   // MapCodesCommands.swift
            case "ble-scan": try await bleScan(o)
            case "ble-backup": try await bleBackup(o)
            case "ble-restore": try await bleRestore(o)
            case _ where ImportCLI.commands.contains(o.command): try await ImportCLI.run(args)   // ImportCommands.swift
            case _ where RawConvCLI.commands.contains(o.command): try await RawConvCLI.run(args) // RawConvCommands.swift
            case _ where DevelopCLI.commands.contains(o.command): return try await DevelopCLI.run(args) // DevelopCommands.swift
            case _ where LiveCLI.commands.contains(o.command): try await LiveCLI.run(args)       // LiveCommands.swift
            case _ where ShootCLI.commands.contains(o.command): try await ShootCLI.run(args)     // ShootCommands.swift
            case _ where BLETrialCLI.commands.contains(o.command): return try await BLETrialCLI.run(args) // BLETrialCommands.swift
            case _ where QualifyCLI.commands.contains(o.command): return try await QualifyCLI.run(args)   // QualifyCommands.swift
            case _ where LookCountsCLI.commands.contains(o.command): return try LookCountsCLI.run(args)   // LookCountsCommands.swift
            case _ where SettingsMapCLI.commands.contains(o.command): return try SettingsMapCLI.run(args) // SettingsMapCommands.swift
            case "help", "-h", "--help":
                print(usage)
            default:
                print("unknown command \(o.command)\n\n\(usage)")
                return 2
            }
            return 0
        } catch let e as CameraError {
            print("error: \(e.description)")
        } catch let e as FujiBLEError {
            print("error: \(e.description)")
        } catch {
            print("error: \(error)")
        }
        return 1
    }

    static let usage = """
        fuji <command> [options]
          info [--json]              model, firmware, USB mode, slot editing yes/no
          show [--json]              print C1-C7, each with the image quality it stores (says so when slots differ)
          diff [fileA] [fileB] [--json]
                                     diff C1-C7 across banks, live camera vs. JSON, or two JSON files offline
          backup [file]              save C1-C7 as JSON (default backups/slots-<stamp>.json)
          mcp                        run Model Context Protocol (MCP) stdio server for AI agents
          write-test [--slot 7] [--recipe look.json]
                                     back up C1–C7, write a test look into C7, read it back
          load <plan.json>           back up C1–C7, then write the plan's looks into C1… in one session
          set --slot N key=value [key=value …] [--dry-run] [--rehearse]
                                     back up C1–C7, change only these settings of C<N> (recipe keys, e.g.
                                     white_balance=Auto), read back, print before → after and the undo (set --help)
          restore <file> [--slot N]  put a slot backup back
          settings-get [file]        download the whole-camera settings file (FUJIFILMX-BACKUP)
          settings-put <file> --i-understand-this-overwrites-every-setting   [--dry-run: show, send nothing]
          rename --slot N --name "X"  change only C<N>'s name (prints the undo command)
          check <expected.json>      compare C1–C7 with a slots JSON (exit 3 on any difference)
          map-codes --slot N [--dry-run] [--only film_sim,white_balance,color,noise_reduction] [--out f.json] [--rehearse]
                                     back up, then map the settings-file codes that aren't confirmed yet through C<N>
                                     (USB slot props), put C<N> back and verify (map-codes --help)
          ble-scan [--seconds 15]    list Fujifilm bodies advertising over Bluetooth
          ble-backup [--pair] [--name "Dial In"] [file]
                                     download the settings file over Bluetooth
          ble-restore <file> --i-understand-this-is-experimental [--profile p.json] [--pair] [--no-verify-after]
                                     (the standard Bluetooth restore unless --profile; docs/FUJIFILM-PROTOCOL.md §3.7)
                                     EXPERIMENTAL Bluetooth restore (profile: python -m fuji_ble.restore_profile)
          import-usb | import-wifi | import-folder | import-photos
                                     copy today's photos to ~/Pictures/Dial In (fuji import-usb --help; IMPORT.md)
          rawconv <file.RAF> [--unchanged] [--recipe r.json | --variants v.json] [--out dir]
                                     re-render a RAF in the camera with other looks (D185 only, never C1–C7; rawconv --help)
          develop <folder | file.RAF …> --recipe a.json [--recipe b.json …] --out <dir> [--preview] [--dry-run]
                                     every RAF × every recipe, full-size JPEGs made by the camera; resumable (develop --help)
          props --read [--all | --codes D001,5005] [--json [file]]
                                     READ-ONLY: what the camera advertises and every live prop's value, decoded
          look-live <recipe.json> [--only film_sim,white_balance] [--snapshot f.json] [--dry-run]
                                     apply a look to the CURRENT shooting state (live codes), C1–C7 untouched
          look-restore <snapshot.json> [--dry-run]
                                     undo look-live from its snapshot
          shoot [--dest dir] [--keep-in-camera] [--iso N] [--aperture F] [--shutter S] [--ev E] [--recipe look.json]
                [--show] [--dry-run] [--rehearse]
                                     take one frame over USB (USB TETHER SHOOTING AUTO) and save its RAW and JPEG
          settings-patch <in.dat> --out <out.dat> [--slot N --name "X"] [--set N:key=value] [--allow-hypothesis]
                                     OFFLINE: edit a settings backup, fix its checksum, check the round trip
          settings-patch <in.dat> --out <out.dat> --plan <slot-plan.json> [--allow-inferred] [--allow-hypothesis]
                                     OFFLINE: the same from a whole-slot plan (looks + behaviour fields)
          settings-probe <file.dat> [more.dat …] [--json] [--include-slot-names]
                                     OFFLINE, read-only: size, header, payload, checksum K, and whether seven records
                                     from the end have names at +0x1E5. For files FujiKit hasn't mapped; never patches
          settings-diff <before.dat> <after.dat> [--json] [--include-slot-names]
                                     OFFLINE, read-only: every byte that differs between two settings files, by slot
                                     record or absolute offset, with the candidate label (settings-diff --help)
          settings-map <file.dat> [--json] [--include-slot-names]
                                     OFFLINE, read-only: C1-C7 decoded through the whole candidate map
          settings-check-photos <folder> --settings <file.dat> [--json]
                                     OFFLINE, read-only: what the photos in a folder record against what the settings
                                     file says each slot holds (settings-check-photos --help)
          settings-session [--round N] [<before.dat> <after.dat>] [--json]
                                     OFFLINE: the confirmation session, seven menu changes per download, and the check
                                     of a round's two downloads
          look-counts <folder> [--kept <folder-or-list>] [--json]
                                     OFFLINE, read-only: frames shot per film simulation in a folder of camera files,
                                     overall and per day, and kept/shot with --kept (look-counts --help)
          qualify-usb \(USBQualification.flag) [--recipe look.json] [--backup f.json] [--out record.json]
          qualify-usb --restart-check --record record.json --backup f.json [\(USBQualification.flag)]
                                     the full USB write bar on C7 for firmware without verified writes (qualify-usb --help)
          ble-trial-prepare | ble-trial-write | ble-trial-check | ble-trial-restore
                                     LAB ONLY: one reviewed Bluetooth single-slot write (ble-trial-write --help);
                                     production Bluetooth writes stay disabled
        options: --verbose  --timeout <s>  --catalog <s>  --backups <dir>
        """

    // MARK: USB

    /// Connect, run `body`, always close the session. `quiet` sends the progress lines to stderr (stdout stays data).
    /// `transport` replaces USB (the `--rehearse` fakes).
    static func withCamera<T: Sendable>(_ o: Options, quiet: Bool = false, transport injected: (any PTPTransport)? = nil,
                              _ body: @MainActor (FujiCamera) async throws -> T) async throws -> T {
        let say: @Sendable (String) -> Void
        if quiet {
            say = { line in FileHandle.standardError.write(Data((line + "\n").utf8)) }
        } else {
            say = { line in print(line) }
        }
        let transport: any PTPTransport
        if let injected {
            transport = injected
            say("REHEARSAL: a pretend X100VI in this process; nothing leaves this Mac")
        } else {
            let usb = ImageCaptureTransport(catalogTimeout: o.catalog)
            if o.verbose { usb.trace = { say("  · \($0)") } }
            transport = usb
            say("looking for the camera on USB (up to \(o.timeout))…")
        }
        let cam = FujiCamera(transport: transport, timing: injected == nil ? .camera : .immediate, log: { say("  \($0)") })
        let t0 = ContinuousClock.now
        do {
            try await cam.connect(timeout: o.timeout)
        } catch {
            await cam.disconnect()
            throw error
        }
        say("\(await cam.model) connected in \(ms(since: t0))")
        do {
            let result = try await body(cam)
            await cam.disconnect()
            return result
        } catch {
            await cam.disconnect()
            throw error
        }
    }

    /// Slot writes need firmware with verified USB writes; other firmware of a known body is refused before any read.
    static func requireVerifiedWrites(_ cam: FujiCamera) async throws {
        try CameraCompatibility.requireUSBWrite(model: await cam.model, firmware: await cam.firmware)
    }

    static func info(_ o: Options) async throws {
        let asJSON = o.flags.contains("--json")
        try await withCamera(o, quiet: asJSON) { cam in
            let info = await cam.deviceInfo
            let props = Set(info.properties)
            let slotEditing = await cam.canEditSlots
            let mode = try await cam.usbMode()
            let label = mode.flatMap { [5: "USB TETHER SHOOTING", 6: "USB RAW CONV./BACKUP RESTORE", 8: "webcam"][$0] }
            let block = Array(0xD18C...0xD1A5).map { UInt16($0) }
            let missing = block.filter { !props.contains($0) }

            if asJSON {
                let status: String = switch CameraCompatibility.usbWriteStatus(model: info.model, firmware: info.deviceVersion) {
                case .verified: "verified"
                case .readOnly: "read_only"
                case .unsupported: "unsupported"
                }
                let payload = CameraInfoPayload(
                    manufacturer: info.manufacturer,
                    model: info.model,
                    firmware: info.deviceVersion,
                    serialSuffix: info.serialNumber.isEmpty ? "?" : String(info.serialNumber.suffix(4)),
                    slotEditing: slotEditing,
                    usbWriteStatus: status,
                    usbModeCode: mode,
                    usbModeLabel: label,
                    propertiesCount: props.count,
                    operationsCount: info.operations.count,
                    slotBlockAdvertised: block.count - missing.count,
                    slotBlockTotal: block.count,
                    missingSlotProps: missing.map { String(format: "%04X", $0) }
                )
                printJSON(payload)
                return
            }

            print("manufacturer \(info.manufacturer) · model \(info.model) · firmware \(info.deviceVersion) · serial \(info.serialNumber.isEmpty ? "?" : "…" + info.serialNumber.suffix(4))")
            print("slot editing: \(slotEditing ? "yes" : "no")\(slotEditing && !props.contains(FujiProp.slot) ? " (D18C answers but isn't listed)" : "") · \(props.count) properties · \(info.operations.count) operations")
            switch CameraCompatibility.usbWriteStatus(model: info.model, firmware: info.deviceVersion) {
            case .verified: print("slot writes: verified on this firmware")
            case .readOnly: print("slot writes: \(CameraCompatibility.readOnlyNotice(firmware: info.deviceVersion)) (qualify-usb --help)")
            case .unsupported: print("slot writes: not supported on this body")
            }
            if let mode {
                print("USB mode (D16E): \(mode) = \(label ?? "unknown")")
            } else {
                print("USB mode (D16E): not readable")
            }
            for id in [FujiProp.tetherCondition, FujiProp.compatibilityCode] {
                if let p = try await cam.readProp(id) {
                    let shown = p.stringValue ?? p.bytes.hexString
                    print("\(String(format: "%04X", id)): \(shown)")
                }
            }
            print("slot block D18C–D1A5 advertised: \(block.count - missing.count)/\(block.count)"
                + (missing.isEmpty ? "" : " (missing: \(missing.map { String(format: "%04X", $0) }.joined(separator: " ")))"))
        }
    }

    static func showOrBackup(_ o: Options) async throws {
        let asJSON = o.flags.contains("--json") && o.command == "show"
        let backup = try await withCamera(o, quiet: asJSON) { cam -> SlotBackup in
            let t = ContinuousClock.now
            let b = try await cam.backup()
            if !asJSON { print("read \(b.slots.count) slots in \(ms(since: t))") }
            return b
        }
        if asJSON {
            printJSON(CameraShowPayload(backup))
            return
        }
        for s in backup.slots { print(s.showLine) }
        // Image quality and size are stored per slot and never written by fuji: say so when the slots disagree.
        SlotImageQuality.notes(backup.slots).forEach { print($0) }
        if o.command == "backup" {
            let path = try save(backup, to: o.positional.first, o)
            print("saved \(path)")
        }
    }

    /// Diff C1-C7 across banks on camera, compare live camera vs. a JSON file, or diff two JSON files offline.
    static func diff(_ o: Options) async throws -> Int32 {
        let asJSON = o.flags.contains("--json")
        if o.positional.count >= 2 {
            let fileA = o.positional[0]
            let fileB = o.positional[1]
            let a = try SlotDiff.loadSlotFields(from: Data(contentsOf: URL(fileURLWithPath: fileA)), pathLabel: fileA)
            let b = try SlotDiff.loadSlotFields(from: Data(contentsOf: URL(fileURLWithPath: fileB)), pathLabel: fileB)
            let res = SlotDiff.compare(before: a, after: b, sourceA: fileA, sourceB: fileB)
            if asJSON { printJSON(res) } else { print(res.formattedText()) }
            return res.identical ? 0 : 3
        }
        let backup = try await withCamera(o, quiet: asJSON) { cam -> SlotBackup in
            try await cam.backup()
        }
        let liveFields = backup.slots.map(SlotFields.init(snapshot:))
        if let targetFile = o.positional.first {
            let target = try SlotDiff.loadSlotFields(from: Data(contentsOf: URL(fileURLWithPath: targetFile)), pathLabel: targetFile)
            let res = SlotDiff.compare(before: liveFields, after: target, sourceA: "\(backup.model) (live)", sourceB: targetFile)
            if asJSON { printJSON(res) } else { print(res.formattedText()) }
            return res.identical ? 0 : 3
        }
        let cross = SlotDiff.acrossSlots(liveFields)
        if asJSON { printJSON(cross) } else { print(cross.formattedText()) }
        return 0
    }

    static func printJSON<T: Encodable>(_ value: T) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? enc.encode(value), let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    }

    static func writeTest(_ o: Options) async throws {
        try rejectUnknownFlags(o, allowed: ["--slot", "--recipe", "--name"])
        let slot = Int(o.values["--slot"] ?? "7") ?? 7
        guard (1...7).contains(slot) else { throw CameraError.invalid("--slot must be 1–7") }
        var look = testLook
        if let file = o.values["--recipe"] {
            look = try JSONDecoder().decode(Recipe.self, from: Data(contentsOf: URL(fileURLWithPath: file)))
        }
        print("test look for C\(slot): \"\(look.slotName)\" — \(look.filmSim.rawValue), \(look.dynamicRange.rawValue), WB \(look.whiteBalance.rawValue) R\(look.wbShiftR) B\(look.wbShiftB), H\(look.highlight) S\(look.shadow) C\(look.color)")
        try await withCamera(o) { cam in
            try await requireVerifiedWrites(cam)
            // 1. Safety net first: every slot, saved before anything changes.
            let t = ContinuousClock.now
            let backup = try await cam.backup()
            guard slot <= backup.slots.count else {
                throw CameraError.invalid("\(backup.model) has \(backup.slots.count) custom slots, no C\(slot) (use --slot \(backup.slots.count)). Nothing was written.")
            }
            let path = try save(backup, to: nil, o)
            print("backed up C1–C\(backup.slots.count) in \(ms(since: t)) → \(path)")
            let before = backup.slots[slot - 1]
            print("before: \(before.line)")
            // 2. Write.
            let plan = SlotEncoder.plan(slot: slot, recipe: look, base: before.rawProps)
            print("plan (\(plan.count) SetDevicePropValue): " + plan.map(\.description).joined(separator: " "))
            let tw = ContinuousClock.now
            let report = try await cam.writeSlot(slot, recipe: look, base: before.rawProps)
            print("wrote in \(ms(since: tw)): " + (report.isClean
                ? "CLEAN, every prop read back identical"
                : "WITH NOTES (\(report.rejected.count) refused, \(report.mismatched.count) didn't stick; see the line above)"))
            // 3. Read back what the camera now holds.
            let after = try await cam.readSlot(slot)
            print("after:  \(after.line)")
            print("""

                Next: unplug, press Q / turn to C\(slot), check the name and values in the menu; power-cycle and check again
                (does it stick? does C\(slot) show as modified/unsaved?).
                Undo: fuji restore \(path) --slot \(slot)
                """)
        }
    }

    /// Write a whole day plan ({"plan":{"looks":[…]}}, a {"looks":[…]} object, or a bare array of recipes) into C1…CN.
    static func load(_ o: Options) async throws {
        try rejectUnknownFlags(o, allowed: ["--dry-run"])
        guard let file = o.positional.first else { throw CameraError.invalid("load needs a plan .json") }
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: file)))
        let lookObjects: [Any]
        if let arr = json as? [Any] { lookObjects = arr }
        else if let obj = json as? [String: Any], let plan = obj["plan"] as? [String: Any], let arr = plan["looks"] as? [Any] { lookObjects = arr }
        else if let obj = json as? [String: Any], let arr = obj["looks"] as? [Any] { lookObjects = arr }
        else { throw CameraError.invalid("no looks found in \(file)") }
        let looks = try lookObjects.prefix(7).map { try JSONDecoder().decode(Recipe.self, from: JSONSerialization.data(withJSONObject: $0)) }
        guard !looks.isEmpty else { throw CameraError.invalid("plan has no looks") }
        for (i, l) in looks.enumerated() {
            print("C\(i + 1) \"\(l.slotName)\" — \(l.filmSim.rawValue), \(l.dynamicRange.rawValue), WB \(l.whiteBalance.rawValue) R\(l.wbShiftR) B\(l.wbShiftB), H\(l.highlight) S\(l.shadow) C\(l.color)")
        }
        if o.flags.contains("--dry-run") {
            print("dry run: would back up C1–C7, then write C1–C\(looks.count). No camera contacted.")
            return
        }
        try await withCamera(o) { cam in
            try await requireVerifiedWrites(cam)
            let t = ContinuousClock.now
            let backup = try await cam.backup()
            guard looks.count <= backup.slots.count else {
                throw CameraError.invalid("plan has \(looks.count) looks but \(backup.model) has \(backup.slots.count) custom slots. Nothing was written.")
            }
            let path = try save(backup, to: nil, o)
            print("backed up C1–C\(backup.slots.count) in \(ms(since: t)) → \(path)")
            let tw = ContinuousClock.now
            var clean = 0
            for (i, look) in looks.enumerated() {
                let slot = i + 1
                let report = try await cam.writeSlot(slot, recipe: look, base: backup.slots[i].rawProps)
                if report.isClean { clean += 1 }
                print("C\(slot) \(report.isClean ? "OK" : "NOTES: " + (report.rejected + report.mismatched).joined(separator: "; "))")
            }
            print("wrote \(looks.count) slots in \(ms(since: tw)) · \(clean)/\(looks.count) clean")
            print("\nUnplug, press Q, turn through C1–C\(looks.count). Undo everything: fuji restore \(path)")
        }
    }

    static func restore(_ o: Options) async throws {
        try rejectUnknownFlags(o, allowed: ["--slot", USBQualification.flag])
        guard let file = o.positional.first else { throw CameraError.invalid("restore needs a backup file") }
        var backup = try SlotBackup.decode(Data(contentsOf: URL(fileURLWithPath: file)))
        if let only = o.values["--slot"].flatMap(Int.init) { backup.slots = backup.slots.filter { $0.slot == only } }
        guard !backup.slots.isEmpty else { throw CameraError.invalid("no matching slots in \(file)") }
        print("restoring \(backup.slots.map { "C\($0.slot)" }.joined(separator: ", ")) from \(file) (\(backup.model), \(backup.at))")
        try await withCamera(o) { cam in
            let info = await cam.deviceInfo
            let status = try CameraCompatibility.requireUSBWrite(model: info.model, firmware: info.deviceVersion,
                                                                 qualifying: o.flags.contains(USBQualification.flag))
            if status == .readOnly {
                // Recovery after a qualification run only: the backup must name this camera and this firmware.
                try backup.requireSameCamera(as: SlotBackup(model: info.model, serial: info.serialNumber, firmware: info.deviceVersion, slots: []))
            }
            let reports = try await cam.restore(backup.slots)
            print(reports.allSatisfy(\.isClean) ? "restored cleanly" : "restored with notes (see above)")
        }
    }

    static func settingsGet(_ o: Options) async throws {
        try await withCamera(o) { cam in
            let t = ContinuousClock.now
            let file = try await cam.getSettingsFile()
            let header = SettingsFileHeader(file)
            let path = o.positional.first ?? "\(o.backupsDir)/settings-\(SlotBackup.fileStamp()).dat"
            try makeParent(path)
            try file.write(to: URL(fileURLWithPath: path))
            let magic = String(decoding: file.prefix(16), as: UTF8.self)
            print("\(file.count) bytes in \(ms(since: t)) · magic \"\(magic)\" · model \"\(header.model)\""
                + (header.magicOK ? " · payload 0x\(String(header.payloadStart, radix: 16))+\(header.payloadLength) (\(header.lengthConsistent ? "consistent" : "INCONSISTENT"))" : ""))
            print("saved \(path)")
        }
    }

    static func settingsPut(_ o: Options) async throws {
        guard let file = o.positional.first else { throw CameraError.invalid("settings-put needs a .dat file") }
        let data = try Data(contentsOf: URL(fileURLWithPath: file))
        let h = SettingsFileHeader(data)
        guard h.magicOK else { throw CameraError.invalid("\(file) is not a FUJIFILMX-BACKUP file") }
        guard h.lengthConsistent else {
            throw CameraError.invalid("\(file): header payload length doesn't match the file size (truncated or not a settings file)")
        }
        print("\(file): \(data.count) bytes · sha256 \(sha256Hex(data).prefix(16))… · \(h.model) serial …\(h.serial.suffix(4)) · v\(h.version)")
        let names = SettingsFileNames.read(data)
        if !names.isEmpty { print("slot names in the file: " + names.enumerated().map { "C\($0.offset + 1) \"\($0.element)\"" }.joined(separator: " · ")) }
        if o.flags.contains("--dry-run") {
            print("DRY RUN: nothing sent. Power-cycle the camera, USB RAW CONV./BACKUP RESTORE, then re-run without --dry-run as the FIRST thing.")
            return
        }
        guard o.flags.contains("--i-understand-this-overwrites-every-setting") else {
            throw CameraError.invalid("This replaces EVERY camera setting. Power-cycle the camera, then re-run with --i-understand-this-overwrites-every-setting")
        }
        try await withCamera(o) { cam in
            let model = await cam.model
            guard model.isEmpty || model == h.model else {
                throw CameraError.invalid("this file is from a \(h.model) but the camera is a \(model)")
            }
            let t = ContinuousClock.now
            try await cam.putSettingsFile(data)
            print("camera accepted the file in \(ms(since: t)). Power-cycle it, then: fuji show (and settings-get to diff).")
        }
    }

    /// Change only one slot's name: two settings files that differ in exactly one known field pin the checksum.
    static func rename(_ o: Options) async throws {
        guard let slot = o.values["--slot"].flatMap(Int.init), (1...7).contains(slot) else { throw CameraError.invalid("rename needs --slot 1–7") }
        guard let name = o.values["--name"] else { throw CameraError.invalid("rename needs --name \"New name\"") }
        if name.count > 14 { print("note: \(name.count) characters; the PTP writer keeps names ≤14 (the camera allows up to 25)") }
        try await withCamera(o) { cam in
            try await requireVerifiedWrites(cam)
            let (old, now) = try await cam.renameSlot(slot, to: name)
            print(now == name ? "C\(slot): \"\(old)\" → \"\(now)\" (read back OK)" : "C\(slot): wrote \"\(name)\" but it reads back \"\(now)\"")
            print("undo: fuji rename --slot \(slot) --name \"\(old)\"")
        }
    }

    /// Compare the camera's C1–C7 with a slots JSON (only the props the JSON lists; grain 1 = 6/7 = Off).
    static func check(_ o: Options) async throws -> Bool {
        guard let file = o.positional.first else { throw CameraError.invalid("check needs an expected slots .json") }
        let expected = try SlotBackup.decode(Data(contentsOf: URL(fileURLWithPath: file)))
        let actual = try await withCamera(o) { cam in try await cam.readAll() }
        var allOK = true
        for want in expected.slots {
            guard let got = actual.first(where: { $0.slot == want.slot }) else { continue }
            var diffs: [String] = []
            if !want.name.isEmpty && want.name != got.name { diffs.append("name \"\(got.name)\" (want \"\(want.name)\")") }
            let have = Dictionary(got.props.map { ($0.id, $0.hex) }, uniquingKeysWith: { a, _ in a })
            for p in want.props {
                guard let h = have[p.id] else { diffs.append(String(format: "%04X missing", p.id)); continue }
                let grainOff = p.id == Int(FujiProp.grain) && p.hex == "0100" && ["0600", "0700"].contains(h)
                if h != p.hex && !grainOff { diffs.append(String(format: "%04X ", p.id) + "\(h) (want \(p.hex))") }
            }
            allOK = allOK && diffs.isEmpty
            print("C\(want.slot) \"\(got.name)\": " + (diffs.isEmpty ? "OK (\(want.props.count) props)" : "DIFFERS: " + diffs.joined(separator: ", ")))
        }
        print(allOK ? "every listed prop matches" : "differences above")
        return allOK
    }

    // MARK: BLE

    static func bleScan(_ o: Options) async throws {
        let seconds = Int(o.values["--seconds"] ?? "15") ?? 15
        let link = FujiBluetoothLink(log: { line in if o.verbose { print("  · \(line)") } })
        print("scanning \(seconds) s for Fujifilm bodies (company 0x04D8)…")
        let found = try await link.scan(for: .seconds(seconds))
        if found.isEmpty {
            print("none heard. Camera on, Bluetooth ON (MENU › NETWORK/USB SETTING › Bluetooth settings)? A body connected to FUJIFILM's app on a phone doesn't advertise.")
        }
        for s in found {
            print("\(s.name)  rssi \(s.rssi) dBm  \(s.advert.kind.rawValue)  tag \(s.advert.tag)\(s.advert.token.map { "  token \($0.hexString)" } ?? "")  id \(s.id)")
        }
    }

    static func bleBackup(_ o: Options) async throws {
        if BLETrialCLI.fujifilmUSBAttached() == true {
            throw CameraError.invalid("a Fujifilm camera is attached over USB; with its cable in, the camera answers Bluetooth backups busy. Unplug the cable from the camera, then run this again")
        }
        let link = FujiBluetoothLink(clientName: o.values["--name"] ?? "Dial In", log: { print("  · \($0)") })
        let pairing = o.flags.contains("--pair")
        if pairing {
            print("pairing: open camera \(FujiBLE.pairingMenu) and leave it open. Firmware 1.30+ shows a six-digit code: confirm the same code on the camera and this Mac; the camera then drops the link once and this tool reconnects. Older firmware registers without a code.")
        }
        let reg = try await link.connect(pairing: pairing)
        let id = await link.identity()
        print("registered (\(reg.mode)) · \(id["device_name"] ?? "?") model \(id["model"] ?? "?") firmware \(id["firmware"] ?? "?") · \(reg.subscribed.count) notifications")
        let t = ContinuousClock.now
        let result = try await link.backupSettings { bytes in
            if bytes % 4096 < 120 { print("  \(bytes) bytes…") }
        }
        let path = o.positional.first ?? "\(o.backupsDir)/ble-settings-\(SlotBackup.fileStamp()).dat"
        try makeParent(path)
        try result.data.write(to: URL(fileURLWithPath: path))
        if result.compressed {
            try result.wireData.write(to: URL(fileURLWithPath: path + ".wire.zlib"))
            print("preserved compressed wire file: \(path).wire.zlib (\(result.wireData.count) bytes; transport checksum applies to these bytes)")
        }
        let h = result.header
        print("""
            \(result.name): \(result.data.count) bytes (camera said \(result.reportedSize.map(String.init) ?? "?")) in \(ms(since: t))
              transfer checksum \(result.checksumOK == true ? "OK" : result.checksumOK == false ? "BAD" : "not sent"), \(result.chunks) chunks (\(result.seqReport))
              header: \(h.magicOK ? "FUJIFILMX-BACKUP v\(h.version) model \(h.model) payload 0x\(String(h.payloadStart, radix: 16))+\(h.payloadLength) (\(h.lengthConsistent ? "consistent" : "INCONSISTENT"))" : "no FUJIFILMX-BACKUP magic (first bytes \(result.data.prefix(16).hexString))")
            saved \(path)
            Compare with the USB copy: cmp \(path) <settings-get file>
            """)
    }

    static func bleRestore(_ o: Options) async throws {
        guard let file = o.positional.first else { throw CameraError.invalid("ble-restore needs a settings .dat file") }
        guard o.flags.contains("--i-understand-this-is-experimental") else {
            throw CameraError.invalid("Bluetooth restore is EXPERIMENTAL and replaces every setting. Re-run with --i-understand-this-is-experimental")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: file))
        var profile: FujiBLEFlows.RestoreProfile?
        if let profilePath = o.values["--profile"] {
            let p = try FujiBLEFlows.RestoreProfile.decode(Data(contentsOf: URL(fileURLWithPath: profilePath)))
            print("profile: \(p.source)\(p.captured ? " [CAPTURED]" : " [INFERRED]")")
            print("file: \(data.count) bytes, sha256 \(sha256Hex(data).prefix(16))…, \(p.frames(data).count) frames of \(p.chunkSize) bytes")
            profile = p
        } else {
            print("protocol: standard Bluetooth restore (RESTORE_REQUEST f1897eb9, 128-byte frames, each acknowledged)")
            print("file: \(data.count) bytes, sha256 \(sha256Hex(data).prefix(16))…, \(FujiBLE.restoreFrames(data).count) frames")
        }
        let link = FujiBluetoothLink(clientName: o.values["--name"] ?? "Dial In", log: { print("  · \($0)") })
        if o.flags.contains("--pair") { try await link.connect(pairing: true) }
        let dir = o.backupsDir
        let t = ContinuousClock.now
        let result = try await link.restoreSettings(
            data, profile: profile, experimental: true, verifyAfter: !o.flags.contains("--no-verify-after"),
            onSafetyBackup: { safety in
                let path = "\(dir)/ble-safety-\(SlotBackup.fileStamp()).dat"
                try CLI.makeParentSync(path)
                try safety.write(to: URL(fileURLWithPath: path))
                print("safety backup saved: \(path) (\(safety.count) bytes)")
            },
            progress: { done, total in if done % 50 == 0 || done == total { print("  \(done)/\(total) frames") } })
        print("sent \(result.framesSent) frames in \(ms(since: t)); final state \(result.finalState?.hexString ?? "none (assume NOT applied)")"
            + (result.verifiedIdentical.map { $0 ? "; the camera now serves exactly this file" : "; the camera's file differs (see log)" } ?? ""))
        print("Prove it: power-cycle the camera; check C1–C7; over USB: fuji settings-get, then correlate diff.")
    }

    /// Read-only structure of settings files Dial In may not have mapped: never decodes slots as looks, never patches.
    static func settingsProbe(_ o: Options) throws -> Int32 {
        guard !o.positional.isEmpty else { throw CameraError.invalid("settings-probe needs one or more settings .dat files") }
        let names = o.flags.contains("--include-slot-names")
        let probes = try o.positional.map { FujiSettingsFile.probe(try Data(contentsOf: URL(fileURLWithPath: $0)), includeNames: names) }
        if o.flags.contains("--json") {
            let e = JSONEncoder()
            e.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try e.encode(probes), as: UTF8.self))
            return 0
        }
        for (file, p) in zip(o.positional, probes) {
            print("\(file): \(p.size) bytes · " + (p.magicOK ? "FUJIFILMX-BACKUP v\(p.version) model \(p.model.isEmpty ? "?" : p.model)" : "no FUJIFILMX-BACKUP magic")
                + " · payload 0x\(String(p.payloadStart, radix: 16, uppercase: true))+\(p.payloadLength) (\(p.lengthConsistent ? "consistent" : "INCONSISTENT"))")
            print("  layout: \(p.layout ?? "not mapped yet")")
            if let k = p.checksumConstant, let stored = p.checksumStored, let high = p.checksumHighHalf, let sum = p.payloadSum16 {
                print(String(format: "  checksum @0x108: stored 0x%04X (high half 0x%04X), payload sum 0x%04X, K = 0x%04X", stored, high, sum, k))
            }
            for r in p.records {
                print(String(format: "  record %d @0x%X: name @0x%X ", r.slot, r.anchor, r.nameOffset)
                    + (r.zeroPaddedASCII ? "zero-padded ASCII, \(r.nameLength) chars" : "NOT a zero-padded ASCII name")
                    + (r.name.map { " \"\($0)\"" } ?? ""))
            }
            for n in p.notes { print("  note: \(n)") }
        }
        if let agreement = FujiSettingsFile.probeChecksumAgreement(probes) { print(agreement) }
        print("Read-only probe: nothing was decoded as a look, patched or sent. A probe never authorizes a write.")
        return 0
    }

    // MARK: Helpers

    nonisolated static func makeParentSync(_ path: String) throws {
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    static func sha256Hex(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    static func save(_ backup: SlotBackup, to file: String?, _ o: Options) throws -> String {
        let path = file ?? "\(o.backupsDir)/slots-\(SlotBackup.fileStamp()).json"
        try makeParent(path)
        try backup.jsonData().write(to: URL(fileURLWithPath: path))
        return path
    }

    static func makeParent(_ path: String) throws {
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    static func ms(since start: ContinuousClock.Instant) -> String {
        let d = ContinuousClock.now - start
        return "\(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)ms"
    }
}

// ImageCaptureCore delivers its callbacks through the main run loop, so keep it spinning and run the async CLI on
// the main actor (whose jobs the run loop also drains).
Task { @MainActor in
    let code = await CLI.run(Array(CommandLine.arguments.dropFirst()))
    exit(code)
}
CFRunLoopRun()
#else
print("fuji runs on macOS only")
#endif
