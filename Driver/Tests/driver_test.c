// Loads SyncWave.driver the way coreaudiod does and exercises it, before it is ever installed.
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

static int fails = 0;
#define CHECK(c, ...) do { if (!(c)) { fails++; printf("FAIL: "); printf(__VA_ARGS__); printf("\n"); } } while (0)

static int changes = 0, configRequests = 0;
static AudioServerPlugInDriverRef drv;
static OSStatus PropertiesChanged(AudioServerPlugInHostRef h, AudioObjectID o, UInt32 n, const AudioObjectPropertyAddress *a) { changes++; return 0; }
static OSStatus CopyFromStorage(AudioServerPlugInHostRef h, CFStringRef k, CFPropertyListRef *d) { *d = NULL; return 0; }
static OSStatus WriteToStorage(AudioServerPlugInHostRef h, CFStringRef k, CFPropertyListRef d) { return 0; }
static OSStatus DeleteFromStorage(AudioServerPlugInHostRef h, CFStringRef k) { return 0; }
static OSStatus RequestConfig(AudioServerPlugInHostRef h, AudioObjectID dev, UInt64 action, void *info) {
    configRequests++; return (*drv)->PerformDeviceConfigurationChange(drv, dev, action, info);
}
static AudioServerPlugInHostInterface host = { PropertiesChanged, CopyFromStorage, WriteToStorage, DeleteFromStorage, RequestConfig };

static UInt32 u32(AudioObjectID o, AudioObjectPropertySelector s, AudioObjectPropertyScope sc) {
    AudioObjectPropertyAddress a = { s, sc, 0 }; UInt32 v = 0xdead, sz = 0;
    OSStatus e = (*drv)->GetPropertyData(drv, o, 0, &a, 0, NULL, sizeof v, &sz, &v);
    CHECK(e == 0 && sz == sizeof v, "u32 prop '%.4s' on %u: err %d size %u", (char *)&s, o, (int)e, sz);
    return v;
}
static void str(AudioObjectID o, AudioObjectPropertySelector s, const char *want) {
    AudioObjectPropertyAddress a = { s, kAudioObjectPropertyScopeGlobal, 0 }; CFStringRef v = NULL; UInt32 sz = 0;
    OSStatus e = (*drv)->GetPropertyData(drv, o, 0, &a, 0, NULL, sizeof v, &sz, &v);
    char b[128] = ""; if (v) CFStringGetCString(v, b, sizeof b, kCFStringEncodingUTF8);
    CHECK(e == 0 && strcmp(b, want) == 0, "string prop on %u: got '%s' want '%s'", o, b, want);
}
static UInt32 count(AudioObjectID o, AudioObjectPropertySelector s, AudioObjectPropertyScope sc, size_t elem) {
    AudioObjectPropertyAddress a = { s, sc, 0 }; UInt32 sz = 0;
    OSStatus e = (*drv)->GetPropertyDataSize(drv, o, 0, &a, 0, NULL, &sz);
    CHECK(e == 0, "size of '%.4s' on %u: %d", (char *)&s, o, (int)e);
    return sz / (UInt32)elem;
}

