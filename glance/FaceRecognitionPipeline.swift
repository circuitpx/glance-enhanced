//
//  FaceRecognitionPipeline.swift
//  glance
//
//  Only place that should construct a FaceEmbedder — keeps all consumers in sync.
//

import Foundation
import CoreGraphics
import Observation

nonisolated struct FaceRecognitionResult {
    let embedding: [Float]
    /// What was actually fed to the embedder, for debug UIs to inspect.
    let alignedImage: CGImage
    let alignmentTier: AlignmentTier
    let quality: Float?
    let face: DetectedFace
}

/// Lightweight unlock-path result that avoids allocating an intermediate 112×112 `CGImage` on every frame.
nonisolated struct UnlockRecognitionResult {
    let embedding: [Float]
    let alignmentTier: AlignmentTier
    let face: DetectedFace
}

nonisolated enum UnlockFrameEvaluation {
    /// Face detected, but failed cheap Vision open-eye or attention gate — skipped ArcFace, Anti-Spoof, and Glare.
    case attentionBlocked(face: DetectedFace, livenessFrame: LivenessFrame)
    /// Full recognition + liveness evaluation completed.
    case evaluated(result: UnlockRecognitionResult, livenessFrame: LivenessFrame)
}

nonisolated enum FaceRecognitionPipelineError: LocalizedError {
    case noFaceDetected
    case alignmentFailed

    var errorDescription: String? {
        switch self {
        case .noFaceDetected: return "No face detected in frame."
        case .alignmentFailed: return "Could not align the detected face."
        }
    }
}

/// `@Observable` so the debug UI can surface which embedder is active.
@Observable
@MainActor
final class FaceRecognitionPipeline {
    nonisolated let embedder: FaceEmbedder

    /// Set when ArcFace failed to load (see tools/convert_arcface.py) and the weaker Vision feature-print embedder is in use instead.
    private(set) var usingFallbackEmbedder: Bool
    private(set) var fallbackReason: String?

    init() {
        do {
            embedder = try ArcFaceEmbedder()
            usingFallbackEmbedder = false
            fallbackReason = nil
        } catch {
            embedder = VisionFeaturePrintEmbedder()
            usingFallbackEmbedder = true
            fallbackReason = error.localizedDescription
        }
        // Pre-warm Core ML / ANE off the main thread at startup so the first lock-screen scan has zero cold-start stall.
        let activeEmbedder = embedder
        Task.detached(priority: .utility) {
            activeEmbedder.warmUp()
            NeuralAntiSpoof.shared.warmUp()
        }
    }

    /// `nonisolated` so callers can run detect/align/embed from a background task instead of blocking the main actor.
    /// - Parameter previousBoundingBox: previous frame's selected box, if any — lets a continuous scanner keep selection "stuck" to the same person instead of re-picking every frame.
    nonisolated func recognize(
        in frame: CGImage,
        preferNear previousBoundingBox: CGRect? = nil,
        includeQuality: Bool = true
    ) throws -> FaceRecognitionResult {
        let faces = try FaceDetector.detectFaces(in: frame, includeQuality: includeQuality)
        guard let face = Self.selectDominantFace(in: faces, preferNear: previousBoundingBox) else {
            throw FaceRecognitionPipelineError.noFaceDetected
        }
        return try recognize(face, in: frame)
    }

