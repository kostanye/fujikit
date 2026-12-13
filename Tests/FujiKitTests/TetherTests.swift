// One tethered frame against a fake GFX 100S: the order of the steps, what is deleted and when, and that the camera gets
// its control back whatever goes wrong.
import Foundation
import Synchronization
import Testing
@testable import FujiKit

/// Virtual time: a sleep moves it on at once, so every deadline is a number of polls, whatever the machine's load.
private final class TestClock: TetherClock {
    private let elapsed = Mutex<Duration>(.zero)
    /// A sleep never ends by itself, only by cancellation.
    private let stalls: Bool

    init(stalls: Bool = false) { self.stalls = stalls }

    var now: Duration { elapsed.withLock { $0 } }

    func sleep(for duration: Duration) async throws {
        if stalls { try await Task.sleep(for: .seconds(86_400)) }
        try Task.checkCancellation()
        elapsed.withLock { $0 += duration }
        await Task.yield()
    }
}

private func tether(_ fake: FakeTetherCamera, _ clock: TestClock = TestClock()) -> FujiTether {
    FujiTether(transport: fake, timing: .camera, clock: clock)
}

private func connected(_ configure: (inout FakeTetherCamera.Config) -> Void = { _ in },
                       clock: TestClock = TestClock()) async throws -> (FujiTether, FakeTetherCamera) {
    var cfg = FakeTetherCamera.Config()
    configure(&cfg)
    let fake = FakeTetherCamera(config: cfg)
    let tether = tether(fake, clock)
    try await tether.connect(timeout: .seconds(5))
    return (tether, fake)
}

private func withFolder<T>(_ body: (TetherFolder) async throws -> T) async throws -> T {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tether-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    return try await body(TetherFolder(folder: dir, stem: "GFX100S-20261213-132226"))
}

private func names(_ f: TetherFolder) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: f.folder.path)) ?? []).sorted()
}

/// Control is with the camera and no button is held.
private func expectReleased(_ fake: FakeTetherCamera) async {
    #expect(await fake.priority == 1)
    #expect(await fake.halfPressed == false)
}

@Suite("Tethered frame", .timeLimit(.minutes(1)))
struct TetherTests {
    @Test("RAW and JPEG are saved side by side, then deleted from the camera")
    func rawAndJPEG() async throws {
        let (tether, fake) = try await connected()
        try await withFolder { out in
            let frame = try await tether.shoot { try out.store($0) }
            #expect(names(out) == ["GFX100S-20261213-132226.JPG", "GFX100S-20261213-132226.RAF"])
            #expect(frame.saved.map(\.kind) == [.raf, .jpeg])
            #expect(frame.saved.map(\.deletedFromCamera) == [true, true])
            let raf = try Data(contentsOf: try #require(frame.saved.first).url)
            #expect(raf == FakeRawConvCamera.tinyRAF(model: "GFX100S"))
        }
        #expect(await fake.framesShot == 1)
        #expect(await fake.releases == [0x0200, 0x0304])
        #expect(await fake.handlesInCamera.isEmpty)
        await expectReleased(fake)
    }

    @Test("Focus status 4, as a GFX 100S answers, and an unreadable connection mode don't stop the frame")
    func otherAnswers() async throws {
        let (tether, fake) = try await connected { $0.focus = [1, 4]; $0.usbMode = nil }
        try await withFolder { out in
            let frame = try await tether.shoot { try out.store($0) }
            #expect(frame.saved.count == 2)
        }
        #expect(await fake.framesShot == 1)
        await expectReleased(fake)
    }

    @Test("Failed focus: no picture, button let go, control returned")
    func focusFails() async throws {
        let (tether, fake) = try await connected { $0.focus = [1, 3] }
        await #expect(throws: TetherError.focusFailed) { try await tether.shoot { _ in URL(fileURLWithPath: "/") } }
        #expect(await fake.framesShot == 0)
        #expect(await fake.releases == [0x0200, 0x0004])
        await expectReleased(fake)
    }

    @Test("Focus that never ends is given up")
    func focusHangs() async throws {
        let clock = TestClock()
        let (tether, fake) = try await connected({ $0.focus = [1] }, clock: clock)
        await #expect(throws: TetherError.focusTimeout) { try await tether.shoot { _ in URL(fileURLWithPath: "/") } }
        #expect(clock.now >= FujiTether.Timing.camera.focus)
        #expect(await fake.framesShot == 0)
        await expectReleased(fake)
    }

    @Test("No file after the release is an error, and control is returned")
    func noFile() async throws {
        let clock = TestClock()
        let (tether, fake) = try await connected({ $0.files = [] }, clock: clock)
        await #expect(throws: TetherError.noFile(waited: .seconds(30) + .microseconds(3906 * 2))) {
            try await tether.shoot { _ in URL(fileURLWithPath: "/") }
        }
        #expect(clock.now >= .seconds(30))
        #expect(await fake.framesShot == 1)
        await expectReleased(fake)
    }

