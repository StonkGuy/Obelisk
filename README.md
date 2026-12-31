<a name="readme-top"></a>

<div align="center">
  <img src="assets/readme/icon.png" alt="Obelisk FX icon" width="200" height="200">
  <h1>Obelisk FX</h1>
  <p>
    Play Windows PC &amp; PCVR games natively on Apple Silicon — no virtual machine required! <b>Obelisk FX</b> is a <b>VRChat-focused community fork</b> of <a href="https://github.com/Zagrios/Obelisk"><b>Zagrios/Obelisk</b></a> by <a href="https://github.com/SpecialOperations">@SpecialOperations</a>.
  </p>
  <p>
    <a href="https://github.com/SpecialOperations/Obelisk/releases/latest"><b>Download Obelisk FX</b></a>
    ·
    <a href="https://github.com/SpecialOperations/VRmin/releases/latest"><b>Obelisk VR Quest App</b></a>
    ·
    <a href="https://github.com/SpecialOperations/voile-lkd/releases/latest"><b>MetalFX Window Server (voile-lkd)</b></a>
    ·
    <a href="https://github.com/SpecialOperations/Obelisk/issues"><b>Report an Issue</b></a>
    ·
    <a href="https://github.com/Zagrios/Obelisk">Upstream Obelisk</a>
  </p>
  <p>
    <a href="https://github.com/SpecialOperations/Obelisk/releases/latest"><img src="https://img.shields.io/github/v/release/SpecialOperations/Obelisk?style=for-the-badge&color=0E7880&label=Obelisk%20FX" alt="Latest Obelisk FX release"></a>
    <img src="https://img.shields.io/badge/macOS-26.4%2B-000000?style=for-the-badge&logo=apple&logoColor=white" alt="macOS 26.4 or later">
    <img src="https://img.shields.io/badge/Apple%20silicon-only-000000?style=for-the-badge" alt="Apple silicon only">
    <a href="LICENSE"><img src="https://img.shields.io/github/license/SpecialOperations/Obelisk?style=for-the-badge&color=FF7332" alt="License: GPL-3.0"></a>
  </p>
</div>

