import AVFoundation
import SwiftUI

/// A note that was played: which key, how hard, and when.
struct Note: Codable, Identifiable, Hashable {
    var id = UUID()
    /// MIDI note number: 60 is middle C.
    var pitch: Int
    /// How hard the key was struck, 1 to 127.
    var velocity: Int
    /// Seconds from the start of the track's audio.
    var start: TimeInterval
    var duration: TimeInterval
    var channel: Int = 0

    var end: TimeInterval { start + duration }

    /// "C4", "F♯2" and so on, with middle C as C4.
    static func name(of pitch: Int) -> String {
        let names = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]
        return "\(names[pitch % 12])\(pitch / 12 - 1)"
    }

    static func isBlackKey(_ pitch: Int) -> Bool {
        [1, 3, 6, 8, 10].contains(pitch % 12)
    }
}

/// Anything else the synth sent while playing (sustain pedal, pitch bend,
/// patch changes). Kept so a re-recording reproduces it, but not editable.
struct ControlEvent: Codable, Hashable {
    var time: TimeInterval
    var status: UInt8
    var data1: UInt8
    var data2: UInt8
}

/// One clip on the timeline: a WAV file, or part of one, plus where it sits
/// and how it's mixed.
///
/// A recording starts out as one clip on a row of its own. Splitting it, or
/// pasting into its row, gives the row more clips; they share `lane`, and
/// with it their name and mix settings. Clips made that way point at the
/// same audio file as the original, so no audio is copied or rewritten.
@MainActor
final class Track: ObservableObject, Identifiable {
    let id: UUID
    /// The row of the timeline this clip sits on.
    let lane: UUID
    /// True for the stand-in that keeps an empty row's name and settings.
    /// It has no audio, and is never drawn or played.
    let isPlaceholder: Bool
    /// The audio file. Replaced when the clip is re-recorded from its notes.
    @Published var url: URL
    /// Where in the file this clip starts, in seconds, and whether it plays
    /// only part of the file (`duration` then says how much).
    var sourceStart: TimeInterval = 0
    var isPart = false

    @Published var name: String { didSet { if name != oldValue { onChange?() } } }
    /// Where the audio starts on the timeline, in seconds.
    @Published var offset: TimeInterval { didSet { if offset != oldValue { onChange?() } } }
    /// Linear volume: 1 is unchanged, 2 is twice as loud.
    @Published var gain: Float { didSet { if gain != oldValue { onChange?() } } }
    @Published var muted: Bool { didSet { if muted != oldValue { onChange?() } } }
    @Published var soloed: Bool { didSet { if soloed != oldValue { onChange?() } } }
    /// The row's colour, as a place in `TrackColor.palette`. Nil is the standard blue.
    @Published var color: Int? { didSet { if color != oldValue { onChange?() } } }
    /// Where the row sits between the speakers: -1 is left, 0 the middle, 1 right.
    @Published var pan: Float = 0 { didSet { if pan != oldValue { onChange?() } } }

    /// This clip's own level, on top of its row's volume. 1 is unchanged.
    @Published var clipGain: Float = 1 { didSet { if clipGain != oldValue { onChange?() } } }
    /// How long the clip takes to fade in at its start and out at its end, in seconds.
    @Published var fadeIn: TimeInterval = 0 { didSet { if fadeIn != oldValue { onChange?() } } }
    @Published var fadeOut: TimeInterval = 0 { didSet { if fadeOut != oldValue { onChange?() } } }

    /// Waveform overview: the loudest sample in each 1/100 s. Grows while recording.
    @Published var peaks: [Float] = []
    @Published var duration: TimeInterval = 0
    @Published var isRecording = false

    /// The notes played while this track was recorded, if the synth sent them.
    @Published var notes: [Note] = []
    var controls: [ControlEvent] = []
    /// True once notes have been edited, until the audio is re-recorded from them.
    @Published var notesStale = false

    /// Called when anything that is saved or mixed changes.
    var onChange: (() -> Void)?

    var end: TimeInterval { offset + duration }

    init(id: UUID = UUID(), lane: UUID? = nil, url: URL, name: String, offset: TimeInterval,
         gain: Float = 1, muted: Bool = false, soloed: Bool = false, color: Int? = nil,
         placeholder: Bool = false) {
        self.id = id
        self.lane = lane ?? id
        self.isPlaceholder = placeholder
        self.url = url
        self.name = name
        self.offset = offset
        self.gain = gain
        self.muted = muted
        self.soloed = soloed
        self.color = color
    }
}

