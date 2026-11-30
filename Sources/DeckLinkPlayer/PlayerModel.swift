import AVFoundation
import AppKit
import Combine
import DeckLinkBridge

@MainActor
final class PlayerModel: ObservableObject {
    let player = AVPlayer()

    // File
    @Published private(set) var fileURL: URL?
    @Published private(set) var duration: Double = 0
    @Published private(set) var fileFrameRate: Double = 0
    @Published private(set) var fileSize: CGSize = .zero
    @Published private(set) var hasAudio = false

    // Transport
    @Published var currentTime: Double = 0
    @Published private(set) var isPlaying = false
    @Published var loop = false

    // DeckLink
    @Published private(set) var devices: [DLDevice] = []
    @Published var selectedDeviceIndex: Int = -1 { didSet { if oldValue != selectedDeviceIndex { deviceChanged() } } }
    @Published private(set) var modes: [DLDisplayMode] = []
    @Published var selectedModeID: UInt32 = 0 { didSet { if oldValue != selectedModeID { modeChanged() } } }
    @Published private(set) var outputActive = false
    @Published var sdiAudio = true { didSet { if outputActive { restartOutput() } } }
    @Published var monitorOnMac = true { didSet { audioTap.monitorLocally = monitorOnMac } }
    @Published private(set) var status = ""
    @Published private(set) var driverVersion: String?
    @Published var errorMessage: String?

    private var output: DLOutput?
    private let frameSource = FrameSource()
    private let audioTap = AudioTapProcessor()
    private var videoOutput: AVPlayerItemVideoOutput?
    private var timeObserver: Any?
    private var cancellables = Set<AnyCancellable>()
    private var statsTimer: Timer?

    // Scrubbing ("chase time" seeking so dragging stays responsive)
    private var isScrubbing = false
    private var isSeeking = false
    private var chaseTime: CMTime = .zero

