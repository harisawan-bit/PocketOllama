import SwiftUI

public struct MainTabView: View {
    @State private var selectedTab: Int = 0

    init() {}

    public var body: some View {
        TabView(selection: $selectedTab) {
            DashboardBentoView()
                .tabItem {
                    Label("Server", systemImage: "cpu.fill")
                }
                .tag(0)

            ChatPlaygroundView()
                .tabItem {
                    Label("Chat", systemImage: "terminal.fill")
                }
                .tag(1)

            ModelStoreView()
                .tabItem {
                    Label("Models", systemImage: "folder.fill")
                }
                .tag(2)
        }
        .tint(PocketTheme.devCyan)
    }
}
