#import "CaptureBridge.h"

NSString *KVMApplyFormat(AVCaptureDevice *device, AVCaptureDeviceFormat *format, CMTime duration) {
    @try {
        NSError *error = nil;
        if (![device lockForConfiguration:&error]) {
            return error.localizedDescription ?: @"无法锁定采集卡";
        }
        @try {
            if (!device.connected || ![device.formats containsObject:format]) {
                return @"采集卡已断开或格式已变更";
            }
            BOOL supported = NO;
            for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges) {
                if (CMTIME_IS_NUMERIC(duration) && CMTimeCompare(duration, range.minFrameDuration) >= 0
                    && CMTimeCompare(duration, range.maxFrameDuration) <= 0) {
                    supported = YES;
                    break;
                }
            }
            if (!supported) return @"当前格式不支持该帧率";
            if (device.activeFormat != format) device.activeFormat = format;
            if (@available(macOS 15.0, *)) {
                if (device.autoVideoFrameRateEnabled) device.autoVideoFrameRateEnabled = NO;
            }
            // Avoid a temporarily inverted range when moving to a faster shutter rate.
            if (CMTimeCompare(duration, device.activeVideoMaxFrameDuration) > 0) {
                device.activeVideoMaxFrameDuration = duration;
                device.activeVideoMinFrameDuration = duration;
            } else {
                device.activeVideoMinFrameDuration = duration;
                device.activeVideoMaxFrameDuration = duration;
            }
        } @finally {
            [device unlockForConfiguration];
        }
    } @catch (NSException *exception) {
        return exception.reason ?: exception.name;
    }
    return nil;
}

// Match the dark vertical outline, expanding light triangle and narrow angled
// tail in a 1080p luma plane. The cheap initial test rejects uniform areas and
// ordinary text. Fail closed on a second plausible match or an unknown format.
static CGPoint findArrow(const uint8_t *luma, size_t stride, int w, int h, int step) {
    CGPoint hit = CGPointMake(-1, -1);
    for (int y = 0; y + 18 < h; ++y) {
        const uint8_t *row = luma + (y + 6) * stride;
        for (int x = 0; x + 12 < w; ++x) {
            const uint8_t *p = row + x * step;
            if (p[0] > 95 || p[step] < 142 || p[step*5] < 145 || p[step*7] > 110) continue;
            const uint8_t *tip = p - 6 * stride;
#define Y(i,j) tip[(i) * step + (j) * stride]
            if (Y(0,3) > 105 || Y(0,10) > 105 || Y(3,8) < 155 ||
                Y(8,9) < 145 || Y(9,10) < 145 || Y(9,12) > 125 ||
                Y(1,12) < 143 || Y(4,14) > 130 || Y(7,15) < 130) continue;
            int score = 0;
            for (int k = 3; k <= 10; ++k) {
                int inside = Y(1,k) + Y(k-1,k);
                int outside = Y(0,k) + Y(k+1,k);
                if (inside - outside > 170) ++score;
            }
            if (score < 7 || Y(2,4) + Y(5,8) + Y(7,10) < 485 ||
                Y(4,13) + Y(8,12) + Y(0,12) > 310) continue;
#undef Y
            if (hit.x >= 0 && (fabs(hit.x - x) > 1 || fabs(hit.y - y) > 2)) return CGPointMake(-1,-1);
            hit = CGPointMake(x, y);
        }
    }
    return hit;
}

CGPoint KVMFindArrow(CVPixelBufferRef frame) {
    CGPoint unknown = CGPointMake(-1,-1);
    if (CVPixelBufferGetWidth(frame) != 1920 || CVPixelBufferGetHeight(frame) != 1080) return unknown;
    OSType fmt = CVPixelBufferGetPixelFormatType(frame);
    BOOL planar = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                  fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    if (!planar && fmt != kCVPixelFormatType_422YpCbCr8 && fmt != kCVPixelFormatType_422YpCbCr8_yuvs) return unknown;
    if (CVPixelBufferLockBaseAddress(frame, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return unknown;
    const uint8_t *p = planar ? CVPixelBufferGetBaseAddressOfPlane(frame, 0) : CVPixelBufferGetBaseAddress(frame);
    size_t stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(frame, 0) : CVPixelBufferGetBytesPerRow(frame);
    if (p && stride >= (planar ? 1920 : 3840)) {
        if (fmt == kCVPixelFormatType_422YpCbCr8) ++p;
        unknown = findArrow(p, stride, 1920, 1080, planar ? 1 : 2);
    }
    CVPixelBufferUnlockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
    return unknown;
}
