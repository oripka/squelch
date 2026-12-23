// PodiumMicDriver.c
// CoreAudio HAL AudioServerPlugIn virtual microphone ("Podium Mic").
// Receives stereo 48 kHz Float32 audio on its Output stream (written by Podium)
// and loops it back to its Input stream (read by Zoom / meeting apps), outputting
// exact digital silence whenever Podium is not actively writing.

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreAudio/AudioHardware.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------

enum {
    kObjectID_PlugIn        = kAudioObjectPlugInObject, // 1
    kObjectID_Device        = 2,
    kObjectID_Stream_Input  = 3,
    kObjectID_Stream_Output = 4,
};

#ifndef SQUELCH_DEVICE_NAME
#define SQUELCH_DEVICE_NAME         "Squelch Mic"
#endif
#ifndef SQUELCH_MANUFACTURER
#define SQUELCH_MANUFACTURER        "Ripka Technologies"
#endif
#ifndef SQUELCH_DEVICE_UID
#define SQUELCH_DEVICE_UID          "tech.ripka.squelch.mic.device"
#endif
#ifndef SQUELCH_MODEL_UID
#define SQUELCH_MODEL_UID           "tech.ripka.squelch.mic.model"
#endif
#ifndef SQUELCH_FACTORY_FN
#define SQUELCH_FACTORY_FN          SquelchMic_Create
#endif

#define kDeviceName         SQUELCH_DEVICE_NAME
#define kManufacturerName   SQUELCH_MANUFACTURER
#define kDeviceUID          SQUELCH_DEVICE_UID
#define kModelUID           SQUELCH_MODEL_UID

#define SAMPLE_RATE             48000.0
#define NUM_CHANNELS            2
#define RING_FRAMES             16384
#define RING_MASK               (RING_FRAMES - 1)
#define SILENCE_TIMEOUT_FRAMES  7200  // 150 ms at 48 kHz
#define DEVICE_SAFETY_OFFSET    64

// Compile-time check that RING_FRAMES is a power of two.
_Static_assert((RING_FRAMES & (RING_FRAMES - 1)) == 0, "RING_FRAMES must be a power of 2");

// ---------------------------------------------------------------------------
// Driver State
// ---------------------------------------------------------------------------

static AudioServerPlugInHostRef gPlugInHost = NULL;
static _Atomic uint32_t gRefCount = 0;

static os_unfair_lock gStateLock = OS_UNFAIR_LOCK_INIT;
static uint32_t gIOClientCount = 0;
static uint64_t gAnchorHostTime = 0;
static double gHostTicksPerFrame = 0.0;

// Lock-free ring buffer accessed from CoreAudio real-time IO thread(s).
static float gRingBuffer[RING_FRAMES * NUM_CHANNELS];
static _Atomic uint64_t gLastWriteSampleTime = 0;
static _Atomic bool gHasWritten = false;

static const AudioStreamBasicDescription kStreamFormat = {
    .mSampleRate       = SAMPLE_RATE,
    .mFormatID         = kAudioFormatLinearPCM,
    .mFormatFlags      = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
    .mBytesPerPacket   = NUM_CHANNELS * sizeof(float),
    .mFramesPerPacket  = 1,
    .mBytesPerFrame    = NUM_CHANNELS * sizeof(float),
    .mChannelsPerFrame = NUM_CHANNELS,
    .mBitsPerChannel   = 32,
    .mReserved         = 0,
};

// ---------------------------------------------------------------------------
// Ring Buffer Helpers (Real-Time Safe)
// ---------------------------------------------------------------------------

static void ring_zero_range(uint64_t startSample, uint64_t frameCount) {
    if (frameCount >= RING_FRAMES) {
        memset(gRingBuffer, 0, sizeof(gRingBuffer));
        return;
    }
    uint32_t startIdx = (uint32_t)(startSample & RING_MASK);
    uint32_t firstPart = RING_FRAMES - startIdx;
    if (firstPart > (uint32_t)frameCount) {
        firstPart = (uint32_t)frameCount;
    }
    memset(&gRingBuffer[startIdx * NUM_CHANNELS], 0,
           (size_t)firstPart * NUM_CHANNELS * sizeof(float));

    uint32_t remaining = (uint32_t)frameCount - firstPart;
    if (remaining > 0) {
        memset(&gRingBuffer[0], 0,
               (size_t)remaining * NUM_CHANNELS * sizeof(float));
    }
}

