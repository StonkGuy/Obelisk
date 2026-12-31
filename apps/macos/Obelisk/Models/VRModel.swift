import AppKit
import CryptoKit
import Darwin
import Foundation
import Observation
import os

/// Per-eye streaming resolution (supports both square and headset-native panel aspect ratios).
struct VREyeResolution: Hashable, Identifiable, Sendable {
    let width: Int
    let height: Int

    var id: String { "\(width)x\(height)" }
    var label: String { "\(width) × \(height)" }
}

/// Quality preset for VR video streaming to a Meta Quest headset.
enum VRQualityPreset: String, CaseIterable, Identifiable, Sendable {
    case native, low, medium, high, ultra, custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .native: "Native (Headset)"
        case .low: L10n.string("ui.vr.preset.low")
        case .medium: L10n.string("ui.vr.preset.medium")
        case .high: L10n.string("ui.vr.preset.high")
        case .ultra: L10n.string("ui.vr.preset.ultra")
        case .custom: L10n.string("ui.vr.preset.custom")
        }
    }

    func parameters(native: VREyeResolution) -> (eye: Int, eyeH: Int, fps: Int, mbps: Int, foveation: VRFoveation)? {
        switch self {
        case .native: (native.width, native.height, 90, 150, .off)
        case .low: (1024, 1024, 72, 60, .off)
        case .medium: (1440, 1440, 90, 100, .off)
        case .high: (1832, 1920, 90, 150, .off)
        case .ultra: (2048, 2048, 90, 200, .off)
        case .custom: nil
        }
    }
}

enum VRCodec: String, CaseIterable, Identifiable, Sendable {
    case hevc, h264

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hevc: L10n.string("ui.vr.codec.hevc")
        case .h264: L10n.string("ui.vr.codec.h264")
        }
    }

    /// Maximum streaming bitrate supported reliably by Quest hardware decoders.
    /// HEVC tops out at ~200 Mbps on Quest XR2/XR2+, while H.264 decodes up to 500 Mbps cleanly.
    var maxBitrateMbps: Int {
        switch self {
        case .hevc: 200
        case .h264: 500
        }
    }
}

enum VRAudioRouting: String, CaseIterable, Identifiable, Sendable {
    case quest, mac, both

    var id: String { rawValue }

    var title: String {
        switch self {
        case .quest: L10n.string("ui.vr.audio.quest")
        case .mac: L10n.string("ui.vr.audio.mac")
        case .both: L10n.string("ui.vr.audio.both")
        }
    }
}

enum VRFoveation: String, CaseIterable, Identifiable, Sendable {
    case off, light, medium, strong

    /// Balanced foveation profile (level 2, activates fp16 sbs_bin_fov_nv12).
    static let balanced: VRFoveation = .medium

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: L10n.string("ui.vr.foveation.off")
        case .light: L10n.string("ui.vr.foveation.light")
        case .medium: L10n.string("ui.vr.foveation.medium")
        case .strong: L10n.string("ui.vr.foveation.strong")
        }
    }

    var level: Int {
        switch self {
        case .off: 0
        case .light: 1
        case .medium: 2
        case .strong: 3
        }
    }

    func envValue(centerSuffix: String?) -> String {
        guard level > 0 else { return "0" }
        let suffix = (centerSuffix?.isEmpty == false) ? centerSuffix! : "1,0.5,0.5,0.5"
        return "\(level),\(suffix)"
    }

    static func centerSuffix(from envValue: String) -> String? {
        let parts = envValue.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 5 else { return nil }
        let suffix = parts.dropFirst().prefix(4).joined(separator: ",")
        // Ignore placeholder centered values so we never overwrite a real headset lens center.
        guard suffix != "1,0.5,0.5,0.5" && suffix != "1,0.5000,0.5000,0.5000" else { return nil }
        return suffix
    }

    static func from(envValue: String) -> VRFoveation {
        let level = envValue.split(separator: ",").first.flatMap { Int($0) } ?? 0
        switch level {
        case 1: return .light
        case 2: return .medium
        case 3...: return .strong
        default: return .off
        }
    }
}

enum VRFrameGenMode: Int, CaseIterable, Identifiable, Sendable {
    case off = 0
    case autoFill = 1
    case spaceWarp = 2
    case macOpticalFlow = 3

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .off: L10n.string("ui.vr.framegen.off")
        case .autoFill: L10n.string("ui.vr.framegen.auto_fill")
        case .spaceWarp: L10n.string("ui.vr.framegen.spacewarp")
        case .macOpticalFlow: L10n.string("ui.vr.framegen.mac_optical_flow")
        }
    }

    var detail: String {
        switch self {
        case .off: L10n.string("ui.vr.framegen.off_detail")
        case .autoFill: L10n.string("ui.vr.framegen.auto_fill_detail")
        case .spaceWarp: L10n.string("ui.vr.framegen.spacewarp_detail")
        case .macOpticalFlow: L10n.string("ui.vr.framegen.mac_optical_flow_detail")
        }
    }
}

enum VRSpaceDragMode: Int, CaseIterable, Identifiable, Sendable {
    case off = 0
    case leftGripX = 3
    case rightGripA = 4
    case leftStick = 1
    case rightStick = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .off: "Off"
        case .leftGripX: "Left Grip + X"
        case .rightGripA: "Right Grip + A"
        case .leftStick: "Left Stick"
        case .rightStick: "Right Stick"
        }
    }

    var instructions: String {
        switch self {
        case .off:
            "Choose a grip and button to move your playspace without pressing a thumbstick, or use a stick click."
        case .leftGripX:
            "Hold left Grip, then hold X and move your hand. Keep Grip held and double-tap X to reset."
        case .rightGripA:
            "Hold right Grip, then hold A and move your hand. Keep Grip held and double-tap A to reset."
        case .leftStick, .rightStick:
            "Hold the selected thumbstick down and move your hand. Double-click the stick to reset."
        }
    }
}

enum VRVideoTransport: String, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case udp = "udp"
    case tcp = "tcp"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: "Automatic (UDP + FEC)"
        case .udp: "UDP + FEC + LTR"
        case .tcp: "TCP (Legacy)"
        }
    }
}

enum VRRecordingResolution: String, CaseIterable, Identifiable, Sendable {
    case p720 = "720p"
    case p1080 = "1080p"
    case p1440 = "1440p"
    case native = "native"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .p720: "720p"
        case .p1080: "1080p"
        case .p1440: "1440p"
        case .native: "Native"
        }
    }
}

enum VRRecordingFPS: Int, CaseIterable, Identifiable, Sendable {
    case fps30 = 30
    case fps60 = 60
    case native = 0

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .fps30: "30 fps"
        case .fps60: "60 fps"
        case .native: "Native (Game Hz)"
        }
    }
}

enum VRRecordingView: String, CaseIterable, Identifiable, Sendable {
    case left = "left"
    case right = "right"
    case leftFull = "leftFull"
    case sbs = "sbs"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .left: "Left Eye (16:9)"
        case .right: "Right Eye (16:9)"
        case .leftFull: "Left Eye (Full)"
        case .sbs: "Side-by-Side 3D"
        }
    }
}

struct VRRecordingStatusUpdate: Sendable {
    let active: Bool
    let elapsed: Int
    let res: String?
    let fps: Int?
    let mbps: Int?
    let view: String?
    let codec: String?
    let audio: Bool?
    let mic: Bool?
    let hud: Bool?
    let lastFile: String?
    let error: String?
    let rev: Int
}

enum VROverlayWatchHand: Int, CaseIterable, Identifiable, Sendable {
    case left = 0
    case right = 1

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .left: "Left Wrist"
        case .right: "Right Wrist"
        }
    }
}

enum VROverlayShortcut: String, CaseIterable, Identifiable, Sendable {
    case doubleTapY = "y2x"
    case doubleTapX = "x2x"
    case doubleTapMenu = "menu2x"
    case watchOnly = "watchOnly"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .doubleTapMenu: "Double-Tap Left Menu"
        case .doubleTapY: "Double-Tap Y"
        case .doubleTapX: "Double-Tap X"
        case .watchOnly: "No Button Shortcut"
        }
    }

    func instructions(watchEnabled: Bool) -> String {
        switch self {
        case .doubleTapY: "Double-tap Y to show or hide unpinned windows and the Layout Toolbar."
        case .doubleTapX: "Double-tap X to show or hide unpinned windows and the Layout Toolbar."
        case .doubleTapMenu: "Double-tap Left Menu to show or hide unpinned windows and the Layout Toolbar."
        case .watchOnly:
            watchEnabled ? "Use the wristwatch or Obelisk VR Quick Settings to toggle Layout Mode."
                : "Hold Left Menu and toggle Layout Mode in Obelisk VR Quick Settings."
        }
    }
}

enum VROverlayCurvature: Int, CaseIterable, Identifiable, Sendable {
    case flat = 0
    case subtle = 1
    case curved = 2

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .flat: "Flat"
        case .subtle: "Subtle"
        case .curved: "Curved"
        }
    }
}

enum VROverlayDeskAudio: Int, CaseIterable, Identifiable, Sendable {
    case off = 0
    case quest = 1
    case both = 2

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .off: "Mac Only (Game Audio Only)"
        case .quest: "Mix into Quest"
        case .both: "Quest & Mac Speakers"
        }
    }
}

struct VROverlayConfigUpdate: Sendable {
    let enabled: Bool?
    let watchEnabled: Bool?
    let watchHand: Int?
    let shortcut: String?
    let opacity: Int?
    let curve: Int?
    let deskAudio: Int?
    let rev: Int
}

struct VRALVRDevice: Identifiable, Equatable, Sendable {
    let id: String         // ip address
    let name: String       // display name (e.g. "ALVR Apple Vision Pro")
    let hostname: String   // e.g. "1234.client.alvr"
    let ip: String
    let lastSeen: Date
}

struct VRALVRStatusEvent: Sendable {
    let event: String
    let hostname: String?
    let displayName: String?
    let ip: String?
    let pct: Int?
    let plugged: Bool?
    let message: String?
}

struct VRVDStatusEvent: Sendable {
    let event: String
    let displayName: String?
    let ip: String?
    let codec: String?
    let source: String?
    let permission: String?
    let encrypted: Bool?
    let pairing: Bool?
    let message: String?
    let sent: Int?
    let dropped: Int?
    let mbps: Double?
    let sendMsAvg: Double?
    let trackingHz: Double?
    let audioPkts: Int?
    let audioDrops: Int?
    let streams: Int?
}

/// Discovers Apple Vision Pro (and other ALVR clients) advertising `_alvr._tcp.` via macOS Bonjour.
private final class ALVRBonjourBrowser: NSObject, NetServiceBrowserDelegate, NetServiceDelegate, @unchecked Sendable {
    private let browser = NetServiceBrowser()
    private var resolving: [NetService] = []
    private let onFound: @Sendable (String, String, String) -> Void

    init(onFound: @escaping @Sendable (String, String, String) -> Void) {
        self.onFound = onFound
        super.init()
        browser.delegate = self
    }

    func start() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.browser.stop()
            self.browser.searchForServices(ofType: "_alvr._tcp.", inDomain: "local.")
        }
    }

    func stop() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.browser.stop()
            self.resolving.forEach { $0.stop() }
            self.resolving.removeAll()
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        service.delegate = self
        resolving.append(service)
        service.resolve(withTimeout: 5.0)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        defer { resolving.removeAll { $0 === sender } }
        guard let addrs = sender.addresses else { return }
        var ipv4: String?
        for data in addrs {
            let ip: String? = data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress, raw.count >= MemoryLayout<sockaddr>.size else { return nil }
                let sa = base.assumingMemoryBound(to: sockaddr.self).pointee
                guard sa.sa_family == sa_family_t(AF_INET), raw.count >= MemoryLayout<sockaddr_in>.size else { return nil }
                var sin = base.assumingMemoryBound(to: sockaddr_in.self).pointee
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
                return String(cString: buf)
            }
            if let ip, !ip.hasPrefix("127.") {
                ipv4 = ip
                break
            }
        }
        guard let ip = ipv4 else { return }
        var deviceId = sender.hostName ?? "\(sender.name).alvr"
        if let txt = sender.txtRecordData() {
            let dict = NetService.dictionary(fromTXTRecord: txt)
            if let d = dict["device_id"], let s = String(data: d, encoding: .utf8), !s.isEmpty {
                deviceId = s
            }
        }
        onFound(sender.name, deviceId, ip)
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        resolving.removeAll { $0 === sender }
    }
}

struct VRLinkTelemetry: Equatable, Sendable {
    var transport: String = ""
    var abrMbps: Int = 0
    var fecPct: Int = 0
    var ltrRef: Int = 0
    var idrRec: Int = 0
    var paceMs: Double = 0
    var usb: Bool = false
    var updatedAt: Date = .distantPast

    var isLive: Bool {
        !transport.isEmpty && Date().timeIntervalSince(updatedAt) < 5.0
    }
}

/// An installed Windows game discovered across Obelisk's storefronts for VR play.
struct VRGameItem: Identifiable, Sendable {
    let id: String
    let title: String
    let storefront: LibrarySection
    let directory: String
    let detection: VrGameDetection

    var folderName: String {
        URL(fileURLWithPath: directory).lastPathComponent
    }
}

/// Latest VRmin Quest companion APK release fetched from GitHub.
struct VRminReleaseInfo: Sendable, Equatable {
    let tagName: String
    let versionName: String
    let title: String
    let releaseNotes: String
    let htmlURL: URL
    let apkName: String
    let apkURL: URL
    let apkSizeBytes: Int64
    let publishedAt: Date?
}

/// How Obelisk is communicating with a Meta Quest headset for VRmin version checks and updates.
enum VRminTransport: Sendable, Equatable {
    /// Connected via USB cable (`adb` serial transport).
    case usb
    /// Connected via Wireless ADB (`adb` TCP/IP or TLS transport).
    case wifiADB
    /// Connected directly to Obelisk VR over Wi-Fi (VRmin in-app self-updater, no `adb` required).
    case wifiApp

    var isWiFi: Bool { self != .usb }
    var usesADB: Bool { self == .usb || self == .wifiADB }
}

/// Detected Meta Quest headset (via USB ADB, Wireless ADB, or live VRmin Wi-Fi link).
struct VRminHeadsetDevice: Sendable, Equatable {
    let serial: String
    let modelName: String
    let transport: VRminTransport
    let installedVersionCode: Int?
    let installedVersionName: String?

    var isInstalled: Bool {
        installedVersionName != nil || installedVersionCode != nil
    }
}

/// Progress state for checking or updating the VRmin Quest APK over USB or Wi-Fi.
enum VRminUpdatePhase: Sendable, Equatable {
    case idle
    case checking
    case downloading(progress: Double)
    case installing
    case awaitingHeadsetConfirm(version: String, note: String?)
    case succeeded(version: String)
    case failed(message: String)
}

enum VRTongueAddonPhase: Equatable, Sendable {
    case idle
    case downloading(progress: Double)
    case installing
    case failed(message: String)
}

/// Live stereo tongue model telemetry streamed from ObeliskVRRenderer (~20 Hz)
/// while Quest Pro Camera Service is connected.
struct VRTongueTelemetry: Equatable, Sendable {
    var vis: Double = 0
    var native: Double = 0
    var ext: Double = 0
    var rawH: Double = 0
    var rawV: Double = 0
    var calX: Double = 0
    var calY: Double = 0
    var visible: Bool = false
    var updatedAt: Date = .distantPast
}

/// Per-wearer stereo IR visual ridge model fitted by ObeliskVRRenderer during the 6-step wizard.
struct VRTongueVisualModel: Codable, Equatable, Sendable {
    var neutral: [Double]
    var wX: [Double]
    var bX: Double
    var wY: [Double]
    var bY: Double
    var wVis: [Double]?
    var bVis: Double?
    var scaleNegX: Double
    var scalePosX: Double
    var scaleNegY: Double
    var scalePosY: Double
    var sepX: Double?
    var sepY: Double?
}

/// Per-wearer calibration persisted to `VR/tongue-cal.json` and hot-reloaded by ObeliskVRRenderer every 0.5 s.
struct VRTongueCalibration: Codable, Equatable, Sendable {
    var version: Int = 3
    var centerH: Double = 0
    var centerV: Double = 0
    var leftH: Double = -1
    var leftV: Double = 0
    var rightH: Double = 1
    var rightV: Double = 0
    var upH: Double = 0
    var upV: Double = 1
    var downH: Double = 0
    var downV: Double = -1
    var visFloor: Double = 0
    var extFloor: Double = 0
    var invertX: Bool = false
    var invertY: Bool = false
    var deadzone: Double = 0.08
    var visual: VRTongueVisualModel? = nil
}

/// Background UDP sockets that keep Obelisk FX discoverable to the VRmin Quest APK
/// over Wi-Fi (UDP 9101) and USB-C (IPv6 UDP 9103), and receive local control
/// commands from ObeliskVRRenderer on UDP 9102.
private final class VRNetworkBridge: @unchecked Sendable {
    struct Handlers: Sendable {
        let onWakeRequest: @Sendable () -> Void
        let onSettingsUpdate: @Sendable (Int?, Int?, Int?, Int?, String?, String?, String?) -> Void
        let onPrefUpdate: @Sendable (Bool?, Int?, Bool?, Bool?, Double?, Int?) -> Void
        let onTuningPrefUpdate: @Sendable (String?, Bool?, Bool?, Bool?) -> Void
        let onLinkTelemetry: @Sendable (VRLinkTelemetry) -> Void
        let onGameConfigUpdate: @Sendable (Int?) -> Void
        let onPlayGameWithQuality: @Sendable (String?, Int, Int?, Int, Int, String) -> Void
        let onLaunchGame: @Sendable (String) -> Void
        let onQuitGame: @Sendable () -> Void
        let onQuestPeer: @Sendable (String, String, Bool) -> Void
        let onQuestHello: @Sendable (String, Int, String) -> Void
        let onQuestUpdateStatus: @Sendable (String, Int, String, String) -> Void
        let onTongueSample: @Sendable (VRTongueTelemetry) -> Void
        let onTongueCalDone: @Sendable (Bool, Double, Double, String?) -> Void
        let onRecordingUpdate: @Sendable (VRRecordingStatusUpdate) -> Void
        let onOverlayUpdate: @Sendable (VROverlayConfigUpdate) -> Void
        let onALVRUpdate: @Sendable (VRALVRStatusEvent) -> Void
        let onVDUpdate: @Sendable (VRVDStatusEvent) -> Void
    }

    private let runningState = OSAllocatedUnfairLock(initialState: false)
    private let stoppedState = OSAllocatedUnfairLock(initialState: false)
    private let macName: String
    private let handlers: Handlers

    init(macName: String, handlers: Handlers) {
        self.macName = macName
        self.handlers = handlers
    }

    func setServerRunning(_ running: Bool) {
        runningState.withLock { $0 = running }
    }

    func stop() {
        stoppedState.withLock { $0 = true }
    }

    func start() {
        startWifiBeacon()
        startUsbProbeResponder()
        startControlListener()
    }

    private var isStopped: Bool { stoppedState.withLock { $0 } }
    private var isServerRunning: Bool { runningState.withLock { $0 } }

