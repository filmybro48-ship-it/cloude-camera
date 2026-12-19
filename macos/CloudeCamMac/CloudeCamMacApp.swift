import SwiftUI

@main
struct CloudeCamMacApp: App {
    @StateObject private var receiver = Receiver()

    var body: some Scene {
        WindowGroup("CloudeCam") {
            ContentView()
                .environmentObject(receiver)
                .frame(minWidth: 720, minHeight: 460)
        }
    }
}
