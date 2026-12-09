#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

// =============================================================================
// Constants & Object IDs
// =============================================================================

#define kPlugInBundleID         "com.voicebridge.driver"
#define kMicDeviceName          "VoiceBridge Mic"
#define kMicDeviceUID           "com.voicebridge.device.mic"
#define kMicModelUID            "com.voicebridge.model.mic"
#define kSinkDeviceName         "VoiceBridge Internal Sink"
#define kSinkDeviceUID          "com.voicebridge.device.sink"
#define kSinkModelUID           "com.voicebridge.model.sink"
#define kManufacturerName       "VoiceBridge"

#define kSampleRate             48000.0
#define kChannelCount           1
#define kZeroTimeStampPeriod    16384
#define kClockDomain            1

#define RING_CAPACITY           32768
#define RING_MASK               (RING_CAPACITY - 1)
#define MAX_RING_LAG_FRAMES     6144
#define RESYNC_RING_LAG_FRAMES  1536
#define STALE_WRITE_NS          150000000ULL // 150ms

enum {
    kObjectID_PlugIn            = kAudioObjectPlugInObject, // 1
    kObjectID_MicDevice         = 2,
    kObjectID_MicInputStream    = 3,
    kObjectID_SinkDevice        = 4,
    kObjectID_SinkOutputStream  = 5
};

// =============================================================================
// Driver State
// =============================================================================

typedef struct {
    const AudioServerPlugInDriverInterface* vtable;
    _Atomic UInt32 refCount;
    AudioServerPlugInHostRef host;

    pthread_mutex_t stateMutex;
    Float64 hostTicksPerFrame;
    UInt64 nsToHostNumerator;
    UInt64 nsToHostDenominator;
    UInt64 staleWriteHostTicks;

    UInt32 micIOClientCount;
    UInt32 sinkIOClientCount;
    UInt64 micAnchorHostTime;
    UInt64 sinkAnchorHostTime;
    UInt64 micClockSeed;
    UInt64 sinkClockSeed;

    AudioStreamBasicDescription streamFormat;
} VoiceBridgeDriverState;

static float gRingBuffer[RING_CAPACITY];
static _Atomic uint64_t gWriteIndex = 0;
static uint64_t gReadIndex = 0; // Only accessed by Mic ReadInput IO thread (and StartIO when micIOClientCount == 0)
static bool gMicPrefilling = true; // Only accessed by Mic ReadInput IO thread (and StartIO when micIOClientCount == 0)
static _Atomic uint64_t gLastWriteHostTime = 0;
static _Atomic int32_t gSinkRunning = 0;

// Forward declaration
static AudioServerPlugInDriverInterface gDriverInterface;
static VoiceBridgeDriverState gDriverState = {
    .vtable = &gDriverInterface,
    .refCount = 1,
    .host = NULL,
    .stateMutex = PTHREAD_MUTEX_INITIALIZER,
    .hostTicksPerFrame = 0.0,
    .nsToHostNumerator = 1,
    .nsToHostDenominator = 1,
    .staleWriteHostTicks = 0,
    .micIOClientCount = 0,
    .sinkIOClientCount = 0,
    .micAnchorHostTime = 0,
    .sinkAnchorHostTime = 0,
    .micClockSeed = 1,
    .sinkClockSeed = 1
};

// =============================================================================
// Helpers
// =============================================================================

static inline Boolean isMicObject(AudioObjectID objID) {
    return objID == kObjectID_MicDevice || objID == kObjectID_MicInputStream;
}

static inline Boolean isValidDeviceID(AudioObjectID objID) {
    return objID == kObjectID_MicDevice || objID == kObjectID_SinkDevice;
}

static inline Boolean isValidStreamID(AudioObjectID objID) {
    return objID == kObjectID_MicInputStream || objID == kObjectID_SinkOutputStream;
}

static CFStringRef copyDeviceNameCFString(AudioObjectID objID) {
    if (objID == kObjectID_MicDevice) return CFSTR(kMicDeviceName);
    if (objID == kObjectID_SinkDevice) return CFSTR(kSinkDeviceName);
    return CFSTR(kManufacturerName);
}

static CFStringRef copyDeviceUIDCFString(AudioObjectID objID) {
    if (objID == kObjectID_MicDevice) return CFSTR(kMicDeviceUID);
    if (objID == kObjectID_SinkDevice) return CFSTR(kSinkDeviceUID);
    return CFSTR("");
}

static CFStringRef copyModelUIDCFString(AudioObjectID objID) {
    if (objID == kObjectID_MicDevice) return CFSTR(kMicModelUID);
    return CFSTR(kSinkModelUID);
}

static OSStatus writeCFString(CFStringRef str, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    if (inDataSize < sizeof(CFStringRef)) {
        return kAudioHardwareBadPropertySizeError;
    }
    CFRetain(str);
    *((CFStringRef*)outData) = str;
    *outDataSize = sizeof(CFStringRef);
    return kAudioHardwareNoError;
}

