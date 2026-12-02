// Self-check for the audio driver, run by scripts/make-dmg.sh: drives the plug-in through
// its interface with a fake host, without installing it. Exits non-zero on failure.
//   clang -Wall -framework CoreFoundation -o build/driver-test AudioDriver/driver-test.c

#include "iMacDisplayAudio.c"
#include <stdio.h>
#include <stdlib.h>

static int failures = 0;
#define CHECK(cond, what) do { if (!(cond)) { printf("FAIL: %s\n", what); failures++; } else printf("ok   %s\n", what); } while (0)

static OSStatus PropertiesChanged(AudioServerPlugInHostRef h, AudioObjectID o, UInt32 n, const AudioObjectPropertyAddress* a) { return 0; }
static OSStatus Copy(AudioServerPlugInHostRef h, CFStringRef k, CFPropertyListRef* d) { *d = NULL; return 0; }
static OSStatus Write(AudioServerPlugInHostRef h, CFStringRef k, CFPropertyListRef d) { return 0; }
static OSStatus Delete(AudioServerPlugInHostRef h, CFStringRef k) { return 0; }
static OSStatus Request(AudioServerPlugInHostRef h, AudioObjectID d, UInt64 a, void* i) { return 0; }
static AudioServerPlugInHostInterface gFakeHost = {PropertiesChanged, Copy, Write, Delete, Request};

static AudioObjectPropertyAddress Address(AudioObjectPropertySelector s, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress a = {s, scope, kAudioObjectPropertyElementMain};
    return a;
}

static UInt32 IDs(AudioObjectID object, AudioObjectPropertySelector s, AudioObjectPropertyScope scope, AudioObjectID* out) {
    AudioObjectPropertyAddress a = Address(s, scope);
    UInt32 size = 0;
    gInterface.GetPropertyData(gDriverRef, object, 0, &a, 0, NULL, 4 * sizeof(AudioObjectID), &size, out);
    return size / sizeof(AudioObjectID);
}

static UInt32 U32(AudioObjectID object, AudioObjectPropertySelector s, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress a = Address(s, scope);
    UInt32 value = 0, size = 0;
    gInterface.GetPropertyData(gDriverRef, object, 0, &a, 0, NULL, sizeof value, &size, &value);
    return value;
}

static OSStatus SetPlist(AudioObjectPropertySelector s, CFPropertyListRef value) {
    AudioObjectPropertyAddress a = Address(s, kAudioObjectPropertyScopeGlobal);
    return gInterface.SetPropertyData(gDriverRef, kObjectID_PlugIn, 0, &a, 0, NULL, sizeof value, &value);
}

static void Push(const Float32* samples, UInt32 frames) {
    CFDataRef data = CFDataCreate(NULL, (const UInt8*)samples, frames * sizeof(Float32));
    SetPlist(kProperty_MicSamples, data);
    CFRelease(data);
}

static void Read(Float32* out, UInt32 frames) {
    AudioServerPlugInIOCycleInfo cycle = {0};
    gInterface.DoIOOperation(gDriverRef, kObjectID_Device, kObjectID_InputStream, 0,
                             kAudioServerPlugInIOOperationReadInput, frames, &cycle, out, NULL);
}

static Boolean AllZero(const Float32* buffer, UInt32 frames) {
    for (UInt32 i = 0; i < frames; i++) if (buffer[i] != 0) return false;
    return true;
}

