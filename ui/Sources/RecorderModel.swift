import AVFoundation
import AppKit
import CoreAudio
import SwiftUI
import UniformTypeIdentifiers

struct InputDevice: Identifiable, Hashable {
    let uid: String
    let name: String
    let channels: Int
    let sampleRate: Double
    let inputLatency: TimeInterval
    var id: String { uid }
}

/// Values that change many times a second while playing or recording. They
/// live apart from `RecorderModel` so only the clock, meter and playhead
/// redraw at that rate.
@MainActor
final class LiveStatus: ObservableObject {
    @Published var position: TimeInterval = 0
    @Published var level: Float = 0
    @Published var clipped = false
    /// The last note the synth sent, and whether one arrived a moment ago.
    @Published var lastNote = ""
    @Published var midiActive = false
}

/// How loud the mix and each track are playing. Kept apart from the rest
/// because it changes many times a second, so only the meters redraw.
@MainActor
final class MeterLevels: ObservableObject {
    @Published var left: Float = 0
    @Published var right: Float = 0
    /// True once the mix has gone over full level, until playback next starts.
    @Published var clipped = false
    /// By row.
    @Published var lanes: [UUID: Float] = [:]
}

/// The notes selected in a piano roll. They are always notes of one clip.
struct NoteSelection: Equatable {
    let trackID: UUID
    var noteIDs: Set<UUID>
}

/// A highlighted box on the timeline: a stretch of time across one or more
/// rows. It covers whatever parts of clips lie inside it.
struct RangeSelection: Equatable {
    /// The rows covered, from the top down.
    var lanes: [UUID]
    var start: TimeInterval
    var end: TimeInterval
}

/// What cut and copy keep: one or more stretches of clips, and where each
/// sat within the box they were taken from.
struct Clipboard {
    struct Item {
        let content: ClipContent
        /// Seconds after the earliest audio that was copied.
        let delay: TimeInterval
        /// Which of the copied rows it came from, counted from the top.
        let row: Int
    }
    let items: [Item]

    var duration: TimeInterval { items.map { $0.delay + $0.content.duration }.max() ?? 0 }
    var rows: Int { (items.map(\.row).max() ?? 0) + 1 }
}

/// What a clip, or a stretch of one, is made of. This is what copy keeps, and
/// what a new clip is built from when a track is split or pasted into.
struct ClipContent {
    let url: URL
    let sourceStart: TimeInterval
    let duration: TimeInterval
    let name: String
    let gain: Float
    let notes: [Note]
    let controls: [ControlEvent]
    let notesStale: Bool
    let peaks: [Float]
    var clipGain: Float = 1
    var fadeIn: TimeInterval = 0
    var fadeOut: TimeInterval = 0
}

/// Everything about a clip that undo puts back. Mute and solo are left out:
/// they aren't edits, and undoing an edit shouldn't flip them.
struct ClipState: Equatable {
    let id: UUID
    let lane: UUID
    let url: URL
    let sourceStart: TimeInterval
    let isPart: Bool
    let name: String
    let offset: TimeInterval
    let gain: Float
    let color: Int?
    let duration: TimeInterval
    let notes: [Note]
    let controls: [ControlEvent]
    let notesStale: Bool
    let isPlaceholder: Bool
    let pan: Float
    let clipGain: Float
    let fadeIn: TimeInterval
    let fadeOut: TimeInterval
}

/// A clip as it was when a drag on one of its ends began, and how far each end can go.
struct TrimOrigin {
    let offset: TimeInterval
    let content: ClipContent
    /// The earliest the clip can start and the latest it can end, on the timeline.
    let earliest: TimeInterval
    let latest: TimeInterval
}

/// When the parts of a recording happen: the playback it's made against, the
/// metronome, and the new audio itself.
struct RecordingPlan: Equatable {
    /// Where on the timeline playback begins, and where the new audio begins.
    var playFrom: TimeInterval
    var recordFrom: TimeInterval
    /// Seconds from pressing record until playback begins.
    var lead: TimeInterval
    /// How long to record for. Zero is until stopped.
    var length: TimeInterval
    /// When the metronome sounds, in seconds from the start of playback. Nil if it stays silent.
    var click: ClosedRange<TimeInterval>?

    /// - Parameter over: the stretch of the timeline to record over, when
    ///   re-recording part of a track. Playback then starts a little earlier,
    ///   so there is something to come in on.
    static func make(position: TimeInterval, tempo: Double, metronome: Bool, countIn: Bool,
                     over: ClosedRange<TimeInterval>?) -> RecordingPlan {
        let bar = 4 * 60 / tempo
        if let over {
            let playFrom = max(0, over.lowerBound - max(2, bar))
            let runUp = over.lowerBound - playFrom
            return RecordingPlan(playFrom: playFrom, recordFrom: over.lowerBound, lead: 0.5,
                                 length: over.upperBound - over.lowerBound,
                                 click: metronome ? 0 ... .infinity : countIn ? 0 ... runUp : nil)
        }
        if countIn {
            // One bar of clicks, then playback and the recording start together.
            return RecordingPlan(playFrom: position, recordFrom: position, lead: 0.5 + bar, length: 0,
                                 click: -bar ... (metronome ? .infinity : 0))
        }
        return RecordingPlan(playFrom: position, recordFrom: position, lead: 0.5, length: 0,
                             click: metronome ? 0 ... .infinity : nil)
    }
}

/// The app's state: the open session, its tracks, and the transport.
///
/// Recording goes through the shared engine in recorder.h, the same one the
/// command-line tool uses. Playback of existing tracks goes through
/// `Playback`. The two are kept in step by starting both against the same
/// host clock.
@MainActor
final class RecorderModel: ObservableObject {
    /// `rendering` is re-recording a track by playing its notes into the synth.
    enum Phase { case idle, playing, recording, rendering }

    enum Notice: Equatable {
        case info(String)
        case warning(String)
        case microphoneDenied
    }

    // Input
    @Published private(set) var devices: [InputDevice] = []
    @Published var selectedUID: String?
    @Published var waitForSound: Bool { didSet { defaults.set(waitForSound, forKey: "waitForSound") } }
    @Published var bits: Int { didSet { defaults.set(bits, forKey: "bits") } }

    /// The metronome: a click on every beat while playing and recording.
    @Published var metronome: Bool {
        didSet {
            defaults.set(metronome, forKey: "metronome")
            restartIfPlaying()
        }
    }
    /// One bar of clicks before a recording begins.
    @Published var countIn: Bool { didSet { defaults.set(countIn, forKey: "countIn") } }
    /// Whether the ruler counts bars and beats, not minutes and seconds.
    @Published var rulerInBars: Bool { didSet { defaults.set(rulerInBars, forKey: "rulerInBars") } }
    /// How loud the click is. Tests turn it down to nothing.
    var clickVolume: Float = 0.5

    /// Whether playback keeps returning to the start of `loopRange`.
    @Published private(set) var looping = false
    @Published private(set) var loopRange: ClosedRange<TimeInterval>?
    /// True from pressing record until the recording itself begins, during a count-in or a run-up.
    @Published private(set) var gettingReady = false

    // Notes (MIDI)
    @Published private(set) var midiSources: [MIDIPortInfo] = []
    @Published private(set) var midiSourceID: MIDIUniqueID?
    /// Tracks whose piano roll is open.
    @Published private(set) var notesShown: Set<UUID> = []
    /// The span of keys each open piano roll shows, lowest to highest.
    @Published private(set) var rollRanges: [UUID: ClosedRange<Int>] = [:]
    @Published var selectedNotes: NoteSelection?

    /// The row and the clip that were last clicked, and the stretch of a clip
    /// that has been dragged over. Cut, copy, paste and split act on these.
    @Published private(set) var activeLane: UUID?
    @Published private(set) var activeTrackID: UUID?
    @Published private(set) var selection: RangeSelection?
    /// Which clip each row's piano roll shows, once one has been clicked.
    @Published private(set) var laneFocus: [UUID: UUID] = [:]
    /// What was last cut or copied.
    @Published private(set) var clipboard: Clipboard?

    /// The names of the changes that Undo and Redo would act on next.
    @Published private(set) var undoName: String?
    @Published private(set) var redoName: String?
    /// Beats per minute. With `grid`, sets where notes snap to.
    @Published var tempo: Double = 120 {
        didSet {
            let limited = min(300, max(30, tempo))
            if limited != tempo { tempo = limited } else if tempo != oldValue { scheduleSave() }
        }
    }
    @Published var grid: GridStep = .sixteenth { didSet { if grid != oldValue { scheduleSave() } } }

    // Session
    @Published private(set) var folder: URL
    @Published private(set) var tracks: [Track] = []
    /// Length of the scrollable timeline: the audio plus some room to record into.
    @Published private(set) var timelineSeconds: TimeInterval = 60

    // Transport
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var waiting = false
    @Published private(set) var isExporting = false
    @Published var pixelsPerSecond: Double = 50
    @Published var notice: Notice?
    /// True while a track name is being typed, so Space and R go to the text field.
    @Published var isEditingText = false

    let live = LiveStatus()
    let meters = MeterLevels()

    /// The level of everything together. 1 is unchanged.
    @Published var masterGain: Float = 1 {
        didSet {
            playback.masterVolume = masterGain
            if masterGain != oldValue { scheduleSave() }
        }
    }

    private let defaults = UserDefaults.standard
    private let playback = Playback()
    private let midi = MIDIIO()
    private var midiTurnedOff = false
    private var activityWork: DispatchWorkItem?
    private var timer: Timer?
    private var saveWork: DispatchWorkItem?

    // The transport clock: `transportOrigin` on the timeline was (or will be) heard at `transportHost`.
    private var transportHost: UInt64 = 0
    private var transportOrigin: TimeInterval = 0

    // The take in progress.
    private var recording: OpaquePointer?
    private var recordingUID: String?
    private var recordingTrack: Track?
    private var overdubbing = false
    private var expectedFirstHost: UInt64 = 0
    private var offsetResolved = false
    /// Where on the timeline the take's audio is meant to begin, and whether there is a wait before it does.
    private var recordOrigin: TimeInterval = 0
    private var hasRunUp = false

    // The loop that the playback now running follows, and whether that
    // playback carries on past the end of the audio.
    private var transportLoop: ClosedRange<TimeInterval>?
    private var openEnded = false

    // Notes arriving during the take, and the keys currently held down.
    private var captured: [RawMIDIEvent] = []
    private var heldNotes: [Int: UUID] = [:]

    /// A re-recording in progress: the track's notes being played into the synth.
    private struct Render {
        let track: Track
        let url: URL
        let messages: [RawMIDIEvent]  // in time order, each with the host time to send it at
        let destination: MIDIEndpointRef
        var next = 0
        var lastQueued: UInt64 = 0
        var peaks: [Float] = []
        var sounding: Set<UInt16> = []
    }
    private var render: Render?

    /// Split by Channel's new clips still waiting to be re-recorded, one
    /// after another, and the rows to swap once they all have been.
    private struct SplitJob {
        let original: UUID
        /// Parts not yet recorded. They join the session as each is recorded.
        var queue: [Track]
        let total: Int
        /// The rows added so far, and how many parts have been recorded.
        var added: [UUID] = []
        var done = 0
        let uid: String
        let destination: MIDIEndpointRef
        /// Whether any part has clipped so far.
        var clipped = false
    }
    private var splitJob: SplitJob?
    /// What the status line says while a split is re-recording its parts.
    @Published private(set) var splitProgress: String?

    var selectedDevice: InputDevice? { devices.first { $0.uid == selectedUID } }
    var sessionName: String { folder.lastPathComponent }
    var endOfAudio: TimeInterval { tracks.map(\.end).max() ?? 0 }