static OSStatus writeUInt32(UInt32 val, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    if (inDataSize < sizeof(UInt32)) {
        return kAudioHardwareBadPropertySizeError;
    }
    *((UInt32*)outData) = val;
    *outDataSize = sizeof(UInt32);
    return kAudioHardwareNoError;
}

static OSStatus writeFloat64(Float64 val, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    if (inDataSize < sizeof(Float64)) {
        return kAudioHardwareBadPropertySizeError;
    }
    *((Float64*)outData) = val;
    *outDataSize = sizeof(Float64);
    return kAudioHardwareNoError;
}

static AudioStreamBasicDescription makeCanonicalStreamASBD(void) {
    AudioStreamBasicDescription asbd;
    memset(&asbd, 0, sizeof(asbd));
    asbd.mSampleRate = kSampleRate;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    asbd.mBytesPerPacket = sizeof(Float32) * kChannelCount;
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = sizeof(Float32) * kChannelCount;
    asbd.mChannelsPerFrame = kChannelCount;
    asbd.mBitsPerChannel = 32;
    return asbd;
}

// =============================================================================
// IUnknown
// =============================================================================

static HRESULT STDMETHODCALLTYPE Driver_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface) {
    if (outInterface == NULL) {
        return E_POINTER;
    }
    *outInterface = NULL;

    CFUUIDRef requestedUUID = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (requestedUUID == NULL) {
        return E_NOINTERFACE;
    }

    Boolean match = CFEqual(requestedUUID, IUnknownUUID) ||
                    CFEqual(requestedUUID, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requestedUUID);

    if (match) {
        atomic_fetch_add(&gDriverState.refCount, 1);
        *outInterface = inDriver ? inDriver : &gDriverState;
        return S_OK;
    }

    return E_NOINTERFACE;
}

static ULONG STDMETHODCALLTYPE Driver_AddRef(void* inDriver) {
    (void)inDriver;
    return atomic_fetch_add(&gDriverState.refCount, 1) + 1;
}

static ULONG STDMETHODCALLTYPE Driver_Release(void* inDriver) {
    (void)inDriver;
    UInt32 prev = atomic_fetch_sub(&gDriverState.refCount, 1);
    return prev > 0 ? prev - 1 : 0;
}

// =============================================================================
// Basic Operations
// =============================================================================

