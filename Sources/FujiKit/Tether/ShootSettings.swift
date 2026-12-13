// What `fuji shoot` changes before the frame: exposure, and a whole look on the live shooting state. No slot codes.
import Foundation

public struct ShootSettings: Sendable, Equatable {
    public var iso: LiveISO?
    /// Microseconds, from Fujifilm's table.
    public var shutter: Int?
    public var aperture: Double?
    /// Exposure compensation in thirds of a stop.
    public var compensation: Int?
    public var recipe: Recipe?

    public init(iso: LiveISO? = nil, shutter: Int? = nil, aperture: Double? = nil, compensation: Int? = nil, recipe: Recipe? = nil) {
        self.iso = iso
        self.shutter = shutter
        self.aperture = aperture
        self.compensation = compensation
        self.recipe = recipe
    }

    public static let exposureCodes: [UInt16] = [
        LiveProps.sensitivity.code, LiveProps.fNumber.code, LiveProps.shutterSpeed.code, LiveProps.exposureBias.code,
    ]
    /// What `fuji shoot --show` reads: the mode, exposure, the look, image quality (read only), and the dial.
    public static let showCodes: [UInt16] = [LiveProps.exposureProgram.code] + exposureCodes + LiveLook.snapshotCodes
        + [LiveProps.imageQuality.code, LiveProps.shootingMode.code, LiveProps.customSettingAutoUpdate.code]
    /// Everything `writes()` can produce.
    public static let codes: Set<UInt16> = Set(exposureCodes).union(LiveLook.writableCodes)

    /// In camera order: ISO first, because a high dynamic range needs it.
    public func writes() throws -> [PropWrite] {
        var out: [PropWrite] = []
        if let iso {
            guard let b = iso.bytes else { throw CameraError.invalid("\(iso.label) can't be written") }
            out.append(PropWrite(propID: LiveProps.sensitivity.code, bytes: b))
        }
        if let recipe { out += LiveLook.plan(for: recipe) }
        if let aperture { out.append(PropWrite(propID: LiveProps.fNumber.code, bytes: try LiveExposure.aperture(aperture))) }
        if let shutter { out.append(PropWrite(propID: LiveProps.shutterSpeed.code, bytes: PTPPack.u32(UInt32(shutter)))) }
        if let compensation { out.append(PropWrite(propID: LiveProps.exposureBias.code, bytes: try LiveExposure.exposureBias(thirds: compensation))) }
        return out
    }

    // MARK: Command-line values

    /// "400", "auto" (the first automatic setting), "auto2".
    public static func iso(_ s: String) throws -> LiveISO {
        let t = s.lowercased()
        if t == "auto" { return .autoPreset(1) }
        if t.hasPrefix("auto"), let n = Int(t.dropFirst(4)), (1...3).contains(n) { return .autoPreset(n) }
        if let n = Int(t), (50...204_800).contains(n) { return .iso(n) }
        throw CameraError.invalid("ISO \"\(s)\": use a number (400) or auto1, auto2, auto3")
    }

    /// "1/250", "2", "2s".
    public static func shutter(_ s: String) throws -> Int {
        let t = s.lowercased().hasSuffix("s") ? String(s.dropLast()) : s
        guard let us = LiveExposure.shutter(t) else {
            throw CameraError.invalid("shutter \"\(s)\": use a value from the camera's dial, 1/8000 to 30, e.g. 1/250 or 2")
        }
        return us
    }

    /// "2.8", "f/2.8".
    public static func aperture(_ s: String) throws -> Double {
        let t = s.lowercased().hasPrefix("f/") ? String(s.dropFirst(2)) : s
        guard let f = Double(t), (0.9...64).contains(f) else { throw CameraError.invalid("aperture \"\(s)\": use e.g. 2.8") }
        return f
    }

    /// "+0.3", "-1", "0.67": thirds of a stop.
    public static func compensation(_ s: String) throws -> Int {
        guard let v = Double(s), (-5...5).contains(v) else { throw CameraError.invalid("exposure compensation \"\(s)\": use -5 to +5, e.g. +0.3") }
        let thirds = (v * 3).rounded()
        guard abs(v - thirds / 3) < 0.05 else { throw CameraError.invalid("exposure compensation \"\(s)\": only thirds of a stop (0.3, 0.7, 1)") }
        return Int(thirds)
    }
}
