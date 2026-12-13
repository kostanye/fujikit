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
