//
//  LivenessScoring.swift
//  glance
//
//  `LivenessFrame` plus the two cross-frame confirm cues that read it directly:
//  `poseDepthConsistency` and `blinkDynamics`. No `import Vision`/AppKit, so it
//  compiles standalone for `tools/liveness_selftest.swift`.
//

import Foundation
import CoreGraphics

/// One frame's worth of liveness-relevant measurements — already normalized, no Vision needed.
/// Populated by `LivenessFeatureExtractor.extract(from:)` from a real camera frame, or built
/// directly from synthetic data by `tools/liveness_selftest.swift`.
struct LivenessFrame {
    let timestamp: Date
    /// Every landmark point Vision found this frame, tagged by region — see `LandmarkGeometry.allPoints`.
    let landmarks: [LandmarkPoint]
    /// Distance between the two eye centers — the normalization scale for every ratio below.
    let interocularDistance: CGFloat?
    let yaw: Float?
    let pitch: Float?
    let leftEyeAspectRatio: CGFloat?
    let rightEyeAspectRatio: CGFloat?
    /// Conjugate horizontal pupil offset from eye center (`0` = looking straight ahead, ±0.2+ = glancing sideways).
    let gazeHorizontalOffset: CGFloat?
    /// `(noseCentroid.x - eyeMidpoint.x) / interocularDistance` — tracks `tan(yaw)` on a real
    /// 3D face but stays constant on any flat presentation. See `poseDepthConsistency` below.
    let noseOffsetRatio: CGFloat?
    /// Whether landmarks came from full 5-point detection rather than a degraded fallback;
    /// cues that need precision skip frames where this is false.
    let hasReliableLandmarks: Bool
    /// Fraction of the face bounding box covered by a detected device-shaped rectangle;
    /// `nil` when detection wasn't run or found nothing. Read by the `deviceDetected` deny cue.
    let deviceOverlapFraction: CGFloat?
    /// Specular-highlight measurements from a native-resolution face crop; `nil` when no crop
    /// was available, in which case the `glossGlare` deny cue abstains.
    let glare: GlareSample?
    /// Dual-scale neural anti-spoofing spoof probability (`0...1`, higher = photo/screen spoof);
    /// `nil` when the neural models didn't run, in which case `neuralSpoof` abstains.
    let neuralSpoofScore: Float?

    /// Explicit init so optional trailing measurements can default to `nil`.
    nonisolated init(
        timestamp: Date,
        landmarks: [LandmarkPoint],
        interocularDistance: CGFloat?,
        yaw: Float?,
        pitch: Float? = nil,
        leftEyeAspectRatio: CGFloat?,
        rightEyeAspectRatio: CGFloat?,
        gazeHorizontalOffset: CGFloat? = nil,
        noseOffsetRatio: CGFloat?,
        hasReliableLandmarks: Bool,
        deviceOverlapFraction: CGFloat?,
        glare: GlareSample? = nil,
        neuralSpoofScore: Float? = nil
    ) {
        self.timestamp = timestamp
        self.landmarks = landmarks
        self.interocularDistance = interocularDistance
        self.yaw = yaw
        self.pitch = pitch
        self.leftEyeAspectRatio = leftEyeAspectRatio
        self.rightEyeAspectRatio = rightEyeAspectRatio
        self.gazeHorizontalOffset = gazeHorizontalOffset
        self.noseOffsetRatio = noseOffsetRatio
        self.hasReliableLandmarks = hasReliableLandmarks
        self.deviceOverlapFraction = deviceOverlapFraction
        self.glare = glare
        self.neuralSpoofScore = neuralSpoofScore
    }
}