int main(void) {
    gInterface.Initialize(gDriverRef, &gFakeHost);
    AudioObjectID ids[4];
    Float32 buffer[512];

    // Publish.
    CFStringRef name = CFSTR("iMac di Test");
    AudioObjectPropertyAddress nameAddress = Address(kProperty_DeviceName, kAudioObjectPropertyScopeGlobal);
    gInterface.SetPropertyData(gDriverRef, kObjectID_PlugIn, 0, &nameAddress, 0, NULL, sizeof name, &name);
    CHECK(IDs(kObjectID_PlugIn, kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, ids) == 1, "device published");

    // Streams and scopes.
    CHECK(IDs(kObjectID_Device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, ids) == 1 && ids[0] == kObjectID_InputStream, "input scope: stream 6");
    CHECK(IDs(kObjectID_Device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, ids) == 1 && ids[0] == kObjectID_Stream, "output scope: stream 3");
    CHECK(IDs(kObjectID_Device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeGlobal, ids) == 2 && ids[0] == kObjectID_Stream, "global: output first");
    CHECK(IDs(kObjectID_Device, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeInput, ids) == 1, "input owns only the mic stream");
    CHECK(IDs(kObjectID_Device, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, ids) == 4, "global owns 2 streams + 2 controls");
    CHECK(U32(kObjectID_Device, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput) == 1, "pickable as input");
    CHECK(U32(kObjectID_Device, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioObjectPropertyScopeInput) == 0, "not a system input");
    CHECK(U32(kObjectID_InputStream, kAudioStreamPropertyDirection, kAudioObjectPropertyScopeGlobal) == 1, "mic stream is input");
    CHECK(U32(kObjectID_Stream, kAudioStreamPropertyDirection, kAudioObjectPropertyScopeGlobal) == 0, "speaker stream is output");
    CHECK(U32(kObjectID_InputStream, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal) == kAudioStreamClassID, "mic stream class");

    AudioStreamBasicDescription format;
    AudioObjectPropertyAddress formatAddress = Address(kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal);
    UInt32 size = 0;
    gInterface.GetPropertyData(gDriverRef, kObjectID_InputStream, 0, &formatAddress, 0, NULL, sizeof format, &size, &format);
    CHECK(format.mChannelsPerFrame == 1 && format.mSampleRate == 48000, "mic format 48 kHz mono");
    gInterface.GetPropertyData(gDriverRef, kObjectID_Stream, 0, &formatAddress, 0, NULL, sizeof format, &size, &format);
    CHECK(format.mChannelsPerFrame == 2, "speaker format still stereo");

    AudioObjectPropertyAddress infoAddress = Address(kAudioObjectPropertyCustomPropertyInfoList, kAudioObjectPropertyScopeGlobal);
    gInterface.GetPropertyDataSize(gDriverRef, kObjectID_PlugIn, 0, &infoAddress, 0, NULL, &size);
    CHECK(size == 3 * sizeof(AudioServerPlugInCustomPropertyInfo), "3 custom properties");

    Boolean willDo = false, inPlace = false;
    gInterface.WillDoIOOperation(gDriverRef, kObjectID_Device, 0, kAudioServerPlugInIOOperationReadInput, &willDo, &inPlace);
    CHECK(willDo, "will do ReadInput");
    gInterface.WillDoIOOperation(gDriverRef, kObjectID_Device, 0, kAudioServerPlugInIOOperationWriteMix, &willDo, &inPlace);
    CHECK(willDo, "will do WriteMix");

    // Microphone ring buffer.
    Read(buffer, 512);
    CHECK(AllZero(buffer, 512), "silence before any audio");

    static Float32 ramp[3424];
    for (UInt32 i = 0; i < 3424; i++) ramp[i] = (Float32)(i + 1);
    Push(ramp, 3424);
    Read(buffer, 512);
    CHECK(buffer[0] == 1 && buffer[511] == 512, "first read returns the first samples");

    for (int i = 0; i < 10; i++) Read(buffer, 512);  // drain: 3424 frames, 6 reads of 512
    CHECK(AllZero(buffer, 512), "underrun gives silence");
    Push(ramp, 1000);
    Read(buffer, 512);
    CHECK(AllZero(buffer, 512), "silence until the jitter buffer refills");

    static Float32 big[9000];
    for (UInt32 i = 0; i < 9000; i++) big[i] = (Float32)(100000 + i);
    Push(big, 9000);  // more than 3x the target ahead: skip to just behind the newest
    Read(buffer, 512);
    UInt64 written = atomic_load(&gMicWritten);
    CHECK(buffer[0] == (Float32)(100000 + 9000 - (UInt32)kMicTargetFrames), "skips ahead when far behind");
    (void)written;

    CFStringRef wrong = CFSTR("not data");
    CHECK(SetPlist(kProperty_MicSamples, wrong) != noErr, "rejects mic samples of the wrong type");

    // In use: just read, so yes.
    CHECK(MicInUseNow(), "mic in use right after a read");

    // Volume and mute still work.
    Float32 volume = 0.25f;
    AudioObjectPropertyAddress volumeAddress = Address(kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal);
    gInterface.SetPropertyData(gDriverRef, kObjectID_Volume, 0, &volumeAddress, 0, NULL, sizeof volume, &volume);
    Float32 readBack = 0;
    gInterface.GetPropertyData(gDriverRef, kObjectID_Volume, 0, &volumeAddress, 0, NULL, sizeof readBack, &size, &readBack);
    CHECK(readBack == 0.25f, "volume round trip");

    // Unpublish.
    CFStringRef empty = CFSTR("");
    gInterface.SetPropertyData(gDriverRef, kObjectID_PlugIn, 0, &nameAddress, 0, NULL, sizeof empty, &empty);
    AudioObjectPropertyAddress streamsAddress = Address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput);
    CHECK(!gInterface.HasProperty(gDriverRef, kObjectID_Device, 0, &streamsAddress), "device gone after unpublish");
    CHECK(!MicInUseNow(), "mic not in use without a device");

    printf(failures ? "%d check(s) FAILED\n" : "all driver checks passed\n", failures);
    return failures ? 1 : 0;
}
