// fmrec: record an M-VAVE FM-1 (or any macOS audio input) to a WAV file.
//
// This is the command-line front-end. The recording itself lives in
// recorder.cpp, which the Mac app in ui/ shares.

#include "recorder.h"

#include <algorithm>
#include <cmath>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <ctime>
#include <string>

#include <poll.h>
#include <sys/stat.h>
#include <unistd.h>

static void printDevices(int count, FILE* out) {
    if (count == 0) {
        std::fprintf(out, "  (no audio input devices found)\n");
        return;
    }
    for (int i = 0; i < count; ++i)
        std::fprintf(out, "  %d. %s  (%d ch, %.0f Hz%s)\n", i + 1, fmr_device_name(i), fmr_device_channels(i),
                     fmr_device_sample_rate(i), fmr_device_is_usb(i) ? ", USB" : "");
}

static volatile std::sig_atomic_t interrupted = 0;
static void onSignal(int) { interrupted = 1; }

static void drawMeter(bool waiting, double seconds, float level, bool clipped) {
    const int width = 30;
    const float db = level > 0 ? 20.0f * std::log10(level) : -120.0f;
    const int filled = std::clamp(static_cast<int>((db + 60.0f) / 60.0f * width + 0.5f), 0, width);

    char bar[width + 1];
    for (int i = 0; i < width; ++i) bar[i] = i < filled ? '#' : '.';
    bar[width] = '\0';

    char status[32];
    if (waiting) {
        std::snprintf(status, sizeof(status), "waiting for sound");
    } else {
        const int minutes = static_cast<int>(seconds) / 60;
        std::snprintf(status, sizeof(status), "REC %02d:%04.1f", minutes, seconds - minutes * 60);
    }

    char reading[16];
    if (db <= -60.0f) std::snprintf(reading, sizeof(reading), " -inf dB");
    else std::snprintf(reading, sizeof(reading), "%5.1f dB", db);

    std::fprintf(stderr, "\r\033[K  %s  [%s] %s%s", status, bar, reading, clipped ? "  CLIP" : "");
    std::fflush(stderr);
}

static void usage(FILE* out) {
    std::fprintf(out,
                 "fmrec: record an M-VAVE FM-1 (or any audio input) to a WAV file\n"
                 "\n"
                 "usage: fmrec [options] [output.wav]\n"
                 "\n"
                 "  -l, --list             list audio input devices and exit\n"
                 "  -d, --device <name|#>  record from this device (name fragment or list number)\n"
                 "                         default: the FM-1, found automatically\n"
                 "  -t, --time <seconds>   stop after this long (default: until Enter or Ctrl+C)\n"
                 "  -w, --wait             start recording at the first sound, not immediately\n"
                 "      --threshold <dB>   level that counts as sound for --wait (default: -50)\n"
                 "  -b, --bits <16|24>     bit depth (default: 24)\n"
                 "  -h, --help             show this help\n"
                 "\n"
                 "With no output name, saves to recordings/fm1-<date>-<time>.wav\n");
}

static bool parseNumber(const char* text, double& value) {
    char* end = nullptr;
    value = std::strtod(text, &end);
    return end != text && *end == '\0' && std::isfinite(value);
}

