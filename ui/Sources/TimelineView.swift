import SwiftUI

private enum Layout {
    static let headerWidth: CGFloat = 200
    static let laneHeight: CGFloat = 84
    static let rulerHeight: CGFloat = 24
    /// Waveforms are drawn in tiles this wide, so a long track never needs one enormous canvas.
    static let tileWidth: CGFloat = 512
    /// Height of one key's row in a piano roll, and the width of the keyboard beside it.
    static let rowHeight: CGFloat = 9
    static let keyboardWidth: CGFloat = 40

    static func rollHeight(_ keys: ClosedRange<Int>) -> CGFloat {
        CGFloat(keys.count) * rowHeight
    }
}

private struct Separator: View {
    var body: some View {
        Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1)
    }
}

/// The tracks: a fixed column of headers on the left, and time running to the
/// right in a horizontally scrolling area.
struct TimelineView: View {
    @EnvironmentObject private var model: RecorderModel

    var body: some View {
        GeometryReader { geometry in
            let viewport = max(100, geometry.size.width - Layout.headerWidth - 1)
            let pps = model.pixelsPerSecond
            let width = max(viewport, CGFloat(model.timelineSeconds * pps))
            // Each track is a lane, plus a piano roll underneath when its notes are open.
            let rolls: CGFloat = model.tracks.reduce(0) { sum, track in
                model.notesShown.contains(track.id) ? sum + Layout.rollHeight(model.keyRange(for: track)) + 1 : sum
            }
            let height = Layout.rulerHeight + 1 + CGFloat(model.tracks.count) * (Layout.laneHeight + 1) + rolls

            ScrollView(.vertical) {
                HStack(alignment: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: Layout.rulerHeight)
                        Separator()
                        ForEach(model.tracks) { track in
                            TrackHeader(track: track).frame(height: Layout.laneHeight)
                            Separator()
                            if model.notesShown.contains(track.id) {
                                let keys = model.keyRange(for: track)
                                NotesHeader(track: track, keys: keys).frame(height: Layout.rollHeight(keys))
                                Separator()
                            }
                        }
                    }
                    .frame(width: Layout.headerWidth)

                    Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1, height: height)

                    ScrollViewReader { proxy in
                        ScrollView(.horizontal) {
                            ZStack(alignment: .topLeading) {
                                PageAnchors(width: width, pageWidth: viewport * 0.8)

                                VStack(alignment: .leading, spacing: 0) {
                                    Ruler(pps: pps, width: width).frame(height: Layout.rulerHeight)
                                    Separator()
                                    ForEach(model.tracks) { track in
                                        TrackLane(track: track, pps: pps, movable: model.phase == .idle)
                                            .frame(width: width, height: Layout.laneHeight, alignment: .leading)
                                        Separator()
                                        if model.notesShown.contains(track.id) {
                                            PianoRoll(track: track, keys: model.keyRange(for: track), pps: pps, width: width)
                                            Separator()
                                        }
                                    }
                                }

                                Playhead(live: model.live, pps: pps, height: height)
                                Follower(live: model.live, pps: pps, pageWidth: viewport * 0.8,
                                         running: model.phase != .idle, proxy: proxy)
                            }
                            .frame(width: width, height: height, alignment: .topLeading)
                            .contentShape(Rectangle())
                            .gesture(SpatialTapGesture().onEnded { tap in
                                model.seek(to: Double(tap.location.x) / pps)
                            })
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Track header

private struct TrackHeader: View {
    @EnvironmentObject private var model: RecorderModel
    @ObservedObject var track: Track

    @State private var editing = false
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if editing {
                    TextField("Track name", text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .focused($focused)
                        .onSubmit(commit)
                        .onChange(of: focused) { isFocused in
                            if !isFocused { commit() }
                        }
                } else {
                    Text(track.name)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help("Double-click to rename")
                        .onTapGesture(count: 2, perform: rename)
                    Spacer(minLength: 0)
                    Button {
                        model.toggleNotes(track)
                    } label: {
                        Image(systemName: "pianokeys")
                            .foregroundStyle(model.notesShown.contains(track.id) ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(track.notes.isEmpty ? "Show the piano roll" : "Show the \(track.notes.count) notes played")
                    .accessibilityLabel(model.notesShown.contains(track.id) ? "Hide notes of \(track.name)" : "Show notes of \(track.name)")
                    Button {
                        model.delete(track)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .disabled(track.isRecording)
                    .help("Move this track to the Trash")
                    .accessibilityLabel("Move \(track.name) to the Trash")
                }
            }

            HStack(spacing: 6) {
                Toggle("M", isOn: $track.muted)
                    .toggleStyle(.button)
                    .help("Mute")
                    .accessibilityLabel("Mute \(track.name)")
                Toggle("S", isOn: $track.soloed)
                    .toggleStyle(.button)
                    .help("Solo: play only this track and any others that are soloed")
                    .accessibilityLabel("Solo \(track.name)")
                Slider(value: $track.gain, in: 0...2)
                    .controlSize(.small)
                    .help("Volume. The middle leaves the track as recorded.")
                    .accessibilityLabel("Volume of \(track.name)")
            }
            .disabled(track.isRecording)
        }
        .padding(.horizontal, 12)
        .frame(maxHeight: .infinity)
        .contextMenu {
            Button("Rename", action: rename)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([track.url]) }
            Divider()
            Button("Move to Trash", role: .destructive) { model.delete(track) }
                .disabled(track.isRecording)
        }
    }

    private func rename() {
        draft = track.name
        editing = true
        model.isEditingText = true
        DispatchQueue.main.async { focused = true }
    }

    private func commit() {
        guard editing else { return }
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { track.name = name }
        editing = false
        model.isEditingText = false
    }
}

// MARK: - Lanes

/// One track's strip of the timeline: its waveform, placed at its offset.
private struct TrackLane: View {
    @ObservedObject var track: Track
    let pps: Double
    let movable: Bool

    @State private var dragOrigin: TimeInterval?

    var body: some View {
        let width = max(2, CGFloat(track.duration * pps))
        let tint: Color = track.isRecording ? .red : .accentColor
        let tiles = Int((width / Layout.tileWidth).rounded(.up))
        let shape = RoundedRectangle(cornerRadius: 4)

        LazyHStack(spacing: 0) {
            ForEach(0..<tiles, id: \.self) { index in
                let start = CGFloat(index) * Layout.tileWidth
                WaveTile(peaks: track.peaks, startX: start, pps: pps, color: tint)
                    .frame(width: min(Layout.tileWidth, width - start))
            }
        }
        .frame(width: width, height: Layout.laneHeight - 10, alignment: .leading)
        .background(tint.opacity(0.14), in: shape)
        .overlay(shape.strokeBorder(tint.opacity(0.45)))
        .opacity(track.muted ? 0.45 : 1)
        .contentShape(Rectangle())
        .gesture(move, including: movable ? .all : .none)
        .help(movable ? "Drag to move this track earlier or later" : "")
        .padding(.leading, CGFloat(track.offset * pps))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    /// Dragging slides the track in time. Measured in window coordinates,
    /// because the view itself moves under the pointer as it's dragged.
    private var move: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { drag in
                if dragOrigin == nil { dragOrigin = track.offset }
                track.offset = max(0, (dragOrigin ?? 0) + Double(drag.translation.width) / pps)
            }
            .onEnded { _ in dragOrigin = nil }
    }
}

/// A slice of a waveform, one vertical bar per point of width.
private struct WaveTile: View {
    let peaks: [Float]
    let startX: CGFloat
    let pps: Double
    let color: Color

    var body: some View {
        Canvas { context, size in
            let middle = size.height / 2
            let peaksPerPoint = Waveform.peaksPerSecond / pps
            var path = Path()
            for x in 0..<Int(size.width.rounded(.up)) {
                let position = Double(startX) + Double(x)
                let first = Int(position * peaksPerPoint)
                guard first < peaks.count else { break }
                let last = min(peaks.count, max(first + 1, Int((position + 1) * peaksPerPoint)))
                var peak: Float = 0
                for index in first..<last { peak = max(peak, peaks[index]) }
                let half = max(0.5, CGFloat(min(peak, 1)) * (middle - 3))
                path.addRect(CGRect(x: CGFloat(x), y: middle - half, width: 1, height: half * 2))
            }
            context.fill(path, with: .color(color))
        }
    }
}

// MARK: - Piano roll

/// The left-hand side of an open piano roll: what can be done with the notes,
/// and a keyboard lined up with the roll's rows.
private struct NotesHeader: View {
    @EnvironmentObject private var model: RecorderModel
    @ObservedObject var track: Track
    let keys: ClosedRange<Int>

    private var selected: Note? {
        guard let selection = model.selectedNote, selection.trackID == track.id else { return nil }
        return track.notes.first { $0.id == selection.noteID }
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                if track.notes.isEmpty {
                    Text("No notes were captured. Double-click in the roll to add one.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(track.notes.count == 1 ? "1 note" : "\(track.notes.count) notes")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Button {
                        model.rerecord(track)
                    } label: {
                        Label("Re-record", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .controlSize(.small)
                    .disabled(model.phase == .recording || model.phase == .rendering)
                    .help("Play these notes into the synth and replace this track's audio with what it plays. The old audio goes to the Trash.")

                    Button("Quantize") { model.quantize(track) }
                        .controlSize(.small)
                        .disabled(model.phase != .idle || model.grid == .off)
                        .help(model.grid == .off
                              ? "Choose a grid at the top of the window to quantize to"
                              : "Move the start of every note in this track to the nearest \(model.grid.label) grid line")

                    if track.notesStale {
                        Text("Edited. Re-record to update the audio.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if let note = selected {
                    Divider()
                    Text("\(Note.name(of: note.pitch)), velocity \(note.velocity)")
                        .font(.caption)
                        .monospacedDigit()
                    Slider(
                        value: Binding(
                            get: { Double(note.velocity) },
                            set: { value in
                                model.updateNote(note.id, in: track) { $0.velocity = Int(value.rounded()) }
                            }),
                        in: 1...127,
                        onEditingChanged: { editing in
                            if !editing { model.notesEdited(track) }
                        }
                    )
                    .controlSize(.mini)
                    .help("Velocity: how hard the key is struck")
                    .accessibilityLabel("Velocity")
                    Button("Delete Note", action: model.deleteSelectedNote)
                        .controlSize(.small)
                        .help("Delete the selected note (Delete)")
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(model.phase != .idle && model.phase != .playing)

            Keyboard(keys: keys)
                .frame(width: Layout.keyboardWidth)
                .overlay(alignment: .leading) {
                    // White keys need an edge against a light window.
                    Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1)
                }
        }
    }
}

/// A piano keyboard on its side: one row per key, highest at the top.
private struct Keyboard: View {
    let keys: ClosedRange<Int>

    var body: some View {
        Canvas { context, size in
            for pitch in keys {
                let y = CGFloat(keys.upperBound - pitch) * Layout.rowHeight
                let row = CGRect(x: 0, y: y, width: size.width, height: Layout.rowHeight)
                context.fill(Path(row), with: .color(Note.isBlackKey(pitch) ? .black : .white))
                context.fill(Path(CGRect(x: 0, y: y + Layout.rowHeight - 0.5, width: size.width, height: 0.5)),
                             with: .color(.black.opacity(0.25)))
                if pitch % 12 == 0 {
                    context.draw(
                        Text(Note.name(of: pitch)).font(.system(size: 7.5, weight: .medium)).foregroundColor(.black),
                        at: CGPoint(x: size.width - 3, y: y + Layout.rowHeight / 2), anchor: .trailing)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// The notes of one track against time. Drag a note to move it, drag its
/// right end to change its length, and double-click empty space to add one.
private struct PianoRoll: View {
    @EnvironmentObject private var model: RecorderModel
    @ObservedObject var track: Track
    let keys: ClosedRange<Int>
    let pps: Double
    let width: CGFloat

    private struct Edit {
        var original: Note?
        var resizing = false
        var auditioned = -1
        var changed = false
    }
    @State private var edit: Edit?

    private var editable: Bool { model.phase == .idle && !track.isRecording }
    private var selectedID: UUID? {
        model.selectedNote?.trackID == track.id ? model.selectedNote?.noteID : nil
    }

    var body: some View {
        let tiles = Int((width / Layout.tileWidth).rounded(.up))
        LazyHStack(spacing: 0) {
            ForEach(0..<tiles, id: \.self) { index in
                let start = CGFloat(index) * Layout.tileWidth
                RollTile(notes: track.notes, selected: selectedID, keys: keys, pps: pps,
                         startX: start, trackOffset: track.offset, stale: track.notesStale,
                         gridSeconds: model.gridSeconds, stepsPerBeat: model.grid.stepsPerBeat ?? 1)
                    .frame(width: min(Layout.tileWidth, width - start))
            }
        }
        .frame(width: width, height: Layout.rollHeight(keys), alignment: .leading)
        .contentShape(Rectangle())
        .gesture(editing, including: editable ? .all : .none)
        .simultaneousGesture(
            SpatialTapGesture(count: 2).onEnded { tap in
                guard hit(tap.location) == nil else { return }
                model.addNote(to: track, pitch: pitch(at: tap.location.y), at: time(at: tap.location.x),
                              free: NSEvent.modifierFlags.contains(.command))
            },
            including: editable ? .all : .none)
        .accessibilityElement()
        .accessibilityLabel("Piano roll of \(track.name), \(track.notes.count) notes")
    }

    private func time(at x: CGFloat) -> TimeInterval { Double(x) / pps - track.offset }

    private func pitch(at y: CGFloat) -> Int {
        min(keys.upperBound, max(keys.lowerBound, keys.upperBound - Int(y / Layout.rowHeight)))
    }

    /// The note under a point, and whether the point is on its right-hand end.
    private func hit(_ point: CGPoint) -> (note: Note, onEnd: Bool)? {
        let key = keys.upperBound - Int(point.y / Layout.rowHeight)
        for note in track.notes.reversed() where note.pitch == key {
            let left = CGFloat((note.start + track.offset) * pps)
            let right = left + max(3, CGFloat(note.duration * pps))
            if point.x >= left - 1, point.x <= right + 1 {
                // The right-hand end is a handle for the note's length: about
                // a third of a short note, and never more than 6 points.
                let width = right - left
                let handle = max(3, min(6, width * 0.35))
                return (note, width >= 8 && point.x >= right - handle)
            }
        }
        return nil
    }

    private var editing: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { drag in
                if edit == nil {
                    if let found = hit(drag.startLocation) {
                        edit = Edit(original: found.note, resizing: found.onEnd, auditioned: found.note.pitch)
                        model.selectedNote = NoteSelection(trackID: track.id, noteID: found.note.id)
                        model.audition(found.note)
                    } else {
                        edit = Edit()
                        if model.selectedNote != nil { model.selectedNote = nil }
                    }
                }
                guard var current = edit, let original = current.original else { return }
                // A click that barely moves is a selection, not an edit.
                guard current.changed || abs(drag.translation.width) > 2 || abs(drag.translation.height) > 2 else { return }
                current.changed = true

                let seconds = Double(drag.translation.width) / pps
                // Notes snap to the grid; holding Command places them freely.
                let free = NSEvent.modifierFlags.contains(.command)
                if current.resizing {
                    let end = model.snap(original.end + seconds, in: track, free: free)
                    let shortest = free ? 0.02 : (model.gridSeconds ?? 0.02)
                    model.updateNote(original.id, in: track) { $0.duration = max(shortest, end - original.start) }
                } else {
                    let rows = Int((drag.translation.height / Layout.rowHeight).rounded())
                    let pitch = min(keys.upperBound, max(keys.lowerBound, original.pitch - rows))
                    let start = model.snap(original.start + seconds, in: track, free: free)
                    model.updateNote(original.id, in: track) {
                        $0.start = start
                        $0.pitch = pitch
                    }
                    if pitch != current.auditioned {
                        current.auditioned = pitch
                        var heard = original
                        heard.pitch = pitch
                        model.audition(heard)
                    }
                }
                edit = current
            }
            .onEnded { _ in
                if edit?.changed == true { model.notesEdited(track) }
                edit = nil
            }
    }
}

/// A slice of a piano roll: the rows, then the notes that fall in this slice.
private struct RollTile: View {
    let notes: [Note]
    let selected: UUID?
    let keys: ClosedRange<Int>
    let pps: Double
    let startX: CGFloat
    let trackOffset: TimeInterval
    let stale: Bool
    /// Seconds between grid lines (nil when the grid is off) and how many make a beat.
    let gridSeconds: TimeInterval?
    let stepsPerBeat: Int

    /// Vertical lines for the grid: bars strongest, then beats, then steps.
    /// When lines would crowd together, the finer ones are left out.
    private func drawGrid(_ context: GraphicsContext, _ size: CGSize) {
        guard let step = gridSeconds, step > 0 else { return }
        var unit = step
        var perBeat = stepsPerBeat
        if unit * pps < 6 {  // steps too close: beats only
            unit = step * Double(stepsPerBeat)
            perBeat = 1
        }
        var barsOnly = false
        if unit * pps < 6 {  // beats too close as well: bars only
            unit *= 4
            barsOnly = true
        }
        guard unit * pps >= 3 else { return }

        var index = Int((Double(startX) / pps / unit).rounded(.up))
        while true {
            let x = CGFloat(Double(index) * unit * pps) - startX
            if x >= size.width { break }
            let isBar = barsOnly || index % (perBeat * 4) == 0
            let isBeat = isBar || index % perBeat == 0
            context.fill(Path(CGRect(x: x, y: 0, width: isBar ? 1 : 0.5, height: size.height)),
                         with: .color(.primary.opacity(isBar ? 0.3 : isBeat ? 0.17 : 0.08)))
            index += 1
        }
    }

    var body: some View {
        Canvas { context, size in
            for pitch in keys {
                let y = CGFloat(keys.upperBound - pitch) * Layout.rowHeight
                if Note.isBlackKey(pitch) {
                    context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: Layout.rowHeight)),
                                 with: .color(.primary.opacity(0.05)))
                }
                if pitch % 12 == 0 {  // a line under each C marks the octaves
                    context.fill(Path(CGRect(x: 0, y: y + Layout.rowHeight - 0.5, width: size.width, height: 0.5)),
                                 with: .color(.primary.opacity(0.22)))
                }
            }
            drawGrid(context, size)

            let color: Color = stale ? .orange : .accentColor
            for note in notes where keys.contains(note.pitch) {
                let x = CGFloat((note.start + trackOffset) * pps) - startX
                let noteWidth = max(3, CGFloat(note.duration * pps))
                guard x < size.width, x + noteWidth > 0 else { continue }
                let y = CGFloat(keys.upperBound - note.pitch) * Layout.rowHeight
                let bar = Path(roundedRect: CGRect(x: x, y: y + 0.5, width: noteWidth, height: Layout.rowHeight - 1),
                               cornerRadius: 2)
                // Harder-struck notes are drawn more solid.
                context.fill(bar, with: .color(color.opacity(0.4 + 0.6 * Double(note.velocity) / 127)))
                if note.id == selected {
                    context.stroke(bar, with: .color(.primary), lineWidth: 1.5)
                }
            }
        }
    }
}

// MARK: - Ruler and playhead

private struct Ruler: View {
    let pps: Double
    let width: CGFloat

    /// The smallest round interval whose labels still have room.
    private var step: Double {
        let steps: [Double] = [0.1, 0.2, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600]
        return steps.first { $0 * pps >= 64 } ?? 600
    }

    var body: some View {
        let step = step
        let count = Int((Double(width) / (step * pps)).rounded(.up))
        LazyHStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                Text(label(Double(index) * step, step: step))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.leading, 5)
                    .frame(width: CGFloat(step * pps), height: Layout.rulerHeight, alignment: .leading)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1)
                    }
            }
        }
        .frame(width: width, alignment: .leading)
        .clipped()
        .accessibilityHidden(true)
    }

    private func label(_ seconds: Double, step: Double) -> String {
        let minutes = Int(seconds) / 60
        let rest = seconds - Double(minutes * 60)
        return step < 1 ? String(format: "%d:%04.1f", minutes, rest) : String(format: "%d:%02d", minutes, Int(rest.rounded()))
    }
}

private struct Playhead: View {
    @ObservedObject var live: LiveStatus
    let pps: Double
    let height: CGFloat

    var body: some View {
        Rectangle()
            .fill(Color.red)
            .frame(width: 1, height: height)
            .offset(x: CGFloat(live.position * pps))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Invisible markers the timeline can scroll to, one per "page" of width.
private struct PageAnchors: View {
    let width: CGFloat
    let pageWidth: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            ForEach(0..<max(1, Int((width / pageWidth).rounded(.up))), id: \.self) { page in
                Color.clear.frame(width: pageWidth, height: 1).id("page-\(page)")
            }
        }
        .allowsHitTesting(false)
    }
}

/// Turns the page when the playhead runs off the visible part of the timeline.
private struct Follower: View {
    @ObservedObject var live: LiveStatus
    let pps: Double
    let pageWidth: CGFloat
    let running: Bool
    let proxy: ScrollViewProxy

    var body: some View {
        let page = Int(CGFloat(live.position * pps) / pageWidth)
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: page) { newPage in
                // Follow while playing or recording, and when jumping back to the start.
                if running || live.position == 0 {
                    proxy.scrollTo("page-\(newPage)", anchor: .leading)
                }
            }
    }
}
