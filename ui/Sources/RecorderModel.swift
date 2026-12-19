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

/// Which note is selected in a piano roll.
struct NoteSelection: Equatable {
    let trackID: UUID
    let noteID: UUID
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

    // Notes (MIDI)
    @Published private(set) var midiSources: [MIDIPortInfo] = []
    @Published private(set) var midiSourceID: MIDIUniqueID?
    /// Tracks whose piano roll is open.
    @Published private(set) var notesShown: Set<UUID> = []
    /// The span of keys each open piano roll shows, lowest to highest.
    @Published private(set) var rollRanges: [UUID: ClosedRange<Int>] = [:]
    @Published var selectedNote: NoteSelection?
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

    var selectedDevice: InputDevice? { devices.first { $0.uid == selectedUID } }
    var sessionName: String { folder.lastPathComponent }
    var endOfAudio: TimeInterval { tracks.map(\.end).max() ?? 0 }

    init() {
        waitForSound = defaults.bool(forKey: "waitForSound")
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
        if live.position >= endOfAudio - 0.01 { live.position = 0 }
        notice = nil

        let host = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.1)
        do {
            try playback.start(mix(), from: live.position, atHostTime: host)
        } catch {
            notice = .warning("Couldn't start playback: \(error.localizedDescription)")
            return
        }
        transportHost = host
        transportOrigin = live.position
        phase = .playing
        startTimer()
    }

    func stopPlayback() {
        guard phase == .playing else { return }
        stopTimer()
        playback.stop()
        phase = .idle
    }

    /// Every finished track with the volume it should play at right now.
    private func mix() -> [MixTrack] {
        tracks.filter { !$0.isRecording }.map {
            MixTrack(id: $0.id, url: $0.url, offset: $0.offset, volume: volume(of: $0))
        }
    }

    private func volume(of track: Track) -> Float {
        let anySolo = tracks.contains { $0.soloed }
        if track.muted || (anySolo && !track.soloed) { return 0 }
        return track.gain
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
            let position = transportOrigin + secondsSince(transportHost)
            if position >= endOfAudio {
                stopPlayback()
                live.position = endOfAudio
            } else {
                live.position = position
            }
        case .recording:
            tickRecording()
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

    private func begin(_ uid: String) {
        guard recording == nil, phase == .idle else { return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            notice = .warning("Can't create the session folder: \(error.localizedDescription)")
            return
        }

        let position = live.position
        let url = uniqueURL(named: "fm1-\(timestamp()).wav")

        // Overdub: play the tracks already there, and tell the engine to keep
        // only what arrives once that playback can have been heard and
        // answered. The new track then starts exactly at the playhead.
        var startHost: UInt64 = 0
        overdubbing = false
        let others = mix()
        if !others.isEmpty {
            let playHost = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.5)
            do {
                try playback.start(others, from: position, atHostTime: playHost)
                let latency = playback.outputLatency + (selectedDevice?.inputLatency ?? 0)
                startHost = playHost + AVAudioTime.hostTime(forSeconds: latency)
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
                    seconds: 0,
                    wait_for_sound: waitForSound,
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

        let track = Track(url: url, name: "Track \(tracks.count + 1)", offset: position)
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
        transportOrigin = position
        waiting = waitForSound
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
                    track.offset = transportOrigin
                        + AVAudioTime.seconds(forHostTime: status.first_host_time - expectedFirstHost)
                }
            }
            live.position = transportOrigin + secondsSince(transportHost)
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
                notesShown.insert(track.id)
            }
        }
        refreshTimeline()
        save()
    }

    // MARK: Tracks

    private func trackChanged() {
        if playback.isRunning {
            for track in tracks { playback.setVolume(volume(of: track), for: track.id) }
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

    func delete(_ track: Track) {
        guard phase == .idle || phase == .playing else { return }
        if phase == .playing { stopPlayback() }
        if FileManager.default.fileExists(atPath: track.url.path) {
            do {
                try FileManager.default.trashItem(at: track.url, resultingItemURL: nil)
            } catch {
                notice = .warning("Can't move \(track.name) to the Trash: \(error.localizedDescription)")
                return
            }
        }
        tracks.removeAll { $0 === track }
        notesShown.remove(track.id)
        rollRanges[track.id] = nil
        if selectedNote?.trackID == track.id { selectedNote = nil }
        refreshTimeline()
        save()
    }

    func importAudio() {
        guard phase == .idle || phase == .playing else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = true
        panel.message = "Choose audio files to add as tracks"
        panel.prompt = "Import"
        guard panel.runModal() == .OK else { return }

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

    /// Adds a finished track to the session and loads its length and waveform.
    private func adopt(_ track: Track) {
        track.onChange = { [weak self] in self?.trackChanged() }
        if let file = try? AVAudioFile(forReading: track.url) {
            track.duration = Double(file.length) / file.fileFormat.sampleRate
        }
        tracks.append(track)

        let url = track.url
        Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { try? Waveform.load(url) }.value
            guard let loaded else { return }
            track.peaks = loaded.peaks
            track.duration = loaded.duration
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
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try Mixing.export(audible, to: url) }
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

    func toggleNotes(_ track: Track) {
        if notesShown.contains(track.id) {
            notesShown.remove(track.id)
            if selectedNote?.trackID == track.id { selectedNote = nil }
        } else {
            rollRanges[track.id] = Self.keyRange(for: track.notes)
            notesShown.insert(track.id)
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
        let length = free ? 0.25 : (gridSeconds ?? 0.25)
        let note = Note(pitch: pitch, velocity: 90, start: snap(start, in: track, free: free, down: true),
                        duration: length)
        track.notes.append(note)
        selectedNote = NoteSelection(trackID: track.id, noteID: note.id)
        audition(note)
        notesEdited(track)
    }

    func deleteSelectedNote() {
        guard phase == .idle, let selection = selectedNote,
              let track = tracks.first(where: { $0.id == selection.trackID }) else { return }
        track.notes.removeAll { $0.id == selection.noteID }
        selectedNote = nil
        notesEdited(track)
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

    private func beginRender(_ track: Track, uid: String, destination: MIDIEndpointRef) {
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

        // Long enough for the last note to die away, and no shorter than before.
        let length = max(track.duration, (timed.last?.time ?? 0) + 2)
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
        if cancelled || result.write_failed || result.seconds <= 0 || result.peak <= 0 {
            try? FileManager.default.removeItem(at: render.url)
            if cancelled { return }
            notice = .warning(result.peak <= 0 && !result.write_failed && result.seconds > 0
                ? "The synth made no sound when its notes were sent, so the track kept its original audio. Check that the synth is chosen under “Notes from” and its volume is up."
                : "Re-recording failed, so the track kept its original audio.")
            return
        }

        let old = track.url
        track.url = render.url
        track.peaks = peaks
        track.duration = result.seconds
        track.notesStale = false
        try? FileManager.default.trashItem(at: old, resultingItemURL: nil)
        if result.peak >= 1 {
            notice = .warning("The signal clipped. Turn the synth's volume down a little and re-record.")
        }
        refreshTimeline()
        save()
    }

    // MARK: Session

    private var sessionFile: URL { folder.appendingPathComponent("session.json") }

    private func loadSession() {
        tracks = []
        live.position = 0
        tempo = 120
        grid = .sixteenth
        defer { refreshTimeline() }
        guard let data = try? Data(contentsOf: sessionFile) else { return }
        guard let session = try? JSONDecoder().decode(SessionFile.self, from: data) else {
            notice = .warning("Can't read session.json in \(sessionName), so its tracks weren't loaded.")
            return
        }
        tempo = session.tempo ?? 120
        grid = session.grid ?? .sixteenth

        var missing = 0
        for record in session.tracks {
            let url = folder.appendingPathComponent(record.file)
            guard FileManager.default.fileExists(atPath: url.path) else {
                missing += 1
                continue
            }
            let track = Track(id: record.id, url: url, name: record.name, offset: record.offset,
                              gain: record.gain, muted: record.muted, soloed: record.soloed)
            track.notes = record.notes ?? []
            track.controls = record.controls ?? []
            track.notesStale = record.notesStale ?? false
            adopt(track)
        }
        if missing > 0 {
            notice = .warning(missing == 1 ? "One track's audio file is missing, so it was left out."
                                           : "\(missing) tracks' audio files are missing, so they were left out.")
        }
    }

    private func scheduleSave() {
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
        let finished = tracks.filter { !$0.isRecording }
        // Don't create a folder just to record that it's empty.
        guard !finished.isEmpty || FileManager.default.fileExists(atPath: sessionFile.path) else { return }

        var session = SessionFile(tracks: finished.map {
            TrackRecord(id: $0.id, name: $0.name, file: $0.url.lastPathComponent, offset: $0.offset,
                        gain: $0.gain, muted: $0.muted, soloed: $0.soloed,
                        notes: $0.notes.isEmpty ? nil : $0.notes,
                        controls: $0.controls.isEmpty ? nil : $0.controls,
                        notesStale: $0.notesStale ? true : nil)
        })
        session.tempo = tempo
        session.grid = grid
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
        notice = nil
        notesShown = []
        rollRanges = [:]
        selectedNote = nil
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
