# ObeliskHost (Unified arm64 Metal Host)

`ObeliskHost` is the native Apple Silicon (`arm64`) host foundation for Obelisk's unified native host architecture.

## Architectural Boundary

`fexdarwin-run` MUST remain 100% pure POSIX/Mach/IOKit/`libc++` (zero `libobjc`, `CoreFoundation`, `AppKit`, or `Metal`) so raw Darwin `fork()` inside `voile-lkd` (`lkd_fork_host`) remains crash-safe across Wine `CreateProcess` and Easy Anti-Cheat child processes.

All native Apple graphics, display, and audio responsibilities consolidate into one `arm64` `ObeliskHost` process:

- **Unified Metal Pipeline (`ObeliskMetalHost`)**: Single shared `MTLDevice`, `MTLCommandQueue`, and `MTLSharedEvent` with optional `MTLFXSpatialScaler` and `MTLFXFrameInterpolator` presenting directly to `CAMetalLayer` (`maximumDrawableCount = 2`, immediate commit/present when idle, display-link coalesced pending surface when busy).
- **Zero-Copy Surface Import (`ObeliskImportedSurface`)**: Accepts DXMT's tiled `MTLStorageModePrivate` backbuffer textures directly in-process (bypassing `CopyResource` to linear POSIX SHM and cross-process fence polling), plus tiled `IOSurfaceRef` / Mach port zero-copy import (`newTextureWithDescriptor:iosurface:plane:0`).
- **Lazy FrameGen History + `alreadyAtRefresh` Blit-Skip**: Evaluates `alreadyAtRefresh` before allocating or blitting `fgHistory`. At steady display refresh rate (e.g., 60 fps on a 60 Hz panel), `fgHistory` is never allocated and zero `MTLBlitCommandEncoder` copies occur. It is lazily allocated only after sustained frame drops (`frameGenDropHysteresis`) and reclaimed on sustained recovery (`frameGenRecoveryHysteresis`).
- **Cached Screen Metrics (`ObeliskScreenCache`)**: Subscribes to `NSApplicationDidChangeScreenParametersNotification` and caches backing scale factor and refresh rate behind an `os_unfair_lock`, eliminating per-present `[NSScreen screens]` queries.
- **Split CoreAudio Queues + SPSC Ring (`ObeliskAudioRouter`, `ObeliskAudioRing`)**: Separates `g_audio_input_queue` (`QOS_CLASS_UTILITY`) from `g_audio_output_queue` (`QOS_CLASS_USER_INTERACTIVE`) so CoreAudio input stall/wedge never blocks playback, paired with a lock-free SPSC `int16_t` PCM ring buffer.

## Building & Self-Testing

Run the full verification suite from the repository root:

```sh
./scripts/test-obelisk-host.sh
```
