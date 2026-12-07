// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// Objective-C, so the system's method names are used exactly as Apple documents them.
#import "BPCapabilities.h"

#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <VideoToolbox/VideoToolbox.h>
#import <sys/utsname.h>

static NSString *yesNo(BOOL value)
{
	return value ? @"yes" : @"no";
}

NSString *BPCapabilityReport(void)
{
	NSMutableString *report = [NSMutableString string];
	struct utsname info;
	uname(&info);
	[report appendFormat:@"device: %s\niOS: %@\n", info.machine,
		NSProcessInfo.processInfo.operatingSystemVersionString];

	id<MTLDevice> device = MTLCreateSystemDefaultDevice();
	[report appendFormat:@"MetalFX spatial upscaler: %@\n",
		yesNo(device != nil && [MTLFXSpatialScalerDescriptor supportsDevice:device])];

	if (@available(iOS 26.0, *)) {
		BOOL upscale = [VTLowLatencySuperResolutionScalerConfiguration isSupported];
		BOOL interpolate = [VTLowLatencyFrameInterpolationConfiguration isSupported];
		[report appendFormat:@"ML super resolution: %@\nML frame interpolation: %@\n",
			yesNo(upscale), yesNo(interpolate)];
		const int sizes[2][2] = { { 1280, 720 }, { 1920, 1080 } };
		for (int i = 0; i < 2; i++) {
			int width = sizes[i][0];
			int height = sizes[i][1];
			if (upscale) {
				NSArray *factors = [VTLowLatencySuperResolutionScalerConfiguration
					supportedScaleFactorsForFrameWidth:width frameHeight:height];
				[report appendFormat:@"%dx%d super resolution factors: %@\n", width, height,
					factors.count > 0 ? [factors componentsJoinedByString:@", "] : @"none"];
			}
			if (interpolate) {
				id configuration = [[VTLowLatencyFrameInterpolationConfiguration alloc]
					initWithFrameWidth:width frameHeight:height numberOfInterpolatedFrames:1];
				[report appendFormat:@"%dx%d frame interpolation: %@\n", width, height,
					yesNo(configuration != nil)];
			}
		}
	} else {
		[report appendString:@"ML video effects need iOS 26 or later\n"];
	}
	return report;
}
