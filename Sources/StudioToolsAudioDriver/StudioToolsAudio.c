// StudioTools Stereo virtual output (AudioServerPlugIn).
//
// One device, one 2-channel Float32 output stream, a main-element volume control and a
// mute control. Output samples are accepted and discarded: the device has no input
// stream, keeps no ring buffer and shares nothing with other processes. Volume and
// mute are plain state that macOS (Control Center, volume keys, Sound settings) and the
// StudioTools app read and write through the standard HAL properties; the app applies
// them once in its own mixer. Settings persist through the host's per-plug-in storage.

#include "StudioToolsAudioDriver.h"

#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stddef.h>
#include <string.h>

#pragma mark State

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static AudioServerPlugInHostRef gHost = NULL;
static UInt32 gRefCount = 0;

static Float32 gVolume = STUDIOTOOLS_DEFAULT_VOLUME;
static Boolean gMuted = false;

static UInt32 gIOCount = 0;
static UInt64 gAnchorHostTime = 0;
static UInt64 gTimeStampCount = 0;
static Float64 gHostTicksPerFrame = 0;

static CFStringRef const kStorageVolume = CFSTR("volume");
static CFStringRef const kStorageMute = CFSTR("mute");

#pragma mark Volume curve

Float32 StudioToolsAudio_ScalarToDecibels(Float32 scalar) {
    if (!(scalar > 0)) return STUDIOTOOLS_MIN_DB;
    if (scalar > 1) scalar = 1;
    Float32 db = 40.0f * log10f(scalar);
    return db < STUDIOTOOLS_MIN_DB ? STUDIOTOOLS_MIN_DB : db;
}

Float32 StudioToolsAudio_DecibelsToScalar(Float32 decibels) {
    if (!(decibels > STUDIOTOOLS_MIN_DB)) return 0;
    if (decibels > 0) decibels = 0;
    return powf(10.0f, decibels / 40.0f);
}

static Float32 ClampScalar(Float32 v) {
    if (!(v > 0)) return 0; // also maps NaN to 0
    return v > 1 ? 1 : v;
}

#pragma mark Interface forward declarations

static HRESULT ST_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface);
static ULONG ST_AddRef(void *inDriver);
static ULONG ST_Release(void *inDriver);
static OSStatus ST_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus ST_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID);
static OSStatus ST_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus ST_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus ST_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus ST_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo);
static OSStatus ST_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo);
static Boolean ST_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress);
static OSStatus ST_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, Boolean *outIsSettable);
static OSStatus ST_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 *outDataSize);
static OSStatus ST_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData);
static OSStatus ST_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, const void *inData);
static OSStatus ST_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus ST_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus ST_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed);
static OSStatus ST_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean *outWillDo, Boolean *outWillDoInPlace);
static OSStatus ST_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo);
static OSStatus ST_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer, void *ioSecondaryBuffer);
static OSStatus ST_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo);

static AudioServerPlugInDriverInterface gInterface = {
    NULL,
    ST_QueryInterface, ST_AddRef, ST_Release,
    ST_Initialize, ST_CreateDevice, ST_DestroyDevice,
    ST_AddDeviceClient, ST_RemoveDeviceClient,
    ST_PerformDeviceConfigurationChange, ST_AbortDeviceConfigurationChange,
    ST_HasProperty, ST_IsPropertySettable, ST_GetPropertyDataSize, ST_GetPropertyData, ST_SetPropertyData,
    ST_StartIO, ST_StopIO, ST_GetZeroTimeStamp,
    ST_WillDoIOOperation, ST_BeginIOOperation, ST_DoIOOperation, ST_EndIOOperation,
};
static AudioServerPlugInDriverInterface *gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef const gDriverRef = &gInterfacePtr;

#pragma mark Factory and IUnknown

void *StudioToolsAudio_Create(CFAllocatorRef allocator, CFUUIDRef requestedTypeUUID) {
    (void)allocator;
    if (requestedTypeUUID == NULL || !CFEqual(requestedTypeUUID, kAudioServerPlugInTypeUUID)) return NULL;
    return gDriverRef;
}

