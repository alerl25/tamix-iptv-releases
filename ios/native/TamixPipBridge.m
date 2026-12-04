#import "TamixPipBridge.h"

// libvlc_events.h uses a type that only libvlc_picture.h declares, and that
// one cannot come first (it needs libvlc.h). Declaring the type here, as
// libvlc_picture.h does, lets the headers be read in order.
typedef struct libvlc_picture_list_t libvlc_picture_list_t;
#import <MobileVLCKit/vlc/libvlc.h>
#import <MobileVLCKit/vlc/libvlc_media.h>
#import <MobileVLCKit/vlc/libvlc_events.h>
#import <MobileVLCKit/vlc/libvlc_media_player.h>

/// More than this many pictures not yet handed back to the pool: the app is
/// too slow to follow, and VLC writes into a scratch area (that picture is lost).
static const int kTamixPipMaxPictures = 6;

@interface TamixPipBridge ()
- (unsigned)setupChroma:(char *)chroma width:(unsigned *)width height:(unsigned *)height
                pitches:(unsigned *)pitches lines:(unsigned *)lines;
- (void)cleanup;
- (void *)lockPlanes:(void **)planes;
- (void)unlockPicture:(void *)picture;
- (void)displayPicture:(void *)picture;
@end

@implementation TamixPipBridge {
    libvlc_media_player_t *_mp;
    NSLock *_lock;
    // Guarded by _lock: the pool of the open stream and its picture.
    CVPixelBufferPoolRef _pool;
    CVPixelBufferRef _current;
    void *_scratch;
    size_t _scratchSize;
    int64_t _delivered;
    CGSize _source;
}

// MARK: - libvlc callbacks (VLC's video threads)

static void *TamixPipLock(void *opaque, void **planes)
{
    return [(__bridge TamixPipBridge *)opaque lockPlanes:planes];
}

static void TamixPipUnlock(void *opaque, void *picture, void *const *planes)
{
    [(__bridge TamixPipBridge *)opaque unlockPicture:picture];
}

static void TamixPipDisplay(void *opaque, void *picture)
{
    [(__bridge TamixPipBridge *)opaque displayPicture:picture];
}

/// The setup of the format: VLC says the size of the source, the app answers
/// the size, the chroma and the pitch of what it wants.
static unsigned TamixPipFormat(void **opaque, char *chroma, unsigned *width, unsigned *height,
                               unsigned *pitches, unsigned *lines)
{
    return [(__bridge TamixPipBridge *)*opaque setupChroma:chroma width:width height:height
                                                   pitches:pitches lines:lines];
}

static void TamixPipCleanup(void *opaque)
{
    [(__bridge TamixPipBridge *)opaque cleanup];
}

// MARK: - Init

- (nullable instancetype)initWithLibrary:(VLCLibrary *)library
{
    self = [super init];
    if (!self) {
        return nil;
    }
    void *instance = library.instance;
    if (instance == NULL) {
        return nil;
    }
    _mp = libvlc_media_player_new((libvlc_instance_t *)instance);
    if (_mp == NULL) {
        return nil;
    }
    _lock = [[NSLock alloc] init];
    // The player takes the libvlc player as it is: the callbacks go on it first.
    libvlc_video_set_callbacks(_mp, TamixPipLock, TamixPipUnlock, TamixPipDisplay, (__bridge void *)self);
    libvlc_video_set_format_callbacks(_mp, TamixPipFormat, TamixPipCleanup);
    _player = [[VLCMediaPlayer alloc] initWithLibVLCInstance:_mp andLibrary:library];
    if (_player == nil) {
        return nil;
    }
    return self;
}

// MARK: - Counters

- (int64_t)framesDelivered
{
    [_lock lock];
    int64_t value = _delivered;
    [_lock unlock];
    return value;
}

- (CGSize)sourceSize
{
    [_lock lock];
    CGSize value = _source;
    [_lock unlock];
    return value;
}

- (void)resetCount
{
    [_lock lock];
    _delivered = 0;
    [_lock unlock];
}

// MARK: - Format

