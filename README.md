# Backdrop

Background replacement for any camera on macOS, including cameras macOS gives no Background effect for, such as an older iPhone used as a Continuity Camera.

Backdrop lives in the menu bar. It cuts you out of the camera picture with Apple's Vision person segmentation, puts a blur or an image of your choice behind you, and publishes the result as a camera called **Backdrop Camera** that Chrome, Meet, Zoom, FaceTime and other video apps can select.

This is a fork of [anetrebskii/backdrop](https://github.com/anetrebskii/backdrop) with a lower delay, cleaner edges, a lens-like blur and more controls in the menu bar panel.

<p>
  <img src="docs/screenshots/panel-blur.png" width="320" alt="Panel with a blurred background, light appearance">
  <img src="docs/screenshots/panel-image.png" width="320" alt="Panel with an image background, dark appearance">
</p>

## What is different in this fork

- **Lower delay.** Each frame is sent with the newest finished person mask instead of waiting for its own. Turn **Low delay** off if edges trail behind quick movements.
- **Cleaner edges.** Mask values are read as they are, without the color curve that made edges too hard or left a halo. Fast no longer shows a staircase around you.
- **Lens-like blur.** The background is spread over a disc, so bright spots become soft discs.
- **Controls in the panel.** Blur, edge softness, quality, low delay and frame rate no longer need the Settings window.

Time from camera frame to Backdrop Camera on an Apple M4, with a 1080p test video at 30 fps and Balanced quality, while another copy of the app was also segmenting video:

| Version | Frame rate | Median delay |
| --- | --- | --- |
| Original 0.1.11 | 26 fps | 51 ms |
| This fork | 30 fps | 4 ms |

The camera and the video app add their own delay to this.

## Install

This fork has no signed releases, so it uses the camera extension of the original app.

1. Download the original **Backdrop.app** from [its releases](https://github.com/anetrebskii/backdrop/releases/latest) and move it to the **Applications** folder.
2. Open it, click its icon in the menu bar, then **Install**, and allow it in **System Settings > General > Login Items & Extensions > Camera Extensions**.
3. Quit it, but keep it in Applications: macOS removes the camera together with the app.
4. [Build **Backdrop Local.app**](#without-an-apple-developer-team), move it to Applications, open it and allow camera access.
5. In your video app, choose **Backdrop Camera**. Backdrop Local must be running for it to show a picture. Turn off the video app's own background effect, or the picture is processed twice.

Requires macOS 14 or later.

## Use

- **Replace background** switches the effect on or off.
- **Camera** picks the camera Backdrop reads from.
- **Background** is Blur or Image. Click a thumbnail to use it; **+** adds your own image; right-click removes one.
- **Blur** sets how strong the blur is, or how much your image is blurred.
- **Edge softness** goes from sharp to soft.
- **Quality** is Fast, Balanced or Accurate. Balanced suits most calls.
- **Low delay** sends frames without waiting for their own edges.
- **Frame rate** is 15, 24 or 30 fps.
- **Settings** has the same controls, how often edges update, and Open at login.

Behaviour and wording are specified in [docs/ux.md](docs/ux.md).

## Build from source

Requires Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
xcodegen generate
xcodebuild -project Backdrop.xcodeproj -scheme Backdrop -configuration Debug -derivedDataPath build -allowProvisioningUpdates build
```

Camera extensions only load when signed with a team that has the System Extension capability. To build under your own team, change `DEVELOPMENT_TEAM` and the `com.anetrebskii` bundle identifiers in `project.yml`, then copy `build/Build/Products/Debug/Backdrop.app` to `/Applications`.

### Without an Apple Developer team

```sh
xcodegen generate
xcodebuild -project Backdrop.xcodeproj -scheme BackdropLocal -configuration Release -derivedDataPath build build
```

This builds **Backdrop Local.app**, signed only for this Mac. It has no camera extension of its own and feeds the Backdrop Camera installed by a released Backdrop.app, so keep Backdrop.app in Applications, but quit it first: only one of the two can feed the camera at a time. Install and Uninstall work only in Backdrop.app. macOS may ask for camera access again after each build.

### Test without a camera

```sh
BACKDROP_FIXTURE=frame.png BACKDROP_LIBRARY=/tmp/backgrounds BACKDROP_ADD=bg1.jpg:bg2.jpg \
  build/Build/Products/Debug/Backdrop.app/Contents/MacOS/Backdrop --snapshot /tmp/shots
```

This feeds a still frame instead of the camera, goes through every panel state and writes panel, settings and output images plus `log.txt` with frame rate and frame delay.

## Releases

This fork publishes no releases. With Actions enabled and the secrets below, every push to `main` builds the Release configuration, signs it with Developer ID, notarizes it and publishes a GitHub release (`.github/workflows/release.yml`). The app's Developer ID provisioning profile is in `signing/`. The workflow needs these repository secrets:

- `DEVELOPER_ID_P12` and `DEVELOPER_ID_P12_PASSWORD`: the Developer ID Application certificate with its private key, base64-encoded, and its export password.
- `ASC_KEY_P8`, `ASC_KEY_ID` and `ASC_ISSUER_ID`: an App Store Connect API key for notarization, the `.p8` file base64-encoded.

## How it works

- `App/Pipeline.swift` reads the camera, runs `VNGeneratePersonSegmentationRequest`, and hands the mask on. `App/Compositor.swift` blurs the background like a lens does and puts the person over it with Metal. With Low delay on (default), each frame uses the newest finished mask, usually the previous frame's, instead of waiting for its own. With it off, two frames are segmented at once so the frame rate holds; frames beyond that are dropped, not queued.
- `App/VirtualCameraSink.swift` pushes finished frames into the camera extension's sink stream through CoreMediaIO.
- Backdrop Camera offers 1080p and 720p. Backdrop works at the resolution the video app picks, and at 720p while only the panel preview is open. The person mask is recomputed on every frame, every second or every third frame (Settings > Effect > Update edges, default every frame) and reused in between.
- `CameraExtension/` is a CoreMediaIO camera extension that forwards those frames to video apps, and shows a dark frame while Backdrop is not running.

## License

MIT
