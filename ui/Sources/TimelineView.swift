import AppKit
import SwiftUI

private enum Layout {
    static let headerWidth: CGFloat = 232
    static let laneHeight: CGFloat = 84
    static let rulerHeight: CGFloat = 24
    /// A clip is a little shorter than its row, and has a bar along its top to drag it by.
    static let clipInset: CGFloat = 5
    static let handleHeight: CGFloat = 13
    /// A clip narrower than this has no room for its fade dots. With no
    /// fade, a dot rests this far in from the clip's end, clear of the grip
    /// that trims it.
    static let fadeRoom: CGFloat = 60
    static let fadeRest: CGFloat = 11

    /// Where a clip's two fade dots sit along the row: at the inner end of each fade.
    @MainActor static func fadeDots(left: CGFloat, right: CGFloat, track: Track, pps: Double) -> (fadeIn: CGFloat, fadeOut: CGFloat) {
        (left + max(fadeRest, CGFloat(track.fadeIn * pps)), right - max(fadeRest, CGFloat(track.fadeOut * pps)))
    }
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
            // Each track is a row of clips, plus a piano roll underneath when its notes are open.
            let lanes = model.lanes
            let rolls: CGFloat = lanes.reduce(0) { sum, lane in
                guard model.notesShown.contains(lane.id), let shown = model.rollTrack(in: lane) else { return sum }
                return sum + Layout.rollHeight(model.keyRange(for: shown)) + 1
            }
            let height = Layout.rulerHeight + 1 + CGFloat(lanes.count) * (Layout.laneHeight + 1) + rolls
            // The timeline fills the window even with few tracks, so the
            // space under them can be clicked and right-clicked too.
            let fullHeight = max(height, geometry.size.height)

