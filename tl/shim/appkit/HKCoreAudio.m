/* CoreAudio HAL -> iOS AudioUnit (RemoteIO) bridge for MacRunner.
   macOS apps query CoreAudio HAL (AudioObjectGetPropertyData, AudioDeviceCreateIOProcID, AudioDeviceStart...)
   which does not exist on iOS. We expose a virtual stereo 48 kHz float32 output device backed by RemoteIO on iOS. */
#import "HKShim.h"
#import <AudioToolbox/AudioToolbox.h>
#import <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <AVFAudio/AVFAudio.h>
#endif
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define HK_CA_FN(ret, name, args) \
    ret hk_ca_##name args __asm__("_" #name); \
    ret hk_ca_##name args

typedef uint32_t HKAudioObjectID;
typedef uint32_t HKAudioObjectPropertySelector;
typedef uint32_t HKAudioObjectPropertyScope;
typedef uint32_t HKAudioObjectPropertyElement;

typedef struct {
    HKAudioObjectPropertySelector mSelector;
    HKAudioObjectPropertyScope mScope;
    HKAudioObjectPropertyElement mElement;
} HKAudioObjectPropertyAddress;

typedef struct {
    double mMinimum;
    double mMaximum;
} HKAudioValueRange;

typedef OSStatus (*HKAudioDeviceIOProc)(HKAudioObjectID inDevice, const AudioTimeStamp *inNow,
                                        const AudioBufferList *inInputData, const AudioTimeStamp *inInputTime,
                                        AudioBufferList *outOutputData, const AudioTimeStamp *inOutputTime,
                                        void *inClientData);
typedef void (^HKAudioDeviceIOBlock)(const AudioTimeStamp *inNow, const AudioBufferList *inInputData,
                                     const AudioTimeStamp *inInputTime, AudioBufferList *outOutputData,
                                     const AudioTimeStamp *inOutputTime);

enum {
    kHKAudioObjectSystemObject = 1,
    kHKDefaultOutputDeviceID = 100,
    kHKDefaultInputDeviceID = 101,
    kHKAudioHardwareNoError = 0,
    kHKAudioHardwareUnknownPropertyError = 'who?',
    kHKAudioHardwareBadObjectError = '!obj',
    kHKAudioHardwareBadPropertySizeError = '!siz',
};

typedef struct HKIOProcEntry {
    HKAudioDeviceIOProc proc;
    void *clientData;
    void *block; /* retained HKAudioDeviceIOBlock */
    int running;
#if TARGET_OS_IPHONE
    AudioUnit unit;
#endif
    struct HKIOProcEntry *next;
} HKIOProcEntry;

static pthread_mutex_t g_ca_lock = PTHREAD_MUTEX_INITIALIZER;
static HKIOProcEntry *g_io_procs = NULL;
static double g_sample_rate = 48000.0;
static uint32_t g_buffer_frames = 512;

static double hk_ca_current_sample_rate(void) {
#if TARGET_OS_IPHONE
    double sr = [AVAudioSession sharedInstance].sampleRate;
    if (sr >= 8000.0 && sr <= 192000.0) return sr;
#endif
    return g_sample_rate;
}

static AudioStreamBasicDescription hk_ca_default_asbd(void) {
    AudioStreamBasicDescription asbd;
    memset(&asbd, 0, sizeof asbd);
    asbd.mSampleRate = hk_ca_current_sample_rate();
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    asbd.mBytesPerPacket = 8;
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = 8;
    asbd.mChannelsPerFrame = 2;
    asbd.mBitsPerChannel = 32;
    return asbd;
}

