// fuji shoot: one frame from the computer, its files saved on the Mac. Engine: FujiKit/Tether (FujiTether).
#if os(macOS)
import FujiKit
import Foundation

@MainActor
enum ShootCLI {
    static let commands: Set<String> = ["shoot"]

    static let usage = """
        fuji shoot [--dest dir] [--keep-in-camera] [--iso N] [--aperture F] [--shutter S] [--ev E] [--recipe look.json]
                   [--dry-run] [--rehearse]
        fuji shoot --show [--rehearse]   print the camera's current settings; changes nothing, takes no picture
            Camera: CONNECTION MODE › USB TETHER SHOOTING AUTO, USB-C data cable, no other tethering app running.
            Focuses, takes one picture, and saves its files (RAW, JPEG or both, by image quality) as <dir>/<model>-<date>-<time>.RAF / .JPG.
            Never touches the custom slots.
          --dest dir          where to save (default ~/Pictures/Dial In/tether)
          --keep-in-camera    don't delete the files from the camera's memory afterwards. By default a file is deleted there
                              once its copy is on disk and checked; it is never deleted from a memory card
          --iso 400           or auto1, auto2, auto3
          --aperture 2.8      needs A or M on the mode dial
          --shutter 1/250     needs S or M on the mode dial
          --ev +0.3           exposure compensation, thirds of a stop
          --recipe look.json  a whole look, on the live settings
                              These settings are for this one picture: the old ones are put back after it, also after an
                              error or Ctrl-C. Each one is read back before the shutter; if the camera didn't take one, there
                              is no picture. The mode dial must be on P, S, A or M (on C1… nothing is changed)
          --dry-run           print what would be changed; no camera contacted
          --rehearse          the whole run against a built-in fake camera; the files are marked REHEARSAL
          --verbose  --timeout S (wait for the camera, default 30)  --catalog S (default 15)
        """

    static func run(_ argv: [String]) async throws {
        var dest: String?
        var keep = false, rehearse = false, verbose = false, show = false, dryRun = false
        var want = ShootSettings()
        var timeout = 30, catalog = 15
        var it = argv.dropFirst().makeIterator()
        func seconds(_ name: String, _ v: String?) throws -> Int {
            guard let n = v.flatMap({ Int($0) }), n > 0 else { throw CameraError.invalid("\(name) needs a number of seconds") }
            return n
        }
        func value(_ name: String) throws -> String {
            guard let v = it.next(), !v.hasPrefix("--") else { throw CameraError.invalid("\(name) needs a value") }
            return v
        }
        while let a = it.next() {
            switch a {
            case "--help", "-h": print(usage); return
            case "--dest":
                guard let d = it.next(), !d.hasPrefix("--") else { throw CameraError.invalid("--dest needs a folder") }
                dest = d
            case "--keep-in-camera": keep = true
            case "--rehearse": rehearse = true
            case "--show": show = true
            case "--dry-run": dryRun = true
            case "--iso": want.iso = try ShootSettings.iso(try value(a))
            case "--aperture": want.aperture = try ShootSettings.aperture(try value(a))
            case "--shutter": want.shutter = try ShootSettings.shutter(try value(a))
            case "--ev": want.compensation = try ShootSettings.compensation(try value(a))
            case "--recipe":
                let file = try value(a)
                want.recipe = try Recipe.single(from: Data(contentsOf: URL(fileURLWithPath: file)), pathLabel: file)
            case "--verbose", "-v": verbose = true
            case "--timeout": timeout = try seconds(a, it.next())
            case "--catalog": catalog = try seconds(a, it.next())
            default: throw CameraError.invalid("shoot: unknown option \(a); no picture was taken\n\n\(usage)")
            }
        }
        let settings = try want.writes()
        if show, !settings.isEmpty || dryRun {
            throw CameraError.invalid("--show only reads: it takes no settings and no --dry-run; nothing was changed")
        }
        if !settings.isEmpty {
            print("settings for this frame (put back afterwards):")
            LiveLook.describe(settings).forEach { print("  " + $0) }
        }
        if dryRun { print("DRY RUN: no camera contacted, nothing changed, no picture taken."); return }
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
        if show {
            do {
                let info = try await tether.connect(timeout: .seconds(timeout))
                print("\(info.model) fw \(info.deviceVersion)")
                LiveProbe.valueLines(try await tether.read(ShootSettings.showCodes), advertised: Set(info.properties),
                                     serial: info.serialNumber)
                    .forEach { print($0) }
                await tether.disconnect()
            } catch {
                await tether.disconnect()
                throw error
            }
            return
        }
        // --show above needs no folder and makes none. A folder that can't be written must fail before the shutter.
        let folder = dest.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/Dial In/tether")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard FileManager.default.isWritableFile(atPath: folder.path) else { throw CameraError.invalid("can't write in \(folder.path)") }
        let task = Task {
            let info = try await tether.connect(timeout: .seconds(timeout))
            print("\(info.model) fw \(info.deviceVersion)")
            let stem = TetherFolder.stem(model: info.model, date: Date()) + (rehearse ? "-REHEARSAL" : "")
            let out = TetherFolder(folder: folder, stem: stem)
            return try await tether.shoot(settings: settings, keepInCamera: keep) { file in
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
            if frame.saved.count == 1 {
                let quality = frame.imageQuality.map { LiveProbe.describe(LiveProps.imageQuality.code, $0) } ?? "not readable"
                print("only one file: the camera's image quality (D018) is \(quality); a RAW+ setting gives RAW and JPEG")
            }
            if !frame.notRestored.isEmpty {
                throw CameraError.invalid("the picture is saved, but these settings are NOT back; set them on the camera: "
                    + frame.notRestored.joined(separator: "; "))
            }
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
