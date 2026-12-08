/*
 * SpeakerSyncDriver.c
 *
 * Lightweight CoreAudio AudioServerPlugIn virtual 16-channel loopback device ("SpeakerSync")
 * with:
 *   - 16-channel packed interleaved Float32 streams at 44.1 kHz & 48 kHz
 *   - Zero-drift mach_absolute_time() host clock + lock-free Output->Input ring buffer
 *   - Switchable kAudioDevicePropertyPreferredChannelLayout (2.0 / 5.1 / 7.1 / 7.1.4 Atmos)
 *     via custom property 'ssly' (CFStringRef) or standard Audio MIDI Setup setter
 *   - Dynamic Output-scope kAudioDevicePropertyLatency via custom property 'sslt' (CFNumberRef)
 *     committed safely through RequestDeviceConfigurationChange -> PerformDeviceConfigurationChange
 *     (Input-scope latency remains 0 frames so loopback audio is never delayed)
 *   - Telemetry-only Output master Volume (-40..0 dB) & Mute controls so macOS keyboard
 *     F10/F11/F12 volume keys and native HUD work while passing bit-perfect Float32 audio
 *     into SpeakerSync's DSP engine.
 */

#include <CoreAudio/AudioHardware.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreAudioTypes/CoreAudioTypes.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// MARK: - Constants & Object IDs

// Must match Info.plist CFPlugInFactories UUID: 7A4C2E91-8F3B-4D1A-9E62-5C8B3A1D4F09
#define kSpeakerSyncFactoryUUID \
    CFUUIDGetConstantUUIDWithBytes(NULL, \
        0x7A, 0x4C, 0x2E, 0x91, 0x8F, 0x3B, 0x4D, 0x1A, \
        0x9E, 0x62, 0x5C, 0x8B, 0x3A, 0x1D, 0x4F, 0x09)

#define kDeviceName         CFSTR("SpeakerSync")
#define kDeviceManufacturer CFSTR("SpeakerSync")
#define kDeviceUID          CFSTR("com.speakersync.driver")
#define kDeviceModelUID     CFSTR("com.speakersync.driver.model")

#define kLoopbackDeviceName     CFSTR("SpeakerSync Loopback")
#define kLoopbackDeviceUID      CFSTR("com.speakersync.driver.loopback")
#define kLoopbackDeviceModelUID CFSTR("com.speakersync.driver.loopback.model")

#define kNumChannels            16U
#define kRingBufferFrames       65536U   // Power of two (~1.36 s @ 48 kHz)
#define kRingBufferMask         (kRingBufferFrames - 1U)
#define kZeroTimeStampPeriod    16384U   // >= 10923 per AudioServerPlugIn.h
#define kSafetyOffsetFrames     64U
#define kMaxExtraLatencyFrames  192000U  // 4.0 s @ 48 kHz

#define kVolumeMinDB            (-40.0f)
#define kVolumeMaxDB            (0.0f)

// Custom properties marshaled across coreaudiod sandbox via kAudioObjectPropertyCustomPropertyInfoList
enum {
    kSpeakerSyncPropertyOutputLatency = 'sslt', // CFPropertyList (CFNumber SInt32 frames)
    kSpeakerSyncPropertyChannelLayout = 'ssly', // CFString ("2.0", "5.1", "7.1", "7.1.4")
    kSpeakerSyncPropertyAudioPull     = 'ssau'  // CFPropertyList (CFDataRef header + interleaved Float32)
};

enum {
    kObjectID_PlugIn              = kAudioObjectPlugInObject, // 1
    kObjectID_Device              = 2,  // Output-only public device (Default Output / Atmos sink)
    kObjectID_Stream_Input        = 3,
    kObjectID_Stream_Output       = 4,
    kObjectID_Volume_Output       = 5,
    kObjectID_Mute_Output         = 6,
    kObjectID_LoopbackDevice      = 7   // Input-only hidden loopback device read exclusively by SpeakerSync
};

static Boolean IsDeviceObjectID(AudioObjectID objID) {
    return objID == kObjectID_Device || objID == kObjectID_LoopbackDevice;
}

enum {
    kLayoutMode_2_0   = 0,
    kLayoutMode_5_1   = 1,
    kLayoutMode_7_1   = 2,
    kLayoutMode_7_1_4 = 3
};

enum {
    kConfigChange_SampleRate       = 1,
    kConfigChange_Latency          = 2,
    kConfigChange_Layout           = 3,
    kConfigChange_LoopbackRateSync = 4
};

// MARK: - Global Driver State

static pthread_mutex_t           gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static AudioServerPlugInHostRef  gPlugInHost = NULL;
static UInt32                    gPlugInRefCount = 0;

static Float64                   gSampleRate = 48000.0;
static Float64                   gPendingSampleRate = 48000.0;
static UInt32                    gOutputLatencyFrames = 0;
static UInt32                    gPendingOutputLatencyFrames = 0;
static UInt32                    gLayoutMode = kLayoutMode_7_1_4;
static UInt32                    gPendingLayoutMode = kLayoutMode_7_1_4;

// Telemetry-only output controls (never attenuate loopback audio)
static _Atomic float             gVolumeScalar = 0.85f;
static _Atomic uint32_t          gMuteValue = 0;

// IO & timing state
static UInt64                    gOutIOClientCount = 0;
static UInt64                    gInIOClientCount = 0;
static UInt64                    gAnchorHostTime = 0;
static Float64                   gHostTicksPerFrame = 0.0;
static UInt64                    gClockSeed = 1;
static mach_timebase_info_data_t gTimebase = { 0, 0 };

// Lock-free Output -> Input loopback ring buffer
static Float32*                  gRingBuffer = NULL;
static _Atomic uint64_t          gLastWriteStart = 0;
static _Atomic uint64_t          gLastWriteEnd = 0;
static _Atomic uint32_t          gOutIOActive = 0;
static _Atomic uint64_t          gPullReadPos = 0;

enum {
    kAudioPullMagic     = 0x53534155U, // 'SSAU'
    kMaxAudioPullFrames = 4096U
};

typedef struct {
    uint32_t magic;
    uint32_t channels;
    uint32_t frames;
    uint32_t flags; // bit 0: output IO active
} SpeakerSyncPullHeader;

// MARK: - Helpers

static void UpdateHostTicksPerFrameLocked(void) {
    if (gTimebase.denom == 0) {
        mach_timebase_info(&gTimebase);
    }
    Float64 ticksPerSecond = ((Float64)gTimebase.denom / (Float64)gTimebase.numer) * 1.0e9;
    gHostTicksPerFrame = ticksPerSecond / gSampleRate;
}

static Float32 ScalarToDB(Float32 scalar) {
    if (scalar <= 0.0f) return kVolumeMinDB;
    if (scalar >= 1.0f) return kVolumeMaxDB;
    // Slight perceptual taper (matches macOS audio sliders smoothly across -40..0 dB)
    Float32 shaped = powf(scalar, 1.5f);
    return kVolumeMinDB + shaped * (kVolumeMaxDB - kVolumeMinDB);
}

static Float32 DBToScalar(Float32 db) {
    if (db <= kVolumeMinDB) return 0.0f;
    if (db >= kVolumeMaxDB) return 1.0f;
    Float32 norm = (db - kVolumeMinDB) / (kVolumeMaxDB - kVolumeMinDB);
    return powf(norm, 1.0f / 1.5f);
}

static CFStringRef LayoutModeToString(UInt32 mode) {
    switch (mode) {
        case kLayoutMode_2_0:   return CFSTR("2.0");
        case kLayoutMode_5_1:   return CFSTR("5.1");
        case kLayoutMode_7_1:   return CFSTR("7.1");
        case kLayoutMode_7_1_4:
        default:                return CFSTR("7.1.4");
    }
}

static Boolean ParseLayoutString(CFStringRef str, UInt32* outMode) {
    if (!str || CFGetTypeID(str) != CFStringGetTypeID()) return false;
    if (CFStringCompare(str, CFSTR("2.0"), 0) == kCFCompareEqualTo ||
        CFStringCompare(str, CFSTR("stereo"), kCFCompareCaseInsensitive) == kCFCompareEqualTo) {
        *outMode = kLayoutMode_2_0;
        return true;
    }
    if (CFStringCompare(str, CFSTR("5.1"), 0) == kCFCompareEqualTo) {
        *outMode = kLayoutMode_5_1;
        return true;
    }
    if (CFStringCompare(str, CFSTR("7.1"), 0) == kCFCompareEqualTo) {
        *outMode = kLayoutMode_7_1;
        return true;
    }
    if (CFStringCompare(str, CFSTR("7.1.4"), 0) == kCFCompareEqualTo) {
        *outMode = kLayoutMode_7_1_4;
        return true;
    }
    return false;
}

static UInt32 ChannelLayoutByteSize(void) {
    return (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) +
                    kNumChannels * sizeof(AudioChannelDescription));
}