static void ring_write(uint64_t startSample, const float* src, uint32_t frameCount) {
    uint32_t startIdx = (uint32_t)(startSample & RING_MASK);
    uint32_t firstPart = RING_FRAMES - startIdx;
    if (firstPart > frameCount) {
        firstPart = frameCount;
    }
    memcpy(&gRingBuffer[startIdx * NUM_CHANNELS], src,
           (size_t)firstPart * NUM_CHANNELS * sizeof(float));

    uint32_t remaining = frameCount - firstPart;
    if (remaining > 0) {
        memcpy(&gRingBuffer[0], src + (size_t)firstPart * NUM_CHANNELS,
               (size_t)remaining * NUM_CHANNELS * sizeof(float));
    }
}

static void ring_read(uint64_t startSample, float* dst, uint32_t frameCount) {
    uint32_t startIdx = (uint32_t)(startSample & RING_MASK);
    uint32_t firstPart = RING_FRAMES - startIdx;
    if (firstPart > frameCount) {
        firstPart = frameCount;
    }
    memcpy(dst, &gRingBuffer[startIdx * NUM_CHANNELS],
           (size_t)firstPart * NUM_CHANNELS * sizeof(float));

    uint32_t remaining = frameCount - firstPart;
    if (remaining > 0) {
        memcpy(dst + (size_t)firstPart * NUM_CHANNELS, &gRingBuffer[0],
               (size_t)remaining * NUM_CHANNELS * sizeof(float));
    }
}

// ---------------------------------------------------------------------------
// Forward Declarations (AudioServerPlugInDriverInterface)
// ---------------------------------------------------------------------------

static HRESULT  PodiumMic_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface);
static ULONG    PodiumMic_AddRef(void* inDriver);
static ULONG    PodiumMic_Release(void* inDriver);
static OSStatus PodiumMic_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus PodiumMic_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID);
static OSStatus PodiumMic_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus PodiumMic_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus PodiumMic_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus PodiumMic_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static OSStatus PodiumMic_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static Boolean  PodiumMic_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress);
static OSStatus PodiumMic_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable);
static OSStatus PodiumMic_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize);
static OSStatus PodiumMic_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData);
static OSStatus PodiumMic_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData);
static OSStatus PodiumMic_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus PodiumMic_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus PodiumMic_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed);
static OSStatus PodiumMic_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace);
static OSStatus PodiumMic_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);
static OSStatus PodiumMic_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer);
static OSStatus PodiumMic_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);

static AudioServerPlugInDriverInterface gDriverInterface = {
    ._reserved                         = NULL,
    .QueryInterface                    = PodiumMic_QueryInterface,
    .AddRef                            = PodiumMic_AddRef,
    .Release                           = PodiumMic_Release,
    .Initialize                        = PodiumMic_Initialize,
    .CreateDevice                      = PodiumMic_CreateDevice,
    .DestroyDevice                     = PodiumMic_DestroyDevice,
    .AddDeviceClient                   = PodiumMic_AddDeviceClient,
    .RemoveDeviceClient                = PodiumMic_RemoveDeviceClient,
    .PerformDeviceConfigurationChange  = PodiumMic_PerformDeviceConfigurationChange,
    .AbortDeviceConfigurationChange    = PodiumMic_AbortDeviceConfigurationChange,
    .HasProperty                       = PodiumMic_HasProperty,
    .IsPropertySettable                = PodiumMic_IsPropertySettable,
    .GetPropertyDataSize               = PodiumMic_GetPropertyDataSize,
    .GetPropertyData                   = PodiumMic_GetPropertyData,
    .SetPropertyData                   = PodiumMic_SetPropertyData,
    .StartIO                           = PodiumMic_StartIO,
    .StopIO                            = PodiumMic_StopIO,
    .GetZeroTimeStamp                  = PodiumMic_GetZeroTimeStamp,
    .WillDoIOOperation                 = PodiumMic_WillDoIOOperation,
    .BeginIOOperation                  = PodiumMic_BeginIOOperation,
    .DoIOOperation                     = PodiumMic_DoIOOperation,
    .EndIOOperation                    = PodiumMic_EndIOOperation,
};

