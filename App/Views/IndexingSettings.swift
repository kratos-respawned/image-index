import SwiftUI
import ImageIndexCore

extension IndexOptions {
    private static let defaultsKey = "indexOptions"

    static func saved() -> IndexOptions {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let options = try? JSONDecoder().decode(IndexOptions.self, from: data)
        else { return IndexOptions() }
        return options
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

struct IndexingSettings: View {
    @Environment(AppModel.self) private var model
    @State private var options = IndexOptions.saved()

    var body: some View {
        Section("Indexing") {
            Toggle("Read text in photos", isOn: $options.readsText)
            Toggle("Find people", isOn: $options.findsPeople)
            Toggle("Analyze videos", isOn: $options.analyzesVideos)
            Toggle("Recognize sounds in videos", isOn: $options.recognizesSounds)
            Text("Turning something on indexes what it missed. Turning it off keeps what's already indexed.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onChange(of: options) {
            options.save()
            model.session?.apply(options)
        }
    }
}