static void FillChannelLayout(AudioChannelLayout* layout, UInt32 mode) {
    memset(layout, 0, ChannelLayoutByteSize());
    layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
    layout->mChannelBitmap = 0;
    layout->mNumberChannelDescriptions = kNumChannels;

    for (UInt32 i = 0; i < kNumChannels; ++i) {
        layout->mChannelDescriptions[i].mChannelLabel = kAudioChannelLabel_Unused;
    }

    // Channel order matches Audio MIDI Setup & CoreAudioHelpers.swift (SurroundFormat)
    layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
    layout->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;

    if (mode == kLayoutMode_5_1) {
        layout->mChannelDescriptions[2].mChannelLabel = kAudioChannelLabel_Center;
        layout->mChannelDescriptions[3].mChannelLabel = kAudioChannelLabel_LFEScreen;
        layout->mChannelDescriptions[4].mChannelLabel = kAudioChannelLabel_LeftSurround;
        layout->mChannelDescriptions[5].mChannelLabel = kAudioChannelLabel_RightSurround;
    } else if (mode == kLayoutMode_7_1 || mode == kLayoutMode_7_1_4) {
        layout->mChannelDescriptions[2].mChannelLabel = kAudioChannelLabel_Center;
        layout->mChannelDescriptions[3].mChannelLabel = kAudioChannelLabel_LFEScreen;
        layout->mChannelDescriptions[4].mChannelLabel = kAudioChannelLabel_LeftSurround;
        layout->mChannelDescriptions[5].mChannelLabel = kAudioChannelLabel_RightSurround;
        layout->mChannelDescriptions[6].mChannelLabel = kAudioChannelLabel_RearSurroundLeft;
        layout->mChannelDescriptions[7].mChannelLabel = kAudioChannelLabel_RearSurroundRight;
        if (mode == kLayoutMode_7_1_4) {
            layout->mChannelDescriptions[8].mChannelLabel  = kAudioChannelLabel_VerticalHeightLeft;
            layout->mChannelDescriptions[9].mChannelLabel  = kAudioChannelLabel_VerticalHeightRight;
            /* Rear heights use the same labels as kAudioChannelLayoutTag_Atmos_7_1_4
             * ([L R C LFE Ls Rs Rls Rrs Vhl Vhr Ltr Rtr] = 1,2,3,4,5,6,33,34,13,15,52,54),
             * i.e. LeftTopRear/RightTopRear, not TopBackLeft/TopBackRight (16/18). We keep
             * UseChannelDescriptions rather than reporting the 12-channel Atmos tag because
             * the device has 16 channels (12..15 are Unused). */
            layout->mChannelDescriptions[10].mChannelLabel = kAudioChannelLabel_LeftTopRear;
            layout->mChannelDescriptions[11].mChannelLabel = kAudioChannelLabel_RightTopRear;
        }
    }
}

/* MARK: - Preferred-layout setter: match labels to a mode
 *
 * Audio MIDI Setup (or any client) hands us a layout. We pick the mode by WHICH speakers it
 * names, not by how many: any height speaker -> 7.1.4, rear surrounds -> 7.1, centre/LFE/
 * surrounds -> 5.1, only L/R/mono -> 2.0. Only when no label is recognised (e.g. all
 * Discrete_N) do we fall back to counting the non-Unused channels. */
static Boolean LabelIsHeight(AudioChannelLabel l) {
    switch (l) {
        /* VerticalHeight* == Left/Center/RightTopFront (13-15); TopCenterSurround == CenterTopMiddle (12) */
        case kAudioChannelLabel_VerticalHeightLeft:
        case kAudioChannelLabel_VerticalHeightCenter:
        case kAudioChannelLabel_VerticalHeightRight:
        case kAudioChannelLabel_TopCenterSurround:
        case kAudioChannelLabel_TopBackLeft:
        case kAudioChannelLabel_TopBackCenter:
        case kAudioChannelLabel_TopBackRight:
        case kAudioChannelLabel_LeftTopMiddle:
        case kAudioChannelLabel_RightTopMiddle:
        case kAudioChannelLabel_LeftTopRear:
        case kAudioChannelLabel_CenterTopRear:
        case kAudioChannelLabel_RightTopRear:
            return true;
        default:
            return false;
    }
}

static Boolean LabelIsRearSurround(AudioChannelLabel l) {
    switch (l) {
        case kAudioChannelLabel_RearSurroundLeft:
        case kAudioChannelLabel_RearSurroundRight:
        case kAudioChannelLabel_LeftSurroundDirect:
        case kAudioChannelLabel_RightSurroundDirect:
        case kAudioChannelLabel_CenterSurround:
        case kAudioChannelLabel_LeftBackSurround:
        case kAudioChannelLabel_RightBackSurround:
            return true;
        default:
            return false;
    }
}

static Boolean LabelIsFiveOne(AudioChannelLabel l) {
    switch (l) {
        case kAudioChannelLabel_Center:
        case kAudioChannelLabel_LFEScreen:
        case kAudioChannelLabel_LFE2:
        case kAudioChannelLabel_LeftSurround:
        case kAudioChannelLabel_RightSurround:
        case kAudioChannelLabel_LeftCenter:
        case kAudioChannelLabel_RightCenter:
        case kAudioChannelLabel_LeftWide:
        case kAudioChannelLabel_RightWide:
            return true;
        default:
            return false;
    }
}

static Boolean LabelIsStereo(AudioChannelLabel l) {
    return l == kAudioChannelLabel_Left || l == kAudioChannelLabel_Right ||
           l == kAudioChannelLabel_Mono || l == kAudioChannelLabel_HeadphonesLeft ||
           l == kAudioChannelLabel_HeadphonesRight;
}

static UInt32 LayoutModeForCount(UInt32 active) {
    if (active <= 2)  return kLayoutMode_2_0;
    if (active <= 6)  return kLayoutMode_5_1;
    if (active <= 8)  return kLayoutMode_7_1;
    return kLayoutMode_7_1_4;
}

static UInt32 LayoutModeForLabels(const AudioChannelDescription* d, UInt32 count) {
    Boolean height = false, rear = false, five = false, stereo = false;
    UInt32 active = 0;
    for (UInt32 i = 0; i < count; ++i) {
        AudioChannelLabel l = d[i].mChannelLabel;
        if (l == kAudioChannelLabel_Unused || l == kAudioChannelLabel_Unknown) continue;
        active += 1;
        if (LabelIsHeight(l))            height = true;
        else if (LabelIsRearSurround(l)) rear = true;
        else if (LabelIsFiveOne(l))      five = true;
        else if (LabelIsStereo(l))       stereo = true;
    }
    if (height) return kLayoutMode_7_1_4;
    if (rear)   return kLayoutMode_7_1;
    if (five)   return kLayoutMode_5_1;
    if (stereo) return kLayoutMode_2_0;
    return LayoutModeForCount(active);   /* nothing recognised (Discrete_N, ...) */
}

static UInt32 LayoutModeForBitmap(AudioChannelBitmap b) {
    if (b & (kAudioChannelBit_VerticalHeightLeft | kAudioChannelBit_VerticalHeightCenter |
             kAudioChannelBit_VerticalHeightRight | kAudioChannelBit_TopCenterSurround |
             kAudioChannelBit_TopBackLeft | kAudioChannelBit_TopBackCenter |
             kAudioChannelBit_TopBackRight | kAudioChannelBit_LeftTopFront |
             kAudioChannelBit_CenterTopFront | kAudioChannelBit_RightTopFront |
             kAudioChannelBit_LeftTopMiddle | kAudioChannelBit_CenterTopMiddle |
             kAudioChannelBit_RightTopMiddle | kAudioChannelBit_LeftTopRear |
             kAudioChannelBit_CenterTopRear | kAudioChannelBit_RightTopRear)) {
        return kLayoutMode_7_1_4;
    }
    if (b & (kAudioChannelBit_LeftSurroundDirect | kAudioChannelBit_RightSurroundDirect |
             kAudioChannelBit_CenterSurround)) {
        return kLayoutMode_7_1;
    }
    if (b & (kAudioChannelBit_Center | kAudioChannelBit_LFEScreen | kAudioChannelBit_LeftSurround |
             kAudioChannelBit_RightSurround | kAudioChannelBit_LeftCenter | kAudioChannelBit_RightCenter)) {
        return kLayoutMode_5_1;
    }
    if (b & (kAudioChannelBit_Left | kAudioChannelBit_Right)) return kLayoutMode_2_0;
    return kLayoutMode_7_1_4;
}

static UInt32 LayoutModeForTag(AudioChannelLayoutTag tag) {
    switch (tag) {
        case kAudioChannelLayoutTag_Mono:
        case kAudioChannelLayoutTag_Stereo:
        case kAudioChannelLayoutTag_StereoHeadphones:
            return kLayoutMode_2_0;
        /* MPEG_5_1_A == AudioUnit_5_1 == ITU_3_2_1; MPEG_7_1_C == AudioUnit_7_1 == ITU_3_4_1;
         * MPEG_7_1_A == AudioUnit_7_1_Front */
        case kAudioChannelLayoutTag_MPEG_5_1_A:
        case kAudioChannelLayoutTag_MPEG_5_1_B:
        case kAudioChannelLayoutTag_MPEG_5_1_C:
        case kAudioChannelLayoutTag_MPEG_5_1_D:
            return kLayoutMode_5_1;
        case kAudioChannelLayoutTag_MPEG_7_1_A:
        case kAudioChannelLayoutTag_MPEG_7_1_B:
        case kAudioChannelLayoutTag_MPEG_7_1_C:
        case kAudioChannelLayoutTag_EAC3_7_1_A:
            return kLayoutMode_7_1;
        case kAudioChannelLayoutTag_Atmos_5_1_2:
        case kAudioChannelLayoutTag_Atmos_5_1_4:
        case kAudioChannelLayoutTag_Atmos_7_1_2:
        case kAudioChannelLayoutTag_Atmos_7_1_4:
        case kAudioChannelLayoutTag_Atmos_9_1_6:
            return kLayoutMode_7_1_4;
        default:
            /* Unknown tag: fall back to its channel count. */
            return LayoutModeForCount(AudioChannelLayoutTag_GetNumberOfChannels(tag));
    }
}