    private func startWifiBeacon() {
        let name = macName
        Thread.detachNewThread { [weak self] in
            let sock = socket(AF_INET, SOCK_DGRAM, 0)
            guard sock >= 0 else { return }
            defer { close(sock) }
            var one: Int32 = 1
            setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
            let msg = Array("{\"qvb\":1,\"port\":9100,\"idle\":true,\"name\":\"\(name)\"}".utf8)

            while let self, !self.isStopped {
                if !self.isServerRunning {
                    var targets: [in_addr_t] = [in_addr_t(0xffff_ffff)]
                    var ifap: UnsafeMutablePointer<ifaddrs>?
                    if getifaddrs(&ifap) == 0 {
                        var cursor = ifap
                        while let current = cursor {
                            let iface = current.pointee
                            if let addr = iface.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET),
                               (iface.ifa_flags & UInt32(IFF_BROADCAST)) != 0,
                               (iface.ifa_flags & UInt32(IFF_UP)) != 0,
                               (iface.ifa_flags & UInt32(IFF_LOOPBACK)) == 0,
                               let dst = iface.ifa_dstaddr {
                                dst.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                                    targets.append($0.pointee.sin_addr.s_addr)
                                }
                            }
                            cursor = iface.ifa_next
                        }
                        freeifaddrs(ifap)
                    }
                    var addr = sockaddr_in()
                    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                    addr.sin_family = sa_family_t(AF_INET)
                    addr.sin_port = UInt16(9101).bigEndian
                    for target in targets {
                        addr.sin_addr.s_addr = target
                        _ = withUnsafePointer(to: &addr) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                sendto(sock, msg, msg.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
                sleep(1)
            }
        }
    }

    private func startUsbProbeResponder() {
        let name = macName
        Thread.detachNewThread { [weak self] in
            let sock = socket(AF_INET6, SOCK_DGRAM, 0)
            guard sock >= 0 else { return }
            defer { close(sock) }
            var one: Int32 = 1
            setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = UInt16(9103).bigEndian
            addr.sin6_addr = in6addr_any
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard bound == 0 else { return }

            var buf = [UInt8](repeating: 0, count: 256)
            while let self, !self.isStopped {
                var from = sockaddr_in6()
                var fl = socklen_t(MemoryLayout<sockaddr_in6>.size)
                let n = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(sock, &buf, buf.count, 0, $0, &fl)
                    }
                }
                guard n > 0, String(decoding: buf.prefix(n), as: UTF8.self).contains("probe") else { continue }
                let idle = self.isServerRunning ? "false" : "true"
                let reply = Array("{\"qvb\":1,\"port\":9100,\"idle\":\(idle),\"usb\":true,\"name\":\"\(name)\"}".utf8)
                _ = withUnsafePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(sock, reply, reply.count, 0, $0, fl)
                    }
                }
            }
        }
    }

    private func startControlListener() {
        Thread.detachNewThread { [weak self] in
            let sock = socket(AF_INET6, SOCK_DGRAM, 0)
            guard sock >= 0 else { return }
            defer { close(sock) }
            var one: Int32 = 1
            var zero: Int32 = 0
            setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(sock, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &zero, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = UInt16(9102).bigEndian
            addr.sin6_addr = in6addr_any
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard bound == 0 else { return }

            var buf = [UInt8](repeating: 0, count: 1024)
            while let self, !self.isStopped {
                var from = sockaddr_in6()
                var fl = socklen_t(MemoryLayout<sockaddr_in6>.size)
                let n = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(sock, &buf, buf.count, 0, $0, &fl)
                    }
                }
                guard n > 0 else { continue }
                let text = String(decoding: buf.prefix(n), as: UTF8.self)
                let addrBytes = withUnsafeBytes(of: from.sin6_addr) { Array($0) }
                let isLocal = addrBytes == [UInt8](repeating: 0, count: 15) + [1]
                    || (addrBytes.prefix(10).allSatisfy { $0 == 0 } && addrBytes[10] == 0xff && addrBytes[11] == 0xff && addrBytes[12] == 127)

                if isLocal, let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                   let kind = obj["qvb"] as? String {
                    switch kind {
                    case "settings":
                        self.handlers.onSettingsUpdate(
                            obj["eye"] as? Int,
                            obj["eyeH"] as? Int,
                            obj["fps"] as? Int,
                            obj["mbps"] as? Int,
                            obj["codec"] as? String,
                            obj["audio"] as? String,
                            obj["fov"] as? String
                        )
                    case "pref":
                        self.handlers.onPrefUpdate(
                            obj["hud"] as? Bool,
                            obj["frameGen"] as? Int,
                            obj["cableOnly"] as? Bool,
                            obj["mic"] as? Bool,
                            (obj["height"] as? NSNumber)?.doubleValue,
                            obj["spaceDrag"] as? Int
                        )
                        if obj["transport"] != nil || obj["abr"] != nil || obj["displayLock"] != nil || obj["deskSharpen"] != nil {
                            self.handlers.onTuningPrefUpdate(
                                obj["transport"] as? String,
                                obj["abr"] as? Bool,
                                obj["displayLock"] as? Bool,
                                obj["deskSharpen"] as? Bool
                            )
                        }
                    case "link_telemetry":
                        let t = VRLinkTelemetry(
                            transport: (obj["transport"] as? String) ?? "",
                            abrMbps: (obj["abrMbps"] as? Int) ?? 0,
                            fecPct: (obj["fecPct"] as? Int) ?? 0,
                            ltrRef: (obj["ltrRef"] as? Int) ?? 0,
                            idrRec: (obj["idrRec"] as? Int) ?? 0,
                            paceMs: (obj["paceMs"] as? NSNumber)?.doubleValue ?? 0,
                            usb: (obj["usb"] as? Bool) ?? false,
                            updatedAt: Date()
                        )
                        self.handlers.onLinkTelemetry(t)
                    case "gamecfg":
                        self.handlers.onGameConfigUpdate(obj["scale"] as? Int)
                    case "playgame":
                        if let eye = obj["eye"] as? Int, let fps = obj["fps"] as? Int,
                           let mbps = obj["mbps"] as? Int, let fov = obj["fov"] as? String {
                            self.handlers.onPlayGameWithQuality(obj["id"] as? String, eye, obj["eyeH"] as? Int, fps, mbps, fov)
                        }
                    case "obelisk_launch":
                        if let id = obj["id"] as? String {
                            self.handlers.onLaunchGame(id)
                        }
                    case "obelisk_quit":
                        self.handlers.onQuitGame()
                    case "quest_peer":
                        if let ip = obj["ip"] as? String {
                            self.handlers.onQuestPeer(ip, (obj["device"] as? String) ?? "", (obj["usb"] as? Bool) ?? false)
                        }
                    case "quest_hello":
                        if let ver = obj["ver"] as? String, !ver.isEmpty {
                            self.handlers.onQuestHello(ver, (obj["code"] as? Int) ?? 0, (obj["model"] as? String) ?? "")
                        }
                    case "quest_update":
                        self.handlers.onQuestUpdateStatus(
                            (obj["state"] as? String) ?? "",
                            (obj["pct"] as? Int) ?? 0,
                            (obj["ver"] as? String) ?? "",
                            (obj["msg"] as? String) ?? ""
                        )
                    case "tongue_sample":
                        let sample = VRTongueTelemetry(
                            vis: (obj["vis"] as? NSNumber)?.doubleValue ?? 0,
                            native: (obj["native"] as? NSNumber)?.doubleValue ?? 0,
                            ext: (obj["ext"] as? NSNumber)?.doubleValue ?? 0,
                            rawH: (obj["rawH"] as? NSNumber)?.doubleValue ?? 0,
                            rawV: (obj["rawV"] as? NSNumber)?.doubleValue ?? 0,
                            calX: (obj["calX"] as? NSNumber)?.doubleValue ?? 0,
                            calY: (obj["calY"] as? NSNumber)?.doubleValue ?? 0,
                            visible: (obj["visible"] as? Bool) ?? false,
                            updatedAt: Date()
                        )
                        self.handlers.onTongueSample(sample)
                    case "tongue_cal_done":
                        let ok = (obj["ok"] as? Bool) ?? false
                        let sepX = (obj["sepX"] as? NSNumber)?.doubleValue ?? 0
                        let sepY = (obj["sepY"] as? NSNumber)?.doubleValue ?? 0
                        let msg = obj["msg"] as? String
                        self.handlers.onTongueCalDone(ok, sepX, sepY, msg)
                    case "rec":
                        let u = VRRecordingStatusUpdate(
                            active: (obj["active"] as? Bool) ?? false,
                            elapsed: (obj["elapsed"] as? Int) ?? 0,
                            res: obj["res"] as? String,
                            fps: obj["fps"] as? Int,
                            mbps: obj["mbps"] as? Int,
                            view: obj["view"] as? String,
                            codec: obj["codec"] as? String,
                            audio: obj["audio"] as? Bool,
                            mic: obj["mic"] as? Bool,
                            hud: obj["hud"] as? Bool,
                            lastFile: obj["lastFile"] as? String,
                            error: obj["error"] as? String,
                            rev: (obj["rev"] as? Int) ?? 0
                        )
                        self.handlers.onRecordingUpdate(u)
                    case "overlay":
                        let w = VROverlayConfigUpdate(
                            enabled: obj["enabled"] as? Bool,
                            watchEnabled: obj["watchEnabled"] as? Bool,
                            watchHand: obj["watchHand"] as? Int,
                            shortcut: obj["shortcut"] as? String,
                            opacity: obj["opacity"] as? Int,
                            curve: obj["curve"] as? Int,
                            deskAudio: obj["deskAudio"] as? Int,
                            rev: (obj["rev"] as? Int) ?? 0
                        )
                        self.handlers.onOverlayUpdate(w)
                    case "alvr":
                        let ev = VRALVRStatusEvent(
                            event: (obj["event"] as? String) ?? "",
                            hostname: obj["hostname"] as? String,
                            displayName: obj["displayName"] as? String,
                            ip: obj["ip"] as? String,
                            pct: obj["pct"] as? Int,
                            plugged: obj["plugged"] as? Bool,
                            message: obj["message"] as? String
                        )
                        self.handlers.onALVRUpdate(ev)
                    case "vd":
                        let ev = VRVDStatusEvent(
                            event: (obj["event"] as? String) ?? "",
                            displayName: obj["displayName"] as? String,
                            ip: obj["ip"] as? String,
                            codec: obj["codec"] as? String,
                            source: (obj["source"] as? String) ?? (obj["mode"] as? String),
                            permission: obj["permission"] as? String,
                            encrypted: obj["encrypted"] as? Bool,
                            pairing: obj["pairing"] as? Bool,
                            message: obj["message"] as? String,
                            sent: (obj["sent"] as? NSNumber)?.intValue,
                            dropped: (obj["dropped"] as? NSNumber)?.intValue,
                            mbps: (obj["mbps"] as? NSNumber)?.doubleValue,
                            sendMsAvg: (obj["sendMsAvg"] as? NSNumber)?.doubleValue,
                            trackingHz: (obj["trackingHz"] as? NSNumber)?.doubleValue,
                            audioPkts: (obj["audioPkts"] as? NSNumber)?.intValue,
                            audioDrops: (obj["audioDrops"] as? NSNumber)?.intValue,
                            streams: (obj["streams"] as? NSNumber)?.intValue
                        )
                        self.handlers.onVDUpdate(ev)
                    default:
                        break
                    }
                    continue
                }
                if text.contains("\"start\"") {
                    self.handlers.onWakeRequest()
                }
            }
        }
    }
}

/// Manages Obelisk's bundled Metal VR streaming renderer (adapted from VRmin by thevermin),
/// Quest headset pairing/discovery, streaming quality settings, and VR game scanning.
@MainActor
@Observable
final class VRModel {
    static let vrminRepository = URL(string: "https://github.com/thevermin/vrmin")!
    nonisolated static let vrminObeliskRepository = URL(string: "https://github.com/SpecialOperations/VRmin")!
    nonisolated static let vrminLatestReleaseAPI = URL(string: "https://api.github.com/repos/SpecialOperations/VRmin/releases/latest")!
    nonisolated static let expandedTongueModelsURL = URL(string: "https://github.com/SpecialOperations/voile-lkd/releases/download/qpro-tongue-models-v15/qpro-tongue-models-v15-arm64.tar.gz")!
    nonisolated static let expandedTongueModelsSHA256 = "a170835a85a17b1db2b1302a293e457156d5e228eb9173e54bd60b3fa64794a5"
    nonisolated static let expandedTongueModelsSizeBytes: Int64 = 14_455_790
    static let eyeResolutions: [VREyeResolution] = [
        VREyeResolution(width: 1024, height: 1024),
        VREyeResolution(width: 1280, height: 1280),
        VREyeResolution(width: 1440, height: 1440),
        VREyeResolution(width: 1440, height: 1584),
        VREyeResolution(width: 1440, height: 1600),
        VREyeResolution(width: 1536, height: 1536),
        VREyeResolution(width: 1800, height: 1920),
        VREyeResolution(width: 1832, height: 1920),
        VREyeResolution(width: 2048, height: 2048),
        VREyeResolution(width: 2064, height: 2208),
        VREyeResolution(width: 2304, height: 2304),
        VREyeResolution(width: 2560, height: 2560),
    ]
    static let eyeOptions = [1024, 1280, 1440, 1536, 1800, 1832, 2048, 2064, 2304, 2560]
    static let fpsOptions = [72, 80, 90, 120]

    /// Maps a Meta Quest headset model string or Android codename to its native per-eye display resolution.
    nonisolated static func nativeResolution(forModel raw: String) -> (resolution: VREyeResolution, label: String)? {
        let lower = raw.lowercased()
        if lower.contains("quest 3s") || lower.contains("quest_3s") || lower.contains("panther") {
            return (VREyeResolution(width: 1832, height: 1920), "Quest 3S Native")
        }
        if lower.contains("quest 3") || lower.contains("quest_3") || lower.contains("eureka") {
            return (VREyeResolution(width: 2064, height: 2208), "Quest 3 Native")
        }
        if lower.contains("quest pro") || lower.contains("quest_pro") || lower.contains("seacliff") {
            return (VREyeResolution(width: 1800, height: 1920), "Quest Pro Native")
        }
        if lower.contains("quest 2") || lower.contains("quest_2") || lower.contains("hollywood") {
            return (VREyeResolution(width: 1832, height: 1920), "Quest 2 Native")
        }
        if lower.contains("quest") || lower.contains("monterey") {
            return (VREyeResolution(width: 1440, height: 1600), "Quest Native")
        }
        return nil
    }
    static let playHeightOptions: [Double] = [0.0, 1.60, 1.70, 1.75, 1.80, 1.90]

    static func playHeightTitle(_ meters: Double) -> String {
        if meters <= 0.5 {
            return "Real (Headset Floor)"
        }
        return String(format: "Seated %.2f m", meters)
    }

    static func snapPlayHeight(_ meters: Double) -> Double {
        guard meters > 0.5 else { return 0.0 }
        let choices = playHeightOptions.filter { $0 > 0.5 }
        return choices.min { abs($0 - meters) < abs($1 - meters) } ?? 1.75
    }

    private(set) var isRunning = false
    private(set) var questConnected = false
    @ObservationIgnored private var questConnectedViaUsb = false
    @ObservationIgnored private var usbNcmWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var lastUsbNcmFixAt: Date = .distantPast
    private(set) var pairCode: String?
    private(set) var pairDevice = ""
    private(set) var statsLine = ""
    private(set) var audioOK = false
    private(set) var gameStreaming = false
    private(set) var faceTrackingActive = false
    private(set) var expandedTongueInstalled = false
    private(set) var expandedTongueDiskBytes: Int64 = 0
    private(set) var tongueAddonPhase: VRTongueAddonPhase = .idle
    private(set) var expandedTongueActive = false
    private(set) var tongueTelemetry = VRTongueTelemetry()
    private(set) var tongueCalibration: VRTongueCalibration?
    private(set) var tongueCalResultNonce: Int = 0
    private(set) var tongueCalLastOk: Bool = false
    private(set) var tongueCalLastMessage: String?
    private var tongueCalCmdRev: Int = 0
    var tongueWizardOpen = false {
        didSet {
            persistTongueCalActive(tongueWizardOpen)
            if tongueWizardOpen && !isRunning {
                startServer()
            }
        }
    }
    private(set) var lastError: String?
    private(set) var logs: [String] = []
    private(set) var runtimeInfo: VrRuntimeInfo
    private(set) var games: [VRGameItem] = []
    private(set) var isScanningGames = false
    private(set) var adbAvailable = false
    private(set) var adbQuestDevice: VRminHeadsetDevice?
    private(set) var usbQuestUnauthorized = false
    private(set) var isInstallingPlatformTools = false
    private(set) var platformToolsProgress: Double = 0
    private(set) var platformToolsError: String?
    private(set) var micDriverInstalled = false
    private(set) var isInstallingMicDriver = false
    private(set) var micDriverError: String?
    private(set) var liveWiFiQuestDevice: VRminHeadsetDevice?
    private(set) var detectedHeadsetModel: String = ""
    private(set) var latestVRminRelease: VRminReleaseInfo?
    private(set) var vrminUpdatePhase: VRminUpdatePhase = .idle
    private(set) var dismissedVRminTag: String = ""

    /// Automatically update VRmin on connected Quest headsets when not actively streaming a VR game.
    var autoUpdateVRmin: Bool {
        didSet {
            defaults.set(autoUpdateVRmin, forKey: Keys.autoUpdateVRmin)
            if autoUpdateVRmin {
                maybeTriggerAutoUpdateVRmin()
            }
        }
    }

    /// Optional rooted-headset silent Wi-Fi install via `su -c pm install` (default OFF).
    var rootedWiFiSilentInstall: Bool {
        didSet {
            defaults.set(rootedWiFiSilentInstall, forKey: Keys.rootedWiFiSilentInstall)
        }
    }

    /// Active Quest headset detected over USB ADB, Wireless ADB, or a live VRmin Wi-Fi link.
    var detectedQuestDevice: VRminHeadsetDevice? {
        adbQuestDevice ?? liveWiFiQuestDevice
    }

    /// True when the active headset can be updated right now (via USB ADB, Wireless ADB, or Wi-Fi self-update).
    var canUpdateDetectedQuest: Bool {
        guard let device = detectedQuestDevice else { return false }
        return device.transport.usesADB ? adbAvailable : questConnected
    }

    /// Detected Meta Quest headset's native per-eye display resolution (if known).
    var detectedHeadsetNative: (resolution: VREyeResolution, label: String)? {
        let model = detectedQuestDevice?.modelName ?? detectedHeadsetModel
        return Self.nativeResolution(forModel: model)
    }

    var effectiveNativeResolution: VREyeResolution {
        detectedHeadsetNative?.resolution ?? VREyeResolution(width: 1832, height: 1920)
    }

    /// Available per-eye resolutions in the picker, always including the current resolution if non-standard.
    var availableEyeResolutions: [VREyeResolution] {
        var list = Self.eyeResolutions
        let cur = eyeResolution
        if !list.contains(cur) {
            list.append(cur)
            list.sort { ($0.width, $0.height) < ($1.width, $1.height) }
        }
        return list
    }