static OSStatus STDMETHODCALLTYPE Driver_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    (void)inDriver;
    pthread_mutex_lock(&gDriverState.stateMutex);
    gDriverState.host = inHost;

    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    // hostTicksPerNs = denom / numer; nsPerSecond = 1e9
    Float64 hostFreq = 1000000000.0 * ((Float64)timebase.denom / (Float64)timebase.numer);
    gDriverState.hostTicksPerFrame = hostFreq / kSampleRate;
    gDriverState.nsToHostNumerator = timebase.denom;
    gDriverState.nsToHostDenominator = timebase.numer;
    gDriverState.staleWriteHostTicks = (STALE_WRITE_NS * timebase.denom) / timebase.numer;
    gDriverState.streamFormat = makeCanonicalStreamASBD();

    memset(gRingBuffer, 0, sizeof(gRingBuffer));
    atomic_store(&gWriteIndex, 0);
    gReadIndex = 0;
    gMicPrefilling = true;
    atomic_store(&gLastWriteHostTime, 0);
    atomic_store(&gSinkRunning, 0);

    pthread_mutex_unlock(&gDriverState.stateMutex);
    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE Driver_CreateDevice(
    AudioServerPlugInDriverRef inDriver,
    CFDictionaryRef inDescription,
    const AudioServerPlugInClientInfo* inClientInfo,
    AudioObjectID* outDeviceObjectID
) {
    (void)inDriver;
    (void)inDescription;
    (void)inClientInfo;
    (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus STDMETHODCALLTYPE Driver_DestroyDevice(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID
) {
    (void)inDriver;
    (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus STDMETHODCALLTYPE Driver_AddDeviceClient(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    const AudioServerPlugInClientInfo* inClientInfo
) {
    (void)inDriver;
    (void)inClientInfo;
    return isValidDeviceID(inDeviceObjectID) ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus STDMETHODCALLTYPE Driver_RemoveDeviceClient(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    const AudioServerPlugInClientInfo* inClientInfo
) {
    (void)inDriver;
    (void)inClientInfo;
    return isValidDeviceID(inDeviceObjectID) ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus STDMETHODCALLTYPE Driver_PerformDeviceConfigurationChange(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt64 inChangeAction,
    void* inChangeInfo
) {
    (void)inDriver;
    (void)inDeviceObjectID;
    (void)inChangeAction;
    (void)inChangeInfo;
    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE Driver_AbortDeviceConfigurationChange(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt64 inChangeAction,
    void* inChangeInfo
) {
    (void)inDriver;
    (void)inDeviceObjectID;
    (void)inChangeAction;
    (void)inChangeInfo;
    return kAudioHardwareNoError;
}

// =============================================================================
// Property Queries
// =============================================================================

static Boolean PlugIn_HasProperty(AudioObjectPropertySelector selector, AudioObjectPropertyScope scope) {
    if (scope != kAudioObjectPropertyScopeGlobal && scope != kAudioObjectPropertyScopeWildcard) {
        return false;
    }
    switch (selector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyResourceBundle:
        case kAudioObjectPropertyCustomPropertyInfoList:
            return true;
        default:
            return false;
    }
}

static Boolean Device_HasProperty(AudioObjectID devID, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope) {
    switch (selector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioObjectPropertyIdentify:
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
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyClockAlgorithm:
        case kAudioDevicePropertyClockIsStable:
            return true;
        case kAudioDevicePropertyPreferredChannelsForStereo:
        case kAudioDevicePropertyPreferredChannelLayout:
            if (devID == kObjectID_MicDevice) {
                return scope == kAudioObjectPropertyScopeInput || scope == kAudioObjectPropertyScopeWildcard;
            }
            return scope == kAudioObjectPropertyScopeOutput || scope == kAudioObjectPropertyScopeWildcard;
        default:
            return false;
    }
}

static Boolean Stream_HasProperty(AudioObjectPropertySelector selector) {
    switch (selector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioObjectPropertyCustomPropertyInfoList:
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

static Boolean STDMETHODCALLTYPE Driver_HasProperty(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress* inAddress
) {
    (void)inDriver;
    (void)inClientProcessID;
    if (inAddress == NULL) return false;

    if (inObjectID == kObjectID_PlugIn) {
        return PlugIn_HasProperty(inAddress->mSelector, inAddress->mScope);
    }
    if (isValidDeviceID(inObjectID)) {
        return Device_HasProperty(inObjectID, inAddress->mSelector, inAddress->mScope);
    }
    if (isValidStreamID(inObjectID)) {
        return Stream_HasProperty(inAddress->mSelector);
    }
    return false;
}

static OSStatus STDMETHODCALLTYPE Driver_IsPropertySettable(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress* inAddress,
    Boolean* outIsSettable
) {
    (void)inDriver;
    (void)inClientProcessID;
    if (inAddress == NULL || outIsSettable == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!Driver_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }
    *outIsSettable = false;
    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE Driver_GetPropertyDataSize(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress* inAddress,
    UInt32 inQualifierDataSize,
    const void* inQualifierData,
    UInt32* outDataSize
) {
    (void)inDriver;
    (void)inClientProcessID;
    (void)inQualifierDataSize;
    (void)inQualifierData;
    if (inAddress == NULL || outDataSize == NULL) {
        return kAudioHardwareIllegalOperationError;
    }

    AudioObjectPropertySelector sel = inAddress->mSelector;
    AudioObjectPropertyScope scope = inAddress->mScope;

    if (inObjectID == kObjectID_PlugIn) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
            case kAudioPlugInPropertyTranslateUIDToDevice:
                *outDataSize = sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyManufacturer:
            case kAudioPlugInPropertyResourceBundle:
                *outDataSize = sizeof(CFStringRef);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwnedObjects:
            case kAudioPlugInPropertyDeviceList:
                *outDataSize = 2 * sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyCustomPropertyInfoList:
                *outDataSize = 0;
                return kAudioHardwareNoError;
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    if (isValidDeviceID(inObjectID)) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
                *outDataSize = sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyName:
            case kAudioObjectPropertyManufacturer:
            case kAudioDevicePropertyDeviceUID:
            case kAudioDevicePropertyModelUID:
                *outDataSize = sizeof(CFStringRef);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyStreams: {
                Boolean wantsInput = (scope == kAudioObjectPropertyScopeInput || scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeWildcard);
                Boolean wantsOutput = (scope == kAudioObjectPropertyScopeOutput || scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeWildcard);
                if (inObjectID == kObjectID_MicDevice) {
                    *outDataSize = wantsInput ? sizeof(AudioObjectID) : 0;
                } else {
                    *outDataSize = wantsOutput ? sizeof(AudioObjectID) : 0;
                }
                return kAudioHardwareNoError;
            }
            case kAudioObjectPropertyControlList:
            case kAudioObjectPropertyCustomPropertyInfoList:
                *outDataSize = 0;
                return kAudioHardwareNoError;
            case kAudioDevicePropertyRelatedDevices:
                *outDataSize = sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyIdentify:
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
            case kAudioDevicePropertyPreferredChannelLayout:
                *outDataSize = offsetof(AudioChannelLayout, mChannelDescriptions) + sizeof(AudioChannelDescription);
                return kAudioHardwareNoError;
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    if (isValidStreamID(inObjectID)) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
                *outDataSize = sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwnedObjects:
            case kAudioObjectPropertyCustomPropertyInfoList:
                *outDataSize = 0;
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

    return kAudioHardwareBadObjectError;
}

static OSStatus STDMETHODCALLTYPE Driver_GetPropertyData(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress* inAddress,
    UInt32 inQualifierDataSize,
    const void* inQualifierData,
    UInt32 inDataSize,
    UInt32* outDataSize,
    void* outData
) {
    (void)inDriver;
    (void)inClientProcessID;
    if (inAddress == NULL || outDataSize == NULL || outData == NULL) {
        return kAudioHardwareIllegalOperationError;
    }

    AudioObjectPropertySelector sel = inAddress->mSelector;
    AudioObjectPropertyScope scope = inAddress->mScope;

    // -------------------------------------------------------------------------
    // Plug-In Object
    // -------------------------------------------------------------------------
    if (inObjectID == kObjectID_PlugIn) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
                return writeUInt32(kAudioObjectClassID, inDataSize, outDataSize, outData);
            case kAudioObjectPropertyClass:
                return writeUInt32(kAudioPlugInClassID, inDataSize, outDataSize, outData);
            case kAudioObjectPropertyOwner:
                return writeUInt32(kAudioObjectUnknown, inDataSize, outDataSize, outData);
            case kAudioObjectPropertyManufacturer:
                return writeCFString(CFSTR(kManufacturerName), inDataSize, outDataSize, outData);
            case kAudioPlugInPropertyResourceBundle:
                return writeCFString(CFSTR(""), inDataSize, outDataSize, outData);
            case kAudioObjectPropertyOwnedObjects:
            case kAudioPlugInPropertyDeviceList: {
                UInt32 count = inDataSize / sizeof(AudioObjectID);
                if (count >= 2) {
                    AudioObjectID* list = (AudioObjectID*)outData;
                    list[0] = kObjectID_MicDevice;
                    list[1] = kObjectID_SinkDevice;
                    *outDataSize = 2 * sizeof(AudioObjectID);
                } else if (count == 1) {
                    *((AudioObjectID*)outData) = kObjectID_MicDevice;
                    *outDataSize = sizeof(AudioObjectID);
                } else {
                    *outDataSize = 0;
                }
                return kAudioHardwareNoError;
            }
            case kAudioPlugInPropertyTranslateUIDToDevice: {
                if (inQualifierDataSize < sizeof(CFStringRef) || inQualifierData == NULL) {
                    return kAudioHardwareBadPropertySizeError;
                }
                if (inDataSize < sizeof(AudioObjectID)) {
                    return kAudioHardwareBadPropertySizeError;
                }
                CFStringRef uid = *((const CFStringRef*)inQualifierData);
                AudioObjectID found = kAudioObjectUnknown;
                if (uid != NULL) {
                    if (CFEqual(uid, CFSTR(kMicDeviceUID))) {
                        found = kObjectID_MicDevice;
                    } else if (CFEqual(uid, CFSTR(kSinkDeviceUID))) {
                        found = kObjectID_SinkDevice;
                    }
                }
                *((AudioObjectID*)outData) = found;
                *outDataSize = sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            }
            case kAudioObjectPropertyCustomPropertyInfoList:
                *outDataSize = 0;
                return kAudioHardwareNoError;
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    // -------------------------------------------------------------------------
    // AudioDevice Objects (Mic & Hidden Sink)
    // -------------------------------------------------------------------------
    if (isValidDeviceID(inObjectID)) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
                return writeUInt32(kAudioObjectClassID, inDataSize, outDataSize, outData);
            case kAudioObjectPropertyClass:
                return writeUInt32(kAudioDeviceClassID, inDataSize, outDataSize, outData);
            case kAudioObjectPropertyOwner:
                return writeUInt32(kObjectID_PlugIn, inDataSize, outDataSize, outData);
            case kAudioObjectPropertyName:
                return writeCFString(copyDeviceNameCFString(inObjectID), inDataSize, outDataSize, outData);
            case kAudioObjectPropertyManufacturer:
                return writeCFString(CFSTR(kManufacturerName), inDataSize, outDataSize, outData);
            case kAudioDevicePropertyDeviceUID:
                return writeCFString(copyDeviceUIDCFString(inObjectID), inDataSize, outDataSize, outData);
            case kAudioDevicePropertyModelUID:
                return writeCFString(copyModelUIDCFString(inObjectID), inDataSize, outDataSize, outData);
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyStreams: {
                Boolean wantsInput = (scope == kAudioObjectPropertyScopeInput || scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeWildcard);
                Boolean wantsOutput = (scope == kAudioObjectPropertyScopeOutput || scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeWildcard);
                if (inObjectID == kObjectID_MicDevice && wantsInput && inDataSize >= sizeof(AudioObjectID)) {
                    *((AudioObjectID*)outData) = kObjectID_MicInputStream;
                    *outDataSize = sizeof(AudioObjectID);
                } else if (inObjectID == kObjectID_SinkDevice && wantsOutput && inDataSize >= sizeof(AudioObjectID)) {
                    *((AudioObjectID*)outData) = kObjectID_SinkOutputStream;
                    *outDataSize = sizeof(AudioObjectID);
                } else {
                    *outDataSize = 0;
                }
                return kAudioHardwareNoError;
            }
            case kAudioObjectPropertyControlList:
            case kAudioObjectPropertyCustomPropertyInfoList:
                *outDataSize = 0;
                return kAudioHardwareNoError;
            case kAudioDevicePropertyRelatedDevices:
                return writeUInt32(inObjectID, inDataSize, outDataSize, outData);
            case kAudioObjectPropertyIdentify:
                return writeUInt32(0, inDataSize, outDataSize, outData);
            case kAudioDevicePropertyTransportType:
                return writeUInt32(kAudioDeviceTransportTypeVirtual, inDataSize, outDataSize, outData);
            case kAudioDevicePropertyClockDomain:
                return writeUInt32(kClockDomain, inDataSize, outDataSize, outData);
            case kAudioDevicePropertyDeviceIsAlive:
                return writeUInt32(1, inDataSize, outDataSize, outData);
            case kAudioDevicePropertyDeviceIsRunning: {
                pthread_mutex_lock(&gDriverState.stateMutex);
                UInt32 running = (inObjectID == kObjectID_MicDevice)
                    ? (gDriverState.micIOClientCount > 0 ? 1 : 0)
                    : (gDriverState.sinkIOClientCount > 0 ? 1 : 0);
                pthread_mutex_unlock(&gDriverState.stateMutex);
                return writeUInt32(running, inDataSize, outDataSize, outData);
            }
            case kAudioDevicePropertyDeviceCanBeDefaultDevice: {
                UInt32 canDefault = 0;
                if (inObjectID == kObjectID_MicDevice &&
                    (scope == kAudioObjectPropertyScopeInput || scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeWildcard)) {
                    canDefault = 1;
                }
                return writeUInt32(canDefault, inDataSize, outDataSize, outData);
            }
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                return writeUInt32(0, inDataSize, outDataSize, outData);
            case kAudioDevicePropertyIsHidden:
                return writeUInt32(inObjectID == kObjectID_SinkDevice ? 1 : 0, inDataSize, outDataSize, outData);
            case kAudioDevicePropertyLatency:
                return writeUInt32(0, inDataSize, outDataSize, outData);
            case kAudioDevicePropertySafetyOffset:
                return writeUInt32(64, inDataSize, outDataSize, outData);
            case kAudioDevicePropertyZeroTimeStampPeriod:
                return writeUInt32(kZeroTimeStampPeriod, inDataSize, outDataSize, outData);
            case kAudioDevicePropertyClockAlgorithm:
                return writeUInt32(kAudioDeviceClockAlgorithmRaw, inDataSize, outDataSize, outData);
            case kAudioDevicePropertyClockIsStable:
                return writeUInt32(1, inDataSize, outDataSize, outData);
            case kAudioDevicePropertyNominalSampleRate:
                return writeFloat64(kSampleRate, inDataSize, outDataSize, outData);
            case kAudioDevicePropertyAvailableNominalSampleRates: {
                if (inDataSize < sizeof(AudioValueRange)) {
                    return kAudioHardwareBadPropertySizeError;
                }
                AudioValueRange* range = (AudioValueRange*)outData;
                range->mMinimum = kSampleRate;
                range->mMaximum = kSampleRate;
                *outDataSize = sizeof(AudioValueRange);
                return kAudioHardwareNoError;
            }
            case kAudioDevicePropertyPreferredChannelsForStereo: {
                if (inDataSize < 2 * sizeof(UInt32)) {
                    return kAudioHardwareBadPropertySizeError;
                }
                UInt32* ch = (UInt32*)outData;
                ch[0] = 1;
                ch[1] = 1;
                *outDataSize = 2 * sizeof(UInt32);
                return kAudioHardwareNoError;
            }
            case kAudioDevicePropertyPreferredChannelLayout: {
                UInt32 needed = offsetof(AudioChannelLayout, mChannelDescriptions) + sizeof(AudioChannelDescription);
                if (inDataSize < needed) {
                    return kAudioHardwareBadPropertySizeError;
                }
                AudioChannelLayout* layout = (AudioChannelLayout*)outData;
                memset(layout, 0, needed);
                layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
                layout->mNumberChannelDescriptions = 1;
                layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Mono;
                *outDataSize = needed;
                return kAudioHardwareNoError;
            }
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    // -------------------------------------------------------------------------
    // AudioStream Objects
    // -------------------------------------------------------------------------
    if (isValidStreamID(inObjectID)) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
                return writeUInt32(kAudioObjectClassID, inDataSize, outDataSize, outData);
            case kAudioObjectPropertyClass:
                return writeUInt32(kAudioStreamClassID, inDataSize, outDataSize, outData);
            case kAudioObjectPropertyOwner:
                return writeUInt32(isMicObject(inObjectID) ? kObjectID_MicDevice : kObjectID_SinkDevice, inDataSize, outDataSize, outData);
            case kAudioObjectPropertyOwnedObjects:
            case kAudioObjectPropertyCustomPropertyInfoList:
                *outDataSize = 0;
                return kAudioHardwareNoError;
            case kAudioStreamPropertyIsActive:
                return writeUInt32(1, inDataSize, outDataSize, outData);
            case kAudioStreamPropertyDirection:
                // 1 = Input, 0 = Output
                return writeUInt32(inObjectID == kObjectID_MicInputStream ? 1 : 0, inDataSize, outDataSize, outData);
            case kAudioStreamPropertyTerminalType:
                return writeUInt32(
                    inObjectID == kObjectID_MicInputStream ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker,
                    inDataSize, outDataSize, outData
                );
            case kAudioStreamPropertyStartingChannel:
                return writeUInt32(1, inDataSize, outDataSize, outData);
            case kAudioStreamPropertyLatency:
                return writeUInt32(0, inDataSize, outDataSize, outData);
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat: {
                if (inDataSize < sizeof(AudioStreamBasicDescription)) {
                    return kAudioHardwareBadPropertySizeError;
                }
                *((AudioStreamBasicDescription*)outData) = gDriverState.streamFormat;
                *outDataSize = sizeof(AudioStreamBasicDescription);
                return kAudioHardwareNoError;
            }
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats: {
                if (inDataSize < sizeof(AudioStreamRangedDescription)) {
                    return kAudioHardwareBadPropertySizeError;
                }
                AudioStreamRangedDescription* desc = (AudioStreamRangedDescription*)outData;
                desc->mFormat = gDriverState.streamFormat;
                desc->mSampleRateRange.mMinimum = kSampleRate;
                desc->mSampleRateRange.mMaximum = kSampleRate;
                *outDataSize = sizeof(AudioStreamRangedDescription);
                return kAudioHardwareNoError;
            }
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    return kAudioHardwareBadObjectError;
}

static OSStatus STDMETHODCALLTYPE Driver_SetPropertyData(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress* inAddress,
    UInt32 inQualifierDataSize,
    const void* inQualifierData,
    UInt32 inDataSize,
    const void* inData
) {
    (void)inDriver;
    (void)inObjectID;
    (void)inClientProcessID;
    (void)inAddress;
    (void)inQualifierDataSize;
    (void)inQualifierData;
    (void)inDataSize;
    (void)inData;
    return kAudioHardwareUnsupportedOperationError;
}

// =============================================================================
// IO Operations
// =============================================================================

static OSStatus STDMETHODCALLTYPE Driver_StartIO(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID
) {
    (void)inDriver;
    (void)inClientID;
    if (!isValidDeviceID(inDeviceObjectID)) {
        return kAudioHardwareBadObjectError;
    }

    pthread_mutex_lock(&gDriverState.stateMutex);
    UInt64 now = mach_absolute_time();

    if (inDeviceObjectID == kObjectID_MicDevice) {
        if (gDriverState.micIOClientCount == 0) {
            gDriverState.micAnchorHostTime = now;
            gDriverState.micClockSeed += 1;
            uint64_t w = atomic_load_explicit(&gWriteIndex, memory_order_acquire);
            int32_t sinkRunning = atomic_load_explicit(&gSinkRunning, memory_order_acquire);
            uint64_t lastWrite = atomic_load_explicit(&gLastWriteHostTime, memory_order_relaxed);
            Boolean sinkFresh = sinkRunning && (now <= lastWrite || (now - lastWrite) <= gDriverState.staleWriteHostTicks);
            if (sinkFresh && w >= RESYNC_RING_LAG_FRAMES) {
                gReadIndex = w - RESYNC_RING_LAG_FRAMES;
                gMicPrefilling = false;
            } else {
                gReadIndex = w;
                gMicPrefilling = true;
            }
        }
        gDriverState.micIOClientCount += 1;
    } else {
        if (gDriverState.sinkIOClientCount == 0) {
            gDriverState.sinkAnchorHostTime = now;
            gDriverState.sinkClockSeed += 1;
            atomic_store_explicit(&gLastWriteHostTime, now, memory_order_relaxed);
            atomic_store_explicit(&gSinkRunning, 1, memory_order_release);
        }
        gDriverState.sinkIOClientCount += 1;
    }

    pthread_mutex_unlock(&gDriverState.stateMutex);
    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE Driver_StopIO(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID
) {
    (void)inDriver;
    (void)inClientID;
    if (!isValidDeviceID(inDeviceObjectID)) {
        return kAudioHardwareBadObjectError;
    }

    pthread_mutex_lock(&gDriverState.stateMutex);

    if (inDeviceObjectID == kObjectID_MicDevice) {
        if (gDriverState.micIOClientCount > 0) {
            gDriverState.micIOClientCount -= 1;
        }
    } else {
        if (gDriverState.sinkIOClientCount > 0) {
            gDriverState.sinkIOClientCount -= 1;
        }
        if (gDriverState.sinkIOClientCount == 0) {
            atomic_store_explicit(&gSinkRunning, 0, memory_order_release);
        }
    }

    pthread_mutex_unlock(&gDriverState.stateMutex);
    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE Driver_GetZeroTimeStamp(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID,
    Float64* outSampleTime,
    UInt64* outHostTime,
    UInt64* outSeed
) {
    (void)inDriver;
    (void)inClientID;
    if (outSampleTime == NULL || outHostTime == NULL || outSeed == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!isValidDeviceID(inDeviceObjectID)) {
        return kAudioHardwareBadObjectError;
    }

    UInt64 anchor = (inDeviceObjectID == kObjectID_MicDevice)
        ? gDriverState.micAnchorHostTime
        : gDriverState.sinkAnchorHostTime;
    UInt64 seed = (inDeviceObjectID == kObjectID_MicDevice)
        ? gDriverState.micClockSeed
        : gDriverState.sinkClockSeed;

    UInt64 now = mach_absolute_time();
    Float64 ticksPerPeriod = (Float64)kZeroTimeStampPeriod * gDriverState.hostTicksPerFrame;
    UInt64 elapsedTicks = (now > anchor) ? (now - anchor) : 0;
    UInt64 periodIndex = (ticksPerPeriod > 0.0) ? (UInt64)((Float64)elapsedTicks / ticksPerPeriod) : 0;

    *outSampleTime = (Float64)(periodIndex * kZeroTimeStampPeriod);
    *outHostTime = anchor + (UInt64)((Float64)periodIndex * ticksPerPeriod);
    *outSeed = seed;
    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE Driver_WillDoIOOperation(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID,
    UInt32 inOperationID,
    Boolean* outWillDo,
    Boolean* outWillDoInPlace
) {
    (void)inDriver;
    (void)inClientID;
    if (outWillDo == NULL || outWillDoInPlace == NULL) {
        return kAudioHardwareIllegalOperationError;
    }

    Boolean willDo = false;
    if (inDeviceObjectID == kObjectID_MicDevice && inOperationID == kAudioServerPlugInIOOperationReadInput) {
        willDo = true;
    } else if (inDeviceObjectID == kObjectID_SinkDevice && inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        willDo = true;
    }

    *outWillDo = willDo;
    *outWillDoInPlace = true;
    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE Driver_BeginIOOperation(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID,
    UInt32 inOperationID,
    UInt32 inIOBufferFrameSize,
    const AudioServerPlugInIOCycleInfo* inIOCycleInfo
) {
    (void)inDriver;
    (void)inDeviceObjectID;
    (void)inClientID;
    (void)inOperationID;
    (void)inIOBufferFrameSize;
    (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE Driver_DoIOOperation(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    AudioObjectID inStreamObjectID,
    UInt32 inClientID,
    UInt32 inOperationID,
    UInt32 inIOBufferFrameSize,
    const AudioServerPlugInIOCycleInfo* inIOCycleInfo,
    void* ioMainBuffer,
    void* ioSecondaryBuffer
) {
    (void)inDriver;
    (void)inStreamObjectID;
    (void)inClientID;
    (void)inIOCycleInfo;
    (void)ioSecondaryBuffer;

    if (ioMainBuffer == NULL || inIOBufferFrameSize == 0) {
        return kAudioHardwareNoError;
    }

    float* samples = (float*)ioMainBuffer;

    if (inDeviceObjectID == kObjectID_SinkDevice && inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        uint64_t w = atomic_load_explicit(&gWriteIndex, memory_order_relaxed);
        for (UInt32 i = 0; i < inIOBufferFrameSize; ++i) {
            gRingBuffer[(w + i) & RING_MASK] = samples[i];
        }
        atomic_store_explicit(&gWriteIndex, w + inIOBufferFrameSize, memory_order_release);
        atomic_store_explicit(&gLastWriteHostTime, mach_absolute_time(), memory_order_relaxed);
        return kAudioHardwareNoError;
    }

    if (inDeviceObjectID == kObjectID_MicDevice && inOperationID == kAudioServerPlugInIOOperationReadInput) {
        int32_t sinkRunning = atomic_load_explicit(&gSinkRunning, memory_order_acquire);
        uint64_t w = atomic_load_explicit(&gWriteIndex, memory_order_acquire);
        uint64_t lastWrite = atomic_load_explicit(&gLastWriteHostTime, memory_order_relaxed);
        uint64_t now = mach_absolute_time();

        if (!sinkRunning || (now > lastWrite && (now - lastWrite) > gDriverState.staleWriteHostTicks)) {
            memset(samples, 0, inIOBufferFrameSize * sizeof(float));
            gReadIndex = w;
            gMicPrefilling = true;
            return kAudioHardwareNoError;
        }

        uint64_t avail = (w >= gReadIndex) ? (w - gReadIndex) : 0;
        if (avail > MAX_RING_LAG_FRAMES) {
            gReadIndex = w - RESYNC_RING_LAG_FRAMES;
            avail = RESYNC_RING_LAG_FRAMES;
        }

        if (gMicPrefilling) {
            uint64_t requiredPrefill = (inIOBufferFrameSize > RESYNC_RING_LAG_FRAMES)
                ? inIOBufferFrameSize
                : RESYNC_RING_LAG_FRAMES;
            if (avail < requiredPrefill) {
                memset(samples, 0, inIOBufferFrameSize * sizeof(float));
                return kAudioHardwareNoError;
            }
            gMicPrefilling = false;
        }

        if (avail >= inIOBufferFrameSize) {
            for (UInt32 i = 0; i < inIOBufferFrameSize; ++i) {
                samples[i] = gRingBuffer[(gReadIndex + i) & RING_MASK];
            }
            gReadIndex += inIOBufferFrameSize;
        } else {
            for (UInt32 i = 0; i < avail; ++i) {
                samples[i] = gRingBuffer[(gReadIndex + i) & RING_MASK];
            }
            if (avail > 0) {
                UInt32 fadeCount = (avail < 32) ? (UInt32)avail : 32;
                UInt32 fadeStart = (UInt32)avail - fadeCount;
                for (UInt32 k = 0; k < fadeCount; ++k) {
                    samples[fadeStart + k] *= (float)(fadeCount - 1 - k) / (float)fadeCount;
                }
            }
            memset(samples + avail, 0, (inIOBufferFrameSize - avail) * sizeof(float));
            gReadIndex += avail;
            gMicPrefilling = true;
        }
        return kAudioHardwareNoError;
    }

    return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE Driver_EndIOOperation(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID,
    UInt32 inOperationID,
    UInt32 inIOBufferFrameSize,
    const AudioServerPlugInIOCycleInfo* inIOCycleInfo
) {
    (void)inDriver;
    (void)inDeviceObjectID;
    (void)inClientID;
    (void)inOperationID;
    (void)inIOBufferFrameSize;
    (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}

// =============================================================================
// Driver Interface Table & CFPlugIn Factory
// =============================================================================

static AudioServerPlugInDriverInterface gDriverInterface = {
    ._reserved = NULL,
    .QueryInterface = Driver_QueryInterface,
    .AddRef = Driver_AddRef,
    .Release = Driver_Release,
    .Initialize = Driver_Initialize,
    .CreateDevice = Driver_CreateDevice,
    .DestroyDevice = Driver_DestroyDevice,
    .AddDeviceClient = Driver_AddDeviceClient,
    .RemoveDeviceClient = Driver_RemoveDeviceClient,
    .PerformDeviceConfigurationChange = Driver_PerformDeviceConfigurationChange,
    .AbortDeviceConfigurationChange = Driver_AbortDeviceConfigurationChange,
    .HasProperty = Driver_HasProperty,
    .IsPropertySettable = Driver_IsPropertySettable,
    .GetPropertyDataSize = Driver_GetPropertyDataSize,
    .GetPropertyData = Driver_GetPropertyData,
    .SetPropertyData = Driver_SetPropertyData,
    .StartIO = Driver_StartIO,
    .StopIO = Driver_StopIO,
    .GetZeroTimeStamp = Driver_GetZeroTimeStamp,
    .WillDoIOOperation = Driver_WillDoIOOperation,
    .BeginIOOperation = Driver_BeginIOOperation,
    .DoIOOperation = Driver_DoIOOperation,
    .EndIOOperation = Driver_EndIOOperation
};

__attribute__((visibility("default")))
void* VoiceBridgeDriver_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (inRequestedTypeUUID == NULL) {
        return NULL;
    }
    if (CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        atomic_fetch_add(&gDriverState.refCount, 1);
        return &gDriverState;
    }
    return NULL;
}