static HRESULT ST_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
    if (inDriver != gDriverRef || outInterface == NULL) return kAudioHardwareBadObjectError;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (requested == NULL) return kAudioHardwareIllegalOperationError;
    HRESULT result = E_NOINTERFACE;
    if (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID)) {
        pthread_mutex_lock(&gLock);
        ++gRefCount;
        pthread_mutex_unlock(&gLock);
        *outInterface = gDriverRef;
        result = S_OK;
    }
    CFRelease(requested);
    return result;
}

static ULONG ST_AddRef(void *inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gLock);
    if (gRefCount < UINT32_MAX) ++gRefCount;
    ULONG count = gRefCount;
    pthread_mutex_unlock(&gLock);
    return count;
}

static ULONG ST_Release(void *inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gLock);
    if (gRefCount > 0) --gRefCount;
    ULONG count = gRefCount;
    pthread_mutex_unlock(&gLock);
    return count;
}

#pragma mark Basic operations

static void LoadSettings(AudioServerPlugInHostRef host) {
    Float32 volume = STUDIOTOOLS_DEFAULT_VOLUME;
    Boolean muted = false;
    CFPropertyListRef value = NULL;
    if (host->CopyFromStorage(host, kStorageVolume, &value) == 0 && value != NULL) {
        Float32 v;
        if (CFGetTypeID(value) == CFNumberGetTypeID() && CFNumberGetValue((CFNumberRef)value, kCFNumberFloat32Type, &v)) volume = ClampScalar(v);
        CFRelease(value);
    }
    value = NULL;
    if (host->CopyFromStorage(host, kStorageMute, &value) == 0 && value != NULL) {
        if (CFGetTypeID(value) == CFBooleanGetTypeID()) muted = CFBooleanGetValue((CFBooleanRef)value);
        CFRelease(value);
    }
    pthread_mutex_lock(&gLock);
    gVolume = volume;
    gMuted = muted;
    pthread_mutex_unlock(&gLock);
}

static OSStatus ST_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != gDriverRef || inHost == NULL) return kAudioHardwareBadObjectError;
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    pthread_mutex_lock(&gLock);
    gHost = inHost;
    gHostTicksPerFrame = (1e9 / STUDIOTOOLS_SAMPLE_RATE) * (Float64)timebase.denom / (Float64)timebase.numer;
    gIOCount = 0;
    gTimeStampCount = 0;
    pthread_mutex_unlock(&gLock);
    LoadSettings(inHost);
    return kAudioHardwareNoError;
}