/// How a track is stored in session.json.
struct TrackRecord: Codable {
    var id: UUID
    var name: String
    var file: String
    var offset: Double
    var gain: Float
    var muted: Bool
    var soloed: Bool
    // Optional so sessions saved before notes existed still open.
    var notes: [Note]?
    var controls: [ControlEvent]?
    var notesStale: Bool?
    // Optional so sessions saved before tracks could be split still open.
    // `lane` is the row the clip is on. `sourceStart` and `length` are set
    // when the clip plays only part of its file.
    var lane: UUID?
    var sourceStart: Double?
    var length: Double?
    var color: Int?
    /// True for an empty row, which has no audio file.
    var empty: Bool?
    var pan: Float?
    var clipGain: Float?
    var fadeIn: Double?
    var fadeOut: Double?
}

/// The colours a track can be given.
enum TrackColor {
    static let names = ["Orange", "Yellow", "Green", "Teal", "Indigo", "Purple", "Pink", "Grey"]
    static let palette: [Color] = [.orange, .yellow, .green, .teal, .indigo, .purple, .pink, .gray]

    static func color(_ index: Int?) -> Color {
        guard let index, palette.indices.contains(index) else { return .accentColor }
        return palette[index]
    }
}

/// A row of the timeline and the clips on it.
struct Lane: Identifiable {
    let id: UUID
    /// The clips on the row.
    let tracks: [Track]
    /// Everything that carries the row's name and settings: its clips, and
    /// the stand-in that an empty row has.
    let all: [Track]
    /// Where the row's name and settings are read from.
    var settings: Track { all[0] }
}

struct SessionFile: Codable {
    var version = 1
    var tracks: [TrackRecord]
    // Optional so sessions saved before the grid existed still open.
    var tempo: Double?
    var grid: GridStep?
    // The stretch that loop playback repeats, if one has been set.
    var loopStart: Double?
    var loopEnd: Double?
    /// The master volume. 1 is unchanged.
    var master: Float?
}

/// The spacing of the grid that notes snap to, as a fraction of a 4/4 bar.
enum GridStep: String, Codable, CaseIterable, Identifiable {
    case off, quarter, eighth, sixteenth, thirtySecond, eighthTriplet, sixteenthTriplet

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "Off"
        case .quarter: return "1/4"
        case .eighth: return "1/8"
        case .sixteenth: return "1/16"
        case .thirtySecond: return "1/32"
        case .eighthTriplet: return "1/8 triplet"
        case .sixteenthTriplet: return "1/16 triplet"
        }
    }

    /// How many grid lines fall in one beat (a quarter note). Nil when the grid is off.
    var stepsPerBeat: Int? {
        switch self {
        case .off: return nil
        case .quarter: return 1
        case .eighth: return 2
        case .sixteenth: return 4
        case .thirtySecond: return 8
        case .eighthTriplet: return 3
        case .sixteenthTriplet: return 6
        }
    }
}

enum Waveform {
    static let peaksPerSecond = Double(FMR_PEAKS_PER_SECOND)

    /// Reads an audio file, or the part of it from `start` lasting `length`,
    /// and reduces it to the same overview the recording engine produces
    /// live. Safe to call off the main thread.
    nonisolated static func load(_ url: URL, from start: TimeInterval = 0,
                                 length: TimeInterval? = nil) throws -> (peaks: [Float], duration: TimeInterval) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let rate = format.sampleRate
        let first = min(file.length, max(0, AVAudioFramePosition((start * rate).rounded())))
        let last = length.map { min(file.length, max(first, AVAudioFramePosition(((start + $0) * rate).rounded()))) }
            ?? file.length
        file.framePosition = first
        let framesPerPeak = max(1, Int((format.sampleRate / peaksPerSecond).rounded()))
        let chunk: AVAudioFrameCount = 65536
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else {
            throw CocoaError(.fileReadUnknown)
        }

        var peaks: [Float] = []
        peaks.reserveCapacity(Int(last - first) / framesPerPeak + 1)
        var slicePeak: Float = 0
        var sliceFrames = 0

        while file.framePosition < last {
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(chunk), last - file.framePosition)))
            let frames = Int(buffer.frameLength)
            guard frames > 0, let channels = buffer.floatChannelData else { break }
            for frame in 0..<frames {
                for channel in 0..<Int(format.channelCount) {
                    slicePeak = max(slicePeak, abs(channels[channel][frame]))
                }
                sliceFrames += 1
                if sliceFrames == framesPerPeak {
                    peaks.append(slicePeak)
                    slicePeak = 0
                    sliceFrames = 0
                }
            }
        }
        if sliceFrames > 0 { peaks.append(slicePeak) }
        return (peaks, Double(last - first) / rate)
    }
}
