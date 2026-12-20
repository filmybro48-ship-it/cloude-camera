import SwiftUI
import AVFoundation
import PhotosUI

struct PreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    func makeUIView(context: Context) -> PreviewUIView {
        let v = PreviewUIView()
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspect
        return v
    }
    func updateUIView(_ uiView: PreviewUIView, context: Context) {}
}

final class PreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

struct ContentView: View {
    @EnvironmentObject var e: StreamEngine
    @State private var showPanel = true
    @State private var photoItem: PhotosPickerItem?
    @State private var showLUTPicker = false

    var body: some View {
        ZStack(alignment: .bottom) {
            GeometryReader { geo in
                PreviewView(session: e.camera.session)
                    .contentShape(Rectangle())
                    .onTapGesture { p in
                        e.tapFocus(CGPoint(x: p.x / geo.size.width, y: p.y / geo.size.height))
                    }
            }.ignoresSafeArea()
            VStack(spacing: 8) {
                statusBar
                if showPanel { controls }
                Button(showPanel ? "Hide controls" : "Show controls") { showPanel.toggle() }
                    .font(.footnote)
            }
            .padding(10)
            .background(.ultraThinMaterial)
        }
        .fileImporter(isPresented: $showLUTPicker, allowedContentTypes: [.data, .plainText]) { result in
            if case .success(let url) = result { e.importLUT(from: url) }
        }
        .onChange(of: photoItem) { _, item in
            Task {
                if let data = try? await item?.loadTransferable(type: Data.self) {
                    e.setReplacementImage(UIImage(data: data))
                }
            }
        }
    }

    private var statusBar: some View {
        HStack {
            Circle().fill(e.connected ? .green : .orange).frame(width: 10, height: 10)
            Text(e.status).font(.subheadline.bold())
            Spacer()
            Text(e.addresses.joined(separator: "  ")).font(.caption.monospaced())
        }
    }

    private var controls: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Lens", selection: $e.lens) {
                    ForEach(Lens.allCases.filter { $0.device(cinematic: e.cinematic) != nil }) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)

                HStack {
                    Picker("Res", selection: $e.mode) {
                        ForEach(e.options.map(\.mode)) { Text($0.label).tag($0) }
                    }.pickerStyle(.segmented)
                    Picker("FPS", selection: $e.fps) {
                        ForEach(e.fpsOptions, id: \.self) { Text("\($0)").tag($0) }
                    }.pickerStyle(.segmented).frame(width: 190)
                }
                Picker("Codec", selection: $e.codec) {
                    ForEach(VideoCodec.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)

                Toggle("Auto bitrate (\(Int(e.effectiveBitrateMbps)) Mbps)", isOn: $e.autoBitrate)
                if !e.autoBitrate { slider("Bitrate \(Int(e.bitrateMbps)) Mbps", $e.bitrateMbps, 4...120) }

                Toggle("Cinematic video (iOS 26)", isOn: $e.cinematic)
                if e.cinematicActive {
                    slider("Aperture f/\(String(format: "%.1f", e.aperture))", $e.aperture, e.apertureRange)
                }

                Picker("Stabilization (Off = lowest latency)", selection: $e.stabilization) {
                    ForEach(0..<StreamEngine.stabModes.count, id: \.self) { Text(StreamEngine.stabModes[$0].0).tag($0) }
                }.pickerStyle(.menu)
                Text("Active: \(e.camera.activeStabName)").font(.caption2).foregroundStyle(.secondary)
                HStack {
                    Toggle("Low light", isOn: $e.lowLightBoost)
                    Toggle("HDR", isOn: $e.videoHDR)
                    if e.lens == .front { Toggle("Center Stage", isOn: $e.centerStage) }
                }.font(.footnote)
                slider("Zoom \(String(format: "%.1f", e.zoom))x", $e.zoom, e.zoomRange)
                slider("Exposure \(String(format: "%+.1f", e.exposureBias)) EV", $e.exposureBias, -3...3)
                HStack {
                    Toggle("Torch", isOn: $e.torch)
                    Picker("View", selection: $e.orientation) { Text("Landscape").tag(0); Text("Portrait").tag(1); Text("Land. flip").tag(2); Text("Port. flip").tag(3) }.pickerStyle(.menu)
                    Toggle("Mirror", isOn: $e.mirrored)
                }.font(.footnote)

                Divider()
                Toggle("Manual exposure", isOn: $e.manualExposure)
                if e.manualExposure {
                    slider("ISO \(Int(e.iso))", $e.iso, 25...3200)
                    slider("Shutter 1/\(Int(e.shutterDenominator))", $e.shutterDenominator, 30...1000)
                }
                Toggle("Manual focus", isOn: $e.manualFocus)
                if e.manualFocus { slider("Focus", $e.focusPosition, 0...1) }
                Toggle("Manual white balance", isOn: $e.manualWB)
                if e.manualWB { slider("\(Int(e.kelvin)) K", $e.kelvin, 2500...8000) }

                Divider()
                Picker("Background", selection: $e.background) {
                    ForEach(BackgroundMode.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                if e.background == .blur { slider("Blur \(Int(e.blurRadius))", $e.blurRadius, 4...50) }
                if e.background == .replace || e.background == .chroma {
                    PhotosPicker("Choose background image", selection: $photoItem, matching: .images)
                }

                Divider()
                HStack {
                    Button(e.lutName.map { "LUT: \($0)" } ?? "Import .cube LUT") { showLUTPicker = true }
                    if e.lutName != nil { Button("Clear") { e.clearLUT() } }
                }.font(.footnote)
                if e.lutName != nil { slider("LUT intensity", $e.lutIntensity, 0...1) }
                slider("Brightness", $e.brightness, -0.5...0.5)
                slider("Saturation", $e.saturation, 0...2)
            }
        }
        .frame(maxHeight: 300)
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.caption)
            Slider(value: value, in: range)
        }
    }
}
