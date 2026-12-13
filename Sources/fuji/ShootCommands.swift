// fuji shoot: one frame from the computer, its files saved on the Mac. Engine: FujiKit/Tether (FujiTether).
#if os(macOS)
import FujiKit
import Foundation

@MainActor
enum ShootCLI {
    static let commands: Set<String> = ["shoot"]

    static let usage = """
        fuji shoot [--dest dir] [--keep-in-camera] [--rehearse]
            Camera: CONNECTION MODE › USB TETHER SHOOTING AUTO, USB-C data cable, no other tethering app running.
            Focuses, takes one picture with the camera's current settings, and saves its files (RAW and JPEG) as
            <dir>/<model>-<date>-<time>.RAF / .JPG. Never touches the custom slots.
          --dest dir          where to save (default ~/Pictures/Dial In/tether)
          --keep-in-camera    don't delete the files from the camera's memory afterwards. By default a file is deleted there
                              once its copy is on disk and checked; it is never deleted from a memory card
          --rehearse          the whole run against a built-in fake camera; the files are marked REHEARSAL
          --verbose  --timeout S (wait for the camera, default 30)  --catalog S (default 15)
        """

    static func run(_ argv: [String]) async throws {
        var dest: String?
        var keep = false, rehearse = false, verbose = false
        var timeout = 30, catalog = 15
        var it = argv.dropFirst().makeIterator()
        func seconds(_ name: String, _ v: String?) throws -> Int {
            guard let n = v.flatMap({ Int($0) }), n > 0 else { throw CameraError.invalid("\(name) needs a number of seconds") }
            return n
        }
        while let a = it.next() {
            switch a {
            case "--help", "-h": print(usage); return
            case "--dest":
                guard let d = it.next(), !d.hasPrefix("--") else { throw CameraError.invalid("--dest needs a folder") }
                dest = d
            case "--keep-in-camera": keep = true
            case "--rehearse": rehearse = true
            case "--verbose", "-v": verbose = true
            case "--timeout": timeout = try seconds(a, it.next())
            case "--catalog": catalog = try seconds(a, it.next())
            default: throw CameraError.invalid("shoot: unknown option \(a); no picture was taken\n\n\(usage)")
            }
        }
        let folder = dest.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/Dial In/tether")
        // A folder that can't be written must fail before the shutter, not after.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard FileManager.default.isWritableFile(atPath: folder.path) else { throw CameraError.invalid("can't write in \(folder.path)") }

        let transport: any PTPTransport
        if rehearse {
            transport = FakeTetherCamera()
            print("REHEARSAL: fake camera, no picture is taken")
        } else {
            let ic = ImageCaptureTransport(catalogTimeout: .seconds(catalog))
            if verbose { ic.trace = { print("  · \($0)") } }
            transport = ic
            print("looking for the camera on USB (up to \(timeout)s)…")
        }
        let tether = FujiTether(transport: transport, log: { print("  \($0)") })
        let task = Task {
            let info = try await tether.connect(timeout: .seconds(timeout))
            print("\(info.model) fw \(info.deviceVersion)")
            let stem = TetherFolder.stem(model: info.model, date: Date()) + (rehearse ? "-REHEARSAL" : "")
            let out = TetherFolder(folder: folder, stem: stem)
            return try await tether.shoot(keepInCamera: keep) { file in
                let url = try out.store(file)
                print("saved \(url.path)")
                return url
            }
        }
        // Ctrl-C: stop, but let go of the shutter button and give control back first.
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        interrupt.setEventHandler { print("stopping…"); task.cancel() }
        interrupt.resume()
        defer { interrupt.cancel(); signal(SIGINT, SIG_DFL) }
        do {
            let frame = try await task.value
            await tether.disconnect()
            let left = frame.saved.filter { !$0.deletedFromCamera }.count
            print("done: \(frame.saved.count) file(s)" + (left > 0 ? ", \(left) also still in the camera" : ""))
        } catch is CancellationError {
            await tether.disconnect()
            throw CameraError.invalid("stopped. If the shutter had already fired, the picture is still in the camera")
        } catch {
            await tether.disconnect()
            throw error
        }
    }
}
#endif
