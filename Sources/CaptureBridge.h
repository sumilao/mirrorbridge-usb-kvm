#import <AVFoundation/AVFoundation.h>

// AVFoundation format setters may raise NSException, which Swift cannot catch.
NSString * _Nullable KVMApplyFormat(AVCaptureDevice * _Nonnull device,
                                    AVCaptureDeviceFormat * _Nonnull format, CMTime duration);

// Top-left pixel coordinates of an unambiguous, standard white Windows pointer.
// Negative coordinates indicate unknown. No video or pointer history is stored.
CGPoint KVMFindArrow(CVPixelBufferRef _Nonnull frame);
