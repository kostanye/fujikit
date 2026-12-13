// fuji develop: a folder of RAFs through one or more recipes, each rendered full size by the camera itself.
// Only the RAW-conversion profile (D185) changes; C1–C7 are never read or written. Engine: FujiKit/RawConv/DevelopBatch.
#if os(macOS)
import FujiKit
import Foundation

@MainActor
enum DevelopCLI {
    static let commands: Set<String> = ["develop"]

    static let usage = """
        fuji develop <folder or file.RAF …> --recipe a.json [--recipe b.json …] --out <folder>
            Camera: CONNECTION MODE › USB RAW CONV./BACKUP RESTORE. One connection for the batch; each RAF is uploaded
            once and rendered with every recipe into <out>/<photo>__<recipe>.jpg (full size). Never touches C1–C7,
            only reads the RAFs. develop.json in <out> records what made each file, so a rerun skips what is done.
          --aspect R         the camera crops the full-size JPEG around the centre to R: 4:3, 1:1, 5:4, 3:2, 16:9
                             (checked on a GFX100S only; RAFs from other models are skipped). Files are
                             <photo>__<recipe>__1x1.jpg; a JPEG not at the size measured for R is an error. Not with --preview
          --preview          the camera's quick conversion (D183 = 0, smaller) instead of full size (D183 = 1)
          --overwrite        render again and replace files that are already there
          --dry-run          no camera: list what would be rendered, what is done and what is in the way
          --rehearse         the whole run against a built-in fake camera; files are *.REHEARSAL.jpg, not Fuji renders
          --render-timeout S give up on a render after S seconds (default 30) — then power-cycle the camera
          --verbose  --timeout S (wait for the camera, default 30)  --catalog S (default 15)
            Ctrl-C stops after the current render. Exit code 1 when anything failed or the batch stopped early.
        """

    static let valued: Set<String> = ["--recipe", "--out", "--aspect", "--render-timeout", "--timeout", "--catalog"]
    static let switches: Set<String> = ["--preview", "--overwrite", "--dry-run", "--rehearse", "--verbose", "-v", "--help", "-h"]

