# Backdrop

Background replacement for any camera on macOS, including cameras macOS gives no Background effect for, such as an older iPhone used as a Continuity Camera.

Backdrop lives in the menu bar. It cuts you out of the camera picture with a video matting model, puts a blur, a picture, a GIF or a video behind you, and publishes the result as a camera called **Backdrop Camera** that Chrome, Meet, Zoom, FaceTime and other video apps can select.

This is a fork of [anetrebskii/backdrop](https://github.com/anetrebskii/backdrop) with a lower delay, cleaner edges, a lens-like blur and more controls in the menu bar panel.

<p>
  <img src="docs/screenshots/panel-blur.png" width="320" alt="Panel with a blurred background, light appearance">
  <img src="docs/screenshots/panel-media.png" width="320" alt="Panel with a video background and a layer, dark appearance">
</p>

## What is different in this fork

- **A steady mask.** [Robust Video Matting](https://github.com/PeterL1n/RobustVideoMatting) replaces Apple's person segmentation. It remembers earlier frames, so a chair next to you does not blink in and out of the picture when you move.
- **Cut by distance.** A depth model sees that a coat on the wall is far behind you. Together with what the room looked like before, this keeps the coat out of your outline even where it touches you.
- **Lower delay.** The mask is made on the Neural Engine while the GPU already cleans and touches up the same frame, so every frame has its own mask and the mask moves with you. Distances are estimated between frames.
- **Less noise.** What stands still is averaged over several frames, which removes camera noise without blurring.
- **Full frame rate.** Cameras that macOS starts at 24 fps are asked for the rate you chose.
- **Lens-like blur.** The background is spread over a disc, so bright spots become soft discs.
- **GIF and video backgrounds, and layers** behind or in front of you.
- **Touch up.** Smoother skin, more light, warmth, color and sharpness, at almost no extra delay.
- **Controls in the panel.** Blur, edge softness, frame rate and layers do not need the Settings window.

Time from camera frame to Backdrop Camera on an Apple M4 with 1080p video at 30 fps:

| Version | Frame rate | Median delay |
| --- | --- | --- |
| Original 0.1.11, Balanced, while another copy was running | 27 fps | 45 ms |
| This fork, Best cutout | 30 fps | 19 ms |
| This fork, Fast cutout | 30 fps | 11 ms |

The camera and the video app add their own delay to this.

## Install

This fork has no signed releases, so it uses the camera extension of the original app.

1. Download the original **Backdrop.app** from [its releases](https://github.com/anetrebskii/backdrop/releases/latest) and move it to the **Applications** folder.
2. Open it, click its icon in the menu bar, then **Install**, and allow it in **System Settings > General > Login Items & Extensions > Camera Extensions**.
3. Quit it, but keep it in Applications: macOS removes the camera together with the app. To see only one app, hide it in Terminal: `chflags hidden /Applications/Backdrop.app`. macOS allows this only if Terminal may manage apps (System Settings > Privacy & Security > App Management).
4. [Build **Backdrop Studio.app**](#without-an-apple-developer-team), move it to Applications, open it and allow camera access.
5. In your video app, choose **Backdrop Camera**. Backdrop Studio must be running for it to show a picture. Turn off the video app's own background effect, or the picture is processed twice.

Requires macOS 14 or later.

## Use

- **Replace background** switches the effect on or off.
- **Camera** picks the camera Backdrop reads from.
- **Background** is Blur or Media: a picture, GIF or video. Click a thumbnail to use it; **+** adds a file; right-click removes one.
- **Blur** sets how strong the blur is, or how much your picture or video is blurred.
- **Edge softness** goes from sharp to soft.
- **Cutout** is Best, which keeps headphones and other things you wear, or Fast, which has the lowest delay. **My room** appears when there is a compiled model at `~/Library/Application Support/Backdrop/PersonMatte.mlmodelc`: the Fast model trained further on your own recording, so that it knows your chair is not you.
- **Touch up** smooths skin and adjusts light, warmth, color and sharpness. Eyes, hair and clothes stay sharp.
- **Layers** puts more pictures, GIFs or videos behind or in front of you. Select a layer to change its size and opacity, and drag it in the preview to move it.
- **Frame rate** is 15, 24 or 30 fps.
- **Settings** has all of these controls, the camera and Open at login.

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

This builds **Backdrop Studio.app**, this fork's app, signed only for the Mac it is built on. It has no camera extension of its own and feeds the Backdrop Camera installed by a released Backdrop.app, so keep Backdrop.app in Applications, but quit it first: only one of the two can feed the camera at a time. Install and Uninstall work only in Backdrop.app. macOS may ask for camera access again after each build.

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

- `App/Pipeline.swift` takes each camera frame through `App/PersonMatte.swift`, which finds the person with a Core ML model at 512x288, and `App/Compositor.swift`, which draws the background, the layers and the person with Metal. A frame without a mask is dropped, so the real background never shows.
- `App/SceneDepth.swift` estimates distances with a second model at 280x168 and removes from the mask what is well behind the person and looks like the room seen there before.
- `App/Media.swift` plays pictures, GIFs and videos; `App/Layers.swift` keeps the layers.
- `App/PersonMatte.mlpackage` is the ResNet50 and `App/PersonMatteFast.mlpackage` the MobileNetV3 variant of Robust Video Matting without its full-resolution refiner.
- `App/VirtualCameraSink.swift` pushes finished frames into the camera extension's sink stream through CoreMediaIO.
- Backdrop Camera offers 1080p and 720p. Backdrop works at the resolution the video app picks, and at 720p while only the panel preview is open.
- `CameraExtension/` is a CoreMediaIO camera extension that forwards those frames to video apps, and shows a dark frame while Backdrop is not running.

## License

The code is MIT. The depth model, `App/SceneDepth.mlpackage`, is Depth Anything V2 Small, under Apache-2.0. The matting models, `App/PersonMatte.mlpackage` and `App/PersonMatteFast.mlpackage`, come from Robust Video Matting and are under [GPL-3.0](LICENSE-PersonMatte), which also applies to an app distributed with them.
