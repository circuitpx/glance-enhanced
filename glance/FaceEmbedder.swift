//
//  FaceEmbedder.swift
//  glance
//
//  Two implementations: `VisionFeaturePrintEmbedder` (Apple's built-in, but only ~5-7% similarity gap between people —
//  too thin to gate unlock on) and `ArcFaceEmbedder` (real face-discriminative model).
//

import Accelerate
import Vision
import CoreGraphics

/// `nonisolated` so implementations can run on a background task despite the project's default main-actor isolation.
protocol FaceEmbedder: Sendable {
    /// Name shown in the debug UI so it's obvious which embedder produced a given saved sample.
    nonisolated var name: String { get }
    /// Persisted alongside every sample; `SecureFaceStore` uses it to refuse comparing across different embedders
    /// (which wouldn't error, just produce confident nonsense).
    nonisolated var modelIdentifier: String { get }
    /// Declared output length, for cross-model mismatch detection without running an embedding first.
    nonisolated var embeddingDimension: Int { get }
    /// Whether this embedder needs a canonically-aligned input (ArcFace) vs. tolerating a loose crop (Vision feature-print).
    nonisolated var requiresAlignment: Bool { get }
    nonisolated func embedding(for face: CGImage) throws -> [Float]
    nonisolated func warmUp()
}

extension FaceEmbedder {
    nonisolated func warmUp() {}
}

enum FaceEmbedderError: LocalizedError {
    case noObservation
    case unsupportedElementType

    var errorDescription: String? {
        switch self {
        case .noObservation:
            return "Vision did not produce a feature print for this image."
        case .unsupportedElementType:
            return "Feature print used an unexpected element type."
        }
    }
}

struct VisionFeaturePrintEmbedder: FaceEmbedder {
    nonisolated let name = "Vision Feature Print"
    nonisolated let modelIdentifier = "vision-feature-print-v1"
    // Nominal hint only — `modelIdentifier` is the real discriminator `SecureFaceStore` relies on.
    nonisolated let embeddingDimension = 2048
    nonisolated let requiresAlignment = false

    nonisolated func embedding(for face: CGImage) throws -> [Float] {
        let request = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(cgImage: face, options: [:])
        try handler.perform([request])

        guard let observation = request.results?.first as? VNFeaturePrintObservation else {
            throw FaceEmbedderError.noObservation
        }
        return try Self.floatVector(from: observation)
    }

    /// Decodes Vision's raw bytes + element type into `[Float]` so it can persist as plain JSON and be averaged.
    nonisolated private static func floatVector(from observation: VNFeaturePrintObservation) throws -> [Float] {
        let count = observation.elementCount
        switch observation.elementType {
        case .float:
            var result = [Float](repeating: 0, count: count)
            observation.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let buffer = raw.bindMemory(to: Float.self)
                for i in 0..<count { result[i] = buffer[i] }
            }
            return result
        case .double:
            var result = [Float](repeating: 0, count: count)
            observation.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let buffer = raw.bindMemory(to: Double.self)
                for i in 0..<count { result[i] = Float(buffer[i]) }
            }
            return result
        default:
            throw FaceEmbedderError.unsupportedElementType
        }
    }
}

nonisolated enum FaceEmbedding {
    /// Scales `vector` to unit length using Apple Accelerate (`vDSP`) SIMD instructions.
    static func l2Normalized(_ vector: [Float]) -> [Float] {
        guard !vector.isEmpty else { return vector }
        let count = vDSP_Length(vector.count)
        var sumSquares: Float = 0
        vDSP_svesq(vector, 1, &sumSquares, count)
        let norm = sumSquares.squareRoot()
        guard norm > 0 else { return vector }
        var divisor = norm
        var result = [Float](repeating: 0, count: vector.count)
        vDSP_vsdiv(vector, 1, &divisor, &result, 1, count)
        return result
    }

    /// Cosine similarity, range -1...1, accelerated via `vDSP_dotpr` / `vDSP_svesq`.
    static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        let count = vDSP_Length(a.count)
        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, count)
        vDSP_svesq(a, 1, &normA, count)
        vDSP_svesq(b, 1, &normB, count)
        guard normA > 0, normB > 0 else { return 0 }
        return dot / (normA.squareRoot() * normB.squareRoot())
    }

    /// For the legacy Vision-feature-print UI only. Don't use to tune ArcFace thresholds — use `cosineSimilarity` directly.
    static func similarityPercent(_ a: [Float], _ b: [Float]) -> Double {
        let similarity = cosineSimilarity(a, b)
        return Double((similarity + 1) / 2) * 100
    }

    /// Normalize each sample, average with `vDSP_vadd`, then renormalize — a plain element-wise mean
    /// would let a larger-magnitude sample silently dominate.
    static func average(_ vectors: [[Float]]) -> [Float]? {
        guard let first = vectors.first, !first.isEmpty else { return nil }
        let dim = first.count
        let count = vDSP_Length(dim)
        var sum = [Float](repeating: 0, count: dim)
        var matched: Float = 0
        for vector in vectors where vector.count == dim {
            let normalized = l2Normalized(vector)
            sum.withUnsafeMutableBufferPointer { dst in
                normalized.withUnsafeBufferPointer { src in
                    if let dstPtr = dst.baseAddress, let srcPtr = src.baseAddress {
                        vDSP_vadd(dstPtr, 1, srcPtr, 1, dstPtr, 1, count)
                    }
                }
            }
            matched += 1
        }
        guard matched > 0 else { return nil }
        var divisor = matched
        var mean = [Float](repeating: 0, count: dim)
        vDSP_vsdiv(sum, 1, &divisor, &mean, 1, count)
        return l2Normalized(mean)
    }
}
