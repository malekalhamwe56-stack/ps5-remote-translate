// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED

/// Experimental. Generates one or three frames between two decoded frames with Apple's
/// low-latency frame interpolation model (iOS 26 and later). Off until asked.
@interface BPInterpolator : NSObject

/// Receives every submitted frame, in order. `pictures` holds CVPixelBuffers in display
/// order: the generated ones, if any, then the decoded frame. `rate` is how many pictures a
/// second they are meant to be shown at (0: show at once) and `slots` how many pictures one
/// decoded frame stands for. Set once, before the first submit.
@property (nonatomic, copy, nullable) void (^output)(NSArray * _Nonnull pictures, double rate, NSInteger slots);

/// Frames to generate between two decoded ones: 0 (off), 1 or 3.
- (void)setGeneratedFrames:(NSInteger)count;
/// The frame rate asked from the console. Three generated frames only run on a 30 fps stream.
- (void)setStreamFramesPerSecond:(NSInteger)fps;
/// Called from the video thread.
- (void)submit:(CVPixelBufferRef)frame;
/// Forgets earlier frames, for a new stream.
- (void)reset;
/// State, measured generation time and counts, for the screen and the diagnostic log.
- (NSString *)statusText;

@end

CF_IMPLICIT_BRIDGING_DISABLED
NS_ASSUME_NONNULL_END
