// A pretend GFX 100S in USB TETHER SHOOTING AUTO, for the tests and `fuji shoot --rehearse`. It only "shoots" when the
// steps come in the right order: computer in control, half press, focus, full press. Its files are canned bytes.
import Foundation

public actor FakeTetherCamera: PTPTransport {
    public struct Config: Sendable {
        public var model = "GFX100S"
        public var firmware = "2.13"
        /// What D16E answers. Nil = DevicePropNotSupported.
        public var usbMode: Int? = 5
        public var offersCapture = true
        /// What D037 answers: 1 = P/S/A/M, 2 = C1 … 7 = C6. Nil = DevicePropNotSupported.
        public var dial: Data? = PTPPack.u16(1)
        /// The shooting settings. The defaults are what a GFX 100S reported.
        public var settings: [UInt16: Data] = FakeTetherCamera.sampleSettings()
        /// Accept a write to this property, but don't change it.
        public var ignoreWrite: UInt16?
        /// Refuse every write to this property.
        public var refuseWrite: UInt16?
        /// Refuse every write to this property once a frame has been shot.
        public var lockAfterFrame: UInt16?
        /// A write to the key also sets another property, as one setting can move another on a real body.
        public var alsoSets: [UInt16: (code: UInt16, value: Data)] = [:]
        /// Answer DeviceBusy this many times to reads of this property.
        public var busyReads: [UInt16: Int] = [:]
        /// D209 answers after a half press, the last one repeating.
        public var focus: [UInt16] = [1, 1, 2]
        /// The files one release makes.
        public var files: [(name: String, data: Data)] = [
            ("DSCF0001.raf", FakeRawConvCamera.tinyRAF(model: "GFX100S")),
            ("DSCF0002.jpg", FakeRawConvCamera.tinyJPEG(width: 11648, height: 8736)),
        ]
        /// GetObjectHandles calls between the release and each file's appearance.
        public var pollsPerFile = 2
        /// Handles that were in the camera before.
        public var alreadyThere: [UInt32] = []
        /// StorageInfo type of the place the files are in: 3 built-in memory, 4 memory card.
        public var storageType: UInt16 = 3
        /// Hand over this many bytes fewer than ObjectInfo promises, for this file name.
        public var truncated: String?
        /// Answer DeviceBusy this many times, per operation.
        public var busy: [UInt16: Int] = [:]
        public var refuse: [UInt16: UInt16] = [:]
        /// Throw a timeout on this operation.
        public var timeoutOn: UInt16?
        /// Throw a timeout on InitiateCapture when D208 holds this value. The shutter still fires on 0x0304.
        public var timeoutOnRelease: UInt16?
        /// GetObjectHandles answers DeviceBusy this many times after the frame's first file shows up (writing the rest).
        public var busyAfterFirstFile = 0
        /// Don't answer the half press until `letGo()`.
        public var holdHalfPress = false
        /// Grain Off reads this whatever size came before, as a body that forgets the size would. Nil = it keeps the
        /// last size, as a GFX 100S does.
        public var grainOffReads: Int?

        public init() {}
    }

    /// ISO auto 1, f/1.7, 1/250, +0.3 EV, a Classic Chrome look, and RAW+SUPERFINE (read only).
    public static func sampleSettings() -> [UInt16: Data] {
        [0x500E: PTPPack.u16(3), 0x500F: PTPPack.u32(0xFFFF_FFFF), 0x5007: PTPPack.u16(170), 0x500D: PTPPack.u32(3906),
         0x5010: PTPPack.i16(333), 0xD001: PTPPack.u16(11), 0xD02E: PTPPack.u16(0), 0xD007: PTPPack.u16(400),
         0xD023: PTPPack.u16(2), 0xD029: PTPPack.u16(3), 0xD030: PTPPack.u16(2), 0xD189: PTPPack.u16(1), 0x5005: PTPPack.u16(2),
         0xD017: PTPPack.u16(10000), 0xD00B: PTPPack.i16(2), 0xD00C: PTPPack.i16(-4), 0xD320: PTPPack.i16(-10),
         0xD321: PTPPack.i16(-10), 0xD008: PTPPack.i16(20), 0x5015: PTPPack.i16(-20), 0xD01C: PTPPack.u16(0x8000),
         0xD032: PTPPack.i16(0), 0xD104: PTPPack.i16(0), 0xD031: PTPPack.i16(0), 0xD018: PTPPack.u16(7)]
    }

    public private(set) var config: Config
    /// Settings writes the camera answered OK, in order (ignored ones too).
    public private(set) var settingWrites: [UInt16] = []
    /// The settings at the moment of each frame.
    public private(set) var shotWith: [[UInt16: Data]] = []
    /// D207 as it is now. 1 = the camera's own buttons work.
    public private(set) var priority: UInt16 = 1
    public private(set) var halfPressed = false
    public private(set) var framesShot = 0
    public private(set) var deleted: [UInt32] = []
    public private(set) var ops: [UInt16] = []
    public private(set) var releases: [UInt16] = []
    public private(set) var closed = false

    private static let storage: UInt32 = 0x1000_0001
    private var release: UInt16 = 0
    private var focusLeft: [UInt16] = []
    private var objects: [UInt32: (name: String, data: Data)] = [:]
    private var coming: [(polls: Int, handle: UInt32, name: String, data: Data)] = []
    private var nextHandle: UInt32 = 0x1000
    private var writing = 0
    private var held: CheckedContinuation<Void, Never>?
    /// The grain size the body remembers for Off: weak or strong large (4, 5) or Off large (7).
    private var grainLarge: Bool

    public init(config: Config = Config()) {
        self.config = config
        let grain = config.settings[LiveProps.grain.code].map { Int(LE.u16([UInt8]($0), 0)) }
        grainLarge = [4, 5, 7].contains(grain ?? 0)
        for h in config.alreadyThere { objects[h] = ("OLD.JPG", FakeRawConvCamera.tinyJPEG(width: 8, height: 8)) }
    }

    public var handlesInCamera: [UInt32] { objects.keys.sorted() }
    /// The half press arrived and waits for `letGo()`.
    public var isHolding: Bool { held != nil }

    public func letGo() {
        held?.resume()
        held = nil
    }

    public func open(timeout: Duration) async throws {}
    public func close() async { closed = true }

    public func transact(_ op: UInt16, params: [UInt32], dataOut: Data?, timeout: Duration?) async throws -> PTPResult {
        ops.append(op)
        if config.timeoutOn == op { throw CameraError.timeout(String(format: "PTP 0x%04X", op)) }
        if let n = config.busy[op], n > 0 { config.busy[op] = n - 1; return PTPResult(code: PTP.Response.deviceBusy) }
        if let code = config.refuse[op] { return PTPResult(code: code) }
        let first = params.first ?? 0
        switch op {
        case PTP.Op.getDeviceInfo:
            var info = PTPDeviceInfo()
            info.manufacturer = "FUJIFILM"
            info.model = config.model
            info.deviceVersion = config.firmware
            info.serialNumber = "00000000"
            info.operations = [0x1001, 0x1005, 0x1007, 0x1008, 0x1009, 0x100B, 0x1015, 0x1016] + (config.offersCapture ? [0x100E] : [])
            info.properties = [0x500D, 0xD207, 0xD208, 0xD209]
            return ok(info.encoded())
        case PTP.Op.getDevicePropValue: return read(UInt16(first))
        case PTP.Op.setDevicePropValue: return write(UInt16(first), [UInt8](dataOut ?? Data()))
        case PTP.Op.initiateCapture:
            if config.holdHalfPress, release == LiveRelease.halfPress {
                await withCheckedContinuation { held = $0 }
            }
            let r = pressed()
            if let lost = config.timeoutOnRelease, lost == releases.last { throw CameraError.timeout("PTP 0x100E") }
            return r
        case PTP.Op.getStorageInfo: return ok(PTPPack.u16(Int(config.storageType)) + Data(count: 24))
        case PTP.Op.getObjectHandles:
            if writing > 0 { writing -= 1; return PTPResult(code: PTP.Response.deviceBusy) }
            let noneYet = coming.count == config.files.count
            for i in coming.indices { coming[i].polls -= 1 }
            for c in coming where c.polls <= 0 { objects[c.handle] = (c.name, c.data) }
            coming.removeAll { $0.polls <= 0 }
            if noneYet, coming.count < config.files.count { writing = config.busyAfterFirstFile }
            return ok(FujiArray.encode([FujiTether.liveViewHandle] + objects.keys.sorted()))
        case PTP.Op.getObjectInfo:
            guard let o = objects[first] else { return PTPResult(code: PTP.Response.invalidObjectHandle) }
            var d = PTPObjectInfo.encode(layout: .standard, size: o.data.count, filename: o.name, captureDate: nil)
            var id = Data()
            id.appendLE32(Self.storage)
            d.replaceSubrange(0..<4, with: id)
            return ok(d)
        case PTP.Op.getObject:
            guard let o = objects[first] else { return PTPResult(code: PTP.Response.invalidObjectHandle) }
            return ok(config.truncated == o.name ? o.data.dropLast(5) : o.data)
        case FujiRawConverter.Op.deleteObject:
            guard objects.removeValue(forKey: first) != nil else { return PTPResult(code: PTP.Response.invalidObjectHandle) }
            deleted.append(first)
            return ok()
        default: return PTPResult(code: PTP.Response.operationNotSupported)
        }
    }

    private func ok(_ d: Data = Data()) -> PTPResult { PTPResult(code: PTP.Response.ok, data: Data(d)) }

    private func read(_ code: UInt16) -> PTPResult {
        if let n = config.busyReads[code], n > 0 { config.busyReads[code] = n - 1; return PTPResult(code: PTP.Response.deviceBusy) }
        switch code {
        case LiveProps.usbMode.code:
            return config.usbMode.map { ok(PTPPack.u16($0)) } ?? PTPResult(code: PTP.Response.devicePropNotSupported)
        case LiveProps.shootingMode.code: return config.dial.map { ok($0) } ?? PTPResult(code: PTP.Response.devicePropNotSupported)
        case LiveProps.priorityMode.code: return ok(PTPPack.u16(Int(priority)))
        case LiveProps.afStatus.code:
            let now = focusLeft.first ?? 2
            if focusLeft.count > 1 { focusLeft.removeFirst() }
            return ok(PTPPack.u16(Int(now)))
        default:
            return config.settings[code].map { ok($0) } ?? PTPResult(code: PTP.Response.devicePropNotSupported)
        }
    }

    /// The gates that matter for the order: Kelvin needs white balance on Kelvin, DR400 needs ISO 400 or automatic.
    /// Grain as a GFX 100S takes it: 6 and 7 are refused, and Off (1) reads 6 or 7 by the last size written.
    private func writeSetting(_ code: UInt16, _ b: [UInt8]) -> PTPResult {
        let refused = PTPResult(code: PTP.Response.invalidDevicePropValue)
        guard priority == LivePriority.pc.rawValue else { return PTPResult(code: PTP.Response.accessDenied) }
        guard config.settings[code]?.count == b.count, config.refuseWrite != code else { return refused }
        if framesShot > 0, config.lockAfterFrame == code { return refused }
        func u16(_ c: UInt16) -> Int { Int(LE.u16([UInt8](config.settings[c] ?? Data(count: 2)), 0)) }
        if code == LiveProps.colorTemperature.code, u16(LiveProps.whiteBalance.code) != Int(LiveWB.kelvin.rawValue) { return refused }
        let iso = Int(Int32(bitPattern: LE.u32([UInt8](config.settings[LiveProps.sensitivity.code] ?? Data(count: 4)), 0)))
        if code == LiveProps.dynamicRange.code, LE.u16(b, 0) == 400, iso > 0, iso < 400 { return refused }
        if code == LiveProps.sensitivity.code, u16(LiveProps.dynamicRange.code) == 400,
           (1..<400).contains(Int(Int32(bitPattern: LE.u32(b, 0)))) { return refused }
        var value = Data(b)
        if code == LiveProps.grain.code {
            let g = Int(LE.u16(b, 0))
            guard (1...5).contains(g) else { return refused }
            if g == 1 {
                value = PTPPack.u16(config.grainOffReads ?? (grainLarge ? 7 : 6))
            } else if config.ignoreWrite != code {
                grainLarge = g >= 4
            }
        }
        if config.ignoreWrite != code { config.settings[code] = value }
        if let also = config.alsoSets[code] { config.settings[also.code] = also.value }
        settingWrites.append(code)
        return ok()
    }

    private func write(_ code: UInt16, _ b: [UInt8]) -> PTPResult {
        if ShootSettings.codes.contains(code) { return writeSetting(code, b) }
        guard b.count == 2 else { return PTPResult(code: PTP.Response.invalidDevicePropValue) }
        switch code {
        case LiveProps.priorityMode.code: priority = LE.u16(b, 0)
        case LiveProps.release.code: release = LE.u16(b, 0)
        default: return PTPResult(code: PTP.Response.devicePropNotSupported)
        }
        return ok()
    }

    private func pressed() -> PTPResult {
        guard priority == LivePriority.pc.rawValue else { return PTPResult(code: PTP.Response.accessDenied) }
        releases.append(release)
        switch release {
        case LiveRelease.halfPress:
            halfPressed = true
            focusLeft = config.focus
        case LiveRelease.releaseHalf: halfPressed = false
        case LiveRelease.fullPressReleaseHalf:
            guard halfPressed, focusLeft.last == 2 || focusLeft.last == 4 else { return PTPResult(code: PTP.Response.generalError) }
            halfPressed = false
            framesShot += 1
            shotWith.append(config.settings)
            for (i, f) in config.files.enumerated() {
                coming.append((polls: config.pollsPerFile * (i + 1), handle: nextHandle, name: f.name, data: f.data))
                nextHandle += 1
            }
        default: return PTPResult(code: PTP.Response.invalidDevicePropValue)
        }
        return ok()
    }
}
