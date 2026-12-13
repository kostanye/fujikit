// Tethered shooting over USB: take one frame from the computer and bring its files over. Needs a body with a
// USB TETHER SHOOTING connection mode (the X100VI has none). Never reads or writes the custom slots.
//
// Sequence, as libgphoto2 drives Fujifilm bodies (`CITED libgphoto2 (LGPL-2.1)`; described here, no code taken):
//
//   1015 D037 = 1                     with settings only: the mode dial is on P, S, A or M (anything else: stop here)
//   1016 D207 = 2                     the computer has control
//   1015 D037 = 1                     with settings only, again: the dial wasn't turned meanwhile (else control goes back)
//   1016 …                            settings for this frame, if any: each old value read first, each new one read back
//   1007 GetObjectHandles             what is in the camera already (never touched; no answer = no picture)
//   1016 D208 = 0x0200, 100E          half press
//   1015 D209 until it isn't 1        2 focused, 3 failed; a GFX 100S answered 4 and the frame was in focus
//   1016 D208 = 0x0304, 100E          full press, then let the half press go
//   1007 until new handles appear     a RAW + JPEG frame is two objects; DeviceBusy = still writing
//   1008 / 1009 / 100B                per file: info, bytes, delete
//   1016 …                            the old settings again, also after an error or a cancel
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
    /// The mode dial is on C1…: changing the live settings there could change the saved slot.
    case onCustomSlot(Int)
    /// The camera didn't take these settings, or couldn't say. No picture was taken.
    case settingsRefused([String])
    /// The frame failed (`after`), and these settings couldn't be put back either.
    case settingsNotRestored([String], after: String)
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
        case .onCustomSlot(let n):
            "The mode dial is on C\(n). Changing settings there could change the saved slot, so nothing was changed and no picture was taken. Turn the dial to P, S, A or M."
        case .settingsRefused(let why): "No picture was taken, because the camera didn't take these settings: \(why.joined(separator: "; "))."
        case .settingsNotRestored(let what, let after):
            "\(after) These settings are NOT back; set them on the camera: \(what.joined(separator: "; "))."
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
        /// Settings that couldn't be put back, in words. Empty = the camera's settings are as they were.
        public var notRestored: [String] = []
        /// D018 as read when the camera handed over a single file (JPEG without RAW, or RAW alone): describe it with
        /// `LiveProbe.describe(LiveProps.imageQuality.code, _:)`. Nil with more than one file, or when it couldn't be read.
        public var imageQuality: Data?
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
    private var shooting = false
    /// Old values of what this frame changed, in the order it was changed.
    private var undo: [PropWrite] = []
    private var notRestored: [String] = []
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
    /// `settings` (from `ShootSettings.writes()`) apply to this frame only: the old values are put back after it, after an
    /// error, and after a cancel. If the camera doesn't take one of them, there is no frame. With settings, a mode dial
    /// that isn't clearly on P, S, A or M stops everything before the first write.
    public func shoot(settings: [PropWrite] = [], keepInCamera: Bool = false,
                      store: @Sendable (File) async throws -> URL) async throws -> Frame {
        let foreign = settings.filter { !ShootSettings.codes.contains($0.propID) }
        guard foreign.isEmpty else {
            throw CameraError.invalid("not a shooting setting: " + foreign.map { LiveHex.code($0.propID) }.joined(separator: " "))
        }
        // The undo list belongs to one frame; a second call while it runs would mix them up.
        guard !shooting else { throw CameraError.invalid("a frame is already being taken") }
        shooting = true
        defer { shooting = false }
        undo = []
        notRestored = []
        if !settings.isEmpty { try await requireDialOffCustomSlot() }
        do {
            var frame = try await takeFrame(settings: settings, keepInCamera: keepInCamera, store: store)
            await giveBack()
            frame.notRestored = notRestored
            return frame
        } catch {
            await giveBack()
            guard notRestored.isEmpty else {
                let after = error is CancellationError ? "Stopped." : "\(error)"
                throw TetherError.settingsNotRestored(notRestored, after: after)
            }
            throw error
        }
    }

    private func takeFrame(settings: [PropWrite], keepInCamera: Bool, store: @Sendable (File) async throws -> URL) async throws -> Frame {
        if deviceInfo.properties.contains(LiveProps.priorityMode.code) {
            try await set(LiveProps.priorityMode, LivePriority.pc.rawValue, "to hand control to the computer (D207)")
        }
        // The dial may have been turned since the first look: read it again now, before the first write.
        if !settings.isEmpty { try await requireDialOffCustomSlot() }
        try await apply(settings)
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
        var frame = Frame(saved: saved, alreadyThere: before.count)
        if saved.count == 1 {
            // One file where RAW + JPEG is usual: image quality says why. Only read, and the frame is saved either way.
            let q = LiveProps.imageQuality.code
            frame.imageQuality = try? await read([q]).values[q]
        }
        return frame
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
        await putSettingsBack()
        guard deviceInfo.properties.contains(LiveProps.priorityMode.code) else { return }
        do {
            try await set(LiveProps.priorityMode, LivePriority.camera.rawValue, "to take control back (D207)")
        } catch {
            log("couldn't give control back to the camera (\(error)). If its buttons don't react, unplug it and switch it off and on.")
        }
    }

    // MARK: Settings

    /// D037, with DeviceBusy asked again. A GFX 100S read 1 with the dial on A, and 7 with C6's settings on the camera
    /// (`VERIFIED-HW 2026-12-13`); 1 = P/S/A/M and 2…8 = C1…C7 is `HYPOTHESIS`. Whether a live change is saved into the
    /// slot depends on a menu item (D307) whose values aren't confirmed, so anything but a plain 1 stops here, before
    /// anything is written. Asked before control is taken and again right after.
    private func requireDialOffCustomSlot() async throws {
        let code = LiveProps.shootingMode.code
        let r = try await read([code])
        guard let d = r.values[code] else {
            let why = r.refused[code].map { PTP.Response.name($0) } ?? "no answer"
            throw TetherError.settingsRefused(["the camera didn't say whether its mode dial is on a custom slot (D037: \(why))"])
        }
        guard d.count == 2 else {
            throw TetherError.settingsRefused(["the camera's mode dial state (D037) is unreadable: \(d.hexString)"])
        }
        let v = Int(LE.u16([UInt8](d), 0))
        if (2...8).contains(v) { throw TetherError.onCustomSlot(v - 1) }
        guard v == 1 else {
            throw TetherError.settingsRefused(["the camera's mode dial is in a state this program doesn't know (D037 = \(v))"])
        }
    }

    private func apply(_ settings: [PropWrite]) async throws {
        guard !settings.isEmpty else { return }
        let old = try await read(settings.map(\.propID))
        let unreadable = settings.filter { old.values[$0.propID] == nil }
        guard unreadable.isEmpty else {
            // Without the old value there is no way back.
            throw TetherError.settingsRefused(unreadable.map { "\(LiveProbe.label($0.propID)) can't be read" })
        }
        // One setting can block another until it has changed itself (a low ISO and DR400), so what is refused gets
        // another turn as long as something else went through.
        var waiting = settings.filter { w in old.values[w.propID].map { !LiveLook.sameValue(w.propID, $0, w.bytes) } ?? false }
        while !waiting.isEmpty {
            var refused: [(write: PropWrite, why: String)] = []
            for w in waiting {
                guard let was = old.values[w.propID] else { continue }
                // Noted before the write: if its answer is lost, the setting may have changed all the same.
                if !undo.contains(where: { $0.propID == w.propID }) {
                    undo.append(PropWrite(propID: w.propID, bytes: was))
                }
                if let why = try await write(w) {
                    refused.append((w, why))
                } else {
                    log("\(LiveProbe.label(w.propID)): \(LiveProbe.describe(w.propID, was)) → \(LiveProbe.describe(w.propID, w.bytes))")
                }
            }
            if refused.count == waiting.count { throw TetherError.settingsRefused(refused.map(\.why)) }
            waiting = refused.map(\.write)
        }
        // A later setting can move an earlier one: every one is read again just before the shutter.
        let now = try await read(settings.map(\.propID))
        let moved = settings.compactMap { Self.mismatch($0, now.values[$0.propID]) }
        guard moved.isEmpty else { throw TetherError.settingsRefused(moved) }
    }

    /// Newest change first (Kelvin before white balance, dynamic range before ISO), and again while something differs:
    /// one setting can block another until it is back itself. Each must read exactly as before; what still differs
    /// ends up in `notRestored`.
    private func putSettingsBack() async {
        guard !undo.isEmpty else { return }
        let back = Array(undo.reversed())
        undo = []
        var wrong: [String] = []
        var linkLost = false
        for _ in 0..<3 where !linkLost {
            wrong = []
            for (i, w) in back.enumerated() {
                do {
                    if let problem = try await putBack(w) { wrong.append(problem) }
                } catch let e as CameraError where e.isLinkFailure {
                    // Nothing more can be asked: this one and every one after it are unconfirmed, whatever they are now.
                    wrong += back[i...].map { "\(Self.shouldBe($0)): not checked, \(e)" }
                    linkLost = true
                    break
                } catch {
                    wrong.append("\(Self.shouldBe(w)): \(error)")
                }
            }
            if wrong.isEmpty {
                let now = try? await read(back.map(\.propID))
                wrong = back.compactMap { Self.mismatch($0, now?.values[$0.propID], exactly: true) }
            }
            if wrong.isEmpty { log("settings put back"); return }
        }
        notRestored = wrong
        log("NOT put back: \(wrong.joined(separator: "; "))")
    }

    /// One old value, written back unless it is already there. Grain Off of a known size (6 or 7) can't be written as
    /// such: Off is written as 1 and takes the size written last, so when the camera holds the other size, a weak grain
    /// of the right size goes first (`VERIFIED-HW 2026-12-13`). If the link is lost between the two, grain may be left
    /// on: the error goes up, and the caller names this setting.
    private func putBack(_ w: PropWrite) async throws -> String? {
        let code = w.propID
        let now = try await read([code]).values[code]
        if Self.mismatch(w, now, exactly: true) == nil { return nil }
        guard code == LiveProps.grain.code, let large = Self.grainSize(w.bytes), Self.grainOff(w.bytes) else {
            return try await write(w)
        }
        if now.flatMap(Self.grainSize) != large {
            let first = PropWrite(propID: code, bytes: (large ? LiveGrain.weakLarge : LiveGrain.weakSmall).bytes)
            if let problem = try await write(first) { return "\(Self.shouldBe(w)): \(problem)" }
        }
        if let problem = try await write(PropWrite(propID: code, bytes: LiveGrain.off(large: nil).bytes)) {
            return "\(Self.shouldBe(w)): \(problem)"
        }
        return Self.mismatch(w, try await read([code]).values[code], exactly: true)
    }

    /// Grain size from D023: true = large. Nil for plain Off (1), whose size isn't told, and for what isn't grain.
    private static func grainSize(_ d: Data) -> Bool? {
        guard let v = try? LiveCodec.decode(d, as: .uint16), let g = LiveGrain(wire: v) else { return nil }
        switch g {
        case .off(let large): return large
        case .weakSmall, .strongSmall: return false
        case .weakLarge, .strongLarge: return true
        }
    }

    private static func grainOff(_ d: Data) -> Bool {
        (try? LiveCodec.decode(d, as: .uint16)).flatMap { LiveGrain(wire: $0) }?.isOff ?? false
    }

    private static func shouldBe(_ w: PropWrite) -> String {
        "\(LiveProbe.label(w.propID)) should be \(LiveProbe.describe(w.propID, w.bytes))"
    }

    /// Nil when the camera took it. The read-back may lag the write, so it gets a few tries.
    private func write(_ w: PropWrite) async throws -> String? {
        let r = try await retrying(LiveProbe.label(w.propID)) {
            try await transport.command(PTP.Op.setDevicePropValue, [UInt32(w.propID)], sending: w.bytes, timeout: timing.command)
        }
        guard r.isOK else { return LiveLook.refusalHint(w.propID, response: r.code) }
        var problem: String?
        for attempt in 0..<5 {
            if attempt > 0 { try await clock.sleep(for: timing.poll) }
            problem = Self.mismatch(w, try await read([w.propID]).values[w.propID])
            if problem == nil { break }
        }
        return problem
    }

    /// `exactly`: an old value put back must read as it was, grain size included. Only a grain read as plain Off (1),
    /// size untold, takes any Off. Without it, any Off matches Off, as a look asks for Off without a size.
    private static func mismatch(_ w: PropWrite, _ now: Data?, exactly: Bool = false) -> String? {
        let loose = !exactly || (w.propID == LiveProps.grain.code && grainOff(w.bytes) && grainSize(w.bytes) == nil)
        if let now, loose ? LiveLook.sameValue(w.propID, now, w.bytes) : now == w.bytes { return nil }
        let is_ = now.map { LiveProbe.describe(w.propID, $0) } ?? "unreadable"
        return "\(LiveProbe.label(w.propID)) is \(is_), not \(LiveProbe.describe(w.propID, w.bytes))"
    }

    // MARK: Wire

    /// Reads properties, asking again while the camera is busy; changes nothing. A property still busy after that is in
    /// `refused` with DeviceBusy, never in `values`.
    public func read(_ codes: [UInt16]) async throws -> LiveReadResult {
        var out = LiveReadResult(order: codes)
        for c in codes {
            let r = try await retrying("reading \(LiveHex.code(c))") {
                try await transport.command(PTP.Op.getDevicePropValue, [UInt32(c)], timeout: timing.command)
            }
            if r.isOK, !r.data.isEmpty { out.values[c] = r.data } else { out.refused[c] = r.code }
        }
        return out
    }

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
