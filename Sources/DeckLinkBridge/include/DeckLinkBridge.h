#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

/// A DeckLink device that has at least one video output.
@interface DLDevice : NSObject
@property (nonatomic, readonly) NSString *name;
@property (nonatomic, readonly) NSString *modelName;
@end

/// A display mode (resolution + frame rate) the device can output in 8-bit YUV.
@interface DLDisplayMode : NSObject
@property (nonatomic, readonly) NSString *name;
@property (nonatomic, readonly) uint32_t modeID;
@property (nonatomic, readonly) NSInteger width;
@property (nonatomic, readonly) NSInteger height;
@property (nonatomic, readonly) int64_t frameDuration;
@property (nonatomic, readonly) int64_t timeScale;
@property (nonatomic, readonly) BOOL interlaced;
@property (nonatomic, readonly) double framesPerSecond;
@end

/// Called on a DeckLink thread whenever a new output frame must be filled.
/// `hostTime` is the CACurrentMediaTime() at which the frame will be on air.
/// Return a +1 retained 2vuy (UYVY) CVPixelBuffer sized to the display mode,
/// or NULL to repeat the previous frame.
typedef CVPixelBufferRef _Nullable (^DLFrameProvider)(double hostTime);

/// Scheduled-playback output on one DeckLink device.
@interface DLOutput : NSObject

/// All DeckLink devices with video output. Empty if Desktop Video isn't installed.
+ (NSArray<DLDevice *> *)availableDevices;

/// The installed Desktop Video driver version, or nil if not installed.
+ (nullable NSString *)driverVersion;

- (instancetype)initWithDevice:(DLDevice *)device;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, readonly) DLDevice *device;
@property (nonatomic, readonly) NSArray<DLDisplayMode *> *displayModes;
@property (nonatomic, readonly, nullable) DLDisplayMode *activeMode;
@property (nonatomic, readonly, getter=isRunning) BOOL running;

/// Frames that were displayed late / dropped since `start`.
@property (nonatomic, readonly) NSInteger lateFrames;
@property (nonatomic, readonly) NSInteger droppedFrames;
/// Latency between a frame being requested and going to air, in seconds.
@property (nonatomic, readonly) double outputLatency;

@property (atomic, copy, nullable) DLFrameProvider frameProvider;

- (BOOL)startWithMode:(DLDisplayMode *)mode
         enableAudio:(BOOL)enableAudio
               error:(NSError **)error;
- (void)stop;

/// Interleaved stereo 16-bit 48 kHz PCM. Ignored unless audio is enabled.
- (void)writeAudioSamples:(const int16_t *)samples frameCount:(uint32_t)frameCount;
- (void)flushAudio;

@end

NS_ASSUME_NONNULL_END
