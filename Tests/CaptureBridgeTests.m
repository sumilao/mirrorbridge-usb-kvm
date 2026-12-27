// In-memory AVFoundation stand-ins. No cameras or permission requests.
#import "../Sources/CaptureBridge.h"
#import <assert.h>
#import <string.h>

@interface TestRange : NSObject
@end
@implementation TestRange
- (CMTime)minFrameDuration { return CMTimeMake(1, 60); }
- (CMTime)maxFrameDuration { return CMTimeMake(1, 10); }
@end

@interface TestFormat : NSObject
@end
@implementation TestFormat
- (NSArray *)videoSupportedFrameRateRanges { return @[[TestRange new]]; }
@end

@interface TestDevice : NSObject
@property BOOL locked, connected, reject, autoVideoFrameRateEnabled;
@property (nonatomic) CMTime activeVideoMinFrameDuration, activeVideoMaxFrameDuration;
@property (strong) TestFormat *activeFormat;
@end
@implementation TestDevice
- (BOOL)lockForConfiguration:(NSError **)error { assert(!_locked); return _locked = YES; }
- (void)unlockForConfiguration { assert(_locked); _locked = NO; }
- (BOOL)isConnected { return _connected; }
- (BOOL)isAutoVideoFrameRateEnabled { return _autoVideoFrameRateEnabled; }
- (NSArray *)formats { return @[_activeFormat]; }
- (void)setActiveVideoMinFrameDuration:(CMTime)duration {
    assert(_locked);
    if (_reject) [NSException raise:NSInvalidArgumentException format:@"模拟驱动拒绝"];
    _activeVideoMinFrameDuration = duration;
}
@end

// Standard arrow silhouette, dark outline around a white fill. All 1080p fixtures
// have padded rows and neutral chroma. The odd x coordinate exercises both
// positions within a packed 4:2:2 pixel pair.
static CGPoint locate(size_t width, size_t height, OSType format, int arrows) {
    static const char *shape[] = {
        "#",
        "##",
        "#W#",
        "#WW#",
        "#WWW#",
        "#WWWW#",
        "#WWWWW#",
        "#WWWWWW#",
        "#WWWWWWW#",
        "#WWWWWWWW#",
        "#WWWWWWWWW#",
        "#WWWWWWWWWW#",
        "#WWWWWW######",
        "#WWW##WW#",
        "#WW#.#WW#",
        "#W#...#WW#",
        "##....##WW#",
        "#......#W#",
        "........#"
    };
    CVPixelBufferRef frame = NULL;
    NSDictionary *attributes = @{(__bridge NSString *)kCVPixelBufferBytesPerRowAlignmentKey: @512};
    assert(CVPixelBufferCreate(NULL, width, height, format, (__bridge CFDictionaryRef)attributes,
                               &frame) == kCVReturnSuccess);
    assert(CVPixelBufferLockBaseAddress(frame, 0) == kCVReturnSuccess);
    uint8_t *y;
    size_t stride, step;
    if (CVPixelBufferIsPlanar(frame)) {
        assert(CVPixelBufferGetPlaneCount(frame) == 2);
        y = CVPixelBufferGetBaseAddressOfPlane(frame, 0);
        stride = CVPixelBufferGetBytesPerRowOfPlane(frame, 0);
        step = 1;
        memset(y, 110, height * stride);
        memset(CVPixelBufferGetBaseAddressOfPlane(frame, 1), 128,
               CVPixelBufferGetHeightOfPlane(frame, 1) * CVPixelBufferGetBytesPerRowOfPlane(frame, 1));
    } else {
        // yuvs = Y0 Cb Y1 Cr, 2vuy = Cb Y0 Cr Y1.
        assert(format == kCVPixelFormatType_422YpCbCr8_yuvs || format == kCVPixelFormatType_422YpCbCr8);
        y = CVPixelBufferGetBaseAddress(frame);
        stride = CVPixelBufferGetBytesPerRow(frame);
        step = 2;
        memset(y, 128, height * stride);
        if (format == kCVPixelFormatType_422YpCbCr8) ++y;
        for (size_t row = 0; row < height; ++row)
            for (size_t col = 0; col < width; ++col) y[row * stride + col * step] = 110;
    }
    if (width == 1920) assert(stride > width * step);
    for (int n = 0; n < arrows; ++n) {
        for (size_t row = 0; row < sizeof(shape) / sizeof(*shape); ++row) {
            uint8_t *line = y + (317 + 100 * n + row) * stride + (83 + 500 * n) * step;
            for (size_t col = 0; shape[row][col]; ++col) {
                if (shape[row][col] != '.') line[col * step] = shape[row][col] == 'W' ? 235 : 16;
            }
        }
    }
    assert(CVPixelBufferUnlockBaseAddress(frame, 0) == kCVReturnSuccess);
    CGPoint result = KVMFindArrow(frame);
    CVPixelBufferRelease(frame);
    return result;
}

static void checkArrows(void) {
    OSType formats[] = {kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                        kCVPixelFormatType_422YpCbCr8_yuvs, kCVPixelFormatType_422YpCbCr8};
    for (size_t i = 0; i < sizeof(formats) / sizeof(*formats); ++i) {
        CGPoint blank = locate(1920, 1080, formats[i], 0);
        assert(blank.x < 0 && blank.y < 0);
        CGPoint hit = locate(1920, 1080, formats[i], 1);
        assert(hit.x == 83 && hit.y == 317);
        CGPoint ambiguous = locate(1920, 1080, formats[i], 2);
        assert(ambiguous.x < 0 && ambiguous.y < 0);
        CGPoint wrongSize = locate(1280, 720, formats[i], 1);
        assert(wrongSize.x < 0 && wrongSize.y < 0);
    }
}

int main(void) {
    @autoreleasepool {
        TestDevice *fake = [TestDevice new];
        fake.activeFormat = [TestFormat new];
        fake.connected = YES;
        AVCaptureDevice *device = (id)fake;
        AVCaptureDeviceFormat *format = (id)fake.activeFormat;
        CMTime t = CMTimeMake(1,30);
        assert(KVMApplyFormat(device, format, CMTimeMake(1,120)) != nil && !fake.locked);
        fake.reject = YES;
        assert([KVMApplyFormat(device, format, t) isEqualToString:@"模拟驱动拒绝"] && !fake.locked);
        fake.reject = NO;
        assert(KVMApplyFormat(device, format, t) == nil && !fake.locked);
        assert(CMTimeCompare(fake.activeVideoMinFrameDuration, t) == 0);
        assert(CMTimeCompare(fake.activeVideoMaxFrameDuration, t) == 0);
        fake.connected = NO;
        assert(KVMApplyFormat(device, format, t) != nil && !fake.locked);
        checkArrows();
        puts("Capture format and arrow detection tests passed");
    }
}
