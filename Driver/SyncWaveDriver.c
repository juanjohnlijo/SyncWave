// SyncWave virtual audio device (AudioServerPlugIn, loaded by coreaudiod).
//
// Shows up in System Settings › Sound as "SyncWave" (output and input). Whatever
// apps play to its output is looped back, sample-exact, to its input, where the
// SyncWave app picks it up and plays it in sync on the real speakers.
//
// The device is a pure loopback: 32-bit float, stereo, no resampling, no mixing
// of its own. The only processing is the system volume/mute (bypassed at 100%).
//
// Objects: plug-in (1), device (2), input stream (3), output stream (4),
//          output volume (5), output mute (6).

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <math.h>
#include <string.h>

enum {
    kObj_PlugIn = kAudioObjectPlugInObject,
    kObj_Device = 2,
    kObj_InStream = 3,
    kObj_OutStream = 4,
    kObj_Volume = 5,
    kObj_Mute = 6,
};

#define kDeviceUID      "app.unison.SyncWaveDevice"
#define kDeviceModelUID "app.unison.SyncWaveDevice.Model"
#define kChannels       2
#define kRingFrames     65536u               // power of two
#define kZeroPeriod     16384u               // frames between zero time stamps
#define kMinDB          (-64.0f)

static const Float64 kRates[] = { 44100, 48000, 88200, 96000, 176400, 192000 };
#define kNumRates (sizeof(kRates) / sizeof(kRates[0]))

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static AudioServerPlugInHostRef gHost = NULL;
static UInt32 gRefCount = 0;

static Float64 gRate = 48000;
static Float64 gPendingRate = 0;
static UInt32 gIOCount = 0;
static UInt64 gAnchorHost = 0;
static UInt64 gTimestamps = 0;
static Float64 gTicksPerFrame = 0;
static _Atomic float gVolume = 1.0f;        // scalar 0..1
static _Atomic bool gMute = false;
static float gRing[kRingFrames * kChannels];

// ---- helpers --------------------------------------------------------------------

static Float64 ticksPerSecond(void) {
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    return 1e9 * (Float64)tb.denom / (Float64)tb.numer;
}

static float scalarToDB(float s) {
    if (s <= 0) return kMinDB;
    float db = 40.0f * log10f(s); // gain = s^2: perceptually even slider
    return db < kMinDB ? kMinDB : db;
}
static float dbToScalar(float db) {
    if (db <= kMinDB) return 0;
    if (db > 0) db = 0;
    return powf(10.0f, db / 40.0f);
}

static AudioStreamBasicDescription formatFor(Float64 rate) {
    AudioStreamBasicDescription f = {0};
    f.mSampleRate = rate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = 4 * kChannels;
    f.mFramesPerPacket = 1;
    f.mBytesPerFrame = 4 * kChannels;
    f.mChannelsPerFrame = kChannels;
    f.mBitsPerChannel = 32;
    return f;
}

static void notify(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope) {
    if (!gHost) return;
    AudioObjectPropertyAddress a = { sel, scope, kAudioObjectPropertyElementMain };
    gHost->PropertiesChanged(gHost, obj, 1, &a);
}

#define NEED(sz) do { if (inDataSize < (sz)) return kAudioHardwareBadPropertySizeError; } while (0)
#define PUT(T, v) do { NEED(sizeof(T)); *(T *)outData = (v); *outDataSize = sizeof(T); } while (0)

// ---- COM boilerplate --------------------------------------------------------------

