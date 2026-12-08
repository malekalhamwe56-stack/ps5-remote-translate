// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// Objective-C, so the system's method names are used exactly as the SDK headers declare them.
#import "BPInterpolator.h"

#import <QuartzCore/QuartzCore.h>
#import <VideoToolbox/VideoToolbox.h>

static const OSType kBPFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange; // what the shader reads

#pragma mark - one model session, used from a single queue

API_AVAILABLE(ios(26.0))
@interface BPEngine : NSObject
@property (nonatomic, readonly) size_t width;
@property (nonatomic, readonly) size_t height;
@property (nonatomic, copy, nullable) NSString *lastError;
- (nullable NSString *)startWithWidth:(size_t)width height:(size_t)height count:(NSInteger)count;
- (nullable NSArray *)take:(CVPixelBufferRef)frame generate:(BOOL)generate;
- (void)stop;
@end

@implementation BPEngine {
	VTFrameProcessor *_processor;
	VTPixelTransferSessionRef _transfer;
	CVPixelBufferPoolRef _sources;
	CVPixelBufferPoolRef _destinations;
	VTFrameProcessorFrame *_previous;
	int64_t _index;
	NSArray<NSNumber *> *_phases;
}

static CVPixelBufferPoolRef BPMakePool(NSDictionary *required, size_t width, size_t height)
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
- (NSString *)startWithWidth:(size_t)width height:(size_t)height count:(NSInteger)count
{
	_width = width;
	_height = height;
	// The SDK offers 2^x-1 evenly spaced points: 1 at 0.5, or 3 at 0.25, 0.5 and 0.75.
	_phases = count == 3 ? @[ @0.25f, @0.5f, @0.75f ] : @[ @0.5f ];
	if (![VTLowLatencyFrameInterpolationConfiguration isSupported])
		return @"الجهاز لا يدعمه";
	VTLowLatencyFrameInterpolationConfiguration *configuration =
		[[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:width
		                                                            frameHeight:height
		                                             numberOfInterpolatedFrames:(NSInteger)_phases.count];
	if (!configuration)
		return [NSString stringWithFormat:@"الجهاز لا يقبل %lu إطارات على المقاس %zux%zu",
			(unsigned long)_phases.count, width, height];
	if (![configuration.frameSupportedPixelFormats containsObject:@(kBPFormat)])
		return [NSString stringWithFormat:@"صيغة الصورة غير مدعومة (%@)",
			[configuration.frameSupportedPixelFormats componentsJoinedByString:@","]];

	_sources = BPMakePool(configuration.sourcePixelBufferAttributes, width, height);
	_destinations = BPMakePool(configuration.destinationPixelBufferAttributes, width, height);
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

/// Keeps `frame` as the next reference and, if asked, returns the frames between it and the last one.
- (NSArray *)take:(CVPixelBufferRef)frame generate:(BOOL)generate
{
	CVPixelBufferRef copy = NULL;
	if (!_processor || CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _sources, &copy) != kCVReturnSuccess)
		return nil;
	if (VTPixelTransferSessionTransferImage(_transfer, frame, copy) != noErr) {
		CVPixelBufferRelease(copy);
		self.lastError = @"فشل نسخ الإطار";
		return nil;
	}
	_index++;
	// Time stamps in quarters of a source frame, so every phase has its own.
	VTFrameProcessorFrame *current =
		[[VTFrameProcessorFrame alloc] initWithBuffer:copy presentationTimeStamp:CMTimeMake(_index * 4, 120)];
	CVPixelBufferRelease(copy); // the wrapper retains it
	VTFrameProcessorFrame *previous = _previous;
	_previous = current;
	if (!generate || !previous || !current)
		return nil;

	NSMutableArray *pictures = [NSMutableArray arrayWithCapacity:_phases.count];
	NSMutableArray<VTFrameProcessorFrame *> *destinations = [NSMutableArray arrayWithCapacity:_phases.count];
	for (NSNumber *phase in _phases) {
		CVPixelBufferRef buffer = NULL;
		if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _destinations, &buffer) != kCVReturnSuccess)
			return nil;
		CMTime time = CMTimeMake((_index - 1) * 4 + (int64_t)lroundf(phase.floatValue * 4), 120);
		VTFrameProcessorFrame *destination =
			[[VTFrameProcessorFrame alloc] initWithBuffer:buffer presentationTimeStamp:time];
		[pictures addObject:(__bridge id)buffer]; // the array retains it
		CVPixelBufferRelease(buffer);
		if (!destination)
			return nil;
		[destinations addObject:destination];
	}
	VTLowLatencyFrameInterpolationParameters *parameters =
		[[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:current
		                                                        previousFrame:previous
		                                                   interpolationPhase:_phases
		                                                    destinationFrames:destinations];
	NSError *error = nil;
	if (!parameters || ![_processor processWithParameters:parameters error:&error]) {
		self.lastError = [NSString stringWithFormat:@"فشل التوليد (%@ %ld)", error.domain, (long)error.code];
		return nil;
	}
	return pictures;
}

