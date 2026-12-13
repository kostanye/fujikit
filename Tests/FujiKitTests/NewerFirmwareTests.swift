import Foundation
import Testing
@testable import FujiKit

/// Groundwork for X100VI firmware newer than 1.10 (1.30 secure profile, 1.31 public, 1.32 preinstalled): settings-file
/// layouts as data, a read-only probe, the USB write gate and the qualification bar. Every write gate stays as strict.
@Suite("Newer firmware: layouts, probe, USB write gate, qualification")
struct NewerFirmwareTests {
    // MARK: Settings-file layouts

    @Test func layoutTableHoldsOnlyTheFw110File() throws {
        #expect(FujiSettingsFile.layouts.count == 1)
        let layout = try #require(FujiSettingsFile.layouts.first)
        #expect(layout.model == "X100VI" && layout.version == "0100" && layout.size == 70524 && layout.payloadStart == 0xA8)
        #expect(layout.firmware == ["1.10"] && layout.key == "X100VI-0100-70524@0xA8")
        #expect(FujiSettingsFile.fw110Size == 70524)
        let file = try FujiSettingsFile(FakeFujiBLECamera.sampleSettings())
        #expect(file.layout == layout && file.anchors == (0..<7).map { 0xF800 + $0 * 0x400 })
        // Everything that used to say "1.10" now reads the table, with the same answers.
        #expect(BLESlotWriter.supportedFirmware == ["1.10"])
        #expect(CameraCompatibility.hasSettingsDecoder(model: "X100VI", firmware: "1.10"))
        for firmware in ["1.11", "1.30", "1.31", "1.32", "Ver1.32"] {
            #expect(!CameraCompatibility.hasSettingsDecoder(model: "X100VI", firmware: firmware))
        }
    }