> **Fork notice:** **Obelisk FX** is an independent community fork of [Zagrios/Obelisk](https://github.com/Zagrios/Obelisk) (all credit for Obelisk and Voile goes to Zagrios and the project's contributors). Please report any bugs, crashes, or questions about Obelisk FX on **[SpecialOperations/Obelisk/issues](https://github.com/SpecialOperations/Obelisk/issues)** rather than to the upstream maintainer or upstream Discord.
>
> **Performance fork (`StonkGuy/Obelisk`):** This repository adds unified native arm64 Metal host (`ObeliskHost`), VR renderer zero-copy IOSurface / `MTLSharedEvent` streaming, and OpenXR bridge improvements paired with companion forks ([StonkGuy/voile-lkd](https://github.com/StonkGuy/voile-lkd), [StonkGuy/neptune](https://github.com/StonkGuy/neptune), and [`StonkGuy/dxmt` (`dxmt-native`)](https://github.com/StonkGuy/dxmt/tree/dxmt-native)), licensed under GPL-3.0. Please report issues specific to this fork at **[StonkGuy/Obelisk/issues](https://github.com/StonkGuy/Obelisk/issues)**.

<p align="center">
  <a href="https://github.com/SpecialOperations/Obelisk"><img src="assets/readme/macbook.png" alt="Obelisk FX's Home on a MacBook Pro: Rocket League, the recently played games and the games installed on this Mac" width="800"></a>
</p>

## Obelisk FX Features & Improvements

- **[PCVR Streaming](#pcvr-streaming)** — **VRChat-ready** on Meta Quest, Apple Vision Pro, and other ALVR-compatible headsets. Stream from your Mac with an XSOverlay-inspired desktop overlay, a virtual wristwatch, playspace drag, and built-in gameplay recording. Use hand, eye, face, and SlimeVR full-body tracking with supported hardware.
- **[Steam Workshop](#steam-workshop)** — Find mods on a game's page and let Obelisk FX sync them before launch. A *Half-Life: Alyx* player [completed a full session of *Survival Waves* in VR](https://github.com/SpecialOperations/Obelisk/issues/4#issuecomment-7788811315) on an Apple silicon Mac.
- **Multiple library folders** — Add folders on internal or external drives in **Settings**, then choose where to install each game.
- **Controller navigation** — Browse your library, open game pages, and adjust **Launch Settings** with a connected gamepad.
- **DLSS-to-MetalFX translation** — In compatible games running on Rosetta with D3DMetal, enable this option in **Launch Settings** to handle DLSS requests with Apple MetalFX.
- **MetalFX Spatial Upscaling** (Linux engine): Toggle right under **Render resolution** in a game's **Launch Settings**. Render at 45%–75% resolution (50% sweet spot) for higher FPS and upscale sharply to native Retina pixels with Apple MetalFX. 
- **2× MetalFX Frame Generation** (Linux engine, macOS 27+): Toggle right under **MetalFX Spatial**. Inserts interpolated midpoint frames for smoother motion on high-refresh displays and chains directly into MetalFX Spatial when both are enabled.
- **Mic Voice Isolation & Echo Cancellation** (Linux engine): Toggle under **Audio** in a game's **Launch Settings** (off by default; recommended when using your device's speakers and built-in mic). Routes game playback and microphone capture through macOS's native `VoiceProcessingIO` unit to cancel speaker echo and suppress background noise (also unlocks macOS Control Center's **Voice Isolation** mic mode).
- **Proton-RTSP 11.0 Media & Livestream Playback** (Linux engine): Upgraded Media Foundation / `winegstreamer` stack based on [SpookySkeletons/proton-rtsp](https://github.com/SpookySkeletons/proton-rtsp) (`proton-rtsp-11.0`) paired with bundled GStreamer 1.26.2 plugins (`libsoup-3.0`, GnuTLS TLS, HLS, RTMP/RTMP2, SRT, MPEG-TS, AV1, HEVC) and same-process D3D11 shared textures in Neptune — enabling YouTube videos, YouTube livestreams, Twitch streams, RTSP, and MPEG-TS playback inside VRChat and other games.
- **Direct-to-Display & Native macOS Full Screen Support** (Linux engine): Titled, resizable game windows (such as VRChat) can enter and exit native macOS Full Screen Spaces via the green traffic-light button, **`⌃⌘F`**, or **Window → Enter Full Screen**. In Full Screen, `wsd` promotes the swapchain directly onto the window's sole root `CAMetalLayer` snapped to exact native Retina backing pixels (`Direct` in Metal Performance HUD — bypassing WindowServer compositing for minimal latency, including with MetalFX Spatial + 2× Frame Generation active).
- **Memory & Stability Fixes** (via the companion [SpecialOperations/voile-lkd](https://github.com/SpecialOperations/voile-lkd), [SpecialOperations/neptune](https://github.com/SpecialOperations/neptune), and [SpecialOperations/voile-wine](https://github.com/SpecialOperations/voile-wine) forks):
  - **Bounded memory across world hops & long sessions**: Replaced Neptune's bump-only SHM allocator with a coalescing free-list slab allocator and steady-state upload ring shrinking, switched FEX to a single demand-paged 512 MiB `MAP_JIT` code buffer with immediate stale-buffer migration and dead-thread reaping, and wired Linux `MADV_FREE` in LKD to macOS `madvise(MADV_FREE)`.
  - Higher GPU resource upload limit (512 MiB) so large worlds and assets load reliably without device-removed crashes.
  - Fixes for intermittent emulation crashes and deadlocks during heavy scene loads, garbage-collection thread suspension, and rapid ptrace attach/detach churn.
  - Improved Dock icon handling so background helper tools don't overwrite the running game's icon.
- **Native Bidirectional Clipboard Sync** (Linux engine): Seamlessly copy and paste between macOS and Windows games (including in-game paste buttons and `Cmd+C/V/X/A`) via native clipboard synchronization between `wsd` and `wineobelisk.drv`.
- **Custom Games & Artwork Cropper** ([Zagrios/Obelisk#76](https://github.com/Zagrios/Obelisk/pull/76) by [@thatonemacosdev](https://github.com/thatonemacosdev)): Dedicated **Custom** library section for standalone Windows `.exe` binaries, native Linux ELF executables/scripts, and macOS `.app` bundles with automatic engine/graphics detection and an interactive cover/banner artwork cropper.
- **Apple Signed & Notarized + Automatic Runtime Overlay & Sparkle Auto-Updates**: Signed with an Apple Developer ID certificate and notarized for macOS Gatekeeper (no `xattr` workaround needed, and macOS Keychain remembers your saved storefront logins across updates). Automatically downloads, verifies, and applies the Obelisk FX Linux-engine overlay (runtime binaries, Neptune DLLs, Proton-RTSP media stack, and GStreamer plugins) with zero terminal commands, plus in-app **Check for Updates…** via Sparkle.
- **Wine Mono 10.4.1 on Linux Engines & Steam `"config"` Launcher Support**: Automatically shares Voile's bundled Wine Mono into `Wine (Linux)`, `Proton Experimental`, and `Proton-GE` prefixes so `.NET` game launchers work out of the box, and supports Steam titles whose only Windows launch entry is tagged `"type": "config"` (such as *Danganronpa 1 & 2*).
- **Optional Proton-GE & Proton Experimental Engines (Opt-In)** (Linux engine): Independent opt-in toggles under **Settings → Games** (off by default, with live disk-usage readouts and **Offload** buttons to reclaim disk space anytime). When enabled, unlocks **Proton-GE** (`GE-Proton11-14` with Wine-Staging 11.0, GE game patches, and native FFmpeg `winedmo`) and/or **Proton Experimental** (Valve's `experimental_11.0` Wine tree) in Storefront Launch Settings and Custom Games — each built with WoW64, `wineobelisk.drv`, `wineobeliskaudio.drv`, `nptunix`, and `winebus.sys`, stored in isolated `-proton-ge` / `-proton-experimental` prefixes.
- **VRChat-Ready Desktop Defaults:** First-time VRChat desktop launches automatically default to **Low Input Delay**, **50% render resolution**, **MetalFX Spatial**, and **MetalFX Frame Generation** for smooth out-of-the-box performance and responsiveness.
- **Unity VRChat SDK Avatar & World Build & Test on macOS:** Develop and test VRChat avatars and worlds natively in macOS Unity (`2022.3.22f1` with Windows Build Support) directly against your Obelisk FX VRChat installation:
  - **Avatar Build & Test:** Automatically bridges `~/Library/Application Support/VRChat/VRChat/{Avatars,Worlds}` into the active VRChat Wine prefix (Voile's Linux Engine) so compiled `.vrca` test avatars immediately appear in VRChat under **Avatars → Other → Test Avatars**.
  - **One-Click World Build & Test:** Installs an automatic macOS Unity client shim (`VRChat.exe`), configures Unity's `VRC_installedClientPath`, registers `obelisk://` and `vrchat://` URL handlers, stages `.vrcw` bundles into the prefix, and rewrites macOS `file:///` paths to `C:` prefix URIs so clicking **Build & Test Your World** in Unity launches VRChat directly into your local test world with SDK/Udon debug logging enabled.




## Contents

- [What is Obelisk?](#what-is-obelisk)
- [Requirements](#requirements)
- [Installation](#installation)
- [Getting started](#getting-started)
- [Features](#features)
  - [PCVR Streaming](#pcvr-streaming)
  - [Steam Workshop](#steam-workshop)
- [Store support](#store-support)
- [Custom games (Windows, Linux & Mac)](#custom-games-windows-linux--mac)
- [Windows games](#windows-games)
- [Performance](#performance)
- [How games run](#how-games-run)
- [Privacy](#privacy)
- [Known limitations](#known-limitations)
- [FAQ](#faq)
- [Support](#support)
- [Credits](#credits)
- [Contributing](#contributing)
- [License](#license)

## What is Obelisk?

Obelisk is a free game launcher for Macs with Apple silicon. Sign in with your Steam, Epic Games, GOG and Xbox accounts, and every game you own shows up in one library, ready to download and play.

Windows games play too. Obelisk sets everything up for you: no bottles to create, no Wine to configure, no launcher to install. Click **Download**, then **Play**.

- **One library.** Every store in one place, with search across all of them, your recently played games and what is installed on this Mac.
- **No other launcher needed.** Steam, the Epic Games Launcher, GOG Galaxy and the Xbox app do not need to be installed. Obelisk downloads, updates and launches games itself.
- **Windows games without setup.** Windows versions run through [Voile](https://github.com/Zagrios/voile), Obelisk's Windows runtime, which Obelisk installs and keeps up to date on its own.
- **Know how a game runs before you play.** A game's page shows the frame rate other players measured on a Mac with your chip.
- **Your saves follow you.** Steam and Epic Cloud saves sync before you play and after you quit.
- **Your friends are here.** See who is online and what they play, chat with Steam friends, and invite them or join their games.
- **Made for the Mac.** A native macOS app, made with SwiftUI.

## Requirements

- A Mac with Apple silicon (M1 or later). Intel Macs are not supported.
- macOS Tahoe 26.4 or later. (Frame generation requires macOS Golden Gate 27+)
- Rosetta, for Windows games. If it is missing, Obelisk asks macOS to install it the first time a game needs it.
- Disk space for your games. The first Windows game also downloads [Voile](https://github.com/Zagrios/voile), a few hundred MB, once.

## Installation (Obelisk FX)

1. Download the latest Obelisk FX `.dmg` from the [latest fork release](https://github.com/SpecialOperations/Obelisk/releases/latest).
2. Open the disk image and drag **Obelisk FX** (`Obelisk.app`) onto **Applications**.
3. Launch **Obelisk FX** directly (releases `0.6.4.8` and later are Apple Developer ID signed and notarized — no `xattr` command needed) and start any Windows game. Obelisk FX automatically downloads the base Voile runtime and automatically fetches, verifies, and applies the **Obelisk FX** Linux-engine runtime overlay (MetalFX, Frame Generation, Voice Isolation, clipboard sync, and in-game video playback) from [SpecialOperations/voile-lkd](https://github.com/SpecialOperations/voile-lkd/releases/latest) with no terminal scripts needed.
4. *(Optional)* In **Settings → Games**, opt in to **Proton-GE** or **Proton Experimental** if you want additional Linux-engine Proton runtimes (each can be offloaded at any time to reclaim disk space).
5. In any Linux-engine game's **Launch Settings**, lower **Render resolution** (e.g. **50%**) and toggle **MetalFX Spatial**, **MetalFX Frame Generation**, and/or **Mic Voice Isolation** on.

> **Note:** Obelisk FX shares the `com.zagrios.obelisk` library folder so your installed games, prefixes, and Keychain sessions carry over seamlessly. To revert the Voile runtime to stock at any time, run `rm -rf "$HOME/Library/Application Support/com.zagrios.obelisk/Voile/current"`. (Manual terminal install is still available if desired via [SpecialOperations/voile-lkd](https://github.com/SpecialOperations/voile-lkd/releases/latest).)

**Upstream installation:** If you want the upstream release without these fork changes, download it from [Zagrios/Obelisk](https://github.com/Zagrios/Obelisk/releases/latest).

## Getting started

<img src="https://github.com/user-attachments/assets/432d27ea-de67-4132-bf00-a3d2810847d8" />

1. Open Obelisk. The **Home** page offers to sign in to each store.
2. Sign in to the stores you use:
   - **Steam:** scan the QR code with the Steam mobile app, or enter your account name and password, then confirm with Steam Guard.
   - **Epic Games** and **GOG:** a window shows the store's own sign-in page. Sign in there, and Obelisk takes over once you are done.
   - **Xbox:** a window shows Microsoft's own sign-in page. The first sign-in adds this Mac to the devices of your Microsoft account, as a Windows PC is added: Microsoft issues a game's licence to a device. You can remove it at any time on [account.microsoft.com/devices](https://account.microsoft.com/devices).
3. Keep **Remember me** on to stay signed in. Obelisk stores the session in your macOS Keychain, never your password.
4. Open a game and choose **Download**. Once it is installed, choose **Play**.

## Features

### Library

<img src="https://github.com/user-attachments/assets/ce35c3c8-c9de-4fb3-ae14-8b4431ba06af" />

- **Home** shows your last game, your recently played games and the games installed on this Mac, and searches all your libraries at once.
- Each store has its own library with cover art, sorted by last played, name or playtime, and filtered to installed games, games compatible with macOS or games you have already played.
- A game's page shows your playtime, when you last played, its size, its achievements, its news on Steam and its details on Epic Games, GOG and Xbox.
- It also shows the game's **Expected FPS** on your Mac: see [How games run](#how-games-run).

### Downloads and updates

- **Download** picks the Mac version of a game when there is one, otherwise the Windows version.
- Downloads wait in one queue, whatever their store, and run one at a time. The **downloads** button above Settings in the sidebar shows the download speed and lets you pause, resume, reorder or remove each download.
- An interrupted download resumes where it stopped, even after quitting Obelisk.
- To keep downloads from using your whole connection, limit their speed with **Download settings** in **Settings → Games**. The limit applies at once, whatever the store. The same row chooses whether speeds read in bytes or in megabits per second.
- Games update automatically when a new version comes out. Updates wait while you play. To update only when you launch a game, turn off **Update games automatically** in **Settings → Games**.
- You can play an installed game while another one downloads.
- **Verify game files**, in the gear menu next to the **Play** button, repairs missing or damaged files. **Uninstall** is in the same menu.

<img src="assets/readme/downloads.jpg">

### PCVR Streaming

Run PC VR games on your Apple silicon Mac and stream them to **Meta Quest** over USB-C or Wi-Fi. For **Apple Vision Pro** and other ALVR-compatible headsets, enable **ALVR Bridge** under **VR → Advanced**.

Open **VR** in the sidebar to set up your headset. In a game's **Launch Settings**, set **Virtual Reality** to **Auto** or choose **OpenXR**, **OpenVR (OpenComposite)**, or **SteamVR (Valve)** via `driver_vrmin`. PCVR works with Rosetta Wine and Voile's Linux engine (`voile-lkd`). The Linux engine runs VRChat with the official Linux Easy Anti-Cheat runtime without a virtual machine.

The Quest streaming system builds on [VRmin by thevermin](https://github.com/thevermin/VRmin) (GNU GPL v3.0). We've substantially modified both the [Mac renderer](vr-runtime/renderer/main.swift) and the [Quest companion](https://github.com/SpecialOperations/VRmin). They work together to adjust bitrate as network conditions change, recover lost packets, and keep headset controls in sync with Obelisk FX.

- **Low-Latency UDP+FEC+LTR Pipeline & Quest-Side SGSR Upscaling:** Embedded Apple Silicon Metal + VideoToolbox + MetalFX streaming renderer with zero-copy IOSurface frame handoff, single-pass GPU NV12 conversion, raw **UDP + Reed-Solomon FEC + Long-Term Reference (LTR)** transport over native USB-C CDC-NCM or Wi-Fi (with **Automatic Quest USB-C recovery**), Display Lock pacing, HEVC (up to 200 Mbps) and H.264 (up to 500 Mbps) encoding, SpaceWarp / Auto-Fill VR frame generation, live-toggleable **Upscale on Headset (Snapdragon SGSR)** in **VR → Advanced**, and an option to **hide the Mac desktop game window** during PCVR for extra FPS.
- **XSOverlay-inspired desktop overlay, wristwatch & notifications** — Pull up your Mac desktop and individual app windows right inside VR games without leaking clicks into the game. Double-tap **Y** (or choose **X**, **Left Menu**, or **No Button Shortcut**) to enter Layout Mode, spawn/pin/lock/resize/curve windows across 3 saved layouts (with per-window **15/30/60 FPS** and virtual display pause/resume), glance at the inner-wrist **Wristwatch** (clock, battery, live FPS, mic mute, media controls, **Hide all / Restore**, and Quick Settings gear), type with the virtual keyboard, stream **Mac Desktop Audio in VR** (`Mac Only`, `Mix into Quest` with macOS volume-key support, or `Quest & Mac Speakers`), and receive floating **XSOverlay-compatible UDP notifications (`127.0.0.1:42069`)** from VRCX, Discord relays, and VRChat tools.
- **Built-In VR Gameplay Recording:** Record hardware-accelerated MP4 (H.264 / HEVC) gameplay clips directly to any folder on your Mac — controlled either from **VR → Recording** or right inside Obelisk VR's in-game **Quick Settings** menu. Supports resolution, FPS, bitrate, camera view (16:9 eye crop, full eye, or 3D SBS), game audio + optional Quest mic mixing, and an optional live **Performance HUD Overlay**.
- **ALVR Bridge (Apple Vision Pro & ALVR Headsets):** Enable **ALVR Bridge** under **VR → Advanced** (`_alvr._tcp` Bonjour discovery) to connect **Apple Vision Pro** (using the official App Store ALVR client, including full **Vision Pro eye & face tracking → VRCFT OSC**) or other ALVR-compatible headsets directly to Obelisk FX for PCVR.
- **Automatic Quest Headset Microphone (`ObeliskVRMic.driver`):** Bundles a signed CoreAudio HAL virtual microphone driver (`Obelisk VR Mic`, installed in 1 click or during the VR setup wizard) that automatically routes your Meta Quest microphone into VR games when streaming in VR (with Quest Pro `AUDIO_INPUT_FLAG_NONE` coexistence for Horizon OS) and restores your Mac microphone when you exit VR or enter 2D Desktop View.
- **Playspace Drag & Accurate Floor Tracking:** Choose **Left Grip + X** or **Right Grip + A** to drag your playspace without clicking a thumbstick (hold Grip first, hold the face button and move your hand; keep Grip held and double-tap the button to reset), or use **Left Stick (L3)** / **Right Stick (R3)** clicks. Supports real Quest Guardian floor height and Meta recenter for native VRChat Standing and Seated Play.
- **1:1 Live Bidirectional VR Settings Sync:** Streaming quality, codec, bitrate, transport, audio routing, headset mic, recording, frame generation, performance HUD, floor/play height, Playspace Drag, and Desktop Overlay / Wristwatch settings sync live between Obelisk FX and Obelisk VR. See [Obelisk VR's controller guide](https://github.com/SpecialOperations/VRmin#desktop-overlays-and-playspace-drag) for full shortcuts and mouse controls.
- **Native 26-Joint Skeletal Hand Tracking (`XR_EXT_hand_tracking`):** Streams all 26 hand joints directly from Meta Quest into VRChat (via `XR_EXT_hand_tracking` → OpenComposite's 31-bone skeleton) with per-hand controller arbitration — set down your controllers and your bare hands take over seamlessly.
- **Eye, Face & Expanded Tongue Tracking (`VRCFaceTracking` OSC):** Native Meta Quest Pro (70 expressions) and Apple Vision Pro (via ALVR) eye and face tracking forwarded directly to VRChat OSC using VRCFaceTracking v5 Unified Expressions, plus an optional one-click **Expanded Tongue Tracking** add-on (with Install/Offload and an interactive 6-step 2D calibration wizard with live radar) for rooted Quest Pro headsets.
- **SlimeVR Full-Body Tracking Pose Feeder (VMC):** Streams Quest headset and controller 6DoF poses directly into SlimeVR Server's built-in VMC receiver (UDP `39540`) with `SO_REUSEPORT` OSC coexistence so SlimeVR Full-Body Tracking works natively in VRChat on macOS without a Windows SteamVR feeder.
- **Built-In Obelisk VR Companion Updater & Setup Wizard:** Automatically detects the Obelisk VR version on your Meta Quest over **USB**, **Wireless ADB**, or directly over **Wi-Fi** during an active VR session, offers non-intrusive updates with expandable Markdown **What's New** release notes, walks first-time users through a guided install wizard (including 1-click Google Android Platform Tools and `ObeliskVRMic.driver` setup), and provides **Update Obelisk VR automatically** plus opt-in **Silent Wi-Fi installs on rooted headsets** toggles in **Settings → Updates**.

### Steam Workshop

Open a supported Steam game's page and select **Workshop** to see your existing subscriptions, search for mods, and manage subscriptions. Obelisk FX downloads new items and syncs updates before you launch the game. There’s no need to install the Windows Steam client or copy mod files by hand.

**Half-Life: Alyx in VR** — [@0xdeadbad reported](https://github.com/SpecialOperations/Obelisk/issues/4#issuecomment-7788811315) that their Steam subscriptions appeared in the **Workshop** tab and their add-ons showed up under **Addons** in the game's main menu. They played a full session of *Survival Waves* without issues. Other add-ons may vary in compatibility.

### Cloud saves

- Steam and Epic Games Cloud saves sync before a game starts and after it quits.
- If your saves on this Mac and in the Cloud differ, Obelisk asks which version to keep. It never overwrites one side silently.
- A game's page shows when its saves last synced, with **Sync now** when something is waiting to be sent.

### Friends, chat and invitations

- The account menu of Steam and Epic Games opens your friends list: who is online, away or playing, and which game.
- Steam friends can chat with you in Obelisk, and you can invite them to the game you are playing.
- When a Steam friend invites you, Obelisk shows a notification. Choose **Join Game** to start the game and join them. You can also right-click a friend who is playing to join their game.
- While Obelisk is open, your Steam friends see you as online.

### In-game overlay

Press **Shift+Tab** during a game to open the overlay without leaving it; Settings lets you pick other keys. It shows your friends, the game's achievements, its store page and the invitations you received. Steam games can also ask you there to authorize an in-game purchase.

<img src="https://github.com/user-attachments/assets/77b7c3f4-f817-4640-be39-c06bd8f6d4c0" />


### Controllers

Gamepads work in Windows games, which see them as Xbox controllers. Mac games use macOS's own controller support.

Some controllers, such as the Steam Controller, get full support once Obelisk is allowed in **System Settings → Privacy & Security → Input Monitoring**.

### Custom games (Windows, Linux & Mac)

Add standalone Windows, Linux or Mac games, emulators, fan games, DRM-free releases, itch.io downloads, or native Linux binaries (such as BeamNG Linux builds) directly into Obelisk:

- **Manual executable management:** Browse for any Windows `.exe` or native Linux executable / script (`x86_64` ELF, shell scripts) to add and launch directly from your library.
- **Mac apps:** Add a native Mac app (`.app`), such as a game's Mac port, optionally with a file for it to open, such as an emulator's game. macOS opens it as a double-click or Finder's **Open With** would, with its launch arguments, and it needs no Wine. The app must run natively on Apple silicon.
- **Automatic engine & graphics detection:** Automatically detects Linux ELF binaries to launch with the Voile Linux engine (`voile-lkd` via FEX), or Windows binaries with CrossOver Wine / GPTK 4 and auto-configured DXMT or D3DMetal.
- **Custom artwork & interactive crop:** Assign custom cover and banner artwork with a built-in cropping modal (`2:3 Cover` and `1:1 Square` presets, free mouse scroll wheel and pinch zoom, and 90° rotation).
- **Runtime & graphics configuration:** Choose between CrossOver Wine / Apple GPTK 4 and the Voile Linux engine, select D3DMetal or DXMT, and configure Ray Tracing, Metal HUD, and render scaling.
- **Process tracking:** Playtime accumulation and clean process management directly from the library card. A Mac app plays until every process it started has quit, such as the game its launcher starts.

## Store support

|                           | Steam | Epic Games | GOG | Xbox | Custom |
| ------------------------- | :---: | :--------: | :-: | :--: | :----: |
| Mac games                 |  ✅   |     ✅     | ✅  | (none exist) |   ✅   |
| Windows games             |  ✅   |     ✅     | ✅  | ✅ (see [Known limitations](#known-limitations)) |   ✅   |
| Linux executables         |  ❌   |     ❌     | ❌  |  ❌  |   ✅   |
| PC Game Pass              |       |            |     |  ✅  |        |
| Steam Workshop            |  ✅   |            |     |      |        |
| Automatic updates         |  ✅   |     ✅     | ✅  |  ✅  |   ❌   |
| Cloud saves               |  ✅   |     ✅     | ❌  |  ❌  |   ❌   |
| Achievements              |  ✅   |     ✅     | ✅  |  ❌  |   ❌   |
| Friends list              |  ✅   |     ✅     | ❌  |  ❌  |   ❌   |
| Chat and invitations      |  ✅   |     ❌ (in game)     | ❌ (in game)  |  ❌  |   ❌   |
| In-game overlay           |  ✅   |     ✅     | ✅  |  ✅  |   ✅   |

Support for more stores is planned in the near future.

## Windows games

When a game has no Mac version, Obelisk installs its Windows version and runs it through [Voile](https://github.com/Zagrios/voile), a Windows runtime built on Wine, the same kind of technology as CrossOver and Steam's Proton. You do not need to do anything:

- Obelisk downloads [Voile](https://github.com/Zagrios/voile) with your first Windows game and keeps it up to date.
- Each Windows game gets its own Windows environment. Uninstalling the game deletes it, after its Cloud saves are safe.
- The software a game needs, such as DirectX or Visual C++, installs by itself before its first launch.
- Direct3D 10, 11 and 12 games draw with Metal: 64-bit games through Apple's D3DMetal, 32-bit games through DXMT.
- Open **Launch Settings** on a Windows game's page to add command-line arguments, choose an engine, and select D3DMetal or DXMT. On D3DMetal, ray tracing can be turned off for a game that renders wrongly with it. Metal's performance HUD can show the frame rate over the game. On the Linux engine, a game can render at any share of the Retina screen's pixels, from 1 % to Native: fewer pixels, more FPS, and macOS scales the picture up. On Rosetta with D3DMetal, compatible games can use **DLSS-to-MetalFX translation**. A **Frame rate limit** saves battery and heat, **Low input delay** queues one frame instead of up to three (Rosetta's DXMT and the Linux engine), and **Scroll speed** sets how far the wheel scrolls. On Rosetta's Wine, **OpenGL (compatibility)** starts DirectX 10 and 11 games neither backend runs, **Classic resolutions** such as 800×600 suit older games, DXMT can upscale through **MetalFX**, and each game starts from its own app bundle so macOS's **Game Mode** applies.


**Anti-cheat:** We already run games whose anti-cheat supports Linux, such as **Rocket League** and **ELDEN RING**, and more are coming. We are currently working on BattlEye support, and still studying how to run games whose anti-cheat only supports Windows, such as Easy Anti-Cheat on Windows, or works at a lower level of the system. We never modify or bypass an anti-cheat, so every game runs fully legitimately.

We cannot test every game that exists. If a game does not work well, or does not work at all, please [open an issue](#support).

## Performance

Performance and compatibility are our priority. If a tool slows a game down or keeps it from running, we change it. If no tool does the job, we write our own, down to the layers that draw the game. All of it is open source.

We wrote these from scratch:

- [Voile](https://github.com/Zagrios/voile), the Windows runtime Obelisk installs. It builds every piece below from pinned sources and ships them in one release.
- [voile-lkd](https://github.com/Zagrios/voile-lkd), the Linux engine behind games whose anti-cheat supports Linux, such as Rocket League and ELDEN RING. It runs x86-64 Linux programs as native macOS processes, with no virtual machine:
  - LKD implements about 375 Linux system calls on top of macOS.
  - fexdarwin runs the game's x86-64 code, translated to arm64 by FEX.
  - wsd opens the game's windows and shows its frames with Metal, without copying them.
  - obelisk-input serves your gamepads to both of Voile's engines.

We forked and changed these:

- [voile-wine](https://github.com/Zagrios/voile-wine), CrossOver's open-source Wine with fixes from Proton's Wine and our own, for Steam, gamepads, fullscreen windows and audio. It also holds the drivers that connect Wine to the Linux engine.
- [FEX](https://github.com/Zagrios/FEX), FEX-Emu's x86-64 translator, ported to run inside a macOS process.
- [DXMT](https://github.com/Zagrios/dxmt), 3Shain's Direct3D 10 and 11 on Metal. Our fork adds the native backend of UTM's fork and a fix of our own, so the Linux engine can render with it.
- [Neptune](https://github.com/Zagrios/neptune), UTM's Direct3D 11 and 12 driver for virtual machines, adapted to run in Wine on voile-lkd. It hands each Direct3D call to a render server on macOS, which draws it with DXMT or D3DMetal.

If a game runs worse in Obelisk than in another app on the same Mac, [tell us](#support). We treat that as a bug.

## How games run

When a game closes, Obelisk sends its frame rate, how it ended and your Mac's chip to [getobelisk.app](https://getobelisk.app) (see [Privacy](#privacy)). Put together, players' sessions show how each game runs on each Apple chip.

- **In Obelisk**, a game's page shows **Expected FPS**: the median frame rate of the sessions players played on your Mac's chip. When nobody has played the game on your chip yet, it shows the numbers of the nearest weaker chip, and names that chip. Hover over it to see how many sessions it comes from. Click it to open the game on getobelisk.app.
- **On [getobelisk.app](https://getobelisk.app)**, one table lists every game players ran, the most played first. It has a column per chip, from the M1 to the newest. Each cell shows the median frame rate, and its 1% low on hover: the rate the slowest 1% of frames stay under. The last columns show how often the game crashed and when it was last played.
- A session counts toward the frame rate once it lasts a minute. Shorter ones are mostly loading screens and menus, so they only count toward crashes. A crash is a game that ends on an error by itself, never one you stopped from Obelisk.
- Players use different settings and resolutions, so read these numbers as an order of magnitude.

## Privacy

Obelisk has no account of its own and does not track what you do in it. It talks to Steam, Epic Games, GOG and Microsoft to sign you in and get your games, to getobelisk.app for [how games run](#how-games-run) and for the bug reports you send, and to GitHub to look for a new version of Obelisk.

- **What Obelisk sends.** When a game closes, one report goes to getobelisk.app:
  - the game: its store, its ID in that store and its name,
  - how it ran: how long, how many frames it showed, the median frame rate, the 1% low and the hitches (frames shown more than 100 ms after the previous one),
  - how it ended: its exit code or signal, and whether you stopped it from Obelisk,
  - the Mac: its chip, GPU cores, model, memory and macOS version,
  - the versions of Obelisk and [Voile](https://github.com/Zagrios/voile) it ran with.
- **What it never sends.** Nothing in a report names you or ties two reports together: no account, no store ID of yours, no device ID. The site's database keeps each report and the time it arrived, not your IP address.
- **Off by default in Obelisk FX.** **Share game performance** in **Settings → Games** is off by default in Obelisk FX so MetalFX/Frame Generation sessions do not skew upstream benchmarks. You can opt in if you want to contribute, and Expected FPS still displays either way.
- **Bug reports.** In Obelisk FX, **SOS** on a game's page and **I found a bug** in **Settings → Help** open a pre-filled GitHub issue form directly on [SpecialOperations/Obelisk](https://github.com/SpecialOperations/Obelisk/issues) — nothing is uploaded to upstream `getobelisk.app` or upstream Discord. Game bug reports enable **Attach Steam logs** by default, and you can click **Show in Finder** to inspect logs before submitting.

## Known limitations

- PCVR streaming (OpenXR, OpenComposite, and SteamVR via `driver_vrmin`) targets **Meta Quest** headsets via [Obelisk VR](https://github.com/SpecialOperations/VRmin) and **Apple Vision Pro / ALVR-compatible headsets** via Obelisk FX's built-in **ALVR Bridge**; DisplayPort tethered PCVR HMDs (e.g., Valve Index, Bigscreen Beyond) are not supported.
- Adding custom Windows and Linux games (`.exe` or ELF binaries) and Mac apps (`.app`) is supported via the **Custom** section.
- Steam beta branches are not available yet.
- GOG: Cloud saves, friends and GOG Galaxy's online features are not available yet. Games only offered in GOG's older download format cannot be installed yet.
- Xbox: this store is new, and many of its games do not start yet. Voile's Xbox runtime answers only part of what a game may ask of Xbox, so a game may stop at its first screen. Only the games the Microsoft Store packages for PC in its MSIXVC format appear: older Microsoft Store games, games in the newer MSIXVC2 format, and games that start through their publisher's own launcher, such as EA's or Ubisoft's, cannot be installed yet. Cloud saves, playtime, achievements in Obelisk and friends are not available yet. An edition that bundles games, such as a game with its expansions, appears as the games it bundles. With PC Game Pass or Game Pass Ultimate, the library lists every PC Game Pass game Obelisk can install; another subscription's games are those your account already claimed. A game you hold through a subscription plays for as long as the subscription includes it.
- Games whose anti-cheat does not accept Wine or Linux do not run yet (see [Windows games](#windows-games)).

## FAQ

<details>
<summary><b>Do I need Steam, the Epic Games Launcher, GOG Galaxy or the Xbox app installed?</b></summary>
<br>
No. Obelisk talks to the stores directly. It downloads, updates and launches games without them.
</details>

<details>
<summary><b>Is my password safe?</b></summary>
<br>
Obelisk never saves your password. Your Steam password goes to Steam to sign in and is then forgotten. Epic Games, GOG and Microsoft passwords are typed on their own websites, which Obelisk never reads. With <b>Remember me</b> on, only the session is kept, in your macOS Keychain.
</details>

<details>
<summary><b>Where are my games installed?</b></summary>
<br>
In <code>~/Library/Application Support/com.zagrios.obelisk/Games</code> unless you chose another folder, such as one on an external disk, in <b>Settings → Storage → Games folder</b>. Its <b>Show in Finder</b> button opens the folder.
</details>

<details>
<summary><b>Can I play while something downloads?</b></summary>
<br>
Yes. Any installed game launches while others download. Automatic updates pause while you play and resume afterwards.
</details>

<details>
<summary><b>What happens if I quit Obelisk while playing?</b></summary>
<br>
Closing Obelisk's window keeps the game running, and Obelisk stays in the menu bar. Quitting Obelisk stops the game, after syncing its Cloud saves.
</details>

<details>
<summary><b>Will a game run well on my Mac?</b></summary>
<br>
Look at its <b>Expected FPS</b> on its page in Obelisk, or find it in the table on <a href="https://getobelisk.app">getobelisk.app</a>. If nobody has played it yet, play it once: your session fills in the table for the next players.
</details>

<details>
<summary><b>Does Obelisk collect data about me?</b></summary>
<br>
Not about you. When a game closes, Obelisk sends how the game ran and which Mac it ran on, with nothing that identifies you, and you can turn that off. See <a href="#privacy">Privacy</a>.
</details>

<details>
<summary><b>Is Obelisk free?</b></summary>
<br>
Yes. Obelisk is free, and you only play games you own.
</details>

<details>
<summary><b>How do I remove Obelisk completely?</b></summary>
<br>
Deleting the app alone leaves your games and settings on the Mac. To remove everything:

1. Quit Obelisk and move it from Applications to the Trash.
2. In Finder, choose **Go → Go to Folder…**, enter `~/Library`, and delete:
   - `Application Support/com.zagrios.obelisk`: your games, their Windows environments and [Voile](https://github.com/Zagrios/voile),
   - `Caches/com.zagrios.obelisk`, `HTTPStorages/com.zagrios.obelisk` and `WebKit/com.zagrios.obelisk`,
   - `Preferences/com.zagrios.obelisk.plist`,
   - `Logs/Obelisk`.
3. In the Keychain Access app, delete the items named `com.zagrios.obelisk.steam`, `com.zagrios.obelisk.epic`, `com.zagrios.obelisk.gog` and `com.zagrios.obelisk.xbox`.
</details>

## Support

Found a bug or a game that does not work in **Obelisk FX**? Please report it on **this fork's GitHub repository** (not upstream Obelisk or upstream Discord):

- From inside Obelisk FX: press **SOS** on the game's page, or **I found a bug** in **Settings → Help**. It pre-fills a GitHub bug report on [SpecialOperations/Obelisk](https://github.com/SpecialOperations/Obelisk/issues/new?template=bug_report.yml) and lets you open your log folder in Finder to attach logs.
- Or [open an issue directly](https://github.com/SpecialOperations/Obelisk/issues/new?template=bug_report.yml).
- Have an idea? [Request a feature](https://github.com/SpecialOperations/Obelisk/issues/new?template=feature_request.yml), or press **Request a feature** in **Settings → Help**.

Logs help a lot. They are in `~/Library/Logs/Obelisk` (Finder: **Go → Go to Folder…**). Attach the ones of the game you tried, after checking they show nothing you want to keep private.

Enjoying Obelisk FX? Star [SpecialOperations/Obelisk](https://github.com/SpecialOperations/Obelisk) and the upstream [Zagrios/Obelisk](https://github.com/Zagrios/Obelisk) repository!

## Credits

Obelisk FX is a community fork maintained by [SpecialOperations](https://github.com/SpecialOperations), based on [Obelisk](https://github.com/Zagrios/Obelisk) by [Zagrios](https://github.com/Zagrios), with custom games support contributed by [thatonemacosdev](https://github.com/thatonemacosdev).

It builds on the work of many open-source projects, without which Windows games could not run on a Mac:

- [Wine](https://www.winehq.org) and [CrossOver](https://www.codeweavers.com/crossover)'s open-source Wine by CodeWeavers, the base of [voile-wine](https://github.com/Zagrios/voile-wine).
- [Proton](https://github.com/ValveSoftware/Proton) by Valve and [GE-Proton](https://github.com/GloriousEggroll/proton-ge-custom) by GloriousEggroll, powering Proton compatibility and Steam bridge support.
- Apple's [Game Porting Toolkit](https://developer.apple.com/games/game-porting-toolkit/) and its D3DMetal, and [DXMT](https://github.com/3Shain/dxmt), which draw Direct3D with Metal.
- [FEX](https://github.com/FEX-Emu/FEX), and [UTM](https://github.com/utmapp/UTM)'s Neptune and virglrenderer, which power parts of the Linux engine.
- [VRmin](https://github.com/thevermin/vrmin) by [thevermin](https://github.com/thevermin) (GNU GPL v3.0), which Obelisk FX's Meta Quest PCVR streaming runtime and companion app ([SpecialOperations/VRmin](https://github.com/SpecialOperations/VRmin)) are based on.
- [ALVR](https://github.com/alvr-org/ALVR), whose open streaming protocol enables Apple Vision Pro and ALVR headset support via Obelisk FX's built-in ALVR Bridge.
- [VRCFaceTracking](https://github.com/benaclejames/VRCFaceTracking) for the Unified Expressions OSC parameter specification, and [SpookySkeletons/proton-rtsp](https://github.com/SpookySkeletons/proton-rtsp) for Media Foundation / GStreamer video playback patches.
- [SDL](https://github.com/libsdl-org/SDL), for gamepads, and [Wine Mono](https://gitlab.winehq.org/mono/wine-mono), for .NET games.
- [Xodus](https://github.com/xodus-gaming/xodus), which signs you in to Xbox, asks your games' licences and reads their packages, and its Xbox runtime for Wine.

Obelisk is not affiliated with or endorsed by Valve, Epic Games, GOG, Microsoft or Apple. Steam, Epic Games, GOG, Xbox and the games shown are trademarks of their respective owners.

## Contributing

Want to build Obelisk from source or help with its development? Read the [contributing guide](CONTRIBUTING.md).

<div align="right">

[Back to top](#readme-top)

</div>
