// Tethered shooting over USB: take one frame from the computer and bring its files over. Needs a body with a
// USB TETHER SHOOTING connection mode (the X100VI has none). Never reads or writes the custom slots.
//
// Sequence, as libgphoto2 drives Fujifilm bodies (`CITED libgphoto2 (LGPL-2.1)`; described here, no code taken):
//
//   1016 D207 = 2                     the computer has control
//   1007 GetObjectHandles             what is in the camera already (never touched; no answer = no picture)
//   1016 D208 = 0x0200, 100E          half press
//   1015 D209 until it isn't 1        2 focused, 3 failed; a GFX 100S answered 4 and the frame was in focus
//   1016 D208 = 0x0304, 100E          full press, then let the half press go
//   1007 until new handles appear     a RAW + JPEG frame is two objects; DeviceBusy = still writing
//   1008 / 1009 / 100B                per file: info, bytes, delete
//   1016 D207 = 1                     the camera has control again, also after an error
//
// Differences on purpose: control always goes back to the camera; a file is deleted from the camera only after the
// caller has stored it, its size matches, and the storage is the camera's built-in memory. A card is never deleted from.
import Foundation

public enum TetherError: Error, CustomStringConvertible, Equatable, Sendable {
    case noCamera
    case wrongMode(String)
    case refused(String, code: UInt16)
    case focusFailed
    case focusTimeout
    /// The shutter command was accepted, but no file appeared.
    case noFile(waited: Duration)
    /// Some files didn't make it. They are still in the camera.
    case incomplete(saved: [String], failed: [String])

    static let howTo = "MENU › NETWORK/USB SETTING › CONNECTION MODE › USB TETHER SHOOTING AUTO"

    public var description: String {
        switch self {
        case .noCamera: "No Fujifilm camera on USB. Turn it on, set \(Self.howTo), and plug it in with a data cable."
        case .wrongMode(let why): "The camera isn't ready for tethered shooting: \(why). \(Self.howTo)."
        case .refused(let what, let code): "The camera refused \(what) (\(PTP.Response.name(code)))."
        case .focusFailed: "The camera couldn't focus, so no picture was taken. Aim at something with contrast, or switch to manual focus."
        case .focusTimeout: "The camera didn't finish focusing in time, so no picture was taken."
        case .noFile(let t): "The shutter command was accepted, but no new file appeared in \(t). If the camera did shoot, the picture is still in the camera."
        case .incomplete(let saved, let failed):
            "Not every file arrived. Still in the camera (don't switch it off): \(failed.joined(separator: "; ")). Saved: "
                + (saved.isEmpty ? "none" : saved.joined(separator: ", ")) + "."
        }
    }
}

