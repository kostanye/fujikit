// `fuji develop --aspect`: the camera crops a full-size render to the asked aspect ratio (D185 field 3), the RAF stays
// as it is. Only ratios checked on the body are accepted, the JPEG's size is checked against the ratio, and a resumed
// batch never takes a square for the full frame.
import CryptoKit
import Foundation
import Testing
@testable import FujiKit

private struct AspectBench {
    let dir: URL
    let out: URL

    init() throws {
        dir = try TempDir.make("develop-aspect")
        out = dir.appendingPathComponent("out")
    }

    func raf(_ name: String, model: String = "GFX100S") throws -> URL {
        let url = dir.appendingPathComponent(name)
        try FakeRawConvCamera.tinyRAF(model: model).write(to: url)
        return url
    }

    func batch(_ inputs: [URL], looks: [DevelopBatch.Look] = [AspectBench.classic],
               options: DevelopBatch.Options = .init()) throws -> DevelopBatch {
        try DevelopBatch(inputs: inputs, looks: looks, out: out, options: options)
    }

    static let classic = DevelopBatch.Look(name: "classic", label: "Classic", settings: RenderSettings(filmSim: .classicChrome))

    /// A fake GFX100S whose render is `width` × `height`.
    static func camera(width: Int, height: Int) -> FakeRawConvCamera {
        var cfg = FakeRawConvCamera.Config()
        cfg.model = "GFX100S"
        cfg.firmware = "2.13"
        cfg.renderBytes = FakeRawConvCamera.tinyJPEG(width: width, height: height)
        return FakeRawConvCamera(config: cfg)
    }

    func files() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: out.path).sorted()
    }
}

private func develop(_ batch: DevelopBatch, _ fake: FakeRawConvCamera) async throws -> DevelopBatch.Summary {
    let conv = FujiRawConverter(
        transport: fake,
        timing: .init(pollInterval: .milliseconds(1), renderTimeout: .seconds(45), uploadTimeout: .seconds(15),
                      downloadTimeout: .seconds(15), commandTimeout: .seconds(15)))
    return try await batch.run(with: conv)
}

@Suite("Batch development: aspect ratio")
struct DevelopAspectTests {
    @Test("Aspect names: 1:1 and 1x1 are read, ratios not checked on a camera are not",
          arguments: [("1:1", RenderAspect.square), ("1x1", .square), ("4:3", .fourByThree), ("5:4", .fiveByFour),
                      ("3:2", .threeByTwo), ("16:9", .sixteenByNine), ("16X9", .sixteenByNine)])
    func parse(text: String, aspect: RenderAspect) {
        #expect(RenderAspect(argument: text) == aspect)
    }

    @Test("Unknown or unchecked ratios are refused", arguments: ["65:24", "7:6", "2:1", "square", ""])
    func parseRefused(text: String) {
        #expect(RenderAspect(argument: text) == nil)
    }

    @Test("GFX100S sizes as rendered on the camera match their ratio, either way up, and no other")
    func sizes() throws {
        let gfx = try #require(RenderAspect.verifiedSizes["GFX100S"])
        #expect(Set(gfx.keys) == Set(RenderAspect.allCases))
        for (aspect, size) in gfx {
            #expect(aspect.matches(width: size.width, height: size.height))
            #expect(aspect.matches(width: size.height, height: size.width))
            for other in RenderAspect.allCases where other != aspect {
                #expect(!other.matches(width: size.width, height: size.height), "\(other.rawValue) took \(size)")
            }
        }
        #expect(RenderAspect.square.imageSizeCode == 9)
        #expect(RenderAspect.fourByThree.imageSizeCode == 14)
        #expect(RenderAspect.fiveByFour.imageSizeCode == 16)
        #expect(RenderAspect.threeByTwo.imageSizeCode == 7)
        #expect(RenderAspect.sixteenByNine.imageSizeCode == 8)
        #expect(RenderAspect.verified(forModel: "GFX 100S") == RenderAspect.verified(forModel: "gfx100s"))
        #expect(RenderAspect.verified(forModel: "X100VI").isEmpty)
    }