static AudioServerPlugInDriverInterface* gDriverInterfacePtr = &gDriverInterface;
static AudioServerPlugInDriverRef gDriverRef = &gDriverInterfacePtr;

// ---------------------------------------------------------------------------
// Factory Entry Point
// ---------------------------------------------------------------------------

__attribute__((visibility("default")))
void* SQUELCH_FACTORY_FN(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (inRequestedTypeUUID == NULL) {
        return NULL;
    }
    if (!CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        return NULL;
    }
    atomic_fetch_add_explicit(&gRefCount, 1, memory_order_relaxed);
    return gDriverRef;
}

// ---------------------------------------------------------------------------
// IUnknown
// ---------------------------------------------------------------------------

static HRESULT PodiumMic_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface) {
    if (inDriver != gDriverRef || outInterface == NULL) {
        return E_POINTER;
    }
    CFUUIDRef requestedUUID = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (requestedUUID == NULL) {
        *outInterface = NULL;
        return E_NOINTERFACE;
    }
    bool match = CFEqual(requestedUUID, IUnknownUUID) ||
                 CFEqual(requestedUUID, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requestedUUID);

    if (!match) {
        *outInterface = NULL;
        return E_NOINTERFACE;
    }
    atomic_fetch_add_explicit(&gRefCount, 1, memory_order_relaxed);
    *outInterface = gDriverRef;
    return S_OK;
}

static ULONG PodiumMic_AddRef(void* inDriver) {
    if (inDriver != gDriverRef) {
        return 0;
    }
    return atomic_fetch_add_explicit(&gRefCount, 1, memory_order_relaxed) + 1;
}

static ULONG PodiumMic_Release(void* inDriver) {
    if (inDriver != gDriverRef) {
        return 0;
    }
    uint32_t prev = atomic_fetch_sub_explicit(&gRefCount, 1, memory_order_acq_rel);
    return (prev > 0) ? (prev - 1) : 0;
}

// ---------------------------------------------------------------------------
// Basic Operations
// ---------------------------------------------------------------------------

static OSStatus PodiumMic_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != gDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    gPlugInHost = inHost;

    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);

    os_unfair_lock_lock(&gStateLock);
    gHostTicksPerFrame = ((double)timebase.denom * 1.0e9) / ((double)timebase.numer * SAMPLE_RATE);
    gAnchorHostTime = mach_absolute_time();
    gIOClientCount = 0;
    os_unfair_lock_unlock(&gStateLock);

    memset(gRingBuffer, 0, sizeof(gRingBuffer));
    atomic_store_explicit(&gLastWriteSampleTime, 0, memory_order_release);
    atomic_store_explicit(&gHasWritten, false, memory_order_release);

    return kAudioHardwareNoError;
}

static OSStatus PodiumMic_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID) {
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus PodiumMic_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus PodiumMic_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inClientInfo;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareNoError;
}

static OSStatus PodiumMic_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inClientInfo;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareNoError;
}

static OSStatus PodiumMic_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo) {
    (void)inChangeAction; (void)inChangeInfo;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareNoError;
}

static OSStatus PodiumMic_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo) {
    (void)inChangeAction; (void)inChangeInfo;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareNoError;
}

// ---------------------------------------------------------------------------
// Property Helpers
// ---------------------------------------------------------------------------

static Boolean PlugIn_HasProperty(const AudioObjectPropertyAddress* inAddress) {
    switch (inAddress->mSelector) {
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

static Boolean Device_HasProperty(const AudioObjectPropertyAddress* inAddress) {
    switch (inAddress->mSelector) {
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
        case kAudioDevicePropertyDeviceIsRunningSomewhere:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertyStreams:
        case kAudioDevicePropertyStreamConfiguration:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyNominalSampleRate:
        case kAudioDevicePropertyAvailableNominalSampleRates:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyPreferredChannelsForStereo:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyClockAlgorithm:
        case kAudioDevicePropertyClockIsStable:
            return true;
        default:
            return false;
    }
}

static Boolean Stream_HasProperty(const AudioObjectPropertyAddress* inAddress) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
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

// ---------------------------------------------------------------------------
// Property Operations
// ---------------------------------------------------------------------------

static Boolean PodiumMic_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef || inAddress == NULL) {
        return false;
    }
    switch (inObjectID) {
        case kObjectID_PlugIn:
            return PlugIn_HasProperty(inAddress);
        case kObjectID_Device:
            return Device_HasProperty(inAddress);
        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output:
            return Stream_HasProperty(inAddress);
        default:
            return false;
    }
}