    @Test("A file that can't be stored stays in the camera; the other one is still saved")
    func storeFails() async throws {
        let (tether, fake) = try await connected()
        try await withFolder { out in
            do {
                _ = try await tether.shoot { file in
                    if file.kind == .raf { throw CameraError.invalid("disk full") }
                    return try out.store(file)
                }
                Issue.record("should have failed")
            } catch let TetherError.incomplete(saved, failed) {
                #expect(saved.count == 1)
                #expect(failed.count == 1)
                #expect(failed[0].contains("disk full"))
            }
            #expect(names(out) == ["GFX100S-20261213-132226.JPG"])
        }
        #expect(await fake.handlesInCamera == [0x1000])
        await expectReleased(fake)
    }

    @Test("A short download is neither saved nor deleted")
    func truncated() async throws {
        let (tether, fake) = try await connected { $0.truncated = "DSCF0001.raf" }
        try await withFolder { out in
            await #expect(throws: TetherError.self) { try await tether.shoot { try out.store($0) } }
            #expect(names(out) == ["GFX100S-20261213-132226.JPG"])
        }
        #expect(await fake.deleted == [0x1001])
        await expectReleased(fake)
    }

    @Test("A lost link during the download stops there, without deleting anything")
    func linkLost() async throws {
        let (tether, fake) = try await connected { $0.timeoutOn = PTP.Op.getObject }
        await #expect(throws: TetherError.self) { try await tether.shoot { _ in URL(fileURLWithPath: "/") } }
        #expect(await fake.deleted.isEmpty)
        #expect(await fake.ops.filter { $0 == PTP.Op.getObject }.count == 1)
        await expectReleased(fake)
    }

    @Test("A lost answer to the half press is not repeated, and the button is let go")
    func halfPressNotRepeated() async throws {
        let (tether, fake) = try await connected { $0.timeoutOn = PTP.Op.initiateCapture }
        await #expect(throws: CameraError.self) { try await tether.shoot { _ in URL(fileURLWithPath: "/") } }
        // The half press and the attempt to let it go.
        #expect(await fake.ops.filter { $0 == PTP.Op.initiateCapture }.count == 2)
        #expect(await fake.priority == 1)
    }

    @Test("A lost answer to the shutter release is never repeated: the shutter may have fired")
    func releaseNotRepeated() async throws {
        let (tether, fake) = try await connected { $0.timeoutOnRelease = LiveRelease.fullPressReleaseHalf }
        await #expect(throws: CameraError.self) { try await tether.shoot { _ in URL(fileURLWithPath: "/") } }
        #expect(await fake.releases == [0x0200, 0x0304, 0x0004])
        #expect(await fake.framesShot == 1)
        #expect(await fake.priority == 1)
    }

    @Test("Nothing is deleted from a memory card, or when asked to keep", arguments: [(UInt16(4), false), (UInt16(3), true)])
    func keeps(storage: UInt16, keep: Bool) async throws {
        let (tether, fake) = try await connected { $0.storageType = storage }
        try await withFolder { out in
            let frame = try await tether.shoot(keepInCamera: keep) { try out.store($0) }
            #expect(frame.saved.count == 2)
            #expect(frame.saved.map(\.deletedFromCamera) == [false, false])
        }
        #expect(await fake.deleted.isEmpty)
    }

    @Test("Files that were there before are neither downloaded nor deleted, even if the first list is busy",
          arguments: [0, 1, 3])
    func alreadyThere(busyLists: Int) async throws {
        let (tether, fake) = try await connected { $0.alreadyThere = [7, 9]; $0.busy = [PTP.Op.getObjectHandles: busyLists] }
        try await withFolder { out in
            let frame = try await tether.shoot { try out.store($0) }
            #expect(frame.alreadyThere == 2)
            #expect(frame.saved.count == 2)
        }
        #expect(await fake.handlesInCamera == [7, 9])
        #expect(await fake.deleted == [0x1000, 0x1001])
    }