- (void)stop
{
	[_processor endSession];
	_processor = nil;
	_previous = nil;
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

typedef NS_ENUM(NSInteger, BPState) { BPStateOff, BPStateLoading, BPStateRunning, BPStateFailed };

@interface BPInterpolator ()
- (void)process:(CVPixelBufferRef)frame engine:(BPEngine *)engine generate:(BOOL)generate
     generation:(NSUInteger)generation rate:(double)rate slots:(NSInteger)slots API_AVAILABLE(ios(26.0));
@end

@implementation BPInterpolator {
	dispatch_queue_t _queue; // model work, in arrival order
	NSLock *_lock;           // guards everything below
	id _engine;              // BPEngine
	BPState _state;
	NSInteger _count;        // generated frames asked for: 0, 1 or 3
	NSInteger _fps;          // frame rate asked from the console
	NSUInteger _generation;  // bumps on every change, so late results are dropped
	int _waiting;
	int _failures;
	size_t _width;
	size_t _height;
	double _milliseconds;
	unsigned long long _generated;
	unsigned long long _skipped;
	NSString *_reason;
	BOOL _otherFormat;       // the stream is not 8-bit, so frames pass through
}

- (instancetype)init
{
	if ((self = [super init])) {
		_queue = dispatch_queue_create("beastplay.interpolation",
			dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
		_lock = [[NSLock alloc] init];
		_fps = 60;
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
	_failures = 0;
	_state = BPStateOff;
	if (old) {
		dispatch_async(_queue, ^{
			if (@available(iOS 26.0, *))
				[(BPEngine *)old stop];
		});
	}
}

- (void)setGeneratedFrames:(NSInteger)count
{
	[_lock lock];
	_count = count == 3 ? 3 : count > 0 ? 1 : 0;
	[self dropEngineLocked];
	_milliseconds = 0;
	_generated = 0;
	_skipped = 0;
	_reason = nil;
	_otherFormat = NO;
	[_lock unlock];
}

- (void)setStreamFramesPerSecond:(NSInteger)fps
{
	[_lock lock];
	_fps = fps > 0 ? fps : 60;
	[_lock unlock];
}

- (void)reset
{
	[_lock lock];
	_otherFormat = NO;
	if (_state != BPStateFailed)
		[self dropEngineLocked];
	[_lock unlock];
}

- (void)passThrough:(CVPixelBufferRef)frame
{
	if (self.output)
		self.output(@[ (__bridge id)frame ], 0, 1);
}

- (void)submit:(CVPixelBufferRef)frame
{
	size_t width = CVPixelBufferGetWidth(frame);
	size_t height = CVPixelBufferGetHeight(frame);

	[_lock lock];
	// Converting a 10-bit HDR picture to 8-bit would lose what makes it HDR.
	_otherFormat = CVPixelBufferGetPixelFormatType(frame) != kBPFormat;
	// Three generated frames on a 60 fps stream would be 240 pictures a second.
	BOOL wanted = _count > 0 && !_otherFormat && !(_count == 3 && _fps > 30);
	if (_state != BPStateOff && (!wanted || width != _width || height != _height))
		[self dropEngineLocked];
	if (wanted && _state == BPStateOff)
		[self startLockedWithWidth:width height:height];
	BOOL use = wanted && _state == BPStateRunning;
	id engine = _engine;
	NSUInteger generation = _generation;
	NSInteger slots = _count + 1;
	double rate = (double)(_fps * slots);
	BOOL generate = _waiting < 2; // fall back to plain frames when the model cannot keep up
	if (use) {
		_waiting++;
		if (!generate)
			_skipped++;
	}
	[_lock unlock];

	if (!use) {
		[self passThrough:frame];
		return;
	}

	CVPixelBufferRetain(frame);
	dispatch_async(_queue, ^{
		if (@available(iOS 26.0, *))
			[self process:frame engine:engine generate:generate generation:generation rate:rate slots:slots];
		CVPixelBufferRelease(frame);
	});
}

/// Call with the lock held. Frames pass straight through while the model loads.
- (void)startLockedWithWidth:(size_t)width height:(size_t)height
{
	_width = width;
	_height = height;
	NSInteger count = _count;
	if (@available(iOS 26.0, *)) {
		BPEngine *engine = [[BPEngine alloc] init];
		_engine = engine;
		_state = BPStateLoading;
		NSUInteger generation = _generation;
		dispatch_async(_queue, ^{
			NSString *failure = [engine startWithWidth:width height:height count:count];
			[self->_lock lock];
			if (generation == self->_generation) {
				self->_reason = failure;
				self->_state = failure ? BPStateFailed : BPStateRunning;
			}
			[self->_lock unlock];
		});
	} else {
		_reason = @"يحتاج iOS 26 أو أحدث";
		_state = BPStateFailed;
	}
}

- (void)process:(CVPixelBufferRef)frame engine:(BPEngine *)engine generate:(BOOL)generate
     generation:(NSUInteger)generation rate:(double)rate slots:(NSInteger)slots
{
	CFTimeInterval began = CACurrentMediaTime();
	engine.lastError = nil;
	NSArray *middle = [engine take:frame generate:generate];
	double spent = (CACurrentMediaTime() - began) * 1000.0;
	NSString *error = engine.lastError;

	[_lock lock];
	BOOL current = generation == _generation;
	if (current) {
		_waiting--;
		if (middle) {
			_generated += middle.count;
			_failures = 0;
			_milliseconds = _milliseconds == 0 ? spent : _milliseconds * 0.95 + spent * 0.05;
		} else if (error) {
			_reason = error;
			if (++_failures >= 30) { // stop trying rather than fail forever
				_state = BPStateFailed;
				[engine stop];
			}
		}
	}
	[_lock unlock];

	if (current && self.output) {
		NSArray *pictures = middle ?: @[];
		self.output([pictures arrayByAddingObject:(__bridge id)frame], rate, slots);
	}
}

- (NSString *)statusText
{
	[_lock lock];
	NSString *text;
	if (_count == 0)
		text = @"متوقف";
	else if (_otherFormat)
		text = @"لا يعمل مع بث HDR (10-bit)";
	else if (_count == 3 && _fps > 30)
		text = @"لا يعمل: وضع الـ3 إطارات يحتاج بث 30 إطاراً، ثم أعد الاتصال";
	else if (_state == BPStateFailed)
		text = [NSString stringWithFormat:@"تعذر: %@", _reason ?: @""];
	else if (_state == BPStateLoading)
		text = @"يحمّل النموذج…";
	else if (_state == BPStateOff)
		text = @"ينتظر الفيديو";
	else
		text = [NSString stringWithFormat:
			@"يعمل على %zux%zu: %ld بين كل إطارين، الهدف %ld بالثانية. زمن التوليد %.1f ms من %.1f المتاحة. ولّد %llu، تخطّى %llu%@",
			_width, _height, (long)_count, (long)(_fps * (_count + 1)), _milliseconds, 1000.0 / (double)_fps,
			_generated, _skipped, _reason ? [@". آخر خطأ: " stringByAppendingString:_reason] : @""];
	[_lock unlock];
	return text;
}

@end