static OSStatus ST_CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef desc, const AudioServerPlugInClientInfo *c, AudioObjectID *o) {
    (void)d; (void)desc; (void)c; (void)o;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus ST_DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID id) {
    (void)d; (void)id;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus ST_AddDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo *c) {
    (void)c;
    if (d != gDriverRef) return kAudioHardwareBadObjectError;
    return id == kStudioToolsObjectDevice ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus ST_RemoveDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo *c) {
    (void)c;
    if (d != gDriverRef) return kAudioHardwareBadObjectError;
    return id == kStudioToolsObjectDevice ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus ST_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID id, UInt64 a, void *i) {
    (void)a; (void)i;
    if (d != gDriverRef) return kAudioHardwareBadObjectError;
    return id == kStudioToolsObjectDevice ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus ST_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID id, UInt64 a, void *i) {
    (void)a; (void)i;
    if (d != gDriverRef) return kAudioHardwareBadObjectError;
    return id == kStudioToolsObjectDevice ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

#pragma mark Property helpers

static AudioStreamBasicDescription StreamFormat(void) {
    AudioStreamBasicDescription f;
    memset(&f, 0, sizeof f);
    f.mSampleRate = STUDIOTOOLS_SAMPLE_RATE;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = 4 * STUDIOTOOLS_CHANNELS;
    f.mFramesPerPacket = 1;
    f.mBytesPerFrame = 4 * STUDIOTOOLS_CHANNELS;
    f.mChannelsPerFrame = STUDIOTOOLS_CHANNELS;
    f.mBitsPerChannel = 32;
    return f;
}

static UInt32 ChannelLayoutSize(void) {
    return (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + STUDIOTOOLS_CHANNELS * sizeof(AudioChannelDescription));
}

/// Objects owned by `id` in `scope`. Returns the count written (at most `max`).
static UInt32 OwnedObjects(AudioObjectID id, AudioObjectPropertyScope scope, AudioObjectID *out, UInt32 max) {
    AudioObjectID list[3];
    UInt32 n = 0;
    switch (id) {
    case kStudioToolsObjectPlugIn:
        list[n++] = kStudioToolsObjectDevice;
        break;
    case kStudioToolsObjectDevice:
        if (scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeOutput) {
            list[n++] = kStudioToolsObjectStream;
            list[n++] = kStudioToolsObjectVolume;
            list[n++] = kStudioToolsObjectMute;
        }
        break;
    default:
        break;
    }
    UInt32 count = n < max ? n : max;
    if (out != NULL) memcpy(out, list, count * sizeof(AudioObjectID));
    return n;
}

static UInt32 Streams(AudioObjectPropertyScope scope, AudioObjectID *out, UInt32 max) {
    if (scope == kAudioObjectPropertyScopeInput) return 0;
    if (out != NULL && max > 0) out[0] = kStudioToolsObjectStream;
    return 1;
}

static Boolean IsObject(AudioObjectID id) {
    return id == kStudioToolsObjectPlugIn || id == kStudioToolsObjectDevice || id == kStudioToolsObjectStream || id == kStudioToolsObjectVolume || id == kStudioToolsObjectMute;
}

/// Size of a property's data, or 0 if `id` doesn't have it.
static UInt32 PropertySize(AudioObjectID id, const AudioObjectPropertyAddress *a, UInt32 qualifierSize) {
    (void)qualifierSize;
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
        return sizeof(AudioClassID);
    case kAudioObjectPropertyOwner:
        return sizeof(AudioObjectID);
    case kAudioObjectPropertyOwnedObjects:
        return OwnedObjects(id, a->mScope, NULL, 0) * (UInt32)sizeof(AudioObjectID);
    default:
        break;
    }
    switch (id) {
    case kStudioToolsObjectPlugIn:
        switch (a->mSelector) {
        case kAudioObjectPropertyManufacturer:
        case kAudioPlugInPropertyResourceBundle:
            return sizeof(CFStringRef);
        case kAudioPlugInPropertyDeviceList:
            return sizeof(AudioObjectID);
        case kAudioPlugInPropertyTranslateUIDToDevice:
            return sizeof(AudioObjectID);
        }
        return 0;
    case kStudioToolsObjectDevice:
        switch (a->mSelector) {
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
            return sizeof(CFStringRef);
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyZeroTimeStampPeriod:
            return sizeof(UInt32);
        case kAudioDevicePropertyRelatedDevices:
            return sizeof(AudioObjectID);
        case kAudioDevicePropertyStreams:
            return Streams(a->mScope, NULL, 0) * (UInt32)sizeof(AudioObjectID);
        case kAudioObjectPropertyControlList:
            return 2 * sizeof(AudioObjectID);
        case kAudioDevicePropertyNominalSampleRate:
            return sizeof(Float64);
        case kAudioDevicePropertyAvailableNominalSampleRates:
            return sizeof(AudioValueRange);
        case kAudioDevicePropertyPreferredChannelsForStereo:
            return 2 * sizeof(UInt32);
        case kAudioDevicePropertyPreferredChannelLayout:
            return ChannelLayoutSize();
        }
        return 0;
    case kStudioToolsObjectStream:
        switch (a->mSelector) {
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
            return sizeof(UInt32);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            return sizeof(AudioStreamBasicDescription);
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            return sizeof(AudioStreamRangedDescription);
        }
        return 0;
    case kStudioToolsObjectVolume:
        switch (a->mSelector) {
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
            return sizeof(UInt32);
        case kAudioLevelControlPropertyScalarValue:
        case kAudioLevelControlPropertyDecibelValue:
        case kAudioLevelControlPropertyConvertScalarToDecibels:
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            return sizeof(Float32);
        case kAudioLevelControlPropertyDecibelRange:
            return sizeof(AudioValueRange);
        }
        return 0;
    case kStudioToolsObjectMute:
        switch (a->mSelector) {
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
        case kAudioBooleanControlPropertyValue:
            return sizeof(UInt32);
        }
        return 0;
    }
    return 0;
}

