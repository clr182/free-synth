import SwiftUI

@main
struct FMRecorderApp: App {
    @StateObject private var model = RecorderModel()

    var body: some Scene {
        Window("FM Recorder", id: "main") {
            ContentView()
                .environmentObject(model)
        }
        .defaultSize(width: 1180, height: 660)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Session…", action: model.newSession)
                    .keyboardShortcut("n")
                Button("Open Session…", action: model.openSession)
                    .keyboardShortcut("o")
                Divider()
                Button("Import Audio…", action: model.importAudio)
                    .keyboardShortcut("i")
                    .disabled(model.phase == .recording || model.phase == .rendering)
                Button("Export Mix…", action: model.exportMix)
                    .keyboardShortcut("e")
                    .disabled(model.tracks.isEmpty || model.phase == .recording || model.phase == .rendering
                              || model.isExporting)
                Divider()
                Button("Show Session in Finder", action: model.revealSession)
            }
        }
    }
}