static void FillStreamFormat(AudioStreamBasicDescription* fmt, Float64 rate) {
    memset(fmt, 0, sizeof(*fmt));
    fmt->mSampleRate       = rate;
    fmt->mFormatID         = kAudioFormatLinearPCM;
    fmt->mFormatFlags      = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    fmt->mBytesPerPacket   = kNumChannels * sizeof(Float32);
    fmt->mFramesPerPacket  = 1;
    fmt->mBytesPerFrame    = kNumChannels * sizeof(Float32);
    fmt->mChannelsPerFrame = kNumChannels;
    fmt->mBitsPerChannel   = 32;
}

static void NotifyPropertiesAsync(AudioObjectID objID, UInt32 count, const AudioObjectPropertyAddress* addrs) {
    if (!gPlugInHost || count == 0) return;
    AudioObjectPropertyAddress* copy = (AudioObjectPropertyAddress*)malloc(count * sizeof(AudioObjectPropertyAddress));
    if (!copy) return;
    memcpy(copy, addrs, count * sizeof(AudioObjectPropertyAddress));
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (gPlugInHost) {
            gPlugInHost->PropertiesChanged(gPlugInHost, objID, count, copy);
        }
        free(copy);
    });
}

static void RequestConfigChangeAsync(AudioObjectID devID, UInt64 action) {
    if (!gPlugInHost) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (gPlugInHost) {
            gPlugInHost->RequestDeviceConfigurationChange(gPlugInHost, devID, action, NULL);
        }
    });
}

// MARK: - Forward Declarations

static AudioServerPlugInDriverInterface gDriverInterface;
static AudioServerPlugInDriverInterface* gDriverInterfacePtr = &gDriverInterface;

// MARK: - IUnknown

static HRESULT SpeakerSync_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface) {
    (void)inDriver;
    if (!outInterface) return E_POINTER;
    CFUUIDRef req = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (CFEqual(req, IUnknownUUID) || CFEqual(req, kAudioServerPlugInDriverInterfaceUUID)) {
        CFRelease(req);
        pthread_mutex_lock(&gStateMutex);
        gPlugInRefCount += 1;
        pthread_mutex_unlock(&gStateMutex);
        *outInterface = &gDriverInterfacePtr;
        return S_OK;
    }
    CFRelease(req);
    *outInterface = NULL;
    return E_NOINTERFACE;
}

static ULONG SpeakerSync_AddRef(void* inDriver) {
    (void)inDriver;
    pthread_mutex_lock(&gStateMutex);
    ULONG count = ++gPlugInRefCount;
    pthread_mutex_unlock(&gStateMutex);
    return count;
}

static ULONG SpeakerSync_Release(void* inDriver) {
    (void)inDriver;
    pthread_mutex_lock(&gStateMutex);
    ULONG count = gPlugInRefCount > 0 ? --gPlugInRefCount : 0;
    pthread_mutex_unlock(&gStateMutex);
    return count;
}

// MARK: - Basic Operations

static OSStatus SpeakerSync_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    (void)inDriver;
    pthread_mutex_lock(&gStateMutex);
    gPlugInHost = inHost;
    UpdateHostTicksPerFrameLocked();
    if (!gRingBuffer) {
        gRingBuffer = (Float32*)calloc((size_t)kRingBufferFrames * kNumChannels, sizeof(Float32));
    }
    pthread_mutex_unlock(&gStateMutex);
    return gRingBuffer ? kAudioHardwareNoError : kAudioHardwareUnspecifiedError;
}

static OSStatus SpeakerSync_CreateDevice(AudioServerPlugInDriverRef inDriver,
                                         CFDictionaryRef inDescription,
                                         const AudioServerPlugInClientInfo* inClientInfo,
                                         AudioObjectID* outDeviceObjectID) {
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus SpeakerSync_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus SpeakerSync_AddDeviceClient(AudioServerPlugInDriverRef inDriver,
                                            AudioObjectID inDeviceObjectID,
                                            const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inDriver; (void)inClientInfo;
    return IsDeviceObjectID(inDeviceObjectID) ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus SpeakerSync_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver,
                                               AudioObjectID inDeviceObjectID,
                                               const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inDriver; (void)inClientInfo;
    return IsDeviceObjectID(inDeviceObjectID) ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus SpeakerSync_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver,
                                                             AudioObjectID inDeviceObjectID,
                                                             UInt64 inChangeAction,
                                                             void* inChangeInfo) {
    (void)inDriver; (void)inChangeInfo;
    if (!IsDeviceObjectID(inDeviceObjectID)) return kAudioHardwareBadObjectError;

    pthread_mutex_lock(&gStateMutex);
    switch (inChangeAction) {
        case kConfigChange_SampleRate:
            if (gPendingSampleRate == 44100.0 || gPendingSampleRate == 48000.0) {
                gSampleRate = gPendingSampleRate;
                UpdateHostTicksPerFrameLocked();
                gClockSeed += 1;
            }
            break;
        case kConfigChange_Latency:
            gOutputLatencyFrames = gPendingOutputLatencyFrames;
            break;
        case kConfigChange_Layout:
            gLayoutMode = gPendingLayoutMode;
            break;
        case kConfigChange_LoopbackRateSync:
        default:
            break;
    }
    pthread_mutex_unlock(&gStateMutex);

    if (inChangeAction == kConfigChange_Latency) {
        AudioObjectPropertyAddress addrs[2] = {
            { kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain },
            { kSpeakerSyncPropertyOutputLatency, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain }
        };
        NotifyPropertiesAsync(kObjectID_Device, 2, addrs);
    } else if (inChangeAction == kConfigChange_Layout) {
        AudioObjectPropertyAddress addrs[2] = {
            { kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain },
            { kSpeakerSyncPropertyChannelLayout, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain }
        };
        NotifyPropertiesAsync(kObjectID_Device, 2, addrs);
    } else if (inChangeAction == kConfigChange_SampleRate) {
        AudioObjectPropertyAddress addr = {
            kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
        };
        NotifyPropertiesAsync(kObjectID_Device, 1, &addr);
        RequestConfigChangeAsync(kObjectID_LoopbackDevice, kConfigChange_LoopbackRateSync);
    } else if (inChangeAction == kConfigChange_LoopbackRateSync) {
        AudioObjectPropertyAddress addr = {
            kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
        };
        NotifyPropertiesAsync(kObjectID_LoopbackDevice, 1, &addr);
    }
    return kAudioHardwareNoError;
}

static OSStatus SpeakerSync_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver,
                                                           AudioObjectID inDeviceObjectID,
                                                           UInt64 inChangeAction,
                                                           void* inChangeInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
    return kAudioHardwareNoError;
}

// MARK: - Property Helpers: PlugIn

static Boolean PlugIn_HasProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyResourceBundle:
            return true;
        default:
            return false;
    }
}

static OSStatus PlugIn_GetPropertyDataSize(const AudioObjectPropertyAddress* addr, UInt32* outSize) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
        case kAudioPlugInPropertyTranslateUIDToDevice:
            *outSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
            *outSize = 2 * sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyManufacturer:
        case kAudioPlugInPropertyResourceBundle:
            *outSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus PlugIn_GetPropertyData(const AudioObjectPropertyAddress* addr,
                                       UInt32 inQualSize, const void* inQualData,
                                       UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID*)outData = kAudioObjectClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID*)outData = kAudioPlugInClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectID*)outData = kAudioObjectUnknown;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyManufacturer:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *(CFStringRef*)outData = CFRetain(kDeviceManufacturer);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: {
            AudioObjectID* list = (AudioObjectID*)outData;
            UInt32 maxItems = inDataSize / sizeof(AudioObjectID);
            UInt32 count = 0;
            if (count < maxItems) list[count++] = kObjectID_Device;
            if (count < maxItems) list[count++] = kObjectID_LoopbackDevice;
            *outDataSize = count * sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            if (inQualSize < sizeof(CFStringRef) || !inQualData) return kAudioHardwareBadPropertySizeError;
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            CFStringRef uid = *(const CFStringRef*)inQualData;
            AudioObjectID devID = kAudioObjectUnknown;
            if (uid && CFEqual(uid, kDeviceUID)) devID = kObjectID_Device;
            else if (uid && CFEqual(uid, kLoopbackDeviceUID)) devID = kObjectID_LoopbackDevice;
            *(AudioObjectID*)outData = devID;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }
        case kAudioPlugInPropertyResourceBundle:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *(CFStringRef*)outData = CFRetain(CFSTR(""));
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

// MARK: - Property Helpers: Device

