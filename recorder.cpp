// The fmrec recording engine. See recorder.h for the interface.
//
// The FM-1 shows up over USB-C as a class-compliant audio device, so this
// captures its digital output directly through CoreAudio. No dependencies.

#include "recorder.h"

#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreAudio/HostTime.h>
#include <CoreFoundation/CoreFoundation.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cerrno>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

namespace {

// ---------------------------------------------------------------- devices --

struct Device {
    AudioDeviceID id = 0;
    std::string name;
    std::string uid;
    UInt32 channels = 0;
    double sampleRate = 0;
    double inputLatency = 0;  // seconds
    bool usb = false;
};

std::vector<Device> snapshot;

std::string toString(CFStringRef s) {
    if (!s) return "";
    CFIndex size = CFStringGetMaximumSizeForEncoding(CFStringGetLength(s), kCFStringEncodingUTF8) + 1;
    std::string out(static_cast<size_t>(size), '\0');
    if (!CFStringGetCString(s, out.data(), size, kCFStringEncodingUTF8)) return "";
    out.resize(std::strlen(out.c_str()));
    return out;
}

std::string stringProperty(AudioDeviceID id, AudioObjectPropertySelector selector) {
    AudioObjectPropertyAddress addr{selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFStringRef value = nullptr;
    UInt32 size = sizeof(value);
    if (AudioObjectGetPropertyData(id, &addr, 0, nullptr, &size, &value) != noErr || !value) return "";
    std::string out = toString(value);
    CFRelease(value);
    return out;
}

UInt32 inputChannelCount(AudioDeviceID id) {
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

UInt32 uintProperty(AudioObjectID id, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress addr{selector, scope, kAudioObjectPropertyElementMain};
    UInt32 value = 0;
    UInt32 size = sizeof(value);
    if (AudioObjectGetPropertyData(id, &addr, 0, nullptr, &size, &value) != noErr) return 0;
    return value;
}

// Device latency + safety offset + the first input stream's own latency, in frames.
UInt32 inputLatencyFrames(AudioDeviceID id) {
    UInt32 frames = uintProperty(id, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput) +
                    uintProperty(id, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeInput);

    AudioObjectPropertyAddress streams{kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput,
                                       kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(id, &streams, 0, nullptr, &size) == noErr && size >= sizeof(AudioStreamID)) {
        std::vector<AudioStreamID> ids(size / sizeof(AudioStreamID));
        if (AudioObjectGetPropertyData(id, &streams, 0, nullptr, &size, ids.data()) == noErr && !ids.empty())
            frames += uintProperty(ids[0], kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal);
    }
    return frames;
}

std::vector<Device> inputDevices() {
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
        if (sampleRate > 0) d.inputLatency = inputLatencyFrames(id) / sampleRate;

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

std::string lower(std::string s) {
    std::transform(s.begin(), s.end(), s.begin(), [](unsigned char c) { return std::tolower(c); });
    return s;
}

const Device* deviceAt(int index) {
    return index >= 0 && static_cast<size_t>(index) < snapshot.size() ? &snapshot[static_cast<size_t>(index)] : nullptr;
}

// ------------------------------------------------------------------- file --

void writeHeader(FILE* f, uint32_t sampleRate, uint16_t channels, uint16_t bits, uint32_t dataBytes) {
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

void raisePeak(std::atomic<float>& target, float value) {
    float current = target.load(std::memory_order_relaxed);
    while (value > current && !target.compare_exchange_weak(current, value, std::memory_order_relaxed)) {
    }
}

}  // namespace

// -------------------------------------------------------------- recording --

struct FMRRecording {
    AudioQueueRef queue = nullptr;
    FILE* file = nullptr;
    std::string path;
    double sampleRate = 0;
    UInt32 channels = 2;
    UInt32 bits = 24;
    uint64_t frameLimit = 0;
    uint64_t startHost = 0;  // input before this host time is dropped; 0 for none
    bool pastStart = false;

    std::atomic<uint64_t> frames{0};
    std::atomic<uint64_t> firstHost{0};  // host time of the first sample written
    std::atomic<float> levelPeak{0};    // peak since fmr_status() last read it
    std::atomic<float> overallPeak{0};
    std::atomic<bool> waiting{false};   // armed, not yet triggered by sound
    std::atomic<bool> finished{false};  // hit the time limit
    std::atomic<bool> running{false};
    std::atomic<bool> writeFailed{false};

    float threshold = 0;
    std::vector<float> preroll;  // buffer before the trigger, so attacks aren't cut off
    uint64_t prerollHost = 0;
    std::vector<uint8_t> scratch;

    // Waveform overview, filled as samples are written.
    std::mutex peaksLock;
    std::vector<float> peaks;
    UInt32 framesPerPeak = 480;
    UInt32 sliceFrames = 0;
    float slicePeak = 0;
};

namespace {

uint64_t hostTicks(double seconds) {
    return AudioConvertNanosToHostTime(static_cast<UInt64>(seconds * 1e9));
}

// `host` is the host time at which the first of these samples was captured.
void writeSamples(FMRRecording& r, const float* samples, size_t count, uint64_t host) {
    const uint64_t written = r.frames.load(std::memory_order_relaxed);
    const uint64_t frames = std::min<uint64_t>(count / r.channels, r.frameLimit - written);
    count = static_cast<size_t>(frames) * r.channels;
    if (frames == 0) return;
    if (written == 0) r.firstHost = host;

    for (size_t frame = 0; frame < frames; ++frame) {
        for (UInt32 channel = 0; channel < r.channels; ++channel)
            r.slicePeak = std::max(r.slicePeak, std::fabs(samples[frame * r.channels + channel]));
        if (++r.sliceFrames == r.framesPerPeak) {
            std::lock_guard<std::mutex> lock(r.peaksLock);
            r.peaks.push_back(r.slicePeak);
            r.sliceFrames = 0;
            r.slicePeak = 0;
        }
    }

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

float peakOf(const float* samples, size_t count) {
    float peak = 0;
    for (size_t i = 0; i < count; ++i) peak = std::max(peak, std::fabs(samples[i]));
    return peak;
}

void onInput(void* user, AudioQueueRef queue, AudioQueueBufferRef buffer, const AudioTimeStamp* when, UInt32,
             const AudioStreamPacketDescription*) {
    auto& r = *static_cast<FMRRecording*>(user);
    const auto* samples = static_cast<const float*>(buffer->mAudioData);
    size_t frames = buffer->mAudioDataByteSize / sizeof(float) / r.channels;

    float peak = peakOf(samples, frames * r.channels);
    raisePeak(r.levelPeak, peak);

    // Host time at which the first frame of this buffer was captured.
    uint64_t host = (when && (when->mFlags & kAudioTimeStampHostTimeValid)) ? when->mHostTime : 0;
    if (host == 0) host = AudioGetCurrentHostTime() - hostTicks(frames / r.sampleRate);

    // Drop whatever was captured before the requested start, to the sample.
    if (r.startHost != 0 && !r.pastStart) {
        size_t skip = 0;
        if (host < r.startHost) {
            const double early = AudioConvertHostTimeToNanos(r.startHost - host) / 1e9;
            skip = static_cast<size_t>(std::min<double>(static_cast<double>(frames), std::llround(early * r.sampleRate)));
        }
        if (skip < frames) r.pastStart = true;
        samples += skip * r.channels;
        frames -= skip;
        host += hostTicks(skip / r.sampleRate);
        peak = peakOf(samples, frames * r.channels);
    }

    if (frames > 0) {
        const size_t count = frames * r.channels;
        raisePeak(r.overallPeak, peak);
        if (r.waiting) {
            if (peak >= r.threshold) {
                r.waiting = false;
                writeSamples(r, r.preroll.data(), r.preroll.size(), r.prerollHost);
            } else {
                r.preroll.assign(samples, samples + count);
                r.prerollHost = host;
            }
        }
        if (!r.waiting && !r.finished) writeSamples(r, samples, count, host);
    }

    if (r.running) AudioQueueEnqueueBuffer(queue, buffer, 0, nullptr);
}

FMRStatus statusOf(FMRRecording& r) {
    FMRStatus status{};
    status.waiting = r.waiting;
    status.finished = r.finished;
    status.write_failed = r.writeFailed;
    status.seconds = static_cast<double>(r.frames.load()) / r.sampleRate;
    status.level = r.levelPeak.exchange(0);
    status.peak = r.overallPeak;
    status.first_host_time = r.firstHost;
    return status;
}

}  // namespace

// ------------------------------------------------------------- public API --

int fmr_scan_devices(void) {
    snapshot = inputDevices();
    return static_cast<int>(snapshot.size());
}

const char* fmr_device_name(int index) {
    const Device* d = deviceAt(index);
    return d ? d->name.c_str() : "";
}

const char* fmr_device_uid(int index) {
    const Device* d = deviceAt(index);
    return d ? d->uid.c_str() : "";
}

int fmr_device_channels(int index) {
    const Device* d = deviceAt(index);
    return d ? static_cast<int>(d->channels) : 0;
}

double fmr_device_sample_rate(int index) {
    const Device* d = deviceAt(index);
    return d ? d->sampleRate : 0;
}

bool fmr_device_is_usb(int index) {
    const Device* d = deviceAt(index);
    return d && d->usb;
}

double fmr_device_input_latency(int index) {
    const Device* d = deviceAt(index);
    return d ? d->inputLatency : 0;
}

int fmr_find_synth(void) {
    static const char* hints[] = {"fm-1", "fm1", "vave", "sinco"};
    for (size_t i = 0; i < snapshot.size(); ++i) {
        const std::string name = lower(snapshot[i].name);
        for (const char* hint : hints)
            if (name.find(hint) != std::string::npos) return static_cast<int>(i);
    }

    int onlyUsb = -1;
    for (size_t i = 0; i < snapshot.size(); ++i) {
        if (!snapshot[i].usb) continue;
        if (onlyUsb >= 0) return -1;  // several USB inputs: ambiguous
        onlyUsb = static_cast<int>(i);
    }
    return onlyUsb;
}

int fmr_find_device(const char* name_or_number) {
    const std::string wanted = name_or_number ? name_or_number : "";
    if (wanted.empty()) return -1;

    if (std::all_of(wanted.begin(), wanted.end(), [](unsigned char c) { return std::isdigit(c); })) {
        const unsigned long number = std::strtoul(wanted.c_str(), nullptr, 10);
        return number >= 1 && number <= snapshot.size() ? static_cast<int>(number - 1) : -1;
    }

    const std::string needle = lower(wanted);
    for (size_t i = 0; i < snapshot.size(); ++i)
        if (lower(snapshot[i].name) == needle) return static_cast<int>(i);
    for (size_t i = 0; i < snapshot.size(); ++i)
        if (lower(snapshot[i].name).find(needle) != std::string::npos) return static_cast<int>(i);
    return -1;
}

FMRRecording* fmr_start(const FMROptions* options, char* error, size_t error_size) {
    auto fail = [&](FMRRecording* r, const char* format, auto... args) -> FMRRecording* {
        if (error && error_size > 0) std::snprintf(error, error_size, format, args...);
        if (r) {
            if (r->queue) AudioQueueDispose(r->queue, true);
            if (r->file) {
                std::fclose(r->file);
                std::remove(r->path.c_str());
            }
            delete r;
        }
        return nullptr;
    };

    if (!options || !options->device_uid || !options->path) return fail(nullptr, "%s", "no device or file given");
    if (options->bits != 16 && options->bits != 24) return fail(nullptr, "%s", "bit depth must be 16 or 24");

    const std::vector<Device> devices = inputDevices();
    const auto found = std::find_if(devices.begin(), devices.end(),
                                    [&](const Device& d) { return d.uid == options->device_uid; });
    if (found == devices.end()) return fail(nullptr, "%s", "the input device is no longer connected");
    const Device& device = *found;
    if (device.sampleRate <= 0) return fail(nullptr, "%s reports no sample rate", device.name.c_str());

    auto* r = new FMRRecording;
    r->path = options->path;
    r->sampleRate = device.sampleRate;
    r->channels = device.channels;
    r->bits = static_cast<UInt32>(options->bits);
    r->waiting = options->wait_for_sound;
    r->threshold = std::pow(10.0f, static_cast<float>(options->threshold_db) / 20.0f);
    r->startHost = options->start_host_time;
    r->framesPerPeak = std::max<UInt32>(1, static_cast<UInt32>(std::lround(device.sampleRate / FMR_PEAKS_PER_SECOND)));

    // A WAV file's sizes are 32-bit, so stop before the data chunk overflows.
    const uint64_t bytesPerFrame = r->channels * (r->bits / 8);
    const uint64_t maxFrames = (0xFFFFFFFFull - 36) / bytesPerFrame;
    const uint64_t wantedFrames =
        options->seconds > 0 ? static_cast<uint64_t>(options->seconds * device.sampleRate + 0.5) : maxFrames;
    r->frameLimit = std::min(wantedFrames, maxFrames);

    r->file = std::fopen(r->path.c_str(), "wb");
    if (!r->file) return fail(r, "can't write %s: %s", options->path, std::strerror(errno));
    writeHeader(r->file, static_cast<uint32_t>(r->sampleRate + 0.5), static_cast<uint16_t>(r->channels),
                static_cast<uint16_t>(r->bits), 0);

    AudioStreamBasicDescription format{};
    format.mSampleRate = device.sampleRate;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    format.mChannelsPerFrame = r->channels;
    format.mBitsPerChannel = 32;
    format.mBytesPerFrame = r->channels * sizeof(float);
    format.mFramesPerPacket = 1;
    format.mBytesPerPacket = format.mBytesPerFrame;

    OSStatus status = AudioQueueNewInput(&format, onInput, r, nullptr, nullptr, 0, &r->queue);
    if (status != noErr) return fail(r, "opening the audio input failed (error %d)", static_cast<int>(status));

    CFStringRef uid = CFStringCreateWithCString(nullptr, device.uid.c_str(), kCFStringEncodingUTF8);
    status = AudioQueueSetProperty(r->queue, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid));
    CFRelease(uid);
    if (status != noErr) return fail(r, "selecting %s failed (error %d)", device.name.c_str(), static_cast<int>(status));

    const UInt32 bufferBytes = static_cast<UInt32>(device.sampleRate / 50) * format.mBytesPerFrame;  // ~20 ms
    for (int i = 0; i < 4; ++i) {
        AudioQueueBufferRef buffer = nullptr;
        status = AudioQueueAllocateBuffer(r->queue, bufferBytes, &buffer);
        if (status == noErr) status = AudioQueueEnqueueBuffer(r->queue, buffer, 0, nullptr);
        if (status != noErr) return fail(r, "allocating audio buffers failed (error %d)", static_cast<int>(status));
    }

    r->running = true;
    status = AudioQueueStart(r->queue, nullptr);
    if (status != noErr) {
        r->running = false;
        return fail(r, "starting the recording failed (error %d)", static_cast<int>(status));
    }
    return r;
}

FMRStatus fmr_status(FMRRecording* recording) {
    return recording ? statusOf(*recording) : FMRStatus{};
}

int fmr_read_peaks(FMRRecording* recording, int from, float* out, int capacity) {
    if (!recording || !out || from < 0 || capacity <= 0) return 0;
    std::lock_guard<std::mutex> lock(recording->peaksLock);
    const size_t available = recording->peaks.size();
    if (static_cast<size_t>(from) >= available) return 0;
    const size_t count = std::min(available - static_cast<size_t>(from), static_cast<size_t>(capacity));
    std::copy_n(recording->peaks.begin() + from, count, out);
    return static_cast<int>(count);
}

FMRStatus fmr_stop(FMRRecording* recording) {
    if (!recording) return FMRStatus{};
    FMRRecording& r = *recording;

    r.running = false;
    AudioQueueStop(r.queue, true);
    AudioQueueDispose(r.queue, true);

    const uint64_t frames = r.frames;
    const uint64_t bytesPerFrame = r.channels * (r.bits / 8);
    std::fseek(r.file, 0, SEEK_SET);
    writeHeader(r.file, static_cast<uint32_t>(r.sampleRate + 0.5), static_cast<uint16_t>(r.channels),
                static_cast<uint16_t>(r.bits), static_cast<uint32_t>(frames * bytesPerFrame));
    if (std::fclose(r.file) != 0) r.writeFailed = true;
    if (frames == 0) std::remove(r.path.c_str());

    const FMRStatus status = statusOf(r);
    delete recording;
    return status;
}