    init() {
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.isScrubbing else { return }
                self.currentTime = time.seconds.isFinite ? time.seconds : 0
            }
        }
        player.publisher(for: \.rate)
            .receive(on: RunLoop.main)
            .sink { [weak self] rate in self?.isPlaying = rate != 0 }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)
            .receive(on: RunLoop.main)
            .sink { [weak self] note in self?.itemDidEnd(note) }
            .store(in: &cancellables)

        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateStatus() }
        }
        refreshDevices()
    }

    // MARK: - File

    func openPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .audiovisualContent]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            open(url)
        }
    }

    func open(_ url: URL) {
        Task { await load(url) }
    }

    private func load(_ url: URL) async {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        do {
            let (assetDuration, videoTracks, audioTracks) = try await (
                asset.load(.duration),
                asset.loadTracks(withMediaType: .video),
                asset.loadTracks(withMediaType: .audio))

            guard let videoTrack = videoTracks.first else {
                errorMessage = "\(url.lastPathComponent) has no video track."
                return
            }
            let (naturalSize, transform, fps) = try await videoTrack.load(.naturalSize, .preferredTransform, .nominalFrameRate)
            let size = naturalSize.applying(transform)

            let item = AVPlayerItem(asset: asset)
            if let audioTrack = audioTracks.first {
                item.audioMix = audioTap.makeAudioMix(for: audioTrack)
            }

            player.pause()
            player.replaceCurrentItem(with: item)
            output?.flushAudio()

            fileURL = url
            duration = assetDuration.seconds.isFinite ? assetDuration.seconds : 0
            fileFrameRate = Double(fps)
            fileSize = CGSize(width: abs(size.width), height: abs(size.height))
            hasAudio = !audioTracks.isEmpty
            currentTime = 0

            if !outputActive { selectBestMode() }
            attachVideoOutput()
        } catch {
            errorMessage = "Couldn't open \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    /// (Re)create the AVPlayerItemVideoOutput so AVFoundation decodes straight to
    /// 8-bit UYVY at the DeckLink mode's resolution.
    private func attachVideoOutput() {
        guard let item = player.currentItem else { return }
        if let old = videoOutput { item.remove(old) }

        let mode = selectedMode
        let width = mode?.width ?? Int(fileSize.width)
        let height = mode?.height ?? Int(fileSize.height)
        guard width > 0, height > 0 else { return }

        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_422YpCbCr8,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ])
        item.add(output)
        videoOutput = output
        frameSource.setVideoOutput(output)

        // When paused, nudge AVFoundation so the new output has a frame to hand over.
        if !isPlaying { seekExact(player.currentTime()) }
    }

    // MARK: - Transport

    func togglePlay() {
        guard player.currentItem != nil else { return }
        if isPlaying {
            player.pause()
        } else {
            if currentTime >= duration - 0.05 { seekExact(.zero) }
            player.play()
        }
    }

    func step(_ frames: Int) {
        player.pause()
        player.currentItem?.step(byCount: frames)
        frameSource.requestRefresh()
        output?.flushAudio()
    }

    func goToStart() { player.pause(); seekExact(.zero) }

    func goToEnd() {
        player.pause()
        let end = CMTime(seconds: max(duration - frameDurationSeconds, 0), preferredTimescale: 600)
        seekExact(end)
    }

    func beginScrub() {
        isScrubbing = true
    }

    func scrub(to seconds: Double) {
        currentTime = seconds
        chase(to: CMTime(seconds: seconds, preferredTimescale: 600))
    }

    func endScrub() {
        isScrubbing = false
    }

    private var frameDurationSeconds: Double { fileFrameRate > 0 ? 1 / fileFrameRate : 1.0 / 30 }

    private func seekExact(_ time: CMTime) {
        output?.flushAudio()
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            MainActor.assumeIsolated { self?.frameSource.requestRefresh() }
        }
    }

    private func chase(to time: CMTime) {
        chaseTime = time
        guard !isSeeking else { return }
        runChaseSeek()
    }

    private func runChaseSeek() {
        isSeeking = true
        let target = chaseTime
        output?.flushAudio()
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.frameSource.requestRefresh()
                if CMTimeCompare(target, self.chaseTime) == 0 {
                    self.isSeeking = false
                } else {
                    self.runChaseSeek()
                }
            }
        }
    }

    private func itemDidEnd(_ note: Notification) {
        guard (note.object as? AVPlayerItem) === player.currentItem else { return }
        if loop {
            output?.flushAudio()
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                MainActor.assumeIsolated { self?.player.play() }
            }
        }
    }

    // MARK: - DeckLink devices & modes

    var selectedMode: DLDisplayMode? { modes.first { $0.modeID == selectedModeID } }

    func refreshDevices() {
        stopOutput()
        driverVersion = DLOutput.driverVersion()
        devices = DLOutput.availableDevices()
        if devices.isEmpty {
            selectedDeviceIndex = -1
            output = nil
            modes = []
            status = driverVersion == nil
                ? "Desktop Video driver not installed"
                : "No DeckLink output devices found"
        } else if selectedDeviceIndex < 0 || selectedDeviceIndex >= devices.count {
            selectedDeviceIndex = 0
        } else {
            deviceChanged()
        }
    }

    private func deviceChanged() {
        let wasActive = outputActive
        stopOutput()
        guard selectedDeviceIndex >= 0, selectedDeviceIndex < devices.count else {
            output = nil
            modes = []
            return
        }
        let newOutput = DLOutput(device: devices[selectedDeviceIndex])
        output = newOutput
        modes = newOutput.displayModes
        if selectedMode == nil { selectBestMode() }
        if wasActive { startOutput() }
    }

    private func modeChanged() {
        attachVideoOutput()
        if outputActive { restartOutput() }
    }

    /// Pick the mode matching the file's resolution and frame rate, falling back sensibly.
    func selectBestMode() {
        guard !modes.isEmpty else { return }
        let w = Int(fileSize.width), h = Int(fileSize.height)
        let fps = fileFrameRate
        func rateMatches(_ m: DLDisplayMode) -> Bool { fps > 0 && abs(m.framesPerSecond - fps) < 0.02 }

        let best =
            modes.first { $0.width == w && $0.height == h && rateMatches($0) && !$0.interlaced } ??
            modes.first { $0.width == w && $0.height == h && rateMatches($0) } ??
            modes.first { $0.width == 1920 && $0.height == 1080 && rateMatches($0) && !$0.interlaced } ??
            modes.first { rateMatches($0) } ??
            modes.first { $0.width == 1920 && $0.height == 1080 && !$0.interlaced } ??
            modes[0]
        selectedModeID = best.modeID
    }

    // MARK: - Output

    func toggleOutput() {
        outputActive ? stopOutput() : startOutput()
    }

    func startOutput() {
        guard let output, let mode = selectedMode else {
            errorMessage = "Choose a DeckLink device and video mode first."
            return
        }
        let source = frameSource
        output.frameProvider = { hostTime in
            source.pixelBuffer(forHostTime: hostTime).map { Unmanaged.passRetained($0) }
        }
        frameSource.requestRefresh()
        do {
            try output.start(with: mode, enableAudio: sdiAudio)
            audioTap.output = output
            outputActive = true
        } catch {
            outputActive = false
            errorMessage = error.localizedDescription
        }
        updateStatus()
    }

    func stopOutput() {
        audioTap.output = nil
        output?.stop()
        output?.frameProvider = nil
        outputActive = false
        updateStatus()
    }

    private func restartOutput() {
        stopOutput()
        startOutput()
    }

    private func updateStatus() {
        guard let output else { return }
        if outputActive, let mode = output.activeMode {
            status = "On air: \(mode.name)  •  late \(output.lateFrames)  •  dropped \(output.droppedFrames)"
        } else {
            status = "Output stopped"
        }
    }

    // MARK: - Formatting

    func timecode(_ seconds: Double) -> String {
        let fps = max(Int(fileFrameRate.rounded()), 1)
        let totalFrames = Int((seconds * (fileFrameRate > 0 ? fileFrameRate : 30)).rounded())
        let f = totalFrames % fps
        let s = (totalFrames / fps) % 60
        let m = (totalFrames / fps / 60) % 60
        let h = totalFrames / fps / 3600
        return String(format: "%02d:%02d:%02d:%02d", h, m, s, f)
    }
}