    init() {
        waitForSound = defaults.bool(forKey: "waitForSound")
        metronome = defaults.bool(forKey: "metronome")
        countIn = defaults.bool(forKey: "countIn")
        rulerInBars = defaults.bool(forKey: "rulerInBars")
        bits = defaults.integer(forKey: "bits") == 16 ? 16 : 24
        if let saved = defaults.string(forKey: "session") {
            folder = URL(fileURLWithPath: saved, isDirectory: true)
        } else {
            folder = RecorderModel.sessionsFolder.appendingPathComponent("Untitled Session", isDirectory: true)
        }

        refreshDevices()
        watchForDeviceChanges()
        midi.onEvents = { [weak self] events in
            MainActor.assumeIsolated { self?.received(events) }
        }
        midi.onSetupChange = { [weak self] in
            MainActor.assumeIsolated { self?.refreshMIDI() }
        }
        refreshMIDI()
        loadSession()

        playback.onInterruption = { [weak self] in
            guard let self else { return }
            if self.phase == .playing { self.stopPlayback() }
        }

        // Quitting mid-take must still finish the WAV file and save the session.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stopRecording()
                self?.finishRender(cancelled: true)
                self?.save()
                self?.setClipboard(nil)
                self?.clearHistory()
            }
        }
    }

    static var sessionsFolder: URL {
        FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FM Recorder", isDirectory: true)
    }

    // MARK: Devices

    func refreshDevices() {
        let count = fmr_scan_devices()
        devices = (0..<count).map { index in
            InputDevice(
                uid: String(cString: fmr_device_uid(index)),
                name: String(cString: fmr_device_name(index)),
                channels: Int(fmr_device_channels(index)),
                sampleRate: fmr_device_sample_rate(index),
                inputLatency: fmr_device_input_latency(index))
        }

        if let recordingUID, !devices.contains(where: { $0.uid == recordingUID }) {
            if phase == .rendering {
                finishRender(cancelled: true)
                notice = .warning("The input was disconnected, so the track kept its original audio.")
            } else {
                stopRecording()
                notice = .warning("The input was disconnected. What was recorded up to then is kept.")
            }
        }

        // Keep a manual choice while that device is still there; otherwise follow the synth.
        if selectedDevice == nil {
            let synth = Int(fmr_find_synth())
            selectedUID = synth >= 0 ? devices[synth].uid : nil
        }
    }

    private func watchForDeviceChanges() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.refreshDevices() }
        }
    }

    // MARK: Transport

    /// Space: stops whatever is running, otherwise plays.
    func playOrStop() {
        switch phase {
        case .recording: stopRecording()
        case .rendering: finishRender(cancelled: true)
        case .playing: stopPlayback()
        case .idle: play()
        }
    }

    func toggleRecording() {
        switch phase {
        case .recording: stopRecording()
        case .rendering: break
        case .idle, .playing: startRecording()
        }
    }

    func seek(to time: TimeInterval) {
        guard phase == .idle || phase == .playing else { return }
        let wasPlaying = phase == .playing
        if wasPlaying { stopPlayback() }
        live.position = max(0, time)
        if wasPlaying, live.position < endOfAudio { play() }
    }

    func zoom(by factor: Double) {
        pixelsPerSecond = min(400, max(5, pixelsPerSecond * factor))
    }

    private func play() {
        guard phase == .idle, !tracks.isEmpty else { return }
        let loop = activeLoop
        // With the metronome on, playing from the end of the audio (or with
        // no audio at all) just runs the click until stopped.
        let pastEnd = live.position >= endOfAudio - 0.01
        if let loop {
            if live.position < loop.lowerBound || live.position >= loop.upperBound - 0.01 {
                live.position = loop.lowerBound
            }
        } else if pastEnd, !metronome || endOfAudio > 0 {
            live.position = 0
        }
        notice = nil

        let host = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.1)
        let click = metronome ? Click(tempo: tempo, origin: live.position, from: 0, until: .infinity,
                                      loop: loop, volume: clickVolume) : nil
        do {
            try playback.start(mix(), from: live.position, atHostTime: host, loop: loop, click: click)
        } catch {
            notice = .warning("Couldn't start playback: \(error.localizedDescription)")
            return
        }
        transportHost = host
        transportOrigin = live.position
        transportLoop = loop
        meters.clipped = false
        openEnded = metronome && endOfAudio <= 0
        phase = .playing
        startTimer()
    }

    /// Starts playback again from where it is, after a setting it depends on has changed.
    private func restartIfPlaying() {
        guard phase == .playing else { return }
        stopPlayback()
        play()
    }

    // MARK: Loop and grid

    /// The loop playback would follow now.
    private var activeLoop: ClosedRange<TimeInterval>? {
        guard looping, let range = loopRange, range.upperBound - range.lowerBound >= 0.05 else { return nil }
        return range
    }

    /// Turns looping on or off. Turning it on takes the highlight as the
    /// stretch to loop, or keeps the stretch set before, or loops everything.
    func toggleLoop() {
        if looping {
            looping = false
        } else {
            if let selection {
                loopRange = selection.start...selection.end
            } else if loopRange == nil {
                guard endOfAudio > 0 else {
                    notice = .info("Highlight a stretch of the timeline, or drag along the ruler, to say what should loop.")
                    return
                }
                loopRange = 0...endOfAudio
            }
            looping = true
        }
        scheduleSave()
        restartIfPlaying()
    }

    /// Sets the stretch to loop from a drag along the ruler, and turns looping on.
    func setLoop(from one: TimeInterval, to other: TimeInterval, free: Bool = false) {
        let start = snapTime(min(one, other), free: free)
        let end = snapTime(max(one, other), free: free)
        guard end - start >= 0.05 else { return }
        if loopRange != start...end { loopRange = start...end }
        if !looping { looping = true }
    }

    /// Call when the drag that sets the loop ends.
    func finishSettingLoop() {
        scheduleSave()
        restartIfPlaying()
    }

    func clearLoop() {
        loopRange = nil
        looping = false
        scheduleSave()
        restartIfPlaying()
    }

    /// Moves a time on the timeline to the nearest grid line. Left as it is
    /// when the grid is off, or when `free` (the Command key).
    func snapTime(_ time: TimeInterval, free: Bool = false) -> TimeInterval {
        guard !free, let step = gridSeconds else { return max(0, time) }
        return max(0, (time / step).rounded() * step)
    }

    func stopPlayback() {
        guard phase == .playing else { return }
        stopTimer()
        playback.stop()
        clearMeters()
        phase = .idle
    }

    /// Every finished clip with the volume it should play at right now.
    func mix() -> [MixTrack] {
        tracks.filter { !$0.isRecording && !$0.isPlaceholder }.map { track in
            // Every cut gets a fade too short to hear, so it can't click.
            // Except where two clips are one continuous stretch of a
            // recording: there a fade would only put a dip in it.
            let seamBefore = tracks.contains { follows($0, track) }
            let seamAfter = tracks.contains { follows(track, $0) }
            return MixTrack(id: track.id, url: track.url, offset: track.offset, start: track.sourceStart,
                            length: track.duration, volume: volume(of: track), pan: track.pan,
                            fadeIn: track.fadeIn > 0 ? track.fadeIn : seamBefore ? 0 : Self.declick,
                            fadeOut: track.fadeOut > 0 ? track.fadeOut : seamAfter ? 0 : Self.declick)
        }
    }

    /// The length of the fade put on a cut to stop it clicking: 3 thousandths of a second.
    static let declick = 0.003

    /// Whether `second` carries straight on from `first`: the same row, the
    /// same recording, and no break in either the audio or the timeline.
    private func follows(_ first: Track, _ second: Track) -> Bool {
        first !== second && !first.isRecording && !second.isRecording && first.lane == second.lane
            && !first.isPlaceholder && !second.isPlaceholder
            && first.url.path == second.url.path
            && abs(second.sourceStart - (first.sourceStart + first.duration)) < 0.002
            && abs(second.offset - first.end) < 0.002
    }

    private func volume(of track: Track) -> Float {
        let anySolo = tracks.contains { $0.soloed }
        if track.muted || (anySolo && !track.soloed) { return 0 }
        return track.gain * track.clipGain
    }

    private func secondsSince(_ host: UInt64) -> TimeInterval {
        let now = mach_absolute_time()
        return now > host ? AVAudioTime.seconds(forHostTime: now - host) : 0
    }

    private func startTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)  // keeps moving while a menu is open or a slider is dragged
        self.timer = timer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        switch phase {
        case .idle:
            break
        case .playing:
            let position = Transport.position(origin: transportOrigin, elapsed: secondsSince(transportHost),
                                              loop: transportLoop)
            if transportLoop == nil, !openEnded, position >= endOfAudio {
                stopPlayback()
                live.position = endOfAudio
            } else {
                live.position = position
                updateMeters()
            }
        case .recording:
            tickRecording()
            if playback.isRunning { updateMeters() }
        case .rendering:
            tickRender()
        }
    }

    // MARK: Recording

    private func startRecording() {
        guard let uid = selectedUID else { return }
        if phase == .playing { stopPlayback() }
        notice = nil
        withAudioInputAccess { self.begin(uid) }
    }

    /// Whether there is one track's worth of highlight to record over.
    var canRecordOverHighlight: Bool {
        (phase == .idle || phase == .playing) && selectedUID != nil && selection?.lanes.count == 1
    }

    /// Records over the highlighted stretch of a track: plays a little of
    /// what comes before it, then replaces just that stretch with what is
    /// played, and stops at its end.
    func recordOverHighlight() {
        guard phase == .idle || phase == .playing, let selection, selection.lanes.count == 1 else { return }
        guard let uid = selectedUID else {
            notice = .warning("Choose the synth's audio under Input first.")
            return
        }
        if phase == .playing { stopPlayback() }
        notice = nil
        let lane = selection.lanes[0]
        let range = selection.start...selection.end
        withAudioInputAccess { self.begin(uid, over: (lane, range)) }
    }

    /// Runs `work` once macOS allows audio input, asking the first time.
    /// macOS treats every audio input, a USB synth included, as a microphone.
    private func withAudioInputAccess(_ work: @escaping @MainActor () -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            work()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in
                    if granted { work() } else { self.notice = .microphoneDenied }
                }
            }
        default:
            notice = .microphoneDenied
        }
    }

    private func begin(_ uid: String, over punch: (lane: UUID, range: ClosedRange<TimeInterval>)? = nil) {
        guard recording == nil, phase == .idle else { return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            notice = .warning("Can't create the session folder: \(error.localizedDescription)")
            return
        }

        checkpoint(punch == nil ? "Recording" : "Record over Highlight")
        if let punch {
            // Take out what is being replaced. The rest of the track plays on either side of it.
            selection = RangeSelection(lanes: [punch.lane], start: punch.range.lowerBound, end: punch.range.upperBound)
            let replaced = highlighted
            selection = nil
            for part in replaced { remove(part.track, from: part.start, to: part.end) }
        }
        let plan = RecordingPlan.make(position: live.position, tempo: tempo, metronome: metronome,
                                      countIn: countIn, over: punch?.range)
        let position = plan.recordFrom
        let url = uniqueURL(named: "fm1-\(timestamp()).wav")

        // Overdub: play the tracks already there, and tell the engine to keep
        // only what arrives once that playback can have been heard and
        // answered. The new audio then starts exactly where it should. The
        // same goes for the metronome, with or without other tracks.
        var startHost: UInt64 = 0
        overdubbing = false
        let others = mix()
        let click = plan.click.map {
            Click(tempo: tempo, origin: plan.playFrom, from: $0.lowerBound, until: $0.upperBound,
                  loop: nil, volume: clickVolume)
        }
        if !others.isEmpty || click != nil {
            let playHost = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: plan.lead)
            do {
                try playback.start(others, from: plan.playFrom, atHostTime: playHost, click: click)
                let latency = playback.outputLatency + (selectedDevice?.inputLatency ?? 0)
                startHost = playHost + AVAudioTime.hostTime(forSeconds: plan.recordFrom - plan.playFrom + latency)
                transportHost = playHost
                overdubbing = true
            } catch {
                notice = .warning("Recording without the other tracks playing: \(error.localizedDescription)")
            }
        }

        let path = url.path
        let errorSize = 512
        var error = [CChar](repeating: 0, count: errorSize)
        let started: OpaquePointer? = uid.withCString { uidPointer in
            path.withCString { pathPointer in
                var options = FMROptions(
                    device_uid: uidPointer,
                    path: pathPointer,
                    bits: Int32(bits),
                    seconds: plan.length,
                    wait_for_sound: punch == nil && waitForSound,
                    threshold_db: -50,
                    start_host_time: startHost)
                return fmr_start(&options, &error, errorSize)
            }
        }
        guard let started else {
            playback.stop()
            notice = .warning("Couldn't start recording: \(String(cString: error)).")
            return
        }

        // The recording goes onto the track being recorded over; or onto the
        // row that was last clicked if that row is empty; or onto a new row.
        let track: Track
        if let punch, let home = tracks.first(where: { $0.lane == punch.lane }) {
            track = Track(lane: home.lane, url: url, name: home.name, offset: position, gain: home.gain,
                          muted: home.muted, soloed: home.soloed, color: home.color)
            track.pan = home.pan
        } else if let empty = tracks.first(where: { $0.lane == activeLane && $0.isPlaceholder }),
           !tracks.contains(where: { $0.lane == empty.lane && !$0.isPlaceholder }) {
            track = Track(lane: empty.lane, url: url, name: empty.name, offset: position, gain: empty.gain,
                          muted: empty.muted, soloed: empty.soloed, color: empty.color)
            track.pan = empty.pan
        } else {
            track = Track(url: url, name: "Track \(lanes.count + 1)", offset: position)
        }
        track.isRecording = true
        track.onChange = { [weak self] in self?.trackChanged() }
        tracks.append(track)

        recording = started
        recordingUID = uid
        recordingTrack = track
        captured = []
        heldNotes = [:]
        expectedFirstHost = startHost
        offsetResolved = false
        recordOrigin = plan.recordFrom
        transportOrigin = plan.playFrom
        hasRunUp = overdubbing && (punch != nil || countIn)
        gettingReady = hasRunUp
        waiting = punch == nil && waitForSound
        phase = .recording
        live.level = 0
        live.clipped = false
        startTimer()
    }

    private func tickRecording() {
        guard let recording, let track = recordingTrack else { return }
        let status = fmr_status(recording)

        let level = max(status.level, live.level * 0.85)  // fast attack, slow decay
        if level != live.level { live.level = level }
        if (status.peak >= 1) != live.clipped { live.clipped = status.peak >= 1 }
        if waiting != status.waiting { waiting = status.waiting }

        drainPeaks(from: recording, into: &track.peaks)
        if track.duration != status.seconds { track.duration = status.seconds }

        // Notes can only be placed once the audio's own start time is known.
        if status.first_host_time != 0 {
            absorbNotes(into: track, firstHost: status.first_host_time)
            stretchHeldNotes(in: track, to: status.seconds)
        }

        if overdubbing {
            // If the first sample came later than asked for (a slow device
            // start, or waiting for sound), the track starts that much later.
            if !offsetResolved, status.first_host_time != 0 {
                offsetResolved = true
                if status.first_host_time > expectedFirstHost {
                    track.offset = recordOrigin
                        + AVAudioTime.seconds(forHostTime: status.first_host_time - expectedFirstHost)
                }
            }
            live.position = transportOrigin + secondsSince(transportHost)
            let ready = hasRunUp && mach_absolute_time() < expectedFirstHost
            if ready != gettingReady { gettingReady = ready }
        } else {
            live.position = track.offset + status.seconds
        }
        refreshTimeline()

        if status.finished || status.write_failed { stopRecording() }
    }

    private func drainPeaks(from recording: OpaquePointer, into peaks: inout [Float]) {
        let capacity = 512
        var chunk = [Float](repeating: 0, count: capacity)
        var fresh: [Float] = []
        while true {
            let count = Int(fmr_read_peaks(recording, Int32(peaks.count + fresh.count), &chunk, Int32(capacity)))
            fresh.append(contentsOf: chunk[0..<count])
            if count < capacity { break }
        }
        if !fresh.isEmpty { peaks.append(contentsOf: fresh) }
    }

    func stopRecording() {
        guard let recording, let track = recordingTrack else { return }
        stopTimer()
        drainPeaks(from: recording, into: &track.peaks)
        let result = fmr_stop(recording)
        playback.stop()
        clearMeters()

        if result.first_host_time != 0 {
            absorbNotes(into: track, firstHost: result.first_host_time)
            finishNotes(in: track, length: result.seconds)
        }
        captured = []
        heldNotes = [:]

        self.recording = nil
        recordingUID = nil
        recordingTrack = nil
        phase = .idle
        waiting = false
        gettingReady = false
        live.level = 0
        live.clipped = false
        track.isRecording = false

        if result.seconds <= 0 {
            tracks.removeAll { $0 === track }
            live.position = transportOrigin
            if result.write_failed {
                notice = .warning("Writing the file failed. The disk may be full.")
            } else {
                notice = .info(result.waiting ? "No sound was detected, so no track was added." : "Nothing was recorded.")
            }
        } else {
            track.duration = result.seconds
            if !overdubbing { live.position = track.end }
            if result.write_failed {
                notice = .warning("Writing the file failed part-way. The disk may be full.")
            } else if result.peak <= 0 {
                notice = .warning("That track is pure silence. Check the synth's volume.")
            } else if result.peak >= 1 {
                notice = .warning("The signal clipped. Turn the synth's volume down a little.")
            }
            // Show what was played straight away.
            if !track.notes.isEmpty {
                rollRanges[track.id] = Self.keyRange(for: track.notes)
                notesShown.insert(track.lane)
            }
        }
        refreshTimeline()
        save()
    }

    // MARK: Tracks

    private func trackChanged() {
        if playback.isRunning {
            for track in tracks { playback.setVolume(volume(of: track), pan: track.pan, for: track.id) }
        }
        refreshTimeline()
        scheduleSave()
    }

    private func refreshTimeline() {
        // Round up to whole 10 s steps so this publishes rarely while recording.
        let seconds = ((endOfAudio + 20) / 10).rounded(.up) * 10
        let wanted = max(60, seconds)
        if wanted != timelineSeconds { timelineSeconds = wanted }
    }

    /// Removes a row of the timeline and every clip on it.
    func deleteLane(_ id: UUID) {
        guard readyToEdit() else { return }
        checkpoint("Delete Track")
        discard(tracks.filter { $0.lane == id }, removingRows: true)
    }

    /// Adds an empty track at the bottom.
    func newTrack() {
        guard readyToEdit() else { return }
        checkpoint("New Track")
        let row = placeholder(lane: UUID(), name: "Track \(lanes.count + 1)")
        tracks.append(row)
        activeLane = row.lane
        activeTrackID = nil
        selection = nil
        notice = nil
        refreshTimeline()
        save()
    }

    /// The stand-in that keeps an empty row's name and settings.
    private func placeholder(id: UUID = UUID(), lane: UUID, name: String, gain: Float = 1, muted: Bool = false,
                             soloed: Bool = false, color: Int? = nil, pan: Float = 0) -> Track {
        // The file is never read; the name is one nothing else in the folder uses.
        let row = Track(id: id, lane: lane, url: folder.appendingPathComponent(".empty-track"), name: name,
                        offset: 0, gain: gain, muted: muted, soloed: soloed, color: color, placeholder: true)
        row.pan = pan
        row.onChange = { [weak self] in self?.trackChanged() }
        return row
    }

    /// Takes clips out of the session. An audio file goes to the Trash once
    /// no clip, nothing that was copied, and nothing Undo could bring back
    /// still uses it.
    private func discard(_ doomed: [Track], removingRows: Bool = false) {
        let ids = Set(doomed.map(\.id))
        if !removingRows {
            // A row that loses its last clip stays, empty, with its name and settings.
            for lane in Set(doomed.map(\.lane)) where !tracks.contains(where: { $0.lane == lane && !ids.contains($0.id) }) {
                guard let last = doomed.first(where: { $0.lane == lane }),
                      let index = tracks.firstIndex(where: { $0.lane == lane }) else { continue }
                tracks.insert(placeholder(lane: lane, name: last.name, gain: last.gain, muted: last.muted,
                                          soloed: last.soloed, color: last.color, pan: last.pan), at: index)
            }
        }
        tracks.removeAll { ids.contains($0.id) }
        for track in doomed {
            rollRanges[track.id] = nil
            if laneFocus[track.lane] == track.id { laneFocus[track.lane] = nil }
        }
        if let id = activeTrackID, ids.contains(id) { activeTrackID = nil }
        if let note = selectedNotes, ids.contains(note.trackID) { selectedNotes = nil }
        let lanesLeft = Set(tracks.map(\.lane))
        notesShown.formIntersection(lanesLeft)
        if let lane = activeLane, !lanesLeft.contains(lane) { activeLane = nil }

        var stuck: [String] = []
        for url in Set(doomed.filter { !$0.isPlaceholder }.map(\.url))
        where !isInUse(url) && FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            } catch {
                stuck.append(url.lastPathComponent)
            }
        }
        if !stuck.isEmpty {
            notice = .warning("Can't move \(stuck.joined(separator: ", ")) to the Trash, so it is still in the session folder.")
        }
        refreshTimeline()
        save()
    }

    /// Whether any clip, what was last copied, or a step that Undo or Redo
    /// could return to, still plays from this file.
    private func isInUse(_ url: URL) -> Bool {
        tracks.contains { !$0.isPlaceholder && $0.url.path == url.path }
            || (clipboard?.items.contains { $0.content.url.path == url.path } ?? false)
            || undoStack.contains { $0.clips.contains { !$0.isPlaceholder && $0.url.path == url.path } }
            || redoStack.contains { $0.clips.contains { !$0.isPlaceholder && $0.url.path == url.path } }
    }

    /// Replaces what is held for pasting. A cut clip's audio file is kept
    /// only for as long as it can still be pasted.
    private func setClipboard(_ content: Clipboard?) {
        let old = clipboard
        clipboard = content
        for url in Set((old?.items ?? []).map(\.content.url))
        where !isInUse(url) && FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    func importAudio() {
        guard phase == .idle || phase == .playing else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = true
        panel.message = "Choose audio files to add as tracks"
        panel.prompt = "Import"
        guard panel.runModal() == .OK else { return }

        checkpoint("Import")
        for source in panel.urls {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let copy = uniqueURL(named: source.lastPathComponent)
                try FileManager.default.copyItem(at: source, to: copy)
                do {
                    _ = try AVAudioFile(forReading: copy)
                } catch {
                    try? FileManager.default.removeItem(at: copy)
                    throw error
                }
                let track = Track(url: copy, name: source.deletingPathExtension().lastPathComponent, offset: live.position)
                adopt(track)
            } catch {
                notice = .warning("Can't import \(source.lastPathComponent): \(error.localizedDescription)")
            }
        }
        refreshTimeline()
        save()
    }

    /// Adds a finished clip to the session and loads its length and waveform.
    private func adopt(_ track: Track) {
        track.onChange = { [weak self] in self?.trackChanged() }
        if !track.isPart, let file = try? AVAudioFile(forReading: track.url) {
            track.duration = Double(file.length) / file.fileFormat.sampleRate
        }
        tracks.append(track)
        loadWaveform(track)
    }

    /// Reads a clip's waveform from its file, in the background.
    private func loadWaveform(_ track: Track) {
        let url = track.url
        let start = track.sourceStart
        let part = track.isPart
        let duration = track.duration
        Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) {
                try? Waveform.load(url, from: start, length: part ? duration : nil)
            }.value
            // The clip may have been split or re-recorded while its file was being read.
            guard let loaded, track.url == url, track.sourceStart == start, track.isPart == part,
                  !part || track.duration == duration else { return }
            track.peaks = loaded.peaks
            if !part || loaded.duration < duration { track.duration = loaded.duration }
            self?.refreshTimeline()
        }
    }

    func exportMix() {
        guard phase == .idle || phase == .playing, !isExporting else { return }
        let audible = mix().filter { $0.volume > 0 }
        guard !audible.isEmpty else {
            notice = .info(tracks.isEmpty ? "There are no tracks to export yet." : "Every track is muted, so there is nothing to export.")
            return
        }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.nameFieldStringValue = "\(sessionName) mix.wav"
        panel.message = "Export all audible tracks as one WAV file"
        panel.prompt = "Export"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        isExporting = true
        let master = masterGain
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try Mixing.export(audible, to: url, master: master) }
            }.value
            guard let self else { return }
            self.isExporting = false
            switch result {
            case .success(let peak) where peak > 1:
                self.notice = .warning("Exported \(url.lastPathComponent), but the mix clipped. Lower some track volumes and export again.")
            case .success:
                self.notice = .info("Exported \(url.lastPathComponent).")
            case .failure(let error):
                self.notice = .warning("The export failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Notes

    /// Where notes are sent: the input of the device chosen under "Notes from".
    private var midiDestination: MIDIEndpointRef? { midi.destination(matching: midiSourceID) }

    func refreshMIDI() {
        midiSources = midi.sources()
        if let id = midiSourceID, !midiSources.contains(where: { $0.id == id }) { setMIDISource(nil) }

        // Follow the synth unless the user has switched notes off.
        if midiSourceID == nil, !midiTurnedOff {
            let hints = ["fm-1", "fm1", "vave", "sinco"]
            let synth = midiSources.first { source in hints.contains { source.name.lowercased().contains($0) } }
            if let pick = synth ?? (midiSources.count == 1 ? midiSources[0] : nil) { setMIDISource(pick.id) }
        }
    }

    func chooseMIDISource(_ id: MIDIUniqueID?) {
        midiTurnedOff = id == nil
        setMIDISource(id)
    }

    private func setMIDISource(_ id: MIDIUniqueID?) {
        midiSourceID = id
        midi.connect(id)
    }

    private func received(_ events: [RawMIDIEvent]) {
        if let noteOn = events.last(where: { $0.status & 0xF0 == 0x90 && $0.data2 > 0 }) {
            live.lastNote = Note.name(of: Int(noteOn.data1))
            live.midiActive = true
            activityWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.live.midiActive = false }
            }
            activityWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
        if phase == .recording { captured.append(contentsOf: events) }
    }

    /// Turns the messages received so far into notes on the track, timed
    /// against the first sample of its audio.
    private func absorbNotes(into track: Track, firstHost: UInt64) {
        guard !captured.isEmpty else { return }
        var notes = track.notes
        for event in captured {
            let time = event.host >= firstHost
                ? AVAudioTime.seconds(forHostTime: event.host - firstHost)
                : -AVAudioTime.seconds(forHostTime: firstHost - event.host)
            let channel = Int(event.status & 0x0F)
            let key = channel * 128 + Int(event.data1)

            switch event.status & 0xF0 {
            case 0x90 where event.data2 > 0:
                release(key, at: time, in: &notes)
                let note = Note(pitch: Int(event.data1), velocity: Int(event.data2),
                                start: max(0, time), duration: 0.01, channel: channel)
                notes.append(note)
                heldNotes[key] = note.id
            case 0x80, 0x90:  // a note-on with velocity 0 also means "released"
                release(key, at: time, in: &notes)
            case 0xA0...0xE0:
                track.controls.append(ControlEvent(time: max(0, time), status: event.status,
                                                   data1: event.data1, data2: event.data2))
            default:
                break
            }
        }
        captured = []
        if notes != track.notes { track.notes = notes }
    }

    private func release(_ key: Int, at time: TimeInterval, in notes: inout [Note]) {
        guard let id = heldNotes.removeValue(forKey: key),
              let index = notes.lastIndex(where: { $0.id == id }) else { return }
        if time <= 0 {
            notes.remove(at: index)  // played and let go before the recording began
        } else {
            notes[index].duration = max(0.01, time - notes[index].start)
        }
    }

    /// Keys still held down grow with the recording so they show while playing.
    private func stretchHeldNotes(in track: Track, to seconds: TimeInterval) {
        guard !heldNotes.isEmpty else { return }
        var notes = track.notes
        for id in heldNotes.values {
            if let index = notes.lastIndex(where: { $0.id == id }) {
                notes[index].duration = max(0.01, seconds - notes[index].start)
            }
        }
        if notes != track.notes { track.notes = notes }
    }

    private func finishNotes(in track: Track, length: TimeInterval) {
        stretchHeldNotes(in: track, to: length)
        let kept = track.notes.filter { $0.start < length }.sorted { $0.start < $1.start }
        if kept != track.notes { track.notes = kept }
    }

    /// The keys a piano roll should show: the notes' span with room to move
    /// them, and never less than two octaves.
    static func keyRange(for notes: [Note]) -> ClosedRange<Int> {
        guard let lowest = notes.map(\.pitch).min(), let highest = notes.map(\.pitch).max() else { return 48...72 }
        var low = lowest - 4
        var high = highest + 4
        if high - low < 24 {
            let extra = 24 - (high - low)
            low -= extra / 2
            high += extra - extra / 2
        }
        low = max(0, low)
        high = min(127, high)
        return low...high
    }

    func keyRange(for track: Track) -> ClosedRange<Int> {
        rollRanges[track.id] ?? Self.keyRange(for: track.notes)
    }

    /// The clip whose notes a row's piano roll shows: the one last clicked,
    /// or until then the first that has notes.
    func rollTrack(in lane: Lane) -> Track? {
        if let id = laneFocus[lane.id], let track = lane.tracks.first(where: { $0.id == id }) { return track }
        return lane.tracks.first { !$0.notes.isEmpty } ?? lane.tracks.first
    }

    func toggleNotes(_ lane: Lane) {
        if notesShown.contains(lane.id) {
            notesShown.remove(lane.id)
            if let selected = selectedNotes, lane.tracks.contains(where: { $0.id == selected.trackID }) {
                selectedNotes = nil
            }
        } else {
            guard let track = rollTrack(in: lane) else { return }  // an empty row has no notes to show
            rollRanges[track.id] = Self.keyRange(for: track.notes)
            notesShown.insert(lane.id)
        }
    }

    // MARK: Grid

    /// Seconds between grid lines, or nil when the grid is off.
    var gridSeconds: TimeInterval? {
        grid.stepsPerBeat.map { 60 / tempo / Double($0) }
    }

    /// Moves a time within a track onto the grid. The grid is measured from
    /// the start of the timeline, not the start of the track, so tracks that
    /// begin at different places still line up with each other.
    ///
    /// - Parameters:
    ///   - free: leave the time where it is (the Command key while dragging).
    ///   - down: snap to the grid line before the time, not the nearest one.
    func snap(_ time: TimeInterval, in track: Track, free: Bool = false, down: Bool = false) -> TimeInterval {
        guard !free, let step = gridSeconds else { return max(0, time) }
        let lines = (track.offset + time) / step
        var snapped = (down ? lines.rounded(.down) : lines.rounded()) * step - track.offset
        // A grid line before the track's own start isn't reachable: use the first one inside it.
        if snapped < 0 { snapped += step * (-snapped / step).rounded(.up) }
        return max(0, snapped)
    }

    /// Moves the start of every note in the track to its nearest grid line.
    /// Lengths are kept.
    func quantize(_ track: Track) {
        guard phase == .idle, gridSeconds != nil, !track.notes.isEmpty else { return }
        var notes = track.notes
        for index in notes.indices {
            notes[index].start = snap(notes[index].start, in: track)
        }
        guard notes != track.notes else { return }
        checkpoint("Quantize")
        track.notes = notes
        notesEdited(track)
    }

    /// Call after notes have been changed by hand: the audio no longer matches them.
    func notesEdited(_ track: Track) {
        track.notesStale = true
        rollRanges[track.id] = Self.keyRange(for: track.notes)
        scheduleSave()
    }

    func updateNote(_ id: UUID, in track: Track, _ change: (inout Note) -> Void) {
        guard let index = track.notes.firstIndex(where: { $0.id == id }) else { return }
        var note = track.notes[index]
        change(&note)
        if note != track.notes[index] { track.notes[index] = note }
    }

    /// Adds a note in the grid cell that was clicked, one cell long.
    func addNote(to track: Track, pitch: Int, at start: TimeInterval, free: Bool = false) {
        guard phase == .idle, !track.isRecording else { return }
        checkpoint("Add Note")
        let length = free ? 0.25 : (gridSeconds ?? 0.25)
        let note = Note(pitch: pitch, velocity: 90, start: snap(start, in: track, free: free, down: true),
                        duration: length)
        track.notes.append(note)
        selectNotes([note.id], in: track)
        audition(note)
        notesEdited(track)
    }

    func deleteSelectedNotes() {
        guard phase == .idle, let selection = selectedNotes,
              let track = tracks.first(where: { $0.id == selection.trackID }) else { return }
        checkpoint(selection.noteIDs.count == 1 ? "Delete Note" : "Delete Notes")
        track.notes.removeAll { selection.noteIDs.contains($0.id) }
        selectedNotes = nil
        notesEdited(track)
    }

    /// Makes these the selected notes. Selecting notes drops any highlight
    /// on a clip, so the Delete key only ever has one thing to remove.
    func selectNotes(_ ids: Set<UUID>, in track: Track) {
        let wanted = ids.isEmpty ? nil : NoteSelection(trackID: track.id, noteIDs: ids)
        if wanted != selectedNotes { selectedNotes = wanted }
        if wanted != nil, selection != nil { selection = nil }
    }

    /// Changes several notes of a clip in one go.
    func updateNotes(_ ids: Set<UUID>, in track: Track, _ change: (inout Note) -> Void) {
        var notes = track.notes
        for index in notes.indices where ids.contains(notes[index].id) { change(&notes[index]) }
        if notes != track.notes { track.notes = notes }
    }

    /// Plays one note on the synth for a moment, so an edit can be heard.
    func audition(_ note: Note) {
        guard phase == .idle, let destination = midiDestination else { return }
        let channel = UInt8(note.channel & 0x0F)
        let pitch = UInt8(min(127, max(0, note.pitch)))
        let off = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.25)
        midi.send([
            RawMIDIEvent(host: 0, status: 0x90 | channel, data1: pitch, data2: UInt8(min(127, max(1, note.velocity)))),
            RawMIDIEvent(host: off, status: 0x80 | channel, data1: pitch, data2: 0),
        ], to: destination)
    }

    // MARK: Editing clips

    /// The rows of the timeline from top to bottom, each with its clips.
    var lanes: [Lane] {
        var order: [UUID] = []
        var members: [UUID: [Track]] = [:]
        for track in tracks {
            if members[track.lane] == nil { order.append(track.lane) }
            members[track.lane, default: []].append(track)
        }
        return order.map { id in
            let all = members[id] ?? []
            return Lane(id: id, tracks: all.filter { !$0.isPlaceholder }, all: all)
        }
    }

    private func track(_ id: UUID?) -> Track? {
        guard let id else { return nil }
        return tracks.first { $0.id == id }
    }

    private var canEdit: Bool { phase == .idle || phase == .playing }

    /// Stops playback so an edit can go ahead. False while recording.
    private func readyToEdit() -> Bool {
        if phase == .playing { stopPlayback() }
        return phase == .idle
    }

    /// The stretches of clips that lie inside the highlight, each given in
    /// seconds from its own clip's start. Rows from the top down, and
    /// clips in time order within a row.
    private var highlighted: [(track: Track, start: TimeInterval, end: TimeInterval)] {
        guard let selection else { return [] }
        var found: [(track: Track, start: TimeInterval, end: TimeInterval)] = []
        for lane in selection.lanes {
            let clips = tracks.filter { $0.lane == lane && !$0.isPlaceholder && !$0.isRecording }
            for track in clips.sorted(by: { $0.offset < $1.offset }) {
                let start = max(0, selection.start - track.offset)
                let end = min(track.duration, selection.end - track.offset)
                if end - start >= 0.01 { found.append((track, start, end)) }
            }
        }
        return found
    }

    /// What cut and copy act on: the highlighted stretches, or failing that
    /// the whole of the clip that was last clicked.
    private var editTargets: [(track: Track, start: TimeInterval, end: TimeInterval)] {
        if selection != nil { return highlighted }
        if let track = track(activeTrackID), !track.isRecording, !track.isPlaceholder {
            return [(track, 0, track.duration)]
        }
        return []
    }

    var canCopy: Bool { canEdit && !editTargets.isEmpty }
    var canPaste: Bool { canEdit && clipboard != nil }
    var canSplit: Bool { canEdit && tracks.contains { !$0.isRecording && !$0.isPlaceholder } }

    /// Whether a row has something to split: a highlight, or a clip under the playhead.
    func canSplit(inLane lane: UUID) -> Bool {
        guard canEdit else { return false }
        if selection != nil { return highlighted.contains { $0.track.lane == lane } }
        return tracks.contains { $0.lane == lane && crosses($0, live.position) }
    }

    /// Whether a point on the timeline is inside a clip, clear of its ends.
    private func crosses(_ track: Track, _ position: TimeInterval) -> Bool {
        !track.isRecording && !track.isPlaceholder && position >= track.offset + 0.01 && position <= track.end - 0.01
    }
    var canSelectAll: Bool { canEdit && (track(activeTrackID) != nil || selectedNotes != nil) }
    /// Whether the Delete key has something to remove: a note, or a stretch of a clip.
    var canDelete: Bool { (phase == .idle && selectedNotes != nil) || (canEdit && !highlighted.isEmpty) }
    var canJoin: Bool { canEdit && track(activeTrackID).flatMap(joinable) != nil }
    var canUndo: Bool { canEdit && undoName != nil }
    var canRedo: Bool { canEdit && redoName != nil }

    private func activate(_ track: Track) {
        activeLane = track.lane
        activeTrackID = track.id
        focus(track)
    }

    /// Points the row's piano roll at this clip.
    private func focus(_ track: Track) {
        guard laneFocus[track.lane] != track.id else { return }
        laneFocus[track.lane] = track.id
        rollRanges[track.id] = Self.keyRange(for: track.notes)
        // A note selected in another clip of the row is now out of sight.
        if let selected = selectedNotes, selected.trackID != track.id,
           self.track(selected.trackID)?.lane == track.lane {
            selectedNotes = nil
        }
    }

    /// A click on a row: moves the playhead there, and makes the row, and
    /// the clip under the pointer if there is one, what the next edit acts on.
    func click(lane: UUID, track: Track?, at time: TimeInterval) {
        guard canEdit else { return }
        pick(lane: lane, track: track)
        seek(to: time)
    }

    /// Makes a row, and a clip on it if one is given, what the next edit
    /// acts on, without moving the playhead. This is what a right-click does.
    func pick(lane: UUID, track: Track?) {
        guard canEdit else { return }
        activeLane = lane
        activeTrackID = track?.id
        if let track { focus(track) }
        if selection != nil { selection = nil }
        if selectedNotes != nil { selectedNotes = nil }
    }

    /// Highlights a stretch of a clip, given in seconds from the clip's start.
    func select(_ track: Track, from one: TimeInterval, to other: TimeInterval) {
        guard canEdit, !track.isRecording else { return }
        let start = max(0, min(one, other))
        let end = min(track.duration, max(one, other))
        highlight(lanes: [track.lane], from: track.offset + start, to: track.offset + end, anchor: track)
    }

    /// Highlights a box: a stretch of the timeline, across every row from
    /// `first` to `last`. `anchor` is the clip the drag began on, if any.
    func selectBox(from first: UUID, to last: UUID, start one: TimeInterval, end other: TimeInterval,
                   anchor: Track?) {
        guard canEdit else { return }
        let order = lanes.map(\.id)
        guard let a = order.firstIndex(of: first), let b = order.firstIndex(of: last) else { return }
        highlight(lanes: Array(order[min(a, b)...max(a, b)]), from: min(one, other), to: max(one, other),
                  anchor: anchor)
    }

    private func highlight(lanes: [UUID], from start: TimeInterval, to end: TimeInterval, anchor: Track?) {
        let start = max(0, start)
        if let top = lanes.first, activeLane != top { activeLane = top }
        // A box on one row keeps the clip it began on picked, so the piano roll follows it.
        let picked = lanes.count == 1 ? anchor : nil
        if activeTrackID != picked?.id { activeTrackID = picked?.id }
        if let picked { focus(picked) }
        if selectedNotes != nil { selectedNotes = nil }
        let range = end - start >= 0.01 ? RangeSelection(lanes: lanes, start: start, end: end) : nil
        if range != selection { selection = range }
    }

    /// Call when a highlighting drag ends: the playhead goes to where the highlight starts.
    func finishSelecting() {
        guard phase == .idle, let selection else { return }
        live.position = selection.start
    }

    /// Selects every note of the clip whose notes are being worked on, or
    /// failing that highlights the whole of the clip that was last clicked.
    func selectAll() {
        if let notes = selectedNotes, let track = track(notes.trackID) {
            selectNotes(Set(track.notes.map(\.id)), in: track)
        } else if let track = track(activeTrackID) {
            selectWhole(track)
        }
    }

    /// Highlights the whole of a clip. This is what a double-click does.
    func selectWhole(_ track: Track) {
        guard canEdit, !track.isRecording else { return }
        pick(lane: track.lane, track: track)
        if selectedNotes != nil { selectedNotes = nil }
        selection = RangeSelection(lanes: [track.lane], start: track.offset, end: track.end)
    }

    /// How far a clip can be dragged before it runs into its neighbours on the same row.
    func moveLimits(for track: Track) -> ClosedRange<TimeInterval> {
        let others = tracks.filter { $0.lane == track.lane && $0 !== track && !$0.isPlaceholder }
        let lower = others.filter { $0.end <= track.offset + 0.001 }.map(\.end).max() ?? 0
        let upper = others.filter { $0.offset >= track.end - 0.001 }.map { $0.offset - track.duration }.min()
        return lower...max(lower, upper ?? .greatestFiniteMagnitude)
    }

    /// What a stretch of a clip is made of: the same audio file, and the
    /// notes that start within the stretch, timed from its start. A note
    /// still sounding at the end of the stretch is cut short there.
    private func content(of track: Track, from start: TimeInterval, to end: TimeInterval) -> ClipContent {
        // The last stretch of a clip also takes any notes placed after its audio ends.
        let noteEnd = end >= track.duration - 0.001 ? TimeInterval.infinity : end
        let notes: [Note] = track.notes.compactMap { note in
            guard note.start >= start, note.start < noteEnd else { return nil }
            var copy = note
            copy.start = note.start - start
            copy.duration = max(0.01, min(note.duration, noteEnd - note.start))
            return copy
        }
        let controls: [ControlEvent] = track.controls.compactMap { control in
            guard control.time >= start, control.time < noteEnd else { return nil }
            var copy = control
            copy.time = control.time - start
            return copy
        }
        let firstPeak = min(track.peaks.count, Int(start * Waveform.peaksPerSecond))
        let lastPeak = min(track.peaks.count, max(firstPeak, Int((end * Waveform.peaksPerSecond).rounded(.up))))
        return ClipContent(url: track.url, sourceStart: track.sourceStart + start, duration: end - start,
                           name: track.name, gain: track.gain, notes: notes, controls: controls,
                           notesStale: track.notesStale, peaks: Array(track.peaks[firstPeak..<lastPeak]),
                           clipGain: track.clipGain,
                           fadeIn: start <= 0.001 ? min(track.fadeIn, end - start) : 0,
                           fadeOut: end >= track.duration - 0.001 ? min(track.fadeOut, end - start) : 0)
    }

    /// A new clip made from `content`. On an existing row it takes that row's name and mix settings.
    private func makeClip(_ content: ClipContent, offset: TimeInterval, beside neighbour: Track?,
                          name: String? = nil) -> Track {
        let clip = Track(lane: neighbour?.lane, url: content.url, name: neighbour?.name ?? name ?? content.name,
                         offset: offset, gain: neighbour?.gain ?? content.gain,
                         muted: neighbour?.muted ?? false, soloed: neighbour?.soloed ?? false,
                         color: neighbour?.color)
        clip.sourceStart = content.sourceStart
        clip.isPart = true
        clip.duration = content.duration
        clip.peaks = content.peaks
        clip.notes = content.notes.map { note in
            var copy = note
            copy.id = UUID()
            return copy
        }
        clip.controls = content.controls
        clip.notesStale = content.notesStale
        clip.pan = neighbour?.pan ?? 0
        clip.clipGain = content.clipGain
        clip.fadeIn = content.fadeIn
        clip.fadeOut = content.fadeOut
        clip.onChange = { [weak self] in self?.trackChanged() }
        return clip
    }

    /// Cuts a clip in two at `time`, in seconds from its start, and returns
    /// the later piece. Nil if that point is at, or outside, the clip's ends.
    @discardableResult
    private func divide(_ track: Track, at time: TimeInterval) -> Track? {
        guard time >= 0.01, time <= track.duration - 0.01,
              let index = tracks.firstIndex(where: { $0 === track }) else { return nil }
        let later = makeClip(content(of: track, from: time, to: track.duration),
                             offset: track.offset + time, beside: track)
        let kept = content(of: track, from: 0, to: time)
        track.notes = kept.notes
        track.controls = kept.controls
        track.peaks = kept.peaks
        track.duration = time
        track.isPart = true
        // The fade-out goes with the later piece, which now has the end.
        track.fadeOut = 0
        track.fadeIn = min(track.fadeIn, time)
        tracks.insert(later, at: index + 1)
        loadWaveform(track)
        loadWaveform(later)
        return later
    }

    /// Splits a clip in two at the playhead, or every highlighted clip at
    /// both ends of the highlight. Given a row, only that row's clips are split.
    func split(inLane lane: UUID? = nil) {
        guard readyToEdit() else { return }
        checkpoint("Split")
        if let selection {
            var changed = false
            var first: Track?
            for target in highlighted where lane == nil || target.track.lane == lane {
                let tail = divide(target.track, at: target.end)
                let middle = divide(target.track, at: target.start)
                if tail != nil || middle != nil { changed = true }
                if first == nil { first = middle ?? target.track }
            }
            guard changed else { return }  // nothing but whole clips was highlighted
            // The highlight stays where it is, now over whole pieces.
            if selection.lanes.count == 1, let first {
                activeTrackID = first.id
                focus(first)
            }
        } else {
            let position = live.position
            let crossed = tracks.filter { (lane == nil || $0.lane == lane) && crosses($0, position) }
            var target = crossed.first { $0.id == activeTrackID }
            if target == nil, crossed.count == 1 { target = crossed[0] }
            guard let target, let later = divide(target, at: position - target.offset) else {
                notice = .info(crossed.count > 1
                    ? "More than one track is under the playhead. Click the one to split, then split again."
                    : "Click a track at the point where it should be split, then split again.")
                return
            }
            activate(later)
        }
        notice = nil
        refreshTimeline()
        save()
    }

    /// What would be copied now: the highlighted stretches, with where each
    /// sits relative to the first of them.
    private func clipping() -> Clipboard? {
        let targets = editTargets
        guard let origin = targets.map({ $0.track.offset + $0.start }).min() else { return nil }
        // Rows are counted from the first one that has anything in it.
        let rows = selection?.lanes ?? [targets[0].track.lane]
        let top = targets.compactMap { rows.firstIndex(of: $0.track.lane) }.min() ?? 0
        return Clipboard(items: targets.map {
            Clipboard.Item(content: content(of: $0.track, from: $0.start, to: $0.end),
                           delay: $0.track.offset + $0.start - origin,
                           row: (rows.firstIndex(of: $0.track.lane) ?? top) - top)
        })
    }

    func copy() {
        guard canEdit, let copied = clipping() else { return }
        setClipboard(copied)
    }

    func cut() {
        let targets = editTargets
        guard readyToEdit(), let copied = clipping() else { return }
        checkpoint("Cut")
        setClipboard(copied)
        selection = nil
        for target in targets { remove(target.track, from: target.start, to: target.end) }
    }

    /// The Delete key: removes the selected note, or else the highlighted stretch of a clip.
    func deleteSelection() {
        if selectedNotes != nil {
            deleteSelectedNotes()
            return
        }
        deleteHighlight()
    }

    /// Removes whatever the highlight covers, leaving a gap.
    func deleteHighlight() {
        let targets = highlighted
        guard readyToEdit(), !targets.isEmpty else { return }
        checkpoint("Delete")
        selection = nil
        for target in targets { remove(target.track, from: target.start, to: target.end) }
    }

    /// Takes a stretch out of a clip, leaving a gap. What was before and
    /// after it stay where they are, as separate clips.
    private func remove(_ track: Track, from start: TimeInterval, to end: TimeInterval) {
        divide(track, at: end)
        let doomed = divide(track, at: start) ?? track
        discard([doomed])
    }

    /// Copies whatever the highlight covers onto new rows, one for each row
    /// it came from, at the same place in time. The originals are left as they are.
    func newTrackFromHighlight() {
        let targets = highlighted
        guard readyToEdit(), !targets.isEmpty else { return }
        checkpoint("New Track")
        var rows: [UUID: Track] = [:]   // the row a stretch came from, and the first clip of its new row
        var made: [Track] = []
        for target in targets {
            let clip = makeClip(content(of: target.track, from: target.start, to: target.end),
                                offset: target.track.offset + target.start, beside: rows[target.track.lane],
                                name: "\(target.track.name) copy")
            if rows[target.track.lane] == nil { rows[target.track.lane] = clip }
            tracks.append(clip)
            loadWaveform(clip)
            made.append(clip)
        }
        selection = nil
        activate(made[0])
        notice = nil
        refreshTimeline()
        save()
    }

    /// Puts what was copied at the playhead. The copied rows go onto the row
    /// that was last clicked and the rows below it; a row with no room there
    /// goes onto a new row at the bottom.
    func paste() {
        guard readyToEdit(), let clipboard else { return }
        guard clipboard.items.allSatisfy({ FileManager.default.fileExists(atPath: $0.content.url.path) }) else {
            notice = .warning("The audio that was copied is no longer in the session folder, so it can't be pasted.")
            self.clipboard = nil
            return
        }
        notice = nil
        checkpoint("Paste")
        let position = live.position
        let order = lanes.map(\.id)
        let anchor = activeLane.flatMap { order.firstIndex(of: $0) }

        var homes: [Int: Track] = [:]   // a copied row, and something on the row it's pasted onto
        var crowded = false
        if let anchor {
            for row in 0..<clipboard.rows where anchor + row < order.count {
                let items = clipboard.items.filter { $0.row == row }
                guard !items.isEmpty else { continue }
                let members = tracks.filter { $0.lane == order[anchor + row] }
                let free = items.allSatisfy { item in
                    let start = position + item.delay
                    let end = start + item.content.duration
                    return members.allSatisfy {
                        $0.isPlaceholder || $0.end <= start + 0.001 || $0.offset >= end - 0.001
                    }
                }
                if free { homes[row] = members.first } else { crowded = true }
            }
        }
        if crowded {
            notice = .info(clipboard.rows == 1
                ? "That track already has audio at the playhead, so the copy went on a new track."
                : "Some tracks already have audio at the playhead, so those copies went on new tracks.")
        }

        var pasted: [Track] = []
        for item in clipboard.items.sorted(by: { ($0.row, $0.delay) < ($1.row, $1.delay) }) {
            let clip = makeClip(item.content, offset: position + item.delay, beside: homes[item.row],
                                name: "\(item.content.name) copy")
            if homes[item.row] == nil { homes[item.row] = clip }
            tracks.append(clip)
            loadWaveform(clip)
            pasted.append(clip)
        }
        guard let first = pasted.first else { return }
        selection = nil
        activate(first)   // pasting again goes onto the same rows
        live.position = position + clipboard.duration  // and continues from here
        refreshTimeline()
        save()
    }

    // MARK: Mixing

    /// Reads how loud the mix and each row have just been, for the meters.
    /// A meter jumps up at once and falls back gradually.
    private func updateMeters() {
        let heard = playback.meters.take()
        func settle(_ old: Float, _ new: Float) -> Float {
            let level = max(new, old * 0.9)
            return level < 0.001 ? 0 : level
        }
        let left = settle(meters.left, heard.master.left)
        let right = settle(meters.right, heard.master.right)
        if left != meters.left { meters.left = left }
        if right != meters.right { meters.right = right }
        if heard.master.left > 1 || heard.master.right > 1, !meters.clipped { meters.clipped = true }

        // A row is as loud as its loudest clip, after its volume.
        var lanes: [UUID: Float] = [:]
        for track in tracks {
            guard let peak = heard.clips[track.id] else { continue }
            lanes[track.lane] = max(lanes[track.lane] ?? 0, peak * volume(of: track))
        }
        for (lane, old) in meters.lanes { lanes[lane] = settle(old, lanes[lane] ?? 0) }
        lanes = lanes.filter { $0.value > 0 }
        if lanes != meters.lanes { meters.lanes = lanes }
    }

    private func clearMeters() {
        _ = playback.meters.take()
        if meters.left != 0 { meters.left = 0 }
        if meters.right != 0 { meters.right = 0 }
        if !meters.lanes.isEmpty { meters.lanes = [:] }
    }

    /// Sets how long a clip takes to fade in or out, within what the clip has room for.
    func setFade(_ track: Track, fadeIn: TimeInterval? = nil, fadeOut: TimeInterval? = nil) {
        if let fadeIn { track.fadeIn = max(0, min(fadeIn, track.duration - track.fadeOut)) }
        if let fadeOut { track.fadeOut = max(0, min(fadeOut, track.duration - track.fadeIn)) }
    }

    /// The clips whose own level the gain commands change: every clip the
    /// highlight touches, or failing that the clip that was last clicked.
    private var gainTargets: [Track] {
        if selection != nil {
            var seen = Set<UUID>()
            return highlighted.map(\.track).filter { seen.insert($0.id).inserted }
        }
        if let track = track(activeTrackID), !track.isRecording, !track.isPlaceholder { return [track] }
        return []
    }

    var canChangeClipGain: Bool { canEdit && !gainTargets.isEmpty }

    /// Makes clips louder or quieter by a number of decibels, on top of their row's volume.
    func changeClipGain(byDecibels change: Float) {
        let targets = gainTargets
        guard canEdit, !targets.isEmpty else { return }
        checkpoint("Change Clip Gain")
        for track in targets { track.clipGain = min(8, max(0.1, track.clipGain * pow(10, change / 20))) }
    }

    func resetClipGain() {
        let targets = gainTargets.filter { $0.clipGain != 1 }
        guard canEdit, !targets.isEmpty else { return }
        checkpoint("Reset Clip Gain")
        for track in targets { track.clipGain = 1 }
    }

    /// Sets each clip's own level so that its loudest moment sits 1 dB below full.
    func normalize() {
        let targets = gainTargets
        guard canEdit, !targets.isEmpty else { return }
        let loud = targets.filter { ($0.peaks.max() ?? 0) > 0.0001 }
        guard !loud.isEmpty else {
            notice = .info("There is nothing but silence there to normalize.")
            return
        }
        checkpoint("Normalize")
        let target = Float(pow(10, -1.0 / 20))
        for track in loud { track.clipGain = min(8, max(0.1, target / (track.peaks.max() ?? 1))) }
        notice = nil
    }

    /// The clip that was last clicked and the one that follows it with no gap, if there is one.
    private var crossfadePair: (first: Track, second: Track)? {
        guard let first = track(activeTrackID), !first.isRecording, !first.isPlaceholder else { return nil }
        let second = tracks.first {
            $0.lane == first.lane && $0 !== first && !$0.isPlaceholder && !$0.isRecording
                && abs($0.offset - first.end) < 0.01
        }
        return second.map { (first, $0) }
    }

    var canCrossfade: Bool { canEdit && crossfadePair != nil }

    /// Crossfades the clip that was last clicked into the one after it. Each
    /// is extended a little way over the other, where its recording has the
    /// audio to spare, and they fade across the overlap.
    func crossfade() {
        guard readyToEdit(), let (first, second) = crossfadePair else { return }
        guard !follows(first, second) else {
            notice = .info("Those two clips are one unbroken stretch of the same recording, so there is nothing to crossfade.")
            return
        }
        var spareAfter = 0.0
        if let file = try? AVAudioFile(forReading: first.url) {
            spareAfter = Double(file.length) / file.processingFormat.sampleRate - (first.sourceStart + first.duration)
        }
        let later = min(0.05, max(0, spareAfter))
        let earlier = min(0.05, max(0, second.sourceStart))
        let overlap = later + earlier
        guard overlap >= 0.005 else {
            notice = .info("Neither clip has any audio beyond the cut to fade across. Fade each end instead, by dragging the dot at a clip's top corner.")
            return
        }
        checkpoint("Crossfade")
        first.duration += later
        first.isPart = true
        // Pulling the second clip's start back means its notes begin that much later within it.
        second.notes = second.notes.map { note in
            var moved = note
            moved.start += earlier
            return moved
        }
        second.controls = second.controls.map { control in
            var moved = control
            moved.time += earlier
            return moved
        }
        second.sourceStart -= earlier
        second.isPart = true
        second.duration += earlier
        second.offset -= earlier
        first.fadeOut = min(overlap, first.duration - first.fadeIn)
        second.fadeIn = min(overlap, second.duration - second.fadeOut)
        loadWaveform(first)
        loadWaveform(second)
        notice = nil
        refreshTimeline()
        save()
    }

    // MARK: Joining and trimming clips

    /// The pair a clip can be joined into: with the clip after it on its
    /// row, or failing that the one before. Two clips join when they are
    /// consecutive stretches of the same recording and sit end to end,
    /// which is how a split leaves them.
    private func joinable(_ track: Track) -> (first: Track, second: Track)? {
        if let next = tracks.first(where: { follows(track, $0) }) { return (track, next) }
        if let previous = tracks.first(where: { follows($0, track) }) { return (previous, track) }
        return nil
    }

    /// Joins the clip that was last clicked to its neighbour, undoing a split.
    func join() {
        guard readyToEdit(), let picked = track(activeTrackID), let (first, second) = joinable(picked) else { return }
        checkpoint("Join Clips")
        let shift = first.duration
        first.notes += second.notes.map { note in
            var moved = note
            moved.start += shift
            return moved
        }
        first.controls += second.controls.map { control in
            var moved = control
            moved.time += shift
            return moved
        }
        first.notesStale = first.notesStale || second.notesStale
        first.fadeOut = second.fadeOut
        first.peaks += second.peaks
        first.duration = second.sourceStart + second.duration - first.sourceStart
        first.isPart = true
        discard([second])
        activate(first)
        rollRanges[first.id] = Self.keyRange(for: first.notes)
        loadWaveform(first)
        notice = nil
    }

    /// Call when a drag on one end of a clip begins.
    func beginTrim(_ track: Track) -> TrimOrigin {
        let others = tracks.filter { $0.lane == track.lane && $0 !== track && !$0.isPlaceholder }
        let before = others.filter { $0.end <= track.offset + 0.001 }.map(\.end).max() ?? 0
        let after = others.filter { $0.offset >= track.end - 0.001 }.map(\.offset).min() ?? .greatestFiniteMagnitude
        // The ends can be pulled out as far as the audio file goes.
        let fileStart = track.offset - track.sourceStart
        var fileEnd = track.end
        if let file = try? AVAudioFile(forReading: track.url) {
            fileEnd = fileStart + Double(file.length) / file.processingFormat.sampleRate
        }
        if selection != nil { selection = nil }
        return TrimOrigin(offset: track.offset, content: content(of: track, from: 0, to: track.duration),
                          earliest: max(0, fileStart, before), latest: max(track.end, min(fileEnd, after)))
    }

    /// Hides or reveals audio at the ends of a clip so that it starts and
    /// ends at these places on the timeline. The audio itself doesn't move.
    /// Worked out from the clip as it was when the drag began, so dragging
    /// an end in and back out loses nothing.
    func trim(_ track: Track, from origin: TrimOrigin, start wantedStart: TimeInterval, end wantedEnd: TimeInterval) {
        let shortest = 0.05
        let originalEnd = origin.offset + origin.content.duration
        let start = min(max(wantedStart, origin.earliest), originalEnd - shortest)
        let end = max(min(wantedEnd, origin.latest), start + shortest)
        let cut = start - origin.offset   // how much is hidden at the front; negative when revealing
        let length = end - start
        // Notes after the end go only when the end has been pulled in.
        let keepLater = end >= originalEnd - 0.001

        let notes: [Note] = origin.content.notes.compactMap { note in
            let begins = note.start - cut
            guard begins >= -0.0005, keepLater || begins < length else { return nil }
            var kept = note
            kept.start = max(0, begins)
            if !keepLater { kept.duration = max(0.01, min(note.duration, length - begins)) }
            return kept
        }
        let controls: [ControlEvent] = origin.content.controls.compactMap { control in
            let time = control.time - cut
            guard time >= -0.0005, keepLater || time < length else { return nil }
            var kept = control
            kept.time = max(0, time)
            return kept
        }
        // The waveform is shifted to match. Revealed audio shows as a flat
        // line until the drag ends and the file is read again.
        let skip = Int((cut * Waveform.peaksPerSecond).rounded())
        var peaks = skip >= 0 ? Array(origin.content.peaks.dropFirst(skip))
                              : [Float](repeating: 0, count: -skip) + origin.content.peaks
        let wanted = Int((length * Waveform.peaksPerSecond).rounded(.up))
        if peaks.count > wanted { peaks.removeLast(peaks.count - wanted) }

        track.sourceStart = origin.content.sourceStart + cut
        track.isPart = true
        if track.notes != notes { track.notes = notes }
        track.controls = controls
        track.peaks = peaks
        if track.duration != length { track.duration = length }
        if track.offset != start { track.offset = start }
        // Fades can't be longer than what is left of the clip.
        if track.fadeIn + track.fadeOut > length {
            let scale = length / (track.fadeIn + track.fadeOut)
            track.fadeIn *= scale
            track.fadeOut *= scale
        }
    }

    /// Call when a drag on one end of a clip ends.
    func finishTrim(_ track: Track) {
        rollRanges[track.id] = Self.keyRange(for: track.notes)
        loadWaveform(track)
        refreshTimeline()
        save()
    }

    // MARK: Tracks as a whole

    /// Renames a row.
    func rename(lane: UUID, to name: String) {
        let members = tracks.filter { $0.lane == lane }
        guard !name.isEmpty, members.contains(where: { $0.name != name }) else { return }
        checkpoint("Rename Track")
        members.forEach { $0.name = name }
    }

    /// Gives a row a colour from `TrackColor.palette`, or nil for the standard one.
    func setColor(_ color: Int?, lane: UUID) {
        let members = tracks.filter { $0.lane == lane }
        guard members.contains(where: { $0.color != color }) else { return }
        checkpoint("Change Colour")
        members.forEach { $0.color = color }
    }

    /// Moves a row to another place in the list, counted from the top.
    func moveLane(_ id: UUID, to index: Int) {
        var order = lanes
        guard readyToEdit(), let from = order.firstIndex(where: { $0.id == id }) else { return }
        let to = min(order.count - 1, max(0, index))
        guard to != from else { return }
        checkpoint("Move Track")
        order.insert(order.remove(at: from), at: to)
        tracks = order.flatMap(\.all)
        save()
    }

    /// Moves a row up (-1) or down (+1) by one place.
    func moveLane(_ id: UUID, by places: Int) {
        guard let from = lanes.firstIndex(where: { $0.id == id }) else { return }
        moveLane(id, to: from + places)
    }

    /// Adds a copy of a row, with all its clips and notes, right below it.
    /// The copies play from the same audio files.
    func duplicateLane(_ id: UUID) {
        var order = lanes
        guard readyToEdit(), let index = order.firstIndex(where: { $0.id == id }) else { return }
        let members = order[index].all.filter { !$0.isRecording }
        guard let first = members.first else { return }
        checkpoint("Duplicate Track")
        let lane = UUID()
        let copies: [Track] = members.map { member in
            let copy = Track(lane: lane, url: member.url, name: "\(first.name) copy", offset: member.offset,
                             gain: member.gain, muted: member.muted, soloed: member.soloed, color: member.color,
                             placeholder: member.isPlaceholder)
            copy.sourceStart = member.sourceStart
            copy.isPart = member.isPart
            copy.duration = member.duration
            copy.peaks = member.peaks
            copy.notes = member.notes.map { note in
                var fresh = note
                fresh.id = UUID()
                return fresh
            }
            copy.controls = member.controls
            copy.notesStale = member.notesStale
            copy.pan = member.pan
            copy.clipGain = member.clipGain
            copy.fadeIn = member.fadeIn
            copy.fadeOut = member.fadeOut
            copy.onChange = { [weak self] in self?.trackChanged() }
            return copy
        }
        order.insert(Lane(id: lane, tracks: copies.filter { !$0.isPlaceholder }, all: copies), at: index + 1)
        tracks = order.flatMap(\.all)
        copies.filter { !$0.isPlaceholder }.forEach(loadWaveform)
        refreshTimeline()
        save()
    }

    // MARK: Splitting by channel

    /// The MIDI channels a row's notes are on, lowest first, counted from 0.
    func channels(inLane lane: UUID) -> [Int] {
        Set(tracks.filter { $0.lane == lane && !$0.isPlaceholder }.flatMap { $0.notes.map(\.channel) }).sorted()
    }

    /// Whether a row's notes came from more than one part of the synth.
    func canSplitByChannel(_ lane: UUID) -> Bool {
        canEdit && !tracks.contains { $0.lane == lane && $0.isRecording } && channels(inLane: lane).count > 1
    }

    /// What a track made from one channel is called. Channel 10 carries the
    /// drums in General MIDI, and on SLOOP.
    static func channelName(_ channel: Int) -> String {
        channel == 9 ? "Drums" : "Ch \(channel + 1)"
    }

    /// Re-records each channel of a row's notes through the synth on its
    /// own, and puts each result on a new row below. A part's row appears
    /// only once its audio is recorded, so every new row plays just that
    /// part. Once every part is done, the original row is muted.
    func splitByChannel(_ laneID: UUID) {
        guard readyToEdit(), canSplitByChannel(laneID) else { return }
        guard let uid = selectedUID else {
            notice = .warning("Choose the synth's audio under Input first.")
            return
        }
        guard let destination = midiDestination else {
            notice = .warning("Choose the synth under “Notes from” first, so the notes have somewhere to go.")
            return
        }
        // The synth plays these notes live, and a synth that is recording
        // keeps them: SLOOP with REC armed records them into its pattern.
        let alert = NSAlert()
        alert.messageText = "Stop the synth's sequencer and recording first"
        alert.informativeText = "Split by Channel plays each channel's notes into the synth and records what it plays. "
            + "If the synth's own sequencer is playing, it ends up in every part. If the synth is recording or armed "
            + "to record (on SLOOP, the REC light is on or blinking), it records these notes into its pattern."
        alert.addButton(withTitle: "Split")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        notice = nil
        withAudioInputAccess {
            guard self.phase == .idle, let parts = self.channelParts(of: laneID) else { return }
            self.checkpoint("Split by Channel")
            self.splitJob = SplitJob(original: laneID, queue: parts, total: parts.count,
                                     uid: uid, destination: destination)
            self.nextSplitPart()
        }
    }

    /// A clip per channel and per clip of the row, each holding only that
    /// channel's notes. They aren't in the session until re-recorded.
    private func channelParts(of laneID: UUID) -> [Track]? {
        let clips = tracks.filter { $0.lane == laneID && !$0.isPlaceholder && !$0.isRecording }
            .sorted { $0.offset < $1.offset }
        let channels = Set(clips.flatMap { $0.notes.map(\.channel) }).sorted()
        guard channels.count > 1, let first = clips.first else { return nil }

        var parts: [Track] = []
        for channel in channels {
            let lane = UUID()
            for clip in clips {
                let notes = clip.notes.filter { $0.channel == channel }
                guard !notes.isEmpty else { continue }  // nothing of this part in that clip
                let part = Track(lane: lane, url: clip.url, name: "\(first.name) \(Self.channelName(channel))",
                                 offset: clip.offset, gain: clip.gain, muted: true, soloed: false,
                                 color: clip.color)
                part.sourceStart = clip.sourceStart
                part.isPart = clip.isPart
                part.duration = clip.duration
                part.notes = notes.map { note in
                    var fresh = note
                    fresh.id = UUID()
                    return fresh
                }
                part.controls = clip.controls.filter { Int($0.status & 0x0F) == channel }
                part.pan = clip.pan
                part.fadeIn = clip.fadeIn
                part.fadeOut = clip.fadeOut
                part.onChange = { [weak self] in self?.trackChanged() }
                parts.append(part)
            }
        }
        return parts
    }

    /// Puts a part that has just been re-recorded into the session: with
    /// the rest of its row if that is there already, otherwise on a new row
    /// below the original and the parts before it.
    private func addSplitPart(_ part: Track) {
        guard var job = splitJob else { return }
        if let index = tracks.lastIndex(where: { $0.lane == part.lane }) {
            tracks.insert(part, at: index + 1)
        } else {
            let above = Set([job.original] + job.added)
            let index = tracks.lastIndex { above.contains($0.lane) }.map { $0 + 1 } ?? tracks.count
            tracks.insert(part, at: index)
            job.added.append(part.lane)
        }
        job.done += 1
        splitJob = job
    }

    /// Re-records the next part, or finishes the split when there are none left.
    private func nextSplitPart() {
        guard var job = splitJob else { return }
        guard let next = job.queue.first else {
            splitJob = nil
            splitProgress = nil
            let added = Set(job.added)
            for track in tracks where track.lane == job.original { track.muted = true }
            for track in tracks where added.contains(track.lane) { track.muted = false }
            let done = "Split into \(job.added.count) tracks, each re-recorded on its own. The original mix is muted."
            notice = job.clipped
                ? .warning("\(done) Some parts clipped: turn the synth's volume down and re-record them.")
                : .info(done)
            return
        }
        job.queue.removeFirst()
        splitJob = job
        splitProgress = "Re-recording \(next.name), part \(job.total - job.queue.count) of \(job.total)… Space cancels"
        beginRender(next, uid: job.uid, destination: job.destination, remember: false)
        if phase != .rendering { stopSplit() }  // it couldn't start
    }

    /// Gives up on the rest of a split. The parts already recorded stay,
    /// muted, and the original keeps playing.
    private func stopSplit() {
        guard let job = splitJob else { return }
        splitJob = nil
        splitProgress = nil
        let summary = job.done == 0
            ? "Split by Channel stopped before any part was recorded, so nothing was added."
            : "Split by Channel stopped after \(job.done) of \(job.total) parts. Those are on new tracks, muted, and the original mix still plays."
        if case .warning(let earlier)? = notice {
            notice = .warning("\(earlier) \(summary)")
        } else {
            notice = .info(summary)
        }
    }

    // MARK: Undo

    private struct Step {
        var name: String
        let clips: [ClipState]
    }
    private var undoStack: [Step] = []
    private var redoStack: [Step] = []

    private func snapshot() -> [ClipState] {
        tracks.filter { !$0.isRecording }.map {
            ClipState(id: $0.id, lane: $0.lane, url: $0.url, sourceStart: $0.sourceStart, isPart: $0.isPart,
                      name: $0.name, offset: $0.offset, gain: $0.gain, color: $0.color, duration: $0.duration,
                      notes: $0.notes, controls: $0.controls, notesStale: $0.notesStale,
                      isPlaceholder: $0.isPlaceholder, pan: $0.pan, clipGain: $0.clipGain,
                      fadeIn: $0.fadeIn, fadeOut: $0.fadeOut)
        }
    }

    /// Remembers the session as it is now, so that the change about to be
    /// made can be undone. Call it just before making the change.
    func checkpoint(_ name: String) {
        let now = snapshot()
        var dropped = redoStack
        redoStack = []
        if let last = undoStack.last, last.clips == now {
            // Nothing changed since the last one: that change never happened.
            undoStack[undoStack.count - 1].name = name
        } else {
            undoStack.append(Step(name: name, clips: now))
            if undoStack.count > 100 { dropped.append(undoStack.removeFirst()) }
        }
        sweep(dropped)
        publishHistory()
    }

    func undo() {
        guard readyToEdit() else { return }
        let now = snapshot()
        while let last = undoStack.last, last.clips == now { undoStack.removeLast() }
        if let step = undoStack.popLast() {
            redoStack.append(Step(name: step.name, clips: now))
            restore(step.clips)
        }
        publishHistory()
    }

    func redo() {
        guard readyToEdit() else { return }
        let now = snapshot()
        while let last = redoStack.last, last.clips == now { redoStack.removeLast() }
        if let step = redoStack.popLast() {
            undoStack.append(Step(name: step.name, clips: now))
            restore(step.clips)
        }
        publishHistory()
    }

    /// Works out what Undo and Redo would do now. Called whenever the session may have changed.
    private func publishHistory() {
        // A step that matches the session as it stands has nothing to undo.
        let now = snapshot()
        let undo = undoStack.last { $0.clips != now }?.name
        let redo = redoStack.last { $0.clips != now }?.name
        if undo != undoName { undoName = undo }
        if redo != redoName { redoName = redo }
    }

    /// Forgets every step, and lets go of the audio files only they were holding on to.
    func clearHistory() {
        let dropped = undoStack + redoStack
        undoStack = []
        redoStack = []
        sweep(dropped)
        publishHistory()
    }

    /// Moves to the Trash the audio files of forgotten steps that nothing uses any more.
    private func sweep(_ steps: [Step]) {
        for url in Set(steps.flatMap { $0.clips.filter { !$0.isPlaceholder }.map(\.url) })
        where !isInUse(url) && FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    /// Puts the session back to a remembered state.
    private func restore(_ clips: [ClipState]) {
        let existing = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        // Mute and solo stay as they are now; a clip that comes back takes its row's.
        var mix: [UUID: (muted: Bool, soloed: Bool)] = [:]
        for track in tracks where mix[track.lane] == nil { mix[track.lane] = (track.muted, track.soloed) }

        var restored: [Track] = []
        for state in clips {
            let track: Track
            var reshaped = true
            if let old = existing[state.id] {
                track = old
                reshaped = old.url != state.url || old.sourceStart != state.sourceStart
                    || old.isPart != state.isPart || old.duration != state.duration
                if old.url != state.url { old.url = state.url }
                if old.name != state.name { old.name = state.name }
                if old.offset != state.offset { old.offset = state.offset }
                if old.gain != state.gain { old.gain = state.gain }
                if old.color != state.color { old.color = state.color }
            } else {
                track = Track(id: state.id, lane: state.lane, url: state.url, name: state.name, offset: state.offset,
                              gain: state.gain, muted: mix[state.lane]?.muted ?? false,
                              soloed: mix[state.lane]?.soloed ?? false, color: state.color,
                              placeholder: state.isPlaceholder)
                track.onChange = { [weak self] in self?.trackChanged() }
            }
            track.sourceStart = state.sourceStart
            track.isPart = state.isPart
            if track.duration != state.duration { track.duration = state.duration }
            if track.notes != state.notes { track.notes = state.notes }
            track.controls = state.controls
            if track.notesStale != state.notesStale { track.notesStale = state.notesStale }
            if track.pan != state.pan { track.pan = state.pan }
            if track.clipGain != state.clipGain { track.clipGain = state.clipGain }
            if track.fadeIn != state.fadeIn { track.fadeIn = state.fadeIn }
            if track.fadeOut != state.fadeOut { track.fadeOut = state.fadeOut }
            if reshaped, !track.isPlaceholder {
                track.peaks = []
                loadWaveform(track)
            }
            restored.append(track)
        }
        tracks = restored

        // Anything picked or highlighted may no longer be there.
        selection = nil
        selectedNotes = nil
        let ids = Set(tracks.map(\.id))
        let laneIDs = Set(tracks.map(\.lane))
        if let id = activeTrackID, !ids.contains(id) { activeTrackID = nil }
        if let lane = activeLane, !laneIDs.contains(lane) { activeLane = nil }
        laneFocus = laneFocus.filter { laneIDs.contains($0.key) && ids.contains($0.value) }
        notesShown.formIntersection(laneIDs)
        rollRanges = rollRanges.filter { ids.contains($0.key) }
        for track in tracks where rollRanges[track.id] != nil {
            rollRanges[track.id] = Self.keyRange(for: track.notes)
        }
        notice = nil
        refreshTimeline()
        save()
    }

    // MARK: Re-recording from notes

    /// Plays a track's notes into the synth and records what comes out, which
    /// then replaces the track's audio. The old file goes to the Trash.
    func rerecord(_ track: Track) {
        guard phase == .idle || phase == .playing, !track.notes.isEmpty else { return }
        if phase == .playing { stopPlayback() }
        guard let uid = selectedUID else {
            notice = .warning("Choose the synth's audio under Input first.")
            return
        }
        guard let destination = midiDestination else {
            notice = .warning("Choose the synth under “Notes from” first, so the notes have somewhere to go.")
            return
        }
        notice = nil
        withAudioInputAccess { self.beginRender(track, uid: uid, destination: destination) }
    }

    /// - Parameter remember: false when the step to undo was already taken,
    ///   as Split by Channel does for all of its parts at once.
    private func beginRender(_ track: Track, uid: String, destination: MIDIEndpointRef, remember: Bool = true) {
        guard recording == nil, phase == .idle else { return }

        // Every note becomes an "on" and an "off"; pedal and bend messages go back where they were.
        var timed: [(time: TimeInterval, order: Int, status: UInt8, data1: UInt8, data2: UInt8)] = []
        for note in track.notes {
            let channel = UInt8(note.channel & 0x0F)
            let pitch = UInt8(min(127, max(0, note.pitch)))
            timed.append((note.start, 1, 0x90 | channel, pitch, UInt8(min(127, max(1, note.velocity)))))
            timed.append((note.end, 0, 0x80 | channel, pitch, 0))
        }
        for control in track.controls {
            timed.append((control.time, 0, control.status, control.data1, control.data2))
        }
        timed.sort { ($0.time, $0.order) < ($1.time, $1.order) }  // at the same instant, offs before ons

        // Long enough for the last note to die away, and no shorter than
        // before, but stopping short of the next clip on the same row.
        var length = max(track.duration, (timed.last?.time ?? 0) + 2)
        // A split's parts still waiting to be recorded will join the row too.
        let next = (tracks + (splitJob?.queue ?? []))
            .filter { $0.lane == track.lane && $0 !== track && $0.offset >= track.end - 0.001 }
            .map(\.offset).min()
        if let next { length = max(track.duration, min(length, next - track.offset)) }
        if remember { checkpoint("Re-record") }
        let url = uniqueURL(named: "fm1-\(timestamp()).wav")
        let startHost = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.4)

        let path = url.path
        let errorSize = 512
        var error = [CChar](repeating: 0, count: errorSize)
        let started: OpaquePointer? = uid.withCString { uidPointer in
            path.withCString { pathPointer in
                var options = FMROptions(
                    device_uid: uidPointer,
                    path: pathPointer,
                    bits: Int32(bits),
                    seconds: length,
                    wait_for_sound: false,
                    threshold_db: -50,
                    start_host_time: startHost)
                return fmr_start(&options, &error, errorSize)
            }
        }
        guard let started else {
            notice = .warning("Couldn't start recording: \(String(cString: error)).")
            return
        }

        let messages = timed.map {
            RawMIDIEvent(host: startHost + AVAudioTime.hostTime(forSeconds: $0.time),
                         status: $0.status, data1: $0.data1, data2: $0.data2)
        }
        render = Render(track: track, url: url, messages: messages, destination: destination)
        if selection != nil { selection = nil }
        recording = started
        recordingUID = uid
        phase = .rendering
        live.position = track.offset
        live.level = 0
        live.clipped = false
        startTimer()
    }

    private func tickRender() {
        guard var render, let recording else { return }

        // Hand CoreMIDI the next quarter second of messages; it delivers each
        // at its own time. Kept short because queued messages can't be taken
        // back if the re-recording is cancelled.
        let horizon = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.25)
        var batch: [RawMIDIEvent] = []
        while render.next < render.messages.count, render.messages[render.next].host < horizon {
            let message = render.messages[render.next]
            let key = UInt16(message.status & 0x0F) << 8 | UInt16(message.data1)
            if message.status & 0xF0 == 0x90 { render.sounding.insert(key) }
            if message.status & 0xF0 == 0x80 { render.sounding.remove(key) }
            batch.append(message)
            render.lastQueued = message.host
            render.next += 1
        }
        if !batch.isEmpty { midi.send(batch, to: render.destination) }

        let status = fmr_status(recording)
        let level = max(status.level, live.level * 0.85)
        if level != live.level { live.level = level }
        if (status.peak >= 1) != live.clipped { live.clipped = status.peak >= 1 }
        drainPeaks(from: recording, into: &render.peaks)
        self.render = render
        live.position = render.track.offset + status.seconds

        if status.finished || status.write_failed { finishRender(cancelled: false) }
    }

    func finishRender(cancelled: Bool) {
        guard let render, let recording else { return }
        stopTimer()
        var peaks = render.peaks
        drainPeaks(from: recording, into: &peaks)
        let result = fmr_stop(recording)
        midi.silence(render.destination, sounding: render.sounding, after: render.lastQueued)

        self.recording = nil
        self.render = nil
        recordingUID = nil
        phase = .idle
        live.level = 0
        live.clipped = false
        let track = render.track
        live.position = track.offset

        // In every case but success, the track keeps the audio it had.
        // Below -60 dB is the input's own noise: the synth didn't play.
        let silent = result.peak < 0.001
        if cancelled || result.write_failed || result.seconds <= 0 || silent {
            try? FileManager.default.removeItem(at: render.url)
            if !cancelled {
                notice = .warning(silent && !result.write_failed && result.seconds > 0
                    ? "The synth made no sound when its notes were sent, so the track kept its original audio. Check that the synth is chosen under “Notes from” and its volume is up."
                    : "Re-recording failed, so the track kept its original audio.")
            }
            if splitJob != nil { stopSplit() }
            return
        }

        let old = track.url
        track.url = render.url
        track.sourceStart = 0
        track.isPart = false
        track.peaks = peaks
        track.duration = result.seconds
        track.notesStale = false
        // Other clips split from the same recording may still play the old file.
        if !isInUse(old) { try? FileManager.default.trashItem(at: old, resultingItemURL: nil) }
        if result.peak >= 1 {
            notice = .warning("The signal clipped. Turn the synth's volume down a little and re-record.")
            splitJob?.clipped = true
        }
        if splitJob != nil, !tracks.contains(where: { $0 === track }) { addSplitPart(track) }
        refreshTimeline()
        save()
        if splitJob != nil { nextSplitPart() }
    }

    // MARK: Session

    private var sessionFile: URL { folder.appendingPathComponent("session.json") }

    private func loadSession() {
        tracks = []
        live.position = 0
        tempo = 120
        grid = .sixteenth
        loopRange = nil
        looping = false
        masterGain = 1
        defer { refreshTimeline() }
        guard let data = try? Data(contentsOf: sessionFile) else { return }
        guard let session = try? JSONDecoder().decode(SessionFile.self, from: data) else {
            notice = .warning("Can't read session.json in \(sessionName), so its tracks weren't loaded.")
            return
        }
        tempo = session.tempo ?? 120
        grid = session.grid ?? .sixteenth
        if let start = session.loopStart, let end = session.loopEnd, end > start { loopRange = start...end }
        masterGain = session.master ?? 1

        var missing = 0
        for record in session.tracks {
            if record.empty == true {
                tracks.append(placeholder(id: record.id, lane: record.lane ?? record.id, name: record.name,
                                          gain: record.gain, muted: record.muted, soloed: record.soloed,
                                          color: record.color, pan: record.pan ?? 0))
                continue
            }
            let url = folder.appendingPathComponent(record.file)
            guard FileManager.default.fileExists(atPath: url.path) else {
                missing += 1
                continue
            }
            let track = Track(id: record.id, lane: record.lane, url: url, name: record.name, offset: record.offset,
                              gain: record.gain, muted: record.muted, soloed: record.soloed, color: record.color)
            track.sourceStart = record.sourceStart ?? 0
            if let length = record.length {
                track.isPart = true
                track.duration = length
            }
            track.notes = record.notes ?? []
            track.controls = record.controls ?? []
            track.notesStale = record.notesStale ?? false
            track.pan = record.pan ?? 0
            track.clipGain = record.clipGain ?? 1
            track.fadeIn = record.fadeIn ?? 0
            track.fadeOut = record.fadeOut ?? 0
            adopt(track)
        }
        if missing > 0 {
            notice = .warning(missing == 1 ? "One track's audio file is missing, so it was left out."
                                           : "\(missing) tracks' audio files are missing, so they were left out.")
        }
    }

    private func scheduleSave() {
        publishHistory()
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.save() }
        }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func save() {
        saveWork?.cancel()
        saveWork = nil
        publishHistory()
        let finished = tracks.filter { !$0.isRecording }
        // Don't create a folder just to record that it's empty.
        guard !finished.isEmpty || FileManager.default.fileExists(atPath: sessionFile.path) else { return }

        var session = SessionFile(tracks: finished.map {
            TrackRecord(id: $0.id, name: $0.name, file: $0.isPlaceholder ? "" : $0.url.lastPathComponent, offset: $0.offset,
                        gain: $0.gain, muted: $0.muted, soloed: $0.soloed,
                        notes: $0.notes.isEmpty ? nil : $0.notes,
                        controls: $0.controls.isEmpty ? nil : $0.controls,
                        notesStale: $0.notesStale ? true : nil,
                        lane: $0.lane == $0.id ? nil : $0.lane,
                        sourceStart: $0.isPart ? $0.sourceStart : nil,
                        length: $0.isPart ? $0.duration : nil,
                        color: $0.color,
                        empty: $0.isPlaceholder ? true : nil,
                        pan: $0.pan == 0 ? nil : $0.pan,
                        clipGain: $0.clipGain == 1 ? nil : $0.clipGain,
                        fadeIn: $0.fadeIn == 0 ? nil : $0.fadeIn,
                        fadeOut: $0.fadeOut == 0 ? nil : $0.fadeOut)
        })
        session.tempo = tempo
        session.grid = grid
        session.loopStart = loopRange?.lowerBound
        session.loopEnd = loopRange?.upperBound
        session.master = masterGain == 1 ? nil : masterGain
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(session).write(to: sessionFile, options: .atomic)
        } catch {
            notice = .warning("Can't save the session: \(error.localizedDescription)")
        }
    }

    private func open(_ url: URL) {
        stopRecording()
        finishRender(cancelled: true)
        stopPlayback()
        save()
        setClipboard(nil)  // a clip can't be pasted into another session's folder
        clearHistory()     // and undo doesn't reach back into the last session
        notice = nil
        notesShown = []
        rollRanges = [:]
        selectedNotes = nil
        activeLane = nil
        activeTrackID = nil
        selection = nil
        laneFocus = [:]
        folder = url
        defaults.set(url.path, forKey: "session")
        loadSession()
    }

    func newSession() {
        let panel = NSSavePanel()
        panel.title = "New Session"
        panel.message = "A session is a folder that holds its tracks"
        panel.prompt = "Create"
        panel.nameFieldLabel = "Session name:"
        panel.nameFieldStringValue = "New Session"
        try? FileManager.default.createDirectory(at: Self.sessionsFolder, withIntermediateDirectories: true)
        panel.directoryURL = Self.sessionsFolder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            notice = .warning("Can't create \(url.lastPathComponent): \(error.localizedDescription)")
            return
        }
        open(url)
    }

    func openSession() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose a session folder"
        panel.prompt = "Open"
        panel.directoryURL = folder.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    func revealSession() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Files

    private func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }

    /// A path in the session folder that nothing occupies yet.
    private func uniqueURL(named name: String) -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = folder.appendingPathComponent(name)
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)")
            number += 1
        }
        return candidate
    }
}
