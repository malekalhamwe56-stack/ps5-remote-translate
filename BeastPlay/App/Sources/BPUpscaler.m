// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// Objective-C, so the system's method names are used exactly as the SDK headers declare them.
#import "BPUpscaler.h"

#import <QuartzCore/QuartzCore.h>
#import <VideoToolbox/VideoToolbox.h>

static const OSType kBPFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange; // what the shader reads
static const float kBPFactor = 1.5f;

#pragma mark - one model session, used from a single queue

API_AVAILABLE(ios(26.0))
@interface BPScalerEngine : NSObject
- (nullable NSString *)startWithWidth:(size_t)width height:(size_t)height;
/// The enlarged picture, or nil with `lastError` set.
- (nullable CVPixelBufferRef)newEnlarged:(CVPixelBufferRef)frame CF_RETURNS_RETAINED;
@property (nonatomic, copy, nullable) NSString *lastError;
- (void)stop;
@end

@implementation BPScalerEngine {
	VTFrameProcessor *_processor;
	VTPixelTransferSessionRef _transfer;
	CVPixelBufferPoolRef _sources;
	CVPixelBufferPoolRef _destinations;
	int64_t _index;
}

static CVPixelBufferPoolRef BPScalerPool(NSDictionary *required, size_t width, size_t height)
{
	NSMutableDictionary *attributes = [required mutableCopy] ?: [NSMutableDictionary dictionary];
	attributes[(__bridge NSString *)kCVPixelBufferPixelFormatTypeKey] = @(kBPFormat);
	attributes[(__bridge NSString *)kCVPixelBufferWidthKey] = @(width);
	attributes[(__bridge NSString *)kCVPixelBufferHeightKey] = @(height);
	attributes[(__bridge NSString *)kCVPixelBufferMetalCompatibilityKey] = @YES;
	if (!attributes[(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey])
		attributes[(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey] = @{};
	CVPixelBufferPoolRef pool = NULL;
	CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attributes, &pool);
	return pool;
}

/// Returns nil on success, otherwise why it cannot run. Loading the model can take a while.
- (NSString *)startWithWidth:(size_t)width height:(size_t)height
{
	if (![VTLowLatencySuperResolutionScalerConfiguration isSupported])
		return @"الجهاز لا يدعمه";
	NSArray *factors = [VTLowLatencySuperResolutionScalerConfiguration
		supportedScaleFactorsForFrameWidth:(NSInteger)width frameHeight:(NSInteger)height];
	if (![factors containsObject:@(kBPFactor)])
		return [NSString stringWithFormat:@"لا يعمل على %zux%zu، اختر بث 720p وأعد الاتصال", width, height];
	VTLowLatencySuperResolutionScalerConfiguration *configuration =
		[[VTLowLatencySuperResolutionScalerConfiguration alloc] initWithFrameWidth:(NSInteger)width
		                                                               frameHeight:(NSInteger)height
		                                                               scaleFactor:kBPFactor];
	if (!configuration)
		return @"الجهاز رفض الإعداد";
	if (![configuration.frameSupportedPixelFormats containsObject:@(kBPFormat)])
		return [NSString stringWithFormat:@"صيغة الصورة غير مدعومة (%@)",
			[configuration.frameSupportedPixelFormats componentsJoinedByString:@","]];

	_sources = BPScalerPool(configuration.sourcePixelBufferAttributes, width, height);
	_destinations = BPScalerPool(configuration.destinationPixelBufferAttributes,
		(size_t)(width * kBPFactor), (size_t)(height * kBPFactor));
	if (!_sources || !_destinations)
		return @"تعذر حجز ذاكرة الإطارات";
	if (VTPixelTransferSessionCreate(kCFAllocatorDefault, &_transfer) != noErr)
		return @"تعذر تجهيز نسخ الإطارات";

	VTFrameProcessor *processor = [[VTFrameProcessor alloc] init];
	NSError *error = nil;
	if (![processor startSessionWithConfiguration:configuration error:&error])
		return [NSString stringWithFormat:@"تعذر تشغيل النموذج (%@ %ld)", error.domain, (long)error.code];
	_processor = processor;
	return nil;
}

- (CVPixelBufferRef)newEnlarged:(CVPixelBufferRef)frame
{
	CVPixelBufferRef copy = NULL;
	CVPixelBufferRef result = NULL;
	if (!_processor || CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _sources, &copy) != kCVReturnSuccess)
		return NULL;
	if (VTPixelTransferSessionTransferImage(_transfer, frame, copy) != noErr ||
		CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _destinations, &result) != kCVReturnSuccess) {
		CVPixelBufferRelease(copy);
		self.lastError = @"فشل تجهيز الإطار";
		return NULL;
	}
	CMTime time = CMTimeMake(++_index, 60);
	VTFrameProcessorFrame *source = [[VTFrameProcessorFrame alloc] initWithBuffer:copy presentationTimeStamp:time];
	VTFrameProcessorFrame *destination = [[VTFrameProcessorFrame alloc] initWithBuffer:result presentationTimeStamp:time];
	CVPixelBufferRelease(copy); // the wrapper retains it
	if (!source || !destination) {
		CVPixelBufferRelease(result);
		self.lastError = @"فشل تجهيز الإطار";
		return NULL;
	}
	VTLowLatencySuperResolutionScalerParameters *parameters =
		[[VTLowLatencySuperResolutionScalerParameters alloc] initWithSourceFrame:source destinationFrame:destination];
	NSError *error = nil;
	if (!parameters || ![_processor processWithParameters:parameters error:&error]) {
		CVPixelBufferRelease(result);
		self.lastError = [NSString stringWithFormat:@"فشل التكبير (%@ %ld)", error.domain, (long)error.code];
		return NULL;
	}
	CVBufferPropagateAttachments(frame, result); // colour tags travel with the picture
	return result;
}