int main(int argc, char** argv) {
    std::string deviceArg, outputPath;
    double seconds = 0, thresholdDb = -50;
    int bits = 24;
    bool list = false, wait = false;

    for (int i = 1; i < argc; ++i) {
        const std::string arg = argv[i];
        auto value = [&]() -> const char* {
            if (i + 1 >= argc) {
                std::fprintf(stderr, "fmrec: %s needs a value\n", arg.c_str());
                std::exit(2);
            }
            return argv[++i];
        };
        double number = 0;
        if (arg == "-h" || arg == "--help") {
            usage(stdout);
            return 0;
        } else if (arg == "-l" || arg == "--list") {
            list = true;
        } else if (arg == "-w" || arg == "--wait") {
            wait = true;
        } else if (arg == "-d" || arg == "--device") {
            deviceArg = value();
        } else if (arg == "-t" || arg == "--time") {
            if (!parseNumber(value(), number) || number <= 0) {
                std::fprintf(stderr, "fmrec: --time needs a positive number of seconds\n");
                return 2;
            }
            seconds = number;
        } else if (arg == "--threshold") {
            if (!parseNumber(value(), number) || number > 0) {
                std::fprintf(stderr, "fmrec: --threshold needs a level in dB at or below 0, like -50\n");
                return 2;
            }
            thresholdDb = number;
        } else if (arg == "-b" || arg == "--bits") {
            if (!parseNumber(value(), number) || (number != 16 && number != 24)) {
                std::fprintf(stderr, "fmrec: --bits must be 16 or 24\n");
                return 2;
            }
            bits = static_cast<int>(number);
        } else if (arg.size() > 1 && arg[0] == '-') {
            std::fprintf(stderr, "fmrec: unknown option %s\n\n", arg.c_str());
            usage(stderr);
            return 2;
        } else if (outputPath.empty()) {
            outputPath = arg;
        } else {
            std::fprintf(stderr, "fmrec: more than one output file given\n");
            return 2;
        }
    }


    const int deviceCount = fmr_scan_devices();
    if (list) {
        std::printf("Audio inputs:\n");
        printDevices(deviceCount, stdout);
        return 0;
    }

    const int device = deviceArg.empty() ? fmr_find_synth() : fmr_find_device(deviceArg.c_str());
    if (device < 0) {
        if (deviceArg.empty())
            std::fprintf(stderr,
                         "fmrec: couldn't find the FM-1. Connect it with a USB-C data cable and switch it on,\n"
                         "or pick an input with -d. Available inputs:\n");
        else
            std::fprintf(stderr, "fmrec: no input matches \"%s\". Available inputs:\n", deviceArg.c_str());
        printDevices(deviceCount, stderr);
        return 1;
    }

    if (outputPath.empty()) {
        mkdir("recordings", 0755);
        char stamp[32];
        const std::time_t now = std::time(nullptr);
        std::strftime(stamp, sizeof(stamp), "%Y%m%d-%H%M%S", std::localtime(&now));
        outputPath = std::string("recordings/fm1-") + stamp + ".wav";
    }

    FMROptions options{};
    options.device_uid = fmr_device_uid(device);
    options.path = outputPath.c_str();
    options.bits = bits;
    options.seconds = seconds;
    options.wait_for_sound = wait;
    options.threshold_db = thresholdDb;

    char error[512];
    FMRRecording* recording = fmr_start(&options, error, sizeof(error));
    if (!recording) {
        std::fprintf(stderr, "fmrec: %s\n", error);
        return 1;
    }

    std::signal(SIGINT, onSignal);
    std::signal(SIGTERM, onSignal);

    const bool keyboard = isatty(STDIN_FILENO);
    const bool showMeter = isatty(STDERR_FILENO);
    std::fprintf(stderr, "Recording %s (%d ch, %.0f Hz, %d-bit) to %s\n", fmr_device_name(device),
                 fmr_device_channels(device), fmr_device_sample_rate(device), bits, outputPath.c_str());
    if (seconds > 0) std::fprintf(stderr, "Stops after %g s%s.\n", seconds, keyboard ? ", or press Enter" : "");
    else std::fprintf(stderr, "Press %s to stop.\n", keyboard ? "Enter" : "Ctrl+C");

    float shown = 0;
    while (!interrupted) {
        if (keyboard) {
            pollfd in{STDIN_FILENO, POLLIN, 0};
            if (poll(&in, 1, 50) > 0) {
                char typed[256];  // swallow the line so it doesn't land in the shell
                if (read(STDIN_FILENO, typed, sizeof(typed)) < 0) {
                }
                break;
            }
        } else {
            usleep(50 * 1000);
        }
        const FMRStatus now = fmr_status(recording);
        if (now.finished || now.write_failed) break;
        if (showMeter) {
            shown = std::max(now.level, shown * 0.8f);  // fast attack, slow decay
            drawMeter(now.waiting, now.seconds, shown, now.peak >= 1.0f);
        }
    }

    const FMRStatus result = fmr_stop(recording);
    if (showMeter) std::fprintf(stderr, "\r\033[K");

    if (result.write_failed) {
        std::fprintf(stderr, "fmrec: writing %s failed (disk full?). The file may be incomplete.\n", outputPath.c_str());
        return 1;
    }
    if (result.seconds <= 0) {
        std::fprintf(stderr, result.waiting ? "No sound reached the threshold, so nothing was saved.\n"
                                            : "Nothing was recorded.\n");
        return 1;
    }

    std::fprintf(stderr, "Saved %s (%.1f s", outputPath.c_str(), result.seconds);
    if (result.peak > 0) std::fprintf(stderr, ", peak %.1f dB)\n", 20.0f * std::log10(result.peak));
    else std::fprintf(stderr, ")\n");

    if (result.peak <= 0)
        std::fprintf(stderr,
                     "Warning: the recording is pure silence. Check that your terminal app is allowed under\n"
                     "System Settings > Privacy & Security > Microphone, and that the synth's volume is up.\n");
    else if (result.peak >= 1.0f)
        std::fprintf(stderr, "Warning: the signal clipped. Turn the synth's volume down a little.\n");
    return 0;
}