public actor FujiTether {
    public struct Timing: Sendable {
        public var command: Duration
        /// One file (a GFX RAF can be over 200 MB).
        public var download: Duration
        public var focus: Duration
        /// From the shutter to the first file, on top of the exposure itself.
        public var firstFile: Duration
        /// No new file for this long after the last one = the frame is complete.
        public var settle: Duration
        /// How much longer than `firstFile` DeviceBusy answers may keep the wait for files going.
        public var busyLimit: Duration
        public var poll: Duration
        public var busyRetry: Duration

        public init(command: Duration = .seconds(10), download: Duration = .seconds(180), focus: Duration = .seconds(10),
                    firstFile: Duration = .seconds(30), settle: Duration = .seconds(2), busyLimit: Duration = .seconds(60),
                    poll: Duration = .milliseconds(100), busyRetry: Duration = .milliseconds(400)) {
            self.command = command
            self.download = download
            self.focus = focus
            self.firstFile = firstFile
            self.settle = settle
            self.busyLimit = busyLimit
            self.poll = poll
            self.busyRetry = busyRetry
        }

        public static let camera = Timing()
    }

    /// One file as the camera handed it over.
    public struct File: Sendable {
        public var handle: UInt32
        /// The camera's name for it. Bodies number from DSCF0001 again in every session.
        public var cameraName: String
        public var kind: Kind
        public var data: Data
    }

    public enum Kind: String, Sendable, Codable {
        case raf, jpeg, heif, tiff, unknown

        public init(sniffing d: Data) {
            if d.starts(with: RAFHeader.magic) { self = .raf; return }
            self = switch RenderedImageKind(sniffing: d) {
            case .jpeg: .jpeg
            case .heif: .heif
            case .tiff: .tiff
            case .unknown: .unknown
            }
        }

        public var fileExtension: String? {
            switch self {
            case .raf: "RAF"
            case .jpeg: "JPG"
            case .heif: "HIF"
            case .tiff: "TIF"
            case .unknown: nil
            }
        }
    }

    public struct Saved: Sendable, Equatable {
        public var cameraName: String
        public var url: URL
        public var bytes: Int
        public var kind: Kind
        public var deletedFromCamera: Bool
    }

    public struct Frame: Sendable, Equatable {
        public var saved: [Saved]
        /// Files that were in the camera before this frame. Not touched.
        public var alreadyThere: Int
    }

    /// The live view picture that bodies list permanently; it is not a photo.
    static let liveViewHandle: UInt32 = 0x8000_0001
    static let busyRetries = 20
    private static let initiateCapture = PTP.Op.initiateCapture
    private static let getStorageInfo = PTP.Op.getStorageInfo

    public let transport: any PTPTransport
    public let timing: Timing
    private let clock: any TetherClock
    private let log: @Sendable (String) -> Void
    public private(set) var deviceInfo = PTPDeviceInfo()
    private var halfPressed = false
    private var builtInMemory: [UInt32: Bool] = [:]

    public init(transport: any PTPTransport, timing: Timing = .camera, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.init(transport: transport, timing: timing, clock: SystemTetherClock(), log: log)
    }

    init(transport: any PTPTransport, timing: Timing, clock: any TetherClock, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.transport = transport
        self.timing = timing
        self.clock = clock
        self.log = log
    }

    // MARK: Session

    /// Opens the session and checks that the body can be released over USB. Sends nothing that changes the camera.
    @discardableResult
    public func connect(timeout: Duration = .seconds(30)) async throws -> PTPDeviceInfo {
        do { try await transport.open(timeout: timeout) } catch CameraError.noCamera { throw TetherError.noCamera }
        let info = try await send("its device info", PTP.Op.getDeviceInfo)
        deviceInfo = try PTPDeviceInfo(parsing: info.data)
        // A GFX 100S in tether mode answered D16E = 5 to us, but DevicePropNotSupported to libgphoto2: that answer alone
        // lets us go on. Any other refusal, DeviceBusy included, stops before anything is written.
        let d16e = try await retrying("reading the connection mode (D16E)") {
            try await transport.command(PTP.Op.getDevicePropValue, [UInt32(LiveProps.usbMode.code)], timeout: timing.command)
        }
        switch d16e.code {
        case PTP.Response.ok:
            guard d16e.data.count >= 2 else { throw CameraError.transport("unreadable connection mode (D16E) from the camera") }
            let mode = LE.u16([UInt8](d16e.data), 0)
            if mode != 5 {
                let name = [6: "USB RAW CONV./BACKUP RESTORE", 8: "USB WEBCAM"][mode] ?? "connection mode \(mode)"
                throw TetherError.wrongMode("it is in \(name)")
            }
        case PTP.Response.devicePropNotSupported: break
        default: throw TetherError.refused("to tell its connection mode (D16E)", code: d16e.code)
        }
        guard deviceInfo.operations.contains(Self.initiateCapture), deviceInfo.properties.contains(LiveProps.release.code) else {
            throw TetherError.wrongMode("the \(deviceInfo.model) doesn't offer a shutter release over USB in this mode")
        }
        return deviceInfo
    }

    public func disconnect() async { await transport.close() }

    // MARK: One frame

    /// Focus, shoot, and hand every file of the frame to `store`, which must return only once the file is safely on disk.
    /// After that the file is deleted from the camera's built-in memory, unless `keepInCamera`.
    public func shoot(keepInCamera: Bool = false, store: @Sendable (File) async throws -> URL) async throws -> Frame {
        do {
            let frame = try await takeFrame(keepInCamera: keepInCamera, store: store)
            await giveBack()
            return frame
        } catch {
            await giveBack()
            throw error
        }
    }

    private func takeFrame(keepInCamera: Bool, store: @Sendable (File) async throws -> URL) async throws -> Frame {
        if deviceInfo.properties.contains(LiveProps.priorityMode.code) {
            try await set(LiveProps.priorityMode, LivePriority.pc.rawValue, "to hand control to the computer (D207)")
        }
        // Without this list, files already in the camera would pass for this frame's and be deleted.
        let listed = try await retrying("listing the files already in the camera") { try await listFiles() }
        guard listed.code != PTP.Response.deviceBusy else {
            throw TetherError.refused("to list the files already in it, so no picture was taken", code: listed.code)
        }
        let before = Set(try handles(in: listed))
        if !before.isEmpty { log("\(before.count) file(s) already in the camera; leaving them alone") }
        let exposure = await exposureTime()

        halfPressed = true   // set first: if the answer is lost, the button must still be let go
        try await press(LiveRelease.halfPress, "the half press")
        try await waitForFocus()
        try Task.checkCancellation()   // the last moment a Ctrl-C can still stop the picture
        try await press(LiveRelease.fullPressReleaseHalf, "the shutter release")
        halfPressed = false

        var done: Set<UInt32> = before
        var saved: [Saved] = []
        var failed: [String] = []
        let wait = timing.firstFile + exposure * 2   // long exposure noise reduction doubles it
        let start = clock.now
        let limit = start + wait + timing.busyLimit
        var deadline = start + wait
        var busy = false
        while true {
            try Task.checkCancellation()
            let listed = try await listFiles()
            busy = listed.code == PTP.Response.deviceBusy
            let new = busy ? [] : try handles(in: listed).filter { !done.contains($0) }
            for h in new {
                done.insert(h)
                do {
                    saved.append(try await fetch(h, keepInCamera: keepInCamera, store: store))
                } catch {
                    failed.append("\(String(format: "0x%08X", h)): \(error)")
                    // The link is gone or stuck: asking for the next file would only wait again.
                    if let e = error as? CameraError, e.isLinkFailure {
                        throw TetherError.incomplete(saved: saved.map(\.url.path), failed: failed)
                    }
                }
            }
            if !new.isEmpty {
                deadline = clock.now + timing.settle
            } else if busy {
                // Busy = still exposing or writing a file: keep waiting, but not forever.
                deadline = min(max(deadline, clock.now + timing.settle), limit)
            }
            if clock.now >= deadline { break }
            try await clock.sleep(for: timing.poll)
        }
        if busy {
            failed.append("the camera was still busy after \(clock.now - start), so a file of this frame may be there")
        }
        if !failed.isEmpty { throw TetherError.incomplete(saved: saved.map(\.url.path), failed: failed) }
        if saved.isEmpty { throw TetherError.noFile(waited: wait) }
        return Frame(saved: saved, alreadyThere: before.count)
    }

    private func waitForFocus() async throws {
        let deadline = clock.now + timing.focus
        while true {
            let r = try await transport.command(PTP.Op.getDevicePropValue, [UInt32(LiveProps.afStatus.code)], timeout: timing.command)
            if r.code != PTP.Response.deviceBusy {
                // A body that doesn't report focus: go on, as with manual focus.
                guard r.isOK, r.data.count >= 2 else {
                    log("the camera doesn't report focus; shooting")
                    return
                }
                let status = LE.u16([UInt8](r.data), 0)
                if status == 3 { throw TetherError.focusFailed }
                if status != 1 {
                    log(status == 2 ? "focused; shooting" : "focusing ended with status \(status); shooting")
                    return
                }
            }
            if clock.now >= deadline { throw TetherError.focusTimeout }
            try await clock.sleep(for: timing.poll)
        }
    }

    private func fetch(_ h: UInt32, keepInCamera: Bool, store: @Sendable (File) async throws -> URL) async throws -> Saved {
        let raw = try await send("the file's info", PTP.Op.getObjectInfo, [h]).data
        guard raw.count >= 4, let info = PTPObjectInfo(raw, layout: .standard) else {
            throw CameraError.invalid("the camera's description of the file is unreadable")
        }
        let t = ContinuousClock.now
        let data = try await send("the file \(info.filename)", PTP.Op.getObject, [h], timeout: timing.download).data
        let sizeKnown = info.size > 0 && info.size != 0xFFFF_FFFF
        guard !data.isEmpty, !sizeKnown || data.count == info.size else {
            throw CameraError.invalid("\(info.filename): got \(data.count) of \(info.size) bytes")
        }
        let seconds = FujiRawConverter.ms(since: t) / 1000
        log(String(format: "%@: %.1f MB in %.1f s", info.filename, Double(data.count) / 1_000_000, seconds))

        let file = File(handle: h, cameraName: info.filename, kind: Kind(sniffing: data), data: data)
        let url = try await store(file)
        var deleted = false
        if keepInCamera {
            log("\(info.filename) stays in the camera, as asked")
        } else if !sizeKnown || file.kind == .unknown {
            log("\(info.filename) stays in the camera: couldn't check that the copy is complete")
        } else if await isBuiltInMemory(LE.u32([UInt8](raw.prefix(4)), 0)) {
            // The photo is safe on disk, so a failed delete is a note, not an error.
            let r = try? await retrying("deleting \(info.filename)") {
                try await transport.command(FujiRawConverter.Op.deleteObject, [h], timeout: timing.command)
            }
            deleted = r?.isOK == true
            if !deleted { log("couldn't delete \(info.filename) from the camera's memory") }
        } else {
            log("\(info.filename) stays in the camera: it isn't in the built-in memory")
        }
        return Saved(cameraName: info.filename, url: url, bytes: data.count, kind: file.kind, deletedFromCamera: deleted)
    }

    /// StorageInfo's type (u16 at 0): 3 is fixed RAM, the tether buffer. A memory card says 4, removable.
    private func isBuiltInMemory(_ storage: UInt32) async -> Bool {
        if let known = builtInMemory[storage] { return known }
        guard let r = try? await transport.command(Self.getStorageInfo, [storage], timeout: timing.command),
              r.isOK, r.data.count >= 2 else { return false }
        let yes = LE.u16([UInt8](r.data), 0) == 3
        builtInMemory[storage] = yes
        return yes
    }

    /// Let go of the button and return control to the camera. Runs outside the caller's task, so Ctrl-C can't skip it.
    private func giveBack() async {
        await Task { await self.giveBackNow() }.value
    }

    private func giveBackNow() async {
        if halfPressed {
            halfPressed = false
            do { try await press(LiveRelease.releaseHalf, "letting the half press go") } catch { log("\(error)") }
        }
        guard deviceInfo.properties.contains(LiveProps.priorityMode.code) else { return }
        do {
            try await set(LiveProps.priorityMode, LivePriority.camera.rawValue, "to take control back (D207)")
        } catch {
            log("couldn't give control back to the camera (\(error)). If its buttons don't react, unplug it and switch it off and on.")
        }
    }

    // MARK: Wire

    private func listFiles() async throws -> PTPResult {
        try await transport.command(PTP.Op.getObjectHandles, [0xFFFF_FFFF, 0, 0], timeout: timing.command)
    }

    /// The handles in a GetObjectHandles answer that isn't DeviceBusy.
    private func handles(in r: PTPResult) throws -> [UInt32] {
        guard r.isOK else { throw TetherError.refused("to list its files", code: r.code) }
        if r.data.isEmpty { return [] }
        guard let list = FujiArray.decodeValidated(r.data) else { throw CameraError.transport("unreadable file list from the camera") }
        return list.filter { $0 != Self.liveViewHandle }
    }

    /// Zero when unknown (bulb, or not readable); only used to wait longer.
    private func exposureTime() async -> Duration {
        guard let r = try? await transport.command(PTP.Op.getDevicePropValue, [UInt32(LiveProps.shutterSpeed.code)], timeout: timing.command),
              r.isOK, r.data.count >= 4 else { return .zero }
        let us = LE.u32([UInt8](r.data), 0)
        return us <= 3_600_000_000 ? .microseconds(Int64(us)) : .zero
    }

    private func press(_ code: UInt16, _ what: String) async throws {
        try await set(LiveProps.release, code, "\(what) (D208)")
        try await send("\(what) (InitiateCapture)", Self.initiateCapture, [0, 0])
    }

    private func set(_ prop: LiveProp, _ value: UInt16, _ what: String) async throws {
        let r = try await retrying(what) {
            try await transport.command(PTP.Op.setDevicePropValue, [UInt32(prop.code)], sending: PTPPack.u16(Int(value)), timeout: timing.command)
        }
        guard r.isOK else { throw TetherError.refused(what, code: r.code) }
    }

    @discardableResult
    private func send(_ what: String, _ op: UInt16, _ params: [UInt32] = [], timeout: Duration? = nil) async throws -> PTPResult {
        let r = try await retrying(what) { try await transport.command(op, params, timeout: timeout ?? timing.command) }
        guard r.isOK else { throw TetherError.refused(what, code: r.code) }
        return r
    }

    /// DeviceBusy means "not done, ask again". Nothing else is repeated: after a lost answer the shutter may have fired.
    private func retrying(_ what: String, _ body: () async throws -> PTPResult) async throws -> PTPResult {
        var r = try await body()
        var tries = 0
        while r.code == PTP.Response.deviceBusy, tries < Self.busyRetries {
            tries += 1
            try await clock.sleep(for: timing.busyRetry)
            r = try await body()
        }
        if tries > 0 { log("\(what): \(PTP.Response.name(r.code)) after \(tries) busy retries") }
        return r
    }
}