static Boolean IsBasic(AudioObjectPropertySelector s) {
    return s == kAudioObjectPropertyBaseClass || s == kAudioObjectPropertyClass || s == kAudioObjectPropertyOwner || s == kAudioObjectPropertyOwnedObjects;
}

#pragma mark Property operations

static Boolean ST_HasProperty(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a) {
    (void)pid;
    if (d != gDriverRef || a == NULL || !IsObject(id)) return false;
    if (IsBasic(a->mSelector)) return true;
    // Translate takes a qualifier; everything else is known by size.
    if (id == kStudioToolsObjectPlugIn && a->mSelector == kAudioPlugInPropertyTranslateUIDToDevice) return true;
    // An empty list (no input streams) is still a property the HAL may ask about.
    if (id == kStudioToolsObjectDevice && a->mSelector == kAudioDevicePropertyStreams) return true;
    return PropertySize(id, a, 0) > 0;
}

static OSStatus ST_IsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a, Boolean *out) {
    if (d != gDriverRef || !IsObject(id)) return kAudioHardwareBadObjectError;
    if (a == NULL || out == NULL) return kAudioHardwareIllegalOperationError;
    if (!ST_HasProperty(d, id, pid, a)) return kAudioHardwareUnknownPropertyError;
    *out = (id == kStudioToolsObjectVolume && (a->mSelector == kAudioLevelControlPropertyScalarValue || a->mSelector == kAudioLevelControlPropertyDecibelValue))
        || (id == kStudioToolsObjectMute && a->mSelector == kAudioBooleanControlPropertyValue);
    return kAudioHardwareNoError;
}

static OSStatus ST_GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 *out) {
    (void)q;
    if (d != gDriverRef || !IsObject(id)) return kAudioHardwareBadObjectError;
    if (a == NULL || out == NULL) return kAudioHardwareIllegalOperationError;
    if (!ST_HasProperty(d, id, pid, a)) return kAudioHardwareUnknownPropertyError;
    *out = PropertySize(id, a, qs);
    return kAudioHardwareNoError;
}

#define NEED(type) do { if (inSize < sizeof(type)) return kAudioHardwareBadPropertySizeError; *outSize = sizeof(type); } while (0)
#define PUT(type, value) do { NEED(type); *(type *)out = (value); return kAudioHardwareNoError; } while (0)

