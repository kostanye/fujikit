// One tethered frame against a fake GFX 100S: the order of the steps, what is deleted and when, and that the camera gets
// its control back whatever goes wrong.
import Foundation
import Testing
@testable import FujiKit

// Generous enough for a loaded machine running the whole suite.
private let fast = FujiTether.Timing(command: .seconds(15), download: .seconds(15), focus: .milliseconds(500),
                                     firstFile: .seconds(1), settle: .milliseconds(500), poll: .milliseconds(1), busyRetry: .zero)

private func connected(_ configure: (inout FakeTetherCamera.Config) -> Void = { _ in }) async throws -> (FujiTether, FakeTetherCamera) {
    var cfg = FakeTetherCamera.Config()
    configure(&cfg)
    let fake = FakeTetherCamera(config: cfg)
    let tether = FujiTether(transport: fake, timing: fast)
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

@Suite("Tethered frame")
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
        let (tether, fake) = try await connected { $0.focus = [1] }
        await #expect(throws: TetherError.focusTimeout) { try await tether.shoot { _ in URL(fileURLWithPath: "/") } }
        #expect(await fake.framesShot == 0)
        await expectReleased(fake)
    }

    @Test("No file after the release is an error, and control is returned")
    func noFile() async throws {
        let (tether, fake) = try await connected { $0.files = [] }
        await #expect(throws: TetherError.self) { try await tether.shoot { _ in URL(fileURLWithPath: "/") } }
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

    @Test("A lost answer to the release is never repeated: the shutter may have fired")
    func releaseNotRepeated() async throws {
        let (tether, fake) = try await connected { $0.timeoutOn = PTP.Op.initiateCapture }
        await #expect(throws: CameraError.self) { try await tether.shoot { _ in URL(fileURLWithPath: "/") } }
        // The half press and the attempt to let it go.
        #expect(await fake.ops.filter { $0 == PTP.Op.initiateCapture }.count == 2)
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

    @Test("Files that were there before are neither downloaded nor deleted")
    func alreadyThere() async throws {
        let (tether, fake) = try await connected { $0.alreadyThere = [7, 9] }
        try await withFolder { out in
            let frame = try await tether.shoot { try out.store($0) }
            #expect(frame.alreadyThere == 2)
            #expect(frame.saved.count == 2)
        }
        #expect(await fake.handlesInCamera == [7, 9])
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
        var cfg = FakeTetherCamera.Config()
        cfg.focus = [1]
        let fake = FakeTetherCamera(config: cfg)
        var timing = fast
        timing.focus = .seconds(60)
        let tether = FujiTether(transport: fake, timing: timing)
        try await tether.connect()
        let task = Task { try await tether.shoot { _ in URL(fileURLWithPath: "/") } }
        while await !fake.halfPressed { try await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await fake.framesShot == 0)
        await expectReleased(fake)
    }

    @Test("The wrong connection mode is refused before anything is sent", arguments: [6, 8])
    func wrongMode(mode: Int) async throws {
        var cfg = FakeTetherCamera.Config()
        cfg.usbMode = mode
        let fake = FakeTetherCamera(config: cfg)
        await #expect(throws: TetherError.self) { try await FujiTether(transport: fake, timing: fast).connect() }
        #expect(await !fake.ops.contains(PTP.Op.setDevicePropValue))
    }

    @Test("A body without a USB release is refused")
    func noCapture() async throws {
        var cfg = FakeTetherCamera.Config()
        cfg.offersCapture = false
        let fake = FakeTetherCamera(config: cfg)
        await #expect(throws: TetherError.self) { try await FujiTether(transport: fake, timing: fast).connect() }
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

    @Test("File names are the body and the local time")
    func stem() throws {
        let date = Date(timeIntervalSince1970: 1_797_168_146)
        let utc = try #require(TimeZone(identifier: "UTC"))
        #expect(TetherFolder.stem(model: "GFX100S", date: date, timeZone: utc) == "GFX100S-20261213-132226")
        #expect(TetherFolder.stem(model: "X/../T5", date: date, timeZone: utc) == "XT5-20261213-132226")
    }
}
