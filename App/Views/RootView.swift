import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Group {
            if let session = model.session {
                LibraryView(session: session)
                    .id(session.root)
            } else {
                WelcomeView()
            }
        }
        .frame(minWidth: 900, minHeight: 600)
        .alert(
            "Something went wrong",
            isPresented: Binding(
                get: { model.lastError != nil },
                set: { if !$0 { model.lastError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.lastError ?? "")
        }
        .sheet(
            isPresented: Binding(
                get: { model.cloud.newRecoveryKey != nil },
                set: { if !$0 { model.cloud.confirmRecoveryKeySaved() } }
            )
        ) {
            NewRecoveryKeySheet(recoveryKey: model.cloud.newRecoveryKey ?? "") {
                model.cloud.confirmRecoveryKeySaved()
            }
        }
    }
}