    func eyeResolutionDisplayLabel(_ res: VREyeResolution) -> String {
        if let native = detectedHeadsetNative, native.resolution == res {
            return "\(res.label) (\(native.label))"
        }
        return res.label
    }

    var preset: VRQualityPreset {
        didSet {
            defaults.set(preset.rawValue, forKey: Keys.preset)
            if preset == .native {
                defaults.set(false, forKey: Keys.userChoseEyeResolution)
            } else if preset != .custom && !applyingPreset {
                defaults.set(true, forKey: Keys.userChoseEyeResolution)
            }
            if let p = preset.parameters(native: effectiveNativeResolution) {
                applyingPreset = true
                eye = p.eye
                eyeH = p.eyeH
                fps = p.fps
                mbps = p.mbps
                foveation = p.foveation
                applyingPreset = false
            }
        }
    }

    var eye: Int {
        didSet {
            defaults.set(eye, forKey: Keys.eye)
            if !applyingPreset {
                defaults.set(true, forKey: Keys.userChoseEyeResolution)
                preset = .custom
            }
        }
    }

    var eyeH: Int {
        didSet {
            defaults.set(eyeH, forKey: Keys.eyeH)
            if !applyingPreset {
                defaults.set(true, forKey: Keys.userChoseEyeResolution)
                preset = .custom
            }
        }
    }

    var eyeResolution: VREyeResolution {
        get { VREyeResolution(width: eye, height: eyeH) }
        set {
            let matchesNative = newValue == detectedHeadsetNative?.resolution
            applyingPreset = true
            eye = newValue.width
            eyeH = newValue.height
            applyingPreset = false
            defaults.set(!matchesNative, forKey: Keys.userChoseEyeResolution)
            let matched = VRQualityPreset.allCases.first { p in
                guard let params = p.parameters(native: effectiveNativeResolution) else { return false }
                return params.eye == eye && params.eyeH == eyeH && params.fps == fps
                    && params.mbps == mbps && params.foveation == foveation
            } ?? .custom
            applyingPreset = true
            preset = matched
            applyingPreset = false
        }
    }

    var fps: Int {
        didSet {
            defaults.set(fps, forKey: Keys.fps)
            if !applyingPreset { preset = .custom }
        }
    }

    var maxBitrateMbps: Int { codec.maxBitrateMbps }

    var mbps: Int {
        didSet {
            let clamped = min(codec.maxBitrateMbps, max(20, mbps))
            if clamped != mbps { mbps = clamped; return }
            defaults.set(clamped, forKey: Keys.mbps)
            if !applyingPreset { preset = .custom }
        }
    }

    var codec: VRCodec {
        didSet {
            defaults.set(codec.rawValue, forKey: Keys.codec)
            if mbps > codec.maxBitrateMbps {
                mbps = codec.maxBitrateMbps
            }
        }
    }

    var foveation: VRFoveation {
        didSet {
            defaults.set(foveation.rawValue, forKey: Keys.foveation)
            if !applyingPreset { preset = .custom }
        }
    }

    /// Global VR render scale percentage (50...100). Games render at `eye * renderScale / 100`
    /// and ObeliskVRRenderer upscales back to `eye` using MetalFX Spatial.
    var renderScale: Int {
        didSet {
            let clamped = min(100, max(50, renderScale))
            if clamped != renderScale { renderScale = clamped; return }
            defaults.set(clamped, forKey: Keys.renderScale)
            persistGlobalRenderScale(clamped)
        }
    }

    /// Effective per-eye width & height the game renders before MetalFX Spatial upscaling.
    var scaledEyeWidth: Int {
        max(256, Int((Double(eye) * Double(renderScale) / 100.0 / 8.0).rounded()) * 8)
    }

    var scaledEyeHeight: Int {
        max(256, Int((Double(eyeH) * Double(renderScale) / 100.0 / 8.0).rounded()) * 8)
    }

    var scaledEyeResolution: Int { scaledEyeWidth }

    var audioRouting: VRAudioRouting {
        didSet { defaults.set(audioRouting.rawValue, forKey: Keys.audioRouting) }
    }

    var cableOnly: Bool {
        didSet {
            defaults.set(cableOnly, forKey: Keys.cableOnly)
            persistCableOnlyToggle(cableOnly, bumpRev: !syncingFromQuest)
        }
    }

    var showHeadsetHud: Bool {
        didSet {
            defaults.set(showHeadsetHud, forKey: Keys.showHeadsetHud)
            persistHeadsetHudToggle(showHeadsetHud, bumpRev: !syncingFromQuest)
        }
    }

    /// Suppress the 2D macOS mirror window (`wsd --headless`) when launching Linux-engine VR games
    /// (such as VRChat) so macOS spends zero GPU/WindowServer time compositing a flat window.
    var hideDesktopWindowInVR: Bool {
        didSet {
            defaults.set(hideDesktopWindowInVR, forKey: Keys.hideDesktopWindowInVR)
            persistHideDesktopWindowToggle(hideDesktopWindowInVR)
        }
    }

    /// Enables `DXMT_MSAA_DISCARD_AFTER_RESOLVE` on `dxmt-native` in VR mode so Apple Silicon GPUs
    /// skip storing resolved MSAA color and depth buffers back to RAM.
    var dxmtMsaaDiscardInVR: Bool {
        didSet {
            defaults.set(dxmtMsaaDiscardInVR, forKey: Keys.dxmtMsaaDiscardInVR)
            persistDxmtMsaaDiscardToggle(dxmtMsaaDiscardInVR)
        }
    }

    var faceTrackingOSC: Bool {
        didSet {
            defaults.set(faceTrackingOSC, forKey: Keys.faceTrackingOSC)
            persistFaceTrackingToggle(faceTrackingOSC)
        }
    }

    /// Streams Quest HMD & controller 6DoF poses into SlimeVR Server via VMC (UDP 39540).
    var slimeVRFeeder: Bool {
        didSet {
            defaults.set(slimeVRFeeder, forKey: Keys.slimeVRFeeder)
            persistSlimeVRToggle(slimeVRFeeder)
        }
    }

    var frameGenMode: VRFrameGenMode {
        didSet {
            defaults.set(frameGenMode.rawValue, forKey: Keys.frameGenMode)
            persistFrameGenMode(frameGenMode, bumpRev: !syncingFromQuest)
        }
    }

    var useQuestMic: Bool {
        didSet {
            defaults.set(useQuestMic, forKey: Keys.useQuestMic)
            persistQuestMicToggle(useQuestMic)
        }
    }

    /// Floor / play height synced with VRmin (`0.0` = real Quest Guardian floor, recommended for VRChat;
    /// `1.60`–`1.90` = seated boost to standing height for games without built-in Seated mode).
    var playHeightM: Double {
        didSet {
            defaults.set(playHeightM, forKey: Keys.playHeightM)
            persistPlayHeight(playHeightM, bumpRev: !syncingFromQuest)
        }
    }

    /// Playspace drag binding, synced live with VRmin.
    var spaceDragMode: VRSpaceDragMode {
        didSet {
            defaults.set(spaceDragMode.rawValue, forKey: Keys.spaceDragMode)
            persistSpaceDrag(spaceDragMode, bumpRev: !syncingFromQuest)
        }
    }

    /// Video transport mode (`auto` UDP+FEC+LTR, `udp`, or legacy `tcp`), synced live with VRmin.
    var videoTransport: VRVideoTransport {
        didSet {
            defaults.set(videoTransport.rawValue, forKey: Keys.videoTransport)
            persistStreamTuning(bumpRev: !syncingFromQuest)
        }
    }

    /// 1 Hz adaptive bitrate controller (starts Wi-Fi safely, cuts on bursts, ramps cleanly back to ceiling).
    var adaptiveBitrate: Bool {
        didSet {
            defaults.set(adaptiveBitrate, forKey: Keys.adaptiveBitrate)
            persistStreamTuning(bumpRev: !syncingFromQuest)
        }
    }

    /// Compositor-grid Display Lock pacing (aligns Mac encode timing with Quest VSync pick).
    var displayLockPacing: Bool {
        didSet {
            defaults.set(displayLockPacing, forKey: Keys.displayLockPacing)
            persistStreamTuning(bumpRev: !syncingFromQuest)
        }
    }

    /// Quest compositor Normal Sharpening on desktop and floating window panels.
    var desktopSharpening: Bool {
        didSet {
            defaults.set(desktopSharpening, forKey: Keys.desktopSharpening)
            persistStreamTuning(bumpRev: !syncingFromQuest)
        }
    }

    /// Encode at the game's rendered resolution and upscale on Quest via SGSR instead of Mac MetalFX (default off).
    var headsetUpscale: Bool {
        didSet {
            defaults.set(headsetUpscale, forKey: Keys.headsetUpscale)
            persistStreamTuning(bumpRev: !syncingFromQuest)
        }
    }

    // MARK: VR Gameplay Recording (Direct Mac MP4, synced live with Quest VRmin menu)

    var isRecording = false
    var recordingElapsedSec = 0
    var lastRecordingPath = ""
    var recordingError: String? = nil

    var recordingResolution: VRRecordingResolution {
        didSet {
            defaults.set(recordingResolution.rawValue, forKey: Keys.recRes)
            persistRecordingConfig(bumpRev: !syncingFromQuest)
        }
    }

    var recordingFps: VRRecordingFPS {
        didSet {
            defaults.set(recordingFps.rawValue, forKey: Keys.recFps)
            persistRecordingConfig(bumpRev: !syncingFromQuest)
        }
    }

    var recordingMbps: Int {
        didSet {
            let clamped = min(80, max(10, recordingMbps))
            if clamped != recordingMbps { recordingMbps = clamped; return }
            defaults.set(clamped, forKey: Keys.recMbps)
            persistRecordingConfig(bumpRev: !syncingFromQuest)
        }
    }

    var recordingView: VRRecordingView {
        didSet {
            defaults.set(recordingView.rawValue, forKey: Keys.recView)
            persistRecordingConfig(bumpRev: !syncingFromQuest)
        }
    }

    var recordingCodec: VRCodec {
        didSet {
            defaults.set(recordingCodec.rawValue, forKey: Keys.recCodec)
            persistRecordingConfig(bumpRev: !syncingFromQuest)
        }
    }

    var recordingGameAudio: Bool {
        didSet {
            defaults.set(recordingGameAudio, forKey: Keys.recAudio)
            persistRecordingConfig(bumpRev: !syncingFromQuest)
        }
    }

    var recordingMicAudio: Bool {
        didSet {
            defaults.set(recordingMicAudio, forKey: Keys.recMic)
            persistRecordingConfig(bumpRev: !syncingFromQuest)
        }
    }

    /// Burns a live VR performance HUD overlay (FPS, latency, bitrate, Mac/Quest timings) into the recorded video (default off).
    var recordingHudOverlay: Bool {
        didSet {
            defaults.set(recordingHudOverlay, forKey: Keys.recHud)
            persistRecordingConfig(bumpRev: !syncingFromQuest)
        }
    }

    /// Empty string means default (`~/Movies/Obelisk VR`).
    var recordingSaveDir: String {
        didSet {
            defaults.set(recordingSaveDir, forKey: Keys.recDir)
            persistRecordingConfig(bumpRev: !syncingFromQuest)
        }
    }

    // MARK: In-Game Desktop Overlay & Wristwatch

    var overlayEnabled: Bool {
        didSet {
            defaults.set(overlayEnabled, forKey: Keys.overlayEnabled)
            persistOverlayConfig()
        }
    }

    var overlayWatchEnabled: Bool {
        didSet {
            defaults.set(overlayWatchEnabled, forKey: Keys.overlayWatchEnabled)
            persistOverlayConfig()
        }
    }

    var overlayWatchHand: VROverlayWatchHand {
        didSet {
            defaults.set(overlayWatchHand.rawValue, forKey: Keys.overlayWatchHand)
            persistOverlayConfig()
        }
    }

    var overlayShortcut: VROverlayShortcut {
        didSet {
            defaults.set(overlayShortcut.rawValue, forKey: Keys.overlayShortcut)
            persistOverlayConfig()
        }
    }

    var overlayOpacity: Int {
        didSet {
            let clamped = max(50, min(100, overlayOpacity))
            if overlayOpacity != clamped { overlayOpacity = clamped; return }
            defaults.set(overlayOpacity, forKey: Keys.overlayOpacity)
            persistOverlayConfig()
        }
    }

    var overlayCurve: VROverlayCurvature {
        didSet {
            defaults.set(overlayCurve.rawValue, forKey: Keys.overlayCurve)
            persistOverlayConfig()
        }
    }

    var overlayDeskAudio: VROverlayDeskAudio {
        didSet {
            defaults.set(overlayDeskAudio.rawValue, forKey: Keys.overlayDeskAudio)
            persistOverlayConfig()
        }
    }

    var overlayNotifications: Bool {
        didSet {
            defaults.set(overlayNotifications, forKey: Keys.overlayNotifications)
            persistOverlayConfig()
        }
    }

    var autoFixUsbNcm: Bool {
        didSet {
            defaults.set(autoFixUsbNcm, forKey: Keys.autoFixUsbNcm)
            if autoFixUsbNcm {
                ensureUsbNcmAsync(force: true)
                if isRunning { startUsbNcmWatchdog() }
            } else {
                stopUsbNcmWatchdog()
            }
        }
    }

    // MARK: Apple Vision Pro / Universal ALVR v20.14.x Bridge

    var alvrEnabled: Bool {
        didSet {
            defaults.set(alvrEnabled, forKey: Keys.alvrEnabled)
            if alvrEnabled {
                startALVRDiscovery()
                if isRunning { restartServer() }
            } else {
                stopALVRDiscovery()
                alvrConnected = false
                alvrDisplayName = ""
                alvrPeerIP = ""
                alvrBatteryPct = nil
                alvrError = nil
                if isRunning { restartServer() }
            }
        }
    }

    var alvrAutoConnect: Bool {
        didSet {
            defaults.set(alvrAutoConnect, forKey: Keys.alvrAutoConnect)
            writeALVRCommand(["type": "config", "autoTrust": alvrAutoConnect])
        }
    }

    var alvrManualIP: String {
        didSet {
            defaults.set(alvrManualIP, forKey: Keys.alvrManualIP)
        }
    }

    var alvrConnected = false
    var alvrDisplayName = ""
    var alvrPeerIP = ""
    var alvrBatteryPct: Int?
    var alvrBatteryPlugged = false
    var alvrError: String?
    var alvrDiscoveredDevices: [VRALVRDevice] = []
    @ObservationIgnored private var alvrBrowser: ALVRBonjourBrowser?

    // MARK: Native Virtual Desktop Bridge

    var vdEnabled: Bool {
        didSet {
            defaults.set(vdEnabled, forKey: Keys.vdEnabled)
            if vdEnabled {
                if isRunning { restartServer() }
            } else {
                vdConnected = false
                vdDisplayName = ""
                vdPeerIP = ""
                vdCodec = ""
                vdSourceMode = ""
                vdPermissionHint = nil
                vdPairing = false
                vdError = nil
                vdPendingPair = false
                if isRunning { restartServer() }
            }
        }
    }

    var vdConnected = false
    var vdDisplayName = ""
    var vdPeerIP = ""
    var vdCodec = ""
    var vdSourceMode = ""
    var vdPermissionHint: String?
    var vdEncrypted = true
    var vdPairing = false
    var vdError: String?
    private(set) var officialVDStreamerRunning = false
    @ObservationIgnored private var vdPendingPair = false
    @ObservationIgnored private var vdCommandRev = 0
    @ObservationIgnored private var alvrCommandRev = 0

    nonisolated static let officialVDStreamerBundleID = "com.virtualdesktop.streamer"

    var vdStreamerInstalled: Bool {
        let fm = FileManager.default
        let sys = "/Applications/Virtual Desktop Streamer.app"
        let usr = (NSHomeDirectory() as NSString).appendingPathComponent("Applications/Virtual Desktop Streamer.app")
        return fm.fileExists(atPath: sys) || fm.fileExists(atPath: usr)
    }