static HRESULT QueryInterface(void *self, REFIID iid, LPVOID *out);
static ULONG AddRef(void *self);
static ULONG Release(void *self);
static OSStatus Initialize(AudioServerPlugInDriverRef d, AudioServerPlugInHostRef host);
static OSStatus CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef desc, const AudioServerPlugInClientInfo *c, AudioObjectID *out) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID dev) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus AddDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID dev, const AudioServerPlugInClientInfo *c) { return 0; }
static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID dev, const AudioServerPlugInClientInfo *c) { return 0; }
static OSStatus PerformConfigChange(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt64 action, void *info);
static OSStatus AbortConfigChange(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt64 action, void *info) { gPendingRate = 0; return 0; }
static Boolean HasProperty(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a);
static OSStatus IsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, Boolean *out);
static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 *out);
static OSStatus GetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 inDataSize, UInt32 *outDataSize, void *outData);
static OSStatus SetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 size, const void *data);
static OSStatus StartIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client);
static OSStatus StopIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client);
static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, Float64 *st, UInt64 *ht, UInt64 *seed);
static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, UInt32 op, Boolean *will, Boolean *inPlace);
static OSStatus BeginIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *ci) { return 0; }
static OSStatus DoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, AudioObjectID stream, UInt32 client, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *ci, void *main, void *secondary);
static OSStatus EndIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *ci) { return 0; }

static AudioServerPlugInDriverInterface gInterface = {
    NULL, QueryInterface, AddRef, Release, Initialize, CreateDevice, DestroyDevice,
    AddDeviceClient, RemoveDeviceClient, PerformConfigChange, AbortConfigChange,
    HasProperty, IsPropertySettable, GetPropertyDataSize, GetPropertyData, SetPropertyData,
    StartIO, StopIO, GetZeroTimeStamp, WillDoIOOperation, BeginIOOperation, DoIOOperation, EndIOOperation,
};
static AudioServerPlugInDriverInterface *gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriver = &gInterfacePtr;

void *SyncWave_Create(CFAllocatorRef alloc, CFUUIDRef type) {
    if (!CFEqual(type, kAudioServerPlugInTypeUUID)) return NULL;
    return gDriver;
}

static HRESULT QueryInterface(void *self, REFIID iid, LPVOID *out) {
    CFUUIDRef req = CFUUIDCreateFromUUIDBytes(NULL, iid);
    HRESULT r = E_NOINTERFACE;
    if (CFEqual(req, IUnknownUUID) || CFEqual(req, kAudioServerPlugInDriverInterfaceUUID)) {
        pthread_mutex_lock(&gLock); gRefCount++; pthread_mutex_unlock(&gLock);
        *out = gDriver; r = S_OK;
    }
    CFRelease(req);
    return r;
}
static ULONG AddRef(void *self) { pthread_mutex_lock(&gLock); ULONG r = ++gRefCount; pthread_mutex_unlock(&gLock); return r; }
static ULONG Release(void *self) { pthread_mutex_lock(&gLock); if (gRefCount) gRefCount--; ULONG r = gRefCount; pthread_mutex_unlock(&gLock); return r; }

static OSStatus Initialize(AudioServerPlugInDriverRef d, AudioServerPlugInHostRef host) {
    gHost = host;
    gTicksPerFrame = ticksPerSecond() / gRate;
    return 0;
}

static OSStatus PerformConfigChange(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt64 action, void *info) {
    pthread_mutex_lock(&gLock);
    if (gPendingRate > 0) { gRate = gPendingRate; gTicksPerFrame = ticksPerSecond() / gRate; }
    gPendingRate = 0;
    pthread_mutex_unlock(&gLock);
    return 0;
}

// ---- properties -------------------------------------------------------------------

static Boolean HasProperty(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a) {
    UInt32 size = 0;
    return GetPropertyDataSize(d, obj, pid, a, 0, NULL, &size) == 0;
}

static OSStatus IsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, Boolean *out) {
    if (!HasProperty(d, obj, pid, a)) return kAudioHardwareUnknownPropertyError;
    *out = false;
    switch (obj) {
    case kObj_Device: *out = a->mSelector == kAudioDevicePropertyNominalSampleRate; break;
    case kObj_InStream: case kObj_OutStream:
        *out = a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat
            || a->mSelector == kAudioStreamPropertyIsActive; break;
    case kObj_Volume: *out = a->mSelector == kAudioLevelControlPropertyScalarValue || a->mSelector == kAudioLevelControlPropertyDecibelValue; break;
    case kObj_Mute: *out = a->mSelector == kAudioBooleanControlPropertyValue; break;
    }
    return 0;
}

