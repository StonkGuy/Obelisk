import Foundation

/// The Mac a report says games ran on.
struct MacHardware: Equatable {
    /// As `Apple M2 Pro`.
    let chip: String
    /// As `Mac14,12`.
    let model: String
    /// As `27.0`, or `27.0.1` once patched.
    let macOSVersion: String

    /// True on base Apple Silicon chips (non-Pro/Max/Ultra, <= 12 GPU cores).
    var isBaseAppleSilicon: Bool {
        Self.isBaseAppleSilicon(chip: chip, gpuCores: nil)
    }

    static func isBaseAppleSilicon(chip: String, gpuCores: Int?) -> Bool {
        let lower = chip.lowercased()
        if lower.contains("pro") || lower.contains("max") || lower.contains("ultra") {
            return false
        }
        if lower.contains("apple m1") || lower.contains("apple m2") || lower.contains("apple m3") || lower.contains("apple m4") || lower.contains("apple m5") {
            if let cores = gpuCores, cores > 12 { return false }
            return true
        }
        if lower.contains("apple"), let cores = gpuCores, cores > 0 {
            return cores <= 10
        }
        return false
    }

    static let current: MacHardware = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return MacHardware(
            chip: sysctlString("machdep.cpu.brand_string") ?? "Apple",
            model: sysctlString("hw.model") ?? "Mac",
            macOSVersion: version.patchVersion == 0
                ? "\(version.majorVersion).\(version.minorVersion)"
                : "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        )
    }()

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}