    func isOfficialVDStreamerRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: Self.officialVDStreamerBundleID).isEmpty
    }

    func refreshOfficialVDStreamerStatus() {
        officialVDStreamerRunning = isOfficialVDStreamerRunning()
    }

    func quitOfficialVDStreamer() {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: Self.officialVDStreamerBundleID)
        for app in apps {
            app.terminate()
        }
        refreshOfficialVDStreamerStatus()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self else { return }
            let remaining = NSRunningApplication.runningApplications(withBundleIdentifier: Self.officialVDStreamerBundleID)
            for app in remaining where !app.isTerminated {
                app.forceTerminate()
            }
            if !remaining.isEmpty {
                try? await Task.sleep(for: .milliseconds(150))
            }
            self.refreshOfficialVDStreamerStatus()
            if !self.officialVDStreamerRunning {
                if self.vdError?.contains("Virtual Desktop Streamer") == true || self.vdError?.contains("Port ") == true {
                    self.vdError = nil
                }
                if self.isRunning && self.vdEnabled {
                    self.restartServer()
                }
            }
        }
    }

    var resolvedRecordingSaveDir: String {
        let trimmed = recordingSaveDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return (NSHomeDirectory() as NSString).appendingPathComponent("Movies/Obelisk VR")
        }
        return (trimmed as NSString).expandingTildeInPath
    }

    var formattedRecordingElapsed: String {
        let s = max(0, recordingElapsedSec)
        let h = s / 3600
        let m = (s % 3600) / 60
        let sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }

    /// Live transport, ABR, FEC, LTR, and Display Lock pacing telemetry from ObeliskVRRenderer.
    var linkTelemetry = VRLinkTelemetry()

    var customSteamVRPath: String {
        didSet {
            defaults.set(customSteamVRPath, forKey: Keys.steamVRPath)
            persistSteamVRPath()
            refreshRuntimeInfo()
        }
    }

    /// True when the active stream was started with different parameters than currently chosen.
    var needsRestartToApply: Bool {
        isRunning && runningSignature != currentSignature
    }

    /// True while downloading or installing a VRmin APK over USB or Wi-Fi.
    var isUpdatingVRmin: Bool {
        switch vrminUpdatePhase {
        case .downloading, .installing: true
        default: false
        }
    }

    /// True when a Quest is connected over USB or Wi-Fi and a newer (or initial) VRmin release is available.
    var isVRminUpdateAvailable: Bool {
        guard let device = detectedQuestDevice, let release = latestVRminRelease else { return false }
        guard device.isInstalled else { return true }
        return Self.isNewerVRminVersion(
            release.versionName,
            thanInstalledName: device.installedVersionName,
            installedCode: device.installedVersionCode
        )
    }

    /// True when the non-intrusive inline VRmin update card should be visible in `VRView`.
    var shouldShowVRminUpdateBanner: Bool {
        switch vrminUpdatePhase {
        case .downloading, .installing, .awaitingHeadsetConfirm, .succeeded, .failed:
            return true
        case .idle, .checking:
            guard isVRminUpdateAvailable, canUpdateDetectedQuest, let tag = latestVRminRelease?.tagName else { return false }
            return dismissedVRminTag != tag
        }
    }

    @ObservationIgnored var onRequestLaunch: (@MainActor (String) -> Void)?
    @ObservationIgnored var onRequestQuit: (@MainActor () -> Void)?

    @ObservationIgnored private let locations: ObeliskLocations
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var rendererProcess: Process?
    @ObservationIgnored private var networkBridge: VRNetworkBridge?
    @ObservationIgnored private var partialOutput = ""
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var restartAfterStop = false
    @ObservationIgnored private var pendingLaunchAfterRestart: String?
    @ObservationIgnored private var runningSignature = ""
    @ObservationIgnored private var applyingPreset = false
    @ObservationIgnored private var syncingFromQuest = false
    @ObservationIgnored private var lastReleaseFetchAt: Date = .distantPast
    @ObservationIgnored private var isCheckingVRminStatus = false
    @ObservationIgnored private var autoUpdatedTags: Set<String> = []
    /// Preserves the Quest headset's exact canted optical lens center & foveation center size
    /// (`"size,cxL,cxR,cy"`, e.g. `"2,0.6213,0.3787,0.3955"`) reported by the Quest APK.
    @ObservationIgnored private var foveationCenterSuffix: String?

    private enum Keys {
        static let preset = "obelisk.vr.preset"
        static let eye = "obelisk.vr.eye"
        static let eyeH = "obelisk.vr.eyeH"
        static let userChoseEyeResolution = "obelisk.vr.userChoseEyeResolution"
        static let lastDetectedHeadsetModel = "obelisk.vr.lastDetectedHeadsetModel"
        static let fps = "obelisk.vr.fps"
        static let mbps = "obelisk.vr.mbps"
        static let codec = "obelisk.vr.codec"
        static let foveation = "obelisk.vr.foveation"
        static let foveationCenter = "obelisk.vr.foveationCenter"
        static let renderScale = "obelisk.vr.renderScale"
        static let audioRouting = "obelisk.vr.audioRouting"
        static let cableOnly = "obelisk.vr.cableOnly"
        static let cableOnlyRev = "obelisk.vr.cableOnlyRev"
        static let showHeadsetHud = "obelisk.vr.showHeadsetHud"
        static let hudToggleRev = "obelisk.vr.hudToggleRev"
        static let hideDesktopWindowInVR = "obelisk.vr.hideDesktopWindowInVR"
        static let dxmtMsaaDiscardInVR = "obelisk.vr.dxmtMsaaDiscardInVR"
        static let faceTrackingOSC = "obelisk.vr.faceTrackingOSC"
        static let slimeVRFeeder = "obelisk.vr.slimeVRFeeder"
        static let frameGenMode = "obelisk.vr.frameGenMode"
        static let frameGenRev = "obelisk.vr.frameGenRev"
        static let useQuestMic = "obelisk.vr.useQuestMic"
        static let playHeightM = "obelisk.vr.playHeightM"
        static let playHeightRev = "obelisk.vr.playHeightRev"
        static let spaceDragMode = "obelisk.vr.spaceDragMode"
        static let spaceDragRev = "obelisk.vr.spaceDragRev"
        static let spaceDragResetRev = "obelisk.vr.spaceDragResetRev"
        static let videoTransport = "obelisk.vr.videoTransport"
        static let adaptiveBitrate = "obelisk.vr.adaptiveBitrate"
        static let displayLockPacing = "obelisk.vr.displayLockPacing"
        static let desktopSharpening = "obelisk.vr.desktopSharpening"
        static let headsetUpscale = "obelisk.vr.headsetUpscale"
        static let streamTuningRev = "obelisk.vr.streamTuningRev"
        static let recRes = "obelisk.vr.rec.res"
        static let recFps = "obelisk.vr.rec.fps"
        static let recMbps = "obelisk.vr.rec.mbps"
        static let recView = "obelisk.vr.rec.view"
        static let recCodec = "obelisk.vr.rec.codec"
        static let recAudio = "obelisk.vr.rec.audio"
        static let recMic = "obelisk.vr.rec.mic"
        static let recHud = "obelisk.vr.rec.hud"
        static let recDir = "obelisk.vr.rec.dir"
        static let recRev = "obelisk.vr.rec.rev"
        static let recCmdRev = "obelisk.vr.rec.cmdRev"
        static let overlayEnabled = "obelisk.vr.overlay.enabled"
        static let overlayWatchEnabled = "obelisk.vr.overlay.watchEnabled"
        static let overlayWatchHand = "obelisk.vr.overlay.watchHand"
        static let overlayShortcut = "obelisk.vr.overlay.shortcut"
        static let overlayOpacity = "obelisk.vr.overlay.opacity"
        static let overlayCurve = "obelisk.vr.overlay.curve"
        static let overlayDeskAudio = "obelisk.vr.overlay.deskAudio"
        static let overlayNotifications = "obelisk.vr.overlay.notifications"
        static let autoFixUsbNcm = "obelisk.vr.autoFixUsbNcm"
        static let overlayRev = "obelisk.vr.overlay.rev"
        static let alvrEnabled = "obelisk.vr.alvr.enabled"
        static let alvrAutoConnect = "obelisk.vr.alvr.autoConnect"
        static let alvrManualIP = "obelisk.vr.alvr.manualIP"
        static let vdEnabled = "obelisk.vr.vd.enabled"
        static let steamVRPath = "obelisk.vr.steamVRPath"
        static let dismissedVRminTag = "obelisk.vr.dismissedVRminTag"
        static let lastQuestWiFiIP = "obelisk.vr.lastQuestWiFiIP"
        static let remoteUpdateRev = "obelisk.vr.remoteUpdateRev"
        static let autoUpdateVRmin = "obelisk.vr.autoUpdateVRmin"
        static let rootedWiFiSilentInstall = "obelisk.vr.rootedWiFiSilentInstall"
    }

    private var currentSignature: String {
        "\(eye)x\(eyeH)-\(fps)-\(mbps)-\(codec.rawValue)-\(foveation.envValue(centerSuffix: foveationCenterSuffix))-\(audioRouting.rawValue)-\(cableOnly)-\(alvrEnabled)-\(vdEnabled)"
    }

    var dataDirectory: URL { URL(fileURLWithPath: locations.vrData) }
    private let isBaseAppleSilicon: Bool

    init(
        locations: ObeliskLocations = .live,
        defaults: UserDefaults = .standard,
        isBaseAppleSilicon: Bool? = nil
    ) {
        self.locations = locations
        self.defaults = defaults
        let baseSilicon = isBaseAppleSilicon ?? MacHardware.current.isBaseAppleSilicon
        self.isBaseAppleSilicon = baseSilicon
        let savedModel = defaults.string(forKey: Keys.lastDetectedHeadsetModel) ?? ""
        detectedHeadsetModel = savedModel
        let initialNative = Self.nativeResolution(forModel: savedModel)?.resolution ?? VREyeResolution(width: 1832, height: 1920)
        let userChoseEye = defaults.bool(forKey: Keys.userChoseEyeResolution)
        let rawPreset = VRQualityPreset(rawValue: defaults.string(forKey: Keys.preset) ?? "")
        let storedEye = defaults.integer(forKey: Keys.eye)
        let storedEyeH = defaults.integer(forKey: Keys.eyeH)
        let useBaseDefaults = baseSilicon && !userChoseEye && storedEye == 0 && (rawPreset == nil || rawPreset == .custom)
        let savedPreset: VRQualityPreset
        if useBaseDefaults {
            savedPreset = .custom
        } else {
            savedPreset = userChoseEye ? (rawPreset ?? .native) : .native
        }
        preset = savedPreset
        let defaultParams: (eye: Int, eyeH: Int, fps: Int, mbps: Int, foveation: VRFoveation)
        if useBaseDefaults {
            defaultParams = (1440, 1584, 72, 80, .balanced)
        } else {
            defaultParams = savedPreset.parameters(native: initialNative) ?? (initialNative.width, initialNative.height, 90, 150, .off)
        }
        if userChoseEye && storedEye > 0 {
            eye = storedEye
            eyeH = storedEyeH > 0 ? storedEyeH : storedEye
        } else {
            eye = defaultParams.eye
            eyeH = defaultParams.eyeH
        }
        let storedFps = defaults.integer(forKey: Keys.fps)
        fps = storedFps > 0 ? storedFps : defaultParams.fps
        let storedMbps = defaults.integer(forKey: Keys.mbps)
        mbps = storedMbps > 0 ? storedMbps : defaultParams.mbps
        codec = VRCodec(rawValue: defaults.string(forKey: Keys.codec) ?? "") ?? .hevc
        foveation = VRFoveation(rawValue: defaults.string(forKey: Keys.foveation) ?? "") ?? defaultParams.foveation
        foveationCenterSuffix = defaults.string(forKey: Keys.foveationCenter)
        let storedScale = defaults.integer(forKey: Keys.renderScale)
        let profileScale = Self.readGlobalRenderScale(in: URL(fileURLWithPath: locations.vrData))
        let resolvedScale = profileScale ?? (storedScale >= 50 && storedScale <= 100 ? storedScale : 100)
        renderScale = resolvedScale
        audioRouting = VRAudioRouting(rawValue: defaults.string(forKey: Keys.audioRouting) ?? "") ?? .quest
        cableOnly = defaults.bool(forKey: Keys.cableOnly)
        showHeadsetHud = defaults.bool(forKey: Keys.showHeadsetHud)
        hideDesktopWindowInVR = defaults.object(forKey: Keys.hideDesktopWindowInVR) as? Bool ?? baseSilicon
        dxmtMsaaDiscardInVR = defaults.object(forKey: Keys.dxmtMsaaDiscardInVR) as? Bool ?? true
        faceTrackingOSC = defaults.object(forKey: Keys.faceTrackingOSC) as? Bool ?? true
        slimeVRFeeder = defaults.object(forKey: Keys.slimeVRFeeder) as? Bool
            ?? FileManager.default.fileExists(atPath: "/Applications/SlimeVR.app")
        frameGenMode = VRFrameGenMode(rawValue: defaults.integer(forKey: Keys.frameGenMode)) ?? .off
        useQuestMic = defaults.object(forKey: Keys.useQuestMic) as? Bool ?? true
        playHeightM = Self.snapPlayHeight(defaults.double(forKey: Keys.playHeightM))
        spaceDragMode = VRSpaceDragMode(rawValue: defaults.integer(forKey: Keys.spaceDragMode)) ?? .off
        videoTransport = VRVideoTransport(rawValue: defaults.string(forKey: Keys.videoTransport) ?? "") ?? .auto
        adaptiveBitrate = defaults.object(forKey: Keys.adaptiveBitrate) as? Bool ?? true
        displayLockPacing = defaults.object(forKey: Keys.displayLockPacing) as? Bool ?? true
        desktopSharpening = defaults.object(forKey: Keys.desktopSharpening) as? Bool ?? true
        headsetUpscale = defaults.object(forKey: Keys.headsetUpscale) as? Bool ?? false
        recordingResolution = VRRecordingResolution(rawValue: defaults.string(forKey: Keys.recRes) ?? "") ?? .p1080
        let storedRecFps = defaults.object(forKey: Keys.recFps) as? Int
        recordingFps = storedRecFps.flatMap(VRRecordingFPS.init(rawValue:)) ?? .fps60
        let storedRecMbps = defaults.integer(forKey: Keys.recMbps)
        recordingMbps = (storedRecMbps >= 10 && storedRecMbps <= 80) ? storedRecMbps : 25
        recordingView = VRRecordingView(rawValue: defaults.string(forKey: Keys.recView) ?? "") ?? .left
        recordingCodec = VRCodec(rawValue: defaults.string(forKey: Keys.recCodec) ?? "") ?? .h264
        recordingGameAudio = defaults.object(forKey: Keys.recAudio) as? Bool ?? true
        recordingMicAudio = defaults.object(forKey: Keys.recMic) as? Bool ?? false
        recordingHudOverlay = defaults.object(forKey: Keys.recHud) as? Bool ?? false
        recordingSaveDir = defaults.string(forKey: Keys.recDir) ?? ""
        // 0.6.5.4 used the old prefix. Never overwrite a newer choice.
        for suffix in ["enabled", "watchEnabled", "watchHand", "shortcut", "opacity",
                       "curve", "deskAudio", "notifications", "rev"] {
            let key = "obelisk.vr.overlay." + suffix
            if defaults.object(forKey: key) == nil,
               let saved = defaults.object(forKey: "obelisk.vr.wayvr." + suffix) {
                defaults.set(saved, forKey: key)
            }
        }
        overlayEnabled = defaults.object(forKey: Keys.overlayEnabled) as? Bool ?? true
        overlayWatchEnabled = defaults.object(forKey: Keys.overlayWatchEnabled) as? Bool ?? true
        overlayWatchHand = VROverlayWatchHand(rawValue: defaults.integer(forKey: Keys.overlayWatchHand)) ?? .left
        overlayShortcut = VROverlayShortcut(rawValue: defaults.string(forKey: Keys.overlayShortcut) ?? "") ?? .doubleTapY
        let storedOpacity = defaults.object(forKey: Keys.overlayOpacity) as? Int ?? 100
        overlayOpacity = max(50, min(100, storedOpacity))
        let storedCurve = defaults.object(forKey: Keys.overlayCurve) as? Int ?? 1
        overlayCurve = VROverlayCurvature(rawValue: storedCurve) ?? .subtle
        overlayDeskAudio = VROverlayDeskAudio(rawValue: defaults.integer(forKey: Keys.overlayDeskAudio)) ?? .off
        overlayNotifications = defaults.object(forKey: Keys.overlayNotifications) as? Bool ?? true
        autoFixUsbNcm = defaults.object(forKey: Keys.autoFixUsbNcm) as? Bool ?? true
        alvrEnabled = defaults.object(forKey: Keys.alvrEnabled) as? Bool ?? false
        alvrAutoConnect = defaults.object(forKey: Keys.alvrAutoConnect) as? Bool ?? true
        alvrManualIP = defaults.string(forKey: Keys.alvrManualIP) ?? ""
        vdEnabled = defaults.object(forKey: Keys.vdEnabled) as? Bool ?? false
        let savedSteamVRPath = defaults.string(forKey: Keys.steamVRPath) ?? ""
        customSteamVRPath = savedSteamVRPath
        dismissedVRminTag = defaults.string(forKey: Keys.dismissedVRminTag) ?? ""
        autoUpdateVRmin = defaults.bool(forKey: Keys.autoUpdateVRmin)
        rootedWiFiSilentInstall = defaults.bool(forKey: Keys.rootedWiFiSilentInstall)

        if AppIdentity.isTestHost {
            runtimeInfo = VrRuntimeInfo(
                rendererBundled: false,
                openxrBundled: false,
                opencompositeBundled: false,
                steamvrDriverBundled: false,
                steamvrPath: nil
            )
        } else {
            runtimeInfo = vrRuntimeInfo(
                locations: locations,
                customSteamvrPath: savedSteamVRPath.isEmpty ? nil : savedSteamVRPath
            )
            persistSteamVRPath()
            terminateOrphanedRenderers()
            clearRendererPidFile()
            persistTongueCalActive(false)
            persistQuestMicToggle(useQuestMic)
            persistHideDesktopWindowToggle(hideDesktopWindowInVR)
            persistDxmtMsaaDiscardToggle(dxmtMsaaDiscardInVR)
            persistCableOnlyToggle(cableOnly, bumpRev: false)
            persistPlayHeight(playHeightM, bumpRev: false)
            persistSpaceDrag(spaceDragMode, bumpRev: false)
            persistStreamTuning(bumpRev: false)
            persistRecordingConfig(bumpRev: false)
            persistOverlayConfig(bumpRev: false)
            refreshMicDriverStatus()
            refreshOfficialVDStreamerStatus()
            refreshExpandedTongueInstallState()
            reloadTongueCalibration()
            startNetworkBridge()
            if alvrEnabled { startALVRDiscovery() }
        }
    }

    var tongueModelsDirectory: URL {
        dataDirectory.appendingPathComponent("Models", isDirectory: true)
    }

    var tongueCalibrationFileURL: URL {
        dataDirectory.appendingPathComponent("tongue-cal.json")
    }

    var hasTongueCalibration: Bool {
        tongueCalibration != nil
    }

    var isManagingTongueAddon: Bool {
        switch tongueAddonPhase {
        case .downloading, .installing: return true
        default: return false
        }
    }

    var expandedTongueSizeLabel: String {
        let bytes = expandedTongueDiskBytes > 0 ? expandedTongueDiskBytes : Self.expandedTongueModelsSizeBytes
        let mb = Double(bytes) / 1_000_000.0
        return String(format: "%.0f MB", mb.rounded())
    }

    func refreshExpandedTongueInstallState() {
        let fm = FileManager.default
        let gate = tongueModelsDirectory.appendingPathComponent("qpro-tongue-v15-gate.mlmodelc")
        let dir  = tongueModelsDirectory.appendingPathComponent("qpro-tongue-v15-direction.mlmodelc")
        let installed = fm.fileExists(atPath: gate.path) && fm.fileExists(atPath: dir.path)
        expandedTongueInstalled = installed
        if installed {
            expandedTongueDiskBytes = Self.directorySizeBytes(gate) + Self.directorySizeBytes(dir)
        } else {
            expandedTongueDiskBytes = 0
        }
    }

    nonisolated private static func directorySizeBytes(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true,
                  let sz = vals.fileSize else { continue }
            total += Int64(sz)
        }
        return total
    }

    func installExpandedTongueAddon() {
        guard !isManagingTongueAddon else { return }
        tongueAddonPhase = .downloading(progress: 0)
        let modelsDir = tongueModelsDirectory
        let url = Self.expandedTongueModelsURL
        let expectedHash = Self.expandedTongueModelsSHA256
        let expectedSize = Self.expandedTongueModelsSizeBytes

        Task {
            do {
                let tmpDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("obelisk-tongue-addon-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: tmpDir) }

                let archiveURL = tmpDir.appendingPathComponent("qpro-tongue-models-v15-arm64.tar.gz")
                let (bytes, response) = try await URLSession.shared.bytes(from: url)
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    throw NSError(domain: "ObeliskVR", code: 1, userInfo: [NSLocalizedDescriptionKey: "Download failed from GitHub Releases."])
                }
                let totalBytes = response.expectedContentLength > 0 ? response.expectedContentLength : expectedSize
                FileManager.default.createFile(atPath: archiveURL.path, contents: nil)
                let handle = try FileHandle(forWritingTo: archiveURL)
                var hasher = SHA256()
                var downloaded: Int64 = 0
                var chunk = Data()
                chunk.reserveCapacity(65_536)
                var lastReport: Int64 = 0

                for try await byte in bytes {
                    chunk.append(byte)
                    if chunk.count >= 65_536 {
                        hasher.update(data: chunk)
                        try handle.write(contentsOf: chunk)
                        downloaded += Int64(chunk.count)
                        chunk.removeAll(keepingCapacity: true)
                        if downloaded - lastReport >= 131_072 {
                            lastReport = downloaded
                            tongueAddonPhase = .downloading(progress: min(1.0, Double(downloaded) / Double(max(1, totalBytes))))
                        }
                    }
                }
                if !chunk.isEmpty {
                    hasher.update(data: chunk)
                    try handle.write(contentsOf: chunk)
                    downloaded += Int64(chunk.count)
                }
                try handle.close()

                tongueAddonPhase = .installing
                let actualHash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                guard actualHash.caseInsensitiveCompare(expectedHash) == .orderedSame else {
                    throw NSError(domain: "ObeliskVR", code: 2, userInfo: [NSLocalizedDescriptionKey: "SHA-256 verification failed for tongue models archive."])
                }

                try await Task.detached(priority: .userInitiated) {
                    let fm = FileManager.default
                    let extractDir = tmpDir.appendingPathComponent("extract", isDirectory: true)
                    try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
                    proc.arguments = ["-xzf", archiveURL.path, "-C", extractDir.path]
                    try proc.run()
                    proc.waitUntilExit()
                    guard proc.terminationStatus == 0 else {
                        throw NSError(domain: "ObeliskVR", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to extract CoreML tongue models."])
                    }
                    try fm.createDirectory(at: modelsDir, withIntermediateDirectories: true)
                    for name in ["qpro-tongue-v15-gate.mlmodelc", "qpro-tongue-v15-direction.mlmodelc"] {
                        let src = extractDir.appendingPathComponent(name)
                        let dst = modelsDir.appendingPathComponent(name)
                        guard fm.fileExists(atPath: src.path) else {
                            throw NSError(domain: "ObeliskVR", code: 4, userInfo: [NSLocalizedDescriptionKey: "Missing \(name) in archive."])
                        }
                        if fm.fileExists(atPath: dst.path) {
                            try fm.removeItem(at: dst)
                        }
                        try fm.moveItem(at: src, to: dst)
                    }
                }.value

                refreshExpandedTongueInstallState()
                tongueAddonPhase = .idle
                if isRunning {
                    restartServer()
                }
            } catch {
                tongueAddonPhase = .failed(message: error.localizedDescription)
            }
        }
    }

    func offloadExpandedTongueAddon() {
        guard !isManagingTongueAddon else { return }
        let fm = FileManager.default
        for name in ["qpro-tongue-v15-gate.mlmodelc", "qpro-tongue-v15-direction.mlmodelc"] {
            try? fm.removeItem(at: tongueModelsDirectory.appendingPathComponent(name))
        }
        if let contents = try? fm.contentsOfDirectory(atPath: tongueModelsDirectory.path), contents.isEmpty {
            try? fm.removeItem(at: tongueModelsDirectory)
        }
        resetTongueCalibration()
        expandedTongueInstalled = false
        expandedTongueDiskBytes = 0
        expandedTongueActive = false
        tongueAddonPhase = .idle
        if isRunning {
            restartServer()
        }
    }

    func reloadTongueCalibration() {
        guard let data = try? Data(contentsOf: tongueCalibrationFileURL),
              let cal = try? JSONDecoder().decode(VRTongueCalibration.self, from: data) else {
            tongueCalibration = nil
            return
        }
        tongueCalibration = cal
    }

    func saveTongueCalibration(_ cal: VRTongueCalibration) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(cal) {
            try? data.write(to: tongueCalibrationFileURL, options: .atomic)
            tongueCalibration = cal
        }
    }

    func sendTongueCalCommand(_ command: String) {
        guard !AppIdentity.isTestHost else { return }
        tongueCalCmdRev += 1
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let file = dataDirectory.appendingPathComponent("tongue-cal-cmd.txt")
        try? "\(tongueCalCmdRev)\t\(command)\n".write(to: file, atomically: true, encoding: .utf8)
    }

    func resetTongueCalibration() {
        try? FileManager.default.removeItem(at: tongueCalibrationFileURL)
        tongueCalibration = nil
    }

    func refreshRuntimeInfo() {
        guard !AppIdentity.isTestHost else { return }
        refreshOfficialVDStreamerStatus()
        let loc = locations
        let custom = customSteamVRPath.isEmpty ? nil : customSteamVRPath
        Task {
            let latest = await Task.detached(priority: .utility) {
                vrRuntimeInfo(locations: loc, customSteamvrPath: custom)
            }.value
            runtimeInfo = latest
        }
    }

    /// Scans installed Windows games from all Obelisk storefronts for VR APIs and
    /// writes `obelisk-games.json` so the Quest headset's in-VR library stays in sync.
    func refreshGames(from entries: [(id: String, title: String, storefront: LibrarySection, directory: String)]) {
        guard !AppIdentity.isTestHost else { return }
        isScanningGames = true
        let dataDir = dataDirectory
        Task {
            let scanned: [VRGameItem] = await Task.detached(priority: .utility) {
                var results = entries.map { entry in
                    VRGameItem(
                        id: entry.id,
                        title: entry.title,
                        storefront: entry.storefront,
                        directory: entry.directory,
                        detection: detectGameVr(installPath: entry.directory)
                    )
                }
                results.sort { lhs, rhs in
                    if lhs.detection.isVr != rhs.detection.isVr {
                        return lhs.detection.isVr && !rhs.detection.isVr
                    }
                    return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
                }
                Self.writeQuestCatalog(results, to: dataDir)
                return results
            }.value
            games = scanned
            isScanningGames = false
        }
    }

    nonisolated private static func writeQuestCatalog(_ items: [VRGameItem], to dataDir: URL) {
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        let payload: [[String: Any]] = items.map { item in
            [
                "id": item.id,
                "name": item.title,
                "vr": item.detection.isVr,
                "dir": item.folderName,
            ]
        }
        guard let json = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) else { return }
        let target = dataDir.appendingPathComponent("obelisk-games.json")
        try? json.write(to: target, options: .atomic)
    }

    func startServer() {
        guard !AppIdentity.isTestHost, rendererProcess == nil else { return }
        let binary = locations.vrRenderer
        guard FileManager.default.isExecutableFile(atPath: binary) else {
            lastError = L10n.string("ui.vr.error.renderer_missing")
            return
        }

        lastError = nil
        refreshOfficialVDStreamerStatus()
        if vdEnabled && officialVDStreamerRunning {
            vdError = "Official Virtual Desktop Streamer is running and holds ports 38810–38850. Quit it so Obelisk's bridge can bind."
            appendLog("[vd] Official Virtual Desktop Streamer is running; quit it before starting Obelisk's Virtual Desktop bridge.")
        } else {
            vdError = nil
        }
        if autoFixUsbNcm {
            ensureUsbNcmAsync(force: true)
            startUsbNcmWatchdog()
        }
        terminateOrphanedRenderers()
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.currentDirectoryURL = dataDirectory
        var env = ProcessInfo.processInfo.environment
        env["OBELISK_VR_HOST"] = "1"
        env["QVB_DATA"] = dataDirectory.path
        env["VR_EYE"] = String(eye)
        env["VR_EYE_H"] = String(eyeH)
        env["VR_FPS"] = String(fps)
        env["VR_MBPS"] = String(mbps)
        let fovEnv = foveation.envValue(centerSuffix: foveationCenterSuffix)
        env["VR_CODEC"] = codec.rawValue
        env["VR_FOV"] = fovEnv
        env["VR_GEN_EYE"] = String(eye)
        env["VR_GEN_EYE_H"] = String(eyeH)
        env["VR_GEN_FPS"] = String(fps)
        env["VR_GEN_MBPS"] = String(mbps)
        env["VR_GEN_FOV"] = fovEnv
        env["VR_AUDIO"] = audioRouting == .mac ? "0" : "1"
        env["VR_AUDIO_MAC"] = audioRouting == .quest ? "0" : "1"
        env["VR_CABLE_ONLY"] = cableOnly ? "1" : "0"
        env["VR_TRANSPORT"] = videoTransport.rawValue
        env["VR_ABR"] = adaptiveBitrate ? "1" : "0"
        env["VR_DISPLAY_LOCK"] = displayLockPacing ? "1" : "0"
        env["VR_HEADSET_UPSCALE"] = headsetUpscale ? "1" : "0"
        env["VR_METALFX_FRAMEGEN"] = frameGenMode == .macOpticalFlow ? "1" : "0"
        env["VR_FACE_TRACKING"] = faceTrackingOSC ? "1" : "0"
        env["VR_SLIMEVR_VMC"] = slimeVRFeeder ? "1" : "0"
        env["VR_MIC"] = useQuestMic ? "quest" : ""
        env["VR_ALVR"] = alvrEnabled ? "1" : "0"
        env["VR_ALVR_AUTO_TRUST"] = alvrAutoConnect ? "1" : "0"
        let trimmedAlvrIp = alvrManualIP.trimmingCharacters(in: .whitespacesAndNewlines)
        if alvrEnabled && !trimmedAlvrIp.isEmpty {
            env["VR_ALVR_IP"] = trimmedAlvrIp
        }
        env["VR_VD"] = vdEnabled ? "1" : "0"
        env["VR_VD_SSW"] = Self.vdSpacewarpEnvValue(for: frameGenMode)
        if vdEnabled && vdPendingPair {
            env["VR_VD_PAIR"] = "1"
            vdPendingPair = false
        }
        env["VRMIN_LANG"] = L10n.languageCode == "es" ? "es" : "en"
        process.environment = env
        persistFaceTrackingToggle(faceTrackingOSC)
        persistSlimeVRToggle(slimeVRFeeder)
        persistQuestMicToggle(useQuestMic)
        persistFrameGenMode(frameGenMode, bumpRev: false)

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            let chunk = String(decoding: data, as: UTF8.self)
            Task { @MainActor [weak self] in
                self?.ingest(chunk)
            }
        }

        stopRequested = false
        process.terminationHandler = { [weak self] finished in
            let code = finished.terminationStatus
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.rendererProcess = nil
                self.isRunning = false
                self.clearRendererPidFile()
                self.questConnected = false
                self.questConnectedViaUsb = false
                self.stopUsbNcmWatchdog()
                self.alvrConnected = false
                self.alvrDisplayName = ""
                self.alvrPeerIP = ""
                self.alvrBatteryPct = nil
                self.vdConnected = false
                self.vdDisplayName = ""
                self.vdPeerIP = ""
                self.vdCodec = ""
                self.vdSourceMode = ""
                self.vdPermissionHint = nil
                self.vdPairing = false
                self.vdError = nil
                self.liveWiFiQuestDevice = nil
                self.gameStreaming = false
                self.faceTrackingActive = false
                self.statsLine = ""
                self.audioOK = false
                self.pairCode = nil
                self.networkBridge?.setServerRunning(false)
                if code != 0 && !self.stopRequested {
                    self.lastError = L10n.string("ui.vr.error.renderer_exited", Int(code))
                }
                if self.restartAfterStop {
                    self.restartAfterStop = false
                    let launchId = self.pendingLaunchAfterRestart
                    self.pendingLaunchAfterRestart = nil
                    self.startServer()
                    if let launchId {
                        self.onRequestLaunch?(launchId)
                    }
                }
            }
        }

        do {
            try process.run()
            rendererProcess = process
            isRunning = true
            writeRendererPidFile(process.processIdentifier)
            runningSignature = currentSignature
            networkBridge?.setServerRunning(true)
            appendLog("VR renderer started (\(eye)x\(eyeH) @ \(fps) Hz · \(mbps) Mbps · \(codec.rawValue.uppercased()))")
        } catch {
            lastError = error.localizedDescription
        }
    }

    func ensureRunning() {
        if !isRunning {
            startServer()
        }
    }

    func restartServer() {
        guard rendererProcess != nil else {
            startServer()
            return
        }
        restartAfterStop = true
        stopServer()
    }

    func stopServer(wait: Bool = false) {
        stopUsbNcmWatchdog()
        questConnectedViaUsb = false
        clearRendererPidFile()
        isRecording = false
        recordingElapsedSec = 0
        guard let process = rendererProcess else { return }
        stopRequested = true
        process.terminate()
        if wait {
            for _ in 0..<25 where process.isRunning {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    func shutdown() {
        networkBridge?.stop()
        networkBridge = nil
        stopServer(wait: true)
    }

    func openDataFolder() {
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dataDirectory)
    }

    func chooseSteamVRFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = L10n.string("ui.vr.steamvr.pick_message")
        panel.prompt = L10n.string("ui.vr.steamvr.pick_confirm")
        if panel.runModal() == .OK, let url = panel.url {
            customSteamVRPath = url.path
        }
    }

    func clearCustomSteamVRPath() {
        customSteamVRPath = ""
    }

    // MARK: VRmin Quest Companion Version Check & USB / Wi-Fi Updater

    /// Non-intrusively inspects USB or Wireless ADB Quest headsets for the installed
    /// `com.vrmin.app` version, combines with live Wi-Fi VRmin version reports, and checks
    /// GitHub for the latest `SpecialOperations/VRmin` release.
    func refreshVRminStatus(forceReleaseFetch: Bool = false) {
        if !AppIdentity.isTestHost { refreshOfficialVDStreamerStatus() }
        guard !AppIdentity.isTestHost, !isUpdatingVRmin, !isCheckingVRminStatus else { return }
        isCheckingVRminStatus = true
        if forceReleaseFetch {
            vrminUpdatePhase = .checking
        }
        let dataDir = dataDirectory
        let shouldFetchRelease = forceReleaseFetch
            || latestVRminRelease == nil
            || Date().timeIntervalSince(lastReleaseFetchAt) > 15 * 60
        let existingRelease = latestVRminRelease
        let existingADBDevice = adbQuestDevice
        let knownWiFiIP = defaults.string(forKey: Keys.lastQuestWiFiIP)
        let shouldAutoFixNcm = autoFixUsbNcm

        Task {
            let result = await Task.detached(priority: .utility) { () -> (adbFound: Bool, device: VRminHeadsetDevice?, unauthorized: Bool, detectedWiFiIP: String?, usbNcmFixedFrom: String?, release: VRminReleaseInfo?, fetched: Bool) in
                let adbPath = Self.findADB(dataDir: dataDir)
                let adbScan = adbPath.map {
                    Self.detectADBQuest(adbPath: $0, knownWiFiIP: knownWiFiIP, previousDevice: existingADBDevice, autoFixUsbNcm: shouldAutoFixNcm)
                }
                var release = existingRelease
                var fetched = false
                if shouldFetchRelease {
                    if let latest = await Self.fetchLatestVRminRelease() {
                        release = latest
                        fetched = true
                    }
                }
                return (adbPath != nil, adbScan?.device, adbScan?.unauthorized ?? false, adbScan?.wifiIP, adbScan?.usbNcmFixedFrom, release, fetched)
            }.value

            adbAvailable = result.adbFound
            adbQuestDevice = result.device
            usbQuestUnauthorized = result.unauthorized
            if let fromMode = result.usbNcmFixedFrom {
                lastUsbNcmFixAt = Date()
                appendLog("[vr] Auto-switched Quest USB mode from \(fromMode) → ncm (USB-C Ethernet)")
            }
            if let dev = result.device {
                handleDetectedHeadsetModel(dev.modelName)
            }
            if let ip = result.detectedWiFiIP, !ip.isEmpty {
                defaults.set(ip, forKey: Keys.lastQuestWiFiIP)
            }
            if let release = result.release {
                latestVRminRelease = release
                if result.fetched {
                    lastReleaseFetchAt = Date()
                }
            }
            if vrminUpdatePhase == .checking {
                vrminUpdatePhase = .idle
            }
            isCheckingVRminStatus = false
            maybeTriggerAutoUpdateVRmin()
        }
    }

    /// Downloads Google's official Android Platform-Tools (`adb`) into Obelisk's VR tools folder
    /// so users can install or update VRmin from inside Obelisk without touching Terminal.
    func installPlatformTools() {
        guard !AppIdentity.isTestHost, !isInstallingPlatformTools else { return }
        isInstallingPlatformTools = true
        platformToolsProgress = 0
        platformToolsError = nil
        let toolsRoot = dataDirectory.appendingPathComponent("herramientas", isDirectory: true)

        Task {
            let zipURL = URL(string: "https://dl.google.com/android/repository/platform-tools-latest-darwin.zip")!
            let tempZip = FileManager.default.temporaryDirectory
                .appendingPathComponent("platform-tools-\(UUID().uuidString.prefix(8)).zip")
            defer { try? FileManager.default.removeItem(at: tempZip) }

            do {
                var request = URLRequest(url: zipURL)
                request.setValue("Obelisk-FX", forHTTPHeaderField: "User-Agent")
                let (bytes, response) = try await URLSession.shared.bytes(for: request)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    throw NSError(
                        domain: "PlatformTools",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: L10n.string("ui.vr.companion.error.download_http", http.statusCode)]
                    )
                }

                let expected = response.expectedContentLength
                FileManager.default.createFile(atPath: tempZip.path, contents: nil)
                let handle = try FileHandle(forWritingTo: tempZip)
                defer { try? handle.close() }

                var buffer = Data()
                buffer.reserveCapacity(65536)
                var received: Int64 = 0
                var lastPct = -1

                for try await byte in bytes {
                    buffer.append(byte)
                    if buffer.count >= 65536 {
                        try handle.write(contentsOf: buffer)
                        received += Int64(buffer.count)
                        buffer.removeAll(keepingCapacity: true)
                        if expected > 0 {
                            let pct = min(99, Int((Double(received) / Double(expected)) * 100.0))
                            if pct != lastPct {
                                lastPct = pct
                                platformToolsProgress = Double(pct) / 100.0
                            }
                        }
                    }
                }
                if !buffer.isEmpty {
                    try handle.write(contentsOf: buffer)
                }

                let extractResult = await Task.detached(priority: .userInitiated) { () -> (ok: Bool, error: String) in
                    do {
                        try FileManager.default.createDirectory(at: toolsRoot, withIntermediateDirectories: true)
                        let p = Process()
                        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
                        p.arguments = ["-qo", tempZip.path, "-d", toolsRoot.path]
                        let pipe = Pipe()
                        p.standardOutput = pipe
                        p.standardError = pipe
                        try p.run()
                        p.waitUntilExit()
                        guard p.terminationStatus == 0 else {
                            let msg = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                            return (false, msg.trimmingCharacters(in: .whitespacesAndNewlines))
                        }
                        let adbFile = toolsRoot.appendingPathComponent("platform-tools/adb")
                        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adbFile.path)
                        return (FileManager.default.isExecutableFile(atPath: adbFile.path), "")
                    } catch {
                        return (false, error.localizedDescription)
                    }
                }.value

                if extractResult.ok {
                    platformToolsProgress = 1.0
                    isInstallingPlatformTools = false
                    appendLog("[vrmin] Installed Android platform-tools (adb)")
                    refreshVRminStatus(forceReleaseFetch: false)
                } else {
                    isInstallingPlatformTools = false
                    platformToolsError = extractResult.error.isEmpty
                        ? L10n.string("ui.vr.wizard.adb_install_failed")
                        : extractResult.error
                }
            } catch {
                isInstallingPlatformTools = false
                platformToolsError = error.localizedDescription
            }
        }
    }

    private func maybeTriggerAutoUpdateVRmin() {
        guard autoUpdateVRmin, !gameStreaming, !isUpdatingVRmin else { return }
        guard let device = detectedQuestDevice, device.isInstalled else { return }
        guard isVRminUpdateAvailable, canUpdateDetectedQuest, let release = latestVRminRelease else { return }
        guard !autoUpdatedTags.contains(release.tagName) else { return }
        autoUpdatedTags.insert(release.tagName)
        appendLog("[vr] Auto-updating Obelisk VR to \(release.versionName) on \(device.modelName)…")
        installLatestVRmin()
    }

    func dismissVRminUpdateBanner() {
        if let tag = latestVRminRelease?.tagName {
            dismissedVRminTag = tag
            defaults.set(tag, forKey: Keys.dismissedVRminTag)
        }
        switch vrminUpdatePhase {
        case .succeeded, .failed, .awaitingHeadsetConfirm:
            vrminUpdatePhase = .idle
        default:
            break
        }
    }

    /// Updates VRmin on the detected Quest headset using the best available transport:
    /// USB ADB (silent), Wireless ADB (silent), or live Wi-Fi VRmin self-updater (no ADB required).
    func installLatestVRmin() {
        guard !AppIdentity.isTestHost, !isUpdatingVRmin else { return }
        guard let device = detectedQuestDevice, let release = latestVRminRelease else { return }

        // Wi-Fi self-update directly through the live VRmin connection (no ADB needed)
        if device.transport == .wifiApp {
            triggerWiFiSelfUpdate(release: release, device: device)
            return
        }

        let dataDir = dataDirectory
        guard let adbPath = Self.findADB(dataDir: dataDir) else {
            vrminUpdatePhase = .failed(message: L10n.string("ui.vr.companion.error.no_adb"))
            return
        }

        let transportLabel = device.transport == .usb ? "USB" : "Wi-Fi ADB"
        vrminUpdatePhase = .downloading(progress: 0)
        appendLog("[vrmin] Downloading \(release.apkName) for \(device.modelName) (\(transportLabel))…")

        Task {
            let tempAPK = FileManager.default.temporaryDirectory
                .appendingPathComponent("ObeliskVR-\(release.versionName)-\(UUID().uuidString.prefix(8)).apk")
            defer { try? FileManager.default.removeItem(at: tempAPK) }

            do {
                var request = URLRequest(url: release.apkURL)
                request.setValue("Obelisk-FX", forHTTPHeaderField: "User-Agent")
                let (bytes, response) = try await URLSession.shared.bytes(for: request)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    throw NSError(
                        domain: "VRminUpdater",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: L10n.string("ui.vr.companion.error.download_http", http.statusCode)]
                    )
                }

                let expected = max(release.apkSizeBytes, response.expectedContentLength)
                FileManager.default.createFile(atPath: tempAPK.path, contents: nil)
                let handle = try FileHandle(forWritingTo: tempAPK)
                defer { try? handle.close() }

                var buffer = Data()
                buffer.reserveCapacity(65536)
                var received: Int64 = 0
                var lastReported = -1

                for try await byte in bytes {
                    buffer.append(byte)
                    if buffer.count >= 65536 {
                        try handle.write(contentsOf: buffer)
                        received += Int64(buffer.count)
                        buffer.removeAll(keepingCapacity: true)
                        if expected > 0 {
                            let pct = min(100, Int((Double(received) / Double(expected)) * 100.0))
                            if pct != lastReported {
                                lastReported = pct
                                vrminUpdatePhase = .downloading(progress: Double(pct) / 100.0)
                            }
                        }
                    }
                }
                if !buffer.isEmpty {
                    try handle.write(contentsOf: buffer)
                    received += Int64(buffer.count)
                }
                guard received > 100_000 else {
                    throw NSError(
                        domain: "VRminUpdater",
                        code: -2,
                        userInfo: [NSLocalizedDescriptionKey: L10n.string("ui.vr.companion.error.download_corrupt")]
                    )
                }

                vrminUpdatePhase = .installing
                appendLog("[vrmin] Installing \(release.versionName) onto \(device.modelName) (\(device.serial))…")

                let knownIP = defaults.string(forKey: Keys.lastQuestWiFiIP)
                let installResult = await Task.detached(priority: .userInitiated) {
                    Self.sideloadAPK(adbPath: adbPath, serial: device.serial, apkPath: tempAPK.path)
                }.value

                if installResult.ok {
                    let shouldFix = autoFixUsbNcm
                    let updatedScan = await Task.detached(priority: .utility) {
                        Self.detectADBQuest(adbPath: adbPath, knownWiFiIP: knownIP, autoFixUsbNcm: shouldFix)
                    }.value
                    if let updatedDevice = updatedScan.device {
                        adbQuestDevice = updatedDevice
                    }
                    dismissedVRminTag = ""
                    defaults.removeObject(forKey: Keys.dismissedVRminTag)
                    vrminUpdatePhase = .succeeded(version: release.versionName)
                    appendLog("[vrmin] Updated Quest companion app to \(release.versionName) over \(transportLabel)")
                } else {
                    let msg = installResult.error.isEmpty
                        ? L10n.string("ui.vr.companion.error.install_failed")
                        : installResult.error
                    vrminUpdatePhase = .failed(message: msg)
                    appendLog("[vrmin] Update failed: \(msg)")
                }
            } catch {
                vrminUpdatePhase = .failed(message: error.localizedDescription)
                appendLog("[vrmin] Update failed: \(error.localizedDescription)")
            }
        }
    }

    private func triggerWiFiSelfUpdate(release: VRminReleaseInfo, device: VRminHeadsetDevice) {
        let rev = defaults.integer(forKey: Keys.remoteUpdateRev) + 1
        defaults.set(rev, forKey: Keys.remoteUpdateRev)
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let file = dataDirectory.appendingPathComponent("update-request.txt")
        let allowRoot = rootedWiFiSilentInstall ? "1" : "0"
        let payload = "\(release.versionName)\t\(release.apkURL.absoluteString)\t\(rev)\t\(allowRoot)\n"
        do {
            try payload.write(to: file, atomically: true, encoding: .utf8)
            vrminUpdatePhase = .downloading(progress: 0)
            appendLog("[vrmin] Requested Wi-Fi self-update to \(release.versionName) on \(device.modelName)")
        } catch {
            vrminUpdatePhase = .failed(message: error.localizedDescription)
        }
    }

    private func handleWiFiUpdateStatus(state: String, pct: Int, ver: String, msg: String) {
        switch state {
        case "downloading":
            vrminUpdatePhase = .downloading(progress: Double(min(100, max(0, pct))) / 100.0)
        case "installing":
            vrminUpdatePhase = .installing
        case "prompted":
            vrminUpdatePhase = .awaitingHeadsetConfirm(version: ver.isEmpty ? (latestVRminRelease?.versionName ?? "") : ver, note: msg.isEmpty ? nil : msg)
        case "error":
            vrminUpdatePhase = .failed(message: msg.isEmpty ? L10n.string("ui.vr.companion.error.install_failed") : msg)
        default:
            break
        }
    }

    nonisolated static func parseVRminVersion(_ raw: String) -> (major: Int, minor: Int, isObelisk: Bool)? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }
        let isObelisk = trimmed.localizedCaseInsensitiveContains("obelisk")
        let numericPart = trimmed.split(separator: "-", maxSplits: 1).first.map(String.init) ?? trimmed
        let parts = numericPart.split(separator: ".")
        guard let major = parts.first.flatMap({ Int($0) }) else { return nil }
        let minor = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
        return (major, minor, isObelisk)
    }

    nonisolated static func isNewerVRminVersion(
        _ latestName: String,
        thanInstalledName installedName: String?,
        installedCode: Int?
    ) -> Bool {
        guard let latest = parseVRminVersion(latestName) else { return false }
        if let installedName, let current = parseVRminVersion(installedName) {
            if latest.major != current.major { return latest.major > current.major }
            if latest.minor != current.minor { return latest.minor > current.minor }
            return latest.isObelisk && !current.isObelisk
        }
        if let code = installedCode {
            let latestCode = latest.major * 100 + latest.minor
            return latestCode > code
        }
        return true
    }

    nonisolated private static func findADB(dataDir: URL) -> String? {
        let candidates = [
            dataDir.appendingPathComponent("herramientas/platform-tools/adb").path,
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    nonisolated private static func runADB(_ adbPath: String, args: [String], timeoutSeconds: Double = 6.0) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: adbPath)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }

        let sem = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in sem.signal() }
        if sem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            process.terminate()
            return (-2, "Timed out waiting for adb")
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let out = String(decoding: data, as: UTF8.self)
        return (process.terminationStatus, out)
    }

    /// Fast non-blocking TCP reachability check (~500ms) so probing `<questIP>:5555` never stalls polling.
    nonisolated private static func isTCPPortOpen(host: String, port: UInt16, timeoutMs: Int32 = 500) -> Bool {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else { return false }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, timeoutMs) > 0, (pfd.revents & Int16(POLLOUT)) != 0 else { return false }
        var soErr: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len)
        return soErr == 0
    }

    nonisolated private static func prettyModelName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Meta Quest" }
        let cleaned = trimmed.replacingOccurrences(of: "_", with: " ")
        return cleaned.localizedCaseInsensitiveContains("meta") ? cleaned : "Meta \(cleaned)"
    }

    nonisolated static func parseADBDevices(_ output: String) -> [(serial: String, model: String, transport: VRminTransport, isQuest: Bool)] {
        var out: [(serial: String, model: String, transport: VRminTransport, isQuest: Bool)] = []
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("List of devices"), !line.hasPrefix("*") else { continue }
            let tokens = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard tokens.count >= 2, tokens[1] == "device" else { continue }
            let serial = tokens[0]
            let isWiFi = serial.contains(":") || serial.contains("_adb-tls-")
            let rawModel = tokens.first(where: { $0.hasPrefix("model:") })
                .map { String($0.dropFirst("model:".count)) } ?? ""
            // Never infer permission to change USB functions from a serial number.
            let isQuest = tokens.dropFirst(2).contains { token in
                let fields = token.lowercased().split(separator: ":", maxSplits: 1)
                guard fields.count == 2, ["model", "product", "device"].contains(String(fields[0])) else { return false }
                let value = String(fields[1])
                return value.contains("quest") || value.contains("oculus")
                    || ["seacliff", "eureka", "hollywood", "panther"].contains(value)
            }
            let model = isQuest ? prettyModelName(rawModel) : rawModel.replacingOccurrences(of: "_", with: " ")
            out.append((serial, model, isWiFi ? .wifiADB : .usb, isQuest))
        }
        return out
    }

    nonisolated private static func detectADBQuest(
        adbPath: String,
        knownWiFiIP: String?,
        previousDevice: VRminHeadsetDevice? = nil,
        autoFixUsbNcm: Bool = false
    ) -> (device: VRminHeadsetDevice?, unauthorized: Bool, wifiIP: String?, usbNcmFixedFrom: String?) {
        var list = runADB(adbPath, args: ["devices", "-l"], timeoutSeconds: 4.0)
        guard list.status == 0 else { return (nil, false, nil, nil) }

        let hasUnauthorized = list.output.components(separatedBy: .newlines).contains { raw in
            let tokens = raw.trimmingCharacters(in: .whitespaces).split(whereSeparator: \.isWhitespace)
            return tokens.count >= 2 && tokens[1] == "unauthorized"
        }

        var candidates = parseADBDevices(list.output)

        // If no ADB device is attached yet, opportunistically connect over Wireless ADB if the Quest's Wi-Fi IP has port 5555 open.
        if candidates.isEmpty, !hasUnauthorized, let ip = knownWiFiIP, !ip.isEmpty, !ip.hasPrefix("fe80"),
           isTCPPortOpen(host: ip, port: 5555, timeoutMs: 450) {
            _ = runADB(adbPath, args: ["connect", "\(ip):5555"], timeoutSeconds: 3.0)
            list = runADB(adbPath, args: ["devices", "-l"], timeoutSeconds: 3.0)
            if list.status == 0 {
                candidates = parseADBDevices(list.output)
            }
        }

        // Prefer USB over Wireless ADB, and Quest hardware over generic Android devices.
        let sorted = candidates.sorted { lhs, rhs in
            if lhs.isQuest != rhs.isQuest { return lhs.isQuest && !rhs.isQuest }
            if lhs.transport != rhs.transport { return lhs.transport == .usb && rhs.transport != .usb }
            return false
        }
        guard let chosen = sorted.first else { return (nil, hasUnauthorized, nil, nil) }

        let dump = runADB(adbPath, args: ["-s", chosen.serial, "shell", "dumpsys", "package", "com.specialoperations.obeliskvr"], timeoutSeconds: 10.0)
        var versionCode: Int?
        var versionName: String?
        let confirmedNotInstalled = dump.status == 0 && dump.output.contains("Unable to find package")
        if dump.status == 0 && !confirmedNotInstalled {
            for line in dump.output.components(separatedBy: .newlines) {
                let t = line.trimmingCharacters(in: .whitespaces)
                if versionCode == nil, let range = t.range(of: "versionCode=") {
                    let rest = t[range.upperBound...].prefix(while: { $0.isNumber })
                    if let c = Int(rest) { versionCode = c }
                }
                if versionName == nil, let range = t.range(of: "versionName=") {
                    let val = String(t[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { versionName = val }
                }
                if versionCode != nil && versionName != nil { break }
            }
        }
        // If `dumpsys` timed out or returned inconclusive output (common when a Quest is dozing
        // over Wireless ADB), never misreport VRmin as "not installed" — that would flash a bogus
        // update badge until the next probe succeeds. Keep the previous snapshot if it matches,
        // or skip reporting until a clean probe completes.
        if !confirmedNotInstalled && versionCode == nil && versionName == nil {
            let preserved = (previousDevice?.serial == chosen.serial) ? previousDevice : nil
            return (preserved, false, nil, nil)
        }

        // When attached via USB, quietly record the headset's wlan0 IPv4 for future Wi-Fi ADB detection
        // and optionally switch out of MTP/File Transfer into USB-C CDC-NCM Ethernet for cable streaming.
        var detectedWiFiIP: String?
        var usbNcmFixedFrom: String?
        if chosen.transport == .usb {
            let ipRes = runADB(adbPath, args: ["-s", chosen.serial, "shell", "ip", "-4", "addr", "show", "wlan0"], timeoutSeconds: 2.0)
            if ipRes.status == 0, let range = ipRes.output.range(of: "inet ") {
                let candidate = ipRes.output[range.upperBound...].prefix(while: { $0.isNumber || $0 == "." })
                if candidate.split(separator: ".").count == 4 {
                    detectedWiFiIP = String(candidate)
                }
            }
            if autoFixUsbNcm && chosen.isQuest {
                usbNcmFixedFrom = ensureUsbNcm(adbPath: adbPath, serial: chosen.serial)
            }
        }

        return (
            VRminHeadsetDevice(
                serial: chosen.serial,
                modelName: chosen.model,
                transport: chosen.transport,
                installedVersionCode: versionCode,
                installedVersionName: versionName
            ),
            false,
            detectedWiFiIP,
            usbNcmFixedFrom
        )
    }

    /// Checks a USB-connected Quest's current USB gadget function (`svc usb getFunctions`).
    /// If Horizon OS left it in MTP/File Transfer (or `none`) instead of `ncm`, switches it
    /// to `ncm` (USB-C CDC-NCM Ethernet) so VRmin streams over the cable instead of Wi-Fi.
    nonisolated private static func ensureUsbNcm(adbPath: String, serial: String) -> String? {
        let cur = runADB(adbPath, args: ["-s", serial, "shell", "svc", "usb", "getFunctions"], timeoutSeconds: 2.0)
        guard cur.status == 0 else { return nil }
        let mode = cur.output.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if mode.contains("ncm") { return nil }
        let res = runADB(adbPath, args: ["-s", serial, "shell", "svc", "usb", "setFunctions", "ncm"], timeoutSeconds: 3.0)
        guard res.status == 0 else { return nil }
        return mode.isEmpty ? "none" : mode
    }

    private func startUsbNcmWatchdog() {
        guard !AppIdentity.isTestHost, autoFixUsbNcm, usbNcmWatchdogTask == nil else { return }
        usbNcmWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                guard !Task.isCancelled, let self else { break }
                if !self.isRunning || !self.autoFixUsbNcm { break }
                if !self.isUpdatingVRmin && !self.questConnectedViaUsb {
                    self.ensureUsbNcmAsync(force: false)
                }
            }
        }
    }

    private func stopUsbNcmWatchdog() {
        usbNcmWatchdogTask?.cancel()
        usbNcmWatchdogTask = nil
    }

    private func ensureUsbNcmAsync(force: Bool) {
        guard !AppIdentity.isTestHost, autoFixUsbNcm, !isUpdatingVRmin else { return }
        if !force && Date().timeIntervalSince(lastUsbNcmFixAt) < 15.0 { return }
        let dataDir = dataDirectory
        Task { [weak self] in
            let fixed = await Task.detached(priority: .utility) { () -> (String, String)? in
                guard let adbPath = Self.findADB(dataDir: dataDir) else { return nil }
                let list = Self.runADB(adbPath, args: ["devices", "-l"], timeoutSeconds: 2.5)
                guard list.status == 0 else { return nil }
                let usbQuests = Self.parseADBDevices(list.output).filter { $0.transport == .usb && $0.isQuest }
                guard let q = usbQuests.first else { return nil }
                if let from = Self.ensureUsbNcm(adbPath: adbPath, serial: q.serial) {
                    return (q.model, from)
                }
                return nil
            }.value
            guard let self, let (model, from) = fixed else { return }
            self.lastUsbNcmFixAt = Date()
            self.appendLog("[vr] Auto-switched \(model) USB mode from \(from) → ncm (USB-C Ethernet)")
        }
    }

    nonisolated private static func sideloadAPK(adbPath: String, serial: String, apkPath: String) -> (ok: Bool, error: String) {
        _ = runADB(adbPath, args: ["-s", serial, "shell", "am", "force-stop", "com.specialoperations.obeliskvr"], timeoutSeconds: 5.0)
        var res = runADB(adbPath, args: ["-s", serial, "install", "-r", "-g", "--no-streaming", apkPath], timeoutSeconds: 90.0)
        if res.status != 0 && res.output.localizedCaseInsensitiveContains("unknown option") {
            res = runADB(adbPath, args: ["-s", serial, "install", "-r", "-g", apkPath], timeoutSeconds: 90.0)
        }
        if res.status == 0 && res.output.contains("Success") {
            return (true, "")
        }
        let cleaned = res.output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .last ?? "adb exited with code \(res.status)"
        return (false, cleaned)
    }

    nonisolated private static func fetchLatestVRminRelease() async -> VRminReleaseInfo? {
        var request = URLRequest(url: vrminLatestReleaseAPI)
        request.timeoutInterval = 12
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Obelisk-FX", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tagName = root["tag_name"] as? String,
              let htmlURLString = root["html_url"] as? String,
              let htmlURL = URL(string: htmlURLString),
              let assets = root["assets"] as? [[String: Any]],
              let apkAsset = assets.first(where: { ($0["name"] as? String)?.lowercased().hasSuffix(".apk") == true }),
              let apkName = apkAsset["name"] as? String,
              let apkURLString = apkAsset["browser_download_url"] as? String,
              let apkURL = URL(string: apkURLString) else {
            return nil
        }

        let versionName = tagName.hasPrefix("v") || tagName.hasPrefix("V")
            ? String(tagName.dropFirst())
            : tagName
        let title = (root["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = (root["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let size = (apkAsset["size"] as? NSNumber)?.int64Value ?? 0
        let publishedDate: Date? = (root["published_at"] as? String).flatMap {
            ISO8601DateFormatter().date(from: $0)
        }

        return VRminReleaseInfo(
            tagName: tagName,
            versionName: versionName,
            title: (title?.isEmpty == false) ? title! : "Obelisk VR \(versionName)",
            releaseNotes: body,
            htmlURL: htmlURL,
            apkName: apkName,
            apkURL: apkURL,
            apkSizeBytes: size,
            publishedAt: publishedDate
        )
    }

    private func writeRendererPidFile(_ pid: Int32) {
        guard !AppIdentity.isTestHost else { return }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let file = dataDirectory.appendingPathComponent("renderer.pid")
        try? "\(pid)\n".write(to: file, atomically: true, encoding: .utf8)
    }

    private func clearRendererPidFile() {
        guard !AppIdentity.isTestHost else { return }
        let file = dataDirectory.appendingPathComponent("renderer.pid")
        try? FileManager.default.removeItem(at: file)
    }

    /// Terminates any stale `ObeliskVRRenderer` left behind by a previous crashed or force-quit
    /// Obelisk instance so the new renderer can bind TCP 9100 / 9002 and report live Quest status.
    private func terminateOrphanedRenderers() {
        guard !AppIdentity.isTestHost, rendererProcess == nil else { return }
        var signaled = false

        let pidFile = dataDirectory.appendingPathComponent("renderer.pid")
        if let raw = try? String(contentsOf: pidFile, encoding: .utf8),
           let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           pid > 1,
           kill(pid, 0) == 0 {
            _ = kill(pid, SIGTERM)
            signaled = true
        }

        let pkillAlvr = Process()
        pkillAlvr.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkillAlvr.arguments = ["-TERM", "-x", "ObeliskALVRBridge"]
        pkillAlvr.standardOutput = FileHandle.nullDevice
        pkillAlvr.standardError = FileHandle.nullDevice
        if (try? pkillAlvr.run()) != nil { pkillAlvr.waitUntilExit() }

        let pkillVd = Process()
        pkillVd.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkillVd.arguments = ["-TERM", "-x", "ObeliskVDBridge"]
        pkillVd.standardOutput = FileHandle.nullDevice
        pkillVd.standardError = FileHandle.nullDevice
        if (try? pkillVd.run()) != nil { pkillVd.waitUntilExit() }

        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-TERM", "-x", "ObeliskVRRenderer"]
        pkill.standardOutput = FileHandle.nullDevice
        pkill.standardError = FileHandle.nullDevice
        if (try? pkill.run()) != nil {
            pkill.waitUntilExit()
            if pkill.terminationStatus == 0 {
                signaled = true
            }
        }

        guard signaled else { return }
        for _ in 0..<10 {
            let check = Process()
            check.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            check.arguments = ["-x", "ObeliskVRRenderer"]
            check.standardOutput = FileHandle.nullDevice
            check.standardError = FileHandle.nullDevice
            if (try? check.run()) != nil {
                check.waitUntilExit()
                if check.terminationStatus != 0 { return }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let kill9 = Process()
        kill9.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        kill9.arguments = ["-KILL", "-x", "ObeliskVRRenderer"]
        kill9.standardOutput = FileHandle.nullDevice
        kill9.standardError = FileHandle.nullDevice
        if (try? kill9.run()) != nil {
            kill9.waitUntilExit()
        }
    }

    private func persistSteamVRPath() {
        guard !AppIdentity.isTestHost else { return }
        let file = dataDirectory.appendingPathComponent("steamvr-path.txt")
        if customSteamVRPath.isEmpty {
            try? FileManager.default.removeItem(at: file)
        } else {
            try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
            try? customSteamVRPath.write(to: file, atomically: true, encoding: .utf8)
        }
    }

    private static func readGlobalRenderScale(in dir: URL) -> Int? {
        let file = dir.appendingPathComponent("perfiles_juegos.json")
        guard let data = try? Data(contentsOf: file),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let global = root[""] as? [String: Any],
              let scale = global["scale"] as? Double else { return nil }
        let pct = Int((scale * 100.0).rounded())
        return (50...100).contains(pct) ? pct : nil
    }

    private func persistGlobalRenderScale(_ percent: Int) {
        guard !AppIdentity.isTestHost else { return }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let file = dataDirectory.appendingPathComponent("perfiles_juegos.json")
        var root = ((try? Data(contentsOf: file))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
        var global = (root[""] as? [String: Any]) ?? [:]
        global["scale"] = Double(percent) / 100.0
        root[""] = global
        if let data = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]) {
            try? data.write(to: file, options: .atomic)
        }
    }

    private func persistHeadsetHudToggle(_ on: Bool, bumpRev: Bool = true) {
        guard !AppIdentity.isTestHost else { return }
        var rev = defaults.integer(forKey: Keys.hudToggleRev)
        if bumpRev || rev == 0 {
            rev += 1
            defaults.set(rev, forKey: Keys.hudToggleRev)
        }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let file = dataDirectory.appendingPathComponent("hud-toggle.txt")
        try? "\(on ? 1 : 0)\t\(rev)\n".write(to: file, atomically: true, encoding: .utf8)
    }

    private func persistCableOnlyToggle(_ on: Bool, bumpRev: Bool = true) {
        guard !AppIdentity.isTestHost else { return }
        var rev = defaults.integer(forKey: Keys.cableOnlyRev)
        if bumpRev || rev == 0 {
            rev += 1
            defaults.set(rev, forKey: Keys.cableOnlyRev)
        }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let file = dataDirectory.appendingPathComponent("cable-only.txt")
        try? "\(on ? 1 : 0)\t\(rev)\n".write(to: file, atomically: true, encoding: .utf8)
    }

    private func persistPlayHeight(_ meters: Double, bumpRev: Bool = true) {
        guard !AppIdentity.isTestHost else { return }
        var rev = defaults.integer(forKey: Keys.playHeightRev)
        if bumpRev || rev == 0 {
            rev += 1
            defaults.set(rev, forKey: Keys.playHeightRev)
        }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let file = dataDirectory.appendingPathComponent("height-override.txt")
        let clean = meters > 0.5 ? meters : 0.0
        try? String(format: "%.2f\t%d\n", clean, rev).write(to: file, atomically: true, encoding: .utf8)
    }

    private func persistSpaceDrag(_ mode: VRSpaceDragMode, bumpRev: Bool = true, bumpReset: Bool = false) {
        guard !AppIdentity.isTestHost else { return }
        var rev = defaults.integer(forKey: Keys.spaceDragRev)
        if bumpRev || rev == 0 {
            rev += 1
            defaults.set(rev, forKey: Keys.spaceDragRev)
        }
        var resetRev = defaults.integer(forKey: Keys.spaceDragResetRev)
        if bumpReset {
            resetRev += 1
            defaults.set(resetRev, forKey: Keys.spaceDragResetRev)
        }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let file = dataDirectory.appendingPathComponent("space-drag.txt")
        try? "\(mode.rawValue)\t\(rev)\t\(resetRev)\n".write(to: file, atomically: true, encoding: .utf8)
    }

    func resetSpaceDragPosition() {
        persistSpaceDrag(spaceDragMode, bumpRev: false, bumpReset: true)
    }

    private func persistStreamTuning(bumpRev: Bool = true) {
        guard !AppIdentity.isTestHost else { return }
        var rev = defaults.integer(forKey: Keys.streamTuningRev)
        if bumpRev || rev == 0 {
            rev += 1
            defaults.set(rev, forKey: Keys.streamTuningRev)
        }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let file = dataDirectory.appendingPathComponent("stream-tuning.txt")
        let line = "\(videoTransport.rawValue)\t\(adaptiveBitrate ? 1 : 0)\t\(displayLockPacing ? 1 : 0)\t\(desktopSharpening ? 1 : 0)\t\(rev)\t\(headsetUpscale ? 1 : 0)\n"
        try? line.write(to: file, atomically: true, encoding: .utf8)
    }

    private func persistRecordingConfig(bumpRev: Bool = true, command: String? = nil) {
        guard !AppIdentity.isTestHost else { return }
        var rev = defaults.integer(forKey: Keys.recRev)
        if bumpRev || rev == 0 {
            rev += 1
            defaults.set(rev, forKey: Keys.recRev)
        }
        var cmdRev = defaults.integer(forKey: Keys.recCmdRev)
        if command != nil {
            cmdRev += 1
            defaults.set(cmdRev, forKey: Keys.recCmdRev)
        }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        var obj: [String: Any] = [
            "res": recordingResolution.rawValue,
            "fps": recordingFps.rawValue,
            "mbps": recordingMbps,
            "view": recordingView.rawValue,
            "codec": recordingCodec.rawValue,
            "audio": recordingGameAudio,
            "mic": recordingMicAudio,
            "hud": recordingHudOverlay,
            "dir": recordingSaveDir,
            "rev": rev,
            "cmdRev": cmdRev
        ]
        if let command {
            obj["cmd"] = command
        }
        let file = dataDirectory.appendingPathComponent("recording-config.json")
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) {
            try? data.write(to: file, options: .atomic)
        }
    }

    private func persistOverlayConfig(bumpRev: Bool = true) {
        // The renderer has already written a complete snapshot for a headset update.
        // Rewriting it once per property can overwrite newer Quick Settings changes.
        guard !AppIdentity.isTestHost, !syncingFromQuest else { return }
        var rev = defaults.integer(forKey: Keys.overlayRev)
        if bumpRev || rev == 0 {
            rev += 1
            defaults.set(rev, forKey: Keys.overlayRev)
        }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let obj: [String: Any] = [
            "enabled": overlayEnabled,
            "watchEnabled": overlayWatchEnabled,
            "watchHand": overlayWatchHand.rawValue,
            "shortcut": overlayShortcut.rawValue,
            "opacity": overlayOpacity,
            "curve": overlayCurve.rawValue,
            "deskAudio": overlayDeskAudio.rawValue,
            "notifications": overlayNotifications,
            "rev": rev
        ]
        let file = dataDirectory.appendingPathComponent("overlay-config.json")
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) {
            try? data.write(to: file, options: .atomic)
        }
    }

    // MARK: ALVR Discovery & Control

    func startALVRDiscovery() {
        guard !AppIdentity.isTestHost else { return }
        if alvrBrowser == nil {
            alvrBrowser = ALVRBonjourBrowser { [weak self] name, hostname, ip in
                Task { @MainActor [weak self] in
                    self?.recordALVRDiscovery(name: name, hostname: hostname, ip: ip)
                }
            }
        }
        alvrBrowser?.start()
    }

    func stopALVRDiscovery() {
        alvrBrowser?.stop()
        alvrDiscoveredDevices.removeAll()
    }

    private func recordALVRDiscovery(name: String, hostname: String, ip: String) {
        let dev = VRALVRDevice(id: ip, name: name.isEmpty ? "ALVR Headset" : name, hostname: hostname, ip: ip, lastSeen: Date())
        if let idx = alvrDiscoveredDevices.firstIndex(where: { $0.ip == ip }) {
            alvrDiscoveredDevices[idx] = dev
        } else {
            alvrDiscoveredDevices.append(dev)
        }
        if alvrEnabled && alvrAutoConnect && isRunning && !alvrConnected {
            alvrConnect(ip: ip, hostname: hostname)
        }
    }

    func alvrConnect(ip: String, hostname: String = "visionpro.client.alvr") {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        alvrError = nil
        if !alvrEnabled { alvrEnabled = true }
        if !isRunning { startServer() }
        writeALVRCommand(["type": "connect", "ip": trimmed, "hostname": hostname])
    }

    func alvrDisconnect() {
        writeALVRCommand(["type": "disconnect"])
    }

    private func writeALVRCommand(_ obj: [String: Any]) {
        guard !AppIdentity.isTestHost else { return }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        var payload = obj
        alvrCommandRev += 1
        payload["rev"] = alvrCommandRev
        let file = dataDirectory.appendingPathComponent("alvr-connect.json")
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
            try? data.write(to: file, options: .atomic)
        }
    }

    // MARK: Virtual Desktop Control

    func vdStartPairing() {
        vdError = nil
        if !vdEnabled { vdEnabled = true }
        if isRunning {
            writeVDCommand(["type": "pair", "on": true])
        } else {
            vdPendingPair = true
            startServer()
        }
    }

    func vdDisconnect() {
        writeVDCommand(["type": "disconnect"])
    }

    func vdSwitchSource(_ mode: String) {
        writeVDCommand(["type": "set_source", "mode": mode == "vr" ? "vr" : "desktop"])
    }

    private func writeVDCommand(_ obj: [String: Any]) {
        guard !AppIdentity.isTestHost else { return }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        var payload = obj
        vdCommandRev += 1
        payload["rev"] = vdCommandRev
        let file = dataDirectory.appendingPathComponent("vd-command.json")
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
            try? data.write(to: file, options: .atomic)
        }
    }

    func startRecording() {
        recordingError = nil
        persistRecordingConfig(bumpRev: false, command: "start")
    }

    func stopRecording() {
        persistRecordingConfig(bumpRev: false, command: "stop")
    }

    func toggleRecording() {
        if isRecording { stopRecording() } else { startRecording() }
    }

    func chooseRecordingFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: resolvedRecordingSaveDir)
        panel.message = "Choose the folder where VR gameplay recordings (.mp4) will be saved."
        panel.prompt = "Choose Folder"
        if panel.runModal() == .OK, let url = panel.url {
            recordingSaveDir = url.path
        }
    }

    func resetRecordingFolder() {
        recordingSaveDir = ""
    }

    func openRecordingFolder() {
        let dir = resolvedRecordingSaveDir
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: dir))
    }

    func revealLastRecording() {
        guard !lastRecordingPath.isEmpty, FileManager.default.fileExists(atPath: lastRecordingPath) else {
            openRecordingFolder()
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: lastRecordingPath)])
    }

    private func persistFaceTrackingToggle(_ on: Bool) {
        guard !AppIdentity.isTestHost else { return }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let file = dataDirectory.appendingPathComponent("ft-toggle.txt")
        try? "\(on ? 1 : 0)\n".write(to: file, atomically: true, encoding: .utf8)
    }

    private func persistTongueCalActive(_ on: Bool) {
        guard !AppIdentity.isTestHost else { return }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let file = dataDirectory.appendingPathComponent("tongue-cal-active.txt")
        try? "\(on ? 1 : 0)\n".write(to: file, atomically: true, encoding: .utf8)
    }

    private func persistQuestMicToggle(_ on: Bool) {
        guard !AppIdentity.isTestHost else { return }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let file = dataDirectory.appendingPathComponent("mic-toggle.txt")
        try? "\(on ? 1 : 0)\n".write(to: file, atomically: true, encoding: .utf8)
    }

    static func vdSpacewarpEnvValue(for mode: VRFrameGenMode) -> String {
        switch mode {
        case .off: "off"
        case .autoFill: "headset"
        case .spaceWarp: "on"
        case .macOpticalFlow: "off"
        }
    }

    private func persistHideDesktopWindowToggle(_ on: Bool) {
        guard !AppIdentity.isTestHost else { return }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let file = dataDirectory.appendingPathComponent("hide-desktop-window.txt")
        try? "\(on ? 1 : 0)\n".write(to: file, atomically: true, encoding: .utf8)
    }

    private func persistDxmtMsaaDiscardToggle(_ on: Bool) {
        guard !AppIdentity.isTestHost else { return }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let file = dataDirectory.appendingPathComponent("msaa-discard-toggle.txt")
        try? "\(on ? 1 : 0)\n".write(to: file, atomically: true, encoding: .utf8)
    }

    static let micDriverInstallPath = "/Library/Audio/Plug-Ins/HAL/ObeliskVRMic.driver"
    static let legacyMicDriverInstallPath = "/Library/Audio/Plug-Ins/HAL/VRminMic.driver"

    var bundledMicDriverPath: String? {
        guard let res = Bundle.main.resourceURL else { return nil }
        let driver = res.appendingPathComponent("VRRuntime/ObeliskVRMic.driver")
        return FileManager.default.fileExists(atPath: driver.path) ? driver.path : nil
    }

    func refreshMicDriverStatus() {
        micDriverInstalled = FileManager.default.fileExists(atPath: Self.micDriverInstallPath)
            || FileManager.default.fileExists(atPath: Self.legacyMicDriverInstallPath)
    }

    /// Installs (or removes) the bundled `ObeliskVRMic.driver` CoreAudio HAL plugin into
    /// `/Library/Audio/Plug-Ins/HAL/` using macOS's native administrator authorization prompt
    /// and restarts `coreaudiod` so the `Obelisk VR Mic` input device appears immediately.
    func installMicDriver(remove: Bool = false) {
        guard !isInstallingMicDriver else { return }
        if !remove && bundledMicDriverPath == nil {
            micDriverError = "ObeliskVRMic.driver is missing from this Obelisk bundle."
            return
        }
        isInstallingMicDriver = true
        micDriverError = nil
        let src = bundledMicDriverPath ?? ""
        let dest = Self.micDriverInstallPath
        let shellCmd: String
        if remove {
            shellCmd = "rm -rf '\(dest)' && (killall coreaudiod 2>/dev/null || launchctl kickstart -k system/com.apple.audio.coreaudiod 2>/dev/null || true)"
        } else {
            let escapedSrc = src.replacingOccurrences(of: "'", with: "'\\''")
            shellCmd = "rm -rf '\(dest)' && cp -R '\(escapedSrc)' '\(dest)' && chown -R root:wheel '\(dest)' && chmod -R go-w '\(dest)' && (killall coreaudiod 2>/dev/null || launchctl kickstart -k system/com.apple.audio.coreaudiod 2>/dev/null || true)"
        }
        let appleScript = "do shell script \"\(shellCmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"

        Task {
            let status: Int32 = await Task.detached(priority: .userInitiated) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                p.arguments = ["-e", appleScript]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                do {
                    try p.run()
                    p.waitUntilExit()
                    return p.terminationStatus
                } catch {
                    return -1
                }
            }.value
            if status == 0 {
                // Give coreaudiod ~1.5s to reload the HAL plugin before refreshing status
                try? await Task.sleep(for: .milliseconds(1500))
                self.refreshMicDriverStatus()
                self.persistQuestMicToggle(self.useQuestMic)
            } else {
                self.micDriverError = remove
                    ? "Could not remove Obelisk VR Mic driver (authorization cancelled)."
                    : "Could not install Obelisk VR Mic driver (authorization cancelled)."
            }
            self.isInstallingMicDriver = false
        }
    }

    private func persistSlimeVRToggle(_ on: Bool) {
        guard !AppIdentity.isTestHost else { return }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let file = dataDirectory.appendingPathComponent("slimevr-toggle.txt")
        try? "\(on ? 1 : 0)\n".write(to: file, atomically: true, encoding: .utf8)
    }

    private func persistFrameGenMode(_ mode: VRFrameGenMode, bumpRev: Bool = true) {
        guard !AppIdentity.isTestHost else { return }
        var rev = defaults.integer(forKey: Keys.frameGenRev)
        if bumpRev || rev == 0 {
            rev += 1
            defaults.set(rev, forKey: Keys.frameGenRev)
        }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let file = dataDirectory.appendingPathComponent("framegen-toggle.txt")
        try? "\(mode.rawValue)\t\(rev)\n".write(to: file, atomically: true, encoding: .utf8)
    }

    private func updateFoveation(from envValue: String, ignorePlaceholderWhenOff: Bool = false) {
        if let suffix = VRFoveation.centerSuffix(from: envValue) {
            foveationCenterSuffix = suffix
            defaults.set(suffix, forKey: Keys.foveationCenter)
        } else if ignorePlaceholderWhenOff && foveation == .off {
            // Never let a stale placeholder per-game profile ("2,1,0.5,0.5,0.5") silently re-enable foveation.
            return
        }
        foveation = VRFoveation.from(envValue: envValue)
    }

    /// Records the detected Meta Quest headset model and automatically applies its native per-eye display
    /// resolution when the user has not explicitly picked a custom override (or has selected the Native preset).
    private func handleDetectedHeadsetModel(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let pretty = Self.prettyModelName(trimmed)
        guard let native = Self.nativeResolution(forModel: trimmed) ?? Self.nativeResolution(forModel: pretty) else { return }
        if detectedHeadsetModel != pretty {
            detectedHeadsetModel = pretty
            defaults.set(pretty, forKey: Keys.lastDetectedHeadsetModel)
        }
        let userChose = defaults.bool(forKey: Keys.userChoseEyeResolution)
        guard preset == .native || (!userChose && !isBaseAppleSilicon) else { return }
        if eye != native.resolution.width || eyeH != native.resolution.height {
            applyingPreset = true
            eye = native.resolution.width
            eyeH = native.resolution.height
            if !userChose { preset = .native }
            applyingPreset = false
            appendLog("[vr] Detected \(pretty) — using native resolution \(native.resolution.label) per eye")
            if isRunning && !gameStreaming {
                restartServer()
            }
        }
    }

    private func startNetworkBridge() {
        let hostName = (Host.current().localizedName ?? "Mac").replacingOccurrences(of: "\"", with: "")
        let handlers = VRNetworkBridge.Handlers(
            onWakeRequest: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.isRunning else { return }
                    self.appendLog("Quest requested connection — starting VR renderer")
                    self.startServer()
                }
            },
            onSettingsUpdate: { [weak self] eye, eyeH, fps, mbps, codec, audio, fov in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.applyingPreset = true
                    if let codec, let c = VRCodec(rawValue: codec) { self.codec = c }
                    if let eye, (512...2560).contains(eye) {
                        self.eye = eye
                        let resolvedH = eyeH.flatMap { (512...2560).contains($0) ? $0 : nil } ?? eye
                        self.eyeH = resolvedH
                        let matchesNative = VREyeResolution(width: eye, height: resolvedH) == self.detectedHeadsetNative?.resolution
                        self.defaults.set(!matchesNative, forKey: Keys.userChoseEyeResolution)
                    }
                    if let fps, Self.fpsOptions.contains(fps) { self.fps = fps }
                    if let mbps, (10...500).contains(mbps) {
                        if mbps > self.codec.maxBitrateMbps && codec == nil {
                            self.codec = .h264
                        }
                        self.mbps = mbps
                    }
                    if let audio, let a = VRAudioRouting(rawValue: audio) { self.audioRouting = a }
                    if let fov { self.updateFoveation(from: fov) }
                    let native = self.effectiveNativeResolution
                    let matched = VRQualityPreset.allCases.first { p in
                        guard let params = p.parameters(native: native) else { return false }
                        return params.eye == self.eye && params.eyeH == self.eyeH && params.fps == self.fps
                            && params.mbps == self.mbps && params.foveation == self.foveation
                    } ?? .custom
                    self.preset = matched
                    self.applyingPreset = false
                    if self.isRunning { self.restartServer() }
                }
            },
            onPrefUpdate: { [weak self] hud, frameGen, cableOnly, mic, height, spaceDrag in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.syncingFromQuest = true
                    defer { self.syncingFromQuest = false }
                    if let hud, self.showHeadsetHud != hud {
                        self.showHeadsetHud = hud
                    }
                    if let frameGen, let mode = VRFrameGenMode(rawValue: frameGen), self.frameGenMode != mode {
                        self.frameGenMode = mode
                    }
                    if let cableOnly, self.cableOnly != cableOnly {
                        self.cableOnly = cableOnly
                    }
                    if let mic, self.useQuestMic != mic {
                        self.useQuestMic = mic
                    }
                    if let height {
                        let snapped = Self.snapPlayHeight(height)
                        if abs(self.playHeightM - snapped) > 0.005 {
                            self.playHeightM = snapped
                        }
                    }
                    if let spaceDrag, let mode = VRSpaceDragMode(rawValue: spaceDrag), self.spaceDragMode != mode {
                        self.spaceDragMode = mode
                    }
                }
            },
            onTuningPrefUpdate: { [weak self] transport, abr, displayLock, deskSharpen in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.syncingFromQuest = true
                    defer { self.syncingFromQuest = false }
                    if let transport, let mode = VRVideoTransport(rawValue: transport.lowercased()), self.videoTransport != mode {
                        self.videoTransport = mode
                    }
                    if let abr, self.adaptiveBitrate != abr {
                        self.adaptiveBitrate = abr
                    }
                    if let displayLock, self.displayLockPacing != displayLock {
                        self.displayLockPacing = displayLock
                    }
                    if let deskSharpen, self.desktopSharpening != deskSharpen {
                        self.desktopSharpening = deskSharpen
                    }
                }
            },
            onLinkTelemetry: { [weak self] telemetry in
                Task { @MainActor [weak self] in
                    self?.linkTelemetry = telemetry
                }
            },
            onGameConfigUpdate: { [weak self] scale in
                Task { @MainActor [weak self] in
                    guard let self, let scale, (50...100).contains(scale) else { return }
                    if self.renderScale != scale {
                        self.renderScale = scale
                    }
                }
            },
            onPlayGameWithQuality: { [weak self] id, eye, eyeH, fps, mbps, fov in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.applyingPreset = true
                    self.eye = eye
                    self.eyeH = eyeH.flatMap { (512...2560).contains($0) ? $0 : nil } ?? eye
                    self.fps = fps
                    self.mbps = mbps
                    self.updateFoveation(from: fov, ignorePlaceholderWhenOff: true)
                    self.applyingPreset = false
                    self.pendingLaunchAfterRestart = id
                    self.restartServer()
                }
            },
            onLaunchGame: { [weak self] id in
                Task { @MainActor [weak self] in
                    self?.onRequestLaunch?(id)
                }
            },
            onQuitGame: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.onRequestQuit?()
                }
            },
            onQuestPeer: { [weak self] ip, deviceName, isUsb in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.questConnectedViaUsb = isUsb
                    if self.isRunning && !self.questConnected {
                        self.questConnected = true
                    }
                    if !isUsb && !ip.isEmpty && !ip.hasPrefix("fe80") {
                        self.defaults.set(ip, forKey: Keys.lastQuestWiFiIP)
                    }
                    if !deviceName.isEmpty {
                        self.handleDetectedHeadsetModel(deviceName)
                    }
                    if self.adbQuestDevice == nil {
                        self.refreshVRminStatus()
                    }
                }
            },
            onQuestHello: { [weak self] ver, code, model in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.isRunning && !self.questConnected {
                        self.questConnected = true
                    }
                    let pretty = Self.prettyModelName(model)
                    self.liveWiFiQuestDevice = VRminHeadsetDevice(
                        serial: "wifi-app",
                        modelName: pretty,
                        transport: .wifiApp,
                        installedVersionCode: code > 0 ? code : nil,
                        installedVersionName: ver
                    )
                    self.handleDetectedHeadsetModel(model)
                    // If a Wi-Fi self-update was in progress and the headset just reconnected on the new version, mark succeeded!
                    if let latest = self.latestVRminRelease,
                       !Self.isNewerVRminVersion(latest.versionName, thanInstalledName: ver, installedCode: code > 0 ? code : nil) {
                        switch self.vrminUpdatePhase {
                        case .downloading, .installing, .awaitingHeadsetConfirm:
                            self.dismissedVRminTag = ""
                            self.defaults.removeObject(forKey: Keys.dismissedVRminTag)
                            self.vrminUpdatePhase = .succeeded(version: ver)
                        default:
                            break
                        }
                    }
                    self.refreshVRminStatus()
                }
            },
            onQuestUpdateStatus: { [weak self] state, pct, ver, msg in
                Task { @MainActor [weak self] in
                    self?.handleWiFiUpdateStatus(state: state, pct: pct, ver: ver, msg: msg)
                }
            },
            onTongueSample: { [weak self] sample in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if !self.expandedTongueActive { self.expandedTongueActive = true }
                    if self.tongueWizardOpen {
                        self.tongueTelemetry = sample
                    }
                }
            },
            onTongueCalDone: { [weak self] ok, sepX, sepY, msg in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.reloadTongueCalibration()
                    self.tongueCalLastOk = ok
                    if ok {
                        self.tongueCalLastMessage = String(format: "Personalized stereo model saved (L/R sep %.2f · U/D sep %.2f). Move your tongue to test!", sepX, sepY)
                    } else {
                        self.tongueCalLastMessage = msg ?? "Calibration failed — camera frames stopped arriving."
                    }
                    self.tongueCalResultNonce += 1
                }
            },
            onRecordingUpdate: { [weak self] u in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isRecording = u.active
                    self.recordingElapsedSec = u.elapsed
                    if let lastFile = u.lastFile, !lastFile.isEmpty {
                        self.lastRecordingPath = lastFile
                    }
                    if let err = u.error, !err.isEmpty {
                        self.recordingError = err
                    } else if u.active || (u.lastFile?.isEmpty == false) {
                        self.recordingError = nil
                    }
                    let curRev = self.defaults.integer(forKey: Keys.recRev)
                    if u.rev > curRev {
                        self.defaults.set(u.rev, forKey: Keys.recRev)
                    }
                    self.syncingFromQuest = true
                    defer { self.syncingFromQuest = false }
                    if let r = u.res, let mode = VRRecordingResolution(rawValue: r), self.recordingResolution != mode {
                        self.recordingResolution = mode
                    }
                    if let f = u.fps, let mode = VRRecordingFPS(rawValue: f), self.recordingFps != mode {
                        self.recordingFps = mode
                    }
                    if let m = u.mbps, m >= 10 && m <= 80, self.recordingMbps != m {
                        self.recordingMbps = m
                    }
                    if let v = u.view, let mode = VRRecordingView(rawValue: v), self.recordingView != mode {
                        self.recordingView = mode
                    }
                    if let c = u.codec, let mode = VRCodec(rawValue: c), self.recordingCodec != mode {
                        self.recordingCodec = mode
                    }
                    if let a = u.audio, self.recordingGameAudio != a {
                        self.recordingGameAudio = a
                    }
                    if let mc = u.mic, self.recordingMicAudio != mc {
                        self.recordingMicAudio = mc
                    }
                    if let hd = u.hud, self.recordingHudOverlay != hd {
                        self.recordingHudOverlay = hd
                    }
                }
            },
            onOverlayUpdate: { [weak self] w in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let curRev = self.defaults.integer(forKey: Keys.overlayRev)
                    guard w.rev == 0 || w.rev >= curRev else { return }
                    if w.rev > curRev {
                        self.defaults.set(w.rev, forKey: Keys.overlayRev)
                    }
                    self.syncingFromQuest = true
                    defer { self.syncingFromQuest = false }
                    if let en = w.enabled, self.overlayEnabled != en { self.overlayEnabled = en }
                    if let we = w.watchEnabled, self.overlayWatchEnabled != we { self.overlayWatchEnabled = we }
                    if let wh = w.watchHand, let hand = VROverlayWatchHand(rawValue: wh), self.overlayWatchHand != hand {
                        self.overlayWatchHand = hand
                    }
                    if let sc = w.shortcut, let mode = VROverlayShortcut(rawValue: sc), self.overlayShortcut != mode {
                        self.overlayShortcut = mode
                    }
                    if let op = w.opacity, op >= 50 && op <= 100, self.overlayOpacity != op {
                        self.overlayOpacity = op
                    }
                    if let cv = w.curve, let mode = VROverlayCurvature(rawValue: cv), self.overlayCurve != mode {
                        self.overlayCurve = mode
                    }
                    if let da = w.deskAudio, let mode = VROverlayDeskAudio(rawValue: da), self.overlayDeskAudio != mode {
                        self.overlayDeskAudio = mode
                    }
                }
            },
            onALVRUpdate: { [weak self] ev in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch ev.event {
                    case "discovered":
                        if let ip = ev.ip, !ip.isEmpty {
                            self.recordALVRDiscovery(name: ev.displayName ?? "ALVR Headset", hostname: ev.hostname ?? "client.alvr", ip: ip)
                        }
                    case "connected":
                        self.alvrConnected = true
                        self.alvrDisplayName = ev.displayName ?? "Apple Vision Pro"
                        self.alvrPeerIP = ev.ip ?? ""
                        self.alvrError = nil
                    case "disconnected":
                        self.alvrConnected = false
                        self.alvrBatteryPct = nil
                    case "battery":
                        if let pct = ev.pct { self.alvrBatteryPct = pct }
                        if let pl = ev.plugged { self.alvrBatteryPlugged = pl }
                    case "error":
                        self.alvrError = ev.message
                    default:
                        break
                    }
                }
            },
            onVDUpdate: { [weak self] ev in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch ev.event {
                    case "listening":
                        if let enc = ev.encrypted { self.vdEncrypted = enc }
                        if let pair = ev.pairing { self.vdPairing = pair }
                        self.vdError = nil
                    case "pairing":
                        if let pair = ev.pairing { self.vdPairing = pair }
                    case "connected":
                        self.vdConnected = true
                        self.vdDisplayName = ev.displayName ?? "Virtual Desktop Headset"
                        self.vdPeerIP = ev.ip ?? ""
                        self.vdCodec = ev.codec ?? ""
                        self.vdSourceMode = ev.source ?? "desktop"
                        self.vdPermissionHint = nil
                        if let enc = ev.encrypted { self.vdEncrypted = enc }
                        self.vdPairing = false
                        self.vdError = nil
                        let codecLabel = self.vdCodec.isEmpty ? self.codec.rawValue.uppercased() : self.vdCodec.uppercased()
                        let modeLabel = self.vdSourceMode == "vr" ? "VR" : "Desktop"
                        self.appendLog("[vd] Connected: \(self.vdDisplayName) (\(self.vdPeerIP)) · \(codecLabel) · \(modeLabel) mode")
                    case "source":
                        if let src = ev.source, !src.isEmpty {
                            self.vdSourceMode = src
                            self.appendLog("[vd] Streaming mode -> \(src == "vr" ? "VR" : "Desktop")")
                        }
                    case "permission":
                        if ev.permission == "screen_recording" {
                            self.vdPermissionHint = "Grant Screen Recording access in System Settings > Privacy & Security > Screen & System Audio Recording so Obelisk can stream your macOS desktop."
                        } else if ev.permission == "accessibility" {
                            self.vdPermissionHint = "Grant Accessibility access in System Settings > Privacy & Security > Accessibility so Quest pointer and keyboard input control macOS."
                        }
                        if let hint = self.vdPermissionHint {
                            self.appendLog("[vd] \(hint)")
                        }
                    case "disconnected":
                        self.vdConnected = false
                        self.vdSourceMode = ""
                        self.vdPermissionHint = nil
                        if !self.questConnected {
                            self.statsLine = ""
                        }
                    case "offer_refused":
                        self.vdError = "Unpaired headset tried to connect. Click Pair New Headset and reconnect from Virtual Desktop."
                    case "error":
                        self.vdError = ev.message
                        if let msg = ev.message, !msg.isEmpty {
                            self.appendLog("[vd] Error: \(msg)")
                        }
                    case "stats":
                        if let src = ev.source, !src.isEmpty {
                            self.vdSourceMode = src
                        }
                        if self.vdConnected && !self.questConnected {
                            let codecLabel = (ev.codec ?? (self.vdCodec.isEmpty ? self.codec.rawValue : self.vdCodec)).uppercased()
                            let streams = ev.streams ?? 2
                            let mbps = ev.mbps ?? 0
                            let trkHz = Int((ev.trackingHz ?? 0).rounded())
                            let avgMs = ev.sendMsAvg ?? 0
                            let dropped = ev.dropped ?? 0
                            if self.vdSourceMode == "desktop" {
                                self.statsLine = String(
                                    format: "VD Desktop %@ %dx · %.1f Mbps · send %.1f ms · %d drop",
                                    codecLabel, streams, mbps, avgMs, dropped
                                )
                            } else {
                                self.statsLine = String(
                                    format: "VD VR %@ %dx · %d poses/s · %.1f Mbps · send %.1f ms · %d drop",
                                    codecLabel, streams, trkHz, mbps, avgMs, dropped
                                )
                            }
                            self.audioOK = (ev.audioPkts ?? 0) > 0 && (ev.audioDrops ?? 0) == 0
                        }
                    default:
                        break
                    }
                }
            }
        )
        let bridge = VRNetworkBridge(macName: hostName, handlers: handlers)
        bridge.start()
        networkBridge = bridge
    }

    private func ingest(_ text: String) {
        let combined = (partialOutput + text).replacingOccurrences(of: "\r", with: "\n")
        var lines = combined.components(separatedBy: "\n")
        partialOutput = lines.removeLast()
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            handleRendererLine(line)
        }
    }

    private func handleRendererLine(_ line: String) {
        if let range = line.range(of: "[emparejar] ") {
            let parts = line[range.upperBound...].split(separator: " ", maxSplits: 2).map(String.init)
            if parts.first == "CODIGO", parts.count >= 2 {
                pairCode = parts[1]
                pairDevice = parts.count > 2 ? parts[2] : "Quest"
            } else if parts.first == "LISTO" || parts.first == "VENCIDO" {
                pairCode = nil
            }
            appendLog(line)
            return
        }
        if line.contains("[+] Quest conectado") || line.contains("[quest] App del Quest conectada") {
            questConnected = true
        } else if line.contains("[-] Quest desconectado") || line.contains("[quest] App del Quest desconectada") {
            questConnected = false
            liveWiFiQuestDevice = nil
            gameStreaming = false
            faceTrackingActive = false
            expandedTongueActive = false
        } else if line.contains("[vrcft] Quest Pro Eye & Face Tracking active") {
            faceTrackingActive = true
        } else if line.contains("[vrcft] Rooted Quest Pro Expanded Tongue Tracking active") {
            expandedTongueActive = true
        } else if line.contains("[juego] Primer cuadro recibido") {
            gameStreaming = true
        } else if line.hasPrefix("Quest ") && line.contains("poses/s") {
            if !questConnected { questConnected = true }
            statsLine = line
            audioOK = line.contains("sonido OK")
            return
        }
        appendLog(line)
    }

    private func appendLog(_ line: String) {
        logs.append(line)
        if logs.count > 400 {
            logs.removeFirst(logs.count - 400)
        }
    }
}
