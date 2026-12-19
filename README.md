# fmrec

A small recorder for the M-VAVE FM-1 synth on macOS. It captures the synth's USB audio and saves it as a WAV file.

It comes in two forms that share one recording engine:

- `fmrec`, a command-line tool
- FM Recorder, a Mac app that records to tracks on a timeline, in the manner of Audacity, and captures the notes you play so you can edit them

Both also work with any other macOS audio input, such as an audio interface.

## Requirements

- macOS 12 or later for the command-line tool, macOS 13 or later for the app
- Xcode Command Line Tools (`xcode-select --install`)
- A USB-C cable that carries data, not a charge-only one

There are no other dependencies. The program uses the system's CoreAudio frameworks.

## Command-line tool

### Build

```
make
```

This produces the `fmrec` binary in the project folder.

### Quick start

1. Connect the FM-1 to the Mac over USB-C and switch it on.
2. Run `./fmrec`.
3. Play. A live level meter shows the incoming signal.
4. Press Enter to stop.

The recording is saved to `recordings/fm1-<date>-<time>.wav` as 24-bit PCM, at the sample rate and channel count the synth reports.

### Usage

```
fmrec [options] [output.wav]
```

| Option | What it does |
| --- | --- |
| `-l`, `--list` | List audio input devices and exit |
| `-d`, `--device <name\|#>` | Record from this device, given as part of its name or its number in `--list` |
| `-t`, `--time <seconds>` | Stop after this long |
| `-w`, `--wait` | Start recording at the first sound instead of immediately |
| `--threshold <dB>` | Level that counts as sound for `--wait` (default `-50`) |
| `-b`, `--bits <16\|24>` | Bit depth (default `24`) |
| `-h`, `--help` | Show help |

Without `--time`, recording runs until you press Enter or Ctrl+C.

#### Examples

Record until Enter, to a file you name:

```
./fmrec bass-patch.wav
```

Capture a single patch with no leading silence, stopping 8 seconds after the first note:

```
./fmrec -w -t 8 epiano.wav
```

Record from a different input, such as an audio interface:

```
./fmrec --list
./fmrec -d "Scarlett"
```

## Mac app

FM Recorder is a small multitrack recorder. Each recording becomes a track on a timeline, and the tracks already there play along while you record the next one.

```
cd ui
make run
```

This builds `ui/build/FM Recorder.app` and opens it. To keep it, drag the app into your Applications folder.

### Recording and playing

| Action | How |
| --- | --- |
| Record a new track | The record button, or R. Recording starts at the playhead. |
| Play or stop | The play button, or Space. Space also stops a recording. |
| Move the playhead | Click anywhere on the timeline. Return jumps back to the start. |
| Zoom | The magnifier buttons, or ⌘= and ⌘−. |

The synth is selected automatically when it's connected. Use the Input menu to record something else. "Start at first sound" waits for a note before recording, so a track has no leading silence.

### Tracks

Each track has a mute button (M), a solo button (S), and a volume slider whose middle position leaves the track as recorded.

- Drag a track's waveform left or right to move it earlier or later.
- Double-click a track's name to rename it.
- The trash button moves the track's audio file to the Trash.

When you record over existing tracks, the app shifts the new track to make up for the delay your Mac and synth report, so it lines up with what you heard. If a track still sounds early or late, drag it into place. Bluetooth headphones add a long delay, so wired headphones or speakers work better for recording.

### Notes

If the synth sends MIDI over USB, the app records which keys you played alongside the audio. The FM-1 appears under "Notes from" and is chosen automatically. The dot beside that menu lights up, with the note's name, whenever the synth sends a note, so you can check it's being heard before you record.

After a recording that captured notes, a piano roll opens under the track. The piano-keys button on any track shows or hides it.

| Action | How |
| --- | --- |
| Move a note in time or to another key | Drag it |
| Make a note longer or shorter | Drag its right-hand end |
| Add a note | Double-click empty space |
| Delete a note | Click it, then press Delete |
| Change how hard a note is struck | Click it, then use the velocity slider on the left |

