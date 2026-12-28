// UW4K60 — ultra-wide (0.5x) zoom-out during 4K 60 fps video recording.
// Target: iPhone 13 (iPhone14,5), iOS 16.1 (20B82), rootless jailbreak.
//
// Why 0.5x is missing at 4K60 in the stock app:
//   * The daemon (mediaserverd) builds the camera source info from
//     CMCapture.framework/D17/AVCaptureSession.plist. The virtual "Back Dual Wide Camera"
//     (built-in_video:6) lists UHD60 as { Experimental = true }, and
//     csu_removeExperimentalDeviceFormats() strips experimental formats before the Camera
//     app ever sees them. So at 4K60 the app falls back to the single wide camera
//     (built-in_video:0) and its zoom range starts at 1x.
//   * CameraUI's -[CAMCaptureCapabilities is4k60VideoSupportedForDevice:] excludes the
//     aggregate devices (BackDual 4, BackWideDual 6, BackTriple 7), so
//     isWideDualSupportedForMode:devicePosition:videoConfiguration: is NO for 4K60 and
//     preferredDeviceForPosition: picks BackWide instead of BackWideDual.
//
// What this tweak does:
//   Daemon (mediaserverd / cameracaptured):
//     - clears the cached CaptureSourceInfo (com.apple.cameracapture.volatile)
//     - hooks FigCaptureCFCreatePropertyList / ...ForModel and removes "Experimental"
//       from the Back Dual Wide Camera's UHD60 format entry, so UHD60 (+ its UHD60-10Bit
//       variant) is served on the dual wide device just like on the wide / ultra-wide devices.
//   Camera app (com.apple.camera):
//     - lets CAMCaptureCapabilities report the Back Dual Wide Camera as supporting 4K60
//       (videoConfiguration 9, video mode 1, device 6).
//   With the dual wide device selected at 4K60, CameraUI uses its native synchronized
//   wide+ultra-wide zoom path (0.5x..3x) instead of a single camera.

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <sys/sysctl.h>
#import <os/lock.h>
#import <dlfcn.h>
#import <substrate.h>

static BOOL UW4K60IsSupportedDevice(void) {
	static BOOL supported;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		char buf[32] = {0};
		size_t len = sizeof(buf) - 1;
		// hw.machine is the product type ("iPhone14,5"); hw.model is the board id ("D17AP").
		if (sysctlbyname("hw.machine", buf, &len, NULL, 0) == 0) {
			NSString *model = [NSString stringWithUTF8String:buf];
			supported = [model isEqualToString:@"iPhone14,5"];
		}
		if (!supported) {
			memset(buf, 0, sizeof(buf));
			len = sizeof(buf) - 1;
			if (sysctlbyname("hw.model", buf, &len, NULL, 0) == 0) {
				NSString *board = [NSString stringWithUTF8String:buf];
				supported = [board isEqualToString:@"D17AP"]; // iPhone 13 (D17) board id
			}
		}
	});
	return supported;
}

#pragma mark - Daemon: expose UHD60 on the Back Dual Wide Camera

static NSMutableDictionary *UW4K60Dict(id obj) {
	return [obj isKindOfClass:[NSMutableDictionary class]] ? obj : nil;
}

static id UW4K60MutableDeepCopy(id obj) {
	if ([obj isKindOfClass:[NSDictionary class]]) {
		NSMutableDictionary *m = [NSMutableDictionary dictionaryWithCapacity:[(NSDictionary *)obj count]];
		[(NSDictionary *)obj enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) { m[k] = UW4K60MutableDeepCopy(v); }];
		return m;
	}
	if ([obj isKindOfClass:[NSArray class]]) {
		NSMutableArray *m = [NSMutableArray arrayWithCapacity:[(NSArray *)obj count]];
		for (id v in (NSArray *)obj) [m addObject:UW4K60MutableDeepCopy(v)];
		return m;
	}
	return obj;
}

static BOOL UW4K60PatchCaptureSession(NSMutableDictionary *plist) {
	NSArray *devices = plist[@"AVCaptureDevices"];
	if (![devices isKindOfClass:[NSArray class]]) return NO;
	BOOL changed = NO;
	for (id d in devices) {
		if (![d isKindOfClass:[NSDictionary class]]) continue;
		NSDictionary *dev = d;
		NSString *uid = dev[@"uniqueID"];
		NSString *name = dev[@"uniqueName"];
		BOOL isDualWide = ([uid isKindOfClass:[NSString class]] && [uid hasSuffix:@"built-in_video:6"]) ||
		                  ([name isKindOfClass:[NSString class]] && [name isEqualToString:@"Back Dual Wide Camera"]);
		if (!isDualWide) continue;
		NSMutableDictionary *formats = UW4K60Dict(UW4K60Dict(UW4K60Dict(dev[@"MultiStream"])[@"AVCaptureDeviceFormats"]));
		NSMutableDictionary *uhd60 = UW4K60Dict(formats[@"UHD60"]);
		if (uhd60 && [uhd60[@"Experimental"] boolValue]) {
			[uhd60 removeObjectForKey:@"Experimental"];
			changed = YES;
		}
	}
	return changed;
}

