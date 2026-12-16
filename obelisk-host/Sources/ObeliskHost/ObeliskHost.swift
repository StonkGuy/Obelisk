@preconcurrency import AppKit
@preconcurrency import CObeliskHost
import Dispatch
import Foundation
@preconcurrency import IOSurface
@preconcurrency import Metal
@preconcurrency import QuartzCore

public struct PresenterConfiguration: Sendable, Equatable {
    public var outputWidth: UInt32
    public var outputHeight: UInt32
    public var refreshRateHz: Double
    public var enableSpatialScaling: Bool
    public var enableFrameGen: Bool
    public var directScanoutPreferred: Bool
    public var frameGenDropHysteresis: UInt32
    public var frameGenRecoveryHysteresis: UInt32
    public var alreadyAtRefreshRatio: Double

    public init(
        outputWidth: UInt32 = 0,
        outputHeight: UInt32 = 0,
        refreshRateHz: Double = 0.0,
        enableSpatialScaling: Bool = false,
        enableFrameGen: Bool = false,
        directScanoutPreferred: Bool = true,
        frameGenDropHysteresis: UInt32 = 3,
        frameGenRecoveryHysteresis: UInt32 = 12,
        alreadyAtRefreshRatio: Double = 1.05
    ) {
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
        self.refreshRateHz = refreshRateHz
        self.enableSpatialScaling = enableSpatialScaling
        self.enableFrameGen = enableFrameGen
        self.directScanoutPreferred = directScanoutPreferred
        self.frameGenDropHysteresis = frameGenDropHysteresis
        self.frameGenRecoveryHysteresis = frameGenRecoveryHysteresis
        self.alreadyAtRefreshRatio = alreadyAtRefreshRatio
    }

    var rawValue: ObeliskPresenterConfig {
        ObeliskPresenterConfig(
            outputWidth: outputWidth,
            outputHeight: outputHeight,
            refreshRateHz: refreshRateHz,
            enableSpatialScaling: enableSpatialScaling,
            enableFrameGen: enableFrameGen,
            directScanoutPreferred: directScanoutPreferred,
            frameGenDropHysteresis: frameGenDropHysteresis,
            frameGenRecoveryHysteresis: frameGenRecoveryHysteresis,
            alreadyAtRefreshRatio: alreadyAtRefreshRatio
        )
    }
}

public struct PresentOutcome: Sendable, Equatable {
    public let succeeded: Bool
    public let presentedImmediately: Bool
    public let usedDirectScanout: Bool
    public let usedSpatialScaler: Bool
    public let usedDirectMetalFXInput: Bool
    public let alreadyAtRefresh: Bool
    public let allocatedFgHistory: Bool
    public let performedFgHistoryBlit: Bool
    public let generatedInterpolatedFrame: Bool
    public let signalValue: UInt64

    init(_ raw: ObeliskPresentResult) {
        self.succeeded = raw.succeeded
        self.presentedImmediately = raw.presentedImmediately
        self.usedDirectScanout = raw.usedDirectScanout
        self.usedSpatialScaler = raw.usedSpatialScaler
        self.usedDirectMetalFXInput = raw.usedDirectMetalFXInput
        self.alreadyAtRefresh = raw.alreadyAtRefresh
        self.allocatedFgHistory = raw.allocatedFgHistory
        self.performedFgHistoryBlit = raw.performedFgHistoryBlit
        self.generatedInterpolatedFrame = raw.generatedInterpolatedFrame
        self.signalValue = raw.signalValue
    }
}

public struct FrameTelemetry: Sendable, Equatable {
    public let framesPresented: UInt64
    public let immediatePresents: UInt64
    public let displayLinkPresents: UInt64
    public let directScanoutPresents: UInt64
    public let spatialScaledPresents: UInt64
    public let directMetalFXInputs: UInt64
    public let interpolatedFrames: UInt64
    public let fgHistoryBlits: UInt64
    public let fgHistoryBlitsSkippedAtRefresh: UInt64
    public let fgHistoryAllocations: UInt64
    public let zeroCopyPrivateImports: UInt64
    public let iosurfaceImports: UInt64
    public let inFlightFrames: UInt32
    public let hasFgHistoryAllocated: Bool

