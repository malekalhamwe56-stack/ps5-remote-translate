// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

#import "BPInterpolator.h"

NS_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED

/// Experimental. Enlarges decoded frames 1.5x with Apple's low-latency super resolution model
/// (iOS 26 and later), on this phone. It runs only on the sizes the device offers (here a
/// 720p stream). Off until asked; frames then pass straight on to `next`.
@interface BPUpscaler : NSObject

/// Where every frame goes, enlarged or not. Set once, before the first submit.
@property (nonatomic, strong, nullable) BPInterpolator *next;

- (void)setEnabled:(BOOL)enabled;
/// Called from the video thread.
- (void)submit:(CVPixelBufferRef)frame;
/// Forgets the session, for a new stream. Frames still inside the model are dropped.
- (void)reset;
/// State, measured time and counts, for the screen and the diagnostic log.
- (NSString *)statusText;

@end

CF_IMPLICIT_BRIDGING_DISABLED
NS_ASSUME_NONNULL_END
