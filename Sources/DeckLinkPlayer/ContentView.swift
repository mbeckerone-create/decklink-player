import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import DeckLinkBridge

struct ContentView: View {
    @EnvironmentObject var model: PlayerModel
    @State private var dropTargeted = false
    @AppStorage("previewMode") private var previewMode = PreviewMode.output

    var body: some View {
        VStack(spacing: 0) {
            preview
            Divider()
            transport
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            Divider()
            VStack(spacing: 12) {
                outputPanel
                layoutPanel
            }
            .padding(16)
        }
        .frame(minWidth: 900, minHeight: 800)
        .onAppear { model.preview.isActive = previewMode == .output }
        .onChange(of: previewMode) { model.preview.isActive = $0 == .output }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted, perform: handleDrop)
        .alert("Error", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    // MARK: Preview

    private var preview: some View {
        ZStack {
            Color.black
            PlayerLayerView(player: model.player)
                .opacity(previewMode == .source ? 1 : 0)
            if previewMode == .output {
                OutputPreviewView(preview: model.preview, outputSize: model.outputSize)
            }
            if model.fileURL == nil {
                VStack(spacing: 10) {
                    Image(systemName: "film")
                        .font(.system(size: 44))
                    Text("Drop a video file here or click Open…")
                }
                .foregroundStyle(.secondary)
            }
            if dropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.accentColor, lineWidth: 3)
                    .padding(6)
            }
            VStack {
                HStack {
                    Spacer()
                    Picker("", selection: $previewMode) {
                        Text("Output").tag(PreviewMode.output)
                        Text("Source").tag(PreviewMode.source)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 150)
                    .help("Output shows exactly what goes to the DeckLink, layout applied")
                }
                Spacer()
            }
            .padding(8)
        }
        .frame(minHeight: 300)
    }

    // MARK: Transport

    private var transport: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Text(model.timecode(model.currentTime))
                    .font(.system(.body, design: .monospaced))
                Slider(
                    value: Binding(
                        get: { model.currentTime },
                        set: { model.scrub(to: $0) }),
                    in: 0...max(model.duration, 0.001),
                    onEditingChanged: { editing in
                        editing ? model.beginScrub() : model.endScrub()
                    })
                    .disabled(model.fileURL == nil)
                Text(model.timecode(model.duration))
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 14) {
                Button { model.openPanel() } label: { Label("Open…", systemImage: "folder") }
                    .keyboardShortcut("o")

                Text(fileInfo)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                Group {
                    Button { model.goToStart() } label: { Image(systemName: "backward.end.fill") }
                        .keyboardShortcut(.home, modifiers: [])
                        .help("Go to start (Home)")
                    Button { model.step(-1) } label: { Image(systemName: "backward.frame.fill") }
                        .keyboardShortcut(.leftArrow, modifiers: [])
                        .help("Back one frame (←)")
                    Button { model.togglePlay() } label: {
                        Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                            .frame(width: 22)
                    }
                    .keyboardShortcut(.space, modifiers: [])
                    .help("Play / Pause (Space)")
                    Button { model.step(1) } label: { Image(systemName: "forward.frame.fill") }
                        .keyboardShortcut(.rightArrow, modifiers: [])
                        .help("Forward one frame (→)")
                    Button { model.goToEnd() } label: { Image(systemName: "forward.end.fill") }
                        .keyboardShortcut(.end, modifiers: [])
                        .help("Go to end (End)")
                }
                .disabled(model.fileURL == nil)

                Toggle(isOn: $model.loop) { Image(systemName: "repeat") }
                    .toggleStyle(.button)
                    .help("Loop")

                Spacer()
            }
        }
    }

    private var fileInfo: String {
        guard let url = model.fileURL else { return "No file" }
        let w = Int(model.fileSize.width), h = Int(model.fileSize.height)
        return "\(url.lastPathComponent)  •  \(w)×\(h)  •  \(String(format: "%.3f", model.fileFrameRate)) fps\(model.hasAudio ? "" : "  •  no audio")"
    }

    // MARK: Output

    private var outputPanel: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Picker("Device", selection: $model.selectedDeviceIndex) {
                        if model.devices.isEmpty {
                            Text("None").tag(-1)
                        }
                        ForEach(Array(model.devices.enumerated()), id: \.offset) { index, device in
                            Text(device.name).tag(index)
                        }
                    }
                    .frame(maxWidth: 300)

                    Button { model.refreshDevices() } label: { Image(systemName: "arrow.clockwise") }
                        .help("Rescan DeckLink devices")

                    Picker("Mode", selection: $model.selectedModeID) {
                        if model.modes.isEmpty {
                            Text("None").tag(UInt32(0))
                        }
                        ForEach(model.modes, id: \.modeID) { mode in
                            Text(mode.name).tag(mode.modeID)
                        }
                    }
                    .frame(maxWidth: 260)
                    .disabled(model.modes.isEmpty)

                    Button("Match File") { model.selectBestMode() }
                        .disabled(model.fileURL == nil || model.modes.isEmpty)
                        .help("Pick the mode that matches the file's resolution and frame rate")
                }

                HStack(spacing: 16) {
                    Button {
                        model.toggleOutput()
                    } label: {
                        Label(model.outputActive ? "Stop Output" : "Start Output",
                              systemImage: model.outputActive ? "stop.circle.fill" : "dot.radiowaves.left.and.right")
                            .frame(minWidth: 120)
                    }
                    .controlSize(.large)
                    .tint(model.outputActive ? .red : .accentColor)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.devices.isEmpty)
                    .keyboardShortcut("r", modifiers: [.command, .shift])

                    Toggle("Embed audio on SDI/HDMI", isOn: $model.sdiAudio)
                    Toggle("Play audio on Mac", isOn: $model.monitorOnMac)

                    Spacer()

                    Circle()
                        .fill(model.outputActive ? Color.red : Color.secondary.opacity(0.4))
                        .frame(width: 10, height: 10)
                    Text(model.status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

            }
            .padding(6)
        } label: {
            HStack {
                Text("DeckLink Output")
                if let v = model.driverVersion {
                    Text("Desktop Video \(v)").foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: Layout

    private var layoutPanel: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Text("Scale")
                    Picker("Scale", selection: Binding(get: { model.layout.mode }, set: { model.setScaleMode($0) })) {
                        ForEach(ScaleMode.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 340)

                    Spacer()

                    Button("Load Preset…") { model.loadPreset() }
                    Button("Save Preset…") { model.savePreset() }
                }

                HStack(spacing: 8) {
                    Text("Output area").frame(width: 82, alignment: .leading)
                    if model.layout.mode == .custom {
                        numberField("X", $model.layout.dest.x)
                        numberField("Y", $model.layout.dest.y)
                        numberField("W", $model.layout.dest.width)
                        numberField("H", $model.layout.dest.height)
                        Button("Match Aspect") { model.matchDestAspect() }
                            .help("Set H from W so the picture keeps its shape")
                        Button("Full Frame") {
                            model.layout.dest = PixelRect(x: 0, y: 0, width: Int(model.outputSize.width),
                                                          height: Int(model.outputSize.height))
                        }
                    } else {
                        let r = model.currentDestRect
                        Text("X \(r.x)  Y \(r.y)  W \(r.width)  H \(r.height)")
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text("(choose Custom to set exact pixels)")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                }

                HStack(spacing: 8) {
                    Toggle("Crop source", isOn: $model.layout.cropEnabled)
                        .frame(width: 104, alignment: .leading)
                    Group {
                        numberField("X", $model.layout.crop.x)
                        numberField("Y", $model.layout.crop.y)
                        numberField("W", $model.layout.crop.width)
                        numberField("H", $model.layout.crop.height)
                        Button("Reset") { model.resetCrop() }
                            .disabled(model.fileURL == nil)
                    }
                    .disabled(!model.layout.cropEnabled)
                    Spacer()
                }

                Text("Output raster \(Int(model.outputSize.width))×\(Int(model.outputSize.height)) (set by Mode). Source \(Int(model.fileSize.width))×\(Int(model.fileSize.height)). Everything outside the output area is black.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
        } label: {
            Text("Layout / Video Wall")
        }
    }

    private func numberField(_ label: String, _ value: Binding<Int>) -> some View {
        HStack(spacing: 3) {
            Text(label).foregroundStyle(.secondary)
            TextField(label, value: value, format: .number.grouping(.never))
                .textFieldStyle(.roundedBorder)
                .frame(width: 62)
                .labelsHidden()
                .multilineTextAlignment(.trailing)
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            DispatchQueue.main.async { model.open(url) }
        }
        return true
    }
}

enum PreviewMode: String {
    case output, source
}

/// Live picture of the composited DeckLink output, letterboxed to the output raster's shape.
struct OutputPreviewView: View {
    @ObservedObject var preview: OutputPreview
    let outputSize: CGSize

    var body: some View {
        ZStack {
            if let image = preview.image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.medium)
            } else {
                Color(white: 0.05)
            }
        }
        .aspectRatio(outputSize.width / max(outputSize.height, 1), contentMode: .fit)
        .overlay(Rectangle().stroke(Color.white.opacity(0.25), lineWidth: 1))
        .padding(.vertical, 6)
    }
}

/// AVPlayerLayer preview.
struct PlayerLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        view.layer = layer
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
