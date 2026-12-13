// The aspect ratio of a full-size render: D185 field 3 (image size) at L, which the camera honours when D183 = 1. The
// camera crops around the centre; the RAF is untouched.
//
// Codes: the X100VI value set in `D185ImageSize` (L 3:2 = 7, 16:9 = 8, 1:1 = 9, 4:3 = 14, 5:4 = 16).
// VERIFIED-HW 2026-12-13, GFX100S fw 2.13, one 4:3 RAF, D183 = 1, the rest of the profile unchanged: 14 → 11648×8736,
// 9 → 8736×8736, 16 → 10928×8736, 7 → 11648×7768, 8 → 11648×6552; the square is cut from the centre. A vertical RAF
// (14, 9, 7, 8) gave the same pixel sizes, lying, with EXIF orientation 8. The body's 65:24 and 7:6 have no known code
// and are not offered. See docs/FUJIFILM-PROTOCOL.md, section 6.
import Foundation

public enum RenderAspect: String, CaseIterable, Codable, Sendable {
    case fourByThree = "4:3"
    case square = "1:1"
    case fiveByFour = "5:4"
    case threeByTwo = "3:2"
    case sixteenByNine = "16:9"

    /// "1:1" or "1x1" (any case); nil for anything else, including ratios not checked on a camera.
    public init?(argument: String) {
        let t = argument.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "x", with: ":")
        self.init(rawValue: t)
    }

    /// The `RenderSettings.imageSize` name: the large size at this ratio ("L 1:1").
    public var imageSize: String { "L \(rawValue)" }

    /// The D185 image-size code for `imageSize`.
    public var imageSizeCode: Int { D185ImageSize.code(imageSize)! }

    /// For file names: "1x1", "16x9".
    public var fileTag: String { rawValue.replacingOccurrences(of: ":", with: "x") }

    private var ratio: (long: Int, short: Int) {
        switch self {
        case .fourByThree: (4, 3)
        case .square: (1, 1)
        case .fiveByFour: (5, 4)
        case .threeByTwo: (3, 2)
        case .sixteenByNine: (16, 9)
        }
    }

    /// Whether a `width` × `height` image has this ratio, either way up, within 0.5% (the camera rounds to whole
    /// pixels: 11648×7768 is 3:2 to 0.04%). The nearest other ratios are 6% or more apart.
    public func matches(width: Int, height: Int) -> Bool {
        let long = max(width, height), short = min(width, height)
        guard short > 0 else { return false }
        let wanted = Double(ratio.long) / Double(ratio.short)
        return abs(Double(long) / Double(short) / wanted - 1) <= 0.005
    }

    /// The pixel size each ratio rendered at on the camera, per model (as the camera names itself, e.g. "GFX100S").
    /// Only these models take `--aspect`.
    public static let verifiedSizes: [String: [RenderAspect: (width: Int, height: Int)]] = [
        "GFX100S": [
            .fourByThree: (11648, 8736), .square: (8736, 8736), .fiveByFour: (10928, 8736),
            .threeByTwo: (11648, 7768), .sixteenByNine: (11648, 6552),
        ],
    ]

    /// The ratios checked on `model` ("GFX100S", "GFX 100S" and "gfx100s" are one model); empty when none are.
    public static func verified(forModel model: String) -> [RenderAspect] {
        guard let sizes = verifiedSizes[modelKey(model)] else { return [] }
        return allCases.filter { sizes[$0] != nil }
    }

    /// The size this ratio rendered at on `model`, if it was checked there.
    public static func verifiedSize(_ aspect: RenderAspect, model: String) -> (width: Int, height: Int)? {
        verifiedSizes[modelKey(model)]?[aspect]
    }

    static func modelKey(_ model: String) -> String {
        let key = model.uppercased().replacingOccurrences(of: " ", with: "")
        return verifiedSizes.keys.first { $0.uppercased().replacingOccurrences(of: " ", with: "") == key } ?? key
    }
}