            ScrollView(.vertical) {
                HStack(alignment: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        Button {
                            model.newTrack()
                        } label: {
                            Label("Track", systemImage: "plus")
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .padding(.leading, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: Layout.rulerHeight)
                        .disabled(model.phase == .recording || model.phase == .rendering)
                        .help("Add an empty track")
                        .accessibilityLabel("New track")
                        Separator()
                        ForEach(lanes) { lane in
                            TrackHeader(track: lane.settings, lane: lane).frame(height: Layout.laneHeight)
                            Separator()
                            if model.notesShown.contains(lane.id), let shown = model.rollTrack(in: lane) {
                                let keys = model.keyRange(for: shown)
                                NotesHeader(track: shown, keys: keys).frame(height: Layout.rollHeight(keys))
                                Separator()
                            }
                        }
                        // The space under the last track.
                        Color.clear
                            .frame(height: fullHeight - height)
                            .contentShape(Rectangle())
                            .contextMenu {
                                Button("New Track") { model.newTrack() }
                            }
                    }
                    .frame(width: Layout.headerWidth)

                    Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1, height: fullHeight)

                    ScrollViewReader { proxy in
                        ScrollView(.horizontal) {
                            ZStack(alignment: .topLeading) {
                                PageAnchors(width: width, pageWidth: viewport * 0.8)

                                VStack(alignment: .leading, spacing: 0) {
                                    Ruler(pps: pps, width: width).frame(height: Layout.rulerHeight)
                                    Separator()
                                    ForEach(lanes) { lane in
                                        LaneRow(lane: lane, pps: pps, width: width)
                                        Separator()
                                        if model.notesShown.contains(lane.id), let shown = model.rollTrack(in: lane) {
                                            PianoRoll(track: shown, keys: model.keyRange(for: shown), pps: pps, width: width)
                                            Separator()
                                        }
                                    }
                                }

                                Playhead(live: model.live, pps: pps, height: fullHeight)
                                Follower(live: model.live, pps: pps, pageWidth: viewport * 0.8,
                                         running: model.phase != .idle, proxy: proxy)
                            }
                            .frame(width: width, height: fullHeight, alignment: .topLeading)
                            .background(RightClickMenu(menu: emptySpaceMenu(at:)))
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

    /// The menu for a right-click on the timeline that isn't on a track.
    private func emptySpaceMenu(at point: CGPoint) -> NSMenu? {
        guard model.phase == .idle || model.phase == .playing else { return nil }
        let model = model
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(ActionItem("New Track", enabled: true) { model.newTrack() })
        return menu
    }
}

// MARK: - Track header

/// The left-hand end of a row: its name and mix settings, which every clip on the row shares.
private struct TrackHeader: View {
    @EnvironmentObject private var model: RecorderModel
    /// The row's first clip, which the name and settings are read from.
    @ObservedObject var track: Track
    let lane: Lane

    @State private var editing = false
    @State private var draft = ""
    @FocusState private var focused: Bool
    /// How far the header has been dragged up or down to change the track's place.
    @State private var lift: CGFloat = 0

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
                    Menu {
                        Button {
                            model.setColor(nil, lane: lane.id)
                        } label: {
                            Label { Text("Blue") } icon: { swatch(.accentColor) }
                        }
                        ForEach(TrackColor.palette.indices, id: \.self) { index in
                            Button {
                                model.setColor(index, lane: lane.id)
                            } label: {
                                Label { Text(TrackColor.names[index]) } icon: { swatch(TrackColor.palette[index]) }
                            }
                        }
                    } label: {
                        swatch(TrackColor.color(track.color))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Track colour")
                    .accessibilityLabel("Colour of \(track.name)")

                    // The name, and the space beside it, is also the grip for moving the track up or down.
                    HStack(spacing: 0) {
                        Text(track.name)
                            .fontWeight(.medium)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .onTapGesture(count: 2, perform: rename)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                    .gesture(reorder)
                    .help("Double-click to rename. Drag up or down to move the track.")
                    Button {
                        model.toggleNotes(lane)
                    } label: {
                        Image(systemName: "pianokeys")
                            .foregroundStyle(model.notesShown.contains(lane.id) ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.borderless)
                    .disabled(lane.tracks.isEmpty)
                    .help(noteCount == 0 ? "Show the piano roll" : "Show the \(noteCount) notes played")
                    .accessibilityLabel(model.notesShown.contains(lane.id) ? "Hide notes of \(track.name)" : "Show notes of \(track.name)")
                    Button {
                        model.deleteLane(lane.id)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .disabled(track.isRecording)
                    .help(lane.tracks.count > 1 ? "Remove this track and all \(lane.tracks.count) of its clips" : "Remove this track")
                    .accessibilityLabel("Remove \(track.name)")
                }
            }

            HStack(spacing: 6) {
                Toggle("M", isOn: Binding(
                    get: { track.muted },
                    set: { value in lane.all.forEach { $0.muted = value } }))
                    .toggleStyle(.button)
                    .help("Mute")
                    .accessibilityLabel("Mute \(track.name)")
                Toggle("S", isOn: Binding(
                    get: { track.soloed },
                    set: { value in lane.all.forEach { $0.soloed = value } }))
                    .toggleStyle(.button)
                    .help("Solo: play only this track and any others that are soloed")
                    .accessibilityLabel("Solo \(track.name)")
                Slider(value: Binding(
                    get: { track.gain },
                    set: { value in lane.all.forEach { $0.gain = value } }), in: 0...2,
                       onEditingChanged: { editing in
                           if editing { model.checkpoint("Change Volume") }
                       })
                    .controlSize(.small)
                    .help("Volume. The middle leaves the track as recorded.")
                    .accessibilityLabel("Volume of \(track.name)")
                Slider(value: Binding(
                    get: { track.pan },
                    // Close to the middle counts as the middle.
                    set: { value in lane.all.forEach { $0.pan = abs(value) < 0.1 ? 0 : value } }), in: -1...1,
                       onEditingChanged: { editing in
                           if editing { model.checkpoint("Change Pan") }
                       })
                    .controlSize(.mini)
                    .frame(width: 42)
                    .help("Pan: left to right. The middle is straight ahead.")
                    .accessibilityLabel("Pan of \(track.name)")
            }
            .disabled(track.isRecording)
        }
        .padding(.horizontal, 12)
        .overlay(alignment: .trailing) {
            TrackMeter(meters: model.meters, lane: lane.id)
        }
        .frame(maxHeight: .infinity)
        .background(lift == 0 ? Color.clear : Color(nsColor: .controlBackgroundColor))
        .offset(y: lift)
        .zIndex(lift == 0 ? 0 : 1)
        .contextMenu {
            Button("Rename", action: rename)
            Menu("Colour") {
                Button("Blue") { model.setColor(nil, lane: lane.id) }
                ForEach(TrackColor.palette.indices, id: \.self) { index in
                    Button(TrackColor.names[index]) { model.setColor(index, lane: lane.id) }
                }
            }
            Button("Duplicate Track") { model.duplicateLane(lane.id) }
                .disabled(track.isRecording)
            Button("Split by Channel") { model.splitByChannel(lane.id) }
                .disabled(!model.canSplitByChannel(lane.id))
            Divider()
            Button("Move Up") { model.moveLane(lane.id, by: -1) }
                .disabled(model.lanes.first?.id == lane.id)
            Button("Move Down") { model.moveLane(lane.id, by: 1) }
                .disabled(model.lanes.last?.id == lane.id)
            Divider()
            Button("Show in Finder") {
                if let clip = lane.tracks.first { NSWorkspace.shared.activateFileViewerSelecting([clip.url]) }
            }
            .disabled(lane.tracks.isEmpty)
            Button("New Track") { model.newTrack() }
            Divider()
            Button(lane.tracks.count == 1 ? "Move to Trash" : "Remove Track", role: .destructive) {
                model.deleteLane(lane.id)
            }
            .disabled(track.isRecording)
        }
    }

    private var noteCount: Int { model.rollTrack(in: lane)?.notes.count ?? 0 }

    /// Dragging the name up or down moves the track by as many rows as it was
    /// dragged. Measured in window coordinates, because the header itself
    /// moves under the pointer as it's dragged.
    private var reorder: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .onChanged { drag in lift = drag.translation.height }
            .onEnded { drag in
                let places = Int((drag.translation.height / (Layout.laneHeight + 1)).rounded())
                lift = 0
                if places != 0 { model.moveLane(lane.id, by: places) }
            }
    }

    /// A small disc of a colour, as an image, which is what menus can show.
    private func swatch(_ color: Color) -> Image {
        let image = NSImage(size: NSSize(width: 11, height: 11), flipped: false) { rect in
            NSColor(color).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
            return true
        }
        image.isTemplate = false
        return Image(nsImage: image)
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
        model.rename(lane: lane.id, to: name)
        editing = false
        model.isEditingText = false
    }
}

// MARK: - Rows and clips

/// One track's strip of the timeline, holding its clips.
///
/// The row handles the pointer for all of them: a click moves the playhead
/// and picks the clip under it, a double-click highlights the whole clip, a
/// drag on the bar along a clip's top moves the clip, and a drag on either
/// end of a clip trims it. Any other drag draws a highlight box, which
/// reaches over the rows above or below if the pointer goes there.
private struct LaneRow: View {
    @EnvironmentObject private var model: RecorderModel
    let lane: Lane
    let pps: Double
    let width: CGFloat

    private enum Action {
        case nothing
        case move(Track, from: TimeInterval, within: ClosedRange<TimeInterval>)
        case trim(Track, from: TrimOrigin, atStart: Bool)
        case fade(Track, atStart: Bool)
        /// A highlight box, and the clip it began on if it began on one.
        case box(Track?)
    }

    /// The parts of a clip that do different things when dragged.
    private enum Zone { case bar, start, end, fadeIn, fadeOut, waveform }
    @State private var action: Action?
    @State private var dragged = false
    /// When and where the last click landed, to tell a double-click from two clicks.
    @State private var lastClick: (time: TimeInterval, point: CGPoint)?

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(lane.tracks) { track in
                ClipView(track: track, pps: pps, active: model.activeTrackID == track.id)
            }
            // The part of the highlight box that lies on this row.
            if let box = model.selection, box.lanes.contains(lane.id) {
                Rectangle()
                    .fill(Color.primary.opacity(0.2))
                    .frame(width: max(1, CGFloat((box.end - box.start) * pps)), height: Layout.laneHeight)
                    .offset(x: CGFloat(box.start * pps))
                    .allowsHitTesting(false)
            }
        }
        .frame(width: width, height: Layout.laneHeight, alignment: .topLeading)
        .background(RightClickMenu(menu: menu(at:)))
        .contentShape(Rectangle())
        .gesture(pointer, including: model.phase == .idle || model.phase == .playing ? .all : .none)
        .onContinuousHover { phase in
            // Show that the ends of a clip can be dragged.
            if case .active(let point) = phase, model.phase == .idle,
               let zone = hit(point)?.zone, zone == .start || zone == .end {
                NSCursor.resizeLeftRight.set()
            } else {
                NSCursor.arrow.set()
            }
        }
        .help("Drag to highlight; carry on over other tracks to highlight them too. Double-click a clip to highlight all of it. Drag the bar along a clip's top to move it, either end to trim it, or a dot on the bar to fade it. Right-click for more.")
    }

