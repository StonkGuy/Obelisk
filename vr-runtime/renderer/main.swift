// ObeliskVRRenderer — adapted from QuestRenderer in VRmin by thevermin
// (https://github.com/thevermin/vrmin), licensed under GNU GPL v3.0.
// Receives Quest poses/controls (TCP 9100 / UDP 9101), accepts stereo eye frames
// from Windows VR runtimes over TCP 9002 (DXMT MTLSharedTextureHandle zero-copy
// or shared memory fallback), applies MetalFX Spatial / foveated encoding, and
// streams H.265/H.264 + audio via VideoToolbox + CoreAudio to the Quest headset.

import Foundation
import Security
import Metal
import CoreVideo
import CoreMedia
import VideoToolbox
import simd
import Accelerate
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import CoreAudio
import AudioToolbox
import CoreText
import ScreenCaptureKit
import ApplicationServices
import Compression
import AppKit
import AVFoundation
import Vision
import CoreML
import CoreImage
import MetalFX
import IOSurface
import IOKit.ps
import Synchronization

/// Idioma de los mensajes que se ven en el Quest: inglés (por defecto) o español (VRMIN_LANG=es, lo pasa VRmin Host)
let IDIOMA_ES = ProcessInfo.processInfo.environment["VRMIN_LANG"] == "es"
func tr(_ es: String, _ en: String) -> String { IDIOMA_ES ? es : en }

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)

// MARK: - Configuración (se puede cambiar con variables de entorno)
let env = ProcessInfo.processInfo.environment
let EYE = Int(env["VR_EYE"] ?? "") ?? 1832          // ancho por ojo
let EYE_H = Int(env["VR_EYE_H"] ?? "") ?? EYE       // alto por ojo (p.ej. 1800×1920 Quest Pro, 2064×2208 Quest 3)
// Foveated encoding (VR_FOV = "nivel,centro,cx izq,cx der,cy"; nivel 0 = apagado): antes de codificar, el borde de
// cada ojo se achica y el centro queda igual; el Quest lo vuelve a estirar. Se codifica una imagen más chica:
// menos demora y más calidad en el centro con los mismos Mbps. El juego dibuja igual (EYE por ojo).
struct Fovea {
    var level = 0, size = 1
    var cx: [Double] = [0.5, 0.5], cy = 0.5
    init(_ s: String) {
        let p = s.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
        if p.count >= 1 { level = max(0, min(3, Int(p[0]))) }
        if p.count >= 2 { size = max(0, min(2, Int(p[1]))) }
        if p.count >= 5 { cx = [min(0.8, max(0.2, p[2])), min(0.8, max(0.2, p[3]))]; cy = min(0.8, max(0.2, p[4])) }
    }
    var on: Bool { level > 0 }
    var text: String { String(format: "%d,%d,%.4f,%.4f,%.4f", level, size, cx[0], cx[1], cy) }
    // La misma cuenta que en el Quest: densidad 1 en el centro, que baja suave hasta «m» en el borde
    var params: (m: Double, r0: Double, r1: Double) {
        let m = [1, 0.62, 0.48, 0.36][level]
        let r = [(0.10, 0.30), (0.16, 0.38), (0.24, 0.46)][size]
        return (m, r.0, r.1)
    }
    /// E(s): cuántos píxeles codificados hay desde 0 hasta s (2049 valores, sin normalizar)
    func cumulative(_ c: Double) -> [Double] {
        let (m, r0, r1) = params, n = 2048
        var out = [Double](repeating: 0, count: n + 1), acc = 0.0
        for i in 0..<n {
            let t = (Double(i) + 0.5) / Double(n), d = abs(t - c)
            let x = max(0, min(1, (d - r0) / (r1 - r0))), sm = x * x * (3 - 2 * x)
            acc += (1 - (1 - m) * sm) / Double(n)
            out[i + 1] = acc
        }
        return out
    }
    func ratio(_ c: Double) -> Double { cumulative(c).last ?? 1 }
    /// Del codificado (0..1) a la imagen del juego (0..1): 1024 valores
    func forward(_ c: Double) -> [Float] {
        let E = cumulative(c), tot = E.last ?? 1, n = E.count - 1
        var out = [Float](repeating: 0, count: 1024), j = 0
        for i in 0..<1024 {
            let e = Double(i) / 1023 * tot
            while j < n - 1 && E[j + 1] < e { j += 1 }
            let a = E[j], b = E[j + 1], k = b > a ? (e - a) / (b - a) : 0
            out[i] = Float((Double(j) + k) / Double(n))
        }
        return out
    }
}
let FOVEA = Fovea(env["VR_FOV"] ?? "0")
/// (de a 64 píxeles: los tamaños «redondos» son los que el codificador por hardware acepta siempre)
func round16(_ v: Double) -> Int { max(256, Int((v / 64).rounded()) * 64) }
let SW = EYE * 2, SH = EYE_H                          // lo que dibuja el juego (los dos ojos, lado a lado)
let W = FOVEA.on ? round16(Double(EYE) * FOVEA.ratio(0.5)) * 2 : SW   // lo que se codifica y se manda
let H = FOVEA.on ? round16(Double(EYE_H) * FOVEA.ratio(FOVEA.cy)) : SH

/// Watches a config file and its parent directory via kqueue vnode events to eliminate 1 Hz lstat polling.
final class VnodeWatcher: @unchecked Sendable {
    private let path: String
    private let dirPath: String
    private let queue = DispatchQueue(label: "vr.vnode.watch", qos: .utility)
    private let lock = NSLock()
    private var fileSource: DispatchSourceFileSystemObject?
    private var dirSource: DispatchSourceFileSystemObject?
    private var fileInode: UInt64 = 0
    private var dirty = true
    private var active = false

    init(path: String) {
        self.path = path
        let parent = (path as NSString).deletingLastPathComponent
        self.dirPath = parent.isEmpty ? "." : parent
        setupWatchers()
    }

    deinit {
        fileSource?.cancel()
        dirSource?.cancel()
    }

    func markDirty() {
        lock.lock()
        dirty = true
        lock.unlock()
    }

    func takeDirty() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if !active { return true }
        let d = dirty
        dirty = false
        return d
    }

    private func setupWatchers() {
        let dirFd = Darwin.open(dirPath, O_EVTONLY)
        if dirFd >= 0 {
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: dirFd,
                eventMask: [.write, .rename, .delete, .revoke],
                queue: queue
            )
            src.setEventHandler { [weak self] in
                guard let self else { return }
                self.markDirty()
                self.rearmFileWatcherIfNeeded()
            }
            src.setCancelHandler { Darwin.close(dirFd) }
            lock.lock()
            dirSource = src
            active = true
            lock.unlock()
            src.resume()
        }
        armFileWatcher()
    }

    private func currentInode() -> UInt64 {
        var st = stat()
        guard lstat(path, &st) == 0 else { return 0 }
        return UInt64(st.st_ino)
    }

    private func rearmFileWatcherIfNeeded() {
        let ino = currentInode()
        lock.lock()
        let needsRearm = (fileSource == nil && ino != 0) || (ino != 0 && ino != fileInode)
        lock.unlock()
        if needsRearm {
            armFileWatcher()
        }
    }

    private func armFileWatcher() {
        let fd = Darwin.open(path, O_EVTONLY)
        guard fd >= 0 else {
            lock.lock()
            let old = fileSource
            fileSource = nil
            fileInode = 0
            lock.unlock()
            old?.cancel()
            return
        }
        var st = stat()
        let ino: UInt64 = fstat(fd, &st) == 0 ? UInt64(st.st_ino) : 0
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .rename, .delete, .revoke],
            queue: queue
        )
        src.setEventHandler { [weak self, weak src] in
            guard let self else { return }
            self.markDirty()
            if let flags = src?.data, flags.contains(.rename) || flags.contains(.delete) || flags.contains(.revoke) {
                self.armFileWatcher()
            }
        }
        src.setCancelHandler { Darwin.close(fd) }
        lock.lock()
        let old = fileSource
        fileSource = src
        fileInode = ino
        active = true
        lock.unlock()
        old?.cancel()
        src.resume()
    }
}

/// Caches parsed contents of a toggle/config file in memory, refreshing only on VnodeWatcher kqueue events.
private final class WatchedFileCache<T>: @unchecked Sendable {
    private let path: String
    private let watcher: VnodeWatcher
    private let lock = NSLock()
    private var value: T
    private let parse: @Sendable (String?, T) -> T

    init(path: String, initial: T, parse: @escaping @Sendable (String?, T) -> T) {
        self.path = path
        self.watcher = VnodeWatcher(path: path)
        self.value = initial
        self.parse = parse
    }

    func invalidate() {
        watcher.markDirty()
    }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        if watcher.takeDirty() {
            let txt = try? String(contentsOfFile: path, encoding: .utf8)
            value = parse(txt, value)
        }
        return value
    }
}

/// Reusable userspace RX buffer so 4-byte length headers and message bodies
/// coalesce into single recv() syscalls without per-message buffer allocations.
private final class BufferedIpcReader {
    private var rxBuf: [UInt8]
    private var rxPos = 0
    private var rxEnd = 0
    private var largeBuf: [UInt8] = []
    private let nonBlocking: Bool

    init(capacity: Int = 65536, nonBlocking: Bool = false) {
        self.rxBuf = [UInt8](repeating: 0, count: max(64, capacity))
        self.nonBlocking = nonBlocking
    }

    func readExact(_ fd: Int32, into dst: UnsafeMutablePointer<UInt8>, count: Int) -> Bool {
        var got = 0
        while got < count {
            if rxPos < rxEnd {
                let take = min(rxEnd - rxPos, count - got)
                _ = rxBuf.withUnsafeBytes { raw in
                    memcpy(dst + got, raw.baseAddress! + rxPos, take)
                }
                rxPos += take
                got += take
                continue
            }
            let rem = count - got
            let n: Int
            if rem >= rxBuf.count / 2 {
                n = Darwin.recv(fd, dst + got, rem, 0)
            } else {
                n = rxBuf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress!, $0.count, 0) }
                if n > 0 {
                    rxPos = 0
                    rxEnd = n
                    continue
                }
            }
            if n > 0 {
                got += n
            } else if n < 0 && errno == EINTR {
                continue
            } else if nonBlocking && n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                _ = poll(&pfd, 1, -1)
                continue
            } else {
                return false
            }
        }
        return true
    }

    func readTaggedFrame(_ fd: Int32, maxLen: Int) -> (tag: UInt8, body: Data)? {
        while rxEnd - rxPos < 4 {
            if !fillBuffer(fd, minBytes: 4) { return nil }
        }
        let len = rxBuf.withUnsafeBytes { raw -> Int in
            let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self) + rxPos
            return Int(p[0]) << 24 | Int(p[1]) << 16 | Int(p[2]) << 8 | Int(p[3])
        }
        rxPos += 4
        guard len > 0 && len <= maxLen else { return nil }
        if len <= rxBuf.count {
            while rxEnd - rxPos < len {
                if !fillBuffer(fd, minBytes: len) { return nil }
            }
            let tag = rxBuf[rxPos]
            let body = len > 1
                ? rxBuf.withUnsafeBytes { Data(bytes: $0.baseAddress! + rxPos + 1, count: len - 1) }
                : Data()
            rxPos += len
            return (tag, body)
        }
        if largeBuf.count < len {
            largeBuf = [UInt8](repeating: 0, count: len)
        }
        let ok = largeBuf.withUnsafeMutableBytes { raw -> Bool in
            readExact(fd, into: raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: len)
        }
        guard ok else { return nil }
        let tag = largeBuf[0]
        let body = len > 1
            ? largeBuf.withUnsafeBytes { Data(bytes: $0.baseAddress! + 1, count: len - 1) }
            : Data()
        return (tag, body)
    }

    func readLengthPrefixedData(_ fd: Int32, maxLen: Int) -> Data? {
        while rxEnd - rxPos < 4 {
            if !fillBuffer(fd, minBytes: 4) { return nil }
        }
        let len = rxBuf.withUnsafeBytes { raw -> Int in
            let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self) + rxPos
            return Int(p[0]) << 24 | Int(p[1]) << 16 | Int(p[2]) << 8 | Int(p[3])
        }
        rxPos += 4
        guard len > 0 && len <= maxLen else { return nil }
        if len <= rxBuf.count {
            while rxEnd - rxPos < len {
                if !fillBuffer(fd, minBytes: len) { return nil }
            }
            let d = rxBuf.withUnsafeBytes { Data(bytes: $0.baseAddress! + rxPos, count: len) }
            rxPos += len
            return d
        }
        var d = Data(count: len)
        let ok = d.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            return readExact(fd, into: base, count: len)
        }
        return ok ? d : nil
    }

    private func fillBuffer(_ fd: Int32, minBytes: Int) -> Bool {
        if rxPos > 0 {
            let rem = rxEnd - rxPos
            if rem > 0 {
                rxBuf.withUnsafeMutableBytes { raw in
                    let b = raw.baseAddress!
                    memmove(b, b + rxPos, rem)
                }
            }
            rxPos = 0
            rxEnd = rem
        }
        while rxEnd < minBytes {
            let space = rxBuf.count - rxEnd
            let n = rxBuf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress! + rxEnd, space, 0) }
            if n > 0 {
                rxEnd += n
            } else if n < 0 && errno == EINTR {
                continue
            } else if nonBlocking && n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                _ = poll(&pfd, 1, -1)
                continue
            } else {
                return false
            }
        }
        return true
    }
}

private func ipcWritev(_ fd: Int32, iovPtr: UnsafeMutablePointer<iovec>, count: Int) -> Bool {
    guard fd >= 0, count > 0 else { return false }
    var idx = 0
    while idx < count {
        let n = Darwin.writev(fd, iovPtr.advanced(by: idx), Int32(count - idx))
        if n > 0 {
            var rem = n
            while idx < count && rem >= iovPtr[idx].iov_len {
                rem -= iovPtr[idx].iov_len
                idx += 1
            }
            if idx < count && rem > 0 {
                iovPtr[idx].iov_base = iovPtr[idx].iov_base!.advanced(by: rem)
                iovPtr[idx].iov_len -= rem
            }
        } else if n < 0 && errno == EINTR {
            continue
        } else {
            return false
        }
    }
    return true
}

@discardableResult
private func ipcWritevHeader(_ fd: Int32, header: UnsafePointer<UInt8>, headerCount: Int, payload: Data) -> Bool {
    guard fd >= 0 else { return false }
    return payload.withUnsafeBytes { raw in
        let hasPayload = raw.count > 0 && raw.baseAddress != nil
        var iovs = (
            iovec(iov_base: UnsafeMutableRawPointer(mutating: header), iov_len: headerCount),
            hasPayload ? iovec(iov_base: UnsafeMutableRawPointer(mutating: raw.baseAddress), iov_len: raw.count) : iovec()
        )
        let count = hasPayload ? 2 : 1
        return withUnsafeMutableBytes(of: &iovs) { iovRaw in
            ipcWritev(fd, iovPtr: iovRaw.baseAddress!.assumingMemoryBound(to: iovec.self), count: count)
        }
    }
}

@discardableResult
private func ipcWritevHeader2(_ fd: Int32, header: UnsafePointer<UInt8>, headerCount: Int, payload1: Data, payload2: Data) -> Bool {
    guard fd >= 0 else { return false }
    return payload1.withUnsafeBytes { r1 in
        payload2.withUnsafeBytes { r2 in
            var iovs = (
                iovec(iov_base: UnsafeMutableRawPointer(mutating: header), iov_len: headerCount),
                iovec(),
                iovec()
            )
            var count = 1
            if r1.count > 0, let b1 = r1.baseAddress {
                iovs.1 = iovec(iov_base: UnsafeMutableRawPointer(mutating: b1), iov_len: r1.count)
                count += 1
            }
            if r2.count > 0, let b2 = r2.baseAddress {
                if count == 1 {
                    iovs.1 = iovec(iov_base: UnsafeMutableRawPointer(mutating: b2), iov_len: r2.count)
                } else {
                    iovs.2 = iovec(iov_base: UnsafeMutableRawPointer(mutating: b2), iov_len: r2.count)
                }
                count += 1
            }
            return withUnsafeMutableBytes(of: &iovs) { iovRaw in
                ipcWritev(fd, iovPtr: iovRaw.baseAddress!.assumingMemoryBound(to: iovec.self), count: count)
            }
        }
    }
}

/// Checks whether any running process executable path or argv contains `needle` via proc_listpids + KERN_PROCARGS2.
func processRunningMatching(_ needle: String, caseInsensitive: Bool = false) -> Bool {
    let target = caseInsensitive ? needle.lowercased() : needle
    let byteCount = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
    guard byteCount > 0 else { return false }
    let cap = Int(byteCount) / MemoryLayout<pid_t>.stride + 64
    var pids = [pid_t](repeating: 0, count: cap)
    let actualBytes = pids.withUnsafeMutableBytes { buf -> Int32 in
        proc_listpids(UInt32(PROC_ALL_PIDS), 0, buf.baseAddress, Int32(buf.count))
    }
    guard actualBytes > 0 else { return false }
    let count = Int(actualBytes) / MemoryLayout<pid_t>.stride

    var argMax: Int32 = 0
    var argMaxSize = MemoryLayout<Int32>.size
    var mibArgMax: [Int32] = [CTL_KERN, KERN_ARGMAX]
    if sysctl(&mibArgMax, 2, &argMax, &argMaxSize, nil, 0) != 0 || argMax <= 0 {
        argMax = 262_144
    }
    var argBuf = [UInt8](repeating: 0, count: min(Int(argMax), 262_144))
    var pathBuf = [CChar](repeating: 0, count: 4096)

    for i in 0..<count {
        let pid = pids[i]
        guard pid > 0 else { continue }
        var size = argBuf.count
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        let ok = argBuf.withUnsafeMutableBytes { raw in
            sysctl(&mib, 3, raw.baseAddress, &size, nil, 0) == 0
        }
        if ok && size > MemoryLayout<Int32>.size {
            let matched = argBuf.withUnsafeBytes { raw -> Bool in
                let argc = raw.loadUnaligned(fromByteOffset: 0, as: Int32.self)
                let bytes = raw.bindMemory(to: UInt8.self)
                var pos = MemoryLayout<Int32>.size
                let end = min(size, bytes.count)
                func nextCString() -> String? {
                    while pos < end && bytes[pos] == 0 { pos += 1 }
                    guard pos < end else { return nil }
                    let start = pos
                    while pos < end && bytes[pos] != 0 { pos += 1 }
                    let s = String(decoding: bytes[start..<pos], as: UTF8.self)
                    pos += 1
                    return s
                }
                if let execPath = nextCString() {
                    let hay = caseInsensitive ? execPath.lowercased() : execPath
                    if hay.contains(target) { return true }
                }
                var seenArgs: Int32 = 0
                while seenArgs < max(0, argc), let arg = nextCString() {
                    seenArgs += 1
                    let hay = caseInsensitive ? arg.lowercased() : arg
                    if hay.contains(target) { return true }
                }
                return false
            }
            if matched { return true }
        } else if proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count)) > 0 {
            let p = String(cString: pathBuf)
            let hay = caseInsensitive ? p.lowercased() : p
            if hay.contains(target) { return true }
        }
    }
    return false
}

/// Achica el borde de cada ojo (foveated encoding) en la GPU: de la imagen completa (con mipmaps, para que lo
/// achicado no titile) a la imagen codificada
final class Foveator {
    /// Un panel flotante del juego (menú, HUD) tal como lo manda el runtime: su imagen y sus 4 esquinas en cada ojo
    /// (posiciones de recorte: abajo-izq., abajo-der., arriba-izq., arriba-der.). flags: 1 mezcla, 2 premult., 4 dado vuelta, 8 RGBA
    struct GameQuad { let w: Int, h: Int, flags: UInt32, clip: [[SIMD4<Float>]], pixels: UnsafeRawPointer, offset: Int }   // (offset: en la memoria compartida)
    struct QuadVertex { var pos: SIMD4<Float>; var uv: SIMD2<Float>; var pad: SIMD2<Float> }
    /// (siempre: también agranda con MetalFX la imagen del juego dibujada más chica y la ubica si se recortó el campo de visión)
    static let shared: Foveator? = Foveator()
    private static let _vdFoveationActive = Atomic<Bool>(false)
    static var vdFoveationActive: Bool {
        get { _vdFoveationActive.load(ordering: .relaxed) }
        set { _vdFoveationActive.store(newValue, ordering: .relaxed) }
    }
    static func vdForward(_ u: Double) -> Double {
        let x = min(1.0, max(0.0, u))
        if x < 0.125 { return sqrt(0.5 * x) }
        if x < 0.875 { return 0.25 + (x - 0.125) * (2.0 / 3.0) }
        return 1.0 - sqrt(0.5 * max(0.0, 1.0 - x))
    }
    let dev: MTLDevice, queue: MTLCommandQueue, pipe: MTLRenderPipelineState, copyPipe: MTLRenderPipelineState, quadPipe: MTLRenderPipelineState, lut: MTLTexture, vdLut: MTLTexture
    let eyesNv12Pipe: MTLComputePipelineState, eyesNv12LinearPipe: MTLComputePipelineState
    let sbsNv12Pipe: MTLComputePipelineState, sbsNv12LinearPipe: MTLComputePipelineState
    let bgraNv12Pipe: MTLComputePipelineState, fovNv12Pipe: MTLComputePipelineState
    let eyesBinFovNv12Pipe: MTLComputePipelineState, eyesBinFovNv12LinearPipe: MTLComputePipelineState
    let sbsBinFovNv12Pipe: MTLComputePipelineState, sbsBinFovNv12LinearPipe: MTLComputePipelineState
    let cache: CVMetalTextureCache
    private static let nv12WriteAttrs = [kCVMetalTextureUsage as String: MTLTextureUsage.shaderWrite.rawValue] as CFDictionary
    private let texCacheLock = NSLock()
    private var nv12TexCache: [IOSurfaceID: (w: Int, h: Int, y: MTLTexture, uv: MTLTexture)] = [:]
    private var bgraTexCache: [IOSurfaceID: (w: Int, h: Int, tex: MTLTexture)] = [:]
    private var nonSrgbViews: [ObjectIdentifier: MTLTexture] = [:]
    private var binKey: SIMD4<Int> = .zero
    private var binIsVD = false
    private var bxLBuf: MTLBuffer?, bxRBuf: MTLBuffer?, byBuf: MTLBuffer?
    private var src: MTLTexture?
    private let sourceMipLevels: Int
    init?() {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { return nil }
        dev = d; queue = q
        let code = """
        #include <metal_stdlib>
        using namespace metal;
        constant bool kIsLinear [[function_constant(0)]];
        struct FO { float4 pos [[position]]; };
        vertex FO fvert(uint vid [[vertex_id]]) {
            float2 p = float2(float((vid << 1) & 2), float(vid & 2));
            FO o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;
        }
        static float lutAt(texture2d<float, access::read> l, float e, uint row, thread float &d) {
            float f = clamp(e, 0.0, 1.0) * 1023.0; uint i = min(uint(f), 1022u); float t = f - float(i);
            float a = l.read(uint2(i, row)).r, b = l.read(uint2(i + 1, row)).r;
            d = (b - a) * 1023.0; return mix(a, b, t);
        }
        static inline half3 sanitize_half3(half3 v) {
            return select(half3(0.0h), v, isfinite(v));
        }
        static inline float3 sanitize_float3(float3 v) {
            return select(float3(0.0f), v, isfinite(v));
        }
        // Branch-free minimax Estrin polynomial in v^(1/4) matching sRGB OETF to <= 0.0008 in fp16 (applied only to linear inputs)
        static inline half3 to_srgb3(half3 v) {
            half3 vc = clamp(sanitize_half3(v), half3(0.0h), half3(1.0h));
            half3 s2 = sqrt(vc);
            half3 s1 = sqrt(s2);
            half3 lin = 12.92h * vc;
            half3 lo = fma(half3(0.25830078h), s1, half3(-0.07196045h));
            half3 hi = fma(half3(-0.13439941h), s1, half3(0.94775391h));
            half3 gam = fma(hi, s2, lo);
            return select(lin, gam, vc >= half3(0.0031308h));
        }
        // copiar una imagen a una parte de otra (el tamaño lo da el viewport)
        struct FC { float4 pos [[position]]; float2 uv; };
        vertex FC cvert(uint vid [[vertex_id]]) {
            float2 p = float2(float((vid << 1) & 2), float(vid & 2));
            FC o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); o.uv = float2(p.x, 1.0 - p.y); return o;
        }
        fragment float4 fcopy(FC in [[stage_in]], texture2d<float> src [[texture(0)]], constant uint &isLinear [[buffer(0)]]) {
            constexpr sampler smp(filter::linear, address::clamp_to_edge);
            float4 c = src.sample(smp, in.uv);
            float3 rgb = clamp(sanitize_float3(c.rgb), 0.0f, 1.0f);
            if (isLinear != 0u) {
                rgb = float3(to_srgb3(half3(rgb)));
            }
            return float4(rgb, c.a);
        }
        // panel flotante del juego (menú, HUD): 4 esquinas ya proyectadas en el ojo; fl: 1 mezcla, 2 premultiplicado
        struct QV { float4 pos; float2 uv; float2 pad; };
        vertex FC qvert(uint vid [[vertex_id]], constant QV *v [[buffer(0)]]) {
            FC o; o.pos = v[vid].pos; o.uv = v[vid].uv; return o;
        }
        fragment float4 fquad(FC in [[stage_in]], texture2d<float> src [[texture(0)]], constant uint &fl [[buffer(0)]]) {
            constexpr sampler smp(filter::linear, address::clamp_to_edge);
            float4 c = src.sample(smp, in.uv);
            if ((fl & 1u) == 0u) return float4(c.rgb, 1.0);
            if ((fl & 2u) == 0u) c.rgb *= c.a;
            return c;
        }
        // p: ancho y alto codificados de un ojo, ancho y alto de un ojo en la imagen del juego
        static float4 sampleFov(texture2d<float> src, texture2d<float, access::read> lut, float4 p, float2 g) {
            uint eye = g.x >= p.x ? 1u : 0u;
            float ex = (g.x - float(eye) * p.x) / p.x, ey = g.y / p.y;
            float dx, dy;
            float sx = lutAt(lut, ex, eye, dx), sy = lutAt(lut, ey, 2u, dy);
            float lod = max(log2(max(1.0, dx * p.z / p.x)), log2(max(1.0, dy * p.w / p.y)));
            constexpr sampler smp(filter::linear, mip_filter::linear, address::clamp_to_edge);
            float hx = 0.5 / p.z;
            float u = (float(eye) + clamp(sx, hx, 1.0 - hx)) * 0.5;
            float2 uv = float2(u, sy);
            float4 c = src.sample(smp, uv, level(lod));
            if (lod < 0.05) {
                float2 px = float2(1.0 / (p.z * 2.0), 1.0 / p.w);
                float minU = float(eye) * 0.5 + 0.5 * px.x;
                float maxU = float(eye + 1u) * 0.5 - 0.5 * px.x;
                float3 n = src.sample(smp, float2(uv.x, clamp(uv.y - px.y, 0.0, 1.0)), level(0.0)).rgb;
                float3 s = src.sample(smp, float2(uv.x, clamp(uv.y + px.y, 0.0, 1.0)), level(0.0)).rgb;
                float3 w = src.sample(smp, float2(clamp(uv.x - px.x, minU, maxU), uv.y), level(0.0)).rgb;
                float3 e = src.sample(smp, float2(clamp(uv.x + px.x, minU, maxU), uv.y), level(0.0)).rgb;
                float3 mn = min(c.rgb, min(min(n, s), min(w, e)));
                float3 mx = max(c.rgb, max(max(n, s), max(w, e)));
                float3 amp = clamp(min(mn, 1.0 - mx) / max(mx, float3(1e-5)), 0.0, 1.0);
                float3 wgt = sqrt(amp) * (-0.14);
                c.rgb = clamp((c.rgb + (n + s + w + e) * wgt) / (1.0 + 4.0 * wgt), 0.0, 1.0);
            }
            return c;
        }
        fragment float4 ffov(FO in [[stage_in]], texture2d<float> src [[texture(0)]], texture2d<float, access::read> lut [[texture(1)]],
                             constant float4 &p [[buffer(0)]]) {
            return sampleFov(src, lut, p, in.pos.xy);
        }
        // Rec.709 video-range (limited range: Y in [16,235], Cb/Cr in [16,240]) in fp16
        static inline half rgbToY709(half3 c) {
            return clamp(0.06274510h + dot(c, half3(0.18258588h, 0.61423059h, 0.06200706h)), 0.06274510h, 0.92156863h);
        }
        static inline half2 rgbToUV709(half3 c) {
            half cb = 0.50196078h + dot(c, half3(-0.10064373h, -0.33857195h,  0.43921569h));
            half cr = 0.50196078h + dot(c, half3( 0.43921569h, -0.39894216h, -0.04027352h));
            return clamp(half2(cb, cr), half2(0.06274510h), half2(0.94117647h));
        }
        constexpr sampler box_sampler(coord::pixel, address::clamp_to_edge, filter::linear);
        static inline half3 eval_bin_pixel(texture2d<half, access::sample> src,
                                           uint b0, uint b1, uint b2, uint b3,
                                           uint xOff) {
            uint xmin = min(b0, b1);
            uint xmax = max(max(b0, b1), xmin + 1u);
            uint ymin = min(b2, b3);
            uint ymax = max(max(b2, b3), ymin + 1u);
            uint dx = xmax - xmin;
            uint dy = ymax - ymin;
            half3 acc = half3(0.0h);
            if (dx == 1u && dy == 1u) {
                acc = sanitize_half3(src.read(uint2(xOff + xmin, ymin)).rgb);
            } else if (dx <= 4u && dy <= 4u) {
                float xf = float(xOff + xmin);
                float yf = float(ymin);
                float x0 = xf + 0.5f * float(min(dx, 2u));
                float y0 = yf + 0.5f * float(min(dy, 2u));
                if (dx <= 2u && dy <= 2u) {
                    acc = sanitize_half3(src.sample(box_sampler, float2(x0, y0)).rgb);
                } else if (dy <= 2u) {
                    float x1 = xf + 2.0f + 0.5f * float(dx - 2u);
                    half3 s0 = sanitize_half3(src.sample(box_sampler, float2(x0, y0)).rgb);
                    half3 s1 = sanitize_half3(src.sample(box_sampler, float2(x1, y0)).rgb);
                    half wx0 = half(2.0f / float(dx));
                    acc = s0 * wx0 + s1 * (1.0h - wx0);
                } else if (dx <= 2u) {
                    float y1 = yf + 2.0f + 0.5f * float(dy - 2u);
                    half3 s0 = sanitize_half3(src.sample(box_sampler, float2(x0, y0)).rgb);
                    half3 s1 = sanitize_half3(src.sample(box_sampler, float2(x0, y1)).rgb);
                    half wy0 = half(2.0f / float(dy));
                    acc = s0 * wy0 + s1 * (1.0h - wy0);
                } else {
                    float x1 = xf + 2.0f + 0.5f * float(dx - 2u);
                    float y1 = yf + 2.0f + 0.5f * float(dy - 2u);
                    half3 s00 = sanitize_half3(src.sample(box_sampler, float2(x0, y0)).rgb);
                    half3 s10 = sanitize_half3(src.sample(box_sampler, float2(x1, y0)).rgb);
                    half3 s01 = sanitize_half3(src.sample(box_sampler, float2(x0, y1)).rgb);
                    half3 s11 = sanitize_half3(src.sample(box_sampler, float2(x1, y1)).rgb);
                    half wx0 = half(2.0f / float(dx)), wx1 = 1.0h - wx0;
                    half wy0 = half(2.0f / float(dy)), wy1 = 1.0h - wy0;
                    half3 r0 = s00 * wx0 + s10 * wx1;
                    half3 r1 = s01 * wx0 + s11 * wx1;
                    acc = r0 * wy0 + r1 * wy1;
                }
            } else {
                float xf = float(xOff + xmin);
                float yf = float(ymin);
                float fx = float(dx), fy = float(dy);
                float qx0 = xf + 0.25f * fx, qx1 = xf + 0.75f * fx;
                float qy0 = yf + 0.25f * fy, qy1 = yf + 0.75f * fy;
                half3 q00 = sanitize_half3(src.sample(box_sampler, float2(qx0, qy0)).rgb);
                half3 q10 = sanitize_half3(src.sample(box_sampler, float2(qx1, qy0)).rgb);
                half3 q01 = sanitize_half3(src.sample(box_sampler, float2(qx0, qy1)).rgb);
                half3 q11 = sanitize_half3(src.sample(box_sampler, float2(qx1, qy1)).rgb);
                acc = (q00 + q10 + q01 + q11) * 0.25h;
            }
            half3 colour = clamp(acc, half3(0.0h), half3(1.0h));
            return kIsLinear ? to_srgb3(colour) : colour;
        }
        struct BinFovArgs {
            uint eyeW;
            uint eyeH;
            uint srcEyeW;
            uint srcEyeH;
        };
        kernel void eyes_bin_fov_nv12(texture2d<half, access::sample> eyeL [[texture(0)]],
                                      texture2d<half, access::sample> eyeR [[texture(1)]],
                                      texture2d<half, access::write> dstY [[texture(2)]],
                                      texture2d<half, access::write> dstUV [[texture(3)]],
                                      device const ushort *bxL [[buffer(0)]],
                                      device const ushort *bxR [[buffer(1)]],
                                      device const ushort *by [[buffer(2)]],
                                      uint2 gid [[thread_position_in_grid]]) {
            uint hw = dstUV.get_width(), hh = dstUV.get_height();
            if (gid.x >= hw || gid.y >= hh) return;
            uint x0 = gid.x * 2u, y0 = gid.y * 2u;
            uint eyeW = dstY.get_width() / 2u;
            bool rightEye = (x0 >= eyeW);
            uint ex0 = rightEye ? (x0 - eyeW) : x0;
            device const ushort *bx = rightEye ? bxR : bxL;
            uint bx0 = uint(bx[ex0]), bx1 = uint(bx[ex0 + 1u]), bx2 = uint(bx[ex0 + 2u]);
            uint by0 = uint(by[y0]), by1 = uint(by[y0 + 1u]), by2 = uint(by[y0 + 2u]);
            texture2d<half, access::sample> src = rightEye ? eyeR : eyeL;
            half3 c00 = eval_bin_pixel(src, bx0, bx1, by0, by1, 0u);
            half3 c10 = eval_bin_pixel(src, bx1, bx2, by0, by1, 0u);
            half3 c01 = eval_bin_pixel(src, bx0, bx1, by1, by2, 0u);
            half3 c11 = eval_bin_pixel(src, bx1, bx2, by1, by2, 0u);
            dstY.write(half4(rgbToY709(c00), 0.0h, 0.0h, 1.0h), uint2(x0, y0));
            dstY.write(half4(rgbToY709(c10), 0.0h, 0.0h, 1.0h), uint2(x0 + 1u, y0));
            dstY.write(half4(rgbToY709(c01), 0.0h, 0.0h, 1.0h), uint2(x0, y0 + 1u));
            dstY.write(half4(rgbToY709(c11), 0.0h, 0.0h, 1.0h), uint2(x0 + 1u, y0 + 1u));
            half2 uv = rgbToUV709((c00 + c10 + c01 + c11) * 0.25h);
            dstUV.write(half4(uv.x, uv.y, 0.0h, 1.0h), gid);
        }
        kernel void sbs_bin_fov_nv12(texture2d<half, access::sample> sbs [[texture(0)]],
                                     texture2d<half, access::write> dstY [[texture(1)]],
                                     texture2d<half, access::write> dstUV [[texture(2)]],
                                     device const ushort *bxL [[buffer(0)]],
                                     device const ushort *bxR [[buffer(1)]],
                                     device const ushort *by [[buffer(2)]],
                                     constant BinFovArgs &args [[buffer(3)]],
                                     uint2 gid [[thread_position_in_grid]]) {
            uint hw = dstUV.get_width(), hh = dstUV.get_height();
            if (gid.x >= hw || gid.y >= hh) return;
            uint x0 = gid.x * 2u, y0 = gid.y * 2u;
            uint eyeW = dstY.get_width() / 2u;
            bool rightEye = (x0 >= eyeW);
            uint ex0 = rightEye ? (x0 - eyeW) : x0;
            uint xOff = rightEye ? args.srcEyeW : 0u;
            device const ushort *bx = rightEye ? bxR : bxL;
            uint bx0 = uint(bx[ex0]), bx1 = uint(bx[ex0 + 1u]), bx2 = uint(bx[ex0 + 2u]);
            uint by0 = uint(by[y0]), by1 = uint(by[y0 + 1u]), by2 = uint(by[y0 + 2u]);
            half3 c00 = eval_bin_pixel(sbs, bx0, bx1, by0, by1, xOff);
            half3 c10 = eval_bin_pixel(sbs, bx1, bx2, by0, by1, xOff);
            half3 c01 = eval_bin_pixel(sbs, bx0, bx1, by1, by2, xOff);
            half3 c11 = eval_bin_pixel(sbs, bx1, bx2, by1, by2, xOff);
            dstY.write(half4(rgbToY709(c00), 0.0h, 0.0h, 1.0h), uint2(x0, y0));
            dstY.write(half4(rgbToY709(c10), 0.0h, 0.0h, 1.0h), uint2(x0 + 1u, y0));
            dstY.write(half4(rgbToY709(c01), 0.0h, 0.0h, 1.0h), uint2(x0, y0 + 1u));
            dstY.write(half4(rgbToY709(c11), 0.0h, 0.0h, 1.0h), uint2(x0 + 1u, y0 + 1u));
            half2 uv = rgbToUV709((c00 + c10 + c01 + c11) * 0.25h);
            dstUV.write(half4(uv.x, uv.y, 0.0h, 1.0h), gid);
        }
        kernel void eyes_to_nv12(texture2d<half, access::sample> eyeL [[texture(0)]],
                                 texture2d<half, access::sample> eyeR [[texture(1)]],
                                 texture2d<half, access::write> dstY [[texture(2)]],
                                 texture2d<half, access::write> dstUV [[texture(3)]],
                                 uint2 gid [[thread_position_in_grid]]) {
            uint hw = dstUV.get_width(), hh = dstUV.get_height();
            if (gid.x >= hw || gid.y >= hh) return;
            uint x0 = gid.x * 2u, y0 = gid.y * 2u;
            uint eyeW = dstY.get_width() / 2u;
            uint fullH = dstY.get_height();
            bool rightEye = (x0 >= eyeW);
            uint ex0 = rightEye ? (x0 - eyeW) : x0;
            float invW = 1.0f / float(eyeW), invH = 1.0f / float(fullH);
            constexpr sampler smp(filter::linear, address::clamp_to_edge);
            float2 u00 = float2((float(ex0) + 0.5f) * invW, (float(y0) + 0.5f) * invH);
            float2 u10 = float2((float(ex0 + 1u) + 0.5f) * invW, (float(y0) + 0.5f) * invH);
            float2 u01 = float2((float(ex0) + 0.5f) * invW, (float(y0 + 1u) + 0.5f) * invH);
            float2 u11 = float2((float(ex0 + 1u) + 0.5f) * invW, (float(y0 + 1u) + 0.5f) * invH);
            half3 c00, c10, c01, c11;
            if (rightEye) {
                c00 = eyeR.sample(smp, u00).rgb; c10 = eyeR.sample(smp, u10).rgb;
                c01 = eyeR.sample(smp, u01).rgb; c11 = eyeR.sample(smp, u11).rgb;
            } else {
                c00 = eyeL.sample(smp, u00).rgb; c10 = eyeL.sample(smp, u10).rgb;
                c01 = eyeL.sample(smp, u01).rgb; c11 = eyeL.sample(smp, u11).rgb;
            }
            if (kIsLinear) {
                c00 = to_srgb3(c00); c10 = to_srgb3(c10); c01 = to_srgb3(c01); c11 = to_srgb3(c11);
            } else {
                c00 = clamp(sanitize_half3(c00), 0.0h, 1.0h); c10 = clamp(sanitize_half3(c10), 0.0h, 1.0h);
                c01 = clamp(sanitize_half3(c01), 0.0h, 1.0h); c11 = clamp(sanitize_half3(c11), 0.0h, 1.0h);
            }
            dstY.write(half4(rgbToY709(c00), 0.0h, 0.0h, 1.0h), uint2(x0, y0));
            dstY.write(half4(rgbToY709(c10), 0.0h, 0.0h, 1.0h), uint2(x0 + 1u, y0));
            dstY.write(half4(rgbToY709(c01), 0.0h, 0.0h, 1.0h), uint2(x0, y0 + 1u));
            dstY.write(half4(rgbToY709(c11), 0.0h, 0.0h, 1.0h), uint2(x0 + 1u, y0 + 1u));
            half2 uv = rgbToUV709((c00 + c10 + c01 + c11) * 0.25h);
            dstUV.write(half4(uv.x, uv.y, 0.0h, 1.0h), gid);
        }
        // Zero-blit fast path: sample directly from side-by-side shared game texture into Rec.709 NV12
        // dims = (ew, eh, srcW, srcH)
        kernel void sbs_to_nv12(texture2d<half, access::sample> sbs [[texture(0)]],
                                texture2d<half, access::write> dstY [[texture(1)]],
                                texture2d<half, access::write> dstUV [[texture(2)]],
                                constant uint4 &dims [[buffer(0)]],
                                uint2 gid [[thread_position_in_grid]]) {
            uint hw = dstUV.get_width(), hh = dstUV.get_height();
            if (gid.x >= hw || gid.y >= hh) return;
            uint x0 = gid.x * 2u, y0 = gid.y * 2u;
            uint outEyeW = dstY.get_width() / 2u;
            uint outH = dstY.get_height();
            uint eye = (x0 >= outEyeW) ? 1u : 0u;
            uint ex0 = eye ? (x0 - outEyeW) : x0;
            float ew = float(dims.x), eh = float(dims.y);
            float invSrcW = 1.0f / float(dims.z), invSrcH = 1.0f / float(dims.w);
            float sx = ew / float(outEyeW), sy = eh / float(outH);
            float baseX = float(eye * dims.x);
            constexpr sampler smp(filter::linear, address::clamp_to_edge);
            float u0 = (baseX + (float(ex0) + 0.5f) * sx) * invSrcW;
            float u1 = (baseX + (float(ex0 + 1u) + 0.5f) * sx) * invSrcW;
            float v0 = ((float(y0) + 0.5f) * sy) * invSrcH;
            float v1 = ((float(y0 + 1u) + 0.5f) * sy) * invSrcH;
            half3 c00 = sbs.sample(smp, float2(u0, v0)).rgb;
            half3 c10 = sbs.sample(smp, float2(u1, v0)).rgb;
            half3 c01 = sbs.sample(smp, float2(u0, v1)).rgb;
            half3 c11 = sbs.sample(smp, float2(u1, v1)).rgb;
            if (kIsLinear) {
                c00 = to_srgb3(c00); c10 = to_srgb3(c10); c01 = to_srgb3(c01); c11 = to_srgb3(c11);
            } else {
                c00 = clamp(sanitize_half3(c00), 0.0h, 1.0h); c10 = clamp(sanitize_half3(c10), 0.0h, 1.0h);
                c01 = clamp(sanitize_half3(c01), 0.0h, 1.0h); c11 = clamp(sanitize_half3(c11), 0.0h, 1.0h);
            }
            dstY.write(half4(rgbToY709(c00), 0.0h, 0.0h, 1.0h), uint2(x0, y0));
            dstY.write(half4(rgbToY709(c10), 0.0h, 0.0h, 1.0h), uint2(x0 + 1u, y0));
            dstY.write(half4(rgbToY709(c01), 0.0h, 0.0h, 1.0h), uint2(x0, y0 + 1u));
            dstY.write(half4(rgbToY709(c11), 0.0h, 0.0h, 1.0h), uint2(x0 + 1u, y0 + 1u));
            half2 uv = rgbToUV709((c00 + c10 + c01 + c11) * 0.25h);
            dstUV.write(half4(uv.x, uv.y, 0.0h, 1.0h), gid);
        }
        kernel void bgra_to_nv12(texture2d<half, access::read> src [[texture(0)]],
                                 texture2d<half, access::write> dstY [[texture(1)]],
                                 texture2d<half, access::write> dstUV [[texture(2)]],
                                 uint2 gid [[thread_position_in_grid]]) {
            uint hw = dstUV.get_width(), hh = dstUV.get_height();
            if (gid.x >= hw || gid.y >= hh) return;
            uint x0 = gid.x * 2u, y0 = gid.y * 2u;
            half3 c00 = src.read(uint2(x0, y0)).rgb;
            half3 c10 = src.read(uint2(x0 + 1u, y0)).rgb;
            half3 c01 = src.read(uint2(x0, y0 + 1u)).rgb;
            half3 c11 = src.read(uint2(x0 + 1u, y0 + 1u)).rgb;
            dstY.write(half4(rgbToY709(c00), 0.0h, 0.0h, 1.0h), uint2(x0, y0));
            dstY.write(half4(rgbToY709(c10), 0.0h, 0.0h, 1.0h), uint2(x0 + 1u, y0));
            dstY.write(half4(rgbToY709(c01), 0.0h, 0.0h, 1.0h), uint2(x0, y0 + 1u));
            dstY.write(half4(rgbToY709(c11), 0.0h, 0.0h, 1.0h), uint2(x0 + 1u, y0 + 1u));
            half2 uv = rgbToUV709((c00 + c10 + c01 + c11) * 0.25h);
            dstUV.write(half4(uv.x, uv.y, 0.0h, 1.0h), gid);
        }
        kernel void ffov_nv12(texture2d<float> src [[texture(0)]],
                              texture2d<float, access::read> lut [[texture(1)]],
                              texture2d<half, access::write> dstY [[texture(2)]],
                              texture2d<half, access::write> dstUV [[texture(3)]],
                              constant float4 &p [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
            uint hw = dstUV.get_width(), hh = dstUV.get_height();
            if (gid.x >= hw || gid.y >= hh) return;
            uint x0 = gid.x * 2u, y0 = gid.y * 2u;
            half3 c00 = half3(sampleFov(src, lut, p, float2(float(x0) + 0.5f, float(y0) + 0.5f)).rgb);
            half3 c10 = half3(sampleFov(src, lut, p, float2(float(x0 + 1u) + 0.5f, float(y0) + 0.5f)).rgb);
            half3 c01 = half3(sampleFov(src, lut, p, float2(float(x0) + 0.5f, float(y0 + 1u) + 0.5f)).rgb);
            half3 c11 = half3(sampleFov(src, lut, p, float2(float(x0 + 1u) + 0.5f, float(y0 + 1u) + 0.5f)).rgb);
            dstY.write(half4(rgbToY709(c00), 0.0h, 0.0h, 1.0h), uint2(x0, y0));
            dstY.write(half4(rgbToY709(c10), 0.0h, 0.0h, 1.0h), uint2(x0 + 1u, y0));
            dstY.write(half4(rgbToY709(c01), 0.0h, 0.0h, 1.0h), uint2(x0, y0 + 1u));
            dstY.write(half4(rgbToY709(c11), 0.0h, 0.0h, 1.0h), uint2(x0 + 1u, y0 + 1u));
            half2 uv = rgbToUV709((c00 + c10 + c01 + c11) * 0.25h);
            dstUV.write(half4(uv.x, uv.y, 0.0h, 1.0h), gid);
        }
        """
        do {
            let lib = try d.makeLibrary(source: code, options: nil)
            let pd = MTLRenderPipelineDescriptor()
            pd.vertexFunction = lib.makeFunction(name: "fvert")
            pd.fragmentFunction = lib.makeFunction(name: "ffov")
            pd.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipe = try d.makeRenderPipelineState(descriptor: pd)
            let cd = MTLRenderPipelineDescriptor()
            cd.vertexFunction = lib.makeFunction(name: "cvert")
            cd.fragmentFunction = lib.makeFunction(name: "fcopy")
            cd.colorAttachments[0].pixelFormat = .bgra8Unorm
            copyPipe = try d.makeRenderPipelineState(descriptor: cd)
            // (los paneles flotantes del juego, encima: alfa premultiplicado)
            let qd = MTLRenderPipelineDescriptor()
            qd.vertexFunction = lib.makeFunction(name: "qvert")
            qd.fragmentFunction = lib.makeFunction(name: "fquad")
            qd.colorAttachments[0].pixelFormat = .bgra8Unorm
            qd.colorAttachments[0].isBlendingEnabled = true
            qd.colorAttachments[0].sourceRGBBlendFactor = .one; qd.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            qd.colorAttachments[0].sourceAlphaBlendFactor = .one; qd.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            quadPipe = try d.makeRenderPipelineState(descriptor: qd)
            func makeLinearPair(_ name: String) throws -> (MTLComputePipelineState, MTLComputePipelineState) {
                let c0 = MTLFunctionConstantValues()
                var f = false
                c0.setConstantValue(&f, type: .bool, index: 0)
                let p0 = try d.makeComputePipelineState(function: lib.makeFunction(name: name, constantValues: c0))
                let c1 = MTLFunctionConstantValues()
                var t = true
                c1.setConstantValue(&t, type: .bool, index: 0)
                let p1 = try d.makeComputePipelineState(function: lib.makeFunction(name: name, constantValues: c1))
                return (p0, p1)
            }
            (eyesNv12Pipe, eyesNv12LinearPipe) = try makeLinearPair("eyes_to_nv12")
            (sbsNv12Pipe, sbsNv12LinearPipe) = try makeLinearPair("sbs_to_nv12")
            bgraNv12Pipe = try d.makeComputePipelineState(function: lib.makeFunction(name: "bgra_to_nv12")!)
            fovNv12Pipe = try d.makeComputePipelineState(function: lib.makeFunction(name: "ffov_nv12")!)
            (eyesBinFovNv12Pipe, eyesBinFovNv12LinearPipe) = try makeLinearPair("eyes_bin_fov_nv12")
            (sbsBinFovNv12Pipe, sbsBinFovNv12LinearPipe) = try makeLinearPair("sbs_bin_fov_nv12")
        } catch { print("ERROR (foveated encoding): \(error)"); return nil }
        let ld = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: 1024, height: 3, mipmapped: false)
        ld.usage = .shaderRead
        guard let l = d.makeTexture(descriptor: ld) else { return nil }
        // sampleFov selects LOD from the LUT slope scaled by the source
        // to output ratio. Include both levels of every trilinear lookup.
        var maxFootprint: Float = 1
        for (row, c) in [FOVEA.cx[0], FOVEA.cx[1], FOVEA.cy].enumerated() {
            // (sin foveated encoding, la tabla no cambia nada: cada punto va a su mismo lugar)
            let v = FOVEA.on ? FOVEA.forward(c) : (0..<1024).map { Float($0) / 1023 }
            if FOVEA.on {
                let ratio = row == 2 ? Float(SH) / Float(H) : Float(SW) / Float(W)
                for i in 1..<v.count {
                    maxFootprint = max(maxFootprint, (v[i] - v[i - 1]) * 1023 * ratio)
                }
            }
            v.withUnsafeBytes { l.replace(region: MTLRegionMake2D(0, row, 1024, 1), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: 4096) }
        }
        lut = l
        guard let vl = d.makeTexture(descriptor: ld) else { return nil }
        let vdRow = (0..<1024).map { Float(Self.vdForward(Double($0) / 1023.0)) }
        vdRow.withUnsafeBytes { raw in
            for row in 0..<3 {
                vl.replace(region: MTLRegionMake2D(0, row, 1024, 1), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: 4096)
            }
        }
        vdLut = vl
        sourceMipLevels = max(5, 1 + Int(ceil(log2(maxFootprint))))
        var tc: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, d, nil, &tc)
        guard let t = tc else { return nil }
        cache = t
        if FOVEA.on { print("[juego] Foveated encoding: nivel \(FOVEA.level), centro \(FOVEA.size) · se codifica \(W)x\(H) en lugar de \(SW)x\(SH)") }
    }
    /// La imagen completa (se rehace si cambia el tamaño o el formato)
    func source(_ w: Int, _ h: Int, _ fmt: MTLPixelFormat) -> MTLTexture? {
        if let s = src, s.width == w, s.height == h, s.pixelFormat == fmt { return s }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: w, height: h, mipmapped: true)
        td.mipmapLevelCount = min(td.mipmapLevelCount, sourceMipLevels)
        td.usage = [.shaderRead, .renderTarget]
        td.storageMode = .private   // (solo la usa la GPU: privada es más rápida que compartida)
        src = dev.makeTexture(descriptor: td)
        return src
    }
    /// De la imagen completa a la codificada (en el mismo buffer de comandos)
    func warp(_ cb: MTLCommandBuffer, _ s: MTLTexture, into dst: MTLTexture) {
        let vdFov = Foveator.vdFoveationActive
        if FOVEA.on || vdFov, let b = cb.makeBlitCommandEncoder() { b.generateMipmaps(for: s); b.endEncoding() }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = dst
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        guard let e = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        e.setRenderPipelineState(pipe)
        e.setFragmentTexture(s, index: 0)
        e.setFragmentTexture(vdFov ? vdLut : lut, index: 1)
        var p = SIMD4<Float>(Float(W / 2), Float(H), Float(s.width / 2), Float(s.height))
        e.setFragmentBytes(&p, length: 16, index: 0)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.endEncoding()
    }
    // Cada ojo del juego, tal como llega, y (si hay que agrandarlo) lo que sale de MetalFX
    private var eyeIn: [MTLTexture?] = [nil, nil], eyeUp: [MTLTexture?] = [nil, nil]
    private var scalers: [String: MTLFXSpatialScaler] = [:]
    private var loggedUp = ""
    private func tex(_ w: Int, _ h: Int, _ fmt: MTLPixelFormat, _ usage: MTLTextureUsage, _ mode: MTLStorageMode, reuse: MTLTexture?) -> MTLTexture? {
        if let t = reuse, t.width == w, t.height == h, t.pixelFormat == fmt, t.storageMode == mode { return t }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: w, height: h, mipmapped: false)
        td.usage = usage; td.storageMode = mode
        return dev.makeTexture(descriptor: td)
    }
    private struct BinFovArgs {
        var eyeW: UInt32
        var eyeH: UInt32
        var srcEyeW: UInt32
        var srcEyeH: UInt32
    }
    private func buildBinEdges(outDim: Int, srcDim: Int, center: Double) -> [UInt16] {
        let E = FOVEA.cumulative(center), tot = E.last ?? 1.0, n = E.count - 1
        var edges = [UInt16](repeating: 0, count: outDim + 1)
        var j = 0
        var prev: UInt16 = 0
        for i in 0...outDim {
            let e = (Double(i) / Double(max(outDim, 1))) * tot
            while j < n - 1 && E[j + 1] < e { j += 1 }
            let a = E[j], b = E[j + 1], k = b > a ? (e - a) / (b - a) : 0.0
            let t = (Double(j) + k) / Double(n)
            var px = UInt16(max(0, min(srcDim, Int((t * Double(srcDim)).rounded(.down)))))
            if i == outDim { px = UInt16(min(srcDim, Int(UInt16.max))) }
            if px < prev { px = prev }
            edges[i] = px
            prev = px
        }
        return edges
    }
    private func buildVDBinEdges(outDim: Int, srcDim: Int) -> [UInt16] {
        var edges = [UInt16](repeating: 0, count: outDim + 1)
        var prev: UInt16 = 0
        let maxInterior = UInt16(max(srcDim - 1, 0))
        for i in 0...outDim {
            if i == outDim {
                edges[i] = UInt16(min(max(srcDim, 0), Int(UInt16.max)))
            } else {
                let t = Self.vdForward(Double(i) / Double(max(outDim, 1)))
                var px = UInt16(min(max(0, Int((t * Double(srcDim)).rounded(.down))), Int(maxInterior)))
                if px < prev { px = prev }
                edges[i] = px
                prev = px
            }
        }
        return edges
    }
    private func ensureBinTables(srcEyeW: Int, srcEyeH: Int, outEyeW: Int, outH: Int) -> (MTLBuffer, MTLBuffer, MTLBuffer)? {
        let key = SIMD4<Int>(srcEyeW, srcEyeH, outEyeW, outH)
        let isVD = Foveator.vdFoveationActive
        if binKey == key && binIsVD == isVD, let l = bxLBuf, let r = bxRBuf, let y = byBuf {
            return (l, r, y)
        }
        let bL = isVD ? buildVDBinEdges(outDim: outEyeW, srcDim: srcEyeW) : buildBinEdges(outDim: outEyeW, srcDim: srcEyeW, center: FOVEA.cx[0])
        let bR = isVD ? buildVDBinEdges(outDim: outEyeW, srcDim: srcEyeW) : buildBinEdges(outDim: outEyeW, srcDim: srcEyeW, center: FOVEA.cx[1])
        let bY = isVD ? buildVDBinEdges(outDim: outH, srcDim: srcEyeH) : buildBinEdges(outDim: outH, srcDim: srcEyeH, center: FOVEA.cy)
        guard let bufL = dev.makeBuffer(bytes: bL, length: bL.count * MemoryLayout<UInt16>.stride, options: .storageModeShared),
              let bufR = dev.makeBuffer(bytes: bR, length: bR.count * MemoryLayout<UInt16>.stride, options: .storageModeShared),
              let bufY = dev.makeBuffer(bytes: bY, length: bY.count * MemoryLayout<UInt16>.stride, options: .storageModeShared) else {
            return nil
        }
        binKey = key
        binIsVD = isVD
        bxLBuf = bufL; bxRBuf = bufR; byBuf = bufY
        return (bufL, bufR, bufY)
    }
    private func cachedNonSrgbView(for src: MTLTexture, targetFormat: MTLPixelFormat) -> MTLTexture? {
        if src.pixelFormat == targetFormat { return src }
        let key = ObjectIdentifier(src)
        texCacheLock.lock()
        if let hit = nonSrgbViews[key], hit.parent === src, hit.pixelFormat == targetFormat {
            texCacheLock.unlock()
            return hit
        }
        texCacheLock.unlock()
        guard let view = src.makeTextureView(pixelFormat: targetFormat) else { return nil }
        texCacheLock.lock()
        if nonSrgbViews.count >= 16 { nonSrgbViews.removeAll(keepingCapacity: true) }
        nonSrgbViews[key] = view
        texCacheLock.unlock()
        return view
    }
    private func isLinearPixelFormat(_ fmt: MTLPixelFormat) -> Bool {
        fmt == .rgba16Float || fmt == .rgba32Float || fmt == .bgra8Unorm_srgb || fmt == .rgba8Unorm_srgb
    }
    private func scaler(_ iw: Int, _ ih: Int, _ ow: Int, _ oh: Int, _ fmt: MTLPixelFormat) -> MTLFXSpatialScaler? {
        let k = "\(iw)x\(ih)>\(ow)x\(oh)/\(fmt.rawValue)"
        if let s = scalers[k] { return s }
        let d = MTLFXSpatialScalerDescriptor()
        d.inputWidth = iw; d.inputHeight = ih; d.outputWidth = ow; d.outputHeight = oh
        d.colorTextureFormat = fmt; d.outputTextureFormat = fmt
        d.colorProcessingMode = .perceptual
        guard MTLFXSpatialScalerDescriptor.supportsDevice(dev), let s = d.makeSpatialScaler(device: dev) else { return nil }
        if scalers.count > 6 { scalers.removeAll() }
        scalers[k] = s
        return s
    }

    /// Cuadro del juego (en memoria): lo sube a la GPU; si el juego lo dibujó más chico (escala de render) lo agranda con
    /// MetalFX; si se recortó el campo de visión lo ubica en su lugar (con el borde negro); y le achica el borde
    /// (foveated encoding, si está activado). Lo deja en pb, listo para codificar.
    /// rects: dónde va cada ojo dentro de la imagen completa de un ojo (x, y, ancho, alto, en 0..1)
    /// quads: paneles flotantes del juego (menú, HUD) que se dibujan encima, ya a la resolución del visor
    /// gpu: la memoria compartida vista por la GPU y dónde empieza el cuadro: la imagen se copia en la GPU directo desde
    /// ahí (sin pasar por el procesador: menos espera). Sin ella, se copia con el procesador.
    func warpPixels(_ ptr: UnsafeRawPointer, ew: Int, eh: Int, isRGBA: Bool, rects: [SIMD4<Float>], into pb: CVPixelBuffer,
                    quads: [GameQuad] = [], gpu: (MTLBuffer, Int)? = nil, skipMacUpscale: Bool = false,
                    onSourceRead: (() -> Void)? = nil, onComplete: ((Bool, Double) -> Void)? = nil) -> Bool {
        let fmt: MTLPixelFormat = isRGBA ? .rgba8Unorm : .bgra8Unorm
        let mode: MTLStorageMode = gpu != nil ? .private : .shared
        var qt: [(MTLTexture, GameQuad)] = []
        for (i, q) in quads.enumerated() where i < 8 {
            let qf: MTLPixelFormat = q.flags & 8 != 0 ? .rgba8Unorm : .bgra8Unorm
            guard let tx = tex(q.w, q.h, qf, [.shaderRead], mode, reuse: quadTex[i]) else { continue }
            quadTex[i] = tx
            if gpu == nil { tx.replace(region: MTLRegionMake2D(0, 0, q.w, q.h), mipmapLevel: 0, withBytes: q.pixels, bytesPerRow: q.w * 4) }
            qt.append((tx, q))
        }
        // Quad pixels share the slot and need the blit encoder below.
        let eyes = quads.isEmpty ? gpu.flatMap { buffer, offset in
            linearEyeViews(buffer, offset: offset, pitch: ew * 8, format: fmt, ew: ew, eh: eh)
        } : nil
        return warpCore(ew: ew, eh: eh, store: fmt, view: fmt, inMode: mode, rects: rects, into: pb, quads: qt,
                        skipMacUpscale: skipMacUpscale, onFilled: onSourceRead, onComplete: onComplete, linearEyes: eyes) { cb, e, inT in
            guard let g = gpu else {
                inT.replace(region: MTLRegionMake2D(0, 0, ew, eh), mipmapLevel: 0, withBytes: ptr + e * ew * 4, bytesPerRow: ew * 2 * 4)
                return
            }
            let (buf, off) = g
            guard let b = cb.makeBlitCommandEncoder() else { return }
            b.copy(from: buf, sourceOffset: off + e * ew * 4, sourceBytesPerRow: ew * 2 * 4, sourceBytesPerImage: ew * 2 * 4 * eh,
                   sourceSize: MTLSize(width: ew, height: eh, depth: 1), to: inT, destinationSlice: 0, destinationLevel: 0,
                   destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            if e == 0 {   // (los paneles, una vez)
                for (tx, q) in qt {
                    b.copy(from: buf, sourceOffset: q.offset, sourceBytesPerRow: q.w * 4, sourceBytesPerImage: q.w * 4 * q.h,
                           sourceSize: MTLSize(width: q.w, height: q.h, depth: 1), to: tx, destinationSlice: 0, destinationLevel: 0,
                           destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                }
            }
            b.endEncoding()
        }
    }
    private var quadTex: [MTLTexture?] = Array(repeating: nil, count: 8)
    // Shared-memory pixels are tightly packed. Neptune textures can have
    // padded rows, so preserve the original pitch for both eye views.
    private func linearEyeViews(_ buffer: MTLBuffer, offset: Int, pitch: Int, format: MTLPixelFormat,
                                ew: Int, eh: Int) -> [MTLTexture]? {
        guard buffer.storageMode == .shared, format == .rgba8Unorm || format == .bgra8Unorm,
              ew > 0, eh > 0, ew <= 2560, eh <= 2560, pitch >= ew * 8,
              offset + (eh - 1) * pitch + ew * 8 <= buffer.length else { return nil }
        let alignment = dev.minimumLinearTextureAlignment(for: format)
        guard offset.isMultiple(of: alignment), pitch.isMultiple(of: alignment),
              (ew * 4).isMultiple(of: alignment) else { return nil }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: ew, height: eh, mipmapped: false)
        td.storageMode = .shared
        td.usage = .shaderRead
        guard let left = buffer.makeTexture(descriptor: td, offset: offset, bytesPerRow: pitch),
              let right = buffer.makeTexture(descriptor: td, offset: offset + ew * 4, bytesPerRow: pitch) else { return nil }
        return [left, right]
    }

    /// Lo mismo, con el cuadro ya en la GPU (copia directa: una textura compartida con el juego, los dos ojos lado a lado)
    /// onSourceRead: se llama cuando la GPU terminó de copiar src (el juego ya puede volver a usar su textura)
    /// onComplete: si se provee, evita esperar sincrónicamente en la CPU (cb.waitUntilCompleted) y entrega el resultado cuando termina la GPU.
    /// skipMacUpscale: when true (Headset SGSR upscale enabled), skip MetalFX and encode directly at rendered size.
    @discardableResult
    func warpTexture(_ src: MTLTexture, ew: Int, eh: Int, rects: [SIMD4<Float>], into pb: CVPixelBuffer, quads: [GameQuad] = [],
                     skipMacUpscale: Bool = false, waitEvent: MTLSharedEvent? = nil, waitValue: UInt64 = 0,
                     onSourceRead: (() -> Void)? = nil, onComplete: ((Bool, Double) -> Void)? = nil) -> Bool {
        // (se lee como colores sin convertir, igual que los píxeles por memoria)
        let view: MTLPixelFormat = src.pixelFormat == .rgba8Unorm_srgb ? .rgba8Unorm : src.pixelFormat == .bgra8Unorm_srgb ? .bgra8Unorm : src.pixelFormat
        let isNv12 = CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let outW = CVPixelBufferGetWidth(pb), outH = CVPixelBufferGetHeight(pb)
        let fullCoverage = rects.count >= 2 && rects[0].z > 0.999 && rects[0].w > 0.999 && rects[1].z > 0.999 && rects[1].w > 0.999
        let vdFov = Foveator.vdFoveationActive
        let fovActive = FOVEA.on || vdFov
        let targetEyeW = FOVEA.on ? EYE : outW / 2
        let targetH = FOVEA.on ? SH : outH
        let needsMetalFX = !skipMacUpscale && (targetEyeW > ew + 8 || targetH > eh + 8)
        // Zero-blit single-pass fast path (both unfoveated SBS and foveated integer bx/by bin table dispatch):
        // sample directly from the shared game texture into NV12 without intermediate eyeIn blit, source pass, or mipmaps.
        let useBinFov = fovActive && !VRRecorder.shared.isRecording
        if isNv12 && (!fovActive || useBinFov) && quads.isEmpty && fullCoverage && !needsMetalFX && (outW % 4 == 0) && (outH % 2 == 0)
            && src.usage.contains(.shaderRead) && (useBinFov || src.pixelFormat == view || src.usage.contains(.pixelFormatView)) {
            if useBinFov, let bins = ensureBinTables(srcEyeW: ew, srcEyeH: eh, outEyeW: outW / 2, outH: outH) {
                let sTex = src
                if let nv12 = nv12Textures(for: pb, outW: outW, outH: outH),
                   let cb = queue.makeCommandBuffer() {
                    let ty = nv12.y, tuv = nv12.uv
                    if let waitEvent, waitValue > 0 { cb.encodeWaitForEvent(waitEvent, value: waitValue) }
                    var bArgs = BinFovArgs(eyeW: UInt32(outW / 2), eyeH: UInt32(outH),
                                           srcEyeW: UInt32(ew), srcEyeH: UInt32(eh))
                    let pipeToUse = isLinearPixelFormat(sTex.pixelFormat) ? sbsBinFovNv12LinearPipe : sbsBinFovNv12Pipe
                    dispatchNv12(cb, pipe: pipeToUse, w: outW, h: outH) { ce in
                        ce.setTexture(sTex, index: 0)
                        ce.setTexture(ty, index: 1)
                        ce.setTexture(tuv, index: 2)
                        ce.setBuffer(bins.0, offset: 0, index: 0)
                        ce.setBuffer(bins.1, offset: 0, index: 1)
                        ce.setBuffer(bins.2, offset: 0, index: 2)
                        ce.setBytes(&bArgs, length: MemoryLayout<BinFovArgs>.stride, index: 3)
                    }
                    let keepRefs: [AnyObject] = nv12.keep + [sTex]
                    if let onComplete {
                        cb.addCompletedHandler { [weak self] doneCb in
                            withExtendedLifetime(keepRefs) { }
                            defer { onSourceRead?() }
                            let gpuMs = doneCb.gpuEndTime > doneCb.gpuStartTime ? (doneCb.gpuEndTime - doneCb.gpuStartTime) * 1000 : 0
                            if let self {
                                if doneCb.status == .error {
                                    self.recordGpuError(gpuMs: gpuMs, error: doneCb.error)
                                    onComplete(false, gpuMs)
                                    return
                                }
                                self.recordSuccess(gpuMs: gpuMs, firstMessage: "[juego] Imagen del juego en la GPU: \(ew)x\(eh) por ojo → \(outW)x\(outH) (NV12 foveado fp16 directo por bins, sin blit ni mipmaps)")
                            }
                            onComplete(doneCb.status != .error, gpuMs)
                        }
                        cb.commit()
                        return true
                    }
                    cb.commit()
                    cb.waitUntilCompleted()
                    withExtendedLifetime(keepRefs) { }
                    onSourceRead?()
                    let gpuMs = cb.gpuEndTime > cb.gpuStartTime ? (cb.gpuEndTime - cb.gpuStartTime) * 1000 : 0
                    if cb.status == .error { recordGpuError(gpuMs: gpuMs, error: cb.error); return false }
                    recordSuccess(gpuMs: gpuMs, firstMessage: nil)
                    return true
                }
            }
            if !useBinFov, let sTex = cachedNonSrgbView(for: src, targetFormat: view) {
                if let nv12 = nv12Textures(for: pb, outW: outW, outH: outH),
                   let cb = queue.makeCommandBuffer() {
                    let ty = nv12.y, tuv = nv12.uv
                    if let waitEvent, waitValue > 0 { cb.encodeWaitForEvent(waitEvent, value: waitValue) }
                    var dims = SIMD4<UInt32>(UInt32(ew), UInt32(eh), UInt32(sTex.width), UInt32(sTex.height))
                    let pipeToUse = isLinearPixelFormat(sTex.pixelFormat) ? sbsNv12LinearPipe : sbsNv12Pipe
                    dispatchNv12(cb, pipe: pipeToUse, w: outW, h: outH) { ce in
                        ce.setTexture(sTex, index: 0)
                        ce.setTexture(ty, index: 1)
                        ce.setTexture(tuv, index: 2)
                        ce.setBytes(&dims, length: 16, index: 0)
                    }
                    let keepRefs: [AnyObject] = nv12.keep + [sTex]
                    if let onComplete {
                        cb.addCompletedHandler { [weak self] doneCb in
                            withExtendedLifetime(keepRefs) { }
                            defer { onSourceRead?() }
                            let gpuMs = doneCb.gpuEndTime > doneCb.gpuStartTime ? (doneCb.gpuEndTime - doneCb.gpuStartTime) * 1000 : 0
                            if let self {
                                if doneCb.status == .error {
                                    self.recordGpuError(gpuMs: gpuMs, error: doneCb.error)
                                    onComplete(false, gpuMs)
                                    return
                                }
                                self.recordSuccess(gpuMs: gpuMs, firstMessage: "[juego] Imagen del juego en la GPU: \(ew)x\(eh) por ojo → \(outW)x\(outH) (NV12 directo desde textura compartida, sin blit)")
                            }
                            onComplete(doneCb.status != .error, gpuMs)
                        }
                        cb.commit()
                        return true
                    }
                    cb.commit()
                    cb.waitUntilCompleted()
                    withExtendedLifetime(keepRefs) { }
                    onSourceRead?()
                    let gpuMs = cb.gpuEndTime > cb.gpuStartTime ? (cb.gpuEndTime - cb.gpuStartTime) * 1000 : 0
                    if cb.status == .error { recordGpuError(gpuMs: gpuMs, error: cb.error); return false }
                    recordSuccess(gpuMs: gpuMs, firstMessage: nil)
                    return true
                }
            }
        }
        var qt: [(MTLTexture, GameQuad)] = []   // (paneles flotantes: los sube el procesador, son chicos)
        for (i, q) in quads.enumerated() where i < 8 {
            let qf: MTLPixelFormat = q.flags & 8 != 0 ? .rgba8Unorm : .bgra8Unorm
            guard let tx = tex(q.w, q.h, qf, [.shaderRead], .shared, reuse: quadTex[i]) else { continue }
            quadTex[i] = tx
            tx.replace(region: MTLRegionMake2D(0, 0, q.w, q.h), mipmapLevel: 0, withBytes: q.pixels, bytesPerRow: q.w * 4)
            qt.append((tx, q))
        }
        // Foveation and cropped views can also read the original eye planes.
        // The compositor still applies the viewport, recording and mip passes.
        let eyes = isNv12 && quads.isEmpty && src.usage.contains(.shaderRead) ? src.buffer.flatMap {
            linearEyeViews($0, offset: src.bufferOffset, pitch: src.bufferBytesPerRow, format: src.pixelFormat, ew: ew, eh: eh)
        } : nil
        return warpCore(ew: ew, eh: eh, store: src.pixelFormat, view: view, inMode: .private, rects: rects, into: pb, quads: qt,
                        skipMacUpscale: skipMacUpscale, waitEvent: waitEvent, waitValue: waitValue,
                        onFilled: onSourceRead, onComplete: onComplete, linearEyes: eyes) { cb, e, inT in
            guard let b = cb.makeBlitCommandEncoder() else { return }
            b.copy(from: src, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: e * ew, y: 0, z: 0), sourceSize: MTLSize(width: ew, height: eh, depth: 1),
                   to: inT, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            b.endEncoding()
        }
    }
    func resetPixelBufferTextureCache() {
        texCacheLock.lock()
        nv12TexCache.removeAll(keepingCapacity: true)
        bgraTexCache.removeAll(keepingCapacity: true)
        nonSrgbViews.removeAll(keepingCapacity: true)
        texCacheLock.unlock()
    }

    private func nv12Textures(for pb: CVPixelBuffer, outW: Int, outH: Int) -> (y: MTLTexture, uv: MTLTexture, keep: [AnyObject])? {
        if let surf = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() {
            let sid = IOSurfaceGetID(surf)
            texCacheLock.lock()
            if let hit = nv12TexCache[sid], hit.w == outW, hit.h == outH {
                texCacheLock.unlock()
                return (hit.y, hit.uv, [pb, hit.y, hit.uv])
            }
            texCacheLock.unlock()
            let dy = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: outW, height: outH, mipmapped: false)
            dy.storageMode = .shared
            dy.usage = [.shaderWrite]
            let duv = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg8Unorm, width: outW / 2, height: outH / 2, mipmapped: false)
            duv.storageMode = .shared
            duv.usage = [.shaderWrite]
            if let ty = dev.makeTexture(descriptor: dy, iosurface: surf, plane: 0),
               let tuv = dev.makeTexture(descriptor: duv, iosurface: surf, plane: 1) {
                texCacheLock.lock()
                if nv12TexCache.count >= 16 { nv12TexCache.removeAll(keepingCapacity: true) }
                nv12TexCache[sid] = (outW, outH, ty, tuv)
                texCacheLock.unlock()
                return (ty, tuv, [pb, ty, tuv])
            }
        }
        var cvtY: CVMetalTexture?, cvtUV: CVMetalTexture?
        let ry = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, Self.nv12WriteAttrs, .r8Unorm, outW, outH, 0, &cvtY)
        let ruv = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, Self.nv12WriteAttrs, .rg8Unorm, outW / 2, outH / 2, 1, &cvtUV)
        guard ry == kCVReturnSuccess, ruv == kCVReturnSuccess, let cy = cvtY, let cuv = cvtUV,
              let ty = CVMetalTextureGetTexture(cy), let tuv = CVMetalTextureGetTexture(cuv) else {
            return nil
        }
        return (ty, tuv, [cy, cuv])
    }

    private func bgraTexture(for pb: CVPixelBuffer, outW: Int, outH: Int) -> (tex: MTLTexture, keep: [AnyObject])? {
        if let surf = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() {
            let sid = IOSurfaceGetID(surf)
            texCacheLock.lock()
            if let hit = bgraTexCache[sid], hit.w == outW, hit.h == outH {
                texCacheLock.unlock()
                return (hit.tex, [pb, hit.tex])
            }
            texCacheLock.unlock()
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: outW, height: outH, mipmapped: false)
            td.storageMode = .shared
            td.usage = [.renderTarget, .shaderWrite, .shaderRead]
            if let tex = dev.makeTexture(descriptor: td, iosurface: surf, plane: 0) {
                texCacheLock.lock()
                if bgraTexCache.count >= 16 { bgraTexCache.removeAll(keepingCapacity: true) }
                bgraTexCache[sid] = (outW, outH, tex)
                texCacheLock.unlock()
                return (tex, [pb, tex])
            }
        }
        var cvt: CVMetalTexture?
        let cr = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, outW, outH, 0, &cvt)
        guard cr == kCVReturnSuccess, let c = cvt, let dst = CVMetalTextureGetTexture(c) else { return nil }
        return (dst, [c])
    }

    private var eyeView: [MTLTexture?] = [nil, nil]
    /// store: formato de la imagen de cada ojo · view: cómo se lee (sin pasar de sRGB a lineal) · fill: la llena (en cb)
    /// inMode: memoria de la imagen de cada ojo (compartida si la llena la CPU; privada si la llena la GPU)
    private func dispatchNv12(_ cb: MTLCommandBuffer, pipe cp: MTLComputePipelineState, w: Int, h: Int, setup: (MTLComputeCommandEncoder) -> Void) {
        guard let ce = cb.makeComputeCommandEncoder() else { return }
        ce.setComputePipelineState(cp)
        setup(ce)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: w / 2, height: h / 2, depth: 1)
        ce.dispatchThreads(grid, threadsPerThreadgroup: tg)
        ce.endEncoding()
    }
    private func warpCore(ew: Int, eh: Int, store: MTLPixelFormat, view: MTLPixelFormat, inMode: MTLStorageMode, rects: [SIMD4<Float>], into pb: CVPixelBuffer,
                          quads: [(MTLTexture, GameQuad)] = [], skipMacUpscale: Bool = false, waitEvent: MTLSharedEvent? = nil, waitValue: UInt64 = 0,
                          onFilled: (() -> Void)? = nil, onComplete: ((Bool, Double) -> Void)? = nil,
                          linearEyes: [MTLTexture]? = nil, fill: (MTLCommandBuffer, Int, MTLTexture) -> Void) -> Bool {
        let fmt = view
        let outW = CVPixelBufferGetWidth(pb), outH = CVPixelBufferGetHeight(pb)
        let isNv12 = CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let fullCoverage = rects.count >= 2 && rects[0].z > 0.999 && rects[0].w > 0.999 && rects[1].z > 0.999 && rects[1].w > 0.999
        let vdFov = Foveator.vdFoveationActive
        let fovActive = FOVEA.on || vdFov
        let canDirectBinFov = isNv12 && fovActive && quads.isEmpty && fullCoverage && !VRRecorder.shared.isRecording && (outW % 4 == 0) && (outH % 2 == 0)
        let directEyesNv12 = isNv12 && !fovActive && quads.isEmpty && fullCoverage && (outW % 4 == 0) && (outH % 2 == 0)
        let directToDst = !isNv12 && !fovActive && outW == SW && outH == SH

        var keepRefs: [AnyObject] = []
        var dstBgra: MTLTexture? = nil
        var dstY: MTLTexture? = nil
        var dstUV: MTLTexture? = nil
        if isNv12 {
            guard let nv12 = nv12Textures(for: pb, outW: outW, outH: outH) else {
                fail("la imagen NV12 a codificar no se pudo usar en la GPU"); return false
            }
            dstY = nv12.y; dstUV = nv12.uv
            keepRefs = nv12.keep
        } else {
            guard let bgra = bgraTexture(for: pb, outW: outW, outH: outH) else {
                fail("la imagen a codificar no se pudo usar en la GPU"); return false
            }
            dstBgra = bgra.tex
            keepRefs = bgra.keep
        }

        // Blitted inputs can be released after the copy. Direct eye views
        // share the game slot until the scaling command buffer completes.
        guard let cb = queue.makeCommandBuffer(),
              let cbFill = linearEyes == nil ? queue.makeCommandBuffer() : cb else { fail("sin buffer de comandos"); return false }
        if let waitEvent, waitValue > 0 {
            cbFill.encodeWaitForEvent(waitEvent, value: waitValue)
            if cb !== cbFill { cb.encodeWaitForEvent(waitEvent, value: waitValue) }
        }
        var draw: [(MTLTexture, MTLViewport)] = []
        for e in 0..<2 {
            let r = rects[e]
            let tx = Int((r.x * Float(EYE)).rounded()), ty = Int((r.y * Float(SH)).rounded())
            let tw = max(16, Int((r.z * Float(EYE)).rounded())), th = max(16, Int((r.w * Float(SH)).rounded()))
            let inT: MTLTexture
            if let linearEyes {
                inT = linearEyes[e]
            } else {
                guard let inStore = tex(ew, eh, store, store == view ? [.shaderRead] : [.shaderRead, .pixelFormatView], inMode, reuse: eyeIn[e]) else { fail("no se pudo crear la imagen del ojo"); return false }
                eyeIn[e] = inStore
                fill(cbFill, e, inStore)
                if store != view && (eyeView[e] == nil || eyeView[e]?.parent !== inStore) { eyeView[e] = inStore.makeTextureView(pixelFormat: view) }
                guard let input = store == view ? inStore : eyeView[e] else { fail("no se pudo leer la imagen del ojo"); return false }
                inT = input
            }
            var use: MTLTexture = inT
            // Más chico de lo que va en pantalla: MetalFX lo agranda (a menos que se escale en el visor con SGSR)
            if !skipMacUpscale, tw > ew + 8 || th > eh + 8, let sc = scaler(ew, eh, tw, th, fmt),
               let up = tex(tw, th, fmt, sc.outputTextureUsage.union([.shaderRead, .renderTarget]), .private, reuse: eyeUp[e]) {
                eyeUp[e] = up
                sc.colorTexture = inT
                sc.outputTexture = up
                sc.inputContentWidth = ew; sc.inputContentHeight = eh
                sc.encode(commandBuffer: cb)
                sc.colorTexture = nil
                sc.outputTexture = nil
                use = up
                let msg = "\(ew)x\(eh) → \(tw)x\(th)"
                if msg != loggedUp { loggedUp = msg; print("[juego] Escala de render: el juego dibuja \(ew)x\(eh) por ojo y MetalFX lo agranda a \(tw)x\(th)") }
            }
            draw.append((use, MTLViewport(originX: Double(e * EYE + tx), originY: Double(ty), width: Double(tw), height: Double(th), znear: 0, zfar: 1)))
        }

        let directBinFovBins = (canDirectBinFov && draw.count == 2 &&
            draw[0].0.width == draw[1].0.width && draw[0].0.height == draw[1].0.height)
            ? ensureBinTables(srcEyeW: draw[0].0.width, srcEyeH: draw[0].0.height, outEyeW: outW / 2, outH: outH)
            : nil
        let directBinFov = directBinFovBins != nil
        let fullTex: MTLTexture? = (directToDst || directEyesNv12 || directBinFov) ? nil : source(SW, SH, .bgra8Unorm)
        if !(directToDst || directEyesNv12 || directBinFov) && fullTex == nil {
            fail("no se pudo crear la imagen completa")
            return false
        }

        if let onFilled { cbFill.addCompletedHandler { _ in onFilled() } }
        if linearEyes == nil { cbFill.commit() }

        if directBinFov, let bins = directBinFovBins, let ty = dstY, let tuv = dstUV {
            let pipeToUse = isLinearPixelFormat(draw[0].0.pixelFormat) ? eyesBinFovNv12LinearPipe : eyesBinFovNv12Pipe
            dispatchNv12(cb, pipe: pipeToUse, w: outW, h: outH) { ce in
                ce.setTexture(draw[0].0, index: 0)
                ce.setTexture(draw[1].0, index: 1)
                ce.setTexture(ty, index: 2)
                ce.setTexture(tuv, index: 3)
                ce.setBuffer(bins.0, offset: 0, index: 0)
                ce.setBuffer(bins.1, offset: 0, index: 1)
                ce.setBuffer(bins.2, offset: 0, index: 2)
            }
        } else if directEyesNv12, let ty = dstY, let tuv = dstUV {
            // Single compute pass: eyeL + eyeR -> Rec.709 video-range NV12 directly (zero intermediate BGRA texture, zero VideoToolbox conversion!)
            let pipeToUse = isLinearPixelFormat(draw[0].0.pixelFormat) ? eyesNv12LinearPipe : eyesNv12Pipe
            dispatchNv12(cb, pipe: pipeToUse, w: outW, h: outH) { ce in
                ce.setTexture(draw[0].0, index: 0)
                ce.setTexture(draw[1].0, index: 1)
                ce.setTexture(ty, index: 2)
                ce.setTexture(tuv, index: 3)
            }
        } else {
            let renderTarget: MTLTexture = directToDst ? dstBgra! : fullTex!
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = renderTarget
            rp.colorAttachments[0].loadAction = fullCoverage ? .dontCare : .clear
            rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            rp.colorAttachments[0].storeAction = .store
            if let enc = cb.makeRenderCommandEncoder(descriptor: rp) {
                enc.setRenderPipelineState(copyPipe)
                for (t, vp) in draw {
                    var isLin: UInt32 = isLinearPixelFormat(t.pixelFormat) ? 1 : 0
                    enc.setViewport(vp)
                    enc.setFragmentTexture(t, index: 0)
                    enc.setFragmentBytes(&isLin, length: 4, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                }
                if !quads.isEmpty {   // los paneles flotantes, proyectados en cada ojo (en su rectángulo)
                    enc.setRenderPipelineState(quadPipe)
                    for (e, (_, vp)) in draw.enumerated() {
                        enc.setViewport(vp)
                        for (tx, q) in quads {
                            let c = q.clip[e]
                            guard c.allSatisfy({ $0.w > 1e-3 }) else { continue }   // (alguna esquina detrás del ojo)
                            let v0: Float = q.flags & 4 != 0 ? 0 : 1, v1: Float = 1 - v0
                            var vs: [QuadVertex] = [QuadVertex(pos: c[0], uv: SIMD2(0, v0), pad: .zero), QuadVertex(pos: c[1], uv: SIMD2(1, v0), pad: .zero),
                                                    QuadVertex(pos: c[2], uv: SIMD2(0, v1), pad: .zero), QuadVertex(pos: c[3], uv: SIMD2(1, v1), pad: .zero)]
                            var fl = q.flags
                            enc.setVertexBytes(&vs, length: MemoryLayout<QuadVertex>.stride * 4, index: 0)
                            enc.setFragmentBytes(&fl, length: 4, index: 0)
                            enc.setFragmentTexture(tx, index: 0)
                            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                        }
                    }
                }
                enc.endEncoding()
            }
            var recDoneFovea: (() -> Void)? = nil
            if fovActive, let full = fullTex, VRRecorder.shared.isRecording {
                recDoneFovea = VRRecorder.shared.encodeLinearBgra(full, on: cb)
            }
            if isNv12, let full = fullTex, let ty = dstY, let tuv = dstUV {
                if fovActive || W != SW || H != SH {
                    if fovActive, let b = cb.makeBlitCommandEncoder() { b.generateMipmaps(for: full); b.endEncoding() }
                    var p = SIMD4<Float>(Float(W / 2), Float(H), Float(full.width / 2), Float(full.height))
                    dispatchNv12(cb, pipe: fovNv12Pipe, w: W, h: H) { ce in
                        ce.setTexture(full, index: 0)
                        ce.setTexture(vdFov ? vdLut : lut, index: 1)
                        ce.setTexture(ty, index: 2)
                        ce.setTexture(tuv, index: 3)
                        ce.setBytes(&p, length: 16, index: 0)
                    }
                } else {
                    dispatchNv12(cb, pipe: bgraNv12Pipe, w: W, h: H) { ce in
                        ce.setTexture(full, index: 0)
                        ce.setTexture(ty, index: 1)
                        ce.setTexture(tuv, index: 2)
                    }
                }
            } else if !directToDst, let full = fullTex, let dst = dstBgra {
                warp(cb, full, into: dst)
            }
            if let recDoneFovea {
                cb.addCompletedHandler { doneCb in
                    if doneCb.status != .error { recDoneFovea() }
                }
            }
        }
        let pathDesc = linearEyes != nil ? " (ojos en memoria compartida, sin blit)" : directEyesNv12 ? " (NV12 directo en GPU, sin copia BGRA)" : isNv12 ? " (NV12 en GPU)" : directToDst ? " (directo sin copia intermedia)" : ""
        if let onComplete {
            // Retain CVMetalTextures until GPU finishes writing output, then hand off asynchronously to VideoToolbox
            let fillRef = linearEyes == nil ? cbFill : nil
            cb.addCompletedHandler { [weak self] doneCb in
                withExtendedLifetime(keepRefs) { }
                let start = fillRef?.gpuStartTime ?? doneCb.gpuStartTime
                let gpuMs = doneCb.gpuEndTime > doneCb.gpuStartTime
                    ? (doneCb.gpuEndTime - (start > 0 ? min(start, doneCb.gpuStartTime) : doneCb.gpuStartTime)) * 1000 : 0
                if let self {
                    if doneCb.status == .error {
                        self.recordGpuError(gpuMs: gpuMs, error: doneCb.error)
                        onComplete(false, gpuMs)
                        return
                    }
                    self.recordSuccess(gpuMs: gpuMs, firstMessage: "[juego] Imagen del juego en la GPU: \(ew)x\(eh) por ojo → \(W)x\(H) para el visor\(pathDesc)")
                }
                onComplete(doneCb.status != .error, gpuMs)
            }
            cb.commit()
            return true
        }
        cb.commit()
        cb.waitUntilCompleted()
        withExtendedLifetime(keepRefs) { }
        let gpuMs = cb.gpuEndTime > cb.gpuStartTime ? (cb.gpuEndTime - min(cb.gpuStartTime, cbFill.gpuStartTime > 0 ? cbFill.gpuStartTime : cb.gpuStartTime)) * 1000 : 0
        if cb.status == .error { recordGpuError(gpuMs: gpuMs, error: cb.error); return false }
        recordSuccess(gpuMs: gpuMs, firstMessage: "[juego] Imagen del juego en la GPU: \(ew)x\(eh) por ojo → \(W)x\(H) para el visor\(pathDesc)")
        return true
    }
    private let statsLock = NSLock()
    private var okFrames = 0, failCount = 0, lastFail = ""
    private var _lastGpuMs = 0.0
    /// Lo que la GPU tardó en armar el último cuadro (ms)
    var lastGpuMs: Double {
        statsLock.lock(); defer { statsLock.unlock() }
        return _lastGpuMs
    }
    private func recordSuccess(gpuMs: Double, firstMessage: @autoclosure () -> String? = nil) {
        var msg: String? = nil
        statsLock.lock()
        _lastGpuMs = gpuMs
        okFrames += 1
        if okFrames == 1 { msg = firstMessage() }
        statsLock.unlock()
        if let msg { print(msg) }
    }
    private func recordGpuError(gpuMs: Double, error: Error?) {
        statsLock.lock()
        _lastGpuMs = gpuMs
        statsLock.unlock()
        fail("la GPU dio un error: \(error.map { "\($0)" } ?? "?")")
    }
    private func fail(_ why: String) {
        var countToPrint: Int? = nil
        statsLock.lock()
        failCount += 1
        if why != lastFail || failCount % 300 == 1 {
            lastFail = why
            countToPrint = failCount
        }
        statsLock.unlock()
        if let countToPrint { print("[juego] ERROR armando la imagen del juego: \(why) (\(countToPrint) veces)") }
    }
}

/// Opt-in per-eye Mac-side MTLFXFrameInterpolator VR FrameGen (`VR_METALFX_FRAMEGEN=0|1`,
/// `VRFrameGenMode.macOpticalFlow = 3`, default OFF). Uses two isolated per-eye `ew x eh`
/// `.private` interpolators with 2-frame history and auto-bypasses when GPU budget or native
/// game FPS is already near refresh rate (overridable with `OBELISK_VR_HOST_FG_FORCE=1`).
final class HostFrameGen: @unchecked Sendable {
    static let shared: HostFrameGen? = Foveator.shared.flatMap { HostFrameGen(device: $0.dev, queue: $0.queue) }

    private let dev: MTLDevice
    private let queue: MTLCommandQueue
    private let lock = NSLock()
    private var enabled: Bool
    private var curW = 0
    private var curH = 0
    private var curFmt: MTLPixelFormat = .invalid
    private var interps: [MTLFXFrameInterpolator?] = [nil, nil]
    private var hist0: [MTLTexture?] = [nil, nil]
    private var hist1: [MTLTexture?] = [nil, nil]
    private var outEye: [MTLTexture?] = [nil, nil]
    private var sbsOut: MTLTexture? = nil
    private var curIdx = 0
    private static let disengageStreakRequired = 12
    private static let engageStreakRequired = 8
    private static let bypassCooldownNs: UInt64 = 2_000_000_000
    private static let bypassGpuRatio = 0.72
    private static let resumeGpuRatio = 0.58
    private static let bypassFpsRatio = 0.92
    private static let resumeFpsRatio = 0.84

    var onModeChange: ((Int) -> Void)?
    private var hasHistory = false
    private var needResetHistory = true
    private var prevPoseId: UInt32 = 0
    private var lastFrameNs: UInt64 = 0
    private var lastInterpGpuMs: Double = 0
    private var lastToggleRev = 0
    private var inBypass = false
    private var overBudgetStreak = 0
    private var underBudgetStreak = 0
    private var bypassUntilNs: UInt64 = 0
    private var loggedBypass = false
    private var loggedActive = false

    private let toggleCache = WatchedFileCache<(mode: Int, rev: Int)>(
        path: "framegen-toggle.txt", initial: (-1, 0)
    ) { txt, _ in
        guard let txt else { return (-1, 0) }
        let parts = txt.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
        if parts.count >= 2, let mode = Int(parts[0]), let rev = Int(parts[1]), rev > 0 {
            return (max(0, min(3, mode)), rev)
        }
        return (-1, 0)
    }

    init?(device: MTLDevice, queue: MTLCommandQueue) {
        guard MTLFXFrameInterpolatorDescriptor.supportsDevice(device) else { return nil }
        self.dev = device
        self.queue = queue
        self.enabled = env["VR_METALFX_FRAMEGEN"] == "1"
        self.lastToggleRev = toggleCache.get().rev
    }

    var isEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return enabled
    }

    func setEnabled(_ on: Bool) {
        lock.lock()
        let changed = (enabled != on)
        enabled = on
        if !on && changed {
            releaseResourcesLocked()
            loggedActive = false
            loggedBypass = false
        }
        lock.unlock()
        if changed {
            print("[juego] Mac Optical Flow FrameGen: \(on ? "activado" : "apagado")")
        }
    }

    func pollConfig() -> Int? {
        let entry = toggleCache.get()
        guard entry.rev > 0 else { return nil }
        lock.lock()
        let changed = entry.rev != lastToggleRev
        let callback = changed ? onModeChange : nil
        if changed { lastToggleRev = entry.rev }
        lock.unlock()
        if changed {
            setEnabled(entry.mode == 3)
            callback?(entry.mode)
            return entry.mode
        }
        return nil
    }

    func resetHistory() {
        lock.lock()
        hasHistory = false
        needResetHistory = true
        prevPoseId = 0
        lastFrameNs = 0
        lock.unlock()
    }

    private func releaseResourcesLocked() {
        interps = [nil, nil]
        hist0 = [nil, nil]
        hist1 = [nil, nil]
        outEye = [nil, nil]
        sbsOut = nil
        curW = 0; curH = 0; curFmt = .invalid
        curIdx = 0
        hasHistory = false
        needResetHistory = true
        prevPoseId = 0
        lastFrameNs = 0
        lastInterpGpuMs = 0
        inBypass = false
        overBudgetStreak = 0
        underBudgetStreak = 0
        bypassUntilNs = 0
    }

    private func ensureResourcesLocked(ew: Int, eh: Int, fmt: MTLPixelFormat) -> Bool {
        if curW == ew && curH == eh && curFmt == fmt,
           interps[0] != nil, interps[1] != nil, sbsOut != nil {
            return true
        }
        releaseResourcesLocked()
        let d = MTLFXFrameInterpolatorDescriptor()
        d.colorTextureFormat = fmt
        d.outputTextureFormat = fmt
        d.depthTextureFormat = .invalid
        d.motionTextureFormat = .invalid
        d.uiTextureFormat = .invalid
        d.inputWidth = ew
        d.inputHeight = eh
        d.outputWidth = ew
        d.outputHeight = eh
        guard let iL = d.makeFrameInterpolator(device: dev),
              let iR = d.makeFrameInterpolator(device: dev) else {
            return false
        }
        let colorUsage = iL.colorTextureUsage.union([.shaderRead, .shaderWrite, .renderTarget])
        let outUsage = iL.outputTextureUsage.union([.shaderRead, .shaderWrite, .renderTarget])
        func makeEye(_ usage: MTLTextureUsage) -> MTLTexture? {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: ew, height: eh, mipmapped: false)
            td.storageMode = .private
            td.usage = usage
            return dev.makeTexture(descriptor: td)
        }
        let sbsDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: ew * 2, height: eh, mipmapped: false)
        sbsDesc.storageMode = .private
        sbsDesc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        guard let h0L = makeEye(colorUsage), let h0R = makeEye(colorUsage),
              let h1L = makeEye(colorUsage), let h1R = makeEye(colorUsage),
              let oL = makeEye(outUsage), let oR = makeEye(outUsage),
              let sbs = dev.makeTexture(descriptor: sbsDesc) else {
            return false
        }
        interps = [iL, iR]
        hist0 = [h0L, h0R]
        hist1 = [h1L, h1R]
        outEye = [oL, oR]
        sbsOut = sbs
        curW = ew; curH = eh; curFmt = fmt
        return true
    }

    func prepareAndInterpolate(src: MTLTexture, ew: Int, eh: Int, poseId: UInt32,
                               waitEvent: MTLSharedEvent?, waitValue: UInt64,
                               onSourceRead: (() -> Void)? = nil) -> (texture: MTLTexture, poseId: UInt32)? {
        var committed = false
        defer { if !committed { onSourceRead?() } }
        lock.lock(); defer { lock.unlock() }
        guard enabled, ew >= 64, eh >= 64, src.width >= ew * 2, src.height >= eh else { return nil }
        let viewFmt: MTLPixelFormat
        switch src.pixelFormat {
        case .rgba8Unorm, .rgba8Unorm_srgb: viewFmt = .rgba8Unorm
        case .bgra8Unorm, .bgra8Unorm_srgb: viewFmt = .bgra8Unorm
        default: return nil
        }

        let now = DispatchTime.now().uptimeNanoseconds
        let periodNs = 1_000_000_000.0 / Double(max(FPS, 30))
        let warpNs = Double(AdaptiveRelease.shared.hostWarpNs)
        let hostWarpNs = warpNs > 0 ? warpNs : ((Foveator.shared?.lastGpuMs ?? 0) * 1_000_000.0)
        let hostGpuNs = hostWarpNs + lastInterpGpuMs * 1_000_000.0
        let gameFps = Perf.shared.currentGameFps
        let realPeriodNs = gameFps > 5.0 ? max(periodNs, 1_000_000_000.0 / gameFps) : periodNs
        if !METALFX_FRAMEGEN_FORCE {
            let isOverBudget = hostGpuNs > Self.bypassGpuRatio * realPeriodNs || gameFps >= Self.bypassFpsRatio * Double(FPS)
            let isComfortablyUnder = hostGpuNs <= Self.resumeGpuRatio * realPeriodNs && gameFps < Self.resumeFpsRatio * Double(FPS)
            if !inBypass {
                if isOverBudget {
                    overBudgetStreak += 1
                    underBudgetStreak = 0
                } else {
                    overBudgetStreak = 0
                }
                if overBudgetStreak >= Self.disengageStreakRequired {
                    inBypass = true
                    bypassUntilNs = now + Self.bypassCooldownNs
                    overBudgetStreak = 0
                    underBudgetStreak = 0
                    hasHistory = false
                    needResetHistory = true
                    prevPoseId = 0
                    lastFrameNs = now
                    if !loggedBypass {
                        loggedBypass = true
                        loggedActive = false
                        print("[juego] Mac Optical Flow FrameGen en bypass automático (hostGpuMs=\(String(format: "%.2f", hostGpuNs / 1e6)), gameFps=\(Int(gameFps.rounded()))/\(FPS))")
                    }
                    return nil
                }
            } else {
                if isComfortablyUnder {
                    underBudgetStreak += 1
                    overBudgetStreak = 0
                } else {
                    underBudgetStreak = 0
                }
                if now >= bypassUntilNs && underBudgetStreak >= Self.engageStreakRequired {
                    inBypass = false
                    underBudgetStreak = 0
                    overBudgetStreak = 0
                    hasHistory = false
                    needResetHistory = true
                    prevPoseId = 0
                } else {
                    return nil
                }
            }
        }

        guard ensureResourcesLocked(ew: ew, eh: eh, fmt: viewFmt),
              let iL = interps[0], let iR = interps[1],
              let sbs = sbsOut else { return nil }
        let curr = curIdx == 0 ? hist0 : hist1
        let prev = curIdx == 0 ? hist1 : hist0
        guard let cL = curr[0], let cR = curr[1],
              let pL = prev[0], let pR = prev[1],
              let oL = outEye[0], let oR = outEye[1],
              let cb = queue.makeCommandBuffer() else { return nil }

        if let waitEvent, waitValue > 0 {
            cb.encodeWaitForEvent(waitEvent, value: waitValue)
        }
        guard let blitIn = cb.makeBlitCommandEncoder() else { return nil }
        let eyeSize = MTLSize(width: ew, height: eh, depth: 1)
        blitIn.copy(from: src, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: eyeSize,
                    to: cL, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blitIn.copy(from: src, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: ew, y: 0, z: 0), sourceSize: eyeSize,
                    to: cR, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blitIn.endEncoding()

        if !hasHistory {
            cb.addCompletedHandler { _ in onSourceRead?() }
            cb.commit()
            committed = true
            hasHistory = true
            needResetHistory = true
            prevPoseId = poseId
            curIdx = 1 - curIdx
            lastFrameNs = now
            return nil
        }

        let rawDt = (lastFrameNs > 0 && now > lastFrameNs) ? Double(now - lastFrameNs) / 1e9 : (1.0 / Double(max(FPS, 30)))
        let dtSec = Float(min(0.1, max(1.0 / 240.0, rawDt)))
        let aspect = Float(ew) / Float(max(eh, 1))
        let pairs: [(MTLFXFrameInterpolator, MTLTexture, MTLTexture, MTLTexture)] = [
            (iL, cL, pL, oL),
            (iR, cR, pR, oR)
        ]
        for (interp, curTex, prevTex, outTex) in pairs {
            interp.colorTexture = curTex
            interp.prevColorTexture = prevTex
            interp.outputTexture = outTex
            interp.deltaTime = dtSec
            interp.nearPlane = 0.05
            interp.farPlane = 1000.0
            interp.fieldOfView = 90.0
            interp.aspectRatio = aspect
            interp.shouldResetHistory = needResetHistory
            interp.encode(commandBuffer: cb)
            interp.colorTexture = nil
            interp.prevColorTexture = nil
            interp.outputTexture = nil
        }

        guard let blitOut = cb.makeBlitCommandEncoder() else { return nil }
        blitOut.copy(from: oL, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: eyeSize,
                     to: sbs, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blitOut.copy(from: oR, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: eyeSize,
                     to: sbs, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: ew, y: 0, z: 0))
        blitOut.endEncoding()
        cb.addCompletedHandler { [weak self] doneCb in
            defer { onSourceRead?() }
            if doneCb.status != .error && doneCb.gpuEndTime > doneCb.gpuStartTime {
                let ms = (doneCb.gpuEndTime - doneCb.gpuStartTime) * 1000.0
                if let self {
                    self.lock.lock()
                    self.lastInterpGpuMs = self.lastInterpGpuMs > 0 ? (self.lastInterpGpuMs * 0.75 + ms * 0.25) : ms
                    self.lock.unlock()
                }
            }
        }
        cb.commit()
        committed = true

        let interpPoseId = prevPoseId
        prevPoseId = poseId
        curIdx = 1 - curIdx
        needResetHistory = false
        lastFrameNs = now
        if !loggedActive {
            loggedActive = true
            loggedBypass = false
            print("[juego] Mac Optical Flow FrameGen activo (\(ew)x\(eh) por ojo)")
        }
        return (sbs, interpPoseId)
    }
}

// The socket can close or renegotiate while a Metal completion still
// owns a slot. Keep its state word mapped through the final release.
final class FrameMapping {
    let base: UnsafeMutableRawPointer
    let length: Int
    init(_ base: UnsafeMutableRawPointer, length: Int) { self.base = base; self.length = length }
    deinit { munmap(base, length) }
}

/// Libera una sola vez un lugar de la memoria compartida (lo puede pedir la GPU al terminar de copiar, o el hilo que
/// recibe el cuadro)
final class SlotRelease {
    private let state: UnsafeMutablePointer<Int32>, lock = NSLock()
    private var done = false
    private let mapping: FrameMapping
    init(_ state: UnsafeMutablePointer<Int32>, mapping: FrameMapping) {
        self.state = state
        self.mapping = mapping
    }
    deinit { fire() }
    func fire() {
        lock.lock(); defer { lock.unlock() }
        if done { return }
        done = true
        OSMemoryBarrier()
        state.pointee = 0
    }
}
/// Copia directa: abre las texturas que el juego comparte (DXMT las registra en el sistema con un nombre)
enum GpuShare {
    private typealias LookUp = @convention(c) (mach_port_t, UnsafePointer<CChar>, UnsafeMutablePointer<mach_port_t>) -> kern_return_t
    private typealias AllocFn = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer?
    private typealias InitFn = @convention(c) (UnsafeMutableRawPointer, Selector, mach_port_t) -> UnsafeMutableRawPointer?
    static func open(_ name: String, device: MTLDevice) -> MTLTexture? {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "bootstrap_look_up") else { print("[juego] Copia directa: no está bootstrap_look_up"); return nil }
        var bp: mach_port_t = 0
        guard task_get_special_port(mach_task_self_, TASK_BOOTSTRAP_PORT, &bp) == KERN_SUCCESS else { return nil }
        var port: mach_port_t = 0
        let kr = name.withCString { unsafeBitCast(sym, to: LookUp.self)(bp, $0, &port) }
        guard kr == KERN_SUCCESS, port != 0 else { print("[juego] Copia directa: no encontré «\(name)» (\(kr))"); return nil }
        guard let cls = NSClassFromString("MTLSharedTextureHandle"),
              let am = class_getClassMethod(cls, NSSelectorFromString("alloc")),
              let im = class_getInstanceMethod(cls, NSSelectorFromString("initWithMachPort:")) else { print("[juego] Copia directa: esta versión de macOS no permite abrir la textura"); return nil }
        guard let raw = unsafeBitCast(method_getImplementation(am), to: AllocFn.self)(cls, NSSelectorFromString("alloc")),
              let h = unsafeBitCast(method_getImplementation(im), to: InitFn.self)(raw, NSSelectorFromString("initWithMachPort:"), port) else { return nil }
        let handle = Unmanaged<MTLSharedTextureHandle>.fromOpaque(h).takeRetainedValue()
        return device.makeSharedTexture(handle: handle)
    }
}
/// Port of vrhost::AdaptiveRelease (--frames-in-flight auto): schedules slot release for GPU-bound games
/// and applies encode-headroom backoff when frames are superseded faster than the encoder drains them.
final class AdaptiveRelease: @unchecked Sendable {
    static let shared = AdaptiveRelease()
    static let window = 9
    static let minSamples = 3
    static let baseMarginNs: UInt64 = 2_000_000
    static let minThrottleNs: UInt64 = 4_000_000
    static let maxThrottleNs: UInt64 = 16_000_000
    static let maxHoldNs: UInt64 = 16_000_000
    static let idleResetNs: UInt64 = 500_000_000
    static let baseProbeAfter: UInt32 = 8
    static let maxProbeAfter: UInt32 = 64
    static let probeConfirmFrames: UInt32 = 3
    static let supDecay: Double = 0.85
    static let supTrigger: Double = 1.45

    private struct Rel { var id: UInt64 = 0; var t: UInt64 = 0 }
    private struct RingWindow {
        private typealias Storage9 = (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)
        private var ring: Storage9 = (0, 0, 0, 0, 0, 0, 0, 0, 0)
        private var sorted: Storage9 = (0, 0, 0, 0, 0, 0, 0, 0, 0)
        var n = 0, pos = 0

        @inline(__always)
        private static func get(_ s: Storage9, _ i: Int) -> UInt64 {
            withUnsafeBytes(of: s) { $0.load(fromByteOffset: i * 8, as: UInt64.self) }
        }
        @inline(__always)
        private static func set(_ s: inout Storage9, _ i: Int, _ val: UInt64) {
            withUnsafeMutableBytes(of: &s) { $0.storeBytes(of: val, toByteOffset: i * 8, as: UInt64.self) }
        }

        mutating func push(_ x: UInt64) {
            if n < AdaptiveRelease.window {
                Self.set(&ring, pos, x)
                pos = (pos + 1) % AdaptiveRelease.window
                var i = n
                while i > 0 {
                    let prev = Self.get(sorted, i - 1)
                    if prev <= x { break }
                    Self.set(&sorted, i, prev)
                    i -= 1
                }
                Self.set(&sorted, i, x)
                n += 1
            } else {
                let old = Self.get(ring, pos)
                Self.set(&ring, pos, x)
                pos = (pos + 1) % AdaptiveRelease.window
                if x == old { return }
                var idx = 0
                while idx < AdaptiveRelease.window && Self.get(sorted, idx) != old {
                    idx += 1
                }
                if x < old {
                    while idx > 0 {
                        let prev = Self.get(sorted, idx - 1)
                        if prev <= x { break }
                        Self.set(&sorted, idx, prev)
                        idx -= 1
                    }
                    Self.set(&sorted, idx, x)
                } else {
                    while idx + 1 < AdaptiveRelease.window {
                        let nxt = Self.get(sorted, idx + 1)
                        if nxt >= x { break }
                        Self.set(&sorted, idx, nxt)
                        idx += 1
                    }
                    Self.set(&sorted, idx, x)
                }
            }
        }
        func median() -> UInt64 {
            guard n > 0 else { return 0 }
            return Self.get(sorted, n / 2)
        }
        func spread() -> UInt64 {
            guard n >= AdaptiveRelease.minSamples else { return 0 }
            return Self.get(sorted, (3 * n) / 4) - Self.get(sorted, n / 4)
        }
    }

    let enabled: Bool = env["OBELISK_ADAPTIVE_RELEASE"] != "0"
    private let lock = NSLock()
    private var rel = [Rel](repeating: Rel(), count: 16)
    private var cpu = RingWindow()
    private var gpu = RingWindow()
    private var hostWarp = RingWindow()
    private var inPeriod = RingWindow()
    private var encPeriod = RingWindow()
    private var encDur = RingWindow()
    private var lastId: UInt64 = 0, lastRelId: UInt64 = 0
    private var lastCopied: UInt64 = 0, lastRelT: UInt64 = 0, lastFrameT: UInt64 = 0
    private var lastSupT: UInt64 = 0, lastBackoffT: UInt64 = 0, lastEncodedT: UInt64 = 0
    private var lastEncPeriod: UInt64 = 0, lastEncDur: UInt64 = 0
    private var throttle: UInt64 = 0
    private var supPressure: Double = 0.0
    private var cleanStreak: UInt32 = 0, probeClean: UInt32 = 0
    private var probeAfter: UInt32 = AdaptiveRelease.baseProbeAfter
    private var probing = false
    private var hasRel = false, hasFrameT = false, hasSupT = false, hasBackoffT = false, hasEncodedT = false

    func reset() {
        lock.lock(); defer { lock.unlock() }
        resetSessionLocked()
    }

    private func resetSessionLocked() {
        rel = [Rel](repeating: Rel(), count: rel.count)
        cpu = RingWindow()
        gpu = RingWindow()
        hostWarp = RingWindow()
        inPeriod = RingWindow()
        encPeriod = RingWindow()
        encDur = RingWindow()
        lastId = 0; lastRelId = 0
        lastCopied = 0; lastRelT = 0; lastFrameT = 0
        lastSupT = 0; lastBackoffT = 0; lastEncodedT = 0
        lastEncPeriod = 0; lastEncDur = 0
        hasRel = false; hasFrameT = false; hasSupT = false; hasEncodedT = false
        resetThrottleLocked()
    }

    func released(id: UInt64, t: UInt64) {
        lock.lock(); defer { lock.unlock() }
        if hasRel && id < lastRelId && ((lastRelId - id) > 1000 || (t > lastRelT && (t - lastRelT) >= Self.idleResetNs)) {
            resetSessionLocked()
        }
        rel[Int(id % UInt64(rel.count))] = Rel(id: id, t: t)
        if !hasRel || id >= lastRelId {
            lastRelId = id
            lastRelT = t
            hasRel = true
        }
    }

    func frame(id: UInt64, submit: UInt64, copied: UInt64, hostGpuNs: UInt64 = 0) {
        lock.lock(); defer { lock.unlock() }
        guard copied >= submit else { return }
        if hasFrameT && copied > lastFrameT && (copied - lastFrameT) >= Self.idleResetNs {
            resetThrottleLocked()
            lastId = 0
            lastCopied = 0
        } else if lastId != 0 && id < lastId && (lastId - id) > 1000 {
            resetSessionLocked()
        }
        if id > lastId {
            let r = rel[Int(id % UInt64(rel.count))]
            if r.id == id && submit >= r.t {
                cpu.push(submit - r.t)
            }
            let g = lastCopied != 0 ? (copied >= max(submit, lastCopied) ? copied - max(submit, lastCopied) : 0) : (copied - submit)
            gpu.push(g)
            hostWarp.push(hostGpuNs > 0 ? hostGpuNs : (copied - submit))
            lastId = id
            lastCopied = copied
        }
        arrivedLocked(copied)
    }

    func arrived(t: UInt64) {
        lock.lock(); defer { lock.unlock() }
        arrivedLocked(t)
    }

    private func arrivedLocked(_ t: UInt64) {
        if hasFrameT && t > lastFrameT {
            let dt = t - lastFrameT
            if dt >= Self.idleResetNs {
                resetThrottleLocked()
            } else {
                inPeriod.push(dt)
            }
        }
        lastFrameT = t
        hasFrameT = true
        onCleanFrameLocked()
    }

    func superseded(t: UInt64, count: UInt64 = 1) {
        guard count > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        if throttle == 0 && hasSupT && t > lastSupT && (t - lastSupT) >= Self.idleResetNs {
            supPressure = 0.0
        }
        lastSupT = t
        hasSupT = true
        supPressure += Double(min(count, 8))
        cleanStreak = 0

        if throttle == 0 {
            if supPressure < Self.supTrigger { return }
            var base: UInt64 = Self.minThrottleNs
            if encDur.n > 0 {
                base = max(encDur.n >= Self.minSamples ? encDur.median() : 0, lastEncDur)
            } else if encPeriod.n >= Self.minSamples {
                base = min(Self.maxThrottleNs, max(encPeriod.median(), lastEncPeriod))
            } else if hostWarp.n >= Self.minSamples {
                base = hostWarp.median()
            }
            let step = max(Self.baseMarginNs, base / 6)
            throttle = min(Self.maxThrottleNs, max(Self.minThrottleNs, base + step))
            lastBackoffT = t; hasBackoffT = true
            probing = false; probeClean = 0; supPressure = 0.5
            return
        }

        if probing {
            let encTarget = encDur.n >= Self.minSamples ? (encDur.median() + 1_000_000) : 0
            let bump = max(1_500_000, throttle / 5)
            throttle = min(Self.maxThrottleNs, max(throttle + bump, encTarget))
            probeAfter = min(probeAfter * 2, Self.maxProbeAfter)
            probing = false; probeClean = 0
            lastBackoffT = t; hasBackoffT = true; supPressure = 0.5
            return
        }

        let cooled = !hasBackoffT || (t > lastBackoffT && (t - lastBackoffT) >= max(throttle, 10_000_000))
        if cooled && supPressure >= 1.0 {
            let inc = max(1_500_000, throttle / 6)
            var target = throttle + inc
            if encDur.n > 0 {
                let e = max(encDur.n >= Self.minSamples ? encDur.median() : 0, lastEncDur)
                target = max(target, e + Self.baseMarginNs)
            } else if encPeriod.n >= Self.minSamples {
                let e = min(Self.maxThrottleNs, max(encPeriod.median(), lastEncPeriod))
                target = max(target, e + Self.baseMarginNs)
            } else if hostWarp.n >= Self.minSamples {
                target = max(target, hostWarp.median() + Self.baseMarginNs)
            }
            throttle = min(Self.maxThrottleNs, target)
            lastBackoffT = t; hasBackoffT = true; supPressure = 0.5
        }
    }

    func encoded(t: UInt64, durationNs: UInt64 = 0) {
        lock.lock(); defer { lock.unlock() }
        if hasEncodedT && t > lastEncodedT {
            let dt = t - lastEncodedT
            if dt < Self.idleResetNs {
                lastEncPeriod = dt
                encPeriod.push(dt)
            }
        }
        lastEncodedT = t; hasEncodedT = true
        if durationNs > 0 && durationNs < Self.idleResetNs {
            lastEncDur = durationNs
            encDur.push(durationNs)
        }
        if !hasFrameT { onCleanFrameLocked() }
    }

    func resetThrottle() {
        lock.lock(); resetThrottleLocked(); lock.unlock()
    }

    private func resetThrottleLocked() {
        throttle = 0; supPressure = 0.0; cleanStreak = 0; probeClean = 0
        probeAfter = Self.baseProbeAfter; probing = false; hasBackoffT = false
    }

    func releaseTime(issued: UInt64) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return releaseTimeLocked(issued: issued)
    }

    func recommendedHoldNs(issued: UInt64? = nil, now: UInt64) -> UInt64 {
        guard enabled else { return 0 }
        lock.lock(); defer { lock.unlock() }
        let effIssued = issued ?? lastRelId
        let target = releaseTimeLocked(issued: effIssued)
        guard target > now else { return 0 }
        return min(Self.maxHoldNs, target - now)
    }

    private func releaseTimeLocked(issued: UInt64) -> UInt64 {
        var target: UInt64 = 0
        if gpuBoundLocked() {
            let c = cpu.median(), g = hostWarp.median()
            var done = lastCopied
            if issued > lastId {
                let span = UInt64(rel.count)
                let lo = issued >= span ? max(lastId + 1, issued - span + 1) : (lastId + 1)
                for id in lo...issued {
                    let r = rel[Int(id % span)]
                    if r.id != id { continue }
                    done = max(r.t + c, done) + g
                }
            }
            let sub = c + marginLocked()
            target = done > sub ? (done - sub) : 0
        }
        if throttle > 0 && issued > 0 {
            let r = rel[Int(issued % UInt64(rel.count))]
            if r.id == issued {
                target = max(target, r.t + throttle)
            } else if hasRel {
                target = max(target, lastRelT + throttle)
            }
        }
        return target
    }

    private func gpuBoundLocked() -> Bool {
        cpu.n >= Self.minSamples && hostWarp.n >= Self.minSamples && lastCopied != 0 &&
            hostWarp.median() > cpu.median() + marginLocked()
    }
    private func marginLocked() -> UInt64 { Self.baseMarginNs + (cpu.spread() + hostWarp.spread()) / 2 }

    var gpuBound: Bool { lock.lock(); defer { lock.unlock() }; return gpuBoundLocked() }
    var cpuNs: UInt64 { lock.lock(); defer { lock.unlock() }; return cpu.n >= Self.minSamples ? cpu.median() : 0 }
    var gpuNs: UInt64 { lock.lock(); defer { lock.unlock() }; return gpu.n >= Self.minSamples ? gpu.median() : 0 }
    var hostWarpNs: UInt64 { lock.lock(); defer { lock.unlock() }; return hostWarp.n >= Self.minSamples ? hostWarp.median() : 0 }
    var marginNs: UInt64 { lock.lock(); defer { lock.unlock() }; return marginLocked() }
    var throttleNs: UInt64 { lock.lock(); defer { lock.unlock() }; return throttle }
    var throttled: Bool { lock.lock(); defer { lock.unlock() }; return throttle > 0 }
    var probeInterval: UInt32 { lock.lock(); defer { lock.unlock() }; return probeAfter }
    var encodeNs: UInt64 {
        lock.lock(); defer { lock.unlock() }
        if encDur.n >= Self.minSamples { return encDur.median() }
        if encPeriod.n >= Self.minSamples { return encPeriod.median() }
        return 0
    }
    var lastReleasedId: UInt64 { lock.lock(); defer { lock.unlock() }; return lastRelId }

    private func onCleanFrameLocked() {
        supPressure *= Self.supDecay
        if supPressure < 1e-4 { supPressure = 0.0 }
        if throttle == 0 { return }
        if probing {
            probeClean += 1
            if probeClean >= Self.probeConfirmFrames {
                probing = false; probeClean = 0
                probeAfter = max(Self.probeConfirmFrames, probeAfter / 2)
                cleanStreak = probeAfter
            } else {
                return
            }
        } else if cleanStreak < Self.maxProbeAfter * 4 {
            cleanStreak += 1
        }
        if cleanStreak < probeAfter { return }

        let encTarget = encDur.n >= Self.minSamples ? (encDur.median() + 1_000_000) : 0
        var next = throttle
        if encTarget > 0 && throttle > encTarget + 1_000_000 {
            let step = max(1_500_000, (throttle - encTarget) / 2)
            next = max(encTarget, throttle > step ? throttle - step : 0)
            cleanStreak = probeAfter; probing = false; probeClean = 0
        } else if encTarget > 0 && throttle + 500_000 >= encTarget && cleanStreak < Self.baseProbeAfter * 2 {
            return
        } else {
            let step = encTarget > 0 ? UInt64(1_000_000) : max(1_500_000, throttle / 6)
            next = throttle > step ? throttle - step : 0
            if next < Self.minThrottleNs { next = 0 }
            cleanStreak = 0; probing = next > 0; probeClean = 0
        }
        throttle = next
        if throttle == 0 {
            probeAfter = Self.baseProbeAfter; probing = false; probeClean = 0; cleanStreak = 0; supPressure = 0.0
        }
    }
}

/// Copia directa para el motor Linux (voile-lkd / Neptune): recibe descriptores 'NVRD' v1 (shm fd) y v2 (IOSurface + MTLSharedEvent Mach ports).
enum NeptuneShare {
    struct OpenResult {
        let texture: MTLTexture
        let waitEvent: MTLSharedEvent?
        let waitValue: UInt64
    }
    private struct Msg {
        var magic: UInt32 = 0
        var version: UInt32 = 0
        var token: UInt64 = 0
        var width: UInt32 = 0
        var height: UInt32 = 0
        var dxgiFormat: UInt32 = 0
        var reserved: UInt32 = 0
        var stride: UInt64 = 0
        var size: UInt64 = 0
        var offset: UInt64 = 0
    }
    private struct MsgV2 {
        var magic: UInt32 = 0
        var version: UInt32 = 0
        var token: UInt64 = 0
        var width: UInt32 = 0
        var height: UInt32 = 0
        var dxgiFormat: UInt32 = 0
        var flags: UInt32 = 0
        var iosurfaceId: UInt32 = 0
        var reserved: UInt32 = 0
        var machToken: UInt64 = 0
        var initialVal: UInt64 = 0
        var stride: UInt64 = 0
        var size: UInt64 = 0
    }
    private struct Entry {
        let base: UnsafeMutableRawPointer?
        let mappedSize: Int
        let delta: Int
        let width: Int
        let height: Int
        let dxgiFormat: UInt32
        let stride: Int
        let iosurfaceId: UInt32
        let machToken: UInt64
        let initialVal: UInt64
        let flags: UInt32
    }
    private struct MachStash {
        var iosurfPort: mach_port_t
        var eventPort: mach_port_t
        var flags: UInt32
    }
    private typealias BootstrapRegister2Fn = @convention(c) (mach_port_t, UnsafePointer<CChar>, mach_port_t, UInt64) -> kern_return_t
    private typealias NewSharedEventMachFn = @convention(c) (AnyObject, Selector, mach_port_t) -> UnsafeMutableRawPointer?
    private typealias SharedTexAllocFn = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer?
    private typealias SharedTexInitFn = @convention(c) (UnsafeMutableRawPointer, Selector, mach_port_t) -> UnsafeMutableRawPointer?

    private static let cond = NSCondition()
    private static var entries: [String: Entry] = [:]
    private static var order: [String] = []
    private static var machPorts: [UInt64: MachStash] = [:]
    private static var machPortOrder: [UInt64] = []
    private static let maxMachPorts = 64
    private static var started = false
    static let socketPath = "/tmp/obelisk-vr-dmtx-\(getuid()).sock"
    static let machServiceName = "com.obelisk.vr.dmtx.\(getuid())"

    static func start() {
        cond.lock()
        if started { cond.unlock(); return }
        started = true
        cond.unlock()
        Thread.detachNewThread { runMachServer() }
        Thread.detachNewThread { runServer() }
    }

    private static func deallocSendPort(_ port: mach_port_t) {
        guard port != mach_port_t(MACH_PORT_NULL), port != ~mach_port_t(0) else { return }
        var refs: mach_port_urefs_t = 0
        if mach_port_get_refs(mach_task_self_, port, MACH_PORT_RIGHT_SEND, &refs) == KERN_SUCCESS, refs > 0 {
            mach_port_deallocate(mach_task_self_, port)
            return
        }
        var deadRefs: mach_port_urefs_t = 0
        if mach_port_get_refs(mach_task_self_, port, MACH_PORT_RIGHT_DEAD_NAME, &deadRefs) == KERN_SUCCESS, deadRefs > 0 {
            mach_port_deallocate(mach_task_self_, port)
        }
    }

    private static func runMachServer() {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "bootstrap_register2") else { return }
        var recvPort: mach_port_t = 0
        guard mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &recvPort) == KERN_SUCCESS else { return }
        guard mach_port_insert_right(mach_task_self_, recvPort, recvPort, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS else {
            mach_port_mod_refs(mach_task_self_, recvPort, MACH_PORT_RIGHT_RECEIVE, -1)
            return
        }
        var bp: mach_port_t = 0
        guard task_get_special_port(mach_task_self_, TASK_BOOTSTRAP_PORT, &bp) == KERN_SUCCESS,
              bp != mach_port_t(MACH_PORT_NULL) else {
            mach_port_deallocate(mach_task_self_, recvPort)
            mach_port_mod_refs(mach_task_self_, recvPort, MACH_PORT_RIGHT_RECEIVE, -1)
            return
        }
        let regFn = unsafeBitCast(sym, to: BootstrapRegister2Fn.self)
        let kr = machServiceName.withCString { regFn(bp, $0, recvPort, 0) }
        mach_port_deallocate(mach_task_self_, bp)
        guard kr == KERN_SUCCESS else {
            mach_port_deallocate(mach_task_self_, recvPort)
            mach_port_mod_refs(mach_task_self_, recvPort, MACH_PORT_RIGHT_RECEIVE, -1)
            return
        }
        var raw = [UInt8](repeating: 0, count: 256)
        while true {
            raw.withUnsafeMutableBytes { buf in
                guard let base = buf.baseAddress else { return }
                memset(base, 0, buf.count)
                let hdrPtr = base.assumingMemoryBound(to: mach_msg_header_t.self)
                let mr = mach_msg(hdrPtr, MACH_RCV_MSG, 0, mach_msg_size_t(buf.count), recvPort, 0, mach_port_t(MACH_PORT_NULL))
                guard mr == KERN_SUCCESS else {
                    usleep(10_000)
                    return
                }
                let hdr = hdrPtr.pointee
                let isComplex = (hdr.msgh_bits & UInt32(MACH_MSGH_BITS_COMPLEX)) != 0
                guard hdr.msgh_id == 0x4E565232, isComplex, hdr.msgh_size >= 72 else {
                    mach_msg_destroy(hdrPtr)
                    return
                }
                let descCount = (base + 24).loadUnaligned(as: UInt32.self)
                guard descCount == 2 else { mach_msg_destroy(hdrPtr); return }
                let p0 = (base + 28).loadUnaligned(as: mach_msg_port_descriptor_t.self)
                let p1 = (base + 40).loadUnaligned(as: mach_msg_port_descriptor_t.self)
                guard p0.type == MACH_MSG_PORT_DESCRIPTOR,
                      p1.type == MACH_MSG_PORT_DESCRIPTOR else {
                    mach_msg_destroy(hdrPtr)
                    return
                }
                let machToken = (base + 56).loadUnaligned(as: UInt64.self)
                let flags = (base + 64).loadUnaligned(as: UInt32.self)
                let iosurfPort = p0.name
                let eventPort = p1.name
                guard machToken != 0,
                      iosurfPort != mach_port_t(MACH_PORT_NULL) || eventPort != mach_port_t(MACH_PORT_NULL) else {
                    mach_msg_destroy(hdrPtr)
                    return
                }
                cond.lock()
                if let old = machPorts.removeValue(forKey: machToken) {
                    deallocSendPort(old.iosurfPort)
                    deallocSendPort(old.eventPort)
                    machPortOrder.removeAll { $0 == machToken }
                }
                machPorts[machToken] = MachStash(iosurfPort: iosurfPort, eventPort: eventPort, flags: flags)
                machPortOrder.append(machToken)
                while machPortOrder.count > maxMachPorts {
                    let evicted = machPortOrder.removeFirst()
                    if let old = machPorts.removeValue(forKey: evicted) {
                        deallocSendPort(old.iosurfPort)
                        deallocSendPort(old.eventPort)
                    }
                }
                cond.broadcast()
                cond.unlock()
            }
        }
    }

    private static func runServer() {
        unlink(socketPath)
        let srv = socket(AF_UNIX, SOCK_STREAM, 0)
        guard srv >= 0 else { print("[juego] NeptuneShare: socket falló (\(errno))"); return }
        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) { dst in
            socketPath.withCString { src in
                _ = strlcpy(UnsafeMutableRawPointer(dst).assumingMemoryBound(to: CChar.self), src, maxPathLen)
            }
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(srv, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else { close(srv); print("[juego] NeptuneShare: bind falló (\(errno))"); return }
        chmod(socketPath, 0o600)
        guard listen(srv, 16) == 0 else { close(srv); print("[juego] NeptuneShare: listen falló (\(errno))"); return }
        print("[juego] NeptuneShare listo en \(socketPath)")
        while true {
            let cli = accept(srv, nil, nil)
            if cli < 0 {
                if errno == EINTR { continue }
                usleep(50_000)
                continue
            }
            receiveOne(cli)
            close(cli)
        }
    }

    private static func receiveOne(_ fd: Int32) {
        var raw = [UInt8](repeating: 0, count: 128)
        var cbuf = [UInt8](repeating: 0, count: 64)
        var shmFd: Int32 = -1
        var rxBytes: ssize_t = -1
        raw.withUnsafeMutableBytes { pbuf in
            cbuf.withUnsafeMutableBytes { ctrl in
                var iov = iovec(iov_base: pbuf.baseAddress, iov_len: pbuf.count)
                var msg = msghdr()
                withUnsafeMutablePointer(to: &iov) { iovPtr in
                    msg.msg_iov = iovPtr
                    msg.msg_iovlen = 1
                    msg.msg_control = ctrl.baseAddress
                    msg.msg_controllen = socklen_t(ctrl.count)
                    rxBytes = recvmsg(fd, &msg, 0)
                }
                let hdrAligned = (MemoryLayout<cmsghdr>.size + 3) & ~3
                if rxBytes > 0, Int(msg.msg_controllen) >= hdrAligned + MemoryLayout<Int32>.size,
                   let base = ctrl.baseAddress {
                    let cm = base.assumingMemoryBound(to: cmsghdr.self).pointee
                    if cm.cmsg_level == SOL_SOCKET, cm.cmsg_type == SCM_RIGHTS,
                       Int(cm.cmsg_len) >= hdrAligned + MemoryLayout<Int32>.size {
                        shmFd = (base + hdrAligned).loadUnaligned(as: Int32.self)
                    }
                }
            }
        }
        if rxBytes == MemoryLayout<MsgV2>.size {
            let v2 = raw.withUnsafeBytes { $0.loadUnaligned(as: MsgV2.self) }
            storeV2(v2, shmFd: shmFd)
            return
        }
        if rxBytes == MemoryLayout<Msg>.size, shmFd >= 0 {
            let v1 = raw.withUnsafeBytes { $0.loadUnaligned(as: Msg.self) }
            store(v1, shmFd: shmFd)
            return
        }
        if shmFd >= 0 { close(shmFd) }
    }

    private static func dropMachTokenLocked(_ machToken: UInt64) {
        guard machToken != 0 else { return }
        if let st = machPorts.removeValue(forKey: machToken) {
            deallocSendPort(st.iosurfPort)
            deallocSendPort(st.eventPort)
        }
        machPortOrder.removeAll { $0 == machToken }
    }

    private static func dropMachToken(_ machToken: UInt64) {
        guard machToken != 0 else { return }
        cond.lock()
        dropMachTokenLocked(machToken)
        cond.unlock()
    }

    private static func evictEntry(_ old: Entry) {
        if let base = old.base { munmap(base, old.mappedSize) }
        dropMachTokenLocked(old.machToken)
    }

    private static func insertEntry(key: String, entry: Entry) {
        cond.lock()
        if let old = entries.removeValue(forKey: key) {
            evictEntry(old)
            order.removeAll { $0 == key }
        }
        entries[key] = entry
        order.append(key)
        while order.count > 32 {
            let oldest = order.removeFirst()
            if let old = entries.removeValue(forKey: oldest) {
                evictEntry(old)
            }
        }
        cond.broadcast()
        cond.unlock()
    }

    private static func storeV2(_ m: MsgV2, shmFd: Int32) {
        defer { if shmFd >= 0 { close(shmFd) } }
        if m.magic == 0x4452564E, m.version == 2, m.width == 0, m.height == 0, m.machToken != 0 {
            let key = String(format: "NEPTUNE_FENCE_%016llx", m.token)
            let entry = Entry(base: nil, mappedSize: 0, delta: 0,
                              width: 0, height: 0,
                              dxgiFormat: m.dxgiFormat, stride: 0,
                              iosurfaceId: 0, machToken: m.machToken,
                              initialVal: m.initialVal, flags: m.flags)
            insertEntry(key: key, entry: entry)
            return
        }
        guard m.magic == 0x4452564E, m.version == 2,
              m.width > 0, m.height > 0, m.width <= 8192, m.height <= 4096 else {
            dropMachToken(m.machToken)
            return
        }
        var basePtr: UnsafeMutableRawPointer? = nil
        var mappedSize = 0
        if shmFd >= 0 {
            let minStride = UInt64(m.width) * 4
            let (reqBytes, mulOverflow) = m.stride.multipliedReportingOverflow(by: UInt64(m.height))
            let page = UInt64(getpagesize())
            let (sumPage, addOverflow) = m.size.addingReportingOverflow(page - 1)
            if m.stride >= minStride, !mulOverflow, m.size >= reqBytes, !addOverflow {
                let sz = sumPage & ~(page - 1)
                var st = stat()
                if sz > 0, sz <= UInt64(Int.max), fstat(shmFd, &st) == 0, st.st_size >= 0, UInt64(st.st_size) >= sz,
                   let mapped = mmap(nil, Int(sz), PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, 0),
                   mapped != MAP_FAILED {
                    basePtr = mapped
                    mappedSize = Int(sz)
                }
            }
        }
        let key = String(format: "NEPTUNE_DMTX_%016llx", m.token)
        let entry = Entry(base: basePtr, mappedSize: mappedSize, delta: 0,
                          width: Int(m.width), height: Int(m.height),
                          dxgiFormat: m.dxgiFormat, stride: Int(min(m.stride, UInt64(Int.max))),
                          iosurfaceId: m.iosurfaceId, machToken: m.machToken,
                          initialVal: m.initialVal, flags: m.flags)
        insertEntry(key: key, entry: entry)
    }

    private static func store(_ m: Msg, shmFd: Int32) {
        defer { close(shmFd) }
        let (reqBytes, mulOverflow) = m.stride.multipliedReportingOverflow(by: UInt64(m.height))
        guard m.magic == 0x4452564E, m.version == 1,
              m.width > 0, m.height > 0, m.width <= 8192, m.height <= 4096,
              m.stride >= UInt64(m.width) * 4, !mulOverflow, m.size >= reqBytes else { return }
        let page = UInt64(getpagesize())
        let mapFloor = m.offset & ~(page - 1)
        let delta = m.offset - mapFloor
        let (deltaPlusSize, add1Overflow) = delta.addingReportingOverflow(m.size)
        guard !add1Overflow else { return }
        let (sumPage, add2Overflow) = deltaPlusSize.addingReportingOverflow(page - 1)
        guard !add2Overflow else { return }
        let mappedSize = sumPage & ~(page - 1)
        let (endOff, add3Overflow) = mapFloor.addingReportingOverflow(mappedSize)
        guard !add3Overflow, mappedSize > 0, mappedSize <= UInt64(Int.max) else { return }
        var st = stat()
        guard fstat(shmFd, &st) == 0, st.st_size >= 0, UInt64(st.st_size) >= endOff else { return }
        let mapped = mmap(nil, Int(mappedSize), PROT_READ | PROT_WRITE, MAP_SHARED, shmFd, off_t(mapFloor))
        guard let base = mapped, base != MAP_FAILED else { return }

        let key = String(format: "NEPTUNE_DMTX_%016llx", m.token)
        let entry = Entry(base: base, mappedSize: Int(mappedSize), delta: Int(delta),
                          width: Int(m.width), height: Int(m.height),
                          dxgiFormat: m.dxgiFormat, stride: Int(m.stride),
                          iosurfaceId: 0, machToken: 0, initialVal: 0, flags: 0)
        insertEntry(key: key, entry: entry)
    }

    static func open(_ name: String, device: MTLDevice) -> MTLTexture? {
        openWithSync(name, device: device)?.texture
    }

    static func openWithSync(_ name: String, device: MTLDevice) -> OpenResult? {
        let deadline = Date(timeIntervalSinceNow: 0.35)
        cond.lock()
        while entries[name] == nil || (entries[name]!.machToken != 0 && machPorts[entries[name]!.machToken] == nil) {
            if !cond.wait(until: deadline) { break }
        }
        guard let e = entries.removeValue(forKey: name) else {
            cond.unlock()
            print("[juego] Copia directa (Neptune): no encontré «\(name)»")
            return nil
        }
        order.removeAll { $0 == name }
        let stash = e.machToken != 0 ? machPorts.removeValue(forKey: e.machToken) : nil
        if e.machToken != 0 { machPortOrder.removeAll { $0 == e.machToken } }
        cond.unlock()

        let pixelFormat: MTLPixelFormat
        switch e.dxgiFormat {
        case 27, 28, 29: pixelFormat = .rgba8Unorm   // DXGI_FORMAT_R8G8B8A8_{TYPELESS,UNORM,UNORM_SRGB}
        case 87, 90, 91: pixelFormat = .bgra8Unorm   // DXGI_FORMAT_B8G8R8A8_{UNORM,TYPELESS,UNORM_SRGB}
        default:
            print("[juego] Copia directa (Neptune): formato DXGI \(e.dxgiFormat) no soportado")
            if let base = e.base { munmap(base, e.mappedSize) }
            if let stash { deallocSendPort(stash.iosurfPort); deallocSendPort(stash.eventPort) }
            return nil
        }

        // Try direct IOSurface import first when v2 descriptor + Mach/IOSurfaceID are available
        var waitEv: MTLSharedEvent? = nil
        if let stash {
            if stash.eventPort != mach_port_t(MACH_PORT_NULL) {
                let sel = NSSelectorFromString("newSharedEventWithMachPort:")
                if device.responds(to: sel),
                   let cls = object_getClass(device),
                   let m = class_getInstanceMethod(cls, sel) {
                    let fn = unsafeBitCast(method_getImplementation(m), to: NewSharedEventMachFn.self)
                    if let raw = fn(device, sel, stash.eventPort) {
                        waitEv = Unmanaged<AnyObject>.fromOpaque(raw).takeRetainedValue() as? MTLSharedEvent
                    }
                }
                deallocSendPort(stash.eventPort)
            }
            var surf: IOSurfaceRef? = nil
            if stash.iosurfPort != mach_port_t(MACH_PORT_NULL) {
                if (e.flags & 4) != 0,
                   let cls = NSClassFromString("MTLSharedTextureHandle"),
                   let am = class_getClassMethod(cls, NSSelectorFromString("alloc")),
                   let im = class_getInstanceMethod(cls, NSSelectorFromString("initWithMachPort:")),
                   let raw = unsafeBitCast(method_getImplementation(am), to: SharedTexAllocFn.self)(cls, NSSelectorFromString("alloc")),
                   let h = unsafeBitCast(method_getImplementation(im), to: SharedTexInitFn.self)(raw, NSSelectorFromString("initWithMachPort:"), stash.iosurfPort) {
                    let handle = Unmanaged<MTLSharedTextureHandle>.fromOpaque(h).takeRetainedValue()
                    if let tex = device.makeSharedTexture(handle: handle) {
                        // initWithMachPort: copies/retains the port without consuming our send right.
                        deallocSendPort(stash.iosurfPort)
                        if let base = e.base { munmap(base, e.mappedSize) }
                        return OpenResult(texture: tex, waitEvent: waitEv, waitValue: e.initialVal)
                    }
                }
                surf = IOSurfaceLookupFromMachPort(stash.iosurfPort)
                deallocSendPort(stash.iosurfPort)
            }
            if surf == nil && e.iosurfaceId != 0 {
                surf = IOSurfaceLookup(e.iosurfaceId)
            }
            if let surf {
                let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: e.width, height: e.height, mipmapped: false)
                td.storageMode = .shared
                td.usage = [.shaderRead]
                if let tex = device.makeTexture(descriptor: td, iosurface: surf, plane: 0) {
                    if let base = e.base { munmap(base, e.mappedSize) }
                    return OpenResult(texture: tex, waitEvent: waitEv, waitValue: e.initialVal)
                }
            }
        } else if e.iosurfaceId != 0, let surf = IOSurfaceLookup(e.iosurfaceId) {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: e.width, height: e.height, mipmapped: false)
            td.storageMode = .shared
            td.usage = [.shaderRead]
            if let tex = device.makeTexture(descriptor: td, iosurface: surf, plane: 0) {
                if let base = e.base { munmap(base, e.mappedSize) }
                return OpenResult(texture: tex, waitEvent: nil, waitValue: e.initialVal)
            }
        }

        let (reqBytes, mulOverflow) = e.stride.multipliedReportingOverflow(by: e.height)
        let (totalBytes, addOverflow) = e.delta.addingReportingOverflow(reqBytes)
        guard (e.delta == 0 || e.machToken == 0),
              e.stride >= e.width * 4, !mulOverflow, !addOverflow,
              e.mappedSize >= totalBytes,
              let base = e.base,
              let buf = device.makeBuffer(bytesNoCopy: base, length: e.mappedSize, options: .storageModeShared, deallocator: { ptr, len in
                  munmap(ptr, len)
              }) else {
            print("[juego] Copia directa (Neptune): makeBuffer falló para «\(name)»")
            if let base = e.base { munmap(base, e.mappedSize) }
            return nil
        }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: e.width, height: e.height, mipmapped: false)
        td.storageMode = .shared
        td.usage = [.shaderRead]
        guard let tex = buf.makeTexture(descriptor: td, offset: e.delta, bytesPerRow: e.stride) else {
            print("[juego] Copia directa (Neptune): makeTexture falló (\(e.width)x\(e.height), stride=\(e.stride), delta=\(e.delta))")
            return nil
        }
        return OpenResult(texture: tex, waitEvent: waitEv, waitValue: e.initialVal)
    }

    static func openFence(_ name: String, device: MTLDevice) -> MTLSharedEvent? {
        guard name.hasPrefix("NEPTUNE_FENCE_") else { return nil }
        let hexTok = UInt64(name.dropFirst("NEPTUNE_FENCE_".count), radix: 16) ?? 0
        let deadline = Date(timeIntervalSinceNow: 0.35)
        cond.lock()
        while true {
            if let e = entries[name], e.machToken != 0, machPorts[e.machToken] != nil { break }
            if hexTok != 0, machPorts[hexTok] != nil { break }
            if !cond.wait(until: deadline) { break }
        }
        var stash: MachStash? = nil
        if let e = entries.removeValue(forKey: name) {
            order.removeAll { $0 == name }
            if let base = e.base { munmap(base, e.mappedSize) }
            if e.machToken != 0 {
                stash = machPorts.removeValue(forKey: e.machToken)
                machPortOrder.removeAll { $0 == e.machToken }
            }
        } else if hexTok != 0 {
            stash = machPorts.removeValue(forKey: hexTok)
            machPortOrder.removeAll { $0 == hexTok }
        }
        cond.unlock()

        guard let stash else {
            print("[juego] Copia directa (Neptune): no encontré fence «\(name)»")
            return nil
        }
        var ev: MTLSharedEvent? = nil
        if stash.eventPort != mach_port_t(MACH_PORT_NULL) {
            let sel = NSSelectorFromString("newSharedEventWithMachPort:")
            if device.responds(to: sel),
               let cls = object_getClass(device),
               let m = class_getInstanceMethod(cls, sel) {
                let fn = unsafeBitCast(method_getImplementation(m), to: NewSharedEventMachFn.self)
                if let raw = fn(device, sel, stash.eventPort) {
                    ev = Unmanaged<AnyObject>.fromOpaque(raw).takeRetainedValue() as? MTLSharedEvent
                }
            }
            deallocSendPort(stash.eventPort)
        }
        deallocSendPort(stash.iosurfPort)
        return ev
    }
}
/// Force Mac-side per-eye MTLFXFrameInterpolator VR FrameGen even when over GPU budget
let METALFX_FRAMEGEN_FORCE = env["OBELISK_VR_HOST_FG_FORCE"] == "1"
let FPS = Int(env["VR_FPS"] ?? "") ?? 72
let BITRATE = (Int(env["VR_MBPS"] ?? "") ?? 25) * 1_000_000
/// Video transport mode: "auto" (UDP+FEC+LTR when Quest supports it, TCP fallback), "udp", or "tcp"
var TRANSPORT_MODE = (env["VR_TRANSPORT"] ?? "auto").lowercased()
/// Adaptive bitrate controller (1 Hz feedback loop from Quest frame timing; default on)
var ABR_ENABLED = env["VR_ABR"] != "0"
/// Compositor-grid Display Lock pacing (times encode start to land right before Quest VSync pick; default on)
var DISPLAY_LOCK_ENABLED = env["VR_DISPLAY_LOCK"] != "0"
/// Upscale rendered resolution on Quest via SGSR instead of Mac MetalFX (default off; cuts encode/decode latency)
var HEADSET_UPSCALE = env["VR_HEADSET_UPSCALE"] == "1"
/// Dedicated UDP media port (dual-stack IPv4 Wi-Fi + IPv6 USB-C NCM)
let UDP_MEDIA_PORT: UInt16 = 9104
/// Códec del video de los juegos: HEVC (H.265, por defecto) o H.264 (VR_CODEC=h264). Si la Mac no puede HEVC, se usa H.264.
var CODEC_HEVC = (env["VR_CODEC"] ?? "hevc") != "h264"
/// Los ajustes generales de los juegos (los de «Todos los juegos»). Los que corren ahora (VR_EYE…) pueden ser los de un juego.
let GEN_EYE = Int(env["VR_GEN_EYE"] ?? "") ?? Int(env["VR_EYE"] ?? "") ?? 1832
let GEN_EYE_H = Int(env["VR_GEN_EYE_H"] ?? "") ?? Int(env["VR_EYE_H"] ?? "") ?? GEN_EYE
let GEN_FPS = Int(env["VR_GEN_FPS"] ?? "") ?? Int(env["VR_FPS"] ?? "") ?? 72
let GEN_MBPS = Int(env["VR_GEN_MBPS"] ?? "") ?? Int(env["VR_MBPS"] ?? "") ?? 25
let GEN_FOV = env["VR_GEN_FOV"] ?? env["VR_FOV"] ?? "0"
let EXTRA_CUBES = Int(env["VR_CUBES"] ?? "") ?? 0    // carga extra para la GPU (pruebas)
// Escritorio y ventanas (se cambian en vivo desde Ajustes en el Quest)
var DESK_MAX_W = 2560, DESK_FPS = 60, DESK_MBPS = 20
var DESK_AUDIO = 0   // sonido de la Mac fuera de los juegos: 0 solo en la Mac, 1 solo en el visor, 2 en los dos
let SERVER_PORT = UInt16(env["RENDER_PORT"] ?? "") ?? 9000
let GAME_PORT = UInt16(env["GAME_PORT"] ?? "") ?? 9002

// MARK: - Estado compartido
struct EyeView { var proj: simd_float4x4; var view: simd_float4x4 }
struct Pose { var id: UInt32; var eyes: [EyeView] }

final class Shared {
    private let lock = NSLock()
    private var _pose: Pose?
    private var _forceKey = true
    private var _inFlight = 0

    var pose: Pose? { lock.lock(); defer { lock.unlock() }; return _pose }
    func setPose(_ p: Pose) { lock.lock(); _pose = p; lock.unlock() }
    func requestKey() { lock.lock(); _forceKey = true; lock.unlock() }
    func takeKey() -> Bool { lock.lock(); defer { lock.unlock() }; let k = _forceKey; _forceKey = false; return k }
    func beginFrame() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if _inFlight >= 3 { return false }
        _inFlight += 1
        return true
    }
    func endFrame() { lock.lock(); _inFlight = max(0, _inFlight - 1); lock.unlock() }
    var inFlightCount: Int { lock.lock(); defer { lock.unlock() }; return _inFlight }

    private var _frameNo: Int64 = 0
    func nextFrameNo() -> Int64 { lock.lock(); defer { lock.unlock() }; _frameNo += 1; return _frameNo }

    private var _xr: [Float] = []
    var xr: [Float] { lock.lock(); defer { lock.unlock() }; return _xr }
    func setXR(_ a: [Float]) { lock.lock(); _xr = a; lock.unlock() }

    private var _lastGameFrame: UInt64 = 0
    func markGameFrame() { lock.lock(); _lastGameFrame = DispatchTime.now().uptimeNanoseconds; lock.unlock() }
    /// true si el juego mandó un cuadro en el último medio segundo
    var gameActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return _lastGameFrame != 0 && DispatchTime.now().uptimeNanoseconds - _lastGameFrame < 500_000_000
    }
}

func mat4(_ a: [Float]) -> simd_float4x4? {
    guard a.count == 16 else { return nil }
    return simd_float4x4(columns: (
        SIMD4<Float>(a[0], a[1], a[2], a[3]),
        SIMD4<Float>(a[4], a[5], a[6], a[7]),
        SIMD4<Float>(a[8], a[9], a[10], a[11]),
        SIMD4<Float>(a[12], a[13], a[14], a[15])))
}

func trs(_ x: Float, _ y: Float, _ z: Float, _ sx: Float, _ sy: Float, _ sz: Float) -> simd_float4x4 {
    simd_float4x4(columns: (
        SIMD4<Float>(sx, 0, 0, 0), SIMD4<Float>(0, sy, 0, 0),
        SIMD4<Float>(0, 0, sz, 0), SIMD4<Float>(x, y, z, 1)))
}

func rotY(_ a: Float) -> simd_float4x4 {
    let c = cos(a), s = sin(a)
    return simd_float4x4(columns: (
        SIMD4<Float>(c, 0, -s, 0), SIMD4<Float>(0, 1, 0, 0),
        SIMD4<Float>(s, 0, c, 0), SIMD4<Float>(0, 0, 0, 1)))
}

func rotX(_ a: Float) -> simd_float4x4 {
    let c = cos(a), s = sin(a)
    return simd_float4x4(columns: (
        SIMD4<Float>(1, 0, 0, 0), SIMD4<Float>(0, c, s, 0),
        SIMD4<Float>(0, -s, c, 0), SIMD4<Float>(0, 0, 0, 1)))
}

// WebXR usa profundidad de -1 a 1 (OpenGL); Metal usa 0 a 1.
let zFix = simd_float4x4(columns: (
    SIMD4<Float>(1, 0, 0, 0), SIMD4<Float>(0, 1, 0, 0),
    SIMD4<Float>(0, 0, 0.5, 0), SIMD4<Float>(0, 0, 0.5, 1)))

// MARK: - Conexión con server.py (TCP local)
final class Link {
    private var fd: Int32 = -1
    private let wlock = NSLock()

    var isConnected: Bool { fd >= 0 }

    func open(port: UInt16) -> Bool {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        if s < 0 { return false }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if r != 0 { Darwin.close(s); return false }
        var one: Int32 = 1
        setsockopt(s, Int32(IPPROTO_TCP), TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        wlock.lock(); fd = s; wlock.unlock()
        return true
    }

    /// También se manda a la app nativa del Quest (si está conectada)
    static var mirror: ((Data) -> Void)?
    /// Fast path for VR eye frames: returns true when sent over UDP+FEC so TCP 9100 is bypassed
    static var videoSink: ((Data, UInt32, Bool, Bool, UInt32, UInt16) -> Bool)?

    func sendWebOnly(_ payload: Data) {
        wlock.lock(); defer { wlock.unlock() }
        guard fd >= 0 else { return }
        var len = UInt32(payload.count).bigEndian
        var buf = Data(bytes: &len, count: 4)
        buf.append(payload)
        buf.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                if n <= 0 { break }
                off += n
            }
        }
    }

    func send(_ payload: Data) {
        Link.mirror?(payload)
        sendWebOnly(payload)
    }

    /// Lee líneas (JSON) hasta que se corta la conexión.
    func readLines(_ onLine: (Data) -> Void) {
        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
            if n <= 0 { break }
            pending.append(contentsOf: chunk[0..<n])
            while let i = pending.firstIndex(of: 0x0A) {
                let line = pending.subdata(in: pending.startIndex..<i)
                pending.removeSubrange(pending.startIndex...i)
                if !line.isEmpty { onLine(line) }
            }
        }
        wlock.lock(); Darwin.close(fd); fd = -1; wlock.unlock()
    }
}

// MARK: - VideoToolbox Color VUI & Hardware Average Scaler
/// Explicitly tag VideoToolbox sessions and CVPixelBuffers with Rec.709 VUI color metadata
/// so Qualcomm MediaCodec on Quest never guesses BT.601 / wrong transfer curves.
func configureRec709(_ s: VTCompressionSession) {
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
}

private let rec709Attachments: CFDictionary = [
    kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
    kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
    kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
] as CFDictionary

func tagRec709(_ pb: CVPixelBuffer) {
    if let cp = CVBufferCopyAttachment(pb, kCVImageBufferColorPrimariesKey, nil),
       CFEqual(cp, kCVImageBufferColorPrimaries_ITU_R_709_2),
       let tf = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil),
       CFEqual(tf, kCVImageBufferTransferFunction_ITU_R_709_2),
       let ym = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil),
       CFEqual(ym, kCVImageBufferYCbCrMatrix_ITU_R_709_2) {
        return
    }
    CVBufferSetAttachments(pb, rec709Attachments, .shouldPropagate)
}

/// Hardware-accelerated VTPixelTransferSession scaler using area-averaging downsampling
/// (far sharper for desktop text than ScreenCaptureKit's built-in bilinear scaling).
final class VTScaler {
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var dstW = 0, dstH = 0

    init() {
        var s: VTPixelTransferSession?
        if VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &s) == noErr, let s {
            VTSessionSetProperty(s, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
            VTSessionSetProperty(s, key: kVTPixelTransferPropertyKey_DownsamplingMode, value: kVTDownsamplingMode_Average)
            transfer = s
        }
    }

    deinit {
        if let s = transfer { VTPixelTransferSessionInvalidate(s) }
    }

    func scale(_ src: CVPixelBuffer, to width: Int, height: Int) -> CVPixelBuffer? {
        guard let transfer else { return nil }
        if pool == nil || dstW != width || dstH != height {
            var p: CVPixelBufferPool?
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
            guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p) == kCVReturnSuccess, let p else { return nil }
            pool = p; dstW = width; dstH = height
        }
        guard let pool else { return nil }
        var dst: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dst) == kCVReturnSuccess, let dst else { return nil }
        guard VTPixelTransferSessionTransferImage(transfer, from: src, to: dst) == noErr else { return nil }
        return dst
    }
}

// MARK: - Tier 2 Transport: GF(256) Cauchy Reed-Solomon FEC, LTR Recovery, Adaptive Bitrate & Display Lock

@_silgen_name("rs_gf256_xor_neon")
private func rs_gf256_xor_neon(
    _ dst: UnsafeMutablePointer<UInt8>,
    _ src: UnsafePointer<UInt8>,
    _ len: Int,
    _ loTbl: UnsafePointer<UInt8>,
    _ hiTbl: UnsafePointer<UInt8>
)

/// Fast GF(256) Cauchy Reed-Solomon codec (poly 0x11D, 8 KB split 4-bit nibble tables + ARM64 NEON).
/// Matches the Quest C++ decoder byte-for-byte for k <= 200 data shards, m <= 55 parity shards.
final class RSCodec {
    static let shared = RSCodec()
    private let loTables: [UInt8]   // 256 * 16 low-nibble multiply table
    private let hiTables: [UInt8]   // 256 * 16 high-nibble multiply table
    private let invTable: [UInt8]

    private init() {
        var exp = [UInt8](repeating: 0, count: 512)
        var log = [UInt8](repeating: 0, count: 256)
        var x: Int = 1
        for i in 0..<255 {
            exp[i] = UInt8(x)
            log[x] = UInt8(i)
            x <<= 1
            if (x & 0x100) != 0 { x ^= 0x11D }
        }
        for i in 255..<512 { exp[i] = exp[i - 255] }
        var inv = [UInt8](repeating: 0, count: 256)
        for a in 1..<256 { inv[a] = exp[255 - Int(log[a])] }
        var lo = [UInt8](repeating: 0, count: 256 * 16)
        var hi = [UInt8](repeating: 0, count: 256 * 16)
        for a in 1..<256 {
            let la = Int(log[a])
            let base = a << 4
            for nibble in 1..<16 {
                lo[base | nibble] = exp[la + Int(log[nibble])]
                hi[base | nibble] = exp[la + Int(log[nibble << 4])]
            }
        }
        self.invTable = inv
        self.loTables = lo
        self.hiTables = hi
    }

    @inline(__always)
    func cauchyCoeff(k: Int, row r: Int, col c: Int) -> UInt8 {
        invTable[(k + r) ^ c]
    }

    /// Generate one recovery packet into the sender's reusable padding buffer.
    func encodeParityShard(payload: UnsafePointer<UInt8>, totalLen: Int, k: Int, row r: Int,
                           shardLen: Int, into dst: UnsafeMutablePointer<UInt8>) {
        memset(dst, 0, shardLen)
        loTables.withUnsafeBufferPointer { loPtr in
            hiTables.withUnsafeBufferPointer { hiPtr in
                let loBase = loPtr.baseAddress!
                let hiBase = hiPtr.baseAddress!
                for c in 0..<k {
                    let off = c * shardLen
                    if off >= totalLen { break }
                    let copyLen = min(shardLen, totalLen - off)
                    let coeff = Int(cauchyCoeff(k: k, row: r, col: c))
                    if coeff == 0 { continue }
                    let tOff = coeff << 4
                    rs_gf256_xor_neon(dst, payload + off, copyLen, loBase + tOff, hiBase + tOff)
                }
            }
        }
    }
}

/// Adaptive Reed-Solomon parity ratio controller driven by Quest loss reports.
final class ParityController {
    static let shared = ParityController()
    private let lock = NSLock()
    private var ratio: Double = 0.08      // 8% baseline on Wi-Fi, 0% on USB
    private var calmTicks = 0
    private var isCable = false

    func reset(isCable: Bool) {
        lock.lock()
        self.isCable = isCable
        self.ratio = isCable ? 0.0 : 0.08
        self.calmTicks = 0
        lock.unlock()
    }

    func noteReport(shown: Int, fecOk: Int, fecBad: Int) {
        lock.lock(); defer { lock.unlock() }
        let frames = max(1, shown + fecBad)
        if fecBad > 0 {
            let lossShare = Double(fecBad) / Double(frames)
            ratio = min(0.35, max(ratio + 0.06, lossShare * 2.5 + 0.08))
            calmTicks = 0
        } else if fecOk > 0 {
            let recShare = Double(fecOk) / Double(frames)
            ratio = min(0.30, max(ratio, recShare * 1.6 + 0.05))
            calmTicks = 0
        } else {
            calmTicks += 1
            if calmTicks >= 3 {
                let floor = isCable ? 0.0 : 0.06
                ratio = max(floor, ratio - 0.02)
                calmTicks = 0
            }
        }
    }

    func parityCount(for dataShards: Int) -> Int {
        lock.lock(); let r = ratio; let cable = isCable; lock.unlock()
        if dataShards <= 0 || r <= 0.001 { return 0 }
        let want = Int(ceil(Double(dataShards) * r))
        let minP = cable ? 0 : 1
        return min(55, min(255 - dataShards, max(minP, want)))
    }

    var currentPercent: Int {
        lock.lock(); defer { lock.unlock() }
        return Int((ratio * 100.0).rounded())
    }
}

/// VideoToolbox Long-Term Reference (LTR) tracker for stutter-free packet-loss recovery without IDR spikes.
final class LtrTracker {
    enum Recovery { case ltrRefresh, idr }
    private let lock = NSLock()
    private var sent: [(wireToken: UInt32, vtToken: NSNumber, at: UInt64)] = []
    private var nextWireToken: UInt32 = 1
    private var pendingAcks: [NSNumber] = []
    private var ackedCount: UInt64 = 0
    private var lastRefreshNs: UInt64 = 0
    private var confirmedSinceRefresh = true
    private(set) var ltrRefreshes: Int = 0
    private(set) var idrRecoveries: Int = 0

    func reset() {
        lock.lock()
        sent.removeAll(); pendingAcks.removeAll()
        ackedCount = 0; lastRefreshNs = 0; confirmedSinceRefresh = true
        lock.unlock()
    }

    func noteSent(vtToken: NSNumber) -> UInt32 {
        lock.lock(); defer { lock.unlock() }
        let wt = nextWireToken
        nextWireToken = nextWireToken == UInt32.max ? 1 : nextWireToken &+ 1
        if sent.count >= 64 { sent.removeFirst() }
        sent.append((wt, vtToken, DispatchTime.now().uptimeNanoseconds))
        return wt
    }

    func acknowledge(wireToken: UInt32) {
        guard wireToken != 0 else { return }
        lock.lock(); defer { lock.unlock() }
        if let idx = sent.firstIndex(where: { $0.wireToken == wireToken }) {
            let entry = sent[idx]
            sent.removeSubrange(0...idx)
            pendingAcks.append(entry.vtToken)
            if pendingAcks.count > 16 { pendingAcks.removeFirst(pendingAcks.count - 16) }
            ackedCount += 1
            if entry.at >= lastRefreshNs { confirmedSinceRefresh = true }
        }
    }

    func drainPendingAcks() -> [NSNumber] {
        lock.lock(); defer { lock.unlock() }
        guard !pendingAcks.isEmpty else { return [] }
        let out = pendingAcks
        pendingAcks.removeAll(keepingCapacity: true)
        return out
    }

    func chooseRecovery(ltrEnabled: Bool) -> Recovery {
        lock.lock(); defer { lock.unlock() }
        let now = DispatchTime.now().uptimeNanoseconds
        let withinFallback = !confirmedSinceRefresh && (now &- lastRefreshNs) < 500_000_000
        if ltrEnabled && ackedCount > 0 && !withinFallback {
            lastRefreshNs = now
            confirmedSinceRefresh = false
            ltrRefreshes += 1
            return .ltrRefresh
        }
        lastRefreshNs = 0
        confirmedSinceRefresh = true
        idrRecoveries += 1
        return .idr
    }

    func stats() -> (refreshes: Int, idrs: Int) {
        lock.lock(); defer { lock.unlock() }
        return (ltrRefreshes, idrRecoveries)
    }
}

/// 1 Hz Adaptive Bitrate Controller modeled on cranvr's bitrate.rs:
/// Starts Wi-Fi conservatively (<=100 Mbps scaled by FPS) to avoid initial bufferbloat stalls,
/// starts USB at the full user ceiling, cuts fast on congestion bursts, remembers failure ceilings,
/// and ramps cleanly back toward the user ceiling during calm seconds.
final class BitrateController {
    static let shared = BitrateController()
    private let lock = NSLock()
    private let floorBps: Int = 15_000_000
    private var ceilingBps: Int = BITRATE
    private var currentBps: Int = BITRATE
    private var appliedBps: Int = BITRATE
    private var safeCeilingBps: Int = BITRATE
    private var failedLevelBps: Int = 0
    private var holdTicks: Int = 0
    private var calmTicks: Int = 0
    private var spanBadTicks: Int = 0
    private var probeWaitTicks: Int = 8
    private var probeCountdown: Int = 0
    private var lastTickNs: UInt64 = 0
    private var accShown = 0, accMissed = 0, accFecBad = 0
    private var maxNetMs: Double = 0, lastPeriodMs: Double = 1000.0 / Double(max(FPS, 60))
    var onTargetChange: ((Int) -> Void)?

    func reset(ceilingBps: Int, isCable: Bool, fps: Int) {
        lock.lock()
        self.ceilingBps = max(floorBps, ceilingBps)
        let start: Int
        if !ABR_ENABLED || isCable {
            start = self.ceilingBps
        } else {
            let wifiStart = max(60_000_000, Int(100_000_000.0 * Double(fps) / 120.0))
            start = min(self.ceilingBps, wifiStart)
        }
        currentBps = start
        appliedBps = start
        safeCeilingBps = self.ceilingBps
        failedLevelBps = 0
        holdTicks = 2
        calmTicks = 0
        spanBadTicks = 0
        probeWaitTicks = 8
        probeCountdown = 0
        lastTickNs = DispatchTime.now().uptimeNanoseconds
        accShown = 0; accMissed = 0; accFecBad = 0; maxNetMs = 0
        lastPeriodMs = 1000.0 / Double(max(fps, 60))
        let cb = onTargetChange
        lock.unlock()
        cb?(start)
    }

    func setEnabled(_ enabled: Bool, isCable: Bool) {
        ABR_ENABLED = enabled
        lock.lock()
        let target = enabled ? currentBps : ceilingBps
        if !enabled { currentBps = ceilingBps; appliedBps = ceilingBps }
        let cb = onTargetChange
        lock.unlock()
        if !enabled { cb?(target) }
    }

    func ingest(shown: Int, missed: Int, fecBad: Int, netMs: Double, periodMs: Double) {
        var nextToApply: Int? = nil
        var cb: ((Int) -> Void)? = nil
        lock.lock()
        accShown += shown
        accMissed += missed
        accFecBad += fecBad
        if netMs > maxNetMs { maxNetMs = netMs }
        if periodMs > 4.0 && periodMs < 40.0 { lastPeriodMs = periodMs }
        let now = DispatchTime.now().uptimeNanoseconds
        if now &- lastTickNs >= 1_000_000_000 {
            lastTickNs = now
            let s = accShown, m = accMissed, fb = accFecBad, nms = maxNetMs, pms = lastPeriodMs
            accShown = 0; accMissed = 0; accFecBad = 0; maxNetMs = 0
            if ABR_ENABLED && (s + m + fb) > 0 {
                stepLocked(shown: s, missed: m, fecBad: fb, netMs: nms, periodMs: pms)
                if abs(currentBps - appliedBps) >= 2_000_000 || (currentBps == ceilingBps && appliedBps != ceilingBps) {
                    appliedBps = currentBps
                    nextToApply = currentBps
                    cb = onTargetChange
                }
            }
        }
        lock.unlock()
        if let bps = nextToApply { cb?(bps) }
    }

    private func stepLocked(shown: Int, missed: Int, fecBad: Int, netMs: Double, periodMs: Double) {
        if holdTicks > 0 { holdTicks -= 1; return }
        let total = max(1, shown + missed)
        let missShare = Double(missed) / Double(total)
        let queuePeriods = netMs / max(4.0, periodMs)
        let burst = missShare >= 0.20 || fecBad >= 2 || queuePeriods >= 2.2
        let mildBad = missShare >= 0.10 || fecBad >= 1 || queuePeriods >= 1.7
        let calm = missShare <= 0.05 && fecBad == 0 && queuePeriods < 1.5

        if burst {
            recordFailureLocked()
            currentBps = max(floorBps, Int(Double(currentBps) * 0.75))
            holdTicks = 2; calmTicks = 0; spanBadTicks = 0
            return
        }
        if mildBad {
            spanBadTicks += 1
            calmTicks = 0
            if spanBadTicks >= 3 {
                recordFailureLocked()
                currentBps = max(floorBps, Int(Double(currentBps) * 0.85))
                holdTicks = 2; spanBadTicks = 0
            }
            return
        }
        spanBadTicks = 0
        if calm {
            calmTicks += 1
            if probeCountdown > 0 { probeCountdown -= 1 }
            if calmTicks >= 3 && currentBps < ceilingBps {
                let cap = probeCountdown == 0 ? ceilingBps : min(ceilingBps, safeCeilingBps)
                if currentBps < cap {
                    let step = max(4_000_000, Int(Double(currentBps) * 0.10))
                    currentBps = min(cap, currentBps + step)
                    calmTicks = 0
                }
            }
        } else {
            calmTicks = 0
        }
    }

    private func recordFailureLocked() {
        let sameBand = failedLevelBps > 0 && abs(currentBps - failedLevelBps) <= max(8_000_000, failedLevelBps / 8)
        failedLevelBps = currentBps
        safeCeilingBps = max(floorBps, Int(Double(currentBps) * 0.88))
        probeWaitTicks = sameBand ? min(60, probeWaitTicks * 2) : 8
        probeCountdown = probeWaitTicks
    }

    var effectiveMbps: Int {
        lock.lock(); defer { lock.unlock() }
        return Int((Double(appliedBps) / 1_000_000.0).rounded())
    }
}

/// Compositor-Grid Display Lock pacer modeled on cranvr's display_lock.rs:
/// Tracks Quest VSync grid phase, lead time, and 90th-percentile encode+net+decode latency
/// with an adaptive safety margin (~2.4% miss target) and short spin-wait so frames land
/// right before Quest's compositor pick without queuing an extra VSync.
final class DisplayLock {
    static let shared = DisplayLock()
    private let lock = NSLock()
    private var periodNs: Double = 1e9 / Double(max(FPS, 60))
    private var gridAnchorHostNs: UInt64 = 0
    private var lastUpdateNs: UInt64 = 0
    private var leadSamples: [Double] = []
    private var needSamples: [Double] = []
    private var lastEncMs: Double = 3.5
    private var marginMs: Double = 1.5
    private var lastPaceWaitMs: Double = 0.0

    func reset(fps: Int) {
        lock.lock()
        periodNs = 1e9 / Double(max(fps, 60))
        gridAnchorHostNs = 0; lastUpdateNs = 0
        leadSamples.removeAll(); needSamples.removeAll()
        marginMs = 1.5; lastPaceWaitMs = 0.0
        lock.unlock()
    }

    func noteMacEncode(_ encMs: Double) {
        lock.lock()
        lastEncMs = lastEncMs * 0.8 + encMs * 0.2
        lock.unlock()
    }

    func notePoseArrival() {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        // Quest sends one pose immediately after xrWaitFrame; smooth phase anchor on host clock
        if gridAnchorHostNs == 0 {
            gridAnchorHostNs = now
        } else {
            let p = max(4_000_000.0, periodNs)
            let dt = Double(now &- gridAnchorHostNs)
            let rem = dt.truncatingRemainder(dividingBy: p)
            let err = rem > p * 0.5 ? rem - p : rem
            let adj = Int64((err * 0.15).rounded())
            gridAnchorHostNs = UInt64(bitPattern: Int64(bitPattern: gridAnchorHostNs) &+ adj)
        }
        lastUpdateNs = now
        lock.unlock()
    }

    func noteReport(shown: Int, missed: Int, leadMs: Double, decMs: Double, netMs: Double, periodMs: Double) {
        lock.lock(); defer { lock.unlock() }
        if periodMs > 4.0 && periodMs < 40.0 { periodNs = periodMs * 1e6 }
        if leadMs > 0.5 && leadMs < 40.0 {
            leadSamples.append(leadMs)
            if leadSamples.count > 64 { leadSamples.removeFirst() }
        }
        let totalNeed = lastEncMs + max(0.0, netMs) + max(0.0, decMs)
        if totalNeed > 1.0 && totalNeed < 60.0 {
            needSamples.append(totalNeed)
            if needSamples.count > 64 { needSamples.removeFirst() }
        }
        let maxMargin = periodNs / 1e6
        if missed > 0 { marginMs = min(maxMargin, marginMs + 0.2 * Double(min(missed, 4))) }
        if shown > 0 { marginMs = max(0.3, marginMs - 0.005 * Double(min(shown, 30))) }
    }

    private func p90(_ arr: [Double], fallback: Double) -> Double {
        guard !arr.isEmpty else { return fallback }
        let s = arr.sorted()
        return s[min(s.count - 1, Int(Double(s.count - 1) * 0.90))]
    }

    /// Sleeps briefly (and spin-waits the final <=1.5 ms) so the frame submits right before the optimal encode window.
    func paceBeforeEncode() {
        guard DISPLAY_LOCK_ENABLED else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        guard gridAnchorHostNs > 0, (now &- lastUpdateNs) < 2_000_000_000 else {
            lastPaceWaitMs = 0; lock.unlock(); return
        }
        let p = periodNs
        let lead = p90(leadSamples, fallback: 4.0) * 1e6
        let need = p90(needSamples, fallback: 10.0) * 1e6
        let margin = marginMs * 1e6
        let anchor = gridAnchorHostNs
        lock.unlock()

        // Find next grid point whose ideal encode start (target - lead - need - margin) is ahead of `now`
        let offset = lead + need + margin
        let elapsed = Double(now &- anchor)
        let k0 = floor((elapsed + offset) / p)
        var target = Double(anchor) + k0 * p
        while target - offset < Double(now) { target += p }
        let startNs = target - offset
        let waitNs = startNs - Double(now)

        // Never stall if we're already close to or past start, or if wait exceeds 75% of a frame period
        if waitNs < 250_000.0 || waitNs > p * 0.75 {
            lock.lock(); lastPaceWaitMs = 0; lock.unlock()
            return
        }
        let wakeAt = now &+ UInt64(waitNs)
        let sleepNs = waitNs - 1_500_000.0
        if sleepNs > 200_000.0 {
            usleep(useconds_t(sleepNs / 1000.0))
        }
        while DispatchTime.now().uptimeNanoseconds < wakeAt {
            sched_yield()
        }
        lock.lock(); lastPaceWaitMs = waitNs / 1e6; lock.unlock()
    }

    /// Computes a gentle signed phase-alignment shift (ms, clamped to [-2.5, +2.5]) to nudge
    /// the OpenXR runtime's pre-render `xrWaitFrame` clock onto the Quest compositor's VSync grid
    /// without ever sleeping post-render or throttling CPU-bound games.
    func preRenderPhaseNudgeMs() -> Double {
        guard DISPLAY_LOCK_ENABLED else { return 0.0 }
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        guard gridAnchorHostNs > 0, (now &- lastUpdateNs) < 2_000_000_000 else {
            lastPaceWaitMs = 0; lock.unlock(); return 0.0
        }
        let p = periodNs
        let lead = p90(leadSamples, fallback: 4.0) * 1e6
        let need = p90(needSamples, fallback: 10.0) * 1e6
        let margin = marginMs * 1e6
        let anchor = gridAnchorHostNs
        lock.unlock()

        let offset = lead + need + margin
        let elapsed = Double(now &- anchor)
        let phase = (elapsed + offset).truncatingRemainder(dividingBy: p)
        // Signed error in [-p/2, +p/2]: positive = submit slightly later, negative = slightly earlier
        let errNs = phase > p * 0.5 ? (p - phase) : -phase
        let nudgeMs = max(-2.5, min(2.5, (errNs / 1e6) * 0.35))
        lock.lock(); lastPaceWaitMs = abs(nudgeMs); lock.unlock()
        return abs(nudgeMs) < 0.08 ? 0.0 : nudgeMs
    }

    var currentWaitMs: Double {
        lock.lock(); defer { lock.unlock() }
        return (lastPaceWaitMs * 100.0).rounded() / 100.0
    }
}

// MARK: - Codificador H.264 por hardware
final class Encoder {
    private var session: VTCompressionSession!
    private let link: Link
    private let shared: Shared
    private let ltrLock = NSLock()
    private(set) var ltrEnabled = false
    private var pendingLtrRefresh = false
    private(set) var encW: Int = W
    private(set) var encH: Int = H
    private(set) var lastHeadsetSgsr = false
    var onVideoSizeChange: ((Int, Int, Bool) -> Void)?
    var vdEncoder: VDEyePairEncoder?
    let ltr = LtrTracker()

    init?(link: Link, shared: Shared) {
        self.link = link
        self.shared = shared
        if !makeSession(lowLatency: true) { print("ERROR: no se pudo crear el codificador de video"); return nil }
    }

    /// Si el codificador descarta todos los cuadros (le pasa a algunos tamaños en el modo de baja latencia), se arma de
    /// nuevo sin ese modo. Cuenta lo que sale para el registro.
    private let statLock = NSLock()
    private var outs = 0, drops = 0, errs = 0, inARow = 0, rebuilt = 0, statAt = DispatchTime.now().uptimeNanoseconds
    private func note(ok: Bool, dropped: Bool) {
        statLock.lock()
        if ok { outs += 1; inARow = 0 } else { if dropped { drops += 1 } else { errs += 1 }; inARow += 1 }
        let bad = inARow >= 20 && rebuilt < 2
        let now = DispatchTime.now().uptimeNanoseconds
        let report = now - statAt > 5_000_000_000 && (drops + errs > 0)
        let o = outs, d = drops, e = errs
        if report { statAt = now; outs = 0; drops = 0; errs = 0 }
        if bad { inARow = 0; rebuilt += 1 }
        let r = rebuilt
        statLock.unlock()
        if report { print("[mac] Codificador \(encW)x\(encH): \(o) cuadros codificados, \(d) descartados, \(e) con error (últimos 5 s)") }
        if bad {
            print("[mac] ERROR: el codificador descartó 20 cuadros seguidos a \(encW)x\(encH). Lo armo de nuevo\(r == 1 ? " sin el modo de baja latencia" : "")…")
            DispatchQueue.global().async { [self] in
                if let s = session { VTCompressionSessionInvalidate(s) }
                session = nil
                _ = makeSession(lowLatency: false)
                shared.requestKey()
            }
        }
    }

    @discardableResult
    private func makeSession(lowLatency ll: Bool) -> Bool {
        let lowLatency = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String: true] as CFDictionary
        // HEVC primero (si se eligió); si la Mac no puede, H.264. Si VideoToolbox elige la CPU (pasa con imágenes
        // muy grandes: en H.264, más de 4096 de ancho), primero se prueba el otro códec por hardware; la CPU, al final
        var cpu: (VTCompressionSession, Bool, Bool)? = nil
        search: for hevc in (CODEC_HEVC ? [true, false] : [false, true]) {
            for spec in (ll ? [lowLatency, nil] : [nil]) as [CFDictionary?] {
                var s: VTCompressionSession?
                let st = VTCompressionSessionCreate(
                    allocator: nil, width: Int32(encW), height: Int32(encH),
                    codecType: hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264, encoderSpecification: spec,
                    imageBufferAttributes: nil, compressedDataAllocator: nil,
                    outputCallback: nil, refcon: nil, compressionSessionOut: &s)
                guard st == noErr, let s = s else { continue }
                var v: Unmanaged<CFTypeRef>?
                let hw = VTSessionCopyProperty(s, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                               allocator: nil, valueOut: &v) == noErr ? (v?.takeRetainedValue() as? Bool) : nil
                if hw == false {   // (sin dato, como en el modo baja latencia: es el de hardware)
                    if cpu == nil { cpu = (s, hevc, spec != nil) } else { VTCompressionSessionInvalidate(s) }
                    continue
                }
                if !CODEC_HEVC && hevc { print("Codificador: H.264 no puede por hardware a \(encW)x\(encH); uso HEVC") }
                session = s
                CODEC_HEVC = hevc
                print("Codificador: \(hevc ? "HEVC" : "H.264") por hardware (\(encW)x\(encH))" + (spec != nil ? ", modo baja latencia" : " (sin modo baja latencia)"))
                break search
            }
        }
        if let (s, hevc, lowLat) = cpu {
            if session == nil {
                session = s
                CODEC_HEVC = hevc
                print("Codificador: \(hevc ? "HEVC" : "H.264") por CPU a \(encW)x\(encH), más lento: bajá la calidad" + (lowLat ? ", modo baja latencia" : ""))
            } else { VTCompressionSessionInvalidate(s) }
        }
        if session == nil { return false }

        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        configureRec709(session)
        if CODEC_HEVC {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel, quiet: true)
        } else if !set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_ConstrainedHigh_AutoLevel, quiet: true) {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel, quiet: true)
        }
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_MaxFrameDelayCount, NSNumber(value: 0), quiet: true)
        let qualityEncode = env["VR_QUALITY_ENCODE"] == "1"
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, qualityEncode ? kCFBooleanFalse : kCFBooleanTrue, quiet: true)
        set(kVTCompressionPropertyKey_MaximizePowerEfficiency, kCFBooleanFalse, quiet: true)
        set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: BITRATE))
        let burstBytesPerSec = max(2_000_000, Int(Double(BITRATE) / 8.0 * 1.25))
        set(kVTCompressionPropertyKey_DataRateLimits, [NSNumber(value: burstBytesPerSec), NSNumber(value: 1)] as CFArray, quiet: true)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: FPS))
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: FPS * 5))
        // Enable VideoToolbox Long-Term Reference (LTR) when low-latency rate control is active
        // so UDP packet loss past FEC recovers with a small P-frame instead of a huge IDR spike.
        ltrEnabled = ll && set(kVTCompressionPropertyKey_EnableLTR, kCFBooleanTrue, quiet: true)
        ltr.reset()
        if ltrEnabled { print("[mac] VideoToolbox LTR recovery enabled (\(W)x\(H))") }
        VTCompressionSessionPrepareToEncodeFrames(session)
        return true
    }

    /// Updates AverageBitRate and DataRateLimits live without recreating the VideoToolbox session.
    func setLiveBitrate(_ bps: Int) {
        guard let session else { return }
        let clamped = max(10_000_000, bps)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: clamped))
        let burstBytes = max(2_000_000, Int(Double(clamped) / 8.0 * 1.25))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: [NSNumber(value: burstBytes), NSNumber(value: 1)] as CFArray)
    }

    func acknowledgeLtr(_ wireToken: UInt32) {
        if ltrEnabled { ltr.acknowledge(wireToken: wireToken) }
    }

    /// Chooses VideoToolbox LTR refresh when an acknowledged reference frame is available,
    /// falling back automatically to a full IDR keyframe if recovery stalls (>500 ms) or LTR is off.
    func requestRecovery(preferLtr: Bool) {
        if preferLtr, ltrEnabled, ltr.chooseRecovery(ltrEnabled: true) == .ltrRefresh {
            ltrLock.lock(); pendingLtrRefresh = true; ltrLock.unlock()
            return
        }
        if preferLtr && !ltrEnabled { _ = ltr.chooseRecovery(ltrEnabled: false) }
        shared.requestKey()
    }

    @discardableResult
    private func set(_ key: CFString, _ value: CFTypeRef, quiet: Bool = false) -> Bool {
        let r = VTSessionSetProperty(session, key: key, value: value)
        if r != noErr && !quiet { print("Aviso: el codificador no aceptó \(key) (\(r))") }
        return r == noErr
    }

    private static func extractLtrToken(_ sb: CMSampleBuffer) -> NSNumber? {
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [NSDictionary],
           let first = arr.first,
           let tok = first[kVTSampleAttachmentKey_RequireLTRAcknowledgementToken as String] as? NSNumber {
            return tok
        }
        if let raw = CMGetAttachment(sb, key: kVTSampleAttachmentKey_RequireLTRAcknowledgementToken, attachmentModeOut: nil) {
            return raw as? NSNumber
        }
        return nil
    }

    private static let forceKeyFrameProps: CFDictionary = [
        kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!
    ] as CFDictionary

    func encode(_ pb: CVPixelBuffer, frameNo: Int64, poseId: UInt32, forceKey: Bool, start: UInt64, headsetSgsr: Bool = false) {
        // Never sleep in encodeQueue after a game has already rendered its frame — that only adds
        // dead latency and throttles game submission rate. Encode & transmit immediately.
        let vdActive = vd.isConnected && vd.isVRMode
        let otherActive = native.isConnected || alvr.isConnected || link.isConnected
        if !vdActive && !otherActive {
            shared.endFrame()
            return
        }
        if vdActive && !otherActive, let vdEnc = vdEncoder {
            let shared = self.shared
            vdEnc.encode(pb, frameNo: frameNo, poseId: poseId, forceKey: forceKey, start: start, onlyVD: true) {
                shared.endFrame()
            }
            return
        }
        if vdActive {
            vdEncoder?.encode(pb, frameNo: frameNo, poseId: poseId, forceKey: forceKey, start: start, onlyVD: false, onDone: nil)
        }
        let pbW = CVPixelBufferGetWidth(pb), pbH = CVPixelBufferGetHeight(pb)
        var effectiveKey = forceKey
        if pbW != encW || pbH != encH || headsetSgsr != lastHeadsetSgsr {
            let resized = (pbW != encW || pbH != encH)
            lastHeadsetSgsr = headsetSgsr
            if resized {
                if let s = session { VTCompressionSessionInvalidate(s) }
                session = nil
                encW = pbW; encH = pbH
                _ = makeSession(lowLatency: true)
                effectiveKey = true
            }
            onVideoSizeChange?(encW, encH, headsetSgsr)
        }
        tagRec709(pb)
        var props: CFDictionary? = nil
        var usedLtrRefresh = false
        if effectiveKey && !ltrEnabled {
            props = Self.forceKeyFrameProps
        } else if effectiveKey || ltrEnabled {
            var propsDict: [String: Any] = [:]
            if effectiveKey {
                propsDict[kVTEncodeFrameOptionKey_ForceKeyFrame as String] = true
            } else {
                ltrLock.lock()
                let wantRefresh = pendingLtrRefresh
                pendingLtrRefresh = false
                ltrLock.unlock()
                if wantRefresh {
                    propsDict[kVTEncodeFrameOptionKey_ForceLTRRefresh as String] = true
                    usedLtrRefresh = true
                }
            }
            if ltrEnabled {
                let acks = ltr.drainPendingAcks()
                if !acks.isEmpty {
                    propsDict[kVTEncodeFrameOptionKey_AcknowledgedLTRTokens as String] = acks as CFArray
                }
            }
            if !propsDict.isEmpty { props = propsDict as CFDictionary }
        }
        let pts = CMTime(value: frameNo, timescale: CMTimeScale(FPS))
        let link = self.link, shared = self.shared
        let encT = DispatchTime.now().uptimeNanoseconds
        guard let session else { shared.endFrame(); return }
        let st = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: props, infoFlagsOut: nil
        ) { [weak self] status, flags, sb in
            defer { shared.endFrame() }
            self?.note(ok: status == noErr && sb != nil, dropped: flags.contains(.frameDropped))
            guard status == noErr, let sb = sb, let res = Encoder.toAnnexB(sb) else { return }
            let encDoneNs = DispatchTime.now().uptimeNanoseconds
            let encNs = encDoneNs >= encT ? (encDoneNs - encT) : 0
            let encMs = Double(encNs) / 1e6
            Perf.shared.addEnc(encMs)
            DisplayLock.shared.noteMacEncode(encMs)
            AdaptiveRelease.shared.encoded(t: encDoneNs, durationNs: encNs)
            let annexB = res.0, isKey = res.1
            var wireLtrToken: UInt32 = 0
            if let self, self.ltrEnabled, let vtTok = Encoder.extractLtrToken(sb) {
                wireLtrToken = self.ltr.noteSent(vtToken: vtTok)
            }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 100_000.0 // décimas de ms
            let elapsedU16 = UInt16(min(65535.0, elapsed))
            if Link.videoSink?(annexB, poseId, isKey, usedLtrRefresh, wireLtrToken, elapsedU16) == true {
                if link.isConnected {
                    link.sendWebOnly(Encoder.buildVideoPayload(annexB, poseId: poseId, isKey: isKey, elapsedU16: elapsedU16))
                }
                return
            }
            link.send(Encoder.buildVideoPayload(annexB, poseId: poseId, isKey: isKey, elapsedU16: elapsedU16))
        }
        if st != noErr { shared.endFrame() }
    }

    private static func buildVideoPayload(_ annexB: Data, poseId: UInt32, isKey: Bool, elapsedU16: UInt16) -> Data {
        var payload = Data(count: 8 + annexB.count)
        payload.withUnsafeMutableBytes { dstRaw in
            guard let p = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            p[0] = 1
            p[1] = UInt8((poseId >> 24) & 0xFF)
            p[2] = UInt8((poseId >> 16) & 0xFF)
            p[3] = UInt8((poseId >> 8) & 0xFF)
            p[4] = UInt8(poseId & 0xFF)
            p[5] = isKey ? 1 : 0
            p[6] = UInt8((elapsedU16 >> 8) & 0xFF)
            p[7] = UInt8(elapsedU16 & 0xFF)
            annexB.withUnsafeBytes { srcRaw in
                if let src = srcRaw.baseAddress, !annexB.isEmpty {
                    memcpy(p + 8, src, annexB.count)
                }
            }
        }
        return payload
    }

    /// Convierte la salida de VideoToolbox (AVCC) a Annex-B, que es lo que espera WebCodecs.
    static func toAnnexB(_ sb: CMSampleBuffer) -> (Data, Bool)? {
        var isKey = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [NSDictionary],
           let first = arr.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync as String] as? Bool {
            isKey = !notSync
        }
        guard let bb = CMSampleBufferGetDataBuffer(sb) else { return nil }
        let total = CMBlockBufferGetDataLength(bb)
        guard total >= 4 else { return nil }

        var psCount = 0
        var psOutBytes = 0
        let fmt = isKey ? CMSampleBufferGetFormatDescription(sb) : nil
        let isHevc = fmt.map { CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_HEVC } ?? false
        func getPS(_ fmt: CMFormatDescription, _ i: Int, _ p: UnsafeMutablePointer<UnsafePointer<UInt8>?>?,
                   _ sz: UnsafeMutablePointer<Int>?, _ n: UnsafeMutablePointer<Int>?) -> OSStatus {
            isHevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: p, parameterSetSizeOut: sz,
                                                                        parameterSetCountOut: n, nalUnitHeaderLengthOut: nil)
                   : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: p, parameterSetSizeOut: sz,
                                                                        parameterSetCountOut: n, nalUnitHeaderLengthOut: nil)
        }
        if let fmt {
            _ = getPS(fmt, 0, nil, nil, &psCount)
            for i in 0..<psCount {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                _ = getPS(fmt, i, &ptr, &size, nil)
                if ptr != nil { psOutBytes += 4 + size }
            }
        }

        func fillAnnexB(avccPtr u: UnsafePointer<UInt8>, totalAvcc: Int, avccOutBytes: Int) -> Data {
            let totalOut = psOutBytes + avccOutBytes
            var out = Data(count: totalOut)
            out.withUnsafeMutableBytes { dstRaw in
                guard let dst = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                var pos = 0
                if let fmt {
                    for i in 0..<psCount {
                        var ptr: UnsafePointer<UInt8>?
                        var size = 0
                        _ = getPS(fmt, i, &ptr, &size, nil)
                        if let ptr {
                            dst[pos] = 0; dst[pos + 1] = 0; dst[pos + 2] = 0; dst[pos + 3] = 1
                            pos += 4
                            if size > 0 {
                                memcpy(dst + pos, ptr, size)
                                pos += size
                            }
                        }
                    }
                }
                var off = 0
                while off + 4 <= totalAvcc {
                    let n = Int(u[off]) << 24 | Int(u[off + 1]) << 16 | Int(u[off + 2]) << 8 | Int(u[off + 3])
                    off += 4
                    guard n > 0, off + n <= totalAvcc else { break }
                    dst[pos] = 0; dst[pos + 1] = 0; dst[pos + 2] = 0; dst[pos + 3] = 1
                    pos += 4
                    memcpy(dst + pos, u + off, n)
                    pos += n
                    off += n
                }
            }
            return out
        }

        func countAvccOut(_ u: UnsafePointer<UInt8>, _ totalLen: Int) -> Int {
            var avccOut = 0
            var off = 0
            while off + 4 <= totalLen {
                let n = Int(u[off]) << 24 | Int(u[off + 1]) << 16 | Int(u[off + 2]) << 8 | Int(u[off + 3])
                off += 4
                guard n > 0, off + n <= totalLen else { break }
                avccOut += 4 + n
                off += n
            }
            return avccOut
        }

        // Fast zero-copy path: scan contiguous CMBlockBuffer directly without intermediate [UInt8] copy
        var lengthAtOffset = 0, totalLength = 0
        var dataPtr: UnsafeMutablePointer<CChar>?
        if CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: &totalLength, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
           lengthAtOffset == totalLength, let rawPtr = dataPtr {
            let u = UnsafeRawPointer(rawPtr).assumingMemoryBound(to: UInt8.self)
            let avccOutBytes = countAvccOut(u, total)
            return (fillAnnexB(avccPtr: u, totalAvcc: total, avccOutBytes: avccOutBytes), isKey)
        }
        var raw = [UInt8](repeating: 0, count: total)
        let copied = raw.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: total, destination: $0.baseAddress!)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        let out = raw.withUnsafeBufferPointer { buf -> Data in
            let u = buf.baseAddress!
            let avccOutBytes = countAvccOut(u, total)
            return fillAnnexB(avccPtr: u, totalAvcc: total, avccOutBytes: avccOutBytes)
        }
        return (out, isKey)
    }
}

// MARK: - Virtual Desktop Per-Eye Parallel Encoder
final class VDEyePairEncoder {
    private unowned let vd: VDLink
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let texCache: CVMetalTextureCache
    private let poolLock = NSLock()
    private var eyePool: CVPixelBufferPool?
    private var poolEyeW = 0
    private var poolEyeH = 0
    private var poolFmt: OSType = 0
    private var nv12TexCache: [IOSurfaceID: (w: Int, h: Int, y: MTLTexture, uv: MTLTexture)] = [:]
    private var bgraTexCache: [IOSurfaceID: (w: Int, h: Int, tex: MTLTexture)] = [:]

    private let sessionLock = NSLock()
    private var leftSession: VTCompressionSession?
    private var rightSession: VTCompressionSession?
    private var encW = 0
    private var encH = 0
    private var preferredHevc = CODEC_HEVC
    private var sessionPreferredHevc = CODEC_HEVC
    private var actualHevc = CODEC_HEVC
    private var currentBitrate = BITRATE
    private var notifiedW = W / 2
    private var notifiedH = H
    private var notifiedHevc = CODEC_HEVC

    private let recoveryLock = NSLock()
    private var pendingRecovery = true

    private let leftEncQ = DispatchQueue(label: "vd.enc.left", qos: .userInteractive)
    private let rightEncQ = DispatchQueue(label: "vd.enc.right", qos: .userInteractive)

    private static let forceKeyProps: CFDictionary = [
        kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!
    ] as CFDictionary

    private final class DualJoinState: @unchecked Sendable {
        let lock = NSLock()
        var leftDone = false
        var rightDone = false
        var leftRes: (Data, Bool)?
        var rightRes: (Data, Bool)?
        var doneFired = false
    }

    init?(vd: VDLink) {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let q = dev.makeCommandQueue() else { return nil }
        var tc: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, dev, nil, &tc) == kCVReturnSuccess,
              let tc else { return nil }
        self.vd = vd
        self.device = dev
        self.queue = q
        self.texCache = tc
    }

    deinit {
        sessionLock.lock()
        let oldL = leftSession
        let oldR = rightSession
        leftSession = nil
        rightSession = nil
        sessionLock.unlock()
        if let oldL { leftEncQ.async { VTCompressionSessionInvalidate(oldL) } }
        if let oldR { rightEncQ.async { VTCompressionSessionInvalidate(oldR) } }
    }

    func requestRecovery() {
        recoveryLock.lock()
        pendingRecovery = true
        recoveryLock.unlock()
    }

    private func takePendingRecovery() -> Bool {
        recoveryLock.lock()
        let r = pendingRecovery
        pendingRecovery = false
        recoveryLock.unlock()
        return r
    }

    func updateNegotiatedCodec(hevc: Bool) {
        var oldL: VTCompressionSession?
        var oldR: VTCompressionSession?
        var reconfigArgs: (Int, Int, Bool)?
        sessionLock.lock()
        preferredHevc = hevc
        notifiedW = W / 2
        notifiedH = H
        notifiedHevc = hevc
        if leftSession != nil && (actualHevc != hevc || sessionPreferredHevc != hevc) {
            oldL = leftSession
            oldR = rightSession
            leftSession = nil
            rightSession = nil
        } else if leftSession != nil && (encW != W / 2 || encH != H) {
            notifiedW = encW
            notifiedH = encH
            notifiedHevc = actualHevc
            reconfigArgs = (encW, encH, actualHevc)
        }
        sessionLock.unlock()
        if let oldL { leftEncQ.async { VTCompressionSessionInvalidate(oldL) } }
        if let oldR { rightEncQ.async { VTCompressionSessionInvalidate(oldR) } }
        if oldL != nil || oldR != nil { requestRecovery() }
        if let (rw, rh, rHevc) = reconfigArgs {
            vd.sendReconfigure(eyeW: rw, eyeH: rh, hevc: rHevc)
        }
    }

    func setLiveBitrate(_ perEyeBps: Int) {
        let clamped = max(5_000_000, perEyeBps)
        sessionLock.lock()
        currentBitrate = clamped * 2
        let ls = leftSession
        let rs = rightSession
        sessionLock.unlock()
        let apply: (VTCompressionSession) -> Void = { s in
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: clamped))
            let burstBytes = max(1_000_000, Int(Double(clamped) / 8.0 * 1.25))
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: [NSNumber(value: burstBytes), NSNumber(value: 1)] as CFArray)
        }
        if let ls { leftEncQ.async { apply(ls) } }
        if let rs { rightEncQ.async { apply(rs) } }
    }

    private func configureSession(_ s: VTCompressionSession, hevc: Bool, perEyeBps: Int) {
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        configureRec709(s)
        if hevc {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else if VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_ConstrainedHigh_AutoLevel) != noErr {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 0))
        let qualityEncode = env["VR_QUALITY_ENCODE"] == "1"
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                             value: qualityEncode ? kCFBooleanFalse : kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaximizePowerEfficiency, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: perEyeBps))
        let burstBytes = max(1_000_000, Int(Double(perEyeBps) / 8.0 * 1.25))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: [NSNumber(value: burstBytes), NSNumber(value: 1)] as CFArray)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: FPS))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: FPS * 5))
        VTCompressionSessionPrepareToEncodeFrames(s)
    }

    private func createEyeSession(width: Int, height: Int, hevc: Bool, spec: CFDictionary?) -> (VTCompressionSession, Bool)? {
        var s: VTCompressionSession?
        let st = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: spec, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &s)
        guard st == noErr, let s else { return nil }
        var v: Unmanaged<CFTypeRef>?
        let hw = VTSessionCopyProperty(s, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                       allocator: nil, valueOut: &v) == noErr ? (v?.takeRetainedValue() as? Bool) : nil
        return (s, hw != false)
    }

    private func ensureSessions(eyeW: Int, eyeH: Int) -> (VTCompressionSession, VTCompressionSession)? {
        var notifyArgs: (Int, Int, Bool)?
        var oldL: VTCompressionSession?
        var oldR: VTCompressionSession?
        sessionLock.lock()
        if let ls = leftSession, let rs = rightSession,
           encW == eyeW, encH == eyeH, sessionPreferredHevc == preferredHevc {
            sessionLock.unlock()
            return (ls, rs)
        }
        oldL = leftSession
        oldR = rightSession
        leftSession = nil
        rightSession = nil
        encW = eyeW
        encH = eyeH
        let targetPreferredHevc = preferredHevc

        let lowLatency = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String: true] as CFDictionary
        let codecs = targetPreferredHevc ? [true, false] : [false, true]
        let specs: [CFDictionary?] = [lowLatency, nil]
        var cpuFallback: (VTCompressionSession, VTCompressionSession, Bool)?
        var chosen: (VTCompressionSession, VTCompressionSession, Bool)?

        search: for hevc in codecs {
            for spec in specs {
                guard let (ls, lHw) = createEyeSession(width: eyeW, height: eyeH, hevc: hevc, spec: spec) else { continue }
                guard let (rs, rHw) = createEyeSession(width: eyeW, height: eyeH, hevc: hevc, spec: spec) else {
                    VTCompressionSessionInvalidate(ls)
                    continue
                }
                if lHw && rHw {
                    chosen = (ls, rs, hevc)
                    break search
                }
                if cpuFallback == nil {
                    cpuFallback = (ls, rs, hevc)
                } else {
                    VTCompressionSessionInvalidate(ls)
                    VTCompressionSessionInvalidate(rs)
                }
            }
        }
        if chosen != nil {
            if let fb = cpuFallback {
                VTCompressionSessionInvalidate(fb.0)
                VTCompressionSessionInvalidate(fb.1)
            }
        } else {
            chosen = cpuFallback
        }
        guard let (ls, rs, chosenHevc) = chosen else {
            sessionLock.unlock()
            if let oldL { leftEncQ.async { VTCompressionSessionInvalidate(oldL) } }
            if let oldR { rightEncQ.async { VTCompressionSessionInvalidate(oldR) } }
            return nil
        }

        let perEyeBps = max(5_000_000, currentBitrate / 2)
        configureSession(ls, hevc: chosenHevc, perEyeBps: perEyeBps)
        configureSession(rs, hevc: chosenHevc, perEyeBps: perEyeBps)
        leftSession = ls
        rightSession = rs
        sessionPreferredHevc = targetPreferredHevc
        actualHevc = chosenHevc
        print("[vd] Per-eye encoder ready: 2x \(eyeW)x\(eyeH) \(chosenHevc ? "HEVC" : "H.264") @ \(perEyeBps / 1_000_000) Mbps/eye")

        if eyeW != notifiedW || eyeH != notifiedH || chosenHevc != notifiedHevc {
            notifiedW = eyeW
            notifiedH = eyeH
            notifiedHevc = chosenHevc
            notifyArgs = (eyeW, eyeH, chosenHevc)
        }
        sessionLock.unlock()

        if let oldL { leftEncQ.async { VTCompressionSessionInvalidate(oldL) } }
        if let oldR { rightEncQ.async { VTCompressionSessionInvalidate(oldR) } }
        requestRecovery()
        if let (nw, nh, nHevc) = notifyArgs {
            vd.sendReconfigure(eyeW: nw, eyeH: nh, hevc: nHevc)
        }
        return (ls, rs)
    }

    private func dequeueEyeBuffersLocked(eyeW: Int, eyeH: Int, format: OSType) -> (CVPixelBuffer, CVPixelBuffer)? {
        if eyePool == nil || poolEyeW != eyeW || poolEyeH != eyeH || poolFmt != format {
            let pbAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: eyeW,
                kCVPixelBufferHeightKey as String: eyeH,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ]
            let poolAttrs: [String: Any] = [kCVPixelBufferPoolMinimumBufferCountKey as String: 6]
            var np: CVPixelBufferPool?
            if CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, pbAttrs as CFDictionary, &np) == kCVReturnSuccess {
                eyePool = np
                poolEyeW = eyeW
                poolEyeH = eyeH
                poolFmt = format
                nv12TexCache.removeAll(keepingCapacity: true)
                bgraTexCache.removeAll(keepingCapacity: true)
                CVMetalTextureCacheFlush(texCache, 0)
            } else {
                return nil
            }
        }
        guard let pool = eyePool else { return nil }
        var lOut: CVPixelBuffer?, rOut: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &lOut) == kCVReturnSuccess, let lPb = lOut,
              CVPixelBufferPoolCreatePixelBuffer(nil, pool, &rOut) == kCVReturnSuccess, let rPb = rOut else {
            return nil
        }
        return (lPb, rPb)
    }

    func clearTextureCaches() {
        poolLock.lock()
        nv12TexCache.removeAll(keepingCapacity: true)
        bgraTexCache.removeAll(keepingCapacity: true)
        CVMetalTextureCacheFlush(texCache, 0)
        poolLock.unlock()
    }

    private func nv12TexturesLocked(for pb: CVPixelBuffer, width: Int, height: Int) -> (y: MTLTexture, uv: MTLTexture, keep: [AnyObject])? {
        if let surf = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() {
            let sid = IOSurfaceGetID(surf)
            if sid != 0, let hit = nv12TexCache[sid], hit.w == width, hit.h == height {
                return (hit.y, hit.uv, [pb, hit.y, hit.uv])
            }
            let dy = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false)
            dy.storageMode = .shared
            dy.usage = [.shaderRead, .shaderWrite]
            let duv = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg8Unorm, width: width / 2, height: height / 2, mipmapped: false)
            duv.storageMode = .shared
            duv.usage = [.shaderRead, .shaderWrite]
            if let ty = device.makeTexture(descriptor: dy, iosurface: surf, plane: 0),
               let tuv = device.makeTexture(descriptor: duv, iosurface: surf, plane: 1) {
                if sid != 0 {
                    if nv12TexCache.count >= 32 { nv12TexCache.removeAll(keepingCapacity: true) }
                    nv12TexCache[sid] = (width, height, ty, tuv)
                }
                return (ty, tuv, [pb, ty, tuv])
            }
        }
        var cY: CVMetalTexture?, cUV: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, texCache, pb, nil, .r8Unorm, width, height, 0, &cY) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(nil, texCache, pb, nil, .rg8Unorm, width / 2, height / 2, 1, &cUV) == kCVReturnSuccess,
              let cY, let cUV,
              let ty = CVMetalTextureGetTexture(cY),
              let tuv = CVMetalTextureGetTexture(cUV) else {
            return nil
        }
        return (ty, tuv, [cY, cUV])
    }

    private func bgraTextureLocked(for pb: CVPixelBuffer, width: Int, height: Int) -> (tex: MTLTexture, keep: [AnyObject])? {
        if let surf = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() {
            let sid = IOSurfaceGetID(surf)
            if sid != 0, let hit = bgraTexCache[sid], hit.w == width, hit.h == height {
                return (hit.tex, [pb, hit.tex])
            }
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            td.storageMode = .shared
            td.usage = [.shaderRead, .shaderWrite]
            if let tex = device.makeTexture(descriptor: td, iosurface: surf, plane: 0) {
                if sid != 0 {
                    if bgraTexCache.count >= 32 { bgraTexCache.removeAll(keepingCapacity: true) }
                    bgraTexCache[sid] = (width, height, tex)
                }
                return (tex, [pb, tex])
            }
        }
        var cB: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, texCache, pb, nil, .bgra8Unorm, width, height, 0, &cB) == kCVReturnSuccess,
              let cB,
              let tex = CVMetalTextureGetTexture(cB) else {
            return nil
        }
        return (tex, [cB])
    }

    func encode(_ pb: CVPixelBuffer, frameNo: Int64, poseId: UInt32, forceKey: Bool, start: UInt64,
                onlyVD: Bool, onDone: (() -> Void)?) {
        let state = DualJoinState()
        func fireDoneOnce() {
            state.lock.lock()
            let shouldFire = !state.doneFired
            state.doneFired = true
            state.lock.unlock()
            if shouldFire { onDone?() }
        }

        let pbW = CVPixelBufferGetWidth(pb), pbH = CVPixelBufferGetHeight(pb)
        let planeCount = CVPixelBufferGetPlaneCount(pb)
        let isBiPlanar = planeCount == 2
        let eyeW = isBiPlanar ? ((pbW / 2) & ~1) : (pbW / 2)
        let eyeH = isBiPlanar ? (pbH & ~1) : pbH
        guard eyeW >= 64, eyeH >= 64 else { fireDoneOnce(); return }

        guard let (ls, rs) = ensureSessions(eyeW: eyeW, eyeH: eyeH) else {
            requestRecovery()
            fireDoneOnce()
            return
        }

        guard let cb = queue.makeCommandBuffer(),
              let blit = cb.makeBlitCommandEncoder() else {
            requestRecovery()
            fireDoneOnce()
            return
        }

        let fmt = CVPixelBufferGetPixelFormatType(pb)
        var keepTextures: [AnyObject] = []
        let leftPb: CVPixelBuffer
        let rightPb: CVPixelBuffer

        poolLock.lock()
        guard let (lPb, rPb) = dequeueEyeBuffersLocked(eyeW: eyeW, eyeH: eyeH, format: fmt) else {
            poolLock.unlock()
            blit.endEncoding()
            requestRecovery()
            fireDoneOnce()
            return
        }
        leftPb = lPb
        rightPb = rPb

        if isBiPlanar {
            let uvW = eyeW / 2, uvH = eyeH / 2
            guard let srcTex = nv12TexturesLocked(for: pb, width: pbW, height: pbH),
                  let leftTex = nv12TexturesLocked(for: leftPb, width: eyeW, height: eyeH),
                  let rightTex = nv12TexturesLocked(for: rightPb, width: eyeW, height: eyeH) else {
                poolLock.unlock()
                blit.endEncoding()
                requestRecovery()
                fireDoneOnce()
                return
            }
            poolLock.unlock()
            keepTextures = srcTex.keep + leftTex.keep + rightTex.keep
            let ySize = MTLSize(width: eyeW, height: eyeH, depth: 1)
            let uvSize = MTLSize(width: uvW, height: uvH, depth: 1)
            blit.copy(from: srcTex.y, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: ySize,
                      to: leftTex.y, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.copy(from: srcTex.uv, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: uvSize,
                      to: leftTex.uv, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.copy(from: srcTex.y, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: eyeW, y: 0, z: 0), sourceSize: ySize,
                      to: rightTex.y, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.copy(from: srcTex.uv, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: uvW, y: 0, z: 0), sourceSize: uvSize,
                      to: rightTex.uv, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        } else {
            guard let srcTex = bgraTextureLocked(for: pb, width: pbW, height: pbH),
                  let leftTex = bgraTextureLocked(for: leftPb, width: eyeW, height: eyeH),
                  let rightTex = bgraTextureLocked(for: rightPb, width: eyeW, height: eyeH) else {
                poolLock.unlock()
                blit.endEncoding()
                requestRecovery()
                fireDoneOnce()
                return
            }
            poolLock.unlock()
            keepTextures = srcTex.keep + leftTex.keep + rightTex.keep
            let size = MTLSize(width: eyeW, height: eyeH, depth: 1)
            blit.copy(from: srcTex.tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: size,
                      to: leftTex.tex, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.copy(from: srcTex.tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: eyeW, y: 0, z: 0), sourceSize: size,
                      to: rightTex.tex, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        }
        blit.endEncoding()

        tagRec709(leftPb)
        tagRec709(rightPb)

        let effectiveKey = forceKey || takePendingRecovery()
        let props: CFDictionary? = effectiveKey ? Self.forceKeyProps : nil
        let pts = CMTime(value: frameNo, timescale: CMTimeScale(FPS))

        cb.addCompletedHandler { [weak self] cmdBuf in
            withExtendedLifetime((pb, keepTextures)) {
                guard let self else { fireDoneOnce(); return }
                guard cmdBuf.status == .completed else {
                    self.requestRecovery()
                    fireDoneOnce()
                    return
                }
                let encT = DispatchTime.now().uptimeNanoseconds

                func finishEye(isLeft: Bool, res: (Data, Bool)?) {
                    state.lock.lock()
                    if isLeft {
                        if state.leftDone { state.lock.unlock(); return }
                        state.leftRes = res
                        state.leftDone = true
                    } else {
                        if state.rightDone { state.lock.unlock(); return }
                        state.rightRes = res
                        state.rightDone = true
                    }
                    let ready = state.leftDone && state.rightDone
                    let l = state.leftRes
                    let r = state.rightRes
                    state.lock.unlock()
                    guard ready else { return }

                    fireDoneOnce()

                    guard let (lData, lKey) = l, let (rData, rKey) = r, lKey == rKey else {
                        self.requestRecovery()
                        return
                    }
                    let encDoneNs = DispatchTime.now().uptimeNanoseconds
                    let encNs = encDoneNs >= encT ? (encDoneNs - encT) : 0
                    let encMs = Double(encNs) / 1e6
                    if onlyVD {
                        Perf.shared.addEnc(encMs)
                        DisplayLock.shared.noteMacEncode(encMs)
                        AdaptiveRelease.shared.encoded(t: encDoneNs, durationNs: encNs)
                    }
                    let elapsedNs = encDoneNs >= start ? (encDoneNs - start) : 0
                    let elapsed = Double(elapsedNs) / 100_000.0
                    let elapsedU16 = UInt16(min(65535.0, elapsed))
                    self.vd.sendVideoDual(eye0: lData, eye1: rData, poseId: poseId, isKey: lKey && rKey, elapsedTenths: elapsedU16)
                }

                func encodeEye(session: VTCompressionSession, buffer: CVPixelBuffer, isLeft: Bool) {
                    let st = VTCompressionSessionEncodeFrame(
                        session, imageBuffer: buffer, presentationTimeStamp: pts, duration: .invalid,
                        frameProperties: props, infoFlagsOut: nil
                    ) { status, _, sb in
                        if status == noErr, let sb, let res = Encoder.toAnnexB(sb) {
                            finishEye(isLeft: isLeft, res: res)
                        } else {
                            finishEye(isLeft: isLeft, res: nil)
                        }
                    }
                    if st != noErr {
                        finishEye(isLeft: isLeft, res: nil)
                    }
                }

                self.leftEncQ.async { encodeEye(session: ls, buffer: leftPb, isLeft: true) }
                self.rightEncQ.async { encodeEye(session: rs, buffer: rightPb, isLeft: false) }
            }
        }
        cb.commit()
    }
}

// MARK: - Renderizador Metal
struct Inst { var model: simd_float4x4; var color: SIMD4<Float> }

let shaderSource = """
#include <metal_stdlib>
using namespace metal;
struct Inst { float4x4 model; float4 color; };
struct VOut { float4 pos [[position]]; float4 color; };
vertex VOut vmain(uint vid [[vertex_id]], uint iid [[instance_id]],
                  const device packed_float3* verts [[buffer(0)]],
                  const device Inst* insts [[buffer(1)]],
                  constant float4x4& vp [[buffer(2)]]) {
    float3 p = float3(verts[vid]);
    VOut o;
    o.pos = vp * insts[iid].model * float4(p, 1.0);
    float shade = 0.75 + 0.5 * p.y + 0.3 * p.x;
    o.color = float4(insts[iid].color.rgb * shade, 1.0);
    return o;
}
fragment float4 fmain(VOut in [[stage_in]]) { return in.color; }
struct QOut { float4 pos [[position]]; float2 uv; };
vertex QOut vquad(uint vid [[vertex_id]], constant float4* c [[buffer(0)]], constant float4x4& vp [[buffer(1)]]) {
    uint idx[6] = {0, 1, 2, 0, 2, 3};
    float2 uvs[4] = {float2(0, 1), float2(1, 1), float2(1, 0), float2(0, 0)};
    uint i = idx[vid];
    QOut o; o.pos = vp * c[i]; o.uv = uvs[i]; return o;
}
fragment float4 fquad(QOut in [[stage_in]], texture2d<float> t [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return float4(t.sample(s, in.uv).rgb, 1.0);
}
"""

final class Renderer {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let quadPipeline: MTLRenderPipelineState
    var lobby: Lobby?
    let depthState: MTLDepthStencilState
    let depthTex: MTLTexture
    let cubeBuf: MTLBuffer
    var instBuffers: [MTLBuffer] = []
    var bufIndex = 0
    var frameNo: Int64 = 0
    var pool: CVPixelBufferPool!
    var texCache: CVMetalTextureCache!
    let encoder: Encoder
    let shared: Shared
    let extra: [(SIMD3<Float>, Float, SIMD4<Float>)]

    init?(encoder: Encoder, shared: Shared) {
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue() else {
            print("ERROR: Metal no disponible"); return nil
        }
        device = dev; queue = q
        self.encoder = encoder; self.shared = shared
        do {
            let lib = try dev.makeLibrary(source: shaderSource, options: nil)
            let pd = MTLRenderPipelineDescriptor()
            pd.vertexFunction = lib.makeFunction(name: "vmain")
            pd.fragmentFunction = lib.makeFunction(name: "fmain")
            pd.colorAttachments[0].pixelFormat = .bgra8Unorm
            pd.depthAttachmentPixelFormat = .depth32Float
            pipeline = try dev.makeRenderPipelineState(descriptor: pd)
            let qd = MTLRenderPipelineDescriptor()
            qd.vertexFunction = lib.makeFunction(name: "vquad")
            qd.fragmentFunction = lib.makeFunction(name: "fquad")
            qd.colorAttachments[0].pixelFormat = .bgra8Unorm
            qd.depthAttachmentPixelFormat = .depth32Float
            quadPipeline = try dev.makeRenderPipelineState(descriptor: qd)
        } catch {
            print("ERROR compilando shaders: \(error)"); return nil
        }
        let dd = MTLDepthStencilDescriptor()
        dd.depthCompareFunction = .lessEqual
        dd.isDepthWriteEnabled = true
        depthState = dev.makeDepthStencilState(descriptor: dd)!
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: SW, height: SH, mipmapped: false)
        td.usage = .renderTarget
        td.storageMode = .private
        depthTex = dev.makeTexture(descriptor: td)!

        // Cubo unitario: 6 caras x 2 triángulos
        let faces: [[Float]] = [
            [-1,-1,1, 1,-1,1, 1,1,1, -1,1,1], [1,-1,-1, -1,-1,-1, -1,1,-1, 1,1,-1],
            [-1,-1,-1, -1,-1,1, -1,1,1, -1,1,-1], [1,-1,1, 1,-1,-1, 1,1,-1, 1,1,1],
            [-1,1,1, 1,1,1, 1,1,-1, -1,1,-1], [-1,-1,-1, 1,-1,-1, 1,-1,1, -1,-1,1]]
        var verts: [Float] = []
        for f in faces { for i in [0, 1, 2, 0, 2, 3] { verts += [f[i*3] * 0.5, f[i*3+1] * 0.5, f[i*3+2] * 0.5] } }
        cubeBuf = dev.makeBuffer(bytes: verts, length: verts.count * 4, options: .storageModeShared)!

        // Cubos extra en posiciones pseudoaleatorias fijas
        var seed: UInt32 = 12345
        func rnd() -> Float { seed = seed &* 1664525 &+ 1013904223; return Float(seed >> 8) / Float(1 << 24) }
        var ex: [(SIMD3<Float>, Float, SIMD4<Float>)] = []
        for _ in 0..<EXTRA_CUBES {
            let a = rnd() * 2 * .pi, r = 3.5 + rnd() * 6, y = 0.3 + rnd() * 5
            ex.append((SIMD3<Float>(cos(a) * r, y, sin(a) * r), 0.1 + rnd() * 0.3,
                       SIMD4<Float>(0.3 + rnd() * 0.7, 0.3 + rnd() * 0.7, 0.3 + rnd() * 0.7, 1)))
        }
        extra = ex

        let maxInst = 160 + EXTRA_CUBES
        for _ in 0..<3 {
            instBuffers.append(dev.makeBuffer(length: maxInst * MemoryLayout<Inst>.stride, options: .storageModeShared)!)
        }

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: W,
            kCVPixelBufferHeightKey as String: H,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        var p: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p)
        var tc: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, dev, nil, &tc)
        guard let pp = p, let tcc = tc else { print("ERROR: no se pudo crear el pool de imágenes"); return nil }
        pool = pp; texCache = tcc
        print("GPU: \(dev.name) · \(W)x\(H) (\(EYE) por ojo) · \(FPS) fps · \(BITRATE / 1_000_000) Mbps · \(EXTRA_CUBES) cubos extra")
    }

    func scene(_ t: Float) -> [Inst] {
        var out: [Inst] = []
        let grid = SIMD4<Float>(0.35, 0.3, 0.5, 1)
        for i in -5...5 {
            out.append(Inst(model: trs(Float(i), 0, 0, 0.02, 0.01, 10), color: grid))
            out.append(Inst(model: trs(0, 0, Float(i), 10, 0.01, 0.02), color: grid))
        }
        // Anillo de cubos de colores alrededor tuyo
        for i in 0..<12 {
            let a = Float(i) / 12 * 2 * .pi + t * 0.2
            let x = cos(a) * 2.2, z = sin(a) * 2.2, y = 1.3 + 0.2 * sin(t * 1.5 + Float(i))
            let hue = Float(i) / 12
            let col = SIMD4<Float>(0.5 + 0.5 * cos(6.28 * hue), 0.5 + 0.5 * cos(6.28 * (hue - 0.33)),
                                   0.5 + 0.5 * cos(6.28 * (hue - 0.66)), 1)
            out.append(Inst(model: trs(x, y, z, 1, 1, 1) * rotY(t + Float(i)) * rotX(t * 0.7) * trs(0, 0, 0, 0.35, 0.35, 0.35), color: col))
        }
        for (x, z) in [(-3, -3), (3, -3), (-3, 3), (3, 3)] as [(Float, Float)] {
            out.append(Inst(model: trs(x, 1.5, z, 0.25, 3, 0.25), color: SIMD4<Float>(0.9, 0.6, 0.3, 1)))
        }
        for (p, s, c) in extra {
            out.append(Inst(model: trs(p.x, p.y, p.z, 1, 1, 1) * rotY(t * 0.5 + p.x) * trs(0, 0, 0, s, s, s), color: c))
        }
        return out
    }

    func render(pose: Pose, t: Float) {
        guard shared.beginFrame() else { return }
        let start = DispatchTime.now().uptimeNanoseconds
        var pbOut: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOut)
        var cvTexOut: CVMetalTexture?
        if let pb = pbOut {
            CVMetalTextureCacheCreateTextureFromImage(nil, texCache, pb, nil, .bgra8Unorm, W, H, 0, &cvTexOut)
        }
        guard let pb = pbOut, let cvTex = cvTexOut, let tex = CVMetalTextureGetTexture(cvTex),
              let cb = queue.makeCommandBuffer() else { shared.endFrame(); return }

        lobby?.update(pose: pose)
        var insts = lobby?.cubes() ?? scene(t)
        if insts.count > 160 + EXTRA_CUBES { insts.removeLast(insts.count - 160 - EXTRA_CUBES) }
        let quads = lobby?.quads() ?? []
        let ib = instBuffers[bufIndex]
        bufIndex = (bufIndex + 1) % instBuffers.count
        insts.withUnsafeBytes { _ = memcpy(ib.contents(), $0.baseAddress!, $0.count) }

        let rp = MTLRenderPassDescriptor()
        // (con foveated encoding se dibuja la imagen completa y después se achica el borde)
        let fv = Foveator.shared, full = fv?.source(SW, SH, .bgra8Unorm)
        rp.colorAttachments[0].texture = full ?? tex
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0.10, green: 0.06, blue: 0.14, alpha: 1)
        rp.colorAttachments[0].storeAction = .store
        rp.depthAttachment.texture = depthTex
        rp.depthAttachment.loadAction = .clear
        rp.depthAttachment.clearDepth = 1
        rp.depthAttachment.storeAction = .dontCare
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { shared.endFrame(); return }
        enc.setRenderPipelineState(pipeline)
        enc.setDepthStencilState(depthState)
        enc.setVertexBuffer(cubeBuf, offset: 0, index: 0)
        enc.setVertexBuffer(ib, offset: 0, index: 1)
        for (i, eye) in pose.eyes.prefix(2).enumerated() {
            enc.setViewport(MTLViewport(originX: Double(i * EYE), originY: 0, width: Double(EYE), height: Double(SH), znear: 0, zfar: 1))
            var vp = zFix * eye.proj * eye.view
            enc.setVertexBytes(&vp, length: MemoryLayout<simd_float4x4>.stride, index: 2)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: insts.count)
            if !quads.isEmpty {
                enc.setRenderPipelineState(quadPipeline)
                for q in quads {
                    var c = q.corners
                    enc.setVertexBytes(&c, length: MemoryLayout<SIMD4<Float>>.stride * 4, index: 0)
                    enc.setVertexBytes(&vp, length: MemoryLayout<simd_float4x4>.stride, index: 1)
                    enc.setFragmentTexture(q.texture, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                }
                enc.setRenderPipelineState(pipeline)
                enc.setVertexBuffer(cubeBuf, offset: 0, index: 0)
                enc.setVertexBuffer(ib, offset: 0, index: 1)
            }
        }
        enc.endEncoding()
        if let fv, let full { fv.warp(cb, full, into: tex) }

        let n = shared.nextFrameNo()
        let key = shared.takeKey()
        let encoder = self.encoder
        let poseId = pose.id
        cb.addCompletedHandler { _ in
            withExtendedLifetime(cvTex) {
                encoder.encode(pb, frameNo: n, poseId: poseId, forceKey: key, start: start)
            }
        }
        cb.commit()
    }
}


/// El modelo del Quest conectado (Build.MODEL, del mensaje con que se empareja) y la resolución por ojo que recomienda
/// su OpenXR
enum QuestModel {
    static var name = ""
    static var nativeEye: (w: Int, h: Int)? {
        let n = name.lowercased()
        if n.contains("quest 3s") || n.contains("quest 2") { return (1832, 1920) }
        if n.contains("quest 3") { return (2064, 2208) }
        if n.contains("quest pro") { return (1800, 1920) }
        return nil
    }
    /// Los controles del visor, para que SteamVR muestre los mismos: Touch Plus (Quest 3 y 3S), Touch Pro (Quest Pro)
    /// o los de Quest 2 (sin saber cuál es)
    static var controllers: String {
        let n = name.lowercased()
        if n.contains("quest 3") { return "plus" }
        if n.contains("quest pro") { return "pro" }
        return "quest2"
    }
}

// MARK: - Ajustes avanzados por juego
/// Escala de render (el juego dibuja menos píxeles y MetalFX lo agranda), escala automática (se ajusta sola entre
/// sesiones según los cuadros por segundo), campo de visión recortado y emular controles de Index. Hay unos para todos
/// los juegos ("") y cada juego guarda solo lo que se cambió para él. Se guardan en perfiles_juegos.json.
final class GameProfiles {
    static let shared = GameProfiles()
    struct P: Codable { var scale: Double?; var auto: Bool?; var fovk: Double?; var index: Bool?; var vive: Bool?
                        var eye: Int?; var eyeH: Int?; var fps: Int?; var mbps: Int?; var fov: String? }   // (calidad propia del juego)
    private let lock = NSLock()
    private var data: [String: P] = [:]
    private let file = URL(fileURLWithPath: "perfiles_juegos.json")
    private(set) var current = ""          // el juego abierto ("" = ninguno)
    private(set) var activeK = 1.0         // campo de visión del juego abierto (lo que se le pidió)
    private var autoN = 0, autoFps = 0.0, autoGame = 0.0, autoHz = 0.0, autoSince = 0.0
    private var mtime: Date?
    private let watcher = VnodeWatcher(path: "perfiles_juegos.json")
    /// Juegos que solo muestran sus controles y punteros con controles de Vive (vale si no se eligió otra cosa)
    static let viveByDefault: Set<String> = ["Kayak VR"]
    init() { reload() }
    /// Lee el archivo si cambió (VRmin Host también lo edita, desde sus Ajustes)
    private func reload() {
        guard watcher.takeDirty() else { return }
        let t = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        guard t != mtime else { return }
        mtime = t
        if let d = try? Data(contentsOf: file), let o = try? JSONDecoder().decode([String: P].self, from: d) { data = o }
    }
    private func save() {
        if let d = try? JSONEncoder().encode(data) { try? d.write(to: file) }
        mtime = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        watcher.markDirty()
    }
    /// Lo que vale para un juego: lo de todos los juegos con lo suyo encima
    func effective(_ key: String) -> (scale: Double, auto: Bool, fovk: Double, index: Bool, vive: Bool) {
        lock.lock(); defer { lock.unlock() }
        reload()
        let a = data[""] ?? P(), g = key.isEmpty ? P() : (data[key] ?? P())
        return (min(1, max(0.5, g.scale ?? a.scale ?? 1)), g.auto ?? a.auto ?? false, min(1, max(0.75, g.fovk ?? a.fovk ?? 1)), g.index ?? a.index ?? false,
                g.vive ?? (GameProfiles.viveByDefault.contains(key) ? true : a.vive ?? false))
    }
    func hasOwn(_ key: String) -> Bool { lock.lock(); defer { lock.unlock() }; return !key.isEmpty && data[key] != nil }
    /// El juego que se abrió: por la carpeta lanzada desde Obelisk / SteamVR, la carpeta de Steam o el nombre del juego
    func begin(app: String) {
        let fromLauncher = (app == "SteamVR" || env["OBELISK_VR_HOST"] == "1") ? GameProfiles.launchingFolder() : nil
        let key = fromLauncher ?? GameProfiles.steamFolder() ?? app
        lock.lock(); current = key; autoN = 0; autoFps = 0; autoGame = 0; autoSince = Date().timeIntervalSince1970; lock.unlock()
        let e = effective(key)
        lock.lock(); activeK = e.fovk; lock.unlock()
        print("[juego] Ajustes de «\(key)»: escala \(Int(e.scale * 100)) %\(e.auto ? " (automática)" : ""), campo de visión \(Int(e.fovk * 100)) %\(e.index ? ", controles de Index" : "")\(e.vive ? ", controles de Vive" : "")")
    }
    /// La línea "config" para el runtime (con «pv»: son los ajustes de este juego). «nw»/«nh»: la resolución de la
    /// pantalla del Quest por ojo, para el driver de SteamVR: con SteamVR real el juego dibuja a la resolución de VRmin
    /// («eye», con la forma de la pantalla del Quest), igual que con OpenComposite. «sres»: «SteamVR elige la resolución»
    /// en VRmin Host (archivo «steamvr_resolucion»): la de la pantalla del Quest y el ajuste de resolución de SteamVR
    func configLine(fps: Int, hello: Bool) -> String {
        let e = effective(current)
        let eye = max(256, Int((Double(EYE) * e.scale * e.fovk / 8).rounded()) * 8)
        let eyeH = max(256, Int((Double(EYE_H) * e.scale * e.fovk / 8).rounded()) * 8)
        let native = QuestModel.nativeEye.map { ",\"nw\":\($0.w),\"nh\":\($0.h)" } ?? ""
        // «vg»: Modo Centinela (el runtime adelanta las poses al momento en que se ve el cuadro: no hay reproyección)
        return "{\"type\":\"config\",\"eye\":\(eye),\"eyeH\":\(eyeH),\"fps\":\(fps),\"fovk\":\(String(format: "%.3f", e.fovk)),\"index\":\(e.index ? 1 : 0),\"vive\":\(e.vive ? 1 : 0),\"vg\":\(Vigia.shared.on ? 1 : 0)\(native),\"ctl\":\"\(QuestModel.controllers)\"\(FileManager.default.fileExists(atPath: "steamvr_resolucion") ? ",\"sres\":1" : "")\(hello ? ",\"pv\":1" : "")}"
    }
    /// Desde el Quest: cambiar lo de un juego ("game": el abierto; "key:<carpeta>": cualquiera) o lo de todos ("all"),
    /// o volver a lo de todos
    func apply(scope: String, scale: Double?, auto: Bool?, fovk: Double?, index: Bool?, vive: Bool? = nil, reset: Bool,
               eye: Int? = nil, eyeH: Int? = nil, fps: Int? = nil, mbps: Int? = nil, fov: String? = nil) {
        lock.lock()
        reload()
        let key = scope == "game" ? current : scope.hasPrefix("key:") ? String(scope.dropFirst(4)) : ""
        if scope != "all" && key.isEmpty { lock.unlock(); return }
        if reset { data[key] = nil }
        else {
            var p = data[key] ?? P()
            if let v = scale { p.scale = min(1, max(0.5, v)) }
            if let v = auto { p.auto = v }
            if let v = fovk { p.fovk = min(1, max(0.75, v)) }
            if let v = index { p.index = v }
            if let v = vive { p.vive = v }
            if !key.isEmpty {   // (la calidad de «todos» es la general de VRmin Host, no va acá)
                if eye == 0 { p.eye = nil; p.eyeH = nil; p.fps = nil; p.mbps = nil; p.fov = nil }   // («Como todos los juegos»: su calidad vuelve a la general)
                if let v = eye, (512...2560).contains(v) {
                    p.eye = v
                    p.eyeH = (eyeH.flatMap { (512...2560).contains($0) ? $0 : nil }) ?? v
                }
                if let v = fps, [72, 80, 90, 120].contains(v) { p.fps = v }
                if let v = mbps, (10...500).contains(v) { p.mbps = v }
                if let v = fov, v.count < 80 { p.fov = v }
            }
            data[key] = p
        }
        save()
        lock.unlock()
        print("[juego] Ajustes avanzados de \(key.isEmpty ? "todos los juegos" : "«\(key)»") guardados (se aplican la próxima vez que se abra el juego)")
    }
    /// Lo que ve el Quest en Ajustes › Avanzado
    func state() -> [String: Any] {
        let a = effective("")
        var o: [String: Any] = ["all": ["scale": a.scale, "auto": a.auto, "fovk": a.fovk, "index": a.index, "vive": a.vive]]
        // Los juegos con ajustes propios (lo que eligió el usuario para cada uno; lo demás sale de «all»)
        lock.lock()
        reload()
        var own: [String: Any] = [:]
        for (k, p) in data where !k.isEmpty {
            var g: [String: Any] = [:]
            if let v = p.scale { g["scale"] = v }; if let v = p.auto { g["auto"] = v }
            if let v = p.fovk { g["fovk"] = v }; if let v = p.index { g["index"] = v }; if let v = p.vive { g["vive"] = v }
            if let v = p.eye { g["eye"] = v }; if let v = p.eyeH { g["eyeH"] = v }; if let v = p.fps { g["fps"] = v }; if let v = p.mbps { g["mbps"] = v }; if let v = p.fov { g["fov"] = v }
            own[k] = g
        }
        lock.unlock()
        o["own"] = own
        if !current.isEmpty {
            let g = effective(current)
            o["game"] = ["name": current, "scale": g.scale, "auto": g.auto, "fovk": g.fovk, "index": g.index, "vive": g.vive, "own": hasOwn(current),
                         "steamvr": game.steamVROn]   // (con SteamVR real los controles los maneja SteamVR)
        }
        return o
    }
    func end() { lock.lock(); current = ""; activeK = 1; lock.unlock() }
    /// La calidad que quiere un juego (la suya o la general) y si es distinta de la que corre ahora
    func quality(for key: String) -> (eye: Int, eyeH: Int, fps: Int, mbps: Int, fov: String, differs: Bool) {
        lock.lock(); reload(); let p = key.isEmpty ? P() : (data[key] ?? P()); lock.unlock()
        let eye = p.eye ?? GEN_EYE, eyeH = p.eyeH ?? (p.eye ?? GEN_EYE_H), fps = p.fps ?? GEN_FPS, mbps = p.mbps ?? GEN_MBPS, fov = p.fov ?? GEN_FOV
        let fv = Fovea(fov)   // (solo nivel y tamaño: el centro se ajusta solo)
        let differs = eye != EYE || eyeH != EYE_H || fps != FPS || mbps * 1_000_000 != BITRATE || fv.level != FOVEA.level || (fv.on && fv.size != FOVEA.size)
        return (eye, eyeH, fps, mbps, fov, differs)
    }
    /// Escala automática: cada 20 s mira si el juego llega a los cuadros por segundo del visor. Si no llega, baja la escala
    /// un 5 %; si sobra (el juego tarda menos del 70 % del tiempo de un cuadro), la sube. Queda para la próxima vez.
    func autoTick(_ d: Data) {
        guard let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let fps = o["fps"] as? Double, let hz = (o["hz"] as? Double) ?? (o["hz"] as? Int).map(Double.init), hz > 0 else { return }
        let game = o["juego"] as? Double ?? 0
        let key = current
        guard !key.isEmpty, effective(key).auto else { return }
        lock.lock()
        autoN += 1; autoFps += fps; autoGame += game; autoHz = hz
        let ready = autoN >= 20
        var p = data[key] ?? P()
        var changed = false
        if ready {
            let f = autoFps / Double(autoN), g = autoGame / Double(autoN)
            let cur = p.scale ?? data[""]?.scale ?? 1
            if f < autoHz * 0.93 && cur > 0.5 { p.scale = max(0.5, cur - 0.05); changed = true }
            else if f >= autoHz * 0.98 && g < 700 / autoHz && cur < 1 { p.scale = min(1, cur + 0.05); changed = true }
            autoN = 0; autoFps = 0; autoGame = 0
            if changed { data[key] = p; save() }
        }
        lock.unlock()
        if changed { print("[juego] Escala automática de «\(key)»: \(Int((p.scale ?? 1) * 100)) % (se usa la próxima vez que lo abras)") }
    }
    /// La carpeta del juego que se está abriendo (lanzando.txt reciente o active-game.txt escrito por Obelisk)
    static func launchingFolder() -> String? {
        let path = "lanzando.txt"
        if let m = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(m) < 1800,
           let txt = try? String(contentsOfFile: path, encoding: .utf8) {
            let f = txt.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
            if f.count >= 5 && !f[4].isEmpty { return f[4] }
        }
        if env["OBELISK_VR_HOST"] == "1",
           let txt = try? String(contentsOfFile: "active-game.txt", encoding: .utf8) {
            let folder = txt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !folder.isEmpty { return folder }
        }
        return nil
    }
    static func steamFolder() -> String? {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/ps"); p.arguments = ["-axo", "command="]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        for l in out.split(separator: "\n") {
            if let r = l.range(of: "steamapps\\common\\") {
                let rest = l[r.upperBound...]
                if let e = rest.firstIndex(of: "\\") { return String(rest[..<e]) }
            }
            for marker in ["/Games/Steam/", "/Games/Epic/", "/Games/GOG/"] {
                if let r = l.range(of: marker) {
                    let rest = l[r.upperBound...]
                    let folder = rest.prefix { $0 != "/" && $0 != "\\" && $0 != " " && $0 != "\"" }
                    if !folder.isEmpty { return String(folder) }
                }
            }
        }
        return nil
    }
}

// MARK: - Conexión con el juego (runtime OpenXR dentro de GameHub)
final class GameLink {
    /// Generación de cuadros en el Quest: el juego dibuja a la mitad de cuadros (el Quest inventa los intermedios)
    var halfRate = false {
        didSet { if halfRate != oldValue { sendLine(Data(configLine.utf8)); print("[juego] Generación de cuadros \(halfRate ? "activada: el juego dibuja a \(FPS / 2) cuadros/s" : "apagada: el juego dibuja a \(FPS) cuadros/s")") } }
    }
    var configLine: String { GameProfiles.shared.configLine(fps: halfRate ? FPS / 2 : FPS, hello: false) }
    /// Mensajes para la app del Quest (la vibración de los controles)
    var sendNative: (Data) -> Void = { _ in }
    var sendHaptic: ((Data) -> Void)?
    var onClientChange: ((Bool) -> Void)?
    var hasConnectedClients: Bool { lock.lock(); defer { lock.unlock() }; return !clients.isEmpty }
    /// La conexión del driver de SteamVR (-1: no hay): con SteamVR real el Quest muestra tus manos reales en el juego
    private var steamVRFd: Int32 = -1
    var steamVROn: Bool { lock.lock(); defer { lock.unlock() }; return steamVRFd >= 0 }
    /// Le dice al Quest si el juego corre con SteamVR real (también cuando el Quest se vuelve a conectar)
    func sendSteamVR() {
        lock.lock(); let on = steamVRFd >= 0; lock.unlock()
        var d = Data([3]); d.append(Data("{\"type\":\"steamvr\",\"on\":\(on)}".utf8)); sendNative(d)
    }
    /// Todas las conexiones de juegos abiertas (puede haber copias viejas en segundo plano).
    private var clients: [Int32: Int] = [:]      // fd -> envíos fallidos seguidos
    private let lock = NSLock()
    private let frameLock = NSLock()
    private let encodeQueue = DispatchQueue(label: "game-encode", qos: .userInteractive)
    private let releaseQueue = DispatchQueue(label: "game-slot-release", qos: .userInteractive)
    private func scheduleSlotRelease(_ free: SlotRelease) {
        if shared.inFlightCount <= 1 || AdaptiveRelease.shared.throttleNs == 0 {
            free.fire()
            return
        }
        let holdNs = AdaptiveRelease.shared.recommendedHoldNs(now: DispatchTime.now().uptimeNanoseconds)
        if holdNs > 200_000 {
            releaseQueue.asyncAfter(deadline: .now() + .nanoseconds(Int(holdNs))) {
                free.fire()
            }
        } else {
            free.fire()
        }
    }
    /// Para diagnóstico: en qué paso está el lector del juego y desde cuándo
    private var stage = "esperando"
    private var stageSince = DispatchTime.now().uptimeNanoseconds
    private var framesThisSecond = 0
    private func setStage(_ st: String) { stage = st; stageSince = DispatchTime.now().uptimeNanoseconds }
    /// Para diagnóstico: en qué paso está el hilo que acepta las conexiones de los juegos
    private let acceptLock = NSLock()
    private var acceptStage = "esperando", acceptSince = DispatchTime.now().uptimeNanoseconds
    private func setAcceptStage(_ st: String) { acceptLock.lock(); acceptStage = st; acceptSince = DispatchTime.now().uptimeNanoseconds; acceptLock.unlock() }
    private let encoder: Encoder
    private let shared: Shared
    /// El último cuadro mandado al visor: mientras el juego carga (no manda cuadros pero sigue conectado) se vuelve a
    /// mandar, así el visor muestra el juego quieto y no se va a la sala
    private var pool: CVPixelBufferPool!
    private var nv12Pool: CVPixelBufferPool?, nv12PoolW = 0, nv12PoolH = 0
    private let holdLock = NSLock()
    private var holdPB: CVPixelBuffer?, holdPose: UInt32 = 0, holdAt: UInt64 = 0, holdSgsr = false
    // Repeating the last frame during loads also refreshes gameActive. Only holdAt
    // advances when the game supplies a new frame to the encoder.
    var lastCompletedFrame: UInt64 {
        holdLock.lock(); defer { holdLock.unlock() }
        return holdPB == nil ? 0 : holdAt
    }
    private func hold(_ pb: CVPixelBuffer, _ pose: UInt32, sgsr: Bool = false) {
        holdLock.lock(); holdPB = pb; holdPose = pose; holdAt = DispatchTime.now().uptimeNanoseconds; holdSgsr = sgsr; holdLock.unlock()
    }
    private func nv12Buffer(width: Int, height: Int) -> CVPixelBuffer? {
        guard width > 0, height > 0, width % 2 == 0, height % 2 == 0 else { return nil }
        if nv12Pool == nil || nv12PoolW != width || nv12PoolH != height {
            let nv12Attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
            let poolAttrs: [String: Any] = [kCVPixelBufferPoolMinimumBufferCountKey as String: 6]
            var np: CVPixelBufferPool?
            if CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, nv12Attrs as CFDictionary, &np) == kCVReturnSuccess {
                nv12Pool = np; nv12PoolW = width; nv12PoolH = height
                Foveator.shared?.resetPixelBufferTextureCache()
            }
        }
        guard let np = nv12Pool else { return nil }
        var po: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, np, &po)
        return po
    }

    init(encoder: Encoder, shared: Shared) {
        self.encoder = encoder
        self.shared = shared
        Vigia.shared.onChange = { [weak self] in if let self { self.sendLine(Data(self.configLine.utf8)) } }
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: W,
            kCVPixelBufferHeightKey as String: H,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        let poolAttrs: [String: Any] = [kCVPixelBufferPoolMinimumBufferCountKey as String: 4]
        var p: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, attrs as CFDictionary, &p)
        pool = p
        _ = nv12Buffer(width: W, height: H)
    }

    func start(port: UInt16) {
        // Juego cargando (conectado pero sin cuadros desde hace más de 0,3 s, hasta 2 min): repetir el último cuadro
        // unas 10 veces por segundo, con su pose (el visor lo deja quieto en su lugar)
        Thread.detachNewThread { [self] in
            while true {
                usleep(100_000)
                lock.lock(); let open = clients.count; lock.unlock()
                holdLock.lock(); let pb = holdPB, pose = holdPose, at = holdAt, sgsr = holdSgsr; if open == 0 { holdPB = nil }; holdLock.unlock()
                guard open > 0, let pb, at > 0 else { continue }
                let now = DispatchTime.now().uptimeNanoseconds, age = now - at
                guard age > 300_000_000, age < 120_000_000_000, shared.beginFrame() else { continue }
                shared.markGameFrame()
                let fn = shared.nextFrameNo(), enc = encoder
                encodeQueue.async { enc.encode(pb, frameNo: fn, poseId: pose, forceKey: false, start: now, headsetSgsr: sgsr) }
            }
        }
        // Vigilante: cada 3 s avisa si el lector del juego quedó trabado en algún paso
        Thread.detachNewThread { [self] in
            var lastFrames = 0
            while true {
                sleep(3)
                // (antes de tomar el candado de las conexiones: si alguien lo tiene trabado, igual se avisa)
                acceptLock.lock(); let ast = acceptStage, asecs = Double(DispatchTime.now().uptimeNanoseconds - acceptSince) / 1e9; acceptLock.unlock()
                if ast != "esperando" && asecs > 2 {
                    print("[mac] Las conexiones nuevas de juegos no se están aceptando: el hilo que las acepta está «\(ast)» hace \(String(format: "%.1f", asecs)) s")
                }
                lock.lock(); let open = clients.count; lock.unlock()
                if open == 0 { continue }
                let secs = Double(DispatchTime.now().uptimeNanoseconds - stageSince) / 1e9
                let fps = (frames - lastFrames) / 3
                lastFrames = frames
                if fps < 20 || (stage != "leyendo cabecera" && secs > 1) {
                    print("[mac] Cuadros del juego recibidos: \(fps)/s · paso actual: \(stage) (hace \(String(format: "%.1f", secs)) s) · en codificación: \(shared.inFlightCount)")
                }
            }
        }
        Thread.detachNewThread { [self] in
            let ls = socket(AF_INET, SOCK_STREAM, 0)
            var one: Int32 = 1
            setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let r = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(ls, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if r != 0 || listen(ls, 8) != 0 { print("ERROR: no se pudo abrir el puerto \(port) para el juego"); return }
            while true {
                setAcceptStage("esperando")
                let c = accept(ls, nil, nil)
                if c < 0 { continue }
                setAcceptStage("ajustando la conexión")
                setsockopt(c, Int32(IPPROTO_TCP), TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
                var big: Int32 = 16 << 20
                setsockopt(c, SOL_SOCKET, SO_RCVBUF, &big, socklen_t(MemoryLayout<Int32>.size))
                // Que no bloquee nunca: un envío que esperara (con el candado de las conexiones tomado) frenaría todo
                // lo demás; pasaba con el segundo programa de The Lab (Robot Repair) hasta que se cerraba
                _ = fcntl(c, F_SETFL, fcntl(c, F_GETFL) | O_NONBLOCK)
                // Nunca cerramos a nadie: cada conexión vive en su propio hilo hasta que el juego la corta. Este hilo solo
                // acepta: lo demás va en el de la conexión, así nada demora a la siguiente (un juego puede abrir otro
                // programa con VR mientras sigue abierto: The Lab abre Robot Repair)
                setAcceptStage("anotando la conexión")
                lock.lock(); clients[c] = 0; let total = clients.count; lock.unlock()
                if total == 1 { onClientChange?(true) }
                setAcceptStage("abriendo su hilo")
                Thread.detachNewThread { [self] in
                    Thread.current.qualityOfService = .userInteractive   // (la GPU de Apple atiende antes el trabajo de hilos con más prioridad)
                    print("[juego] Un juego se conectó a QuestVRBridge (conexiones abiertas: \(total))")
                    AdaptiveRelease.shared.reset()
                    sendTo(c, Data(configLine.utf8))
                    shared.requestKey()
                    readLoop(c)
                    lock.lock(); clients[c] = nil; pending[c] = nil; let left = clients.count
                    let wasSteamVR = steamVRFd == c; if wasSteamVR { steamVRFd = -1 }; lock.unlock()
                    if wasSteamVR { sendSteamVR() }
                    Darwin.close(c)
                    print("[juego] Conexión con un juego cerrada (quedan: \(left))")
                    if left == 0 {
                        AdaptiveRelease.shared.reset(); HostFrameGen.shared?.resetHistory(); GameProfiles.shared.end(); hideSteamSoon()
                        onClientChange?(false)
                    }
                }
            }
        }
    }

    /// Sin juegos conectados (se cerró el juego, o SteamVR): Steam suele mostrar su ventana ahí, y con la Biblioteca de
    /// VRmin se vuelve a esconder (esconder_steam.sh, de fondo)
    private func hideSteamSoon() {
        let script = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("esconder_steam.sh")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [script.path]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    /// Bytes que quedaron sin entregar a cada conexión (nunca esperamos a nadie).
    private var pending: [Int32: Data] = [:]
    private var fdsScratch: [Int32] = []

    /// Envía sin bloquear jamás. Si una conexión no lee (por ejemplo, una copia del juego
    /// congelada), sus datos se acumulan aparte y las demás conexiones no se enteran.
    private func sendTo(_ fd: Int32, _ line: Data) {
        lock.lock()
        sendToLocked(fd, line)
        lock.unlock()
    }

    private func sendToLocked(_ fd: Int32, _ line: Data) {
        guard let failCount = clients[fd] else { return }
        if var buf = pending[fd] {
            if buf.count > 64 * 1024 {
                // Lleva rato sin leer: descartamos lo viejo; la próxima pose completa reemplaza a todo
                if failCount > 600 { Darwin.shutdown(fd, SHUT_RDWR) }
                clients[fd] = failCount + 1
                return
            }
            buf.append(line)
            buf.append(0x0A)
            let n = buf.withUnsafeBytes { raw -> Int in
                Darwin.send(fd, raw.baseAddress!, raw.count, Int32(MSG_DONTWAIT))
            }
            if n >= buf.count {
                pending[fd] = nil
                clients[fd] = 0
            } else {
                if n > 0 { buf.removeFirst(n) }
                pending[fd] = buf
                clients[fd] = failCount + 1
            }
            return
        }

        // Fast path: pending[fd] == nil -> zero-alloc writev([line, 0x0A])
        var nl: UInt8 = 0x0A
        let lineLen = line.count
        let total = lineLen + 1
        let n: Int = line.withUnsafeBytes { raw in
            withUnsafeMutablePointer(to: &nl) { nlPtr in
                let hasLine = lineLen > 0 && raw.baseAddress != nil
                var iov = hasLine
                    ? (iovec(iov_base: UnsafeMutableRawPointer(mutating: raw.baseAddress), iov_len: lineLen),
                       iovec(iov_base: UnsafeMutableRawPointer(nlPtr), iov_len: 1))
                    : (iovec(iov_base: UnsafeMutableRawPointer(nlPtr), iov_len: 1), iovec())
                let iovCnt: Int32 = hasLine ? 2 : 1
                return withUnsafeMutableBytes(of: &iov) { iovRaw in
                    let iovPtr = iovRaw.baseAddress!.assumingMemoryBound(to: iovec.self)
                    while true {
                        let r = Darwin.writev(fd, iovPtr, iovCnt)
                        if r < 0 && errno == EINTR { continue }
                        return r
                    }
                }
            }
        }
        if n >= total {
            clients[fd] = 0
        } else {
            let wrote = max(0, n)
            var rem = Data(capacity: total - wrote)
            if wrote < lineLen {
                rem.append(line[(line.startIndex + wrote)...])
            }
            rem.append(0x0A)
            pending[fd] = rem
            clients[fd] = failCount + 1
        }
    }

    func sendLine(_ line: Data) {
        lock.lock()
        fdsScratch.removeAll(keepingCapacity: true)
        fdsScratch.append(contentsOf: clients.keys)
        for fd in fdsScratch {
            sendToLocked(fd, line)
        }
        lock.unlock()
    }

    private func readLoop(_ fd: Int32) {
        let rx = BufferedIpcReader(capacity: 4096, nonBlocking: true)
        var buf = [UInt8](repeating: 0, count: 4096)
        var hdr = [UInt8](repeating: 0, count: 4)
        // Memoria compartida con el runtime (archivo mapeado): los cuadros no pasan por la red
        var mapping: FrameMapping?
        var shmSlot = 0
        var shmBuf: MTLBuffer? = nil   // (la misma memoria compartida, vista por la GPU)
        var gpuTex: [MTLTexture] = []   // copia directa: las texturas compartidas del juego (una por lugar)
        var gpuTexSync: [(MTLSharedEvent, UInt64)?] = []
        var gpuSharedFence: MTLSharedEvent? = nil
        var lastWaitVal: [UInt64] = [0, 0, 0]
        defer { gpuTexSync.removeAll(); gpuSharedFence = nil }
        while true {
            setStage("leyendo cabecera")
            guard hdr.withUnsafeMutableBytes({ rx.readExact(fd, into: $0.baseAddress!.assumingMemoryBound(to: UInt8.self), count: 4) }) else { return }
            setStage("leyendo imagen")
            let n = Int(hdr[0]) << 24 | Int(hdr[1]) << 16 | Int(hdr[2]) << 8 | Int(hdr[3])
            if n <= 0 || n > 128 << 20 { return }
            if n > buf.count { buf = [UInt8](repeating: 0, count: n) }
            guard buf.withUnsafeMutableBytes({ rx.readExact(fd, into: $0.baseAddress!.assumingMemoryBound(to: UInt8.self), count: n) }) else { return }
            switch buf[0] {
            case 3:
                print("[juego] " + (String(bytes: buf[1..<n], encoding: .utf8) ?? "?"))
            case 14:
                // Vibración de un control: el runtime ya la manda como mensaje para el Quest
                let hapticData = Data(buf[1..<n])
                var d = Data([3]); d.append(hapticData); sendNative(d)
                sendHaptic?(hapticData)
            case 7:
                Perf.shared.setRuntime(Data(buf[1..<n]))
                GameProfiles.shared.autoTick(Data(buf[1..<n]))
            case 9:
                // El runtime dice qué juego es: se le mandan sus ajustes (resolución, campo de visión, controles de Index)
                let app = String(decoding: buf[1..<n], as: UTF8.self)
                GameProfiles.shared.begin(app: app)
                sendTo(fd, Data(GameProfiles.shared.configLine(fps: halfRate ? FPS / 2 : FPS, hello: true).utf8))
                if app == "SteamVR" { lock.lock(); steamVRFd = fd; lock.unlock(); sendSteamVR() }
            case 4:
                // Esta conexión es solo de imágenes: no le mandamos poses
                lock.lock(); clients[fd] = nil; pending[fd] = nil; let left = clients.count; lock.unlock()
                print("[juego] Conexión de imágenes identificada (conexiones de control: \(left))")
            case 5:
                // Oferta de memoria compartida: nonce, tamaño de cada lugar, ruta del archivo en la Mac
                guard n > 9 else { break }
                let nonce = UInt32(buf[1]) << 24 | UInt32(buf[2]) << 16 | UInt32(buf[3]) << 8 | UInt32(buf[4])
                let slot = Int(buf[5]) << 24 | Int(buf[6]) << 16 | Int(buf[7]) << 8 | Int(buf[8])
                let rawPath = String(decoding: buf[9..<n], as: UTF8.self)
                shmBuf = nil
                mapping = nil
                gpuTex.removeAll()
                gpuTexSync.removeAll()
                gpuSharedFence = nil
                lastWaitVal = [0, 0, 0]
                var path = rawPath
                var f = open(path, O_RDWR)
                if f < 0, rawPath.hasPrefix("/home/user/prefix/"),
                   let dataDir = env["QVB_DATA"],
                   let hostPrefix = try? String(contentsOfFile: dataDir + "/linux-prefix-map.txt", encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !hostPrefix.isEmpty {
                    let rel = String(rawPath.dropFirst("/home/user/prefix/".count))
                    path = hostPrefix + "/" + rel
                    f = open(path, O_RDWR)
                }
                if f < 0 { print("[juego] Memoria compartida: no pude abrir \(path)"); break }
                let total = 64 + slot * 3
                let m = mmap(nil, total, PROT_READ | PROT_WRITE, MAP_SHARED, f, 0)
                close(f)
                guard let mm = m, mm != MAP_FAILED else { print("[juego] Memoria compartida: mmap falló"); break }
                let h = mm.assumingMemoryBound(to: UInt32.self)
                if h[0] == 0x31535256 && h[1] == nonce {
                    let region = FrameMapping(mm, length: total)
                    mapping = region; shmSlot = slot
                    let page = Int(getpagesize()), rounded = (total + page - 1) / page * page
                    shmBuf = Foveator.shared?.dev.makeBuffer(bytesNoCopy: mm, length: rounded, options: .storageModeShared,
                        deallocator: { [region] _, _ in withExtendedLifetime(region) {} })
                    print("[juego] Memoria compartida \(shmBuf != nil ? "también vista por la GPU (sin copias en la Mac)" : "solo por el procesador")")
                    OSMemoryBarrier()
                    h[7] = 0x33564F50   // reserved[2] «POV3»: sé dibujar los paneles flotantes del juego (tipos 12 y 13)
                    OSMemoryBarrier()
                    h[2] = nonce   // confirmación: el runtime pasa a usarla
                    print("[juego] Memoria compartida activa (los cuadros ya no pasan por la red)")
                } else {
                    munmap(mm, total)
                    print("[juego] Memoria compartida: el archivo no coincide; sigue por la red")
                }
            case 6, 12:
                // Cuadro listo en la memoria compartida (12: con paneles flotantes después de la imagen)
                guard n >= (buf[0] == 12 ? 12 : 11), let mapping else { break }
                let m = mapping.base
                let slot = Int(buf[1])
                guard slot < 3 else { break }
                let state = (m + 32 + slot * 4).assumingMemoryBound(to: Int32.self)
                OSMemoryBarrier()
                let ew = Int(buf[7]) << 8 | Int(buf[8]), eh = Int(buf[9]) << 8 | Int(buf[10])
                let poseId = UInt32(buf[2]) << 24 | UInt32(buf[3]) << 16 | UInt32(buf[4]) << 8 | UInt32(buf[5])
                let nq = buf[0] == 12 ? Int(buf[11]) : 0
                if ew * 2 * eh * 4 <= shmSlot {
                    setStage("esperando turno")
                    frameLock.lock()
                    setStage("procesando imagen")
                    defer { frameLock.unlock() }
                    let offset = 64 + slot * shmSlot
                    let base = UnsafeRawPointer(m + offset)
                    let quads = readQuads(base, slot: slot, slotSize: shmSlot, from: ew * 2 * eh * 4, count: nq)
                    // The monitor needs CPU access. Otherwise let Metal release
                    // the slot without blocking the image socket on GPU work.
                    if let shmBuf, !Vigia.shared.on {
                        let free = SlotRelease(state, mapping: mapping)
                        let source = GPUFrame.pixels(shmBuf, offset, buf[6] == 1)
                        if !handleGPUFrame(source, poseId: poseId, ew: ew, eh: eh, quads: quads, release: { [self] in
                            self.scheduleSlotRelease(free)
                        }) { free.fire() }
                        break
                    }
                    handlePixels(base, poseId: poseId, isRGBA: buf[6] == 1, ew: ew, eh: eh, quads: quads,
                                 gpu: shmBuf.map { ($0, offset) })
                }
                OSMemoryBarrier()
                state.pointee = 0   // lugar libre para el próximo cuadro
            case 10:
                // Copia directa: el juego comparte sus texturas (generación, ancho y alto de un ojo, formato, 3 nombres)
                guard n >= 10 + 3 * 56, let m = mapping?.base else { break }   // [10][gen 4][ancho 2][alto 2][formato][3 nombres de 56]
                let h = m.assumingMemoryBound(to: UInt32.self)
                let gen = UInt32(buf[1]) << 24 | UInt32(buf[2]) << 16 | UInt32(buf[3]) << 8 | UInt32(buf[4])
                let ew = Int(buf[5]) << 8 | Int(buf[6]), eh = Int(buf[7]) << 8 | Int(buf[8])
                var list: [MTLTexture] = []
                var syncList: [(MTLSharedEvent, UInt64)?] = []
                if let dev = Foveator.shared?.dev {
                    for i in 0..<3 {
                        let bytes = buf[(10 + i * 56)..<(10 + i * 56 + 56)].prefix { $0 != 0 }
                        let name = String(decoding: bytes, as: UTF8.self)
                        if name.hasPrefix("NEPTUNE_DMTX_") {
                            if let res = NeptuneShare.openWithSync(name, device: dev),
                               res.texture.width >= ew * 2, res.texture.height >= eh {
                                list.append(res.texture)
                                syncList.append(res.waitEvent.map { ($0, res.waitValue) })
                            }
                        } else if let t = GpuShare.open(name, device: dev),
                                  t.width >= ew * 2, t.height >= eh {
                            list.append(t)
                            syncList.append(nil)
                        }
                    }
                }
                gpuTex = list.count == 3 ? list : []
                gpuTexSync = list.count == 3 ? syncList : []
                lastWaitVal = [0, 0, 0]
                var sharedFence: MTLSharedEvent? = nil
                if gpuTex.count == 3, n >= 10 + 3 * 56 + 56, let dev = Foveator.shared?.dev {
                    let fbytes = buf[(10 + 3 * 56)..<(10 + 4 * 56)].prefix { $0 != 0 }
                    let fenceName = String(decoding: fbytes, as: UTF8.self)
                    if fenceName.hasPrefix("NEPTUNE_FENCE_") {
                        sharedFence = NeptuneShare.openFence(fenceName, device: dev)
                    }
                }
                gpuSharedFence = sharedFence
                let allSynced = gpuTex.count == 3 && (gpuSharedFence != nil || gpuTexSync.allSatisfy { $0 != nil })
                h[11] = allSynced ? 1 : 0   // gpuFlags: GPU_FLAG_SHARED_EVENT
                h[6] = gen   // reserved[1]
                OSMemoryBarrier()
                h[5] = gpuTex.isEmpty ? 0x4c494146 : 0x31555047   // reserved[0]: «FAIL» o «GPU1»
                print(gpuTex.isEmpty ? "[juego] Copia directa: no pude abrir las texturas del juego; sigue la memoria compartida"
                                     : "[juego] Copia directa activa: el cuadro del juego no sale de la GPU (\(ew)x\(eh) por ojo, \(list[0].pixelFormat.rawValue))")
            case 11, 13:
                // Cuadro listo en una textura compartida (13: con paneles flotantes al principio de su lugar en la memoria)
                let baseHdr = buf[0] == 13 ? 12 : 11
                guard n >= baseHdr, let mapping else { break }
                let m = mapping.base
                let slot = Int(buf[1])
                guard slot < 3 else { break }
                let state = (m + 32 + slot * 4).assumingMemoryBound(to: Int32.self)
                OSMemoryBarrier()
                let ew = Int(buf[7]) << 8 | Int(buf[8]), eh = Int(buf[9]) << 8 | Int(buf[10])
                let poseId = UInt32(buf[2]) << 24 | UInt32(buf[3]) << 16 | UInt32(buf[4]) << 8 | UInt32(buf[5])
                if slot < gpuTex.count {
                    setStage("esperando turno")
                    frameLock.lock()
                    setStage("procesando imagen")
                    let quads = buf[0] == 13 ? readQuads(UnsafeRawPointer(m + 64 + slot * shmSlot), slot: slot, slotSize: shmSlot, from: 0, count: Int(buf[11])) : []
                    // (el lugar se libera apenas la GPU copió la imagen, así el juego no tiene que descartar cuadros
                    // mientras se termina de armar este)
                    let free = SlotRelease(state, mapping: mapping)
                    let syncInfo = slot < gpuTexSync.count ? gpuTexSync[slot] : nil
                    let effectiveWaitEvent = gpuSharedFence ?? syncInfo?.0
                    var waitValue = gpuSharedFence != nil ? 0 : (syncInfo?.1 ?? 0)
                    if n >= baseHdr + 8 {
                        var msgWait: UInt64 = 0
                        for k in 0..<8 { msgWait = (msgWait << 8) | UInt64(buf[baseHdr + k]) }
                        if gpuSharedFence != nil {
                            waitValue = msgWait
                        } else if msgWait > lastWaitVal[slot] {
                            lastWaitVal[slot] = msgWait
                            waitValue = msgWait
                        } else if lastWaitVal[slot] > 0 {
                            waitValue = lastWaitVal[slot]
                        }
                    }
                    let scheduled = handleGPUFrame(.texture(gpuTex[slot]), poseId: poseId, ew: ew, eh: eh, quads: quads,
                                                   waitEvent: effectiveWaitEvent, waitValue: waitValue) { [self] in
                        self.scheduleSlotRelease(free)
                    }
                    frameLock.unlock()
                    if !scheduled { free.fire() }   // (solo si no se llegó a encolar en la GPU; si se encoló, cbFill lo libera al terminar la copia)
                } else {
                    OSMemoryBarrier()
                    state.pointee = 0
                }
            case 2:
                if n > 10 {
                    setStage("esperando turno")
                    frameLock.lock()
                    setStage("procesando imagen")
                    buf.withUnsafeBytes { handleFrame($0.baseAddress!, n) }
                    frameLock.unlock()
                }
            default:
                break
            }
        }
    }

    private var frames = 0
    private var lastSnapshot: UInt64 = 0

    /// Guarda una captura (a la mitad de tamaño) del cuadro del juego en capturas/juego.png
    private func saveSnapshot(_ base: UnsafeMutableRawPointer, _ bpr: Int) {
        let cs = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let ctx = CGContext(data: base, width: W, height: H, bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: info.rawValue),
              let img = ctx.makeImage() else { return }
        let small = CGContext(data: nil, width: W / 2, height: H / 2, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        small?.interpolationQuality = .medium
        small?.draw(img, in: CGRect(x: 0, y: 0, width: W / 2, height: H / 2))
        guard let out = small?.makeImage() else { return }
        try? FileManager.default.createDirectory(atPath: "capturas", withIntermediateDirectories: true)
        let url = URL(fileURLWithPath: "capturas/juego.png") as CFURL
        if let dest = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, out, nil)
            CGImageDestinationFinalize(dest)
        }
    }

    private func handleFrame(_ p: UnsafeRawPointer, _ n: Int) {
        let b = p.assumingMemoryBound(to: UInt8.self)
        let poseId = UInt32(b[1]) << 24 | UInt32(b[2]) << 16 | UInt32(b[3]) << 8 | UInt32(b[4])
        let isRGBA = b[5] == 1
        let ew = Int(b[6]) << 8 | Int(b[7])
        let eh = Int(b[8]) << 8 | Int(b[9])
        guard ew > 0, eh > 0, n >= 10 + ew * 2 * eh * 4 else { return }
        handlePixels(p + 10, poseId: poseId, isRGBA: isRGBA, ew: ew, eh: eh)
    }

    private func handlePixels(_ srcPtr: UnsafeRawPointer, poseId: UInt32, isRGBA: Bool, ew: Int, eh: Int, quads: [Foveator.GameQuad] = [], gpu: (MTLBuffer, Int)? = nil) {
        guard ew > 0, eh > 0 else { return }
        frames += 1
        if frames == 1 { print("[juego] Primer cuadro recibido: \(ew)x\(eh) por ojo, \(isRGBA ? "RGBA" : "BGRA") · GPU \(Foveator.shared != nil ? "lista" : "NO disponible") · se manda \(W)x\(H)") }
        shared.markGameFrame()
        guard shared.beginFrame() else { Perf.shared.addDrop(); return }   // el codificador está atrasado: descartar
        let start = DispatchTime.now().uptimeNanoseconds
        // Modo Centinela: el juego se ve en la ventana de la Mac tal como lo dibujó (sin achicar ni agrandar: lo escala
        // la ventana en la GPU), y al visor apoyado va solo 1 cuadro de cada 20. Así la Mac libera cada cuadro enseguida
        // y el juego no tiene que descartar cuadros (eso eran los tirones).
        if Vigia.shared.on {
            if let f = vigiaFrame(srcPtr, isRGBA: isRGBA, ew: ew, eh: eh) { Vigia.shared.show(f) }
            vigiaSkip += 1
            if vigiaSkip % 20 != 0 { shared.endFrame(); return }
        }
        if let fv = Foveator.shared, FOVEA.on || Foveator.vdFoveationActive || ew != EYE || eh != SH || GameProfiles.shared.activeK < 0.999 || !quads.isEmpty || gpu != nil {
            let useHeadsetUpscale = HEADSET_UPSCALE && !FOVEA.on && !Foveator.vdFoveationActive && W == SW && H == SH && quads.isEmpty && GameProfiles.shared.activeK >= 0.999 && (ew < EYE - 8 || eh < SH - 8)
            let outW = useHeadsetUpscale ? max(256, (ew * 2) & ~3) : W
            let outH = useHeadsetUpscale ? max(256, eh & ~1) : H
            var po: CVPixelBuffer? = nv12Buffer(width: outW, height: outH)
            if po == nil { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &po) }
            guard let pb = po, fv.warpPixels(srcPtr, ew: ew, eh: eh, isRGBA: isRGBA, rects: eyeRects(), into: pb, quads: quads, gpu: gpu, skipMacUpscale: useHeadsetUpscale) else { shared.endFrame(); return }
            Perf.shared.addMac(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            let fn = shared.nextFrameNo(), key = shared.takeKey(), enc = encoder
            hold(pb, poseId, sgsr: useHeadsetUpscale); encodeQueue.async { enc.encode(pb, frameNo: fn, poseId: poseId, forceKey: key, start: start, headsetSgsr: useHeadsetUpscale) }
            return
        }
        var pbOut: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOut)
        guard let pb = pbOut else { shared.endFrame(); return }
        CVPixelBufferLockBaseAddress(pb, [])
        let dstBase = CVPixelBufferGetBaseAddress(pb)!
        let dstBPR = CVPixelBufferGetBytesPerRow(pb)
        let srcBPR = ew * 2 * 4
        let src = UnsafeMutableRawPointer(mutating: srcPtr)
        if ew == EYE && eh == H {
            for y in 0..<H { _ = memcpy(dstBase + y * dstBPR, src + y * srcBPR, W * 4) }
        } else {
            for e in 0..<2 {
                var s = vImage_Buffer(data: src + e * ew * 4, height: vImagePixelCount(eh), width: vImagePixelCount(ew), rowBytes: srcBPR)
                var d = vImage_Buffer(data: dstBase + e * EYE * 4, height: vImagePixelCount(H), width: vImagePixelCount(EYE), rowBytes: dstBPR)
                _ = vImageScale_ARGB8888(&s, &d, nil, vImage_Flags(kvImageNoFlags))
            }
        }
        if isRGBA {
            var d1 = vImage_Buffer(data: dstBase, height: vImagePixelCount(H), width: vImagePixelCount(W), rowBytes: dstBPR)
            var d2 = d1
            let map: [UInt8] = [2, 1, 0, 3]
            _ = vImagePermuteChannels_ARGB8888(&d1, &d2, map, vImage_Flags(kvImageNoFlags))
        }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        if nowNs - lastSnapshot > 5_000_000_000 {
            lastSnapshot = nowNs
            saveSnapshot(dstBase, dstBPR)
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        Perf.shared.addMac(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        let fn = shared.nextFrameNo(), key = shared.takeKey(), enc = encoder
        if !FOVEA.on && !Foveator.vdFoveationActive && VRRecorder.shared.isRecording { VRRecorder.shared.submitPixelBuffer(pb) }
        hold(pb, poseId); encodeQueue.async { enc.encode(pb, frameNo: fn, poseId: poseId, forceKey: key, start: start) }
    }
    /// Cuadro del juego que ya está en la GPU (copia directa)
    /// Los paneles flotantes de un lugar de la memoria compartida, desde «from»: cada uno w, h, banderas, (relleno),
    /// 2 ojos × 4 esquinas × (x, y, z, w), y después sus píxeles
    private func readQuads(_ base: UnsafeRawPointer, slot: Int, slotSize shmSlot: Int, from: Int, count: Int) -> [Foveator.GameQuad] {
        var quads: [Foveator.GameQuad] = [], off = from
        for _ in 0..<count {
            guard off + 144 <= shmSlot else { break }
            let hp = (base + off).assumingMemoryBound(to: UInt32.self)
            let qw = Int(hp[0]), qh = Int(hp[1]), fl = hp[2]
            guard qw > 0, qh > 0, off + 144 + qw * qh * 4 <= shmSlot else { break }
            let fp = (base + off + 16).assumingMemoryBound(to: Float.self)
            let clip = (0..<2).map { e in (0..<4).map { k in SIMD4<Float>(fp[e * 16 + k * 4], fp[e * 16 + k * 4 + 1], fp[e * 16 + k * 4 + 2], fp[e * 16 + k * 4 + 3]) } }
            quads.append(Foveator.GameQuad(w: qw, h: qh, flags: fl, clip: clip, pixels: base + off + 144, offset: 64 + slot * shmSlot + off + 144))
            off += 144 + qw * qh * 4
        }
        return quads
    }
    private enum GPUFrame {
        case texture(MTLTexture)
        case pixels(MTLBuffer, Int, Bool)
    }
    private func handleGPUFrame(_ source: GPUFrame, poseId: UInt32, ew: Int, eh: Int, quads: [Foveator.GameQuad],
                                waitEvent: MTLSharedEvent? = nil, waitValue: UInt64 = 0,
                                release: @escaping () -> Void) -> Bool {
        guard ew > 0, eh > 0, let fv = Foveator.shared else { return false }
        if case let .texture(tex) = source, ew * 2 > tex.width || eh > tex.height { return false }
        frames += 1
        if frames == 1 { print("[juego] Primer cuadro recibido: \(ew)x\(eh) por ojo, copia directa en la GPU · se manda \(W)x\(H)") }
        shared.markGameFrame()
        let deferEncodeSlot = (waitEvent != nil && waitValue > 0)
        if !deferEncodeSlot {
            guard shared.beginFrame() else {
                AdaptiveRelease.shared.superseded(t: DispatchTime.now().uptimeNanoseconds, count: 1)
                Perf.shared.addDrop()
                return false
            }   // el codificador está atrasado: descartar
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let useHeadsetUpscale = HEADSET_UPSCALE && !FOVEA.on && !Foveator.vdFoveationActive && W == SW && H == SH && quads.isEmpty && GameProfiles.shared.activeK >= 0.999 && (ew < EYE - 8 || eh < SH - 8)
        let outW = useHeadsetUpscale ? max(256, (ew * 2) & ~3) : W
        let outH = useHeadsetUpscale ? max(256, eh & ~1) : H
        var po: CVPixelBuffer? = nv12Buffer(width: outW, height: outH)
        if po == nil { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &po) }
        guard let pb = po else {
            if !deferEncodeSlot { shared.endFrame() }
            return false
        }
        final class RefCountedRelease: @unchecked Sendable {
            private let lock = NSLock()
            private var count: Int
            private let action: () -> Void
            init(count: Int = 1, _ action: @escaping () -> Void) {
                self.count = count
                self.action = action
            }
            func retain() {
                lock.lock()
                count += 1
                lock.unlock()
            }
            func releaseOne() {
                let fire: Bool
                lock.lock()
                if count > 0 { count -= 1 }
                fire = (count == 0)
                lock.unlock()
                if fire { action() }
            }
        }
        let rects = eyeRects()
        let srcRelease = RefCountedRelease(count: 1, release)
        var fgDispatched = false
        if let fg = HostFrameGen.shared {
            _ = fg.pollConfig()
            if fg.isEnabled, case let .texture(tex) = source {
                let hasInterpSlot = deferEncodeSlot ? true : shared.beginFrame()
                if hasInterpSlot {
                    fgDispatched = true
                    srcRelease.retain()
                    if let interp = fg.prepareAndInterpolate(src: tex, ew: ew, eh: eh, poseId: poseId,
                                                             waitEvent: waitEvent, waitValue: waitValue,
                                                             onSourceRead: { srcRelease.releaseOne() }) {
                        var poInterp: CVPixelBuffer? = nv12Buffer(width: outW, height: outH)
                        if poInterp == nil { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &poInterp) }
                        if let pbInterp = poInterp {
                            let interpPoseId = interp.poseId
                            let interpEnc = encoder, interpSh = shared, interpEq = encodeQueue
                            let completeInterp: (Bool, Double) -> Void = { gpuOk, gpuMs in
                                guard gpuOk else {
                                    if !deferEncodeSlot { interpSh.endFrame() }
                                    return
                                }
                                let copiedNs = DispatchTime.now().uptimeNanoseconds
                                if deferEncodeSlot && !interpSh.beginFrame() {
                                    Perf.shared.addDrop()
                                    return
                                }
                                let hostStart = (deferEncodeSlot && gpuMs > 0 && copiedNs > UInt64(gpuMs * 1_000_000))
                                    ? (copiedNs - UInt64(gpuMs * 1_000_000)) : start
                                Perf.shared.addMac(Double(copiedNs >= hostStart ? copiedNs - hostStart : 0) / 1e6)
                                if gpuMs > 0 { Perf.shared.addMacGpu(gpuMs) }
                                let fn = interpSh.nextFrameNo(), key = interpSh.takeKey()
                                interpEq.async { interpEnc.encode(pbInterp, frameNo: fn, poseId: interpPoseId, forceKey: key, start: hostStart, headsetSgsr: useHeadsetUpscale) }
                            }
                            if !fv.warpTexture(interp.texture, ew: ew, eh: eh, rects: rects, into: pbInterp, quads: quads,
                                               skipMacUpscale: useHeadsetUpscale, waitEvent: nil, waitValue: 0,
                                               onSourceRead: nil, onComplete: completeInterp) {
                                if !deferEncodeSlot { interpSh.endFrame() }
                            }
                        } else {
                            if !deferEncodeSlot { shared.endFrame() }
                        }
                    } else {
                        if !deferEncodeSlot { shared.endFrame() }
                    }
                }
            }
        }
        let enc = encoder, sh = shared, eq = encodeQueue
        let complete: (Bool, Double) -> Void = { [weak self] gpuOk, gpuMs in
            guard gpuOk else {
                if !deferEncodeSlot { sh.endFrame() }
                return
            }
            let copiedNs = DispatchTime.now().uptimeNanoseconds
            let hostNs = gpuMs > 0 ? UInt64(gpuMs * 1_000_000) : (copiedNs >= start ? copiedNs - start : 0)
            AdaptiveRelease.shared.frame(id: UInt64(poseId), submit: start, copied: copiedNs, hostGpuNs: hostNs)
            if deferEncodeSlot && !sh.beginFrame() {
                AdaptiveRelease.shared.superseded(t: copiedNs, count: 1)
                Perf.shared.addDrop()
                return
            }
            let hostStart = (deferEncodeSlot && gpuMs > 0 && copiedNs > UInt64(gpuMs * 1_000_000))
                ? (copiedNs - UInt64(gpuMs * 1_000_000)) : start
            Perf.shared.addMac(Double(copiedNs >= hostStart ? copiedNs - hostStart : 0) / 1e6)
            if gpuMs > 0 { Perf.shared.addMacGpu(gpuMs) }
            self?.hold(pb, poseId, sgsr: useHeadsetUpscale)
            if !FOVEA.on && !Foveator.vdFoveationActive && VRRecorder.shared.isRecording { VRRecorder.shared.submitPixelBuffer(pb) }
            let fn = sh.nextFrameNo(), key = sh.takeKey()
            eq.async { enc.encode(pb, frameNo: fn, poseId: poseId, forceKey: key, start: hostStart, headsetSgsr: useHeadsetUpscale) }
        }
        let ok: Bool
        switch source {
        case let .texture(tex):
            ok = fv.warpTexture(tex, ew: ew, eh: eh, rects: rects, into: pb, quads: quads,
                                skipMacUpscale: useHeadsetUpscale, waitEvent: waitEvent, waitValue: waitValue,
                                onSourceRead: { srcRelease.releaseOne() }, onComplete: complete)
        case let .pixels(buffer, offset, rgba):
            ok = fv.warpPixels(buffer.contents() + offset, ew: ew, eh: eh, isRGBA: rgba, rects: rects, into: pb,
                               quads: quads, gpu: (buffer, offset), skipMacUpscale: useHeadsetUpscale,
                               onSourceRead: { srcRelease.releaseOne() }, onComplete: complete)
        }
        if !ok {
            if !deferEncodeSlot { sh.endFrame() }
            srcRelease.releaseOne()
            return fgDispatched
        }
        return true
    }
    private var vigiaSkip = 0
    private var vigiaPool: CVPixelBufferPool?, vigiaPoolW = 0, vigiaPoolH = 0
    /// La imagen del juego a su tamaño (los dos ojos lado a lado), para la ventana del Modo Centinela: solo copiar filas
    private func vigiaFrame(_ srcPtr: UnsafeRawPointer, isRGBA: Bool, ew: Int, eh: Int) -> CVPixelBuffer? {
        if vigiaPool == nil || vigiaPoolW != ew * 2 || vigiaPoolH != eh {
            let a: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                    kCVPixelBufferWidthKey as String: ew * 2, kCVPixelBufferHeightKey as String: eh,
                                    kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, a as CFDictionary, &p)
            vigiaPool = p; vigiaPoolW = ew * 2; vigiaPoolH = eh
        }
        guard let vp = vigiaPool else { return nil }
        var po: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, vp, &po)
        guard let pb = po else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        let dst = CVPixelBufferGetBaseAddress(pb)!, dbpr = CVPixelBufferGetBytesPerRow(pb), sbpr = ew * 2 * 4
        if dbpr == sbpr { memcpy(dst, srcPtr, sbpr * eh) }
        else { for y in 0..<eh { memcpy(dst + y * dbpr, srcPtr + y * sbpr, sbpr) } }
        if isRGBA {
            var d1 = vImage_Buffer(data: dst, height: vImagePixelCount(eh), width: vImagePixelCount(ew * 2), rowBytes: dbpr)
            var d2 = d1
            let map: [UInt8] = [2, 1, 0, 3]
            _ = vImagePermuteChannels_ARGB8888(&d1, &d2, map, vImage_Flags(kvImageNoFlags))
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    private static let fullEyeRects: [SIMD4<Float>] = [SIMD4<Float>(0, 0, 1, 1), SIMD4<Float>(0, 0, 1, 1)]
    /// Dónde va la imagen de cada ojo dentro de la imagen completa: todo, o (con el campo de visión recortado) la parte del
    /// centro óptico de cada lente que el juego dibujó. Sale de la vista de cada ojo que manda el Quest (tangentes).
    private func eyeRects() -> [SIMD4<Float>] {
        let k = Float(GameProfiles.shared.activeK)
        if k >= 0.999 { return Self.fullEyeRects }
        let xr = shared.xr
        return (0..<2).map { e -> SIMD4<Float> in
            let b = 1 + e * 11
            guard xr.count > b + 10 else { return SIMD4<Float>(0, 0, 1, 1) }
            let tl = xr[b + 7], tr = xr[b + 8], td = xr[b + 9], tu = xr[b + 10]
            guard tr - tl > 0.1, tu - td > 0.1 else { return SIMD4<Float>(0, 0, 1, 1) }
            let cx = -tl / (tr - tl), cy = tu / (tu - td)
            return SIMD4<Float>(cx * (1 - k), cy * (1 - k), k, k)
        }
    }

}

// MARK: - Cámara de la Mac: seguimiento de la cabeza (Modo Centinela)
// Con la cara que ve la cámara (Vision) se calcula cuánto te moviste desde que se centró: de costado, arriba/abajo,
// hacia la pantalla, y hacia dónde girás la cabeza. Se manda al Quest ~30 veces por segundo.
/// Filtro «One Euro»: quieto cuando no te movés (saca el temblor), rápido cuando te movés de verdad
struct OneEuro {
    var minCutoff: Double, beta: Double
    private var x: Double?, dx = 0.0, t = 0.0
    init(minCutoff: Double, beta: Double) { self.minCutoff = minCutoff; self.beta = beta }
    private static func alpha(_ cutoff: Double, _ dt: Double) -> Double { let tau = 1 / (2 * .pi * cutoff); return 1 / (1 + tau / dt) }
    mutating func reset() { x = nil }
    mutating func f(_ v: Double, _ now: Double) -> Double {
        guard let px = x else { x = v; t = now; return v }
        let dt = max(1e-3, now - t); t = now
        let a = OneEuro.alpha(1.0, dt)
        dx += ((v - px) / dt - dx) * a
        let cutoff = minCutoff + beta * abs(dx)
        let nx = px + (v - px) * OneEuro.alpha(cutoff, dt)
        x = nx
        return nx
    }
}

final class HeadCam: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let shared = HeadCam()
    private var session: AVCaptureSession?
    private(set) var preview: AVCaptureVideoPreviewLayer?
    private let q = DispatchQueue(label: "headcam", qos: .userInteractive)
    var send: (String) -> Void = { _ in }
    private var base: (cx: Double, cy: Double, w: Double, yaw: Double, pitch: Double)?
    private var wantRecenter = true
    // filtros: la posición de la cara (centro y tamaño) y el giro
    private var fx = OneEuro(minCutoff: 0.6, beta: 4), fy = OneEuro(minCutoff: 0.6, beta: 4), fw = OneEuro(minCutoff: 0.25, beta: 1)
    private var fyaw = OneEuro(minCutoff: 0.4, beta: 0.8), fpitch = OneEuro(minCutoff: 0.4, beta: 0.8)
    var onPreview: (AVCaptureVideoPreviewLayer) -> Void = { _ in }
    private var lastFace = Date.distantPast
    private var running = false

    func start() {
        guard !running else { return }
        running = true
        wantRecenter = true
        let go = { [self] in
            q.async { [self] in
                guard session == nil else { session?.startRunning(); return }
                guard let dev = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: dev) else {
                    print("[vigía] Sin cámara: la cabeza sigue a los controles"); return
                }
                let s = AVCaptureSession()
                s.sessionPreset = .vga640x480
                guard s.canAddInput(input) else { return }
                s.addInput(input)
                let out = AVCaptureVideoDataOutput()
                out.alwaysDiscardsLateVideoFrames = true
                out.setSampleBufferDelegate(self, queue: q)
                if s.canAddOutput(out) { s.addOutput(out) }
                session = s
                DispatchQueue.main.sync {
                    let pl = AVCaptureVideoPreviewLayer(session: s)
                    pl.videoGravity = .resizeAspectFill
                    if let c = pl.connection, c.isVideoMirroringSupported { c.automaticallyAdjustsVideoMirroring = false; c.isVideoMirrored = true }
                    preview = pl
                    onPreview(pl)
                }
                s.startRunning()
                print("[vigía] Cámara de la Mac: siguiendo tu cabeza")
            }
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: go()
        case .notDetermined: AVCaptureDevice.requestAccess(for: .video) { ok in if ok { go() } else { print("[vigía] Sin permiso de cámara") } }
        default: print("[vigía] Sin permiso de cámara (Ajustes del Sistema › Privacidad › Cámara › VRmin Host)")
        }
    }
    func stop() {
        running = false
        q.async { [self] in session?.stopRunning() }
        send("{\"type\":\"vigiahead\",\"ok\":false}")
    }
    func recenter() { q.async { [self] in wantRecenter = true; fx.reset(); fy.reset(); fw.reset(); fyaw.reset(); fpitch.reset() } }

    /// Muñecas vistas por la cámara (posición en la imagen, de 0 a 1, y cuánta confianza): el Quest aprende cómo
    /// se corresponden con la posición de los controles mientras los ve, y las usa cuando deja de verlos
    private var lw = (OneEuro(minCutoff: 1.0, beta: 6), OneEuro(minCutoff: 1.0, beta: 6)), rw = (OneEuro(minCutoff: 1.0, beta: 6), OneEuro(minCutoff: 1.0, beta: 6))
    private func sendWrists(_ o: VNHumanBodyPoseObservation?) {
        let now = CACurrentMediaTime()
        func pt(_ j: VNHumanBodyPoseObservation.JointName, _ f: inout (OneEuro, OneEuro)) -> (Double, Double, Double) {
            guard let o, let p = try? o.recognizedPoint(j), p.confidence > 0.2 else { return (0, 0, 0) }
            return (f.0.f(Double(p.location.x), now), f.1.f(Double(p.location.y), now), Double(p.confidence))
        }
        let l = pt(.leftWrist, &lw), r = pt(.rightWrist, &rw)
        send(String(format: "{\"type\":\"vigiahands\",\"lx\":%.4f,\"ly\":%.4f,\"lc\":%.2f,\"rx\":%.4f,\"ry\":%.4f,\"rc\":%.2f}",
                    l.0, l.1, l.2, r.0, r.1, r.2))
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard running, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let req = VNDetectFaceRectanglesRequest()
        if #available(macOS 12.0, *) { req.revision = VNDetectFaceRectanglesRequestRevision3 }
        // También las muñecas (el cuerpo): ayudan al visor cuando no ve un control
        let body = VNDetectHumanBodyPoseRequest()
        try? VNImageRequestHandler(cvPixelBuffer: pb, options: [:]).perform([req, body])
        sendWrists(body.results?.first)
        // la cara más grande (la más cerca)
        guard let f = (req.results ?? []).max(by: { $0.boundingBox.width < $1.boundingBox.width }) else {
            if Date().timeIntervalSince(lastFace) > 0.5 { send("{\"type\":\"vigiahead\",\"ok\":false}") }
            return
        }
        lastFace = Date()
        let bb = f.boundingBox
        let now = CACurrentMediaTime()
        let cx = fx.f(Double(bb.midX), now), cy = fy.f(Double(bb.midY), now), w = fw.f(Double(bb.width), now)
        var yawRaw = 0.0, pitchRaw = 0.0
        if #available(macOS 12.0, *) { yawRaw = fyaw.f(f.yaw?.doubleValue ?? 0, now); pitchRaw = fpitch.f(f.pitch?.doubleValue ?? 0, now) }
        // Al centrar se toma cómo te ve la cámara mirando la pantalla del juego: si la cámara está a un costado
        // (en diagonal), ese giro pasa a ser «adelante»
        if wantRecenter || base == nil { base = (cx, cy, w, yawRaw, pitchRaw); wantRecenter = false }
        guard let b = base else { return }
        // Cámara de ≈ 70° de ancho: una cara de 15 cm ocupa 0,107/distancia del ancho de la imagen
        let dist = 0.107 / max(0.03, w), dist0 = 0.107 / max(0.03, b.w)
        let cdx = -(cx - b.cx) * 1.4 * dist         // a la derecha, visto desde la cámara (la imagen está al revés que vos)
        let dy = (cy - b.cy) * 0.79 * dist          // arriba
        // hacia la cámara (sale del tamaño de la cara, lo más ruidoso: zona muerta de 5 cm y a la mitad)
        let rz = dist0 - dist
        let cdz = (abs(rz) < 0.05 ? 0 : rz - (rz > 0 ? 0.05 : -0.05)) * 0.5
        // de la cámara a tu cuerpo: girado lo que estabas girado respecto de la cámara al centrar
        let th = max(-1.1, min(1.1, b.yaw)), c = cos(th), sn = sin(th)
        let dx = cdx * c + cdz * sn, dz = -cdx * sn + cdz * c
        // zona muerta: los movimientos muy chicos (temblor) no cuentan
        func dead(_ v: Double, _ z: Double) -> Double { abs(v) < z ? 0 : v - (v > 0 ? z : -z) }
        // (la distancia sale del tamaño de la cara, que es lo más ruidoso: se usa a la mitad)
        // Más fuerza que lo medido: sentado o parado frente a la Mac te movés menos que en el juego (agacharte, esquivar)
        let gainX = 2.0, gainY = 2.5, gainZ = 1.5
        // Solo la posición (agacharte, inclinarte, esquivar): hacia dónde girás la cabeza NO mueve la vista del juego,
        // porque mirás la pantalla de la Mac (si la vista te siguiera, se iría para el costado)
        send(String(format: "{\"type\":\"vigiahead\",\"ok\":true,\"dx\":%.3f,\"dy\":%.3f,\"dz\":%.3f,\"yaw\":0,\"pitch\":0}",
                    max(-1.5, min(1.5, dead(dx, 0.015) * gainX)), max(-1.2, min(0.6, dead(dy, 0.015) * gainY)), max(-1.0, min(1.0, dz * gainZ))))
    }
}

// MARK: - Modo Centinela
// El visor queda apoyado en el escritorio mirándote y sigue los controles; el juego se ve acá, a pantalla completa
// (el ojo izquierdo de lo que dibuja el juego), con indicaciones encima. Esc o «Salir» lo terminan.
final class VigiaWindow: NSWindow {
    var onEsc: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override func keyDown(with e: NSEvent) { if e.keyCode == 53 { onEsc() } else { super.keyDown(with: e) } }
}

final class Vigia: NSObject, NSWindowDelegate {
    static let shared = Vigia()
    /// Cerrar la ventana (botón rojo) = salir del Modo Centinela
    func windowShouldClose(_ sender: NSWindow) -> Bool { exitPressed(); return false }
    var lastPoseAt = Date.distantPast   // (el visor está mandando su posición: los juegos lo van a encontrar)
    private(set) var on = false { didSet { if on != oldValue { onChange?() } } }
    var onChange: (() -> Void)?   // (el enlace con el juego le vuelve a mandar los ajustes al runtime)
    private var win: VigiaWindow?
    private var image = CALayer()
    private var text = CATextLayer()
    private var held: CVPixelBuffer?
    private let lock = NSLock()
    private var pending: CVPixelBuffer?
    private var scheduled = false
    var onExit: () -> Void = {}

    func set(_ v: Bool) {
        DispatchQueue.main.async { [self] in
            guard v != on else { return }
            on = v
            if v { open() } else { close() }
            print(v ? "[vigía] Modo Centinela: el juego se ve en la Mac" : "[vigía] Modo Centinela terminado")
        }
        if !v { lock.lock(); pending = nil; lock.unlock() }
    }

    func say(_ code0: String) {
        let t: String
        // sin juego todavía: el aviso es abrir un juego
        let code = (code0 == "sincalibrar" && !hadFrames) ? "esperando" : code0
        if code == "listo" || code == "recentrado" { HeadCam.shared.recenter() }
        switch code {
        case "calibrar": t = tr("Centrando en 3 segundos: mirá la pantalla donde ves el juego, con los dos controles delante del pecho", "Centering in 3 seconds: look at the screen where you see the game, with both controllers in front of your chest")
        case "listo": t = tr("¡Listo! Centrado: adelante en el juego es hacia el visor", "Done! Centered: forward in the game is toward the headset")
        case "sincontroles": t = tr("El visor no ve los dos controles: ponete delante del visor, a 1–2 m, con los controles a la vista (si alguno no responde, apretá un botón)", "The headset can't see both controllers: stand in front of it, 1–2 m away, with the controllers in view (if one doesn't respond, press a button)")
        case "sincalibrar": t = tr("Si el juego mira para otro lado o te ves desde afuera: mirá al visor con los controles delante del pecho y mantené el botón de menú izquierdo (centra y calibra)", "If the game faces the wrong way or you see yourself from outside: look at the headset with the controllers in front of your chest and hold the left menu button (centers and calibrates)")
        case "sintracking": t = tr("El visor perdió el seguimiento (no sabe dónde está): asegurate de que vea la habitación con luz; si sigue, levantalo, mové un poco la cabeza con él y volvé a apoyarlo", "The headset lost tracking: make sure it sees a lit room; if it continues, pick it up, move it around a bit and set it down again")
        case "dormidoizq": t = tr("El control izquierdo parece dormido: apretá cualquier botón para despertarlo", "The left controller seems asleep: press any button to wake it")
        case "dormidoder": t = tr("El control derecho parece dormido: apretá cualquier botón para despertarlo", "The right controller seems asleep: press any button to wake it")
        case "esperando": t = tr("Modo Centinela listo. Abrí un juego desde Obelisk FX (Jugar): se va a ver acá", "Sentinel Mode ready. Open a game from Obelisk FX (Play): it will show here")
        case "recentrado": t = tr("Centrado: adelante en el juego es hacia el visor", "Centered: forward in the game is toward the headset")
        default: t = code
        }
        DispatchQueue.main.async { [self] in
            text.string = t
            text.opacity = 1
            let id = UUID(); lastSayId = id
            DispatchQueue.main.asyncAfter(deadline: .now() + (code == "listo" ? 4 : 8)) { [self] in if lastSayId == id && code != "calibrar" && code != "esperando" { text.opacity = 0.0 } }
        }
    }
    private var lastSayId = UUID()

    private func open() {
        guard let scr = NSScreen.main else { return }
        hadFrames = false; launching = ""; gamesKey = ""
        // Ventana normal (se mueve a otro monitor, se agranda o se pone a pantalla completa con el botón verde)
        let size = NSSize(width: min(1440, scr.visibleFrame.width * 0.85), height: min(1440, scr.visibleFrame.width * 0.85) / 1.54)
        let w = VigiaWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = tr("Obelisk VR · Modo Centinela", "Obelisk VR · Sentinel Mode")
        w.backgroundColor = .black
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.fullScreenPrimary]
        w.delegate = self
        w.center()
        w.setFrameAutosaveName("VRminVigia")   // (recuerda dónde la dejaste)
        w.onEsc = { [weak self] in self?.exitPressed() }
        let v = NSView(frame: NSRect(origin: .zero, size: size))
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.black.cgColor
        image = CALayer()
        image.frame = v.bounds
        // El juego dibuja cada ojo cuadrado pero con un campo de visión de pantalla (≈ 1,54:1): se estira a toda la
        // pantalla para que quede con sus proporciones reales
        image.contentsGravity = .resize
        image.minificationFilter = .trilinear; image.magnificationFilter = .linear
        image.contentsRect = CGRect(x: 0, y: 0, width: 0.5, height: 1)   // ojo izquierdo
        image.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        v.layer?.addSublayer(image)
        text = CATextLayer()
        text.contentsScale = scr.backingScaleFactor
        text.fontSize = 22
        text.foregroundColor = NSColor.white.cgColor
        text.backgroundColor = NSColor(white: 0, alpha: 0.6).cgColor
        text.cornerRadius = 10
        text.isWrapped = true
        text.alignmentMode = .center
        text.frame = CGRect(x: size.width * 0.1, y: 24, width: size.width * 0.8, height: 64)
        text.autoresizingMask = [.layerWidthSizable]
        v.layer?.addSublayer(text)
        let b = NSButton(title: tr("Salir del Modo Centinela (Esc)", "Exit Sentinel Mode (Esc)"), target: self, action: #selector(exitButton))
        b.bezelStyle = .rounded
        b.sizeToFit()
        b.frame.origin = CGPoint(x: size.width - b.frame.width - 16, y: size.height - b.frame.height - 12)
        b.autoresizingMask = [.minXMargin, .minYMargin]
        v.addSubview(b)
        // Lista de juegos (mientras todavía no hay juego): se elige acá mismo, con el mouse
        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .centerX
        list.spacing = 10
        list.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(list)
        NSLayoutConstraint.activate([list.centerXAnchor.constraint(equalTo: v.centerXAnchor), list.centerYAnchor.constraint(equalTo: v.centerYAnchor)])
        gamesView = list
        refreshGames()
        // Cámara de la Mac: sigue tu cabeza (de verdad) mientras el visor apoyado sigue los controles
        let cam = HeadCam.shared
        let attach: (AVCaptureVideoPreviewLayer) -> Void = { [weak v] pl in
            guard let v else { return }
            pl.removeFromSuperlayer()
            pl.frame = CGRect(x: 16, y: 100, width: 240, height: 180)
            pl.autoresizingMask = [.layerMaxXMargin, .layerMaxYMargin]
            pl.cornerRadius = 10; pl.masksToBounds = true
            pl.zPosition = 10
            pl.isHidden = UserDefaults.standard.bool(forKey: "vigiaCamHidden")
            v.layer?.addSublayer(pl)
        }
        cam.onPreview = attach
        if let pl = cam.preview { attach(pl) }
        cam.start()
        let cb = NSButton(title: UserDefaults.standard.bool(forKey: "vigiaCamHidden") ? tr("Mostrar cámara", "Show camera") : tr("Ocultar cámara", "Hide camera"), target: self, action: #selector(toggleCam(_:)))
        cb.bezelStyle = .rounded
        cb.sizeToFit()
        cb.frame.origin = CGPoint(x: 16, y: 64)
        cb.autoresizingMask = [.maxXMargin, .maxYMargin]
        v.addSubview(cb)
        w.contentView = v
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        win = w
        say("esperando")
        proximity(true)
        lastFrameAt = Date(); hadFrames = false
        watch?.invalidate()
        watch = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.on else { return }
            // Se cerró el juego (sin cuadros hace 6 s): se termina el Modo Centinela y el sensor vuelve a la normalidad
            // (solo si ya hubo un juego: con «Solo Modo Centinela» se puede empezar antes de abrir el juego)
            // Se cerró el juego: el Modo Centinela sigue (se sale a mano); vuelve la lista de juegos
            if self.hadFrames && Date().timeIntervalSince(self.lastFrameAt) > 5 {
                self.hadFrames = false; self.launching = ""; self.gamesKey = ""
                self.image.contents = nil; self.held = nil
                self.gamesView?.isHidden = false
            }
            // Mientras el juego sigue abierto: se vuelve a avisar cada minuto (por si el visor se reinició)
            if Date().timeIntervalSince(self.proxAt) > 30 { self.proximity(true) }
            self.refreshGames()
        }
    }
    private var watch: Timer?
    private var gamesView: NSStackView?
    var listGames: () -> [Lobby.GameEntry] = { [] }   // (se conectan abajo, cuando existe la sala)
    var launchGame: (InMsg) -> Void = { _ in }
    private var gamesKey = ""
    private var launching = ""

    /// Lista de juegos de la biblioteca: un botón por juego (se esconde cuando ya se ve el juego)
    private func refreshGames() {
        guard let list = gamesView else { return }
        if hadFrames { list.isHidden = true; return }
        renderQueue.async {
            let gs = self.listGames()
            DispatchQueue.main.async { [self] in
                let ready = Date().timeIntervalSince(lastPoseAt) < 2
                let key = gs.map { $0.id }.joined(separator: ",") + launching + "\(ready)"
                guard key != gamesKey, let list = gamesView else { return }
                gamesKey = key
                list.arrangedSubviews.forEach { $0.removeFromSuperview() }
                let t = NSTextField(labelWithString: !launching.isEmpty ? tr("Abriendo \(launching)…", "Opening \(launching)…")
                    : !ready ? tr("Esperando al visor…", "Waiting for the headset…") : gs.isEmpty ? tr("Todavía no hay juegos: instalalos desde Steam", "No games yet: install them from Steam") : tr("Elegí un juego", "Pick a game"))
                t.font = .systemFont(ofSize: 30, weight: .bold); t.textColor = .white
                list.addArrangedSubview(t)
                if !ready && launching.isEmpty {
                    // sin el visor mandando su posición, el juego abriría como si no hubiera visor (negro o sin VR)
                    let h = NSTextField(wrappingLabelWithString: tr("Los juegos se pueden abrir cuando el visor esté listo. Si tarda, tocá «Empezar» en Obelisk FX otra vez o apretá una vez el botón de encendido del visor.", "Games can be opened once the headset is ready. If it takes long, click “Start” in Obelisk FX again or press the headset's power button once."))
                    h.textColor = .lightGray; h.alignment = .center; h.preferredMaxLayoutWidth = 520
                    list.addArrangedSubview(h)
                }
                guard launching.isEmpty, ready else { return }
                // En orden alfabético, con la imagen de cada juego (de Steam), de a 3 por fila
                let sorted = gs.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                var row: NSStackView?
                for (i, g) in sorted.enumerated() {
                    if i % 3 == 0 {
                        let r = NSStackView(); r.orientation = .horizontal; r.spacing = 14; r.alignment = .top
                        list.addArrangedSubview(r); row = r
                    }
                    let b = NSButton(title: g.name, target: self, action: #selector(pickGame(_:)))
                    b.isBordered = false
                    b.imagePosition = .imageAbove
                    b.font = .systemFont(ofSize: 14, weight: .semibold)
                    b.contentTintColor = .white
                    b.attributedTitle = NSAttributedString(string: g.name, attributes: [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 14, weight: .semibold)])
                    b.identifier = NSUserInterfaceItemIdentifier(g.id)
                    b.image = gameImage(g.id) { [weak b] img in b?.image = img }
                    b.widthAnchor.constraint(equalToConstant: 240).isActive = true
                    row?.addArrangedSubview(b)
                }
            }
        }
    }
    /// Imagen del juego (la cabecera de Steam, 460×215): de la memoria, o se baja una vez
    private var imgCache: [String: NSImage] = [:]
    private func gameImage(_ id: String, _ done: @escaping (NSImage) -> Void) -> NSImage {
        let size = NSSize(width: 240, height: 112)
        if let c = imgCache[id] { return c }
        let ph = NSImage(size: size, flipped: false) { r in NSColor(white: 1, alpha: 0.08).setFill(); NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8).fill(); return true }
        if let u = URL(string: "https://cdn.cloudflare.steamstatic.com/steam/apps/\(id)/header.jpg") {
            URLSession.shared.dataTask(with: u) { [weak self] d, _, _ in
                guard let d, let src = NSImage(data: d) else { return }
                let img = NSImage(size: size, flipped: false) { r in
                    NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8).addClip(); src.draw(in: r); return true }
                DispatchQueue.main.async { self?.imgCache[id] = img; done(img) }
            }.resume()
        }
        return ph
    }
    @objc private func pickGame(_ b: NSButton) {
        guard let id = b.identifier?.rawValue,
              let m = try? JSONDecoder().decode(InMsg.self, from: Data("{\"type\":\"launch\",\"game\":\"\(id)\"}".utf8)) else { return }
        launching = b.title
        refreshGames()
        renderQueue.async { self.launchGame(m) }
        // si en un rato no aparece el juego, vuelve la lista

    }
    private var lastFrameAt = Date()
    private var hadFrames = false
    private var proxAt = Date.distantPast

    @objc private func toggleCam(_ b: NSButton) {
        guard let pl = HeadCam.shared.preview else { return }
        pl.isHidden.toggle()
        UserDefaults.standard.set(pl.isHidden, forKey: "vigiaCamHidden")
        b.title = pl.isHidden ? tr("Mostrar cámara", "Show camera") : tr("Ocultar cámara", "Hide camera")
        b.sizeToFit()
    }
    private func close() {
        HeadCam.shared.stop()
        HeadCam.shared.preview?.removeFromSuperlayer()
        watch?.invalidate(); watch = nil
        win?.orderOut(nil); win = nil
        gamesView = nil; launching = ""; gamesKey = ""
        held = nil
        proximity(false)
    }

    @objc private func exitButton() { exitPressed() }
    private func exitPressed() { set(false); onExit() }

    /// Cuadro nuevo del juego (desde el hilo del juego): se muestra en el próximo paso del hilo principal
    func show(_ pb: CVPixelBuffer) {
        lock.lock(); pending = pb; let go = !scheduled; scheduled = true; lock.unlock()
        guard go else { return }
        DispatchQueue.main.async { [self] in
            lock.lock(); let p = pending; pending = nil; scheduled = false; lock.unlock()
            lastFrameAt = Date()
            if !hadFrames { hadFrames = true; gamesView?.isHidden = true }
            guard on, let p = p, let surf = CVPixelBufferGetIOSurface(p)?.takeUnretainedValue() else { return }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            image.contents = surf
            CATransaction.commit()
            held = p   // (se guarda hasta el próximo, para que el codificador no lo reuse mientras se ve)
        }
    }

    /// Si el Quest está conectado por cable con el modo desarrollador y adb autorizado: que no se apague la pantalla
    /// al sacarte el visor (sin modo desarrollador no hay forma: hay que tapar el sensor)
    private func proximity(_ keepOn: Bool) {
        // (primero el que instala VRmin Host con un botón: <datos>/herramientas/platform-tools/adb)
        let data = ProcessInfo.processInfo.environment["QVB_DATA"] ?? (NSHomeDirectory() + "/Library/Application Support/QuestVRBridge")
        let cands = [data + "/herramientas/platform-tools/adb", "/opt/homebrew/bin/adb", "/usr/local/bin/adb", NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb"]
        guard let adb = cands.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            if keepOn && proxAt == .distantPast { print("[vigía] Sin adb: para que el visor no apague la pantalla, instalá las herramientas en VRmin Host (o tapá el sensor)") }
            proxAt = Date(); return
        }
        if keepOn { proxAt = Date() } else { proxAt = .distantPast }
        DispatchQueue.global(qos: .utility).async {
            let args = keepOn ? ["shell", "am", "broadcast", "-a", "com.oculus.vrpowermanager.prox_close"]
                              : ["shell", "am", "broadcast", "-a", "com.oculus.vrpowermanager.automation_disable"]
            let p = Process(); p.executableURL = URL(fileURLWithPath: adb); p.arguments = args
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            do { try p.run(); p.waitUntilExit(); print("[vigía] adb: sensor de proximidad " + (keepOn ? "ignorado" : "normal") + " (código \(p.terminationStatus))") }
            catch { }
            if keepOn {   // (y que no se duerma: si el visor apagó la pantalla, los controles dejan de responder)
                let w = Process(); w.executableURL = URL(fileURLWithPath: adb); w.arguments = ["shell", "input", "keyevent", "KEYCODE_WAKEUP"]
                w.standardOutput = FileHandle.nullDevice; w.standardError = FileHandle.nullDevice
                try? w.run(); w.waitUntilExit()
            }
        }
    }
}

// MARK: - Sonido de los juegos (Wine) -> Quest
// Usa los "process taps" de Core Audio (macOS 14.2+): escucha solo los procesos de Wine,
// sin drivers virtuales. El sonido se manda como PCM de 16 bits en bloques de 20 ms.
func caRead<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ value: T,
               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<T>.size)
    var v = value
    let err = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0) }
    return err == noErr ? v : nil
}

@available(macOS 14.2, *)
final class AudioTap {
    private let link: Link
    private let gameMute: Bool
    private var muteMac: Bool
    private var global = false
    var deskActive: () -> Bool = { false }   // hay una ventana del Quest conectada mirando la Mac
    var vdDesktopAudio: () -> Bool = { false }
    var gameActive: () -> Bool = { false }
    var questConnected: () -> Bool = { false }
    private let ioQueue = DispatchQueue(label: "audio-io", qos: .userInteractive)
    private let sendQueue = DispatchQueue(label: "audio-send", qos: .userInteractive)
    private let caQueue = DispatchQueue(label: "vr.audio.ca", qos: .utility)
    private let procCacheLock = NSLock()
    private var wineProcsDirty = true
    private var selfProcsDirty = true
    private var cachedWineProcs: [AudioObjectID] = []
    private var cachedSelfProcs: [AudioObjectID] = []
    private var procListenerInstalled = false
    private var procListenerBlock: AudioObjectPropertyListenerBlock?
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var current: [AudioObjectID] = []
    private var rate: Double = 48000
    private var channels = 2
    private var interleaved = true
    // Acumulador (solo se usa en ioQueue)
    private var acc: [Int16] = []
    private var accHead = 0
    private var peak: Float = 0
    private let peakLock = NSLock()
    private var targetGain: Float = 1.0
    private var curGain: Float = 1.0
    private let gainLock = NSLock()
    private var silentSince: UInt64 = 0
    private var warnedSilent = false
    private var sentChunks = 0

    var gameEnabled = true   // VR_AUDIO=0: el sonido de los juegos queda en la Mac
    init(link: Link, muteMac: Bool) { self.link = link; self.gameMute = muteMac; self.muteMac = muteMac }

    /// CoreAudio process object(s) belonging to ObeliskVRRenderer itself (which writes Quest mic audio
    /// to VRminMic_2_UID). Excluding self from stereoGlobalTapButExcludeProcesses prevents Mix into Quest
    /// from muting the virtual mic driver or looping the user's mic straight back into Quest speakers.
    private func selfAudioProcesses() -> [AudioObjectID] {
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var myPid = getpid()
        var found: [AudioObjectID] = []
        var trAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var obj = AudioObjectID(kAudioObjectUnknown)
        var objSize = UInt32(MemoryLayout<AudioObjectID>.size)
        if AudioObjectGetPropertyData(sys, &trAddr, UInt32(MemoryLayout<pid_t>.size), &myPid, &objSize, &obj) == noErr,
           obj != kAudioObjectUnknown {
            found.append(obj)
        }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        if AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 {
            var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
            if AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr {
                for id in ids {
                    if let pid = caRead(id, kAudioProcessPropertyPID, pid_t(0)), pid == myPid, !found.contains(id) {
                        found.append(id)
                    }
                }
            }
        }
        return found.sorted()
    }

    /// Procesos de Wine que usan audio (cualquier Wine: el del prototipo o el de GameHub)
    private func wineProcesses() -> [AudioObjectID] {
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        var out: [AudioObjectID] = []
        for id in ids {
            guard let pid = caRead(id, kAudioProcessPropertyPID, pid_t(0)), pid > 0 else { continue }
            var buf = [CChar](repeating: 0, count: 4096)
            if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 {
                let path = String(cString: buf).lowercased()
                if path.contains("wine") || path.contains("/wsd") || path.contains("fexdarwin") { out.append(id) }
            }
        }
        return out.sorted()
    }

    private func installProcessListListener() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.procCacheLock.lock()
            self.wineProcsDirty = true
            self.selfProcsDirty = true
            self.procCacheLock.unlock()
        }
        let st = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, caQueue, block)
        procCacheLock.lock()
        procListenerInstalled = (st == noErr)
        if st == noErr { procListenerBlock = block }
        procCacheLock.unlock()
    }

    private func cachedWineProcesses() -> [AudioObjectID] {
        procCacheLock.lock()
        let needRefresh = wineProcsDirty || !procListenerInstalled
        if needRefresh { wineProcsDirty = false }
        let existing = cachedWineProcs
        procCacheLock.unlock()
        guard needRefresh else { return existing }
        let updated = wineProcesses()
        procCacheLock.lock()
        cachedWineProcs = updated
        procCacheLock.unlock()
        return updated
    }

    private func cachedSelfAudioProcesses() -> [AudioObjectID] {
        procCacheLock.lock()
        let needRefresh = selfProcsDirty || !procListenerInstalled
        if needRefresh { selfProcsDirty = false }
        let existing = cachedSelfProcs
        procCacheLock.unlock()
        guard needRefresh else { return existing }
        let updated = selfAudioProcesses()
        procCacheLock.lock()
        cachedSelfProcs = updated
        procCacheLock.unlock()
        return updated
    }

    func start() {
        installProcessListListener()
        Thread.detachNewThread { [self] in
            var lastKey = ""
            var tick = 0
            while true {
                if tick == 0 {
                    OverlayConfig.shared.pollConfigFile()
                    // Only tap/mute Wine audio when a VR game is actually active and a Quest is connected
                    // (never hijack/mute desktop-mode games while the VR server idles in the background!).
                    let inVRGame = gameActive() && questConnected()
                    let wantVdDesktop = !inVRGame && vdDesktopAudio()
                    let wantGlobal = wantVdDesktop || (!inVRGame && DESK_AUDIO != 0 && deskActive()) || (inVRGame && DESK_AUDIO != 0 && !Vigia.shared.on)
                    let wantVRGameAudio = inVRGame && gameEnabled && !Vigia.shared.on
                    let wantRecAudio = inVRGame && VRRecorder.shared.wantsGameAudio && !Vigia.shared.on
                    let procs = wantGlobal ? [] : ((wantVRGameAudio || wantRecAudio) ? cachedWineProcesses() : [])   // (Modo Centinela: el sonido queda en la Mac)
                    let exclude = wantGlobal ? cachedSelfAudioProcesses() : []
                    let mute = wantGlobal ? (wantVdDesktop ? (DESK_AUDIO == 0 ? gameMute : DESK_AUDIO == 1) : DESK_AUDIO == 1) : (wantVRGameAudio ? gameMute : false)
                    let key = "\(wantGlobal)|\(mute)|\(procs)|\(exclude)"
                    if key != lastKey {
                        lastKey = key
                        stopTap()
                        current = procs; global = wantGlobal; muteMac = mute
                        if wantGlobal {
                            let v = MacSystemState.shared.volume()
                            let g: Float = v.muted ? 0.0 : pow(max(0.0, min(1.0, v.vol)), 1.35)
                            gainLock.lock(); targetGain = g; gainLock.unlock()
                        } else {
                            gainLock.lock(); targetGain = 1.0; gainLock.unlock()
                        }
                        if wantGlobal || !procs.isEmpty { startTap(procs, exclude: exclude) }
                    }
                    checkSilence()
                }
                if global {
                    let v = MacSystemState.shared.volume()
                    let g: Float = v.muted ? 0.0 : pow(max(0.0, min(1.0, v.vol)), 1.35)
                    gainLock.lock(); targetGain = g; gainLock.unlock()
                    tick = (tick + 1) % 10
                    usleep(100_000)
                } else {
                    gainLock.lock(); targetGain = 1.0; gainLock.unlock()
                    tick = 0
                    usleep(1_000_000)
                }
            }
        }
    }

    private func stopTap() {
        if aggID != kAudioObjectUnknown {
            AudioDeviceStop(aggID, procID)
            if let p = procID { AudioDeviceDestroyIOProcID(aggID, p) }
            AudioHardwareDestroyAggregateDevice(aggID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        aggID = AudioObjectID(kAudioObjectUnknown); tapID = AudioObjectID(kAudioObjectUnknown); procID = nil
    }

    private func startTap(_ procs: [AudioObjectID], exclude: [AudioObjectID] = []) {
        let desc = global ? CATapDescription(stereoGlobalTapButExcludeProcesses: exclude) : CATapDescription(stereoMixdownOfProcesses: procs)
        desc.uuid = UUID()
        desc.name = "QuestVRBridge"
        desc.isPrivate = true
        desc.muteBehavior = muteMac ? .mutedWhenTapped : .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        var err = AudioHardwareCreateProcessTap(desc, &tap)
        guard err == noErr else { print("[audio] No se pudo escuchar a Wine (error \(err))"); return }
        tapID = tap
        guard let fmt = caRead(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription()) else {
            print("[audio] No se pudo leer el formato del sonido"); stopTap(); return
        }
        guard fmt.mFormatID == kAudioFormatLinearPCM, fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0, fmt.mBitsPerChannel == 32 else {
            print("[audio] Formato de sonido inesperado (\(fmt.mFormatID) \(fmt.mBitsPerChannel) bits)"); stopTap(); return
        }
        rate = fmt.mSampleRate
        channels = max(1, Int(fmt.mChannelsPerFrame))
        interleaved = fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0

        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard let outDev = caRead(sys, kAudioHardwarePropertyDefaultSystemOutputDevice, AudioObjectID(kAudioObjectUnknown)),
              let uidCF = caRead(outDev, kAudioDevicePropertyDeviceUID, "" as CFString) else {
            print("[audio] No encontré la salida de sonido de la Mac"); stopTap(); return
        }
        let outUID = uidCF as String
        let agg: [String: Any] = [
            kAudioAggregateDeviceNameKey: "QuestVRBridge-Audio",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        var aggOut = AudioObjectID(kAudioObjectUnknown)
        err = AudioHardwareCreateAggregateDevice(agg as CFDictionary, &aggOut)
        guard err == noErr else { print("[audio] No se pudo crear el dispositivo de captura (error \(err))"); stopTap(); return }
        aggID = aggOut
        // El sonido llega al ritmo de la salida de la Mac (el dispositivo principal), no al del formato del tap:
        // si la Mac está en 44,1 kHz y se avisaba 48 kHz, el Quest se quedaba sin sonido cada ≈ 2 s (un corte)
        if let nominal = caRead(aggOut, kAudioDevicePropertyNominalSampleRate, Float64(0)), nominal >= 8000, abs(nominal - rate) > 1 {
            print("[audio] La salida de la Mac va a \(Int(nominal)) Hz (el tap decía \(Int(rate)) Hz): se usa \(Int(nominal)) Hz")
            rate = nominal
        }
        ioQueue.sync { acc.removeAll(keepingCapacity: true); accHead = 0 }
        err = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, ioQueue) { [weak self] _, inData, _, _, _ in
            self?.process(inData)
        }
        guard err == noErr else { print("[audio] Error preparando la captura (\(err))"); stopTap(); return }
        err = AudioDeviceStart(aggID, procID)
        guard err == noErr else { print("[audio] Error iniciando la captura (\(err))"); stopTap(); return }
        silentSince = DispatchTime.now().uptimeNanoseconds
        print("[audio] Enviando el sonido de Wine al Quest (\(procs.count) proceso(s), \(Int(rate)) Hz)"
              + (muteMac ? " · la Mac queda en silencio mientras tanto" : ""))
    }

    /// Corre en ioQueue: convierte a 16 bits estéreo intercalado y manda bloques de 20 ms
    private func process(_ inData: UnsafePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
        guard abl.count > 0, let d0 = abl[0].mData else { return }
        gainLock.lock(); let tgtGain = targetGain; gainLock.unlock()
        var g = curGain
        var localPeak: Float = 0
        func put(_ l: Float, _ r: Float) {
            g += (tgtGain - g) * 0.004
            let sl = l * g, sr = r * g
            localPeak = max(localPeak, abs(sl), abs(sr))
            acc.append(Int16(max(-1, min(1, sl)) * 32767))
            acc.append(Int16(max(-1, min(1, sr)) * 32767))
        }
        if interleaved {
            let ch = channels
            let p = d0.assumingMemoryBound(to: Float.self)
            let frames = Int(abl[0].mDataByteSize) / (4 * ch)
            for i in 0..<frames { put(p[i * ch], ch > 1 ? p[i * ch + 1] : p[i * ch]) }
        } else {
            let pl = d0.assumingMemoryBound(to: Float.self)
            let pr = (abl.count > 1 ? abl[1].mData ?? d0 : d0).assumingMemoryBound(to: Float.self)
            let frames = Int(abl[0].mDataByteSize) / 4
            for i in 0..<frames { put(pl[i], pr[i]) }
        }
        curGain = g
        peakLock.lock(); peak = max(peak, localPeak); peakLock.unlock()
        // Send 5 ms chunks (240 frames @ 48 kHz) instead of 20 ms so Quest's low-latency 20 ms
        // jitter buffer never starves between bursts.
        let chunk = max(128, Int(rate / 200)) * 2
        while acc.count - accHead >= chunk {
            if VRRecorder.shared.wantsGameAudio {
                VRRecorder.shared.feedGameAudio(acc[accHead..<(accHead + chunk)], sampleRate: rate)
            }
            if global || gameEnabled {
                let byteCount = chunk * 2
                var payload = Data(count: 8 + byteCount)
                let rateVal = UInt32(rate)
                payload.withUnsafeMutableBytes { dst in
                    guard let p = dst.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    p[0] = 2; p[1] = 0; p[2] = 0; p[3] = 0
                    p[4] = UInt8((rateVal >> 24) & 0xFF)
                    p[5] = UInt8((rateVal >> 16) & 0xFF)
                    p[6] = UInt8((rateVal >> 8) & 0xFF)
                    p[7] = UInt8(rateVal & 0xFF)
                    acc.withUnsafeBytes { src in
                        if let s = src.baseAddress {
                            memcpy(p + 8, s + accHead * 2, byteCount)
                        }
                    }
                }
                let link = self.link
                sentChunks += 1
                sendQueue.async { link.send(payload) }
            }
            accHead += chunk
        }
        if accHead >= acc.count {
            acc.removeAll(keepingCapacity: true)
            accHead = 0
        } else if accHead >= 16384 {
            acc.removeFirst(accHead)
            accHead = 0
        }
    }

    /// Si hay juego pero solo llega silencio, casi seguro falta el permiso de grabación de audio
    private func checkSilence() {
        guard aggID != kAudioObjectUnknown, !global else { return }
        peakLock.lock(); let p = peak; peak = 0; peakLock.unlock()
        let now = DispatchTime.now().uptimeNanoseconds
        if p > 0.0001 { silentSince = now; warnedSilent = false; return }
        if !warnedSilent && now - silentSince > 20_000_000_000 {
            warnedSilent = true
            print("[audio] Llevo 20 s recibiendo silencio de Wine. Si el juego debería sonar: Ajustes del Sistema >"
                  + " Privacidad y seguridad > Grabación de pantalla y audio del sistema > activá \"Obelisk\" y volvé a abrirlo")
        }
    }
}

// MARK: - Sala de inicio (lo que se ve en el visor cuando no hay un juego abierto)
// Lista de juegos instalados (se apunta con el control y se aprieta el gatillo) y,
// opcionalmente, una pantalla con el escritorio de la Mac que se puede usar con el control.

let LOBBY_NOT_GAMES: Set<String> = ["228980", "250820", "1070560", "1391110", "1628350"]
/// SteamVR (su número de Steam): no es un juego, pero va primero en la lista para abrirlo solo (abrir_steamvr.sh)
let STEAMVR_APPID = "250820"

struct LobbyQuad { var corners: [SIMD4<Float>]; let texture: MTLTexture }

@available(macOS 13.0, *)
final class DesktopCapture: NSObject, SCStreamOutput {
    // Display discovery completes asynchronously. A panel can be hidden or its
    // frame rate changed while waiting for ScreenCaptureKit to return a display.
    private let controlLock = NSLock()
    private var stopped = false
    private var stream: SCStream?
    private var lastCfg: SCStreamConfiguration?
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private(set) var bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
    private let queue = DispatchQueue(label: "desktop-capture", qos: .userInteractive)
    var failed: String?
    var onFrame: ((CVPixelBuffer) -> Void)?
    var displayID: CGDirectDisplayID = CGMainDisplayID()
    private var targetFps: Int = 0
    private var tries = 0

    func setFps(_ fps: Int) {
        controlLock.lock(); defer { controlLock.unlock() }
        let clamped = max(10, min(60, fps))
        targetFps = clamped
        guard let s = stream, let cfg = lastCfg else { return }
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(clamped))
        s.updateConfiguration(cfg) { _ in }
    }

    private static var requestedAccess = false

    func start() {
        if !CGPreflightScreenCaptureAccess() {
            failed = tr("Falta el permiso de grabación de pantalla", "Screen Recording permission is required")
            if !Self.requestedAccess {
                Self.requestedAccess = true
                _ = CGRequestScreenCaptureAccess()
                print("[desktop] Screen Recording permission not granted. Enable Obelisk in System Settings > Privacy & Security > Screen & System Audio Recording.")
            }
            return
        }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [self] content, err in
            controlLock.lock(); defer { controlLock.unlock() }
            guard !stopped else { return }
            // Un monitor virtual recién creado tarda un momento en aparecer
            if let content, displayID != CGMainDisplayID(), !content.displays.contains(where: { $0.displayID == displayID }), tries < 8 {
                tries += 1
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { self.start() }
                return
            }
            guard let content,
                  let d = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                failed = tr("Falta el permiso de grabación de pantalla", "Screen Recording permission is required")
                print("[desktop] Could not capture display: \(err?.localizedDescription ?? "no displays"). Enable Obelisk in System Settings > Privacy & Security > Screen & System Audio Recording.")
                return
            }
            let cfg = SCStreamConfiguration()
            // Capture native display pixels (up to 4096px wide) and let DeskEncoder's VTPixelTransferSession
            // average-downscale to DESK_MAX_W — much crisper for 12pt text than ScreenCaptureKit's bilinear scaler.
            let pixW = Double(CGDisplayCopyDisplayMode(d.displayID)?.pixelWidth ?? d.width * 2)
            let pixH = pixW * Double(d.height) / Double(max(d.width, 1))
            let capScale = min(1.0, 4096.0 / max(pixW, 1))
            cfg.width = max(2, Int(pixW * capScale) & ~1)
            cfg.height = max(2, Int(pixH * capScale) & ~1)
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            let effFps = targetFps > 0 ? targetFps : DESK_FPS
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(effFps))
            cfg.showsCursor = true
            cfg.queueDepth = 4
            lastCfg = cfg
            let s = SCStream(filter: SCContentFilter(display: d, excludingWindows: []), configuration: cfg, delegate: nil)
            do {
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            } catch { print("[escritorio] Error: \(error.localizedDescription)"); return }
            bounds = CGDisplayBounds(d.displayID)
            stream = s
            s.startCapture { e in
                if let e { print("[escritorio] No arrancó la captura: \(e.localizedDescription)") }
                else { print("[escritorio] Mostrando el escritorio de la Mac en el visor") }
            }
        }
    }

    func stop() {
        controlLock.lock()
        stopped = true
        let current = stream
        stream = nil
        controlLock.unlock()
        current?.stopCapture(completionHandler: nil)
        lock.lock(); latest = nil; lock.unlock()
    }

    var frame: CVPixelBuffer? { lock.lock(); defer { lock.unlock() }; return latest }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.lock(); latest = pb; lock.unlock()
        onFrame?(pb)
    }
}

/// Codificador aparte para el escritorio (la app del Quest lo muestra como una pantalla nítida)
final class DeskEncoder {
    private final class WeakBox { weak var value: DeskEncoder?; init(_ v: DeskEncoder) { value = v } }
    private static let regLock = NSLock()
    private static var registry: [WeakBox] = []
    private static var vrGameActive = false

    /// Yield VideoToolbox hardware scheduling priority to the 90/120 Hz VR eye encoder
    /// whenever a VR game is actively streaming (RealTime = false on desktop streams).
    static func setGameActive(_ active: Bool) {
        regLock.lock()
        let changed = vrGameActive != active
        vrGameActive = active
        registry.removeAll { $0.value == nil }
        let list = changed ? registry.compactMap(\.value) : []
        regLock.unlock()
        guard changed else { return }
        for enc in list { enc.setRealTime(!active) }
    }

    private var session: VTCompressionSession?
    private let scaler = VTScaler()
    private var w = 0, h = 0
    private var frameNo: Int64 = 0
    private let lock = NSLock()
    private var forceKey = true
    private let send: (Data) -> Void
    private let streamId: UInt32?
    private var bitrate: Int
    // Dynamic QP cap: keep still desktop text razor-sharp at QP <= 18, lift temporarily during full-screen video playback
    private var qpCapped = true
    private var pendingQpCap: Bool? = nil
    private var pendingRealTime: Bool? = nil
    private var pendingBitrate: Int? = nil
    private var lastFrameNs: UInt64 = 0
    private var highMotionStreak = 0
    private var calmStreak = 0

    /// Cambia la calidad en vivo (sin cortar el video) — never calls VTSessionSetProperty under lock.
    func setBitrate(_ b: Int) {
        lock.lock()
        bitrate = b
        pendingBitrate = b
        lock.unlock()
    }
    func setRealTime(_ realTime: Bool) {
        lock.lock()
        pendingRealTime = realTime
        lock.unlock()
    }
    /// streamId nil: escritorio completo (paquete 7). Con número: una ventana de la Mac (paquete 8).
    init(send: @escaping (Data) -> Void, streamId: UInt32? = nil, bitrate: Int = 20_000_000) {
        self.send = send; self.streamId = streamId; self.bitrate = bitrate
        Self.regLock.lock()
        Self.registry.append(WeakBox(self))
        Self.regLock.unlock()
    }
    func requestKey() { lock.lock(); forceKey = true; lock.unlock() }
    /// Cada imagen de una ventana (o pantalla) pasa también por acá, para el 3D de esa ventana
    static var depthHook: ((CVPixelBuffer, UInt32) -> Void)?

    private func create(_ width: Int, _ height: Int) {
        if let s = session { VTCompressionSessionInvalidate(s); session = nil }
        var s: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String: true] as CFDictionary
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
                                         encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                         outputCallback: nil, refcon: nil, compressionSessionOut: &s) == noErr, let s else { return }
        Self.regLock.lock(); let rt = !Self.vrGameActive; Self.regLock.unlock()
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: rt ? kCFBooleanTrue : kCFBooleanFalse)
        configureRec709(s)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        // 60 cuadros por segundo; un escritorio cambia poco entre cuadros, así que 20 Mbps alcanzan
        lock.lock(); let curBr = bitrate; lock.unlock()
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: curBr))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: DESK_FPS))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 120))
        // Crisp text ceiling (QP <= 18) when still; lifts automatically during video playback
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: NSNumber(value: 18))
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s; w = width; h = height
        lock.lock()
        qpCapped = true; pendingQpCap = nil; pendingRealTime = nil; pendingBitrate = nil
        highMotionStreak = 0; calmStreak = 0; forceKey = true
        lock.unlock()
        if streamId == nil { print("[escritorio] Enviando el escritorio a la app del Quest: \(width)x\(height)") }
    }

    func encode(_ rawPb: CVPixelBuffer) {
        let srcW = CVPixelBufferGetWidth(rawPb), srcH = CVPixelBufferGetHeight(rawPb)
        var pb = rawPb
        var pw = srcW, ph = srcH
        Self.regLock.lock(); let inGame = Self.vrGameActive; Self.regLock.unlock()
        // While a VR game is running, cap floating desktop/window streams to 1920px max edge
        // (and >=128 even dimensions) so Quest Pro's Qualcomm Venus VPU has plenty of macroblock
        // headroom for concurrent VRChat + multiple floating Mac windows without HW_OVERLOAD.
        let maxEdge = inGame ? min(DESK_MAX_W, 1920) : DESK_MAX_W
        if max(srcW, srcH) > maxEdge || srcW < 128 || srcH < 128 || (srcW & 1) != 0 || (srcH & 1) != 0 {
            let k = max(srcW, srcH) > maxEdge ? Double(maxEdge) / Double(max(srcW, srcH)) : 1.0
            let tw = max(128, Int(Double(srcW) * k) & ~1)
            let th = max(128, Int(Double(srcH) * k) & ~1)
            if let scaled = scaler.scale(rawPb, to: tw, height: th) {
                pb = scaled; pw = tw; ph = th
            }
        }
        if let sid = streamId { Self.depthHook?(pb, sid) }
        tagRec709(pb)
        if session == nil || pw != w || ph != h { create(pw, ph) }
        guard let s = session else { return }
        frameNo += 1
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let dtMs = lastFrameNs > 0 ? Double(nowNs &- lastFrameNs) / 1e6 : 1000.0
        lastFrameNs = nowNs

        // Snapshot & clear pending flags under lock, then ALWAYS unlock before calling VideoToolbox.
        lock.lock()
        if !qpCapped && dtMs > 140.0 {
            pendingQpCap = true
            forceKey = true
            highMotionStreak = 0; calmStreak = 0
        }
        let applyRt = pendingRealTime; pendingRealTime = nil
        let applyBr = pendingBitrate; pendingBitrate = nil
        let applyQp = pendingQpCap; pendingQpCap = nil
        if let applyQp { qpCapped = applyQp }
        let key = forceKey; forceKey = false
        let br = bitrate
        lock.unlock()

        if let applyRt {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: applyRt ? kCFBooleanTrue : kCFBooleanFalse)
        }
        if let applyBr {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: applyBr))
        }
        if let applyQp {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: NSNumber(value: applyQp ? 18 : 42))
        }
        let props: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary : nil
        let ww = UInt16(pw), hh = UInt16(ph), send = self.send, sid = streamId
        VTCompressionSessionEncodeFrame(s, imageBuffer: pb, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        duration: .invalid, frameProperties: props, infoFlagsOut: nil) { [weak self] st, _, sb in
            guard st == noErr, let sb, let r = Encoder.toAnnexB(sb) else { return }
            if let self {
                let budgetBytes = max(4096.0, Double(br) / (8.0 * Double(max(DESK_FPS, 1))))
                let bigFrame = Double(r.0.count) > budgetBytes * 0.65 && dtMs < 55.0
                let smallFrame = Double(r.0.count) < budgetBytes * 0.25
                self.lock.lock()
                if bigFrame {
                    self.highMotionStreak += 1
                    self.calmStreak = 0
                    if self.qpCapped && self.highMotionStreak >= 12 {
                        self.pendingQpCap = false
                    }
                } else if smallFrame || dtMs > 100.0 {
                    self.highMotionStreak = 0
                    self.calmStreak += 1
                    if !self.qpCapped && self.calmStreak >= 10 {
                        self.pendingQpCap = true
                        self.forceKey = true
                    }
                }
                self.lock.unlock()
            }
            var p: Data
            if let sid {
                p = Data([8]); var i = sid.bigEndian; p.append(Data(bytes: &i, count: 4)); p.append(r.1 ? 1 : 0)
            } else { p = Data([7, r.1 ? 1 : 0]) }
            var a = ww.bigEndian, b = hh.bigEndian
            p.append(Data(bytes: &a, count: 2)); p.append(Data(bytes: &b, count: 2))
            p.append(r.0)
            send(p)
        }
    }
}

/// Segundo monitor virtual: la Mac cree que tiene otra pantalla conectada (misma técnica que DeskPad o BetterDisplay,
/// con una función interna de macOS). Mientras exista, podés arrastrar ventanas a ella como a un monitor de verdad.
final class VirtualMonitor {
    static let streamId: UInt32 = 0x7FFF_0002
    private var display: NSObject?
    private(set) var displayID: CGDirectDisplayID = 0
    private var modeHeight: UInt32 = 1600

    private static func set(_ o: NSObject, _ key: String, _ v: Any) -> Bool {
        let setter = "set" + key.prefix(1).uppercased() + key.dropFirst() + ":"
        guard o.responds(to: NSSelectorFromString(setter)) else { return false }
        o.setValue(v, forKey: key)
        return true
    }

    /// Devuelve un mensaje de error, o nil si quedó creado
    func create(aspect: Double, serialNum: UInt32 = 0x0001) -> String? {
        if display != nil { return nil }
        guard let descCls = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let dispCls = NSClassFromString("CGVirtualDisplay") as? NSObject.Type else {
            return tr("Esta versión de macOS no permite monitores virtuales", "This version of macOS does not support virtual displays")
        }
        let desc = descCls.init()
        guard Self.set(desc, "queue", DispatchQueue.main) || Self.set(desc, "dispatchQueue", DispatchQueue.main) else { return tr("macOS cambió los monitores virtuales", "macOS changed virtual display support") }
        _ = Self.set(desc, "name", "Obelisk VR")
        _ = Self.set(desc, "maxPixelsWide", NSNumber(value: UInt32(3840)))
        _ = Self.set(desc, "maxPixelsHigh", NSNumber(value: UInt32(2400)))
        _ = Self.set(desc, "sizeInMillimeters", NSValue(size: NSSize(width: 600, height: 375)))
        _ = Self.set(desc, "vendorID", NSNumber(value: UInt32(0x5156)))
        _ = Self.set(desc, "productID", NSNumber(value: UInt32(0x0002)))
        _ = Self.set(desc, "serialNum", NSNumber(value: serialNum))
        let initSel = NSSelectorFromString("initWithDescriptor:")
        guard let raw = (dispCls as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
              (raw as AnyObject).responds(to: initSel),
              let disp = (raw as AnyObject).perform(initSel, with: desc)?.takeRetainedValue() as? NSObject else {
            return tr("No se pudo crear el monitor virtual", "Could not create virtual display")
        }
        display = disp
        displayID = (disp.value(forKey: "displayID") as? NSNumber)?.uint32Value ?? 0
        if displayID == 0 || !apply(aspect: aspect) { display = nil; displayID = 0; return tr("No se pudo configurar el monitor virtual", "Could not configure virtual display") }
        print("[monitor] Segundo monitor creado (pantalla \(displayID))")
        return nil
    }

    /// Cambia la resolución para que tenga la forma de la ventana del Quest (sin bordes negros)
    @discardableResult
    func apply(aspect: Double) -> Bool {
        guard let disp = display,
              let setCls = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let modeCls = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type else { return false }
        let a = min(max(aspect, 0.5), 2.4)
        var h = modeHeight, w = UInt32((Double(h) * a).rounded()) & ~1
        if w > 3840 { w = 3840; h = UInt32((Double(w) / a).rounded()) & ~1 }
        typealias ModeInit = @convention(c) (AnyObject, Selector, UInt32, UInt32, Double) -> Unmanaged<AnyObject>
        typealias Apply = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        let mSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        let aSel = NSSelectorFromString("applySettings:")
        guard let mImp = class_getMethodImplementation(modeCls, mSel), let aImp = class_getMethodImplementation(type(of: disp), aSel),
              disp.responds(to: aSel), modeCls.instancesRespond(to: mSel),
              let mAlloc = (modeCls as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() else { return false }
        let mode = unsafeBitCast(mImp, to: ModeInit.self)(mAlloc, mSel, w, h, 60).takeRetainedValue()
        let st = setCls.init()
        _ = Self.set(st, "hiDPI", NSNumber(value: UInt32(1)))   // Retina: el texto se ve al doble de nitidez
        _ = Self.set(st, "modes", [mode])
        let ok = unsafeBitCast(aImp, to: Apply.self)(disp, aSel, st)
        if ok { print("[monitor] Resolución del segundo monitor: \(w)x\(h)") }
        return ok
    }

    func destroy() {
        if display != nil { print("[monitor] Segundo monitor quitado") }
        display = nil; displayID = 0
    }
}

/// Una ventana de una app de la Mac, capturada sola (aunque esté tapada) y enviada a su propia ventana del Quest.
@available(macOS 13.0, *)
final class WindowStream: NSObject, SCStreamOutput {
    let id: UInt32
    let encoder: DeskEncoder
    private var stream: SCStream?
    private var lastWin: SCWindow?
    private var size = CGSize.zero
    private var targetFps: Int = 0
    private let queue = DispatchQueue(label: "ventana-captura", qos: .userInteractive)

    init(id: UInt32, send: @escaping (Data) -> Void) {
        self.id = id
        encoder = DeskEncoder(send: send, streamId: id, bitrate: 12_000_000)
    }

    private static func config(_ w: SCWindow, fps: Int) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        var scale = 2.0
        if let m = CGDisplayCopyDisplayMode(CGMainDisplayID()), m.width > 0 { scale = Double(m.pixelWidth) / Double(m.width) }
        var pw = Double(w.frame.width) * scale, ph = Double(w.frame.height) * scale
        // Capture native Retina window pixels (capped at 4096) and let DeskEncoder's VTPixelTransferSession average-scale to DESK_MAX_W
        let k = min(1.0, 4096.0 / max(pw, ph, 1))
        pw *= k; ph *= k
        cfg.width = max(64, Int(pw) & ~1)
        cfg.height = max(64, Int(ph) & ~1)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps > 0 ? fps : DESK_FPS))
        cfg.showsCursor = true
        cfg.queueDepth = 4
        if #available(macOS 14.0, *) { cfg.ignoreShadowsSingleWindow = true }
        return cfg
    }

    func setFps(_ fps: Int) {
        let clamped = max(10, min(60, fps))
        targetFps = clamped
        guard let s = stream, let w = lastWin else { return }
        s.updateConfiguration(Self.config(w, fps: clamped)) { _ in }
    }

    func start(_ w: SCWindow, fps: Int = 0) {
        lastWin = w
        size = w.frame.size
        if fps > 0 { targetFps = max(10, min(60, fps)) }
        let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: w), configuration: Self.config(w, fps: targetFps), delegate: nil)
        do { try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue) }
        catch { print("[ventanas] Error: \(error.localizedDescription)"); return }
        stream = s
        s.startCapture { e in if let e { print("[ventanas] No arrancó la captura de \(w.owningApplication?.applicationName ?? "?"): \(e.localizedDescription)") } }
    }

    /// Si la ventana cambió de tamaño en la Mac, la captura se adapta
    func update(_ w: SCWindow) {
        lastWin = w
        guard let s = stream, abs(w.frame.width - size.width) > 1 || abs(w.frame.height - size.height) > 1 else { return }
        size = w.frame.size
        s.updateConfiguration(Self.config(w, fps: targetFps)) { _ in }
    }

    func stop() { stream?.stopCapture(completionHandler: nil); stream = nil }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        encoder.encode(pb)
    }
}

/// 3D automático: una IA (Depth Anything V2, de Apple para Core ML) calcula la profundidad de cada imagen del escritorio
/// en el Neural Engine de la Mac; el Quest la usa para mostrar la TV con relieve (también sirve para juegos planos).
final class Depth3D {
    var enabled = false {                     // escritorio (TV)
        didSet { if enabled && !oldValue { kick(0) } }
    }
    private var windows = Set<UInt32>()       // ventanas con su propio 3D
    private var lastRunBy: [UInt32: UInt64] = [:]
    private var range: [UInt32: (Float, Float)] = [:]
    // Última imagen (ya achicada para la IA) de cada pantalla y ventana: al activar el 3D se usa enseguida,
    // sin esperar a que la ventana cambie (una ventana quieta no manda imágenes nuevas)
    private var cache: [UInt32: CVPixelBuffer] = [:]
    private var cacheAt: [UInt32: UInt64] = [:]

    /// Prende o apaga el 3D de una ventana
    func setWindow(_ sid: UInt32, _ on: Bool) {
        lock.lock()
        let was = windows.contains(sid)
        if on { windows.insert(sid) } else { windows.remove(sid); lastRunBy[sid] = nil; range[sid] = nil }
        lock.unlock()
        if on && !was { kick(sid) }
    }

    /// Calcula ya la profundidad de la última imagen guardada (si la IA está lista y libre)
    private func kick(_ sid: UInt32) {
        lock.lock()
        guard let m = model, let pb = cache[sid], !busy else { lock.unlock(); return }
        busy = true; lastRunBy[sid] = DispatchTime.now().uptimeNanoseconds
        let r = range[sid] ?? (0, 1)
        lock.unlock()
        q.async { [self] in
            defer { lock.lock(); busy = false; lock.unlock() }
            run(m, pb, sid: sid, range: r)
        }
    }
    func clearWindows() { lock.lock(); windows.removeAll(); lastRunBy.removeAll(); range = range.filter { $0.key == 0 }; lock.unlock() }
    private(set) var statusText = ""
    private let dataDir: String
    private let send: (Data) -> Void
    private let q = DispatchQueue(label: "profundidad-3d", qos: .userInitiated)
    private let lock = NSLock()
    private var model: MLModel?
    private var loading = false
    private var busy = false
    private var inName = "", outName = ""
    private var inW = 518, inH = 392
    private let ci = CIContext(options: [.cacheIntermediates: false])
    private var inPB: CVPixelBuffer?
    private static let files = ["Manifest.json", "Data/com.apple.CoreML/model.mlmodel", "Data/com.apple.CoreML/weights/weight.bin"]
    private static let base = "https://huggingface.co/apple/coreml-depth-anything-v2-small/resolve/main/DepthAnythingV2SmallF16.mlpackage/"

    init(dataDir: String, send: @escaping (Data) -> Void) {
        self.dataDir = dataDir; self.send = send
        // Si la IA ya se bajó alguna vez, cargarla desde el principio (así el 3D arranca al instante)
        let compiled = URL(fileURLWithPath: dataDir.isEmpty ? NSTemporaryDirectory() : dataDir)
            .appendingPathComponent("modelos/DepthAnythingV2SmallF16.mlmodelc")
        if FileManager.default.fileExists(atPath: compiled.path) { prepare() }
    }

    private func setStatus(_ s: String) { lock.lock(); statusText = s; lock.unlock() }

    /// Baja el modelo la primera vez (≈50 MB), lo prepara para esta Mac y lo carga
    func prepare() {
        lock.lock()
        if model != nil || loading { lock.unlock(); return }
        loading = true
        lock.unlock()
        q.async { [self] in
            defer { lock.lock(); loading = false; lock.unlock() }
            let dir = URL(fileURLWithPath: dataDir.isEmpty ? NSTemporaryDirectory() : dataDir).appendingPathComponent("modelos")
            let compiled = dir.appendingPathComponent("DepthAnythingV2SmallF16.mlmodelc")
            let pkg = dir.appendingPathComponent("DepthAnythingV2SmallF16.mlpackage")
            let fm = FileManager.default
            do {
                if !fm.fileExists(atPath: compiled.path) {
                    for f in Self.files {
                        let dst = pkg.appendingPathComponent(f)
                        if fm.fileExists(atPath: dst.path) { continue }
                        setStatus(tr("Bajando la IA de 3D (≈50 MB, solo la primera vez)…", "Downloading the 3D AI (≈50 MB, first time only)…"))
                        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                        let sem = DispatchSemaphore(value: 0)
                        var err: Error?
                        URLSession.shared.downloadTask(with: URL(string: Self.base + f)!) { tmp, resp, e in
                            if let tmp, (resp as? HTTPURLResponse)?.statusCode == 200 {
                                do { try fm.moveItem(at: tmp, to: dst) } catch { err = error }
                            } else { err = e ?? NSError(domain: "descarga", code: (resp as? HTTPURLResponse)?.statusCode ?? -1) }
                            sem.signal()
                        }.resume()
                        sem.wait()
                        if let err { throw err }
                    }
                    setStatus(tr("Preparando la IA de 3D para esta Mac…", "Preparing the 3D AI for this Mac…"))
                    let tmp = try MLModel.compileModel(at: pkg)
                    try? fm.removeItem(at: compiled)
                    try fm.moveItem(at: tmp, to: compiled)
                }
                let cfg = MLModelConfiguration()
                if #available(macOS 13.0, *) { cfg.computeUnits = .cpuAndNeuralEngine } else { cfg.computeUnits = .all }
                let m = try MLModel(contentsOf: compiled, configuration: cfg)
                inName = m.modelDescription.inputDescriptionsByName.first(where: { $0.value.type == .image })?.key
                    ?? m.modelDescription.inputDescriptionsByName.keys.first ?? "image"
                outName = m.modelDescription.outputDescriptionsByName.keys.first ?? "depth"
                if let c = m.modelDescription.inputDescriptionsByName[inName]?.imageConstraint { inW = c.pixelsWide; inH = c.pixelsHigh }
                // Una pasada de prueba: la primera predicción prepara el motor neuronal (si no, tarda en la primera de verdad)
                var warm: CVPixelBuffer?
                CVPixelBufferCreate(nil, inW, inH, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &warm)
                if let warm { _ = try? m.prediction(from: MLDictionaryFeatureProvider(dictionary: [inName: MLFeatureValue(pixelBuffer: warm)])) }
                lock.lock(); model = m; lock.unlock()
                setStatus("")
                print("[3D] IA de profundidad lista (\(inW)x\(inH))")
                // Lo que ya estaba pedido mientras cargaba
                lock.lock(); let pend = Array(windows) + (enabled ? [0] : []); lock.unlock()
                for sid in pend { kick(sid) }
            } catch {
                setStatus(tr("No se pudo preparar el 3D: ", "Couldn't prepare 3D: ") + error.localizedDescription)
                print("[3D] Error: \(error)")
            }
        }
    }

    /// Una imagen nueva del escritorio (sid 0) o de una ventana: calcular su profundidad
    /// (hasta 15 por segundo cada una; la IA hace una por vez) y mandarla al Quest
    func submit(_ pb: CVPixelBuffer, sid: UInt32 = 0) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        let on = sid == 0 ? enabled : windows.contains(sid)
        if !on {
            // Sin 3D: guardar de vez en cuando una copia chiquita, para arrancar al instante cuando se active
            let due = model != nil && now - (cacheAt[sid] ?? 0) > 500_000_000
            if due { cacheAt[sid] = now }
            lock.unlock()
            if due { q.async { [self] in if let small = smallCopy(pb) { lock.lock(); cache[sid] = small; lock.unlock() } } }
            return
        }
        guard let m = model, !busy, now - (lastRunBy[sid] ?? 0) > 66_000_000 else { lock.unlock(); return }
        busy = true; lastRunBy[sid] = now
        let r = range[sid] ?? (0, 1)
        lock.unlock()
        q.async { [self] in
            defer { lock.lock(); busy = false; lock.unlock() }
            guard let input = scaled(pb) else { return }
            run(m, input, sid: sid, range: r)
        }
    }

    /// Copia achicada (propia) de una imagen, al tamaño que pide la IA
    private func smallCopy(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
        var out: CVPixelBuffer?
        CVPixelBufferCreate(nil, inW, inH, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &out)
        guard let o = out else { return nil }
        let img = CIImage(cvPixelBuffer: pb)
        ci.render(img.transformed(by: CGAffineTransform(scaleX: CGFloat(inW) / img.extent.width, y: CGFloat(inH) / img.extent.height)), to: o)
        return o
    }

    /// Profundidad de una imagen ya achicada → al Quest
    private func run(_ m: MLModel, _ input: CVPixelBuffer, sid: UInt32, range r: (Float, Float)) {
        var (lo, hi) = r
        do {
            guard let out = try? m.prediction(from: MLDictionaryFeatureProvider(dictionary: [inName: MLFeatureValue(pixelBuffer: input)])),
                  let fv = out.featureValue(for: outName) else { return }
            var vals: [Float] = []
            var w = 0, h = 0
            if let a = fv.multiArrayValue {
                let sh = a.shape.map { $0.intValue }
                guard sh.count >= 2 else { return }
                h = sh[sh.count - 2]; w = sh[sh.count - 1]
                vals = (0..<(w * h)).map { a[$0].floatValue }
            } else if let ob = fv.imageBufferValue {
                (vals, w, h) = Self.read(ob)
            }
            guard w > 0, h > 0, vals.count == w * h else { return }
            // Normalizar (1 = cerca) con límites que cambian despacio para que no "respire"
            var mn = Float.greatestFiniteMagnitude, mx = -Float.greatestFiniteMagnitude
            for v in vals { mn = min(mn, v); mx = max(mx, v) }
            lo = lo + (mn - lo) * 0.3; hi = hi + (mx - hi) * 0.3
            lock.lock(); range[sid] = (lo, hi); lock.unlock()
            let span = max(hi - lo, 1e-4)
            // A la mitad de tamaño alcanza (el relieve es suave)
            let ow = w / 2, oh = h / 2
            var px = [UInt8](repeating: 0, count: ow * oh)
            for y in 0..<oh { for x in 0..<ow {
                let v = (vals[(y * 2) * w + x * 2] - lo) / span
                px[y * ow + x] = UInt8(max(0, min(255, v * 255)))
            } }
            let n = px.count
            let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: n + 64)
            defer { dst.deallocate() }
            let sz = px.withUnsafeBufferPointer { compression_encode_buffer(dst, n + 64, $0.baseAddress!, n, nil, COMPRESSION_ZLIB) }
            guard sz > 0 else { return }
            var p = Data([9, sid == 0 ? 0 : 1])
            if sid != 0 { var b = sid.bigEndian; p.append(Data(bytes: &b, count: 4)) }
            var bw = UInt16(ow).bigEndian, bh = UInt16(oh).bigEndian, raw = UInt32(n).bigEndian
            p.append(Data(bytes: &bw, count: 2)); p.append(Data(bytes: &bh, count: 2)); p.append(Data(bytes: &raw, count: 4))
            p.append(dst, count: sz)
            send(p)
        }
    }

    /// Achica la imagen del escritorio al tamaño que pide la IA
    private func scaled(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
        if inPB == nil {
            CVPixelBufferCreate(nil, inW, inH, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &inPB)
        }
        guard let out = inPB else { return nil }
        let img = CIImage(cvPixelBuffer: pb)
        let sx = CGFloat(inW) / img.extent.width, sy = CGFloat(inH) / img.extent.height
        ci.render(img.transformed(by: CGAffineTransform(scaleX: sx, y: sy)), to: out)
        return out
    }

    private static func half(_ b: UInt16) -> Float {
        let s: UInt32 = UInt32(b & 0x8000) << 16
        let e = Int((b >> 10) & 0x1f), m = UInt32(b & 0x3ff)
        if e == 0 { return (s != 0 ? -1 : 1) * Float(m) / 1024 / 16384 }
        if e == 31 { return 0 }
        return Float(bitPattern: s | UInt32(e - 15 + 127) << 23 | m << 13)
    }

    private static func read(_ pb: CVPixelBuffer) -> ([Float], Int, Int) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return ([], 0, 0) }
        var out = [Float](repeating: 0, count: w * h)
        switch CVPixelBufferGetPixelFormatType(pb) {
        case kCVPixelFormatType_OneComponent16Half:
            for y in 0..<h { let r = (base + y * row).assumingMemoryBound(to: UInt16.self); for x in 0..<w { out[y * w + x] = half(r[x]) } }
        case kCVPixelFormatType_OneComponent32Float:
            for y in 0..<h { let r = (base + y * row).assumingMemoryBound(to: Float.self); for x in 0..<w { out[y * w + x] = r[x] } }
        case kCVPixelFormatType_OneComponent8:
            for y in 0..<h { let r = (base + y * row).assumingMemoryBound(to: UInt8.self); for x in 0..<w { out[y * w + x] = Float(r[x]) } }
        default:
            return ([], 0, 0)
        }
        return (out, w, h)
    }
}

struct MacWindow { let id: UInt32; let app: String; let title: String; let pid: pid_t; let frame: CGRect }

final class Lobby {
    struct GameEntry { let id: String; let name: String; var vr = true; var dir = "" }   // vr: false = juego plano (se abre en una ventana)
    private let device: MTLDevice
    private let shared: Shared
    private let lock = NSLock()
    private var games: [GameEntry] = []
    /// Para la ventana del Modo Centinela (lista de juegos para abrir desde la Mac)
    func gameList() -> [GameEntry] { games }
    private var lastScan: UInt64 = 0
    private var status = ""
    private var launchingQ: (id: String, name: String, t: Int)?   // juego que se está abriendo desde el visor (para la pantalla de carga)
    private var lastGameActive = Date.distantPast
    private var busy = false
    private var hover = -1
    private var drawnKey = ""
    private let TW = 1024, TH = 1280
    private let ctx: CGContext
    private var listTex: [MTLTexture] = []
    private var listIdx = 0
    private var anchorSet = false
    private var aPos = SIMD3<Float>(0, 0, 0), aFwd = SIMD3<Float>(0, 0, -1), aRight = SIMD3<Float>(1, 0, 0)
    private var prevTrig: [Float] = [0, 0]
    private var prevB: [Bool] = [false, false]
    private var lasers: [(SIMD3<Float>, SIMD3<Float>, Float)] = []
    private var hands: [simd_float4x4] = []
    private var cursor: SIMD3<Float>?
    private var desktopOn = false
    /// Qué pantalla de la Mac se ve en la pantalla principal del Quest (0 = la principal de la Mac)
    private var deskDisplay: CGDirectDisplayID = 0
    /// Ventanas de pantalla que muestran otra pantalla (botón «Cambiar de monitor»): ventana → pantalla
    private var dispRemap: [UInt32: CGDirectDisplayID] = [:]
    private var capture: AnyObject?
    private var texCache: CVMetalTextureCache?
    private var deskTex: MTLTexture?
    private var deskCV: [CVMetalTexture] = []
    private var deskAspect: Float = 16.0 / 9.0
    private var mouseDown = false
    private var mouseBtn = 0
    private var lastMouse = CGPoint(x: -1, y: -1)
    private var axWarned = false
    private let scriptDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    private let dataDir = env["QVB_DATA"] ?? ""
    private let listW: Float = 0.8, listH: Float = 1.0
    private var listC = SIMD3<Float>(0, 1.4, -1.6)
    private var deskC = SIMD3<Float>(0.6, 1.4, -1.9)
    private let deskW: Float = 1.6

    // App nativa del Quest: los paneles viajan aparte (nítidos) en vez de dibujarse en el video
    var isNative: () -> Bool = { false }
    var sendNative: (Data) -> Void = { _ in }
    private var resend = true
    private var lastPanels = ""
    private var lastPanelsAt: UInt64 = 0
    private var hiddenSent = false
    private var nativeNow = false
    private var deskEncoder: DeskEncoder!
    private var depth3D: Depth3D!
    func requestResend() { lock.lock(); resend = true; lock.unlock() }

    // MARK: Ventana 2D del Quest (lista y escritorio en una ventana normal, sin modo inmersivo)
    var mode2D = false
    var uiInHeadset = false   // sala VR con el menú y las ventanas dibujados por el Quest
    private var last2D = ""
    private var last2DAt: UInt64 = 0
    private var tick2DAt: UInt64 = 0
    private var slowNetDispAt: UInt64 = 0
    private var cachedLinkLocal: [String] = []
    private var cachedMainDisplay: [String: Any] = [:]
    private let micDriverWatcher = VnodeWatcher(path: "/Library/Audio/Plug-Ins/HAL")
    private var cachedMicDriverInstalled = false
    private let hudToggleCache = WatchedFileCache<(val: Any, rev: Int)>(
        path: "hud-toggle.txt", initial: (NSNull(), 0)
    ) { txt, _ in
        guard let txt else { return (NSNull(), 0) }
        let parts = txt.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
        if parts.count >= 2, let rev = Int(parts[1]), rev > 0 { return (parts[0] == "1", rev) }
        return (NSNull(), 0)
    }
    private let frameGenToggleCache = WatchedFileCache<(val: Any, rev: Int)>(
        path: "framegen-toggle.txt", initial: (NSNull(), 0)
    ) { txt, _ in
        guard let txt else { return (NSNull(), 0) }
        let parts = txt.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
        if parts.count >= 2, let mode = Int(parts[0]), let rev = Int(parts[1]), rev > 0 {
            let clamped = max(0, min(3, mode))
            return (clamped == 3 ? 0 : clamped, rev)
        }
        return (NSNull(), 0)
    }
    private let cableOnlyCache = WatchedFileCache<(val: Any, rev: Int)>(
        path: "cable-only.txt", initial: (NSNull(), 0)
    ) { txt, _ in
        guard let txt else { return (NSNull(), 0) }
        let parts = txt.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
        if parts.count >= 2, let rev = Int(parts[1]), rev > 0 { return (parts[0] == "1", rev) }
        return (NSNull(), 0)
    }
    private let heightOverrideCache = WatchedFileCache<(val: Any, rev: Int)>(
        path: "height-override.txt", initial: (NSNull(), 0)
    ) { txt, _ in
        guard let txt else { return (NSNull(), 0) }
        let parts = txt.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
        if parts.count >= 2, let hm = Double(parts[0]), let rev = Int(parts[1]), rev > 0 {
            return (hm > 0.5 ? hm : 0.0, rev)
        }
        return (NSNull(), 0)
    }
    private let spaceDragCache = WatchedFileCache<(drag: Any, binding: Any, rev: Int, resetRev: Int)>(
        path: "space-drag.txt", initial: (NSNull(), NSNull(), 0, 0)
    ) { txt, _ in
        guard let txt else { return (NSNull(), NSNull(), 0, 0) }
        let parts = txt.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
        var sd: Any = NSNull(), sdb: Any = NSNull(), rev = 0, rrev = 0
        if parts.count >= 2, let mode = Int(parts[0]), let r = Int(parts[1]), r > 0 {
            sd = (0...2).contains(mode) ? mode : 0
            sdb = (0...4).contains(mode) ? mode : 0
            rev = r
        }
        if parts.count >= 3, let rr = Int(parts[2]), rr > 0 { rrev = rr }
        return (sd, sdb, rev, rrev)
    }
    private let streamTuningWatcher = VnodeWatcher(path: "stream-tuning.txt")
    private var cachedRemoteTransport: Any = NSNull()
    private var cachedRemoteAbr: Any = NSNull()
    private var cachedRemoteDisplayLock: Any = NSNull()
    private var cachedRemoteDeskSharpen: Any = NSNull()
    private var cachedRemoteTuningRev = 0
    private let updateRequestCache = WatchedFileCache<(ver: Any, url: Any, rev: Int, root: Bool)>(
        path: "update-request.txt", initial: (NSNull(), NSNull(), 0, false)
    ) { txt, _ in
        guard let txt else { return (NSNull(), NSNull(), 0, false) }
        let parts = txt.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
        if parts.count >= 3, let rev = Int(parts[2]), rev > 0, !parts[1].isEmpty {
            return (parts[0], parts[1], rev, parts.count >= 4 && parts[3] == "1")
        }
        return (NSNull(), NSNull(), 0, false)
    }
    private let tongueCalActiveCache = WatchedFileCache<Bool>(
        path: "tongue-cal-active.txt", initial: false
    ) { txt, _ in
        txt.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "1" } ?? false
    }
    private var inGame = false   // hay un juego VR abierto: el escritorio no se captura (ahorra Mac y Wi-Fi)
    // Para el indicador de rendimiento del Quest: qué juego está abierto y qué Mac es
    private var gameName = "", gameScanAt: UInt64 = 0
    private lazy var macModel: String = {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler"); p.arguments = ["SPHardwareDataType"]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "Mac" }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        for l in out.split(separator: "\n") where l.contains("Model Name:") { return l.components(separatedBy: ":").last?.trimmingCharacters(in: .whitespaces) ?? "Mac" }
        return "Mac"
    }()
    /// El chip («Apple M2 Pro»…): el Quest recomienda la calidad según esto
    private lazy var macChip: String = {
        var n = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &n, nil, 0)
        var b = [CChar](repeating: 0, count: max(1, n))
        sysctlbyname("machdep.cpu.brand_string", &b, &n, nil, 0)
        return String(cString: b)
    }()
    private func findGameName() -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/ps"); p.arguments = ["-axo", "command="]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        var name = ""
        for l in out.split(separator: "\n") {
            guard let r = l.range(of: "steamapps\\common\\") else { continue }
            let rest = l[r.upperBound...]
            if let e = rest.firstIndex(of: "\\") { name = String(rest[..<e]); break }
        }
        return name
    }
    func tick2D(gameActive: Bool) {
        // Per-panel capture rates belong to the game layout, not the desktop lobby.
        if inGame && !gameActive { winFpsOverrides.removeAll() }
        inGame = gameActive
        DeskEncoder.setGameActive(gameActive)
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        let forceResend = resend
        if forceResend { resend = false }
        lock.unlock()
        let interval: UInt64 = gameActive ? 1_000_000_000 : 200_000_000
        if !forceResend && !last2D.isEmpty && now - tick2DAt < interval { return }
        tick2DAt = now
        nativeNow = isNative() && !uiInHeadset
        // Con un juego abierto, lo que se revisa seguido (juegos instalados, ventanas, pantallas) se revisa mucho menos:
        // pedirle a macOS la lista de ventanas cada 2 s trababa un instante la imagen y el sonido del juego
        let slow: UInt64 = gameActive ? 6 : 1
        if now - lastScan > 5_000_000_000 * slow || games.isEmpty && now - lastScan > 1_000_000_000 { lastScan = now; scanGames() }
        if now - winScanAt > 2_000_000_000 * (gameActive ? 8 : 1) {
            winScanAt = now; scanWindows()
            // Los nombres de las pantallas se leen en el hilo principal (así lo pide macOS)
            DispatchQueue.main.async { let l = self.displayList(); self.queue.async { self.displays = l } }
        }
        lock.lock(); let st = status; let b = busy; lock.unlock()
        var err = ""
        if #available(macOS 13.0, *), desktopOn, let c = capture as? DesktopCapture, let f = c.failed { err = f }
        if gameActive && now - gameScanAt > (gameName.isEmpty ? 3_000_000_000 : 30_000_000_000) {   // (ps, aparte: no frena este hilo)
            gameScanAt = now
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self else { return }
                let n = self.findGameName()
                self.queue.async { self.gameName = n }
            }
        }
        if !gameActive { gameName = "" } else { lastGameActive = Date() }
        let hudEntry = hudToggleCache.get()
        let remoteHud = hudEntry.val, remoteHudRev = hudEntry.rev
        let fgEntry = frameGenToggleCache.get()
        let remoteFrameGen = fgEntry.val, remoteFrameGenRev = fgEntry.rev
        let cabEntry = cableOnlyCache.get()
        let remoteCableOnly = cabEntry.val, remoteCableOnlyRev = cabEntry.rev
        let hEntry = heightOverrideCache.get()
        let remoteHeight = hEntry.val, remoteHeightRev = hEntry.rev
        let sdEntry = spaceDragCache.get()
        let remoteSpaceDrag = sdEntry.drag, remoteSpaceDragBinding = sdEntry.binding
        let remoteSpaceDragRev = sdEntry.rev, remoteSpaceDragResetRev = sdEntry.resetRev
        if streamTuningWatcher.takeDirty() {
            var newTransport: Any = NSNull()
            var newAbr: Any = NSNull()
            var newDL: Any = NSNull()
            var newDeskSharpen: Any = NSNull()
            var newRev = 0
            if let tTxt = try? String(contentsOfFile: "stream-tuning.txt", encoding: .utf8) {
                let parts = tTxt.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
                if parts.count >= 5, let rev = Int(parts[4]), rev > 0 {
                    let tr = parts[0].lowercased()
                    if ["auto", "udp", "tcp"].contains(tr) {
                        newTransport = tr
                        if TRANSPORT_MODE != tr {
                            TRANSPORT_MODE = tr
                            shared.requestKey()
                        }
                    }
                    let abrOn = parts[1] != "0"
                    newAbr = abrOn
                    if ABR_ENABLED != abrOn { BitrateController.shared.setEnabled(abrOn, isCable: false) }
                    let dlOn = parts[2] != "0"
                    newDL = dlOn
                    DISPLAY_LOCK_ENABLED = dlOn
                    newDeskSharpen = parts[3] != "0"
                    newRev = rev
                    if parts.count >= 6 {
                        let huOn = parts[5] != "0"
                        if HEADSET_UPSCALE != huOn {
                            HEADSET_UPSCALE = huOn
                            print("[ajustes] Upscale en el visor (SGSR): \(huOn ? "activado" : "apagado")")
                        }
                    }
                }
            }
            cachedRemoteTransport = newTransport
            cachedRemoteAbr = newAbr
            cachedRemoteDisplayLock = newDL
            cachedRemoteDeskSharpen = newDeskSharpen
            cachedRemoteTuningRev = newRev
        }
        let remoteTransport = cachedRemoteTransport
        let remoteAbr = cachedRemoteAbr
        let remoteDisplayLock = cachedRemoteDisplayLock
        let remoteDeskSharpen = cachedRemoteDeskSharpen
        let remoteTuningRev = cachedRemoteTuningRev
        let remoteMic = MicOut.isEnabled
        if micDriverWatcher.takeDirty() {
            cachedMicDriverInstalled = FileManager.default.fileExists(atPath: "/Library/Audio/Plug-Ins/HAL/ObeliskVRMic.driver")
                || FileManager.default.fileExists(atPath: "/Library/Audio/Plug-Ins/HAL/VRminMic.driver")
        }
        let micDriverInstalled = cachedMicDriverInstalled
        let updEntry = updateRequestCache.get()
        let remoteUpdateVer = updEntry.ver, remoteUpdateUrl = updEntry.url
        let remoteUpdateRev = updEntry.rev, remoteUpdateRoot = updEntry.root
        let tongueCalActive = tongueCalActiveCache.get()
        VRRecorder.shared.pollConfigFile()
        OverlayConfig.shared.pollConfigFile()
        if now - slowNetDispAt >= 5_000_000_000 || cachedMainDisplay.isEmpty {
            slowNetDispAt = now
            cachedLinkLocal = linkLocalAddrs()
            cachedMainDisplay = mainDisplayInfo()
        }
        let macBat = MacSystemState.shared.battery()
        let macVol = MacSystemState.shared.volume()
        let obj: [String: Any] = ["type": "lobby2d", "obelisk": env["OBELISK_VR_HOST"] == "1",
                                  "tongueCal": tongueCalActive,
                                  "rec": VRRecorder.shared.statusDict(),
                                  "overlay": OverlayConfig.shared.statusDict(),
                                  "macBat": macBat.pct, "macChg": macBat.charging,
                                  "macVol": Int((macVol.vol * 100).rounded()), "macMuted": macVol.muted,
                                  "remoteHud": remoteHud, "remoteHudRev": remoteHudRev,
                                  "remoteFrameGen": remoteFrameGen, "remoteFrameGenRev": remoteFrameGenRev,
                                  "remoteCableOnly": remoteCableOnly, "remoteCableOnlyRev": remoteCableOnlyRev,
                                  "remoteHeight": remoteHeight, "remoteHeightRev": remoteHeightRev,
                                  "remoteSpaceDrag": remoteSpaceDrag, "remoteSpaceDragRev": remoteSpaceDragRev,
                                  "remoteSpaceDragBinding": remoteSpaceDragBinding,
                                  "remoteSpaceDragResetRev": remoteSpaceDragResetRev,
                                  "remoteTransport": remoteTransport, "remoteAbr": remoteAbr,
                                  "remoteDisplayLock": remoteDisplayLock, "remoteDeskSharpen": remoteDeskSharpen,
                                  "remoteTuningRev": remoteTuningRev,
                                  "remoteMic": remoteMic, "micDriver": micDriverInstalled,
                                  "remoteUpdateVer": remoteUpdateVer, "remoteUpdateUrl": remoteUpdateUrl,
                                  "remoteUpdateRev": remoteUpdateRev, "remoteUpdateRoot": remoteUpdateRoot,
                                  "launching": launchingInfo(gameActive) ?? NSNull(), "game": gameActive, "gameName": gameName, "macModel": macModel, "macChip": macChip, "busy": b, "status": st, "desk": desktopOn, "deskErr": err,
                                  "depth3d": depth3D.enabled, "depthStatus": depth3D.statusText,
                                  "cfg": ["eye": GEN_EYE, "eyeH": GEN_EYE_H, "fps": GEN_FPS, "mbps": GEN_MBPS, "audioMac": env["VR_AUDIO_MAC"] == "1", "fov": GEN_FOV,   // (los generales)
                                          "codec": env["VR_CODEC"] ?? "hevc", "run": "\(EYE == EYE_H ? "\(EYE)" : "\(EYE)×\(EYE_H)") · \(FPS) Hz · \(BITRATE / 1_000_000) Mbps",
                                          "audio": env["VR_AUDIO"] == "0" ? "mac" : env["VR_AUDIO_MAC"] == "1" ? "both" : "quest",
                                          "deskMaxW": DESK_MAX_W, "deskFps": DESK_FPS, "deskMbps": DESK_MBPS,
                                          "deskAudio": DESK_AUDIO == 1 ? "quest" : DESK_AUDIO == 2 ? "both" : "mac"] as [String: Any],
                                  "games": games.map { ["id": $0.id, "name": $0.name, "vr": $0.vr, "dir": $0.dir] as [String: Any] },
                                  "monitor": monitor.displayID != 0, "monitorErr": monErr, "displays": displays, "mainDisplay": cachedMainDisplay, "deskDisplay": Self.displayBit | (deskDisplay == 0 ? CGMainDisplayID() : deskDisplay), "monitorId": monitor.displayID != 0 ? Self.displayBit | monitor.displayID : 0,
                                  "typing": Typing.shared.active, "vigia": Vigia.shared.on, "ll": cachedLinkLocal, "perf": gameActive ? Perf.shared.snapshot() : [String: Any](), "adv": GameProfiles.shared.state(),
                                  "windows": macWins.map { ["id": $0.id, "app": $0.app, "title": $0.title,
                                                           "w": Int($0.frame.width), "h": Int($0.frame.height)] as [String: Any] }]
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: d, encoding: .utf8) else { return }
        if forceResend || s != last2D || now - last2DAt > 2_000_000_000 { last2D = s; last2DAt = now; sendText(s) }
    }
    // Ventanas de la Mac (una ventana del Quest por cada una)
    var queue: DispatchQueue = .main
    private var macWins: [MacWindow] = []
    private var scWins: [UInt32: AnyObject] = [:]
    private var winStreams: [UInt32: AnyObject] = [:]
    private var winScanAt: UInt64 = 0
    private var focusedWin: UInt32 = 0
    private var pendingWins: Set<UInt32> = []   // pedidas antes de tener la lista de ventanas
    private let monitor = VirtualMonitor()
    private var monCapture: AnyObject?
    private var monEncoder: DeskEncoder!
    private var monErr = ""
    private var monAspect = 1.6
    private var lastResize: [UInt32: (Int, Int)] = [:]
    // Otras pantallas de la Mac (monitor físico conectado): cada una en su ventana del Quest
    private static let displayBit: UInt32 = 0x4000_0000
    private var dispStreams: [UInt32: (AnyObject, DeskEncoder)] = [:]
    private var winFpsOverrides: [UInt32: Int] = [:]
    private static func isDisplay(_ sid: UInt32) -> Bool { sid & displayBit != 0 && sid != VirtualMonitor.streamId }
    private static func displayID(_ sid: UInt32) -> CGDirectDisplayID { sid & ~displayBit }

    private var displays: [[String: Any]] = []
    /// La pantalla principal de la Mac como una pantalla más (para abrirla durante un juego, cuando el escritorio está apagado)
    private func mainDisplayInfo() -> [String: Any] {
        let d = CGMainDisplayID(), b = CGDisplayBounds(d)
        let name = NSScreen.main?.localizedName ?? "Mac"
        return ["id": Self.displayBit | d, "name": name, "w": Int(b.width), "h": Int(b.height)]
    }

    private func displayList() -> [[String: Any]] {
        var cnt: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(16, &ids, &cnt) == .success else { return [] }
        var out: [[String: Any]] = []
        for d in ids.prefix(Int(cnt)) where d != CGMainDisplayID() && d != monitor.displayID {
            let b = CGDisplayBounds(d)
            let name = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == d })?.localizedName ?? "Monitor"
            out.append(["id": Self.displayBit | d, "name": name, "w": Int(b.width), "h": Int(b.height)])
        }
        return out
    }

    private func startDisplay(_ sid: UInt32) {
        guard #available(macOS 13.0, *) else { return }
        if let e = dispStreams[sid] {
            e.1.requestKey()
            if let pb = (e.0 as? DesktopCapture)?.frame { e.1.encode(pb) }
            return
        }
        let enc = DeskEncoder(send: { [weak self] d in self?.sendNative(d) }, streamId: sid, bitrate: 20_000_000)
        let c = DesktopCapture()
        c.displayID = dispRemap[sid] ?? Self.displayID(sid)
        if let fps = winFpsOverrides[sid] { c.setFps(fps) }
        c.onFrame = { pb in enc.encode(pb) }
        c.start()
        dispStreams[sid] = (c, enc)
        print("[monitor] Mostrando en el Quest la pantalla \(Self.displayID(sid))")
    }

    private func stopDisplay(_ sid: UInt32) {
        guard #available(macOS 13.0, *), let e = dispStreams[sid] else { return }
        (e.0 as? DesktopCapture)?.stop()
        dispStreams[sid] = nil
    }

    private func startMonitor() {
        guard #available(macOS 13.0, *) else { monErr = tr("Necesita macOS 13 o más nuevo", "Requires macOS 13 or newer"); return }
        if monitor.displayID != 0 {
            monEncoder.requestKey()
            if monCapture == nil { startMonCapture() }
            return
        }
        if let e = monitor.create(aspect: monAspect) { monErr = e; print("[monitor] \(e)"); return }
        monErr = ""
        if monEncoder == nil { monEncoder = DeskEncoder(send: { [weak self] d in self?.sendNative(d) }, streamId: VirtualMonitor.streamId, bitrate: 20_000_000) }
        startMonCapture()
    }

    private func startMonCapture() {
        guard #available(macOS 13.0, *) else { return }
        (monCapture as? DesktopCapture)?.stop()
        let c = DesktopCapture()
        c.displayID = monitor.displayID
        if let fps = winFpsOverrides[VirtualMonitor.streamId] { c.setFps(fps) }
        let enc = monEncoder!
        c.onFrame = { pb in enc.encode(pb) }
        c.start()
        monCapture = c
    }

    // Hiding a panel pauses capture. Removing the display would move its
    // windows back to the main screen, so only destroy it on explicit close.
    private func pauseMonCapture() {
        guard #available(macOS 13.0, *) else { return }
        (monCapture as? DesktopCapture)?.stop()
        monCapture = nil
    }

    func stopMonitor() {
        pauseMonCapture()
        winFpsOverrides[VirtualMonitor.streamId] = nil
        monitor.destroy()
    }

    /// La ventana del Quest cambió de tamaño: adaptar la ventana de la Mac (o el monitor) a esa forma
    private func resizeFor(_ sid: UInt32, qw: Int, qh: Int) {
        guard qw > 100, qh > 100, !Self.isDisplay(sid) else { return }
        if let l = lastResize[sid], l == (qw, qh) { return }
        lastResize[sid] = (qw, qh)
        let aspect = Double(qw) / Double(qh)
        if sid == VirtualMonitor.streamId {
            monAspect = aspect
            if monitor.displayID != 0, monitor.apply(aspect: aspect) {
                // La captura arranca de nuevo con la resolución nueva (después de que macOS la aplique)
                queue.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    guard let self, self.monitor.displayID != 0, self.monCapture != nil else { return }
                    self.startMonCapture()
                }
            }
            return
        }
        guard let mw = macWins.first(where: { $0.id == sid }), let fr = windowFrame(sid), let el = axWindow(mw, fr) else { return }
        // Tamaño en puntos de la Mac ≈ tamaño de la ventana del Quest, sin pasarse de la pantalla
        let vis = visibleFrameCG()
        var w = CGFloat(qw), h = CGFloat(qh)
        let k = min(1, vis.width / w, vis.height / h)
        w *= k; h *= k
        var size = CGSize(width: w.rounded(), height: h.rounded())
        var pos = CGPoint(x: min(max(fr.minX, vis.minX), vis.maxX - size.width), y: min(max(fr.minY, vis.minY), vis.maxY - size.height))
        if let pv = AXValueCreate(.cgPoint, &pos) { AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, pv) }
        if let sv = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, sv) }
        winScanAt = 0   // volver a leer las ventanas pronto
    }

    /// Zona útil de la pantalla principal (sin la barra de menú ni el Dock), en coordenadas de arriba hacia abajo
    private func visibleFrameCG() -> CGRect {
        DispatchQueue.main.sync {
            guard let scr = NSScreen.screens.first else { return CGDisplayBounds(CGMainDisplayID()) }
            let vf = scr.visibleFrame, full = scr.frame
            return CGRect(x: vf.minX, y: full.maxY - vf.maxY, width: vf.width, height: vf.height)
        }
    }
    private static let hiddenApps: Set<String> = ["local.questvrbridge.app", "com.apple.dock", "com.apple.WindowManager",
        "com.apple.controlcenter", "com.apple.notificationcenterui", "com.apple.Spotlight", "com.apple.systemuiserver"]

    private func scanWindows() {
        guard #available(macOS 13.0, *) else { return }
        guard CGPreflightScreenCaptureAccess() else { return }
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { [weak self] content, _ in
            guard let self, let content else { return }
            var list: [MacWindow] = []
            var map: [UInt32: AnyObject] = [:]
            for w in content.windows {
                guard w.windowLayer == 0, w.isOnScreen, w.frame.width >= 200, w.frame.height >= 120,
                      let app = w.owningApplication, !Self.hiddenApps.contains(app.bundleIdentifier),
                      !app.applicationName.isEmpty else { continue }
                list.append(MacWindow(id: w.windowID, app: app.applicationName, title: w.title ?? "", pid: app.processID, frame: w.frame))
                map[w.windowID] = w
            }
            list.sort { ($0.app, $0.id) < ($1.app, $1.id) }
            self.queue.async {
                self.macWins = list
                self.scWins = map
                for (id, st) in self.winStreams { if let w = map[id] as? SCWindow { (st as? WindowStream)?.update(w) } }
                let pend = self.pendingWins
                self.pendingWins = []
                for id in pend { self.startWindow(id) }
            }
        }
    }

    func requestWinKey(_ id: UInt32) {
        guard #available(macOS 13.0, *) else { return }
        if id == VirtualMonitor.streamId {
            monEncoder?.requestKey()
            if let pb = (monCapture as? DesktopCapture)?.frame { monEncoder?.encode(pb) }
            return
        }
        if Self.isDisplay(id), let e = dispStreams[id] {
            e.1.requestKey()
            if let pb = (e.0 as? DesktopCapture)?.frame { e.1.encode(pb) }
            return
        }
        (winStreams[id] as? WindowStream)?.encoder.requestKey()
    }

    func stopWindows() {
        guard #available(macOS 13.0, *) else { return }
        pendingWins.removeAll()
        for sid in Array(dispStreams.keys) { stopDisplay(sid) }
        for (_, st) in winStreams { (st as? WindowStream)?.stop() }
        winStreams = [:]
        depth3D?.clearWindows()
    }

    /// Posición actual de la ventana en la pantalla de la Mac (puede haberse movido)
    private func windowFrame(_ id: UInt32) -> CGRect? {
        if let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id)) as? [[String: Any]],
           let b = info.first?[kCGWindowBounds as String] as? [String: Any],
           let r = CGRect(dictionaryRepresentation: b as CFDictionary) { return r }
        return macWins.first(where: { $0.id == id })?.frame
    }

    /// Trae la ventana al frente en la Mac (para que el clic y el teclado vayan a ella)
    private func focusWindow(_ w: MacWindow, _ frame: CGRect) {
        let appEl = AXUIElementCreateApplication(w.pid)
        AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        NSRunningApplication(processIdentifier: w.pid)?.activate(options: [])
        if let el = axWindow(w, frame) {
            AXUIElementPerformAction(el, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(el, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
    }

    /// La misma ventana vista por Accesibilidad (para traerla al frente o cambiarle el tamaño)
    private func axWindow(_ w: MacWindow, _ frame: CGRect) -> AXUIElement? {
        let appEl = AXUIElementCreateApplication(w.pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &value) == .success,
              let wins = value as? [AXUIElement] else { return nil }
        var best: AXUIElement?
        for el in wins {
            var pv: CFTypeRef?, sv: CFTypeRef?
            var pos = CGPoint.zero, size = CGSize.zero
            if AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pv) == .success, let pv { AXValueGetValue(pv as! AXValue, .cgPoint, &pos) }
            if AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sv) == .success, let sv { AXValueGetValue(sv as! AXValue, .cgSize, &size) }
            if abs(pos.x - frame.minX) < 4 && abs(pos.y - frame.minY) < 4 && abs(size.width - frame.width) < 4 { best = el; break }
            var tv: CFTypeRef?
            if best == nil, AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &tv) == .success, (tv as? String) == w.title, !w.title.isEmpty { best = el }
        }
        return best
    }

    private func startWindow(_ sid: UInt32) {
        guard #available(macOS 13.0, *), winStreams[sid] == nil, let w = scWins[sid] as? SCWindow else { return }
        let st = WindowStream(id: sid, send: { [weak self] d in self?.sendNative(d) })
        winStreams[sid] = st
        st.start(w, fps: winFpsOverrides[sid] ?? 0)
        print("[ventanas] Mostrando en el Quest: \(w.owningApplication?.applicationName ?? "?") — \(w.title ?? "")")
    }

    func handle2D(_ m: InMsg) {
        switch m.type {
        case "deskdisp":
            // Botón «Cambiar de monitor» de la pantalla principal: otra pantalla de la Mac (o el monitor virtual)
            let raw = (m.id ?? 0) & ~Self.displayBit
            deskDisplay = (raw == 0 || raw == CGMainDisplayID()) ? 0 : raw
            if desktopOn { toggleDesktop(); toggleDesktop() }
            print("[escritorio] Pantalla principal del Quest: pantalla \(deskDisplay == 0 ? CGMainDisplayID() : deskDisplay)")
            last2D = ""
        case "dispswap":
            // Lo mismo en una ventana de pantalla (por ejemplo, la pantalla principal dentro de un juego)
            if let sid = m.id, Self.isDisplay(sid) {
                let raw = (m.to ?? sid) & ~Self.displayBit
                if raw == 0 || raw == Self.displayID(sid) { dispRemap[sid] = nil } else { dispRemap[sid] = raw }
                if dispStreams[sid] != nil { stopDisplay(sid); startDisplay(sid) }
                print("[monitor] Ventana \(sid): ahora muestra la pantalla \(dispRemap[sid] ?? Self.displayID(sid))")
            }
        case "deskcfg":
            // Escritorio y ventanas: resolución máxima, cuadros por segundo y calidad
            let mw = min(max(m.maxw ?? DESK_MAX_W, 960), 3840), f = min(max(m.fps ?? DESK_FPS, 15), 60), mb = min(max(m.mbps ?? DESK_MBPS, 4), 80)
            let restart = mw != DESK_MAX_W || f != DESK_FPS
            DESK_MAX_W = mw; DESK_FPS = f; DESK_MBPS = mb
            deskEncoder.setBitrate(mb * 1_000_000)
            for (_, e) in dispStreams { e.1.setBitrate(mb * 1_000_000) }
            monEncoder?.setBitrate(mb * 1_000_000)
            if restart && desktopOn { toggleDesktop(); toggleDesktop() }   // la captura arranca de nuevo con lo elegido
            print("[escritorio] Ajustes: hasta \(mw) px · \(f) cuadros/s · \(mb) Mbps")
            if let a = m.audio {
                let da = a == "quest" ? 1 : a == "both" ? 2 : 0
                DESK_AUDIO = da
                OverlayConfig.shared.applyFromQuest(enabled: nil, watchHand: nil, shortcut: nil, opacity: nil, curve: nil, deskAudio: da)
            }
            last2D = ""
        case "settings":
            // Juegos VR: se aplican reiniciando el servidor, eso lo hace la app de la Mac
            var o: [String: Any] = ["qvb": "settings"]
            if let v = m.eye { o["eye"] = v }
            if let v = m.eyeH { o["eyeH"] = v }
            if let v = m.fps { o["fps"] = v }
            if let v = m.mbps { o["mbps"] = v }
            if let v = m.audioMac { o["audioMac"] = v }
            if let v = m.audio { o["audio"] = v }
            if let v = m.fov { o["fov"] = v }
            if let v = m.codec { o["codec"] = v }
            if let d = try? JSONSerialization.data(withJSONObject: o) {
                let s = socket(AF_INET, SOCK_DGRAM, 0)
                var a = sockaddr_in()
                a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
                a.sin_port = UInt16(9102).bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
                _ = d.withUnsafeBytes { b in withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(s, b.baseAddress, d.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } }
                close(s)
                print("[ajustes] Juegos VR: \(o) (la app de la Mac reinicia el servidor)")
            }
        case "depth3d":
            if m.on == true { depth3D.prepare() }
            if let sid = m.id, sid != 0 {
                // 3D de una sola ventana (o pantalla)
                depth3D.setWindow(sid, m.on == true)
                print("[3D] Ventana \(sid) en 3D: \(m.on == true ? "activado" : "desactivado")")
            } else {
                depth3D.enabled = m.on == true
                print(m.on == true ? "[3D] Escritorio en 3D: activado" : "[3D] Escritorio en 3D: desactivado")
            }
            last2D = ""
        case "monitor":
            if m.on == true { startMonitor() } else { stopMonitor() }
            last2D = ""
        case "wsize":
            if let sid = m.id, let w = m.w, let h = m.h { resizeFor(sid, qw: w, qh: h) }
        case "win":
            guard #available(macOS 13.0, *), let sid = m.id else { return }
            if sid == VirtualMonitor.streamId {
                if m.on == true { startMonitor() } else { pauseMonCapture() }
                return
            }
            if Self.isDisplay(sid) { if m.on == true { startDisplay(sid) } else { stopDisplay(sid) }; return }
            if m.on == true {
                if let st = winStreams[sid] as? WindowStream { st.encoder.requestKey(); return }
                if scWins[sid] == nil { pendingWins.insert(sid); winScanAt = DispatchTime.now().uptimeNanoseconds; scanWindows(); return }
                startWindow(sid)
            } else {
                pendingWins.remove(sid)
                (winStreams[sid] as? WindowStream)?.stop()
                winStreams[sid] = nil
                depth3D.setWindow(sid, false)
            }
        case "wmouse":
            let btn = m.btn ?? 0
            let sx = m.scrollX ?? 0
            if m.id == VirtualMonitor.streamId, let u = m.u, let v = m.v, monitor.displayID != 0 {
                focusedWin = 0
                let b = CGDisplayBounds(monitor.displayID)
                postMouse(CGPoint(x: b.minX + CGFloat(min(max(u, 0), 1)) * b.width, y: b.minY + CGFloat(min(max(v, 0), 1)) * b.height),
                          down: m.down, btn: btn, scroll: m.scroll ?? 0, scrollX: sx)
                return
            }
            if let sid = m.id, Self.isDisplay(sid), let u = m.u, let v = m.v {
                focusedWin = 0
                let b = CGDisplayBounds(dispRemap[sid] ?? Self.displayID(sid))
                postMouse(CGPoint(x: b.minX + CGFloat(min(max(u, 0), 1)) * b.width, y: b.minY + CGFloat(min(max(v, 0), 1)) * b.height),
                          down: m.down, btn: btn, scroll: m.scroll ?? 0, scrollX: sx)
                return
            }
            guard let sid = m.id, let u = m.u, let v = m.v, let mw = macWins.first(where: { $0.id == sid }),
                  let fr = windowFrame(sid) else { return }
            if focusedWin != sid || m.down == true { focusedWin = sid; focusWindow(mw, fr) }
            let p = CGPoint(x: fr.minX + CGFloat(min(max(u, 0), 1)) * fr.width, y: fr.minY + CGFloat(min(max(v, 0), 1)) * fr.height)
            postMouse(p, down: m.down, btn: btn, scroll: m.scroll ?? 0, scrollX: sx)
        case "winfps":
            guard #available(macOS 13.0, *), let sid = m.id, let rawFps = m.fps else { return }
            let fps = max(10, min(60, rawFps))
            winFpsOverrides[sid] = fps
            if sid == VirtualMonitor.streamId {
                (monCapture as? DesktopCapture)?.setFps(fps)
            } else if Self.isDisplay(sid) {
                (dispStreams[sid]?.0 as? DesktopCapture)?.setFps(fps)
            } else {
                (winStreams[sid] as? WindowStream)?.setFps(fps)
            }
        case "xstest":
            sendXSToast(title: "Test notification", content: "This is where your in-game notifications appear.", app: "Obelisk FX", timeout: 4.0, opacity: 0.96)
        case "scanwins":
            winScanAt = DispatchTime.now().uptimeNanoseconds
            scanWindows()
            DispatchQueue.main.async {
                let l = self.displayList()
                self.queue.async { self.displays = l; self.last2D = "" }
            }
        case "launch":
            if let id = m.game, let g = games.first(where: { $0.id == id }) { launch(g) }
        case "report":     // «Algo anda mal» en el Quest: VRmin Host junta los registros
            print("[reporte] pedido desde el visor")
        case "quitgame":   // desde el menú del juego en el Quest: cerrar solo el juego
            print("[sala] Cerrando el juego desde el visor")
            if env["OBELISK_VR_HOST"] == "1" {
                toHost(["qvb": "obelisk_quit"])
            } else {
                DispatchQueue.global(qos: .userInitiated).async { [self] in _ = runScript("cerrar_juego.sh", []) }
            }
        case "desk":
            if let on = m.on, on != desktopOn { toggleDesktop() }
            if m.on == true { deskEncoder.requestKey() }
            last2D = ""
        case "mouse":
            focusedWin = 0
            if let u = m.u, let v = m.v { mouse(min(max(u, 0), 1), min(max(v, 0), 1), down: m.down, btn: m.btn ?? 0, scroll: m.scroll ?? 0, scrollX: m.scrollX ?? 0) }
        default: break
        }
    }
    func requestDeskKey() { deskEncoder.requestKey() }
    /// Cuando hay un juego abierto, la app del Quest esconde los paneles
    func setHidden() {
        if hiddenSent { return }
        hiddenSent = true
        if isNative() { sendText("{\"type\":\"panels\",\"lobby\":false}") }
    }
    private func sendText(_ t: String) { var d = Data([3]); d.append(Data(t.utf8)); sendNative(d) }

    func sendXSToast(title: String, content: String, app: String = "Obelisk FX", timeout: Double = 3.5, opacity: Double = 0.95) {
        guard isNative(), OverlayConfig.shared.notificationsEnabled else { return }
        let payload: [String: Any] = [
            "type": "xstoast",
            "title": String(title.prefix(120)),
            "content": String(content.prefix(260)),
            "app": String(app.prefix(48)),
            "timeout": max(1.5, min(12.0, timeout)),
            "opacity": max(0.35, min(1.0, opacity))
        ]
        if let d = try? JSONSerialization.data(withJSONObject: payload),
           let s = String(data: d, encoding: .utf8) {
            sendText(s)
        }
    }

    private func startXSOverlayNotificationListener() {
        let port = UInt16(env["VR_XSOVERLAY_PORT"] ?? "") ?? 42069
        Thread.detachNewThread { [weak self] in
            let s = socket(AF_INET, SOCK_DGRAM, 0)
            guard s >= 0 else { return }
            defer { close(s) }
            var one: Int32 = 1
            setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else {
                print("[xsoverlay] Could not bind UDP 127.0.0.1:\(port) (errno=\(errno))")
                return
            }
            print("[xsoverlay] Notification API listening on UDP 127.0.0.1:\(port) (VRCX / XSOverlay compatible)")
            var buf = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = recv(s, &buf, buf.count, 0)
                if n <= 0 { usleep(50_000); continue }
                let data = Data(buf.prefix(n))
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                let msgType = (obj["messageType"] as? Int) ?? 1
                guard msgType == 1 else { continue } // 1 = Notification Popup
                func stripTags(_ raw: String) -> String {
                    raw.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                let rawTitle = stripTags((obj["title"] as? String) ?? "")
                let rawContent = stripTags((obj["content"] as? String) ?? "")
                guard !rawTitle.isEmpty || !rawContent.isEmpty else { continue }
                let app = stripTags((obj["sourceApp"] as? String) ?? "Notification")
                let timeout = (obj["timeout"] as? Double) ?? Double((obj["timeout"] as? Int) ?? 4)
                let opacity = (obj["opacity"] as? Double) ?? 0.95
                self?.sendXSToast(
                    title: rawTitle.isEmpty ? app : rawTitle,
                    content: rawContent,
                    app: app.isEmpty ? "Notification" : app,
                    timeout: timeout > 0 ? timeout : 3.5,
                    opacity: opacity > 0 ? opacity : 0.95
                )
            }
        }
    }

    init(device: MTLDevice, shared: Shared) {
        self.device = device
        self.shared = shared
        ctx = CGContext(data: nil, width: TW, height: TH, bitsPerComponent: 8, bytesPerRow: TW * 4,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: TW, height: TH, mipmapped: false)
        td.usage = .shaderRead
        for _ in 0..<2 { listTex.append(device.makeTexture(descriptor: td)!) }
        CVMetalTextureCacheCreate(nil, nil, device, nil, &texCache)
        deskEncoder = DeskEncoder(send: { [weak self] d in self?.sendNative(d) }, bitrate: DESK_MBPS * 1_000_000)
        depth3D = Depth3D(dataDir: dataDir, send: { [weak self] d in self?.sendNative(d) })
        DeskEncoder.depthHook = { [weak self] pb, sid in self?.depth3D.submit(pb, sid: sid) }
        startXSOverlayNotificationListener()
    }

    // MARK: Juegos
    /// Las bibliotecas de Steam: la de VRmin y las que se sumaron al instalar (otro disco, por ejemplo), como
    /// steamLibraries en VRmin Host: los juegos instalados ahí también van a la lista del Quest
    private func steamLibraries() -> [URL] {
        let prefix = URL(fileURLWithPath: dataDir).appendingPathComponent("prefijo")
        let main = prefix.appendingPathComponent("drive_c/Program Files (x86)/Steam/steamapps")
        var out = [main]
        guard let s = try? String(contentsOf: main.appendingPathComponent("libraryfolders.vdf"), encoding: .utf8),
              let re = try? NSRegularExpression(pattern: #""path"\s+"([^"]+)""#) else { return out }
        for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let r = Range(m.range(at: 1), in: s) else { continue }
            let win = s[r].replacingOccurrences(of: "\\\\", with: "\\")
            guard win.count >= 2, Array(win)[1] == ":" else { continue }
            let root = prefix.appendingPathComponent("dosdevices/\(win.prefix(1).lowercased()):").resolvingSymlinksInPath()
            let sa = win.dropFirst(2).split(separator: "\\").reduce(root) { $0.appendingPathComponent(String($1)) }
                .appendingPathComponent("steamapps")
            if FileManager.default.fileExists(atPath: sa.path),
               !out.contains(where: { $0.resolvingSymlinksInPath().path.lowercased() == sa.resolvingSymlinksInPath().path.lowercased() }) {
                out.append(sa)
            }
        }
        return out
    }

    private func scanGames() {
        guard !dataDir.isEmpty else { return }
        if env["OBELISK_VR_HOST"] == "1" {
            let catalogURL = URL(fileURLWithPath: dataDir).appendingPathComponent("obelisk-games.json")
            if let data = try? Data(contentsOf: catalogURL),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                var out: [GameEntry] = []
                for item in arr {
                    guard let id = item["id"] as? String, let name = item["name"] as? String else { continue }
                    let vr = (item["vr"] as? Bool) ?? false
                    let dir = (item["dir"] as? String) ?? ""
                    out.append(GameEntry(id: id, name: name, vr: vr, dir: dir))
                }
                games = out
                return
            }
        }
        guard let re = try? NSRegularExpression(pattern: "^\\s*\"(\\w+)\"\\s+\"([^\"]*)\"", options: [.anchorsMatchLines]) else { return }
        let main = URL(fileURLWithPath: dataDir).appendingPathComponent("prefijo/drive_c/Program Files (x86)/Steam/steamapps")
        var out: [GameEntry] = []
        for lib in steamLibraries() {
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: lib.path) else { continue }
            for f in files where f.hasPrefix("appmanifest_") && f.hasSuffix(".acf") {
                guard let txt = try? String(contentsOf: lib.appendingPathComponent(f), encoding: .utf8) else { continue }
                var d: [String: String] = [:]
                for m in re.matches(in: txt, range: NSRange(txt.startIndex..., in: txt)) {
                    guard let k = Range(m.range(at: 1), in: txt), let v = Range(m.range(at: 2), in: txt) else { continue }
                    if d[String(txt[k])] == nil { d[String(txt[k])] = String(txt[v]) }
                }
                guard let id = d["appid"], let dir = d["installdir"], !LOBBY_NOT_GAMES.contains(id), d["LastOwner"] != "0",   // (ver scanLibrary en VRmin Host)
                      FileManager.default.fileExists(atPath: lib.appendingPathComponent("common/\(dir)").path) else { continue }
                // VR o plano: lo decide VRmin Host (vrjuegos.py, con la tienda de Steam) y queda en perfiles/detectado
                var vr = true
                if let dd = try? Data(contentsOf: URL(fileURLWithPath: dataDir + "/perfiles/detectado/\(id).json")),
                   let o = try? JSONSerialization.jsonObject(with: dd) as? [String: Any] {
                    vr = (o["vr"] as? Bool) ?? !((o["apis"] as? [Any]) ?? [1]).isEmpty
                }
                if !out.contains(where: { $0.id == id }) { out.append(GameEntry(id: id, name: d["name"] ?? dir, vr: vr, dir: dir)) }
            }
        }
        out.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        // SteamVR primero: abierto solo es como ponerse un Valve Index (su sala y su menú, con la biblioteca de Steam)
        if FileManager.default.fileExists(atPath: main.appendingPathComponent("common/SteamVR/bin/win64/vrstartup.exe").path) {
            out.insert(GameEntry(id: STEAMVR_APPID, name: "SteamVR", vr: true, dir: ""), at: 0)
        }
        games = out
    }

    private func setStatus(_ s: String) { lock.lock(); status = s; lock.unlock() }

    private func steamRunning() -> Bool {
        processRunningMatching("c:\\program files (x86)\\steam\\steam.exe", caseInsensitive: true)
    }

    private func runScript(_ name: String, _ args: [String]) -> Bool {
        let path = scriptDir.appendingPathComponent(name).path
        guard FileManager.default.fileExists(atPath: path) else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [path] + args
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// Qué juego se está abriendo (pantalla de carga del visor): el abierto desde el visor, o el que abrió jugar.sh
    /// (desde VRmin Host) hace menos de 90 s y todavía no arrancó
    private func launchingInfo(_ gameActive: Bool) -> [String: Any]? {
        lock.lock()
        if gameActive || (launchingQ.map { Int(Date().timeIntervalSince1970) - $0.t > 240 } ?? false) { launchingQ = nil }
        let q = launchingQ
        lock.unlock()
        if gameActive { return nil }
        // (lanzando.txt lo escribe jugar.sh: el juego, cuándo y con qué runtime)
        let path = dataDir + "/lanzando.txt"
        var f: [String] = []
        if !dataDir.isEmpty, let m = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(m) < 90, m > lastGameActive, let txt = try? String(contentsOfFile: path, encoding: .utf8) {
            f = txt.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
        }
        if let q { return ["id": q.id, "name": q.name, "t": q.t, "runtime": f.count >= 4 && f[0] == q.id ? f[3] : ""] }
        guard f.count >= 3 else { return nil }
        return ["id": f[0], "name": f[1], "t": Int(f[2]) ?? 0, "runtime": f.count >= 4 ? f[3] : ""]
    }

    private func launch(_ g: GameEntry) {
        lock.lock()
        if busy { lock.unlock(); return }
        busy = true; status = tr("Preparando \(g.name)…", "Preparing \(g.name)…")
        launchingQ = (g.id, g.name, Int(Date().timeIntervalSince1970))
        lock.unlock()
        print("[sala] Abriendo \(g.name) desde el visor")
        if env["OBELISK_VR_HOST"] == "1" {
            let q = GameProfiles.shared.quality(for: g.dir)
            if g.vr && q.differs {
                setStatus(tr("Cambiando la calidad para \(g.name)… (se corta unos segundos)", "Switching quality for \(g.name)… (a few seconds' cut)"))
                toHost(["qvb": "playgame", "id": g.id, "name": g.name, "eye": q.eye, "eyeH": q.eyeH, "fps": q.fps, "mbps": q.mbps, "fov": q.fov])
                lock.lock(); busy = false; lock.unlock()
                return
            }
            toHost(["qvb": "obelisk_launch", "id": g.id, "name": g.name, "dir": g.dir])
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                sleep(8)
                lock.lock(); busy = false; launchingQ = nil; if status.hasPrefix("Abriendo") || status.hasPrefix("Preparando") || status.hasPrefix("Opening") { status = "" }; lock.unlock()
            }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            if !steamRunning() {
                setStatus(tr("Abriendo Steam (≈1 minuto)…", "Opening Steam (≈1 minute)…"))
                if !runScript("abrir_steam.sh", []) && !steamRunning() {
                    setStatus(tr("No pude abrir Steam (usá la app de la Mac)", "Couldn't open Steam (use the Mac app)"))
                }
                var waited = 0
                while !steamRunning() && waited < 150 { sleep(2); waited += 2 }
                if steamRunning() { setStatus(tr("Steam abierto, esperando que termine de cargar…", "Steam is open, waiting for it to finish loading…")); sleep(25) }
            }
            if g.id == STEAMVR_APPID {   // SteamVR solo: queda abierto, y los juegos se abren desde su menú
                setStatus(tr("Abriendo SteamVR…", "Opening SteamVR…"))
                if !runScript("abrir_steamvr.sh", []) {
                    setStatus(tr("No se pudo abrir SteamVR. Mirá el registro en la Mac.", "Couldn't open SteamVR. Check the log on the Mac."))
                }
                sleep(10)
                lock.lock(); busy = false; launchingQ = nil; if status.hasPrefix("Abriendo") || status.hasPrefix("Opening") { status = "" }; lock.unlock()
                return
            }
            setStatus(g.vr ? tr("Abriendo \(g.name)… (si Steam pregunta, elegí VR en la Mac)", "Opening \(g.name)… (if Steam asks, choose VR on the Mac)")
                           : tr("Abriendo \(g.name)… aparece como una ventana de la Mac", "Opening \(g.name)… it shows up as a Mac window"))
            // Si el juego tiene otra calidad que la que corre, la app de la Mac reinicia el servidor con esa y lo abre ella
            let q = GameProfiles.shared.quality(for: g.dir)
            if g.vr && q.differs {
                setStatus(tr("Cambiando la calidad para \(g.name)… (se corta unos segundos)", "Switching quality for \(g.name)… (a few seconds' cut)"))
                toHost(["qvb": "playgame", "id": g.id, "name": g.name, "eye": q.eye, "eyeH": q.eyeH, "fps": q.fps, "mbps": q.mbps, "fov": q.fov])
                lock.lock(); busy = false; lock.unlock()   // (launchingQ sigue: la app de la Mac lo abre)
                print("[sala] \(g.name) usa otra calidad (\(q.eye) · \(q.fps) Hz · \(q.mbps) Mbps): la app de la Mac reinicia y lo abre")
                return
            }
            if !runScript("jugar.sh", [g.id]) {   // el runtime y los argumentos de cada juego los decide jugar.sh
                setStatus(tr("No se pudo abrir \(g.name). Mirá el registro en la Mac.", "Couldn't open \(g.name). Check the log on the Mac."))
            }
            sleep(40)
            lock.lock(); busy = false; launchingQ = nil; if status.hasPrefix("Abriendo") || status.hasPrefix("Preparando") { status = "" }; lock.unlock()
        }
    }

    private func toggleDesktop() {
        desktopOn.toggle()
        if #available(macOS 13.0, *) {
            if desktopOn {
                let c = DesktopCapture()
                if deskDisplay != 0 { c.displayID = deskDisplay }
                c.onFrame = { [weak self] pb in
                    guard let self, self.isNative(), self.mode2D || ((self.uiInHeadset || (self.nativeNow && !self.hiddenSent)) && !self.inGame) else { return }
                    self.deskEncoder.encode(pb)
                    self.depth3D.submit(pb)
                }
                c.start(); capture = c
            } else {
                (capture as? DesktopCapture)?.stop(); capture = nil; deskTex = nil; deskCV = []
            }
        }
    }

    // MARK: Por cuadro
    private func vec(_ a: [Float], _ i: Int) -> SIMD3<Float> { SIMD3<Float>(a[i], a[i + 1], a[i + 2]) }
    private func quat(_ a: [Float], _ i: Int) -> simd_quatf { simd_quatf(ix: a[i], iy: a[i + 1], iz: a[i + 2], r: a[i + 3]) }

    private func hit(_ o: SIMD3<Float>, _ d: SIMD3<Float>, _ c: SIMD3<Float>, _ w: Float, _ h: Float) -> (Float, Float, Float)? {
        let n = -aFwd
        let den = simd_dot(d, n)
        if abs(den) < 1e-4 { return nil }
        let t = simd_dot(c - o, n) / den
        if t <= 0 { return nil }
        let p = o + d * t
        let lx = simd_dot(p - c, aRight), ly = p.y - c.y
        if abs(lx) > w / 2 || abs(ly) > h / 2 { return nil }
        return (t, lx / w + 0.5, 0.5 - ly / h)
    }

    private func rowAt(_ v: Float) -> Int {
        let py = Int(v * Float(TH))
        let i = (py - 170) / 92
        if py < 170 || i < 0 || i > min(games.count, 9) + (nativeNow ? 1 : 0) { return -1 }
        return (py - 170) % 92 < 84 ? i : -1
    }

    func update(pose: Pose) {
        // Sala VR nueva: el menú y las ventanas los dibuja la app del Quest; acá solo queda la habitación
        if uiInHeadset { nativeNow = false; lasers = []; hands = []; cursor = nil; hover = -1; return }
        nativeNow = isNative()
        if hiddenSent { lastPanels = ""; deskEncoder.requestKey() }   // volvió la sala: mostrar los paneles ya
        hiddenSent = false
        let now = DispatchTime.now().uptimeNanoseconds
        if now - lastScan > 5_000_000_000 { lastScan = now; scanGames() }
        guard pose.eyes.count >= 2 else { return }
        let headM = pose.eyes[0].view.inverse
        let head = SIMD3<Float>(headM.columns.3.x, headM.columns.3.y, headM.columns.3.z)
        var f = -SIMD3<Float>(headM.columns.2.x, 0, headM.columns.2.z)
        if simd_length(f) < 1e-3 { f = SIMD3<Float>(0, 0, -1) }
        f = simd_normalize(f)
        let xr = shared.xr
        let hasHands = xr.count >= 23 + 54
        // Re-centrar con B o Y
        var recenter = !anchorSet
        if hasHands {
            for h in 0..<2 {
                let b = xr[23 + 27 * h + 21] > 0.5
                if b && !prevB[h] { recenter = true }
                prevB[h] = b
            }
        }
        if recenter {
            anchorSet = true
            aPos = SIMD3<Float>(head.x, 0, head.z); aFwd = f; aRight = SIMD3<Float>(-f.z, 0, f.x)
        }
        let up = SIMD3<Float>(0, 1, 0)
        let eyeH = max(1.0, head.y) - 0.15
        if desktopOn {
            listC = aPos + aFwd * 1.5 - aRight * 0.95 + up * eyeH
            deskC = aPos + aFwd * 1.9 + aRight * 0.45 + up * eyeH
        } else {
            listC = aPos + aFwd * 1.5 + up * eyeH
        }
        let deskH = deskW / deskAspect

        // Controles: rayo, selección y clics
        lasers = []; hands = []; cursor = nil
        var newHover = -1
        if hasHands {
            for h in 0..<2 {
                let base = 23 + 27 * h
                guard xr[base] > 0.5 else { continue }
                let g = simd_float4x4(quat(xr, base + 4))
                var gm = g; gm.columns.3 = SIMD4<Float>(vec(xr, base + 1), 1)
                hands.append(gm)
                let o = vec(xr, base + 8)
                let d = simd_normalize(quat(xr, base + 11).act(SIMD3<Float>(0, 0, -1)))
                let trig = xr[base + 15]
                let pressed = trig > 0.7 && prevTrig[h] <= 0.7
                let released = trig < 0.3 && prevTrig[h] >= 0.3
                prevTrig[h] = trig
                var best: (Float, Int, Float, Float)? = nil  // t, panel (0 lista, 1 escritorio), u, v
                if let r = hit(o, d, listC, listW, listH) { best = (r.0, 0, r.1, r.2) }
                if desktopOn, let r = hit(o, d, deskC, deskW, deskH), best == nil || r.0 < best!.0 { best = (r.0, 1, r.1, r.2) }
                let len = best?.0 ?? 2.5
                lasers.append((o, d, len))
                guard let b = best else { continue }
                cursor = o + d * b.0
                if b.1 == 0 {
                    let row = rowAt(b.3)
                    if row >= 0 { newHover = row }
                    if pressed && row >= 0 {
                        if row == min(games.count, 9) { toggleDesktop() }
                        else if row < games.count { launch(games[row]) }
                        else if nativeNow && row == min(games.count, 9) + 1 { sendText("{\"type\":\"exitvr\"}") }
                    }
                } else {
                    let dn: Bool? = pressed ? true : ((released && mouseDown) ? false : nil)
                    mouse(b.2, b.3, down: dn, scroll: xr[base + 18])
                }
            }
        }
        hover = newHover
        lock.lock(); let rs = resend; resend = false; lock.unlock()
        if rs { drawnKey = ""; deskEncoder.requestKey(); lastPanels = "" }
        redrawList()
        if nativeNow {
            let pj = panelJSON()
            if pj != lastPanels || now - lastPanelsAt > 1_000_000_000 { lastPanels = pj; lastPanelsAt = now; sendText(pj) }
        }

        // Escritorio: tomar el cuadro más nuevo
        if #available(macOS 13.0, *), desktopOn, let cap = capture as? DesktopCapture, let pb = cap.frame, let cache = texCache {
            var cv: CVMetalTexture?
            let w = CVPixelBufferGetWidth(pb), hh = CVPixelBufferGetHeight(pb)
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, hh, 0, &cv)
            if let cv, let t = CVMetalTextureGetTexture(cv) {
                deskTex = t
                deskAspect = Float(w) / Float(max(hh, 1))
                deskCV.append(cv)
                if deskCV.count > 3 { deskCV.removeFirst() }
            }
        }
    }

    private func mouse(_ u: Float, _ v: Float, down: Bool?, btn: Int = 0, scroll: Float, scrollX: Float = 0) {
        guard #available(macOS 13.0, *), let cap = capture as? DesktopCapture else { return }
        if !axWarned {
            axWarned = true
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            if !AXIsProcessTrustedWithOptions(opts) {
                print("[escritorio] Para usar el mouse desde el visor: Ajustes del Sistema > Privacidad y seguridad > Accesibilidad > activá QuestVRBridge")
            }
        }
        let b = cap.bounds
        postMouse(CGPoint(x: b.minX + CGFloat(u) * b.width, y: b.minY + CGFloat(v) * b.height), down: down, btn: btn, scroll: scroll, scrollX: scrollX)
    }

    private func postMouse(_ p: CGPoint, down: Bool?, btn: Int = 0, scroll: Float, scrollX: Float = 0) {
        if !axWarned {
            axWarned = true
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            if !AXIsProcessTrustedWithOptions(opts) {
                print("[escritorio] Para usar el mouse desde el visor: Ajustes del Sistema > Privacidad y seguridad > Accesibilidad > activá QuestVRBridge")
            }
        }
        var type: CGEventType? = nil
        var cgBtn: CGMouseButton = .left
        if let down {
            if btn == 1 {
                type = down ? .rightMouseDown : .rightMouseUp
                cgBtn = .right
            } else if btn == 2 {
                type = down ? .otherMouseDown : .otherMouseUp
                cgBtn = .center
            } else {
                type = down ? .leftMouseDown : .leftMouseUp
                cgBtn = .left
            }
            mouseDown = down
            if down { mouseBtn = btn } else { mouseBtn = 0 }
        } else if abs(p.x - lastMouse.x) > 1 || abs(p.y - lastMouse.y) > 1 {
            if mouseDown {
                if mouseBtn == 1 { type = .rightMouseDragged; cgBtn = .right }
                else if mouseBtn == 2 { type = .otherMouseDragged; cgBtn = .center }
                else { type = .leftMouseDragged; cgBtn = .left }
            } else {
                type = .mouseMoved
            }
        }
        if let type {
            let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: cgBtn)
            if cgBtn == .center { ev?.setIntegerValueField(.mouseEventButtonNumber, value: 2) }
            ev?.post(tap: .cghidEventTap)
            lastMouse = p
        }
        if abs(scroll) > 0.1 || abs(scrollX) > 0.1 {
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                    wheel1: Int32(scroll * 18), wheel2: Int32(scrollX * 18), wheel3: 0)?
                .post(tap: .cghidEventTap)
        }
    }

    // MARK: Dibujo
    private func text(_ s: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ color: CGColor, bold: Bool = false) {
        let font = CTFontCreateWithName((bold ? "Helvetica-Bold" : "Helvetica") as CFString, size, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, ctx)
    }

    private func panelJSON() -> String {
        let q = simd_quatf(simd_float3x3(columns: (aRight, SIMD3<Float>(0, 1, 0), -aFwd)))
        func pj(_ c: SIMD3<Float>, _ w: Float, _ h: Float) -> String {
            String(format: "{\"pos\":[%.4f,%.4f,%.4f],\"rot\":[%.5f,%.5f,%.5f,%.5f],\"w\":%.4f,\"h\":%.4f}",
                   c.x, c.y, c.z, q.imag.x, q.imag.y, q.imag.z, q.real, w, h)
        }
        var s = "{\"type\":\"panels\",\"lobby\":true,\"list\":" + pj(listC, listW, listH)
        if desktopOn && deskTex != nil { s += ",\"desk\":" + pj(deskC, deskW, deskW / deskAspect) }
        return s + "}"
    }

    /// Manda la imagen de la lista (RGBA comprimida con deflate) a la app del Quest
    private func sendListImage() {
        guard let data = ctx.data else { return }
        let n = TW * TH * 4
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: n)
        defer { dst.deallocate() }
        let sz = compression_encode_buffer(dst, n, data.assumingMemoryBound(to: UInt8.self), n, nil, COMPRESSION_ZLIB)
        guard sz > 0 else { return }
        var p = Data([6, 0])
        var w = UInt16(TW).bigEndian, h = UInt16(TH).bigEndian, raw = UInt32(n).bigEndian
        p.append(Data(bytes: &w, count: 2)); p.append(Data(bytes: &h, count: 2)); p.append(Data(bytes: &raw, count: 4))
        p.append(dst, count: sz)
        sendNative(p)
    }

    private func redrawList() {
        lock.lock(); let st = status; let isBusy = busy; lock.unlock()
        let key = games.map { $0.name }.joined(separator: "|") + "#\(hover)#\(st)#\(desktopOn)#\(isBusy)#\(nativeNow)"
        if key == drawnKey { return }
        drawnKey = key
        let H = CGFloat(TH), W = CGFloat(TW)
        ctx.setFillColor(CGColor(red: 0.07, green: 0.08, blue: 0.11, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        text(env["OBELISK_VR_HOST"] == "1" ? "Obelisk VR" : "QuestVRBridge", 48, H - 95, 64, CGColor(red: 1, green: 1, blue: 1, alpha: 1), bold: true)
        text(tr("Apuntá con el control y apretá el gatillo · B/Y: centrar", "Point with your controller and pull the trigger · B/Y: recenter"), 50, H - 145, 28, CGColor(red: 0.6, green: 0.65, blue: 0.75, alpha: 1))
        let rows = min(games.count, 9)
        for i in 0...(rows + (nativeNow ? 1 : 0)) {
            let top = CGFloat(170 + i * 92)
            let r = CGRect(x: 36, y: H - top - 84, width: W - 72, height: 84)
            let isToggle = i == rows
            let isExit = i == rows + 1
            let hov = i == hover
            if isExit {
                ctx.setFillColor(CGColor(red: hov ? 0.45 : 0.30, green: hov ? 0.25 : 0.16, blue: hov ? 0.55 : 0.38, alpha: 1))
            } else if isToggle {
                ctx.setFillColor(CGColor(red: hov ? 0.25 : 0.14, green: hov ? 0.38 : 0.22, blue: hov ? 0.62 : 0.38, alpha: 1))
            } else {
                ctx.setFillColor(CGColor(red: hov ? 0.28 : 0.14, green: hov ? 0.30 : 0.15, blue: hov ? 0.40 : 0.21, alpha: 1))
            }
            ctx.addPath(CGPath(roundedRect: r, cornerWidth: 16, cornerHeight: 16, transform: nil))
            ctx.fillPath()
            var label = isExit ? tr("Salir del modo VR", "Exit VR Mode")
                : isToggle ? (desktopOn ? tr("Ocultar el escritorio de la Mac", "Hide Mac Desktop") : tr("Ver el escritorio de la Mac", "Show Mac Desktop")) : games[i].name
            if label.count > 34 { label = String(label.prefix(33)) + "…" }
            text(label, 64, r.minY + 28, 38, CGColor(red: 0.95, green: 0.95, blue: 1, alpha: 1), bold: hov)
        }
        if games.isEmpty {
            text(tr("No hay juegos instalados en el Steam de QuestVRBridge", "No VR games installed yet"), 48, H - 170 - 92 * CGFloat(nativeNow ? 2 : 1) - 50, 28, CGColor(red: 0.8, green: 0.8, blue: 0.85, alpha: 1))
        }
        if !st.isEmpty {
            text(st, 48, 48, 30, CGColor(red: 1, green: 0.85, blue: 0.3, alpha: 1))
        }
        listIdx = (listIdx + 1) % listTex.count
        if let data = ctx.data {
            listTex[listIdx].replace(region: MTLRegionMake2D(0, 0, TW, TH), mipmapLevel: 0, withBytes: data, bytesPerRow: TW * 4)
        }
        if nativeNow { sendListImage() }
    }

    private func corners(_ c: SIMD3<Float>, _ w: Float, _ h: Float) -> [SIMD4<Float>] {
        let r = aRight * (w / 2), u = SIMD3<Float>(0, h / 2, 0)
        return [SIMD4<Float>(c - r - u, 1), SIMD4<Float>(c + r - u, 1), SIMD4<Float>(c + r + u, 1), SIMD4<Float>(c - r + u, 1)]
    }

    func quads() -> [LobbyQuad] {
        if nativeNow || uiInHeadset { return [] }   // la app del Quest los muestra ella misma, más nítidos
        var q = [LobbyQuad(corners: corners(listC, listW, listH), texture: listTex[listIdx])]
        if desktopOn, let t = deskTex { q.append(LobbyQuad(corners: corners(deskC, deskW, deskW / deskAspect), texture: t)) }
        return q
    }

    func cubes() -> [Inst] {
        var out: [Inst] = []
        let grid = SIMD4<Float>(0.25, 0.25, 0.35, 1)
        for i in -5...5 {
            out.append(Inst(model: trs(Float(i), 0, 0, 0.015, 0.005, 10), color: grid))
            out.append(Inst(model: trs(0, 0, Float(i), 10, 0.005, 0.015), color: grid))
        }
        for m in hands { out.append(Inst(model: m * trs(0, 0, 0.03, 0.045, 0.045, 0.12), color: SIMD4<Float>(0.85, 0.85, 0.9, 1))) }
        for (o, d, len) in (nativeNow ? [] : lasers) {
            let a = simd_normalize(simd_cross(d, abs(d.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)))
            let b = simd_cross(d, a)
            let mid = o + d * (len / 2)
            let m = simd_float4x4(columns: (SIMD4<Float>(a * 0.004, 0), SIMD4<Float>(b * 0.004, 0),
                                            SIMD4<Float>(d * len, 0), SIMD4<Float>(mid, 1)))
            out.append(Inst(model: m, color: SIMD4<Float>(0.4, 0.7, 1.0, 1)))
        }
        if !nativeNow, let c = cursor { out.append(Inst(model: trs(c.x, c.y, c.z, 0.02, 0.02, 0.02), color: SIMD4<Float>(1, 1, 1, 1))) }
        return out
    }
}

// MARK: - App nativa del Quest (sin navegador)
// La Mac avisa por UDP (puerto 9101) que está disponible; la app del Quest se conecta por TCP (9100).
// Mac -> Quest: [largo u32][1 video | 2 sonido | 3 texto JSON (config)]
// Quest -> Mac: [largo u32][JSON] (pose, key, log), mismo formato que la página web.
let NATIVE_PORT: UInt16 = 9100
let BEACON_PORT: UInt16 = 9101

// MARK: - Emparejar Quest y Mac
// La primera vez que un Quest se conecta, la Mac muestra un código de 6 números que hay que escribir en el Quest.
// Después, el Quest guarda una clave y se conecta solo. Los Quest emparejados quedan en emparejados.json
// (en la carpeta de datos); borrar ese archivo los olvida a todos.
final class Pairing {
    private let lock = NSLock()
    private let file = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("emparejados.json")
    private var code: String?          // código vigente (uno a la vez)
    private var codeFor = ""           // para qué Quest
    private var codeUntil = Date.distantPast
    private var tries = 0
    private var lockedUntil = Date.distantPast   // pausa después de 5 códigos equivocados
    private var lockouts = 0                     // pausas seguidas (cada una dura el doble, hasta 1 hora)
    private var failures: [Date] = []            // códigos equivocados de los últimos 10 minutos, de cualquier Quest

    private func load() -> [String: [String: String]] {
        guard let d = try? Data(contentsOf: file), let o = try? JSONSerialization.jsonObject(with: d) as? [String: [String: String]] else { return [:] }
        return o
    }
    private func save(_ o: [String: [String: String]]) {
        if let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted]) {
            try? d.write(to: file, options: .atomic)
            chmod(file.path, 0o600)
        }
    }
    private func random(_ n: Int) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: n)
        if SecRandomCopyBytes(kSecRandomDefault, n, &b) != errSecSuccess { for i in 0..<n { b[i] = UInt8.random(in: 0...255) } }
        return b
    }
    private func eq(_ a: String, _ b: String) -> Bool {   // comparar sin delatar por el tiempo cuánto coincide
        let x = Array(a.utf8), y = Array(b.utf8)
        if x.count != y.count { return false }
        var d: UInt8 = 0
        for i in 0..<x.count { d |= x[i] ^ y[i] }
        return d == 0
    }

    enum Result { case ok(token: String?), needCode(wrong: Bool) }

    /// Revisa el primer mensaje del Quest
    func check(_ msg: [String: Any], ip: String) -> Result {
        lock.lock(); defer { lock.unlock() }
        guard let id = msg["id"] as? String, id.count >= 8, id.count <= 80 else { return .needCode(wrong: false) }
        let name = (msg["device"] as? String) ?? "Quest"
        var all = load()
        if let tok = msg["token"] as? String, let saved = all[id]?["token"], eq(tok, saved) { return .ok(token: nil) }
        // En pausa: ni se revisan códigos ni se dan nuevos (los Quest ya emparejados entran igual, por su clave)
        if Date() < lockedUntil { return .needCode(wrong: msg["code"] != nil) }
        if let c = msg["code"] as? String, let cur = code, Date() < codeUntil, codeFor == id {
            if eq(c, cur) {
                let tok = random(32).map { String(format: "%02x", $0) }.joined()
                let f = ISO8601DateFormatter()
                all[id] = ["token": tok, "name": name, "since": f.string(from: Date())]
                save(all)
                code = nil; lockouts = 0; failures = []
                print("[emparejar] LISTO \(name) (\(ip))")
                return .ok(token: tok)
            }
            tries += 1
            // (cuentan todos los equivocados, no solo los de este código: pidiendo un código para otro Quest, el contador
            //  de este volvía a 0 y se podía seguir probando sin llegar nunca a la pausa)
            let now = Date()
            failures = failures.filter { now.timeIntervalSince($0) < 600 } + [now]
            if tries >= 5 || failures.count >= 5 {
                // Demasiados intentos: pausa antes de dar otro código (si no, se podía probar código tras código
                // desde la red hasta acertar). 1 minuto, 2, 4… hasta 1 hora
                code = nil; lockouts += 1; failures = []
                let s = min(60 << min(lockouts - 1, 6), 3600)
                lockedUntil = Date().addingTimeInterval(TimeInterval(s))
                print("[emparejar] VENCIDO")
                print("[quest] Demasiados códigos equivocados: emparejar en pausa \(s) s")
            }
            return .needCode(wrong: true)
        }
        // Código nuevo (o el mismo, si sigue vigente para este Quest)
        if code == nil || Date() >= codeUntil || codeFor != id {
            let n = random(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) } % 1_000_000
            code = String(format: "%06u", n)
            codeFor = id; codeUntil = Date().addingTimeInterval(300); tries = 0
            print("[emparejar] CODIGO \(code!) \(name)")
        }
        return .needCode(wrong: msg["code"] != nil)
    }
}
let pairing = Pairing()

/// Direcciones IPv6 «link-local» (fe80::…) de la Mac en las redes cableadas (la del cable USB-C del Quest aparece
/// como una más). El Quest las usa para conectarse directo por el cable.
func linkLocalAddrs() -> [String] {
    var out: [String] = []
    var ifap: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifap) == 0 else { return out }
    var p = ifap
    while let cur = p {
        let i = cur.pointee
        p = i.ifa_next
        let name = String(cString: i.ifa_name)
        guard let a = i.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET6), (i.ifa_flags & UInt32(IFF_UP)) != 0,
              (i.ifa_flags & UInt32(IFF_LOOPBACK)) == 0,
              !["awdl", "llw", "utun", "anpi", "ap", "gif", "stf", "bridge", "lo"].contains(where: { name.hasPrefix($0) }) else { continue }
        var a6 = a.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        inet_ntop(AF_INET6, &a6, &buf, socklen_t(buf.count))
        var s = String(cString: buf)
        if let pc = s.firstIndex(of: "%") { s = String(s[..<pc]) }
        guard s.hasPrefix("fe80") else { continue }
        // (macOS guarda la interfaz dentro de la dirección: fe80:N::… → fe80::…)
        if s.hasPrefix("fe80:") && !s.hasPrefix("fe80::") {
            var b = a6
            withUnsafeMutableBytes(of: &b) { $0[2] = 0; $0[3] = 0 }
            inet_ntop(AF_INET6, &b, &buf, socklen_t(buf.count))
            s = String(cString: buf)
        }
        if !out.contains(s) { out.append(s) }
    }
    freeifaddrs(ifap)
    return out
}
let CABLE_ONLY = ProcessInfo.processInfo.environment["VR_CABLE_ONLY"] == "1"

final class NativeLink {
    private var fd: Int32 = -1
    private let lock = NSLock()
    private var pending = 0
    private var needKey = true
    private var keyAsked = false   // (ya se pidió el cuadro completo para cuando la cola baje)
    private let sendQueue = DispatchQueue(label: "native-send", qos: .userInteractive)
    private let udpSendQueue = DispatchQueue(label: "native-udp-send", qos: .userInteractive)
    private var udpHdr: [UInt8] = {
        var h = [UInt8](repeating: 0, count: 32)
        h[0] = 0x51; h[1] = 0x56; h[2] = 0x46; h[3] = 0x31 // 'QVF1'
        return h
    }()
    private var udpScratch = [UInt8](repeating: 0, count: 1408)
    private let udpZeroPad = [UInt8](repeating: 0, count: 1408)
    private var udpIov = [iovec](repeating: iovec(), count: 3)
    private let shared: Shared
    private var statSent = 0, statDropped = 0, statWaitKey = 0, statUdpSent = 0
    // Tier 2 UDP media transport (dual-stack IPv4 Wi-Fi + IPv6 USB-C NCM on port 9104)
    private var udpFd: Int32 = -1
    private var udpPeer = sockaddr_storage()
    private var udpPeerLen: socklen_t = 0
    private var udpReady = false
    private var sessionId: UInt32 = UInt32.random(in: 1...0x00FF_FFFF)
    private var frameSeq: UInt32 = 0
    private(set) var peerIsCable = false
    var onConnect: (() -> Void)?
    var onDeskDrop: ((Data) -> Void)?
    var onDisconnect: (() -> Void)?
    var onUdpAck: ((UInt32, Bool) -> Void)?

    var isUdpActive: Bool { lock.lock(); defer { lock.unlock() }; return udpReady && TRANSPORT_MODE != "tcp" }

    init(shared: Shared) {
        self.shared = shared
        startUdpSocket()
        Thread.detachNewThread { [self] in
            while true {
                sleep(5)
                lock.lock(); let c = fd >= 0; let a = statSent, u = statUdpSent, d = statDropped, w = statWaitKey, pe = pending
                statSent = 0; statUdpSent = 0; statDropped = 0; statWaitKey = 0; lock.unlock()
                if c {
                    let modeTag = u > 0 ? "UDP+FEC (\(u))" : "TCP (\(a))"
                    print("[quest] últimos 5 s: \(a + u) cuadros enviados [\(modeTag)], \(d) descartados por red, \(w) esperando cuadro completo, \(pe / 1024) KB en cola · ABR \(BitrateController.shared.effectiveMbps) Mbps · FEC \(ParityController.shared.currentPercent)%")
                }
                // Con un juego abierto: en qué se va el tiempo de cada cuadro (lo mismo que el indicador del visor)
                let perf = Perf.shared.snapshot()
                if c && (a + u) > 0, JSONSerialization.isValidJSONObject(perf), let j = try? JSONSerialization.data(withJSONObject: perf, options: [.sortedKeys]),
                   let t = String(data: j, encoding: .utf8) { print("[rendimiento] \(t)") }
            }
        }
    }

    private func startUdpSocket() {
        let s = socket(AF_INET6, SOCK_DGRAM, 0)
        guard s >= 0 else { print("[quest] UDP media socket failed"); return }
        var one: Int32 = 1, zero: Int32 = 0, big: Int32 = 4 << 20
        var svcVideo: Int32 = NET_SERVICE_TYPE_VI
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &zero, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, SOL_SOCKET, SO_SNDBUF, &big, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, SOL_SOCKET, SO_RCVBUF, &big, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, SOL_SOCKET, SO_NET_SERVICE_TYPE, &svcVideo, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = UDP_MEDIA_PORT.bigEndian
        addr.sin6_addr = in6addr_any
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
            }
        }
        guard ok else { Darwin.close(s); print("[quest] Failed to bind UDP media port \(UDP_MEDIA_PORT)"); return }
        udpFd = s
        print("[quest] UDP media+FEC listener ready on [::]:\(UDP_MEDIA_PORT)")
        Thread.detachNewThread { [self] in
            var buf = [UInt8](repeating: 0, count: 128)
            while true {
                var from = sockaddr_storage()
                var flen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let n = withUnsafeMutablePointer(to: &from) { fp in
                    fp.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(s, &buf, buf.count, 0, sa, &flen)
                    }
                }
                if n < 8 { continue }
                // 'QVBU' + sessionId(u32 BE): bind Quest UDP media peer
                if buf[0] == 0x51 && buf[1] == 0x56 && buf[2] == 0x42 && buf[3] == 0x55 {
                    let sid = UInt32(buf[4]) << 24 | UInt32(buf[5]) << 16 | UInt32(buf[6]) << 8 | UInt32(buf[7])
                    var becameReady = false
                    var expectedSid: UInt32 = 0
                    var mismatch = false
                    lock.lock()
                    if fd >= 0 && sid == sessionId {
                        udpPeer = from
                        udpPeerLen = flen
                        if !udpReady { udpReady = true; becameReady = true }
                    } else if fd >= 0 {
                        expectedSid = sessionId
                        mismatch = true
                    }
                    lock.unlock()
                    if becameReady {
                        print("[quest] UDP+FEC media link active (port \(UDP_MEDIA_PORT))")
                        shared.requestKey()
                    } else if mismatch {
                        print("[quest] UDP QVBU sessionId mismatch (got \(sid), expected \(expectedSid))")
                    }
                }
                // 'QVBA' + ltrToken(u32 BE) + flags(u16 BE): zero-HOL LTR ack / recovery request
                else if n >= 10 && buf[0] == 0x51 && buf[1] == 0x56 && buf[2] == 0x42 && buf[3] == 0x41 {
                    let tok = UInt32(buf[4]) << 24 | UInt32(buf[5]) << 16 | UInt32(buf[6]) << 8 | UInt32(buf[7])
                    let fl = UInt16(buf[8]) << 8 | UInt16(buf[9])
                    onUdpAck?(tok, (fl & 1) != 0)
                }
            }
        }
    }

    /// Sends an updated video config to the connected Quest (e.g. when toggling Headset SGSR upscale
    /// switches the encoded video dimensions between full resolution and rendered resolution).
    func sendVideoConfig(vw: Int, vh: Int, sgsr: Bool) {
        lock.lock()
        let connected = fd >= 0
        let sid = sessionId
        lock.unlock()
        guard connected else { return }
        var cfg = Data([3])
        cfg.append(Data("{\"type\":\"config\",\"eye\":\(EYE),\"fps\":\(FPS),\"vw\":\(vw),\"vh\":\(vh),\"fov\":\"\(FOVEA.on ? FOVEA.text : "0")\",\"codec\":\"\(CODEC_HEVC ? "hevc" : "h264")\",\"udpPort\":\(UDP_MEDIA_PORT),\"sessionId\":\(sid),\"transport\":\"\(TRANSPORT_MODE)\",\"abr\":\(ABR_ENABLED),\"displayLock\":\(DISPLAY_LOCK_ENABLED),\"sgsr\":\(sgsr)}".utf8))
        send(cfg)
    }

    @inline(__always)
    private func sendDatagramWithRetry(_ sock: Int32, _ mh: UnsafeMutablePointer<msghdr>, retryBudget: inout Int) -> Int {
        var retries = 0
        while true {
            if Darwin.sendmsg(sock, mh, 0) >= 0 { return 1 }
            let err = errno
            if err == EINTR { continue }
            if (err == ENOBUFS || err == EAGAIN) && retries < 2 && retryBudget > 0 {
                retries += 1
                retryBudget -= 1
                usleep(useconds_t(50 * retries))
                continue
            }
            return (err == ENOBUFS || err == EAGAIN) ? 0 : -1
        }
    }

    /// Fast zero-HOL UDP + GF(256) Reed-Solomon FEC video frame sender.
    /// Supports up to 1024 shards (~1.4 MB/frame over USB-C 1400B payloads, ~1.2 MB/frame over Wi-Fi 1180B payloads).
    /// Uses scatter-gather `sendmsg` (iovec[2]: 32B QVF1 header + direct payload pointer) for zero per-shard memcpy.
    func sendVideoUDP(_ annexB: Data, poseId: UInt32, isKey: Bool, isLtrRefresh: Bool, ltrToken: UInt32, elapsedTenths: UInt16) -> Bool {
        lock.lock()
        guard fd >= 0, udpFd >= 0, udpReady, TRANSPORT_MODE != "tcp" else { lock.unlock(); return false }
        let isCable = peerIsCable
        // USB-C CDC-NCM has 1500B MTU (40B IPv6 + 8B UDP + 32B QVF1 + 1400B = 1480B <= 1500B); Wi-Fi uses 1180B IPv6-safe MTU
        let maxPayload = isCable ? 1400 : 1180
        let maxUdpFrameBytes = 1024 * maxPayload
        guard annexB.count > 0 && annexB.count <= maxUdpFrameBytes else { lock.unlock(); return false }
        if needKey && !isKey && !isLtrRefresh { statWaitKey += 1; lock.unlock(); return true }
        needKey = false; keyAsked = false
        frameSeq &+= 1
        let seq = frameSeq
        let sock = udpFd
        let peerCopy = udpPeer
        let peerLenCopy = udpPeerLen
        statUdpSent += 1
        lock.unlock()

        let totalBytes = annexB.count
        let k = (totalBytes + maxPayload - 1) / maxPayload
        let shardLen = (totalBytes + k - 1) / k
        let m = k <= 200 ? ParityController.shared.parityCount(for: k) : 0
        let flags: UInt8 = (isKey ? 1 : 0) | (isLtrRefresh ? 2 : 0)

        udpSendQueue.async { [self] in
            if udpScratch.count < shardLen {
                udpScratch = [UInt8](repeating: 0, count: shardLen)
            }
            var dest = peerCopy
            let totalShards = k + m
            annexB.withUnsafeBytes { raw in
                guard let srcBase = raw.baseAddress else { return }
                udpHdr.withUnsafeMutableBytes { hdrRaw in
                    let hdrPtr = hdrRaw.baseAddress!
                    let hdrBytes = hdrPtr.assumingMemoryBound(to: UInt8.self)
                    hdrBytes[4]  = UInt8((seq >> 24) & 0xFF);        hdrBytes[5]  = UInt8((seq >> 16) & 0xFF)
                    hdrBytes[6]  = UInt8((seq >> 8) & 0xFF);         hdrBytes[7]  = UInt8(seq & 0xFF)
                    hdrBytes[8]  = UInt8((poseId >> 24) & 0xFF);     hdrBytes[9]  = UInt8((poseId >> 16) & 0xFF)
                    hdrBytes[10] = UInt8((poseId >> 8) & 0xFF);      hdrBytes[11] = UInt8(poseId & 0xFF)
                    hdrBytes[12] = UInt8((ltrToken >> 24) & 0xFF);   hdrBytes[13] = UInt8((ltrToken >> 16) & 0xFF)
                    hdrBytes[14] = UInt8((ltrToken >> 8) & 0xFF);    hdrBytes[15] = UInt8(ltrToken & 0xFF)
                    hdrBytes[16] = UInt8((totalBytes >> 24) & 0xFF); hdrBytes[17] = UInt8((totalBytes >> 16) & 0xFF)
                    hdrBytes[18] = UInt8((totalBytes >> 8) & 0xFF);  hdrBytes[19] = UInt8(totalBytes & 0xFF)
                    hdrBytes[22] = UInt8((k >> 8) & 0xFF);           hdrBytes[23] = UInt8(k & 0xFF)
                    hdrBytes[24] = UInt8((m >> 8) & 0xFF);           hdrBytes[25] = UInt8(m & 0xFF)
                    hdrBytes[26] = UInt8((elapsedTenths >> 8) & 0xFF); hdrBytes[27] = UInt8(elapsedTenths & 0xFF)
                    hdrBytes[28] = flags; hdrBytes[29] = 0; hdrBytes[30] = 0; hdrBytes[31] = 0
                    udpScratch.withUnsafeMutableBytes { padRaw in
                        let padPtr = padRaw.baseAddress!
                        udpZeroPad.withUnsafeBytes { zeroRaw in
                            let zeroPtr = UnsafeMutableRawPointer(mutating: zeroRaw.baseAddress!)
                            udpIov.withUnsafeMutableBufferPointer { ib in
                                let iovBase = ib.baseAddress!
                                withUnsafeMutablePointer(to: &dest) { dp in
                                    var mh = msghdr()
                                    mh.msg_name = UnsafeMutableRawPointer(dp)
                                    mh.msg_namelen = peerLenCopy
                                    mh.msg_iov = iovBase
                                    var retryBudget = 8
                                    var droppedShards = 0
                                    for idx in 0..<totalShards {
                                        hdrBytes[20] = UInt8((idx >> 8) & 0xFF)
                                        hdrBytes[21] = UInt8(idx & 0xFF)
                                        iovBase[0] = iovec(iov_base: hdrPtr, iov_len: 32)
                                        if idx < k {
                                            let off = idx * shardLen
                                            let avail = max(0, min(shardLen, totalBytes - off))
                                            if avail == shardLen {
                                                iovBase[1] = iovec(iov_base: UnsafeMutableRawPointer(mutating: srcBase.advanced(by: off)), iov_len: shardLen)
                                                mh.msg_iovlen = 2
                                            } else {
                                                let padRem = shardLen - avail
                                                let zPtr: UnsafeMutableRawPointer
                                                if padRem <= zeroRaw.count {
                                                    zPtr = zeroPtr
                                                } else {
                                                    memset(padPtr, 0, padRem)
                                                    zPtr = padPtr
                                                }
                                                if avail > 0 {
                                                    iovBase[1] = iovec(iov_base: UnsafeMutableRawPointer(mutating: srcBase.advanced(by: off)), iov_len: avail)
                                                    iovBase[2] = iovec(iov_base: zPtr, iov_len: padRem)
                                                    mh.msg_iovlen = 3
                                                } else {
                                                    iovBase[1] = iovec(iov_base: zPtr, iov_len: padRem)
                                                    mh.msg_iovlen = 2
                                                }
                                            }
                                        } else {
                                            // VRmin can decode as soon as k packets arrive. Send all
                                            // data first, then compute and send each parity row in order.
                                            RSCodec.shared.encodeParityShard(payload: srcBase.assumingMemoryBound(to: UInt8.self),
                                                totalLen: totalBytes, k: k, row: idx - k, shardLen: shardLen,
                                                into: padPtr.assumingMemoryBound(to: UInt8.self))
                                            iovBase[1] = iovec(iov_base: padPtr, iov_len: shardLen)
                                            mh.msg_iovlen = 2
                                        }
                                        let rc = sendDatagramWithRetry(sock, &mh, retryBudget: &retryBudget)
                                        if rc < 0 { break }
                                        if rc == 0 {
                                            droppedShards += 1
                                            if droppedShards > m { break }
                                        }
                                        if !isCable && (idx & 7) == 7 && idx + 1 < totalShards {
                                            usleep(40)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return true
    }

    var isConnected: Bool { lock.lock(); defer { lock.unlock() }; return fd >= 0 }

    /// Nunca bloquea al codificador: si el Wi-Fi no da abasto, descarta video y pide un cuadro completo.
    func send(_ p: Data) {
        guard let t = p.first else { return }
        lock.lock()
        guard fd >= 0 else { lock.unlock(); return }
        if t == 1 {
            let key = p.count > 5 && p[p.startIndex + 5] == 1
            if needKey && !key { statWaitKey += 1; lock.unlock(); return }
            // (cola llena: se descarta, y el cuadro completo se pide recién cuando la cola baje, abajo. Pedido acá, con
            //  cada cuadro descartado, la Mac hacía solo cuadros completos, los más caros, mientras nadie los recibía:
            //  con el Quest apagado, hasta que se diera por perdida la conexión)
            if pending > 4_000_000 { statDropped += 1; needKey = true; keyAsked = false; lock.unlock(); return }
            needKey = false; keyAsked = false
            statSent += 1
        } else if t == 2 && pending > 1_000_000 {
            lock.unlock(); return
        } else if (t == 7 || t == 8) && pending > 3_000_000 {
            lock.unlock(); onDeskDrop?(p); return
        }
        let size = p.count + 4
        pending += size
        let f = fd
        lock.unlock()
        sendQueue.async { [self] in
            var len = UInt32(p.count).bigEndian
            let ok = withUnsafeMutableBytes(of: &len) { hdrRaw -> Bool in
                p.withUnsafeBytes { bodyRaw -> Bool in
                    let hdrPtr = hdrRaw.baseAddress!
                    let bodyPtr = bodyRaw.baseAddress
                    let total = 4 + bodyRaw.count
                    var sent = 0
                    var iov = [iovec(), iovec()]
                    while sent < total {
                        var iovCnt: Int32 = 0
                        if sent < 4 {
                            let hdrRem = 4 - sent
                            iov[0] = iovec(iov_base: hdrPtr.advanced(by: sent), iov_len: hdrRem)
                            iovCnt = 1
                            if bodyRaw.count > 0, let bodyPtr {
                                iov[1] = iovec(iov_base: UnsafeMutableRawPointer(mutating: bodyPtr), iov_len: bodyRaw.count)
                                iovCnt = 2
                            }
                        } else if let bodyPtr {
                            let bodyOff = sent - 4
                            iov[0] = iovec(iov_base: UnsafeMutableRawPointer(mutating: bodyPtr.advanced(by: bodyOff)), iov_len: bodyRaw.count - bodyOff)
                            iovCnt = 1
                        } else {
                            return false
                        }
                        let n = iov.withUnsafeMutableBufferPointer { Darwin.writev(f, $0.baseAddress, iovCnt) }
                        if n > 0 {
                            sent += n
                        } else if n < 0 && errno == EINTR {
                            continue
                        } else {
                            return false
                        }
                    }
                    return true
                }
            }
            lock.lock(); pending -= size
            let ask = needKey && !keyAsked && pending < 1_000_000 && fd == f
            if ask { keyAsked = true }
            lock.unlock()
            if ask { shared.requestKey() }   // (se descartó video y la cola ya bajó: un cuadro completo para seguir)
            if !ok { Darwin.shutdown(f, SHUT_RDWR) }
        }
    }

    func start(handler: @escaping (Data) -> Void) {
        // Aviso en la red local para que la app del Quest encuentre la Mac sola
        Thread.detachNewThread { [self] in
            let s = socket(AF_INET, SOCK_DGRAM, 0)
            var one: Int32 = 1
            setsockopt(s, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = BEACON_PORT.bigEndian
            addr.sin_addr.s_addr = in_addr_t(0xffffffff)
            let name = (Host.current().localizedName ?? "Mac").replacingOccurrences(of: "\"", with: "")
            var msg = Array("{\"qvb\":1,\"port\":\(NATIVE_PORT),\"name\": \"\(name)\"}".utf8)
            var warned = false
            var announced = false
            while true {
                if !isConnected {
                    // (con las direcciones de la Mac en el cable, para conectarse por ahí)
                    let ll = linkLocalAddrs().map { "\"\($0)\"" }.joined(separator: ",")
                    msg = Array("{\"qvb\":1,\"port\":\(NATIVE_PORT),\"name\": \"\(name)\",\"ll\":[\(ll)]}".utf8)
                    // A la dirección general y a la de cada red de la Mac (Wi-Fi, Ethernet...),
                    // porque la general a veces sale por otra interfaz.
                    var targets: [in_addr_t] = [in_addr_t(0xffffffff)]
                    var ifap: UnsafeMutablePointer<ifaddrs>?
                    if getifaddrs(&ifap) == 0 {
                        var p = ifap
                        while let cur = p {
                            let i = cur.pointee
                            if let a = i.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET),
                               (i.ifa_flags & UInt32(IFF_BROADCAST)) != 0, (i.ifa_flags & UInt32(IFF_UP)) != 0,
                               (i.ifa_flags & UInt32(IFF_LOOPBACK)) == 0, let b = i.ifa_dstaddr {
                                b.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { targets.append($0.pointee.sin_addr.s_addr) }
                            }
                            p = i.ifa_next
                        }
                        freeifaddrs(ifap)
                    }
                    if !announced {
                        announced = true
                        let names = targets.map { t -> String in let a = in_addr(s_addr: t); return String(cString: inet_ntoa(a)) }
                        print("[quest] Avisando en la red local para la app del Quest: \(names.joined(separator: ", "))")
                    }
                    for t in targets {
                        addr.sin_addr.s_addr = t
                        let r = withUnsafePointer(to: &addr) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                sendto(s, msg, msg.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                        if r < 0 && !warned { warned = true; print("[quest] No pude avisar en la red local (¿permiso de Red local?): errno \(errno)") }
                    }
                } else { announced = false }
                sleep(1)
            }
        }
        Thread.detachNewThread { [self] in
            // IPv6 y IPv4 en el mismo puerto: por Wi-Fi llega por IPv4; por el cable USB-C, por IPv6 (link-local)
            let ls = socket(AF_INET6, SOCK_STREAM, 0)
            var one: Int32 = 1, zero: Int32 = 0
            setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(ls, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &zero, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = NATIVE_PORT.bigEndian
            addr.sin6_addr = in6addr_any
            let r = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(ls, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            if r != 0 || listen(ls, 4) != 0 { print("[quest] No se pudo abrir el puerto \(NATIVE_PORT) para la app del Quest"); return }
            while true {
                var peer = sockaddr_in6()
                var plen = socklen_t(MemoryLayout<sockaddr_in6>.size)
                let c = withUnsafeMutablePointer(to: &peer) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(ls, $0, &plen) }
                }
                if c < 0 { continue }
                setsockopt(c, Int32(IPPROTO_TCP), TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                var svcTcp: Int32 = (TRANSPORT_MODE == "tcp") ? NET_SERVICE_TYPE_VI : NET_SERVICE_TYPE_VO
                setsockopt(c, SOL_SOCKET, SO_NET_SERVICE_TYPE, &svcTcp, socklen_t(MemoryLayout<Int32>.size))
                var big: Int32 = 4 << 20
                setsockopt(c, SOL_SOCKET, SO_SNDBUF, &big, socklen_t(MemoryLayout<Int32>.size))
                // Quest apagado o fuera de alcance: sin respuesta, macOS seguía reintentando más de medio minuto antes de
                // dar la conexión por perdida. Ahora se corta a los 8 s sin que conteste lo enviado (TCP_RXT_CONNDROPTIME)
                // o, sin nada que enviar, a los ~11 s (keepalive)
                var dropAfter: Int32 = 8
                setsockopt(c, Int32(IPPROTO_TCP), TCP_RXT_CONNDROPTIME, &dropAfter, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(c, SOL_SOCKET, SO_KEEPALIVE, &one, socklen_t(MemoryLayout<Int32>.size))
                var kaIdle: Int32 = 5, kaIntvl: Int32 = 2, kaCnt: Int32 = 3
                setsockopt(c, Int32(IPPROTO_TCP), TCP_KEEPALIVE, &kaIdle, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(c, Int32(IPPROTO_TCP), TCP_KEEPINTVL, &kaIntvl, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(c, Int32(IPPROTO_TCP), TCP_KEEPCNT, &kaCnt, socklen_t(MemoryLayout<Int32>.size))
                var ipBuf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                var a6 = peer.sin6_addr
                inet_ntop(AF_INET6, &a6, &ipBuf, socklen_t(ipBuf.count))
                var ip = String(cString: ipBuf)
                if ip.hasPrefix("::ffff:") { ip = String(ip.dropFirst(7)) }   // IPv4 (Wi-Fi)
                if !ip.hasPrefix("fe80") { QuestProTongueTracker.shared.setQuestIP(ip) }
                if ip.hasPrefix("fe80") { print("[quest] Conexión por el cable USB-C") }
                else if CABLE_ONLY {
                    print("[quest] Conexión por Wi-Fi rechazada (VRmin Host: «Solo por cable USB-C»)")
                    Darwin.close(c); continue
                }
                // Emparejado: el primer mensaje del Quest trae su clave (o el código que le mostramos)
                var tv = timeval(tv_sec: 5, tv_usec: 0)
                setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                let rx = BufferedIpcReader(capacity: 65536)
                var authOK = false
                var newToken: String?
                if let body = rx.readLengthPrefixedData(c, maxLen: 4095),
                   let o = try? JSONSerialization.jsonObject(with: body) as? [String: Any], (o["type"] as? String) == "auth" {
                    switch pairing.check(o, ip: ip) {
                    case .ok(let t):
                        authOK = true; newToken = t; QuestModel.name = (o["device"] as? String) ?? ""
                        toHost(["qvb": "quest_peer", "ip": ip, "device": QuestModel.name, "usb": ip.hasPrefix("fe80")])
                    case .needCode(let wrong):
                        var m = Data([3]); m.append(Data("{\"type\":\"auth\",\"ok\":false,\"need\":\"code\",\"wrong\":\(wrong)}".utf8))
                        var len = UInt32(m.count).bigEndian
                        var out = Data(bytes: &len, count: 4); out.append(m)
                        _ = out.withUnsafeBytes { Darwin.send(c, $0.baseAddress!, $0.count, 0) }
                    }
                }
                if !authOK { print("[quest] Conexión de \(ip) sin emparejar: se pidió el código"); Darwin.close(c); continue }
                tv = timeval(tv_sec: 0, tv_usec: 0)
                setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                // Una sola app a la vez: la nueva reemplaza a la anterior
                let isCable = ip.hasPrefix("fe80") || ip == "127.0.0.1"
                // Keep sessionId <= 24-bit so older APKs using float jsonNum also parse it bit-exact
                let newSid = UInt32.random(in: 1...0x00FF_FFFF)
                lock.lock()
                if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR) }
                fd = c; needKey = true; keyAsked = false; pending = 0
                udpReady = false; sessionId = newSid; frameSeq = 0; peerIsCable = isCable
                lock.unlock()
                ParityController.shared.reset(isCable: isCable)
                BitrateController.shared.reset(ceilingBps: BITRATE, isCable: isCable, fps: FPS)
                DisplayLock.shared.reset(fps: FPS)
                print("[quest] App del Quest conectada desde \(ip) (\(isCable ? "USB-C" : "Wi-Fi"))")
                var okMsg = Data([3])
                okMsg.append(Data((newToken.map { "{\"type\":\"auth\",\"ok\":true,\"token\":\"\($0)\"}" } ?? "{\"type\":\"auth\",\"ok\":true}").utf8))
                send(okMsg)
                var cfg = Data([3])
                cfg.append(Data("{\"type\":\"config\",\"eye\":\(EYE),\"fps\":\(FPS),\"vw\":\(W),\"vh\":\(H),\"fov\":\"\(FOVEA.on ? FOVEA.text : "0")\",\"codec\":\"\(CODEC_HEVC ? "hevc" : "h264")\",\"udpPort\":\(UDP_MEDIA_PORT),\"sessionId\":\(newSid),\"transport\":\"\(TRANSPORT_MODE)\",\"abr\":\(ABR_ENABLED),\"displayLock\":\(DISPLAY_LOCK_ENABLED),\"sgsr\":\(HEADSET_UPSCALE && !FOVEA.on)}".utf8))
                send(cfg)
                shared.requestKey()
                onConnect?()
                Thread.detachNewThread { [self] in
                    while let body = rx.readLengthPrefixedData(c, maxLen: 1 << 20) {
                        handler(body)
                    }
                    sendQueue.sync {}   // que no quede nada escribiendo en este socket
                    lock.lock(); let gone = fd == c; if gone { fd = -1; udpReady = false }; lock.unlock()
                    Darwin.close(c)
                    if gone { onDisconnect?() }
                    print("[quest] App del Quest desconectada")
                }
            }
        }
    }
}

// MARK: - Mensajes del Quest
struct InView: Decodable { let P: [Float]; let V: [Float] }
// MARK: - Rendimiento (para el indicador del visor)
/// Junta los tiempos de cada etapa: lo que mide el runtime del juego (espera, dibujo, copia) y lo de acá (copia y video)
final class Perf {
    static let shared = Perf()
    private let lock = NSLock()
    private var runtime: [String: Any] = [:]
    private var sumMac = 0.0, nMac = 0, sumEnc = 0.0, nEnc = 0, dropped = 0, sumMacGpu = 0.0, nMacGpu = 0
    private var last: [String: Any] = [:], lastAt: UInt64 = 0
    func setRuntime(_ d: Data) {
        guard let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        lock.lock(); runtime = o; lock.unlock()
    }
    func addMac(_ ms: Double) { lock.lock(); sumMac += ms; nMac += 1; lock.unlock() }
    func addEnc(_ ms: Double) { lock.lock(); sumEnc += ms; nEnc += 1; lock.unlock() }
    func addDrop() { lock.lock(); dropped += 1; lock.unlock() }
    func addMacGpu(_ ms: Double) { lock.lock(); sumMacGpu += ms; nMacGpu += 1; lock.unlock() }
    /// Promedios del último segundo (se calculan una vez por segundo)
    func snapshot() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        let now = DispatchTime.now().uptimeNanoseconds
        if now - lastAt < 1_000_000_000 { return last }
        var o = runtime
        o["mac"] = nMac > 0 ? (sumMac / Double(nMac) * 100).rounded() / 100 : 0
        o["video"] = nEnc > 0 ? (sumEnc / Double(nEnc) * 100).rounded() / 100 : 0
        o["macGpu"] = nMacGpu > 0 ? (sumMacGpu / Double(nMacGpu) * 100).rounded() / 100 : 0   // (de "mac", lo que la GPU estuvo trabajando)
        o["recibidos"] = nMac
        o["saltados"] = dropped
        o["termico"] = ProcessInfo.processInfo.thermalState.rawValue   // (0 normal · 1 tibia · 2 caliente: baja la velocidad · 3 crítica)
        o["abrMbps"] = BitrateController.shared.effectiveMbps
        o["fecPct"] = ParityController.shared.currentPercent
        o["paceMs"] = DisplayLock.shared.currentWaitMs
        if let t = extraTransport { o["transport"] = t }
        if let lr = extraLtrRef { o["ltrRef"] = lr }
        if let ir = extraIdrRec { o["idrRec"] = ir }
        sumMac = 0; nMac = 0; sumEnc = 0; nEnc = 0; dropped = 0; sumMacGpu = 0; nMacGpu = 0
        last = o; lastAt = now
        return o
    }
    private var extraTransport: String? = nil
    private var extraLtrRef: Int? = nil
    private var extraIdrRec: Int? = nil
    private var questDispFps = 0.0
    private var questFpsHist: [Double] = []
    private var questMissed = 0
    private var questDecMs = 0.0
    private var questNetMs = 0.0
    private var questLatMs = 0.0
    private var questUsb = false

    func setLinkTelemetry(transport: String, ltrRef: Int, idrRec: Int) {
        lock.lock(); extraTransport = transport; extraLtrRef = ltrRef; extraIdrRec = idrRec; lock.unlock()
    }

    func setQuestStats(dispFps: Double?, periodMs: Double, missed: Int, decMs: Double, netMs: Double, latMs: Double?, usb: Bool) {
        lock.lock()
        let rawFps: Double
        if let d = dispFps, d > 1 {
            rawFps = d
        } else if periodMs > 4 && periodMs < 40 {
            rawFps = 1000.0 / periodMs
        } else {
            rawFps = Double(FPS)
        }
        // Average over the last 4 x 250ms samples (~1.0s window) to match Quest's in-headset HUD
        questFpsHist.append(rawFps)
        if questFpsHist.count > 4 { questFpsHist.removeFirst(questFpsHist.count - 4) }
        questDispFps = questFpsHist.reduce(0, +) / Double(questFpsHist.count)
        questMissed = missed
        questDecMs = decMs
        questNetMs = netMs
        if let latMs, latMs > 0 { questLatMs = latMs }
        questUsb = usb
        lock.unlock()
    }

    struct HudData {
        let gameFps: Int
        let questFps: Int
        let hz: Int
        let gameMs: Double
        let macGpuMs: Double
        let encMs: Double
        let netMs: Double
        let decMs: Double
        let latMs: Int
        let mbps: Int
        let transport: String
        let usb: Bool
        let missed: Int
        let sgsr: Bool
    }

    func hudData() -> HudData {
        lock.lock(); defer { lock.unlock() }
        let pf = last.isEmpty ? runtime : last
        let gFps = (pf["fps"] as? Int) ?? (pf["recibidos"] as? Int) ?? 0
        let hz = max(1, (pf["hz"] as? Int) ?? FPS)
        let gMs = (pf["juego"] as? Double) ?? 0
        let mMs = (pf["mac"] as? Double) ?? 0
        let gpuMs = (pf["macGpu"] as? Double) ?? (pf["gpu"] as? Double) ?? 0
        let vMs = (pf["video"] as? Double) ?? 0
        let estLat = Int((mMs + vMs + questNetMs + questDecMs).rounded())
        let lat = questLatMs > 0 ? Int(questLatMs.rounded()) : estLat
        let tr = extraTransport ?? "udp"
        return HudData(
            gameFps: gFps,
            questFps: Int(questDispFps.rounded()),
            hz: hz,
            gameMs: gMs,
            macGpuMs: gpuMs,
            encMs: vMs,
            netMs: questNetMs,
            decMs: questDecMs,
            latMs: lat,
            mbps: BitrateController.shared.effectiveMbps,
            transport: tr,
            usb: questUsb,
            missed: questMissed,
            sgsr: HEADSET_UPSCALE && !FOVEA.on
        )
    }

    var currentGameFps: Double {
        lock.lock(); defer { lock.unlock() }
        if let f = (runtime["fps"] as? NSNumber)?.doubleValue, f > 0 { return f }
        if let f = (last["fps"] as? NSNumber)?.doubleValue, f > 0 { return f }
        if let r = last["recibidos"] as? Int, r > 0 { return Double(r) }
        return 0
    }
}

// MARK: - Grabación directa en la Mac (VRRecorder)
/// Graba el gameplay VR directo a un .mp4 en la carpeta elegida en la Mac usando VideoToolbox (H.264/HEVC)
/// + AAC estéreo (audio del juego de Wine + micrófono opcional del Quest), sincronizado en vivo con
/// el menú en VR (VRmin) y Obelisk FX.
final class VRRecorder {
    static let shared = VRRecorder()

    struct Config {
        var res: String = "1080p"      // "720p", "1080p", "1440p", "native"
        var fps: Int = 60              // 30, 60, 0 (native)
        var mbps: Int = 25             // 10...80
        var view: String = "left"      // "left", "right", "leftFull", "sbs"
        var codec: String = "h264"     // "h264", "hevc"
        var audio: Bool = true
        var mic: Bool = false
        var hud: Bool = false
        var dir: String = ""           // empty => ~/Movies/Obelisk VR
        var rev: Int = 0
        var cmdRev: Int = 0

        var resolvedDir: String {
            let trimmed = dir.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return (NSHomeDirectory() as NSString).appendingPathComponent("Movies/Obelisk VR")
            }
            return (trimmed as NSString).expandingTildeInPath
        }
    }

    private let lock = NSLock()
    private let recQueue = DispatchQueue(label: "vr.recorder", qos: .utility)
    private var cfg = Config()

    // Active recording state (guarded by lock for cross-thread reads; writer mutated only on recQueue)
    private var active = false
    private var starting = false
    private var stopping = false
    private var activeGameName = ""
    private var startNs: UInt64 = 0
    private var lastElapsedSec = -1
    private var lastFile = ""
    private var lastError = ""

    // AVAssetWriter state (accessed only on recQueue)
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var videoAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?
    private var activeUrl: URL?
    private var outW = 0
    private var outH = 0
    private var nextFrameDueNs: UInt64 = 0
    private var lastVideoPtsTicks: Int64 = -1
    private var videoFramesWritten = 0
    private var sessionStarted = false
    private var writerStartNs: UInt64 = 0
    private var audioNextSample: Int64 = -1
    private var audioTimescale: Int32 = 0
    private var audioFormatDesc: CMAudioFormatDescription? = nil
    private var writerFailedLogged = false

    // Mic ring buffer (48 kHz mono Int16, guarded by micLock)
    private let micLock = NSLock()
    private var micRing: [Int16] = []

    // Metal GPU crop/scale resources (lazy init on recQueue / fovea path)
    private let metalLock = NSLock()
    private var mtlDevice: MTLDevice?
    private var mtlQueue: MTLCommandQueue?
    private var mtlCache: CVMetalTextureCache?
    private var nv12CropPipe: MTLComputePipelineState?
    private var bgraCropPipe: MTLComputePipelineState?
    private var hudBlendPipe: MTLComputePipelineState?
    private var hudTex: MTLTexture?
    private var hudW = 0
    private var hudH = 0
    private var lastHudDrawNs: UInt64 = 0
    private var metalInitTried = false

    var isGameActive: () -> Bool = { false }
    var onRequestResend: () -> Void = { }

    private let configFile = "recording-config.json"
    private let configWatcher = VnodeWatcher(path: "recording-config.json")

    private init() {
        loadConfigFile()
    }

    var isRecording: Bool {
        lock.lock(); defer { lock.unlock() }
        return active && !stopping
    }

    var wantsGameAudio: Bool {
        lock.lock(); defer { lock.unlock() }
        return active && !stopping && cfg.audio
    }

    var wantsMicAudio: Bool {
        lock.lock(); defer { lock.unlock() }
        return active && !stopping && cfg.mic
    }

    private func ensureMetal() -> Bool {
        metalLock.lock(); defer { metalLock.unlock() }
        if nv12CropPipe != nil && bgraCropPipe != nil { return true }
        if metalInitTried { return false }
        metalInitTried = true
        guard let dev = MTLCreateSystemDefaultDevice(),
              let q = dev.makeCommandQueue() else { return false }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, dev, nil, &cache) == kCVReturnSuccess, let c = cache else { return false }
        let src = """
        #include <metal_stdlib>
        using namespace metal;
        static inline float recRgbToY709(float3 c) {
            return clamp(0.06274510 + dot(c, float3(0.18258588, 0.61423059, 0.06200706)), 0.06274510, 0.92156863);
        }
        static inline float2 recRgbToUV709(float3 c) {
            float cb = 0.50196078 + dot(c, float3(-0.10064373, -0.33857195,  0.43921569));
            float cr = 0.50196078 + dot(c, float3( 0.43921569, -0.39894216, -0.04027352));
            return clamp(float2(cb, cr), float2(0.06274510), float2(0.94117647));
        }
        // crop = (u0, v0, uSpan, vSpan) in normalized [0..1] source coordinates
        kernel void rec_nv12_crop(texture2d<float, access::sample> srcY [[texture(0)]],
                                  texture2d<float, access::sample> srcUV [[texture(1)]],
                                  texture2d<float, access::write> dstY [[texture(2)]],
                                  texture2d<float, access::write> dstUV [[texture(3)]],
                                  constant float4 &crop [[buffer(0)]],
                                  uint2 gid [[thread_position_in_grid]]) {
            uint hw = dstUV.get_width(), hh = dstUV.get_height();
            if (gid.x >= hw || gid.y >= hh) return;
            uint x0 = gid.x * 2u, y0 = gid.y * 2u;
            float invW = 1.0 / float(dstY.get_width());
            float invH = 1.0 / float(dstY.get_height());
            constexpr sampler smp(filter::linear, address::clamp_to_edge);
            float2 uv00 = float2(crop.x + (float(x0) + 0.5) * invW * crop.z, crop.y + (float(y0) + 0.5) * invH * crop.w);
            float2 uv10 = float2(crop.x + (float(x0 + 1u) + 0.5) * invW * crop.z, crop.y + (float(y0) + 0.5) * invH * crop.w);
            float2 uv01 = float2(crop.x + (float(x0) + 0.5) * invW * crop.z, crop.y + (float(y0 + 1u) + 0.5) * invH * crop.w);
            float2 uv11 = float2(crop.x + (float(x0 + 1u) + 0.5) * invW * crop.z, crop.y + (float(y0 + 1u) + 0.5) * invH * crop.w);
            dstY.write(float4(srcY.sample(smp, uv00).r, 0, 0, 1), uint2(x0, y0));
            dstY.write(float4(srcY.sample(smp, uv10).r, 0, 0, 1), uint2(x0 + 1u, y0));
            dstY.write(float4(srcY.sample(smp, uv01).r, 0, 0, 1), uint2(x0, y0 + 1u));
            dstY.write(float4(srcY.sample(smp, uv11).r, 0, 0, 1), uint2(x0 + 1u, y0 + 1u));
            float2 uvC = float2(crop.x + (float(x0) + 1.0) * invW * crop.z, crop.y + (float(y0) + 1.0) * invH * crop.w);
            float2 c = srcUV.sample(smp, uvC).rg;
            dstUV.write(float4(c.x, c.y, 0, 1), gid);
        }
        kernel void rec_bgra_crop(texture2d<float, access::sample> src [[texture(0)]],
                                  texture2d<float, access::write> dstY [[texture(1)]],
                                  texture2d<float, access::write> dstUV [[texture(2)]],
                                  constant float4 &crop [[buffer(0)]],
                                  uint2 gid [[thread_position_in_grid]]) {
            uint hw = dstUV.get_width(), hh = dstUV.get_height();
            if (gid.x >= hw || gid.y >= hh) return;
            uint x0 = gid.x * 2u, y0 = gid.y * 2u;
            float invW = 1.0 / float(dstY.get_width());
            float invH = 1.0 / float(dstY.get_height());
            constexpr sampler smp(filter::linear, address::clamp_to_edge);
            float2 uv00 = float2(crop.x + (float(x0) + 0.5) * invW * crop.z, crop.y + (float(y0) + 0.5) * invH * crop.w);
            float2 uv10 = float2(crop.x + (float(x0 + 1u) + 0.5) * invW * crop.z, crop.y + (float(y0) + 0.5) * invH * crop.w);
            float2 uv01 = float2(crop.x + (float(x0) + 0.5) * invW * crop.z, crop.y + (float(y0 + 1u) + 0.5) * invH * crop.w);
            float2 uv11 = float2(crop.x + (float(x0 + 1u) + 0.5) * invW * crop.z, crop.y + (float(y0 + 1u) + 0.5) * invH * crop.w);
            float3 c00 = src.sample(smp, uv00).rgb;
            float3 c10 = src.sample(smp, uv10).rgb;
            float3 c01 = src.sample(smp, uv01).rgb;
            float3 c11 = src.sample(smp, uv11).rgb;
            dstY.write(float4(recRgbToY709(c00), 0, 0, 1), uint2(x0, y0));
            dstY.write(float4(recRgbToY709(c10), 0, 0, 1), uint2(x0 + 1u, y0));
            dstY.write(float4(recRgbToY709(c01), 0, 0, 1), uint2(x0, y0 + 1u));
            dstY.write(float4(recRgbToY709(c11), 0, 0, 1), uint2(x0 + 1u, y0 + 1u));
            float2 uv = recRgbToUV709((c00 + c10 + c01 + c11) * 0.25);
            dstUV.write(float4(uv.x, uv.y, 0, 1), gid);
        }
        // Blends premultiplied RGBA8 HUD overlay at top-left offset (ox, oy) onto Rec.709 NV12
        kernel void rec_hud_blend(texture2d<float, access::read> hud [[texture(0)]],
                                  texture2d<float, access::read_write> dstY [[texture(1)]],
                                  texture2d<float, access::read_write> dstUV [[texture(2)]],
                                  constant uint2 &offset [[buffer(0)]],
                                  uint2 gid [[thread_position_in_grid]]) {
            uint hw = hud.get_width() / 2u, hh = hud.get_height() / 2u;
            if (gid.x >= hw || gid.y >= hh) return;
            uint sx = gid.x * 2u, sy = gid.y * 2u;
            uint dx = offset.x + sx, dy = offset.y + sy;
            if (dx + 1u >= dstY.get_width() || dy + 1u >= dstY.get_height()) return;
            float4 h00 = hud.read(uint2(sx, sy));
            float4 h10 = hud.read(uint2(sx + 1u, sy));
            float4 h01 = hud.read(uint2(sx, sy + 1u));
            float4 h11 = hud.read(uint2(sx + 1u, sy + 1u));
            float aSum = h00.a + h10.a + h01.a + h11.a;
            if (aSum < 0.002) return;
            if (h00.a > 0.001) {
                float3 rgb = clamp(h00.rgb / h00.a, 0.0, 1.0);
                float yBg = dstY.read(uint2(dx, dy)).r;
                dstY.write(float4(mix(yBg, recRgbToY709(rgb), h00.a), 0, 0, 1), uint2(dx, dy));
            }
            if (h10.a > 0.001) {
                float3 rgb = clamp(h10.rgb / h10.a, 0.0, 1.0);
                float yBg = dstY.read(uint2(dx + 1u, dy)).r;
                dstY.write(float4(mix(yBg, recRgbToY709(rgb), h10.a), 0, 0, 1), uint2(dx + 1u, dy));
            }
            if (h01.a > 0.001) {
                float3 rgb = clamp(h01.rgb / h01.a, 0.0, 1.0);
                float yBg = dstY.read(uint2(dx, dy + 1u)).r;
                dstY.write(float4(mix(yBg, recRgbToY709(rgb), h01.a), 0, 0, 1), uint2(dx, dy + 1u));
            }
            if (h11.a > 0.001) {
                float3 rgb = clamp(h11.rgb / h11.a, 0.0, 1.0);
                float yBg = dstY.read(uint2(dx + 1u, dy + 1u)).r;
                dstY.write(float4(mix(yBg, recRgbToY709(rgb), h11.a), 0, 0, 1), uint2(dx + 1u, dy + 1u));
            }
            float aAvg = aSum * 0.25;
            float3 rgbPremul = (h00.rgb + h10.rgb + h01.rgb + h11.rgb) * 0.25;
            float3 rgbAvg = clamp(rgbPremul / max(aAvg, 1e-4), 0.0, 1.0);
            uint2 uvPos = uint2(dx / 2u, dy / 2u);
            float2 uvBg = dstUV.read(uvPos).rg;
            float2 uvOut = mix(uvBg, recRgbToUV709(rgbAvg), aAvg);
            dstUV.write(float4(uvOut.x, uvOut.y, 0, 1), uvPos);
        }
        """
        do {
            let lib = try dev.makeLibrary(source: src, options: nil)
            nv12CropPipe = try dev.makeComputePipelineState(function: lib.makeFunction(name: "rec_nv12_crop")!)
            bgraCropPipe = try dev.makeComputePipelineState(function: lib.makeFunction(name: "rec_bgra_crop")!)
            hudBlendPipe = try dev.makeComputePipelineState(function: lib.makeFunction(name: "rec_hud_blend")!)
            mtlDevice = dev; mtlQueue = q; mtlCache = c
            return true
        } catch {
            print("[rec] Metal shader error: \(error)")
            return false
        }
    }

    private func computeLayout(srcW: Int, srcH: Int, config: Config) -> (w: Int, h: Int, crop: SIMD4<Float>) {
        let eyeW = max(16, srcW / 2)
        let eyeH = max(16, srcH)
        let eyeAspect = Double(eyeW) / Double(eyeH)
        let sbsAspect = Double(srcW) / Double(srcH)
        let target169 = 16.0 / 9.0

        func crop169(uStart: Float) -> SIMD4<Float> {
            if eyeAspect < target169 {
                let vSpan = Float(min(1.0, eyeAspect / target169))
                let v0 = (1.0 - vSpan) * 0.5
                return SIMD4<Float>(uStart, v0, 0.5, vSpan)
            } else {
                let uSpan = Float(min(0.5, 0.5 * (target169 / eyeAspect)))
                let u0 = uStart + (0.5 - uSpan) * 0.5
                return SIMD4<Float>(u0, 0.0, uSpan, 1.0)
            }
        }

        switch config.view {
        case "right":
            let crop = crop169(uStart: 0.5)
            let dims: (Int, Int) = {
                switch config.res {
                case "720p": return (1280, 720)
                case "1440p": return (2560, 1440)
                case "native":
                    let w = max(640, eyeW & ~3)
                    let h = max(360, min(eyeH, Int((Double(w) / target169).rounded())) & ~1)
                    return (w, h)
                default: return (1920, 1080)
                }
            }()
            return (dims.0, dims.1, crop)
        case "leftFull":
            let crop = SIMD4<Float>(0.0, 0.0, 0.5, 1.0)
            let dims: (Int, Int) = {
                switch config.res {
                case "720p": return (max(320, Int((720.0 * eyeAspect).rounded()) & ~3), 720)
                case "1440p": return (max(640, Int((1440.0 * eyeAspect).rounded()) & ~3), 1440)
                case "native": return (max(320, eyeW & ~3), max(320, eyeH & ~1))
                default: return (max(480, Int((1080.0 * eyeAspect).rounded()) & ~3), 1080)
                }
            }()
            return (dims.0, dims.1, crop)
        case "sbs":
            let crop = SIMD4<Float>(0.0, 0.0, 1.0, 1.0)
            let dims: (Int, Int) = {
                switch config.res {
                case "720p": return (1280, max(360, Int((1280.0 / sbsAspect).rounded()) & ~1))
                case "1440p": return (2560, max(720, Int((2560.0 / sbsAspect).rounded()) & ~1))
                case "native": return (max(640, srcW & ~3), max(360, srcH & ~1))
                default: return (1920, max(540, Int((1920.0 / sbsAspect).rounded()) & ~1))
                }
            }()
            return (dims.0, dims.1, crop)
        default: // "left" (16:9 crop)
            let crop = crop169(uStart: 0.0)
            let dims: (Int, Int) = {
                switch config.res {
                case "720p": return (1280, 720)
                case "1440p": return (2560, 1440)
                case "native":
                    let w = max(640, eyeW & ~3)
                    let h = max(360, min(eyeH, Int((Double(w) / target169).rounded())) & ~1)
                    return (w, h)
                default: return (1920, 1080)
                }
            }()
            return (dims.0, dims.1, crop)
        }
    }

    func loadConfigFile() {
        pollConfigFile(allowCommands: false)
    }

    func pollConfigFile(allowCommands: Bool = true) {
        guard configWatcher.takeDirty(),
              let data = try? Data(contentsOf: URL(fileURLWithPath: configFile)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        var pendingCmd: String? = nil
        var changed = false
        lock.lock()
        let fileRev = (obj["rev"] as? Int) ?? 0
        if fileRev > cfg.rev || (cfg.rev == 0 && fileRev == 0 && !allowCommands) {
            if let r = obj["res"] as? String, ["720p", "1080p", "1440p", "native"].contains(r), r != cfg.res { cfg.res = r; changed = true }
            if let f = obj["fps"] as? Int, [0, 30, 60].contains(f), f != cfg.fps { cfg.fps = f; changed = true }
            if let m = obj["mbps"] as? Int {
                let c = min(max(m, 10), 80)
                if c != cfg.mbps { cfg.mbps = c; changed = true }
            }
            if let v = obj["view"] as? String, ["left", "right", "leftFull", "sbs"].contains(v), v != cfg.view { cfg.view = v; changed = true }
            if let c = obj["codec"] as? String, ["h264", "hevc"].contains(c), c != cfg.codec { cfg.codec = c; changed = true }
            if let a = obj["audio"] as? Bool, a != cfg.audio { cfg.audio = a; changed = true }
            if let mc = obj["mic"] as? Bool, mc != cfg.mic { cfg.mic = mc; changed = true }
            if let hd = obj["hud"] as? Bool, hd != cfg.hud { cfg.hud = hd; changed = true }
            if let d = obj["dir"] as? String, d != cfg.dir { cfg.dir = d; changed = true }
            cfg.rev = fileRev
        }
        let fileCmdRev = (obj["cmdRev"] as? Int) ?? 0
        if allowCommands && fileCmdRev > cfg.cmdRev {
            cfg.cmdRev = fileCmdRev
            pendingCmd = obj["cmd"] as? String
        } else if !allowCommands && fileCmdRev > cfg.cmdRev {
            cfg.cmdRev = fileCmdRev
        }
        lock.unlock()

        if let cmd = pendingCmd {
            if cmd == "start" {
                start(gameName: currentGameName())
            } else if cmd == "stop" {
                stop()
            }
        } else if changed {
            onRequestResend()
        }
    }

    private func writeConfigFileLocked() {
        let obj: [String: Any] = [
            "res": cfg.res,
            "fps": cfg.fps,
            "mbps": cfg.mbps,
            "view": cfg.view,
            "codec": cfg.codec,
            "audio": cfg.audio,
            "mic": cfg.mic,
            "hud": cfg.hud,
            "dir": cfg.dir,
            "rev": cfg.rev,
            "cmdRev": cfg.cmdRev
        ]
        if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) {
            try? d.write(to: URL(fileURLWithPath: configFile), options: .atomic)
        }
    }

    private func currentGameName() -> String {
        let n = GameProfiles.shared.current
        return n.isEmpty ? "ObeliskVR" : n
    }

    func applyFromQuest(action: String?, res: String?, fps: Int?, mbps: Int?, view: String?, codec: String?, audio: Bool?, mic: Bool?, hud: Bool? = nil) {
        var changed = false
        lock.lock()
        if let r = res, ["720p", "1080p", "1440p", "native"].contains(r), r != cfg.res { cfg.res = r; changed = true }
        if let f = fps, [0, 30, 60].contains(f), f != cfg.fps { cfg.fps = f; changed = true }
        if let m = mbps {
            let clamped = min(max(m, 10), 80)
            if clamped != cfg.mbps { cfg.mbps = clamped; changed = true }
        }
        if let v = view, ["left", "right", "leftFull", "sbs"].contains(v), v != cfg.view { cfg.view = v; changed = true }
        if let c = codec, ["h264", "hevc"].contains(c), c != cfg.codec { cfg.codec = c; changed = true }
        if let a = audio, a != cfg.audio { cfg.audio = a; changed = true }
        if let mc = mic, mc != cfg.mic { cfg.mic = mc; changed = true }
        if let hd = hud, hd != cfg.hud { cfg.hud = hd; changed = true }
        if changed {
            cfg.rev += 1
            writeConfigFileLocked()
        }
        lock.unlock()

        if let action {
            if action == "start" {
                start(gameName: currentGameName())
                return
            } else if action == "stop" {
                stop()
                return
            } else if action == "toggle" {
                if isRecording { stop() } else { start(gameName: currentGameName()) }
                return
            }
        }
        if changed {
            notifyHostAndQuest()
        }
    }

    func start(gameName: String) {
        guard isGameActive() else {
            lock.lock()
            lastError = "Start a VR game first"
            lock.unlock()
            notifyHostAndQuest()
            return
        }
        lock.lock()
        if active || starting { lock.unlock(); return }
        starting = true
        stopping = false
        active = true
        activeGameName = gameName.isEmpty ? "ObeliskVR" : gameName
        startNs = DispatchTime.now().uptimeNanoseconds
        lastElapsedSec = 0
        lastError = ""
        let dirPath = cfg.resolvedDir
        let c = cfg
        lock.unlock()

        micLock.lock(); micRing.removeAll(keepingCapacity: true); micLock.unlock()

        do {
            try FileManager.default.createDirectory(atPath: dirPath, withIntermediateDirectories: true)
        } catch {
            lock.lock()
            active = false; starting = false
            lastError = "Cannot create folder: \(error.localizedDescription)"
            lock.unlock()
            print("[rec] \(lastError)")
            notifyHostAndQuest()
            return
        }

        recQueue.async { [self] in
            self.writer = nil
            self.videoInput = nil
            self.videoAdaptor = nil
            self.audioInput = nil
            self.activeUrl = nil
            self.outW = 0; self.outH = 0
            self.nextFrameDueNs = 0
            self.lastVideoPtsTicks = -1
            self.videoFramesWritten = 0
            self.sessionStarted = false
            self.writerStartNs = 0
            self.audioNextSample = -1
            self.audioTimescale = 0
            self.audioFormatDesc = nil
            self.writerFailedLogged = false
            self.lock.lock()
            self.starting = false
            self.lock.unlock()
            print("[rec] Recording armed: \(c.res) · \(c.fps == 0 ? "Native" : "\(c.fps)") fps · \(c.mbps) Mbps · \(c.view) · \(c.codec.uppercased()) → \(dirPath)")
            self.notifyHostAndQuest()
        }
    }

    func stop() {
        lock.lock()
        if !active || stopping { lock.unlock(); return }
        stopping = true
        lock.unlock()
        notifyHostAndQuest()

        recQueue.async { [self] in
            self.finishWritingLocked()
        }
    }

    func stopSync() {
        lock.lock()
        let wasActive = active && !stopping
        if wasActive { stopping = true }
        lock.unlock()
        guard wasActive else { return }
        let sem = DispatchSemaphore(value: 0)
        recQueue.async { [self] in
            self.finishWritingLocked(done: { sem.signal() })
        }
        _ = sem.wait(timeout: .now() + 3.0)
    }

    private static func describeError(_ err: Error?) -> String {
        guard let e = err as NSError? else { return "Recording failed" }
        var parts = ["\(e.localizedDescription) (\(e.domain) \(e.code))"]
        if let reason = e.localizedFailureReason, !reason.isEmpty { parts.append(reason) }
        if let under = e.userInfo[NSUnderlyingErrorKey] as? NSError {
            parts.append("underlying: \(under.domain) \(under.code)")
        }
        return parts.joined(separator: " · ")
    }

    private func finishWritingLocked(done: (() -> Void)? = nil) {
        let w = writer
        let vi = videoInput
        let ai = audioInput
        let url = activeUrl
        let frames = videoFramesWritten
        writer = nil; videoInput = nil; videoAdaptor = nil; audioInput = nil; activeUrl = nil
        sessionStarted = false
        audioFormatDesc = nil
        if let cache = mtlCache { CVMetalTextureCacheFlush(cache, 0) }

        guard let w, let url else {
            lock.lock()
            active = false; stopping = false; starting = false; lastElapsedSec = -1
            lock.unlock()
            notifyHostAndQuest()
            done?()
            return
        }

        if w.status == .failed {
            let errMsg = Self.describeError(w.error)
            print("[rec] Writer already failed before finish: \(errMsg)")
            try? FileManager.default.removeItem(at: url)
            lock.lock()
            active = false; stopping = false; starting = false; lastElapsedSec = -1
            lastError = errMsg
            lock.unlock()
            notifyHostAndQuest()
            done?()
            return
        }

        vi?.markAsFinished()
        ai?.markAsFinished()
        w.finishWriting { [self] in
            var savedPath = ""
            var errMsg = ""
            if w.status == .completed && frames > 0 {
                savedPath = url.path
                print("[rec] Saved \(frames) frames → \(savedPath)")
            } else {
                errMsg = frames == 0 ? "No video frames captured" : Self.describeError(w.error)
                print("[rec] Finish error: \(errMsg)")
                try? FileManager.default.removeItem(at: url)
            }
            self.lock.lock()
            self.active = false
            self.stopping = false
            self.starting = false
            self.lastElapsedSec = -1
            if !savedPath.isEmpty { self.lastFile = savedPath; self.lastError = "" }
            else if !errMsg.isEmpty { self.lastError = errMsg }
            self.lock.unlock()
            self.notifyHostAndQuest()
            done?()
        }
    }

    func onGameActive(_ isGameActive: Bool) {
        if !isGameActive && isRecording {
            print("[rec] VR game ended — finalizing recording")
            stop()
        }
    }

    func tick() {
        lock.lock()
        guard active && !stopping && startNs > 0 else { lock.unlock(); return }
        let elapsed = Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000_000)
        let shouldNotify = elapsed != lastElapsedSec
        if shouldNotify { lastElapsedSec = elapsed }
        lock.unlock()
        if shouldNotify {
            notifyHostAndQuest()
        }
    }

    func statusDict() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        let elapsed = (active && !stopping && startNs > 0) ? Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000_000) : 0
        return [
            "active": active && !stopping,
            "elapsed": elapsed,
            "res": cfg.res,
            "fps": cfg.fps,
            "mbps": cfg.mbps,
            "view": cfg.view,
            "codec": cfg.codec,
            "audio": cfg.audio,
            "mic": cfg.mic,
            "hud": cfg.hud,
            "dir": cfg.resolvedDir,
            "lastFile": lastFile,
            "lastName": lastFile.isEmpty ? "" : (lastFile as NSString).lastPathComponent,
            "error": lastError,
            "rev": cfg.rev
        ]
    }

    private func notifyHostAndQuest() {
        var payload = statusDict()
        payload["qvb"] = "rec"
        toHost(payload)
        onRequestResend()
    }

    private func setupWriterIfNeeded(srcW: Int, srcH: Int, nowNs: UInt64) -> Bool {
        if writer != nil { return true }
        lock.lock()
        let c = cfg
        let gName = activeGameName
        lock.unlock()

        let layout = computeLayout(srcW: srcW, srcH: srcH, config: c)
        outW = layout.w; outH = layout.h

        let cleanGame = gName.replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let fname = "\(cleanGame.isEmpty ? "ObeliskVR" : cleanGame)_\(df.string(from: Date())).mp4"
        let url = URL(fileURLWithPath: c.resolvedDir).appendingPathComponent(fname)
        try? FileManager.default.removeItem(at: url)

        do {
            let w = try AVAssetWriter(outputURL: url, fileType: .mp4)
            w.shouldOptimizeForNetworkUse = false

            let effFps = c.fps > 0 ? c.fps : max(30, FPS)
            var comp: [String: Any] = [
                AVVideoAverageBitRateKey: c.mbps * 1_000_000,
                AVVideoMaxKeyFrameIntervalKey: max(30, effFps * 2),
                AVVideoExpectedSourceFrameRateKey: effFps
            ]
            if c.codec != "hevc" {
                comp[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
            }
            let vSettings: [String: Any] = [
                AVVideoCodecKey: c.codec == "hevc" ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
                AVVideoWidthKey: outW,
                AVVideoHeightKey: outH,
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                ],
                AVVideoCompressionPropertiesKey: comp
            ]
            let vi = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
            vi.expectsMediaDataInRealTime = true
            let poolAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: outW,
                kCVPixelBufferHeightKey as String: outH,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ]
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vi, sourcePixelBufferAttributes: poolAttrs)
            guard w.canAdd(vi) else { throw NSError(domain: "VRRecorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot add video track"]) }
            w.add(vi)

            var ai: AVAssetWriterInput? = nil
            if c.audio || c.mic {
                let aSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48000,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 192_000
                ]
                let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
                aIn.expectsMediaDataInRealTime = true
                if w.canAdd(aIn) { w.add(aIn); ai = aIn }
            }

            guard w.startWriting() else {
                throw w.error ?? NSError(domain: "VRRecorder", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to start AVAssetWriter"])
            }
            w.startSession(atSourceTime: .zero)
            self.writer = w
            self.videoInput = vi
            self.videoAdaptor = adaptor
            self.audioInput = ai
            self.activeUrl = url
            self.sessionStarted = true
            self.writerStartNs = nowNs
            self.lock.lock()
            self.startNs = nowNs
            self.lock.unlock()
            print("[rec] Writing \(outW)x\(outH) \(c.codec.uppercased()) \(c.mbps) Mbps → \(url.path)")
            return true
        } catch {
            print("[rec] Failed to initialize writer: \(error)")
            lock.lock()
            active = false; stopping = false; starting = false
            lastError = error.localizedDescription
            lock.unlock()
            notifyHostAndQuest()
            return false
        }
    }

    private func shouldCaptureFrame(nowNs: UInt64, targetFps: Int) -> Bool {
        if targetFps <= 0 { return true }
        let periodNs = UInt64(1_000_000_000 / targetFps)
        if nextFrameDueNs == 0 {
            nextFrameDueNs = nowNs + periodNs
            return true
        }
        if nowNs + 1_500_000 < nextFrameDueNs { return false }
        nextFrameDueNs += periodNs
        if nowNs > nextFrameDueNs + periodNs * 2 {
            nextFrameDueNs = nowNs + periodNs
        }
        return true
    }

    private func attachRec709(_ pb: CVPixelBuffer) {
        tagRec709(pb)
    }

    private func drawCTLine(_ text: String, font: CTFont, color: CGColor, in ctx: CGContext, x: CGFloat, y: CGFloat) {
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color
        ]
        let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrStr)
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, ctx)
    }

    /// Renders the glassmorphic VR performance HUD pill into `hudTex` at most every 500 ms (0 per-frame CPU cost).
    private func refreshHudTextureIfNeeded(videoW: Int, videoH: Int, nowNs: UInt64) -> MTLTexture? {
        guard let dev = mtlDevice else { return nil }
        let scale = max(0.65, min(1.6, Double(videoH) / 1080.0))
        let w = min(max(360, Int((640.0 * scale).rounded()) & ~3), max(64, (videoW - 32) & ~3))
        let h = max(72, Int((110.0 * scale).rounded()) & ~1)
        let sizeChanged = hudTex == nil || hudW != w || hudH != h
        if !sizeChanged && nowNs > lastHudDrawNs && nowNs - lastHudDrawNs < 500_000_000 {
            return hudTex
        }
        if sizeChanged {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
            td.usage = [.shaderRead]
            td.storageMode = .shared
            hudTex = dev.makeTexture(descriptor: td)
            hudW = w; hudH = h
        }
        guard let tex = hudTex else { return nil }
        lastHudDrawNs = nowNs

        let cs = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: info.rawValue) else {
            return tex
        }
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)

        let fw = CGFloat(w), fh = CGFloat(h), sc = CGFloat(scale)
        let rad = 14.0 * sc
        let cardRect = CGRect(x: 1, y: 1, width: fw - 2, height: fh - 2)
        let path = CGPath(roundedRect: cardRect, cornerWidth: rad, cornerHeight: rad, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(CGColor(colorSpace: cs, components: [0.05, 0.06, 0.09, 0.78])!)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.18])!)
        ctx.setLineWidth(max(1.0, 1.25 * sc))
        ctx.strokePath()

        let d = Perf.shared.hudData()
        lock.lock(); let gName = activeGameName; lock.unlock()
        let linkStr = (d.usb ? "USB-C" : "Wi-Fi") + " " + (d.transport == "udp" ? "UDP+FEC" : "TCP")
        let upStr = d.sgsr ? "Quest SGSR" : "MetalFX"
        let headerTitle = (gName.isEmpty || gName == "ObeliskVR") ? "OBELISK FX VR" : "OBELISK FX VR  ·  \(gName)"
        let line1 = "\(headerTitle)  ·  \(linkStr)  ·  \(upStr)"
        let qFpsStr = d.questFps > 0 ? "\(d.questFps)" : "\(d.hz)"
        let line2 = "Game \(d.gameFps) fps   ·   Quest \(qFpsStr) fps   ·   \(d.latMs) ms   ·   \(d.mbps) Mbps"
        let line3 = String(format: "Mac %.1f ms (GPU %.1f · Enc %.1f)   ·   Quest Net %.1f · Dec %.1f ms",
                           d.gameMs, d.macGpuMs, d.encMs, d.netMs, d.decMs)

        // Accent dot in top-left of card
        let dotR = 4.2 * sc
        let padX = 16.0 * sc
        let yTop = fh - 26.0 * sc
        ctx.setFillColor(CGColor(colorSpace: cs, components: [0.46, 0.72, 1.0, 0.98])!)
        ctx.fillEllipse(in: CGRect(x: padX, y: yTop + 1.5 * sc, width: dotR * 2, height: dotR * 2))

        let fontSmall = CTFontCreateWithName("SFProText-Semibold" as CFString, 12.5 * sc, nil)
        let fontMain = CTFontCreateWithName("Menlo-Bold" as CFString, 18.0 * sc, nil)
        let fontSub = CTFontCreateWithName("Menlo-Regular" as CFString, 12.5 * sc, nil)

        let colAccent = CGColor(colorSpace: cs, components: [0.76, 0.86, 1.0, 0.95])!
        let colWhite = CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.98])!
        let colSub = CGColor(colorSpace: cs, components: [0.78, 0.81, 0.87, 0.88])!

        drawCTLine(line1, font: fontSmall, color: colAccent, in: ctx, x: padX + dotR * 2 + 8.0 * sc, y: yTop)
        drawCTLine(line2, font: fontMain, color: colWhite, in: ctx, x: padX, y: fh - 58.0 * sc)
        drawCTLine(line3, font: fontSub, color: colSub, in: ctx, x: padX, y: fh - 86.0 * sc)

        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: pixels, bytesPerRow: w * 4)
        return tex
    }

    private func encodeHudOverlay(on cb: MTLCommandBuffer, dstY: MTLTexture, dstUV: MTLTexture, videoW: Int, videoH: Int, nowNs: UInt64) {
        guard let pipe = hudBlendPipe, let hud = refreshHudTextureIfNeeded(videoW: videoW, videoH: videoH, nowNs: nowNs),
              let ce = cb.makeComputeCommandEncoder() else { return }
        let pad = max(12, Int((Double(videoH) * 0.022).rounded()) & ~1)
        var offset = SIMD2<UInt32>(UInt32(pad), UInt32(pad))
        ce.setComputePipelineState(pipe)
        ce.setTexture(hud, index: 0)
        ce.setTexture(dstY, index: 1)
        ce.setTexture(dstUV, index: 2)
        ce.setBytes(&offset, length: MemoryLayout<SIMD2<UInt32>>.size, index: 0)
        ce.dispatchThreads(MTLSize(width: hud.width / 2, height: hud.height / 2, depth: 1),
                           threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        ce.endEncoding()
    }

    /// Normal non-foveated path: runs 100% asynchronously on recQueue with its own Metal command buffer.
    func submitPixelBuffer(_ srcPb: CVPixelBuffer) {
        guard isRecording else { return }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        recQueue.async { [self] in
            guard self.isRecording else { return }
            self.lock.lock(); let c = self.cfg; self.lock.unlock()
            guard self.shouldCaptureFrame(nowNs: nowNs, targetFps: c.fps) else { return }
            guard self.ensureMetal(), let mq = self.mtlQueue, let cache = self.mtlCache else { return }
            let srcW = CVPixelBufferGetWidth(srcPb), srcH = CVPixelBufferGetHeight(srcPb)
            guard srcW > 0, srcH > 0, self.setupWriterIfNeeded(srcW: srcW, srcH: srcH, nowNs: nowNs) else { return }
            guard let vi = self.videoInput, vi.isReadyForMoreMediaData,
                  let adaptor = self.videoAdaptor, let pool = adaptor.pixelBufferPool else { return }

            var dstOpt: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dstOpt) == kCVReturnSuccess, let dstPb = dstOpt else { return }
            self.attachRec709(dstPb)

            let writeAttrs = [kCVMetalTextureUsage as String: (MTLTextureUsage.shaderRead.rawValue | MTLTextureUsage.shaderWrite.rawValue)] as CFDictionary
            var dY: CVMetalTexture?, dUV: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, dstPb, writeAttrs, .r8Unorm, self.outW, self.outH, 0, &dY) == kCVReturnSuccess,
                  CVMetalTextureCacheCreateTextureFromImage(nil, cache, dstPb, writeAttrs, .rg8Unorm, self.outW / 2, self.outH / 2, 1, &dUV) == kCVReturnSuccess,
                  let cy = dY, let cuv = dUV,
                  let ty = CVMetalTextureGetTexture(cy), let tuv = CVMetalTextureGetTexture(cuv) else { return }

            let layout = self.computeLayout(srcW: srcW, srcH: srcH, config: c)
            var crop = layout.crop
            let isNv12 = CVPixelBufferGetPixelFormatType(srcPb) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            guard let cb = mq.makeCommandBuffer(), let ce = cb.makeComputeCommandEncoder() else { return }
            var keep: [AnyObject] = [cy, cuv]

            if isNv12, let pipe = self.nv12CropPipe {
                var sY: CVMetalTexture?, sUV: CVMetalTexture?
                guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, srcPb, nil, .r8Unorm, srcW, srcH, 0, &sY) == kCVReturnSuccess,
                      CVMetalTextureCacheCreateTextureFromImage(nil, cache, srcPb, nil, .rg8Unorm, srcW / 2, srcH / 2, 1, &sUV) == kCVReturnSuccess,
                      let scy = sY, let scuv = sUV,
                      let sty = CVMetalTextureGetTexture(scy), let stuv = CVMetalTextureGetTexture(scuv) else { ce.endEncoding(); return }
                keep.append(scy); keep.append(scuv)
                ce.setComputePipelineState(pipe)
                ce.setTexture(sty, index: 0)
                ce.setTexture(stuv, index: 1)
                ce.setTexture(ty, index: 2)
                ce.setTexture(tuv, index: 3)
                ce.setBytes(&crop, length: 16, index: 0)
            } else if let pipe = self.bgraCropPipe {
                var sB: CVMetalTexture?
                guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, srcPb, nil, .bgra8Unorm, srcW, srcH, 0, &sB) == kCVReturnSuccess,
                      let scb = sB, let stb = CVMetalTextureGetTexture(scb) else { ce.endEncoding(); return }
                keep.append(scb)
                ce.setComputePipelineState(pipe)
                ce.setTexture(stb, index: 0)
                ce.setTexture(ty, index: 1)
                ce.setTexture(tuv, index: 2)
                ce.setBytes(&crop, length: 16, index: 0)
            } else {
                ce.endEncoding(); return
            }

            ce.dispatchThreads(MTLSize(width: self.outW / 2, height: self.outH / 2, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            ce.endEncoding()
            if c.hud {
                self.encodeHudOverlay(on: cb, dstY: ty, dstUV: tuv, videoW: self.outW, videoH: self.outH, nowNs: nowNs)
            }
            cb.commit()
            cb.waitUntilCompleted()
            withExtendedLifetime(keep) { }
            guard cb.status != .error else { return }
            self.appendVideoBuffer(dstPb, nowNs: nowNs)
        }
    }

    /// Foveated encoding path: crops linear fullTex before foveation on the same Metal command buffer, then appends on recQueue.
    func encodeLinearBgra(_ fullTex: MTLTexture, on cb: MTLCommandBuffer) -> (() -> Void)? {
        guard isRecording, ensureMetal(), let cache = mtlCache, let pipe = bgraCropPipe else { return nil }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        var prepared: (CVPixelBuffer, Int, Int, SIMD4<Float>, Bool)? = nil
        recQueue.sync {
            guard self.isRecording else { return }
            self.lock.lock(); let c = self.cfg; self.lock.unlock()
            guard self.shouldCaptureFrame(nowNs: nowNs, targetFps: c.fps) else { return }
            guard self.setupWriterIfNeeded(srcW: fullTex.width, srcH: fullTex.height, nowNs: nowNs) else { return }
            guard let vi = self.videoInput, vi.isReadyForMoreMediaData,
                  let adaptor = self.videoAdaptor, let pool = adaptor.pixelBufferPool else { return }
            var dstOpt: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dstOpt) == kCVReturnSuccess, let dstPb = dstOpt else { return }
            self.attachRec709(dstPb)
            let layout = self.computeLayout(srcW: fullTex.width, srcH: fullTex.height, config: c)
            prepared = (dstPb, self.outW, self.outH, layout.crop, c.hud)
        }
        guard let (dstPb, w, h, cropVal, wantHud) = prepared else { return nil }
        let writeAttrs = [kCVMetalTextureUsage as String: (MTLTextureUsage.shaderRead.rawValue | MTLTextureUsage.shaderWrite.rawValue)] as CFDictionary
        var dY: CVMetalTexture?, dUV: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, dstPb, writeAttrs, .r8Unorm, w, h, 0, &dY) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, dstPb, writeAttrs, .rg8Unorm, w / 2, h / 2, 1, &dUV) == kCVReturnSuccess,
              let cy = dY, let cuv = dUV,
              let ty = CVMetalTextureGetTexture(cy), let tuv = CVMetalTextureGetTexture(cuv),
              let ce = cb.makeComputeCommandEncoder() else { return nil }
        var crop = cropVal
        ce.setComputePipelineState(pipe)
        ce.setTexture(fullTex, index: 0)
        ce.setTexture(ty, index: 1)
        ce.setTexture(tuv, index: 2)
        ce.setBytes(&crop, length: 16, index: 0)
        ce.dispatchThreads(MTLSize(width: w / 2, height: h / 2, depth: 1),
                           threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        ce.endEncoding()
        if wantHud {
            recQueue.sync {
                self.encodeHudOverlay(on: cb, dstY: ty, dstUV: tuv, videoW: w, videoH: h, nowNs: nowNs)
            }
        }
        return { [self] in
            withExtendedLifetime((cy, cuv)) { }
            self.recQueue.async {
                guard self.isRecording else { return }
                self.appendVideoBuffer(dstPb, nowNs: nowNs)
            }
        }
    }

    private func appendVideoBuffer(_ pb: CVPixelBuffer, nowNs: UInt64) {
        guard let w = writer, w.status == .writing,
              let vi = videoInput, vi.isReadyForMoreMediaData,
              let adaptor = videoAdaptor, sessionStarted else {
            if let w = writer, w.status == .failed, !writerFailedLogged {
                writerFailedLogged = true
                print("[rec] Video append skipped — writer failed: \(Self.describeError(w.error))")
            }
            return
        }
        let relNs = nowNs > writerStartNs ? (nowNs - writerStartNs) : 0
        // Use standard 60000 timescale (16.6 us resolution, 32-bit MP4 safe for 19+ hours)
        var ticks = Int64((Double(relNs) * 60000.0 / 1_000_000_000.0).rounded())
        if lastVideoPtsTicks >= 0 && ticks <= lastVideoPtsTicks {
            ticks = lastVideoPtsTicks + 1
        }
        lastVideoPtsTicks = ticks
        let pts = CMTime(value: ticks, timescale: 60000)
        if adaptor.append(pb, withPresentationTime: pts) {
            videoFramesWritten += 1
            if videoFramesWritten % 60 == 0, let cache = mtlCache {
                CVMetalTextureCacheFlush(cache, 0)
            }
        } else if !writerFailedLogged {
            writerFailedLogged = true
            print("[rec] Video append returned false (status=\(w.status.rawValue)): \(Self.describeError(w.error))")
        }
    }

    func feedMicAudio(_ data: Data) {
        guard wantsMicAudio else { return }
        let n = data.count / 2
        guard n > 0 else { return }
        var mono = [Int16](repeating: 0, count: n)
        _ = mono.withUnsafeMutableBytes { data.copyBytes(to: $0) }

        lock.lock(); let wantGame = cfg.audio; lock.unlock()
        if wantGame {
            micLock.lock()
            micRing.append(contentsOf: mono)
            if micRing.count > 24000 { micRing.removeFirst(micRing.count - 24000) }
            micLock.unlock()
        } else {
            // Mic-only recording: duplicate mono to stereo and append directly
            var stereo = [Int16](repeating: 0, count: n * 2)
            for i in 0..<n { stereo[i * 2] = mono[i]; stereo[i * 2 + 1] = mono[i] }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            recQueue.async { [self] in self.appendAudioPCM(stereo, sampleRate: 48000, nowNs: nowNs) }
        }
    }

    func feedGameAudio(_ samples: ArraySlice<Int16>, sampleRate: Double) {
        let count = samples.count
        guard wantsGameAudio, count >= 2 else { return }
        var stereo = Array(samples)
        let frames = count / 2
        lock.lock(); let mixMic = cfg.mic; lock.unlock()
        if mixMic {
            micLock.lock()
            let avail = min(frames, micRing.count)
            if avail > 0 {
                for i in 0..<avail {
                    let m = Int32(micRing[i])
                    let l = max(-32768, min(32767, Int32(stereo[i * 2]) + m))
                    let r = max(-32768, min(32767, Int32(stereo[i * 2 + 1]) + m))
                    stereo[i * 2] = Int16(l)
                    stereo[i * 2 + 1] = Int16(r)
                }
                micRing.removeFirst(avail)
            }
            micLock.unlock()
        }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        recQueue.async { [self] in self.appendAudioPCM(stereo, sampleRate: sampleRate, nowNs: nowNs) }
    }

    private func appendAudioPCM(_ stereo: [Int16], sampleRate: Double, nowNs: UInt64) {
        guard sessionStarted, let w = writer, w.status == .writing,
              let ai = audioInput, ai.isReadyForMoreMediaData else { return }
        let frames = stereo.count / 2
        let sr = Int32(sampleRate.rounded())
        guard frames > 0, sr >= 8000 else { return }

        // Lock audio format & timescale on first audio buffer so CMFormatDescription never changes mid-clip
        if audioTimescale == 0 {
            var asbd = AudioStreamBasicDescription(
                mSampleRate: Double(sr),
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4,
                mChannelsPerFrame: 2,
                mBitsPerChannel: 16,
                mReserved: 0
            )
            var fmt: CMAudioFormatDescription?
            guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt) == noErr,
                  let formatDesc = fmt else { return }
            audioTimescale = sr
            audioFormatDesc = formatDesc
        }
        guard sr == audioTimescale, let formatDesc = audioFormatDesc else { return }

        // Exact integer sample-counter PTS: zero IEEE-754 rounding overlap ever!
        let wallSec = max(0.0, Double(nowNs > writerStartNs ? (nowNs - writerStartNs) : 0) / 1e9)
        let wallSample = Int64((wallSec * Double(audioTimescale)).rounded())
        let startSample: Int64
        if audioNextSample < 0 {
            startSample = max(0, wallSample)
        } else if wallSample > audioNextSample + Int64(audioTimescale / 5) {
            // Real silence/pause gap (>200 ms): re-anchor forward cleanly without overlap
            startSample = wallSample
        } else {
            startSample = audioNextSample
        }
        audioNextSample = startSample + Int64(frames)

        let byteCount = frames * 4
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: byteCount, flags: 0, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let bb = block else { return }
        let copySt = stereo.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: byteCount)
        }
        guard copySt == kCMBlockBufferNoErr else { return }

        var sbuf: CMSampleBuffer?
        let pts = CMTime(value: startSample, timescale: audioTimescale)
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: formatDesc,
            sampleCount: frames,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sbuf
        ) == noErr, let sb = sbuf else { return }
        if !ai.append(sb), !writerFailedLogged {
            writerFailedLogged = true
            print("[rec] Audio append returned false (status=\(w.status.rawValue)): \(Self.describeError(w.error))")
        }
    }
}

// MARK: - Micrófono del visor
/// Lo que manda el micrófono del Quest (PCM de 16 bits, 48 kHz, mono) sale por «VRmin Mic»: se escribe en su salida
/// oculta (VRminMic_2_UID) y los juegos lo escuchan en su entrada (VRminMic_UID). Mientras hay un juego VR abierto y
/// está activado (VR_MIC=quest o mic-toggle.txt=1), cambia temporalmente la entrada predeterminada de macOS a
/// «VRmin Mic» para que juegos en Linux VM (VRChat) y Wine usen el micrófono del visor, y la restaura al salir.
final class MicOut {
    static let shared = MicOut()
    private static let toggleCache = WatchedFileCache<Bool>(
        path: "mic-toggle.txt", initial: env["VR_MIC"] == "quest"
    ) { txt, _ in
        if let txt {
            return txt.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        }
        return env["VR_MIC"] == "quest"
    }
    static var isEnabled: Bool { toggleCache.get() }
    static func invalidateToggleCache() { toggleCache.invalidate() }
    private let lock = NSLock()
    private var ring = [Int16](repeating: 0, count: 48000)   // (1 s)
    private var rd = 0, wr = 0, count = 0, primed = false, started = false, failed = false
    private var cuts = 0, droppedMs = 0, lastStat = Date()
    private var q: AudioQueueRef?
    private let aq = DispatchQueue(label: "mic", qos: .userInteractive)
    private var savedInputDevice: AudioDeviceID?
    private var routedActive = false
    private var hasLegacyMicDevice = false
    private let shmRingFrames = 4096
    private let shmTotalBytes = 64 + 4096 * 2
    private var shmFd: Int32 = -1
    private var shmBase: UnsafeMutableRawPointer? = nil
    private var shmWriteFrames: UInt64 = 0
    private let useLegacyAudioQueue = env["OBELISK_VR_MIC_LEGACY"] == "1"
    private var sessionGen: UInt64 = 0
    private var shutDown = false

    private static func findDeviceID(uid targetUID: String) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return nil }
        for id in ids {
            var pa = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var cf: Unmanaged<CFString>?
            var sz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectGetPropertyData(id, &pa, 0, nil, &sz, &cf) == noErr,
               let str = cf?.takeRetainedValue() as String?, str == targetUID {
                return id
            }
        }
        return nil
    }

    private static func currentDefaultInput() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dev: AudioDeviceID = 0
        var sz = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &sz, &dev) == noErr,
              dev != 0 else { return nil }
        return dev
    }

    private static func setDefaultInput(_ dev: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = dev
        return AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
            UInt32(MemoryLayout<AudioDeviceID>.size), &id
        ) == noErr
    }

    func setSessionActive(_ active: Bool) {
        lock.lock()
        if active && shutDown {
            lock.unlock()
            return
        }
        let wasActive = routedActive
        if active {
            failed = false   // permitir reintentar si el usuario instaló VRminMic.driver mientras corría
        }
        routedActive = active
        if active && !wasActive {
            sessionGen &+= 1
            let gen = sessionGen
            lock.unlock()

            let legacyPresent = Self.findDeviceID(uid: "ObeliskVRMic_2_UID") != nil
                || Self.findDeviceID(uid: "VRminMic_2_UID") != nil
            lock.lock()
            guard routedActive && !shutDown && sessionGen == gen else {
                lock.unlock()
                return
            }
            hasLegacyMicDevice = legacyPresent
            ensureShmOpenLocked()
            setShmActiveLocked(true)
            lock.unlock()

            guard let vrMicID = Self.findDeviceID(uid: "ObeliskVRMic_UID") ?? Self.findDeviceID(uid: "VRminMic_UID") else { return }
            let cur = Self.currentDefaultInput()
            if cur != vrMicID {
                lock.lock()
                guard routedActive && !shutDown && sessionGen == gen else {
                    lock.unlock()
                    return
                }
                if savedInputDevice == nil, let cur { savedInputDevice = cur }
                lock.unlock()
                if Self.setDefaultInput(vrMicID) {
                    lock.lock()
                    let shouldUndo = !routedActive || shutDown
                    lock.unlock()
                    if shouldUndo, let cur {
                        _ = Self.setDefaultInput(cur)
                    } else {
                        print("[mic] Switched macOS input to Obelisk VR Mic (Quest headset microphone)")
                    }
                }
            }
        } else if !active && wasActive {
            sessionGen &+= 1
            setShmActiveLocked(false)
            let prevSaved = savedInputDevice
            savedInputDevice = nil
            hasLegacyMicDevice = false
            rd = 0; wr = 0; count = 0; primed = false; started = false
            let oldQ = q; q = nil
            lock.unlock()

            if let prev = prevSaved {
                _ = Self.setDefaultInput(prev)
                print("[mic] Restored previous macOS microphone input")
            }
            if let oldQ { aq.async { AudioQueueDispose(oldQ, true) } }
        } else {
            lock.unlock()
        }
    }

    func heartbeat() {
        lock.lock(); defer { lock.unlock() }
        guard routedActive, let base = shmBase else { return }
        let a64 = base.assumingMemoryBound(to: Atomic<UInt64>.self)
        a64[6].store(DispatchTime.now().uptimeNanoseconds, ordering: .releasing)
    }

    func restoreDefaultInput() {
        lock.lock()
        shutDown = true
        sessionGen &+= 1
        setShmActiveLocked(false)
        let prev = savedInputDevice
        savedInputDevice = nil
        routedActive = false
        hasLegacyMicDevice = false
        lock.unlock()
        if let prev { _ = Self.setDefaultInput(prev) }
    }

    private func ensureShmOpenLocked() {
        if shmBase != nil || useLegacyAudioQueue { return }
        let path = "/tmp/obelisk-vr-mic-\(getuid()).shm"
        var fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        if fd < 0 && errno == ELOOP {
            _ = Darwin.unlink(path)
            fd = Darwin.open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        }
        guard fd >= 0 else { return }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              fchmod(fd, 0o600) == 0 else {
            Darwin.close(fd)
            return
        }
        if ftruncate(fd, off_t(shmTotalBytes)) != 0 { Darwin.close(fd); return }
        let mapped = mmap(nil, shmTotalBytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
        guard let base = mapped, base != MAP_FAILED else { Darwin.close(fd); return }
        let u32 = base.assumingMemoryBound(to: UInt32.self)
        let a32 = base.assumingMemoryBound(to: Atomic<UInt32>.self)
        let a64 = base.assumingMemoryBound(to: Atomic<UInt64>.self)
        a32[6].store(0, ordering: .releasing)
        let prevWrite = a64[4].load(ordering: .acquiring)
        if u32[0] == 0x4D52564F && u32[1] == 1 && prevWrite < (UInt64.max / 2) {
            shmWriteFrames = prevWrite
        } else {
            shmWriteFrames = 0
            a64[4].store(0, ordering: .releasing)
            a64[5].store(0, ordering: .releasing)
            a64[7].store(0, ordering: .releasing)
        }
        u32[0] = 0x4D52564F
        u32[1] = 1
        u32[2] = 48000
        u32[3] = 1
        u32[4] = UInt32(shmRingFrames)
        u32[5] = UInt32(getpid())
        u32[7] = 0
        a64[6].store(DispatchTime.now().uptimeNanoseconds, ordering: .releasing)
        a32[6].store(1, ordering: .releasing)
        shmFd = fd
        shmBase = base
    }

    private func setShmActiveLocked(_ active: Bool) {
        guard let base = shmBase else { return }
        let a32 = base.assumingMemoryBound(to: Atomic<UInt32>.self)
        a32[6].store(active ? 1 : 0, ordering: .releasing)
        if !active {
            munmap(base, shmTotalBytes)
            Darwin.close(shmFd)
            shmBase = nil
            shmFd = -1
        }
    }

    func push(_ d: Data) {
        guard MicOut.isEnabled else { return }
        let n = d.count / 2
        guard n > 0 else { return }
        var wroteShm = false
        lock.lock()
        guard routedActive else {
            lock.unlock()
            return
        }
        ensureShmOpenLocked()
        if let base = shmBase {
            let samples = (base + 64).assumingMemoryBound(to: Int16.self)
            d.withUnsafeBytes { raw in
                for i in 0..<n {
                    samples[Int(shmWriteFrames % UInt64(shmRingFrames))] = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                    shmWriteFrames &+= 1
                }
            }
            let a64 = base.assumingMemoryBound(to: Atomic<UInt64>.self)
            a64[6].store(DispatchTime.now().uptimeNanoseconds, ordering: .releasing)
            a64[4].store(shmWriteFrames, ordering: .releasing)
            wroteShm = true
        }
        let skipAq = wroteShm && !useLegacyAudioQueue && !hasLegacyMicDevice
        if !skipAq && !failed {
            d.withUnsafeBytes { raw in
                for i in 0..<n {
                    ring[wr] = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                    wr = (wr + 1) % ring.count
                }
            }
            count += n
            if count > 12000 { droppedMs += (count - 3840) / 48; rd = (rd + count - 3840) % ring.count; count = 3840 }   // (si se atrasa más de 250 ms, se pone al día)
            let first = !started
            started = true
            lock.unlock()
            if first { aq.async { self.open() } }
        } else {
            lock.unlock()
        }
    }
    private func open() {
        var fmt = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
                                              mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                              mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var queue: AudioQueueRef?
        var st = AudioQueueNewOutputWithDispatchQueue(&queue, &fmt, 0, aq) { [weak self] q, b in self?.fill(q, b) }
        guard st == noErr, let queue else { print("[mic] No se pudo abrir la salida del micrófono (\(st))"); lock.lock(); failed = true; started = false; lock.unlock(); return }
        var uid = "ObeliskVRMic_2_UID" as CFString
        st = AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &uid, UInt32(MemoryLayout<CFString>.size))
        if st != noErr {
            var legacyUid = "VRminMic_2_UID" as CFString
            st = AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &legacyUid, UInt32(MemoryLayout<CFString>.size))
        }
        if st != noErr {
            print("[mic] Obelisk VR Mic driver not installed (\(st)): install it in Obelisk FX › VR › Headset Microphone")
            AudioQueueDispose(queue, true); lock.lock(); failed = true; started = false; lock.unlock(); return
        }
        for _ in 0..<3 {
            var b: AudioQueueBufferRef?
            if AudioQueueAllocateBuffer(queue, 960, &b) == noErr, let b { fill(queue, b) }   // (10 ms cada uno)
        }
        st = AudioQueueStart(queue, nil)
        if st != noErr { print("[mic] No arrancó la salida del micrófono (\(st))"); AudioQueueDispose(queue, true); lock.lock(); failed = true; started = false; lock.unlock(); return }
        lock.lock(); q = queue; lock.unlock()
        print("[mic] Micrófono del visor → Obelisk VR Mic")
    }
    private func fill(_ queue: AudioQueueRef, _ b: AudioQueueBufferRef) {
        let frames = Int(b.pointee.mAudioDataBytesCapacity) / 2
        let p = b.pointee.mAudioData.assumingMemoryBound(to: Int16.self)
        lock.lock()
        if !primed && count >= 2880 { primed = true }   // (60 ms de colchón antes de empezar: el Wi-Fi entrega el audio a tirones)
        var k = 0
        if primed {
            while k < frames && count > 0 { p[k] = ring[rd]; rd = (rd + 1) % ring.count; count -= 1; k += 1 }
            if count == 0 { primed = false; cuts += 1 }
        }
        var stat: String?
        if Date().timeIntervalSince(lastStat) >= 5 {
            if cuts > 0 || droppedMs > 0 { stat = "[mic] últimos 5 s: \(cuts) cortes por falta de audio, \(droppedMs) ms descartados por atraso, colchón \(count / 48) ms" }
            cuts = 0; droppedMs = 0; lastStat = Date()
        }
        lock.unlock()
        if let stat { print(stat) }
        while k < frames { p[k] = 0; k += 1 }
        b.pointee.mAudioDataByteSize = UInt32(frames * 2)
        AudioQueueEnqueueBuffer(queue, b, 0, nil)
    }
}

// MARK: - Teclado del visor
/// Escribe en la Mac lo que se toca en el teclado del Quest, y avisa cuándo hay un campo de texto activo
/// (para abrir el teclado solo). Usa el permiso de Accesibilidad (el mismo del mouse).
final class Typing {
    static let shared = Typing()
    private(set) var active = false
    private let q = DispatchQueue(label: "typing", qos: .utility)
    private init() {
        // Cada medio segundo: ¿lo que tiene el foco es un lugar para escribir?
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 0.5)
        t.setEventHandler { [weak self] in self?.active = Typing.focusedIsText() }
        t.resume()
        timer = t
    }
    private var timer: DispatchSourceTimer?

    private static func focusedIsText() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.25)
        var f: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &f) == .success, let fv = f,
              CFGetTypeID(fv) == AXUIElementGetTypeID() else { return false }
        let el = fv as! AXUIElement
        AXUIElementSetMessagingTimeout(el, 0.25)
        var r: CFTypeRef?, sr: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &r)
        AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &sr)
        let role = r as? String ?? "", sub = sr as? String ?? ""
        if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) || sub == "AXSearchField" || sub == "AXSecureTextField" { return true }
        // Otros elementos que se pueden editar (por ejemplo, editores web)
        var ed: DarwinBoolean = false
        if role == "AXWebArea", AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &ed) == .success, ed.boolValue { return true }
        return false
    }

    private static let codes: [String: CGKeyCode] = [
        "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "fdelete": 117,
        "left": 123, "right": 124, "down": 125, "up": 126, "home": 115, "end": 119, "pgup": 116, "pgdn": 121,
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46]

    private static func postAuxKey(_ nxKey: Int) {
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
            let data1 = (nxKey << 16) | ((down ? 0xa : 0xb) << 8)
            if let ev = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags,
                                           timestamp: 0, windowNumber: 0, context: nil,
                                           subtype: 8, data1: data1, data2: -1),
               let cg = ev.cgEvent {
                cg.post(tap: .cghidEventTap)
            }
        }
    }

    static func post(text: String?, key: String?, mods: [String]) {
        if let key {
            switch key {
            case "volup": MacSystemState.shared.nudgeVolume(0.06); return
            case "voldown": MacSystemState.shared.nudgeVolume(-0.06); return
            case "mute": MacSystemState.shared.toggleMute(); return
            case "playpause": postAuxKey(16); return   // NX_KEYTYPE_PLAY
            case "next": postAuxKey(17); return        // NX_KEYTYPE_NEXT
            case "prev": postAuxKey(18); return        // NX_KEYTYPE_PREVIOUS
            default: break
            }
        }
        var flags: CGEventFlags = []
        for m in mods {
            switch m { case "cmd": flags.insert(.maskCommand); case "shift": flags.insert(.maskShift)
            case "alt": flags.insert(.maskAlternate); case "ctrl": flags.insert(.maskControl); default: break }
        }
        let src = CGEventSource(stateID: .hidSystemState)
        if let key, let code = codes[key] {
            let d = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true), u = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
            d?.flags = flags; u?.flags = flags
            d?.post(tap: .cghidEventTap); u?.post(tap: .cghidEventTap)
        } else if let text, !text.isEmpty {
            // Texto: se manda como caracteres (no depende de la distribución del teclado de la Mac)
            for ch in text {
                let utf16 = Array(String(ch).utf16)
                let d = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true), u = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false)
                d?.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                u?.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                d?.flags = flags; u?.flags = flags
                d?.post(tap: .cghidEventTap); u?.post(tap: .cghidEventTap)
            }
        }
    }
}

// MARK: - Mac System Telemetry (Battery + Volume) & Synced Overlay Config
final class MacSystemState {
    static let shared = MacSystemState()
    private let lock = NSLock()
    private var batAt: UInt64 = 0
    private var cachedBat: (pct: Int, charging: Bool) = (-1, false)
    private var volAt: UInt64 = 0
    private var cachedVol: (vol: Float, muted: Bool) = (0.5, false)

    func battery() -> (pct: Int, charging: Bool) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        if now - batAt < 5_000_000_000 && batAt != 0 {
            let r = cachedBat; lock.unlock(); return r
        }
        lock.unlock()
        var pct = -1
        var charging = false
        if let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
            for ps in list {
                if let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any],
                   let cur = desc[kIOPSCurrentCapacityKey as String] as? Int,
                   let maxC = desc[kIOPSMaxCapacityKey as String] as? Int, maxC > 0 {
                    pct = max(0, min(100, (cur * 100) / maxC))
                    let state = desc[kIOPSPowerSourceStateKey as String] as? String
                    let isChg = desc[kIOPSIsChargingKey as String] as? Bool ?? false
                    charging = isChg || state == (kIOPSACPowerValue as String)
                    break
                }
            }
        }
        lock.lock(); cachedBat = (pct, charging); batAt = now; lock.unlock()
        return (pct, charging)
    }

    private func defaultOutputDevice() -> AudioObjectID {
        let sys = AudioObjectID(kAudioObjectSystemObject)
        return caRead(sys, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(kAudioObjectUnknown)) ?? AudioObjectID(kAudioObjectUnknown)
    }

    func volume() -> (vol: Float, muted: Bool) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        if now - volAt < 120_000_000 && volAt != 0 {
            let r = cachedVol; lock.unlock(); return r
        }
        lock.unlock()
        let dev = defaultOutputDevice()
        var v: Float = 0.5
        var muted = false
        if dev != kAudioObjectUnknown {
            if let s: Float32 = caRead(dev, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, Float32(0), scope: kAudioDevicePropertyScopeOutput) {
                v = max(0, min(1, s))
            } else if let s: Float32 = caRead(dev, kAudioDevicePropertyVolumeScalar, Float32(0), scope: kAudioDevicePropertyScopeOutput) {
                v = max(0, min(1, s))
            }
            if let m: UInt32 = caRead(dev, kAudioDevicePropertyMute, UInt32(0), scope: kAudioDevicePropertyScopeOutput) {
                muted = m != 0
            }
        }
        lock.lock(); cachedVol = (v, muted); volAt = now; lock.unlock()
        return (v, muted)
    }

    func setVolume(_ vol: Float?, muted: Bool?) {
        let dev = defaultOutputDevice()
        guard dev != kAudioObjectUnknown else { return }
        if let vol {
            var v = Float32(max(0, min(1, vol)))
            var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                                  mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            if AudioObjectHasProperty(dev, &addr) {
                AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
            } else {
                var a2 = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                                    mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
                AudioObjectSetPropertyData(dev, &a2, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
            }
        }
        if let muted {
            var m: UInt32 = muted ? 1 : 0
            var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                                                  mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &m)
        }
        lock.lock(); volAt = 0; lock.unlock()
    }

    func nudgeVolume(_ delta: Float) {
        let cur = volume()
        setVolume(cur.vol + delta, muted: false)
    }

    func toggleMute() {
        let cur = volume()
        setVolume(nil, muted: !cur.muted)
    }
}

final class OverlayConfig {
    static let shared = OverlayConfig()
    private let lock = NSLock()
    private var lastMtime: Date?
    private let watcher = VnodeWatcher(path: "overlay-config.json")
    private var enabled = true
    private var watchEnabled = true
    private var watchHand = 0            // 0 = left wrist, 1 = right wrist
    private static let shortcuts = ["y2x", "x2x", "menu2x", "watchOnly"]
    private var shortcut = "y2x"
    private var opacity = 100            // 50...100
    private var curve = 1                // 0 = flat, 1 = subtle, 2 = curved
    private var deskAudio = 0            // 0 = mac/off, 1 = quest, 2 = both
    private var notifications = true
    private var rev = 0
    var onRequestResend: (() -> Void)?

    var notificationsEnabled: Bool {
        pollConfigFile()
        lock.lock()
        defer { lock.unlock() }
        return enabled && notifications
    }

    func pollConfigFile() {
        guard watcher.takeDirty() else { return }
        let path = "overlay-config.json"
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let mtime = attrs[.modificationDate] as? Date else { return }
        lock.lock()
        defer { lock.unlock() }
        guard lastMtime != mtime,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        lastMtime = mtime
        if let v = o["enabled"] as? Bool { enabled = v }
        if let v = o["watchEnabled"] as? Bool { watchEnabled = v }
        if let v = o["watchHand"] as? Int { watchHand = max(0, min(1, v)) }
        if let v = o["shortcut"] as? String, Self.shortcuts.contains(v) { shortcut = v }
        if let v = o["opacity"] as? Int { opacity = max(50, min(100, v)) }
        if let v = o["curve"] as? Int { curve = max(0, min(2, v)) }
        if let v = o["deskAudio"] as? Int {
            deskAudio = max(0, min(2, v))
            DESK_AUDIO = deskAudio
        }
        if let v = o["notifications"] as? Bool { notifications = v }
        if let r = o["rev"] as? Int { rev = max(rev, r) } else { rev += 1 }
    }

    func applyFromQuest(enabled: Bool?, watchEnabled: Bool? = nil, watchHand: Int?, shortcut: String?, opacity: Int?, curve: Int?, deskAudio: Int?) {
        // Merge partial Quick Settings changes with the latest Mac settings, even
        // when the regular lobby poll has not yet seen the file.
        pollConfigFile()
        lock.lock()
        if let v = enabled { self.enabled = v }
        if let v = watchEnabled { self.watchEnabled = v }
        if let v = watchHand { self.watchHand = max(0, min(1, v)) }
        if let v = shortcut, Self.shortcuts.contains(v) { self.shortcut = v }
        if let v = opacity { self.opacity = max(50, min(100, v)) }
        if let v = curve { self.curve = max(0, min(2, v)) }
        if let v = deskAudio {
            self.deskAudio = max(0, min(2, v))
            DESK_AUDIO = self.deskAudio
        }
        rev += 1
        let d: [String: Any] = [
            "enabled": self.enabled, "watchEnabled": self.watchEnabled, "watchHand": self.watchHand, "shortcut": self.shortcut,
            "opacity": self.opacity, "curve": self.curve, "deskAudio": self.deskAudio,
            "notifications": self.notifications, "rev": self.rev
        ]
        if let data = try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: "overlay-config.json"), options: .atomic)
            watcher.markDirty()
        }
        lock.unlock()
        var hostMsg = d
        hostMsg["qvb"] = "overlay"
        toHost(hostMsg)
        onRequestResend?()
    }

    func statusDict() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return [
            "enabled": enabled, "watchEnabled": watchEnabled, "watchHand": watchHand, "shortcut": shortcut,
            "opacity": opacity, "curve": curve, "deskAudio": deskAudio, "rev": rev
        ]
    }
}

/// Un pedido para VRmin Host (la app de la Mac escucha en el puerto 9102)
func toHost(_ o: [String: Any]) {
    guard let d = try? JSONSerialization.data(withJSONObject: o) else { return }
    let s = socket(AF_INET, SOCK_DGRAM, 0)
    var a = sockaddr_in()
    a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
    a.sin_port = UInt16(9102).bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
    _ = d.withUnsafeBytes { b in withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(s, b.baseAddress, d.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } }
    close(s)
}

struct InMsg: Decodable {
    let type: String; let id: UInt32?; let views: [InView]?; let msg: String?; let xr: [Float]?
    // Ventana 2D del Quest
    let mode: String?; let game: String?; let on: Bool?; let u: Float?; let v: Float?; let down: Bool?; let btn: Int?; let scroll: Float?; let scrollX: Float?
    let w: Int?; let h: Int?
    let eye: Int?; let eyeH: Int?; let fps: Int?; let mbps: Int?; let maxw: Int?; let audioMac: Bool?; let audio: String?
    let fov: String?   // foveated encoding: "nivel,centro,cx izq,cx der,cy"
    let codec: String?   // "hevc" o "h264"
    // Ajustes avanzados de los juegos
    let scope: String?; let scale: Double?; let auto: Bool?; let fovk: Double?; let index: Bool?; let vive: Bool?; let reset: Bool?
    // Teclado del visor: texto a escribir, o una tecla especial («return», «delete»…) con modificadores («cmd», «shift»…)
    let text: String?; let k: String?; let mods: [String]?
    /// Cambiar de monitor: a qué pantalla (id con el bit de pantalla, o sin él)
    let to: UInt32?
    // Companion app version & Wi-Fi self-update status
    let appVer: String?; let appCode: Int?; let model: String?
    let state: String?; let pct: Int?; let ver: String?
    // Bidirectional live preferences synced with Obelisk FX
    let hud: Bool?; let frameGen: Int?; let cableOnly: Bool?; let mic: Bool?; let height: Double?; let spaceDrag: Int?; let spaceDragBinding: Int?
    let transport: String?; let abr: Bool?; let displayLock: Bool?; let deskSharpen: Bool?
    // Direct Mac VR gameplay recording (synced between Quest GameMenuUi & Obelisk VR)
    let recAction: String?; let recRes: String?; let recFps: Int?; let recMbps: Int?
    let recView: String?; let recCodec: String?; let recAudio: Bool?; let recMic: Bool?; let recHud: Bool?
    // In-game desktop overlay & wristwatch settings + Mac volume control
    let overlayEnabled: Bool?; let overlayWatchEnabled: Bool?; let overlayWatchHand: Int?; let overlayShortcut: String?
    let overlayOpacity: Int?; let overlayCurve: Int?; let overlayDeskAudio: Int?
    let macVol: Float?; let macMuted: Bool?
    // Tier 2 Quest telemetry uplink (vstats / LTR ack)
    let shown: Int?; let missed: Int?; let fecOk: Int?; let fecBad: Int?
    let leadMs: Double?; let decMs: Double?; let netMs: Double?; let periodMs: Double?; let latMs: Double?; let dispFps: Double?; let ltrAck: UInt32?
    /// Mensaje armado acá mismo (por ejemplo, apagar el escritorio al conectar la ventana del Quest)
    static func desk(_ on: Bool) -> InMsg {
        try! JSONDecoder().decode(InMsg.self, from: Data("{\"type\":\"desk\",\"on\":\(on)}".utf8))
    }
}

// MARK: - Arranque
let shared = Shared()
let link = Link()
guard let encoder = Encoder(link: link, shared: shared),
      let renderer = Renderer(encoder: encoder, shared: shared) else { exit(1) }
renderer.lobby = Lobby(device: renderer.device, shared: shared)

let game = GameLink(encoder: encoder, shared: shared)
game.start(port: GAME_PORT)

// Sonido: por defecto va solo al Quest. VR_AUDIO=0 lo apaga; VR_AUDIO_MAC=1 lo deja sonar también en la Mac.
var audioTap: AnyObject? = nil
do {
    if #available(macOS 14.2, *) {
        let a = AudioTap(link: link, muteMac: env["VR_AUDIO_MAC"] != "1")
        a.gameEnabled = env["VR_AUDIO"] != "0"
        a.start()
        audioTap = a
        print("Sonido: esperando a que un juego de Wine haga ruido para mandarlo al Quest")
    } else {
        print("Sonido al Quest: necesita macOS 14.2 o más nuevo")
    }
}

// Mensajes del visor (de la página web o de la app nativa)
let renderQueue = DispatchQueue(label: "render", qos: .userInteractive)
let questDecoder = JSONDecoder()
// MARK: - Rooted Quest Pro Stereo Tongue Tracker (QuestProCameraService MJPEG → CoreML ANE)
/// Connects to MenekoByte's QuestProCameraService (/mouth.mjpg, 800×400 stereo lower-face IR
/// cameras on TCP 27280 via USB `adb forward` or Wi-Fi), runs Qpro-Enhanced-FT's pre-trained
/// stereo gate (224×224) + direction (192×192) CoreML models on the Apple Neural Engine (~0.9 ms),
/// and fuses with Quest Pro OpenXR native TongueOut to produce full 3D TongueX/TongueY/TongueOut.
final class QuestProTongueTracker {
    static let shared = QuestProTongueTracker()

    struct ExpandedTongue {
        var ext: Float = 0
        var up: Float = 0
        var down: Float = 0
        var left: Float = 0
        var right: Float = 0
        var roll: Float = 0
        var bendDown: Float = 0
        var curlUp: Float = 0
        var squish: Float = 0
        var flat: Float = 0
        var twistLeft: Float = 0
        var twistRight: Float = 0
    }

    private let lock = NSLock()
    private var started = false
    private var questIP: String?
    private var nativeTongueOut: Float = 0
    private var nativeTongueAt: Double = 0
    private var latestValues = ExpandedTongue()
    private var latestAt: Double = 0

    // Temporal smoothing state (matches Qpro-Enhanced-FT LiveTongueModelPreview)
    private var emaValues = [Float](repeating: 0, count: 10)
    private var emaInitialized = false
    private var emaUpdatedAt: Double = 0
    private var visVisible = false
    private var visLastConfAt: Double = 0
    private var visLastConfVals = [Float](repeating: 0, count: 10)
    private var smooth12 = [Float](repeating: 0, count: 12)
    private var smoothAt: Double = 0
    private var loggedActive = false

    // Optional per-wearer calibration + personalized stereo visual regressor hot-reloaded from $QVB_DATA/tongue-cal.json
    private static let visGrid = 24
    private static let visDim = 24 * 24 * 2   // 1152 floats (2 x 24x24 normalized lower-face IR views)
    private struct TongueVisualModel {
        var neutral: [Float] = []      // 1152 floats (2 x 24x24 normalized lower-face IR views)
        var wX: [Float] = []           // 1152 floats (pure stereo IR pixels — no broken rawV bleed!)
        var bX: Float = 0
        var wY: [Float] = []           // 1152 floats
        var bY: Float = 0
        var wVis: [Float] = []         // 1152 floats (personalized neutral=0 vs tongue-out=1 gate)
        var bVis: Float = 0
        var scaleNegX: Float = 1
        var scalePosX: Float = 1
        var scaleNegY: Float = 1
        var scalePosY: Float = 1
        var isValid: Bool {
            neutral.count == QuestProTongueTracker.visDim
                && wX.count == QuestProTongueTracker.visDim
                && wY.count == QuestProTongueTracker.visDim
        }
        var hasVisHead: Bool { isValid && wVis.count == QuestProTongueTracker.visDim }
    }
    private struct TongueCalibration {
        var enabled: Bool = false
        var centerH: Float = 0.0
        var centerV: Float = 0.0
        var leftH: Float = -1.0
        var leftV: Float = 0.0
        var rightH: Float = 1.0
        var rightV: Float = 0.0
        var upH: Float = 0.0
        var upV: Float = 1.0
        var downH: Float = 0.0
        var downV: Float = -1.0
        var visFloor: Float = 0.0
        var extFloor: Float = 0.0
        var invertX: Bool = false
        var invertY: Bool = false
        var deadzone: Float = 0.0
        var visual = TongueVisualModel()
    }
    private struct CalSample {
        let feat: [Float]
        let rawH: Float
        let rawV: Float
        let vis: Float
        let ext: Float
    }
    private var cal = TongueCalibration()
    private var calCheckedAt: Double = 0
    private var calCmdCheckedAt: Double = 0
    private var lastCalCmdRev: Int = -1
    private var recStep: String? = nil
    private var recSamples: [String: [CalSample]] = [:]
    private var visEmaX: Float = 0
    private var visEmaY: Float = 0
    private var visEmaAt: Double = 0
    private var lastTelemetrySentAt: Double = 0

    private func refreshCalibrationIfNeeded(now: Double, force: Bool = false) {
        guard force || now - calCheckedAt > 0.5 else { return }
        calCheckedAt = now
        let dataDir = env["QVB_DATA"] ?? FileManager.default.currentDirectoryPath
        let path = URL(fileURLWithPath: dataDir).appendingPathComponent("tongue-cal.json")
        guard let raw = try? Data(contentsOf: path),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            cal = TongueCalibration()
            return
        }
        func f(_ key: String, _ fallbackKey: String? = nil, _ def: Float) -> Float {
            if let v = obj[key] as? NSNumber { return v.floatValue }
            if let fk = fallbackKey, let v = obj[fk] as? NSNumber { return v.floatValue }
            return def
        }
        func b(_ key: String, _ def: Bool) -> Bool {
            if let v = obj[key] as? Bool { return v }
            return def
        }
        var visual = TongueVisualModel()
        if let vObj = obj["visual"] as? [String: Any] {
            func fltArr(_ key: String) -> [Float] {
                guard let a = vObj[key] as? [NSNumber] else { return [] }
                return a.map { $0.floatValue }
            }
            func vf(_ key: String, _ def: Float) -> Float {
                (vObj[key] as? NSNumber)?.floatValue ?? def
            }
            visual = TongueVisualModel(
                neutral: fltArr("neutral"),
                wX: fltArr("wX"),
                bX: vf("bX", 0),
                wY: fltArr("wY"),
                bY: vf("bY", 0),
                wVis: fltArr("wVis"),
                bVis: vf("bVis", 0),
                scaleNegX: max(0.15, vf("scaleNegX", 1)),
                scalePosX: max(0.15, vf("scalePosX", 1)),
                scaleNegY: max(0.15, vf("scaleNegY", 1)),
                scalePosY: max(0.15, vf("scalePosY", 1))
            )
        }
        cal = TongueCalibration(
            enabled: true,
            centerH: f("centerH", "horizCenter", 0.0),
            centerV: f("centerV", "vertCenter", 0.0),
            leftH: f("leftH", "horizLeft", -1.0),
            leftV: f("leftV", nil, 0.0),
            rightH: f("rightH", "horizRight", 1.0),
            rightV: f("rightV", nil, 0.0),
            upH: f("upH", nil, 0.0),
            upV: f("upV", "vertUp", 1.0),
            downH: f("downH", nil, 0.0),
            downV: f("downV", "vertDown", -1.0),
            visFloor: max(0.0, min(0.90, f("visFloor", nil, 0.0))),
            extFloor: max(0.0, min(0.80, f("extFloor", nil, 0.0))),
            invertX: b("invertX", false),
            invertY: b("invertY", false),
            deadzone: max(0.0, min(0.35, f("deadzone", nil, 0.0))),
            visual: visual
        )
    }

    /// Downsamples both 192x192 IR mouth cameras into a 1152-float (2 x 24x24) illumination-normalized stereo descriptor.
    private func extractStereoVisualFeature(bytes0: [UInt8], bytes1: [UInt8]) -> [Float] {
        let g = Self.visGrid
        let perCam = g * g
        let block = 192 / g   // 8x8 block average
        var out = [Float](repeating: 0, count: perCam * 2)
        let normScale: Float = 1.0 / sqrtf(Float(perCam))
        let blockDiv = Float(block * block) * 255.0
        func fillCam(_ bytes: [UInt8], offset: Int) {
            var sum: Float = 0
            for by in 0..<g {
                let y0 = by * block
                for bx in 0..<g {
                    let x0 = bx * block
                    var acc: Int = 0
                    for dy in 0..<block {
                        let row = (y0 + dy) * 192 + x0
                        for dx in 0..<block {
                            acc += Int(bytes[row + dx])
                        }
                    }
                    let v = Float(acc) / blockDiv
                    out[offset + by * g + bx] = v
                    sum += v
                }
            }
            let mean = sum / Float(perCam)
            var varSum: Float = 0
            for i in 0..<perCam {
                let d = out[offset + i] - mean
                out[offset + i] = d
                varSum += d * d
            }
            let invStd = normScale / max(0.04, sqrtf(varSum / Float(perCam)))
            for i in 0..<perCam { out[offset + i] *= invStd }
        }
        fillCam(bytes0, offset: 0)
        fillCam(bytes1, offset: perCam)
        return out
    }

    private func pollCalibrationCommand(now: Double) {
        guard now - calCmdCheckedAt >= 0.04 else { return }
        calCmdCheckedAt = now
        let dataDir = env["QVB_DATA"] ?? FileManager.default.currentDirectoryPath
        let cmdURL = URL(fileURLWithPath: dataDir).appendingPathComponent("tongue-cal-cmd.txt")
        guard let txt = try? String(contentsOf: cmdURL, encoding: .utf8) else { return }
        let parts = txt.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
        guard parts.count >= 2, let rev = Int(parts[0]), rev != lastCalCmdRev else { return }
        lastCalCmdRev = rev
        let cmd = parts[1]
        if cmd == "start" {
            recSamples.removeAll()
            recStep = nil
        } else if cmd == "idle" {
            recStep = nil
        } else if cmd == "cancel" {
            recSamples.removeAll()
            recStep = nil
        } else if cmd.hasPrefix("capture:") {
            let step = String(cmd.dropFirst("capture:".count))
            recStep = step
            recSamples[step] = []
        } else if cmd == "commit" {
            recStep = nil
            fitAndSavePersonalizedModel(now: now)
        }
    }

    private static func trimmedMedianFloat(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let trim = sorted.count / 5
        let slice = sorted[trim..<(sorted.count - trim)]
        let arr = slice.isEmpty ? sorted : Array(slice)
        let mid = arr.count / 2
        if arr.count % 2 == 1 { return arr[mid] }
        return (arr[mid - 1] + arr[mid]) * 0.5
    }

    private static func percentileFloat(_ values: [Float], _ p: Float) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let idx = min(sorted.count - 1, max(0, Int((Float(sorted.count - 1) * p).rounded())))
        return sorted[idx]
    }

    /// Exact Cholesky solver for SPD N x N matrix A * x = b (returns nil if not positive definite).
    private static func solveCholesky(_ A: [[Double]], _ b: [Double]) -> [Double]? {
        let n = b.count
        var L = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
        for i in 0..<n {
            for j in 0...i {
                var sum = A[i][j]
                for k in 0..<j { sum -= L[i][k] * L[j][k] }
                if i == j {
                    guard sum > 1e-12 else { return nil }
                    L[i][j] = sqrt(sum)
                } else {
                    L[i][j] = sum / L[j][j]
                }
            }
        }
        var y = [Double](repeating: 0, count: n)
        for i in 0..<n {
            var sum = b[i]
            for k in 0..<i { sum -= L[i][k] * y[k] }
            y[i] = sum / L[i][i]
        }
        var x = [Double](repeating: 0, count: n)
        for i in stride(from: n - 1, through: 0, by: -1) {
            var sum = y[i]
            for k in (i + 1)..<n { sum -= L[k][i] * x[k] }
            x[i] = sum / L[i][i]
        }
        return x
    }

    /// Fits a per-wearer 1152-dim pure stereo IR visual ridge model (X, Y, and Visibility) from captured
    /// lower-face IR frames, writes $QVB_DATA/tongue-cal.json (version 4), hot-reloads it, and notifies Obelisk FX.
    private func fitAndSavePersonalizedModel(now: Double) {
        let reqSteps = ["center", "left", "right", "up", "down"]
        for s in reqSteps {
            guard (recSamples[s]?.count ?? 0) >= 3 else {
                toHost(["qvb": "tongue_cal_done", "ok": false, "msg": "Insufficient frames for \(s)"])
                return
            }
        }
        let D = Self.visDim
        let neutralList = recSamples["neutral"] ?? []
        let centerList  = recSamples["center"]!
        let leftList    = recSamples["left"]!
        let rightList   = recSamples["right"]!
        let upList      = recSamples["up"]!
        let downList    = recSamples["down"]!

        let refList = neutralList.isEmpty ? centerList : neutralList
        var neutralMean = [Float](repeating: 0, count: D)
        for s in refList {
            for i in 0..<D { neutralMean[i] += s.feat[i] }
        }
        let refInv = 1.0 / Float(refList.count)
        for i in 0..<D { neutralMean[i] *= refInv }

        let centerH = Self.trimmedMedianFloat(centerList.map(\.rawH))
        let centerV = Self.trimmedMedianFloat(centerList.map(\.rawV))
        let leftH   = Self.trimmedMedianFloat(leftList.map(\.rawH))
        let leftV   = Self.trimmedMedianFloat(leftList.map(\.rawV))
        let rightH  = Self.trimmedMedianFloat(rightList.map(\.rawH))
        let rightV  = Self.trimmedMedianFloat(rightList.map(\.rawV))
        let upH     = Self.trimmedMedianFloat(upList.map(\.rawH))
        let upV     = Self.trimmedMedianFloat(upList.map(\.rawV))
        let downH   = Self.trimmedMedianFloat(downList.map(\.rawH))
        let downV   = Self.trimmedMedianFloat(downList.map(\.rawV))
        let visFloor = neutralList.isEmpty ? Float(0) : Self.percentileFloat(neutralList.map(\.vis), 0.85)
        let extFloor = neutralList.isEmpty ? Float(0) : Self.percentileFloat(neutralList.map(\.ext), 0.85)

        func makeVec(_ s: CalSample) -> [Double] {
            var v = [Double](repeating: 0, count: D)
            for i in 0..<D { v[i] = Double(s.feat[i] - neutralMean[i]) }
            return v
        }
        func subsample(_ list: [CalSample], maxN: Int) -> [CalSample] {
            guard list.count > maxN else { return list }
            var out: [CalSample] = []
            out.reserveCapacity(maxN)
            for k in 0..<maxN {
                let idx = (k * (list.count - 1)) / max(1, maxN - 1)
                out.append(list[idx])
            }
            return out
        }

        let groups: [(list: [CalSample], tx: Double, ty: Double, tv: Double)] = [
            (subsample(neutralList, maxN: 12),  0.0,  0.0, 0.0),
            (subsample(centerList,  maxN: 12),  0.0,  0.0, 1.0),
            (subsample(leftList,    maxN: 12), -1.0,  0.0, 1.0),
            (subsample(rightList,   maxN: 12),  1.0,  0.0, 1.0),
            (subsample(upList,      maxN: 12),  0.0,  1.0, 1.0),
            (subsample(downList,    maxN: 12),  0.0, -1.0, 1.0)
        ]
        var X: [[Double]] = []
        var yX: [Double] = []
        var yY: [Double] = []
        var yV: [Double] = []
        for g in groups {
            for s in g.list {
                X.append(makeVec(s))
                yX.append(g.tx)
                yY.append(g.ty)
                yV.append(g.tv)
            }
        }
        let N = X.count
        var xMean = [Double](repeating: 0, count: D)
        var yXMean = 0.0, yYMean = 0.0, yVMean = 0.0
        for i in 0..<N {
            for d in 0..<D { xMean[d] += X[i][d] }
            yXMean += yX[i]; yYMean += yY[i]; yVMean += yV[i]
        }
        let invN = 1.0 / Double(N)
        for d in 0..<D { xMean[d] *= invN }
        yXMean *= invN; yYMean *= invN; yVMean *= invN

        var Xc = [[Double]](repeating: [Double](repeating: 0, count: D), count: N)
        var yXc = [Double](repeating: 0, count: N)
        var yYc = [Double](repeating: 0, count: N)
        var yVc = [Double](repeating: 0, count: N)
        for i in 0..<N {
            for d in 0..<D { Xc[i][d] = X[i][d] - xMean[d] }
            yXc[i] = yX[i] - yXMean
            yYc[i] = yY[i] - yYMean
            yVc[i] = yV[i] - yVMean
        }

        let lambda = 0.15
        var G = [[Double]](repeating: [Double](repeating: 0, count: N), count: N)
        for i in 0..<N {
            for j in i..<N {
                var dot = 0.0
                for d in 0..<D { dot += Xc[i][d] * Xc[j][d] }
                if i == j { dot += lambda }
                G[i][j] = dot
                G[j][i] = dot
            }
        }

        guard let alphaX = Self.solveCholesky(G, yXc),
              let alphaY = Self.solveCholesky(G, yYc),
              let alphaV = Self.solveCholesky(G, yVc) else {
            toHost(["qvb": "tongue_cal_done", "ok": false, "msg": "Ridge solver failed"])
            return
        }

        var wXd = [Double](repeating: 0, count: D)
        var wYd = [Double](repeating: 0, count: D)
        var wVd = [Double](repeating: 0, count: D)
        for i in 0..<N {
            let ax = alphaX[i], ay = alphaY[i], av = alphaV[i]
            for d in 0..<D {
                wXd[d] += ax * Xc[i][d]
                wYd[d] += ay * Xc[i][d]
                wVd[d] += av * Xc[i][d]
            }
        }
        var bXd = yXMean, bYd = yYMean, bVd = yVMean
        for d in 0..<D {
            bXd -= wXd[d] * xMean[d]
            bYd -= wYd[d] * xMean[d]
            bVd -= wVd[d] * xMean[d]
        }

        func eval(_ s: CalSample, _ w: [Double], _ b: Double) -> Float {
            let v = makeVec(s)
            var sum = b
            for d in 0..<D { sum += w[d] * v[d] }
            return Float(sum)
        }
        let cX = Self.trimmedMedianFloat(centerList.map { eval($0, wXd, bXd) })
        let cY = Self.trimmedMedianFloat(centerList.map { eval($0, wYd, bYd) })
        bXd -= Double(cX)
        bYd -= Double(cY)

        let lX = Self.trimmedMedianFloat(leftList.map  { eval($0, wXd, bXd) })
        let rX = Self.trimmedMedianFloat(rightList.map { eval($0, wXd, bXd) })
        let uY = Self.trimmedMedianFloat(upList.map    { eval($0, wYd, bYd) })
        let dY = Self.trimmedMedianFloat(downList.map  { eval($0, wYd, bYd) })

        let scaleNegX = max(0.20, abs(lX))
        let scalePosX = max(0.20, abs(rX))
        let scalePosY = max(0.20, abs(uY))
        let scaleNegY = max(0.20, abs(dY))
        let sepX = (rX - lX) * 0.5
        let sepY = (uY - dY) * 0.5

        let wX = wXd.map { Float($0) }
        let wY = wYd.map { Float($0) }
        let wVis = wVd.map { Float($0) }

        let dataDir = env["QVB_DATA"] ?? FileManager.default.currentDirectoryPath
        let path = URL(fileURLWithPath: dataDir).appendingPathComponent("tongue-cal.json")
        var invertX = cal.invertX
        var invertY = cal.invertY
        var deadzone: Float = cal.enabled ? cal.deadzone : 0.08
        if let raw = try? Data(contentsOf: path),
           let old = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] {
            if let ix = old["invertX"] as? Bool { invertX = ix }
            if let iy = old["invertY"] as? Bool { invertY = iy }
            if let dz = old["deadzone"] as? NSNumber { deadzone = dz.floatValue }
        }

        let payload: [String: Any] = [
            "version": 4,
            "centerH": Double(centerH), "centerV": Double(centerV),
            "leftH": Double(leftH), "leftV": Double(leftV),
            "rightH": Double(rightH), "rightV": Double(rightV),
            "upH": Double(upH), "upV": Double(upV),
            "downH": Double(downH), "downV": Double(downV),
            "visFloor": Double(visFloor), "extFloor": Double(extFloor),
            "invertX": invertX, "invertY": invertY, "deadzone": Double(deadzone),
            "visual": [
                "neutral": neutralMean.map { Double($0) },
                "wX": wX.map { Double($0) },
                "bX": bXd,
                "wY": wY.map { Double($0) },
                "bY": bYd,
                "wVis": wVis.map { Double($0) },
                "bVis": bVd,
                "scaleNegX": Double(scaleNegX),
                "scalePosX": Double(scalePosX),
                "scaleNegY": Double(scaleNegY),
                "scalePosY": Double(scalePosY),
                "sepX": Double(sepX),
                "sepY": Double(sepY)
            ] as [String: Any]
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
            try? data.write(to: path, options: .atomic)
            refreshCalibrationIfNeeded(now: now, force: true)
            print(String(format: "[vrcft] Personalized 24x24 stereo visual tongue model calibrated (N=%d, sepX=%.2f, sepY=%.2f)", N, sepX, sepY))
            toHost(["qvb": "tongue_cal_done", "ok": true, "sepX": Double(sepX), "sepY": Double(sepY)])
        } else {
            toHost(["qvb": "tongue_cal_done", "ok": false, "msg": "Failed to serialize tongue-cal.json"])
        }
        recSamples.removeAll()
    }

    private func applyDeadzone(_ x: Float, _ dz: Float) -> Float {
        guard dz > 0 else { return max(-1.0, min(1.0, x)) }
        let m = abs(x)
        if m <= dz { return 0 }
        let s = min(1.0, (m - dz) / (1.0 - dz))
        return x >= 0 ? s : -s
    }

    /// Maps raw model (rawH, rawV) into calibrated (-1..+1, -1..+1) using 2D affine de-skewing
    /// fitted from the user's Center, Left, Right, Up, Down holds, with asymmetric half-axis scaling
    /// and graceful 1D fallback if the basis is near-degenerate.
    private func remap2D(rawH: Float, rawV: Float) -> (Float, Float) {
        guard cal.enabled else {
            return (max(-1, min(1, rawH)), max(-1, min(1, rawV)))
        }
        let dx = rawH - cal.centerH
        let dy = rawV - cal.centerV

        // Cardinal basis vectors: uX points Left -> Right, uY points Down -> Up
        let uxH = (cal.rightH - cal.leftH) * 0.5
        let uxV = (cal.rightV - cal.leftV) * 0.5
        let uyH = (cal.upH - cal.downH) * 0.5
        let uyV = (cal.upV - cal.downV) * 0.5
        let det = uxH * uyV - uxV * uyH

        var outX: Float
        var outY: Float
        if abs(det) > 0.005 {
            // 2D inverse M^-1 * (raw - center) automatically removes H/V cross-talk and sign flips
            let invDet = 1.0 / det
            let projX = ( uyV * dx - uyH * dy) * invDet
            let projY = (-uxV * dx + uxH * dy) * invDet

            // Asymmetric half-axis normalization so Left/Right/Up/Down each reach exact ±1.0
            let leftProjX  = ( uyV * (cal.leftH  - cal.centerH) - uyH * (cal.leftV  - cal.centerV)) * invDet
            let rightProjX = ( uyV * (cal.rightH - cal.centerH) - uyH * (cal.rightV - cal.centerV)) * invDet
            let downProjY  = (-uxV * (cal.downH  - cal.centerH) + uxH * (cal.downV  - cal.centerV)) * invDet
            let upProjY    = (-uxV * (cal.upH    - cal.centerH) + uxH * (cal.upV    - cal.centerV)) * invDet

            if projX >= 0 {
                outX = projX / max(0.25, abs(rightProjX))
            } else {
                outX = projX / max(0.25, abs(leftProjX))
            }
            if projY >= 0 {
                outY = projY / max(0.25, abs(upProjY))
            } else {
                outY = projY / max(0.25, abs(downProjY))
            }
        } else {
            // 1D per-axis fallback (still auto-detects direction sign)
            func map1D(_ val: Float, _ c: Float, _ neg: Float, _ pos: Float) -> Float {
                let flipped = pos < neg
                let v = flipped ? -val : val
                let cf = flipped ? -c : c
                let nf = flipped ? -neg : neg
                let pf = flipped ? -pos : pos
                if v >= cf { return (v - cf) / max(0.08, pf - cf) }
                return -(cf - v) / max(0.08, cf - nf)
            }
            outX = map1D(rawH, cal.centerH, cal.leftH, cal.rightH)
            outY = map1D(rawV, cal.centerV, cal.downV, cal.upV)
        }

        outX = applyDeadzone(max(-1.0, min(1.0, outX)), cal.deadzone)
        outY = applyDeadzone(max(-1.0, min(1.0, outY)), cal.deadzone)
        if cal.invertX { outX = -outX }
        if cal.invertY { outY = -outY }
        return (outX, outY)
    }

    /// Evaluates the per-wearer 1152-dim pure stereo visual ridge model (X, Y, and Visibility) when calibrated (v4),
    /// falling back to the 2D affine remap when only legacy v2 calibration is present.
    private func predictCalibrated2D(feat: [Float], rawH: Float, rawV: Float, now: Double) -> (Float, Float, Float?) {
        let vm = cal.visual
        guard cal.enabled && vm.isValid && feat.count == Self.visDim else {
            let (x, y) = remap2D(rawH: rawH, rawV: rawV)
            return (x, y, nil)
        }
        let dCount = Self.visDim
        var x = [Float](repeating: 0, count: dCount)
        for i in 0..<dCount { x[i] = feat[i] - vm.neutral[i] }
        var px: Float = 0
        var py: Float = 0
        vDSP_dotpr(vm.wX, 1, x, 1, &px, vDSP_Length(dCount))
        vDSP_dotpr(vm.wY, 1, x, 1, &py, vDSP_Length(dCount))
        px += vm.bX
        py += vm.bY
        var visPred: Float? = nil
        if vm.hasVisHead {
            var pv: Float = 0
            vDSP_dotpr(vm.wVis, 1, x, 1, &pv, vDSP_Length(dCount))
            visPred = max(0, min(1, pv + vm.bVis))
        }
        let rawOutX = px >= 0 ? (px / vm.scalePosX) : (px / vm.scaleNegX)
        let rawOutY = py >= 0 ? (py / vm.scalePosY) : (py / vm.scaleNegY)

        if visEmaAt == 0 || now - visEmaAt > 0.30 {
            visEmaX = rawOutX
            visEmaY = rawOutY
        } else {
            let dt = min(max(now - visEmaAt, 0.001), 0.10)
            let mx = max(0, min(1, (abs(rawOutX - visEmaX) - 0.05) / 0.25))
            let my = max(0, min(1, (abs(rawOutY - visEmaY) - 0.05) / 0.25))
            let ax = 1.0 - powf(1.0 - (0.42 + 0.50 * mx), Float(dt * 24.0))
            let ay = 1.0 - powf(1.0 - (0.42 + 0.50 * my), Float(dt * 24.0))
            visEmaX += ax * (rawOutX - visEmaX)
            visEmaY += ay * (rawOutY - visEmaY)
        }
        visEmaAt = now

        var outX = applyDeadzone(max(-1.0, min(1.0, visEmaX)), cal.deadzone)
        var outY = applyDeadzone(max(-1.0, min(1.0, visEmaY)), cal.deadzone)
        if cal.invertX { outX = -outX }
        if cal.invertY { outY = -outY }
        return (outX, outY, visPred)
    }

    private init() {}

    func setQuestIP(_ ip: String) {
        lock.lock()
        questIP = ip
        lock.unlock()
    }

    func updateNativeTongueOut(_ val: Float) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        nativeTongueOut = max(0, min(1, val))
        nativeTongueAt = now
        lock.unlock()
    }

    func startIfAvailable() {
        lock.lock()
        if started { lock.unlock(); return }
        started = true
        lock.unlock()

        let dataDir = env["QVB_DATA"] ?? FileManager.default.currentDirectoryPath
        let modelsDir = URL(fileURLWithPath: dataDir).appendingPathComponent("Models")
        let gateURL = modelsDir.appendingPathComponent("qpro-tongue-v15-gate.mlmodelc")
        let dirURL = modelsDir.appendingPathComponent("qpro-tongue-v15-direction.mlmodelc")
        guard FileManager.default.fileExists(atPath: gateURL.path),
              FileManager.default.fileExists(atPath: dirURL.path) else { return }

        Thread.detachNewThread { [weak self] in
            self?.runLoop(gateURL: gateURL, dirURL: dirURL)
        }
    }

    func latestExpandedTongue() -> ExpandedTongue? {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        guard latestAt > 0, now - latestAt < 0.35 else { return nil }
        return latestValues
    }

    private func setupAdbForwardIfAvailable() {
        let dataDir = env["QVB_DATA"] ?? FileManager.default.currentDirectoryPath
        let candidates = [
            URL(fileURLWithPath: dataDir).appendingPathComponent("herramientas/platform-tools/adb").path,
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Android/sdk/platform-tools/adb").path,
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb"
        ]
        guard let adb = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = ["forward", "tcp:27280", "tcp:27280"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }

    private func runLoop(gateURL: URL, dirURL: URL) {
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        guard let gateModel = try? MLModel(contentsOf: gateURL, configuration: cfg),
              let dirModel = try? MLModel(contentsOf: dirURL, configuration: cfg),
              let gateArr = try? MLMultiArray(shape: [1, 2, 224, 224], dataType: .float32),
              let dirArr = try? MLMultiArray(shape: [1, 2, 192, 192], dataType: .float32) else {
            print("[vrcft] Failed to load CoreML stereo tongue models")
            return
        }

        let grayCS = CGColorSpaceCreateDeviceGray()
        var gateBytes0 = [UInt8](repeating: 0, count: 224 * 224)
        var gateBytes1 = [UInt8](repeating: 0, count: 224 * 224)
        var dirBytes0 = [UInt8](repeating: 0, count: 192 * 192)
        var dirBytes1 = [UInt8](repeating: 0, count: 192 * 192)
        var lastForwardAt: Double = 0

        while true {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastForwardAt > 15.0 {
                lastForwardAt = now
                setupAdbForwardIfAvailable()
            }

            lock.lock()
            let qip = questIP
            lock.unlock()

            var hosts: [(String, UInt16)] = [("127.0.0.1", 27280)]
            if let custom = env["VR_TONGUE_CAM_HOST"], !custom.isEmpty {
                hosts.insert((custom, 27280), at: 0)
            }
            if let qip, !qip.isEmpty, qip != "127.0.0.1" {
                hosts.append((qip, 27280))
            }

            var connectedAny = false
            for (host, port) in hosts {
                if streamMJPEG(host: host, port: port,
                               gateModel: gateModel, dirModel: dirModel,
                               gateArr: gateArr, dirArr: dirArr,
                               grayCS: grayCS,
                               gateBytes0: &gateBytes0, gateBytes1: &gateBytes1,
                               dirBytes0: &dirBytes0, dirBytes1: &dirBytes1) {
                    connectedAny = true
                    break
                }
            }
            usleep(connectedAny ? 500_000 : 3_000_000)
        }
    }

    private func connectTCP(host: String, port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { close(fd); return -1 }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if ok != 0 { close(fd); return -1 }
        return fd
    }

    private func streamMJPEG(
        host: String, port: UInt16,
        gateModel: MLModel, dirModel: MLModel,
        gateArr: MLMultiArray, dirArr: MLMultiArray,
        grayCS: CGColorSpace,
        gateBytes0: inout [UInt8], gateBytes1: inout [UInt8],
        dirBytes0: inout [UInt8], dirBytes1: inout [UInt8]
    ) -> Bool {
        let fd = connectTCP(host: host, port: port)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let req = "GET /mouth.mjpg HTTP/1.1\r\nHost: \(host):\(port)\r\nConnection: keep-alive\r\n\r\n"
        let reqBytes = Array(req.utf8)
        let sent = send(fd, reqBytes, reqBytes.count, 0)
        guard sent == reqBytes.count else { return false }

        var tv = timeval(tv_sec: 4, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buf = [UInt8]()
        buf.reserveCapacity(262_144)
        var tmp = [UInt8](repeating: 0, count: 32_768)
        var gotFrame = false

        while true {
            let n = recv(fd, &tmp, tmp.count, 0)
            if n <= 0 { break }
            buf.append(contentsOf: tmp.prefix(n))
            if buf.count > 2_000_000 { buf.removeAll(keepingCapacity: true); continue }

            // Extract latest complete JPEG frame (0xFF 0xD8 ... 0xFF 0xD9) using 0-based [UInt8] indices
            while true {
                guard let soi = findMarker(buf, 0xFF, 0xD8, from: 0) else {
                    if buf.count > 4096 { buf.removeFirst(buf.count - 4) }
                    break
                }
                if soi > 0 { buf.removeFirst(soi) }
                guard let eoi = findMarker(buf, 0xFF, 0xD9, from: 2) else { break }
                let end = eoi + 2
                guard end <= buf.count else { break }
                let jpeg = Data(buf[0..<end])
                buf.removeFirst(end)
                // If another complete JPEG is already queued behind this one, skip to newest for lowest latency
                if let nextSoi = findMarker(buf, 0xFF, 0xD8, from: 0),
                   findMarker(buf, 0xFF, 0xD9, from: nextSoi + 2) != nil {
                    continue
                }
                gotFrame = true
                autoreleasepool {
                    processStereoJPEG(jpeg, host: host,
                                      gateModel: gateModel, dirModel: dirModel,
                                      gateArr: gateArr, dirArr: dirArr,
                                      grayCS: grayCS,
                                      gateBytes0: &gateBytes0, gateBytes1: &gateBytes1,
                                      dirBytes0: &dirBytes0, dirBytes1: &dirBytes1)
                }
            }
        }
        return gotFrame
    }

    private func findMarker(_ bytes: [UInt8], _ b0: UInt8, _ b1: UInt8, from start: Int) -> Int? {
        let count = bytes.count
        guard start >= 0 && count >= start + 2 else { return nil }
        return bytes.withUnsafeBufferPointer { ptr -> Int? in
            guard let base = ptr.baseAddress else { return nil }
            var i = start
            let limit = count - 1
            while i < limit {
                if base[i] == b0 && base[i + 1] == b1 { return i }
                i += 1
            }
            return nil
        }
    }

    private func fillStereoArray(
        img: CGImage, size: Int,
        grayCS: CGColorSpace,
        buf0: inout [UInt8], buf1: inout [UInt8],
        arr: MLMultiArray
    ) -> Bool {
        let w = img.width, h = img.height
        guard w >= 800 && h >= 400 else { return false }
        let halfW = 400
        guard let leftCrop = img.cropping(to: CGRect(x: 0, y: 0, width: halfW, height: 400)),
              let rightCrop = img.cropping(to: CGRect(x: halfW, y: 0, width: halfW, height: 400)) else { return false }

        let count = size * size
        buf0.withUnsafeMutableBytes { raw in
            if let ctx = CGContext(data: raw.baseAddress, width: size, height: size, bitsPerComponent: 8,
                                   bytesPerRow: size, space: grayCS, bitmapInfo: 0) {
                ctx.interpolationQuality = .medium
                ctx.draw(leftCrop, in: CGRect(x: 0, y: 0, width: size, height: size))
            }
        }
        buf1.withUnsafeMutableBytes { raw in
            if let ctx = CGContext(data: raw.baseAddress, width: size, height: size, bitsPerComponent: 8,
                                   bytesPerRow: size, space: grayCS, bitmapInfo: 0) {
                ctx.interpolationQuality = .medium
                ctx.draw(rightCrop, in: CGRect(x: 0, y: 0, width: size, height: size))
            }
        }

        let dst = arr.dataPointer.bindMemory(to: Float.self, capacity: count * 2)
        var div: Float = 255.0
        buf0.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            vDSP_vfltu8(base, 1, dst, 1, vDSP_Length(count))
            vDSP_vsdiv(dst, 1, &div, dst, 1, vDSP_Length(count))
        }
        buf1.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            let dst1 = dst.advanced(by: count)
            vDSP_vfltu8(base, 1, dst1, 1, vDSP_Length(count))
            vDSP_vsdiv(dst1, 1, &div, dst1, 1, vDSP_Length(count))
        }
        return true
    }

    private func processStereoJPEG(
        _ jpeg: Data, host: String,
        gateModel: MLModel, dirModel: MLModel,
        gateArr: MLMultiArray, dirArr: MLMultiArray,
        grayCS: CGColorSpace,
        gateBytes0: inout [UInt8], gateBytes1: inout [UInt8],
        dirBytes0: inout [UInt8], dirBytes1: inout [UInt8]
    ) {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
        guard fillStereoArray(img: img, size: 224, grayCS: grayCS, buf0: &gateBytes0, buf1: &gateBytes1, arr: gateArr),
              fillStereoArray(img: img, size: 192, grayCS: grayCS, buf0: &dirBytes0, buf1: &dirBytes1, arr: dirArr) else { return }

        guard let gateIn = try? MLDictionaryFeatureProvider(dictionary: ["cameras": gateArr]),
              let dirIn = try? MLDictionaryFeatureProvider(dictionary: ["cameras": dirArr]),
              let gateOut = try? gateModel.prediction(from: gateIn),
              let dirOut = try? dirModel.prediction(from: dirIn),
              let gVals = gateOut.featureValue(for: "values")?.multiArrayValue,
              let dVals = dirOut.featureValue(for: "values")?.multiArrayValue,
              gVals.count >= 10, dVals.count >= 10 else { return }

        var raw = [Float](repeating: 0, count: 10)
        raw[0] = gVals[0].floatValue
        for i in 1..<10 { raw[i] = dVals[i].floatValue }
        for i in 0..<10 { if !raw[i].isFinite { raw[i] = 0 } }

        let now = ProcessInfo.processInfo.systemUptime
        if emaInitialized && now - emaUpdatedAt > 0.30 {
            emaInitialized = false
            visVisible = false
            smoothAt = 0
        }

        // 1. TongueMotionFilter (adaptive EMA at 24 FPS equivalent, smoothing = 0.35)
        if !emaInitialized {
            emaValues = raw
            emaInitialized = true
        } else {
            let dt = min(max(now - emaUpdatedAt, 0.001), 0.10)
            let baseSmooth: Float = 0.35
            for i in 0..<10 {
                let isMotion: Float = (i == 0) ? 0.0 : 1.0
                let movement = max(0, min(1, (abs(raw[i] - emaValues[i]) - 0.06) / 0.30))
                let a24 = baseSmooth + (0.90 - baseSmooth) * movement * isMotion
                let alpha = 1.0 - powf(1.0 - a24, Float(dt * 24.0))
                emaValues[i] += alpha * (raw[i] - emaValues[i])
            }
        }
        emaUpdatedAt = now

        // 2. Visibility fusion (0.60 * camera + 0.40 * native OpenXR TongueOut, threshold 0.50, hysteresis 0.40, 0.22s hold)
        // When calibrated with visFloor/extFloor, suppress resting-mouth false positives while
        // keeping side-tongue poses visible even when native OpenXR TongueOut dips toward 0.
        let feat512 = extractStereoVisualFeature(bytes0: dirBytes0, bytes1: dirBytes1)
        pollCalibrationCommand(now: now)
        refreshCalibrationIfNeeded(now: now)
        lock.lock()
        let native = (now - nativeTongueAt < 0.30) ? nativeTongueOut : 0.0
        lock.unlock()

        let camVis = max(0, min(1, emaValues[0]))
        let camExt = max(0, min(1, emaValues[1]))
        if let step = recStep, (recSamples[step]?.count ?? 0) < 80 {
            recSamples[step, default: []].append(CalSample(
                feat: feat512,
                rawH: max(-1, min(1, emaValues[2])),
                rawV: max(-1, min(1, emaValues[3])),
                vis: camVis,
                ext: camExt
            ))
        }
        func clamp01(_ x: Float) -> Float { max(0, min(1, x)) }
        func clamp11(_ x: Float) -> Float { max(-1, min(1, x)) }
        let (calHoriz, calVert, visPred) = predictCalibrated2D(feat: feat512, rawH: clamp11(emaValues[2]), rawV: clamp11(emaValues[3]), now: now)

        let activeVals: [Float]
        let isVisible: Bool
        let passGate: Bool
        if let vp = visPred {
            // Personalized stereo visual gate: stays rock-solid open on Left/Right/Up/Down/Center poses
            // even when stock v15-gate or native OpenXR TongueOut dips, while rejecting closed Neutral mouth.
            let fusedV = 0.65 * vp + 0.35 * native
            passGate = visVisible
                ? (vp >= 0.34 || fusedV >= 0.32 || native >= 0.25)
                : (vp >= 0.50 || fusedV >= 0.48 || native >= 0.42)
        } else if cal.enabled && cal.visFloor > 0.05 {
            let camScore = max(0, min(1, (camVis - cal.visFloor) / max(0.15, 0.92 - cal.visFloor)))
            let fusedCal = 0.60 * camScore + 0.40 * native
            let extThresh = max(0.28, cal.extFloor + 0.14)
            passGate = visVisible
                ? (fusedCal >= 0.35 || native >= 0.25 || (camScore >= 0.40 && camExt >= extThresh))
                : (fusedCal >= 0.45 || native >= 0.40)
        } else {
            let fusedVis = 0.60 * camVis + 0.40 * native
            passGate = visVisible
                ? (fusedVis >= 0.40 || (camVis >= 0.62 && camExt >= 0.30))
                : (fusedVis >= 0.50)
        }
        if passGate {
            visVisible = true
            visLastConfAt = now
            visLastConfVals = emaValues
            activeVals = emaValues
            isVisible = true
        } else if visVisible && (now - visLastConfAt <= 0.22) {
            activeVals = visLastConfVals
            isVisible = true
        } else {
            visVisible = false
            activeVals = emaValues
            isVisible = false
        }

        // 3. Map to 12 VRCFT tongue channels & apply slew-rate smoothing
        var target = [Float](repeating: 0, count: 12)
        if isVisible {
            let horiz = calHoriz
            let vert = calVert
            let twist = clamp11(activeVals[9])
            let visualExt = visPred.map { clamp01($0 * 0.92) } ?? 0
            target[0] = max(clamp01(activeVals[1]), visualExt)  // extension (keep extended on far Left/Right!)
            target[1] = clamp01(max(vert, 0))                   // up
            target[2] = clamp01(max(-vert, 0))                  // down
            target[3] = clamp01(max(-horiz, 0))                 // left
            target[4] = clamp01(max(horiz, 0))                  // right
            target[5] = clamp01(activeVals[6])        // roll
            target[6] = clamp01(activeVals[5])        // bend_down
            target[7] = clamp01(activeVals[4])        // curl_up
            target[8] = clamp01(activeVals[8])        // squish
            target[9] = clamp01(activeVals[7])        // flat
            target[10] = clamp01(max(-twist, 0))      // twist_left
            target[11] = clamp01(max(twist, 0))       // twist_right
        }

        if smoothAt == 0 {
            smooth12 = target
        } else {
            let dt = Float(min(max(now - smoothAt, 0.0), 0.04))
            let maxRise = dt / 0.10
            let maxFall = dt / 0.12
            for i in 0..<12 {
                let delta = max(-maxFall, min(maxRise, target[i] - smooth12[i]))
                smooth12[i] = clamp01(smooth12[i] + delta)
            }
        }
        smoothAt = now

        let res = ExpandedTongue(
            ext: smooth12[0], up: smooth12[1], down: smooth12[2],
            left: smooth12[3], right: smooth12[4], roll: smooth12[5],
            bendDown: smooth12[6], curlUp: smooth12[7], squish: smooth12[8],
            flat: smooth12[9], twistLeft: smooth12[10], twistRight: smooth12[11]
        )

        // Stream lightweight telemetry (~20 Hz) to Obelisk FX for the interactive calibration wizard
        if now - lastTelemetrySentAt >= 0.05 {
            lastTelemetrySentAt = now
            toHost([
                "qvb": "tongue_sample",
                "vis": Double(visPred ?? camVis),
                "native": Double(native),
                "ext": Double(visPred != nil ? max(camExt, (visPred ?? 0) * 0.92) : camExt),
                "rawH": Double(emaValues[2]),
                "rawV": Double(emaValues[3]),
                "calX": Double(calHoriz),
                "calY": Double(calVert),
                "visible": isVisible
            ])
        }

        var shouldLog = false
        lock.lock()
        latestValues = res
        latestAt = now
        if !loggedActive { loggedActive = true; shouldLog = true }
        lock.unlock()
        if shouldLog {
            print("[vrcft] Rooted Quest Pro Expanded Tongue Tracking active (CoreML ANE · http://\(host):27280/mouth.mjpg)")
        }
    }
}

// MARK: - Quest Pro Eye & Face Tracking → VRCFaceTracking / VRChat OSC (127.0.0.1:9000)
/// Receives binary packet 0x0C from the Obelisk VR Quest APK (XR_FB_eye_tracking_social +
/// XR_FB_face_tracking2 70-expression weights) and streams both VRChat native eye tracking
/// (`/tracking/eye/*`) and VRCFaceTracking v5 Unified Expressions (`FT/v2/*`, `v2/*`, plus
/// automatic Jerry's Templates binary-bool discovery from VRChat's avatar OSC JSON).
final class VRCFaceTrackingOSC {
    static let shared = VRCFaceTrackingOSC()

    private enum UEParam: Int, CaseIterable {
        case EyeLeftX = 0, EyeLeftY, EyeRightX, EyeRightY, EyeX, EyeY
        case EyeClosedLeft, EyeClosedRight, EyeOpenLeft, EyeOpenRight
        case EyeLidLeft, EyeLidRight, EyeLid
        case EyeLidExpandedLeft, EyeLidExpandedRight, EyeLidExpanded
        case EyeLidExpandedSqueezeLeft, EyeLidExpandedSqueezeRight, EyeLidExpandedSqueeze
        case EyeSquintLeft, EyeSquintRight, EyeSqueezeLeft, EyeSqueezeRight, EyeWideLeft, EyeWideRight
        case BrowPinchLeft, BrowPinchRight, BrowLowererLeft, BrowLowererRight
        case BrowInnerUpLeft, BrowInnerUpRight, BrowOuterUpLeft, BrowOuterUpRight
        case BrowUpLeft, BrowUpRight, BrowDownLeft, BrowDownRight
        case BrowExpressionLeft, BrowExpressionRight
        case CheekPuffLeft, CheekPuffRight, CheekSuckLeft, CheekSuckRight
        case CheekPuffSuckLeft, CheekPuffSuckRight
        case CheekSquintLeft, CheekSquintRight, NoseSneerLeft, NoseSneerRight, NoseSneer
        case JawOpen, JawLeft, JawRight, JawX, JawForward, MouthClosed, JawClench
        case MouthUpperUpLeft, MouthUpperUpRight, MouthUpperUp
        case MouthLowerDownLeft, MouthLowerDownRight, MouthLowerDown
        case MouthCornerPullLeft, MouthCornerPullRight, MouthCornerSlantLeft, MouthCornerSlantRight
        case MouthFrownLeft, MouthFrownRight
        case MouthStretchLeft, MouthStretchRight, MouthDimpleLeft, MouthDimpleRight
        case MouthRaiserUpper, MouthRaiserLower, MouthPressLeft, MouthPressRight, MouthPress
        case MouthTightenerLeft, MouthTightenerRight
        case MouthUpperLeft, MouthUpperRight, MouthLowerLeft, MouthLowerRight, MouthX
        case SmileFrownLeft, SmileFrownRight, SmileSadLeft, SmileSadRight
        case LipSuckUpperLeft, LipSuckUpperRight, LipSuckUpper
        case LipSuckLowerLeft, LipSuckLowerRight, LipSuckLower, LipSuck
        case LipFunnelUpperLeft, LipFunnelUpperRight, LipFunnelLowerLeft, LipFunnelLowerRight
        case LipFunnelUpper, LipFunnelLower, LipFunnel
        case LipPuckerUpperLeft, LipPuckerUpperRight, LipPuckerLowerLeft, LipPuckerLowerRight
        case LipPucker, LipPuckerFunnel
        case TongueOut, TongueLongStep1, TongueLongStep2, TongueUp, TongueDown, TongueLeft, TongueRight
        case TongueY, TongueX, TongueCurlUp, TongueBendDown, TongueRoll, TongueFlat, TongueSquish
        case TongueTwistLeft, TongueTwistRight

        static let count = UEParam.allCases.count
        static let indexByName: [String: Int] = {
            var m: [String: Int] = [:]
            m.reserveCapacity(UEParam.allCases.count)
            for p in UEParam.allCases { m[String(describing: p)] = p.rawValue }
            return m
        }()
    }

    private struct ResolvedFloatBinding {
        let paramIdx: Int
        let oscFloatPrefix: [UInt8]   // pre-padded OSC address + ",f\0\0"
        let lastIdx: Int
    }

    private struct ResolvedBinaryBit {
        let weight: Int
        let oscTrue: [UInt8]
        let oscFalse: [UInt8]
        let lastIdx: Int
    }

    private struct ResolvedBinaryBinding {
        let paramIdx: Int
        let bits: [ResolvedBinaryBit]
        let negTrue: [UInt8]?
        let negFalse: [UInt8]?
        let negLastIdx: Int
        let maxInt: Int
    }

    private struct ResolvedStatusBool {
        let oscTrue: [UInt8]
        let oscFalse: [UInt8]
        let isEye: Bool
        let lastIdx: Int
    }

    private struct BinaryBinding {
        let key: String
        let bits: [(weight: Int, address: String)]
        let negativeAddress: String?
        let maxInt: Int
    }

    private let lock = NSLock()
    private var sock: Int32 = -1
    private var dest = sockaddr_in()
    private let toggleCache = WatchedFileCache<Bool>(
        path: "ft-toggle.txt", initial: env["VR_FACE_TRACKING"] != "0"
    ) { txt, prev in
        guard let txt else { return prev }
        let t = txt.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? prev : (t != "0")
    }
    private var lastFullRefresh: UInt64 = 0
    private var lastAvatarScan: UInt64 = 0
    private var loggedActive = false
    private var listenerStarted = false
    private var currentAvatarId: String?

    private var avatarFloatBindings: [ResolvedFloatBinding] = []
    private var avatarBinaryBindings: [ResolvedBinaryBinding] = []
    private var avatarStatusBools: [ResolvedStatusBool] = []
    private var avatarFloatLast: [Float] = []
    private var avatarFloatValid: [Bool] = []
    private var avatarBoolLast: [Bool] = []
    private var avatarBoolValid: [Bool] = []
    private var avatarLoadedName: String = ""

    private let fallbackBindings: [ResolvedFloatBinding]
    private var fallbackFloatLast: [Float]
    private var fallbackFloatValid: [Bool]

    private var rawWeights = [Float](repeating: 0, count: 70)
    private var ueValues = [Float](repeating: 0, count: UEParam.count)
    private var ueGen = [UInt64](repeating: 0, count: UEParam.count)
    private var curGen: UInt64 = 0
    private var bundleBuf: [UInt8] = {
        var b = Array("#bundle\0".utf8) + [0, 0, 0, 0, 0, 0, 0, 1]
        b.reserveCapacity(1400)
        return b
    }()
    private var bundleCount = 0

    private static let oscLeftRightPitchYawHeader = oscPadBytes("/tracking/eye/LeftRightPitchYaw") + oscPadBytes(",ffff")
    private static let oscEyesClosedHeader = oscPadBytes("/tracking/eye/EyesClosedAmount") + oscPadBytes(",f")

    private static let fallbackKeys: [String] = [
        "EyeLeftX", "EyeLeftY", "EyeRightX", "EyeRightY", "EyeX", "EyeY",
        "EyeClosedLeft", "EyeClosedRight", "EyeOpenLeft", "EyeOpenRight",
        "EyeLidLeft", "EyeLidRight", "EyeLid", "EyeLidExpandedLeft", "EyeLidExpandedRight", "EyeLidExpanded",
        "EyeLidExpandedSqueezeLeft", "EyeLidExpandedSqueezeRight", "EyeLidExpandedSqueeze",
        "EyeSquintLeft", "EyeSquintRight", "EyeWideLeft", "EyeWideRight",
        "BrowPinchLeft", "BrowPinchRight", "BrowLowererLeft", "BrowLowererRight",
        "BrowInnerUpLeft", "BrowInnerUpRight", "BrowOuterUpLeft", "BrowOuterUpRight",
        "BrowUpLeft", "BrowUpRight", "BrowDownLeft", "BrowDownRight",
        "BrowExpressionLeft", "BrowExpressionRight",
        "CheekPuffLeft", "CheekPuffRight", "CheekSuckLeft", "CheekSuckRight",
        "CheekPuffSuckLeft", "CheekPuffSuckRight",
        "CheekSquintLeft", "CheekSquintRight", "NoseSneerLeft", "NoseSneerRight", "NoseSneer",
        "JawOpen", "JawLeft", "JawRight", "JawX", "JawForward", "MouthClosed",
        "MouthUpperUpLeft", "MouthUpperUpRight", "MouthUpperUp",
        "MouthLowerDownLeft", "MouthLowerDownRight", "MouthLowerDown",
        "MouthCornerPullLeft", "MouthCornerPullRight", "MouthFrownLeft", "MouthFrownRight",
        "MouthStretchLeft", "MouthStretchRight", "MouthDimpleLeft", "MouthDimpleRight",
        "MouthRaiserUpper", "MouthRaiserLower", "MouthPressLeft", "MouthPressRight", "MouthPress",
        "MouthTightenerLeft", "MouthTightenerRight", "MouthX",
        "SmileFrownLeft", "SmileFrownRight", "SmileSadLeft", "SmileSadRight",
        "LipSuckUpperLeft", "LipSuckUpperRight", "LipSuckUpper",
        "LipSuckLowerLeft", "LipSuckLowerRight", "LipSuckLower",
        "LipFunnelUpperLeft", "LipFunnelUpperRight", "LipFunnelLowerLeft", "LipFunnelLowerRight",
        "LipPuckerUpperLeft", "LipPuckerUpperRight", "LipPuckerLowerLeft", "LipPuckerLowerRight",
        "LipPucker", "LipFunnel", "LipSuck",
        "TongueOut", "TongueLongStep1", "TongueLongStep2", "TongueUp", "TongueDown", "TongueLeft", "TongueRight",
        "TongueY", "TongueX", "TongueCurlUp", "TongueBendDown", "TongueRoll", "TongueFlat", "TongueSquish",
        "TongueTwistLeft", "TongueTwistRight"
    ]

    private init() {
        let port = UInt16(env["VR_OSC_PORT"] ?? "") ?? 9000
        dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = port.bigEndian
        dest.sin_addr.s_addr = inet_addr("127.0.0.1")

        var fb: [ResolvedFloatBinding] = []
        fb.reserveCapacity(Self.fallbackKeys.count * 2)
        var idx = 0
        for key in Self.fallbackKeys {
            guard let pIdx = UEParam.indexByName[key] else { continue }
            fb.append(ResolvedFloatBinding(paramIdx: pIdx, oscFloatPrefix: Self.oscFloatPrefix("/avatar/parameters/FT/v2/\(key)"), lastIdx: idx))
            idx += 1
            fb.append(ResolvedFloatBinding(paramIdx: pIdx, oscFloatPrefix: Self.oscFloatPrefix("/avatar/parameters/v2/\(key)"), lastIdx: idx))
            idx += 1
        }
        self.fallbackBindings = fb
        self.fallbackFloatLast = [Float](repeating: 0, count: idx)
        self.fallbackFloatValid = [Bool](repeating: false, count: idx)
    }

    private func ensureSocket() -> Int32 {
        if sock >= 0 { return sock }
        sock = socket(AF_INET, SOCK_DGRAM, 0)
        return sock
    }

    private func startAvatarListenerIfNeeded() {
        guard !listenerStarted else { return }
        listenerStarted = true
        let recvPort = UInt16(env["VR_OSC_RECV_PORT"] ?? "") ?? 9001
        Thread.detachNewThread { [weak self] in
            let s = socket(AF_INET, SOCK_DGRAM, 0)
            guard s >= 0 else { return }
            defer { close(s) }
            var one: Int32 = 1
            setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = recvPort.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else { return }
            var buf = [UInt8](repeating: 0, count: 1024)
            while true {
                let n = recv(s, &buf, buf.count, 0)
                if n <= 0 { usleep(100_000); continue }
                if let avtr = Self.parseAvatarChangeOSC(Data(buf.prefix(n))) {
                    self?.onAvatarChanged(avtr)
                }
            }
        }
    }

    private static func parseAvatarChangeOSC(_ data: Data) -> String? {
        let prefix = Array("/avatar/change\0".utf8)
        guard data.count > prefix.count + 4, Array(data.prefix(prefix.count)) == prefix else { return nil }
        // Advance past padded address ("/avatar/change" is 14 bytes -> padded to 16)
        var idx = 16
        // Type tag ",s\0\0" -> 4 bytes
        guard idx + 4 <= data.count, data[idx] == UInt8(ascii: ","), data[idx + 1] == UInt8(ascii: "s") else { return nil }
        idx += 4
        var end = idx
        while end < data.count && data[end] != 0 { end += 1 }
        guard end > idx else { return nil }
        return String(decoding: data[idx..<end], as: UTF8.self)
    }

    private func onAvatarChanged(_ avatarId: String) {
        lock.lock()
        currentAvatarId = avatarId
        lastAvatarScan = 0
        for i in avatarFloatValid.indices { avatarFloatValid[i] = false }
        for i in avatarBoolValid.indices { avatarBoolValid[i] = false }
        for i in fallbackFloatValid.indices { fallbackFloatValid[i] = false }
        lock.unlock()
    }

    private func refreshAvatarConfigIfNeeded(now: UInt64) {
        guard now - lastAvatarScan > 8_000_000_000 else { return }
        lastAvatarScan = now
        let targetId = currentAvatarId
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.scanAvatarOscJson(preferredAvatarId: targetId)
        }
    }

    private func scanAvatarOscJson(preferredAvatarId: String?) {
        let fm = FileManager.default
        let base = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/com.zagrios.obelisk/Prefixes")
        guard let prefixes = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { return }

        var candidates: [(url: URL, mtime: Date)] = []
        for pref in prefixes {
            for rel in ["prefix/drive_c/users", "drive_c/users"] {
                let usersDir = pref.appendingPathComponent(rel)
                guard let users = try? fm.contentsOfDirectory(at: usersDir, includingPropertiesForKeys: nil) else { continue }
                for u in users {
                    let oscDir = u.appendingPathComponent("AppData/LocalLow/VRChat/VRChat/OSC")
                    guard let usrDirs = try? fm.contentsOfDirectory(at: oscDir, includingPropertiesForKeys: nil) else { continue }
                    for usr in usrDirs {
                        let avDir = usr.appendingPathComponent("Avatars")
                        guard let files = try? fm.contentsOfDirectory(at: avDir, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
                        for f in files where f.pathExtension == "json" {
                            if let prefId = preferredAvatarId, f.deletingPathExtension().lastPathComponent == prefId {
                                candidates.insert((f, Date.distantFuture), at: 0)
                            } else {
                                let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                                candidates.append((f, m))
                            }
                        }
                    }
                }
            }
        }
        guard let best = candidates.max(by: { $0.mtime < $1.mtime })?.url,
              var raw = try? Data(contentsOf: best) else { return }
        // VRChat writes avatar OSC JSON files with a UTF-8 BOM (EF BB BF)
        if raw.count >= 3 && raw[0] == 0xEF && raw[1] == 0xBB && raw[2] == 0xBF {
            raw = raw.dropFirst(3)
        }
        guard let json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let params = json["parameters"] as? [[String: Any]] else { return }

        let knownKeys = Set(Self.fallbackKeys + [
            "EyeSqueezeLeft", "EyeSqueezeRight", "JawClench",
            "MouthCornerSlantLeft", "MouthCornerSlantRight",
            "MouthUpperLeft", "MouthUpperRight", "MouthLowerLeft", "MouthLowerRight",
            "LipFunnelUpper", "LipFunnelLower", "LipPuckerFunnel",
            "TongueFlat", "TongueDown"
        ])

        var floatBindings: [(address: String, key: String)] = []
        var statusBools: [(address: String, isEye: Bool)] = []
        struct BinAccum {
            var key: String
            var bits: [(Int, String)] = []
            var neg: String?
        }
        var binMap: [String: BinAccum] = [:]

        for p in params {
            guard let inp = p["input"] as? [String: Any],
                  let addr = inp["address"] as? String,
                  let typ = inp["type"] as? String,
                  addr.hasPrefix("/avatar/parameters/") else { continue }
            let tail = String(addr.dropFirst("/avatar/parameters/".count))
            let comps = tail.split(separator: "/").map(String.init)
            guard let leaf = comps.last else { continue }
            let prefixPath = comps.dropLast().joined(separator: "/")

            if typ == "Float", knownKeys.contains(leaf) {
                floatBindings.append((addr, leaf))
            } else if typ == "Bool" {
                if leaf == "EyeTrackingActive" {
                    statusBools.append((addr, true))
                } else if leaf == "LipTrackingActive" {
                    statusBools.append((addr, false))
                } else if leaf.hasSuffix("Negative") {
                    let baseKey = String(leaf.dropLast("Negative".count))
                    if knownKeys.contains(baseKey) {
                        let groupKey = prefixPath + "/" + baseKey
                        var acc = binMap[groupKey] ?? BinAccum(key: baseKey)
                        acc.neg = addr
                        binMap[groupKey] = acc
                    }
                } else {
                    var digits = ""
                    var idx = leaf.endIndex
                    while idx > leaf.startIndex {
                        let prev = leaf.index(before: idx)
                        if leaf[prev].isNumber { digits.insert(leaf[prev], at: digits.startIndex); idx = prev }
                        else { break }
                    }
                    if !digits.isEmpty, let bitVal = Int(digits), bitVal > 0, (bitVal & (bitVal - 1)) == 0 {
                        let baseKey = String(leaf[..<idx])
                        if knownKeys.contains(baseKey) {
                            let groupKey = prefixPath + "/" + baseKey
                            var acc = binMap[groupKey] ?? BinAccum(key: baseKey)
                            acc.bits.append((bitVal, addr))
                            binMap[groupKey] = acc
                        }
                    }
                }
            }
        }

        let binaryBindings: [BinaryBinding] = binMap.values.compactMap { acc in
            guard !acc.bits.isEmpty else { return nil }
            let sorted = acc.bits.sorted { $0.0 < $1.0 }
            let maxVal = sorted.reduce(0) { $0 + $1.0 }
            return BinaryBinding(key: acc.key, bits: sorted, negativeAddress: acc.neg, maxInt: maxVal)
        }

        let avName = (json["name"] as? String) ?? best.deletingPathExtension().lastPathComponent
        guard !floatBindings.isEmpty || !binaryBindings.isEmpty else { return }

        var resolvedFloats: [ResolvedFloatBinding] = []
        resolvedFloats.reserveCapacity(floatBindings.count)
        for (idx, fb) in floatBindings.enumerated() {
            if let pIdx = UEParam.indexByName[fb.key] {
                resolvedFloats.append(ResolvedFloatBinding(
                    paramIdx: pIdx, oscFloatPrefix: Self.oscFloatPrefix(fb.address), lastIdx: idx
                ))
            }
        }
        var boolCount = 0
        var resolvedStatuses: [ResolvedStatusBool] = []
        resolvedStatuses.reserveCapacity(statusBools.count)
        for sb in statusBools {
            resolvedStatuses.append(ResolvedStatusBool(
                oscTrue: Self.oscBoolBytes(sb.address, true),
                oscFalse: Self.oscBoolBytes(sb.address, false),
                isEye: sb.isEye,
                lastIdx: boolCount
            ))
            boolCount += 1
        }
        var resolvedBins: [ResolvedBinaryBinding] = []
        resolvedBins.reserveCapacity(binaryBindings.count)
        for bb in binaryBindings {
            guard let pIdx = UEParam.indexByName[bb.key] else { continue }
            var negTrue: [UInt8]? = nil, negFalse: [UInt8]? = nil, negIdx = -1
            if let na = bb.negativeAddress {
                negTrue = Self.oscBoolBytes(na, true)
                negFalse = Self.oscBoolBytes(na, false)
                negIdx = boolCount
                boolCount += 1
            }
            var rBits: [ResolvedBinaryBit] = []
            rBits.reserveCapacity(bb.bits.count)
            for bit in bb.bits {
                rBits.append(ResolvedBinaryBit(
                    weight: bit.weight,
                    oscTrue: Self.oscBoolBytes(bit.address, true),
                    oscFalse: Self.oscBoolBytes(bit.address, false),
                    lastIdx: boolCount
                ))
                boolCount += 1
            }
            resolvedBins.append(ResolvedBinaryBinding(
                paramIdx: pIdx, bits: rBits, negTrue: negTrue, negFalse: negFalse,
                negLastIdx: negIdx, maxInt: bb.maxInt
            ))
        }

        lock.lock()
        let changed = avName != avatarLoadedName || resolvedFloats.count != avatarFloatBindings.count || resolvedBins.count != avatarBinaryBindings.count
        avatarFloatBindings = resolvedFloats
        avatarBinaryBindings = resolvedBins
        avatarStatusBools = resolvedStatuses
        avatarLoadedName = avName
        if changed || avatarFloatLast.count != resolvedFloats.count {
            avatarFloatLast = [Float](repeating: 0, count: resolvedFloats.count)
            avatarFloatValid = [Bool](repeating: false, count: resolvedFloats.count)
        }
        if changed || avatarBoolLast.count != boolCount {
            avatarBoolLast = [Bool](repeating: false, count: boolCount)
            avatarBoolValid = [Bool](repeating: false, count: boolCount)
        }
        if changed {
            for i in fallbackFloatValid.indices { fallbackFloatValid[i] = false }
        }
        lock.unlock()
        if changed {
            print("[vrcft] Matched VRChat avatar «\(avName)» (\(resolvedFloats.count) float, \(resolvedBins.count) binary FT params)")
        }
    }

    func ingest(_ payload: Data) {
        // Payload layout (after 0x0C tag):
        // [0] flags (u8), [1..2] weightCount (u16 LE),
        // [3..18] leftQ (4f), [19..34] rightQ (4f), [35..42] eyeConf (2f), [43..] weights (Nf)
        guard payload.count >= 43 else { return }
        guard toggleCache.get() else { return }
        let now = DispatchTime.now().uptimeNanoseconds

        lock.lock()
        startAvatarListenerIfNeeded()
        refreshAvatarConfigIfNeeded(now: now)
        let firstLog = !loggedActive
        if firstLog { loggedActive = true }
        let forceRefresh = now - lastFullRefresh > 5_000_000_000
        if forceRefresh { lastFullRefresh = now }
        let fd = ensureSocket()
        let portNum = UInt16(bigEndian: dest.sin_port)

        let base = payload.startIndex
        let flags = payload[base]
        let weightCount = Int(payload[base + 1]) | (Int(payload[base + 2]) << 8)
        guard payload.count >= 43 + weightCount * 4 else { lock.unlock(); return }

        func readF(_ offset: Int) -> Float {
            var bits: UInt32 = 0
            let i = base + offset
            bits |= UInt32(payload[i])
            bits |= UInt32(payload[i + 1]) << 8
            bits |= UInt32(payload[i + 2]) << 16
            bits |= UInt32(payload[i + 3]) << 24
            let f = Float(bitPattern: bits)
            return f.isFinite ? f : 0
        }

        let leftValid = (flags & 0x01) != 0
        let rightValid = (flags & 0x02) != 0
        let faceValid = (flags & 0x04) != 0

        if firstLog {
            print("[vrcft] Quest Pro Eye & Face Tracking active → VRChat OSC 127.0.0.1:\(portNum) (eye=\(leftValid || rightValid), face=\(faceValid), weights=\(weightCount))")
        }

        if faceValid {
            let n = min(weightCount, 70)
            for idx in 0..<n { rawWeights[idx] = max(0, min(1, readF(43 + idx * 4))) }
            if n < 70 { for idx in n..<70 { rawWeights[idx] = 0 } }
        }

        // Convert OpenXR VIEW-space gaze quaternion to pitch/yaw
        func gazeAngles(offset: Int) -> (yawRad: Float, pitchUpRad: Float) {
            let qx = readF(offset), qy = readF(offset + 4), qz = readF(offset + 8), qw = readF(offset + 12)
            // Forward (0, 0, -1) rotated by q
            let dx = -2 * (qx * qz + qw * qy)
            let dy = -2 * (qy * qz - qw * qx)
            let dz = -(1 - 2 * (qx * qx + qy * qy))
            let fwd = max(0.001 as Float, -dz)
            return (atan2f(dx, fwd), atan2f(dy, fwd))
        }

        let lAng: (yawRad: Float, pitchUpRad: Float) = leftValid ? gazeAngles(offset: 3) : (0, 0)
        let rAng: (yawRad: Float, pitchUpRad: Float) = rightValid ? gazeAngles(offset: 19) : lAng
        let useL = leftValid ? lAng : rAng
        let useR = rightValid ? rAng : lAng
        let rad2deg: Float = 180.0 / Float.pi
        let maxYaw: Float = 45.0 * Float.pi / 180.0
        let maxPitch: Float = 35.0 * Float.pi / 180.0
        @inline(__always) func clamp11(_ x: Float) -> Float { max(-1, min(1, x)) }
        @inline(__always) func clamp01(_ x: Float) -> Float { max(0, min(1, x)) }

        let eyeLeftX = clamp11(useL.yawRad / maxYaw)
        let eyeLeftY = clamp11(useL.pitchUpRad / maxPitch)
        let eyeRightX = clamp11(useR.yawRad / maxYaw)
        let eyeRightY = clamp11(useR.pitchUpRad / maxPitch)
        let eyeX = (eyeLeftX + eyeRightX) * 0.5
        let eyeY = (eyeLeftY + eyeRightY) * 0.5

        // Reset enum-indexed Unified Expressions table in O(1) via generation counter
        curGen &+= 1
        if curGen == 0 {
            curGen = 1
            for i in ueGen.indices { ueGen[i] = 0 }
        }
        @inline(__always) func setUE(_ p: UEParam, _ val: Float) {
            let idx = p.rawValue
            ueValues[idx] = val
            ueGen[idx] = curGen
        }

        // 1. VRChat Native Eye Tracking OSC (works on ALL VRChat avatars)
        if leftValid || rightValid {
            let lPitchVrc = max(-90, min(90, -useL.pitchUpRad * rad2deg))
            let lYawVrc = max(-90, min(90, useL.yawRad * rad2deg))
            let rPitchVrc = max(-90, min(90, -useR.pitchUpRad * rad2deg))
            let rYawVrc = max(-90, min(90, useR.yawRad * rad2deg))
            appendOscFloat4(Self.oscLeftRightPitchYawHeader, lPitchVrc, lYawVrc, rPitchVrc, rYawVrc, fd: fd)
        }
        if faceValid {
            let closedAvg = clamp01((rawWeights[12] + rawWeights[13]) * 0.5)
            appendOscFloat1(Self.oscEyesClosedHeader, closedAvg, fd: fd)
        }

        // 2. Populate Unified Expressions v2 array from Meta Quest Pro XrFaceExpression2FB (0..69)
        setUE(.EyeLeftX, eyeLeftX)
        setUE(.EyeLeftY, eyeLeftY)
        setUE(.EyeRightX, eyeRightX)
        setUE(.EyeRightY, eyeRightY)
        setUE(.EyeX, eyeX)
        setUE(.EyeY, eyeY)

        if faceValid {
            let closedL = clamp01(rawWeights[12] - rawWeights[14] * 0.20)
            let closedR = clamp01(rawWeights[13] - rawWeights[15] * 0.20)
            let openL = 1 - closedL, openR = 1 - closedR
            let wideL = rawWeights[59], wideR = rawWeights[60]
            let squintL = rawWeights[28], squintR = rawWeights[29]
            let lidL = clamp01(openL * 0.75 + wideL * 0.25)
            let lidR = clamp01(openR * 0.75 + wideR * 0.25)
            let lidAvg = (lidL + lidR) * 0.5
            setUE(.EyeClosedLeft, closedL)
            setUE(.EyeClosedRight, closedR)
            setUE(.EyeOpenLeft, openL)
            setUE(.EyeOpenRight, openR)
            setUE(.EyeLidLeft, lidL)
            setUE(.EyeLidRight, lidR)
            setUE(.EyeLid, lidAvg)
            setUE(.EyeWideLeft, wideL)
            setUE(.EyeWideRight, wideR)
            setUE(.EyeSquintLeft, squintL)
            setUE(.EyeSquintRight, squintR)
            setUE(.EyeSqueezeLeft, squintL)
            setUE(.EyeSqueezeRight, squintR)
            setUE(.EyeLidExpandedLeft, lidL)
            setUE(.EyeLidExpandedRight, lidR)
            setUE(.EyeLidExpanded, lidAvg)
            let expSqL = openL < 0.05 ? -squintL : lidL
            let expSqR = openR < 0.05 ? -squintR : lidR
            setUE(.EyeLidExpandedSqueezeLeft, clamp11(expSqL))
            setUE(.EyeLidExpandedSqueezeRight, clamp11(expSqR))
            setUE(.EyeLidExpandedSqueeze, clamp11((expSqL + expSqR) * 0.5))

            // Brows
            setUE(.BrowPinchLeft, rawWeights[0])
            setUE(.BrowPinchRight, rawWeights[1])
            setUE(.BrowLowererLeft, rawWeights[0])
            setUE(.BrowLowererRight, rawWeights[1])
            setUE(.BrowInnerUpLeft, rawWeights[22])
            setUE(.BrowInnerUpRight, rawWeights[23])
            setUE(.BrowOuterUpLeft, rawWeights[57])
            setUE(.BrowOuterUpRight, rawWeights[58])
            let browUpL = (rawWeights[22] + rawWeights[57]) * 0.5, browUpR = (rawWeights[23] + rawWeights[58]) * 0.5
            setUE(.BrowUpLeft, browUpL)
            setUE(.BrowUpRight, browUpR)
            setUE(.BrowDownLeft, rawWeights[0])
            setUE(.BrowDownRight, rawWeights[1])
            setUE(.BrowExpressionLeft, clamp11(browUpL - rawWeights[0]))
            setUE(.BrowExpressionRight, clamp11(browUpR - rawWeights[1]))

            // Cheeks & Nose
            setUE(.CheekPuffLeft, rawWeights[2])
            setUE(.CheekPuffRight, rawWeights[3])
            setUE(.CheekSquintLeft, rawWeights[4])
            setUE(.CheekSquintRight, rawWeights[5])
            setUE(.CheekSuckLeft, rawWeights[6])
            setUE(.CheekSuckRight, rawWeights[7])
            setUE(.CheekPuffSuckLeft, clamp11(rawWeights[2] - rawWeights[6]))
            setUE(.CheekPuffSuckRight, clamp11(rawWeights[3] - rawWeights[7]))
            setUE(.NoseSneerLeft, rawWeights[55])
            setUE(.NoseSneerRight, rawWeights[56])
            setUE(.NoseSneer, (rawWeights[55] + rawWeights[56]) * 0.5)

            // Jaw
            setUE(.JawOpen, rawWeights[24])
            setUE(.JawLeft, rawWeights[25])
            setUE(.JawRight, rawWeights[26])
            setUE(.JawX, clamp11(rawWeights[26] - rawWeights[25]))
            setUE(.JawForward, rawWeights[27])
            setUE(.MouthClosed, rawWeights[50])
            setUE(.JawClench, clamp01(rawWeights[50] - rawWeights[24]))

            // Mouth & Lips
            setUE(.MouthUpperUpLeft, rawWeights[61])
            setUE(.MouthUpperUpRight, rawWeights[62])
            setUE(.MouthUpperUp, (rawWeights[61] + rawWeights[62]) * 0.5)
            setUE(.MouthLowerDownLeft, rawWeights[51])
            setUE(.MouthLowerDownRight, rawWeights[52])
            setUE(.MouthLowerDown, (rawWeights[51] + rawWeights[52]) * 0.5)
            setUE(.MouthCornerPullLeft, rawWeights[32])
            setUE(.MouthCornerPullRight, rawWeights[33])
            setUE(.MouthCornerSlantLeft, rawWeights[32])
            setUE(.MouthCornerSlantRight, rawWeights[33])
            setUE(.MouthFrownLeft, rawWeights[30])
            setUE(.MouthFrownRight, rawWeights[31])
            setUE(.MouthStretchLeft, rawWeights[42])
            setUE(.MouthStretchRight, rawWeights[43])
            setUE(.MouthDimpleLeft, rawWeights[10])
            setUE(.MouthDimpleRight, rawWeights[11])
            setUE(.MouthRaiserLower, rawWeights[8])
            setUE(.MouthRaiserUpper, rawWeights[9])
            setUE(.MouthPressLeft, rawWeights[38])
            setUE(.MouthPressRight, rawWeights[39])
            setUE(.MouthPress, (rawWeights[38] + rawWeights[39]) * 0.5)
            setUE(.MouthTightenerLeft, rawWeights[48])
            setUE(.MouthTightenerRight, rawWeights[49])
            setUE(.MouthUpperLeft, rawWeights[53])
            setUE(.MouthUpperRight, rawWeights[54])
            setUE(.MouthLowerLeft, rawWeights[53])
            setUE(.MouthLowerRight, rawWeights[54])
            setUE(.MouthX, clamp11(rawWeights[54] - rawWeights[53]))
            let sfL = clamp11(rawWeights[32] - rawWeights[30]), sfR = clamp11(rawWeights[33] - rawWeights[31])
            setUE(.SmileFrownLeft, sfL)
            setUE(.SmileFrownRight, sfR)
            setUE(.SmileSadLeft, sfL)
            setUE(.SmileSadRight, sfR)

            setUE(.LipSuckLowerLeft, rawWeights[44])
            setUE(.LipSuckUpperLeft, rawWeights[45])
            setUE(.LipSuckLowerRight, rawWeights[46])
            setUE(.LipSuckUpperRight, rawWeights[47])
            setUE(.LipSuckUpper, (rawWeights[45] + rawWeights[47]) * 0.5)
            setUE(.LipSuckLower, (rawWeights[44] + rawWeights[46]) * 0.5)
            setUE(.LipSuck, (rawWeights[44] + rawWeights[45] + rawWeights[46] + rawWeights[47]) * 0.25)

            setUE(.LipFunnelLowerLeft, rawWeights[34])
            setUE(.LipFunnelUpperLeft, rawWeights[35])
            setUE(.LipFunnelLowerRight, rawWeights[36])
            setUE(.LipFunnelUpperRight, rawWeights[37])
            setUE(.LipFunnelUpper, (rawWeights[35] + rawWeights[37]) * 0.5)
            setUE(.LipFunnelLower, (rawWeights[34] + rawWeights[36]) * 0.5)
            let lipFunnel = (rawWeights[34] + rawWeights[35] + rawWeights[36] + rawWeights[37]) * 0.25
            setUE(.LipFunnel, lipFunnel)

            setUE(.LipPuckerUpperLeft, rawWeights[40])
            setUE(.LipPuckerUpperRight, rawWeights[41])
            setUE(.LipPuckerLowerLeft, rawWeights[40])
            setUE(.LipPuckerLowerRight, rawWeights[41])
            let lipPucker = (rawWeights[40] + rawWeights[41]) * 0.5
            setUE(.LipPucker, lipPucker)
            setUE(.LipPuckerFunnel, max(lipPucker, lipFunnel))

            // Tongue (XR_FB_face_tracking2 stock fallback + Rooted Quest Pro CoreML stereo upgrade!)
            let nativeTongueOut: Float = weightCount >= 70 ? rawWeights[68] : 0
            QuestProTongueTracker.shared.updateNativeTongueOut(nativeTongueOut)
            if let exp = QuestProTongueTracker.shared.latestExpandedTongue() {
                setUE(.TongueOut, exp.ext)
                setUE(.TongueLongStep1, clamp01(exp.ext * 2.0))
                setUE(.TongueLongStep2, clamp01(exp.ext * 2.0 - 1.0))
                setUE(.TongueUp, exp.up)
                setUE(.TongueDown, exp.down)
                setUE(.TongueLeft, exp.left)
                setUE(.TongueRight, exp.right)
                setUE(.TongueX, clamp11(exp.right - exp.left))
                setUE(.TongueY, clamp11(exp.up - exp.down))
                setUE(.TongueRoll, exp.roll)
                setUE(.TongueBendDown, exp.bendDown)
                setUE(.TongueCurlUp, exp.curlUp)
                setUE(.TongueSquish, exp.squish)
                setUE(.TongueFlat, exp.flat)
                setUE(.TongueTwistLeft, exp.twistLeft)
                setUE(.TongueTwistRight, exp.twistRight)
            } else if weightCount >= 70 {
                let tongueOut = rawWeights[68]
                setUE(.TongueOut, tongueOut)
                setUE(.TongueLongStep1, clamp01(tongueOut * 2.0))
                setUE(.TongueLongStep2, clamp01(tongueOut * 2.0 - 1.0))
                setUE(.TongueFlat, rawWeights[63])
                setUE(.TongueCurlUp, rawWeights[64])
                let tongueUp = max(rawWeights[64], rawWeights[65])
                setUE(.TongueUp, tongueUp)
                setUE(.TongueY, clamp11(tongueUp - rawWeights[69] * 0.5))
                setUE(.TongueX, 0)
                setUE(.TongueLeft, 0)
                setUE(.TongueRight, 0)
                setUE(.TongueSquish, rawWeights[69])
                setUE(.TongueDown, 0)
                setUE(.TongueBendDown, 0)
                setUE(.TongueRoll, 0)
                setUE(.TongueTwistLeft, 0)
                setUE(.TongueTwistRight, 0)
            }
        }

        if !avatarFloatBindings.isEmpty || !avatarBinaryBindings.isEmpty {
            for s in avatarStatusBools {
                let val = s.isEye ? (leftValid || rightValid) : faceValid
                if forceRefresh || !avatarBoolValid[s.lastIdx] || avatarBoolLast[s.lastIdx] != val {
                    avatarBoolValid[s.lastIdx] = true
                    avatarBoolLast[s.lastIdx] = val
                    appendOscBool(val ? s.oscTrue : s.oscFalse, fd: fd)
                }
            }
            for b in avatarFloatBindings {
                guard ueGen[b.paramIdx] == curGen else { continue }
                let val = ueValues[b.paramIdx]
                if forceRefresh || !avatarFloatValid[b.lastIdx] || abs(val - avatarFloatLast[b.lastIdx]) >= 0.004 {
                    avatarFloatValid[b.lastIdx] = true
                    avatarFloatLast[b.lastIdx] = val
                    appendOscFloat1(b.oscFloatPrefix, val, fd: fd)
                }
            }
            for b in avatarBinaryBindings {
                guard ueGen[b.paramIdx] == curGen else { continue }
                let val = ueValues[b.paramIdx]
                let mag: Float
                if let nt = b.negTrue, let nf = b.negFalse {
                    let isNeg = val < 0
                    if forceRefresh || !avatarBoolValid[b.negLastIdx] || avatarBoolLast[b.negLastIdx] != isNeg {
                        avatarBoolValid[b.negLastIdx] = true
                        avatarBoolLast[b.negLastIdx] = isNeg
                        appendOscBool(isNeg ? nt : nf, fd: fd)
                    }
                    mag = clamp01(abs(val))
                } else {
                    mag = clamp01(val)
                }
                let q = Int((mag * Float(b.maxInt)).rounded())
                for bit in b.bits {
                    let bitOn = (q & bit.weight) != 0
                    if forceRefresh || !avatarBoolValid[bit.lastIdx] || avatarBoolLast[bit.lastIdx] != bitOn {
                        avatarBoolValid[bit.lastIdx] = true
                        avatarBoolLast[bit.lastIdx] = bitOn
                        appendOscBool(bitOn ? bit.oscTrue : bit.oscFalse, fd: fd)
                    }
                }
            }
        } else {
            for b in fallbackBindings {
                guard ueGen[b.paramIdx] == curGen else { continue }
                let val = ueValues[b.paramIdx]
                if forceRefresh || !fallbackFloatValid[b.lastIdx] || abs(val - fallbackFloatLast[b.lastIdx]) >= 0.004 {
                    fallbackFloatValid[b.lastIdx] = true
                    fallbackFloatLast[b.lastIdx] = val
                    appendOscFloat1(b.oscFloatPrefix, val, fd: fd)
                }
            }
        }

        flushBundle(fd: fd)
        lock.unlock()
        QuestProTongueTracker.shared.startIfAvailable()
    }

    private static func oscPadBytes(_ s: String) -> [UInt8] {
        var b = Array(s.utf8)
        b.append(0)
        while b.count % 4 != 0 { b.append(0) }
        return b
    }

    private static func oscFloatPrefix(_ address: String) -> [UInt8] {
        var b = oscPadBytes(address)
        b.append(contentsOf: [UInt8(ascii: ","), UInt8(ascii: "f"), 0, 0])
        return b
    }

    private static func oscBoolBytes(_ address: String, _ value: Bool) -> [UInt8] {
        var b = oscPadBytes(address)
        b.append(contentsOf: [UInt8(ascii: ","), UInt8(ascii: value ? "T" : "F"), 0, 0])
        return b
    }

    private func appendBE32(_ v: UInt32) {
        bundleBuf.append(UInt8((v >> 24) & 0xFF))
        bundleBuf.append(UInt8((v >> 16) & 0xFF))
        bundleBuf.append(UInt8((v >> 8) & 0xFF))
        bundleBuf.append(UInt8(v & 0xFF))
    }

    private func appendOscFloat1(_ header: [UInt8], _ f: Float, fd: Int32) {
        let msgLen = header.count + 4
        if bundleCount > 0 && bundleBuf.count + 4 + msgLen > 1200 { flushBundle(fd: fd) }
        appendBE32(UInt32(msgLen))
        bundleBuf.append(contentsOf: header)
        appendBE32(f.bitPattern)
        bundleCount += 1
    }

    private func appendOscFloat4(_ header: [UInt8], _ f0: Float, _ f1: Float, _ f2: Float, _ f3: Float, fd: Int32) {
        let msgLen = header.count + 16
        if bundleCount > 0 && bundleBuf.count + 4 + msgLen > 1200 { flushBundle(fd: fd) }
        appendBE32(UInt32(msgLen))
        bundleBuf.append(contentsOf: header)
        appendBE32(f0.bitPattern)
        appendBE32(f1.bitPattern)
        appendBE32(f2.bitPattern)
        appendBE32(f3.bitPattern)
        bundleCount += 1
    }

    private func appendOscBool(_ msg: [UInt8], fd: Int32) {
        let msgLen = msg.count
        if bundleCount > 0 && bundleBuf.count + 4 + msgLen > 1200 { flushBundle(fd: fd) }
        appendBE32(UInt32(msgLen))
        bundleBuf.append(contentsOf: msg)
        bundleCount += 1
    }

    private func flushBundle(fd: Int32) {
        guard bundleCount > 0 else { return }
        if fd >= 0 {
            var addr = dest
            bundleBuf.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                _ = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, base, bundleBuf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
        bundleBuf.removeSubrange(16...)
        bundleCount = 0
    }
}

// MARK: - Quest HMD & Controller 6DoF Pose Feeder → SlimeVR Server (VMC OSC, 127.0.0.1:39540)
/// Streams the Quest headset's 6DoF HMD pose and Left/Right Controller poses into SlimeVR Server's
/// built-in VMC receiver (`/VMC/Ext/Hmd/Pos` and `/VMC/Ext/Con/Pos`) so SlimeVR Full-Body Tracking
/// anchors to the user's real-time headset position on macOS without a Windows SteamVR feeder.
///
/// Coordinate conversion matches SlimeVR's `VMCHandler.handleReceivedMessage` (OpenXR right-handed
/// `+X right, +Y up, -Z forward` → Unity/VMC left-handed `+X right, +Y up, +Z forward`):
///   pos = (x, y, -z),  quat = (qx, qy, -qz, -qw)
final class SlimeVRPoseFeeder {
    static let shared = SlimeVRPoseFeeder()

    private let lock = NSLock()
    private var sock: Int32 = -1
    private var dest = sockaddr_in()
    private let toggleCache = WatchedFileCache<Bool>(
        path: "slimevr-toggle.txt", initial: env["VR_SLIMEVR_VMC"] == "1"
    ) { txt, prev in
        guard let txt else { return prev }
        let t = txt.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? prev : (t != "0")
    }
    private var lastSentAt: UInt64 = 0
    private var loggedActive = false

    private init() {
        let port = UInt16(env["VR_SLIMEVR_PORT"] ?? "") ?? 39540
        dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = port.bigEndian
        dest.sin_addr.s_addr = inet_addr("127.0.0.1")
    }

    private func ensureSocket() -> Int32 {
        if sock >= 0 { return sock }
        sock = socket(AF_INET, SOCK_DGRAM, 0)
        return sock
    }

    var isActive: Bool {
        toggleCache.get()
    }

    func shouldIngestNow() -> Bool {
        guard toggleCache.get() else { return false }
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        let ok = now - lastSentAt >= 10_000_000
        lock.unlock()
        return ok
    }

    func ingest(_ xr: [Float]) {
        guard xr.count >= 77, xr[0] > 0.5 else { return }
        guard toggleCache.get() else { return }
        let now = DispatchTime.now().uptimeNanoseconds

        lock.lock()
        // Cap at ~100 Hz (10 ms) so bursts never flood SlimeVR's OSC thread.
        guard now - lastSentAt >= 10_000_000 else { lock.unlock(); return }
        lastSentAt = now
        let fd = ensureSocket()
        let firstLog = !loggedActive
        if firstLog { loggedActive = true }
        let addrCopy = dest
        lock.unlock()

        guard fd >= 0 else { return }
        if firstLog {
            print("[slimevr] Streaming Quest HMD & controller poses → SlimeVR VMC 127.0.0.1:\(UInt16(bigEndian: addrCopy.sin_port))")
        }

        // HMD center pose = midpoint of left eye (xr[1..7]) and right eye (xr[12..18])
        let hx = 0.5 * (xr[1] + xr[12])
        let hy = 0.5 * (xr[2] + xr[13])
        let hz = 0.5 * (xr[3] + xr[14])
        let (hqx, hqy, hqz, hqw) = Self.normalizeQuat(xr[4], xr[5], xr[6], xr[7])

        var msgs: [Data] = []
        msgs.reserveCapacity(3)
        msgs.append(Self.encodeVMCPose(
            address: "/VMC/Ext/Hmd/Pos",
            name: "Obelisk HMD",
            px: hx, py: hy, pz: -hz,
            qx: hqx, qy: hqy, qz: -hqz, qw: -hqw
        ))

        // Left Controller (base = 23) and Right Controller (base = 50) grip poses
        let controllers: [(base: Int, name: String)] = [
            (23, "Obelisk Left Controller"),
            (50, "Obelisk Right Controller"),
        ]
        for c in controllers {
            guard xr[c.base] > 0.5 else { continue }
            let px = xr[c.base + 1], py = xr[c.base + 2], pz = xr[c.base + 3]
            let (qx, qy, qz, qw) = Self.normalizeQuat(
                xr[c.base + 4], xr[c.base + 5], xr[c.base + 6], xr[c.base + 7]
            )
            msgs.append(Self.encodeVMCPose(
                address: "/VMC/Ext/Con/Pos",
                name: c.name,
                px: px, py: py, pz: -pz,
                qx: qx, qy: qy, qz: -qz, qw: -qw
            ))
        }

        Self.sendBundle(msgs, fd: fd, dest: addrCopy)
    }

    private static func normalizeQuat(_ x: Float, _ y: Float, _ z: Float, _ w: Float) -> (Float, Float, Float, Float) {
        let len = sqrtf(x * x + y * y + z * z + w * w)
        if !len.isFinite || len < 1e-4 { return (0, 0, 0, 1) }
        return (x / len, y / len, z / len, w / len)
    }

    private static func appendPaddedString(_ s: String, to data: inout Data) {
        data.append(contentsOf: s.utf8)
        data.append(0)
        while (data.count & 3) != 0 { data.append(0) }
    }

    private static func encodeVMCPose(
        address: String, name: String,
        px: Float, py: Float, pz: Float,
        qx: Float, qy: Float, qz: Float, qw: Float
    ) -> Data {
        var d = Data()
        d.reserveCapacity(80)
        appendPaddedString(address, to: &d)
        appendPaddedString(",sfffffff", to: &d)
        appendPaddedString(name, to: &d)
        for v in [px, py, pz, qx, qy, qz, qw] {
            var bits = (v.isFinite ? v : 0).bitPattern.bigEndian
            withUnsafeBytes(of: &bits) { d.append(contentsOf: $0) }
        }
        return d
    }

    private static func sendBundle(_ msgs: [Data], fd: Int32, dest: sockaddr_in) {
        guard !msgs.isEmpty else { return }
        var packet = Data([0x23, 0x62, 0x75, 0x6E, 0x64, 0x6C, 0x65, 0x00, 0, 0, 0, 0, 0, 0, 0, 1])
        packet.reserveCapacity(16 + msgs.count * 84)
        for m in msgs {
            var lenBe = Int32(m.count).bigEndian
            withUnsafeBytes(of: &lenBe) { packet.append(contentsOf: $0) }
            packet.append(m)
        }
        var addr = dest
        packet.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, base, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }
}

let questLock = NSLock()
/// fromWeb: llegó por server.py (la página web del navegador del Quest, sin emparejar): de ahí solo se aceptan poses y
/// pedidos de cuadro completo (lo único que server.py manda)
private let poseIdKeyBytes = Array("\"id\":".utf8)
private let xrKeyBytes = Array("\"xr\":".utf8)
private let poseTypePrefix = Data("{\"type\":\"pose\",".utf8)
private struct PoseOnlyMsg: Decodable {
    let id: UInt32?
    let views: [InView]?
    let xr: [Float]?
}
private nonisolated(unsafe) var poseXRScratch: [Float] = {
    var a: [Float] = []
    a.reserveCapacity(96)
    return a
}()

@Sendable private func fastJsonUInt64(_ data: Data, keyBytes: [UInt8], startOffset: Int = 0) -> UInt64? {
    guard !keyBytes.isEmpty, startOffset >= 0 else { return nil }
    return data.withUnsafeBytes { raw -> UInt64? in
        guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
        let n = raw.count, m = keyBytes.count
        guard n >= startOffset + m else { return nil }
        for i in startOffset...(n - m) {
            var match = true
            for j in 0..<m where p[i + j] != keyBytes[j] { match = false; break }
            if match {
                var k = i + m
                while k < n && (p[k] == 0x20 || p[k] == 0x09) { k += 1 }
                var val: UInt64 = 0, any = false
                while k < n && p[k] >= 0x30 && p[k] <= 0x39 {
                    val = val &* 10 &+ UInt64(p[k] - 0x30)
                    any = true; k += 1
                }
                return any ? val : nil
            }
        }
        return nil
    }
}

@Sendable private func fastParseXR(_ data: Data, into out: inout [Float]) -> Bool {
    out.removeAll(keepingCapacity: true)
    let m = xrKeyBytes.count
    let startOffset = poseTypePrefix.count
    return data.withUnsafeBytes { raw -> Bool in
        guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
        let n = raw.count
        guard n >= startOffset + m else { return false }
        var arrStart = -1
        for i in startOffset...(n - m) {
            var match = true
            for j in 0..<m where p[i + j] != xrKeyBytes[j] { match = false; break }
            if match {
                var k = i + m
                while k < n && (p[k] == 0x20 || p[k] == 0x09) { k += 1 }
                if k < n && p[k] == 0x5B { // '['
                    arrStart = k + 1
                    break
                }
            }
        }
        guard arrStart >= 0 else { return false }
        var k = arrStart
        while k < n {
            while k < n && (p[k] == 0x20 || p[k] == 0x09 || p[k] == 0x0A || p[k] == 0x0D) { k += 1 }
            if k >= n { return false }
            if p[k] == 0x5D { return !out.isEmpty } // ']'
            var neg = false
            if p[k] == 0x2D { neg = true; k += 1 }
            else if p[k] == 0x2B { k += 1 }
            var val: Double = 0
            var any = false
            while k < n && p[k] >= 0x30 && p[k] <= 0x39 {
                val = val * 10.0 + Double(p[k] - 0x30)
                any = true; k += 1
            }
            if k < n && p[k] == 0x2E { // '.'
                k += 1
                var frac: Double = 0
                var div: Double = 1
                while k < n && p[k] >= 0x30 && p[k] <= 0x39 {
                    frac = frac * 10.0 + Double(p[k] - 0x30)
                    div *= 10.0
                    any = true; k += 1
                }
                val += frac / div
            }
            if !any { return false }
            if k < n && (p[k] == 0x65 || p[k] == 0x45) { // 'e' or 'E'
                k += 1
                var expNeg = false
                if k < n && p[k] == 0x2D { expNeg = true; k += 1 }
                else if k < n && p[k] == 0x2B { k += 1 }
                var expVal = 0
                var expAny = false
                while k < n && p[k] >= 0x30 && p[k] <= 0x39 {
                    expVal = expVal * 10 + Int(p[k] - 0x30)
                    expAny = true; k += 1
                }
                guard expAny else { return false }
                val *= pow(10.0, Double(expNeg ? -expVal : expVal))
            }
            out.append(Float(neg ? -val : val))
            while k < n && (p[k] == 0x20 || p[k] == 0x09 || p[k] == 0x0A || p[k] == 0x0D) { k += 1 }
            if k < n && p[k] == 0x2C { k += 1; continue } // ','
            if k < n && p[k] == 0x5D { return !out.isEmpty } // ']'
            return false
        }
        return false
    }
}

var vdInputSink: ((Data) -> Void)? = nil
private let vdInputTypePrefix = Data("{\"type\":\"vd_input\"".utf8)

func handleQuestMessage(_ line: Data, fromWeb: Bool = false) {
    if line.first == 0x0B {
        if !fromWeb {
            let pcm = line.dropFirst()
            MicOut.shared.push(pcm)
            VRRecorder.shared.feedMicAudio(pcm)
        }
        return
    }   // micrófono del visor (PCM)
    if line.first == 0x0C { if !fromWeb { VRCFaceTrackingOSC.shared.ingest(line.dropFirst()) }; return }   // Quest Pro Eye & Face Tracking → VRCFT OSC
    if !fromWeb && line.count >= vdInputTypePrefix.count && line.prefix(vdInputTypePrefix.count) == vdInputTypePrefix {
        vdInputSink?(line)
        return
    }
    // Zero-parse pose fast path: forward 90 Hz Quest poses straight to the VR game runtime BEFORE
    // acquiring questLock or decoding JSON, and skip full InMsg/mat4 work while a VR game is active.
    if line.count >= poseTypePrefix.count && line.prefix(poseTypePrefix.count) == poseTypePrefix {
        DisplayLock.shared.notePoseArrival()
        if let pid = fastJsonUInt64(line, keyBytes: poseIdKeyBytes, startOffset: poseTypePrefix.count) {
            AdaptiveRelease.shared.released(id: pid, t: DispatchTime.now().uptimeNanoseconds)
        }
        game.sendLine(line)
        if shared.gameActive && !Vigia.shared.on && renderer.lobby?.mode2D != true && shared.xr.count >= 23 {
            if !fromWeb && SlimeVRPoseFeeder.shared.shouldIngestNow() {
                questLock.lock()
                if fastParseXR(line, into: &poseXRScratch) {
                    SlimeVRPoseFeeder.shared.ingest(poseXRScratch)
                } else if let p = try? questDecoder.decode(PoseOnlyMsg.self, from: line), let x = p.xr {
                    SlimeVRPoseFeeder.shared.ingest(x)
                }
                questLock.unlock()
            }
            return
        }
        questLock.lock(); defer { questLock.unlock() }
        if Vigia.shared.on { Vigia.shared.lastPoseAt = Date() }
        if renderer.lobby?.mode2D == true { renderQueue.async { renderer.lobby?.mode2D = false } }
        guard let m = try? questDecoder.decode(PoseOnlyMsg.self, from: line), let id = m.id, let vs = m.views else { return }
        if let x = m.xr {
            shared.setXR(x)
            if !fromWeb { SlimeVRPoseFeeder.shared.ingest(x) }
        }
        if !shared.gameActive {
            let eyes = vs.compactMap { v -> EyeView? in
                guard let p = mat4(v.P), let w = mat4(v.V) else { return nil }
                return EyeView(proj: p, view: w)
            }
            if eyes.count >= 2 { shared.setPose(Pose(id: id, eyes: eyes)) }
        }
        return
    }
    questLock.lock(); defer { questLock.unlock() }
    guard let m = try? questDecoder.decode(InMsg.self, from: line) else { return }
    if fromWeb && m.type != "pose" && m.type != "key" { return }
    if m.type == "key" {
        encoder.requestRecovery(preferLtr: native.isUdpActive)
    } else if m.type == "ltr_req" {
        encoder.requestRecovery(preferLtr: true)
    } else if m.type == "vstats" {
        if let tok = m.ltrAck, tok != 0 { encoder.acknowledgeLtr(tok) }
        let shown = m.shown ?? 0, missed = m.missed ?? 0
        let fecOk = m.fecOk ?? 0, fecBad = m.fecBad ?? 0
        let leadMs = m.leadMs ?? 0, decMs = m.decMs ?? 0
        let netMs = m.netMs ?? 0, periodMs = m.periodMs ?? (1000.0 / Double(max(FPS, 60)))
        ParityController.shared.noteReport(shown: shown, fecOk: fecOk, fecBad: fecBad)
        BitrateController.shared.ingest(shown: shown, missed: missed, fecBad: fecBad, netMs: netMs, periodMs: periodMs)
        DisplayLock.shared.noteReport(shown: shown, missed: missed, leadMs: leadMs, decMs: decMs, netMs: netMs, periodMs: periodMs)
        if shared.gameActive {
            let nudge = DisplayLock.shared.preRenderPhaseNudgeMs()
            if abs(nudge) >= 0.08 {
                game.sendLine(Data(String(format: "{\"dlPhaseMs\":%.3f}", nudge).utf8))
            }
        }
        let ls = encoder.ltr.stats()
        let tr = native.isUdpActive ? "udp" : "tcp"
        Perf.shared.setLinkTelemetry(transport: tr, ltrRef: ls.refreshes, idrRec: ls.idrs)
        Perf.shared.setQuestStats(dispFps: m.dispFps, periodMs: periodMs, missed: missed, decMs: decMs, netMs: netMs, latMs: m.latMs, usb: native.peerIsCable)
        toHost(["qvb": "link_telemetry", "transport": tr, "abrMbps": BitrateController.shared.effectiveMbps,
                "fecPct": ParityController.shared.currentPercent, "ltrRef": ls.refreshes, "idrRec": ls.idrs,
                "paceMs": DisplayLock.shared.currentWaitMs, "usb": native.peerIsCable,
                "adaptiveGpuMs": Double(AdaptiveRelease.shared.gpuNs) / 1e6,
                "adaptiveThrottleMs": Double(AdaptiveRelease.shared.throttleNs) / 1e6])
    } else if m.type == "deskkey" {
        renderer.lobby?.requestDeskKey()
    } else if m.type == "log", let t = m.msg {
        print("[visor] " + t)
    } else if m.type == "framegen" {
        if HostFrameGen.shared?.isEnabled == true {
            game.halfRate = false
        } else {
            game.halfRate = m.on ?? false
        }
    } else if m.type == "hello" {
        let is2D = m.mode == "2d", isRoom = m.mode == "vr2" || m.mode == "vr"
        renderQueue.async {
            renderer.lobby?.mode2D = is2D
            renderer.lobby?.uiInHeadset = isRoom
            if is2D || isRoom { renderer.lobby?.handle2D(InMsg.desk(false)) }   // el escritorio arranca oculto
        }
        if let appVer = m.appVer, !appVer.isEmpty {
            toHost(["qvb": "quest_hello", "ver": appVer, "code": m.appCode ?? 0, "model": m.model ?? QuestModel.name])
        }
        print(is2D ? "[quest] Ventana del Quest (2D): lista de juegos y escritorio" : isRoom ? "[quest] Sala VR con menú y ventanas" : "[quest] Modo VR")
        game.sendSteamVR()
    } else if m.type == "updstatus" {
        toHost(["qvb": "quest_update", "state": m.state ?? "", "pct": m.pct ?? 0, "ver": m.ver ?? "", "msg": m.msg ?? ""])
    } else if m.type == "rejoin" {
        // «Volver al juego»: el runtime del juego rearma su conexión de imágenes y se pide un cuadro completo
        game.sendLine(Data("{\"resetimg\":1}".utf8))
        shared.requestKey()
        print("[quest] Volver al juego: rearmando la imagen del juego")
    } else if m.type == "vigia" {
        if let on = m.on { Vigia.shared.set(on); if on { shared.requestKey() } }
        if let t = m.msg { Vigia.shared.say(t) }
    } else if m.type == "gamecfg" {   // Ajustes › Avanzado (desde el Quest)
        let scope = m.scope ?? "all"
        GameProfiles.shared.apply(scope: scope, scale: m.scale, auto: m.auto, fovk: m.fovk, index: m.index, vive: m.vive, reset: m.reset ?? false,
                                  eye: m.eye, eyeH: m.eyeH, fps: m.fps, mbps: m.mbps, fov: m.fov)
        if scope == "all", let sc = m.scale {
            toHost(["qvb": "gamecfg", "scale": Int((sc * 100.0).rounded())])
        }
        // Calidad propia del juego abierto (desde su menú): VRmin Host reinicia con esa, sin volver a abrir el juego
        let cur = GameProfiles.shared.current
        if m.scope == "game" && !cur.isEmpty && (m.eye != nil || m.fps != nil || m.mbps != nil || m.fov != nil || m.reset == true) {
            let q = GameProfiles.shared.quality(for: cur)
            if q.differs { toHost(["qvb": "playgame", "name": cur, "eye": q.eye, "eyeH": q.eyeH, "fps": q.fps, "mbps": q.mbps, "fov": q.fov]) }
        }
    } else if m.type == "pref" {
        var o: [String: Any] = ["qvb": "pref"]
        if let h = m.hud { o["hud"] = h }
        if let fg = m.frameGen { o["frameGen"] = max(0, min(2, fg)) }
        if let c = m.cableOnly { o["cableOnly"] = c }
        if let ht = m.height { o["height"] = ht > 0.5 ? ht : 0.0 }
        if let sd = m.spaceDragBinding ?? m.spaceDrag, (0...4).contains(sd) { o["spaceDrag"] = sd }
        if let tr = m.transport, ["auto", "udp", "tcp"].contains(tr.lowercased()) {
            let v = tr.lowercased(); o["transport"] = v
            if TRANSPORT_MODE != v { TRANSPORT_MODE = v; shared.requestKey() }
        }
        if let ab = m.abr {
            o["abr"] = ab
            BitrateController.shared.setEnabled(ab, isCable: native.peerIsCable)
        }
        if let dl = m.displayLock { o["displayLock"] = dl; DISPLAY_LOCK_ENABLED = dl }
        if let ds = m.deskSharpen { o["deskSharpen"] = ds }
        if let mc = m.mic {
            o["mic"] = mc
            try? "\(mc ? 1 : 0)\n".write(toFile: "mic-toggle.txt", atomically: true, encoding: .utf8)
            MicOut.invalidateToggleCache()
        }
        if o.count > 1 { toHost(o) }
        renderQueue.async { renderer.lobby?.requestResend() }
    } else if m.type == "rec" {
        VRRecorder.shared.applyFromQuest(
            action: m.recAction,
            res: m.recRes,
            fps: m.recFps,
            mbps: m.recMbps,
            view: m.recView,
            codec: m.recCodec,
            audio: m.recAudio,
            mic: m.recMic,
            hud: m.recHud
        )
        if m.recAction == "start" {
            renderQueue.async { renderer.lobby?.sendXSToast(title: "Recording Started", content: "Saving VR gameplay directly to Mac.", app: "Obelisk FX", timeout: 2.5) }
        } else if m.recAction == "stop" {
            renderQueue.async { renderer.lobby?.sendXSToast(title: "Recording Saved", content: "Finished recording MP4 to your Mac folder.", app: "Obelisk FX", timeout: 3.0) }
        }
    } else if m.type == "record" {   // ajustes rápidos del visor: VRmin Host empieza o termina la grabación
        print("[grabar] \(m.on == true ? "empezar" : "parar")")
        VRRecorder.shared.applyFromQuest(
            action: m.on == true ? "start" : "stop",
            res: nil, fps: nil, mbps: nil, view: nil, codec: nil, audio: nil, mic: nil
        )
    } else if m.type == "overlay" {
        OverlayConfig.shared.applyFromQuest(
            enabled: m.overlayEnabled,
            watchEnabled: m.overlayWatchEnabled,
            watchHand: m.overlayWatchHand,
            shortcut: m.overlayShortcut,
            opacity: m.overlayOpacity,
            curve: m.overlayCurve,
            deskAudio: m.overlayDeskAudio
        )
    } else if m.type == "macvol" {
        MacSystemState.shared.setVolume(m.macVol, muted: m.macMuted)
        renderQueue.async { renderer.lobby?.requestResend() }
    } else if m.type == "kb" {
        Typing.post(text: m.text, key: m.k, mods: m.mods ?? [])
    } else if m.type == "winkey", let id = m.id {
        renderQueue.async { renderer.lobby?.requestWinKey(id) }
    } else if ["launch", "report", "quitgame", "desk", "mouse", "win", "wmouse", "wsize", "winfps", "xstest", "monitor", "depth3d", "deskcfg", "settings", "deskdisp", "dispswap", "scanwins"].contains(m.type) {
        renderQueue.async { renderer.lobby?.handle2D(m) }
    } else if m.type == "pose", let id = m.id, let vs = m.views {
        DisplayLock.shared.notePoseArrival()
        if Vigia.shared.on { Vigia.shared.lastPoseAt = Date() }
        if renderer.lobby?.mode2D == true { renderQueue.async { renderer.lobby?.mode2D = false } }
        game.sendLine(line)
        if let x = m.xr {
            shared.setXR(x)
            if !fromWeb { SlimeVRPoseFeeder.shared.ingest(x) }
        }
        let eyes = vs.compactMap { v -> EyeView? in
            guard let p = mat4(v.P), let w = mat4(v.V) else { return nil }
            return EyeView(proj: p, view: w)
        }
        if eyes.count >= 2 { shared.setPose(Pose(id: id, eyes: eyes)) }
    }
}

private final class CommandFileDeliverer: @unchecked Sendable {
    private let path: String
    private let watcher: VnodeWatcher
    private let sendQ: DispatchQueue
    private let pollLock = NSLock()
    private var lastInode: UInt64?
    private var lastMtime: (sec: Int, nsec: Int)?

    init(path: String, sendQ: DispatchQueue) {
        self.path = path
        self.watcher = VnodeWatcher(path: path)
        self.sendQ = sendQ
    }

    func markDirty() { watcher.markDirty() }

    func poll(clientFDProvider: () -> Int32) {
        pollLock.lock()
        defer { pollLock.unlock() }
        guard clientFDProvider() >= 0 else { return }
        guard watcher.takeDirty() else { return }
        var st = stat()
        guard lstat(path, &st) == 0 else { return }
        let ino = UInt64(st.st_ino)
        let mtime = (sec: Int(st.st_mtimespec.tv_sec), nsec: Int(st.st_mtimespec.tv_nsec))
        if let prevIno = lastInode, let prevMtime = lastMtime,
           prevIno == ino && prevMtime.sec == mtime.sec && prevMtime.nsec == mtime.nsec {
            return
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return }
        let ok = sendQ.sync { () -> Bool in
            let fd = clientFDProvider()
            guard fd >= 0 else { return false }
            let totalLen = UInt32(1 + data.count)
            var hdr = (
                UInt8((totalLen >> 24) & 0xFF), UInt8((totalLen >> 16) & 0xFF),
                UInt8((totalLen >> 8) & 0xFF), UInt8(totalLen & 0xFF),
                UInt8(0x03)
            )
            return withUnsafeBytes(of: &hdr) { raw in
                ipcWritevHeader(fd, header: raw.baseAddress!.assumingMemoryBound(to: UInt8.self), headerCount: 5, payload: data)
            }
        }
        if ok {
            lastInode = ino
            lastMtime = mtime
            var curSt = stat()
            if lstat(path, &curSt) == 0 {
                let curIno = UInt64(curSt.st_ino)
                let curMtime = (sec: Int(curSt.st_mtimespec.tv_sec), nsec: Int(curSt.st_mtimespec.tv_nsec))
                if curIno == ino && curMtime.sec == mtime.sec && curMtime.nsec == mtime.nsec {
                    try? FileManager.default.removeItem(atPath: path)
                }
            }
        } else {
            watcher.markDirty()
        }
    }
}

// MARK: - ALVR v20.14.1 Bridge (Apple Vision Pro & Universal ALVR Headsets)
final class ALVRLink {
    private let lock = NSLock()
    private let sendQ = DispatchQueue(label: "alvr.send", qos: .userInteractive)
    private var proc: Process?
    private var listenFD: Int32 = -1
    private var clientFD: Int32 = -1
    private var _connected = false
    private var _displayName = ""
    private var _peerIP = ""
    private lazy var cmdDeliverer = CommandFileDeliverer(path: "alvr-connect.json", sendQ: sendQ)
    private var inFlightVideo = 0
    private var needKeyAfterDrop = false
    private var idrRequested = false

    var isConnected: Bool { lock.lock(); defer { lock.unlock() }; return _connected }
    var onConnect: (() -> Void)?
    var onRequestIDR: (() -> Void)?

    func start(handler: @escaping (Data) -> Void) {
        guard env["VR_ALVR"] == "1" else { return }
        let selfURL = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let bridgeURL = selfURL.appendingPathComponent("ObeliskALVRBridge")
        guard FileManager.default.isExecutableFile(atPath: bridgeURL.path) else {
            print("[alvr] ObeliskALVRBridge helper not found at \(bridgeURL.path)")
            return
        }

        // Bind an ephemeral loopback TCP listener so ObeliskALVRBridge connects with zero port conflicts
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bindOk = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bindOk, Darwin.listen(s, 2) == 0 else { Darwin.close(s); return }
        var bound = sockaddr_in()
        var blen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(s, $0, &blen)
            }
        }
        let port = UInt16(bigEndian: bound.sin_port)
        lock.lock(); listenFD = s; lock.unlock()

        let p = Process()
        p.executableURL = bridgeURL
        var args = [
            "--ipc-port", "\(port)",
            "--eye-w", "\(EYE)",
            "--eye-h", "\(EYE_H)",
            "--fps", "\(FPS)",
            "--mbps", "\(BITRATE / 1_000_000)",
            "--codec", (env["VR_CODEC"] ?? "hevc")
        ]
        if env["VR_TRANSPORT"]?.lowercased() == "tcp" { args.append("--tcp") }
        if env["VR_ALVR_AUTO_TRUST"] == "0" { args.append("--no-auto-trust") }
        if let ip = env["VR_ALVR_IP"], !ip.isEmpty { args += ["--target-ip", ip] }
        p.arguments = args
        do {
            try p.run()
            lock.lock(); proc = p; lock.unlock()
            print("[alvr] Started ObeliskALVRBridge (PID \(p.processIdentifier), IPC 127.0.0.1:\(port))")
        } catch {
            print("[alvr] Failed to spawn ObeliskALVRBridge: \(error.localizedDescription)")
            Darwin.close(s)
            return
        }

        Thread.detachNewThread { [weak self] in
            guard let self else { return }
            let cfd = Darwin.accept(s, nil, nil)
            guard cfd >= 0 else { return }
            var oneOpt: Int32 = 1
            setsockopt(cfd, Int32(IPPROTO_TCP), TCP_NODELAY, &oneOpt, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &oneOpt, socklen_t(MemoryLayout<Int32>.size))
            var bufSz: Int32 = 2 << 20
            setsockopt(cfd, SOL_SOCKET, SO_SNDBUF, &bufSz, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(cfd, SOL_SOCKET, SO_RCVBUF, &bufSz, socklen_t(MemoryLayout<Int32>.size))
            self.lock.lock(); self.clientFD = cfd; self.lock.unlock()
            self.cmdDeliverer.markDirty()
            self.pollCommandFile()

            let rx = BufferedIpcReader(capacity: 65536)
            while let frame = rx.readTaggedFrame(cfd, maxLen: 16 * 1024 * 1024) {
                if frame.tag == 0x10 {
                    handler(frame.body)
                } else if frame.tag == 0x11 {
                    self.handleStatus(frame.body)
                }
            }
            self.lock.lock()
            let was = self._connected
            self._connected = false
            self.clientFD = -1
            self.inFlightVideo = 0
            self.needKeyAfterDrop = false
            self.idrRequested = false
            self.lock.unlock()
            Darwin.close(cfd)
            if was {
                toHost(["qvb": "alvr", "event": "disconnected"])
            }
        }
    }

    func stop() {
        lock.lock()
        let p = proc; proc = nil
        let cfd = clientFD; clientFD = -1
        let lfd = listenFD; listenFD = -1
        _connected = false
        inFlightVideo = 0
        needKeyAfterDrop = false
        idrRequested = false
        lock.unlock()
        if cfd >= 0 { Darwin.close(cfd) }
        if lfd >= 0 { Darwin.close(lfd) }
        if let p, p.isRunning { p.terminate() }
    }

    private func handleStatus(_ body: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let ev = obj["event"] as? String else { return }
        if ev == "request_idr" {
            onRequestIDR?()
            return
        }
        if ev == "connected" {
            let name = (obj["displayName"] as? String) ?? "ALVR Headset"
            let ip = (obj["ip"] as? String) ?? ""
            lock.lock(); _connected = true; _displayName = name; _peerIP = ip; inFlightVideo = 0; needKeyAfterDrop = false; idrRequested = false; lock.unlock()
            print("[alvr] Connected: \(name) (\(ip))")
            onConnect?()
        } else if ev == "disconnected" {
            lock.lock(); _connected = false; inFlightVideo = 0; needKeyAfterDrop = false; idrRequested = false; lock.unlock()
            print("[alvr] Disconnected")
        }
        var msg = obj
        msg["qvb"] = "alvr"
        toHost(msg)
    }

    @discardableResult
    private func writevHeader(_ header: UnsafePointer<UInt8>, headerCount: Int, payload: Data) -> Bool {
        lock.lock(); let fd = clientFD; lock.unlock()
        return ipcWritevHeader(fd, header: header, headerCount: headerCount, payload: payload)
    }

    func sendVideo(_ annexB: Data, poseId: UInt32, isKey: Bool) {
        var triggerIDR = false
        lock.lock()
        guard _connected else { lock.unlock(); return }
        if inFlightVideo > 0 {
            needKeyAfterDrop = true
            lock.unlock()
            return
        }
        if !isKey && needKeyAfterDrop {
            if !idrRequested {
                idrRequested = true
                triggerIDR = true
            }
            lock.unlock()
            if triggerIDR { onRequestIDR?() }
            return
        }
        if isKey {
            needKeyAfterDrop = false
            idrRequested = false
        }
        inFlightVideo += 1
        lock.unlock()
        sendQ.async { [weak self] in
            guard let self else { return }
            defer {
                var askIDR = false
                self.lock.lock()
                self.inFlightVideo = max(0, self.inFlightVideo - 1)
                if self._connected && self.inFlightVideo == 0 && self.needKeyAfterDrop && !self.idrRequested {
                    self.idrRequested = true
                    askIDR = true
                }
                self.lock.unlock()
                if askIDR { self.onRequestIDR?() }
            }
            let totalLen = UInt32(6 + annexB.count)
            var hdr = (
                UInt8((totalLen >> 24) & 0xFF), UInt8((totalLen >> 16) & 0xFF),
                UInt8((totalLen >> 8) & 0xFF), UInt8(totalLen & 0xFF),
                UInt8(0x01),
                UInt8((poseId >> 24) & 0xFF), UInt8((poseId >> 16) & 0xFF),
                UInt8((poseId >> 8) & 0xFF), UInt8(poseId & 0xFF),
                UInt8(isKey ? 1 : 0)
            )
            withUnsafeBytes(of: &hdr) { raw in
                _ = self.writevHeader(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), headerCount: 10, payload: annexB)
            }
        }
    }

    func sendAudio(_ audioPayload: Data) {
        guard isConnected, audioPayload.count > 8, audioPayload.first == 2 else { return }
        let body = audioPayload[audioPayload.startIndex + 4 ..< audioPayload.endIndex] // [rateBE: 4][raw 48kHz stereo i16 PCM]
        sendQ.async { [weak self] in
            guard let self else { return }
            let totalLen = UInt32(1 + body.count)
            var hdr = (
                UInt8((totalLen >> 24) & 0xFF), UInt8((totalLen >> 16) & 0xFF),
                UInt8((totalLen >> 8) & 0xFF), UInt8(totalLen & 0xFF),
                UInt8(0x02)
            )
            withUnsafeBytes(of: &hdr) { raw in
                _ = self.writevHeader(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), headerCount: 5, payload: body)
            }
        }
    }

    func pollCommandFile() {
        cmdDeliverer.poll {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.clientFD
        }
    }
}

// MARK: - Virtual Desktop Native Bridge
final class VDLink {
    private let lock = NSLock()
    private let sendQ = DispatchQueue(label: "vd.send", qos: .userInteractive)
    private var proc: Process?
    private var listenFD: Int32 = -1
    private var clientFD: Int32 = -1
    private var _connected = false
    private var _displayName = ""
    private var _peerIP = ""
    private var _negotiatedHevc = CODEC_HEVC
    private var _sourceMode = (env["VR_VD_START_MODE"] == "vr") ? "vr" : "desktop"
    private var stopping = false
    private var ipcAccepted = false
    private var reportedError = false
    private lazy var cmdDeliverer = CommandFileDeliverer(path: "vd-command.json", sendQ: sendQ)
    private var inFlightVideo = 0
    private var needKeyAfterDrop = false
    private var idrRequested = false
    private var desktopInFlight: [UInt8: Bool] = [:]
    private var desktopNeedKey: [UInt8: Bool] = [:]
    private var desktopIdrRequested = false
    private var spacewarpMode = env["VR_VD_SSW"] ?? "headset"

    var isConnected: Bool { lock.lock(); defer { lock.unlock() }; return _connected }
    var negotiatedHevc: Bool { lock.lock(); defer { lock.unlock() }; return _negotiatedHevc }
    var sourceMode: String { lock.lock(); defer { lock.unlock() }; return _sourceMode }
    var isDesktopMode: Bool { lock.lock(); defer { lock.unlock() }; return _sourceMode == "desktop" }
    var isVRMode: Bool { lock.lock(); defer { lock.unlock() }; return _sourceMode == "vr" }
    var onConnect: (() -> Void)?
    var onDisconnect: (() -> Void)?
    var onRequestIDR: (() -> Void)?
    var onRequestDesktopIDR: (() -> Void)?
    var onSourceChange: ((String) -> Void)?
    var onDesktopPrefs: ((Int, Int, Bool) -> Void)?
    var onSwitchMonitor: (() -> Void)?
    var onAddMonitor: (() -> Void)?
    var onRemoveMonitor: (() -> Void)?
    var onShowDesktop: (() -> Void)?
    var onLaunchSteamVR: (() -> Void)?
    var onExitSteamVR: (() -> Void)?
    var onLaunchGame: ((UInt64) -> Void)?
    var onExitGame: ((UInt64) -> Void)?

    func start(handler: @escaping (Data) -> Void) {
        guard env["VR_VD"] == "1" else { return }
        let selfURL = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let bridgeURL = selfURL.appendingPathComponent("ObeliskVDBridge")
        guard FileManager.default.isExecutableFile(atPath: bridgeURL.path) else {
            print("[vd] ObeliskVDBridge helper not found at \(bridgeURL.path)")
            return
        }

        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bindOk = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bindOk, Darwin.listen(s, 2) == 0 else { Darwin.close(s); return }
        var bound = sockaddr_in()
        var blen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(s, $0, &blen)
            }
        }
        let port = UInt16(bigEndian: bound.sin_port)
        let startMode = (env["VR_VD_START_MODE"] == "vr") ? "vr" : "desktop"
        lock.lock()
        listenFD = s
        stopping = false
        ipcAccepted = false
        reportedError = false
        _negotiatedHevc = CODEC_HEVC
        _sourceMode = startMode
        desktopInFlight.removeAll()
        desktopNeedKey.removeAll()
        desktopIdrRequested = false
        lock.unlock()

        let p = Process()
        p.executableURL = bridgeURL
        var args = [
            "--ipc-port", "\(port)",
            "--eye-w", "\(W / 2)",
            "--eye-h", "\(H)",
            "--fps", "\(FPS)",
            "--mbps", "\(BITRATE / 1_000_000)",
            "--codec", (CODEC_HEVC ? "hevc" : "h264"),
            "--ssw", (env["VR_VD_SSW"] ?? "headset"),
            "--start-mode", startMode
        ]
        if env["VR_VD_PAIR"] == "1" { args.append("--pair") }
        p.arguments = args
        p.terminationHandler = { [weak self] finished in
            guard let self else { return }
            let code = finished.terminationStatus
            self.lock.lock()
            let wasStopping = self.stopping
            let accepted = self.ipcAccepted
            let hadError = self.reportedError
            let wasConnected = self._connected
            let lfd = self.listenFD
            self.listenFD = -1
            if !accepted {
                self._connected = false
                self.inFlightVideo = 0
                self.needKeyAfterDrop = false
                self.idrRequested = false
                self.desktopInFlight.removeAll()
                self.desktopNeedKey.removeAll()
                self.desktopIdrRequested = false
            }
            self.lock.unlock()
            if lfd >= 0 { Darwin.close(lfd) }
            if !wasStopping {
                print("[vd] ObeliskVDBridge exited with status \(code)")
                if !accepted {
                    if !hadError && code != 0 {
                        toHost(["qvb": "vd", "event": "error", "message": "Virtual Desktop bridge exited unexpectedly (code \(code))."])
                    }
                    if wasConnected {
                        self.onDisconnect?()
                        toHost(["qvb": "vd", "event": "disconnected"])
                    }
                }
            }
        }
        do {
            try p.run()
            lock.lock(); proc = p; lock.unlock()
            print("[vd] Started ObeliskVDBridge (PID \(p.processIdentifier), IPC 127.0.0.1:\(port), startMode=\(startMode))")
        } catch {
            print("[vd] Failed to spawn ObeliskVDBridge: \(error.localizedDescription)")
            Darwin.close(s)
            return
        }

        Thread.detachNewThread { [weak self] in
            guard let self else { return }
            let cfd = Darwin.accept(s, nil, nil)
            guard cfd >= 0 else { return }
            var oneOpt: Int32 = 1
            setsockopt(cfd, Int32(IPPROTO_TCP), TCP_NODELAY, &oneOpt, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &oneOpt, socklen_t(MemoryLayout<Int32>.size))
            var bufSz: Int32 = 2 << 20
            setsockopt(cfd, SOL_SOCKET, SO_SNDBUF, &bufSz, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(cfd, SOL_SOCKET, SO_RCVBUF, &bufSz, socklen_t(MemoryLayout<Int32>.size))
            self.lock.lock()
            self.ipcAccepted = true
            self.clientFD = cfd
            self.lock.unlock()
            self.cmdDeliverer.markDirty()
            self.pollCommandFile()

            let rx = BufferedIpcReader(capacity: 65536)
            while let frame = rx.readTaggedFrame(cfd, maxLen: 16 * 1024 * 1024) {
                if frame.tag == 0x10 {
                    handler(frame.body)
                } else if frame.tag == 0x11 {
                    self.handleStatus(frame.body)
                }
            }
            self.lock.lock()
            let was = self._connected
            let wasStopping = self.stopping
            let hadError = self.reportedError
            self._connected = false
            self.clientFD = -1
            self.inFlightVideo = 0
            self.needKeyAfterDrop = false
            self.idrRequested = false
            self.desktopInFlight.removeAll()
            self.desktopNeedKey.removeAll()
            self.desktopIdrRequested = false
            self.lock.unlock()
            Darwin.close(cfd)
            if was {
                self.onDisconnect?()
                toHost(["qvb": "vd", "event": "disconnected"])
            }
            if !wasStopping && !hadError {
                toHost(["qvb": "vd", "event": "error", "message": "Virtual Desktop bridge disconnected unexpectedly."])
            }
        }
    }

    func stop() {
        lock.lock()
        stopping = true
        let p = proc; proc = nil
        let cfd = clientFD; clientFD = -1
        let lfd = listenFD; listenFD = -1
        _connected = false
        inFlightVideo = 0
        needKeyAfterDrop = false
        idrRequested = false
        desktopInFlight.removeAll()
        desktopNeedKey.removeAll()
        desktopIdrRequested = false
        lock.unlock()
        if cfd >= 0 { Darwin.close(cfd) }
        if lfd >= 0 { Darwin.close(lfd) }
        if let p, p.isRunning { p.terminate() }
    }

    private func handleStatus(_ body: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let ev = obj["event"] as? String else { return }
        switch ev {
        case "request_idr", "idr":
            onRequestIDR?()
            return
        case "request_desktop_idr":
            onRequestDesktopIDR?()
            return
        case "error":
            lock.lock(); reportedError = true; lock.unlock()
            print("[vd] Error: \((obj["message"] as? String) ?? "unknown")")
        case "connected":
            let name = (obj["displayName"] as? String) ?? "Virtual Desktop Headset"
            let ip = (obj["ip"] as? String) ?? ""
            let codecStr = (obj["codec"] as? String) ?? (CODEC_HEVC ? "hevc" : "h264")
            let hevc = codecStr != "h264"
            let src = ((obj["source"] as? String) == "vr") ? "vr" : "desktop"
            lock.lock()
            _connected = true
            _displayName = name
            _peerIP = ip
            _negotiatedHevc = hevc
            _sourceMode = src
            inFlightVideo = 0
            needKeyAfterDrop = false
            idrRequested = false
            desktopInFlight.removeAll()
            desktopNeedKey.removeAll()
            desktopIdrRequested = false
            lock.unlock()
            print("[vd] Connected: \(name) (\(ip)) · \(codecStr.uppercased()) · \(src) mode")
            onConnect?()
        case "disconnected":
            lock.lock()
            _connected = false
            inFlightVideo = 0
            needKeyAfterDrop = false
            idrRequested = false
            desktopInFlight.removeAll()
            desktopNeedKey.removeAll()
            desktopIdrRequested = false
            lock.unlock()
            print("[vd] Disconnected")
            onDisconnect?()
        case "source":
            let mode = ((obj["mode"] as? String) == "vr") ? "vr" : "desktop"
            let changed: Bool
            lock.lock()
            changed = (_sourceMode != mode)
            _sourceMode = mode
            inFlightVideo = 0
            needKeyAfterDrop = false
            idrRequested = false
            desktopInFlight.removeAll()
            desktopNeedKey.removeAll()
            desktopIdrRequested = false
            lock.unlock()
            if changed {
                print("[vd] Source mode -> \(mode)")
            }
            if let reason = obj["reason"] as? String, reason == "headset_setting" || reason == "show_desktop" {
                if mode == "desktop" { onShowDesktop?() } else { onLaunchSteamVR?() }
            }
            onSourceChange?(mode)
        case "desktop_prefs":
            let fps = (obj["fps"] as? NSNumber)?.intValue ?? 60
            let mbps = (obj["bitrateMbps"] as? NSNumber)?.intValue ?? 35
            let extra = (obj["extraDisplay"] as? Bool) ?? false
            onDesktopPrefs?(fps, mbps, extra)
            return
        case "switch_monitor":
            onSwitchMonitor?()
            return
        case "add_monitor":
            onAddMonitor?()
            return
        case "remove_monitor":
            onRemoveMonitor?()
            return
        case "show_desktop":
            onShowDesktop?()
            return
        case "launch_steamvr":
            onLaunchSteamVR?()
            return
        case "exit_steamvr":
            onExitSteamVR?()
            return
        case "launch_game":
            if let appId = (obj["appId"] as? NSNumber)?.uint64Value, appId > 0 {
                onLaunchGame?(appId)
            }
            return
        case "exit_game":
            if let appId = (obj["appId"] as? NSNumber)?.uint64Value, appId > 0 {
                onExitGame?(appId)
            }
            return
        case "stats":
            let src = (obj["source"] as? String) ?? "vr"
            let sent = (obj["sent"] as? NSNumber)?.intValue ?? 0
            let dropped = (obj["dropped"] as? NSNumber)?.intValue ?? 0
            let mbps = (obj["mbps"] as? NSNumber)?.doubleValue ?? 0
            let avgMs = (obj["sendMsAvg"] as? NSNumber)?.doubleValue ?? 0
            let maxMs = (obj["sendMsMax"] as? NSNumber)?.doubleValue ?? 0
            let trkHz = (obj["trackingHz"] as? NSNumber)?.doubleValue ?? 0
            let audPkts = (obj["audioPkts"] as? NSNumber)?.intValue ?? 0
            let audHz = (obj["audioSrcHz"] as? NSNumber)?.intValue ?? 48000
            print("[vd] [\(src)] \(sent) sent · \(dropped) drop · \(String(format: "%.1f", mbps)) Mbps · send \(String(format: "%.2f", avgMs))/\(String(format: "%.2f", maxMs)) ms · trk \(Int(trkHz.rounded())) Hz · aud \(audPkts) (\(audHz) Hz)")
        default:
            break
        }
        var msg = obj
        msg["qvb"] = "vd"
        toHost(msg)
    }

    @discardableResult
    private func writevHeader(_ header: UnsafePointer<UInt8>, headerCount: Int, payload: Data) -> Bool {
        lock.lock(); let fd = clientFD; lock.unlock()
        return ipcWritevHeader(fd, header: header, headerCount: headerCount, payload: payload)
    }

    @discardableResult
    private func writevHeader2(_ header: UnsafePointer<UInt8>, headerCount: Int, payload1: Data, payload2: Data) -> Bool {
        lock.lock(); let fd = clientFD; lock.unlock()
        return ipcWritevHeader2(fd, header: header, headerCount: headerCount, payload1: payload1, payload2: payload2)
    }

    private func beginVideoSend(isKey: Bool) -> Bool {
        var triggerIDR = false
        lock.lock()
        guard _connected, _sourceMode == "vr" else { lock.unlock(); return false }
        if inFlightVideo > 0 {
            needKeyAfterDrop = true
            lock.unlock()
            return false
        }
        if !isKey && needKeyAfterDrop {
            if !idrRequested {
                idrRequested = true
                triggerIDR = true
            }
            lock.unlock()
            if triggerIDR { onRequestIDR?() }
            return false
        }
        if isKey {
            needKeyAfterDrop = false
            idrRequested = false
        }
        inFlightVideo += 1
        lock.unlock()
        return true
    }

    private func endVideoSend() {
        var askIDR = false
        lock.lock()
        inFlightVideo = max(0, inFlightVideo - 1)
        if _connected && _sourceMode == "vr" && inFlightVideo == 0 && needKeyAfterDrop && !idrRequested {
            idrRequested = true
            askIDR = true
        }
        lock.unlock()
        if askIDR { onRequestIDR?() }
    }

    private func beginDesktopSend(streamIndex: UInt8, isKey: Bool) -> Bool {
        var triggerIDR = false
        lock.lock()
        guard _connected, _sourceMode == "desktop" else { lock.unlock(); return false }
        if desktopInFlight[streamIndex] == true {
            desktopNeedKey[streamIndex] = true
            lock.unlock()
            return false
        }
        if !isKey && desktopNeedKey[streamIndex] == true {
            if !desktopIdrRequested {
                desktopIdrRequested = true
                triggerIDR = true
            }
            lock.unlock()
            if triggerIDR { onRequestDesktopIDR?() }
            return false
        }
        if isKey {
            desktopNeedKey[streamIndex] = false
            desktopIdrRequested = false
        }
        desktopInFlight[streamIndex] = true
        lock.unlock()
        return true
    }

    private func endDesktopSend(streamIndex: UInt8) {
        var askIDR = false
        lock.lock()
        desktopInFlight[streamIndex] = false
        if _connected && _sourceMode == "desktop" && desktopNeedKey[streamIndex] == true && !desktopIdrRequested {
            desktopIdrRequested = true
            askIDR = true
        }
        lock.unlock()
        if askIDR { onRequestDesktopIDR?() }
    }

    func sendVideo(_ annexB: Data, poseId: UInt32, isKey: Bool, elapsedTenths: UInt16) {
        guard beginVideoSend(isKey: isKey) else { return }
        sendQ.async { [weak self] in
            guard let self else { return }
            defer { self.endVideoSend() }
            let totalLen = UInt32(8 + annexB.count)
            var hdr = (
                UInt8((totalLen >> 24) & 0xFF), UInt8((totalLen >> 16) & 0xFF),
                UInt8((totalLen >> 8) & 0xFF), UInt8(totalLen & 0xFF),
                UInt8(0x01),
                UInt8((poseId >> 24) & 0xFF), UInt8((poseId >> 16) & 0xFF),
                UInt8((poseId >> 8) & 0xFF), UInt8(poseId & 0xFF),
                UInt8(isKey ? 1 : 0),
                UInt8((elapsedTenths >> 8) & 0xFF), UInt8(elapsedTenths & 0xFF)
            )
            withUnsafeBytes(of: &hdr) { raw in
                _ = self.writevHeader(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), headerCount: 12, payload: annexB)
            }
        }
    }

    func sendVideoDual(eye0: Data, eye1: Data, poseId: UInt32, isKey: Bool, elapsedTenths: UInt16) {
        guard !eye0.isEmpty, !eye1.isEmpty, beginVideoSend(isKey: isKey) else { return }
        sendQ.async { [weak self] in
            guard let self else { return }
            defer { self.endVideoSend() }
            let totalLen = UInt32(12 + eye0.count + eye1.count)
            let eye0Len = UInt32(eye0.count)
            var hdr = (
                UInt8((totalLen >> 24) & 0xFF), UInt8((totalLen >> 16) & 0xFF),
                UInt8((totalLen >> 8) & 0xFF), UInt8(totalLen & 0xFF),
                UInt8(0x04),
                UInt8((poseId >> 24) & 0xFF), UInt8((poseId >> 16) & 0xFF),
                UInt8((poseId >> 8) & 0xFF), UInt8(poseId & 0xFF),
                UInt8(isKey ? 1 : 0),
                UInt8((elapsedTenths >> 8) & 0xFF), UInt8(elapsedTenths & 0xFF),
                UInt8((eye0Len >> 24) & 0xFF), UInt8((eye0Len >> 16) & 0xFF),
                UInt8((eye0Len >> 8) & 0xFF), UInt8(eye0Len & 0xFF)
            )
            withUnsafeBytes(of: &hdr) { raw in
                _ = self.writevHeader2(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), headerCount: 16, payload1: eye0, payload2: eye1)
            }
        }
    }

    func sendDesktopVideo(_ annexB: Data, streamIndex: UInt8, isKey: Bool, elapsedTenths: UInt16, width: UInt16, height: UInt16) {
        guard !annexB.isEmpty, beginDesktopSend(streamIndex: streamIndex, isKey: isKey) else { return }
        sendQ.async { [weak self] in
            guard let self else { return }
            defer { self.endDesktopSend(streamIndex: streamIndex) }
            let totalLen = UInt32(9 + annexB.count)
            var hdr = (
                UInt8((totalLen >> 24) & 0xFF), UInt8((totalLen >> 16) & 0xFF),
                UInt8((totalLen >> 8) & 0xFF), UInt8(totalLen & 0xFF),
                UInt8(0x05),
                streamIndex,
                UInt8(isKey ? 1 : 0),
                UInt8((elapsedTenths >> 8) & 0xFF), UInt8(elapsedTenths & 0xFF),
                UInt8((width >> 8) & 0xFF), UInt8(width & 0xFF),
                UInt8((height >> 8) & 0xFF), UInt8(height & 0xFF)
            )
            withUnsafeBytes(of: &hdr) { raw in
                _ = self.writevHeader(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), headerCount: 13, payload: annexB)
            }
        }
    }

    func sendAudio(_ audioPayload: Data) {
        guard isConnected, audioPayload.count > 8, audioPayload.first == 2 else { return }
        let body = audioPayload[audioPayload.startIndex + 4 ..< audioPayload.endIndex] // [rateBE: 4][raw stereo i16 PCM]
        sendQ.async { [weak self] in
            guard let self else { return }
            let totalLen = UInt32(1 + body.count)
            var hdr = (
                UInt8((totalLen >> 24) & 0xFF), UInt8((totalLen >> 16) & 0xFF),
                UInt8((totalLen >> 8) & 0xFF), UInt8(totalLen & 0xFF),
                UInt8(0x02)
            )
            withUnsafeBytes(of: &hdr) { raw in
                _ = self.writevHeader(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), headerCount: 5, payload: body)
            }
        }
    }

    func sendControlJSON(_ jsonData: Data) {
        guard !jsonData.isEmpty else { return }
        sendQ.async { [weak self] in
            guard let self else { return }
            let totalLen = UInt32(1 + jsonData.count)
            var hdr = (
                UInt8((totalLen >> 24) & 0xFF), UInt8((totalLen >> 16) & 0xFF),
                UInt8((totalLen >> 8) & 0xFF), UInt8(totalLen & 0xFF),
                UInt8(0x03)
            )
            withUnsafeBytes(of: &hdr) { raw in
                _ = self.writevHeader(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), headerCount: 5, payload: jsonData)
            }
        }
    }

    func sendControlObject(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        sendControlJSON(data)
    }

    func sendSetSource(_ mode: String) {
        sendControlObject(["type": "set_source", "mode": mode == "vr" ? "vr" : "desktop"])
    }

    func sendDesktopConfig(monitors: [[String: Any]], canSwitch: Bool, canAdd: Bool, canRemove: Bool, fps: Int, hevc: Bool) {
        sendControlObject([
            "type": "desktop_config",
            "monitors": monitors,
            "canSwitch": canSwitch,
            "canAdd": canAdd,
            "canRemove": canRemove,
            "fps": fps,
            "codec": hevc ? "hevc" : "h264"
        ])
    }

    func sendGamesList(_ games: [[String: Any]]) {
        sendControlObject(["type": "games", "list": games])
    }

    func sendReconfigure(eyeW: Int, eyeH: Int, hevc: Bool) {
        let json = "{\"type\":\"reconfigure\",\"eyeW\":\(eyeW),\"eyeH\":\(eyeH),\"codec\":\"\(hevc ? "hevc" : "h264")\"}"
        sendControlJSON(Data(json.utf8))
    }

    func sendHaptic(_ jsonBytes: Data) {
        guard isConnected else { return }
        sendControlJSON(jsonBytes)
    }

    func setSpacewarpMode(_ mode: String) {
        lock.lock()
        spacewarpMode = mode
        lock.unlock()
        let json = "{\"type\":\"ssw\",\"mode\":\"\(mode)\"}"
        sendControlJSON(Data(json.utf8))
    }

    func resendSpacewarpMode() {
        lock.lock()
        let mode = spacewarpMode
        lock.unlock()
        let json = "{\"type\":\"ssw\",\"mode\":\"\(mode)\"}"
        sendControlJSON(Data(json.utf8))
    }

    func pollCommandFile() {
        cmdDeliverer.poll {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.clientFD
        }
    }
}

// MARK: - Virtual Desktop Desktop Encoder, Multi-Monitor Streamer & Input Injector
final class VDDesktopEncoder {
    private let scaler = VTScaler()
    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var w = 0
    private var h = 0
    private var sessionHevc = false
    private var preferHevc: Bool
    private var targetFps: Int
    private var bitrateBps: Int
    private var maxWidth: Int
    private var forceKey = true
    private var latestPB: CVPixelBuffer?
    private let send: (_ annexB: Data, _ isKey: Bool, _ elapsedTenths: UInt16, _ w: Int, _ h: Int) -> Void

    init(hevc: Bool, fps: Int = 60, bitrateBps: Int = 35_000_000, maxWidth: Int = 2560,
         send: @escaping (_ annexB: Data, _ isKey: Bool, _ elapsedTenths: UInt16, _ w: Int, _ h: Int) -> Void) {
        self.preferHevc = hevc
        self.targetFps = max(10, min(60, fps))
        self.bitrateBps = max(8_000_000, min(100_000_000, bitrateBps))
        self.maxWidth = max(640, maxWidth)
        self.send = send
    }

    deinit {
        invalidate()
    }

    var currentSize: (Int, Int) { lock.lock(); defer { lock.unlock() }; return (w, h) }

    func update(hevc: Bool, fps: Int, bitrateBps: Int) {
        let clampedFps = max(10, min(60, fps))
        let clampedBr = max(8_000_000, min(100_000_000, bitrateBps))
        var needReset = false
        var applyBr: Int?
        var applyFps: Int?
        lock.lock()
        if preferHevc != hevc {
            preferHevc = hevc
            needReset = true
        }
        if targetFps != clampedFps {
            targetFps = clampedFps
            applyFps = clampedFps
        }
        if self.bitrateBps != clampedBr {
            self.bitrateBps = clampedBr
            applyBr = clampedBr
        }
        let s = session
        if needReset {
            session = nil
            forceKey = true
        }
        lock.unlock()
        if needReset, let s { VTCompressionSessionInvalidate(s); return }
        if let s {
            if let br = applyBr { VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: br)) }
            if let fp = applyFps { VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fp)) }
        }
    }

    func requestKey() {
        lock.lock()
        forceKey = true
        let cached = latestPB
        lock.unlock()
        if let cached {
            encode(cached)
        }
    }

    func invalidate() {
        lock.lock()
        let s = session
        session = nil
        latestPB = nil
        w = 0
        h = 0
        lock.unlock()
        if let s { VTCompressionSessionInvalidate(s) }
    }

    private func makeSessionLocked(width: Int, height: Int, hevc: Bool) -> VTCompressionSession? {
        var s: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String: true] as CFDictionary
        let codec: CMVideoCodecType = hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                         codecType: codec, encoderSpecification: spec,
                                         imageBufferAttributes: nil, compressedDataAllocator: nil,
                                         outputCallback: nil, refcon: nil, compressionSessionOut: &s) == noErr,
              let s else { return nil }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        configureRec709(s)
        if hevc {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else if VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_ConstrainedHigh_AutoLevel) != noErr {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 0))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrateBps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: targetFps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: targetFps * 2))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: NSNumber(value: 20))
        VTCompressionSessionPrepareToEncodeFrames(s)
        return s
    }

    func encode(_ rawPb: CVPixelBuffer) {
        let srcW = CVPixelBufferGetWidth(rawPb), srcH = CVPixelBufferGetHeight(rawPb)
        guard srcW > 0, srcH > 0 else { return }
        var pb = rawPb
        var pw = srcW, ph = srcH
        if max(srcW, srcH) > maxWidth || srcW < 128 || srcH < 128 || (srcW & 1) != 0 || (srcH & 1) != 0 {
            let k = max(srcW, srcH) > maxWidth ? Double(maxWidth) / Double(max(srcW, srcH)) : 1.0
            let tw = max(128, Int(Double(srcW) * k) & ~1)
            let th = max(128, Int(Double(srcH) * k) & ~1)
            if let scaled = scaler.scale(rawPb, to: tw, height: th) {
                pb = scaled; pw = tw; ph = th
            }
        }
        tagRec709(pb)

        lock.lock()
        latestPB = rawPb
        if session == nil || pw != w || ph != h || sessionHevc != preferHevc {
            let old = session
            session = makeSessionLocked(width: pw, height: ph, hevc: preferHevc)
            if session == nil && preferHevc {
                session = makeSessionLocked(width: pw, height: ph, hevc: false)
                sessionHevc = false
            } else {
                sessionHevc = preferHevc
            }
            w = pw
            h = ph
            forceKey = true
            lock.unlock()
            if let old { VTCompressionSessionInvalidate(old) }
            lock.lock()
        }
        guard let s = session else { lock.unlock(); return }
        let key = forceKey
        forceKey = false
        lock.unlock()

        let startNs = DispatchTime.now().uptimeNanoseconds
        let props: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary : nil
        let outW = pw, outH = ph, sendFn = self.send
        VTCompressionSessionEncodeFrame(s, imageBuffer: pb, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        duration: .invalid, frameProperties: props, infoFlagsOut: nil) { st, _, sb in
            guard st == noErr, let sb, let r = Encoder.toAnnexB(sb) else { return }
            let encNs = DispatchTime.now().uptimeNanoseconds &- startNs
            let tenths = UInt16(min(65535, encNs / 100_000))
            sendFn(r.0, r.1, tenths, outW, outH)
        }
    }
}

@available(macOS 13.0, *)
final class VDDesktopStreamer {
    private struct Slot {
        let displayID: CGDirectDisplayID
        let capture: DesktopCapture
        let encoder: VDDesktopEncoder
    }

    private unowned let vd: VDLink
    private let q = DispatchQueue(label: "vd.desktop.mgr")
    private var running = false
    private var activePrimaryID: CGDirectDisplayID = CGMainDisplayID()
    private var virtualMonitors: [VirtualMonitor] = []
    private var slots: [Slot] = []
    private var keepaliveTimer: DispatchSourceTimer?
    private var permissionNotified = false
    private var targetFps = 60
    private var targetBitrateBps = 35_000_000
    private var targetHevc = CODEC_HEVC
    private var sentFrameCount = 0
    private var lastReportedSizes: [Int: (Int, Int)] = [:]

    init(vd: VDLink) {
        self.vd = vd
    }

    func updatePrefs(fps: Int, bitrateMbps: Int, hevc: Bool) {
        q.async {
            self.targetFps = max(10, min(60, fps))
            self.targetBitrateBps = max(8, min(100, bitrateMbps)) * 1_000_000
            self.targetHevc = hevc
            for sl in self.slots {
                sl.capture.setFps(self.targetFps)
                sl.encoder.update(hevc: hevc, fps: self.targetFps, bitrateBps: self.targetBitrateBps)
            }
            if self.running {
                self.pushConfigLocked()
            }
        }
    }

    func start(hevc: Bool) {
        q.async {
            self.targetHevc = hevc
            if self.running {
                self.pushConfigLocked()
                self.slots.forEach { $0.encoder.requestKey() }
                self.startKeepaliveLocked()
                return
            }
            if !CGPreflightScreenCaptureAccess() {
                _ = CGRequestScreenCaptureAccess()
                if !self.permissionNotified {
                    self.permissionNotified = true
                    print("[vd-desktop] Screen Recording permission is required to stream macOS desktop.")
                    toHost(["qvb": "vd", "event": "permission", "permission": "screen_recording"])
                }
            }
            self.running = true
            self.sentFrameCount = 0
            self.rebuildSlotsLocked()
            self.startKeepaliveLocked()
        }
    }

    func stop() {
        q.async {
            self.running = false
            self.keepaliveTimer?.cancel()
            self.keepaliveTimer = nil
            for sl in self.slots {
                sl.capture.stop()
                sl.encoder.invalidate()
            }
            self.slots.removeAll()
        }
    }

    func destroyAllVirtualMonitors() {
        q.async {
            let vms = self.virtualMonitors
            self.virtualMonitors.removeAll()
            DispatchQueue.main.async {
                for vm in vms { vm.destroy() }
            }
        }
    }

    func requestIDR() {
        q.async {
            self.slots.forEach { $0.encoder.requestKey() }
        }
    }

    func switchMonitor() {
        q.async {
            let ids = Self.allActiveDisplayIDs()
            guard ids.count > 1 else { return }
            let idx = ids.firstIndex(of: self.activePrimaryID) ?? -1
            self.activePrimaryID = ids[(idx + 1) % ids.count]
            print("[vd-desktop] Switching active display -> \(self.activePrimaryID)")
            if self.running {
                self.rebuildSlotsLocked()
            }
        }
    }

    func addMonitor() {
        q.async {
            guard self.virtualMonitors.count < 3 else { return }
            let serial = UInt32(0x0101 + self.virtualMonitors.count)
            let vm = VirtualMonitor()
            DispatchQueue.main.async {
                if let err = vm.create(aspect: 16.0 / 9.0, serialNum: serial) {
                    print("[vd-desktop] AddMonitor failed: \(err)")
                    return
                }
                self.q.async {
                    self.virtualMonitors.append(vm)
                    self.q.asyncAfter(deadline: .now() + 0.45) {
                        if self.running {
                            self.rebuildSlotsLocked()
                        }
                    }
                }
            }
        }
    }

    func removeMonitor() {
        q.async {
            guard let vm = self.virtualMonitors.popLast() else { return }
            DispatchQueue.main.async { vm.destroy() }
            self.q.asyncAfter(deadline: .now() + 0.2) {
                if self.running {
                    self.rebuildSlotsLocked()
                }
            }
        }
    }

    private static func allActiveDisplayIDs() -> [CGDirectDisplayID] {
        var cnt: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(16, &ids, &cnt) == .success else { return [CGMainDisplayID()] }
        let list = Array(ids.prefix(Int(cnt)))
        return list.isEmpty ? [CGMainDisplayID()] : list
    }

    private static func displayEncodeSize(_ did: CGDirectDisplayID, maxWidth: Int = 2560) -> (Int, Int) {
        let b = CGDisplayBounds(did)
        let mode = CGDisplayCopyDisplayMode(did)
        let pxW = Double(mode?.pixelWidth ?? max(1, Int(b.width)))
        let aspectH = b.width > 0 ? pxW * Double(b.height) / Double(b.width) : Double(mode?.pixelHeight ?? 1080)
        let k = min(1.0, Double(maxWidth) / max(pxW, 1.0))
        let w = max(128, Int((pxW * k).rounded()) & ~1)
        let h = max(128, Int((aspectH * k).rounded()) & ~1)
        return (w, h)
    }

    private func startKeepaliveLocked() {
        keepaliveTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: q)
        var ticks = 0
        t.schedule(deadline: .now() + 0.5, repeating: .milliseconds(750))
        t.setEventHandler { [weak self] in
            guard let self, self.running else { return }
            ticks += 1
            // The headset can still be rebuilding its decoder when the first
            // desktop frames arrive. Replay a key even for a static display.
            if ticks == 2 && self.sentFrameCount == 0 && CGPreflightScreenCaptureAccess() {
                self.rebuildSlotsLocked()
            }
            if (ticks > 2 && self.sentFrameCount >= 3) || ticks > 6 {
                self.keepaliveTimer?.cancel()
                self.keepaliveTimer = nil
                return
            }
            self.slots.forEach { $0.encoder.requestKey() }
        }
        keepaliveTimer = t
        t.resume()
    }

    private func pushConfigLocked() {
        let allIDs = Self.allActiveDisplayIDs()
        var mons: [[String: Any]] = []
        for sl in slots.prefix(4) {
            let b = CGDisplayBounds(sl.displayID)
            let cur = sl.encoder.currentSize
            let fallback = Self.displayEncodeSize(sl.displayID)
            let w = cur.0 > 0 ? cur.0 : fallback.0
            let h = cur.1 > 0 ? cur.1 : fallback.1
            mons.append([
                "w": w, "h": h,
                "bx": Int(b.minX.rounded()), "by": Int(b.minY.rounded()),
                "bw": max(1, Int(b.width.rounded())), "bh": max(1, Int(b.height.rounded()))
            ])
        }
        if mons.isEmpty {
            let did = CGMainDisplayID()
            let b = CGDisplayBounds(did)
            let sz = Self.displayEncodeSize(did)
            mons.append(["w": sz.0, "h": sz.1, "bx": Int(b.minX.rounded()), "by": Int(b.minY.rounded()),
                         "bw": max(1, Int(b.width.rounded())), "bh": max(1, Int(b.height.rounded()))])
        }
        vd.sendDesktopConfig(
            monitors: mons,
            canSwitch: allIDs.count > 1,
            canAdd: virtualMonitors.count < 3,
            canRemove: !virtualMonitors.isEmpty,
            fps: targetFps,
            hevc: targetHevc
        )
    }

    private func rebuildSlotsLocked() {
        lastReportedSizes.removeAll()
        for sl in slots {
            sl.capture.stop()
            sl.encoder.invalidate()
        }
        slots.removeAll()
        let activeIDs = Self.allActiveDisplayIDs()
        if !activeIDs.contains(activePrimaryID) {
            activePrimaryID = CGMainDisplayID()
        }
        var targetIDs: [CGDirectDisplayID] = [activePrimaryID]
        for vm in virtualMonitors where vm.displayID != 0 && !targetIDs.contains(vm.displayID) && targetIDs.count < 4 {
            targetIDs.append(vm.displayID)
        }
        for (idx, did) in targetIDs.enumerated() {
            let sIdx = UInt8(idx)
            let enc = VDDesktopEncoder(hevc: targetHevc, fps: targetFps, bitrateBps: targetBitrateBps) { [weak self] data, isKey, tenths, outW, outH in
                guard let self else { return }
                self.q.async {
                    if sIdx == 0 { self.sentFrameCount += 1 }
                    if self.running, self.lastReportedSizes[idx].map({ $0.0 != outW || $0.1 != outH }) ?? true {
                        self.lastReportedSizes[idx] = (outW, outH)
                        self.pushConfigLocked()
                    }
                }
                let ew = UInt16(truncatingIfNeeded: max(128, min(4096, outW)))
                let eh = UInt16(truncatingIfNeeded: max(128, min(4096, outH)))
                self.vd.sendDesktopVideo(data, streamIndex: sIdx, isKey: isKey, elapsedTenths: tenths, width: ew, height: eh)
            }
            let cap = DesktopCapture()
            cap.displayID = did
            cap.setFps(targetFps)
            cap.onFrame = { pb in enc.encode(pb) }
            cap.start()
            slots.append(Slot(displayID: did, capture: cap, encoder: enc))
        }
        pushConfigLocked()
    }
}

final class VDDesktopInputInjector {
    private let q = DispatchQueue(label: "vd.input", qos: .userInteractive)
    private var axChecked = false
    private var pointerActive = [false, false]
    private var lastPointerLocation: CGPoint?
    private var reportedScroll = Set<String>()
    private var pointerBtns = [(false, false, false), (false, false, false)]
    private var mouseBtns = (l: false, m: false, r: false, x1: false, x2: false)
    private var heldKeys = Set<CGKeyCode>()
    private var modFlags: CGEventFlags = []
    private var lastClickAt: UInt64 = 0
    private var lastClickPos = CGPoint.zero
    private var clickCount: Int64 = 1

    private static let scanToCG: [UInt16: CGKeyCode] = [
        0x0001: 0x35, 0x0002: 0x12, 0x0003: 0x13, 0x0004: 0x14, 0x0005: 0x15, 0x0006: 0x17, 0x0007: 0x16, 0x0008: 0x1A,
        0x0009: 0x1C, 0x000A: 0x19, 0x000B: 0x1D, 0x000C: 0x1B, 0x000D: 0x18, 0x000E: 0x33, 0x000F: 0x30,
        0x0010: 0x0C, 0x0011: 0x0D, 0x0012: 0x0E, 0x0013: 0x0F, 0x0014: 0x11, 0x0015: 0x10, 0x0016: 0x20, 0x0017: 0x22,
        0x0018: 0x1F, 0x0019: 0x23, 0x001A: 0x21, 0x001B: 0x1E, 0x001C: 0x24, 0x001D: 0x3B,
        0x001E: 0x00, 0x001F: 0x01, 0x0020: 0x02, 0x0021: 0x03, 0x0022: 0x05, 0x0023: 0x04, 0x0024: 0x26, 0x0025: 0x28,
        0x0026: 0x25, 0x0027: 0x29, 0x0028: 0x27, 0x0029: 0x32, 0x002A: 0x38, 0x002B: 0x2A,
        0x002C: 0x06, 0x002D: 0x07, 0x002E: 0x08, 0x002F: 0x09, 0x0030: 0x0B, 0x0031: 0x2D, 0x0032: 0x2E, 0x0033: 0x2B,
        0x0034: 0x2F, 0x0035: 0x2C, 0x0036: 0x3C, 0x0037: 0x43, 0x0038: 0x3A, 0x0039: 0x31, 0x003A: 0x39,
        0x003B: 0x7A, 0x003C: 0x78, 0x003D: 0x63, 0x003E: 0x76, 0x003F: 0x60, 0x0040: 0x61, 0x0041: 0x62, 0x0042: 0x64,
        0x0043: 0x65, 0x0044: 0x6D, 0x0045: 0x47, 0x0047: 0x59, 0x0048: 0x5B, 0x0049: 0x5C, 0x004A: 0x4E, 0x004B: 0x56,
        0x004C: 0x57, 0x004D: 0x58, 0x004E: 0x45, 0x004F: 0x53, 0x0050: 0x54, 0x0051: 0x55, 0x0052: 0x52, 0x0053: 0x41,
        0x0057: 0x67, 0x0058: 0x6F,
        0xE01C: 0x4C, 0xE01D: 0x3E, 0xE035: 0x4B, 0xE038: 0x3D,
        0xE047: 0x73, 0xE048: 0x7E, 0xE049: 0x74, 0xE04B: 0x7B, 0xE04D: 0x7C,
        0xE04F: 0x77, 0xE050: 0x7D, 0xE051: 0x79, 0xE053: 0x75,
        0xE05B: 0x37, 0xE05C: 0x36
    ]

    private static func modFlag(for code: CGKeyCode) -> CGEventFlags? {
        switch code {
        case 0x38, 0x3C: return .maskShift
        case 0x3B, 0x3E: return .maskControl
        case 0x3A, 0x3D: return .maskAlternate
        case 0x37, 0x36: return .maskCommand
        default: return nil
        }
    }

    private func ensureAX() {
        guard !axChecked else { return }
        axChecked = true
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(opts) {
            print("[vd-desktop] Accessibility permission required for remote pointer/keyboard input.")
            toHost(["qvb": "vd", "event": "permission", "permission": "accessibility"])
        }
    }

    private static func desktopUnionRect() -> CGRect {
        var cnt: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(16, &ids, &cnt) == .success, cnt > 0 else { return CGDisplayBounds(CGMainDisplayID()) }
        var u = CGDisplayBounds(ids[0])
        for d in ids[1..<Int(cnt)] { u = u.union(CGDisplayBounds(d)) }
        return u
    }

    func releaseAll() {
        q.async {
            for code in self.heldKeys {
                CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)?.post(tap: .cghidEventTap)
            }
            self.heldKeys.removeAll()
            self.modFlags = []
            let loc = CGEvent(source: nil)?.location ?? CGPoint(x: 100, y: 100)
            if self.pointerBtns[0].0 || self.pointerBtns[1].0 || self.mouseBtns.l {
                CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: loc, mouseButton: .left)?.post(tap: .cghidEventTap)
            }
            if self.pointerBtns[0].1 || self.pointerBtns[1].1 || self.mouseBtns.r {
                CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp, mouseCursorPosition: loc, mouseButton: .right)?.post(tap: .cghidEventTap)
            }
            if self.pointerBtns[0].2 || self.pointerBtns[1].2 || self.mouseBtns.m {
                CGEvent(mouseEventSource: nil, mouseType: .otherMouseUp, mouseCursorPosition: loc, mouseButton: .center)?.post(tap: .cghidEventTap)
            }
            self.pointerActive = [false, false]
            self.lastPointerLocation = nil
            self.reportedScroll.removeAll()
            self.pointerBtns = [(false, false, false), (false, false, false)]
            self.mouseBtns = (false, false, false, false, false)
        }
    }

    func handle(_ jsonData: Data) {
        q.async {
            guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else { return }
            self.ensureAX()
            let union = Self.desktopUnionRect()
            for (idx, key) in [(0, "p0"), (1, "p1")] {
                if let arr = obj[key] as? [NSNumber], arr.count >= 7 {
                    self.applyPointer(idx: idx, arr: arr, union: union)
                }
            }
            if let arr = obj["m"] as? [NSNumber], arr.count >= 10 {
                self.applyMouse(arr: arr, union: union)
            }
            if let dy = obj["scrollY"] as? NSNumber, dy.int32Value != 0 {
                self.postScroll(y: dy.int32Value, x: 0, pixels: true)
            }
            if let karr = obj["k"] as? [[NSNumber]] {
                self.applyKeys(karr)
            }
        }
    }

    private func clampPoint(_ p: CGPoint, to r: CGRect) -> CGPoint {
        CGPoint(x: max(r.minX, min(r.maxX - 1, p.x)), y: max(r.minY, min(r.maxY - 1, p.y)))
    }

    private func postMouseEvent(_ type: CGEventType, pos: CGPoint, button: CGMouseButton, clickState: Int64 = 1, buttonNumber: Int64? = nil) {
        guard let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pos, mouseButton: button) else { return }
        if type == .leftMouseDown || type == .leftMouseUp || type == .rightMouseDown || type == .rightMouseUp || type == .otherMouseDown || type == .otherMouseUp {
            ev.setIntegerValueField(.mouseEventClickState, value: clickState)
        }
        if let bn = buttonNumber {
            ev.setIntegerValueField(.mouseEventButtonNumber, value: bn)
        }
        ev.flags = modFlags
        ev.post(tap: .cghidEventTap)
    }

    private func postScroll(y: Int32, x: Int32, pixels: Bool, mouseLocation: CGPoint? = nil) {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: pixels ? .pixel : .line,
                                  wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0) else { return }
        // Target the same window as the latest laser move, even if the HID tap
        // has not yet processed that move when this event is constructed.
        if let point = mouseLocation ?? lastPointerLocation { event.location = point }
        event.post(tap: .cghidEventTap)
        let source = pixels ? "stick" : "wheel"
        if reportedScroll.insert(source).inserted {
            print("[vd-desktop] Posted \(source) scroll, accessibility=\(AXIsProcessTrusted())")
        }
    }

    private func applyPointer(idx: Int, arr: [NSNumber], union: CGRect) {
        let active = arr[0].intValue != 0
        let left = arr[2].intValue != 0
        let right = arr[3].intValue != 0
        let mid = arr[4].intValue != 0
        let pt = clampPoint(CGPoint(x: arr[5].doubleValue, y: arr[6].doubleValue), to: union)
        let prev = pointerBtns[idx]
        if active {
            lastPointerLocation = pt
            if !left && !right && !mid {
                postMouseEvent(.mouseMoved, pos: pt, button: .left)
            } else if prev.0 && left {
                postMouseEvent(.leftMouseDragged, pos: pt, button: .left)
            } else if prev.1 && right {
                postMouseEvent(.rightMouseDragged, pos: pt, button: .right)
            } else if prev.2 && mid {
                postMouseEvent(.otherMouseDragged, pos: pt, button: .center, buttonNumber: 2)
            }
        }
        if left != prev.0 {
            if left {
                let now = DispatchTime.now().uptimeNanoseconds
                if now &- lastClickAt < 450_000_000 && hypot(pt.x - lastClickPos.x, pt.y - lastClickPos.y) <= 6 {
                    clickCount = min(clickCount + 1, 3)
                } else {
                    clickCount = 1
                }
                lastClickAt = now; lastClickPos = pt
                postMouseEvent(.leftMouseDown, pos: pt, button: .left, clickState: clickCount)
            } else {
                postMouseEvent(.leftMouseUp, pos: pt, button: .left, clickState: clickCount)
            }
        }
        if right != prev.1 {
            postMouseEvent(right ? .rightMouseDown : .rightMouseUp, pos: pt, button: .right)
        }
        if mid != prev.2 {
            postMouseEvent(mid ? .otherMouseDown : .otherMouseUp, pos: pt, button: .center, buttonNumber: 2)
        }
        pointerActive[idx] = active
        if !pointerActive.contains(true) { lastPointerLocation = nil }
        pointerBtns[idx] = (left, right, mid)
    }

    private func applyMouse(arr: [NSNumber], union: CGRect) {
        let active = arr[0].intValue != 0
        let l = arr[1].intValue != 0, m = arr[2].intValue != 0, r = arr[3].intValue != 0
        let x1 = arr[4].intValue != 0, x2 = arr[5].intValue != 0
        let dx = arr[6].doubleValue, dy = arr[7].doubleValue
        let sx = arr[8].intValue, sy = arr[9].intValue

        var pos = CGEvent(source: nil)?.location ?? CGPoint(x: union.midX, y: union.midY)
        if active && (dx != 0 || dy != 0) {
            pos = clampPoint(CGPoint(x: pos.x + dx, y: pos.y + dy), to: union)
            if l { postMouseEvent(.leftMouseDragged, pos: pos, button: .left) }
            else if r { postMouseEvent(.rightMouseDragged, pos: pos, button: .right) }
            else if m { postMouseEvent(.otherMouseDragged, pos: pos, button: .center, buttonNumber: 2) }
            else { postMouseEvent(.mouseMoved, pos: pos, button: .left) }
        }
        if l != mouseBtns.l { postMouseEvent(l ? .leftMouseDown : .leftMouseUp, pos: pos, button: .left) }
        if m != mouseBtns.m { postMouseEvent(m ? .otherMouseDown : .otherMouseUp, pos: pos, button: .center, buttonNumber: 2) }
        if r != mouseBtns.r { postMouseEvent(r ? .rightMouseDown : .rightMouseUp, pos: pos, button: .right) }
        if x1 != mouseBtns.x1 { postMouseEvent(x1 ? .otherMouseDown : .otherMouseUp, pos: pos, button: .center, buttonNumber: 3) }
        if x2 != mouseBtns.x2 { postMouseEvent(x2 ? .otherMouseDown : .otherMouseUp, pos: pos, button: .center, buttonNumber: 4) }
        mouseBtns = (l, m, r, x1, x2)
        if sy != 0 || sx != 0 {
            postScroll(y: Int32(sy), x: Int32(sx), pixels: false,
                       mouseLocation: active && (dx != 0 || dy != 0) ? pos : nil)
        }
    }

    private func applyKeys(_ entries: [[NSNumber]]) {
        var nextDown = Set<CGKeyCode>()
        var pressedTaps = Set<CGKeyCode>()
        for e in entries where e.count >= 2 {
            let scan = UInt16(truncatingIfNeeded: e[0].intValue)
            let state = UInt8(truncatingIfNeeded: e[1].intValue)
            guard let code = Self.scanToCG[scan] else { continue }
            if (state & 1) != 0 {
                nextDown.insert(code)
            } else if (state & 2) != 0 {
                pressedTaps.insert(code)
            }
        }
        for code in heldKeys where !nextDown.contains(code) {
            if let f = Self.modFlag(for: code) { modFlags.remove(f) }
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
                ev.flags = modFlags
                ev.post(tap: .cghidEventTap)
            }
        }
        for code in nextDown where !heldKeys.contains(code) {
            if let f = Self.modFlag(for: code) { modFlags.insert(f) }
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) {
                ev.flags = modFlags
                ev.post(tap: .cghidEventTap)
            }
        }
        for code in pressedTaps where !nextDown.contains(code) && !heldKeys.contains(code) {
            if let d = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) {
                d.flags = modFlags
                d.post(tap: .cghidEventTap)
            }
            if let u = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
                u.flags = modFlags
                u.post(tap: .cghidEventTap)
            }
        }
        heldKeys = nextDown
    }
}

let native = NativeLink(shared: shared)
let alvr = ALVRLink()
let vd = VDLink()
let vdEncoder = VDEyePairEncoder(vd: vd)
let vdDesktopInput = VDDesktopInputInjector()
vdInputSink = { vdDesktopInput.handle($0) }
let vdDesktopStreamer: AnyObject? = {
    if #available(macOS 13.0, *) { return VDDesktopStreamer(vd: vd) }
    return nil
}()
let vdStateLock = NSLock()
var vdUserPinnedDesktop = false
var vdActiveGameAppId: UInt64 = 0
var vdWasGameRunning = false
// Only reset the OpenXR image socket if a return to VR actually stalls.
var vdResumeStarted: UInt64?

func loadVDGamesList(running: Bool, activeAppId: UInt64) -> [[String: Any]] {
    var out: [[String: Any]] = []
    let dataPath = (env["QVB_DATA"] ?? "") + "/obelisk-games.json"
    if let data = try? Data(contentsOf: URL(fileURLWithPath: dataPath)),
       let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
        for item in arr {
            guard (item["vr"] as? Bool) ?? true,
                  let idStr = item["id"] as? String,
                  idStr.hasPrefix("steam:"),
                  let appId = UInt64(idStr.dropFirst(6)),
                  appId > 0 else { continue }
            let isRun = running && (activeAppId == 0 || activeAppId == appId)
            out.append(["platform": 1, "appId": appId, "running": isRun])
        }
    }
    if out.isEmpty {
        out.append(["platform": 1, "appId": 438100, "running": running])
    }
    return out
}

@Sendable func startVDDesktopIfAvailable() {
    if #available(macOS 13.0, *), let ds = vdDesktopStreamer as? VDDesktopStreamer {
        ds.start(hevc: vd.negotiatedHevc)
    }
}

@Sendable func stopVDDesktopIfAvailable() {
    if #available(macOS 13.0, *), let ds = vdDesktopStreamer as? VDDesktopStreamer {
        ds.stop()
    }
}

encoder.vdEncoder = vdEncoder
Link.mirror = {
    native.send($0)
    if $0.first == 2 {
        alvr.sendAudio($0)
        vd.sendAudio($0)
    }
}
Link.videoSink = { annexB, poseId, isKey, isLtrRefresh, ltrToken, elapsed in
    if alvr.isConnected { alvr.sendVideo(annexB, poseId: poseId, isKey: isKey) }
    if vd.isConnected && vd.isVRMode && vdEncoder == nil { vd.sendVideo(annexB, poseId: poseId, isKey: isKey, elapsedTenths: elapsed) }
    let sentQuest = native.isConnected ? native.sendVideoUDP(annexB, poseId: poseId, isKey: isKey, isLtrRefresh: isLtrRefresh, ltrToken: ltrToken, elapsedTenths: elapsed) : false
    return sentQuest || alvr.isConnected || (vd.isConnected && vd.isVRMode && vdEncoder == nil)
}
alvr.onConnect = {
    AdaptiveRelease.shared.reset()
    encoder.requestRecovery(preferLtr: false)
}
alvr.onRequestIDR = {
    encoder.requestRecovery(preferLtr: false)
}
HostFrameGen.shared?.onModeChange = { fgMode in
    vd.setSpacewarpMode(fgMode == 2 ? "on" : (fgMode == 1 ? "headset" : "off"))
    if fgMode == 0 || fgMode == 3 { game.halfRate = false }
}
vd.onConnect = {
    let gameRunning = shared.gameActive || game.hasConnectedClients
    vdStateLock.lock()
    vdUserPinnedDesktop = false
    vdWasGameRunning = gameRunning
    let activeApp = vdActiveGameAppId
    vdStateLock.unlock()
    vd.sendGamesList(loadVDGamesList(running: gameRunning, activeAppId: activeApp))
    if HostFrameGen.shared?.isEnabled == true {
        vd.setSpacewarpMode("off")
    } else {
        vd.resendSpacewarpMode()
    }
    if gameRunning {
        stopVDDesktopIfAvailable()
        Foveator.vdFoveationActive = !native.isConnected
        vd.sendSetSource("vr")
        vdEncoder?.updateNegotiatedCodec(hevc: vd.negotiatedHevc)
        vdEncoder?.requestRecovery()
    } else if vd.isVRMode {
        stopVDDesktopIfAvailable()
        Foveator.vdFoveationActive = !native.isConnected
        vdEncoder?.updateNegotiatedCodec(hevc: vd.negotiatedHevc)
        vdEncoder?.requestRecovery()
    } else {
        Foveator.vdFoveationActive = false
        startVDDesktopIfAvailable()
    }
    AdaptiveRelease.shared.reset()
    if native.isConnected || alvr.isConnected || link.isConnected {
        encoder.requestRecovery(preferLtr: false)
    }
}
vd.onDisconnect = {
    Foveator.vdFoveationActive = false
    vdEncoder?.clearTextureCaches()
    vdDesktopInput.releaseAll()
    stopVDDesktopIfAvailable()
    if #available(macOS 13.0, *), let ds = vdDesktopStreamer as? VDDesktopStreamer {
        ds.destroyAllVirtualMonitors()
    }
    vdStateLock.lock()
    vdUserPinnedDesktop = false
    vdResumeStarted = nil
    vdStateLock.unlock()
}
vd.onRequestIDR = {
    vdEncoder?.requestRecovery()
    if native.isConnected || alvr.isConnected || link.isConnected {
        encoder.requestRecovery(preferLtr: false)
    }
}
vd.onRequestDesktopIDR = {
    if #available(macOS 13.0, *), let ds = vdDesktopStreamer as? VDDesktopStreamer {
        ds.requestIDR()
    }
}
vd.onSourceChange = { mode in
    let returning = mode == "vr" && game.hasConnectedClients
    vdStateLock.lock()
    vdResumeStarted = returning ? DispatchTime.now().uptimeNanoseconds : nil
    vdStateLock.unlock()
    if mode == "vr" {
        vdDesktopInput.releaseAll()
        stopVDDesktopIfAvailable()
        Foveator.vdFoveationActive = !native.isConnected
        vdEncoder?.updateNegotiatedCodec(hevc: vd.negotiatedHevc)
        vdEncoder?.requestRecovery()
        // A source change needs a fresh stereo keyframe, not a new GPU
        // connection. Closing the healthy socket also discards the frame ring.
        shared.requestKey()
    } else {
        Foveator.vdFoveationActive = false
        startVDDesktopIfAvailable()
        if #available(macOS 13.0, *), let ds = vdDesktopStreamer as? VDDesktopStreamer {
            ds.requestIDR()
        }
    }
}
vd.onDesktopPrefs = { fps, mbps, _ in
    if #available(macOS 13.0, *), let ds = vdDesktopStreamer as? VDDesktopStreamer {
        ds.updatePrefs(fps: fps, bitrateMbps: mbps, hevc: vd.negotiatedHevc)
    }
}
vd.onSwitchMonitor = {
    if #available(macOS 13.0, *), let ds = vdDesktopStreamer as? VDDesktopStreamer {
        ds.switchMonitor()
    }
}
vd.onAddMonitor = {
    if #available(macOS 13.0, *), let ds = vdDesktopStreamer as? VDDesktopStreamer {
        ds.addMonitor()
    }
}
vd.onRemoveMonitor = {
    if #available(macOS 13.0, *), let ds = vdDesktopStreamer as? VDDesktopStreamer {
        ds.removeMonitor()
    }
}
vd.onShowDesktop = {
    vdStateLock.lock()
    vdUserPinnedDesktop = true
    vdStateLock.unlock()
}
vd.onLaunchSteamVR = {
    vdStateLock.lock()
    vdUserPinnedDesktop = false
    vdStateLock.unlock()
}
vd.onExitSteamVR = {
    vdStateLock.lock()
    vdUserPinnedDesktop = false
    vdStateLock.unlock()
    if shared.gameActive || game.hasConnectedClients {
        toHost(["qvb": "obelisk_quit"])
    }
}
vd.onLaunchGame = { appId in
    vdStateLock.lock()
    vdUserPinnedDesktop = false
    vdActiveGameAppId = appId
    vdStateLock.unlock()
    toHost(["qvb": "obelisk_launch", "id": "steam:\(appId)"])
}
vd.onExitGame = { _ in
    vdStateLock.lock()
    vdUserPinnedDesktop = false
    vdStateLock.unlock()
    toHost(["qvb": "obelisk_quit"])
}
game.onClientChange = { active in
    vdStateLock.lock()
    vdWasGameRunning = active
    if !active { vdResumeStarted = nil }
    let pinned = vdUserPinnedDesktop
    let activeApp = vdActiveGameAppId
    if !active { vdUserPinnedDesktop = false; vdActiveGameAppId = 0 }
    vdStateLock.unlock()
    if vd.isConnected {
        vd.sendGamesList(loadVDGamesList(running: active, activeAppId: activeApp))
        if active && vd.isDesktopMode && !pinned {
            vd.sendSetSource("vr")
        } else if !active && vd.isVRMode {
            vd.sendSetSource("desktop")
        }
    }
}
native.onUdpAck = { tok, reqRec in
    if tok != 0 { encoder.acknowledgeLtr(tok) }
    if reqRec { encoder.requestRecovery(preferLtr: true) }
}
encoder.onVideoSizeChange = { vw, vh, sgsr in
    native.sendVideoConfig(vw: vw, vh: vh, sgsr: sgsr)
}
BitrateController.shared.onTargetChange = { bps in
    encoder.setLiveBitrate(bps)
    vdEncoder?.setLiveBitrate(bps / 2)
    print("[abr] Live bitrate target -> \(bps / 1_000_000) Mbps")
}
HeadCam.shared.send = { var d = Data([3]); d.append(Data($0.utf8)); native.send(d) }
renderer.lobby?.isNative = { native.isConnected }
renderer.lobby?.sendNative = { native.send($0) }
QuestProTongueTracker.shared.startIfAvailable()
game.sendNative = { native.send($0) }
game.sendHaptic = { vd.sendHaptic($0) }
native.onConnect = { renderQueue.async { renderer.lobby?.mode2D = false; renderer.lobby?.uiInHeadset = false; renderer.lobby?.stopWindows() }; renderer.lobby?.requestResend() }
renderer.lobby?.queue = renderQueue
VRRecorder.shared.isGameActive = { shared.gameActive }
VRRecorder.shared.onRequestResend = { renderQueue.async { renderer.lobby?.requestResend() } }
OverlayConfig.shared.onRequestResend = { renderQueue.async { renderer.lobby?.requestResend() } }
if #available(macOS 14.2, *), let a = audioTap as? AudioTap {
    a.gameActive = { shared.gameActive }
    a.questConnected = { native.isConnected || alvr.isConnected || vd.isConnected }
    a.deskActive = { native.isConnected && (renderer.lobby?.mode2D == true || renderer.lobby?.uiInHeadset == true) }
    a.vdDesktopAudio = { vd.isConnected && vd.isDesktopMode && !native.isConnected }
}
native.onDisconnect = { renderQueue.async { renderer.lobby?.stopWindows(); renderer.lobby?.stopMonitor() } }
native.onDeskDrop = { p in
    // Se descartó un cuadro del escritorio o de una ventana: pedir uno completo de ese mismo video
    if p.first == 8, p.count >= 5 {
        let i = p.startIndex
        let id = UInt32(p[i + 1]) << 24 | UInt32(p[i + 2]) << 16 | UInt32(p[i + 3]) << 8 | UInt32(p[i + 4])
        renderQueue.async { renderer.lobby?.requestWinKey(id) }
    } else { renderer.lobby?.requestDeskKey() }
}
NeptuneShare.start()
native.start(handler: { handleQuestMessage($0) })
alvr.start(handler: { handleQuestMessage($0) })
vd.start(handler: { handleQuestMessage($0) })

// Micrófono del visor: el Quest graba solo mientras hay un juego abierto (y se le vuelve a avisar si se reconecta)
let micQueue = DispatchQueue(label: "mic.estado")
var micSent: Bool? = nil
native.onConnect = { [prev = native.onConnect] in AdaptiveRelease.shared.reset(); prev?(); micQueue.async { micSent = nil } }
atexit {
    stopVDDesktopIfAvailable()
    if #available(macOS 13.0, *), let ds = vdDesktopStreamer as? VDDesktopStreamer { ds.destroyAllVirtualMonitors() }
    vdDesktopInput.releaseAll()
    alvr.stop(); vd.stop(); VRRecorder.shared.stopSync(); MicOut.shared.restoreDefaultInput()
}
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let shutdownQueue = DispatchQueue(label: "vr.shutdown", qos: .userInitiated)
var shuttingDown = false
let handleShutdownSignal: @Sendable () -> Void = {
    guard !shuttingDown else { return }
    shuttingDown = true
    MicOut.shared.restoreDefaultInput()
    stopVDDesktopIfAvailable()
    if #available(macOS 13.0, *), let ds = vdDesktopStreamer as? VDDesktopStreamer { ds.destroyAllVirtualMonitors() }
    vdDesktopInput.releaseAll()
    alvr.stop()
    vd.stop()
    VRRecorder.shared.stopSync()
    _exit(0)
}
let termSignalSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: shutdownQueue)
let intSignalSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: shutdownQueue)
termSignalSource.setEventHandler(handler: handleShutdownSignal)
intSignalSource.setEventHandler(handler: handleShutdownSignal)
termSignalSource.resume()
intSignalSource.resume()
let micTimer = DispatchSource.makeTimerSource(queue: micQueue)
micTimer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
micTimer.setEventHandler {
    VRRecorder.shared.pollConfigFile()
    VRRecorder.shared.onGameActive(shared.gameActive)
    VRRecorder.shared.tick()
    _ = HostFrameGen.shared?.pollConfig()
    if HostFrameGen.shared?.isEnabled == true && game.halfRate {
        game.halfRate = false
    }
    alvr.pollCommandFile()
    vd.pollCommandFile()
    Foveator.vdFoveationActive = vd.isConnected && vd.isVRMode && !native.isConnected
    let gameNow = shared.gameActive || game.hasConnectedClients
    vdStateLock.lock()
    var recoverVD = false
    if let start = vdResumeStarted {
        let completed = game.lastCompletedFrame
        let now = DispatchTime.now().uptimeNanoseconds
        if completed > start {
            vdResumeStarted = nil
        } else if now - start >= 2_000_000_000 {
            vdResumeStarted = nil
            recoverVD = true
        }
    }
    let prevGame = vdWasGameRunning
    if gameNow != prevGame {
        vdWasGameRunning = gameNow
        if !gameNow { vdUserPinnedDesktop = false; vdActiveGameAppId = 0 }
    }
    let pinnedNow = vdUserPinnedDesktop
    let activeAppNow = vdActiveGameAppId
    vdStateLock.unlock()
    if recoverVD && vd.isConnected && vd.isVRMode && game.hasConnectedClients &&
        !native.isConnected && !alvr.isConnected && !link.isConnected {
        print("[vd] No new game frame within 2s of resume. Requesting one image reconnect.")
        game.sendLine(Data("{\"resetimg\":1}".utf8))
        shared.requestKey()
        vdEncoder?.requestRecovery()
    }
    if gameNow != prevGame && vd.isConnected {
        vd.sendGamesList(loadVDGamesList(running: gameNow, activeAppId: activeAppNow))
        if gameNow && vd.isDesktopMode && !pinnedNow {
            vd.sendSetSource("vr")
        } else if !gameNow && vd.isVRMode {
            vd.sendSetSource("desktop")
        }
    }
    let in2D = renderer.lobby?.mode2D == true
    let anyHeadset = native.isConnected || alvr.isConnected || vd.isConnected
    let wantGameMic = MicOut.isEnabled && anyHeadset && shared.gameActive && !in2D
    let wantAnyMic = (MicOut.isEnabled || VRRecorder.shared.wantsMicAudio) && anyHeadset && shared.gameActive && !in2D
    MicOut.shared.setSessionActive(wantGameMic)
    if wantGameMic { MicOut.shared.heartbeat() }
    if micSent != wantAnyMic, native.isConnected {
        var d = Data([3]); d.append(Data("{\"type\":\"mic\",\"on\":\(wantAnyMic)}".utf8)); native.send(d)
        micSent = wantAnyMic
        print(wantAnyMic ? "[mic] Pidiendo el micrófono del visor (hay un juego abierto)" : "[mic] Micrófono del visor apagado")
    }
    if !native.isConnected { micSent = nil }
}
micTimer.resume()

// SteamVR abierto solo (abrir_steamvr.sh: sin el vigía de un juego, .vigia_steamvr) y sin el Quest conectado: a los
// 5 minutos se cierra, para que no siga dibujando a 90 cuadros por segundo para nadie. VRMIN_STEAMVR_IDLE: los segundos
let steamVRIdleLimit = Double(env["VRMIN_STEAMVR_IDLE"] ?? "") ?? 300
var steamVRIdleSince: Date?
let steamVRIdleTimer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "steamvr.solo", qos: .utility))
steamVRIdleTimer.schedule(deadline: .now() + 15, repeating: 15)
steamVRIdleTimer.setEventHandler {
    let data = env["QVB_DATA"] ?? ""
    if native.isConnected || alvr.isConnected || vd.isConnected || data.isEmpty { steamVRIdleSince = nil; return }
    let hasWatchdog = FileManager.default.fileExists(atPath: data + "/prefijo/drive_c/questvrbridge/.vigia_steamvr")
    if hasWatchdog { steamVRIdleSince = nil; return }
    let open = processRunningMatching("vrserver.exe", caseInsensitive: true)
    if !open { steamVRIdleSince = nil; return }
    if steamVRIdleSince == nil {
        steamVRIdleSince = Date()
        print("[steamvr] SteamVR abierto sin el Quest: se cierra en \(Int(steamVRIdleLimit / 60)) minutos si no se conecta")
    }
    if let s = steamVRIdleSince, Date().timeIntervalSince(s) >= steamVRIdleLimit {
        steamVRIdleSince = nil
        print("[steamvr] Sin el Quest conectado: cerrando SteamVR")
        let c = Process()
        c.executableURL = URL(fileURLWithPath: "/bin/bash")
        c.arguments = [URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("abrir_steamvr.sh").path, "--cerrar"]
        if (try? c.run()) != nil { c.waitUntilExit() }
    }
}
steamVRIdleTimer.resume()

let t0 = DispatchTime.now().uptimeNanoseconds
let timer = DispatchSource.makeTimerSource(flags: .strict, queue: renderQueue)
timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / FPS), leeway: .microseconds(500))
timer.setEventHandler {
    guard link.isConnected || native.isConnected || alvr.isConnected || vd.isConnected else { return }
    if vd.isConnected && !native.isConnected && !alvr.isConnected && !link.isConnected {
        if vd.isDesktopMode { return }
        // Do not let a brief frame gap replace a connected game with the VRmin room.
        if game.hasConnectedClients && game.lastCompletedFrame != 0 { renderer.lobby?.setHidden(); return }
    }
    // Ventana 2D del Quest: no hay visor que dibujar, solo la lista y el escritorio
    if native.isConnected, let l = renderer.lobby, l.mode2D || l.uiInHeadset {
        l.tick2D(gameActive: shared.gameActive)
        // Ventana 2D, o sala VR (la habitación la dibuja el Quest): no hace falta dibujar ni mandar video de la sala
        if l.mode2D || l.uiInHeadset { if shared.gameActive { l.setHidden() }; return }
    }
    if shared.gameActive { renderer.lobby?.setHidden(); return }
    guard let p = shared.pose, p.eyes.count >= 2 else { return }
    let t = Float(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9)
    renderer.render(pose: p, t: t)
}
timer.resume()

// VRmin es de tiempo real: que macOS no agrupe sus temporizadores ni lo trate como trabajo de fondo
let tiempoReal = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled],
                                                       reason: "Obelisk VR: live VR headset stream")
if env["OBELISK_VR_HOST"] != "1" || env["RENDER_PORT"] != nil {
    Thread.detachNewThread {
        Thread.current.qualityOfService = .userInteractive
        var warned = false
        while true {
            if link.open(port: SERVER_PORT) {
                print("Renderizador conectado al servidor. Esperando poses del Quest…")
                warned = false
                shared.requestKey()
                link.readLines { line in handleQuestMessage(line, fromWeb: true) }
                print("Se cortó la conexión con el servidor; reintentando…")
            } else if !warned {
                print("Esperando a que arranque server.py…")
                warned = true
            }
            sleep(1)
        }
    }
} else {
    // Exit automatically if the parent Obelisk process crashes or is force-quit,
    // so an orphaned renderer never lingers on TCP 9100 / 9002 after a relaunch.
    let parentPid = getppid()
    if parentPid > 1 {
        let parentWatch = DispatchSource.makeProcessSource(
            identifier: parentPid,
            eventMask: .exit,
            queue: DispatchQueue.global(qos: .utility)
        )
        parentWatch.setEventHandler {
            print("[obelisk] Parent Obelisk process exited; stopping VR renderer")
            fflush(stdout)
            _exit(0)
        }
        parentWatch.resume()
        _ = Unmanaged.passRetained(parentWatch as AnyObject)
    }
    print("[obelisk] VR renderer ready (native Quest TCP 9100 · game bridge TCP \(GAME_PORT))")
}

// Hilo principal: una app sin ícono en el Dock (para poder mostrar la ventana del Modo Centinela)
Vigia.shared.onExit = { shared.requestKey() }
Vigia.shared.listGames = { (renderer.lobby?.gameList() ?? []).filter { $0.vr } }   // (el Modo Centinela es solo para VR)
Vigia.shared.launchGame = { renderer.lobby?.handle2D($0) }
let nsApp = NSApplication.shared
nsApp.setActivationPolicy(.accessory)
nsApp.run()