    @Test("No list of the files already there: no half press, nothing deleted, control returned")
    func listStaysBusy() async throws {
        let (tether, fake) = try await connected { $0.alreadyThere = [7]; $0.busy = [PTP.Op.getObjectHandles: 1_000] }
        await #expect(throws: TetherError.refused("to list the files already in it, so no picture was taken",
                                                 code: PTP.Response.deviceBusy)) {
            try await tether.shoot { _ in URL(fileURLWithPath: "/") }
        }
        #expect(await fake.releases.isEmpty)
        #expect(await fake.deleted.isEmpty)
        await expectReleased(fake)
    }

    @Test("A camera busy writing the next file is waited for")
    func busyWhileWriting() async throws {
        // 10 s of busy answers, five times `settle`.
        let (tether, fake) = try await connected { $0.busyAfterFirstFile = 100 }
        try await withFolder { out in
            let frame = try await tether.shoot { try out.store($0) }
            #expect(frame.saved.map(\.kind) == [.raf, .jpeg])
        }
        #expect(await fake.handlesInCamera.isEmpty)
    }

    @Test("A camera that stays busy is an error that says a file may still be in it")
    func busyTooLong() async throws {
        let clock = TestClock()
        let (tether, fake) = try await connected({ $0.busyAfterFirstFile = 100_000 }, clock: clock)
        try await withFolder { out in
            do {
                _ = try await tether.shoot { try out.store($0) }
                Issue.record("should have failed")
            } catch let TetherError.incomplete(saved, failed) {
                #expect(saved.count == 1)
                #expect(failed.count == 1)
                #expect(failed[0].contains("may be there"))
            }
            #expect(names(out) == ["GFX100S-20261213-132226.RAF"])
        }
        let timing = FujiTether.Timing.camera
        #expect(clock.now >= timing.firstFile + timing.busyLimit)
        #expect(clock.now < timing.firstFile + timing.busyLimit + .seconds(1))
        await expectReleased(fake)
    }

    @Test("DeviceBusy is waited out everywhere")
    func busy() async throws {
        let (tether, fake) = try await connected {
            $0.busy = [0x1001: 1, 0x1007: 3, 0x1008: 2, 0x1009: 2, 0x100B: 2, 0x100E: 2, 0x1016: 2]
        }
        try await withFolder { out in
            let frame = try await tether.shoot { try out.store($0) }
            #expect(frame.saved.count == 2)
            #expect(frame.saved.map(\.deletedFromCamera) == [true, true])
        }
        #expect(await fake.framesShot == 1)
        await expectReleased(fake)
    }

    @Test("Cancelling while focusing still lets go and returns control")
    func cancelled() async throws {
        let (tether, fake) = try await connected({ $0.focus = [1] }, clock: TestClock(stalls: true))
        let task = Task { try await tether.shoot { _ in URL(fileURLWithPath: "/") } }
        while await !fake.halfPressed { await Task.yield() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await fake.framesShot == 0)
        await expectReleased(fake)
    }

    @Test("Cancelling during the half press stops before the shutter, even if focus is already there")
    func cancelledBeforeRelease() async throws {
        let (tether, fake) = try await connected { $0.focus = [2]; $0.holdHalfPress = true }
        let task = Task { try await tether.shoot { _ in URL(fileURLWithPath: "/") } }
        while await !fake.isHolding { await Task.yield() }
        task.cancel()
        await fake.letGo()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await fake.framesShot == 0)
        #expect(await fake.releases == [0x0200, 0x0004])
        await expectReleased(fake)
    }

    @Test("The wrong connection mode is refused before anything is sent", arguments: [6, 8])
    func wrongMode(mode: Int) async throws {
        var cfg = FakeTetherCamera.Config()
        cfg.usbMode = mode
        let fake = FakeTetherCamera(config: cfg)
        await #expect(throws: TetherError.self) { try await tether(fake).connect() }
        #expect(await !fake.ops.contains(PTP.Op.setDevicePropValue))
    }

    @Test("A busy connection mode is read again, and the wrong one still refused")
    func wrongModeAfterBusy() async throws {
        var cfg = FakeTetherCamera.Config()
        cfg.usbMode = 6
        cfg.busy = [PTP.Op.getDevicePropValue: 2]
        let fake = FakeTetherCamera(config: cfg)
        await #expect(throws: TetherError.wrongMode("it is in USB RAW CONV./BACKUP RESTORE")) { try await tether(fake).connect() }
        #expect(await !fake.ops.contains(PTP.Op.setDevicePropValue))
    }

    @Test("A connection mode the camera won't tell is refused, unless it is DevicePropNotSupported",
          arguments: [(1_000, nil), (0, PTP.Response.generalError), (0, PTP.Response.accessDenied)] as [(Int, UInt16?)])
    func modeUnknown(busy: Int, refusal: UInt16?) async throws {
        var cfg = FakeTetherCamera.Config()
        cfg.busy = [PTP.Op.getDevicePropValue: busy]
        if let refusal { cfg.refuse = [PTP.Op.getDevicePropValue: refusal] }
        let fake = FakeTetherCamera(config: cfg)
        await #expect(throws: TetherError.self) { try await tether(fake).connect() }
        #expect(await !fake.ops.contains(PTP.Op.setDevicePropValue))
    }

    @Test("A body without a USB release is refused")
    func noCapture() async throws {
        var cfg = FakeTetherCamera.Config()
        cfg.offersCapture = false
        let fake = FakeTetherCamera(config: cfg)
        await #expect(throws: TetherError.self) { try await tether(fake).connect() }
    }

    @Test("Storing never replaces a file and leaves no temporary files")
    func neverOverwrites() async throws {
        try await withFolder { out in
            let file = FujiTether.File(handle: 1, cameraName: "DSCF0001.jpg", kind: .jpeg, data: Data([0xFF, 0xD8, 0xFF, 1]))
            let a = try out.store(file)
            let b = try out.store(file)
            #expect(a != b)
            #expect(names(out) == ["GFX100S-20261213-132226-2.JPG", "GFX100S-20261213-132226.JPG"])
        }
    }

    @Test("A frame keeps one name for RAW and JPEG when its first choice is taken")
    func oneNamePerFrame() async throws {
        let (tether, _) = try await connected()
        try await withFolder { first in
            try FileManager.default.createDirectory(at: first.folder, withIntermediateDirectories: true)
            try Data([1]).write(to: first.folder.appendingPathComponent("GFX100S-20261213-132226.RAF"))
            let out = TetherFolder(folder: first.folder, stem: first.stem)
            #expect(out.stem == "GFX100S-20261213-132226-2")
            _ = try await tether.shoot { try out.store($0) }
            #expect(names(out) == ["GFX100S-20261213-132226-2.JPG", "GFX100S-20261213-132226-2.RAF",
                                   "GFX100S-20261213-132226.RAF"])
        }
    }

    @Test("File names are the body and the local time")
    func stem() throws {
        let date = Date(timeIntervalSince1970: 1_797_168_146)
        let utc = try #require(TimeZone(identifier: "UTC"))
        #expect(TetherFolder.stem(model: "GFX100S", date: date, timeZone: utc) == "GFX100S-20261213-132226")
        #expect(TetherFolder.stem(model: "X/../T5", date: date, timeZone: utc) == "XT5-20261213-132226")
    }
}

