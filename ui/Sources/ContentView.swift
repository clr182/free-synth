import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: RecorderModel

    var body: some View {
        VStack(spacing: 0) {
            TransportBar(live: model.live)
            Divider()
            OptionsBar(live: model.live)
            Divider()
            if model.tracks.isEmpty {
                EmptyTimeline()
            } else {
                TimelineView()
            }
            Divider()
            MasterBar(meters: model.meters)
            if let notice = model.notice {
                Divider()
                NoticeBar(notice: notice)
            }
        }
        .frame(minWidth: 1100, minHeight: 440)
        .navigationTitle(model.sessionName)
        // The Delete key removes the selected note or the highlighted part of
        // a clip, unless a name is being typed.
        .background {
            Button("Delete", action: model.deleteSelection)
                .keyboardShortcut(model.isEditingText || !model.canDelete
                                  ? nil : KeyboardShortcut(.delete, modifiers: []))
                .opacity(0)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Transport

private struct TransportBar: View {
    @EnvironmentObject private var model: RecorderModel
    @ObservedObject var live: LiveStatus

    private var recording: Bool { model.phase == .recording }
    /// Recording a new track or re-recording one: either way the input is live.
    private var capturing: Bool { model.phase == .recording || model.phase == .rendering }

    /// Single-key shortcuts are switched off while a track name is being typed.
    private func key(_ key: KeyEquivalent) -> KeyboardShortcut? {
        model.isEditingText ? nil : KeyboardShortcut(key, modifiers: [])
    }

    var body: some View {
        HStack(spacing: 16) {
            HStack(spacing: 6) {
                Button {
                    model.seek(to: 0)
                } label: {
                    Image(systemName: "backward.end.fill").frame(width: 22)
                }
                .keyboardShortcut(key(.return))
                .disabled(capturing)
                .help("Back to the start (Return)")
                .accessibilityLabel("Back to the start")

                Button(action: model.playOrStop) {
                    Image(systemName: model.phase == .idle ? "play.fill" : "stop.fill").frame(width: 22)
                }
                .keyboardShortcut(key(.space))
                .disabled(model.phase == .idle && model.tracks.isEmpty)
                .help(model.phase == .idle ? "Play (Space)" : "Stop (Space)")
                .accessibilityLabel(model.phase == .idle ? "Play" : "Stop")

                Button(action: model.toggleRecording) {
                    Image(systemName: recording ? "stop.circle.fill" : "record.circle.fill")
                        .foregroundStyle(model.selectedUID == nil ? Color.secondary : Color.red)
                        .frame(width: 22)
                }
                .keyboardShortcut(key("r"))
                .disabled(model.selectedUID == nil || model.phase == .rendering)
                .help(recording ? "Stop recording (R)" : "Record a new track (R)")
                .accessibilityLabel(recording ? "Stop recording" : "Record a new track")
            }
            .controlSize(.large)

            HStack(spacing: 4) {
                Toggle(isOn: Binding(get: { model.looping }, set: { _ in model.toggleLoop() })) {
                    Image(systemName: "repeat")
                }
                .keyboardShortcut(key("l"))
                .help("Loop: keep playing the highlighted stretch, or one dragged out on the ruler (L)")
                .accessibilityLabel("Loop")
                Toggle(isOn: $model.metronome) {
                    Image(systemName: "metronome")
                }
                .keyboardShortcut(key("c"))
                .help("Metronome: a click on every beat while playing and recording (C)")
                .accessibilityLabel("Metronome")
                Toggle(isOn: $model.countIn) {
                    Image(systemName: "4.circle")
                }
                .help("Count-in: one bar of clicks before a recording starts")
                .accessibilityLabel("Count-in")
            }
            .toggleStyle(.button)
            .disabled(capturing)

            Text(clock)
                .font(.system(size: 30, weight: .light, design: .rounded))
                .monospacedDigit()
                .frame(width: 130, alignment: .leading)

            Text(status)
                .font(.callout)
                .foregroundStyle(capturing && !model.waiting ? Color.red : Color.secondary)
                .lineLimit(1)
                .help(status)

            Spacer(minLength: 12)

            TempoControl()

            Picker("Grid", selection: $model.grid) {
                ForEach(GridStep.allCases) { step in
                    Text(step.label).tag(step)
                }
            }
            .frame(width: 150)
            .help("Notes snap to this grid when you move them, and Quantize moves them onto it. Hold Command while dragging to place a note freely.")

            LevelMeter(level: live.level, clipped: live.clipped, active: capturing)
                .frame(width: 170)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var clock: String {
        let minutes = Int(live.position) / 60
        return String(format: "%02d:%04.1f", minutes, live.position - Double(minutes * 60))
    }

    private var status: String {
        switch model.phase {
        case .recording:
            return model.waiting ? "Waiting for sound…" : model.gettingReady ? "Get ready…" : "Recording"
        case .rendering:
            return model.splitProgress ?? "Re-recording from notes… Space cancels"
        case .playing:
            return "Playing"
        case .idle:
            if model.isExporting { return "Exporting…" }
            guard let device = model.selectedDevice else {
                return "Connect the FM-1, or choose an input."
            }
            let layout = device.channels == 1 ? "Mono" : device.channels == 2 ? "Stereo" : "\(device.channels) channels"
            let rate = (device.sampleRate / 1000).formatted(.number.precision(.fractionLength(0...1)))
            return "\(layout), \(rate) kHz, \(model.bits)-bit"
        }
    }
}

/// The session's tempo: a stepper, or double-click the number to type one.
private struct TempoControl: View {
    @EnvironmentObject private var model: RecorderModel

    @State private var editing = false
    @State private var draft = ""
    @FocusState private var focused: Bool

    private var shown: String { model.tempo.formatted(.number.precision(.fractionLength(0...1))) }

    var body: some View {
        HStack(spacing: 4) {
            if editing {
                TextField("BPM", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 52)
                    .focused($focused)
                    .onSubmit(commit)
                    .onChange(of: focused) { isFocused in
                        if !isFocused { commit() }
                    }
            } else {
                Text("\(shown) BPM")
                    .monospacedDigit()
                    .help("Tempo, in beats per minute. Double-click to type a value.")
                    .onTapGesture(count: 2) {
                        draft = shown
                        editing = true
                        model.isEditingText = true
                        DispatchQueue.main.async { focused = true }
                    }
            }
            Stepper("Tempo", value: $model.tempo, in: 30...300, step: 1)
                .labelsHidden()
                .help("Tempo, in beats per minute")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tempo")
    }

    private func commit() {
        guard editing else { return }
        if let value = Double(draft.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)) {
            model.tempo = value
        }
        editing = false
        model.isEditingText = false
    }
}

private struct LevelMeter: View {
    let level: Float
    let clipped: Bool
    let active: Bool

    private var decibels: Float { level > 0 ? 20 * log10(level) : -.infinity }
    private var fraction: CGFloat { CGFloat(min(max((decibels + 60) / 60, 0), 1)) }

    private var color: Color {
        if clipped { return .red }
        return decibels > -6 ? .orange : .green
    }

    private var reading: String {
        if !active { return "" }
        if clipped { return "CLIP" }
        return decibels <= -60 ? "−∞ dB" : String(format: "%.1f dB", decibels)
    }

    var body: some View {
        HStack(spacing: 8) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    if fraction > 0 {
                        Capsule().fill(color).frame(width: max(geometry.size.width * fraction, geometry.size.height))
                    }
                }
            }
            .frame(height: 8)

            Text(reading)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(clipped ? Color.red : Color.secondary)
                .frame(width: 58, alignment: .trailing)
        }
        .accessibilityElement()
        .accessibilityLabel("Input level")
        .accessibilityValue(reading)
    }
}

// MARK: - Options

private struct OptionsBar: View {
    @EnvironmentObject private var model: RecorderModel
    @ObservedObject var live: LiveStatus

    var body: some View {
        HStack(spacing: 14) {
            Picker("Input", selection: $model.selectedUID) {
                if model.selectedUID == nil {
                    Text(model.devices.isEmpty ? "No inputs found" : "Choose an input").tag(String?.none)
                }
                ForEach(model.devices) { device in
                    Text(device.name).tag(String?.some(device.uid))
                }
            }
            .frame(width: 230)

            Picker("Notes from", selection: Binding(
                get: { model.midiSourceID },
                set: { model.chooseMIDISource($0) })
            ) {
                Text("None").tag(Int32?.none)
                ForEach(model.midiSources) { source in
                    Text(source.name).tag(Int32?.some(source.id))
                }
            }
            .frame(width: 210)
            .help("The device whose key presses are recorded as notes alongside the audio")

            // Lights up whenever the synth sends a note, so you can tell it's being heard.
            HStack(spacing: 4) {
                Circle()
                    .fill(live.midiActive ? Color.green : Color.primary.opacity(0.15))
                    .frame(width: 8, height: 8)
                Text(live.lastNote)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 26, alignment: .leading)
            }
            .help("Shows the last note received from the synth")
            .accessibilityElement()
            .accessibilityLabel("Last note received")
            .accessibilityValue(live.lastNote.isEmpty ? "none" : live.lastNote)

            Toggle("Start at first sound", isOn: $model.waitForSound)
                .help("Wait for the first note before recording, so the track has no leading silence")

            Picker("Bit depth", selection: $model.bits) {
                Text("16-bit").tag(16)
                Text("24-bit").tag(24)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Spacer()

            HStack(spacing: 4) {
                Button {
                    model.zoom(by: 1 / 1.5)
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                .keyboardShortcut("-")
                .help("Zoom out (⌘−)")
                .accessibilityLabel("Zoom out")

                Button {
                    model.zoom(by: 1.5)
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                .keyboardShortcut("=")
                .help("Zoom in (⌘=)")
                .accessibilityLabel("Zoom in")
            }
            .disabled(model.tracks.isEmpty)
        }
        .disabled(model.phase == .recording || model.phase == .rendering)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

// MARK: - Master

/// The bottom of the window: the volume of everything together, and how loud it is playing.
private struct MasterBar: View {
    @EnvironmentObject private var model: RecorderModel
    @ObservedObject var meters: MeterLevels

    private var reading: String {
        if meters.clipped { return "CLIP" }
        let level = max(meters.left, meters.right)
        return level > 0.001 ? String(format: "%.1f dB", MeterScale.decibels(level)) : ""
    }

    var body: some View {
        HStack(spacing: 10) {
            Text("Master")
                .font(.callout)
                .foregroundStyle(.secondary)
            Slider(value: Binding(
                get: { model.masterGain },
                // Close to the middle counts as the middle.
                set: { model.masterGain = abs($0 - 1) < 0.05 ? 1 : $0 }), in: 0...2)
                .controlSize(.small)
                .frame(width: 150)
                .help("Master volume. The middle leaves the mix as it is.")
                .accessibilityLabel("Master volume")
            VStack(spacing: 2) {
                bar(meters.left)
                bar(meters.right)
            }
            .frame(width: 220, height: 10)
            .accessibilityElement()
            .accessibilityLabel("Master level")
            .accessibilityValue(reading.isEmpty ? "silent" : reading)
            Text(reading)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(meters.clipped ? Color.red : Color.secondary)
                .frame(width: 58, alignment: .leading)
                .help(meters.clipped ? "The mix went over full level. Turn the master or some tracks down." : "")
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
    }

    private func bar(_ level: Float) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                if level > 0.001 {
                    Capsule()
                        .fill(MeterScale.color(level))
                        .frame(width: max(geometry.size.width * MeterScale.fraction(level), geometry.size.height))
                }
            }
        }
    }
}

// MARK: - Empty state and notices

private struct EmptyTimeline: View {
    @EnvironmentObject private var model: RecorderModel

    var body: some View {
        VStack(spacing: 8) {
            Text("No tracks yet").font(.title2)
            Text("Press the record button or R to record your first track.\nEach new recording becomes its own track, and the others play along while you record.")
                .font(.callout)
                .multilineTextAlignment(.center)
            Button("New Track") { model.newTrack() }
                .padding(.top, 6)
        }
        .foregroundStyle(.secondary)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .contextMenu {
            Button("New Track") { model.newTrack() }
        }
    }
}

private struct NoticeBar: View {
    @EnvironmentObject private var model: RecorderModel
    let notice: RecorderModel.Notice

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            switch notice {
            case .info(let text):
                Label(text, systemImage: "info.circle")
            case .warning(let text):
                Label(text, systemImage: "exclamationmark.triangle")
            case .microphoneDenied:
                Label("macOS is blocking audio input for FM Recorder. Allow it under Microphone in Privacy settings.",
                      systemImage: "exclamationmark.triangle")
                Button("Open Settings", action: model.openMicrophoneSettings)
            }
            Spacer()
            Button {
                model.notice = nil
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("Dismiss")
            .accessibilityLabel("Dismiss")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}