#if TARGET_OS_IPHONE
static OSStatus hk_ca_render_cb(void *inRefCon, AudioUnitRenderActionFlags *ioActionFlags,
                                const AudioTimeStamp *inTimeStamp, UInt32 inBusNumber,
                                UInt32 inNumberFrames, AudioBufferList *ioData) {
    (void)ioActionFlags;
    (void)inBusNumber;
    (void)inNumberFrames;
    HKIOProcEntry *e = (HKIOProcEntry *)inRefCon;
    if (!e || !e->running || !ioData) return noErr;
    for (UInt32 i = 0; i < ioData->mNumberBuffers; i++) {
        if (ioData->mBuffers[i].mData && ioData->mBuffers[i].mDataByteSize)
            memset(ioData->mBuffers[i].mData, 0, ioData->mBuffers[i].mDataByteSize);
    }
    AudioBufferList emptyIn;
    emptyIn.mNumberBuffers = 0;
    if (e->proc) {
        return e->proc(kHKDefaultOutputDeviceID, inTimeStamp, &emptyIn, inTimeStamp, ioData, inTimeStamp, e->clientData);
    }
    if (e->block) {
        HKAudioDeviceIOBlock blk = (__bridge HKAudioDeviceIOBlock)e->block;
        blk(inTimeStamp, &emptyIn, inTimeStamp, ioData, inTimeStamp);
    }
    return noErr;
}

static OSStatus hk_ca_start_unit(HKIOProcEntry *e) {
    if (e->unit) return AudioOutputUnitStart(e->unit);
    NSError *err = nil;
    AVAudioSession *sess = [AVAudioSession sharedInstance];
    [sess setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:&err];
    [sess setActive:YES error:&err];

    AudioComponentDescription desc;
    memset(&desc, 0, sizeof desc);
    desc.componentType = kAudioUnitType_Output;
    desc.componentSubType = kAudioUnitSubType_RemoteIO;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;
    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (!comp) return -1;
    OSStatus st = AudioComponentInstanceNew(comp, &e->unit);
    if (st != noErr) return st;

    AudioStreamBasicDescription asbd = hk_ca_default_asbd();
    AudioUnitSetProperty(e->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &asbd, sizeof asbd);

    AURenderCallbackStruct cb;
    cb.inputProc = hk_ca_render_cb;
    cb.inputProcRefCon = e;
    AudioUnitSetProperty(e->unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb);

    st = AudioUnitInitialize(e->unit);
    if (st != noErr) return st;
    return AudioOutputUnitStart(e->unit);
}
#endif

HK_CA_FN(Boolean, AudioObjectHasProperty, (HKAudioObjectID inObjectID, const HKAudioObjectPropertyAddress *inAddress)) {
    if (!inAddress) return false;
    switch (inAddress->mSelector) {
    case 'dOut': case 'sOut': case 'dIn ': case 'dev#': case 'nsrt': case 'nsr#':
    case 'slay': case 'sfmt': case 'pft ': case 'fsiz': case 'fsz#': case 'lnam':
    case 'uid ': case 'muid': case 'lmak': case 'livn': case 'gone': case 'ltnc':
    case 'saft': case 'stm#': case 'cchn': case 'srat':
        return true;
    default:
        return false;
    }
}

HK_CA_FN(OSStatus, AudioObjectIsPropertySettable, (HKAudioObjectID inObjectID, const HKAudioObjectPropertyAddress *inAddress, Boolean *outIsSettable)) {
    (void)inObjectID;
    if (!outIsSettable || !inAddress) return kHKAudioHardwareBadObjectError;
    *outIsSettable = (inAddress->mSelector == 'fsiz' || inAddress->mSelector == 'nsrt') ? true : false;
    return kHKAudioHardwareNoError;
}