static Boolean Device_HasProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioObjectPropertyControlList:
        case kAudioObjectPropertyCustomPropertyInfoList:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyRelatedDevices:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertyStreams:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyNominalSampleRate:
        case kAudioDevicePropertyAvailableNominalSampleRates:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyPreferredChannelsForStereo:
        case kAudioDevicePropertyPreferredChannelLayout:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyBufferFrameSizeRange:
        case kAudioDevicePropertyClockAlgorithm:
        case kAudioDevicePropertyClockIsStable:
        case kSpeakerSyncPropertyOutputLatency:
        case kSpeakerSyncPropertyChannelLayout:
        case kSpeakerSyncPropertyAudioPull:
            return true;
        default:
            return false;
    }
}

static OSStatus Device_IsPropertySettable(const AudioObjectPropertyAddress* addr, Boolean* outSettable) {
    switch (addr->mSelector) {
        case kAudioDevicePropertyNominalSampleRate:
        case kAudioDevicePropertyPreferredChannelLayout:
        case kSpeakerSyncPropertyOutputLatency:
        case kSpeakerSyncPropertyChannelLayout:
            *outSettable = true;
            return kAudioHardwareNoError;
        default:
            *outSettable = false;
            return kAudioHardwareNoError;
    }
}

static OSStatus Device_GetPropertyDataSize(const AudioObjectPropertyAddress* addr, UInt32* outSize) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
        case kAudioDevicePropertyRelatedDevices:
            *outSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
        case kSpeakerSyncPropertyChannelLayout:
            *outSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kSpeakerSyncPropertyOutputLatency:
        case kSpeakerSyncPropertyAudioPull:
            *outSize = sizeof(CFPropertyListRef);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyCustomPropertyInfoList:
            *outSize = 3 * sizeof(AudioServerPlugInCustomPropertyInfo);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
            if (addr->mScope == kAudioObjectPropertyScopeInput) {
                *outSize = 0;
            } else {
                *outSize = 3 * sizeof(AudioObjectID); // out stream + volume + mute
            }
            return kAudioHardwareNoError;
        case kAudioObjectPropertyControlList:
            if (addr->mScope == kAudioObjectPropertyScopeInput) {
                *outSize = 0;
            } else {
                *outSize = 2 * sizeof(AudioObjectID); // volume + mute
            }
            return kAudioHardwareNoError;
        case kAudioDevicePropertyStreams:
            if (addr->mScope == kAudioObjectPropertyScopeInput) {
                *outSize = 0;
            } else {
                *outSize = 1 * sizeof(AudioObjectID);
            }
            return kAudioHardwareNoError;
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
        case kAudioDevicePropertyClockAlgorithm:
        case kAudioDevicePropertyClockIsStable:
            *outSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyNominalSampleRate:
            *outSize = sizeof(Float64);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyBufferFrameSizeRange:
            *outSize = sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyAvailableNominalSampleRates:
            *outSize = 2 * sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyPreferredChannelsForStereo:
            *outSize = 2 * sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyPreferredChannelLayout:
            *outSize = ChannelLayoutByteSize();
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Device_GetPropertyData(const AudioObjectPropertyAddress* addr,
                                       UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID*)outData = kAudioObjectClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID*)outData = kAudioDeviceClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectID*)outData = kObjectID_PlugIn;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyName:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *(CFStringRef*)outData = CFRetain(kDeviceName);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyManufacturer:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *(CFStringRef*)outData = CFRetain(kDeviceManufacturer);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyDeviceUID:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *(CFStringRef*)outData = CFRetain(kDeviceUID);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyModelUID:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *(CFStringRef*)outData = CFRetain(kDeviceModelUID);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyCustomPropertyInfoList: {
            UInt32 need = 3 * sizeof(AudioServerPlugInCustomPropertyInfo);
            if (inDataSize < need) return kAudioHardwareBadPropertySizeError;
            AudioServerPlugInCustomPropertyInfo* info = (AudioServerPlugInCustomPropertyInfo*)outData;
            info[0].mSelector          = kSpeakerSyncPropertyOutputLatency;
            info[0].mPropertyDataType  = kAudioServerPlugInCustomPropertyDataTypeCFPropertyList;
            info[0].mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone;
            info[1].mSelector          = kSpeakerSyncPropertyChannelLayout;
            info[1].mPropertyDataType  = kAudioServerPlugInCustomPropertyDataTypeCFString;
            info[1].mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone;
            info[2].mSelector          = kSpeakerSyncPropertyAudioPull;
            info[2].mPropertyDataType  = kAudioServerPlugInCustomPropertyDataTypeCFPropertyList;
            info[2].mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone;
            *outDataSize = need;
            return kAudioHardwareNoError;
        }
        case kAudioObjectPropertyOwnedObjects: {
            if (addr->mScope == kAudioObjectPropertyScopeInput) {
                *outDataSize = 0;
                return kAudioHardwareNoError;
            }
            AudioObjectID* list = (AudioObjectID*)outData;
            UInt32 maxItems = inDataSize / sizeof(AudioObjectID);
            UInt32 count = 0;
            if (count < maxItems) list[count++] = kObjectID_Stream_Output;
            if (count < maxItems) list[count++] = kObjectID_Volume_Output;
            if (count < maxItems) list[count++] = kObjectID_Mute_Output;
            *outDataSize = count * sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }
        case kAudioObjectPropertyControlList: {
            if (addr->mScope == kAudioObjectPropertyScopeInput) {
                *outDataSize = 0;
                return kAudioHardwareNoError;
            }
            AudioObjectID* list = (AudioObjectID*)outData;
            UInt32 maxItems = inDataSize / sizeof(AudioObjectID);
            UInt32 count = 0;
            if (count < maxItems) list[count++] = kObjectID_Volume_Output;
            if (count < maxItems) list[count++] = kObjectID_Mute_Output;
            *outDataSize = count * sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyStreams: {
            if (addr->mScope == kAudioObjectPropertyScopeInput) {
                *outDataSize = 0;
                return kAudioHardwareNoError;
            }
            AudioObjectID* list = (AudioObjectID*)outData;
            UInt32 maxItems = inDataSize / sizeof(AudioObjectID);
            UInt32 count = 0;
            if (count < maxItems) list[count++] = kObjectID_Stream_Output;
            *outDataSize = count * sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyTransportType:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32*)outData = kAudioDeviceTransportTypeVirtual;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyRelatedDevices:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectID*)outData = kObjectID_Device;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyClockDomain:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32*)outData = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyIsHidden:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32*)outData = 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyClockIsStable:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32*)outData = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32*)outData = (addr->mScope == kAudioObjectPropertyScopeInput) ? 0 : 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyDeviceIsRunning:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            pthread_mutex_lock(&gStateMutex);
            *(UInt32*)outData = (gOutIOClientCount > 0) ? 1 : 0;
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyLatency:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            if (addr->mScope == kAudioObjectPropertyScopeOutput) {
                pthread_mutex_lock(&gStateMutex);
                *(UInt32*)outData = gOutputLatencyFrames;
                pthread_mutex_unlock(&gStateMutex);
            } else {
                // Input scope latency is ALWAYS 0 so loopback audio is never delayed
                *(UInt32*)outData = 0;
            }
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertySafetyOffset:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32*)outData = kSafetyOffsetFrames;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyNominalSampleRate:
            if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
            pthread_mutex_lock(&gStateMutex);
            *(Float64*)outData = gSampleRate;
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = sizeof(Float64);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            UInt32 need = 2 * sizeof(AudioValueRange);
            if (inDataSize < need) return kAudioHardwareBadPropertySizeError;
            AudioValueRange* r = (AudioValueRange*)outData;
            r[0].mMinimum = 44100.0; r[0].mMaximum = 44100.0;
            r[1].mMinimum = 48000.0; r[1].mMaximum = 48000.0;
            *outDataSize = need;
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyBufferFrameSizeRange: {
            if (inDataSize < sizeof(AudioValueRange)) return kAudioHardwareBadPropertySizeError;
            AudioValueRange* r = (AudioValueRange*)outData;
            r->mMinimum = 64.0;
            r->mMaximum = 1024.0;
            *outDataSize = sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            if (inDataSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            UInt32* ch = (UInt32*)outData;
            ch[0] = 1;
            ch[1] = 2;
            *outDataSize = 2 * sizeof(UInt32);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyPreferredChannelLayout: {
            UInt32 need = ChannelLayoutByteSize();
            if (inDataSize < need) return kAudioHardwareBadPropertySizeError;
            pthread_mutex_lock(&gStateMutex);
            UInt32 mode = gLayoutMode;
            pthread_mutex_unlock(&gStateMutex);
            FillChannelLayout((AudioChannelLayout*)outData, mode);
            *outDataSize = need;
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyZeroTimeStampPeriod:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32*)outData = kZeroTimeStampPeriod;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyClockAlgorithm:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32*)outData = kAudioDeviceClockAlgorithmRaw;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kSpeakerSyncPropertyOutputLatency: {
            if (inDataSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
            pthread_mutex_lock(&gStateMutex);
            SInt32 frames = (SInt32)gOutputLatencyFrames;
            pthread_mutex_unlock(&gStateMutex);
            *(CFPropertyListRef*)outData = CFNumberCreate(NULL, kCFNumberSInt32Type, &frames);
            *outDataSize = sizeof(CFPropertyListRef);
            return kAudioHardwareNoError;
        }
        case kSpeakerSyncPropertyChannelLayout: {
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            pthread_mutex_lock(&gStateMutex);
            UInt32 mode = gLayoutMode;
            pthread_mutex_unlock(&gStateMutex);
            *(CFStringRef*)outData = CFRetain(LayoutModeToString(mode));
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        }
        case kSpeakerSyncPropertyAudioPull: {
            if (inDataSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
            uint32_t active = atomic_load_explicit(&gOutIOActive, memory_order_acquire);
            uint64_t writeEnd = atomic_load_explicit(&gLastWriteEnd, memory_order_acquire);
            uint64_t readPos = 0;
            UInt32 toCopy = 0;
            if (active && gRingBuffer && writeEnd > 0) {
                readPos = atomic_load_explicit(&gPullReadPos, memory_order_relaxed);
                if (readPos == 0 || readPos > writeEnd ||
                    (writeEnd - readPos) > (uint64_t)kMaxAudioPullFrames) {
                    readPos = (writeEnd > 512ULL) ? (writeEnd - 512ULL) : 0ULL;
                }
                uint64_t avail = writeEnd - readPos;
                toCopy = (avail > (uint64_t)kMaxAudioPullFrames) ? kMaxAudioPullFrames : (UInt32)avail;
            }
            const size_t frameBytes = (size_t)kNumChannels * sizeof(Float32);
            const size_t totalBytes = sizeof(SpeakerSyncPullHeader) + (size_t)toCopy * frameBytes;
            CFMutableDataRef data = CFDataCreateMutable(NULL, (CFIndex)totalBytes);
            if (!data) return kAudioHardwareUnspecifiedError;
            CFDataSetLength(data, (CFIndex)totalBytes);
            UInt8* outBytes = CFDataGetMutableBytePtr(data);
            SpeakerSyncPullHeader hdr;
            hdr.magic    = kAudioPullMagic;
            hdr.channels = kNumChannels;
            hdr.frames   = toCopy;
            hdr.flags    = active ? 1U : 0U;
            memcpy(outBytes, &hdr, sizeof(hdr));
            if (toCopy > 0) {
                UInt32 ringOffset = (UInt32)(readPos & kRingBufferMask);
                UInt32 first = kRingBufferFrames - ringOffset;
                if (first > toCopy) first = toCopy;
                UInt32 second = toCopy - first;
                Float32* dst = (Float32*)(outBytes + sizeof(hdr));
                memcpy(dst, gRingBuffer + (size_t)ringOffset * kNumChannels, (size_t)first * frameBytes);
                if (second > 0) {
                    memcpy(dst + (size_t)first * kNumChannels, gRingBuffer, (size_t)second * frameBytes);
                }
                atomic_store_explicit(&gPullReadPos, readPos + (uint64_t)toCopy, memory_order_relaxed);
            }
            *(CFPropertyListRef*)outData = data;
            *outDataSize = sizeof(CFPropertyListRef);
            return kAudioHardwareNoError;
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Device_SetPropertyData(const AudioObjectPropertyAddress* addr,
                                       UInt32 inDataSize, const void* inData) {
    switch (addr->mSelector) {
        case kAudioDevicePropertyNominalSampleRate: {
            if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
            Float64 rate = *(const Float64*)inData;
            if (fabs(rate - 44100.0) < 1.0) rate = 44100.0;
            else if (fabs(rate - 48000.0) < 1.0) rate = 48000.0;
            else return kAudioDeviceUnsupportedFormatError;

            pthread_mutex_lock(&gStateMutex);
            Boolean changed = (fabs(rate - gSampleRate) > 1.0);
            gPendingSampleRate = rate;
            pthread_mutex_unlock(&gStateMutex);

            if (changed) RequestConfigChangeAsync(kObjectID_Device, kConfigChange_SampleRate);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyPreferredChannelLayout: {
            if (inDataSize < offsetof(AudioChannelLayout, mChannelDescriptions)) {
                return kAudioHardwareBadPropertySizeError;
            }
            const AudioChannelLayout* lay = (const AudioChannelLayout*)inData;
            UInt32 newMode = kLayoutMode_7_1_4;
            if (lay->mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions) {
                /* Only read descriptions that are really in the client's buffer. */
                UInt32 avail = (UInt32)((inDataSize - offsetof(AudioChannelLayout, mChannelDescriptions))
                                        / sizeof(AudioChannelDescription));
                UInt32 count = lay->mNumberChannelDescriptions;
                if (count > avail) count = avail;
                if (count > kNumChannels) count = kNumChannels;
                newMode = LayoutModeForLabels(lay->mChannelDescriptions, count);
            } else if (lay->mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelBitmap) {
                newMode = LayoutModeForBitmap(lay->mChannelBitmap);
            } else {
                newMode = LayoutModeForTag(lay->mChannelLayoutTag);
            }
            pthread_mutex_lock(&gStateMutex);
            Boolean changed = (newMode != gLayoutMode);
            gPendingLayoutMode = newMode;
            pthread_mutex_unlock(&gStateMutex);
            if (changed) RequestConfigChangeAsync(kObjectID_Device, kConfigChange_Layout);
            return kAudioHardwareNoError;
        }
        case kSpeakerSyncPropertyOutputLatency: {
            if (inDataSize < sizeof(CFPropertyListRef) || !inData) return kAudioHardwareBadPropertySizeError;
            CFPropertyListRef plist = *(const CFPropertyListRef*)inData;
            if (!plist || CFGetTypeID(plist) != CFNumberGetTypeID()) return kAudioHardwareIllegalOperationError;
            SInt64 rawFrames = 0;
            if (!CFNumberGetValue((CFNumberRef)plist, kCFNumberSInt64Type, &rawFrames)) {
                return kAudioHardwareIllegalOperationError;
            }
            if (rawFrames < 0) rawFrames = 0;
            if (rawFrames > (SInt64)kMaxExtraLatencyFrames) rawFrames = (SInt64)kMaxExtraLatencyFrames;
            UInt32 frames = (UInt32)rawFrames;

            pthread_mutex_lock(&gStateMutex);
            Boolean changed = (frames != gOutputLatencyFrames);
            gPendingOutputLatencyFrames = frames;
            pthread_mutex_unlock(&gStateMutex);

            if (changed) RequestConfigChangeAsync(kObjectID_Device, kConfigChange_Latency);
            return kAudioHardwareNoError;
        }
        case kSpeakerSyncPropertyChannelLayout: {
            if (inDataSize < sizeof(CFStringRef) || !inData) return kAudioHardwareBadPropertySizeError;
            CFStringRef str = *(const CFStringRef*)inData;
            UInt32 newMode = kLayoutMode_7_1_4;
            if (!ParseLayoutString(str, &newMode)) return kAudioHardwareIllegalOperationError;

            pthread_mutex_lock(&gStateMutex);
            Boolean changed = (newMode != gLayoutMode);
            gPendingLayoutMode = newMode;
            pthread_mutex_unlock(&gStateMutex);

            if (changed) RequestConfigChangeAsync(kObjectID_Device, kConfigChange_Layout);
            return kAudioHardwareNoError;
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

// MARK: - Property Helpers: Hidden Input-Only Loopback Device

static Boolean LoopbackDevice_HasProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioObjectPropertyControlList:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyRelatedDevices:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertyStreams:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyNominalSampleRate:
        case kAudioDevicePropertyAvailableNominalSampleRates:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyPreferredChannelsForStereo:
        case kAudioDevicePropertyPreferredChannelLayout:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyBufferFrameSizeRange:
        case kAudioDevicePropertyClockAlgorithm:
        case kAudioDevicePropertyClockIsStable:
            return true;
        default:
            return false;
    }
}

static OSStatus LoopbackDevice_IsPropertySettable(const AudioObjectPropertyAddress* addr, Boolean* outSettable) {
    *outSettable = (addr->mSelector == kAudioDevicePropertyNominalSampleRate);
    return kAudioHardwareNoError;
}

static OSStatus LoopbackDevice_GetPropertyDataSize(const AudioObjectPropertyAddress* addr, UInt32* outSize) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams:
            *outSize = (addr->mScope == kAudioObjectPropertyScopeOutput) ? 0 : sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyControlList:
            *outSize = 0;
            return kAudioHardwareNoError;
        default:
            return Device_GetPropertyDataSize(addr, outSize);
    }
}

static OSStatus LoopbackDevice_GetPropertyData(const AudioObjectPropertyAddress* addr,
                                               UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyName:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *(CFStringRef*)outData = CFRetain(kLoopbackDeviceName);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyDeviceUID:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *(CFStringRef*)outData = CFRetain(kLoopbackDeviceUID);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyModelUID:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *(CFStringRef*)outData = CFRetain(kLoopbackDeviceModelUID);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams: {
            if (addr->mScope == kAudioObjectPropertyScopeOutput) {
                *outDataSize = 0;
                return kAudioHardwareNoError;
            }
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectID*)outData = kObjectID_Stream_Input;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }
        case kAudioObjectPropertyControlList:
            *outDataSize = 0;
            return kAudioHardwareNoError;
        case kAudioDevicePropertyRelatedDevices:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectID*)outData = kObjectID_LoopbackDevice;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyIsHidden:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32*)outData = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32*)outData = 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyDeviceIsRunning:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            pthread_mutex_lock(&gStateMutex);
            *(UInt32*)outData = (gInIOClientCount > 0) ? 1 : 0;
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        default:
            return Device_GetPropertyData(addr, inDataSize, outDataSize, outData);
    }
}

