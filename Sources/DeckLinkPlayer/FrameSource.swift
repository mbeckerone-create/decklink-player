import AVFoundation
import CoreImage
import VideoToolbox

/// Pulls decoded frames from AVPlayer, applies the crop/scale/position layout onto an
/// output-sized black raster, and converts the result to 8-bit UYVY for the DeckLink.
/// Thread-safe: called from the DeckLink output thread and the UI preview timer.
final class FrameSource: @unchecked Sendable {
    private let lock = NSLock()

    private var videoOutput: AVPlayerItemVideoOutput?
    private var forceRefresh = true
    private var lastSource: CVPixelBuffer?

    private var layout = VideoLayout()
    private var outputSize = CGSize(width: 1920, height: 1080)
    private var dirty = true

    // Render resources (Core Image has no UYVY target, so: CI → BGRA → VideoToolbox → UYVY).
    private let ciContext = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
    private var bgraPool: CVPixelBufferPool?
    private var yuvPool: CVPixelBufferPool?
    private var transfer: VTPixelTransferSession?

    init() {
        var session: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
        if let session {
            VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
                                 value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        }
        transfer = session
    }

    // MARK: Configuration (main thread)

    func setVideoOutput(_ output: AVPlayerItemVideoOutput?) {
        lock.withLock {
            videoOutput = output
            lastSource = nil
            forceRefresh = true
            dirty = true
        }
    }

    func setLayout(_ newLayout: VideoLayout) {
        lock.withLock {
            layout = newLayout
            dirty = true
        }
    }

    func setOutputSize(_ size: CGSize) {
        lock.withLock {
            guard size != outputSize, size.width > 0, size.height > 0 else { return }
            outputSize = size
            bgraPool = nil
            yuvPool = nil
            dirty = true
        }
    }

    /// Ask for a fresh frame next time even if AVFoundation says nothing changed.
    func requestRefresh() {
        lock.withLock { forceRefresh = true }
    }

    // MARK: DeckLink thread

    /// A UYVY frame for `hostTime`, or nil to repeat the previous one.
    func outputFrame(forHostTime hostTime: CFTimeInterval) -> CVPixelBuffer? {
        lock.withLock {
            let changed = pullSource(hostTime: hostTime)
            guard changed || dirty else { return nil }
            dirty = false
            return renderOutput()
        }
    }

    // MARK: UI preview

    /// A downscaled picture of exactly what goes to air. `pull` = also advance the
    /// source (use when the DeckLink output isn't running and driving it).
    func previewImage(hostTime: CFTimeInterval, pull: Bool, maxWidth: CGFloat = 960) -> CGImage? {
        lock.withLock {
            if pull { _ = pullSource(hostTime: hostTime) }
            let image = composite()
            let scale = min(1, maxWidth / outputSize.width)
            let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let rect = CGRect(x: 0, y: 0, width: (outputSize.width * scale).rounded(),
                              height: (outputSize.height * scale).rounded())
            return ciContext.createCGImage(scaled, from: rect, format: .RGBA8,
                                           colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        }
    }

    // MARK: Internals (call with lock held)

    private func pullSource(hostTime: CFTimeInterval) -> Bool {
        guard let output = videoOutput else { return false }
        let itemTime = output.itemTime(forHostTime: hostTime)
        guard forceRefresh || output.hasNewPixelBuffer(forItemTime: itemTime) else { return false }
        guard let buffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) else { return false }
        forceRefresh = false
        lastSource = buffer
        return true
    }

    private func composite() -> CIImage {
        let outRect = CGRect(origin: .zero, size: outputSize)
        let black = CIImage(color: .black).cropped(to: outRect)
        guard let src = lastSource else { return black }

        let image = CIImage(cvPixelBuffer: src)
        let srcSize = image.extent.size

        // Layout rects are top-left origin; Core Image is bottom-left.
        let crop = layout.cropRect(sourceSize: srcSize)
        let cropCI = CGRect(x: crop.minX, y: srcSize.height - crop.maxY, width: crop.width, height: crop.height)
        let dest = layout.destRect(contentSize: crop.size, outputSize: outputSize)
        let destCI = CGRect(x: dest.minX, y: outputSize.height - dest.maxY, width: dest.width, height: dest.height)

        let transform = CGAffineTransform(translationX: -cropCI.minX, y: -cropCI.minY)
            .concatenating(CGAffineTransform(scaleX: dest.width / crop.width, y: dest.height / crop.height))
            .concatenating(CGAffineTransform(translationX: destCI.minX, y: destCI.minY))

        let placed = image.cropped(to: cropCI)
            .clampedToExtent().cropped(to: cropCI) // avoid soft transparent edges when scaling
            .transformed(by: transform)
            .cropped(to: destCI)
        return placed.composited(over: black).cropped(to: outRect)
    }

    private func renderOutput() -> CVPixelBuffer? {
        let w = Int(outputSize.width), h = Int(outputSize.height)
        if bgraPool == nil { bgraPool = makePool(kCVPixelFormatType_32BGRA, w, h) }
        if yuvPool == nil { yuvPool = makePool(kCVPixelFormatType_422YpCbCr8, w, h) }
        guard let bgraPool, let yuvPool, let transfer else { return nil }

        var bgra: CVPixelBuffer?
        var yuv: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, bgraPool, &bgra)
        CVPixelBufferPoolCreatePixelBuffer(nil, yuvPool, &yuv)
        guard let bgra, let yuv else { return nil }

        ciContext.render(composite(), to: bgra, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: nil)
        CVBufferSetAttachment(yuv, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        guard VTPixelTransferSessionTransferImage(transfer, from: bgra, to: yuv) == noErr else { return nil }
        return yuv
    }

    private func makePool(_ format: OSType, _ w: Int, _ h: Int) -> CVPixelBufferPool? {
        var pool: CVPixelBufferPool?
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: format,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 6] as CFDictionary,
                                attrs as CFDictionary, &pool)
        return pool
    }
}