nonisolated enum LivenessScoring {
    // MARK: - Depth/pose consistency (confirm cue)

    /// Correlates nose-offset-from-eye-midline against tan(yaw): tracks yaw on a real face,
    /// stays constant on a flat presentation. Abstains at small yaw ranges where the
    /// predicted displacement is below Vision's landmark noise floor.
    static func poseDepthConsistency(_ window: [LivenessFrame]) -> CueReading {
        let pairs = window.compactMap { frame -> (CGFloat, CGFloat)? in
            guard let offset = frame.noseOffsetRatio, let yaw = frame.yaw, frame.hasReliableLandmarks else { return nil }
            return (offset, CGFloat(tan(yaw)))
        }
        guard pairs.count >= 4 else { return .none }

        let yaws = pairs.map(\.1)
        guard let minYaw = yaws.min(), let maxYaw = yaws.max() else { return .none }
        let yawRange = abs(atan(maxYaw) - atan(minYaw))
        // Below ~12 degrees the predicted displacement is sub-pixel — matches
        // `GeometryTuning.minYawRangeDegrees`, which gates on the same underlying limit.
        let minMeasurableRange: CGFloat = 12 * .pi / 180
        guard yawRange > minMeasurableRange else { return .none }

        guard let correlation = pearsonCorrelation(pairs.map(\.0), pairs.map(\.1)) else { return .none }
        let level = Float(clamp((correlation + 1) / 2, 0, 1))
        // Confidence ramps in over the next ~15 degrees past the minimum —
        // more rotation observed, more trustworthy the correlation is.
        let confidence = Float(clamp((yawRange - minMeasurableRange) / (15 * .pi / 180), 0, 1))
        return CueReading(level: level, confidence: confidence)
    }

    private static func pearsonCorrelation(_ xs: [CGFloat], _ ys: [CGFloat]) -> CGFloat? {
        guard xs.count == ys.count, xs.count >= 2 else { return nil }
        let n = CGFloat(xs.count)
        let meanX = xs.reduce(0, +) / n
        let meanY = ys.reduce(0, +) / n
        var covariance: CGFloat = 0, varX: CGFloat = 0, varY: CGFloat = 0
        for i in 0..<xs.count {
            let dx = xs[i] - meanX, dy = ys[i] - meanY
            covariance += dx * dy
            varX += dx * dx
            varY += dy * dy
        }
        guard varX > 0, varY > 0 else { return nil }
        return covariance / (varX.squareRoot() * varY.squareRoot())
    }

    // MARK: - Open-eye attention gate

    /// Minimum per-eye and average roll-invariant Eye Aspect Ratio to consider eyes open.
    /// Closed/sleeping eyes read ~0.04–0.16 on Vision; open eyes (including behind glasses and
    /// downward laptop gaze) read ~0.22–0.38. Requiring both a per-eye floor and an average floor
    /// blocks sleeping/closed eyes and winks while tolerating slight single-lens frame occlusion.
    static let minimumOpenEyeAspectRatio: CGFloat = 0.155
    static let minimumAverageOpenEyeAspectRatio: CGFloat = 0.19

    /// Returns `true` only when both eyes are detected and open past the closed-eye thresholds.
    /// Missing eye landmarks fail closed (`false`) so covered/shut eyes cannot bypass the gate.
    static func areEyesOpen(_ frame: LivenessFrame) -> Bool {
        guard let left = frame.leftEyeAspectRatio,
              let right = frame.rightEyeAspectRatio
        else { return false }
        let average = (left + right) / 2
        return min(left, right) >= minimumOpenEyeAspectRatio
            && average >= minimumAverageOpenEyeAspectRatio
    }

    // MARK: - Looking-at-screen attention gate

    /// Maximum head yaw (~34°), head pitch (~34°), roll-invariant nose asymmetry, and sideways pupil gaze
    /// allowed while still counting as looking at the display/camera. Handles tilted heads and viewing the
    /// MacBook screen from off-center/reclined angles while strictly blocking genuinely looking away.
    static let maximumAttentionYawRadians: Float = 34 * .pi / 180
    static let maximumAttentionPitchRadians: Float = 34 * .pi / 180
    static let maximumAttentionNoseOffset: CGFloat = 0.34
    static let maximumAttentionGazeOffset: CGFloat = 0.19
    /// Allows slightly wider compensatory eye gaze when the head is angled (18°–34°) and the eyes turn back toward the screen.
    static let maximumAngledCompensatoryGazeOffset: CGFloat = 0.23
    private static let angledHeadYawThreshold: Float = 18 * .pi / 180

    static func isLookingAtScreen(_ frame: LivenessFrame) -> Bool {
        // Require at least one head-orientation signal; fail closed if neither is available.
        guard frame.yaw != nil || frame.noseOffsetRatio != nil else { return false }

        if let yaw = frame.yaw, abs(yaw) > maximumAttentionYawRadians {
            return false
        }
        if let pitch = frame.pitch, abs(pitch) > maximumAttentionPitchRadians {
            return false
        }
        if let noseOffset = frame.noseOffsetRatio, abs(noseOffset) > maximumAttentionNoseOffset {
            return false
        }
        if let gazeOffset = frame.gazeHorizontalOffset {
            let isAngledHead = frame.yaw.map { abs($0) >= angledHeadYawThreshold } ?? false
            let maxGaze = isAngledHead ? maximumAngledCompensatoryGazeOffset : maximumAttentionGazeOffset
            if abs(gazeOffset) > maxGaze {
                return false
            }
        }
        return true
    }

    // MARK: - Blink dynamics (confirm cue)

    /// Looks for a dip-and-recovery in eye-aspect-ratio. Never mandatory — a short window
    /// often contains no blink at all, which abstains rather than fails. Also handles eyeglass
    /// wearers where glare on one lens dampens one eye's contour collapse while the other eye dips cleanly.
    static func blinkDynamics(_ window: [LivenessFrame]) -> CueReading {
        let pairs = window.compactMap { frame -> (left: CGFloat, right: CGFloat)? in
            guard let l = frame.leftEyeAspectRatio, let r = frame.rightEyeAspectRatio else { return nil }
            return (l, r)
        }
        guard pairs.count >= 4 else { return .none }

        let avgEars = pairs.map { ($0.left + $0.right) / 2 }
        if hasDipAndRecovery(avgEars, maxDipRatio: 0.68, minRecoveryRatio: 0.72) != nil {
            return CueReading(level: 1, confidence: 1)
        }

        // Glasses-glare fallback: one eye shows a strong dip-and-recovery while the companion eye
        // shows at least a modest synchronous dip, distinguishing a real blink from single-eye jitter.
        let leftEars = pairs.map(\.left)
        let rightEars = pairs.map(\.right)
        if let leftDipIndex = hasDipAndRecovery(leftEars, maxDipRatio: 0.62, minRecoveryRatio: 0.74),
           let rightBaseline = rightEars.max(), rightBaseline > 0,
           rightEars[leftDipIndex] / rightBaseline < 0.86 {
            return CueReading(level: 1, confidence: 1)
        }
        if let rightDipIndex = hasDipAndRecovery(rightEars, maxDipRatio: 0.62, minRecoveryRatio: 0.74),
           let leftBaseline = leftEars.max(), leftBaseline > 0,
           leftEars[rightDipIndex] / leftBaseline < 0.86 {
            return CueReading(level: 1, confidence: 1)
        }

        return .none
    }

    private static func hasDipAndRecovery(
        _ ears: [CGFloat], maxDipRatio: CGFloat, minRecoveryRatio: CGFloat
    ) -> Int? {
        guard let baseline = ears.max(), baseline > 0,
              let minEAR = ears.min(), let minIndex = ears.firstIndex(of: minEAR)
        else { return nil }

        let dipRatio = minEAR / baseline
        guard dipRatio < maxDipRatio, minIndex > 0, minIndex < ears.count - 1 else { return nil }

        let recoveryRadius = 3
        let openBefore = ears[..<minIndex].suffix(recoveryRadius).contains { $0 / baseline > minRecoveryRatio }
        let openAfter = ears[(minIndex + 1)...].prefix(recoveryRadius).contains { $0 / baseline > minRecoveryRatio }
        return (openBefore && openAfter) ? minIndex : nil
    }

    private static func clamp<T: Comparable>(_ value: T, _ lower: T, _ upper: T) -> T {
        min(max(value, lower), upper)
    }
}