    /// High-throughput unlock path: batches face + device-bezel detection into a single `VNImageRequestHandler`,
    /// short-circuits heavy Core ML / Glare work when open-eye or gaze gates fail, uses single-pass pooled CVPixelBuffer
    /// alignment for ArcFace, and serializes ANE work on base M1 (keeping both anti-spoof models active).
    nonisolated func recognizeForUnlock(
        in frame: CameraFrame,
        preferNear previousBoundingBox: CGRect?,
        includeLiveness: Bool,
        shortCircuitEyesOpen: Bool = false,
        shortCircuitAttention: Bool = false
    ) async -> UnlockFrameEvaluation? {
        guard let detected = try? FaceDetector.detectDominantFaceForUnlock(
            in: frame.image,
            preferNear: previousBoundingBox,
            includeDeviceBezel: includeLiveness
        ) else { return nil }

        let face = detected.face
        let deviceOverlap = detected.deviceOverlapFraction

        // Evaluate cheap Vision landmark gates before launching ArcFace / Anti-Spoof / Glare.
        if shortCircuitEyesOpen || shortCircuitAttention {
            let prelimLiveness = LivenessFeatureExtractor.makeUnlockFrame(
                face: face,
                alignmentTier: .fivePoint,
                deviceOverlap: deviceOverlap,
                glare: nil,
                neuralSpoofScore: nil
            )
            let eyesBlocked = shortCircuitEyesOpen && !LivenessScoring.areEyesOpen(prelimLiveness)
            let attentionBlocked = shortCircuitAttention && !LivenessScoring.isLookingAtScreen(prelimLiveness)
            if eyesBlocked || attentionBlocked {
                return .attentionBlocked(face: face, livenessFrame: prelimLiveness)
            }
        }

        if includeLiveness {
            let glareMaxEdge = AppleSiliconProfile.current.glareMaxEdge
            if AppleSiliconProfile.current.serializeANEOnScan {
                // Base M1 (11 TOPS ANE): run Glare on CPU concurrently while serializing ArcFace -> Dual Anti-Spoof on ANE
                // so both MiniFASNet models stay active without thrashing the M1 ANE queue.
                async let glareTask: GlareSample? = Task.detached(priority: .high) {
                    let faceCrop = CameraManager.renderCrop(from: frame, imageRect: face.boundingBox, maxEdge: glareMaxEdge)
                    return LivenessFeatureExtractor.extractGlare(for: face, faceCrop: faceCrop)
                }.value

                guard let result = try? recognizeFast(face, in: frame.image) else { return nil }
                let spoofScore = NeuralAntiSpoof.shared.spoofScore(in: frame, faceBoundingBox: face.boundingBox)
                let glare = await glareTask
                let livenessFrame = LivenessFeatureExtractor.makeUnlockFrame(
                    face: face,
                    alignmentTier: result.alignmentTier,
                    deviceOverlap: deviceOverlap,
                    glare: glare,
                    neuralSpoofScore: spoofScore
                )
                return .evaluated(result: result, livenessFrame: livenessFrame)
            } else {
                async let recognitionTask: UnlockRecognitionResult? = Task.detached(priority: .high) {
                    try? self.recognizeFast(face, in: frame.image)
                }.value
                async let glareTask: GlareSample? = Task.detached(priority: .high) {
                    let faceCrop = CameraManager.renderCrop(from: frame, imageRect: face.boundingBox, maxEdge: glareMaxEdge)
                    return LivenessFeatureExtractor.extractGlare(for: face, faceCrop: faceCrop)
                }.value
                async let antiSpoofTask: Float? = Task.detached(priority: .high) {
                    NeuralAntiSpoof.shared.spoofScore(in: frame, faceBoundingBox: face.boundingBox)
                }.value

                guard let result = await recognitionTask else { return nil }
                let glare = await glareTask
                let spoofScore = await antiSpoofTask
                let livenessFrame = LivenessFeatureExtractor.makeUnlockFrame(
                    face: face,
                    alignmentTier: result.alignmentTier,
                    deviceOverlap: deviceOverlap,
                    glare: glare,
                    neuralSpoofScore: spoofScore
                )
                return .evaluated(result: result, livenessFrame: livenessFrame)
            }
        } else {
            guard let result = try? recognizeFast(face, in: frame.image) else { return nil }
            let livenessFrame = LivenessFeatureExtractor.makeUnlockFrame(
                face: face,
                alignmentTier: result.alignmentTier,
                deviceOverlap: nil,
                glare: nil
            )
            return .evaluated(result: result, livenessFrame: livenessFrame)
        }
    }

