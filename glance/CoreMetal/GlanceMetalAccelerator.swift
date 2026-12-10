//
//  GlanceMetalAccelerator.swift
//  glance
//
//  Metal GPU compute accelerator for Apple Silicon Unified Memory.
//  Falls back gracefully to `nil` if Metal is unavailable or the image uses an unsupported format.
//

import CoreFoundation
import CoreGraphics
import Foundation
import Metal

private nonisolated struct GlanceLumaParams {
    var width: UInt32
    var height: UInt32
    var bytesPerRow: UInt32
    var isBGRA: UInt32
    var gridW: UInt32
    var gridH: UInt32
}

private nonisolated struct GlanceLumaResult {
    var overallSum: UInt32
    var overallCount: UInt32
    var bgSum: UInt32
    var bgCount: UInt32
}

nonisolated final class GlanceMetalAccelerator: @unchecked Sendable {
    static let shared = GlanceMetalAccelerator()

    /// Metal Shading Language (C++14-based) compute kernel compiled at launch via `MTLDevice.makeLibrary(source:)`
    /// and cached automatically by macOS for the active Apple Silicon GPU architecture.
    private static let lumaKernelSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct GlanceLumaParams {
        uint width;
        uint height;
        uint bytesPerRow;
        uint isBGRA;
        uint gridW;
        uint gridH;
    };

    struct GlanceLumaOutput {
        atomic_uint overallSum;
        atomic_uint overallCount;
        atomic_uint bgSum;
        atomic_uint bgCount;
    };

    kernel void glance_measure_luma_buffer(
        device const uchar *pixels [[buffer(0)]],
        constant GlanceLumaParams &params [[buffer(1)]],
        device GlanceLumaOutput *output [[buffer(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= params.gridW || gid.y >= params.gridH) {
            return;
        }

        uint px = min((gid.x * params.width + params.width / 2u) / params.gridW, params.width - 1u);
        uint py = min((gid.y * params.height + params.height / 2u) / params.gridH, params.height - 1u);
        uint offset = py * params.bytesPerRow + px * 4u;

        float c0 = float(pixels[offset + 0u]);
        float c1 = float(pixels[offset + 1u]);
        float c2 = float(pixels[offset + 2u]);

        float r = params.isBGRA != 0u ? c2 : c0;
        float g = c1;
        float b = params.isBGRA != 0u ? c0 : c2;

        float luma = (0.2126f * r + 0.7152f * g + 0.0722f * b) * (1.0f / 255.0f);
        uint fixedLuma = uint(clamp(luma, 0.0f, 1.0f) * 65535.0f + 0.5f);

        atomic_fetch_add_explicit(&output->overallSum, fixedLuma, memory_order_relaxed);
        atomic_fetch_add_explicit(&output->overallCount, 1u, memory_order_relaxed);

        bool isTopBand = (gid.y * 18u) < (3u * params.gridH);
        bool isSideBand = (gid.x * 32u) < (6u * params.gridW) || (gid.x * 32u) >= (26u * params.gridW);
        if (isTopBand || isSideBand) {
            atomic_fetch_add_explicit(&output->bgSum, fixedLuma, memory_order_relaxed);
            atomic_fetch_add_explicit(&output->bgCount, 1u, memory_order_relaxed);
        }
    }
    """

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let lumaPipeline: MTLComputePipelineState?
    private let outputBuffer: MTLBuffer?
    private let lock = NSLock()
    private var stagingBuffer: MTLBuffer?
    private var stagingCapacity: Int = 0

    private init() {
        let compileOptions = MTLCompileOptions()
        compileOptions.mathMode = .fast
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.lumaKernelSource, options: compileOptions),
              let function = library.makeFunction(name: "glance_measure_luma_buffer"),
              let pipeline = try? device.makeComputePipelineState(function: function),
              let outBuf = device.makeBuffer(
                  length: MemoryLayout<GlanceLumaResult>.stride,
                  options: .storageModeShared
              )
        else {
            self.device = nil
            self.commandQueue = nil
            self.lumaPipeline = nil
            self.outputBuffer = nil
            return
        }
        self.device = device
        self.commandQueue = queue
        self.lumaPipeline = pipeline
        self.outputBuffer = outBuf
    }

    /// Computes overall and outer-border (background) Rec.709 luma (0...1) on the Metal GPU.
    /// Returns `nil` if Metal is unavailable or the `CGImage` isn't standard 8-bit 4-channel BGRA/RGBA.
    func measureLuma(of image: CGImage) -> (overall: Double, background: Double)? {
        guard let device, let commandQueue, let lumaPipeline, let outputBuffer else {
            return nil
        }
        guard image.bitsPerComponent == 8,
              image.bitsPerPixel == 32,
              image.width >= 32,
              image.height >= 18
        else { return nil }

        let bitmapInfo = image.bitmapInfo
        let alphaInfo = image.alphaInfo
        let byteOrder = bitmapInfo.intersection(.byteOrderMask)

        let isBGRA: UInt32
        if byteOrder == .byteOrder32Little,
           alphaInfo == .premultipliedFirst || alphaInfo == .noneSkipFirst || alphaInfo == .first {
            isBGRA = 1
        } else if (byteOrder == .byteOrder32Big || byteOrder.rawValue == 0),
                  alphaInfo == .premultipliedLast || alphaInfo == .noneSkipLast || alphaInfo == .last {
            isBGRA = 0
        } else {
            return nil
        }

        let width = image.width
        let height = image.height
        let bytesPerRow = image.bytesPerRow
        let requiredBytes = bytesPerRow * height
        guard bytesPerRow >= width * 4,
              requiredBytes > 0,
              let provider = image.dataProvider,
              let cfData = provider.data,
              CFDataGetLength(cfData) >= requiredBytes,
              let srcPtr = CFDataGetBytePtr(cfData)
        else { return nil }

        lock.lock()
        defer { lock.unlock() }

        if stagingBuffer == nil || stagingCapacity < requiredBytes {
            // Round up slightly to avoid re-allocating on minor resolution changes.
            let allocSize = max(requiredBytes, 1024 * 1024)
            guard let newBuffer = device.makeBuffer(length: allocSize, options: .storageModeShared) else {
                return nil
            }
            stagingBuffer = newBuffer
            stagingCapacity = allocSize
        }
        guard let pixelBuffer = stagingBuffer else { return nil }

        memcpy(pixelBuffer.contents(), srcPtr, requiredBytes)
        memset(outputBuffer.contents(), 0, MemoryLayout<GlanceLumaResult>.stride)

        let gridW: UInt32 = 64
        let gridH: UInt32 = 36
        var params = GlanceLumaParams(
            width: UInt32(width),
            height: UInt32(height),
            bytesPerRow: UInt32(bytesPerRow),
            isBGRA: isBGRA,
            gridW: gridW,
            gridH: gridH
        )

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder()
        else { return nil }

        encoder.setComputePipelineState(lumaPipeline)
        encoder.setBuffer(pixelBuffer, offset: 0, index: 0)
        encoder.setBytes(&params, length: MemoryLayout<GlanceLumaParams>.stride, index: 1)
        encoder.setBuffer(outputBuffer, offset: 0, index: 2)

        let threadsPerGroup = MTLSize(width: 8, height: 8, depth: 1)
        let threadgroupsPerGrid = MTLSize(
            width: (Int(gridW) + 7) / 8,
            height: (Int(gridH) + 7) / 8,
            depth: 1
        )
        encoder.dispatchThreadgroups(threadgroupsPerGrid, threadsPerThreadgroup: threadsPerGroup)
        encoder.endEncoding()

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        guard commandBuffer.status == .completed else { return nil }

        let result = outputBuffer.contents().load(as: GlanceLumaResult.self)
        guard result.overallCount > 0 else { return nil }

        let overall = Double(result.overallSum) / (Double(result.overallCount) * 65535.0)
        let background = result.bgCount > 0
            ? Double(result.bgSum) / (Double(result.bgCount) * 65535.0)
            : overall
        return (overall, background)
    }
}