static OSStatus GetPlugIn(const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 inSize, UInt32 *outSize, void *out) {
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioPlugInClassID);
    case kAudioObjectPropertyOwner: PUT(AudioObjectID, kAudioObjectUnknown);
    case kAudioObjectPropertyManufacturer: PUT(CFStringRef, CFSTR("StudioTools"));
    case kAudioPlugInPropertyResourceBundle: PUT(CFStringRef, CFSTR(""));
    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyDeviceList: {
        UInt32 max = inSize / sizeof(AudioObjectID);
        UInt32 n = OwnedObjects(kStudioToolsObjectPlugIn, a->mScope, out, max);
        *outSize = (n < max ? n : max) * (UInt32)sizeof(AudioObjectID);
        return kAudioHardwareNoError;
    }
    case kAudioPlugInPropertyTranslateUIDToDevice: {
        if (qs != sizeof(CFStringRef) || q == NULL) return kAudioHardwareBadPropertySizeError;
        CFStringRef uid = *(const CFStringRef *)q;
        Boolean match = uid != NULL && CFGetTypeID(uid) == CFStringGetTypeID() && CFStringCompare(uid, CFSTR(STUDIOTOOLS_DEVICE_UID), 0) == kCFCompareEqualTo;
        PUT(AudioObjectID, match ? kStudioToolsObjectDevice : kAudioObjectUnknown);
    }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus GetDevice(const AudioObjectPropertyAddress *a, UInt32 inSize, UInt32 *outSize, void *out) {
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioDeviceClassID);
    case kAudioObjectPropertyOwner: PUT(AudioObjectID, kStudioToolsObjectPlugIn);
    case kAudioObjectPropertyName: PUT(CFStringRef, CFSTR(STUDIOTOOLS_DEVICE_NAME));
    case kAudioObjectPropertyManufacturer: PUT(CFStringRef, CFSTR("StudioTools"));
    case kAudioDevicePropertyDeviceUID: PUT(CFStringRef, CFSTR(STUDIOTOOLS_DEVICE_UID));
    case kAudioDevicePropertyModelUID: PUT(CFStringRef, CFSTR(STUDIOTOOLS_DEVICE_UID ".model"));
    case kAudioDevicePropertyTransportType: PUT(UInt32, kAudioDeviceTransportTypeVirtual);
    case kAudioDevicePropertyRelatedDevices: PUT(AudioObjectID, kStudioToolsObjectDevice);
    case kAudioDevicePropertyClockDomain: PUT(UInt32, 0);
    case kAudioDevicePropertyDeviceIsAlive: PUT(UInt32, 1);
    case kAudioDevicePropertyDeviceIsRunning: {
        pthread_mutex_lock(&gLock);
        UInt32 running = gIOCount > 0;
        pthread_mutex_unlock(&gLock);
        PUT(UInt32, running);
    }
    case kAudioDevicePropertyDeviceCanBeDefaultDevice: PUT(UInt32, a->mScope == kAudioObjectPropertyScopeInput ? 0 : 1);
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: PUT(UInt32, 0);
    case kAudioDevicePropertyLatency: PUT(UInt32, 0);
    case kAudioDevicePropertySafetyOffset: PUT(UInt32, 0);
    case kAudioDevicePropertyIsHidden: PUT(UInt32, 0);
    case kAudioDevicePropertyZeroTimeStampPeriod: PUT(UInt32, STUDIOTOOLS_ZERO_TIMESTAMP_PERIOD);
    case kAudioDevicePropertyNominalSampleRate: PUT(Float64, STUDIOTOOLS_SAMPLE_RATE);
    case kAudioDevicePropertyAvailableNominalSampleRates: {
        AudioValueRange r = { STUDIOTOOLS_SAMPLE_RATE, STUDIOTOOLS_SAMPLE_RATE };
        PUT(AudioValueRange, r);
    }
    case kAudioObjectPropertyOwnedObjects: {
        UInt32 max = inSize / sizeof(AudioObjectID);
        UInt32 n = OwnedObjects(kStudioToolsObjectDevice, a->mScope, out, max);
        *outSize = (n < max ? n : max) * (UInt32)sizeof(AudioObjectID);
        return kAudioHardwareNoError;
    }
    case kAudioDevicePropertyStreams: {
        UInt32 max = inSize / sizeof(AudioObjectID);
        UInt32 n = Streams(a->mScope, out, max);
        *outSize = (n < max ? n : max) * (UInt32)sizeof(AudioObjectID);
        return kAudioHardwareNoError;
    }
    case kAudioObjectPropertyControlList: {
        AudioObjectID controls[2] = { kStudioToolsObjectVolume, kStudioToolsObjectMute };
        UInt32 n = inSize / sizeof(AudioObjectID);
        if (n > 2) n = 2;
        memcpy(out, controls, n * sizeof(AudioObjectID));
        *outSize = n * (UInt32)sizeof(AudioObjectID);
        return kAudioHardwareNoError;
    }
    case kAudioDevicePropertyPreferredChannelsForStereo: {
        if (inSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        ((UInt32 *)out)[0] = 1;
        ((UInt32 *)out)[1] = 2;
        *outSize = 2 * sizeof(UInt32);
        return kAudioHardwareNoError;
    }
    case kAudioDevicePropertyPreferredChannelLayout: {
        UInt32 size = ChannelLayoutSize();
        if (inSize < size) return kAudioHardwareBadPropertySizeError;
        AudioChannelLayout *layout = (AudioChannelLayout *)out;
        memset(layout, 0, size);
        layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
        layout->mNumberChannelDescriptions = STUDIOTOOLS_CHANNELS;
        layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
        layout->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
        *outSize = size;
        return kAudioHardwareNoError;
    }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus GetStream(const AudioObjectPropertyAddress *a, UInt32 inSize, UInt32 *outSize, void *out) {
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioStreamClassID);
    case kAudioObjectPropertyOwner: PUT(AudioObjectID, kStudioToolsObjectDevice);
    case kAudioObjectPropertyOwnedObjects: *outSize = 0; return kAudioHardwareNoError;
    case kAudioStreamPropertyIsActive: PUT(UInt32, 1);
    case kAudioStreamPropertyDirection: PUT(UInt32, 0); // 0 = output
    case kAudioStreamPropertyTerminalType: PUT(UInt32, kAudioStreamTerminalTypeSpeaker);
    case kAudioStreamPropertyStartingChannel: PUT(UInt32, 1);
    case kAudioStreamPropertyLatency: PUT(UInt32, 0);
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat: PUT(AudioStreamBasicDescription, StreamFormat());
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats: {
        AudioStreamRangedDescription r;
        r.mFormat = StreamFormat();
        r.mSampleRateRange.mMinimum = STUDIOTOOLS_SAMPLE_RATE;
        r.mSampleRateRange.mMaximum = STUDIOTOOLS_SAMPLE_RATE;
        PUT(AudioStreamRangedDescription, r);
    }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus GetVolume(const AudioObjectPropertyAddress *a, UInt32 inSize, UInt32 *outSize, void *out) {
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioLevelControlClassID);
    case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioVolumeControlClassID);
    case kAudioObjectPropertyOwner: PUT(AudioObjectID, kStudioToolsObjectDevice);
    case kAudioObjectPropertyOwnedObjects: *outSize = 0; return kAudioHardwareNoError;
    case kAudioControlPropertyScope: PUT(AudioObjectPropertyScope, kAudioObjectPropertyScopeOutput);
    case kAudioControlPropertyElement: PUT(AudioObjectPropertyElement, kAudioObjectPropertyElementMain);
    case kAudioLevelControlPropertyScalarValue: {
        pthread_mutex_lock(&gLock);
        Float32 v = gVolume;
        pthread_mutex_unlock(&gLock);
        PUT(Float32, v);
    }
    case kAudioLevelControlPropertyDecibelValue: {
        pthread_mutex_lock(&gLock);
        Float32 v = gVolume;
        pthread_mutex_unlock(&gLock);
        PUT(Float32, StudioToolsAudio_ScalarToDecibels(v));
    }
    case kAudioLevelControlPropertyDecibelRange: {
        AudioValueRange r = { STUDIOTOOLS_MIN_DB, 0 };
        PUT(AudioValueRange, r);
    }
    case kAudioLevelControlPropertyConvertScalarToDecibels:
        NEED(Float32);
        *(Float32 *)out = StudioToolsAudio_ScalarToDecibels(ClampScalar(*(Float32 *)out));
        return kAudioHardwareNoError;
    case kAudioLevelControlPropertyConvertDecibelsToScalar:
        NEED(Float32);
        *(Float32 *)out = StudioToolsAudio_DecibelsToScalar(*(Float32 *)out);
        return kAudioHardwareNoError;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus GetMute(const AudioObjectPropertyAddress *a, UInt32 inSize, UInt32 *outSize, void *out) {
    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioBooleanControlClassID);
    case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioMuteControlClassID);
    case kAudioObjectPropertyOwner: PUT(AudioObjectID, kStudioToolsObjectDevice);
    case kAudioObjectPropertyOwnedObjects: *outSize = 0; return kAudioHardwareNoError;
    case kAudioControlPropertyScope: PUT(AudioObjectPropertyScope, kAudioObjectPropertyScopeOutput);
    case kAudioControlPropertyElement: PUT(AudioObjectPropertyElement, kAudioObjectPropertyElementMain);
    case kAudioBooleanControlPropertyValue: {
        pthread_mutex_lock(&gLock);
        UInt32 v = gMuted ? 1 : 0;
        pthread_mutex_unlock(&gLock);
        PUT(UInt32, v);
    }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus ST_GetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 inSize, UInt32 *outSize, void *out) {
    (void)pid;
    if (d != gDriverRef || !IsObject(id)) return kAudioHardwareBadObjectError;
    if (a == NULL || outSize == NULL || (out == NULL && inSize > 0)) return kAudioHardwareIllegalOperationError;
    *outSize = 0;
    switch (id) {
    case kStudioToolsObjectPlugIn: return GetPlugIn(a, qs, q, inSize, outSize, out);
    case kStudioToolsObjectDevice: return GetDevice(a, inSize, outSize, out);
    case kStudioToolsObjectStream: return GetStream(a, inSize, outSize, out);
    case kStudioToolsObjectVolume: return GetVolume(a, inSize, outSize, out);
    case kStudioToolsObjectMute: return GetMute(a, inSize, outSize, out);
    }
    return kAudioHardwareBadObjectError;
}

