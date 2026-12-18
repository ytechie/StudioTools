#ifndef StudioToolsAudioDriver_h
#define StudioToolsAudioDriver_h

#include <CoreAudio/AudioServerPlugIn.h>

/// StudioTools Stereo: a 2-channel, output-only virtual device with standard volume
/// and mute controls. It never plays or stores samples (writes are discarded); the
/// StudioTools app reads what apps send it through a private process tap, applies
/// the volume and mute here exactly once, and plays it through the two screens.

#define STUDIOTOOLS_DEVICE_UID "local.StudioTools.VirtualOutput"
#define STUDIOTOOLS_DEVICE_NAME "StudioTools Stereo"

enum {
    kStudioToolsObjectPlugIn = kAudioObjectPlugInObject,
    kStudioToolsObjectDevice = 2,
    kStudioToolsObjectStream = 3,
    kStudioToolsObjectVolume = 4,
    kStudioToolsObjectMute = 5,
};

#define STUDIOTOOLS_SAMPLE_RATE 48000.0
#define STUDIOTOOLS_CHANNELS 2
#define STUDIOTOOLS_ZERO_TIMESTAMP_PERIOD 16384
#define STUDIOTOOLS_MIN_DB (-96.0f)
#define STUDIOTOOLS_DEFAULT_VOLUME 0.5f

/// CFPlugIn factory named in the bundle's Info.plist.
void *_Nullable StudioToolsAudio_Create(CFAllocatorRef _Nullable allocator, CFUUIDRef _Nonnull requestedTypeUUID);

/// Volume curve: dB = 40·log10(scalar), floored at STUDIOTOOLS_MIN_DB (scalar 0 is -96 dB).
Float32 StudioToolsAudio_ScalarToDecibels(Float32 scalar);
Float32 StudioToolsAudio_DecibelsToScalar(Float32 decibels);

#endif