static OSStatus PodiumMic_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef || inAddress == NULL || outIsSettable == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!PodiumMic_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }
    *outIsSettable = false;
    return kAudioHardwareNoError;
}

static OSStatus PlugIn_GetPropertyDataSize(const AudioObjectPropertyAddress* inAddress, UInt32* outDataSize) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyManufacturer:
        case kAudioPlugInPropertyResourceBundle:
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Device_GetPropertyDataSize(const AudioObjectPropertyAddress* inAddress, UInt32* outDataSize) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
        case kAudioDevicePropertyRelatedDevices:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams:
            if (inAddress->mScope == kAudioObjectPropertyScopeInput ||
                inAddress->mScope == kAudioObjectPropertyScopeOutput) {
                *outDataSize = sizeof(AudioObjectID);
            } else {
                *outDataSize = 2 * sizeof(AudioObjectID);
            }
            return kAudioHardwareNoError;
        case kAudioObjectPropertyControlList:
            *outDataSize = 0;
            return kAudioHardwareNoError;
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceIsRunningSomewhere:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyClockAlgorithm:
        case kAudioDevicePropertyClockIsStable:
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyNominalSampleRate:
            *outDataSize = sizeof(Float64);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyAvailableNominalSampleRates:
            *outDataSize = sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyPreferredChannelsForStereo:
            *outDataSize = 2 * sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyStreamConfiguration:
            if (inAddress->mScope == kAudioObjectPropertyScopeInput ||
                inAddress->mScope == kAudioObjectPropertyScopeOutput) {
                *outDataSize = sizeof(AudioBufferList);
            } else {
                *outDataSize = 0;
            }
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Stream_GetPropertyDataSize(const AudioObjectPropertyAddress* inAddress, UInt32* outDataSize) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyName:
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            *outDataSize = sizeof(AudioStreamBasicDescription);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            *outDataSize = sizeof(AudioStreamRangedDescription);
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus PodiumMic_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize) {
    (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gDriverRef || inAddress == NULL || outDataSize == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    switch (inObjectID) {
        case kObjectID_PlugIn:
            return PlugIn_GetPropertyDataSize(inAddress, outDataSize);
        case kObjectID_Device:
            return Device_GetPropertyDataSize(inAddress, outDataSize);
        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output:
            return Stream_GetPropertyDataSize(inAddress, outDataSize);
        default:
            return kAudioHardwareBadObjectError;
    }
}

static OSStatus PlugIn_GetPropertyData(const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *((AudioClassID*)outData) = kAudioObjectClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *((AudioClassID*)outData) = kAudioPlugInClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwner:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *((AudioObjectID*)outData) = kAudioObjectUnknown;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyManufacturer:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *((CFStringRef*)outData) = (CFStringRef)CFRetain(CFSTR(kManufacturerName));
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: {
            UInt32 count = inDataSize / (UInt32)sizeof(AudioObjectID);
            if (count > 1) count = 1;
            if (count == 1) {
                *((AudioObjectID*)outData) = kObjectID_Device;
            }
            *outDataSize = count * (UInt32)sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }

        case kAudioPlugInPropertyTranslateUIDToDevice: {
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            if (inQualifierDataSize < sizeof(CFStringRef) || inQualifierData == NULL) {
                return kAudioHardwareBadPropertySizeError;
            }
            CFStringRef uid = *((const CFStringRef*)inQualifierData);
            if (uid != NULL && CFEqual(uid, CFSTR(kDeviceUID))) {
                *((AudioObjectID*)outData) = kObjectID_Device;
            } else {
                *((AudioObjectID*)outData) = kAudioObjectUnknown;
            }
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }

        case kAudioPlugInPropertyResourceBundle:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *((CFStringRef*)outData) = (CFStringRef)CFRetain(CFSTR(""));
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Device_GetPropertyData(const AudioObjectPropertyAddress* inAddress, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *((AudioClassID*)outData) = kAudioObjectClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *((AudioClassID*)outData) = kAudioDeviceClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwner:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *((AudioObjectID*)outData) = kObjectID_PlugIn;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyName:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *((CFStringRef*)outData) = (CFStringRef)CFRetain(CFSTR(kDeviceName));
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyManufacturer:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *((CFStringRef*)outData) = (CFStringRef)CFRetain(CFSTR(kManufacturerName));
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyDeviceUID:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *((CFStringRef*)outData) = (CFStringRef)CFRetain(CFSTR(kDeviceUID));
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyModelUID:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *((CFStringRef*)outData) = (CFStringRef)CFRetain(CFSTR(kModelUID));
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams: {
            UInt32 maxItems = inDataSize / (UInt32)sizeof(AudioObjectID);
            AudioObjectID* list = (AudioObjectID*)outData;
            if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                UInt32 count = (maxItems >= 1) ? 1 : 0;
                if (count == 1) list[0] = kObjectID_Stream_Input;
                *outDataSize = count * (UInt32)sizeof(AudioObjectID);
            } else if (inAddress->mScope == kAudioObjectPropertyScopeOutput) {
                UInt32 count = (maxItems >= 1) ? 1 : 0;
                if (count == 1) list[0] = kObjectID_Stream_Output;
                *outDataSize = count * (UInt32)sizeof(AudioObjectID);
            } else {
                UInt32 count = (maxItems >= 2) ? 2 : maxItems;
                if (count >= 1) list[0] = kObjectID_Stream_Input;
                if (count >= 2) list[1] = kObjectID_Stream_Output;
                *outDataSize = count * (UInt32)sizeof(AudioObjectID);
            }
            return kAudioHardwareNoError;
        }

        case kAudioObjectPropertyControlList:
            *outDataSize = 0;
            return kAudioHardwareNoError;

        case kAudioDevicePropertyTransportType:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = kAudioDeviceTransportTypeVirtual;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyRelatedDevices: {
            UInt32 count = inDataSize / (UInt32)sizeof(AudioObjectID);
            if (count > 1) count = 1;
            if (count == 1) {
                *((AudioObjectID*)outData) = kObjectID_Device;
            }
            *outDataSize = count * (UInt32)sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }

        case kAudioDevicePropertyClockDomain:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyDeviceIsAlive:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceIsRunningSomewhere: {
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            os_unfair_lock_lock(&gStateLock);
            uint32_t clients = gIOClientCount;
            os_unfair_lock_unlock(&gStateLock);
            *((UInt32*)outData) = (clients > 0) ? 1 : 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        }

        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            // Allow as default input (microphone), never as default output (speakers).
            *((UInt32*)outData) = (inAddress->mScope == kAudioObjectPropertyScopeInput) ? 1 : 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyLatency:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertySafetyOffset:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = DEVICE_SAFETY_OFFSET;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyNominalSampleRate:
            if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
            *((Float64*)outData) = SAMPLE_RATE;
            *outDataSize = sizeof(Float64);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyAvailableNominalSampleRates: {
            if (inDataSize < sizeof(AudioValueRange)) return kAudioHardwareBadPropertySizeError;
            AudioValueRange* range = (AudioValueRange*)outData;
            range->mMinimum = SAMPLE_RATE;
            range->mMaximum = SAMPLE_RATE;
            *outDataSize = sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        }

        case kAudioDevicePropertyIsHidden:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyPreferredChannelsForStereo: {
            if (inDataSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            UInt32* channels = (UInt32*)outData;
            channels[0] = 1;
            channels[1] = 2;
            *outDataSize = 2 * sizeof(UInt32);
            return kAudioHardwareNoError;
        }

        case kAudioDevicePropertyZeroTimeStampPeriod:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = RING_FRAMES;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyClockAlgorithm:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = kAudioDeviceClockAlgorithmSimpleIIR;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyClockIsStable:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyStreamConfiguration: {
            if (inAddress->mScope != kAudioObjectPropertyScopeInput &&
                inAddress->mScope != kAudioObjectPropertyScopeOutput) {
                *outDataSize = 0;
                return kAudioHardwareNoError;
            }
            if (inDataSize < sizeof(AudioBufferList)) return kAudioHardwareBadPropertySizeError;
            AudioBufferList* list = (AudioBufferList*)outData;
            list->mNumberBuffers = 1;
            list->mBuffers[0].mNumberChannels = NUM_CHANNELS;
            list->mBuffers[0].mDataByteSize = 0;
            list->mBuffers[0].mData = NULL;
            *outDataSize = sizeof(AudioBufferList);
            return kAudioHardwareNoError;
        }

        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Stream_GetPropertyData(AudioObjectID inObjectID, const AudioObjectPropertyAddress* inAddress, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    bool isInput = (inObjectID == kObjectID_Stream_Input);

    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *((AudioClassID*)outData) = kAudioObjectClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *((AudioClassID*)outData) = kAudioStreamClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwner:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *((AudioObjectID*)outData) = kObjectID_Device;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyName:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *((CFStringRef*)outData) = (CFStringRef)CFRetain(
                isInput ? CFSTR("Podium Mic Input") : CFSTR("Podium Mic Output"));
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyIsActive:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyDirection:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            // CoreAudio convention: 0 = Output, 1 = Input.
            *((UInt32*)outData) = isInput ? 1 : 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyTerminalType:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = isInput ? kAudioStreamTerminalTypeMicrophone
                                          : kAudioStreamTerminalTypeLine;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyStartingChannel:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyLatency:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
            *((AudioStreamBasicDescription*)outData) = kStreamFormat;
            *outDataSize = sizeof(AudioStreamBasicDescription);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            if (inDataSize < sizeof(AudioStreamRangedDescription)) return kAudioHardwareBadPropertySizeError;
            AudioStreamRangedDescription* desc = (AudioStreamRangedDescription*)outData;
            desc->mFormat = kStreamFormat;
            desc->mSampleRateRange.mMinimum = SAMPLE_RATE;
            desc->mSampleRateRange.mMaximum = SAMPLE_RATE;
            *outDataSize = sizeof(AudioStreamRangedDescription);
            return kAudioHardwareNoError;
        }

        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus PodiumMic_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef || inAddress == NULL || outDataSize == NULL || (inDataSize > 0 && outData == NULL)) {
        return kAudioHardwareIllegalOperationError;
    }
    switch (inObjectID) {
        case kObjectID_PlugIn:
            return PlugIn_GetPropertyData(inAddress, inQualifierDataSize, inQualifierData, inDataSize, outDataSize, outData);
        case kObjectID_Device:
            return Device_GetPropertyData(inAddress, inDataSize, outDataSize, outData);
        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output:
            return Stream_GetPropertyData(inObjectID, inAddress, inDataSize, outDataSize, outData);
        default:
            return kAudioHardwareBadObjectError;
    }
}

static OSStatus PodiumMic_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData) {
    (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData; (void)inDataSize; (void)inData;
    if (inDriver != gDriverRef || inAddress == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!PodiumMic_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }
    return kAudioHardwareUnsupportedOperationError;
}

// ---------------------------------------------------------------------------
// IO Operations
// ---------------------------------------------------------------------------

static OSStatus PodiumMic_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    os_unfair_lock_lock(&gStateLock);
    if (gIOClientCount == 0) {
        memset(gRingBuffer, 0, sizeof(gRingBuffer));
        atomic_store_explicit(&gLastWriteSampleTime, 0, memory_order_release);
        atomic_store_explicit(&gHasWritten, false, memory_order_release);
        gAnchorHostTime = mach_absolute_time();
    }
    gIOClientCount++;
    os_unfair_lock_unlock(&gStateLock);
    return kAudioHardwareNoError;
}

