// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED

/// Experimental. Generates one frame halfway between two decoded frames with Apple's
/// low-latency frame interpolation model (iOS 26 and later). Off until enabled.
@interface BPInterpolator : NSObject

/// Receives every submitted frame, in order. `middle` is the generated frame that belongs
/// before `frame`, or nil when none was generated. Set once, before the first submit.
@property (nonatomic, copy, nullable) void (^output)(CVPixelBufferRef _Nullable middle, CVPixelBufferRef frame);

- (void)setEnabled:(BOOL)enabled;
/// Called from the video thread.
- (void)submit:(CVPixelBufferRef)frame;
/// Forgets earlier frames, for a new stream.
- (void)reset;
/// State, measured generation time and counts, for the screen and the diagnostic log.
- (NSString *)statusText;

@end

CF_IMPLICIT_BRIDGING_DISABLED
NS_ASSUME_NONNULL_END