// MARK: - Settings for the frame

private func look(_ change: (inout Recipe) -> Void = { _ in }) -> Recipe {
    var r = Recipe(name: "Test", filmSim: .classicChrome, grain: .weakSmall, colorChrome: .strong, colorChromeFxBlue: .weak,
                   whiteBalance: .auto, kelvin: 0, wbShiftR: 2, wbShiftB: -4, dynamicRange: .dr400, highlight: -1, shadow: -1,
                   color: 2, sharpness: -2, noiseReduction: -4, clarity: 0, why: "")
    change(&r)
    return r
}

private let nowhere: @Sendable (FujiTether.File) async throws -> URL = { _ in URL(fileURLWithPath: "/") }

/// The camera's settings are as they were before the frame.
private func expectUntouched(_ fake: FakeTetherCamera) async {
    #expect(await fake.config.settings == FakeTetherCamera.sampleSettings())
}

/// The reasons of a `settingsRefused`; any other outcome is recorded as a failure.
private func refusal(_ body: () async throws -> Void) async -> [String] {
    do {
        try await body()
        Issue.record("should have failed")
    } catch let TetherError.settingsRefused(why) {
        return why
    } catch {
        Issue.record("expected settingsRefused, got \(error)")
    }
    return []
}

/// Stands between the tether and the fake camera, for what the fake doesn't play by itself.
private actor Tap: PTPTransport {
    let fake: FakeTetherCamera
    /// The next write to this property reaches the camera, but its answer is lost.
    private var loseAnswerTo: UInt16?
    /// What D037 reads once the computer has control (D207 = 2), as if the dial was turned just then.
    private let dialInControl: Data?
    private var inControl = false
    /// Every property read and write fails, as when the cable is pulled.
    private var cut = false
    /// The cable is pulled right after the camera takes this write.
    private let cutAfter: PropWrite?

    init(_ fake: FakeTetherCamera, loseAnswerTo: UInt16? = nil, dialInControl: Data? = nil, cutAfter: PropWrite? = nil) {
        self.fake = fake
        self.loseAnswerTo = loseAnswerTo
        self.dialInControl = dialInControl
        self.cutAfter = cutAfter
    }

    func pullCable() { cut = true }

    func open(timeout: Duration) async throws { try await fake.open(timeout: timeout) }
    func close() async { await fake.close() }

    func transact(_ op: UInt16, params: [UInt32], dataOut: Data?, timeout: Duration?) async throws -> PTPResult {
        let prop = UInt16(truncatingIfNeeded: params.first ?? 0)
        let onProperty = op == PTP.Op.getDevicePropValue || op == PTP.Op.setDevicePropValue
        if cut, onProperty { throw CameraError.disconnected("cable pulled") }
        if op == PTP.Op.getDevicePropValue, prop == LiveProps.shootingMode.code, inControl, let d = dialInControl {
            return PTPResult(code: PTP.Response.ok, data: d)
        }
        let r = try await fake.transact(op, params: params, dataOut: dataOut, timeout: timeout)
        if op == PTP.Op.setDevicePropValue, r.isOK {
            if prop == LiveProps.priorityMode.code, let d = dataOut { inControl = LE.u16([UInt8](d), 0) == LivePriority.pc.rawValue }
            if prop == loseAnswerTo {
                loseAnswerTo = nil
                throw CameraError.timeout("PTP 0x1016")
            }
            if let c = cutAfter, prop == c.propID, dataOut == c.bytes { cut = true }
        }
        return r
    }
}

private func connected(through tap: Tap) async throws -> FujiTether {
    let tether = FujiTether(transport: tap, timing: .camera, clock: TestClock())
    try await tether.connect(timeout: .seconds(5))
    return tether
}