/// What FujiTether reads the time from and waits with. Tests pass a virtual one.
protocol TetherClock: Sendable {
    /// Time since an arbitrary start.
    var now: Duration { get }
    func sleep(for duration: Duration) async throws
}

struct SystemTetherClock: TetherClock {
    private let start = ContinuousClock.now
    var now: Duration { ContinuousClock.now - start }
    func sleep(for duration: Duration) async throws { try await Task.sleep(for: duration) }
}

extension CameraError {
    /// The link itself failed, as opposed to the camera or us rejecting one thing.
    var isLinkFailure: Bool {
        switch self {
        case .timeout, .disconnected, .transport, .noCamera, .notAuthorized: true
        case .refused, .invalid, .needsUSBMode: false
        }
    }
}

/// Stores tethered files: one name per frame, RAW and JPEG side by side, never over an existing file.
public struct TetherFolder: Sendable {
    public let folder: URL
    /// Shared by the files of one frame, e.g. "GFX100S-20261213-132226", or "…-2" if a file already has that name.
    public let stem: String

    /// Make one per frame: the name is chosen here, free for every extension, so RAW and JPEG keep the same one.
    public init(folder: URL, stem: String) {
        self.folder = folder
        let taken = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        self.stem = (1...999).lazy.map { stem + ($0 == 1 ? "" : "-\($0)") }
            .first { name in !taken.contains { $0.hasPrefix(name + ".") } } ?? stem
    }