static OSStatus LoopbackDevice_SetPropertyData(const AudioObjectPropertyAddress* addr,
                                               UInt32 inDataSize, const void* inData) {
    if (addr->mSelector != kAudioDevicePropertyNominalSampleRate) {
        return kAudioHardwareUnknownPropertyError;
    }
    return Device_SetPropertyData(addr, inDataSize, inData);
}

// MARK: - Property Helpers: Streams

static Boolean Stream_HasProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            return true;
        default:
            return false;
    }
}

static OSStatus Stream_IsPropertySettable(const AudioObjectPropertyAddress* addr, Boolean* outSettable) {
    switch (addr->mSelector) {
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            *outSettable = true;
            return kAudioHardwareNoError;
        default:
            *outSettable = false;
            return kAudioHardwareNoError;
    }
}

static OSStatus Stream_GetPropertyDataSize(const AudioObjectPropertyAddress* addr, UInt32* outSize) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            *outSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
            *outSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            *outSize = sizeof(AudioStreamBasicDescription);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            *outSize = 2 * sizeof(AudioStreamRangedDescription);
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Stream_GetPropertyData(AudioObjectID streamID, const AudioObjectPropertyAddress* addr,
                                       UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    Boolean isInput = (streamID == kObjectID_Stream_Input);
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID*)outData = kAudioObjectClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID*)outData = kAudioStreamClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectID*)outData = isInput ? kObjectID_LoopbackDevice : kObjectID_Device;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyStartingChannel:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32*)outData = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyDirection:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32*)outData = isInput ? 1 : 0; // 1 = input, 0 = output
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyTerminalType:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32*)outData = isInput ? kAudioStreamTerminalTypeLine : kAudioStreamTerminalTypeSpeaker;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyLatency:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32*)outData = 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
            pthread_mutex_lock(&gStateMutex);
            Float64 rate = gSampleRate;
            pthread_mutex_unlock(&gStateMutex);
            FillStreamFormat((AudioStreamBasicDescription*)outData, rate);
            *outDataSize = sizeof(AudioStreamBasicDescription);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            UInt32 need = 2 * sizeof(AudioStreamRangedDescription);
            if (inDataSize < need) return kAudioHardwareBadPropertySizeError;
            AudioStreamRangedDescription* descs = (AudioStreamRangedDescription*)outData;
            FillStreamFormat(&descs[0].mFormat, 44100.0);
            descs[0].mSampleRateRange.mMinimum = 44100.0;
            descs[0].mSampleRateRange.mMaximum = 44100.0;
            FillStreamFormat(&descs[1].mFormat, 48000.0);
            descs[1].mSampleRateRange.mMinimum = 48000.0;
            descs[1].mSampleRateRange.mMaximum = 48000.0;
            *outDataSize = need;
            return kAudioHardwareNoError;
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Stream_SetPropertyData(const AudioObjectPropertyAddress* addr,
                                       UInt32 inDataSize, const void* inData) {
    if (addr->mSelector != kAudioStreamPropertyVirtualFormat &&
        addr->mSelector != kAudioStreamPropertyPhysicalFormat) {
        return kAudioHardwareUnknownPropertyError;
    }
    if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
    const AudioStreamBasicDescription* fmt = (const AudioStreamBasicDescription*)inData;
    if (fmt->mFormatID != kAudioFormatLinearPCM || fmt->mChannelsPerFrame != kNumChannels || fmt->mBitsPerChannel != 32) {
        return kAudioDeviceUnsupportedFormatError;
    }
    Float64 rate = fmt->mSampleRate;
    if (fabs(rate - 44100.0) < 1.0) rate = 44100.0;
    else if (fabs(rate - 48000.0) < 1.0) rate = 48000.0;
    else return kAudioDeviceUnsupportedFormatError;

    pthread_mutex_lock(&gStateMutex);
    Boolean changed = (fabs(rate - gSampleRate) > 1.0);
    gPendingSampleRate = rate;
    pthread_mutex_unlock(&gStateMutex);
    if (changed) RequestConfigChangeAsync(kObjectID_Device, kConfigChange_SampleRate);
    return kAudioHardwareNoError;
}