int main(int argc, char **argv) {
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)argv[1], strlen(argv[1]), true);
    CFPlugInRef plug = CFPlugInCreate(NULL, url);
    CFArrayRef factories = CFPlugInFindFactoriesForPlugInType(kAudioServerPlugInTypeUUID);
    CHECK(factories && CFArrayGetCount(factories) == 1, "factory not found");
    if (!factories || CFArrayGetCount(factories) == 0) return 1;
    IUnknownVTbl **unk = CFPlugInInstanceCreate(NULL, CFArrayGetValueAtIndex(factories, 0), kAudioServerPlugInTypeUUID);
    CHECK(unk != NULL, "instance");
    CHECK((*unk)->QueryInterface(unk, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), (LPVOID *)&drv) == S_OK, "QueryInterface");
    CHECK((*drv)->Initialize(drv, &host) == 0, "Initialize");

    // Object graph
    CHECK(count(1, kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, 4) == 1, "device list");
    CFStringRef uid = CFSTR("app.unison.SyncWaveDevice"); AudioObjectID dev = 0; UInt32 sz = 0;
    AudioObjectPropertyAddress ta = { kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, 0 };
    (*drv)->GetPropertyData(drv, 1, 0, &ta, sizeof uid, &uid, sizeof dev, &sz, &dev);
    CHECK(dev == 2, "translate UID -> %u", dev);
    str(2, kAudioObjectPropertyName, "SyncWave");
    str(2, kAudioDevicePropertyDeviceUID, "app.unison.SyncWaveDevice");
    CHECK(u32(2, kAudioObjectPropertyClass, 0) == kAudioDeviceClassID, "device class");
    CHECK(u32(2, kAudioDevicePropertyTransportType, 0) == kAudioDeviceTransportTypeVirtual, "transport");
    CHECK(count(2, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, 4) == 1, "input streams");
    CHECK(count(2, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, 4) == 1, "output streams");
    CHECK(count(2, kAudioObjectPropertyControlList, kAudioObjectPropertyScopeGlobal, 4) == 2, "controls");
    CHECK(u32(3, kAudioStreamPropertyDirection, 0) == 1 && u32(4, kAudioStreamPropertyDirection, 0) == 0, "directions");
    CHECK(count(4, kAudioStreamPropertyAvailablePhysicalFormats, 0, sizeof(AudioStreamRangedDescription)) == 6, "formats");
    CHECK(u32(5, kAudioObjectPropertyClass, 0) == kAudioVolumeControlClassID, "volume class");
    CHECK(u32(6, kAudioObjectPropertyClass, 0) == kAudioMuteControlClassID, "mute class");
    AudioObjectPropertyAddress bogus = { 'zzzz', 0, 0 };
    CHECK(!(*drv)->HasProperty(drv, 2, 0, &bogus), "unknown property must be absent");

    // Sample-rate change goes through the host's configuration-change request
    AudioObjectPropertyAddress ra = { kAudioDevicePropertyNominalSampleRate, 0, 0 };
    Float64 rate = 44100; Boolean settable = 0;
    (*drv)->IsPropertySettable(drv, 2, 0, &ra, &settable);
    CHECK(settable, "rate settable");
    CHECK((*drv)->SetPropertyData(drv, 2, 0, &ra, 0, NULL, sizeof rate, &rate) == 0 && configRequests == 1, "rate request");
    Float64 got = 0; (*drv)->GetPropertyData(drv, 2, 0, &ra, 0, NULL, sizeof got, &sz, &got);
    CHECK(got == 44100, "rate now %g", got);
    rate = 12345; CHECK((*drv)->SetPropertyData(drv, 2, 0, &ra, 0, NULL, sizeof rate, &rate) != 0, "bad rate rejected");

    // Zero time stamps advance at the nominal rate
    CHECK((*drv)->StartIO(drv, 2, 1) == 0, "StartIO");
    Float64 st; UInt64 ht, seed;
    (*drv)->GetZeroTimeStamp(drv, 2, 1, &st, &ht, &seed);
    CHECK(st == 0, "first zero stamp %g", st);

    // Loopback: write at output time T, read at input time T -> bit-identical, then cleared
    enum { N = 512 };
    float out[N * 2], in[N * 2];
    srand(7);
    for (int i = 0; i < N * 2; i++) out[i] = (float)rand() / RAND_MAX * 2 - 1;
    AudioServerPlugInIOCycleInfo ci = {0};
    ci.mOutputTime.mSampleTime = 70000.0; ci.mInputTime.mSampleTime = 70000.0; // also crosses the ring wrap
    float tmp[N * 2]; memcpy(tmp, out, sizeof out);
    (*drv)->DoIOOperation(drv, 2, 4, 1, kAudioServerPlugInIOOperationWriteMix, N, &ci, tmp, NULL);
    (*drv)->DoIOOperation(drv, 2, 3, 1, kAudioServerPlugInIOOperationReadInput, N, &ci, in, NULL);
    int mism = 0; for (int i = 0; i < N * 2; i++) if (memcmp(&in[i], &out[i], 4)) mism++;
    CHECK(mism == 0, "loopback mismatches %d", mism);
    (*drv)->DoIOOperation(drv, 2, 3, 1, kAudioServerPlugInIOOperationReadInput, N, &ci, in, NULL);
    int nz = 0; for (int i = 0; i < N * 2; i++) if (in[i] != 0) nz++;
    CHECK(nz == 0, "stale samples after read: %d", nz);

    // Volume: half scalar -> gain 0.25 (-12 dB); mute -> silence
    AudioObjectPropertyAddress va = { kAudioLevelControlPropertyScalarValue, 0, 0 };
    Float32 half = 0.5f; (*drv)->SetPropertyData(drv, 5, 0, &va, 0, NULL, sizeof half, &half);
    memcpy(tmp, out, sizeof out);
    (*drv)->DoIOOperation(drv, 2, 4, 1, kAudioServerPlugInIOOperationWriteMix, N, &ci, tmp, NULL);
    (*drv)->DoIOOperation(drv, 2, 3, 1, kAudioServerPlugInIOOperationReadInput, N, &ci, in, NULL);
    CHECK(in[10] == out[10] * 0.25f, "volume gain");
    AudioObjectPropertyAddress da = { kAudioLevelControlPropertyDecibelValue, 0, 0 }; Float32 db = 0;
    (*drv)->GetPropertyData(drv, 5, 0, &da, 0, NULL, sizeof db, &sz, &db);
    CHECK(db > -12.1f && db < -11.9f, "dB %f", db);
    AudioObjectPropertyAddress ma = { kAudioBooleanControlPropertyValue, 0, 0 }; UInt32 one = 1;
    (*drv)->SetPropertyData(drv, 6, 0, &ma, 0, NULL, sizeof one, &one);
    memcpy(tmp, out, sizeof out);
    (*drv)->DoIOOperation(drv, 2, 4, 1, kAudioServerPlugInIOOperationWriteMix, N, &ci, tmp, NULL);
    (*drv)->DoIOOperation(drv, 2, 3, 1, kAudioServerPlugInIOOperationReadInput, N, &ci, in, NULL);
    CHECK(in[10] == 0, "mute");
    CHECK((*drv)->StopIO(drv, 2, 1) == 0, "StopIO");
    CHECK(changes > 0, "property change notifications");

    printf(fails ? "%d FAILURES\n" : "driver: all checks passed (object graph, UID lookup, rate change, loopback bit-exact, clear-after-read, volume, mute)\n", fails);
    return fails != 0;
}
