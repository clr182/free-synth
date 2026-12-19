# fmrec

A small command-line recorder for the M-VAVE FM-1 synth on macOS. It captures the synth's USB audio and saves it as a WAV file.

It also works with any other macOS audio input, such as an audio interface.

## Requirements

- macOS 12 or later
- Xcode Command Line Tools (`xcode-select --install`)
- A USB-C cable that carries data, not a charge-only one

There are no other dependencies. The program uses the system's CoreAudio frameworks.

## Build

```
make
```

This produces the `fmrec` binary in the project folder.

## Quick start

1. Connect the FM-1 to the Mac over USB-C and switch it on.
2. Run `./fmrec`.
3. Play. A live level meter shows the incoming signal.
4. Press Enter to stop.

The recording is saved to `recordings/fm1-<date>-<time>.wav` as 24-bit PCM, at the sample rate and channel count the synth reports.

## Usage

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

### Examples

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

## How the synth is found

With no `-d` option, `fmrec` picks an input in this order:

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

## Limits

- macOS only.
- Audio only. MIDI is not recorded.
- A recording stops when the WAV file reaches 4 GB, which is about 4 hours of 24-bit stereo at 48 kHz.

## License

MIT. See [LICENSE](LICENSE).