    public static func stem(model: String, date: Date, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyyMMdd-HHmmss"
        let body = model.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        return (body.isEmpty ? "" : body + "-") + f.string(from: date)
    }

    /// Writes under a temporary name, flushes to disk, reads it back, then gives it its name.
    public func store(_ file: FujiTether.File) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let part = folder.appendingPathComponent(".\(stem)-\(UUID().uuidString).part")
        defer { try? fm.removeItem(at: part) }
        guard fm.createFile(atPath: part.path, contents: nil) else { throw CameraError.invalid("can't write in \(folder.path)") }
        let h = try FileHandle(forWritingTo: part)
        do {
            try h.write(contentsOf: file.data)
            try h.synchronize()
            try h.close()
        } catch {
            try? h.close()
            throw error
        }
        guard try Data(contentsOf: part) == file.data else { throw CameraError.invalid("\(file.cameraName) read back differently from disk") }

        let ext = file.kind.fileExtension ?? (file.cameraName as NSString).pathExtension.uppercased()
        for n in 1...999 {
            let url = folder.appendingPathComponent(stem + (n == 1 ? "" : "-\(n)") + (ext.isEmpty ? "" : ".\(ext)"))
            if fm.fileExists(atPath: url.path) { continue }
            try fm.moveItem(at: part, to: url)   // fails rather than replaces if the name was taken meanwhile
            return url
        }
        throw CameraError.invalid("too many files named \(stem) in \(folder.path)")
    }
}
