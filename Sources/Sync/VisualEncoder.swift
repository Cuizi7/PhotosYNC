import Accelerate
import CoreML
import CryptoKit
import ImageIO

// Serial isolation keeps only one decoding workspace and one model in use.
actor VisualEncoder {
    private let modelURL: URL
    private var compiled: URL?
    private var model: MLModel?
    private var retryAfter = Date.distantPast

    init(modelURL: URL) { self.modelURL = modelURL }

    deinit {
        if let compiled { try? FileManager.default.removeItem(at: compiled) }
    }

    func encode(_ url: URL, budget: Int, previous: Fingerprint? = nil) throws -> Fingerprint? {
        try Task.checkCancellation()
        let image = try OriginalImage(url)
        guard ["public.jpeg", "public.png", "public.heic", "public.heif"].contains(image.type),
              CGImageSourceGetCount(image.source) == 1 else { return nil }
        let input = try tensor(image, budget: budget)
        let digest = input.withUnsafeBytes { Data(SHA256.hash(data: $0)) }
        let vector: [Float]
        if let previous, previous.digest == digest, previous.vector.count == 1024 {
            vector = previous.vector
        } else {
            try Task.checkCancellation()
            vector = try infer(input)
        }
        let rotated = (image.properties[kCGImagePropertyOrientation as String] as? Int ?? 1) >= 5
        return Fingerprint(width: rotated ? image.height : image.width,
                           height: rotated ? image.width : image.height, vector: vector, digest: digest)
    }

    private func tensor(_ photo: OriginalImage, budget: Int) throws -> MLMultiArray {
        let side = 320
        // Reserve two high depth decode surfaces, the RGBA raster and RGB float planes.
        let fixed = side * side * 16
        guard budget > fixed, photo.width <= (budget - fixed) / 16 / photo.height else { throw MediaError.overBudget }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(4096, max(photo.width, photo.height))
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
