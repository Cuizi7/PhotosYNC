import Foundation
enum MediaKind: String, Codable, Sendable { case photo, video }

struct MediaInfo: Codable, Equatable, Sendable {
    let kind: MediaKind
    var liveID: String?
    var camera: String?
    var second: Int64?
    var hasAudio = false
    var imageType: String?

    var excludedFromSources: Bool {
        guard let imageType else { return false }
        if imageType == "com.adobe.photoshop-image" { return true }
        guard let type = UTType(imageType) else { return false }
        return type.conforms(to: .tiff) || type.conforms(to: .rawImage)
    }
}

enum MediaError: LocalizedError {
    case invalid, overBudget, memoryBusy, unavailable, originalTooLarge, spaceBusy
    var errorDescription: String? {
        switch self {
        case .invalid: return "无法读取原始媒体"
        case .overBudget: return "图像超出内存上限。提高预算或文件变化后再分析。"
        case .memoryBusy: return "图像处理内存暂时被其他图片占用，将稍后重试"
        case .originalTooLarge: return "单个原件超出临时空间上限"
        case .spaceBusy: return "临时空间暂时被其他原件占用，将稍后重试"
        case .unavailable: return "视觉模型暂不可用"
        }
    }
}


import AVFoundation
import ImageIO
import UniformTypeIdentifiers

struct OriginalImage {
    let source: CGImageSource
    let index: Int
    let properties: [String: Any]
    let width, height: Int
    let type: String

    init(_ url: URL, progress: (() -> Void)? = nil) throws {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        // With a callback-based CGDataProvider, ImageIO may request the
        // entire compressed file just to read its header. Keep the URL path.
        guard let src = CGImageSourceCreateWithURL(url as CFURL, options),
              let uti = CGImageSourceGetType(src) else { throw MediaError.invalid }
        progress?()
        try Task.checkCancellation()
        let primary = CGImageSourceGetPrimaryImageIndex(src)
        guard let metadata = CGImageSourceCopyPropertiesAtIndex(src, primary, nil) as? [String: Any],
              CGImageSourceGetStatusAtIndex(src, primary) == .statusComplete,
              let w = metadata[kCGImagePropertyPixelWidth as String] as? Int, w > 0,
              let h = metadata[kCGImagePropertyPixelHeight as String] as? Int, h > 0 else { throw MediaError.invalid }
        progress?()
        source = src
        index = primary
        properties = metadata
        type = uti as String
        width = w
        height = h
    }
}

enum Media {
    static func inspect(_ url: URL, kind: MediaKind, native: Bool = false,
                        onPreciseTiming: (() -> Void)? = nil, progress: (() -> Void)? = nil) async throws -> MediaInfo {
        try Task.checkCancellation()
        switch kind {
        case .photo:
            let image = try OriginalImage(url, progress: progress)
            var info = MediaInfo(kind: .photo, imageType: image.type)
            if ["public.heic", "public.heif", "public.jpeg"].contains(image.type),
               let maker = image.properties[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any] {
                info.liveID = nonempty(maker["17"] as? String)
            }
            return info
        case .video:
            do {
                return try await readVideo(url, native: native, progress: progress)
            } catch {
                let failure = error as NSError
                let status = failure.domain == AVFoundationErrorDomain
                    ? failure.userInfo[NSUnderlyingErrorKey] as? NSError : failure
                guard status?.domain == NSOSStatusErrorDomain, status?.code == -12979 else { throw error }
                // Some MPEG streams need a full timing scan. Retry only this failure, once.
                try Task.checkCancellation()
                onPreciseTiming?()
                return try await readVideo(url, native: native, progress: progress, preciseTiming: true)
            }
        }
    }

    private static func readVideo(_ url: URL, native: Bool, progress: (() -> Void)?,
                                  preciseTiming: Bool = false) async throws -> MediaInfo {
        // Keep the file URL so AVFoundation can seek without streaming the entire movie.
        let options = preciseTiming ? [AVURLAssetPreferPreciseDurationAndTimingKey: true] : nil
        let asset = AVURLAsset(url: url, options: options)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do {
                return try await video(asset, native: native, progress: progress)
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            asset.cancelLoading()
        }
    }

    static func inspectMotion(seconds: Double, native: Bool) -> Bool {
        native || !seconds.isFinite || seconds <= 10
    }

    private static func nonempty(_ raw: String?) -> String? {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return raw
    }

    static func captureSecond(_ stamp: String) -> Int64? {
        guard stamp.range(of: #"T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:?\d{2})$"#,
                          options: .regularExpression) != nil else { return nil }
        let parser = ISO8601DateFormatter()
        if stamp.contains(".") { parser.formatOptions.insert(.withFractionalSeconds) }
        return parser.date(from: stamp).map { Int64(floor($0.timeIntervalSince1970)) }
    }

    private static func video(_ asset: AVAsset, native: Bool, progress: (() -> Void)?) async throws -> MediaInfo {
        func advanced() throws {
            try Task.checkCancellation()
            progress?()
        }
        guard try await !asset.loadTracks(withMediaType: .video).isEmpty else { throw MediaError.invalid }
        try advanced()
        let (items, duration) = try await asset.load(.metadata, .duration)
        try advanced()
        func value(_ ids: AVMetadataIdentifier...) async throws -> String? {
            for id in ids {
                var values = Set<String>()
                for item in items where item.identifier == id {
                    if let s = nonempty(try await item.load(.stringValue)) { values.insert(s) }
                }
                if !values.isEmpty { return values.count == 1 ? values.first : nil }
            }
            return nil
        }
        var result = MediaInfo(kind: .video)
        result.hasAudio = try await !asset.loadTracks(withMediaType: .audio).isEmpty
        try advanced()
        result.second = try await value(.quickTimeMetadataCreationDate).flatMap(captureSecond)
        if let make = try await value(.quickTimeMetadataMake, .quickTimeUserDataMake),
           let model = try await value(.quickTimeMetadataModel, .quickTimeUserDataModel) {
            result.camera = [make, model].map {
                $0.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
            }.joined(separator: "\n")
        }
        if inspectMotion(seconds: duration.seconds, native: native),
           let id = try await value(.quickTimeMetadataContentIdentifier) {
            for track in try await asset.loadTracks(withMediaType: .metadata) {
                try advanced()
                if try await containsStillFrame(asset, track, progress: progress) {
                    result.liveID = id
                    break
                }
            }
        }
        try Task.checkCancellation()
        return result
    }

    // An identifier or a track declaration alone cannot prove a Live Photo.
    private static func containsStillFrame(_ asset: AVAsset, _ track: AVAssetTrack, progress: (() -> Void)?) async throws -> Bool {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { throw MediaError.invalid }
        reader.add(output)
        let timed = AVAssetReaderOutputMetadataAdaptor(assetReaderTrackOutput: output)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard reader.startReading() else { throw reader.error ?? MediaError.invalid }
            defer { reader.cancelReading() }
            progress?()
            while let group = timed.nextTimedMetadataGroup() {
                try Task.checkCancellation()
                progress?()
                guard group.timeRange.start.isNumeric, group.timeRange.start >= .zero else { continue }
                for item in group.items where item.identifier?.rawValue == "mdta/com.apple.quicktime.still-image-time" {
                    if try await item.load(.numberValue) != nil { return true }
                }
            }
            try Task.checkCancellation()
            if let error = reader.error { throw error }
            return false
        } onCancel: {
            reader.cancelReading()
        }
    }
}
