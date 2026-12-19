import SwiftUI
import AVFoundation
import AppKit

struct DisplayView: NSViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer = CALayer()
        v.layer?.backgroundColor = NSColor.black.cgColor
        layer.frame = v.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        v.layer?.addSublayer(layer)
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct ContentView: View {
    @EnvironmentObject var r: Receiver

    var body: some View {
        VStack(spacing: 0) {
            DisplayView(layer: r.pipeline.layer)
            HStack(spacing: 12) {
                Circle().fill(r.streamInfo.isEmpty ? .orange : .green).frame(width: 10, height: 10)
                VStack(alignment: .leading) {
                    Text(r.streamInfo.isEmpty ? r.status : r.streamInfo).font(.headline)
                    if !r.streamInfo.isEmpty { Text(r.status).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                TextField("iPhone Wi-Fi IP", text: $r.wifiHost).frame(width: 150)
                Button("Connect Wi-Fi") { r.connectWifi() }
            }
            .padding(10)
        }
    }
}