HK_CA_FN(OSStatus, AudioObjectGetPropertyDataSize,
         (HKAudioObjectID inObjectID, const HKAudioObjectPropertyAddress *inAddress, uint32_t inQualifierDataSize,
          const void *inQualifierData, uint32_t *outDataSize)) {
    (void)inObjectID; (void)inQualifierDataSize; (void)inQualifierData;
    if (!inAddress || !outDataSize) return kHKAudioHardwareBadObjectError;
    switch (inAddress->mSelector) {
    case 'dOut': case 'sOut': case 'dIn ':
        *outDataSize = sizeof(HKAudioObjectID);
        return kHKAudioHardwareNoError;
    case 'dev#':
        *outDataSize = sizeof(HKAudioObjectID) * 2;
        return kHKAudioHardwareNoError;
    case 'nsrt':
        *outDataSize = sizeof(double);
        return kHKAudioHardwareNoError;
    case 'nsr#':
        *outDataSize = sizeof(HKAudioValueRange) * 2;
        return kHKAudioHardwareNoError;
    case 'slay':
        *outDataSize = sizeof(AudioBufferList);
        return kHKAudioHardwareNoError;
    case 'sfmt': case 'pft ':
        *outDataSize = sizeof(AudioStreamBasicDescription);
        return kHKAudioHardwareNoError;
    case 'fsiz': case 'livn': case 'gone': case 'ltnc': case 'saft':
        *outDataSize = sizeof(uint32_t);
        return kHKAudioHardwareNoError;
    case 'fsz#':
        *outDataSize = sizeof(HKAudioValueRange);
        return kHKAudioHardwareNoError;
    case 'lnam': case 'uid ': case 'muid': case 'lmak':
        *outDataSize = sizeof(CFStringRef);
        return kHKAudioHardwareNoError;
    case 'stm#':
        *outDataSize = sizeof(HKAudioObjectID);
        return kHKAudioHardwareNoError;
    default:
        *outDataSize = 0;
        return kHKAudioHardwareUnknownPropertyError;
    }
}

