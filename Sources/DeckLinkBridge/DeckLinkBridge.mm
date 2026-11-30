#import "DeckLinkBridge.h"
#import <QuartzCore/QuartzCore.h>

#include "DeckLinkAPI.h"
#include <atomic>
#include <mutex>
#include <vector>
#include <cstring>

static NSString *const DLErrorDomain = @"DeckLinkPlayer";

static NSError *DLError(NSString *message, HRESULT hr) {
    NSString *desc = [NSString stringWithFormat:@"%@ (0x%08X)", message, (unsigned)hr];
    return [NSError errorWithDomain:DLErrorDomain code:hr userInfo:@{NSLocalizedDescriptionKey: desc}];
}

static NSString *DLTakeString(CFStringRef s) {
    if (!s) return @"";
    return (__bridge_transfer NSString *)s;
}

static bool DLIIDEqual(REFIID a, CFUUIDBytes b) {
    return memcmp(&a, &b, sizeof(CFUUIDBytes)) == 0;
}

// Fill a UYVY frame with video black (Y=16, Cb=Cr=128).
static void DLFillBlack(uint8_t *bytes, long rowBytes, long width, long height) {
    for (long y = 0; y < height; y++) {
        uint32_t *row = (uint32_t *)(bytes + y * rowBytes);
        for (long x = 0; x < width / 2; x++) {
            row[x] = 0x10801080; // little-endian bytes: 80 10 80 10 -> U Y V Y
        }
    }
}

#pragma mark - DLDevice

@interface DLDevice () {
@public
    IDeckLink *_deckLink;
}
@property (nonatomic, readwrite) NSString *name;
@property (nonatomic, readwrite) NSString *modelName;
@end

@implementation DLDevice
- (void)dealloc {
    if (_deckLink) _deckLink->Release();
}
- (NSString *)description { return self.name; }
@end

#pragma mark - DLDisplayMode

@interface DLDisplayMode ()
@property (nonatomic, readwrite) NSString *name;
@property (nonatomic, readwrite) uint32_t modeID;
@property (nonatomic, readwrite) NSInteger width;
@property (nonatomic, readwrite) NSInteger height;
@property (nonatomic, readwrite) int64_t frameDuration;
@property (nonatomic, readwrite) int64_t timeScale;
@property (nonatomic, readwrite) BOOL interlaced;
@end

@implementation DLDisplayMode
- (double)framesPerSecond {
    return self.frameDuration > 0 ? (double)self.timeScale / (double)self.frameDuration : 0;
}
- (NSString *)description { return self.name; }
@end

#pragma mark - Output callback

@class DLOutput;

@interface DLOutput ()
- (void)frameCompleted:(IDeckLinkVideoFrame *)frame result:(BMDOutputFrameCompletionResult)result;
@end

class DLOutputCallback final : public IDeckLinkVideoOutputCallback {
public:
    explicit DLOutputCallback(DLOutput *owner) : owner_(owner), refCount_(1) {}

    void detach() { owner_ = nil; }

    HRESULT ScheduledFrameCompleted(IDeckLinkVideoFrame *completedFrame,
                                    BMDOutputFrameCompletionResult result) override {
        DLOutput *owner = owner_;
        if (owner) [owner frameCompleted:completedFrame result:result];
        return S_OK;
    }

    HRESULT ScheduledPlaybackHasStopped() override { return S_OK; }