- (unsigned)setupChroma:(char *)chroma width:(unsigned *)width height:(unsigned *)height
                pitches:(unsigned *)pitches lines:(unsigned *)lines
{
    int sourceWidth = (int)*width;
    int sourceHeight = (int)*height;
    CGSize wanted = CGSizeMake(sourceWidth, sourceHeight);
    TamixPipSizeBlock size = self.targetSize;
    if (size != nil) {
        wanted = size(sourceWidth, sourceHeight);
    }
    int targetWidth = MAX(16, (int)wanted.width);
    int targetHeight = MAX(16, (int)wanted.height);

    NSDictionary *attributes = @{
        (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferWidthKey : @(targetWidth),
        (id)kCVPixelBufferHeightKey : @(targetHeight),
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
        (id)kCVPixelBufferBytesPerRowAlignmentKey : @64,
    };
    NSDictionary *poolAttributes = @{(id)kCVPixelBufferPoolMinimumBufferCountKey : @3};
    CVPixelBufferPoolRef pool = NULL;
    if (CVPixelBufferPoolCreate(kCFAllocatorDefault, (__bridge CFDictionaryRef)poolAttributes,
                                (__bridge CFDictionaryRef)attributes, &pool) != kCVReturnSuccess || pool == NULL) {
        return 0;
    }
    // Every picture of the pool has the same layout: ask one for its pitch.
    CVPixelBufferRef probe = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &probe) != kCVReturnSuccess || probe == NULL) {
        CVPixelBufferPoolRelease(pool);
        return 0;
    }
    size_t pitch = CVPixelBufferGetBytesPerRow(probe);
    CFRelease(probe);

    [_lock lock];
    if (_pool != NULL) {
        CVPixelBufferPoolRelease(_pool);
    }
    if (_current != NULL) {
        CFRelease(_current);
        _current = NULL;
    }
    free(_scratch);
    _pool = pool;
    _scratchSize = pitch * (size_t)targetHeight;
    _scratch = calloc(1, _scratchSize);
    _source = CGSizeMake(sourceWidth, sourceHeight);
    [_lock unlock];

    memcpy(chroma, "BGRA", 4);
    *width = (unsigned)targetWidth;
    *height = (unsigned)targetHeight;
    pitches[0] = (unsigned)pitch;
    lines[0] = (unsigned)targetHeight;

    TamixPipSourceBlock onSource = self.onSource;
    if (onSource != nil) {
        onSource(sourceWidth, sourceHeight);
    }
    return 1;
}

- (void)cleanup
{
    [_lock lock];
    if (_current != NULL) {
        CFRelease(_current);
        _current = NULL;
    }
    if (_pool != NULL) {
        CVPixelBufferPoolRelease(_pool);
        _pool = NULL;
    }
    free(_scratch);
    _scratch = NULL;
    _scratchSize = 0;
    [_lock unlock];
}

// MARK: - Pictures

/// VLC wants room for the next picture: a buffer of the pool, or the scratch
/// area when the app holds too many (that picture is simply not shown).
- (void *)lockPlanes:(void **)planes
{
    [_lock lock];
    if (_current != NULL) {
        // The last one was never displayed (VLC dropped it): let it go.
        CFRelease(_current);
        _current = NULL;
    }
    void *token = NULL;
    if (_pool != NULL) {
        NSDictionary *aux = @{(id)kCVPixelBufferPoolAllocationThresholdKey : @(kTamixPipMaxPictures)};
        CVPixelBufferRef buffer = NULL;
        if (CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, _pool,
                                                                (__bridge CFDictionaryRef)aux,
                                                                &buffer) == kCVReturnSuccess && buffer != NULL) {
            CVPixelBufferLockBaseAddress(buffer, 0);
            // Video has no transparency: tell the layer not to read the fourth byte.
            CVBufferSetAttachment(buffer, kCVImageBufferAlphaChannelIsOpaque, kCFBooleanTrue,
                                  kCVAttachmentMode_ShouldPropagate);
            planes[0] = CVPixelBufferGetBaseAddress(buffer);
            _current = buffer;
            token = buffer;
        }
    }
    if (token == NULL) {
        planes[0] = _scratch;
    }
    [_lock unlock];
    return token;
}

- (void)unlockPicture:(void *)picture
{
    [_lock lock];
    if (picture != NULL && picture == _current) {
        CVPixelBufferUnlockBaseAddress(_current, 0);
    }
    [_lock unlock];
}

- (void)displayPicture:(void *)picture
{
    CVPixelBufferRef buffer = NULL;
    [_lock lock];
    if (picture != NULL && picture == _current) {
        buffer = _current;
        _current = NULL;
        _delivered += 1;
    }
    [_lock unlock];
    if (buffer == NULL) {
        return;
    }
    TamixPipFrameBlock handler = self.onFrame;
    if (handler != nil) {
        handler(buffer);
    }
    CFRelease(buffer);
}

@end
