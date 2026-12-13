// MCPCommand: `fuji mcp` stdio Model Context Protocol server for Claude Code, Codex, Claude Desktop, and Cursor.
#if os(macOS)
import Foundation
import FujiKit

enum MCPCLI {
    static func run() async -> Int32 {
        let server = MCPServer(executor: LiveMCPExecutor())
        // Line-oriented JSON-RPC 2.0 over stdin/stdout; all diagnostics go to stderr.
        while let line = readLine(strippingNewline: true) {
            if let response = await server.handleLine(line) {
                let out = response + "\n"
                if let data = out.data(using: .utf8) {
                    FileHandle.standardOutput.write(data)
                }
            }
        }
        return 0
    }
}

/// Structured info payload shared by `fuji info --json` and MCP `fuji_info`.
struct CameraInfoPayload: Codable, Sendable {
    let manufacturer: String
    let model: String
    let firmware: String
    let serialSuffix: String
    let slotEditing: Bool
    let usbWriteStatus: String
    let usbModeCode: Int?
    let usbModeLabel: String?
    let propertiesCount: Int
    let operationsCount: Int
    let slotBlockAdvertised: Int
    let slotBlockTotal: Int
    let missingSlotProps: [String]

    enum CodingKeys: String, CodingKey {
        case manufacturer, model, firmware
        case serialSuffix = "serial_suffix"
        case slotEditing = "slot_editing"
        case usbWriteStatus = "usb_write_status"
        case usbModeCode = "usb_mode_code"
        case usbModeLabel = "usb_mode_label"
        case propertiesCount = "properties_count"
        case operationsCount = "operations_count"
        case slotBlockAdvertised = "slot_block_advertised"
        case slotBlockTotal = "slot_block_total"
        case missingSlotProps = "missing_slot_props"
    }
}

struct CameraShowPayload: Codable, Sendable {
    let model: String
    let firmware: String?
    let at: String
    let slots: [SlotFields]
    /// Plain lines about the slots as a set (image quality or size not the same in every slot). Left out when empty.
    let notes: [String]?

    init(_ backup: SlotBackup) {
        model = backup.model
        firmware = backup.firmware
        at = backup.at
        slots = backup.slots.map(SlotFields.init(snapshot:))
        let found = SlotImageQuality.notes(backup.slots)
        notes = found.isEmpty ? nil : found
    }
}