// Fills the property; with outData == NULL only reports the size.
static OSStatus property(AudioObjectID obj, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q,
                         UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    const bool sizeOnly = outData == NULL;
#define RET(T, v) do { if (sizeOnly) { *outDataSize = sizeof(T); return 0; } PUT(T, v); return 0; } while (0)
#define RETSTR(s) RET(CFStringRef, CFSTR(s))
#define RETIDS(list, count) do { UInt32 _n = (count); if (sizeOnly) { *outDataSize = _n * sizeof(AudioObjectID); return 0; } \
        UInt32 _m = inDataSize / sizeof(AudioObjectID); if (_m > _n) _m = _n; \
        memcpy(outData, (list), _m * sizeof(AudioObjectID)); *outDataSize = _m * sizeof(AudioObjectID); return 0; } while (0)
    const AudioObjectPropertyScope sc = a->mScope;
    switch (obj) {
    case kObj_PlugIn:
        switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: RET(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: RET(AudioClassID, kAudioPlugInClassID);
        case kAudioObjectPropertyOwner: RET(AudioObjectID, kAudioObjectUnknown);
        case kAudioObjectPropertyManufacturer: RETSTR("SyncWave");
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: { AudioObjectID ids[] = { kObj_Device }; RETIDS(ids, 1); }
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            AudioObjectID r = kAudioObjectUnknown;
            if (!sizeOnly && qs == sizeof(CFStringRef) && q && CFStringCompare(*(CFStringRef *)q, CFSTR(kDeviceUID), 0) == kCFCompareEqualTo) r = kObj_Device;
            RET(AudioObjectID, r);
        }
        case kAudioPlugInPropertyResourceBundle: RETSTR("");
        }
        break;

    case kObj_Device:
        switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: RET(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: RET(AudioClassID, kAudioDeviceClassID);
        case kAudioObjectPropertyOwner: RET(AudioObjectID, kObj_PlugIn);
        case kAudioObjectPropertyName: RETSTR("SyncWave");
        case kAudioObjectPropertyManufacturer: RETSTR("SyncWave");
        case kAudioObjectPropertyOwnedObjects: {
            AudioObjectID all[] = { kObj_InStream, kObj_OutStream, kObj_Volume, kObj_Mute }, in[] = { kObj_InStream }, out[] = { kObj_OutStream, kObj_Volume, kObj_Mute };
            if (sc == kAudioObjectPropertyScopeInput) RETIDS(in, 1);
            if (sc == kAudioObjectPropertyScopeOutput) RETIDS(out, 3);
            RETIDS(all, 4);
        }
        case kAudioDevicePropertyDeviceUID: RETSTR(kDeviceUID);
        case kAudioDevicePropertyModelUID: RETSTR(kDeviceModelUID);
        case kAudioDevicePropertyTransportType: RET(UInt32, kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices: { AudioObjectID ids[] = { kObj_Device }; RETIDS(ids, 1); }
        case kAudioDevicePropertyClockDomain: RET(UInt32, 0);
        case kAudioDevicePropertyDeviceIsAlive: RET(UInt32, 1);
        case kAudioDevicePropertyDeviceIsRunning: RET(UInt32, gIOCount > 0);
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: RET(UInt32, 1);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: RET(UInt32, 1);
        case kAudioDevicePropertyLatency: RET(UInt32, 0);
        case kAudioDevicePropertySafetyOffset: RET(UInt32, 0);
        case kAudioDevicePropertyStreams: {
            AudioObjectID all[] = { kObj_InStream, kObj_OutStream }, in[] = { kObj_InStream }, out[] = { kObj_OutStream };
            if (sc == kAudioObjectPropertyScopeInput) RETIDS(in, 1);
            if (sc == kAudioObjectPropertyScopeOutput) RETIDS(out, 1);
            RETIDS(all, 2);
        }
        case kAudioObjectPropertyControlList: {
            AudioObjectID ids[] = { kObj_Volume, kObj_Mute };
            if (sc == kAudioObjectPropertyScopeInput) RETIDS(ids, 0);
            RETIDS(ids, 2);
        }
        case kAudioDevicePropertyNominalSampleRate: RET(Float64, gRate);
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            if (sizeOnly) { *outDataSize = kNumRates * sizeof(AudioValueRange); return 0; }
            UInt32 m = inDataSize / sizeof(AudioValueRange); if (m > kNumRates) m = kNumRates;
            AudioValueRange *r = outData;
            for (UInt32 i = 0; i < m; i++) { r[i].mMinimum = kRates[i]; r[i].mMaximum = kRates[i]; }
            *outDataSize = m * sizeof(AudioValueRange); return 0;
        }
        case kAudioDevicePropertyIsHidden: RET(UInt32, 0);
        case kAudioDevicePropertyZeroTimeStampPeriod: RET(UInt32, kZeroPeriod);
        case kAudioDevicePropertyClockIsStable: RET(UInt32, 1);
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            if (sizeOnly) { *outDataSize = 2 * sizeof(UInt32); return 0; }
            NEED(2 * sizeof(UInt32)); ((UInt32 *)outData)[0] = 1; ((UInt32 *)outData)[1] = 2; *outDataSize = 2 * sizeof(UInt32); return 0;
        }
        case kAudioDevicePropertyPreferredChannelLayout: {
            UInt32 sz = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + kChannels * sizeof(AudioChannelDescription));
            if (sizeOnly) { *outDataSize = sz; return 0; }
            NEED(sz);
            AudioChannelLayout *l = outData; memset(l, 0, sz);
            l->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
            l->mNumberChannelDescriptions = kChannels;
            l->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
            l->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
            *outDataSize = sz; return 0;
        }
        }
        break;

    case kObj_InStream:
    case kObj_OutStream: {
        const bool input = obj == kObj_InStream;
        switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: RET(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: RET(AudioClassID, kAudioStreamClassID);
        case kAudioObjectPropertyOwner: RET(AudioObjectID, kObj_Device);
        case kAudioObjectPropertyOwnedObjects: RETIDS((AudioObjectID *)NULL, 0);
        case kAudioObjectPropertyName: if (input) RETSTR("SyncWave Input"); RETSTR("SyncWave Output");
        case kAudioStreamPropertyIsActive: RET(UInt32, 1);
        case kAudioStreamPropertyDirection: RET(UInt32, input ? 1 : 0);
        case kAudioStreamPropertyTerminalType: RET(UInt32, input ? kAudioStreamTerminalTypeLine : kAudioStreamTerminalTypeLine);
        case kAudioStreamPropertyStartingChannel: RET(UInt32, 1);
        case kAudioStreamPropertyLatency: RET(UInt32, 0);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: RET(AudioStreamBasicDescription, formatFor(gRate));
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            if (sizeOnly) { *outDataSize = kNumRates * sizeof(AudioStreamRangedDescription); return 0; }
            UInt32 m = inDataSize / sizeof(AudioStreamRangedDescription); if (m > kNumRates) m = kNumRates;
            AudioStreamRangedDescription *r = outData;
            for (UInt32 i = 0; i < m; i++) { r[i].mFormat = formatFor(kRates[i]); r[i].mSampleRateRange.mMinimum = kRates[i]; r[i].mSampleRateRange.mMaximum = kRates[i]; }
            *outDataSize = m * sizeof(AudioStreamRangedDescription); return 0;
        }
        }
        break;
    }

    case kObj_Volume:
        switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: RET(AudioClassID, kAudioLevelControlClassID);
        case kAudioObjectPropertyClass: RET(AudioClassID, kAudioVolumeControlClassID);
        case kAudioObjectPropertyOwner: RET(AudioObjectID, kObj_Device);
        case kAudioObjectPropertyOwnedObjects: RETIDS((AudioObjectID *)NULL, 0);
        case kAudioControlPropertyScope: RET(AudioObjectPropertyScope, kAudioObjectPropertyScopeOutput);
        case kAudioControlPropertyElement: RET(AudioObjectPropertyElement, kAudioObjectPropertyElementMain);
        case kAudioLevelControlPropertyScalarValue: RET(Float32, atomic_load(&gVolume));
        case kAudioLevelControlPropertyDecibelValue: RET(Float32, scalarToDB(atomic_load(&gVolume)));
        case kAudioLevelControlPropertyDecibelRange: { AudioValueRange r = { kMinDB, 0 }; RET(AudioValueRange, r); }
        case kAudioLevelControlPropertyConvertScalarToDecibels: {
            if (sizeOnly) { *outDataSize = sizeof(Float32); return 0; }
            NEED(sizeof(Float32)); float s = *(Float32 *)outData; if (s < 0) s = 0; if (s > 1) s = 1;
            *(Float32 *)outData = scalarToDB(s); *outDataSize = sizeof(Float32); return 0;
        }
        case kAudioLevelControlPropertyConvertDecibelsToScalar: {
            if (sizeOnly) { *outDataSize = sizeof(Float32); return 0; }
            NEED(sizeof(Float32)); *(Float32 *)outData = dbToScalar(*(Float32 *)outData); *outDataSize = sizeof(Float32); return 0;
        }
        }
        break;

    case kObj_Mute:
        switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: RET(AudioClassID, kAudioBooleanControlClassID);
        case kAudioObjectPropertyClass: RET(AudioClassID, kAudioMuteControlClassID);
        case kAudioObjectPropertyOwner: RET(AudioObjectID, kObj_Device);
        case kAudioObjectPropertyOwnedObjects: RETIDS((AudioObjectID *)NULL, 0);
        case kAudioControlPropertyScope: RET(AudioObjectPropertyScope, kAudioObjectPropertyScopeOutput);
        case kAudioControlPropertyElement: RET(AudioObjectPropertyElement, kAudioObjectPropertyElementMain);
        case kAudioBooleanControlPropertyValue: RET(UInt32, atomic_load(&gMute) ? 1 : 0);
        }
        break;
    }
    return kAudioHardwareUnknownPropertyError;
