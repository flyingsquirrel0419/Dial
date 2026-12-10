import SwiftUI
import Combine

@main
struct DialApp: App {
    @StateObject private var player = PlayerViewModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(player)
                .onAppear {
                    // Keep the audio session alive so playback continues on lock screen.
                    UIApplication.shared.beginReceivingRemoteControlEvents()
                }
        }
    }
}