    HRESULT QueryInterface(REFIID iid, LPVOID *ppv) override {
        if (!ppv) return E_INVALIDARG;
        if (DLIIDEqual(iid, CFUUIDGetUUIDBytes(IUnknownUUID)) ||DLIIDEqual(iid, IID_IDeckLinkVideoOutputCallback)) {
            *ppv = this;
            AddRef();
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    ULONG AddRef() override { return ++refCount_; }
    ULONG Release() override {
        ULONG r = --refCount_;
        if (r == 0) delete this;
        return r;
    }

private:
    __weak DLOutput *owner_;
    std::atomic<ULONG> refCount_;
};

#pragma mark - DLOutput

static const int kPrerollFrames = 4;

@implementation DLOutput {
    DLDevice *_device;
    IDeckLinkOutput *_output;
    DLOutputCallback *_callback;
    std::vector<IDeckLinkMutableVideoFrame *> _frames;

    std::mutex _lock;            // guards frame filling and lastBuffer
    CVPixelBufferRef _lastBuffer;

    std::atomic<bool> _running;
    std::atomic<bool> _audioEnabled;
    std::atomic<NSInteger> _late;
    std::atomic<NSInteger> _dropped;

    int64_t _nextFrameIndex;
    int64_t _frameDuration;
    int64_t _timeScale;
    long _width, _height, _rowBytes;

    NSArray<DLDisplayMode *> *_displayModes;
    DLDisplayMode *_activeMode;
}

+ (NSArray<DLDevice *> *)availableDevices {
    NSMutableArray<DLDevice *> *devices = [NSMutableArray array];
    IDeckLinkIterator *iterator = CreateDeckLinkIteratorInstance();
    if (!iterator) return devices;

    IDeckLink *deckLink = nullptr;
    while (iterator->Next(&deckLink) == S_OK) {
        IDeckLinkOutput *output = nullptr;
        if (deckLink->QueryInterface(IID_IDeckLinkOutput, (void **)&output) == S_OK) {
            output->Release();
            DLDevice *device = [DLDevice new];
            CFStringRef name = nullptr, model = nullptr;
            deckLink->GetDisplayName(&name);
            deckLink->GetModelName(&model);
            device.name = DLTakeString(name);
            device.modelName = DLTakeString(model);
            device->_deckLink = deckLink; // keep the reference
            [devices addObject:device];
        } else {
            deckLink->Release();
        }
    }
    iterator->Release();
    return devices;
}

+ (NSString *)driverVersion {
    IDeckLinkAPIInformation *info = CreateDeckLinkAPIInformationInstance();
    if (!info) return nil;
    CFStringRef version = nullptr;
    NSString *result = nil;
    if (info->GetString(BMDDeckLinkAPIVersion, &version) == S_OK) result = DLTakeString(version);
    info->Release();
    return result;
}

- (instancetype)initWithDevice:(DLDevice *)device {
    if ((self = [super init])) {
        _device = device;
        _running = false;
        _audioEnabled = false;
        if (device->_deckLink->QueryInterface(IID_IDeckLinkOutput, (void **)&_output) != S_OK) {
            _output = nullptr;
        }
        _displayModes = [self loadDisplayModes];
    }
    return self;
}

- (void)dealloc {
    [self stop];
    if (_output) _output->Release();
}

- (DLDevice *)device { return _device; }
- (NSArray<DLDisplayMode *> *)displayModes { return _displayModes; }
- (DLDisplayMode *)activeMode { return _activeMode; }
- (BOOL)isRunning { return _running.load(); }
- (NSInteger)lateFrames { return _late.load(); }
- (NSInteger)droppedFrames { return _dropped.load(); }
- (double)outputLatency {
    if (_timeScale == 0) return 0;
    return (double)(kPrerollFrames - 1) * (double)_frameDuration / (double)_timeScale;
}

- (NSArray<DLDisplayMode *> *)loadDisplayModes {
    NSMutableArray<DLDisplayMode *> *modes = [NSMutableArray array];
    if (!_output) return modes;
    IDeckLinkDisplayModeIterator *iterator = nullptr;
    if (_output->GetDisplayModeIterator(&iterator) != S_OK) return modes;

    IDeckLinkDisplayMode *mode = nullptr;
    while (iterator->Next(&mode) == S_OK) {
        bool supported = false;
        HRESULT hr = _output->DoesSupportVideoMode(bmdVideoConnectionUnspecified, mode->GetDisplayMode(),
                                                   bmdFormat8BitYUV, bmdNoVideoOutputConversion,
                                                   bmdSupportedVideoModeDefault, nullptr, &supported);
        if (hr == S_OK && supported) {
            DLDisplayMode *m = [DLDisplayMode new];
            CFStringRef name = nullptr;
            mode->GetName(&name);
            m.name = DLTakeString(name);
            m.modeID = mode->GetDisplayMode();
            m.width = mode->GetWidth();
            m.height = mode->GetHeight();
            BMDTimeValue duration = 0;
            BMDTimeScale scale = 0;
            mode->GetFrameRate(&duration, &scale);
            m.frameDuration = duration;
            m.timeScale = scale;
            BMDFieldDominance fd = mode->GetFieldDominance();
            m.interlaced = !(fd == bmdProgressiveFrame || fd == bmdProgressiveSegmentedFrame);
            [modes addObject:m];
        }
        mode->Release();
    }
    iterator->Release();
    return modes;
}

- (BOOL)startWithMode:(DLDisplayMode *)mode enableAudio:(BOOL)enableAudio error:(NSError **)error {
    [self stop];
    if (!_output) {
        if (error) *error = DLError(@"Device has no output interface", E_FAIL);
        return NO;
    }

    HRESULT hr = _output->EnableVideoOutput(mode.modeID, bmdVideoOutputFlagDefault);
    if (hr != S_OK) {
        if (error) *error = DLError(@"Could not enable video output — is another app using the device?", hr);
        return NO;
    }

    _audioEnabled = false;
    if (enableAudio) {
        hr = _output->EnableAudioOutput(bmdAudioSampleRate48kHz, bmdAudioSampleType16bitInteger, 2,
                                        bmdAudioOutputStreamContinuous);
        _audioEnabled = (hr == S_OK);
    }

    _width = mode.width;
    _height = mode.height;
    _rowBytes = mode.width * 2;
    _frameDuration = mode.frameDuration;
    _timeScale = mode.timeScale;
    _late = 0;
    _dropped = 0;

    for (int i = 0; i < kPrerollFrames; i++) {
        IDeckLinkMutableVideoFrame *frame = nullptr;
        hr = _output->CreateVideoFrame((int32_t)_width, (int32_t)_height, (int32_t)_rowBytes,
                                       bmdFormat8BitYUV, bmdFrameFlagDefault, &frame);
        if (hr != S_OK) {
            if (error) *error = DLError(@"Could not allocate output frames", hr);
            [self teardown];
            return NO;
        }
        void *bytes = nullptr;
        frame->GetBytes(&bytes);
        DLFillBlack((uint8_t *)bytes, _rowBytes, _width, _height);
        _frames.push_back(frame);
    }

    _callback = new DLOutputCallback(self);
    _output->SetScheduledFrameCompletionCallback(_callback);
    _activeMode = mode;
    _running = true;

    // Preroll: frame i goes to air at i * frameDuration.
    _nextFrameIndex = 0;
    for (IDeckLinkMutableVideoFrame *frame : _frames) {
        [self fillFrame:frame];
        _output->ScheduleVideoFrame(frame, _nextFrameIndex * _frameDuration, _frameDuration, _timeScale);
        _nextFrameIndex++;
    }

    hr = _output->StartScheduledPlayback(0, _timeScale, 1.0);
    if (hr != S_OK) {
        if (error) *error = DLError(@"Could not start scheduled playback", hr);
        [self stop];
        return NO;
    }
    return YES;
}

- (void)stop {
    bool wasRunning = _running.exchange(false);
    if (wasRunning && _output) {
        _output->StopScheduledPlayback(0, nullptr, 0);
    }
    [self teardown];
}

- (void)teardown {
    if (_output) {
        _output->SetScheduledFrameCompletionCallback(nullptr);
        _output->DisableAudioOutput();
        _output->DisableVideoOutput();
    }
    if (_callback) {
        _callback->detach();
        _callback->Release();
        _callback = nullptr;
    }
    std::lock_guard<std::mutex> guard(_lock);
    for (IDeckLinkMutableVideoFrame *frame : _frames) frame->Release();
    _frames.clear();
    if (_lastBuffer) {
        CVPixelBufferRelease(_lastBuffer);
        _lastBuffer = nullptr;
    }
    _audioEnabled = false;
    _activeMode = nil;
}

// Ask the provider for the picture that should be on air when this frame displays,
// then copy it into the DeckLink frame. Falls back to the last picture, then black.
- (void)fillFrame:(IDeckLinkVideoFrame *)frame {
    std::lock_guard<std::mutex> guard(_lock);

    DLFrameProvider provider = self.frameProvider;
    if (provider) {
        double onAir = CACurrentMediaTime() + self.outputLatency;
        CVPixelBufferRef fresh = provider(onAir);
        if (fresh) {
            if (_lastBuffer) CVPixelBufferRelease(_lastBuffer);
            _lastBuffer = fresh; // provider returned +1
        }
    }

    void *dstBytes = nullptr;
    if (frame->GetBytes(&dstBytes) != S_OK || !dstBytes) return;
    uint8_t *dst = (uint8_t *)dstBytes;

    CVPixelBufferRef src = _lastBuffer;
    if (!src || CVPixelBufferGetPixelFormatType(src) != kCVPixelFormatType_422YpCbCr8 ||
        (long)CVPixelBufferGetWidth(src) != _width || (long)CVPixelBufferGetHeight(src) != _height) {
        DLFillBlack(dst, _rowBytes, _width, _height);
        return;
    }

    CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    const uint8_t *srcBytes = (const uint8_t *)CVPixelBufferGetBaseAddress(src);
    long srcRowBytes = (long)CVPixelBufferGetBytesPerRow(src);
    long copyBytes = MIN(srcRowBytes, _rowBytes);
    if (srcRowBytes == _rowBytes) {
        memcpy(dst, srcBytes, (size_t)(_rowBytes * _height));
    } else {
        for (long y = 0; y < _height; y++) {
            memcpy(dst + y * _rowBytes, srcBytes + y * srcRowBytes, (size_t)copyBytes);
        }
    }
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
}

- (void)frameCompleted:(IDeckLinkVideoFrame *)frame result:(BMDOutputFrameCompletionResult)result {
    if (!_running.load()) return;

    if (result == bmdOutputFrameDisplayedLate) _late++;
    if (result == bmdOutputFrameDropped) _dropped++;
    if (result == bmdOutputFrameFlushed) return;

    // If we've fallen behind the hardware clock, jump ahead instead of piling up late frames.
    BMDTimeValue streamTime = 0;
    double speed = 0;
    if (_output->GetScheduledStreamTime(_timeScale, &streamTime, &speed) == S_OK) {
        int64_t currentIndex = streamTime / _frameDuration;
        if (_nextFrameIndex <= currentIndex) _nextFrameIndex = currentIndex + 2;
    }

    [self fillFrame:frame];
    _output->ScheduleVideoFrame(frame, _nextFrameIndex * _frameDuration, _frameDuration, _timeScale);
    _nextFrameIndex++;
}

- (void)writeAudioSamples:(const int16_t *)samples frameCount:(uint32_t)frameCount {
    if (!_running.load() || !_audioEnabled.load() || !_output || frameCount == 0) return;

    // Keep the hardware buffer short so audio doesn't drift behind the picture.
    uint32_t buffered = 0;
    _output->GetBufferedAudioSampleFrameCount(&buffered);
    if (buffered > 48000 / 4) return;

    uint32_t written = 0;
    _output->ScheduleAudioSamples((void *)samples, frameCount, 0, 0, &written);
}

- (void)flushAudio {
    if (_running.load() && _audioEnabled.load() && _output) {
        _output->FlushBufferedAudioSamples();
    }
}

@end