    /// Single-pass hot unlock embedding (warps directly into ArcFace's pooled CVPixelBuffer with zero intermediate CGImage).
    private nonisolated func recognizeFast(_ face: DetectedFace, in frame: CGImage) throws -> UnlockRecognitionResult {
        if let arcFace = embedder as? ArcFaceEmbedder {
            let (embedding, tier) = try arcFace.embedding(for: face, in: frame)
            return UnlockRecognitionResult(embedding: embedding, alignmentTier: tier, face: face)
        }
        let fallback = try recognize(face, in: frame)
        return UnlockRecognitionResult(embedding: fallback.embedding, alignmentTier: fallback.alignmentTier, face: fallback.face)
    }

    /// Aligns and embeds an already-chosen face; enrollment uses this to bypass the prominence filter so a too-small face reads as "move closer" rather than "nobody there".
    nonisolated func recognize(_ face: DetectedFace, in frame: CGImage) throws -> FaceRecognitionResult {
        let inputImage: CGImage
        let tier: AlignmentTier
        if embedder.requiresAlignment {
            guard let aligned = FaceAligner.align(face, from: frame) else {
                throw FaceRecognitionPipelineError.alignmentFailed
            }
            inputImage = aligned.image
            tier = aligned.tier
        } else {
            guard let cropped = FaceDetector.crop(face, from: frame) else {
                throw FaceRecognitionPipelineError.alignmentFailed
            }
            inputImage = cropped
            tier = .paddedCrop
        }

        let embedding = try embedder.embedding(for: inputImage)
        return FaceRecognitionResult(embedding: embedding, alignedImage: inputImage, alignmentTier: tier, quality: face.quality, face: face)
    }

    /// Largest face by area with no prominence cutoff — unlike `selectDominantFace`, so enrollment can tell "too far" apart from "no face".
    nonisolated static func largestFace(in faces: [DetectedFace]) -> DetectedFace? {
        faces.max { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }
    }

    /// Below this fraction of frame width, a face is treated as a bystander, not a candidate — shared with onboarding's "move closer" prompt. `nonisolated(unsafe)` because it's read from a background-task static func that can't touch GlanceSettings' MainActor-isolated storage.
    nonisolated(unsafe) static var minimumProminentFaceWidth: Float = 0.18

    /// Max normalized-coordinate drift between frames still counted as "the same person".
    nonisolated private static let continuityDistanceTolerance: CGFloat = 0.3

    /// Picks the person actually at the camera, not a bystander: filters out faces below `minimumProminentFaceWidth`, then prefers continuity with `previousBoundingBox` over raw largest-by-area so two similarly-sized faces can't flip-flop the selection frame to frame and starve the liveness/wrong-face streaks of agreement.
    nonisolated static func selectDominantFace(in faces: [DetectedFace], preferNear previousBoundingBox: CGRect? = nil) -> DetectedFace? {
        let candidates = faces.filter { $0.normalizedBoundingBox.width >= CGFloat(minimumProminentFaceWidth) }
        guard !candidates.isEmpty else { return nil }

        if let previous = previousBoundingBox {
            let previousCenter = CGPoint(x: previous.midX, y: previous.midY)
            if let nearest = candidates.min(by: { distance(from: $0, to: previousCenter) < distance(from: $1, to: previousCenter) }),
               distance(from: nearest, to: previousCenter) < continuityDistanceTolerance {
                return nearest
            }
        }

        return candidates.max { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }
    }

    nonisolated private static func distance(from face: DetectedFace, to point: CGPoint) -> CGFloat {
        let center = CGPoint(x: face.normalizedBoundingBox.midX, y: face.normalizedBoundingBox.midY)
        return hypot(center.x - point.x, center.y - point.y)
    }
}

/// Precomputed per-scan snapshot of an identity so the unlock loop doesn't recompute averaged templates every frame.
nonisolated struct PreparedIdentity {
    let identity: FaceIdentity
    let template: [Float]
    let sampleEmbeddings: [[Float]]
    let recentEmbeddings: [[Float]]
}