HK_CA_FN(OSStatus, AudioObjectGetPropertyData,
         (HKAudioObjectID inObjectID, const HKAudioObjectPropertyAddress *inAddress, uint32_t inQualifierDataSize,
          const void *inQualifierData, uint32_t *ioDataSize, void *outData)) {
    (void)inQualifierDataSize; (void)inQualifierData;
    if (!inAddress || !ioDataSize || !outData) return kHKAudioHardwareBadObjectError;
    switch (inAddress->mSelector) {
    case 'dOut': case 'sOut': {
        if (*ioDataSize < sizeof(HKAudioObjectID)) return kHKAudioHardwareBadPropertySizeError;
        *(HKAudioObjectID *)outData = kHKDefaultOutputDeviceID;
        *ioDataSize = sizeof(HKAudioObjectID);
        return kHKAudioHardwareNoError;
    }
    case 'dIn ': {
        if (*ioDataSize < sizeof(HKAudioObjectID)) return kHKAudioHardwareBadPropertySizeError;
        *(HKAudioObjectID *)outData = kHKDefaultInputDeviceID;
        *ioDataSize = sizeof(HKAudioObjectID);
        return kHKAudioHardwareNoError;
    }
    case 'dev#': {
        uint32_t count = *ioDataSize / sizeof(HKAudioObjectID);
        HKAudioObjectID *ids = (HKAudioObjectID *)outData;
        if (count >= 1) ids[0] = kHKDefaultOutputDeviceID;
        if (count >= 2) ids[1] = kHKDefaultInputDeviceID;
        *ioDataSize = (count >= 2 ? 2 : count) * sizeof(HKAudioObjectID);
        return kHKAudioHardwareNoError;
    }
    case 'nsrt': {
        if (*ioDataSize < sizeof(double)) return kHKAudioHardwareBadPropertySizeError;
        *(double *)outData = hk_ca_current_sample_rate();
        *ioDataSize = sizeof(double);
        return kHKAudioHardwareNoError;
    }
    case 'nsr#': {
        HKAudioValueRange *r = (HKAudioValueRange *)outData;
        uint32_t n = *ioDataSize / sizeof(HKAudioValueRange);
        if (n >= 1) { r[0].mMinimum = 44100.0; r[0].mMaximum = 44100.0; }
        if (n >= 2) { r[1].mMinimum = 48000.0; r[1].mMaximum = 48000.0; }
        *ioDataSize = (n >= 2 ? 2 : n) * sizeof(HKAudioValueRange);
        return kHKAudioHardwareNoError;
    }
    case 'slay': {
        if (*ioDataSize < sizeof(AudioBufferList)) return kHKAudioHardwareBadPropertySizeError;
        AudioBufferList *abl = (AudioBufferList *)outData;
        if (inAddress->mScope == 'inpt' && inObjectID == kHKDefaultOutputDeviceID) {
            abl->mNumberBuffers = 0;
        } else {
            abl->mNumberBuffers = 1;
            abl->mBuffers[0].mNumberChannels = 2;
            abl->mBuffers[0].mDataByteSize = g_buffer_frames * 8;
            abl->mBuffers[0].mData = NULL;
        }
        *ioDataSize = sizeof(AudioBufferList);
        return kHKAudioHardwareNoError;
    }
    case 'sfmt': case 'pft ': {
        if (*ioDataSize < sizeof(AudioStreamBasicDescription)) return kHKAudioHardwareBadPropertySizeError;
        *(AudioStreamBasicDescription *)outData = hk_ca_default_asbd();
        *ioDataSize = sizeof(AudioStreamBasicDescription);
        return kHKAudioHardwareNoError;
    }
    case 'fsiz': {
        if (*ioDataSize < sizeof(uint32_t)) return kHKAudioHardwareBadPropertySizeError;
        *(uint32_t *)outData = g_buffer_frames;
        *ioDataSize = sizeof(uint32_t);
        return kHKAudioHardwareNoError;
    }
    case 'fsz#': {
        if (*ioDataSize < sizeof(HKAudioValueRange)) return kHKAudioHardwareBadPropertySizeError;
        HKAudioValueRange *r = (HKAudioValueRange *)outData;
        r->mMinimum = 64.0;
        r->mMaximum = 4096.0;
        *ioDataSize = sizeof(HKAudioValueRange);
        return kHKAudioHardwareNoError;
    }
    case 'lnam': {
        if (*ioDataSize < sizeof(CFStringRef)) return kHKAudioHardwareBadPropertySizeError;
        *(CFStringRef *)outData = (CFStringRef)CFRetain(inObjectID == kHKDefaultInputDeviceID ? CFSTR("MacRunner Microphone") : CFSTR("MacRunner Speakers"));
        *ioDataSize = sizeof(CFStringRef);
        return kHKAudioHardwareNoError;
    }
    case 'uid ': case 'muid': {
        if (*ioDataSize < sizeof(CFStringRef)) return kHKAudioHardwareBadPropertySizeError;
        *(CFStringRef *)outData = (CFStringRef)CFRetain(inObjectID == kHKDefaultInputDeviceID ? CFSTR("com.lunardust.macrunner.audio.in") : CFSTR("com.lunardust.macrunner.audio.out"));
        *ioDataSize = sizeof(CFStringRef);
        return kHKAudioHardwareNoError;
    }
    case 'lmak': {
        if (*ioDataSize < sizeof(CFStringRef)) return kHKAudioHardwareBadPropertySizeError;
        *(CFStringRef *)outData = (CFStringRef)CFRetain(CFSTR("Apple Inc."));
        *ioDataSize = sizeof(CFStringRef);
        return kHKAudioHardwareNoError;
    }
    case 'livn': {
        if (*ioDataSize < sizeof(uint32_t)) return kHKAudioHardwareBadPropertySizeError;
        *(uint32_t *)outData = 1;
        *ioDataSize = sizeof(uint32_t);
        return kHKAudioHardwareNoError;
    }
    case 'gone': {
        if (*ioDataSize < sizeof(uint32_t)) return kHKAudioHardwareBadPropertySizeError;
        uint32_t running = 0;
        pthread_mutex_lock(&g_ca_lock);
        for (HKIOProcEntry *e = g_io_procs; e; e = e->next) if (e->running) { running = 1; break; }
        pthread_mutex_unlock(&g_ca_lock);
        *(uint32_t *)outData = running;
        *ioDataSize = sizeof(uint32_t);
        return kHKAudioHardwareNoError;
    }
    case 'ltnc': case 'saft': {
        if (*ioDataSize < sizeof(uint32_t)) return kHKAudioHardwareBadPropertySizeError;
        *(uint32_t *)outData = 0;
        *ioDataSize = sizeof(uint32_t);
        return kHKAudioHardwareNoError;
    }
    case 'stm#': {
        if (*ioDataSize < sizeof(HKAudioObjectID)) return kHKAudioHardwareBadPropertySizeError;
        *(HKAudioObjectID *)outData = 200;
        *ioDataSize = sizeof(HKAudioObjectID);
        return kHKAudioHardwareNoError;
    }
    default:
        *ioDataSize = 0;
        return kHKAudioHardwareUnknownPropertyError;
    }
}