    /// The menu for a right-click at a point on the row. Like a click, it
    /// first picks the clip under the pointer, unless the pointer is on the
    /// highlight, which then stays as what the menu acts on. The playhead
    /// is left where it is.
    private func menu(at point: CGPoint) -> NSMenu? {
        guard model.phase == .idle || model.phase == .playing else { return nil }
        let model = model
        let lane = lane.id
        let found = hit(point)?.track
        var onHighlight = false
        if let box = model.selection, box.lanes.contains(lane) {
            let time = Double(point.x) / pps
            onHighlight = time >= box.start && time <= box.end
        }
        if !onHighlight { model.pick(lane: lane, track: found) }
        // On the highlight, the commands act on everything it covers, on every row.
        let covered = onHighlight && model.canCopy

        let menu = NSMenu()
        menu.autoenablesItems = false
        if onHighlight {
            menu.addItem(ActionItem("Split at Highlight", enabled: covered) { model.split() })
        } else {
            menu.addItem(ActionItem("Split at Playhead", enabled: model.canSplit(inLane: lane)) {
                model.split(inLane: lane)
            })
        }
        menu.addItem(ActionItem("Join Clips", enabled: model.canJoin) { model.join() })
        menu.addItem(ActionItem("Crossfade into Next Clip", enabled: model.canCrossfade) { model.crossfade() })
        let gain = NSMenuItem(title: "Clip Gain", action: nil, keyEquivalent: "")
        gain.isEnabled = model.canChangeClipGain
        let steps = NSMenu()
        steps.autoenablesItems = false
        for change in [3, 1, -1, -3] as [Float] {
            steps.addItem(ActionItem(String(format: "%+.0f dB", change).replacingOccurrences(of: "-", with: "−"), enabled: true) {
                model.changeClipGain(byDecibels: change)
            })
        }
        steps.addItem(.separator())
        steps.addItem(ActionItem("Reset", enabled: true) { model.resetClipGain() })
        gain.submenu = steps
        menu.addItem(gain)
        menu.addItem(ActionItem("Normalize", enabled: model.canChangeClipGain) { model.normalize() })
        menu.addItem(.separator())
        menu.addItem(ActionItem("Cut", enabled: model.canCopy) { model.cut() })
        menu.addItem(ActionItem("Copy", enabled: model.canCopy) { model.copy() })
        menu.addItem(ActionItem("Paste at Playhead", enabled: model.canPaste) { model.paste() })
        menu.addItem(.separator())
        menu.addItem(ActionItem("New Track from Highlighted Part", enabled: covered) {
            model.newTrackFromHighlight()
        })
        menu.addItem(ActionItem("Delete Highlighted Part", enabled: covered) { model.deleteHighlight() })
        menu.addItem(ActionItem("Record over Highlight", enabled: onHighlight && model.canRecordOverHighlight) {
            model.recordOverHighlight()
        })
        menu.addItem(.separator())
        menu.addItem(ActionItem("New Track", enabled: true) { model.newTrack() })
        return menu
    }

    /// The row under a height measured from the top of this one, for a drag
    /// that has gone above or below it. A row's piano roll counts as the row.
    private func row(atY y: CGFloat) -> UUID {
        let lanes = model.lanes
        guard var index = lanes.firstIndex(where: { $0.id == lane.id }) else { return lane.id }
        func tall(_ lane: Lane) -> CGFloat {
            var height = Layout.laneHeight + 1
            if model.notesShown.contains(lane.id), let shown = model.rollTrack(in: lane) {
                height += Layout.rollHeight(model.keyRange(for: shown)) + 1
            }
            return height
        }
        if y < 0 {
            var top: CGFloat = 0
            while index > 0, y < top {
                index -= 1
                top -= tall(lanes[index])
            }
        } else {
            var bottom = tall(lanes[index])
            while index < lanes.count - 1, y >= bottom {
                index += 1
                bottom += tall(lanes[index])
            }
        }
        return lanes[index].id
    }

