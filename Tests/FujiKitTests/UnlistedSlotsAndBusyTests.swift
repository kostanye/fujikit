// A body that answers the slot block without listing it, and one that answers DeviceBusy (both: GFX100S fw 2.13).
import Foundation
import Testing
@testable import FujiKit

@Suite("Unlisted slot block and DeviceBusy")
struct UnlistedSlotsAndBusyTests {
    static let cursor = FujiProp.slot

    /// A GFX100S as it behaved on 2026-12-13: none of D18C…D1A5 listed, D18C answered, six slots.
    func gfx100s(_ more: @Sendable (isolated FakePTPCamera) -> Void = { _ in }) async -> FakePTPCamera {
        let fake = FakePTPCamera()
        await fake.configure {
            $0.model = "GFX100S"
            $0.firmware = "2.13"
            $0.advertised = [0x5001, FujiProp.usbMode]
            $0.answersSlotCursor = true
            $0.slotCount = 6
        }
        await fake.configure(more)
        return fake
    }

    func isNeedsUSBMode(_ error: any Error) -> Bool {
        if case CameraError.needsUSBMode = error { true } else { false }
    }

    // MARK: connect()

    @Test("D18C not listed but answered: slot editing is available, and only one read was sent to find out")
    func unlistedSlotBlockIsFound() async throws {
        let fake = await gfx100s()
        let cam = FujiCamera(transport: fake, timing: .immediate)
        try await cam.connect()
        #expect(await cam.canEditSlots)
        #expect(await fake.reads == [Self.cursor])
        #expect(await fake.writes.isEmpty)
    }

    @Test("D18C listed: connect doesn't probe")
    func listedSlotBlockIsNotProbed() async throws {
        let fake = FakePTPCamera()
        let cam = FujiCamera(transport: fake, timing: .immediate)
        try await cam.connect()
        #expect(await cam.canEditSlots)
        #expect(await fake.reads.isEmpty)
    }

    @Test("The probe waits out DeviceBusy")
    func probeRetriesWhileBusy() async throws {
        let fake = await gfx100s { $0.busyReads = [FujiProp.slot: 2] }
        let cam = FujiCamera(transport: fake, timing: .immediate)
        try await cam.connect()
        #expect(await cam.canEditSlots)
        #expect(await fake.reads == [Self.cursor, Self.cursor, Self.cursor])
        #expect(await fake.writes.isEmpty)
    }

    @Test("A probe that stays busy gives up: needsUSBMode, nothing written")
    func probeGivesUp() async throws {
        let fake = await gfx100s { $0.busyReads = [FujiProp.slot: 1000] }
        let cam = FujiCamera(transport: fake, timing: .immediate)
        await #expect { try await cam.connect() } throws: { isNeedsUSBMode($0) }
        #expect(await !cam.canEditSlots)
        #expect(await fake.reads.count == FujiCamera.busyRetries + 1)
        #expect(await fake.writes.isEmpty)
    }

    @Test("D18C neither listed nor answered: refused after one read")
    func refusedProbeIsNotRepeated() async throws {
        let fake = await gfx100s { $0.answersSlotCursor = false }
        let cam = FujiCamera(transport: fake, timing: .immediate)
        await #expect { try await cam.connect() } throws: { isNeedsUSBMode($0) }
        #expect(await fake.reads == [Self.cursor])
        #expect(await fake.writes.isEmpty)
    }