HK_CA_FN(OSStatus, AudioObjectSetPropertyData,
         (HKAudioObjectID inObjectID, const HKAudioObjectPropertyAddress *inAddress, uint32_t inQualifierDataSize,
          const void *inQualifierData, uint32_t inDataSize, const void *inData)) {
    (void)inObjectID; (void)inQualifierDataSize; (void)inQualifierData;
    if (!inAddress || !inData) return kHKAudioHardwareBadObjectError;
    if (inAddress->mSelector == 'fsiz' && inDataSize >= sizeof(uint32_t)) {
        uint32_t frames = *(const uint32_t *)inData;
        if (frames >= 64 && frames <= 4096) g_buffer_frames = frames;
        return kHKAudioHardwareNoError;
    }
    if (inAddress->mSelector == 'nsrt' && inDataSize >= sizeof(double)) {
        double sr = *(const double *)inData;
        if (sr >= 8000.0 && sr <= 192000.0) g_sample_rate = sr;
        return kHKAudioHardwareNoError;
    }
    return kHKAudioHardwareNoError;
}

HK_CA_FN(OSStatus, AudioObjectAddPropertyListener,
         (HKAudioObjectID inObjectID, const HKAudioObjectPropertyAddress *inAddress, void *inListener, void *inClientData)) {
    (void)inObjectID; (void)inAddress; (void)inListener; (void)inClientData;
    return kHKAudioHardwareNoError;
}
HK_CA_FN(OSStatus, AudioObjectRemovePropertyListener,
         (HKAudioObjectID inObjectID, const HKAudioObjectPropertyAddress *inAddress, void *inListener, void *inClientData)) {
    (void)inObjectID; (void)inAddress; (void)inListener; (void)inClientData;
    return kHKAudioHardwareNoError;
}
HK_CA_FN(OSStatus, AudioObjectAddPropertyListenerBlock,
         (HKAudioObjectID inObjectID, const HKAudioObjectPropertyAddress *inAddress, dispatch_queue_t inDispatchQueue, void *inListener)) {
    (void)inObjectID; (void)inAddress; (void)inDispatchQueue; (void)inListener;
    return kHKAudioHardwareNoError;
}
HK_CA_FN(OSStatus, AudioObjectRemovePropertyListenerBlock,
         (HKAudioObjectID inObjectID, const HKAudioObjectPropertyAddress *inAddress, dispatch_queue_t inDispatchQueue, void *inListener)) {
    (void)inObjectID; (void)inAddress; (void)inDispatchQueue; (void)inListener;
    return kHKAudioHardwareNoError;
}

HK_CA_FN(OSStatus, AudioDeviceCreateIOProcID,
         (HKAudioObjectID inDevice, HKAudioDeviceIOProc inProc, void *inClientData, void **outIOProcID)) {
    (void)inDevice;
    if (!inProc || !outIOProcID) return kHKAudioHardwareBadObjectError;
    HKIOProcEntry *e = calloc(1, sizeof *e);
    if (!e) return -108;
    e->proc = inProc;
    e->clientData = inClientData;
    pthread_mutex_lock(&g_ca_lock);
    e->next = g_io_procs;
    g_io_procs = e;
    pthread_mutex_unlock(&g_ca_lock);
    *outIOProcID = e;
    return kHKAudioHardwareNoError;
}

HK_CA_FN(OSStatus, AudioDeviceCreateIOProcIDWithBlock,
         (void **outIOProcID, HKAudioObjectID inDevice, dispatch_queue_t inDispatchQueue, HKAudioDeviceIOBlock inIOBlock)) {
    (void)inDevice; (void)inDispatchQueue;
    if (!inIOBlock || !outIOProcID) return kHKAudioHardwareBadObjectError;
    HKIOProcEntry *e = calloc(1, sizeof *e);
    if (!e) return -108;
    e->block = (void *)CFBridgingRetain([inIOBlock copy]);
    pthread_mutex_lock(&g_ca_lock);
    e->next = g_io_procs;
    g_io_procs = e;
    pthread_mutex_unlock(&g_ca_lock);
    *outIOProcID = e;
    return kHKAudioHardwareNoError;
}

