import SwiftUI

struct MainTabView: View {
    @Environment(AppState.self) var appState
    @State private var selectedTab = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            ContentView()
                .tabItem {
                    Label("语音输入", systemImage: "mic.fill")
                }
                .tag(0)

            TodoListView()
                .tabItem {
                    Label("待办", systemImage: "checklist")
                }
                .tag(1)

            MeetingRecordView()
                .tabItem {
                    Label("会议录音", systemImage: "waveform")
                }
                .tag(2)

            VoiceMemoRecordView()
                .tabItem {
                    Label("语音备忘", systemImage: "note.text")
                }
                .tag(3)

            SettingsView()
                .tabItem {
                    Label("设置", systemImage: "gearshape.fill")
                }
                .tag(4)
        }
        .tint(.blue)
        .toastHost()
    }
}