    @Test("Answering the probe opens reads only: an unverified body is still refused before any write")
    func probeDoesNotOpenTheWriteGate() async throws {
        for (model, firmware) in [("X-T4", "2.13"), ("GFX100S", "2.12")] {
            let fake = await gfx100s { $0.model = model; $0.firmware = firmware }
            let cam = FujiCamera(transport: fake, timing: .immediate)
            try await cam.connect()
            #expect(await cam.canEditSlots)
            await #expect(throws: CameraError.self, "\(model) \(firmware)") {
                try await USBQualification.run(cam, qualifyUnverifiedFirmware: true, host: "test", keepBackup: { _, _ in "unused" })
            }
            #expect(await fake.writes.isEmpty, "\(model) \(firmware)")
        }
    }

    // MARK: writeProp()

    func connected(_ fake: FakePTPCamera, log: EventLog = EventLog()) async throws -> FujiCamera {
        let cam = FujiCamera(transport: fake, timing: .immediate, log: { log.append($0) })
        try await cam.connect()
        return cam
    }

    @Test("A busy write is sent again, unchanged, until the camera takes it")
    func busyWriteIsRepeated() async throws {
        let fake = await gfx100s { $0.busyWrites = [FujiProp.slot: 2] }
        let log = EventLog()
        let cam = try await connected(fake, log: log)
        #expect(try await cam.writeProp(Self.cursor, PTPPack.u16(6)))
        #expect(await fake.writes == Array(repeating: PropWrite(propID: Self.cursor, bytes: PTPPack.u16(6)), count: 3))
        #expect(await fake.selected == 6)
        #expect(log.all.contains { $0.hasSuffix("accepted after 2 busy retries") })
    }

    @Test("A write that stays busy is reported as not accepted, and nothing was stored")
    func busyWriteGivesUp() async throws {
        let fake = await gfx100s { $0.busyWrites = [FujiProp.slot: 1000] }
        let log = EventLog()
        let cam = try await connected(fake, log: log)
        #expect(try await !cam.writeProp(Self.cursor, PTPPack.u16(6)))
        #expect(await fake.writes.count == FujiCamera.busyRetries + 1)
        #expect(await fake.selected == 1)
        #expect(log.all.contains { $0.hasSuffix("still busy after \(FujiCamera.busyRetries) busy retries") })
    }

    @Test("A refusal is final: never repeated, and never logged as accepted")
    func refusalIsNotRepeated() async throws {
        let fake = await gfx100s { $0.rejectProps = [FujiProp.sharpness] }
        let cam = try await connected(fake)
        #expect(try await !cam.writeProp(FujiProp.sharpness, PTPPack.u16(0)))
        #expect(await fake.writes.count == 1)

        let busyFirst = await gfx100s { $0.rejectProps = [FujiProp.sharpness]; $0.busyWrites = [FujiProp.sharpness: 1] }
        let log = EventLog()
        let cam2 = try await connected(busyFirst, log: log)
        #expect(try await !cam2.writeProp(FujiProp.sharpness, PTPPack.u16(0)))
        #expect(await busyFirst.writes.count == 2)
        #expect(log.all.contains { $0.hasSuffix("refused after 1 busy retries") })
        #expect(!log.all.contains { $0.contains("accepted") })
    }

    // MARK: A six-slot body, end to end

    @Test("GFX100S 2.13: six slots are backed up and the bar passes on C6, with a busy camera")
    func sixSlotBodyPassesTheBar() async throws {
        let fake = await gfx100s { $0.busyReads = [FujiProp.slot: 1]; $0.busyWrites = [FujiProp.slot: 2] }
        let before = await fake.slots
        let cam = try await connected(fake)
        let outcome = try await USBQualification.run(cam, qualifyUnverifiedFirmware: false, host: "test", keepBackup: { backup, _ in
            #expect(backup.slots.map(\.slot) == Array(1...6))
            return "unused"
        })
        #expect(outcome.record.result == .passedCurrentSession)
        #expect(outcome.record.target == "C6")
        #expect(await fake.slots == before, "C6 went back and C1–C5 never moved")
    }

    @Test("GFX100S 2.13 answering for five slots is a fault, not a smaller body")
    func missingSixthSlotIsAFault() async throws {
        let fake = await gfx100s { $0.slotCount = 5 }
        let cam = try await connected(fake)
        await #expect(throws: CameraError.self) { try await cam.readExistingSlots() }
        #expect(await fake.writes.allSatisfy { $0.propID == Self.cursor })
    }
}
