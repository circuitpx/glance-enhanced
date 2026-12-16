//
//  AppleSiliconProfile.swift
//  glance
//
//  Runtime Apple Silicon hardware tier profiling via `machdep.cpu.brand_string` and unified memory size.
//  Drives chip-adaptive pipeline tuning (Phase 1) and future default model selection (Phase 2) without
//  splitting the app binary or update channel.
//

import CoreGraphics
import Darwin
import Foundation

nonisolated enum MacChipTier: String, Sendable {
    case baseM1        // M1 Air / 13" Pro / Mini / iMac (11 TOPS ANE, 7-8 core GPU)
    case baseM2        // M2 Air / 13" Pro / Mini
    case m1OrM2ProMax  // M1/M2 Pro, Max, Ultra
    case m3OrNewer     // M3, M4, M5, M6+
    case unknown
}

nonisolated struct AppleSiliconProfile: Sendable {
    static let current = AppleSiliconProfile()

    let brandString: String
    let tier: MacChipTier
    let physicalMemoryGB: Int

    /// True on base M1 (especially 8 GB M1 MacBook Air) where 1st-gen ANE + 68 GB/s memory bandwidth are tightest.
    var isConstrainedM1: Bool { tier == .baseM1 }

    /// True on base M1 or base M2 — candidates for defaulting fresh installs to MobileFaceNet (`w600k_mbf`) in Phase 2.
    var prefersLightweightModel: Bool { tier == .baseM1 || tier == .baseM2 }

    /// Native glare crop cap for `CameraManager.renderCrop`: 192px on base M1 (~55% fewer pixels while preserving screen sheen),
    /// 224px on M2+ (still ~40% fewer pixels than 288px with full glare fidelity).
    var glareMaxEdge: CGFloat { isConstrainedM1 ? 192 : 224 }

    /// On base M1's 1st-gen 11 TOPS ANE, run ArcFace and Dual Anti-Spoof sequentially (keeping BOTH anti-spoof models active)
    /// so they don't thrash the single ANE queue concurrently while Glare runs in parallel on CPU.
    var serializeANEOnScan: Bool { isConstrainedM1 }

    /// Disable offscreen `CIGaussianBlur` pass on the 7-core M1 GPU during lock-screen notch transitions.
    var disableScanBlurFilter: Bool { isConstrainedM1 }

    private init() {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: max(size, 1))
        if size > 0, sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0) == 0 {
            self.brandString = String(cString: buffer)
        } else {
            self.brandString = "Unknown"
        }

        self.physicalMemoryGB = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024))
        self.tier = Self.classify(brandString: self.brandString)
    }

    /// Exposed internally for unit testing chip classification across M1–M6+ brand strings.
    static func classify(brandString: String) -> MacChipTier {
        let lower = brandString.lowercased()
        let isProMaxUltra = lower.contains("pro") || lower.contains("max") || lower.contains("ultra")

        // Dynamically extract numeric generation after "apple m" (e.g. "apple m1", "apple m5", "apple m6").
        if let range = lower.range(of: "apple m") {
            let suffix = lower[range.upperBound...]
            let digits = suffix.prefix { $0.isNumber }
            if let gen = Int(digits) {
                if gen >= 3 {
                    return .m3OrNewer
                } else if gen == 2 {
                    return isProMaxUltra ? .m1OrM2ProMax : .baseM2
                } else if gen == 1 {
                    return isProMaxUltra ? .m1OrM2ProMax : .baseM1
                }
            }
        }
        return .unknown
    }
}
