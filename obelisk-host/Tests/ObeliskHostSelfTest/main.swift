import AppKit
import CObeliskHost
import Dispatch
import Foundation
import IOSurface
import Metal
import ObeliskHost
import QuartzCore

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    if !condition() {
        fputs("FAIL line \(line): \(message)\n", stderr)
        exit(1)
    }
}

private func makeSharedTexture(device: MTLDevice, width: Int, height: Int) -> MTLTexture {
    let desc = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bgra8Unorm,
        width: width,
        height: height,
        mipmapped: false
    )
    desc.storageMode = .shared
    desc.usage = [.shaderRead, .renderTarget]
    guard let tex = device.makeTexture(descriptor: desc) else {
        fatalError("Failed to allocate shared texture")
    }
    return tex
}

private func testUnifiedQueueAndCAbi() {
    let host = UnifiedMetalHost()!
    expect(host.device.name == MTLCreateSystemDefaultDevice()?.name, "shared device matches system GPU")
    expect(host.commandQueue.device === host.device, "commandQueue shares host device")
    expect(host.sharedEvent.device == nil || host.sharedEvent.device?.registryID == host.device.registryID, "sharedEvent valid on host device")
    let s1 = host.nextSignalValue()
    let s2 = host.nextSignalValue()
    expect(s1 == 1 && s2 == 2, "monotonic signal values")
    host.shutdown()
    print("[PASS] Swift: unifiedQueueAndCAbi")
}

private func testAlreadyAtRefreshAndLazyFgHistory() {
    let host = UnifiedMetalHost()!
    host.configurePresenter(
        PresenterConfiguration(
            outputWidth: 320,
            outputHeight: 180,
            refreshRateHz: 60.0,
            enableSpatialScaling: false,
            enableFrameGen: true,
            directScanoutPreferred: true,
            frameGenDropHysteresis: 3,
            frameGenRecoveryHysteresis: 4,
            alreadyAtRefreshRatio: 1.05
        )
    )
    let src = host.createPrivateBackbuffer(width: 320, height: 180)!
    let dst = makeSharedTexture(device: host.device, width: 320, height: 180)

    for _ in 0..<6 {
        let out = host.present(src, to: dst, deltaTimeSeconds: 1.0 / 60.0)
        expect(out.succeeded && out.alreadyAtRefresh, "60fps frame skips fgHistory")
        expect(!out.allocatedFgHistory && !out.performedFgHistoryBlit, "zero fgHistory work at refresh")
        expect(host.fgHistoryTexture == nil, "fgHistory remains unallocated at 60fps")
    }

    // Drop below 60Hz for 3 frames -> lazy allocation + blit
    _ = host.present(src, to: dst, deltaTimeSeconds: 1.0 / 30.0)
    _ = host.present(src, to: dst, deltaTimeSeconds: 1.0 / 30.0)
    expect(host.fgHistoryTexture == nil, "hysteresis prevents premature alloc")
    let allocOutcome = host.present(src, to: dst, deltaTimeSeconds: 1.0 / 30.0)
    expect(allocOutcome.allocatedFgHistory && allocOutcome.performedFgHistoryBlit, "allocates after hysteresis")
    expect(host.fgHistoryTexture != nil, "fgHistory present after drop")

    // Recover at 60Hz -> reclaimed
    for _ in 0..<4 {
        _ = host.present(src, to: dst, deltaTimeSeconds: 1.0 / 60.0)
    }
    expect(host.fgHistoryTexture == nil, "fgHistory reclaimed after recovery")
    host.waitUntilIdle()
    host.shutdown()
    print("[PASS] Swift: alreadyAtRefreshAndLazyFgHistory")
}

private func testZeroCopyPrivateAndIOSurface() {
    let host = UnifiedMetalHost()!
    host.configurePresenter(
        PresenterConfiguration(
            outputWidth: 640,
            outputHeight: 360,
            refreshRateHz: 60.0,
            enableSpatialScaling: true,
            enableFrameGen: false
        )
    )
    let priv = host.createPrivateBackbuffer(width: 320, height: 180)!
    expect(priv.isZeroCopyPrivate, "private texture is zero-copy")

    let dst = makeSharedTexture(device: host.device, width: 640, height: 360)
    let scaleOut = host.present(priv, to: dst, deltaTimeSeconds: 1.0 / 60.0)
    expect(scaleOut.succeeded, "spatial present succeeds")
    if host.supportsSpatialScaler {
        expect(scaleOut.usedSpatialScaler && scaleOut.usedDirectMetalFXInput, "uses direct MetalFX input")
    }

    let props: [CFString: Any] = [
        kIOSurfaceWidth: 128,
        kIOSurfaceHeight: 128,
        kIOSurfaceBytesPerElement: 4,
        kIOSurfacePixelFormat: UInt32(0x42475241), // 'BGRA'
    ]
    let ioSurface = IOSurfaceCreate(props as CFDictionary)!
    let ioImported = host.importIOSurface(ioSurface)!
    expect(ioImported.width == 128 && ioImported.height == 128 && !ioImported.isZeroCopyPrivate, "IOSurface imported")

    host.waitUntilIdle()
    host.shutdown()
    print("[PASS] Swift: zeroCopyPrivateAndIOSurface")
}

private final class ScreenProbeState: @unchecked Sendable {
    private let lock = NSLock()
    private var scale = 2.0
    private var rate = 60.0

