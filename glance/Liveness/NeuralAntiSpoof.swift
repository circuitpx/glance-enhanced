//
//  NeuralAntiSpoof.swift
//  glance
//
//  Dual-scale neural Face Anti-Spoofing (MiniFASNetV2 @ 2.7x + MiniFASNetV1SE @ 4.0x, Silent-Face-Anti-Spoofing).
//  Runs in ~1.6ms total on Apple Silicon ANE, concurrently with ArcFace, to reject phone-screen and printed photos
//  without requiring blinking or head movement.
//

import CoreML
import CoreImage
import CoreGraphics
import CoreVideo
import Foundation

nonisolated final class NeuralAntiSpoof: @unchecked Sendable {
    static let shared = NeuralAntiSpoof()

    private static let inputSize = 80
    private static let inputName = "input_image"
    private static let outputName = "probs"

    private struct ScaledModel {
        let model: MLModel
        let scale: CGFloat
    }

    private let models: [ScaledModel]
    private let pixelBufferPool: CVPixelBufferPool?
    private let ciContext = CameraManager.makeBackgroundCIContext()
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    var isAvailable: Bool { !models.isEmpty && pixelBufferPool != nil }

    private init() {
        let config = MLModelConfiguration()
        let hasNeuralEngine = MLModel.availableComputeDevices.contains { device in
            if case .neuralEngine = device { return true }
            return false
        }
        config.computeUnits = hasNeuralEngine ? .cpuAndNeuralEngine : .all

        var loaded: [ScaledModel] = []
        let specs: [(name: String, scale: CGFloat)] = [
            ("AntiSpoofV2", 2.7),
            ("AntiSpoofV1SE", 4.0),
        ]
        for spec in specs {
            if let url = Bundle.main.url(forResource: spec.name, withExtension: "mlmodelc"),
               let model = try? MLModel(contentsOf: url, configuration: config) {
                loaded.append(ScaledModel(model: model, scale: spec.scale))
            }
        }
        self.models = loaded
        self.pixelBufferPool = Self.makePixelBufferPool(size: Self.inputSize)
    }

    /// Runs one silent dummy inference on each bundled model so Core ML / ANE compiles ahead of the first scan.
    func warmUp() {
        guard isAvailable, let pool = pixelBufferPool else { return }
        var pbOut: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOut) == kCVReturnSuccess,
              let pixelBuffer = pbOut else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            memset(base, 0, CVPixelBufferGetBytesPerRow(pixelBuffer) * CVPixelBufferGetHeight(pixelBuffer))
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        guard let input = try? MLDictionaryFeatureProvider(dictionary: [Self.inputName: MLFeatureValue(pixelBuffer: pixelBuffer)]) else { return }
        for entry in models {
            _ = try? entry.model.prediction(from: input)
        }
    }

    /// Returns spoof probability in `0...1` (`1 - avg(P(real))`), or `nil` if models aren't loaded / crop failed.
    /// Runs from `frame.source` (native resolution) so screen pixel-grid, moiré, and print texture are preserved.
    func spoofScore(in frame: CameraFrame, faceBoundingBox: CGRect) -> Float? {
        guard isAvailable else { return nil }
        let workingW = CGFloat(frame.image.width)
        let workingH = CGFloat(frame.image.height)
        guard workingW > 0, workingH > 0, frame.sourceSize.width > 0, frame.sourceSize.height > 0 else { return nil }

        let scaleX = frame.sourceSize.width / workingW
        let scaleY = frame.sourceSize.height / workingH
        let nativeBox = CGRect(
            x: faceBoundingBox.minX * scaleX,
            y: faceBoundingBox.minY * scaleY,
            width: faceBoundingBox.width * scaleX,
            height: faceBoundingBox.height * scaleY
        )

        var realProbSum: Float = 0
        var modelCount = 0

        for entry in models {
            guard let pixelBuffer = renderCropBuffer(
                source: frame.source,
                sourceSize: frame.sourceSize,
                nativeBox: nativeBox,
                scale: entry.scale
            ),
            let realProb = predictRealProbability(model: entry.model, pixelBuffer: pixelBuffer)
            else { continue }

            realProbSum += realProb
            modelCount += 1
        }

        guard modelCount > 0 else { return nil }
        let avgReal = realProbSum / Float(modelCount)
        return min(max(1.0 - avgReal, 0), 1)
    }

    private func predictRealProbability(model: MLModel, pixelBuffer: CVPixelBuffer) -> Float? {
        guard let input = try? MLDictionaryFeatureProvider(dictionary: [Self.inputName: MLFeatureValue(pixelBuffer: pixelBuffer)]),
              let output = try? model.prediction(from: input),
              let probs = output.featureValue(for: Self.outputName)?.multiArrayValue,
              probs.count >= 2
        else { return nil }
        // Silent-Face-Anti-Spoofing 3-class softmax: index 1 is Real, indices 0 and 2 are Spoof.
        return probs[1].floatValue
    }

    /// Exact Silent-Face-Anti-Spoofing `_get_new_box` crop in native pixel coordinates, rendered to 80x80 BGRA.
    private func renderCropBuffer(
        source: CIImage,
        sourceSize: CGSize,
        nativeBox: CGRect,
        scale: CGFloat
    ) -> CVPixelBuffer? {
        guard let pool = pixelBufferPool, nativeBox.width > 1, nativeBox.height > 1 else { return nil }

        let srcW = sourceSize.width
        let srcH = sourceSize.height
        let effScale = min((srcH - 1) / nativeBox.height, min((srcW - 1) / nativeBox.width, scale))
        let newW = nativeBox.width * effScale
        let newH = nativeBox.height * effScale
        let cx = nativeBox.midX
        let cy = nativeBox.midY

        var x1 = cx - newW / 2
        var y1 = cy - newH / 2
        var x2 = cx + newW / 2
        var y2 = cy + newH / 2

        if x1 < 0 { x2 -= x1; x1 = 0 }
        if y1 < 0 { y2 -= y1; y1 = 0 }
        if x2 > srcW - 1 { x1 -= (x2 - srcW + 1); x2 = srcW - 1 }
        if y2 > srcH - 1 { y1 -= (y2 - srcH + 1); y2 = srcH - 1 }

        let topLeftRect = CGRect(
            x: floor(max(0, x1)),
            y: floor(max(0, y1)),
            width: ceil(x2 - x1 + 1),
            height: ceil(y2 - y1 + 1)
        ).intersection(CGRect(origin: .zero, size: sourceSize))
        guard topLeftRect.width > 1, topLeftRect.height > 1 else { return nil }

        // Flip from top-left (y down) to Core Image bottom-left (y up).
        let ciRect = CGRect(
            x: topLeftRect.minX,
            y: srcH - topLeftRect.maxY,
            width: topLeftRect.width,
            height: topLeftRect.height
        )
        let target = CGFloat(Self.inputSize)
        let transformed = source
            .cropped(to: ciRect)
            .transformed(by: CGAffineTransform(translationX: -ciRect.minX, y: -ciRect.minY))
            .transformed(by: CGAffineTransform(scaleX: target / ciRect.width, y: target / ciRect.height))

        var pbOut: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOut) == kCVReturnSuccess,
              let pixelBuffer = pbOut else { return nil }

        ciContext.render(
            transformed,
            to: pixelBuffer,
            bounds: CGRect(x: 0, y: 0, width: target, height: target),
            colorSpace: colorSpace
        )
        return pixelBuffer
    }

    private static func makePixelBufferPool(size: Int) -> CVPixelBufferPool? {
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size,
            kCVPixelBufferHeightKey as String: size,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
        return pool
    }
}