@Suite("Settings for a tethered frame", .timeLimit(.minutes(1)))
struct ShootSettingsTests {
    @Test("Exposure applies to the frame and is put back")
    func exposure() async throws {
        let (tether, fake) = try await connected()
        let want = ShootSettings(iso: .iso(800), shutter: 4921, aperture: 2.8, compensation: -2)
        let frame = try await tether.shoot(settings: want.writes(), store: nowhere)
        let shot = try #require(await fake.shotWith.first)
        #expect(shot[0x500F] == PTPPack.u32(800))
        #expect(shot[0x5007] == PTPPack.u16(280))
        #expect(shot[0x500D] == PTPPack.u32(4921))
        #expect(shot[0x5010] == PTPPack.i16(-667))
        #expect(frame.notRestored.isEmpty)
        await expectUntouched(fake)
        await expectReleased(fake)
    }

    @Test("Only what differs is written, and put back")
    func onlyDifferences() async throws {
        let (tether, fake) = try await connected()
        _ = try await tether.shoot(settings: ShootSettings(recipe: look { $0.filmSim = .provia }).writes(), store: nowhere)
        #expect(await fake.settingWrites == [0xD001, 0xD001])
        await expectUntouched(fake)
    }

    @Test("A look with Kelvin, and a low ISO that DR400 blocks, go on and come off in an order the camera takes")
    func gates() async throws {
        let (tether, fake) = try await connected()
        let recipe = look { $0.filmSim = .velvia; $0.whiteBalance = .kelvin; $0.kelvin = 5600; $0.dynamicRange = .dr100; $0.highlight = 1 }
        let frame = try await tether.shoot(settings: ShootSettings(iso: .iso(100), recipe: recipe).writes(), store: nowhere)
        let shot = try #require(await fake.shotWith.first)
        #expect(shot[0x500F] == PTPPack.u32(100))
        #expect(shot[0xD007] == PTPPack.u16(100))
        #expect(shot[0xD017] == PTPPack.u16(5600))
        #expect(frame.notRestored.isEmpty)
        await expectUntouched(fake)
    }

    @Test("A refused or ignored setting: no picture, and the others are put back", arguments: [true, false])
    func refused(ignored: Bool) async throws {
        let (tether, fake) = try await connected {
            if ignored { $0.ignoreWrite = 0x500D } else { $0.refuseWrite = 0x500D }
        }
        let want = ShootSettings(iso: .iso(800), shutter: 4921)
        do {
            _ = try await tether.shoot(settings: want.writes(), store: nowhere)
            Issue.record("should have failed")
        } catch let TetherError.settingsRefused(why) {
            #expect(why.count == 1)
            #expect(why.first?.contains("shutter speed") == true)
        }
        #expect(await fake.framesShot == 0)
        #expect(await fake.releases.isEmpty)
        await expectUntouched(fake)
        await expectReleased(fake)
    }

    @Test("A setting a later one moved: no picture, and both are put back")
    func movedByLater() async throws {
        let (tether, fake) = try await connected { $0.alsoSets = [0x500D: (0x500F, PTPPack.u32(1600))] }
        let why = await refusal {
            _ = try await tether.shoot(settings: ShootSettings(iso: .iso(800), shutter: 4921).writes(), store: nowhere)
        }
        #expect(why.count == 1)
        #expect(why.first?.hasPrefix(LiveProbe.label(0x500F)) == true)
        #expect(await fake.framesShot == 0)
        await expectUntouched(fake)
        await expectReleased(fake)
    }

    @Test("A setting that can't be read first is never written: there would be no way back")
    func unreadableBefore() async throws {
        let (tether, fake) = try await connected { $0.busyReads = [0x500D: 1_000] }
        let why = await refusal {
            _ = try await tether.shoot(settings: ShootSettings(iso: .iso(800), shutter: 4921).writes(), store: nowhere)
        }
        #expect(why == ["\(LiveProbe.label(0x500D)) can't be read"])
        #expect(await fake.settingWrites.isEmpty)
        #expect(await fake.framesShot == 0)
        await expectReleased(fake)
    }

    @Test("A busy read is asked again, not taken for an answer")
    func busyRead() async throws {
        let (tether, fake) = try await connected { $0.busyReads = [0x500F: 3] }
        let frame = try await tether.shoot(settings: ShootSettings(iso: .iso(800)).writes(), store: nowhere)
        #expect(await fake.shotWith.first?[0x500F] == PTPPack.u32(800))
        #expect(frame.notRestored.isEmpty)
        await expectUntouched(fake)
    }