    func snapshot() -> (Double, Double) {
        lock.lock()
        defer { lock.unlock() }
        return (scale, rate)
    }

    func update(scale: Double, rate: Double) {
        lock.lock()
        self.scale = scale
        self.rate = rate
        lock.unlock()
    }
}

private func testScreenCacheAndSplitAudio() {
    let probe = ScreenProbeState()

    let cache = ScreenMetricsCache {
        let (s, r) = probe.snapshot()
        return ScreenMetrics(
            backingScaleFactor: s,
            refreshRateHz: r,
            pixelWidth: UInt32(1470.0 * s),
            pixelHeight: UInt32(956.0 * s),
            displayID: 9
        )
    }
    expect(cache.currentMetrics.generation == 1, "initial cache generation 1")
    for _ in 0..<250 {
        expect(cache.currentMetrics.screenQueryCount == 1, "hot path reads cache without querying NSScreen")
    }

    probe.update(scale: 1.0, rate: 120.0)
    NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
    expect(cache.currentMetrics.generation == 2, "notification invalidates cache")
    expect(cache.currentMetrics.refreshRateHz == 120.0, "updated refresh rate")

    let audio = AudioQueueRouter()
    let wedge = DispatchSemaphore(value: 0)
    let entered = DispatchSemaphore(value: 0)
    audio.inputQueue.async {
        entered.signal()
        wedge.wait()
    }
    entered.wait()

    let group = DispatchGroup()
    for _ in 0..<50 {
        group.enter()
        audio.outputQueue.async {
            group.leave()
        }
    }
    let result = group.wait(timeout: .now() + .milliseconds(500))
    expect(result == .success, "outputQueue stays unblocked while inputQueue wedges")
    wedge.signal()
    audio.inputQueue.sync {}

    let ring = AudioRingBuffer(capacityFrames: 8, channels: 1)!
    expect(ring.channels == 1 && ring.capacityFrames == 8, "ring stores channels and capacity")
    let wrote = ring.write([10, 20, 30, 40], frames: 4)
    expect(wrote == 4 && ring.availableFrames == 4, "ring write count")
    var out = [Int16](repeating: 0, count: 4)
    let read = ring.read(into: &out, maxFrames: 4)
    expect(read == 4 && out == [10, 20, 30, 40], "ring read contents")

    // C1: stereo ring clamps write/read to Swift buffer bounds
    let stereo = AudioRingBuffer(capacityFrames: 16, channels: 2)!
    expect(stereo.channels == 2 && stereo.capacityFrames == 16, "stereo ring metadata")
    let clampedWrote = stereo.write([1, 2, 3, 4], frames: 8) // only 2 stereo frames in array
    expect(clampedWrote == 2 && stereo.availableFrames == 2, "stereo write clamped to array size")
    var smallOut = [Int16](repeating: 0, count: 2) // room for 1 stereo frame
    let clampedRead = stereo.read(into: &smallOut, maxFrames: 8)
    expect(clampedRead == 1 && smallOut == [1, 2], "stereo read clamped to array size")
    let emptyWrote = stereo.write([9], frames: 1)
    expect(emptyWrote == 0, "sub-frame write returns 0")

    // H8 + H6: default PresenterConfiguration tracks ScreenMetricsCache without shutdown invalidate
    let defaultCfg = PresenterConfiguration()
    expect(defaultCfg.refreshRateHz == 0.0, "default refreshRateHz follows active screen cache")
    let hosted = UnifiedMetalHost(screenCache: cache)!
    let countBefore = cache.currentMetrics.screenQueryCount
    hosted.shutdown()
    expect(cache.currentMetrics.screenQueryCount == countBefore, "shutdown does not invalidate screenCache")
    print("[PASS] Swift: screenCacheAndSplitAudio")
}

private func testZeroLeakTeardown() {
    weak var weakHost: UnifiedMetalHost?
    weak var weakSurface: ImportedSurface?
    weak var weakCache: ScreenMetricsCache?
    weak var weakAudio: AudioQueueRouter?

    autoreleasepool {
        let host = UnifiedMetalHost()!
        let surface = host.createPrivateBackbuffer(width: 64, height: 64)!
        let layer = CAMetalLayer()
        layer.drawableSize = CGSize(width: 64, height: 64)
        host.attachMetalLayer(layer)
        _ = host.present(surface, to: layer, deltaTimeSeconds: 1.0 / 60.0)
        host.waitUntilIdle()
        host.shutdown()

        weakHost = host
        weakSurface = surface
        weakCache = host.screenCache
        weakAudio = host.audioRouter
    }

    expect(weakHost == nil, "UnifiedMetalHost released with zero leaks")
    expect(weakSurface == nil, "ImportedSurface released with zero leaks")
    expect(weakCache == nil, "ScreenMetricsCache released with zero leaks")
    expect(weakAudio == nil, "AudioQueueRouter released with zero leaks")
    print("[PASS] Swift: zeroLeakTeardown")
}

testUnifiedQueueAndCAbi()
testAlreadyAtRefreshAndLazyFgHistory()
testZeroCopyPrivateAndIOSurface()
testScreenCacheAndSplitAudio()
testZeroLeakTeardown()
print("ALL OBELISK HOST SWIFT SELF-TESTS PASSED")
