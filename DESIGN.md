# ZaKray architecture

ZaKray connects one Mac to one Windows receiver on a local network. The Mac owns the extended desktop and handles its keyboard and pointer input. Windows owns the window that displays the video. The receiver can be resized, minimized, or moved to another Windows monitor without changing the Mac display mode.

## Session lifecycle

1. **Idle.** The Mac shows the connection controls. The receiver opens its interface on a random loopback port. Clicking **Wait for connection** starts a separate IPv4 listener on TCP port 49152.
2. **Pairing.** The Mac connects to the address entered by the user. The receiver and Mac each display a code for the TLS connection. Both users must approve the match before video can be sent.
3. **Display creation.** The Mac checks ScreenCaptureKit access and creates a 1920 × 1080 virtual monitor. It waits for WindowServer to publish an active, separate desktop area. If WindowServer reports a mirror relationship involving the virtual display, ZaKray requests an extended desktop and waits for the change.
4. **Streaming.** ScreenCaptureKit selects the new display by ID and includes the cursor. VideoToolbox compresses the frames. The receiver decodes them for display in its window.
5. **Teardown.** On disconnect, a closed receiver, or a terminal error, the Mac stops capture and releases its virtual display. The next session requires a fresh pairing. If capture fails, the error is surfaced in the Mac connection window.

## Components

| Component | Responsibility |
| --- | --- |
| [Mac connection client](Sources/ZaKray/) | AppKit controls, pairing, display lifecycle, ScreenCaptureKit capture, H.264 encoding, and TLS transport. |
| [Virtual display bridge](Sources/VirtualDisplayBridge/) | A small Objective-C wrapper around the private CoreGraphics virtual display API. It creates the display, exposes its ID, and releases it on teardown. |
| [Windows receiver](WindowsReceiver/) | A Go executable that accepts one LAN session, handles approval, and serves the embedded interface on loopback. |
| [Receiver interface](WindowsReceiver/ui/) | An Edge app window uses WebCodecs to decode H.264 and draws frames to a canvas. Scaling preserves the aspect ratio. |

The virtual display bridge depends on private macOS APIs. Compatibility needs checking across macOS updates. A future Mac App Store distribution would require a supported approach to creating the independent display. [Virtual display reference in Chromium](https://chromium.googlesource.com/chromium/src/%2B/12a7862a280dbb36a57c5e6f38c4a21f3c77ea6c/ui/display/mac/test/virtual_display_mac_util.mm) · [Apple App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/#software-requirements)

## Transport and pairing

The receiver generates an ephemeral self-signed ECDSA certificate at launch. Over TLS 1.2 or later, the Mac sends the protocol identifier `SS01` and a 16-byte random nonce. Both peers compute SHA-256 over the receiver’s DER-encoded certificate followed by the nonce. The first five digest bytes are displayed as ten hexadecimal characters. Comparing this code on the two machines authenticates the connection.

After the Windows decision byte and the Mac user’s confirmation, the sender can transmit H.264 access units. Each packet starts with a four-byte big-endian payload length and a one-byte keyframe flag. The encoder includes SPS and PPS parameter sets with keyframes. The receiver limits packet size to 8 MiB. Its browser interface accesses control and video endpoints through a token-authenticated local HTTP connection.

## Frame handling

The encoder targets 60 fps during motion, using H.264 Baseline with a target average bitrate of 14 Mbit/s. When a network write is outstanding, the encoder keeps the latest pending raw input. Replacing pending raw frames bounds the backlog while preserving the dependencies between frames that have already been encoded. TCP retransmission can still increase latency on a lossy Wi-Fi link. [Capture implementation](Sources/ZaKray/DisplayCapture.swift) · [Encoder](Sources/ZaKray/H264Encoder.swift)

## Hardware verification

| Scenario | Expected observation |
| --- | --- |
| Launch, cancel, or reject pairing | The original set of macOS displays is preserved. |
| Pair over Ethernet | The new display appears after approval. A window dragged across its edge and the Mac cursor are visible on the PC. |
| Resize, maximize, or switch apps on Windows | The receiver scales the picture. The virtual display keeps its resolution and the session survives Alt+Tab. |
| Run over Wi-Fi | Check small text at 1:1 scale, scrolling, cursor latency, and effective frame rate. Record the network and decoder used. |
| Deny capture, close the receiver, interrupt the network, or sleep the Mac | Check error feedback, cleanup of the virtual display, and the ability to pair again. |

For setup, downloads, and build commands, see the [README](README.md).
