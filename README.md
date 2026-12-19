# CloudeCam

Use your iPhone as a high-quality webcam on Windows 11. Original code, written from scratch.

```
iPhone (SwiftUI)                                   Windows 11 PC
 AVFoundation camera -> Vision/CoreImage effects     CloudeCam.exe
   -> VideoToolbox H.264 -> Network.framework  ==USB(usbmux)/Wi-Fi==>  usbmux/TCP client
                                                      -> Media Foundation H.264 decoder
                                                      -> loopback -> cloudecam_vcam.dll
                                                         (Media Foundation virtual camera)
                                                      -> Zoom / Teams / Meet / OBS / Camera app
```

## Download builds

Easiest: open the repo's **Releases** page -> "Latest build" and download the files there.


Every push builds both apps in GitHub Actions (Actions tab -> latest run -> Artifacts):

* `CloudeCam-windows.zip` - `CloudeCam.exe`, `cloudecam_vcam.dll`
* `CloudeCam-unsigned.ipa` - unsigned; sign with Sideloadly or AltStore using a free Apple ID (re-sign every 7 days)

## Install

**Windows 11 (22000+)**: install *Apple Devices* from the Microsoft Store (needed for USB), run `CloudeCam.exe`.
The first run asks for admin once to copy the camera DLL to `C:\Program Files\CloudeCam` and register it.

**iPhone**: sideload the ipa, open CloudeCam, allow camera and local network, plug in USB (tap Trust) or use the same Wi-Fi
and type the phone's IP in the Windows app.

In your video app pick the camera named **Cloude Camera**.

## Features

* HEVC (default) or H.264, hardware encoded on the phone; GPU (DXVA) decode on Windows
* Resolutions and frame rates are read from the phone at runtime (4K up to 120 fps where the sensor reports it)
* Cinematic video (iOS 26 API) with a software f-number (simulated aperture), also on the Camera Control button
* Manual ISO / shutter / focus / white balance, zoom, torch, exposure bias, tap to focus
* Background blur / replace / green key, `.cube` LUTs
* Windows virtual camera: 720p / 1080p / 4K at 30 or 60 fps; macOS receiver app (`macos/`) with live preview

## Status

First scaffold, built by CI but not yet tested on hardware. Not yet implemented: microphone audio
(needs a virtual audio device), LiDAR depth mask (Vision person segmentation is used), skin smoothing, teleprompter,
Bonjour discovery on Windows/macOS, a macOS virtual camera (needs a CoreMediaIO camera extension).

See `docs/PROTOCOL.md` for the wire format.
