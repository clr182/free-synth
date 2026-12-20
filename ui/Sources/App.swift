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
            CommandMenu("Transport") {
                Button(model.looping ? "Turn Loop Off" : "Turn Loop On") { model.toggleLoop() }
                    .keyboardShortcut("l")
                Button(model.metronome ? "Turn Metronome Off" : "Turn Metronome On") { model.metronome.toggle() }
                    .keyboardShortcut("k")
                Button(model.countIn ? "Turn Count-in Off" : "Turn Count-in On") { model.countIn.toggle() }
                Divider()
                Button("Record over Highlight") { model.recordOverHighlight() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(!model.canRecordOverHighlight)
                Divider()
                Button(model.rulerInBars ? "Ruler in Minutes and Seconds" : "Ruler in Bars and Beats") {
                    model.rulerInBars.toggle()
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("New Session…", action: model.newSession)
                    .keyboardShortcut("n")
                Button("Open Session…", action: model.openSession)
                    .keyboardShortcut("o")
                Divider()
                Button("New Track", action: model.newTrack)
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(model.phase == .recording || model.phase == .rendering)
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
            // Undo and redo act on the session, except while a name or the tempo is being typed.
            CommandGroup(replacing: .undoRedo) {
                Button(model.isEditingText || model.undoName == nil ? "Undo" : "Undo \(model.undoName ?? "")") {
                    if model.isEditingText { sendToText(Selector(("undo:"))) } else { model.undo() }
                }
                .keyboardShortcut("z")
                .disabled(!model.isEditingText && !model.canUndo)
                Button(model.isEditingText || model.redoName == nil ? "Redo" : "Redo \(model.redoName ?? "")") {
                    if model.isEditingText { sendToText(Selector(("redo:"))) } else { model.redo() }
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!model.isEditingText && !model.canRedo)
            }
            // Cut, copy and paste act on clips, except while a name or the
            // tempo is being typed, when they go to the text field as usual.
            CommandGroup(replacing: .pasteboard) {
                Button("Cut") {
                    if model.isEditingText { sendToText(#selector(NSText.cut(_:))) } else { model.cut() }
                }
                .keyboardShortcut("x")
                .disabled(!model.isEditingText && !model.canCopy)
                Button("Copy") {
                    if model.isEditingText { sendToText(#selector(NSText.copy(_:))) } else { model.copy() }
                }
                .keyboardShortcut("c")
                .disabled(!model.isEditingText && !model.canCopy)
                Button("Paste") {
                    if model.isEditingText { sendToText(#selector(NSText.paste(_:))) } else { model.paste() }
                }
                .keyboardShortcut("v")
                .disabled(!model.isEditingText && !model.canPaste)
                Button("Delete", action: model.deleteSelection)
                    .disabled(model.isEditingText || !model.canDelete)
                Button("Select All") {
                    if model.isEditingText { sendToText(#selector(NSText.selectAll(_:))) } else { model.selectAll() }
                }
                .keyboardShortcut("a")
                .disabled(!model.isEditingText && !model.canSelectAll)
                Divider()
                Button(model.selection == nil ? "Split at Playhead" : "Split at Highlight") { model.split() }
                    .keyboardShortcut("t")
                    .disabled(model.isEditingText || !model.canSplit)
                Button("Join Clips") { model.join() }
                    .keyboardShortcut("j")
                    .disabled(model.isEditingText || !model.canJoin)
                Button("Crossfade into Next Clip") { model.crossfade() }
                    .disabled(model.isEditingText || !model.canCrossfade)
                Button("Normalize") { model.normalize() }
                    .disabled(model.isEditingText || !model.canChangeClipGain)
            }
        }
    }

    private func sendToText(_ action: Selector) {
        NSApp.sendAction(action, to: nil, from: nil)
    }
}
