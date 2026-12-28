# UW4K60

Jailbreak tweak for **iPhone 13 (iPhone14,5) on iOS 16.1** that lets the stock Camera app zoom out to the ultra-wide lens (0.5x) while recording **4K 60 fps** video — the same synchronous wide + ultra-wide zoom range that 1080p60 already has.

## What it does

In the stock app at 4K60, video is captured from the single wide camera, so zoom only goes from 1x upward. At 1080p60 the app uses the virtual **Back Dual Wide Camera** (wide + ultra-wide) and can zoom 0.5x–3x, including mid-recording.

Two places prevent that at 4K60:

1. **Camera daemon (mediaserverd).** The device description `AVCaptureSession.plist` in `CMCapture.framework/D17` declares `UHD60` on the Back Dual Wide Camera (`built-in_video:6`) as `{ Experimental = true }`. The daemon strips experimental formats before serving camera source info, so the app never sees a 4K60 format on the dual wide device.
   * The tweak hooks `FigCaptureCFCreatePropertyList` / `FigCaptureCFCreatePropertyListForModel` and removes the `Experimental` flag from that format entry (its 10-bit `x420` variant is kept as well).
   * On load the daemon-side code clears the cached `CaptureSourceInfo` (`com.apple.cameracapture.volatile`) so the source info is rebuilt from the patched plist.
2. **CameraUI (com.apple.camera).** `-[CAMCaptureCapabilities is4k60VideoSupportedForDevice:]` excludes the aggregate devices, so `isWideDualSupportedForMode:devicePosition:videoConfiguration:` is NO for 4K60 and the app resolves to the single wide camera instead of the dual wide device.
   * The tweak makes `is4k60VideoSupportedForDevice:` and `isSupportedVideoConfiguration:forMode:device:` answer YES for the Back Dual Wide Camera at 4K60.

With both in place the Camera app selects the Back Dual Wide Camera at 4K60 and uses the same native continuous zoom path as 1080p60.

## Compatibility

* iPhone 13 (iPhone14,5) only — the daemon patch targets the D17 device description.
* iOS 16.1 (tested against build 20B82). Other versions may work but are untested.
* Rootless jailbreak with ElleKit / MobileSubstrate.

## Build

Requires [Theos](https://theos.dev) with an iOS SDK and Xcode command line tools (macOS). GitHub Actions builds it on a macOS runner; see `.github/workflows/build.yml`.

```sh
make package FINALPACKAGE=1
```

The package is written to `packages/`.

## Install

```sh
dpkg -i com.cameratweak.uw4k60_*_iphoneos-arm64.deb
```

The post-install script restarts `mediaserverd` and the Camera app so the daemon loads the tweak and rebuilds its cached camera source info.

## Uninstall

```sh
dpkg -r com.cameratweak.uw4k60
```

Removing the package deletes the cached `com.apple.cameracapture.volatile` preferences file and restarts the camera daemon so the stock configuration is rebuilt.