static void Persist(CFStringRef key, CFPropertyListRef value) {
    AudioServerPlugInHostRef host = gHost;
    if (host != NULL && value != NULL) host->WriteToStorage(host, key, value);
}

static OSStatus ST_SetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 inSize, const void *in) {
    (void)qs; (void)q;
    if (d != gDriverRef || !IsObject(id)) return kAudioHardwareBadObjectError;
    if (a == NULL || in == NULL) return kAudioHardwareIllegalOperationError;
    Boolean settable = false;
    OSStatus status = ST_IsPropertySettable(d, id, pid, a, &settable);
    if (status != kAudioHardwareNoError) return status;
    if (!settable) return kAudioHardwareUnsupportedOperationError;

    if (id == kStudioToolsObjectVolume) {
        if (inSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
        Float32 requested = *(const Float32 *)in;
        Float32 scalar = a->mSelector == kAudioLevelControlPropertyScalarValue ? ClampScalar(requested) : StudioToolsAudio_DecibelsToScalar(requested);
        pthread_mutex_lock(&gLock);
        Boolean changed = scalar != gVolume;
        gVolume = scalar;
        pthread_mutex_unlock(&gLock);
        if (changed) {
            CFNumberRef n = CFNumberCreate(NULL, kCFNumberFloat32Type, &scalar);
            Persist(kStorageVolume, n);
            if (n != NULL) CFRelease(n);
            AudioObjectPropertyAddress changes[2] = {
                { kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
                { kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
            };
            if (gHost != NULL) gHost->PropertiesChanged(gHost, kStudioToolsObjectVolume, 2, changes);
        }
        return kAudioHardwareNoError;
    }
    if (id == kStudioToolsObjectMute) {
        if (inSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        Boolean muted = *(const UInt32 *)in != 0;
        pthread_mutex_lock(&gLock);
        Boolean changed = muted != gMuted;
        gMuted = muted;
        pthread_mutex_unlock(&gLock);
        if (changed) {
            Persist(kStorageMute, muted ? kCFBooleanTrue : kCFBooleanFalse);
            AudioObjectPropertyAddress change = { kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
            if (gHost != NULL) gHost->PropertiesChanged(gHost, kStudioToolsObjectMute, 1, &change);
        }
        return kAudioHardwareNoError;
    }
    return kAudioHardwareUnsupportedOperationError;
}

#pragma mark IO

static OSStatus ST_StartIO(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client) {
    (void)client;
    if (d != gDriverRef || id != kStudioToolsObjectDevice) return kAudioHardwareBadObjectError;
    Boolean started = false;
    pthread_mutex_lock(&gLock);
    if (gIOCount == UINT32_MAX) {
        pthread_mutex_unlock(&gLock);
        return kAudioHardwareIllegalOperationError;
    }
    if (gIOCount++ == 0) {
        gAnchorHostTime = mach_absolute_time();
        gTimeStampCount = 0;
        started = true;
    }
    pthread_mutex_unlock(&gLock);
    if (started && gHost != NULL) {
        AudioObjectPropertyAddress change = { kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        gHost->PropertiesChanged(gHost, kStudioToolsObjectDevice, 1, &change);
    }
    return kAudioHardwareNoError;
}

static OSStatus ST_StopIO(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client) {
    (void)client;
    if (d != gDriverRef || id != kStudioToolsObjectDevice) return kAudioHardwareBadObjectError;
    Boolean stopped = false;
    pthread_mutex_lock(&gLock);
    if (gIOCount == 0) {
        pthread_mutex_unlock(&gLock);
        return kAudioHardwareIllegalOperationError;
    }
    stopped = --gIOCount == 0;
    pthread_mutex_unlock(&gLock);
    if (stopped && gHost != NULL) {
        AudioObjectPropertyAddress change = { kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        gHost->PropertiesChanged(gHost, kStudioToolsObjectDevice, 1, &change);
    }
    return kAudioHardwareNoError;
}

static OSStatus ST_GetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client, Float64 *sampleTime, UInt64 *hostTime, UInt64 *seed) {
    (void)client;
    if (d != gDriverRef || id != kStudioToolsObjectDevice) return kAudioHardwareBadObjectError;
    if (sampleTime == NULL || hostTime == NULL || seed == NULL) return kAudioHardwareIllegalOperationError;
    pthread_mutex_lock(&gLock);
    Float64 ticksPerPeriod = gHostTicksPerFrame * STUDIOTOOLS_ZERO_TIMESTAMP_PERIOD;
    UInt64 now = mach_absolute_time();
    while (gAnchorHostTime + (UInt64)((Float64)(gTimeStampCount + 1) * ticksPerPeriod) <= now) ++gTimeStampCount;
    *sampleTime = (Float64)gTimeStampCount * STUDIOTOOLS_ZERO_TIMESTAMP_PERIOD;
    *hostTime = gAnchorHostTime + (UInt64)((Float64)gTimeStampCount * ticksPerPeriod);
    *seed = 1;
    pthread_mutex_unlock(&gLock);
    return kAudioHardwareNoError;
}

static OSStatus ST_WillDoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client, UInt32 op, Boolean *willDo, Boolean *inPlace) {
    (void)client;
    if (d != gDriverRef || id != kStudioToolsObjectDevice) return kAudioHardwareBadObjectError;
    if (willDo == NULL || inPlace == NULL) return kAudioHardwareIllegalOperationError;
    *willDo = op == kAudioServerPlugInIOOperationWriteMix;
    *inPlace = true;
    return kAudioHardwareNoError;
}

static OSStatus ST_BeginIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 c, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *info) {
    (void)c; (void)op; (void)n; (void)info;
    return d == gDriverRef && id == kStudioToolsObjectDevice ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

/// The mix is discarded: nothing is played, stored or looped back here.
static OSStatus ST_DoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, AudioObjectID stream, UInt32 c, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *info, void *main, void *secondary) {
    (void)c; (void)op; (void)n; (void)info; (void)main; (void)secondary;
    if (d != gDriverRef || id != kStudioToolsObjectDevice) return kAudioHardwareBadObjectError;
    return stream == kStudioToolsObjectStream ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus ST_EndIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 c, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *info) {
    (void)c; (void)op; (void)n; (void)info;
    return d == gDriverRef && id == kStudioToolsObjectDevice ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}
