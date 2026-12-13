// Batch development: every RAF in a list (or a folder) through every recipe, rendered by the camera itself, one full-size
// JPEG per pair, `<photo>__<recipe>.jpg`. One connection for the whole batch, each RAF uploaded once for all recipes.
// Only the RAW-conversion profile (D185) changes; C1–C7 are never read or written. The source RAFs are only read.
//
// Resuming: `develop.json` in the output folder records, per file, what made it (RAF path and size, the recipe's settings,
// the D185 layout and the D183 value) as a fingerprint. A file counts as done only when its record matches and its size is
// the recorded one. A render is written under a hidden `.partial` name, recorded, then renamed, so an interrupted write
// never looks done. A file that is there but wasn't made by this pair is left alone unless `overwrite` is set.
import CryptoKit
import Foundation

public struct DevelopBatch: Sendable {
    /// One recipe to develop with.
    public struct Look: Sendable, Equatable {
        /// File-safe and unique within the batch: "classic-chrome", "classic-chrome-2".
        public var name: String
        /// As the recipe file names it.
        public var label: String
        public var settings: RenderSettings

        public init(name: String, label: String, settings: RenderSettings) {
            self.name = name
            self.label = label
            self.settings = settings
        }

        /// A look from a recipe; the name is the recipe's name, slugged (`makeUnique` settles duplicates).
        public init(recipe: Recipe) {
            self.init(name: RenderVariant.slug(recipe.name), label: recipe.name, settings: RenderSettings(recipe: recipe))
        }
    }

    /// One RAF.
    public struct Source: Sendable, Equatable {
        public var url: URL
        /// File stem used in output names, unique within the batch: "DSCF0001", "DSCF0001-2".
        public var name: String
        public var bytes: Int
        /// The camera model in the RAF header; nil when the file isn't a usable RAF.
        public var model: String?
        /// Why this RAF can't be developed (not a RAF, unreadable, another camera's). Nil = usable.
        public var problem: String?
    }

    public struct Options: Sendable, Equatable {
        /// D183: `.one` = full conversion at the profile's image size (the default), `.zero` = the camera's quick preview.
        public var start: FujiRawConverter.StartValue
        public var layout: D185Layout
        /// Render again and replace files that are already there, whatever made them.
        public var overwrite: Bool
        /// Against a fake camera: files are named `….REHEARSAL.jpg` and are never Fuji renders.
        public var rehearsal: Bool

        public init(start: FujiRawConverter.StartValue = .one, layout: D185Layout = .full, overwrite: Bool = false,
                    rehearsal: Bool = false) {
            self.start = start
            self.layout = layout
            self.overwrite = overwrite
            self.rehearsal = rehearsal
        }
    }

    /// One output file.
    public struct Job: Sendable, Equatable {
        public var source: Source
        public var look: Look
        public var file: String
    }

    /// What a job's file looks like before the run.
    public enum FileState: Sendable, Equatable {
        case todo
        case done
        /// There is a file by that name that this RAF and recipe didn't make (or can't be shown to have made).
        case conflict(String)
    }

    public enum Outcome: Sendable, Equatable {
        case rendered(bytes: Int, width: Int?, height: Int?)
        case alreadyDone
        /// The RAF can't be developed (not a RAF, another camera's).
        case skipped(String)
        case failed(String)
    }

    /// Progress, as it happens.
    public enum Event: Sendable {
        case connected(FujiRawConverter.CameraInfo)
        case uploading(Source)
        case uploaded(Source, ms: Double)
        case finished(Progress)
    }

    public struct Progress: Sendable {
        /// 1-based, over every job in the batch.
        public var index: Int
        public var total: Int
        public var job: Job
        public var outcome: Outcome
        /// The render alone (nil when nothing was rendered).
        public var ms: Double?
        /// Jobs still to go after this one.
        public var remaining: Int
        /// Remaining renders × the time per render so far (uploads included); nil before the first render.
        public var estimatedSecondsLeft: Double?
    }

    public enum Stop: Sendable, Equatable {
        /// The task was cancelled; it stopped between renders, so the camera holds nothing half-done.
        case cancelled
        /// The camera stopped answering, or the output can't be written. What is done is kept.
        case halted(String)
    }