HK_CA_FN(OSStatus, AudioDeviceStart, (HKAudioObjectID inDevice, void *inProcID)) {
    (void)inDevice;
    HKIOProcEntry *e = (HKIOProcEntry *)inProcID;
    if (!e) return kHKAudioHardwareNoError;
    pthread_mutex_lock(&g_ca_lock);
    e->running = 1;
#if TARGET_OS_IPHONE
    OSStatus st = hk_ca_start_unit(e);
#else
    OSStatus st = kHKAudioHardwareNoError;
#endif
    pthread_mutex_unlock(&g_ca_lock);
    return st;
}

HK_CA_FN(OSStatus, AudioDeviceStop, (HKAudioObjectID inDevice, void *inProcID)) {
    (void)inDevice;
    HKIOProcEntry *e = (HKIOProcEntry *)inProcID;
    if (!e) return kHKAudioHardwareNoError;
    pthread_mutex_lock(&g_ca_lock);
    e->running = 0;
#if TARGET_OS_IPHONE
    if (e->unit) AudioOutputUnitStop(e->unit);
#endif
    pthread_mutex_unlock(&g_ca_lock);
    return kHKAudioHardwareNoError;
}

HK_CA_FN(OSStatus, AudioDeviceDestroyIOProcID, (HKAudioObjectID inDevice, void *inProcID)) {
    (void)inDevice;
    HKIOProcEntry *e = (HKIOProcEntry *)inProcID;
    if (!e) return kHKAudioHardwareNoError;
    pthread_mutex_lock(&g_ca_lock);
    HKIOProcEntry **pp = &g_io_procs;
    while (*pp) {
        if (*pp == e) { *pp = e->next; break; }
        pp = &(*pp)->next;
    }
    e->running = 0;
#if TARGET_OS_IPHONE
    if (e->unit) {
        AudioOutputUnitStop(e->unit);
        AudioUnitUninitialize(e->unit);
        AudioComponentInstanceDispose(e->unit);
        e->unit = NULL;
    }
#endif
    pthread_mutex_unlock(&g_ca_lock);
    if (e->block) {
        CFBridgingRelease(e->block);
        e->block = NULL;
    }
    free(e);
    return kHKAudioHardwareNoError;
}

/* Legacy CoreAudio HAL helpers (used by older SDL/OpenAL/FMOD builds) */
HK_CA_FN(OSStatus, AudioHardwareGetProperty, (HKAudioObjectPropertySelector inPropertyID, uint32_t *ioPropertyDataSize, void *outPropertyData)) {
    HKAudioObjectPropertyAddress addr = { inPropertyID, 'glob', 0 };
    return hk_ca_AudioObjectGetPropertyData(kHKAudioObjectSystemObject, &addr, 0, NULL, ioPropertyDataSize, outPropertyData);
}

HK_CA_FN(OSStatus, AudioHardwareGetPropertyInfo, (HKAudioObjectPropertySelector inPropertyID, uint32_t *outSize, Boolean *outWritable)) {
    HKAudioObjectPropertyAddress addr = { inPropertyID, 'glob', 0 };
    if (outWritable) *outWritable = false;
    return outSize ? hk_ca_AudioObjectGetPropertyDataSize(kHKAudioObjectSystemObject, &addr, 0, NULL, outSize) : kHKAudioHardwareNoError;
}

/* macOS apps (Blender/audaspace, SDL, DAWs) look up kAudioUnitSubType_DefaultOutput ('def '),
   kAudioUnitSubType_HALOutput ('ahal'), or kAudioUnitSubType_SystemOutput ('sys '). iOS only
   provides kAudioUnitSubType_RemoteIO ('rioc'), so map macOS output subtypes to RemoteIO. */