- (void)stop
{
	[_processor endSession];
	_processor = nil;
}

- (void)dealloc
{
	if (_transfer) {
		VTPixelTransferSessionInvalidate(_transfer);
		CFRelease(_transfer);
	}
	CVPixelBufferPoolRelease(_sources);
	CVPixelBufferPoolRelease(_destinations);
}

@end

#pragma mark - threading and fallbacks

typedef NS_ENUM(NSInteger, BPScalerState) { BPScalerOff, BPScalerLoading, BPScalerRunning, BPScalerFailed };

@interface BPUpscaler ()
- (void)process:(CVPixelBufferRef)frame engine:(BPScalerEngine *)engine
     generation:(NSUInteger)generation API_AVAILABLE(ios(26.0));
@end

@implementation BPUpscaler {
	dispatch_queue_t _queue; // model work, in arrival order
	NSLock *_lock;           // guards everything below
	id _engine;              // BPScalerEngine
	BPScalerState _state;
	BOOL _enabled;
	NSUInteger _generation;  // bumps on every change, so late results are dropped
	int _waiting;
	size_t _width;
	size_t _height;
	double _milliseconds;
	unsigned long long _done;
	unsigned long long _skipped;
	NSString *_reason;
}

- (instancetype)init
{
	if ((self = [super init])) {
		_queue = dispatch_queue_create("beastplay.upscaling",
			dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
		_lock = [[NSLock alloc] init];
	}
	return self;
}

/// Call with the lock held. The old session ends on the queue, after work already waiting there.
- (void)dropEngineLocked
{
	id old = _engine;
	_engine = nil;
	_generation++;
	_waiting = 0;
	_state = BPScalerOff;
	_reason = nil;
	if (old) {
		dispatch_async(_queue, ^{
			if (@available(iOS 26.0, *))
				[(BPScalerEngine *)old stop];
		});
	}
}

- (void)setEnabled:(BOOL)enabled
{
	[_lock lock];
	_enabled = enabled;
	[self dropEngineLocked];
	_milliseconds = 0;
	_done = 0;
	_skipped = 0;
	[_lock unlock];
}

- (void)reset
{
	[_lock lock];
	[self dropEngineLocked];
	[_lock unlock];
}

- (void)submit:(CVPixelBufferRef)frame
{
	size_t width = CVPixelBufferGetWidth(frame);
	size_t height = CVPixelBufferGetHeight(frame);

	[_lock lock];
	BOOL wanted = _enabled && CVPixelBufferGetPixelFormatType(frame) == kBPFormat;
	if (_state != BPScalerOff && (!wanted || width != _width || height != _height))
		[self dropEngineLocked];
	if (wanted && _state == BPScalerOff)
		[self startLockedWithWidth:width height:height];
	BOOL use = wanted && _state == BPScalerRunning;
	// When the model falls behind, a frame is skipped: passing it on small would make the
	// picture change size from one frame to the next.
	BOOL skip = use && _waiting >= 2;
	if (skip)
		_skipped++;
	else if (use)
		_waiting++;
	id engine = _engine;
	NSUInteger generation = _generation;
	[_lock unlock];

	if (!use) {
		[self.next submit:frame];
		return;
	}
	if (skip)
		return;

	CVPixelBufferRetain(frame);
	dispatch_async(_queue, ^{
		if (@available(iOS 26.0, *))
			[self process:frame engine:engine generation:generation];
		CVPixelBufferRelease(frame);
	});
}

/// Call with the lock held. Frames pass straight through while the model loads.
- (void)startLockedWithWidth:(size_t)width height:(size_t)height
{
	_width = width;
	_height = height;
	if (@available(iOS 26.0, *)) {
		BPScalerEngine *engine = [[BPScalerEngine alloc] init];
		_engine = engine;
		_state = BPScalerLoading;
		NSUInteger generation = _generation;
		dispatch_async(_queue, ^{
			NSString *failure = [engine startWithWidth:width height:height];
			[self->_lock lock];
			if (generation == self->_generation) {
				self->_reason = failure;
				self->_state = failure ? BPScalerFailed : BPScalerRunning;
			}
			[self->_lock unlock];
		});
	} else {
		_reason = @"يحتاج iOS 26 أو أحدث";
		_state = BPScalerFailed;
	}
}

- (void)process:(CVPixelBufferRef)frame engine:(BPScalerEngine *)engine generation:(NSUInteger)generation
{
	CFTimeInterval began = CACurrentMediaTime();
	engine.lastError = nil;
	CVPixelBufferRef enlarged = [engine newEnlarged:frame];
	double spent = (CACurrentMediaTime() - began) * 1000.0;

	[_lock lock];
	BOOL current = generation == _generation;
	if (current) {
		_waiting--;
		if (enlarged) {
			_done++;
			_milliseconds = _milliseconds == 0 ? spent : _milliseconds * 0.95 + spent * 0.05;
		} else {
			// Give up after one failure rather than mix sizes.
			_reason = engine.lastError ?: @"فشل التكبير";
			_state = BPScalerFailed;
			[engine stop];
		}
	}
	[_lock unlock];

	if (current)
		[self.next submit:enlarged ?: frame];
	if (enlarged)
		CVPixelBufferRelease(enlarged);
}

- (NSString *)statusText
{
	[_lock lock];
	NSString *text;
	if (!_enabled)
		text = @"متوقف";
	else if (_state == BPScalerFailed)
		text = [NSString stringWithFormat:@"تعذر: %@", _reason ?: @""];
	else if (_state == BPScalerLoading)
		text = @"يحمّل النموذج…";
	else if (_state == BPScalerOff)
		text = @"ينتظر الفيديو";
	else
		text = [NSString stringWithFormat:@"يعمل: %zux%zu إلى %zux%zu، %.1f ms للصورة. كبّر %llu، تخطّى %llu",
			_width, _height, (size_t)(_width * kBPFactor), (size_t)(_height * kBPFactor),
			_milliseconds, _done, _skipped];
	[_lock unlock];
	return text;
}

@end
