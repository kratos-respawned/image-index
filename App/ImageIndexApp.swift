import SwiftUI

@main
struct ImageIndexApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
        }
        Settings {
            Form { IndexingSettings() }
                .formStyle(.grouped)
                .frame(width: 420)
                .fixedSize(horizontal: false, vertical: true)
                .environment(model)
        }
    }
}
