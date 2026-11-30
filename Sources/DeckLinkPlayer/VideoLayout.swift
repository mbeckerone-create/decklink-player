import CoreGraphics
import Foundation

/// Integer pixel rectangle, top-left origin (like every video tool / wall processor uses).
struct PixelRect: Codable, Equatable {
    var x: Int
    var y: Int
    var width: Int
    var height: Int

    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    init(_ r: CGRect) {
        self.init(x: Int(r.minX.rounded()), y: Int(r.minY.rounded()),
                  width: Int(r.width.rounded()), height: Int(r.height.rounded()))
    }
}

enum ScaleMode: String, Codable, CaseIterable, Identifiable {
    case fit, fill, stretch, native, custom
    var id: String { rawValue }
    var label: String {
        switch self {
        case .fit: return "Fit"
        case .fill: return "Fill"
        case .stretch: return "Stretch"
        case .native: return "1:1"
        case .custom: return "Custom"
        }
    }
}

/// Where the (optionally cropped) source lands inside the DeckLink output raster.
struct VideoLayout: Codable, Equatable {
    var mode: ScaleMode = .fit
    /// Destination in output pixels; used when `mode == .custom`.
    var dest = PixelRect(x: 0, y: 0, width: 1920, height: 1080)
    /// Source crop in source pixels.
    var cropEnabled = false
    var crop = PixelRect(x: 0, y: 0, width: 1920, height: 1080)

    /// Crop rectangle clamped to the source.
    func cropRect(sourceSize: CGSize) -> CGRect {
        let full = CGRect(origin: .zero, size: sourceSize)
        guard cropEnabled else { return full }
        let r = crop.cgRect.intersection(full)
        return (r.isNull || r.width < 2 || r.height < 2) ? full : r
    }

    /// Destination rectangle (top-left origin, output pixels) for a source region of `contentSize`.
    func destRect(contentSize: CGSize, outputSize: CGSize) -> CGRect {
        let out = CGRect(origin: .zero, size: outputSize)
        guard contentSize.width > 0, contentSize.height > 0 else { return out }
        switch mode {
        case .stretch:
            return out
        case .fit, .fill:
            let sx = outputSize.width / contentSize.width
            let sy = outputSize.height / contentSize.height
            let s = mode == .fit ? min(sx, sy) : max(sx, sy)
            let w = contentSize.width * s, h = contentSize.height * s
            return CGRect(x: (outputSize.width - w) / 2, y: (outputSize.height - h) / 2, width: w, height: h)
        case .native:
            return CGRect(origin: .zero, size: contentSize)
        case .custom:
            return dest.width > 0 && dest.height > 0 ? dest.cgRect : out
        }
    }
}

/// A saved video-wall setup: layout plus the output mode it was made for.
struct LayoutPreset: Codable {
    var layout: VideoLayout
    var modeID: UInt32?
    var modeName: String?
}