    /// The clip under a point, and which part of the clip the point is on.
    private func hit(_ point: CGPoint) -> (track: Track, zone: Zone)? {
        guard point.y >= Layout.clipInset, point.y <= Layout.laneHeight - Layout.clipInset else { return nil }
        for track in lane.tracks.reversed() where !track.isRecording {
            let left = CGFloat(track.offset * pps)
            let right = left + max(2, CGFloat(track.duration * pps))
            if point.x >= left, point.x <= right {
                // The ends of a clip are grips for trimming it, unless the clip is too narrow to spare them.
                if right - left >= 24 {
                    if point.x <= left + 5 { return (track, .start) }
                    if point.x >= right - 5 { return (track, .end) }
                }
                guard point.y < Layout.clipInset + Layout.handleHeight else { return (track, .waveform) }
                // On the bar, the two dots set how long the clip fades in and out.
                if right - left >= Layout.fadeRoom {
                    let dots = Layout.fadeDots(left: left, right: right, track: track, pps: pps)
                    if abs(point.x - dots.fadeIn) <= 5 { return (track, .fadeIn) }
                    if abs(point.x - dots.fadeOut) <= 5 { return (track, .fadeOut) }
                }
                return (track, .bar)
            }
        }
        return nil
    }

    private var pointer: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { drag in
                if action == nil {
                    if let found = hit(drag.startLocation) {
                        // Clips stay as they are while playing, but can still be highlighted.
                        let idle = model.phase == .idle
                        switch found.zone {
                        case .waveform:
                            action = .box(found.track)
                        case .bar:
                            action = idle ? .move(found.track, from: found.track.offset,
                                                  within: model.moveLimits(for: found.track)) : .nothing
                        case .start, .end:
                            action = idle ? .trim(found.track, from: model.beginTrim(found.track),
                                                  atStart: found.zone == .start) : .nothing
                        case .fadeIn, .fadeOut:
                            action = idle ? .fade(found.track, atStart: found.zone == .fadeIn) : .nothing
                        }
                    } else {
                        action = .box(nil)
                    }
                }
                // A press that barely moves is a click, not a drag.
                guard dragged || abs(drag.translation.width) > 3 else { return }
                if !dragged {
                    dragged = true
                    switch action {
                    case .move(let track, _, _):
                        model.pick(lane: track.lane, track: track)
                        model.checkpoint("Move Clip")
                    case .trim:
                        model.checkpoint("Trim Clip")
                    case .fade(let track, _):
                        model.pick(lane: track.lane, track: track)
                        model.checkpoint("Change Fade")
                    default:
                        break
                    }
                }
                let seconds = Double(drag.translation.width) / pps
                // Clips snap to the grid as notes do; holding Command places them freely.
                let free = Modifiers.current().contains(.command)
                switch action {
                case .move(let track, let origin, let limits):
                    let offset = model.snapTime(origin + seconds, free: free)
                    track.offset = min(limits.upperBound, max(limits.lowerBound, offset))
                case .trim(let track, let origin, let atStart):
                    let end = origin.offset + origin.content.duration
                    model.trim(track, from: origin,
                               start: atStart ? model.snapTime(origin.offset + seconds, free: free) : origin.offset,
                               end: atStart ? end : model.snapTime(end + seconds, free: free))
                case .fade(let track, let atStart):
                    // The fade runs from the clip's end to the pointer. Close to the end is no fade at all.
                    let reach = atStart ? drag.location.x - CGFloat(track.offset * pps)
                                        : CGFloat(track.end * pps) - drag.location.x
                    let length = reach < Layout.fadeRest ? 0 : Double(reach) / pps
                    if atStart { model.setFade(track, fadeIn: length) } else { model.setFade(track, fadeOut: length) }
                case .box(let anchor):
                    model.selectBox(from: lane.id, to: row(atY: drag.location.y),
                                    start: Double(drag.startLocation.x) / pps, end: Double(drag.location.x) / pps,
                                    anchor: anchor)
                case .nothing, nil:
                    break
                }
            }
            .onEnded { drag in
                if !dragged {
                    let point = drag.startLocation
                    let found = hit(point)?.track
                    let now = ProcessInfo.processInfo.systemUptime
                    if let found, let last = lastClick, now - last.time <= NSEvent.doubleClickInterval,
                       abs(last.point.x - point.x) <= 4, abs(last.point.y - point.y) <= 4 {
                        // The first click of the pair has already moved the playhead here.
                        model.selectWhole(found)
                        lastClick = nil
                    } else {
                        model.click(lane: lane.id, track: found, at: Double(point.x) / pps)
                        lastClick = (now, point)
                    }
                } else if case .box = action {
                    model.finishSelecting()
                } else if case .trim(let track, _, _) = action {
                    model.finishTrim(track)
                }
                action = nil
                dragged = false
            }
    }
}

/// A menu item that runs a closure.
private final class ActionItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, enabled: Bool, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        isEnabled = enabled
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func fire() { run() }
}

/// Sits behind a view and shows a menu when the view is right-clicked or
/// Control-clicked. Unlike SwiftUI's own context menu, the menu is built at
/// the moment of the click and is told where the click was.
private struct RightClickMenu: NSViewRepresentable {
    /// The menu for a click at a point in the view, measured from its top left. Nil shows nothing.
    let menu: (CGPoint) -> NSMenu?

    func makeNSView(context: Context) -> RightClickView {
        let view = RightClickView()
        view.makeMenu = menu
        return view
    }

    func updateNSView(_ view: RightClickView, context: Context) {
        view.makeMenu = menu
    }
}

