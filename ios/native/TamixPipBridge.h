#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <MobileVLCKit/MobileVLCKit.h>

NS_ASSUME_NONNULL_BEGIN

/// A picture of the stream, in BGRA. Called on VLC's video thread, once per
/// picture; the buffer is only valid during the call (retain it to keep it).
typedef void (^TamixPipFrameBlock)(CVPixelBufferRef frame);

/// The size VLC must deliver for a source of this size (TamixPipRules).
typedef CGSize (^TamixPipSizeBlock)(int sourceWidth, int sourceHeight);

/// VLC told the size of the source (VLC's video thread).
typedef void (^TamixPipSourceBlock)(int sourceWidth, int sourceHeight);

/// The second VLC player of the app, the one whose pictures are not drawn by
/// VLC but handed to the app (libvlc's video callbacks, "vmem"), which shows
/// them in a layer iOS can move to a Picture in Picture window. MobileVLCKit 3
/// has no PiP of its own and exposes neither a layer nor the decoded pictures.
///
/// It is only used while the viewer has Picture in Picture on; the normal
/// player (drawn by VLC) stays the default. The two never play at once: the
/// account of a provider allows one connection (TamixVlcEngine).
///
/// Everything here is public libvlc API (the headers and symbols that
/// MobileVLCKit ships); only this file touches libvlc's C API.
@interface TamixPipBridge : NSObject

/// nil when libvlc could not make the player.
- (nullable instancetype)initWithLibrary:(VLCLibrary *)library NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// The VLC player that plays into the callbacks. Never released.
@property (nonatomic, readonly) VLCMediaPlayer *player;

/// What size to ask VLC for; without it, the source size.
@property (atomic, copy, nullable) TamixPipSizeBlock targetSize;
@property (atomic, copy, nullable) TamixPipFrameBlock onFrame;
@property (atomic, copy, nullable) TamixPipSourceBlock onSource;

/// Pictures handed to `onFrame` since `resetCount`. The antifreeze reads it
/// (VLC's own picture counter may not move when its pictures go to a callback).
@property (atomic, readonly) int64_t framesDelivered;
/// The size of the source of the last stream, 0 while unknown.
@property (atomic, readonly) CGSize sourceSize;

- (void)resetCount;

@end

NS_ASSUME_NONNULL_END