// MARK: - Property Helpers: Volume & Mute Controls (Telemetry-Only)

static Boolean Volume_HasProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
        case kAudioLevelControlPropertyScalarValue:
        case kAudioLevelControlPropertyDecibelValue:
        case kAudioLevelControlPropertyDecibelRange:
        case kAudioLevelControlPropertyConvertScalarToDecibels:
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            return true;
        default:
            return false;
    }
}

static OSStatus Volume_IsPropertySettable(const AudioObjectPropertyAddress* addr, Boolean* outSettable) {
    *outSettable = (addr->mSelector == kAudioLevelControlPropertyScalarValue ||
                    addr->mSelector == kAudioLevelControlPropertyDecibelValue);
    return kAudioHardwareNoError;
}

static OSStatus Volume_GetPropertyDataSize(const AudioObjectPropertyAddress* addr, UInt32* outSize) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            *outSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioControlPropertyScope:
            *outSize = sizeof(AudioObjectPropertyScope);
            return kAudioHardwareNoError;
        case kAudioControlPropertyElement:
            *outSize = sizeof(AudioObjectPropertyElement);
            return kAudioHardwareNoError;
        case kAudioLevelControlPropertyScalarValue:
        case kAudioLevelControlPropertyDecibelValue:
        case kAudioLevelControlPropertyConvertScalarToDecibels:
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            *outSize = sizeof(Float32);
            return kAudioHardwareNoError;
        case kAudioLevelControlPropertyDecibelRange:
            *outSize = sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Volume_GetPropertyData(const AudioObjectPropertyAddress* addr,
                                       UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID*)outData = kAudioLevelControlClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID*)outData = kAudioVolumeControlClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectID*)outData = kObjectID_Device;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioControlPropertyScope:
            if (inDataSize < sizeof(AudioObjectPropertyScope)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectPropertyScope*)outData = kAudioObjectPropertyScopeOutput;
            *outDataSize = sizeof(AudioObjectPropertyScope);
            return kAudioHardwareNoError;
        case kAudioControlPropertyElement:
            if (inDataSize < sizeof(AudioObjectPropertyElement)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectPropertyElement*)outData = kAudioObjectPropertyElementMain;
            *outDataSize = sizeof(AudioObjectPropertyElement);
            return kAudioHardwareNoError;
        case kAudioLevelControlPropertyScalarValue:
            if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            *(Float32*)outData = atomic_load(&gVolumeScalar);
            *outDataSize = sizeof(Float32);
            return kAudioHardwareNoError;
        case kAudioLevelControlPropertyDecibelValue:
            if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            *(Float32*)outData = ScalarToDB(atomic_load(&gVolumeScalar));
            *outDataSize = sizeof(Float32);
            return kAudioHardwareNoError;
        case kAudioLevelControlPropertyDecibelRange:
            if (inDataSize < sizeof(AudioValueRange)) return kAudioHardwareBadPropertySizeError;
            ((AudioValueRange*)outData)->mMinimum = kVolumeMinDB;
            ((AudioValueRange*)outData)->mMaximum = kVolumeMaxDB;
            *outDataSize = sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        case kAudioLevelControlPropertyConvertScalarToDecibels:
            if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            *(Float32*)outData = ScalarToDB(*(Float32*)outData);
            *outDataSize = sizeof(Float32);
            return kAudioHardwareNoError;
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            *(Float32*)outData = DBToScalar(*(Float32*)outData);
            *outDataSize = sizeof(Float32);
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Volume_SetPropertyData(const AudioObjectPropertyAddress* addr,
                                       UInt32 inDataSize, const void* inData) {
    if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
    Float32 newScalar;
    if (addr->mSelector == kAudioLevelControlPropertyScalarValue) {
        newScalar = *(const Float32*)inData;
        if (newScalar < 0.0f) newScalar = 0.0f;
        if (newScalar > 1.0f) newScalar = 1.0f;
    } else if (addr->mSelector == kAudioLevelControlPropertyDecibelValue) {
        newScalar = DBToScalar(*(const Float32*)inData);
    } else {
        return kAudioHardwareUnknownPropertyError;
    }

    Float32 oldScalar = atomic_exchange(&gVolumeScalar, newScalar);
    if (fabsf(oldScalar - newScalar) > 1e-5f) {
        AudioObjectPropertyAddress addrs[2] = {
            { kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
            { kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain }
        };
        NotifyPropertiesAsync(kObjectID_Volume_Output, 2, addrs);
    }
    return kAudioHardwareNoError;
}

static Boolean Mute_HasProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
        case kAudioBooleanControlPropertyValue:
            return true;
        default:
            return false;
    }
}

static OSStatus Mute_IsPropertySettable(const AudioObjectPropertyAddress* addr, Boolean* outSettable) {
    *outSettable = (addr->mSelector == kAudioBooleanControlPropertyValue);
    return kAudioHardwareNoError;
}

