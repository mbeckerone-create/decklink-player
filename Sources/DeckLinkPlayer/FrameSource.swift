import AVFoundation

/// Thread-safe bridge between AVPlayer's video output and the DeckLink output thread.
final class FrameSource: @unchecked Sendable {
    private let lock = NSLock()
    private var videoOutput: AVPlayerItemVideoOutput?
    private var forceRefresh = true

    func setVideoOutput(_ output: AVPlayerItemVideoOutput?) {
        lock.withLock {
            videoOutput = output
            forceRefresh = true
        }
    }

    /// Ask for a fresh frame next time even if AVFoundation says nothing changed
    /// (after starting output, seeking, or swapping outputs).
    func requestRefresh() {
        lock.withLock { forceRefresh = true }
    }

    /// The picture for `hostTime`, or nil to keep showing the previous one.
    func pixelBuffer(forHostTime hostTime: CFTimeInterval) -> CVPixelBuffer? {
        lock.withLock {
            guard let output = videoOutput else { return nil }
            let itemTime = output.itemTime(forHostTime: hostTime)
            guard forceRefresh || output.hasNewPixelBuffer(forItemTime: itemTime) else { return nil }
            guard let buffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) else {
                return nil
            }
            forceRefresh = false
            return buffer
        }
    }
}