#undef RET
#undef RETSTR
#undef RETIDS
}

static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 *out) {
    return property(obj, a, qs, q, 0, out, NULL);
}

static OSStatus GetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    if (!outData || !outDataSize) return kAudioHardwareIllegalOperationError;
    return property(obj, a, qs, q, inDataSize, outDataSize, outData);
}

static OSStatus requestRate(Float64 rate) {
    bool ok = false;
    for (UInt32 i = 0; i < kNumRates; i++) if (kRates[i] == rate) ok = true;
    if (!ok) return kAudioHardwareIllegalOperationError;
    if (rate == gRate) return 0;
    gPendingRate = rate;
    return gHost ? gHost->RequestDeviceConfigurationChange(gHost, kObj_Device, 0, NULL) : 0;
}

static OSStatus SetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 size, const void *data) {
    switch (obj) {
    case kObj_Device:
        if (a->mSelector == kAudioDevicePropertyNominalSampleRate) {
            if (size < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
            return requestRate(*(const Float64 *)data);
        }
        break;
    case kObj_InStream: case kObj_OutStream:
        if (a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat) {
            if (size < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
            const AudioStreamBasicDescription *f = data;
            AudioStreamBasicDescription want = formatFor(f->mSampleRate);
            if (f->mFormatID != want.mFormatID || f->mChannelsPerFrame != want.mChannelsPerFrame || f->mBitsPerChannel != 32
                || !(f->mFormatFlags & kAudioFormatFlagIsFloat)) return kAudioDeviceUnsupportedFormatError;
            return requestRate(f->mSampleRate);
        }
        if (a->mSelector == kAudioStreamPropertyIsActive) return 0;
        break;
    case kObj_Volume:
        if (size < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
        if (a->mSelector == kAudioLevelControlPropertyScalarValue || a->mSelector == kAudioLevelControlPropertyDecibelValue) {
            float v = *(const Float32 *)data;
            float s = a->mSelector == kAudioLevelControlPropertyScalarValue ? v : dbToScalar(v);
            if (s < 0) s = 0; if (s > 1) s = 1;
            atomic_store(&gVolume, s);
            notify(kObj_Volume, kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal);
            notify(kObj_Volume, kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal);
            return 0;
        }
        break;
    case kObj_Mute:
        if (a->mSelector == kAudioBooleanControlPropertyValue) {
            if (size < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            atomic_store(&gMute, *(const UInt32 *)data != 0);
            notify(kObj_Mute, kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal);
            return 0;
        }
        break;
    }
    return kAudioHardwareUnknownPropertyError;
}

// ---- IO -----------------------------------------------------------------------------

static OSStatus StartIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client) {
    pthread_mutex_lock(&gLock);
    if (gIOCount++ == 0) {
        gAnchorHost = mach_absolute_time();
        gTimestamps = 0;
        gTicksPerFrame = ticksPerSecond() / gRate;
        memset(gRing, 0, sizeof(gRing));
    }
    pthread_mutex_unlock(&gLock);
    if (gIOCount == 1) notify(kObj_Device, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal);
    return 0;
}

static OSStatus StopIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client) {
    pthread_mutex_lock(&gLock);
    if (gIOCount) gIOCount--;
    bool stopped = gIOCount == 0;
    pthread_mutex_unlock(&gLock);
    if (stopped) notify(kObj_Device, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal);
    return 0;
}

static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, Float64 *st, UInt64 *ht, UInt64 *seed) {
    pthread_mutex_lock(&gLock);
    UInt64 now = mach_absolute_time();
    Float64 ticksPerPeriod = gTicksPerFrame * kZeroPeriod;
    UInt64 next = gAnchorHost + (UInt64)((Float64)(gTimestamps + 1) * ticksPerPeriod);
    if (next <= now) gTimestamps++;
    *st = (Float64)(gTimestamps * kZeroPeriod);
    *ht = gAnchorHost + (UInt64)((Float64)gTimestamps * ticksPerPeriod);
    *seed = 1;
    pthread_mutex_unlock(&gLock);
    return 0;
}

static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, UInt32 op, Boolean *will, Boolean *inPlace) {
    *will = op == kAudioServerPlugInIOOperationWriteMix || op == kAudioServerPlugInIOOperationReadInput;
    *inPlace = true;
    return 0;
}