static OSStatus Mute_GetPropertyDataSize(const AudioObjectPropertyAddress* addr, UInt32* outSize) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            *outSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioControlPropertyScope:
            *outSize = sizeof(AudioObjectPropertyScope);
            return kAudioHardwareNoError;
        case kAudioControlPropertyElement:
            *outSize = sizeof(AudioObjectPropertyElement);
            return kAudioHardwareNoError;
        case kAudioBooleanControlPropertyValue:
            *outSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Mute_GetPropertyData(const AudioObjectPropertyAddress* addr,
                                     UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID*)outData = kAudioBooleanControlClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID*)outData = kAudioMuteControlClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectID*)outData = kObjectID_Device;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioControlPropertyScope:
            if (inDataSize < sizeof(AudioObjectPropertyScope)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectPropertyScope*)outData = kAudioObjectPropertyScopeOutput;
            *outDataSize = sizeof(AudioObjectPropertyScope);
            return kAudioHardwareNoError;
        case kAudioControlPropertyElement:
            if (inDataSize < sizeof(AudioObjectPropertyElement)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectPropertyElement*)outData = kAudioObjectPropertyElementMain;
            *outDataSize = sizeof(AudioObjectPropertyElement);
            return kAudioHardwareNoError;
        case kAudioBooleanControlPropertyValue:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32*)outData = atomic_load(&gMuteValue);
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Mute_SetPropertyData(const AudioObjectPropertyAddress* addr,
                                     UInt32 inDataSize, const void* inData) {
    if (addr->mSelector != kAudioBooleanControlPropertyValue) return kAudioHardwareUnknownPropertyError;
    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
    uint32_t newVal = (*(const UInt32*)inData) ? 1U : 0U;
    uint32_t oldVal = atomic_exchange(&gMuteValue, newVal);
    if (oldVal != newVal) {
        AudioObjectPropertyAddress changeAddr = {
            kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
        };
        NotifyPropertiesAsync(kObjectID_Mute_Output, 1, &changeAddr);
    }
    return kAudioHardwareNoError;
}

// MARK: - Property Dispatchers

static Boolean SpeakerSync_HasProperty(AudioServerPlugInDriverRef inDriver,
                                       AudioObjectID inObjectID,
                                       pid_t inClientPID,
                                       const AudioObjectPropertyAddress* inAddress) {
    (void)inDriver; (void)inClientPID;
    if (!inAddress) return false;
    switch (inObjectID) {
        case kObjectID_PlugIn:         return PlugIn_HasProperty(inAddress);
        case kObjectID_Device:         return Device_HasProperty(inAddress);
        case kObjectID_LoopbackDevice: return LoopbackDevice_HasProperty(inAddress);
        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output:  return Stream_HasProperty(inAddress);
        case kObjectID_Volume_Output:  return Volume_HasProperty(inAddress);
        case kObjectID_Mute_Output:    return Mute_HasProperty(inAddress);
        default:                       return false;
    }
}

static OSStatus SpeakerSync_IsPropertySettable(AudioServerPlugInDriverRef inDriver,
                                               AudioObjectID inObjectID,
                                               pid_t inClientPID,
                                               const AudioObjectPropertyAddress* inAddress,
                                               Boolean* outIsSettable) {
    (void)inDriver; (void)inClientPID;
    if (!inAddress || !outIsSettable) return kAudioHardwareIllegalOperationError;
    switch (inObjectID) {
        case kObjectID_PlugIn:
            *outIsSettable = false;
            return kAudioHardwareNoError;
        case kObjectID_Device:
            return Device_IsPropertySettable(inAddress, outIsSettable);
        case kObjectID_LoopbackDevice:
            return LoopbackDevice_IsPropertySettable(inAddress, outIsSettable);
        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output:
            return Stream_IsPropertySettable(inAddress, outIsSettable);
        case kObjectID_Volume_Output:
            return Volume_IsPropertySettable(inAddress, outIsSettable);
        case kObjectID_Mute_Output:
            return Mute_IsPropertySettable(inAddress, outIsSettable);
        default:
            return kAudioHardwareBadObjectError;
    }
}

static OSStatus SpeakerSync_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver,
                                                AudioObjectID inObjectID,
                                                pid_t inClientPID,
                                                const AudioObjectPropertyAddress* inAddress,
                                                UInt32 inQualifierDataSize,
                                                const void* inQualifierData,
                                                UInt32* outDataSize) {
    (void)inDriver; (void)inClientPID; (void)inQualifierDataSize; (void)inQualifierData;
    if (!inAddress || !outDataSize) return kAudioHardwareIllegalOperationError;
    switch (inObjectID) {
        case kObjectID_PlugIn:         return PlugIn_GetPropertyDataSize(inAddress, outDataSize);
        case kObjectID_Device:         return Device_GetPropertyDataSize(inAddress, outDataSize);
        case kObjectID_LoopbackDevice: return LoopbackDevice_GetPropertyDataSize(inAddress, outDataSize);
        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output:  return Stream_GetPropertyDataSize(inAddress, outDataSize);
        case kObjectID_Volume_Output:  return Volume_GetPropertyDataSize(inAddress, outDataSize);
        case kObjectID_Mute_Output:    return Mute_GetPropertyDataSize(inAddress, outDataSize);
        default:                       return kAudioHardwareBadObjectError;
    }
}

static OSStatus SpeakerSync_GetPropertyData(AudioServerPlugInDriverRef inDriver,
                                            AudioObjectID inObjectID,
                                            pid_t inClientPID,
                                            const AudioObjectPropertyAddress* inAddress,
                                            UInt32 inQualifierDataSize,
                                            const void* inQualifierData,
                                            UInt32 inDataSize,
                                            UInt32* outDataSize,
                                            void* outData) {
    (void)inDriver; (void)inClientPID;
    if (!inAddress || !outDataSize || !outData) return kAudioHardwareIllegalOperationError;
    switch (inObjectID) {
        case kObjectID_PlugIn:
            return PlugIn_GetPropertyData(inAddress, inQualifierDataSize, inQualifierData, inDataSize, outDataSize, outData);
        case kObjectID_Device:
            return Device_GetPropertyData(inAddress, inDataSize, outDataSize, outData);
        case kObjectID_LoopbackDevice:
            return LoopbackDevice_GetPropertyData(inAddress, inDataSize, outDataSize, outData);
        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output:
            return Stream_GetPropertyData(inObjectID, inAddress, inDataSize, outDataSize, outData);
        case kObjectID_Volume_Output:
            return Volume_GetPropertyData(inAddress, inDataSize, outDataSize, outData);
        case kObjectID_Mute_Output:
            return Mute_GetPropertyData(inAddress, inDataSize, outDataSize, outData);
        default:
            return kAudioHardwareBadObjectError;
    }
}

static OSStatus SpeakerSync_SetPropertyData(AudioServerPlugInDriverRef inDriver,
                                            AudioObjectID inObjectID,
                                            pid_t inClientPID,
                                            const AudioObjectPropertyAddress* inAddress,
                                            UInt32 inQualifierDataSize,
                                            const void* inQualifierData,
                                            UInt32 inDataSize,
                                            const void* inData) {
    (void)inDriver; (void)inClientPID; (void)inQualifierDataSize; (void)inQualifierData;
    if (!inAddress || !inData) return kAudioHardwareIllegalOperationError;
    switch (inObjectID) {
        case kObjectID_Device:         return Device_SetPropertyData(inAddress, inDataSize, inData);
        case kObjectID_LoopbackDevice: return LoopbackDevice_SetPropertyData(inAddress, inDataSize, inData);
        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output:  return Stream_SetPropertyData(inAddress, inDataSize, inData);
        case kObjectID_Volume_Output:  return Volume_SetPropertyData(inAddress, inDataSize, inData);
        case kObjectID_Mute_Output:    return Mute_SetPropertyData(inAddress, inDataSize, inData);
        default:                       return kAudioHardwareBadObjectError;
    }
}

// MARK: - Real-Time IO Operations