    init(_ raw: ObeliskHostFrameStats) {
        self.framesPresented = raw.framesPresented
        self.immediatePresents = raw.immediatePresents
        self.displayLinkPresents = raw.displayLinkPresents
        self.directScanoutPresents = raw.directScanoutPresents
        self.spatialScaledPresents = raw.spatialScaledPresents
        self.directMetalFXInputs = raw.directMetalFXInputs
        self.interpolatedFrames = raw.interpolatedFrames
        self.fgHistoryBlits = raw.fgHistoryBlits
        self.fgHistoryBlitsSkippedAtRefresh = raw.fgHistoryBlitsSkippedAtRefresh
        self.fgHistoryAllocations = raw.fgHistoryAllocations
        self.zeroCopyPrivateImports = raw.zeroCopyPrivateImports
        self.iosurfaceImports = raw.iosurfaceImports
        self.inFlightFrames = raw.inFlightFrames
        self.hasFgHistoryAllocated = raw.hasFgHistoryAllocated
    }
}

public struct ScreenMetrics: Sendable, Equatable {
    public let backingScaleFactor: Double
    public let refreshRateHz: Double
    public let pixelWidth: UInt32
    public let pixelHeight: UInt32
    public let displayID: UInt32
    public let generation: UInt64
    public let screenQueryCount: UInt64

    public init(
        backingScaleFactor: Double,
        refreshRateHz: Double,
        pixelWidth: UInt32,
        pixelHeight: UInt32,
        displayID: UInt32,
        generation: UInt64 = 0,
        screenQueryCount: UInt64 = 0
    ) {
        self.backingScaleFactor = backingScaleFactor
        self.refreshRateHz = refreshRateHz
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.displayID = displayID
        self.generation = generation
        self.screenQueryCount = screenQueryCount
    }

    init(_ raw: ObeliskScreenMetrics) {
        self.backingScaleFactor = raw.backingScaleFactor
        self.refreshRateHz = raw.refreshRateHz
        self.pixelWidth = raw.pixelWidth
        self.pixelHeight = raw.pixelHeight
        self.displayID = raw.displayID
        self.generation = raw.generation
        self.screenQueryCount = raw.screenQueryCount
    }

    var rawValue: ObeliskScreenMetrics {
        ObeliskScreenMetrics(
            backingScaleFactor: backingScaleFactor,
            refreshRateHz: refreshRateHz,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            displayID: displayID,
            generation: generation,
            screenQueryCount: screenQueryCount
        )
    }
}

public final class ImportedSurface: @unchecked Sendable {
    public let raw: ObeliskImportedSurface

    init(_ raw: ObeliskImportedSurface) {
        self.raw = raw
    }

    public var texture: MTLTexture { raw.texture }
    public var width: UInt32 { raw.width }
    public var height: UInt32 { raw.height }
    public var isZeroCopyPrivate: Bool { raw.isZeroCopyPrivate }
}

public final class ScreenMetricsCache: @unchecked Sendable {
    public let raw: ObeliskScreenCache

    public init() {
        self.raw = ObeliskScreenCache()
    }

    public init(provider: @escaping @Sendable () -> ScreenMetrics) {
        self.raw = ObeliskScreenCache {
            provider().rawValue
        }
    }

    public var currentMetrics: ScreenMetrics {
        ScreenMetrics(raw.currentMetrics)
    }

    public var targetDisplayID: UInt32 {
        raw.targetDisplayID
    }

    public func setTargetDisplayID(_ displayID: UInt32) {
        raw.setTargetDisplayID(displayID)
    }

    public func invalidate() {
        raw.invalidate()
    }
}

public final class AudioQueueRouter: @unchecked Sendable {
    public let raw: ObeliskAudioRouter

    public init() {
        self.raw = ObeliskAudioRouter()
    }

    public var outputQueue: DispatchQueue { raw.outputQueue }
    public var inputQueue: DispatchQueue { raw.inputQueue }
}

/// Strict single-producer / single-consumer (SPSC) lock-free PCM ring buffer.
/// At most one producer thread may call `write` and at most one consumer thread
/// may call `read` concurrently.
public final class AudioRingBuffer: @unchecked Sendable {
    private let raw: ObeliskAudioRingRef
    public let channels: UInt32
    public let capacityFrames: Int

    public init?(capacityFrames: Int, channels: UInt32) {
        guard capacityFrames > 0,
              channels > 0,
              let ring = obelisk_audio_ring_create(capacityFrames, channels) else {
            return nil
        }
        self.raw = ring
        self.channels = channels
        self.capacityFrames = obelisk_audio_ring_capacity(ring)
    }

    deinit {
        obelisk_audio_ring_destroy(raw)
    }

    @discardableResult
    public func write(_ samples: [Int16], frames: Int) -> Int {
        let availableInputFrames = samples.count / Int(channels)
        let bounded = min(frames, availableInputFrames)
        guard bounded > 0 else { return 0 }
        return samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return 0 }
            return obelisk_audio_ring_write(raw, base, bounded)
        }
    }

    public func read(into outSamples: inout [Int16], maxFrames: Int) -> Int {
        let availableOutputFrames = outSamples.count / Int(channels)
        let bounded = min(maxFrames, availableOutputFrames)
        guard bounded > 0 else { return 0 }
        return outSamples.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return 0 }
            return obelisk_audio_ring_read(raw, base, bounded)
        }
    }

    public var availableFrames: Int {
        obelisk_audio_ring_available(raw)
    }

    public func reset() {
        obelisk_audio_ring_reset(raw)
    }
}