struct LiveMCPExecutor: MCPToolExecutor {
    func call(name: String, arguments: [String: JSONValue]) async throws -> MCPToolResult {
        switch name {
        case "fuji_info":
            let timeout = Duration.seconds(arguments["timeout_seconds"]?.intValue ?? 15)
            let payload = try await fetchInfo(timeout: timeout)
            return try MCPToolResult.json(payload)

        case "fuji_show":
            let timeout = Duration.seconds(arguments["timeout_seconds"]?.intValue ?? 15)
            let backup = try await fetchBackup(timeout: timeout)
            return try MCPToolResult.json(CameraShowPayload(backup))

        case "fuji_diff":
            let fileA = arguments["file_a"]?.stringValue
            let fileB = arguments["file_b"]?.stringValue
            if let fileA, let fileB {
                let a = try SlotDiff.loadSlotFields(from: Data(contentsOf: URL(fileURLWithPath: fileA)), pathLabel: fileA)
                let b = try SlotDiff.loadSlotFields(from: Data(contentsOf: URL(fileURLWithPath: fileB)), pathLabel: fileB)
                let diff = SlotDiff.compare(before: a, after: b, sourceA: fileA, sourceB: fileB)
                return try MCPToolResult.json(diff)
            }
            let timeout = Duration.seconds(arguments["timeout_seconds"]?.intValue ?? 15)
            let backup = try await fetchBackup(timeout: timeout)
            let liveFields = backup.slots.map(SlotFields.init(snapshot:))
            if let fileA {
                let target = try SlotDiff.loadSlotFields(from: Data(contentsOf: URL(fileURLWithPath: fileA)), pathLabel: fileA)
                let diff = SlotDiff.compare(before: liveFields, after: target, sourceA: "\(backup.model) (live)", sourceB: fileA)
                return try MCPToolResult.json(diff)
            }
            let cross = SlotDiff.acrossSlots(liveFields)
            return try MCPToolResult.json(cross)

        case "fuji_backup":
            let timeout = Duration.seconds(arguments["timeout_seconds"]?.intValue ?? 15)
            let outPath = arguments["out_path"]?.stringValue
            let backup = try await fetchBackup(timeout: timeout)
            let path = outPath ?? "backups/slots-\(SlotBackup.fileStamp()).json"
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try backup.jsonData().write(to: url, options: .atomic)
            let summary: [String: JSONValue] = [
                "path": .string(path),
                "model": .string(backup.model),
                "firmware": .string(backup.firmware ?? ""),
                "slot_count": .int(backup.slots.count),
            ]
            return try MCPToolResult.json(summary)

        case "fuji_settings_probe":
            guard let path = arguments["path"]?.stringValue, !path.isEmpty else {
                throw CameraError.invalid("fuji_settings_probe requires a 'path' argument")
            }
            let includeNames = arguments["include_slot_names"]?.boolValue ?? false
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let probe = FujiSettingsFile.probe(data, includeNames: includeNames)
            return try MCPToolResult.json(probe)

        case "fuji_load":
            guard let path = arguments["recipes_path"]?.stringValue, !path.isEmpty else {
                throw CameraError.invalid("fuji_load requires a 'recipes_path' argument")
            }
            var args = ["load", path]
            if arguments["dry_run"]?.boolValue == true { args.append("--dry-run") }
            if let backupsDir = arguments["backups_dir"]?.stringValue, !backupsDir.isEmpty {
                args.append(contentsOf: ["--backups", backupsDir])
            }
            if let timeout = arguments["timeout_seconds"]?.intValue {
                args.append(contentsOf: ["--timeout", String(timeout)])
            }
            return try runSelfCLI(args)

        case "fuji_look_live":
            guard let path = arguments["recipe_path"]?.stringValue, !path.isEmpty else {
                throw CameraError.invalid("fuji_look_live requires a 'recipe_path' argument")
            }
            var args = ["look-live", path]
            if let snap = arguments["snapshot_path"]?.stringValue, !snap.isEmpty {
                args.append(contentsOf: ["--snapshot", snap])
            }
            if arguments["dry_run"]?.boolValue == true { args.append("--dry-run") }
            return try runSelfCLI(args)

        case "fuji_import_wifi":
            var args = ["import-wifi"]
            if let last = arguments["last"]?.intValue {
                args.append(contentsOf: ["--last", String(last)])
            }
            if let dest = arguments["dest"]?.stringValue, !dest.isEmpty {
                args.append(contentsOf: ["--dest", dest])
            }
            if arguments["dry_run"]?.boolValue == true { args.append("--dry-run") }
            return try runSelfCLI(args)

        case "fuji_rawconv":
            guard let raf = arguments["raf_path"]?.stringValue, !raf.isEmpty else {
                throw CameraError.invalid("fuji_rawconv requires a 'raf_path' argument")
            }
            var args = ["rawconv", raf]
            if let recipe = arguments["recipe_path"]?.stringValue, !recipe.isEmpty {
                args.append(contentsOf: ["--recipe", recipe])
            } else {
                args.append("--unchanged")
            }
            if let outDir = arguments["out_dir"]?.stringValue, !outDir.isEmpty {
                args.append(contentsOf: ["--out", outDir])
            }
            return try runSelfCLI(args)

        default:
            throw CameraError.invalid("Unknown MCP tool: \(name)")
        }
    }

    private func fetchInfo(timeout: Duration) async throws -> CameraInfoPayload {
        let transport = await MainActor.run { ImageCaptureTransport(catalogTimeout: .seconds(15)) }
        let cam = FujiCamera(transport: transport, timing: .camera)
        do {
            try await cam.connect(timeout: timeout)
            let info = await cam.deviceInfo
            let props = Set(info.properties)
            let slotEditing = await cam.canEditSlots
            let mode = try await cam.usbMode()
            let label = mode.flatMap { [5: "USB TETHER SHOOTING", 6: "USB RAW CONV./BACKUP RESTORE", 8: "webcam"][$0] }
            let status: String = switch CameraCompatibility.usbWriteStatus(model: info.model, firmware: info.deviceVersion) {
            case .verified: "verified"
            case .readOnly: "read_only"
            case .unsupported: "unsupported"
            }
            let block = Array(0xD18C...0xD1A5).map { UInt16($0) }
            let missing = block.filter { !props.contains($0) }.map { String(format: "%04X", $0) }
            await cam.disconnect()
            return CameraInfoPayload(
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
                missingSlotProps: missing
            )
        } catch {
            await cam.disconnect()
            throw error
        }
    }

    private func fetchBackup(timeout: Duration) async throws -> SlotBackup {
        let transport = await MainActor.run { ImageCaptureTransport(catalogTimeout: .seconds(15)) }
        let cam = FujiCamera(transport: transport, timing: .camera)
        do {
            try await cam.connect(timeout: timeout)
            let backup = try await cam.backup()
            await cam.disconnect()
            return backup
        } catch {
            await cam.disconnect()
            throw error
        }
    }

    private func runSelfCLI(_ args: [String]) throws -> MCPToolResult {
        let exe = ProcessInfo.processInfo.arguments[0]
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = args
        // One pipe for stdout and stderr, drained BEFORE waiting: a child that prints more than the pipe buffer
        // (a long import log) would otherwise block forever on write while we block on waitUntilExit.
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        // The child must never read our stdin: that stream is the client's JSON-RPC channel.
        proc.standardInput = FileHandle.nullDevice
        try proc.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let combined = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return MCPToolResult(text: combined.isEmpty ? "(no output)" : combined, isError: proc.terminationStatus != 0)
    }
}
#endif
