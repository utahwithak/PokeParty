# DeviceControl

Transport interfaces for phone capture and input, without Pokémon recognition or battle decisions.

- `DeviceCapture` delivers immutable `CGImage` frames with bounded buffering.
- `DeviceInput` provides sessions, taps and a held, steerable touch. Coordinates are fractions of the capture surface, with the origin at the top left.
- `ScrcpyDevice` implements both for one explicit Android ADB serial. It decodes H.264 with VideoToolbox and sends touchscreen DOWN/MOVE/UP messages over a persistent control socket. It does not need a scrcpy desktop window or an installed scrcpy executable.
- `ADBScreenshotDevice` retains the slower screenshot transport for standalone use and fallback experiments.

The Mac must have an ADB server listening on localhost:5037, and the selected phone must be authorized for USB debugging. Each device has its own sockets, screen dimensions and server identifier. Disconnecting it never selects another phone. Ending an input session releases its held touch. Stop capture with `stopFrames()`; also end any open input session to close the underlying transport.

The app's `ScreenScanner` adapts window capture/input for iPhone Mirroring and Device Hub, and forwards Android operations to `ScrcpyDevice`. Its existing non-App Store input compilation gate remains at the app boundary. A capture-only session does not send touch events or change the clipboard/power state.

## Pinned server

`Resources/scrcpy-server` is the unmodified server from the official [scrcpy 5.0.1 macOS arm64 release](https://github.com/Genymobile/scrcpy/releases/tag/v5.0.1), licensed under Apache 2.0; see `Resources/scrcpy-LICENSE`.

Server SHA-256: `764eb6f79811d5211fe9df341120882ba9994c7a61b897d7bf3fb662e53bc536`.

The client implements that exact version's [internal protocol](https://github.com/Genymobile/scrcpy/blob/v5.0.1/doc/develop.md). Upgrade the server and client together. The server is uploaded to a unique file in `/data/local/tmp`, launched as the ADB shell user, and removed on normal shutdown. It is not installed as an Android application.

## Live probe

From the repository root:

```sh
swift run --package-path Core device-probe SERIAL 8 /tmp/device-probe
```

This captures for eight seconds, saves the first/last images, and reports delivered and decoded frame counts. Optionally append normalized `TAP_X TAP_Y` to send one tap two seconds into the capture. Only do this while the intended control stays visible. The probe does not select a phone automatically or run battle actions.

VideoToolbox and Core Image require access to the Mac's video services. A restricted command sandbox may reject those services even when the app itself can use them. The tap's printed duration includes its intentional 25 ms hold and socket writes; it is not an end-to-end response latency measurement.

Run the module checks with:

```sh
swift test --package-path Core --filter 'DeviceControlTests|ScrcpyTests'
```

The H.264 fixture is a generated solid blue 64×64 frame, with no captured phone content.