    @Test("1:1 on a GFX100S: field 3 is sent as 9 with D183 = 1, the file is <photo>__<recipe>__1x1.jpg")
    func square() async throws {
        let b = try AspectBench()
        let raf = try b.raf("DSCF0001.RAF")
        let before = try Data(contentsOf: raf)
        let fake = AspectBench.camera(width: 8736, height: 8736)
        let summary = try await develop(try b.batch([raf], options: .init(aspect: .square)), fake)

        #expect(summary == DevelopBatch.Summary(rendered: 1))
        #expect(try b.files() == ["DSCF0001__classic__1x1.jpg", "develop.json"])
        #expect(await fake.startValues == [1])
        let sent = try D185Profile(try #require(await fake.renderedProfiles.first))
        #expect(sent[3] == 9)
        #expect(try Data(contentsOf: raf) == before)
        let manifest = DevelopBatch.Manifest.load(from: b.out)
        #expect(manifest.files["DSCF0001__classic__1x1.jpg"]?.aspect == "1:1")
    }

    @Test("A square and a full frame of the same pair are two files; a rerun of each finds its own done")
    func squareAndFull() async throws {
        let b = try AspectBench()
        let raf = try b.raf("DSCF0001.RAF")
        let square = try b.batch([raf], options: .init(aspect: .square))
        let full = try b.batch([raf])
        _ = try await develop(square, AspectBench.camera(width: 8736, height: 8736))
        #expect(full.state(of: try #require(full.jobs.first)) == .todo)
        _ = try await develop(full, AspectBench.camera(width: 11648, height: 8736))
        #expect(try b.files() == ["DSCF0001__classic.jpg", "DSCF0001__classic__1x1.jpg", "develop.json"])
        #expect(square.state(of: try #require(square.jobs.first)) == .done)
        #expect(full.state(of: try #require(full.jobs.first)) == .done)
        #expect(try square.fingerprint(try #require(square.jobs.first)) != full.fingerprint(try #require(full.jobs.first)))
    }

    @Test("The camera's JPEG isn't the asked ratio: an error, nothing written or recorded")
    func wrongSize() async throws {
        let b = try AspectBench()
        let raf = try b.raf("DSCF0001.RAF")
        let summary = try await develop(try b.batch([raf], options: .init(aspect: .square)),
                                        AspectBench.camera(width: 11648, height: 8736))
        #expect(summary.rendered == 0)
        #expect(summary.failed == 1)
        #expect(!summary.succeeded)
        #expect(try b.files().isEmpty)
        #expect(DevelopBatch.Manifest.load(from: b.out).files.isEmpty)
    }

    @Test("The right ratio at a smaller size (the camera fell back to M): an error, nothing written or recorded",
          arguments: [(RenderAspect.square, 6192, 6192), (.fourByThree, 8256, 6192), (.sixteenByNine, 11648, 6550)])
    func wrongPixels(aspect: RenderAspect, width: Int, height: Int) async throws {
        #expect(aspect.matches(width: width, height: height))
        let b = try AspectBench()
        let raf = try b.raf("DSCF0001.RAF")
        let summary = try await develop(try b.batch([raf], options: .init(aspect: aspect)),
                                        AspectBench.camera(width: width, height: height))
        #expect(summary.rendered == 0)
        #expect(summary.failed == 1)
        #expect(try b.files().isEmpty)
        #expect(DevelopBatch.Manifest.load(from: b.out).files.isEmpty)
    }

    @Test("The verified size passes either way up (a vertical RAF came back lying, with EXIF orientation 8)",
          arguments: RenderAspect.allCases)
    func eitherWayUp(aspect: RenderAspect) async throws {
        let size = try #require(RenderAspect.verifiedSize(aspect, model: "GFX100S"))
        for (width, height) in [(size.width, size.height), (size.height, size.width)] {
            let b = try AspectBench()
            let raf = try b.raf("DSCF0001.RAF")
            let summary = try await develop(try b.batch([raf], options: .init(aspect: aspect)),
                                            AspectBench.camera(width: width, height: height))
            #expect(summary == DevelopBatch.Summary(rendered: 1), "\(aspect.rawValue) at \(width)×\(height)")
        }
    }

    @Test("A square cut off after its record by --overwrite isn't done: the old square on disk fails the checksum")
    func squareCutOffOverwrite() async throws {
        struct Crash: Error {}
        let b = try AspectBench()
        let raf = try b.raf("DSCF0001.RAF")
        _ = try await develop(try b.batch([raf], options: .init(aspect: .square)), AspectBench.camera(width: 8736, height: 8736))

        let old = try Data(contentsOf: b.out.appendingPathComponent("DSCF0001__classic__1x1.jpg"))
        let new = FakeRawConvCamera.tinyJPEG(width: 8736, height: 8737)
        #expect(old.count == new.count && old != new)
        let writer = try b.batch([raf], options: .init(overwrite: true, aspect: .square))
        let job = try #require(writer.jobs.first)
        var manifest = DevelopBatch.Manifest.load(from: b.out)
        do {
            try writer.store(new, for: job, manifest: &manifest) { if $0 == .recorded { throw Crash() } }
            Issue.record("store didn't reach the record")
        } catch is Crash {}

        let later = try b.batch([raf], options: .init(aspect: .square))
        let laterJob = try #require(later.jobs.first)
        #expect(laterJob.file == "DSCF0001__classic__1x1.jpg")
        guard case .conflict(let why) = later.state(of: laterJob) else {
            Issue.record("the old square passed as done under the new record")
            return
        }
        #expect(why.contains("checksum"))
    }

    @Test("A RAF from a model the ratio isn't checked on is skipped with the reason, before any upload")
    func unverifiedModel() async throws {
        let b = try AspectBench()
        let x = try b.raf("DSCF0001.RAF", model: "X100VI")
        let batch = try b.batch([x], options: .init(aspect: .square))
        let problem = try #require(batch.sources.first?.problem)
        #expect(problem.contains("1:1"))
        #expect(problem.contains("X100VI"))
        var cfg = FakeRawConvCamera.Config()
        cfg.model = "X100VI"
        let fake = FakeRawConvCamera(config: cfg)
        let summary = try await develop(batch, fake)
        #expect(summary.skipped == 1)
        #expect(await fake.ops.filter { $0 == FujiRawConverter.Op.sendObject2 }.isEmpty)
    }

    @Test("--aspect with the preview (D183 = 0, which ignores the size) is refused before the camera is touched")
    func previewRefused() throws {
        let b = try AspectBench()
        let raf = try b.raf("DSCF0001.RAF")
        #expect(throws: RawConvError.self) { try b.batch([raf], options: .init(start: .zero, aspect: .square)) }
    }

    @Test("--aspect with a recipe that sets its own image size, or a layout without field 3, is refused")
    func conflictingSize() throws {
        let b = try AspectBench()
        let raf = try b.raf("DSCF0001.RAF")
        let sized = DevelopBatch.Look(name: "m", label: "M", settings: RenderSettings(imageSize: "M 3:2"))
        #expect(throws: RawConvError.self) { try b.batch([raf], looks: [sized], options: .init(aspect: .square)) }
        #expect(throws: RawConvError.self) { try b.batch([raf], options: .init(layout: .filmKit, aspect: .square)) }
    }

    @Test("Rehearsal names carry the ratio too")
    func rehearsalName() throws {
        let b = try AspectBench()
        let batch = try b.batch([try b.raf("DSCF0001.RAF")], options: .init(rehearsal: true, aspect: .sixteenByNine))
        #expect(batch.jobs.map(\.file) == ["DSCF0001__classic__16x9.REHEARSAL.jpg"])
    }

    @Test("A develop.json from the version without --aspect (checksums, no aspect key) still reads: its files stay done")
    func oldManifest() throws {
        let b = try AspectBench()
        let raf = try b.raf("DSCF0001.RAF")
        let batch = try b.batch([raf])
        let job = try #require(batch.jobs.first)
        #expect(job.file == "DSCF0001__classic.jpg")

        // The fingerprint exactly as the version before --aspect computed it.
        struct OldKey: Encodable {
            var raf: String
            var rafBytes: Int
            var settings: RenderSettings
            var layout: D185Layout
            var start: Int
            var rehearsal: Bool
        }
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        let old = try e.encode(OldKey(raf: raf.standardizedFileURL.path, rafBytes: job.source.bytes,
                                      settings: AspectBench.classic.settings, layout: .full, start: 1, rehearsal: false))
        let oldFingerprint = SHA256.hash(data: old).map { String(format: "%02x", $0) }.joined()
        #expect(try batch.fingerprint(job) == oldFingerprint)

        // develop.json as that version wrote it (no "aspect" key).
        let jpeg = FakeRawConvCamera.tinyJPEG(width: 11648, height: 8736)
        try FileManager.default.createDirectory(at: b.out, withIntermediateDirectories: true)
        try jpeg.write(to: b.out.appendingPathComponent(job.file))
        let manifest = """
            {
              "files" : {
                "DSCF0001__classic.jpg" : {
                  "bytes" : \(jpeg.count),
                  "fingerprint" : "\(oldFingerprint)",
                  "raf" : "\(raf.standardizedFileURL.path)",
                  "recipe" : "Classic",
                  "rehearsal" : false,
                  "sha256" : "\(SHA256.hash(data: jpeg).map { String(format: "%02x", $0) }.joined())",
                  "start_value" : 1
                }
              },
              "schema" : "fujikit.develop/1"
            }
            """
        try Data(manifest.utf8).write(to: b.out.appendingPathComponent(DevelopBatch.manifestName))
        #expect(batch.state(of: job) == .done)
    }
}