    @Test func anUnmappedLayoutIsRefusedAsNotMappedYetAndNeverPatched() throws {
        let newer = FakeFujiBLECamera.secureSampleSettings()
        let error = #expect(throws: SettingsFileError.self) { try FujiSettingsFile(newer) }
        let text = error.map { "\($0)" } ?? ""
        #expect(text.contains("not mapped yet") && text.contains("\(70524 + 1024) bytes") && text.contains("X100VI v0100 70524 bytes"))
        #expect(text.contains("settings-probe"))
        // Same size, another header version: keyed on the version too.
        var version = [UInt8](FakeFujiBLECamera.sampleSettings())
        version.replaceSubrange(0x10..<0x14, with: Array("0200".utf8))
        #expect(throws: SettingsFileError.self) { try FujiSettingsFile(bytes: version) }
        // The 1.10 file still patches exactly as before (golden vectors: LookPatchTests); an unmapped one never does.
        let trial = #expect(throws: BLESlotTrialLab.Refusal.self) {
            try BLESlotTrialLab.prepare(baseline: newer, placement: .init(slot: 7, recipe: FakeFujiBLECamera.sampleLooks[0]))
        }
        #expect(trial?.reason.contains("not mapped yet") == true)
    }

    // MARK: Probe

    @Test func probeReportsStructureWithoutSerialOrAuthority() throws {
        let p = FujiSettingsFile.probe(FakeFujiBLECamera.sampleSettings())
        #expect(p.magicOK && p.lengthConsistent && p.layout == "X100VI-0100-70524@0xA8" && p.namesPlausible && p.notes.isEmpty)
        #expect(p.records.count == 7 && p.records.first?.anchor == 0xF800 && p.records.first?.nameOffset == 0xF800 + 0x1E5)
        #expect(p.records.allSatisfy { $0.name == nil } && p.checksumConstant == 0xE5AE && p.checksumHighHalf == 0)
        let json = String(decoding: try JSONEncoder().encode(p), as: UTF8.self)
        #expect(!json.contains("DIALINREHEARSAL"))
        let named = FujiSettingsFile.probe(FakeFujiBLECamera.sampleSettings(), includeNames: true)
        #expect(named.records.map(\.name) == FakeFujiBLECamera.sampleLooks.map(\.slotName))

        // A newer-firmware file: another size, so not mapped; the last record counted back is filler, not a name.
        let newer = FujiSettingsFile.probe(FakeFujiBLECamera.secureSampleSettings())
        #expect(newer.layout == nil && newer.notes.contains { $0.hasPrefix("not mapped yet") })
        #expect(newer.size == 70524 + 1024 && newer.lengthConsistent && newer.checksumConstant == 0xE5AE)
        #expect(!newer.namesPlausible && newer.records.last?.zeroPaddedASCII == false && newer.records.first?.zeroPaddedASCII == true)
        #expect(FujiSettingsFile.probeChecksumAgreement([p, newer])?.hasPrefix("same K = 0xE5AE") == true)
        var bumped = [UInt8](FakeFujiBLECamera.sampleSettings())
        bumped[0x2000] &+= 1 // a payload byte changed without the checksum: the additive model no longer explains both
        #expect(FujiSettingsFile.probeChecksumAgreement([p, FujiSettingsFile.probe(Data(bumped))])?.hasPrefix("K differs") == true)
        #expect(FujiSettingsFile.probeChecksumAgreement([p]) == nil)
        let junk = FujiSettingsFile.probe(Data("not a settings backup".utf8))
        #expect(!junk.magicOK && junk.records.isEmpty && junk.layout == nil)
    }

    // MARK: USB write gate

    @Test func usbSlotWritesNeedVerifiedFirmware() throws {
        #expect(CameraCompatibility.usbVerifiedFirmware == ["X100VI": ["1.10", "1.31"], "X-E5": ["1.12"], "GFX100S": ["2.13"]])
        #expect(CameraCompatibility.usbWriteStatus(model: "FUJIFILM X100VI", firmware: "Ver1.10") == .verified)
        // X-E5: 1.12 only (#14, a native qualify-usb --full record with the restart check). Other X-E5 firmware stays read-only.
        // Every spelling the camera, a record or a user might use reaches the same entry (the key has a hyphen).
        for spelling in ["X-E5", "FUJIFILM X-E5", "XE5", "x-e5"] {
            #expect(CameraCompatibility.usbWriteStatus(model: spelling, firmware: "Ver1.12") == .verified, "\(spelling)")
        }
        #expect(CameraCompatibility.verifiedFirmware(model: "FUJIFILM X100VI") == ["1.10", "1.31"])
        #expect(try CameraCompatibility.requireUSBWrite(model: "X-E5", firmware: "1.12") == .verified)
        for firmware in ["1.11", "1.13", "2.00", "1.12.1", ""] {
            #expect(CameraCompatibility.usbWriteStatus(model: "X-E5", firmware: firmware) == .readOnly, "X-E5 \(firmware)")
        }
        let xe5 = #expect(throws: CameraError.self) { try CameraCompatibility.requireUSBWrite(model: "X-E5", firmware: "1.13") }
        #expect(xe5?.reason.contains("(writes verified on 1.12)") == true)
        // An X-E5 record must not leak to its predecessor: the X-E4 is still not even qualifiable.
        #expect(CameraCompatibility.usbWriteStatus(model: "X-E4", firmware: "1.12") == .unsupported)
        #expect(CameraCompatibility.usbWriteStatus(model: "X100VI", firmware: "Ver1.31") == .verified)
        #expect(try CameraCompatibility.requireUSBWrite(model: "X100VI", firmware: "1.31") == .verified)
        for firmware in ["1.11", "1.30", "1.32", "Ver1.32", "1.10.1", "1.31.1", ""] {
            #expect(CameraCompatibility.usbWriteStatus(model: "X100VI", firmware: firmware) == .readOnly, "\(firmware)")
        }
        // Other X-Processor 5 bodies: read-only until qualified, whatever the firmware. Older bodies: unsupported.
        #expect(CameraCompatibility.usbWriteStatus(model: "X-T5", firmware: "1.10") == .readOnly)
        #expect(CameraCompatibility.usbWriteStatus(model: "FUJIFILM X-T5", firmware: "4.32") == .readOnly)
        #expect(CameraCompatibility.usbWriteStatus(model: "GFX100S II", firmware: "1.00") == .readOnly)
        for older in ["X-T4", "X-E4", "X100V", "GFX100S", "", "X-T55"] {
            #expect(CameraCompatibility.usbWriteStatus(model: older, firmware: "1.10") == .unsupported, "\(older)")
        }
        #expect(CameraCompatibility.readOnlyNotice(firmware: "Ver1.31") == "firmware 1.31 is not verified for writes; read-only")
        let refused = #expect(throws: CameraError.self) { try CameraCompatibility.requireUSBWrite(model: "X100VI", firmware: "1.32") }
        #expect(refused?.reason.contains("X100VI firmware 1.32 is not verified for writes; read-only") == true)
        #expect(refused?.reason.contains("qualify-usb --qualify-unverified-firmware") == true)
        #expect(try CameraCompatibility.requireUSBWrite(model: "X100VI", firmware: "1.32", qualifying: true) == .readOnly)
        #expect(try CameraCompatibility.requireUSBWrite(model: "X100VI", firmware: "1.10") == .verified)
        // An X-T5 writes nowhere except through the qualification bar; an older body not even there.
        let xt5 = #expect(throws: CameraError.self) { try CameraCompatibility.requireUSBWrite(model: "X-T5", firmware: "4.32") }
        #expect(xt5?.reason.contains("X-T5 firmware 4.32 is not verified for writes; read-only (writes verified on none)") == true)
        #expect(try CameraCompatibility.requireUSBWrite(model: "X-T5", firmware: "4.32", qualifying: true) == .readOnly)
        let xt4 = #expect(throws: CameraError.self) { try CameraCompatibility.requireUSBWrite(model: "X-T4", firmware: "2.12", qualifying: true) }
        #expect(xt4?.reason.contains("qualify-usb doesn't run on it yet") == true && xt4?.reason.contains("Nothing was written") == true)
        // Readiness reads the same tables: USB colour looks on 1.10 only; Bluetooth decoding on a mapped layout only.
        func looks(_ firmware: String, _ transport: CameraReadiness.Transport) -> CameraReadiness.Support? {
            CameraReadiness.capabilities(model: "X100VI", firmware: firmware, transport: transport).first { $0.feature == .savedColorLooks }?.support
        }
        #expect(looks("1.10", .usb) == .hardwareTestedPath && looks("1.10", .bluetooth) == .experimentalPath)
        #expect(looks("1.31", .usb) == .hardwareTestedPath && looks("1.31", .bluetooth) == .unavailable)
        #expect(looks("1.30", .usb) == .unavailable && looks("1.32", .usb) == .unavailable && looks("1.32", .bluetooth) == .unavailable)
    }

    // MARK: Qualification bar

    private func connected(_ fake: FakePTPCamera) async throws -> FujiCamera {
        let cam = FujiCamera(transport: fake, timing: .immediate)
        try await cam.connect(timeout: .seconds(1))
        return cam
    }

    private func slots(_ fake: FakePTPCamera) async -> [Int: [UInt16: Data]] { await fake.slots }

    /// Keeps what the bar hands over, and when, as a real caller's durable save would.
    final class Kept: Sendable {
        let backup = LockedValue<SlotBackup?>(nil)
        let data = LockedValue<Data?>(nil)
        let at = LockedValue<ContinuousClock.Instant?>(nil)
        let calls = LockedValue(0)
        var keep: @Sendable (SlotBackup, Data) throws -> String {
            { [self] b, d in
                backup.value = b
                data.value = d
                at.value = .now
                calls.value += 1
                return "/private/test/qualify-backup.json"
            }
        }
    }

    @Test func withoutTheFlagUnverifiedFirmwareIsRefusedBeforeAnythingIsRead() async throws {
        let fake = FakePTPCamera()
        let cam = try await connected(fake)
        let kept = Kept()
        let error = await #expect(throws: CameraError.self) {
            try await USBQualification.run(cam, qualifyUnverifiedFirmware: false, host: "test", keepBackup: kept.keep)
        }
        #expect(error?.reason.contains("firmware 1.32 is not verified for writes; read-only") == true)
        let writes = await fake.writes, reads = await fake.reads
        #expect(writes.isEmpty && reads.isEmpty && kept.calls.value == 0)
    }

    @Test func theFlagRunsTheWholeBarOnC7AndLeavesEverySlotAsItWas() async throws {
        let fake = FakePTPCamera()
        let original = await slots(fake)
        let cam = try await connected(fake)
        let kept = Kept()
        let outcome = try await USBQualification.run(cam, qualifyUnverifiedFirmware: true, host: "test host", date: "2026-10-16",
                                                     keepBackup: kept.keep)
        let r = outcome.record
        #expect(r.result == .passedCurrentSession && outcome.ok && outcome.backupPath == "/private/test/qualify-backup.json")
        #expect(r.checks.write.result == .passed && r.checks.readback.result == .passed && r.checks.exactRestore.result == .passed)
        #expect(r.checks.restartPersistence.result == .notRun && !r.checks.allPassed)
        #expect(r.model == "X100VI" && r.firmware == "1.32" && r.profile == "X100VI-1.32" && !r.verifiedBeforeRun && r.target == "C7")
        // The backup came first, complete, with identity; the record binds to its exact bytes.
        let backup = try #require(kept.backup.value)
        let data = try #require(kept.data.value)
        #expect(backup.slots.map(\.slot) == Array(1...7) && backup.serial == "12345678" && backup.firmware == "1.32")
        #expect(try SlotBackup.decode(data) == backup && r.backupSHA256 == USBQualification.sha256(data))
        let firstWrite = await fake.commands.first { $0.op == PTP.Op.setDevicePropValue && $0.params.first != UInt32(FujiProp.slot) }
        #expect(try #require(kept.at.value) < (try #require(firstWrite)).at)
        // Only C7 was ever written, and every slot ends exactly as it started.
        #expect(await slots(fake) == original)
        #expect(await writesOutside(slot: 7, fake).isEmpty)
        // The record holds outcomes only, in the fixture shape.
        let json = String(decoding: try r.jsonData(), as: UTF8.self)
        #expect(!json.contains("12345678") && json.contains("\"schema_version\" : \"dialin.camera-hardware-evidence.v1\""))
        let object = try #require(try JSONSerialization.jsonObject(with: r.jsonData()) as? [String: Any])
        #expect(object["supervised"] as? Bool == true && object["backup_before_write"] as? Bool == true)
        #expect(Set((object["checks"] as? [String: Any])?.keys.map { $0 } ?? []) == ["write", "readback", "exact_restore", "restart_persistence"])
        #expect(keys(object).allSatisfy { $0.range(of: "serial|pairing|slots|hex|bytes", options: [.regularExpression, .caseInsensitive]) == nil })
    }

    @Test func verifiedFirmwareRunsTheSameBarWithoutTheFlag() async throws {
        let fake = FakePTPCamera()
        await fake.configure { $0.firmware = "1.10" }
        let outcome = try await USBQualification.run(try await connected(fake), qualifyUnverifiedFirmware: false, host: "test",
                                                     keepBackup: Kept().keep)
        #expect(outcome.record.result == .passedCurrentSession && outcome.record.verifiedBeforeRun)
    }

    @Test func aFailedReadbackStillRestoresC7AndIsNotQualified() async throws {
        let fake = FakePTPCamera()
        await fake.configure { $0.ignoreWrites = [FujiProp.highlight] }
        let original = await slots(fake)
        let outcome = try await USBQualification.run(try await connected(fake), qualifyUnverifiedFirmware: true, host: "test",
                                                     keepBackup: Kept().keep)
        let r = outcome.record
        #expect(r.result == .notQualified && !outcome.ok && r.checks.readback.result == .failed)
        #expect(r.checks.readback.detail.contains("0xd19d"))
        let after = await slots(fake)
        #expect(r.checks.exactRestore.result == .passed && after == original)
        #expect(r.next.contains("fuji restore <backup file> --slot 7 --qualify-unverified-firmware"))
    }

    @Test func aDisconnectAfterWritingBeganIsRecordedNotRetried() async throws {
        let fake = FakePTPCamera()
        await fake.configure { $0.disconnectOnWrite = 10 } // 7 backup cursor moves, C7's select and name, then the first property
        let outcome = try await USBQualification.run(try await connected(fake), qualifyUnverifiedFirmware: true, host: "test",
                                                     keepBackup: Kept().keep)
        let r = outcome.record
        #expect(r.result == .notQualified && r.checks.write.result == .failed && r.checks.exactRestore.result == .failed)
        #expect(r.checks.write.detail.hasPrefix("Stopped after writing may have begun"))
    }

    @Test func aBackupThatCannotBeKeptStopsBeforeAnyWrite() async throws {
        let fake = FakePTPCamera()
        let cam = try await connected(fake)
        await #expect(throws: CocoaError.self) {
            try await USBQualification.run(cam, qualifyUnverifiedFirmware: true, host: "test",
                                           keepBackup: { _, _ in throw CocoaError(.fileWriteNoPermission) })
        }
        #expect(await fake.writes.allSatisfy { $0.propID == FujiProp.slot })
    }

    @Test func anXT5RunsTheWholeBarButNoOtherWrite() async throws {
        let fake = FakePTPCamera()
        await fake.configure { $0.model = "X-T5"; $0.firmware = "4.32" }
        let original = await slots(fake)
        let kept = Kept()
        // Without the flag: refused before anything is read.
        let refused = await #expect(throws: CameraError.self) {
            try await USBQualification.run(try await connected(fake), qualifyUnverifiedFirmware: false, host: "test", keepBackup: kept.keep)
        }
        #expect(refused?.reason.contains("X-T5 firmware 4.32 is not verified for writes") == true)
        let refusedWrites = await fake.writes, refusedReads = await fake.reads
        #expect(refusedWrites.isEmpty && refusedReads.isEmpty && kept.calls.value == 0)
        // With it: the whole bar, C7 only, every slot back as it was, through the restart check.
        let first = try await USBQualification.run(try await connected(fake), qualifyUnverifiedFirmware: true, host: "test",
                                                   keepBackup: kept.keep)
        #expect(first.record.result == .passedCurrentSession && first.record.profile == "X-T5-4.32" && !first.record.verifiedBeforeRun)
        let backup = try #require(kept.backup.value), data = try #require(kept.data.value)
        let armed = try await USBQualification.restartCheck(try await connected(fake), record: first.record, backup: backup,
                                                            backupData: data, qualifyUnverifiedFirmware: true)
        let done = try await USBQualification.restartCheck(try await connected(fake), record: armed.record, backup: backup,
                                                           backupData: data, qualifyUnverifiedFirmware: true)
        #expect(done.record.result == .qualified && done.record.model == "X-T5" && done.record.firmware == "4.32")
        #expect(!done.record.next.contains("tests/fixtures") && done.record.next.contains("Add Camera issue"))
        #expect(await slots(fake) == original)
        #expect(await writesOutside(slot: 7, fake).isEmpty)
        // A passed bar opens nothing else.
        #expect(CameraCompatibility.usbWriteStatus(model: "X-T5", firmware: "4.32") == .readOnly)
    }

    /// Issue #14: an X-E5 whose last slot had no name. The camera reports that as 01 00 00, which used to read back
    /// as a "different name" after the restore and fail a run that had put everything back.
    @Test func aLastSlotWithNoNameIsPutBackAndPassesTheBar() async throws {
        for unnamed in [Data([1, 0, 0]), Data([0])] {
            let fake = FakePTPCamera()
            await fake.configure {
                $0.model = "X-E5"; $0.firmware = "1.12"
                $0.emptyNameIsOneNull = unnamed.count == 3
                $0.slots[7]?[FujiProp.name] = unnamed
            }
            let original = await slots(fake)
            let kept = Kept()
            let first = try await USBQualification.run(try await connected(fake), full: true, qualifyUnverifiedFirmware: true, host: "test",
                                                       keepBackup: kept.keep)
            #expect(first.record.checks.exactRestore.result == .passed, "\(first.record.checks.exactRestore.detail)")
            #expect(first.record.result == .passedCurrentSession && first.record.profile == "X-E5-1.12")
            #expect(first.record.toolVersion == MCPServer.serverVersion)
            let backup = try #require(kept.backup.value), data = try #require(kept.data.value)
            #expect(backup.slots.last?.name == "")
            let armed = try await USBQualification.restartCheck(try await connected(fake), record: first.record, backup: backup,
                                                                backupData: data, qualifyUnverifiedFirmware: true)
            let done = try await USBQualification.restartCheck(try await connected(fake), record: armed.record, backup: backup,
                                                               backupData: data, qualifyUnverifiedFirmware: true)
            #expect(done.record.result == .qualified)
            #expect(await slots(fake) == original)
        }
    }

    /// A name that is neither text nor empty can't be backed up, so it could not be put back: stop while reading.
    @Test func aSlotNameFujiKitCannotReadStopsBeforeAnyWrite() async throws {
        let fake = FakePTPCamera()
        await fake.configure { $0.model = "X-E5"; $0.firmware = "1.12"; $0.slots[3]?[FujiProp.name] = Data([0xFF, 0xFE, 0x41]) }
        let kept = Kept()
        let refused = await #expect(throws: CameraError.self) {
            try await USBQualification.run(try await connected(fake), qualifyUnverifiedFirmware: true, host: "test", keepBackup: kept.keep)
        }
        #expect(refused?.reason.contains("C3's name came back in a form FujiKit can't read (fffe41)") == true)
        #expect(await writesOutside(slot: 0, fake).isEmpty && kept.calls.value == 0)
    }

    @Test func anOlderBodyIsRefusedBeforeAnythingIsReadEvenWithTheFlag() async throws {
        let fake = FakePTPCamera()
        await fake.configure { $0.model = "X-T4"; $0.firmware = "2.12" }
        let kept = Kept()
        let refused = await #expect(throws: CameraError.self) {
            try await USBQualification.run(try await connected(fake), qualifyUnverifiedFirmware: true, host: "test", keepBackup: kept.keep)
        }
        #expect(refused?.reason.contains("qualify-usb doesn't run on it yet") == true)
        let refusedWrites = await fake.writes, refusedReads = await fake.reads
        #expect(refusedWrites.isEmpty && refusedReads.isEmpty && kept.calls.value == 0)
    }

    @Test func aBodyWithFourSlotsIsQualifiedOnC4() async throws {
        let fake = FakePTPCamera()
        await fake.configure { f in
            f.model = "X-S20"
            f.firmware = "3.10"
            f.slotCount = 4
            for s in 5...7 { f.slots[s] = nil }
        }
        let original = await slots(fake)
        let kept = Kept()
        let first = try await USBQualification.run(try await connected(fake), qualifyUnverifiedFirmware: true, host: "test",
                                                   keepBackup: kept.keep)
        let backup = try #require(kept.backup.value), data = try #require(kept.data.value)
        #expect(first.record.result == .passedCurrentSession && first.record.target == "C4" && first.record.targetSlot == 4)
        #expect(backup.slots.map(\.slot) == [1, 2, 3, 4])
        #expect(first.record.checks.exactRestore.detail.contains("all 4 slots matched"))
        let armed = try await USBQualification.restartCheck(try await connected(fake), record: first.record, backup: backup,
                                                            backupData: data, qualifyUnverifiedFirmware: true)
        #expect(armed.record.result == .restartPending)
        #expect(await fake.slots[4]?[FujiProp.name] == PTPPack.string(USBQualification.testLook.slotName))
        let done = try await USBQualification.restartCheck(try await connected(fake), record: armed.record, backup: backup,
                                                           backupData: data, qualifyUnverifiedFirmware: true)
        #expect(done.record.result == .qualified && done.record.target == "C4")
        #expect(await slots(fake) == original)
        #expect(await writesOutside(slot: 4, fake).isEmpty)
    }

    @Test func aSevenSlotBodyThatAnswersForFewerIsAFaultNotASmallerBody() async throws {
        // The X100VI has seven slots: a camera that stops answering at C7 must not get the test in C6.
        let fake = FakePTPCamera()
        await fake.configure { $0.slotCount = 6 }
        let kept = Kept()
        let refused = await #expect(throws: CameraError.self) {
            try await USBQualification.run(try await connected(fake), qualifyUnverifiedFirmware: true, host: "test", keepBackup: kept.keep)
        }
        #expect(refused?.reason.contains("X100VI has 7 custom slots") == true && kept.calls.value == 0)
        #expect(await writesOutside(slot: 0, fake).isEmpty, "only the edit cursor moved")
        // One refused select is a glitch, not a missing slot: the slot is asked again.
        let glitchy = FakePTPCamera()
        await glitchy.configure { $0.refuseNextSelects = 1 }
        let all = try await connected(glitchy).readExistingSlots()
        #expect(all.map(\.slot) == Array(1...7))
        // A hole in the middle is never a shorter list.
        let holed = FakePTPCamera()
        await holed.configure { $0.model = "X-S20"; $0.slots[3]?[FujiProp.name] = nil }
        let cam = try await connected(holed)
        await #expect(throws: CameraError.self) { try await cam.readExistingSlots() }
    }

    @Test func fullCoverageWritesEveryValueIntoTheLastSlotAndListsWhatTheCameraRefused() async throws {
        let fake = FakePTPCamera()
        // This body has no Reala Ace and no Auto Ambience white balance.
        await fake.configure { f in
            f.rejectValues = [FujiProp.filmSimulation: [PTPPack.u16(FujiFilmSim.realaAce)],
                              FujiProp.whiteBalance: [PTPPack.u16(FujiWB.ambiencePriority)]]
        }
        let original = await slots(fake)
        let kept = Kept()
        let outcome = try await USBQualification.run(try await connected(fake), full: true, qualifyUnverifiedFirmware: true, host: "test",
                                                     keepBackup: kept.keep)
        let r = outcome.record
        let c = try #require(r.coverage)
        #expect(r.result == .passedCurrentSession, "the four checks decide the result: \(r.checks) \(c.failed)")
        // Kelvin is left out: C7 isn't on a Kelvin white balance, so its stored Kelvin number couldn't be put back.
        #expect(c.result == .failed && c.filmSimulations.passed.count == 19 && c.whiteBalances.passed.count == WhiteBalance.allCases.count - 2)
        #expect(c.skipped == [USBQualification.kelvinSkipped] && !c.whiteBalances.passed.contains("Kelvin 5600"))
        #expect(c.filmSimulations.failed.count == 1 && c.filmSimulations.failed[0].hasPrefix("Reala Ace: "))
        #expect(c.whiteBalances.failed.count == 1 && c.whiteBalances.failed[0].hasPrefix("Auto Ambience: "))
        #expect(c.grain.passed.count == Grain.allCases.count && c.colorChrome.passed.count == 3 && c.colorChromeFxBlue.passed.count == 3)
        #expect(r.notCovered.contains("values other than the test look and those under coverage"))
        // Everything went into C7 and every slot is back as it was.
        #expect(await slots(fake) == original)
        #expect(await writesOutside(slot: 7, fake).isEmpty)
        // The record round-trips, and a record without coverage (every earlier record) still decodes.
        let again = try USBQualification.Record.decode(try r.jsonData())
        #expect(again == r)
        let json = String(decoding: try r.jsonData(), as: UTF8.self)
        #expect(json.contains("\"film_simulations\"") && !json.contains("12345678"))
        // A clean body: all pass.
        let clean = FakePTPCamera()
        let ok = try await USBQualification.run(try await connected(clean), full: true, qualifyUnverifiedFirmware: true, host: "test",
                                                keepBackup: Kept().keep)
        #expect(ok.record.coverage?.result == .passed && ok.record.coverage?.failed.isEmpty == true)
        #expect(ok.record.coverage?.passedCount == FilmSimulation.allCases.count + WhiteBalance.allCases.count - 1 + Grain.allCases.count + 6)
        // A body that reports the Kelvin number under every white balance (the X100VI): Kelvin is covered and the
        // slot's own hidden number comes back, also when the camera only takes it under the Kelvin white balance.
        for refusedOutsideKelvin in [false, true] {
            let hidden = FakePTPCamera()
            await hidden.configure { f in
                for s in 1...7 { f.slots[s]?[FujiProp.colorTemperature] = PTPPack.u16(5200) }
                f.rejectKelvinOutsideKelvinWB = refusedOutsideKelvin
            }
            let start = await slots(hidden)
            let h = try await USBQualification.run(try await connected(hidden), full: true, qualifyUnverifiedFirmware: true, host: "test",
                                                   keepBackup: Kept().keep)
            #expect(h.record.result == .passedCurrentSession, "\(refusedOutsideKelvin): \(h.record.checks.exactRestore.detail)")
            #expect(h.record.coverage?.skipped.isEmpty == true && h.record.coverage?.whiteBalances.passed.contains("Kelvin 5600") == true)
            #expect(await slots(hidden) == start)
            #expect(await writesOutside(slot: 7, hidden).isEmpty)
        }
        // A last slot that is on Kelvin gets Kelvin covered too, and its own number back.
        let kelvin = FakePTPCamera()
        await kelvin.configure { $0.seed(slot: 7, recipe: Recipe.testLook(name: "Kelvin look", kelvin: 4300)) }
        let before = await slots(kelvin)
        let k = try await USBQualification.run(try await connected(kelvin), full: true, qualifyUnverifiedFirmware: true, host: "test",
                                               keepBackup: Kept().keep)
        #expect(k.record.result == .passedCurrentSession && k.record.coverage?.skipped.isEmpty == true)
        #expect(k.record.coverage?.whiteBalances.passed.contains("Kelvin 5600") == true)
        #expect(await slots(kelvin) == before)
    }

    @Test func aSlotWithDRangePriorityOnIsPutBackAndPassesTheBar() async throws {
        let fake = FakePTPCamera()
        await fake.configure { f in
            f.seed(slot: 7, recipe: Recipe.testLook(name: "DRP look", whiteBalance: .auto, kelvin: 0))
            f.slots[7]?[FujiProp.dRangePriority] = PTPPack.u16(1)
        }
        let original = await slots(fake)
        let kept = Kept()
        let outcome = try await USBQualification.run(try await connected(fake), qualifyUnverifiedFirmware: true, host: "test",
                                                     keepBackup: kept.keep)
        #expect(outcome.record.checks.exactRestore.result == .passed, "\(outcome.record.checks.exactRestore.detail)")
        #expect(outcome.record.result == .passedCurrentSession)
        #expect(await slots(fake) == original)
    }

    @Test func theRestartCheckNeedsTheLookToSurviveAPowerCycleThenPutsC7Back() async throws {
        let fake = FakePTPCamera()
        let original = await slots(fake)
        let kept = Kept()
        let first = try await USBQualification.run(try await connected(fake), qualifyUnverifiedFirmware: true, host: "test",
                                                   keepBackup: kept.keep)
        let backup = try #require(kept.backup.value), data = try #require(kept.data.value)
        // Run 1 of the restart check: the look goes into C7 and stays for the power cycle.
        let armed = try await USBQualification.restartCheck(try await connected(fake), record: first.record, backup: backup,
                                                            backupData: data, qualifyUnverifiedFirmware: true)
        #expect(armed.record.result == .restartPending && armed.record.restartProbeSHA256 != nil && armed.ok)
        #expect(await fake.slots[7]?[FujiProp.name] == PTPPack.string(USBQualification.testLook.slotName))
        // The camera is switched off and on (a new session on the same body), then run 2.
        let done = try await USBQualification.restartCheck(try await connected(fake), record: armed.record, backup: backup,
                                                           backupData: data, qualifyUnverifiedFirmware: true)
        let r = done.record
        #expect(r.result == .qualified && r.checks.allPassed && r.restartProbeSHA256 == nil)
        #expect(r.checks.restartPersistence.detail.contains("still held the test look exactly as written"))
        #expect(r.checks.exactRestore.detail.contains("Re-confirmed after the restart check"))
        #expect(await slots(fake) == original)
        #expect(await writesOutside(slot: 7, fake).isEmpty)
    }

    @Test func aLookLostOverThePowerCycleFailsTheRestartCheckAndC7StillGoesBack() async throws {
        let fake = FakePTPCamera()
        let original = await slots(fake)
        let kept = Kept()
        let first = try await USBQualification.run(try await connected(fake), qualifyUnverifiedFirmware: true, host: "test",
                                                   keepBackup: kept.keep)
        let backup = try #require(kept.backup.value), data = try #require(kept.data.value)
        let armed = try await USBQualification.restartCheck(try await connected(fake), record: first.record, backup: backup,
                                                            backupData: data, qualifyUnverifiedFirmware: true)
        await fake.configure { $0.seed(slot: 7, recipe: Recipe(name: "C7", filmSim: .velvia)) } // the write didn't stick
        let done = try await USBQualification.restartCheck(try await connected(fake), record: armed.record, backup: backup,
                                                           backupData: data, qualifyUnverifiedFirmware: true)
        #expect(done.record.result == .notQualified && done.record.checks.restartPersistence.result == .failed)
        let after = await slots(fake)
        #expect(done.record.checks.exactRestore.result == .passed && after == original)
    }

    @Test func theRestartCheckBindsToTheSameBackupCameraAndFirmware() async throws {
        let fake = FakePTPCamera()
        let kept = Kept()
        let first = try await USBQualification.run(try await connected(fake), qualifyUnverifiedFirmware: true, host: "test",
                                                   keepBackup: kept.keep)
        let backup = try #require(kept.backup.value), data = try #require(kept.data.value)
        let writes = await fake.writes.count
        var other = backup
        other.serial = "ANOTHER"
        await #expect(throws: CameraError.self) {
            try await USBQualification.restartCheck(try await connected(fake), record: first.record, backup: other,
                                                    backupData: try other.jsonData(), qualifyUnverifiedFirmware: true)
        }
        await #expect(throws: CameraError.self) { // without the flag, unverified firmware is refused as everywhere else
            try await USBQualification.restartCheck(try await connected(fake), record: first.record, backup: backup,
                                                    backupData: data, qualifyUnverifiedFirmware: false)
        }
        await fake.configure { $0.firmware = "1.31" }
        await #expect(throws: CameraError.self) {
            try await USBQualification.restartCheck(try await connected(fake), record: first.record, backup: backup,
                                                    backupData: data, qualifyUnverifiedFirmware: true)
        }
        await fake.configure { $0.firmware = "1.32"; $0.seed(slot: 3, recipe: Recipe(name: "Changed", filmSim: .astia)) }
        await #expect(throws: CameraError.self) { // the camera drifted from the backup: run the whole bar again
            try await USBQualification.restartCheck(try await connected(fake), record: first.record, backup: backup,
                                                    backupData: data, qualifyUnverifiedFirmware: true)
        }
        #expect((await fake.writes).dropFirst(writes).allSatisfy { $0.propID == FujiProp.slot }) // cursor moves only
    }

    // MARK: Firmware the camera actually reported

    @Test func trialRestoreTakesItsFirmwareFromTheTrialRecord() throws {
        #expect(try BLESlotTrialLab.backupFirmware(fromTrialResult: Data(#"{"firmware":"1.10","result":"verified"}"#.utf8)) == "1.10")
        #expect(try BLESlotTrialLab.backupFirmware(fromTrialResult: Data(#"{"firmware":"Ver1.32"}"#.utf8)) == "1.32")
        for bad in [#"{"firmware":"?"}"#, #"{"result":"verified"}"#, #"{"firmware":"1.10.1"}"#, "not json"] {
            #expect(throws: BLESlotTrialLab.Refusal.self) { try BLESlotTrialLab.backupFirmware(fromTrialResult: Data(bad.utf8)) }
        }
    }

    @Test func trialPairingHandsTheSafetyBackupTheFirmwareItRead() async throws {
        let camera = FakeFujiBLECamera(reportedModel: "FF230003", compressedSettings: true)
        _ = try await camera.adoptRegisteredKey(timeout: .milliseconds(10))
        let seen = LockedValue<String?>("unset")
        let read = try await BLESlotWriter.readSlotsExperimental(from: camera, experimental: true, timing: .immediate,
                                                                 onSafetyBackup: { _, firmware in seen.value = firmware })
        #expect(seen.value == "1.10" && read.firmware == "1.10")
    }

    // MARK: Helpers

    /// SetDevicePropValue commands other than the cursor, sent while the cursor was on another slot.
    private func writesOutside(slot: Int, _ fake: FakePTPCamera) async -> [UInt16] {
        var selected = 1
        var out: [UInt16] = []
        for c in await fake.commands where c.op == PTP.Op.setDevicePropValue {
            let id = UInt16(c.params[0])
            if id == FujiProp.slot { selected = Int(LE.u16([UInt8](c.dataOut ?? Data([1, 0])), 0)); continue }
            if selected != slot { out.append(id) }
        }
        return out
    }

    private func keys(_ v: Any) -> [String] {
        if let a = v as? [Any] { return a.flatMap(keys) }
        if let o = v as? [String: Any] { return o.flatMap { [$0.key] + keys($0.value) } }
        return []
    }
}
