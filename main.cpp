// fmrec: record an M-VAVE FM-1 (or any macOS audio input) to a WAV file.
//
// The FM-1 shows up over USB-C as a class-compliant audio device, so this
// captures its digital output directly through CoreAudio. No dependencies.

#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cerrno>
#include <cmath>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <string>
#include <vector>

#include <poll.h>
#include <sys/stat.h>
#include <unistd.h>

// ---------------------------------------------------------------- devices --

struct Device {
    AudioDeviceID id = 0;
    std::string name;
    std::string uid;
    UInt32 channels = 0;
    double sampleRate = 0;
    bool usb = false;
};

static std::string toString(CFStringRef s) {
    if (!s) return "";
    CFIndex size = CFStringGetMaximumSizeForEncoding(CFStringGetLength(s), kCFStringEncodingUTF8) + 1;
    std::string out(static_cast<size_t>(size), '\0');
    if (!CFStringGetCString(s, out.data(), size, kCFStringEncodingUTF8)) return "";
    out.resize(std::strlen(out.c_str()));
    return out;
}

static std::string stringProperty(AudioDeviceID id, AudioObjectPropertySelector selector) {
    AudioObjectPropertyAddress addr{selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFStringRef value = nullptr;
    UInt32 size = sizeof(value);
    if (AudioObjectGetPropertyData(id, &addr, 0, nullptr, &size, &value) != noErr || !value) return "";
    std::string out = toString(value);
    CFRelease(value);
    return out;
}

static UInt32 inputChannelCount(AudioDeviceID id) {
    AudioObjectPropertyAddress addr{kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput,
                                    kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(id, &addr, 0, nullptr, &size) != noErr || size == 0) return 0;
    std::vector<char> storage(size);
    auto* list = reinterpret_cast<AudioBufferList*>(storage.data());
    if (AudioObjectGetPropertyData(id, &addr, 0, nullptr, &size, list) != noErr) return 0;
    UInt32 channels = 0;
    for (UInt32 i = 0; i < list->mNumberBuffers; ++i) channels += list->mBuffers[i].mNumberChannels;
    return channels;
}

static std::vector<Device> inputDevices() {
    AudioObjectPropertyAddress addr{kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal,
                                    kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, nullptr, &size) != noErr) return {};
    std::vector<AudioDeviceID> ids(size / sizeof(AudioDeviceID));
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, nullptr, &size, ids.data()) != noErr) return {};
    ids.resize(size / sizeof(AudioDeviceID));

    std::vector<Device> devices;
    for (AudioDeviceID id : ids) {
        Device d;
        d.id = id;
        d.channels = inputChannelCount(id);
        if (d.channels == 0) continue;  // output-only device
        d.name = stringProperty(id, kAudioObjectPropertyName);
        d.uid = stringProperty(id, kAudioDevicePropertyDeviceUID);

        AudioObjectPropertyAddress rate{kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal,
                                        kAudioObjectPropertyElementMain};
        Float64 sampleRate = 0;
        UInt32 rateSize = sizeof(sampleRate);
        AudioObjectGetPropertyData(id, &rate, 0, nullptr, &rateSize, &sampleRate);
        d.sampleRate = sampleRate;

        AudioObjectPropertyAddress transport{kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal,
                                             kAudioObjectPropertyElementMain};
        UInt32 type = 0;
        UInt32 typeSize = sizeof(type);
        AudioObjectGetPropertyData(id, &transport, 0, nullptr, &typeSize, &type);
        d.usb = (type == kAudioDeviceTransportTypeUSB);

        devices.push_back(std::move(d));
    }
    return devices;
}

static std::string lower(std::string s) {
    std::transform(s.begin(), s.end(), s.begin(), [](unsigned char c) { return std::tolower(c); });
    return s;
}

static void printDevices(const std::vector<Device>& devices, FILE* out) {
    if (devices.empty()) {
        std::fprintf(out, "  (no audio input devices found)\n");
        return;
    }
    for (size_t i = 0; i < devices.size(); ++i) {
        const Device& d = devices[i];
        std::fprintf(out, "  %zu. %s  (%u ch, %.0f Hz%s)\n", i + 1, d.name.c_str(), d.channels, d.sampleRate,
                     d.usb ? ", USB" : "");
    }
}