final class RightClickView: NSView {
    var makeMenu: ((CGPoint) -> NSMenu?)?
    /// How a menu is put on screen. Replaced in tests, where a real menu would wait for a choice.
    static var present: (NSMenu, NSEvent, NSView) -> Void = { menu, event, view in
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }
    private static var monitor: Any?
    private static let views = NSHashTable<RightClickView>.weakObjects()

    override var isFlipped: Bool { true }

    /// The view takes no clicks itself, so everything in front of it works as before.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            Self.views.remove(self)
        } else {
            Self.views.add(self)
            Self.watch()
        }
    }

    /// Watches every click in the app, and gives a right-click to the view
    /// it landed on. Where several lie under the pointer, the smallest is
    /// the most particular: a track's row sooner than the whole timeline.
    private static func watch() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { event in
            guard event.type == .rightMouseDown || event.modifierFlags.contains(.control) else { return event }
            let under = views.allObjects.filter { view in
                guard view.window === event.window else { return false }
                let point = view.convert(event.locationInWindow, from: nil)
                // `visibleRect` allows for scrolling, but can reach past the view's own edges.
                return view.bounds.contains(point) && view.visibleRect.contains(point)
            }
            for view in under.sorted(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }) {
                if let menu = view.makeMenu?(view.convert(event.locationInWindow, from: nil)) {
                    present(menu, event, view)
                    return nil
                }
            }
            return event
        }
    }
}

/// One clip: a bar to drag it by, and its waveform underneath.
private struct ClipView: View {
    @ObservedObject var track: Track
    let pps: Double
    let active: Bool

