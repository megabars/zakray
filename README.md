# ZaKray

**Use your Windows PC as a second display for your Mac.** Leave the monitor plugged into the PC, keep your editor on the MacBook, and drag a browser or terminal past the edge of the Mac screen. It appears in a resizable window on Windows. The Mac keyboard and trackpad work across both desktops.

![A MacBook showing a document and a Windows PC showing a separate Mac editor window over the local network](docs/images/extended-desktop.svg)

## Download v0.1.0

| Device | Requirements | Download |
| --- | --- | --- |
| Mac | Apple Silicon · macOS 14 or later | [ZaKray for macOS (.zip)](https://github.com/megabars/zakray/releases/download/v0.1.0/ZaKray-macOS-arm64.zip) |
| PC | Windows 10 or 11 · x64 · Microsoft Edge with H.264 WebCodecs support | [ZaKray Receiver (.exe)](https://github.com/megabars/zakray/releases/download/v0.1.0/ZaKrayReceiver.exe) |

Both devices need to be on the same local network. Wi-Fi, Ethernet, or one of each will work if the devices can reach each other. The connection is direct, with no account or cloud relay. [Release notes](https://github.com/megabars/zakray/releases/tag/v0.1.0)

## Connect for the first time

The apps currently use Russian button labels. The labels below match what you will see on screen.

1. **Start on Windows.** Open `ZaKrayReceiver.exe` and click **Ожидать подключения** (“Wait for connection”). The window lists the PC’s IPv4 addresses. Choose the address of the Wi-Fi or Ethernet adapter connected to the same network as the Mac. If Windows Firewall prompts you, allow the receiver on your private network.
2. **Connect from the Mac.** Unzip the download, move `ZaKray.app` to **Applications**, and open it. Enter the PC’s IP address and click **Подключиться** (“Connect”).
3. **Pair the devices.** Compare the ten-character code shown on both screens. If the codes match, confirm on both devices. When macOS asks for Screen Recording or Local Network access, grant it to the installed copy of ZaKray. If macOS requires a restart, reopen the app and pair again.
4. **Arrange your screens.** In **System Settings → Displays → Arrange**, place **ZaKray** on the side where your PC monitor sits. Drag a Mac window across that edge. You should see the window and the Mac pointer on the PC.

## Working across screens

| To… | Do this |
| --- | --- |
| Move a Mac app to the PC monitor | Drag its title bar across the configured edge with the Mac mouse or trackpad. Keep typing on the Mac keyboard. |
| Use part of the Windows screen | Resize the receiver window. The Mac desktop stays at **1920 × 1080** and the picture scales to fit. |
| Fill the Windows monitor | Double-click the picture. Press **Esc** to return to the window. |
| Use a Windows app | Switch with **Alt+Tab**. The Windows mouse and keyboard continue to control Windows. |
| End the session | Click **Отключить** (“Disconnect”) on the Mac or close the receiver. ZaKray stops capture and releases the virtual display. |

## How it works

The Mac app manages the connection. Once both devices approve it, macOS gains an independent display that you can arrange alongside the built-in screen. ZaKray captures only that display, including its cursor. The Windows receiver presents the image in an Edge app window.

```mermaid
flowchart LR
    subgraph mac["Mac"]
        D["Virtual display"] --> C["ScreenCaptureKit"]
        C --> E["VideoToolbox · H.264"]
    end
    E -->|"TLS over TCP · port 49152"| R["Windows receiver"]
    R -->|"Local loopback"| W["Edge · WebCodecs"]
```

The stream targets **1080p at up to 60 fps**. Actual frame rate and latency depend on the network and decoder. Each connection uses a fresh pairing code derived from the receiver’s TLS certificate and a random value from the Mac. [Architecture and session lifecycle](DESIGN.md)

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| The Mac cannot connect | Start **Wait for connection** on the PC. Check the displayed IP and the Windows Firewall rule for inbound **TCP 49152** on the private network. Guest Wi-Fi can isolate devices on the same router. |
| macOS keeps asking for screen access | In **Privacy & Security**, grant screen recording access to the copy in **Applications**. If prompted to quit and reopen, do so, then reconnect. The distributed Mac app uses an ad hoc signature, so an update can require permission again. |
| A window disappears past the wrong edge | Open **Displays → Arrange** on the Mac and move the ZaKray display to match the physical position of the PC monitor. |
| The receiver reports that H.264 decoding is unavailable | Check that Microsoft Edge is up to date and that H.264 decoding is available on that Windows installation. |

## Build from source

**macOS** — Install Xcode Command Line Tools with Swift 5.9 or later. Run the following command from the repository root to build and launch the app.

```sh
./script/build_and_run.sh
```

Use `--release` to package `dist/release/ZaKray.app`. The development build uses a separate bundle identifier and has its own screen recording permission.

**Windows receiver** — With Go 1.22 or later, build the executable from PowerShell on an x64 Windows machine.

```powershell
cd WindowsReceiver
go test ./...
go build -trimpath -ldflags="-H=windowsgui -s -w" -o ZaKrayReceiver.exe .
```

The receiver embeds its interface in the executable. Go is only required to build it.

## License

ZaKray is free for personal, non-commercial use. You can install it on your own devices, build it from source, and modify it privately. Using it for work or including it in a commercial product or service requires a separate written agreement. For licensing inquiries, open an issue in this repository. [Full license](LICENSE) · [Licensing inquiries](https://github.com/megabars/zakray/issues) · [Third-party notices](THIRD-PARTY-NOTICES.md)