// Picks the input to record. With no explicit choice, looks for the FM-1 by
// name, then falls back to the only USB input if there is exactly one. It
// never falls back to a microphone, so a missing synth is an error rather
// than a recording of the room.
static const Device* chooseDevice(const std::vector<Device>& devices, const std::string& wanted) {
    if (!wanted.empty()) {
        if (std::all_of(wanted.begin(), wanted.end(), [](unsigned char c) { return std::isdigit(c); })) {
            unsigned long index = std::strtoul(wanted.c_str(), nullptr, 10);
            return (index >= 1 && index <= devices.size()) ? &devices[index - 1] : nullptr;
        }
        std::string needle = lower(wanted);
        for (const Device& d : devices)
            if (lower(d.name) == needle) return &d;
        for (const Device& d : devices)
            if (lower(d.name).find(needle) != std::string::npos) return &d;
        return nullptr;
    }

    static const char* hints[] = {"fm-1", "fm1", "vave", "sinco"};
    for (const Device& d : devices) {
        std::string name = lower(d.name);
        for (const char* hint : hints)
            if (name.find(hint) != std::string::npos) return &d;
    }

    const Device* onlyUsb = nullptr;
    for (const Device& d : devices) {
        if (!d.usb) continue;
        if (onlyUsb) return nullptr;  // several USB inputs: ambiguous
        onlyUsb = &d;
    }
    return onlyUsb;
}

// --------------------------------------------------------------- recorder --

struct Recorder {
    FILE* file = nullptr;
    UInt32 channels = 2;
    UInt32 bits = 24;
    uint64_t frameLimit = 0;

    std::atomic<uint64_t> frames{0};
    std::atomic<float> meterPeak{0};   // peak since the meter last read it
    std::atomic<float> overallPeak{0};
    std::atomic<bool> waiting{false};  // armed, not yet triggered by sound
    std::atomic<bool> finished{false}; // hit the time limit
    std::atomic<bool> running{false};
    std::atomic<bool> writeFailed{false};

    float threshold = 0;
    std::vector<float> preroll;   // buffer before the trigger, so attacks aren't clipped
    std::vector<uint8_t> scratch;
};

static void raisePeak(std::atomic<float>& target, float value) {
    float current = target.load(std::memory_order_relaxed);
    while (value > current && !target.compare_exchange_weak(current, value, std::memory_order_relaxed)) {
    }
}

static void writeHeader(FILE* f, uint32_t sampleRate, uint16_t channels, uint16_t bits, uint32_t dataBytes) {
    auto u16 = [f](uint16_t v) {
        const uint8_t b[2] = {uint8_t(v), uint8_t(v >> 8)};
        std::fwrite(b, 1, 2, f);
    };
    auto u32 = [f](uint32_t v) {
        const uint8_t b[4] = {uint8_t(v), uint8_t(v >> 8), uint8_t(v >> 16), uint8_t(v >> 24)};
        std::fwrite(b, 1, 4, f);
    };
    const uint16_t blockAlign = uint16_t(channels * bits / 8);
    std::fwrite("RIFF", 1, 4, f);
    u32(36 + dataBytes);
    std::fwrite("WAVEfmt ", 1, 8, f);
    u32(16);
    u16(1);  // PCM
    u16(channels);
    u32(sampleRate);
    u32(sampleRate * blockAlign);
    u16(blockAlign);
    u16(bits);
    std::fwrite("data", 1, 4, f);
    u32(dataBytes);
}

static void writeSamples(Recorder& r, const float* samples, size_t count) {
    const uint64_t written = r.frames.load(std::memory_order_relaxed);
    const uint64_t frames = std::min<uint64_t>(count / r.channels, r.frameLimit - written);
    count = static_cast<size_t>(frames) * r.channels;

    r.scratch.resize(count * (r.bits / 8));
    uint8_t* out = r.scratch.data();
    for (size_t i = 0; i < count; ++i) {
        const float x = std::clamp(samples[i], -1.0f, 1.0f);
        if (r.bits == 16) {
            const auto v = static_cast<int16_t>(std::lrintf(x * 32767.0f));
            *out++ = uint8_t(v);
            *out++ = uint8_t(v >> 8);
        } else {
            const auto v = static_cast<int32_t>(std::lrintf(x * 8388607.0f));
            *out++ = uint8_t(v);
            *out++ = uint8_t(v >> 8);
            *out++ = uint8_t(v >> 16);
        }
    }
    if (std::fwrite(r.scratch.data(), 1, r.scratch.size(), r.file) != r.scratch.size()) r.writeFailed = true;

    r.frames.store(written + frames, std::memory_order_relaxed);
    if (written + frames >= r.frameLimit) r.finished = true;
}