static OSStatus PodiumMic_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    os_unfair_lock_lock(&gStateLock);
    if (gIOClientCount > 0) {
        gIOClientCount--;
    }
    if (gIOClientCount == 0) {
        atomic_store_explicit(&gHasWritten, false, memory_order_release);
    }
    os_unfair_lock_unlock(&gStateLock);
    return kAudioHardwareNoError;
}

static OSStatus PodiumMic_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    if (outSampleTime == NULL || outHostTime == NULL || outSeed == NULL) {
        return kAudioHardwareIllegalOperationError;
    }

    os_unfair_lock_lock(&gStateLock);
    uint64_t anchorHostTime = gAnchorHostTime;
    double hostTicksPerFrame = gHostTicksPerFrame;
    os_unfair_lock_unlock(&gStateLock);

    uint64_t currentHostTime = mach_absolute_time();
    double hostTicksPerRing = hostTicksPerFrame * (double)RING_FRAMES;
    uint64_t elapsedTicks = (currentHostTime > anchorHostTime) ? (currentHostTime - anchorHostTime) : 0;
    uint64_t numPeriods = (hostTicksPerRing > 0.0) ? (uint64_t)((double)elapsedTicks / hostTicksPerRing) : 0;

    *outSampleTime = (Float64)(numPeriods * (uint64_t)RING_FRAMES);
    *outHostTime = anchorHostTime + (uint64_t)((double)numPeriods * hostTicksPerRing);
    *outSeed = 1;

    return kAudioHardwareNoError;
}

