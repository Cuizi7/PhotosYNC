import Accelerate
import CoreML
import CryptoKit
import ImageIO
import os

// Serialize local temporary inputs and all model work. A direct source
// must never hold the encoder while waiting for the filesystem.
actor VisualEncoder {
    private static let thumbnailLimit = 4_096
    private nonisolated let decodingBytes = OSAllocatedUnfairLock(initialState: 0)
    private let modelURL: URL
    private var compiled: URL?
    private var model: MLModel?
    private var retryAfter = Date.distantPast

    init(modelURL: URL) { self.modelURL = modelURL }

    deinit {
        if let compiled { try? FileManager.default.removeItem(at: compiled) }
    }

    private struct Prepared {
        let input: MLMultiArray
        let width, height: Int
    }

    func encode(_ url: URL, budget: Int, previous: Fingerprint? = nil,
                directSource: Bool = false, progress: (() -> Void)? = nil) async throws -> Fingerprint? {
        let prepared: Prepared?
        if directSource {
            prepared = try await readSource(url, budget: budget, progress: progress)
        } else {
            prepared = try prepare(url, budget: budget, progress: progress)
        }
        try Task.checkCancellation()
        guard let prepared else { return nil }
        let input = prepared.input
        let digest = input.withUnsafeBytes { Data(SHA256.hash(data: $0)) }
        let vector: [Float]
        if let previous, previous.digest == digest, previous.vector.count == 1024 {
            vector = previous.vector
        } else {
            try Task.checkCancellation()
            vector = try infer(input)
        }
        return Fingerprint(width: prepared.width, height: prepared.height, vector: vector, digest: digest)
    }

    private nonisolated func readSource(_ url: URL, budget: Int, progress: (() -> Void)?) async throws -> Prepared? {
        try prepare(url, budget: budget, progress: progress)
    }

    private nonisolated func prepare(_ url: URL, budget: Int, progress: (() -> Void)?) throws -> Prepared? {
        try Task.checkCancellation()
        let image = try OriginalImage(url, progress: progress)
        guard ["public.jpeg", "public.png", "public.heic", "public.heif"].contains(image.type),
              CGImageSourceGetCount(image.source) == 1 else { return nil }
        let rotated = (image.properties[kCGImagePropertyOrientation as String] as? Int ?? 1) >= 5
        return Prepared(input: try tensor(image, at: url, budget: budget, progress: progress), width: rotated ? image.height : image.width,
                        height: rotated ? image.width : image.height)
    }

    private nonisolated func jpegWorkingBytes(_ photo: OriginalImage, at url: URL, available: Int) -> Int? {
        let long = max(photo.width, photo.height), short = min(photo.width, photo.height)
        let limit = Self.thumbnailLimit
        guard photo.type == "public.jpeg", long > limit, long <= Int(UInt16.max),
              photo.properties[kCGImagePropertyDepth as String] as? Int == 8,
              let color = photo.properties[kCGImagePropertyColorModel as String] as? String,
              [kCGImagePropertyColorModelRGB as String, kCGImagePropertyColorModelGray as String].contains(color),
              let compressed = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, compressed >= 0 else { return nil }

        // Allow for full-size JPEG scratch space, two 8-bit RGBA thumbnail surfaces,
        // and the compressed input. The thumbnail's long edge is capped by ImageIO.
        let thumbnailShort = (limit * short + long - 1) / long
        let working = 13 * long * short + 8 * limit * thumbnailShort
        guard working <= available, compressed <= available - working else { return nil }
        return working + compressed
    }

    private nonisolated func tensor(_ photo: OriginalImage, at url: URL, budget: Int, progress: (() -> Void)?) throws -> MLMultiArray {
        let side = 320
        // Reserve two high depth decode surfaces, the RGBA raster and RGB float planes.
        let fixed = side * side * 16
        guard budget > fixed else { throw MediaError.overBudget }
        let available = budget - fixed
        let required: Int
        if photo.width <= available / 16 / photo.height {
            required = fixed + photo.width * photo.height * 16
        } else if let jpeg = jpegWorkingBytes(photo, at: url, available: available) {
            required = fixed + jpeg
        } else {
            throw MediaError.overBudget
        }
        try decodingBytes.withLock { used in
            guard used <= budget - required else { throw MediaError.memoryBusy }
            used += required
        }
        defer { decodingBytes.withLock { $0 -= required } }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(Self.thumbnailLimit, max(photo.width, photo.height))
        ]
        guard let frame = CGImageSourceCreateThumbnailAtIndex(photo.source, photo.index, options as CFDictionary),
              let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: 4 * side, space: srgb,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { throw MediaError.invalid }
        defer { withExtendedLifetime(context) {} }
        context.interpolationQuality = .high
        context.draw(frame, in: CGRect(x: 0, y: 0, width: side, height: side))
        // ImageIO may have buffered every byte while reading the header.
        progress?()
        try Task.checkCancellation()

        let array = try MLMultiArray(shape: [1, 3, 320, 320], dataType: .float32)
        let mean: [Float] = [0.485, 0.456, 0.406], std: [Float] = [0.229, 0.224, 0.225]
        array.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, strides in
            for channel in 0..<3 {
                for row in 0..<side {
                    let offset = channel * strides[1] + row * strides[2]
                    for x in 0..<side {
                        let value = Float(pixels[(row * side + x) * 4 + channel]) / 255
                        buffer[offset + x * strides[3]] = (value - mean[channel]) / std[channel]
                    }
                }
            }
        }
        return array
    }

    private func infer(_ input: MLMultiArray) throws -> [Float] {
        guard Date() >= retryAfter else { throw MediaError.unavailable }
        #if arch(arm64)
        let options: [MLComputeUnits] = [.cpuAndNeuralEngine, .cpuAndGPU]
        #else
        let options: [MLComputeUnits] = [.cpuAndGPU]
        #endif
        for units in options {
            do {
                if model == nil {
                    if modelURL.pathExtension == "mlpackage", compiled == nil {
                        compiled = try MLModel.compileModel(at: modelURL)
                    }
                    let config = MLModelConfiguration()
                    config.computeUnits = units
                    model = try MLModel(contentsOf: compiled ?? modelURL, configuration: config)
                }
                let features = try MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(multiArray: input)])
                guard let output = try model?.prediction(from: features).featureValue(for: "embedding")?.multiArrayValue,
                      output.dataType == .float32, output.count == 1024 else { throw MediaError.unavailable }
                let values = (0..<1024).map { output[$0].floatValue }
                let norm = sqrt(vDSP.dot(values, values))
                guard norm.isFinite, norm > 0 else { throw MediaError.unavailable }
                return vDSP.divide(values, norm)
            } catch { model = nil }
        }
        retryAfter = Date().addingTimeInterval(60)
        throw MediaError.unavailable
    }
}