static OSStatus DoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, AudioObjectID stream, UInt32 client, UInt32 op, UInt32 n,
                              const AudioServerPlugInIOCycleInfo *ci, void *main, void *secondary) {
    float *buf = main;
    if (op == kAudioServerPlugInIOOperationWriteMix) {
        // Store the mix at its sample time. Unity volume is a plain copy (bit-transparent).
        UInt64 t = (UInt64)ci->mOutputTime.mSampleTime;
        float v = atomic_load_explicit(&gVolume, memory_order_relaxed);
        float g = atomic_load_explicit(&gMute, memory_order_relaxed) ? 0.0f : v * v;
        for (UInt32 i = 0; i < n; i++) {
            UInt32 p = (UInt32)((t + i) & (kRingFrames - 1)) * kChannels;
            if (g == 1.0f) { gRing[p] = buf[i * kChannels]; gRing[p + 1] = buf[i * kChannels + 1]; }
            else { gRing[p] = buf[i * kChannels] * g; gRing[p + 1] = buf[i * kChannels + 1] * g; }
        }
    } else if (op == kAudioServerPlugInIOOperationReadInput) {
        // Hand back what was written for this sample time, then clear it so a stalled
        // output never loops old audio.
        UInt64 t = (UInt64)ci->mInputTime.mSampleTime;
        for (UInt32 i = 0; i < n; i++) {
            UInt32 p = (UInt32)((t + i) & (kRingFrames - 1)) * kChannels;
            buf[i * kChannels] = gRing[p]; buf[i * kChannels + 1] = gRing[p + 1];
            gRing[p] = 0; gRing[p + 1] = 0;
        }
    }
    return 0;
}
