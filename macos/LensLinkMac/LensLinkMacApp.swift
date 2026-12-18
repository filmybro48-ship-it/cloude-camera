import SwiftUI

@main
struct LensLinkMacApp: App {
    @StateObject private var receiver = Receiver()

    var body: some Scene {
        WindowGroup("LensLink") {
            ContentView()
                .environmentObject(receiver)
                .frame(minWidth: 720, minHeight: 460)
        }
    }
}