static OSStatus SpeakerSync_StartIO(AudioServerPlugInDriverRef inDriver,
                                    AudioObjectID inDeviceObjectID,
                                    UInt32 inClientID) {
    (void)inDriver; (void)inClientID;
    if (!IsDeviceObjectID(inDeviceObjectID)) return kAudioHardwareBadObjectError;

    pthread_mutex_lock(&gStateMutex);
    if (gOutIOClientCount + gInIOClientCount == 0) {
        UpdateHostTicksPerFrameLocked();
        gAnchorHostTime = mach_absolute_time();
        if (gRingBuffer) {
            memset(gRingBuffer, 0, (size_t)kRingBufferFrames * kNumChannels * sizeof(Float32));
        }
        atomic_store_explicit(&gLastWriteStart, 0, memory_order_relaxed);
        atomic_store_explicit(&gLastWriteEnd, 0, memory_order_release);
        atomic_store_explicit(&gPullReadPos, 0, memory_order_relaxed);
    }
    if (inDeviceObjectID == kObjectID_Device) {
        gOutIOClientCount += 1;
        atomic_store_explicit(&gOutIOActive, 1U, memory_order_release);
    } else {
        gInIOClientCount += 1;
    }
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus SpeakerSync_StopIO(AudioServerPlugInDriverRef inDriver,
                                   AudioObjectID inDeviceObjectID,
                                   UInt32 inClientID) {
    (void)inDriver; (void)inClientID;
    if (!IsDeviceObjectID(inDeviceObjectID)) return kAudioHardwareBadObjectError;

    pthread_mutex_lock(&gStateMutex);
    if (inDeviceObjectID == kObjectID_Device) {
        if (gOutIOClientCount > 0) {
            gOutIOClientCount -= 1;
            if (gOutIOClientCount == 0) {
                atomic_store_explicit(&gOutIOActive, 0U, memory_order_release);
                atomic_store_explicit(&gLastWriteEnd, 0, memory_order_release);
                atomic_store_explicit(&gPullReadPos, 0, memory_order_relaxed);
            }
        }
    } else {
        if (gInIOClientCount > 0) {
            gInIOClientCount -= 1;
        }
    }
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus SpeakerSync_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver,
                                             AudioObjectID inDeviceObjectID,
                                             UInt32 inClientID,
                                             Float64* outSampleTime,
                                             UInt64* outHostTime,
                                             UInt64* outSeed) {
    (void)inDriver; (void)inClientID;
    if (!IsDeviceObjectID(inDeviceObjectID)) return kAudioHardwareBadObjectError;

    // Lock-free: gAnchorHostTime, gHostTicksPerFrame, gClockSeed only mutate when IO is stopped
    UInt64 now = mach_absolute_time();
    Float64 ticksPerPeriod = gHostTicksPerFrame * (Float64)kZeroTimeStampPeriod;
    UInt64 elapsed = (now >= gAnchorHostTime) ? (now - gAnchorHostTime) : 0;
    UInt64 periodCount = (ticksPerPeriod > 0.0) ? (UInt64)((Float64)elapsed / ticksPerPeriod) : 0;

    *outSampleTime = (Float64)(periodCount * (UInt64)kZeroTimeStampPeriod);
    *outHostTime   = gAnchorHostTime + (UInt64)((Float64)periodCount * ticksPerPeriod);
    *outSeed       = gClockSeed;
    return kAudioHardwareNoError;
}

static OSStatus SpeakerSync_WillDoIOOperation(AudioServerPlugInDriverRef inDriver,
                                              AudioObjectID inDeviceObjectID,
                                              UInt32 inClientID,
                                              UInt32 inOperationID,
                                              Boolean* outWillDo,
                                              Boolean* outWillDoInPlace) {
    (void)inDriver; (void)inClientID;
    if (!IsDeviceObjectID(inDeviceObjectID)) return kAudioHardwareBadObjectError;

    if (inDeviceObjectID == kObjectID_Device) {
        *outWillDo = (inOperationID == kAudioServerPlugInIOOperationWriteMix);
    } else {
        *outWillDo = (inOperationID == kAudioServerPlugInIOOperationReadInput);
    }
    *outWillDoInPlace = true;
    return kAudioHardwareNoError;
}

static OSStatus SpeakerSync_BeginIOOperation(AudioServerPlugInDriverRef inDriver,
                                             AudioObjectID inDeviceObjectID,
                                             UInt32 inClientID,
                                             UInt32 inOperationID,
                                             UInt32 inIOBufferFrameSize,
                                             const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}

static OSStatus SpeakerSync_DoIOOperation(AudioServerPlugInDriverRef inDriver,
                                          AudioObjectID inDeviceObjectID,
                                          AudioObjectID inStreamObjectID,
                                          UInt32 inClientID,
                                          UInt32 inOperationID,
                                          UInt32 inIOBufferFrameSize,
                                          const AudioServerPlugInIOCycleInfo* inIOCycleInfo,
                                          void* ioMainBuffer,
                                          void* ioSecondaryBuffer) {
    (void)inDriver; (void)inStreamObjectID; (void)inClientID; (void)ioSecondaryBuffer;
    if (!IsDeviceObjectID(inDeviceObjectID) || !ioMainBuffer || !gRingBuffer || inIOBufferFrameSize == 0) {
        return kAudioHardwareNoError;
    }

    const UInt32 frames = (inIOBufferFrameSize <= kRingBufferFrames) ? inIOBufferFrameSize : kRingBufferFrames;
    const size_t frameBytes = (size_t)kNumChannels * sizeof(Float32);

    if (inDeviceObjectID == kObjectID_Device && inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        if (inIOCycleInfo->mOutputTime.mSampleTime < 0.0) return kAudioHardwareNoError;
        // Telemetry-only volume/mute: copy bit-perfect Float32 into the ring buffer without scaling.
        uint64_t outStart = (uint64_t)inIOCycleInfo->mOutputTime.mSampleTime;
        uint64_t prevEnd = atomic_load_explicit(&gLastWriteEnd, memory_order_relaxed);
        if (prevEnd > 0 && outStart > prevEnd) {
            uint64_t gap = outStart - prevEnd;
            if (gap >= (uint64_t)kRingBufferFrames) {
                memset(gRingBuffer, 0, (size_t)kRingBufferFrames * frameBytes);
            } else {
                UInt32 gapFrames = (UInt32)gap;
                UInt32 gapOffset = (UInt32)(prevEnd & kRingBufferMask);
                UInt32 gFirst = kRingBufferFrames - gapOffset;
                if (gFirst > gapFrames) gFirst = gapFrames;
                UInt32 gSecond = gapFrames - gFirst;
                memset(gRingBuffer + (size_t)gapOffset * kNumChannels, 0, (size_t)gFirst * frameBytes);
                if (gSecond > 0) {
                    memset(gRingBuffer, 0, (size_t)gSecond * frameBytes);
                }
            }
        }
        UInt32 ringOffset = (UInt32)(outStart & kRingBufferMask);
        UInt32 first = kRingBufferFrames - ringOffset;
        if (first > frames) first = frames;
        UInt32 second = frames - first;

        const Float32* src = (const Float32*)ioMainBuffer;
        memcpy(gRingBuffer + (size_t)ringOffset * kNumChannels, src, (size_t)first * frameBytes);
        if (second > 0) {
            memcpy(gRingBuffer, src + (size_t)first * kNumChannels, (size_t)second * frameBytes);
        }
        atomic_store_explicit(&gLastWriteStart, outStart, memory_order_relaxed);
        atomic_store_explicit(&gLastWriteEnd, outStart + frames, memory_order_release);
    } else if (inDeviceObjectID == kObjectID_LoopbackDevice && inOperationID == kAudioServerPlugInIOOperationReadInput) {
        if (inIOCycleInfo->mInputTime.mSampleTime < 0.0) {
            memset(ioMainBuffer, 0, (size_t)inIOBufferFrameSize * frameBytes);
            return kAudioHardwareNoError;
        }
        uint64_t inStart = (uint64_t)inIOCycleInfo->mInputTime.mSampleTime;
        uint64_t writeEnd = atomic_load_explicit(&gLastWriteEnd, memory_order_acquire);

        // Output silence if no recent WriteMix covers this read window
        if (writeEnd <= inStart || (writeEnd - inStart) > (uint64_t)(kRingBufferFrames - frames)) {
            memset(ioMainBuffer, 0, (size_t)inIOBufferFrameSize * frameBytes);
            return kAudioHardwareNoError;
        }

        uint64_t avail = writeEnd - inStart;
        UInt32 toCopy = (avail < (uint64_t)frames) ? (UInt32)avail : frames;
        UInt32 ringOffset = (UInt32)(inStart & kRingBufferMask);
        UInt32 first = kRingBufferFrames - ringOffset;
        if (first > toCopy) first = toCopy;
        UInt32 second = toCopy - first;

        Float32* dst = (Float32*)ioMainBuffer;
        memcpy(dst, gRingBuffer + (size_t)ringOffset * kNumChannels, (size_t)first * frameBytes);
        if (second > 0) {
            memcpy(dst + (size_t)first * kNumChannels, gRingBuffer, (size_t)second * frameBytes);
        }
        if (toCopy < inIOBufferFrameSize) {
            memset(dst + (size_t)toCopy * kNumChannels, 0, (size_t)(inIOBufferFrameSize - toCopy) * frameBytes);
        }
    }

    return kAudioHardwareNoError;
}

static OSStatus SpeakerSync_EndIOOperation(AudioServerPlugInDriverRef inDriver,
                                           AudioObjectID inDeviceObjectID,
                                           UInt32 inClientID,
                                           UInt32 inOperationID,
                                           UInt32 inIOBufferFrameSize,
                                           const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}

// MARK: - Interface Table & CFPlugIn Factory

static AudioServerPlugInDriverInterface gDriverInterface = {
    NULL,
    SpeakerSync_QueryInterface,
    SpeakerSync_AddRef,
    SpeakerSync_Release,
    SpeakerSync_Initialize,
    SpeakerSync_CreateDevice,
    SpeakerSync_DestroyDevice,
    SpeakerSync_AddDeviceClient,
    SpeakerSync_RemoveDeviceClient,
    SpeakerSync_PerformDeviceConfigurationChange,
    SpeakerSync_AbortDeviceConfigurationChange,
    SpeakerSync_HasProperty,
    SpeakerSync_IsPropertySettable,
    SpeakerSync_GetPropertyDataSize,
    SpeakerSync_GetPropertyData,
    SpeakerSync_SetPropertyData,
    SpeakerSync_StartIO,
    SpeakerSync_StopIO,
    SpeakerSync_GetZeroTimeStamp,
    SpeakerSync_WillDoIOOperation,
    SpeakerSync_BeginIOOperation,
    SpeakerSync_DoIOOperation,
    SpeakerSync_EndIOOperation
};

__attribute__((visibility("default")))
void* SpeakerSync_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        pthread_mutex_lock(&gStateMutex);
        gPlugInRefCount += 1;
        pthread_mutex_unlock(&gStateMutex);
        return &gDriverInterfacePtr;
    }
    return NULL;
}