nonisolated struct ScoredIdentity {
    let identity: FaceIdentity
    /// Similarity against the identity's averaged template.
    let centroidSimilarity: Float
    /// Similarity against the single closest individual sample — catches
    /// cases where averaging blurred together poses that shouldn't be
    /// blended.
    let maxSampleSimilarity: Float
    /// Mean similarity against the top-3 closest enrolled samples (resilient to extreme enrollment angles & glasses).
    let topKSampleSimilarity: Float
    /// Best similarity against the rolling cache of recent verified unlocks (adapts to current lighting & glasses).
    let recentSimilarity: Float?

    /// Threshold-independent ranking score: reflects the strongest match margin across centroid, top-k, and recent cache.
    var effectiveSimilarity: Float {
        var best = max(centroidSimilarity, topKSampleSimilarity - 0.02)
        if let recent = recentSimilarity {
            best = max(best, recent - 0.03)
        }
        return best
    }
}

extension FaceRecognitionPipeline {
    /// Precomputes averaged templates once per scan cycle.
    nonisolated static func prepare(_ identities: [FaceIdentity]) -> [PreparedIdentity] {
        identities.compactMap { identity in
            guard let template = identity.template, !identity.samples.isEmpty else { return nil }
            let sampleEmbeddings = identity.samples.map { FaceEmbedding.l2Normalized($0.embedding) }
            let recent = identity.recentEmbeddings
                .filter { $0.count == template.count }
                .map { FaceEmbedding.l2Normalized($0) }
            return PreparedIdentity(
                identity: identity,
                template: template,
                sampleEmbeddings: sampleEmbeddings,
                recentEmbeddings: recent
            )
        }
    }

    /// Sorted by effective similarity descending; includes stale identities (different embedder) since `bestMatch` excludes them.
    nonisolated func score(_ embedding: [Float], against identities: [FaceIdentity]) -> [ScoredIdentity] {
        score(embedding, against: Self.prepare(identities))
    }

    nonisolated func score(_ embedding: [Float], against prepared: [PreparedIdentity]) -> [ScoredIdentity] {
        let normalized = FaceEmbedding.l2Normalized(embedding)
        return prepared.map { entry in
            let centroidSim = FaceEmbedding.cosineSimilarity(normalized, entry.template)
            let sampleSims = entry.sampleEmbeddings.map { FaceEmbedding.cosineSimilarity(normalized, $0) }
            let maxSim = sampleSims.max() ?? centroidSim
            let topKCount = min(3, sampleSims.count)
            let topKSim: Float
            if topKCount > 0 {
                let topSorted = sampleSims.sorted(by: >).prefix(topKCount)
                topKSim = topSorted.reduce(0, +) / Float(topKCount)
            } else {
                topKSim = centroidSim
            }
            let recentSim = entry.recentEmbeddings
                .map { FaceEmbedding.cosineSimilarity(normalized, $0) }
                .max()
            return ScoredIdentity(
                identity: entry.identity,
                centroidSimilarity: centroidSim,
                maxSampleSimilarity: maxSim,
                topKSampleSimilarity: topKSim,
                recentSimilarity: recentSim
            )
        }.sorted { $0.effectiveSimilarity > $1.effectiveSimilarity }
    }

    /// Shared by Face Lab and FaceUnlockCoordinator so tuning stays consistent. Evaluates non-stale candidates in ranked order:
    /// passes via standard centroid+max match, top-3 multi-pose match, or base-anchored recent-unlock adaptation.
    nonisolated func bestMatch(in scored: [ScoredIdentity], threshold: Float) -> ScoredIdentity? {
        for candidate in scored where !candidate.identity.isStale(comparedTo: embedder) {
            let standardMatch = candidate.centroidSimilarity >= threshold
                && candidate.maxSampleSimilarity >= threshold
            let topKMatch = candidate.topKSampleSimilarity >= threshold + 0.02
                && candidate.centroidSimilarity >= threshold - 0.05
            let adaptiveRecentMatch = (candidate.recentSimilarity ?? -1) >= threshold + 0.03
                && candidate.maxSampleSimilarity >= threshold - 0.04
                && candidate.centroidSimilarity >= threshold - 0.08
            if standardMatch || topKMatch || adaptiveRecentMatch {
                return candidate
            }
        }
        return nil
    }
}