// Takes ownership of pl (+1) and returns a +1 object.
static CFPropertyListRef UW4K60PatchedPlist(CFStringRef name, CFPropertyListRef pl) {
	if (!pl || !name) return pl;
	if (!CFEqual(name, CFSTR("AVCaptureSession.plist"))) return pl;
	@try {
		id copy = UW4K60MutableDeepCopy((__bridge id)pl);
		if (![copy isKindOfClass:[NSMutableDictionary class]]) return pl;
		if (!UW4K60PatchCaptureSession(copy)) return pl;
		CFRelease(pl);
		return CFBridgingRetain(copy);
	} @catch (NSException *e) {
		return pl;
	}
}

static CFPropertyListRef (*orig_FigCaptureCFCreatePropertyList)(CFStringRef name);
static CFPropertyListRef hook_FigCaptureCFCreatePropertyList(CFStringRef name) {
	return UW4K60PatchedPlist(name, orig_FigCaptureCFCreatePropertyList(name));
}

static CFPropertyListRef (*orig_FigCaptureCFCreatePropertyListForModel)(CFStringRef name, CFStringRef model, int flags);
static CFPropertyListRef hook_FigCaptureCFCreatePropertyListForModel(CFStringRef name, CFStringRef model, int flags) {
	return UW4K60PatchedPlist(name, orig_FigCaptureCFCreatePropertyListForModel(name, model, flags));
}

static void UW4K60ClearCaptureSourceCache(void) {
	// The daemon reuses its parsed camera config from here while model and build are unchanged.
	CFPreferencesSetValue(CFSTR("CaptureSourceInfo"), NULL, CFSTR("com.apple.cameracapture.volatile"), kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
	CFPreferencesSynchronize(CFSTR("com.apple.cameracapture.volatile"), kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
}

#pragma mark - Camera app: let the Back Dual Wide Camera claim 4K60

%group Client
%hook CAMCaptureCapabilities
- (BOOL)is4k60VideoSupportedForDevice:(long long)device {
	if (device == 6) return YES; // BackWideDual (wide + ultra-wide aggregate)
	return %orig;
}
- (BOOL)isSupportedVideoConfiguration:(long long)configuration forMode:(long long)mode device:(long long)device {
	if (configuration == 9 && mode == 1 && device == 6) return YES; // 4K60, Video, BackWideDual
	return %orig;
}
%end
%end

static os_unfair_lock sUW4K60InstallLock = OS_UNFAIR_LOCK_INIT;
static BOOL sUW4K60ClientHooked, sUW4K60DaemonHooked;

static void UW4K60InstallClientHooks(void) {
	if (sUW4K60ClientHooked) return;
	os_unfair_lock_lock(&sUW4K60InstallLock);
	if (!sUW4K60ClientHooked && objc_getClass("CAMCaptureCapabilities")) {
		%init(Client);
		sUW4K60ClientHooked = YES;
		NSLog(@"[UW4K60] client hooks installed");
	}
	os_unfair_lock_unlock(&sUW4K60InstallLock);
}

static void UW4K60ClientImageAdded(const struct mach_header *mh, intptr_t slide) {
	UW4K60InstallClientHooks();
}

static void UW4K60InstallDaemonHooks(void) {
	if (sUW4K60DaemonHooked) return;
	void *create = dlsym(RTLD_DEFAULT, "FigCaptureCFCreatePropertyList");
	void *createForModel = dlsym(RTLD_DEFAULT, "FigCaptureCFCreatePropertyListForModel");
	if (!create && !createForModel) return;
	sUW4K60DaemonHooked = YES;
	if (create) MSHookFunction(create, (void *)hook_FigCaptureCFCreatePropertyList, (void **)&orig_FigCaptureCFCreatePropertyList);
	if (createForModel) MSHookFunction(createForModel, (void *)hook_FigCaptureCFCreatePropertyListForModel, (void **)&orig_FigCaptureCFCreatePropertyListForModel);
	NSLog(@"[UW4K60] daemon hooks installed (%d/%d)", create != NULL, createForModel != NULL);
}

static void UW4K60DaemonImageAdded(const struct mach_header *mh, intptr_t slide) {
	UW4K60InstallDaemonHooks();
}

%ctor {
	@autoreleasepool {
		if (!UW4K60IsSupportedDevice()) return;
		NSString *process = [[NSProcessInfo processInfo] processName];
		if ([process isEqualToString:@"mediaserverd"] || [process isEqualToString:@"cameracaptured"]) {
			UW4K60ClearCaptureSourceCache();
			UW4K60InstallDaemonHooks();
			if (!sUW4K60DaemonHooked) _dyld_register_func_for_add_image(UW4K60DaemonImageAdded);
		} else {
			// CameraUI may not be loaded yet when we are injected (the injector runs before
			// framework initialisers), so CAMCaptureCapabilities can appear later. Try now,
			// register for image loads, and poll briefly on the main queue as a fallback.
			UW4K60InstallClientHooks();
			if (!sUW4K60ClientHooked) {
				_dyld_register_func_for_add_image(UW4K60ClientImageAdded);
				for (int i = 1; i <= 40 && !sUW4K60ClientHooked; i++) {
					dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC * i)), dispatch_get_main_queue(), ^{
						UW4K60InstallClientHooks();
					});
				}
			}
		}
	}
}