Clicking or moving a note plays it on the synth so you can hear the pitch.

#### Grid and quantize

The tempo and Grid menu at the top of the window set a grid, drawn as vertical lines in the piano roll: bars strongest, then beats, then grid steps. Bars are counted in 4/4 from the start of the timeline.

- **Snap:** notes snap to the grid when you move, resize or add them. Hold Command while dragging to place a note freely. Set Grid to Off to turn snapping off.
- **Quantize:** the Quantize button beside a piano roll moves the start of every note in that track to its nearest grid line. Note lengths stay as they are.
- **Tempo:** use the stepper, or double-click the number to type a value from 30 to 300.

The grid choices are 1/4, 1/8, 1/16, 1/32, and 1/8 and 1/16 triplets. Tempo and grid are saved with the session.

The app has no metronome, so the grid only matches a recording that was played at the tempo you set, starting on a beat. "Start at first sound" helps with the second part: the track then begins on your first note.

Editing notes does not change the recorded audio. Notes turn orange once edited, and **Re-record** plays them back into the synth and replaces the track's audio with what the synth plays. The old audio file goes to the Trash. While re-recording:

- Leave the synth on the patch you want; the app records whatever it plays.
- Space cancels and keeps the audio the track had.
- If the synth makes no sound, the track keeps its audio and the app says so.

Sustain pedal, pitch bend and patch-change messages are recorded and sent back on a re-record, but can't be edited.

### Sessions

A session is a folder holding one WAV file per track and a `session.json` that records where each track sits, how it's mixed, and its notes. Sessions save automatically and live in `Music/FM Recorder` in your home folder unless you choose somewhere else.

The File menu has:

- **New Session** and **Open Session**
- **Import Audio**, which copies audio files into the session as new tracks at the playhead
- **Export Mix**, which writes every audible track into one stereo 24-bit WAV

### Permission

The first time you record, macOS asks whether FM Recorder may use the microphone. Allow it: macOS treats every audio input, a USB synth included, as a microphone. Because the app is signed locally, macOS may ask again after you rebuild it.

## How the synth is found

With no `-d` option, `fmrec` picks an input in this order. The app picks its default input the same way.

1. A device whose name contains `FM-1`, `FM1`, `VAVE` or `SINCO`.
2. The only USB audio input, if exactly one is connected.

It never falls back to a microphone. If the synth isn't found, it prints the available inputs and exits.

## Troubleshooting

**"couldn't find the FM-1"**
Check the cable carries data and the synth is on, then run `./fmrec --list`. If the synth is listed under a name `fmrec` doesn't recognise, pass it with `-d`. If it isn't listed at all, your firmware may not send audio over USB. In that case, connect the synth's headphone output to an audio interface and record that input with `-d`.

**"the recording is pure silence"**
macOS blocks audio input for apps without microphone permission. Allow your terminal app (Terminal, iTerm, VS Code) under System Settings > Privacy & Security > Microphone, then restart it. Also check the synth's volume.

**"the signal clipped"**
Turn the synth's volume down and record again. The meter shows `CLIP` as soon as it happens.

## Project layout

| Path | What it is |
| --- | --- |
| `recorder.h`, `recorder.cpp` | The recording engine: device discovery, capture, and WAV writing |
| `main.cpp` | The command-line tool |
| `ui/` | The Mac app, written in SwiftUI. It records through the same engine, plays tracks back with AVAudioEngine, and handles notes with CoreMIDI |

## Limits

- macOS only.
- The command-line tool records audio only. Notes are recorded by the app.
- Only one note can be selected at a time, and quantize always applies to a whole track.
- There is no metronome, and the grid is always 4/4.
- The app has no undo, and no cutting or splitting of tracks. A deleted track's file goes to the Trash, so it can be recovered from there.
- A recording stops when the WAV file reaches 4 GB, which is about 4 hours of 24-bit stereo at 48 kHz.

## License

MIT. See [LICENSE](LICENSE).