    public struct Summary: Sendable, Equatable {
        public var rendered = 0
        public var alreadyDone = 0
        public var skipped = 0
        public var failed = 0
        public var stopped: Stop?
        /// Jobs never reached because the batch stopped.
        public var notReached = 0

        public var succeeded: Bool { failed == 0 && stopped == nil }
    }

    public static let manifestName = "develop.json"

    public let sources: [Source]
    public let looks: [Look]
    public let out: URL
    public let options: Options

    /// Checks every recipe and reads every RAF's header; nothing is uploaded. Throws `RawConvError.invalidSettings` for a
    /// recipe the camera can't take. RAFs with a problem stay in `sources` with `problem` set and are skipped.
    public init(inputs: [URL], looks: [Look], out: URL, options: Options = Options()) throws {
        guard !looks.isEmpty else { throw RawConvError.invalidSettings("no recipe to develop with") }
        var named = looks.map { l in var l = l; l.name = RenderVariant.slug(l.name); return l }   // never a path
        Self.makeUnique(&named) { $0.name } set: { $0.name = $1 }
        for l in named {
            do { try l.settings.validate() } catch { throw RawConvError.invalidSettings("recipe \(l.label): \(error)") }
        }
        var list = try Self.rafFiles(in: inputs).map(Self.source(at:))
        Self.makeUnique(&list) { $0.name } set: { $0.name = $1 }
        self.sources = list
        self.looks = named
        self.out = out
        self.options = options
    }

    /// Every job, RAF by RAF, recipes in the order given.
    public var jobs: [Job] {
        sources.flatMap { s in looks.map { Job(source: s, look: $0, file: fileName(s, $0)) } }
    }

    public func fileName(_ s: Source, _ l: Look) -> String {
        "\(s.name)__\(l.name)" + (options.rehearsal ? ".REHEARSAL" : "") + ".jpg"
    }

    /// Done, to do, or in the way, from `develop.json` and the files on disk.
    public func state(of job: Job) -> FileState { state(of: job, manifest: Manifest.load(from: out)) }

    func state(of job: Job, manifest: Manifest) -> FileState {
        let url = out.appendingPathComponent(job.file)
        guard let size = Self.fileSize(url) else { return .todo }
        if options.overwrite { return .todo }
        guard let rec = manifest.files[job.file] else {
            return .conflict("\(job.file) is already there and develop.json doesn't say what made it")
        }
        guard rec.fingerprint == fingerprint(job) else {
            return .conflict("\(job.file) was made from another RAF or another version of recipe \"\(job.look.label)\"")
        }
        guard rec.bytes == size else { return .conflict("\(job.file) is \(size) bytes, develop.json says \(rec.bytes)") }
        return .done
    }

