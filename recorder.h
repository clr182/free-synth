// The fmrec recording engine: finds audio inputs and records one to a WAV file.
//
// This is a plain C interface so that both front-ends can use it: the
// command-line tool (main.cpp) and the Mac app (ui/, written in Swift).

#ifndef FMREC_RECORDER_H
#define FMREC_RECORDER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---- Devices ---------------------------------------------------------------
//
// fmr_scan_devices() takes a snapshot of the audio inputs and returns how many
// there are. The other device functions read that snapshot by index, and the
// strings they return stay valid until the next scan. Call these from one
// thread only.

int fmr_scan_devices(void);
const char* fmr_device_name(int index);
const char* fmr_device_uid(int index);
int fmr_device_channels(int index);
double fmr_device_sample_rate(int index);
bool fmr_device_is_usb(int index);

// Seconds the device reports between sound arriving and its samples being
// timestamped. Used to line a new recording up with tracks already playing.
double fmr_device_input_latency(int index);

// Index of the FM-1, or -1 if it isn't connected. Matches on the device name,
// then falls back to the only USB input if there is exactly one. It never
// returns a microphone.
int fmr_find_synth(void);

// Index of the device matching a list number ("2") or part of a name
// ("scarlett"), or -1 if nothing matches.
int fmr_find_device(const char* name_or_number);

// ---- Recording -------------------------------------------------------------

typedef struct FMRRecording FMRRecording;

typedef struct {
    const char* device_uid;  // from fmr_device_uid()
    const char* path;        // WAV file to write
    int bits;                // 16 or 24
    double seconds;          // stop after this long; 0 for no limit
    bool wait_for_sound;     // start writing at the first sound, not immediately
    double threshold_db;     // level that counts as sound, such as -50
    uint64_t start_host_time;  // drop input captured before this host time
                               // (mach_absolute_time units); 0 to start at once
} FMROptions;

typedef struct {
    bool waiting;       // armed by wait_for_sound and not yet triggered
    bool finished;      // reached the time limit; call fmr_stop()
    bool write_failed;  // the file couldn't be written (disk full?)
    double seconds;     // length recorded so far
    float level;        // peak since the last fmr_status() call; 1.0 is full scale
    float peak;         // highest peak of the whole recording
    uint64_t first_host_time;  // host time of the first sample in the file;
                               // 0 until something has been written
} FMRStatus;

// Starts recording. Returns NULL on failure and puts the reason in `error`.
FMRRecording* fmr_start(const FMROptions* options, char* error, size_t error_size);

// Progress and input level. Cheap enough to call many times a second.
FMRStatus fmr_status(FMRRecording* recording);

// Waveform overview of what has been written so far: one value per
// 1/FMR_PEAKS_PER_SECOND of a second, each the loudest sample in that slice
// across all channels. Copies up to `capacity` values starting at index
// `from` and returns how many were copied.
#define FMR_PEAKS_PER_SECOND 100
int fmr_read_peaks(FMRRecording* recording, int from, float* out, int capacity);

// Stops, finishes the file, and frees the recording. If nothing was recorded
// (seconds == 0 in the result), the empty file is deleted.
FMRStatus fmr_stop(FMRRecording* recording);

#ifdef __cplusplus
}
#endif

#endif