    @Test("Settings are put back after failed focus")
    func focusFails() async throws {
        let (tether, fake) = try await connected { $0.focus = [3] }
        await #expect(throws: TetherError.focusFailed) {
            try await tether.shoot(settings: ShootSettings(iso: .iso(800)).writes(), store: nowhere)
        }
        await expectUntouched(fake)
        await expectReleased(fake)
    }

    @Test("Settings are put back when cancelled while focusing")
    func cancelledWhileFocusing() async throws {
        let (tether, fake) = try await connected({ $0.focus = [1] }, clock: TestClock(stalls: true))
        let writes = try ShootSettings(iso: .iso(800), recipe: look { $0.filmSim = .velvia }).writes()
        let task = Task { try await tether.shoot(settings: writes, store: nowhere) }
        while await !fake.halfPressed { await Task.yield() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await fake.framesShot == 0)
        await expectUntouched(fake)
        await expectReleased(fake)
    }

    @Test("Settings already written are put back when cancelled while another is being checked")
    func cancelledWhileApplying() async throws {
        let (tether, fake) = try await connected({ $0.ignoreWrite = 0x500D }, clock: TestClock(stalls: true))
        let writes = try ShootSettings(iso: .iso(800), shutter: 4921).writes()
        let task = Task { try await tether.shoot(settings: writes, store: nowhere) }
        while await !fake.settingWrites.contains(0x500D) { await Task.yield() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await fake.framesShot == 0)
        await expectUntouched(fake)
        await expectReleased(fake)
    }

    @Test("A setting that won't go back is named, with the frame")
    func notRestoredAfterFrame() async throws {
        let (tether, fake) = try await connected { $0.lockAfterFrame = 0x500F }
        let frame = try await tether.shoot(settings: ShootSettings(iso: .iso(800), shutter: 4921).writes(), store: nowhere)
        #expect(frame.saved.count == 2)
        #expect(frame.notRestored.count == 1)
        #expect(frame.notRestored.first?.contains("ISO") == true)
        #expect(await fake.config.settings[0x500D] == PTPPack.u32(3906))
        await expectReleased(fake)
    }

    @Test("A setting that won't go back is named, with the error")
    func notRestoredAfterError() async throws {
        let (tether, fake) = try await connected { $0.lockAfterFrame = 0x500F; $0.files = [] }
        do {
            _ = try await tether.shoot(settings: ShootSettings(iso: .iso(800)).writes(), store: nowhere)
            Issue.record("should have failed")
        } catch let TetherError.settingsNotRestored(what, after) {
            #expect(what.count == 1)
            #expect(what.first?.contains("ISO") == true)
            #expect(after.contains("no new file"))
        }
        await expectReleased(fake)
    }

    @Test("With the dial on a custom slot nothing is written", arguments: 1...7)
    func customSlot(n: Int) async throws {
        let (tether, fake) = try await connected { $0.dial = PTPPack.u16(n + 1) }
        await #expect(throws: TetherError.onCustomSlot(n)) {
            try await tether.shoot(settings: ShootSettings(iso: .iso(800)).writes(), store: nowhere)
        }
        #expect(await !fake.ops.contains(PTP.Op.setDevicePropValue))
        #expect(await fake.framesShot == 0)
    }

    @Test("A dial the camera doesn't clearly report as P, S, A or M: nothing is written",
          arguments: [nil, PTPPack.u16(0), PTPPack.u16(0xF0), PTPPack.u16(9), Data([1]), PTPPack.u32(1)] as [Data?])
    func dialUnclear(dial: Data?) async throws {
        let (tether, fake) = try await connected { $0.dial = dial }
        let why = await refusal {
            _ = try await tether.shoot(settings: ShootSettings(iso: .iso(800)).writes(), store: nowhere)
        }
        #expect(why.count == 1)
        #expect(why.first?.contains("D037") == true)
        #expect(await !fake.ops.contains(PTP.Op.setDevicePropValue))
    }

    @Test("A busy dial is asked again, and its answer counts")
    func dialBusy() async throws {
        let (tether, fake) = try await connected { $0.dial = PTPPack.u16(7); $0.busyReads = [0xD037: 3] }
        await #expect(throws: TetherError.onCustomSlot(6)) {
            try await tether.shoot(settings: ShootSettings(iso: .iso(800)).writes(), store: nowhere)
        }
        #expect(await !fake.ops.contains(PTP.Op.setDevicePropValue))
    }

    @Test("A dial that stays busy is not taken for an answer, not even for P, S, A or M")
    func dialStaysBusy() async throws {
        let (tether, fake) = try await connected { $0.busyReads = [0xD037: 1_000] }
        let why = await refusal {
            _ = try await tether.shoot(settings: ShootSettings(iso: .iso(800)).writes(), store: nowhere)
        }
        #expect(why.count == 1)
        #expect(why.first?.contains("D037") == true)
        #expect(await !fake.ops.contains(PTP.Op.setDevicePropValue))
    }

    @Test("The dial is read again once the computer has control: turned to C6 by then, nothing is written")
    func dialTurnedAfterControl() async throws {
        let fake = FakeTetherCamera()
        let tether = try await connected(through: Tap(fake, dialInControl: PTPPack.u16(7)))
        await #expect(throws: TetherError.onCustomSlot(6)) {
            try await tether.shoot(settings: ShootSettings(iso: .iso(800)).writes(), store: nowhere)
        }
        #expect(await fake.settingWrites.isEmpty)
        #expect(await fake.framesShot == 0)
        await expectReleased(fake)
    }

    @Test("A write whose answer is lost may have changed the setting: it is put back all the same")
    func lostAnswer() async throws {
        let fake = FakeTetherCamera()
        let tether = try await connected(through: Tap(fake, loseAnswerTo: 0x500F))
        await #expect(throws: CameraError.timeout("PTP 0x1016")) {
            try await tether.shoot(settings: ShootSettings(iso: .iso(800), shutter: 4921).writes(), store: nowhere)
        }
        #expect(await fake.settingWrites == [0x500F, 0x500F])   // not repeated: once to change, once to put back
        #expect(await fake.framesShot == 0)
        await expectUntouched(fake)
        await expectReleased(fake)
    }

    @Test("A link lost while putting back: every setting not confirmed is named, with its old value")
    func linkLostWhilePuttingBack() async throws {
        let fake = FakeTetherCamera()
        let tap = Tap(fake)
        let tether = try await connected(through: tap)
        let want = ShootSettings(iso: .iso(800), shutter: 4921, compensation: -2)
        let frame = try await tether.shoot(settings: want.writes()) { _ in
            await tap.pullCable()
            return URL(fileURLWithPath: "/")
        }
        #expect(frame.saved.count == 2)
        let old = FakeTetherCamera.sampleSettings()
        let expected = [0x5010, 0x500D, 0x500F].map { (c: UInt16) in "\(LiveProbe.label(c)) should be \(LiveProbe.describe(c, old[c]!))" }
        #expect(frame.notRestored.count == expected.count)
        for (line, start) in zip(frame.notRestored, expected) {
            #expect(line.hasPrefix(start))
            #expect(line.contains("not checked"))
        }
    }

    // MARK: Grain size

    /// A GFX 100S refuses 6 and 7, and Off reads back with the last size written (`VERIFIED-HW 2026-12-13`).
    @Test("The fake camera takes grain as a GFX 100S does")
    func fakeGrain() async throws {
        let fake = FakeTetherCamera()
        func write(_ v: Int) async throws -> UInt16 {
            try await fake.transact(PTP.Op.setDevicePropValue, params: [0xD023], dataOut: PTPPack.u16(v), timeout: nil).code
        }
        func grain() async -> Data? { await fake.config.settings[0xD023] }
        #expect(try await write(1) == PTP.Response.accessDenied)   // only once the computer has control
        _ = try await fake.transact(PTP.Op.setDevicePropValue, params: [0xD207], dataOut: PTPPack.u16(2), timeout: nil)
        for refused in [6, 7, 0, 8] { #expect(try await write(refused) == PTP.Response.invalidDevicePropValue) }
        #expect(await grain() == PTPPack.u16(2))
        #expect(try await write(1) == PTP.Response.ok)
        #expect(await grain() == PTPPack.u16(6))
        _ = try await write(4)
        _ = try await write(1)
        #expect(await grain() == PTPPack.u16(7))
        _ = try await write(2)
        _ = try await write(1)
        #expect(await grain() == PTPPack.u16(6))
    }

    @Test("Grain Off comes back with its own size after a look with grain of the other size",
          arguments: [(off: 7, look: Grain.weakSmall), (off: 6, look: Grain.strongLarge)])
    func grainSizeBack(off: Int, look grain: Grain) async throws {
        let (tether, fake) = try await connected { $0.settings[0xD023] = PTPPack.u16(off) }
        let frame = try await tether.shoot(settings: ShootSettings(recipe: look { $0.grain = grain }).writes(), store: nowhere)
        let shot = try #require(await fake.shotWith.first)
        #expect(shot[0xD023] == PTPPack.u16(grain == .weakSmall ? 2 : 5))
        #expect(frame.notRestored.isEmpty)
        #expect(await fake.config.settings[0xD023] == PTPPack.u16(off))
        await expectReleased(fake)
    }

    @Test("Grain Off that comes back with the wrong size is named, not taken for Off")
    func grainSizeNotBack() async throws {
        let (tether, fake) = try await connected { $0.settings[0xD023] = PTPPack.u16(7); $0.grainOffReads = 6 }
        let frame = try await tether.shoot(settings: ShootSettings(recipe: look()).writes(), store: nowhere)
        #expect(frame.saved.count == 2)
        #expect(frame.notRestored.count == 1)
        #expect(frame.notRestored.first?.hasPrefix(LiveProbe.label(0xD023)) == true)
        #expect(await fake.config.settings[0xD023] == PTPPack.u16(6))
        await expectReleased(fake)
    }

    @Test("A link lost between the two grain writes leaves grain on: it is named, not passed over")
    func grainLinkLostBetweenWrites() async throws {
        var cfg = FakeTetherCamera.Config()
        cfg.settings[0xD023] = PTPPack.u16(7)
        let fake = FakeTetherCamera(config: cfg)
        let tap = Tap(fake, cutAfter: PropWrite(propID: 0xD023, bytes: PTPPack.u16(4)))
        let tether = try await connected(through: tap)
        let frame = try await tether.shoot(settings: ShootSettings(recipe: look()).writes(), store: nowhere)
        #expect(frame.saved.count == 2)
        #expect(await fake.config.settings[0xD023] == PTPPack.u16(4))   // weak, large: on
        let grain = try #require(frame.notRestored.first { $0.hasPrefix(LiveProbe.label(0xD023)) })
        #expect(grain.contains(LiveProbe.describe(0xD023, PTPPack.u16(7))))
        #expect(grain.contains("not checked"))
    }

    // MARK: Image quality

    @Test("With one file from the camera, the frame says which image quality made it", arguments: [6, 2])
    func oneFileQuality(quality: Int) async throws {
        let (tether, _) = try await connected {
            $0.settings[0xD018] = PTPPack.u16(quality)
            $0.files = [("DSCF0001.jpg", FakeRawConvCamera.tinyJPEG(width: 8, height: 8))]
        }
        let frame = try await tether.shoot(store: nowhere)
        #expect(frame.saved.count == 1)
        #expect(frame.imageQuality == PTPPack.u16(quality))
    }

    @Test("With RAW and JPEG the image quality isn't asked for")
    func twoFilesQuality() async throws {
        let (tether, _) = try await connected()
        let frame = try await tether.shoot(store: nowhere)
        #expect(frame.saved.count == 2)
        #expect(frame.imageQuality == nil)
    }

    @Test("Image quality in words")
    func qualityWords() {
        #expect(LiveProbe.describe(0xD018, PTPPack.u16(6)) == "SUPERFINE (6)")
        #expect(LiveProbe.describe(0xD018, PTPPack.u16(2)) == "FINE (2)")
        #expect(LiveProbe.describe(0xD018, PTPPack.u16(7)) == "RAW+SUPERFINE (7)")
        #expect(LiveProbe.describe(0xD018, PTPPack.u16(9)) == "9")
    }

    @Test("A second frame while one is being taken is refused, and the first goes on")
    func secondShootRefused() async throws {
        let (tether, fake) = try await connected { $0.holdHalfPress = true; $0.refuseWrite = 0x500D }
        let first = Task { try await tether.shoot(settings: ShootSettings(iso: .iso(800)).writes(), store: nowhere) }
        while await !fake.isHolding { await Task.yield() }
        await #expect(throws: CameraError.invalid("a frame is already being taken")) {
            try await tether.shoot(settings: ShootSettings(shutter: 4921).writes(), store: nowhere)
        }
        #expect(await fake.priority == LivePriority.pc.rawValue)
        #expect(await fake.config.settings[0x500F] == PTPPack.u32(800))
        await fake.letGo()
        let frame = try await first.value
        #expect(frame.notRestored.isEmpty)
        #expect(await fake.framesShot == 1)
        await expectUntouched(fake)
        await expectReleased(fake)
    }

    @Test("A busy dial that then reads P, S, A or M lets the frame go on")
    func dialBusyThenFree() async throws {
        let (tether, fake) = try await connected { $0.busyReads = [0xD037: 3] }
        _ = try await tether.shoot(settings: ShootSettings(iso: .iso(800)).writes(), store: nowhere)
        #expect(await fake.framesShot == 1)
        await expectUntouched(fake)
    }

    @Test("Without settings the dial doesn't matter, and no setting is written")
    func customSlotPlainFrame() async throws {
        let (tether, fake) = try await connected { $0.dial = PTPPack.u16(7) }
        _ = try await tether.shoot(store: nowhere)
        #expect(await fake.framesShot == 1)
        #expect(await fake.settingWrites.isEmpty)
    }

    @Test("Reading the settings, as --show does, changes nothing")
    func readOnly() async throws {
        let (tether, fake) = try await connected()
        let read = try await tether.read(ShootSettings.showCodes)
        #expect(read.values[0x500D] == PTPPack.u32(3906))
        #expect(read.values[0xD037] == PTPPack.u16(1))
        #expect(read.values[0xD018] == PTPPack.u16(7))
        #expect(await !fake.ops.contains(PTP.Op.setDevicePropValue))
        #expect(await fake.priority == 1)
    }

    @Test("Codes outside exposure and look are refused")
    func foreignCode() async throws {
        let (tether, fake) = try await connected()
        await #expect(throws: CameraError.self) {
            try await tether.shoot(settings: [PropWrite(propID: FujiProp.slot, bytes: PTPPack.u16(1))], store: nowhere)
        }
        #expect(await !fake.ops.contains(PTP.Op.setDevicePropValue))
    }

    @Test("Command-line values")
    func parsing() throws {
        #expect(try ShootSettings.iso("400") == .iso(400))
        #expect(try ShootSettings.iso("auto2") == .autoPreset(2))
        #expect(try ShootSettings.shutter("1/250") == 3906)
        #expect(try ShootSettings.shutter("2s") == 2_000_000)
        #expect(try ShootSettings.aperture("f/2.8") == 2.8)
        #expect(try ShootSettings.compensation("+0.3") == 1)
        #expect(try ShootSettings.compensation("-0.67") == -2)
        for bad in ["", "fast", "-100", "auto9"] { #expect(throws: CameraError.self) { try ShootSettings.iso(bad) } }
        for bad in ["1/251", "0"] { #expect(throws: CameraError.self) { try ShootSettings.shutter(bad) } }
        for bad in ["nan", "0", "f/"] { #expect(throws: CameraError.self) { try ShootSettings.aperture(bad) } }
        for bad in ["0.5", "6", "nan"] { #expect(throws: CameraError.self) { try ShootSettings.compensation(bad) } }
    }
}