static OSStatus PodiumMic_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    if (outWillDo == NULL || outWillDoInPlace == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    switch (inOperationID) {
        case kAudioServerPlugInIOOperationReadInput:
        case kAudioServerPlugInIOOperationWriteMix:
            *outWillDo = true;
            *outWillDoInPlace = true;
            break;
        default:
            *outWillDo = false;
            *outWillDoInPlace = true;
            break;
    }
    return kAudioHardwareNoError;
}

static OSStatus PodiumMic_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareNoError;
}

static OSStatus PodiumMic_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer) {
    (void)inStreamObjectID; (void)inClientID; (void)ioSecondaryBuffer;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    if (inIOCycleInfo == NULL || ioMainBuffer == NULL || inIOBufferFrameSize == 0) {
        return kAudioHardwareNoError;
    }

    if (inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        const float* src = (const float*)ioMainBuffer;
        uint64_t outStart = (uint64_t)inIOCycleInfo->mOutputTime.mSampleTime;

        if (atomic_load_explicit(&gHasWritten, memory_order_relaxed)) {
            uint64_t prevEnd = atomic_load_explicit(&gLastWriteSampleTime, memory_order_relaxed);
            if (outStart > prevEnd) {
                ring_zero_range(prevEnd, outStart - prevEnd);
            }
        }

        uint32_t framesToWrite = (inIOBufferFrameSize > RING_FRAMES) ? RING_FRAMES : inIOBufferFrameSize;
        ring_write(outStart, src, framesToWrite);

        atomic_store_explicit(&gLastWriteSampleTime, outStart + (uint64_t)framesToWrite, memory_order_release);
        atomic_store_explicit(&gHasWritten, true, memory_order_release);
    } else if (inOperationID == kAudioServerPlugInIOOperationReadInput) {
        float* dst = (float*)ioMainBuffer;
        size_t totalBytes = (size_t)inIOBufferFrameSize * NUM_CHANNELS * sizeof(float);

        bool hasWritten = atomic_load_explicit(&gHasWritten, memory_order_acquire);
        if (!hasWritten) {
            memset(dst, 0, totalBytes);
            return kAudioHardwareNoError;
        }

        uint64_t lastWrite = atomic_load_explicit(&gLastWriteSampleTime, memory_order_acquire);
        uint64_t inStart = (uint64_t)inIOCycleInfo->mInputTime.mSampleTime;
        int64_t age = (int64_t)(inStart - lastWrite);

        // Output exact digital silence if no recent write within 150 ms (7200 frames)
        // or if the read head has already reached/passed the last written frame.
        if (age >= (int64_t)SILENCE_TIMEOUT_FRAMES || age >= 0) {
            memset(dst, 0, totalBytes);
            return kAudioHardwareNoError;
        }

        uint64_t available = lastWrite - inStart;
        if (available > RING_FRAMES) {
            // Read head fell more than one ring behind; avoid reading overwritten samples.
            memset(dst, 0, totalBytes);
            return kAudioHardwareNoError;
        }

        UInt32 validFrames = (available < (uint64_t)inIOBufferFrameSize)
                                 ? (UInt32)available
                                 : inIOBufferFrameSize;
        ring_read(inStart, dst, validFrames);

        if (validFrames < inIOBufferFrameSize) {
            UInt32 padFrames = inIOBufferFrameSize - validFrames;
            memset(dst + (size_t)validFrames * NUM_CHANNELS, 0,
                   (size_t)padFrames * NUM_CHANNELS * sizeof(float));
        }
    }

    return kAudioHardwareNoError;
}

static OSStatus PodiumMic_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareNoError;
}