    var body: some View {
        let width = max(2, CGFloat(track.duration * pps))
        let height = Layout.laneHeight - 2 * Layout.clipInset
        let tint: Color = track.isRecording ? .red : TrackColor.color(track.color)
        let tiles = Int((width / Layout.tileWidth).rounded(.up))
        let shape = RoundedRectangle(cornerRadius: 4)

        VStack(spacing: 0) {
            Rectangle()
                .fill(tint.opacity(active ? 0.55 : 0.28))
                .frame(height: Layout.handleHeight)
            LazyHStack(spacing: 0) {
                ForEach(0..<tiles, id: \.self) { index in
                    let start = CGFloat(index) * Layout.tileWidth
                    WaveTile(peaks: track.peaks, startX: start, pps: pps, color: tint, gain: track.clipGain)
                        .frame(width: min(Layout.tileWidth, width - start))
                }
            }
            .frame(width: width, height: height - Layout.handleHeight, alignment: .leading)
        }
        .frame(width: width, height: height, alignment: .leading)
        // Fades: each darkens the corner it takes away.
        .overlay(alignment: .topLeading) {
            if track.fadeIn * pps > 0.5 {
                FadeCorner(atStart: true)
                    .fill(Color.black.opacity(0.5))
                    .frame(width: CGFloat(track.fadeIn * pps), height: height - Layout.handleHeight)
                    .offset(y: Layout.handleHeight)
            }
        }
        .overlay(alignment: .topTrailing) {
            if track.fadeOut * pps > 0.5 {
                FadeCorner(atStart: false)
                    .fill(Color.black.opacity(0.5))
                    .frame(width: CGFloat(track.fadeOut * pps), height: height - Layout.handleHeight)
                    .offset(y: Layout.handleHeight)
            }
        }
        // On the bar: the dots that fades are dragged by, and the clip's own gain if it has been changed.
        .overlay(alignment: .topLeading) {
            if width >= Layout.fadeRoom, !track.isRecording {
                let dots = Layout.fadeDots(left: 0, right: width, track: track, pps: pps)
                ZStack(alignment: .topLeading) {
                    ForEach([dots.fadeIn, dots.fadeOut], id: \.self) { x in
                        Circle()
                            .fill(Color.white.opacity(0.8))
                            .frame(width: 6, height: 6)
                            .offset(x: x - 3, y: Layout.handleHeight / 2 - 3)
                    }
                    if track.clipGain != 1 {
                        Text(ClipView.decibels(track.clipGain))
                            .font(.system(size: 9, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(Color.white.opacity(0.9))
                            .fixedSize()
                            .offset(x: dots.fadeIn + 8, y: 1)
                    }
                }
                .frame(width: width, height: Layout.handleHeight, alignment: .topLeading)
            }
        }
        .background(tint.opacity(0.14))
        .clipShape(shape)
        .overlay(shape.strokeBorder(tint.opacity(active ? 0.95 : 0.45), lineWidth: active ? 1.5 : 1))
        .opacity(track.muted ? 0.45 : 1)
        .padding(.leading, CGFloat(track.offset * pps))
        .padding(.top, Layout.clipInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityElement()
        .accessibilityLabel("Clip of \(track.name), \(track.duration.formatted(.number.precision(.fractionLength(1)))) seconds long")
    }

    /// "+3.0 dB" for a gain of 1.41, and so on.
    static func decibels(_ gain: Float) -> String {
        String(format: "%+.1f dB", 20 * log10(max(gain, 0.0001))).replacingOccurrences(of: "-", with: "−")
    }
}

/// The corner of a clip that a fade takes away: above the curve the level follows.
private struct FadeCorner: Shape {
    let atStart: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        // The level follows a quarter of a sine wave, rising from nothing at the clip's end.
        path.move(to: CGPoint(x: atStart ? rect.minX : rect.maxX, y: rect.maxY))
        for step in 0...16 {
            let along = Double(step) / 16
            let x = atStart ? rect.minX + rect.width * along : rect.maxX - rect.width * along
            path.addLine(to: CGPoint(x: x, y: rect.maxY - rect.height * sin(Double.pi / 2 * along)))
        }
        path.addLine(to: CGPoint(x: atStart ? rect.minX : rect.maxX, y: rect.minY))
        path.closeSubpath()
        return path
    }
}

/// How a level is shown on a meter: the top 60 dB, green up to 6 dB below full, then orange, and red over it.
enum MeterScale {
    static func decibels(_ level: Float) -> Float { level > 0 ? 20 * log10(level) : -.infinity }
    static func fraction(_ level: Float) -> CGFloat { CGFloat(min(max((decibels(level) + 60) / 60, 0), 1)) }
    static func color(_ level: Float) -> Color { level > 1 ? .red : decibels(level) > -6 ? .orange : .green }
}

/// A thin meter at the edge of a track's header, showing how loud the track is playing.
private struct TrackMeter: View {
    @ObservedObject var meters: MeterLevels
    let lane: UUID

    var body: some View {
        let level = meters.lanes[lane] ?? 0
        GeometryReader { geometry in
            Rectangle()
                .fill(MeterScale.color(level))
                .frame(height: geometry.size.height * MeterScale.fraction(level))
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
        .frame(width: 3)
        .background(Color.primary.opacity(0.08))
        .padding(.vertical, 6)
        .padding(.trailing, 3)
        .accessibilityElement()
        .accessibilityLabel("Level")
        .accessibilityValue(level > 0 ? String(format: "%.0f dB", MeterScale.decibels(level)) : "silent")
    }
}

/// A slice of a waveform, one vertical bar per point of width.
private struct WaveTile: View {
    let peaks: [Float]
    let startX: CGFloat
    let pps: Double
    let color: Color
    /// The clip's own gain, so the waveform shows what will be heard.
    var gain: Float = 1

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
                let half = max(0.5, CGFloat(min(peak * gain, 1)) * (middle - 3))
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

    private var selected: [Note] {
        guard let selection = model.selectedNotes, selection.trackID == track.id else { return [] }
        return track.notes.filter { selection.noteIDs.contains($0.id) }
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

                    if model.channels(inLane: track.lane).count > 1 {
                        Button("Split by Channel") { model.splitByChannel(track.lane) }
                            .controlSize(.small)
                            .disabled(!model.canSplitByChannel(track.lane))
                            .help("Put each MIDI channel's notes on a track of its own, then re-record each one through the synth so it gets its own audio. The original mix is muted once they're all done.")
                    }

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

                let chosen = selected
                if let first = chosen.first {
                    let ids = Set(chosen.map(\.id))
                    Divider()
                    Text(chosen.count == 1 ? "\(Note.name(of: first.pitch)), velocity \(first.velocity)"
                                           : "\(chosen.count) notes selected")
                        .font(.caption)
                        .monospacedDigit()
                    Slider(
                        value: Binding(
                            get: { Double(first.velocity) },
                            set: { value in
                                model.updateNotes(ids, in: track) { $0.velocity = Int(value.rounded()) }
                            }),
                        in: 1...127,
                        onEditingChanged: { editing in
                            if editing { model.checkpoint("Change Velocity") } else { model.notesEdited(track) }
                        }
                    )
                    .controlSize(.mini)
                    .help(chosen.count == 1 ? "Velocity: how hard the key is struck"
                                            : "Velocity: sets how hard every selected key is struck")
                    .accessibilityLabel("Velocity")
                    Button(chosen.count == 1 ? "Delete Note" : "Delete Notes", action: model.deleteSelectedNotes)
                        .controlSize(.small)
                        .help("Delete the selected notes (Delete)")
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

/// Which modifier keys are held down. Replaced in tests, which can't hold a real key.
enum Modifiers {
    static var current: () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }
}

/// The notes of one clip against time.
///
/// Click a note to select it. Command-click or Shift-click adds a note to
/// the selection or takes it out, and a drag across empty space selects
/// every note the box touches. Dragging a selected note moves all the
/// selected notes, dragging its right end changes their length, and a
/// double-click on empty space adds a note.
private struct PianoRoll: View {
    @EnvironmentObject private var model: RecorderModel
    @ObservedObject var track: Track
    let keys: ClosedRange<Int>
    let pps: Double
    let width: CGFloat

    private struct Edit {
        /// The note under the pointer, and every selected note, as they were when the drag began.
        /// Nil for a drag that began on empty space, which draws a selection box.
        var grabbed: Note?
        var originals: [Note] = []
        var resizing = false
        var auditioned = -1
        var changed = false
        /// What a press that never becomes a drag does to the selection.
        var deselectOnClick = false   // a modifier was held on a note that was already selected
        var collapseOnClick = false   // no modifier, on one of several selected notes
        /// For a selection box: the notes that stay selected whatever the box touches.
        var kept: Set<UUID> = []
    }
    @State private var edit: Edit?
    @State private var box: CGRect?
    /// When and where the last click on empty space landed. Double-clicks are
    /// told apart here, not by a second gesture, because a double-click
    /// gesture would swallow the second of two quick clicks on different notes.
    @State private var lastClick: (time: TimeInterval, point: CGPoint)?

    private var editable: Bool { model.phase == .idle && !track.isRecording }
    private var selectedIDs: Set<UUID> {
        model.selectedNotes?.trackID == track.id ? model.selectedNotes?.noteIDs ?? [] : []
    }

    var body: some View {
        let tiles = Int((width / Layout.tileWidth).rounded(.up))
        LazyHStack(spacing: 0) {
            ForEach(0..<tiles, id: \.self) { index in
                let start = CGFloat(index) * Layout.tileWidth
                RollTile(notes: track.notes, selected: selectedIDs, keys: keys, pps: pps,
                         startX: start, trackOffset: track.offset, trackLength: track.duration,
                         stale: track.notesStale,
                         gridSeconds: model.gridSeconds, stepsPerBeat: model.grid.stepsPerBeat ?? 1)
                    .frame(width: min(Layout.tileWidth, width - start))
            }
        }
        .frame(width: width, height: Layout.rollHeight(keys), alignment: .leading)
        .overlay(alignment: .topLeading) {
            if let box {
                Rectangle()
                    .fill(Color.accentColor.opacity(0.12))
                    .overlay(Rectangle().strokeBorder(Color.accentColor.opacity(0.8), lineWidth: 1))
                    .frame(width: box.width, height: box.height)
                    .offset(x: box.minX, y: box.minY)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .gesture(editing, including: editable ? .all : .none)
        .help("Command-click notes to select several, or drag across empty space to box them")
        .accessibilityElement()
        .accessibilityLabel("Piano roll of \(track.name), \(track.notes.count) notes")
    }

    private func time(at x: CGFloat) -> TimeInterval { Double(x) / pps - track.offset }

    private func pitch(at y: CGFloat) -> Int {
        min(keys.upperBound, max(keys.lowerBound, keys.upperBound - Int(y / Layout.rowHeight)))
    }

    /// Where a note is drawn.
    private func frame(of note: Note) -> CGRect {
        CGRect(x: CGFloat((note.start + track.offset) * pps),
               y: CGFloat(keys.upperBound - note.pitch) * Layout.rowHeight,
               width: max(3, CGFloat(note.duration * pps)), height: Layout.rowHeight)
    }

    /// The note under a point, and whether the point is on its right-hand end.
    private func hit(_ point: CGPoint) -> (note: Note, onEnd: Bool)? {
        let key = keys.upperBound - Int(point.y / Layout.rowHeight)
        for note in track.notes.reversed() where note.pitch == key {
            let left = frame(of: note).minX
            let right = frame(of: note).maxX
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

    /// Decides what a press is for, from what is under it and which keys are held.
    private func begin(at point: CGPoint) -> Edit {
        let flags = Modifiers.current()
        let adding = flags.contains(.command) || flags.contains(.shift)
        guard let found = hit(point) else {
            // Empty space: a selection box, or just a click that clears the selection.
            if !adding { model.selectNotes([], in: track) }
            return Edit(kept: adding ? selectedIDs : [])
        }
        var ids = selectedIDs
        let wasSelected = ids.contains(found.note.id)
        if !wasSelected {
            ids = adding ? ids.union([found.note.id]) : [found.note.id]
            model.selectNotes(ids, in: track)
        }
        model.audition(found.note)
        return Edit(grabbed: found.note, originals: track.notes.filter { ids.contains($0.id) },
                    resizing: found.onEnd, auditioned: found.note.pitch,
                    deselectOnClick: wasSelected && adding,
                    collapseOnClick: wasSelected && !adding && ids.count > 1)
    }

    private var editing: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { drag in
                if edit == nil { edit = begin(at: drag.startLocation) }
                guard var current = edit else { return }
                // A press that barely moves is a click, not a drag.
                guard current.changed || abs(drag.translation.width) > 2 || abs(drag.translation.height) > 2 else { return }
                if !current.changed, current.grabbed != nil {
                    model.checkpoint(current.resizing ? "Resize Notes" : "Move Notes")
                }
                current.changed = true

                guard let grabbed = current.grabbed else {
                    // A selection box: every note it touches, plus any that were being kept.
                    let rect = CGRect(x: min(drag.startLocation.x, drag.location.x),
                                      y: min(drag.startLocation.y, drag.location.y),
                                      width: abs(drag.translation.width), height: abs(drag.translation.height))
                        .intersection(CGRect(x: 0, y: 0, width: width, height: Layout.rollHeight(keys)))
                    box = rect
                    var ids = current.kept
                    for note in track.notes where frame(of: note).intersects(rect) { ids.insert(note.id) }
                    model.selectNotes(ids, in: track)
                    edit = current
                    return
                }

                let originals = current.originals
                let ids = Set(originals.map(\.id))
                let seconds = Double(drag.translation.width) / pps
                // Notes snap to the grid; holding Command places them freely.
                // The note under the pointer snaps, and the others keep their distance from it.
                let free = Modifiers.current().contains(.command)
                if current.resizing {
                    let change = model.snap(grabbed.end + seconds, in: track, free: free) - grabbed.end
                    let shortest = free ? 0.02 : (model.gridSeconds ?? 0.02)
                    let lengths = Dictionary(uniqueKeysWithValues: originals.map { ($0.id, max(shortest, $0.duration + change)) })
                    model.updateNotes(ids, in: track) { $0.duration = lengths[$0.id] ?? $0.duration }
                } else {
                    // Stop when any of the notes reaches the top or bottom key, or the clip's start.
                    let rows = Int((drag.translation.height / Layout.rowHeight).rounded())
                    let highest = originals.map(\.pitch).max() ?? grabbed.pitch
                    let lowest = originals.map(\.pitch).min() ?? grabbed.pitch
                    let up = min(keys.upperBound - highest, max(keys.lowerBound - lowest, -rows))
                    let earliest = originals.map(\.start).min() ?? 0
                    let along = max(-earliest, model.snap(grabbed.start + seconds, in: track, free: free) - grabbed.start)
                    let placed = Dictionary(uniqueKeysWithValues: originals.map {
                        ($0.id, (start: $0.start + along, pitch: $0.pitch + up))
                    })
                    model.updateNotes(ids, in: track) { note in
                        guard let place = placed[note.id] else { return }
                        note.start = place.start
                        note.pitch = place.pitch
                    }
                    if grabbed.pitch + up != current.auditioned {
                        current.auditioned = grabbed.pitch + up
                        var heard = grabbed
                        heard.pitch = grabbed.pitch + up
                        model.audition(heard)
                    }
                }
                edit = current
            }
            .onEnded { drag in
                if let current = edit {
                    if current.changed {
                        if current.grabbed != nil { model.notesEdited(track) }
                        lastClick = nil
                    } else if let grabbed = current.grabbed {
                        if current.deselectOnClick {
                            model.selectNotes(selectedIDs.subtracting([grabbed.id]), in: track)
                        } else if current.collapseOnClick {
                            model.selectNotes([grabbed.id], in: track)
                        }
                        lastClick = nil
                    } else {
                        // A click on empty space; a second one in the same spot adds a note there.
                        let point = drag.startLocation
                        let now = ProcessInfo.processInfo.systemUptime
                        if let last = lastClick, now - last.time <= NSEvent.doubleClickInterval,
                           abs(last.point.x - point.x) <= 4, abs(last.point.y - point.y) <= 4 {
                            model.addNote(to: track, pitch: pitch(at: point.y), at: time(at: point.x),
                                          free: Modifiers.current().contains(.command))
                            lastClick = nil
                        } else {
                            lastClick = (now, point)
                        }
                    }
                }
                edit = nil
                box = nil
            }
    }
}

/// A slice of a piano roll: the rows, then the notes that fall in this slice.
private struct RollTile: View {
    let notes: [Note]
    let selected: Set<UUID>
    let keys: ClosedRange<Int>
    let pps: Double
    let startX: CGFloat
    let trackOffset: TimeInterval
    let trackLength: TimeInterval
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

            // Shade the time outside the clip these notes belong to.
            let clipLeft = CGFloat(trackOffset * pps) - startX
            let clipRight = CGFloat((trackOffset + trackLength) * pps) - startX
            if clipLeft > 0 {
                context.fill(Path(CGRect(x: 0, y: 0, width: min(size.width, clipLeft), height: size.height)),
                             with: .color(.black.opacity(0.12)))
            }
            if clipRight < size.width {
                let x = max(0, clipRight)
                context.fill(Path(CGRect(x: x, y: 0, width: size.width - x, height: size.height)),
                             with: .color(.black.opacity(0.12)))
            }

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
                if selected.contains(note.id) {
                    context.stroke(bar, with: .color(.primary), lineWidth: 1.5)
                }
            }
        }
    }
}

// MARK: - Ruler and playhead

private struct Ruler: View {
    @EnvironmentObject private var model: RecorderModel
    let pps: Double
    let width: CGFloat

    /// Counting time: the smallest round interval whose labels still have room.
    private var timeStep: Double {
        let steps: [Double] = [0.1, 0.2, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600]
        return steps.first { $0 * pps >= 64 } ?? 600
    }

    /// Counting bars: how many beats lie between labels. One beat, then one
    /// bar, then bars in twos, fours and so on.
    private var beatStep: Int {
        let beat = 60 / model.tempo
        return [1, 4, 8, 16, 32, 64, 128, 256].first { Double($0) * beat * pps >= 44 } ?? 512
    }

    var body: some View {
        let bars = model.rulerInBars
        let beats = beatStep
        let time = timeStep
        let step = bars ? Double(beats) * 60 / model.tempo : time
        let count = Int((Double(width) / (step * pps)).rounded(.up))
        LazyHStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                Text(bars ? BarCount.label(beat: index * beats, step: beats) : label(Double(index) * time, step: time))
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
        .overlay(alignment: .leading) {
            // The stretch that loops: solid while looping is on, faint while it's off.
            if let loop = model.loopRange {
                Rectangle()
                    .fill(Color.accentColor.opacity(model.looping ? 0.4 : 0.15))
                    .frame(width: max(2, CGFloat((loop.upperBound - loop.lowerBound) * pps)), height: Layout.rulerHeight)
                    .offset(x: CGFloat(loop.lowerBound * pps))
                    .allowsHitTesting(false)
            }
        }
        .background(RightClickMenu(menu: menu(at:)))
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 5)
                .onChanged { drag in
                    model.setLoop(from: Double(drag.startLocation.x) / pps, to: Double(drag.location.x) / pps,
                                  free: Modifiers.current().contains(.command))
                }
                .onEnded { _ in model.finishSettingLoop() }
        )
        .help("Click to move the playhead. Drag to set a stretch to loop. Right-click to count in bars and beats.")
        .accessibilityHidden(true)
    }

    private func menu(at point: CGPoint) -> NSMenu? {
        guard model.phase == .idle || model.phase == .playing else { return nil }
        let model = model
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(ActionItem(model.looping ? "Turn Loop Off" : "Turn Loop On", enabled: true) { model.toggleLoop() })
        menu.addItem(ActionItem("Clear Loop", enabled: model.loopRange != nil) { model.clearLoop() })
        menu.addItem(.separator())
        menu.addItem(ActionItem(model.rulerInBars ? "Show Minutes and Seconds" : "Show Bars and Beats", enabled: true) {
            model.rulerInBars.toggle()
        })
        menu.addItem(.separator())
        menu.addItem(ActionItem("New Track", enabled: true) { model.newTrack() })
        return menu
    }

    private func label(_ seconds: Double, step: Double) -> String {
        let minutes = Int(seconds) / 60
        let rest = seconds - Double(minutes * 60)
        return step < 1 ? String(format: "%d:%04.1f", minutes, rest) : String(format: "%d:%02d", minutes, Int(rest.rounded()))
    }
}

/// How the ruler names beats when it counts in bars.
enum BarCount {
    /// "3" for the first beat of bar three, "3.2" for its second beat. Bars are in 4/4.
    static func label(beat: Int, step: Int) -> String {
        let bar = beat / 4 + 1
        return step % 4 == 0 || beat % 4 == 0 ? "\(bar)" : "\(bar).\(beat % 4 + 1)"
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
