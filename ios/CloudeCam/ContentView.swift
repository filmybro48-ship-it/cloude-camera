import SwiftUI

/// Deliberately bare: the iPhone only captures and sends. Every control lives in the PC app.
/// Pure black background (AMOLED pixels off), no camera preview, no materials/blur, no animation.
struct ContentView: View {
    @EnvironmentObject var e: StreamEngine

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if !e.dimScreen {
                VStack(spacing: 6) {
                    Text(e.connected ? "Streaming to PC" : "Waiting for PC")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundColor(e.connected ? .green : .gray)
                    Text(e.status).font(.footnote).foregroundColor(.gray).multilineTextAlignment(.center)
                    Text("Control everything from the CloudeCam app on your PC.\nScreen turns fully black after 1 minute - tap to wake.")
                        .font(.caption2).foregroundColor(Color(white: 0.4)).multilineTextAlignment(.center)
                }
                .padding(24)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { e.touch(); e.dimScreen = false }
        .statusBarHidden(e.dimScreen)
        .persistentSystemOverlays(e.dimScreen ? .hidden : .automatic)
    }
}