    /// What made a file: the RAF (path and size), the recipe's settings, the layout and the D183 value.
    public func fingerprint(_ job: Job) -> String {
        struct Key: Encodable {
            var raf: String
            var rafBytes: Int
            var settings: RenderSettings
            var layout: D185Layout
            var start: Int
            var rehearsal: Bool
        }
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        let key = Key(raf: job.source.url.standardizedFileURL.path, rafBytes: job.source.bytes, settings: job.look.settings,
                      layout: options.layout, start: options.start.rawValue, rehearsal: options.rehearsal)
        let data = (try? e.encode(key)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Run

    /// Connect, develop every job that isn't done, disconnect. Throws only when the camera can't be reached (nothing was
    /// done then); after that, problems end up in the summary. Cancelling the task stops it after the current render.
    public func run(with converter: FujiRawConverter, connectTimeout: Duration = .seconds(30),
                    events: @escaping @Sendable (Event) -> Void = { _ in }) async throws -> Summary {
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var manifest = Manifest.load(from: out)
        let info: FujiRawConverter.CameraInfo
        do {
            info = try await converter.connect(timeout: connectTimeout)
        } catch {
            await converter.disconnect()
            throw error
        }
        events(.connected(info))

        // Every RAF is checked against the camera before the first upload.
        func problem(_ s: Source) -> String? {
            if let p = s.problem { return p }
            if let m = s.model, !info.model.isEmpty, m.uppercased() != info.model.uppercased() {
                return RawConvError.wrongModel(raf: m, camera: info.model).description
            }
            return nil
        }

        let all = jobs
        var summary = Summary()
        var index = 0
        var renderClock: ContinuousClock.Instant?
        var renderedTime: Double = 0
        let todoTotal = all.filter { problem($0.source) == nil && state(of: $0, manifest: manifest) != .done }.count
        var todoLeft = todoTotal

        func report(_ job: Job, _ outcome: Outcome, ms: Double? = nil) {
            index += 1
            switch outcome {
            case .rendered: summary.rendered += 1
            case .alreadyDone: summary.alreadyDone += 1
            case .skipped: summary.skipped += 1
            case .failed: summary.failed += 1
            }
            let done = todoTotal - todoLeft
            let eta = done > 0 && renderedTime > 0 ? renderedTime / Double(done) / 1000 * Double(todoLeft) : nil
            events(.finished(Progress(index: index, total: all.count, job: job, outcome: outcome, ms: ms,
                                      remaining: all.count - index, estimatedSecondsLeft: eta)))
        }

        sources: for source in sources {
            let mine = all.filter { $0.source == source }
            if let problem = problem(source) {
                for job in mine { report(job, .skipped(problem)) }
                continue
            }
            var pending: [Job] = []
            for job in mine {
                switch state(of: job, manifest: manifest) {
                case .done: report(job, .alreadyDone)
                case .conflict(let why):
                    todoLeft -= 1
                    report(job, .failed(why + "; pass --overwrite to replace it"))
                case .todo: pending.append(job)
                }
            }
            if pending.isEmpty { continue }
            if Task.isCancelled { summary.stopped = .cancelled; break }

            // Upload once for all of this RAF's recipes. Shielded from cancellation: a half-sent RAF helps nobody.
            events(.uploading(source))
            let t = ContinuousClock.now
            if renderClock == nil { renderClock = t }
            let load = await Task { try await converter.loadRaf(url: source.url) }.result
            switch load {
            case .success: events(.uploaded(source, ms: FujiRawConverter.ms(since: t)))
            case .failure(let e as RawConvError) where !e.isWedge:
                for job in pending { todoLeft -= 1; report(job, .failed(e.description)) }
                renderedTime = FujiRawConverter.ms(renderClock!, until: .now)
                continue sources
            case .failure(let e):
                summary.stopped = .halted(Self.describe(e))
                break sources
            }

            for job in pending {
                if Task.isCancelled { summary.stopped = .cancelled; break sources }
                // Shielded: stopping mid-render would leave the render in the camera and the next one would find it.
                let (look, layout, start) = (job.look.settings, options.layout, options.start)
                let r = await Task { try await converter.render(look, layout: layout, start: start) }.result
                switch r {
                case .success(let (result, _)):
                    guard result.kind == .jpeg else {
                        todoLeft -= 1
                        renderedTime = FujiRawConverter.ms(renderClock!, until: .now)
                        report(job, .failed("the camera returned \(result.kind.rawValue.uppercased()), not JPEG; nothing written"))
                        continue
                    }
                    do {
                        try store(result.data, for: job, manifest: &manifest)
                    } catch {
                        summary.stopped = .halted("couldn't write \(job.file): \(error.localizedDescription)")
                        break sources
                    }
                    todoLeft -= 1
                    renderedTime = FujiRawConverter.ms(renderClock!, until: .now)
                    let size = JPEGSize.of(result.data)
                    report(job, .rendered(bytes: result.data.count, width: size?.width, height: size?.height), ms: result.totalMs)
                case .failure(let e as RawConvError) where !e.isWedge:
                    todoLeft -= 1
                    renderedTime = FujiRawConverter.ms(renderClock!, until: .now)
                    report(job, .failed(e.description))
                case .failure(let e):
                    summary.stopped = .halted(Self.describe(e))
                    break sources
                }
            }
        }
        summary.notReached = all.count - index
        await converter.disconnect()
        return summary
    }

    /// `.partial` file → record in develop.json → rename. Whatever is interrupted, the final name is complete or absent.
    func store(_ data: Data, for job: Job, manifest: inout Manifest) throws {
        let final = out.appendingPathComponent(job.file)
        let partial = out.appendingPathComponent(".\(job.file).partial")
        try data.write(to: partial)
        manifest.files[job.file] = Manifest.Record(
            raf: job.source.url.standardizedFileURL.path, recipe: job.look.label, fingerprint: fingerprint(job),
            bytes: data.count, sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
            startValue: options.start.rawValue, rehearsal: options.rehearsal)
        try manifest.write(to: out)
        guard rename(partial.path, final.path) == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: final.path])
        }
    }

    static func describe(_ e: any Error) -> String {
        (e as? RawConvError)?.description ?? (e as? CameraError).map { "\($0)" } ?? "\(e)"
    }

    // MARK: Inputs

    /// Files as given; folders → their `.RAF` files (not recursive, hidden files skipped), sorted. Same file once.
    static func rafFiles(in inputs: [URL]) throws -> [URL] {
        var seen = Set<String>()
        var list: [URL] = []
        for input in inputs {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: input.path, isDirectory: &isDir) else {
                throw RawConvError.notRAF("\(input.path) doesn't exist")
            }
            let files = isDir.boolValue
                ? try FileManager.default.contentsOfDirectory(at: input, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                    .filter { $0.pathExtension.lowercased() == "raf" }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                : [input]
            for f in files where seen.insert(f.standardizedFileURL.path).inserted { list.append(f) }
        }
        return list
    }

    static func source(at url: URL) -> Source {
        let name = url.deletingPathExtension().lastPathComponent
        let bytes = fileSize(url) ?? 0
        let head: Data
        do {
            let h = try FileHandle(forReadingFrom: url)
            defer { try? h.close() }
            head = try h.read(upToCount: 64) ?? Data()
        } catch {
            return Source(url: url, name: name, bytes: bytes, model: nil, problem: "can't read it: \(error.localizedDescription)")
        }
        guard let model = RAFHeader.model(head) else {
            return Source(url: url, name: name, bytes: bytes, model: nil, problem: "not a Fujifilm RAF (no FUJIFILMCCD-RAW header)")
        }
        return Source(url: url, name: name, bytes: bytes, model: model, problem: nil)
    }

    static func fileSize(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
    }

    /// "a", "a", "A" → "a", "a-2", "a-3" (case-insensitive, so the files don't collide on macOS volumes either).
    static func makeUnique<T>(_ items: inout [T], get: (T) -> String, set: (inout T, String) -> Void) {
        var taken = Set<String>()
        for i in items.indices {
            let base = get(items[i])
            var name = base
            var n = 1
            while !taken.insert(name.lowercased()).inserted {
                n += 1
                name = "\(base)-\(n)"
            }
            set(&items[i], name)
        }
    }

    // MARK: develop.json

    struct Manifest: Codable, Sendable {
        static let schemaID = "fujikit.develop/1"

        struct Record: Codable, Sendable, Equatable {
            var raf: String
            var recipe: String
            var fingerprint: String
            var bytes: Int
            var sha256: String
            var startValue: Int
            var rehearsal: Bool

            enum CodingKeys: String, CodingKey {
                case raf, recipe, fingerprint, bytes, sha256, startValue = "start_value", rehearsal
            }
        }

        var schema = schemaID
        var files: [String: Record] = [:]

        /// An unreadable or missing develop.json is an empty one: every existing file is then a conflict, never done.
        static func load(from dir: URL) -> Manifest {
            guard let d = try? Data(contentsOf: dir.appendingPathComponent(DevelopBatch.manifestName)),
                  let m = try? JSONDecoder().decode(Manifest.self, from: d), m.schema == schemaID else { return Manifest() }
            return m
        }

        func write(to dir: URL) throws {
            let e = JSONEncoder()
            e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try e.encode(self).write(to: dir.appendingPathComponent(DevelopBatch.manifestName), options: .atomic)
        }
    }
}