static void onInput(void* user, AudioQueueRef queue, AudioQueueBufferRef buffer, const AudioTimeStamp*, UInt32,
                    const AudioStreamPacketDescription*) {
    auto& r = *static_cast<Recorder*>(user);
    const auto* samples = static_cast<const float*>(buffer->mAudioData);
    const size_t count = buffer->mAudioDataByteSize / sizeof(float);

    float peak = 0;
    for (size_t i = 0; i < count; ++i) peak = std::max(peak, std::fabs(samples[i]));
    raisePeak(r.meterPeak, peak);
    raisePeak(r.overallPeak, peak);

    if (r.waiting) {
        if (peak >= r.threshold) {
            r.waiting = false;
            writeSamples(r, r.preroll.data(), r.preroll.size());
        } else {
            r.preroll.assign(samples, samples + count);
        }
    }
    if (!r.waiting && !r.finished) writeSamples(r, samples, count);

    if (r.running) AudioQueueEnqueueBuffer(queue, buffer, 0, nullptr);
}

// --------------------------------------------------------------------- ui --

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

    const std::vector<Device> devices = inputDevices();
    if (list) {
        std::printf("Audio inputs:\n");
        printDevices(devices, stdout);
        return 0;
    }

    const Device* device = chooseDevice(devices, deviceArg);
    if (!device) {
        if (deviceArg.empty())
            std::fprintf(stderr,
                         "fmrec: couldn't find the FM-1. Connect it with a USB-C data cable and switch it on,\n"
                         "or pick an input with -d. Available inputs:\n");
        else
            std::fprintf(stderr, "fmrec: no input matches \"%s\". Available inputs:\n", deviceArg.c_str());
        printDevices(devices, stderr);
        return 1;
    }
    if (device->sampleRate <= 0) {
        std::fprintf(stderr, "fmrec: %s reports no sample rate\n", device->name.c_str());
        return 1;
    }

    if (outputPath.empty()) {
        mkdir("recordings", 0755);
        char stamp[32];
        const std::time_t now = std::time(nullptr);
        std::strftime(stamp, sizeof(stamp), "%Y%m%d-%H%M%S", std::localtime(&now));
        outputPath = std::string("recordings/fm1-") + stamp + ".wav";
    }

    Recorder rec;
    rec.channels = device->channels;
    rec.bits = static_cast<UInt32>(bits);
    rec.waiting = wait;
    rec.threshold = std::pow(10.0f, static_cast<float>(thresholdDb) / 20.0f);

    // A WAV file's sizes are 32-bit, so stop before the data chunk overflows.
    const uint64_t bytesPerFrame = rec.channels * (rec.bits / 8);
    const uint64_t maxFrames = (0xFFFFFFFFull - 36) / bytesPerFrame;
    const uint64_t wantedFrames = seconds > 0 ? static_cast<uint64_t>(seconds * device->sampleRate + 0.5) : maxFrames;
    rec.frameLimit = std::min(wantedFrames, maxFrames);

    rec.file = std::fopen(outputPath.c_str(), "wb");
    if (!rec.file) {
        std::fprintf(stderr, "fmrec: can't write %s: %s\n", outputPath.c_str(), std::strerror(errno));
        return 1;
    }
    const auto sampleRate = static_cast<uint32_t>(device->sampleRate + 0.5);
    writeHeader(rec.file, sampleRate, static_cast<uint16_t>(rec.channels), static_cast<uint16_t>(rec.bits), 0);

    AudioStreamBasicDescription format{};
    format.mSampleRate = device->sampleRate;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    format.mChannelsPerFrame = rec.channels;
    format.mBitsPerChannel = 32;
    format.mBytesPerFrame = rec.channels * sizeof(float);
    format.mFramesPerPacket = 1;
    format.mBytesPerPacket = format.mBytesPerFrame;

    auto fail = [&](const char* what, OSStatus status) {
        std::fprintf(stderr, "fmrec: %s failed (error %d)\n", what, static_cast<int>(status));
        std::fclose(rec.file);
        std::remove(outputPath.c_str());
        return 1;
    };

    AudioQueueRef queue = nullptr;
    OSStatus status = AudioQueueNewInput(&format, onInput, &rec, nullptr, nullptr, 0, &queue);
    if (status != noErr) return fail("opening the audio input", status);

    CFStringRef uid = CFStringCreateWithCString(nullptr, device->uid.c_str(), kCFStringEncodingUTF8);
    status = AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid));
    CFRelease(uid);
    if (status != noErr) return fail("selecting the device", status);

    const UInt32 bufferBytes = static_cast<UInt32>(device->sampleRate / 50) * format.mBytesPerFrame;  // ~20 ms
    for (int i = 0; i < 4; ++i) {
        AudioQueueBufferRef buffer = nullptr;
        status = AudioQueueAllocateBuffer(queue, bufferBytes, &buffer);
        if (status == noErr) status = AudioQueueEnqueueBuffer(queue, buffer, 0, nullptr);
        if (status != noErr) return fail("allocating audio buffers", status);
    }

    std::signal(SIGINT, onSignal);
    std::signal(SIGTERM, onSignal);

    rec.running = true;
    status = AudioQueueStart(queue, nullptr);
    if (status != noErr) return fail("starting the recording", status);

    const bool keyboard = isatty(STDIN_FILENO);
    const bool showMeter = isatty(STDERR_FILENO);
    std::fprintf(stderr, "Recording %s (%u ch, %.0f Hz, %d-bit) to %s\n", device->name.c_str(), rec.channels,
                 device->sampleRate, bits, outputPath.c_str());
    if (seconds > 0) std::fprintf(stderr, "Stops after %g s%s.\n", seconds, keyboard ? ", or press Enter" : "");
    else std::fprintf(stderr, "Press %s to stop.\n", keyboard ? "Enter" : "Ctrl+C");

    float shown = 0;
    while (!interrupted && !rec.finished && !rec.writeFailed) {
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
        if (showMeter) {
            shown = std::max(rec.meterPeak.exchange(0), shown * 0.8f);  // fast attack, slow decay
            drawMeter(rec.waiting, rec.frames / device->sampleRate, shown, rec.overallPeak >= 1.0f);
        }
    }

    rec.running = false;
    AudioQueueStop(queue, true);
    AudioQueueDispose(queue, true);
    if (showMeter) std::fprintf(stderr, "\r\033[K");

    const uint64_t frames = rec.frames;
    std::fseek(rec.file, 0, SEEK_SET);
    writeHeader(rec.file, sampleRate, static_cast<uint16_t>(rec.channels), static_cast<uint16_t>(rec.bits),
                static_cast<uint32_t>(frames * bytesPerFrame));
    const bool closed = std::fclose(rec.file) == 0;

    if (rec.writeFailed || !closed) {
        std::fprintf(stderr, "fmrec: writing %s failed (disk full?). The file may be incomplete.\n", outputPath.c_str());
        return 1;
    }
    if (frames == 0) {
        std::remove(outputPath.c_str());
        std::fprintf(stderr, rec.waiting ? "No sound reached the threshold, so nothing was saved.\n"
                                         : "Nothing was recorded.\n");
        return 1;
    }

    const float peak = rec.overallPeak;
    std::fprintf(stderr, "Saved %s (%.1f s", outputPath.c_str(), frames / device->sampleRate);
    if (peak > 0) std::fprintf(stderr, ", peak %.1f dB)\n", 20.0f * std::log10(peak));
    else std::fprintf(stderr, ")\n");

    if (peak <= 0)
        std::fprintf(stderr,
                     "Warning: the recording is pure silence. Check that your terminal app is allowed under\n"
                     "System Settings > Privacy & Security > Microphone, and that the synth's volume is up.\n");
    else if (peak >= 1.0f)
        std::fprintf(stderr, "Warning: the signal clipped. Turn the synth's volume down a little.\n");
    return 0;
}
