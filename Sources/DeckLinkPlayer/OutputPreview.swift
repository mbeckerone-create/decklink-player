import AppKit
import Combine
import QuartzCore

/// Renders a live thumbnail of exactly what is being sent to the DeckLink (layout applied).
/// Kept separate from PlayerModel so its ~12 fps updates don't redraw the whole window.
@MainActor
final class OutputPreview: ObservableObject {
    @Published private(set) var image: CGImage?

    /// True while the DeckLink output is running (it then advances the source itself).
    var outputDriven = false

    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            isActive ? start() : stop()
        }
    }

    private let source: FrameSource
    private var timer: Timer?

    init(source: FrameSource) {
        self.source = source
    }

    private func start() {
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 12.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        let source = self.source
        let pull = !outputDriven
        let now = CACurrentMediaTime()
        DispatchQueue.global(qos: .userInitiated).async {
            let img = source.previewImage(hostTime: now, pull: pull)
            DispatchQueue.main.async { [weak self] in self?.image = img }
        }
    }
}
