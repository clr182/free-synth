# fmrec

Record the M-VAVE FM-1 synth on macOS over USB. Two front-ends share one recording engine:

- `fmrec`, a command-line tool that saves a WAV file
- FM Recorder, a multitrack Mac app that also captures the notes you play so you can edit them

Both work with any other macOS audio input as well.

![FM Recorder with three tracks on its timeline](docs/tracks.png)

You need macOS 13 (12 is enough for the command-line tool), the Xcode Command Line Tools (`xcode-select --install`), and a USB-C cable that carries data. There are no other dependencies.

## Command-line tool

Build it with `make`, which produces the `fmrec` binary in the project folder.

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

For example, `./fmrec -w -t 8 epiano.wav` records 8 seconds starting at the first note.

## Mac app

```
cd ui
make run
```

This builds and opens `ui/build/FM Recorder.app`. The first time you record, macOS asks for microphone access. Allow it: macOS treats a USB synth as a microphone.

Each recording becomes a track, and the tracks already there play along while you record the next one.

| Action | How |
| --- | --- |
| Record a new track at the playhead | The record button, or R |
| Play or stop | Space |
| Move the playhead | Click the timeline. Return goes back to the start. |
| Zoom | ⌘= and ⌘− |
| Loop a stretch | Drag along the ruler, or highlight and press L |
| Metronome | C. The button beside it adds a one-bar count-in before recording. |
| Rename a track | Double-click its name |
| Mute, solo, volume, pan | M, S and the two sliders on each track. The thin bar at the edge is its level. |
| Master volume | The slider at the bottom of the window, with the mix's level beside it |
| Delete a track | The trash button. The audio file goes to the Trash when you quit. |
| Undo or redo | ⌘Z and ⇧⌘Z |

A new track is shifted to make up for the delay your Mac reports, so it lines up with what you heard. Bluetooth headphones add too much delay for this, so use wired ones.

Sessions save automatically to `Music/FM Recorder` in your home folder, as a folder of WAV files and a `session.json`. The File menu opens and creates sessions, imports audio files as tracks, and exports the mix as one stereo WAV.

### Editing

Drag across a track's waveform to highlight part of it, and keep dragging over the tracks above or below to highlight them too. Then cut, copy and paste with ⌘X, ⌘C and ⌘V. ⌘T splits a track at the playhead. To move a piece, drag the bar along its top; to trim it, drag either end. ⌘J joins split pieces back together. Right-click a track for the same commands, and to copy the highlighted part onto a new track. With a stretch of one track highlighted, right-click and choose Record over Highlight to replace just that stretch. The two dots on a clip's bar set a fade-in and a fade-out, and the right-click menu has Clip Gain, Normalize and Crossfade into Next Clip. None of this changes the audio files.

Right-click a track's name to duplicate it, give it a colour or move it up or down. You can also drag the name to move the track. The + Track button, or a right-click on the timeline, adds an empty track; a recording goes onto an empty track if you clicked it last.

### Notes

![The piano roll open under a track, with one note selected](docs/notes.png)

If the synth sends MIDI over USB, the app records the keys you play along with the audio. The piano-keys button on a track shows them in a piano roll.

| Action | How |
| --- | --- |
| Move a note in time or to another key | Drag it |
| Make a note longer or shorter | Drag its right-hand end |
| Add a note | Double-click empty space |
| Select several notes | Command-click them, or drag a box around them. They then move, resize and delete together. |
| Delete a note | Click it, then press Delete |
| Change how hard a note is struck | Click it, then use the velocity slider |

- **Grid:** notes snap to the grid set by the tempo and the Grid menu (1/4 to 1/32, plus triplets). Hold Command while dragging to place a note freely.
- **Quantize** moves the start of every note in the track to its nearest grid line.
- **Re-record:** editing notes doesn't change the recorded audio. Re-record plays the edited notes into the synth and replaces the track's audio with what the synth plays. Space cancels and keeps the old audio.
- **Split by Channel:** a synth playing several parts at once sends each on its own MIDI channel. On the FM-1 with the SLOOP firmware, set GLO → MIDI 2 → OUT to SEQ and the sequencer's parts come out on channels 1 to 3 and 10 (the drums). Right-click the track's name and choose Split by Channel. The app plays each channel's notes back into the synth on their own, one channel at a time, and records each onto a new track, so every new track holds just that part. The original is muted once they're all done; Space cancels, keeping the parts already recorded. Stop the synth's sequencer first, or it plays into every part, and don't press play until it's finished.

The grid matches a take that was played to the metronome at the tempo you set. Clips snap to the grid as well when moved or trimmed; hold Command to place them freely, or set Grid to Off. Right-click the ruler to count in bars and beats.

## How the synth is found

Both front-ends pick a device whose name contains `FM-1`, `FM1`, `VAVE` or `SINCO`, or failing that the only USB audio input. They never fall back to a microphone. To record something else, use `-d` or the app's Input menu.

## Troubleshooting

- **"couldn't find the FM-1":** check the cable carries data, then run `./fmrec --list`. If the synth is listed under another name, pass it with `-d`. If it isn't listed, its firmware may not send audio over USB, so record its headphone output through an audio interface instead.
- **The recording is silent:** allow your terminal app under System Settings > Privacy & Security > Microphone, then restart it.
- **The signal clipped:** turn the synth's volume down and record again.

## Limits

- macOS only. The command-line tool records audio but not notes.
- The grid and the metronome are always 4/4.
- One note can be selected at a time, and quantize applies to a whole track.
- A recording stops at 4 GB, about 4 hours of 24-bit stereo at 48 kHz.

## Project layout

| Path | What it is |
| --- | --- |
| `recorder.h`, `recorder.cpp` | The recording engine: device discovery, capture and WAV writing |
| `main.cpp` | The command-line tool |
| `ui/` | The Mac app, in SwiftUI, with AVAudioEngine for playback and CoreMIDI for notes |

## License

MIT. See [LICENSE](LICENSE).