    static func run(_ argv: [String]) async throws -> Int32 {
        var inputs: [URL] = []
        var recipes: [String] = []
        var values: [String: String] = [:]
        var flags: Set<String> = []
        var it = argv.dropFirst().makeIterator()
        while let a = it.next() {
            if valued.contains(a) {
                guard let v = it.next() else { throw CameraError.invalid("develop: \(a) needs a value\n\n\(usage)") }
                if a == "--recipe" { recipes.append(v) } else { values[a] = v }
            } else if switches.contains(a) {
                flags.insert(a == "-v" ? "--verbose" : a == "-h" ? "--help" : a)
            } else if a.hasPrefix("-") {
                throw CameraError.invalid("develop: unknown option \(a)\n\n\(usage)")
            } else {
                inputs.append(URL(fileURLWithPath: (a as NSString).expandingTildeInPath))
            }
        }
        if flags.contains("--help") { print(usage); return 0 }
        guard !inputs.isEmpty, !recipes.isEmpty, let outPath = values["--out"] else {
            throw CameraError.invalid("develop needs RAFs (or a folder), at least one --recipe and --out\n\n\(usage)")
        }
        func seconds(_ k: String, _ d: Int) throws -> Int {
            guard let v = values[k] else { return d }
            guard let n = Int(v), n > 0 else { throw CameraError.invalid("develop: \(k) takes whole seconds, got \"\(v)\"") }
            return n
        }
        let renderTimeout = try seconds("--render-timeout", 30)
        let timeout = try seconds("--timeout", 30)
        let catalog = try seconds("--catalog", 15)
        let rehearse = flags.contains("--rehearse")
        var aspect: RenderAspect?
        if let a = values["--aspect"] {
            guard let r = RenderAspect(argument: a) else {
                throw CameraError.invalid("develop: --aspect \"\(a)\" isn't one of "
                                          + RenderAspect.allCases.map(\.rawValue).joined(separator: ", "))
            }
            guard !flags.contains("--preview") else {
                throw CameraError.invalid("develop: --aspect needs the full-size render; --preview (D183 = 0) ignores the image size")
            }
            aspect = r
        }

        // Every recipe and every RAF header is checked here, before the camera is touched.
        let looks = try recipes.map { path in
            DevelopBatch.Look(recipe: try Recipe.single(from: Data(contentsOf: URL(fileURLWithPath: path)), pathLabel: path))
        }
        let options = DevelopBatch.Options(start: flags.contains("--preview") ? .zero : .one,
                                           overwrite: flags.contains("--overwrite"), rehearsal: rehearse, aspect: aspect)
        let batch = try DevelopBatch(inputs: inputs, looks: looks,
                                     out: URL(fileURLWithPath: (outPath as NSString).expandingTildeInPath), options: options)
        let usable = batch.sources.filter { $0.problem == nil }
        print("\(batch.sources.count) RAF(s), \(usable.count) usable × \(looks.count) recipe(s): "
              + batch.looks.map { "\($0.name) (\($0.label))" }.joined(separator: ", "))
        print("\(options.start == .one ? "full size (D183 = 1)" : "preview (D183 = 0)")"
              + (aspect.map { " · aspect \($0.rawValue), cropped by the camera" } ?? "") + " · out: \(batch.out.path)")
        for s in batch.sources where s.problem != nil { print("  skip \(s.url.lastPathComponent): \(s.problem!)") }

        if flags.contains("--dry-run") {
            var counts: [String: Int] = [:]
            for job in batch.jobs where job.source.problem == nil {
                let (word, why): (String, String?) = switch batch.state(of: job) {
                case .todo: ("render", nil)
                case .done: ("done", nil)
                case .conflict(let w): ("in the way", w)
                }
                counts[word, default: 0] += 1
                print("  \(word): \(job.file)" + (why.map { " — \($0)" } ?? ""))
            }
            print("dry run, no camera: " + ["render", "done", "in the way"].map { "\($0) \(counts[$0] ?? 0)" }.joined(separator: " · ")
                  + " (the camera's model is checked when it is connected)")
            return 0
        }
        guard !usable.isEmpty else { throw CameraError.invalid("develop: no RAF to develop") }

        let transport: any PTPTransport
        if rehearse {
            var cfg = FakeRawConvCamera.Config()
            cfg.model = usable[0].model ?? cfg.model
            cfg.pollsUntilReady = 3
            cfg.recordsUploads = false
            let full = aspect.flatMap { RenderAspect.verifiedSize($0, model: cfg.model) } ?? (11648, 8736)
            cfg.renderBytes = options.start == .one
                ? FakeRawConvCamera.tinyJPEG(width: full.width, height: full.height) : FakeRawConvCamera.tinyJPEG(width: 4000, height: 3000)
            transport = FakeRawConvCamera(config: cfg)
            print("REHEARSAL: fake camera, nothing leaves this Mac and nothing is rendered")
        } else {
            let ic = ImageCaptureTransport(catalogTimeout: .seconds(catalog))
            if flags.contains("--verbose") { ic.trace = { print("  · \($0)") } }
            transport = ic
            print("looking for the camera on USB (up to \(timeout)s)…")
        }
        let conv = FujiRawConverter(transport: transport, timing: .init(renderTimeout: .seconds(renderTimeout)),
                                    log: { print("  \($0)") })

        let task = Task { try await batch.run(with: conv, connectTimeout: .seconds(timeout), events: show) }
        // Ctrl-C: stop after the current render, so nothing is left half-done in the camera.
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        interrupt.setEventHandler { print("stopping after the current render…"); task.cancel() }
        interrupt.resume()
        defer { interrupt.cancel(); signal(SIGINT, SIG_DFL) }
        let s = try await task.value

        print("summary: rendered \(s.rendered) · already done \(s.alreadyDone) · skipped \(s.skipped) · errors \(s.failed)"
              + (s.notReached > 0 ? " · not reached \(s.notReached)" : ""))
        switch s.stopped {
        case .cancelled: print("stopped by Ctrl-C. Run the same command again to go on.")
        case .halted(let why): print("STOPPED: \(why)\nWhat was rendered is kept; run the same command again to go on.")
        case nil: break
        }
        print("wrote \(batch.out.appendingPathComponent(DevelopBatch.manifestName).path)")
        return s.succeeded ? 0 : 1
    }

    nonisolated static func show(_ e: DevelopBatch.Event) {
        switch e {
        case .connected(let info): print("\(info.model) fw \(info.firmware) · USB mode \(info.usbMode.map(String.init) ?? "?")")
        case .uploading(let s): print("uploading \(s.url.lastPathComponent) (\(String(format: "%.1f", Double(s.bytes) / 1_048_576)) MB)…")
        case .uploaded(_, let ms): print("  uploaded in \(String(format: "%.2fs", ms / 1000))")
        case .finished(let p):
            var line = "[\(p.index)/\(p.total)] \(p.job.source.name) × \(p.job.look.name): "
            switch p.outcome {
            case .rendered(let bytes, let w, let h):
                line += String(format: "%.2fs", (p.ms ?? 0) / 1000) + (w.flatMap { w in h.map { " · \(w)×\($0)" } } ?? "")
                    + String(format: " · %.1f MB → %@", Double(bytes) / 1_048_576, p.job.file)
            case .alreadyDone: line += "already done"
            case .skipped(let why): line += "skipped: \(why)"
            case .failed(let why): line += "FAILED: \(why)"
            }
            if p.remaining > 0 {
                line += " · \(p.remaining) left" + (p.estimatedSecondsLeft.map { String(format: " (~%.0fs)", $0) } ?? "")
            }
            print(line)
        }
    }
}
#endif