AudioComponent hk_audio_component_find_next(AudioComponent inComponent, const AudioComponentDescription *inDesc) {
#if TARGET_OS_IPHONE
    if (inDesc && inDesc->componentType == kAudioUnitType_Output) {
        OSType sub = inDesc->componentSubType;
        if (sub == 'def ' || sub == 'ahal' || sub == 'sys ') {
            AudioComponentDescription mapped = *inDesc;
            mapped.componentSubType = kAudioUnitSubType_RemoteIO;
            return AudioComponentFindNext(inComponent, &mapped);
        }
    }
#endif
    return AudioComponentFindNext(inComponent, inDesc);
}

/* macOS apps set/query HAL-only properties (kAudioDevicePropertyBufferFrameSize 'fsiz',
   kAudioOutputUnitProperty_CurrentDevice = 2000, kAudioDevicePropertyNominalSampleRate 'nsrt')
   on DefaultOutput/HALOutput AudioUnits. iOS RemoteIO returns kAudioUnitErr_InvalidProperty for
   these; accept/answer them cleanly so Blender (audaspace) and other CoreAudio apps proceed. */
OSStatus hk_audio_unit_set_property(AudioUnit inUnit, AudioUnitPropertyID inID, AudioUnitScope inScope,
                                    AudioUnitElement inElement, const void *inData, UInt32 inDataSize) {
    OSStatus st = AudioUnitSetProperty(inUnit, inID, inScope, inElement, inData, inDataSize);
#if TARGET_OS_IPHONE
    if (st != noErr) {
        if (inID == 'fsiz') {
            if (inData && inDataSize >= sizeof(UInt32)) {
                UInt32 maxFrames = *(const UInt32 *)inData;
                if (maxFrames > 0) {
                    (void)AudioUnitSetProperty(inUnit, kAudioUnitProperty_MaximumFramesPerSlice,
                                               kAudioUnitScope_Global, 0, &maxFrames, sizeof(maxFrames));
                }
            }
            return noErr;
        }
        if (inID == 2000 /* kAudioOutputUnitProperty_CurrentDevice */ || inID == 'nsrt') {
            return noErr;
        }
    }
#endif
    return st;
}

OSStatus hk_audio_unit_get_property(AudioUnit inUnit, AudioUnitPropertyID inID, AudioUnitScope inScope,
                                    AudioUnitElement inElement, void *outData, UInt32 *ioDataSize) {
    OSStatus st = AudioUnitGetProperty(inUnit, inID, inScope, inElement, outData, ioDataSize);
#if TARGET_OS_IPHONE
    if (st != noErr && outData && ioDataSize) {
        if (inID == 'fsiz' && *ioDataSize >= sizeof(UInt32)) {
            *(UInt32 *)outData = 512;
            *ioDataSize = sizeof(UInt32);
            return noErr;
        }
        if (inID == 2000 /* kAudioOutputUnitProperty_CurrentDevice */ && *ioDataSize >= sizeof(UInt32)) {
            *(UInt32 *)outData = kHKDefaultOutputDeviceID;
            *ioDataSize = sizeof(UInt32);
            return noErr;
        }
        if (inID == 'nsrt' && *ioDataSize >= sizeof(Float64)) {
            *(Float64 *)outData = 48000.0;
            *ioDataSize = sizeof(Float64);
            return noErr;
        }
    }
#endif
    return st;
}

/* macOS CoreAudio Clock (AudioToolbox/CoreAudioClock.h, absent on iOS): provide a safe non-null handle. */
static int g_ca_clock_dummy = 1;
HK_CA_FN(OSStatus, CAClockNew, (UInt32 inReservedFlags, void **outCAClock)) {
    (void)inReservedFlags;
    if (outCAClock) *outCAClock = &g_ca_clock_dummy;
    return noErr;
}
HK_CA_FN(OSStatus, CAClockSetProperty, (void *inCAClock, UInt32 inPropertyID, UInt32 inPropertyDataSize, const void *inPropertyData)) {
    (void)inCAClock; (void)inPropertyID; (void)inPropertyDataSize; (void)inPropertyData;
    return noErr;
}
HK_CA_FN(OSStatus, CAClockDispose, (void *inCAClock)) {
    (void)inCAClock;
    return noErr;
}