public final class UnifiedMetalHost: @unchecked Sendable {
    public let raw: ObeliskMetalHost
    public let screenCache: ScreenMetricsCache
    public let audioRouter: AudioQueueRouter

    public init?(
        device: MTLDevice? = nil,
        screenCache: ScreenMetricsCache = ScreenMetricsCache(),
        audioRouter: AudioQueueRouter = AudioQueueRouter()
    ) {
        guard let host = ObeliskMetalHost(
            device: device,
            screenCache: screenCache.raw,
            audioRouter: audioRouter.raw
        ) else {
            return nil
        }
        self.raw = host
        self.screenCache = screenCache
        self.audioRouter = audioRouter
    }

    deinit {
        raw.shutdown()
    }

    public var device: MTLDevice { raw.device }
    public var commandQueue: MTLCommandQueue { raw.commandQueue }
    public var sharedEvent: MTLSharedEvent { raw.sharedEvent }
    public var fgHistoryTexture: MTLTexture? { raw.fgHistoryTexture }
    public var supportsSpatialScaler: Bool { raw.supportsSpatialScaler }
    public var supportsFrameInterpolator: Bool { raw.supportsFrameInterpolator }

    public var frameTelemetry: FrameTelemetry {
        FrameTelemetry(raw.frameStats)
    }

    public func nextSignalValue() -> UInt64 {
        raw.nextSignalValue()
    }

    public func configurePresenter(_ config: PresenterConfiguration) {
        raw.configurePresenter(config.rawValue)
    }

    public func attachMetalLayer(_ layer: CAMetalLayer?) {
        raw.attachMetalLayer(layer)
    }

    public func createPrivateBackbuffer(
        width: UInt32,
        height: UInt32,
        pixelFormat: MTLPixelFormat = .bgra8Unorm
    ) -> ImportedSurface? {
        raw.createPrivateBackbuffer(withWidth: width, height: height, pixelFormat: pixelFormat)
            .map(ImportedSurface.init)
    }

    public func importPrivateTexture(_ texture: MTLTexture) -> ImportedSurface? {
        raw.importPrivateTexture(texture).map(ImportedSurface.init)
    }

    public func importIOSurface(
        _ surface: IOSurfaceRef,
        pixelFormat: MTLPixelFormat = .bgra8Unorm,
        usage: MTLTextureUsage = [.shaderRead, .renderTarget]
    ) -> ImportedSurface? {
        raw.importIOSurface(surface, pixelFormat: pixelFormat, usage: usage)
            .map(ImportedSurface.init)
    }

    public func importIOSurfaceMachPort(
        _ port: mach_port_t,
        pixelFormat: MTLPixelFormat = .bgra8Unorm,
        usage: MTLTextureUsage = [.shaderRead, .renderTarget]
    ) -> ImportedSurface? {
        raw.importIOSurfaceMachPort(port, pixelFormat: pixelFormat, usage: usage)
            .map(ImportedSurface.init)
    }

    public func present(
        _ surface: ImportedSurface,
        to layer: CAMetalLayer,
        deltaTimeSeconds: Double,
        waitEventValue: UInt64 = 0
    ) -> PresentOutcome {
        var result = ObeliskPresentResult()
        _ = raw.present(
            surface.raw,
            to: layer,
            deltaTimeSeconds: deltaTimeSeconds,
            waitEventValue: waitEventValue,
            result: &result
        )
        return PresentOutcome(result)
    }

    public func present(
        _ surface: ImportedSurface,
        to destinationTexture: MTLTexture,
        deltaTimeSeconds: Double,
        waitEventValue: UInt64 = 0
    ) -> PresentOutcome {
        var result = ObeliskPresentResult()
        _ = raw.present(
            surface.raw,
            to: destinationTexture,
            deltaTimeSeconds: deltaTimeSeconds,
            waitEventValue: waitEventValue,
            result: &result
        )
        return PresentOutcome(result)
    }

    @discardableResult
    public func notifyDisplayLinkTick(deltaTimeSeconds: Double) -> Bool {
        raw.notifyDisplayLinkTick(withDeltaTime: deltaTimeSeconds)
    }

    public func trimTransientResources() {
        raw.trimTransientResources()
    }

    public func waitUntilIdle() {
        raw.waitUntilIdle()
    }

    public func shutdown() {
        raw.shutdown()
    }
}
