import Accelerate
import Foundation

struct Fingerprint: Equatable, Sendable {
    let width, height: Int
    let vector: [Float]
    let digest: Data
    var size: PhotoSize { PhotoSize(width, height) }
}

struct PhotoSize {
    let short, long: Int
    var pixels: Int { short * long }

    init(_ width: Int, _ height: Int) {
        short = min(width, height)
        long = max(width, height)
    }

    func covers(_ other: Self, score: Float, protectingEdits: Bool = false) -> Bool {
        score >= Matching.threshold && other.short > 0 && short >= other.short && long >= other.long
            && (!protectingEdits || pixels > other.pixels)
    }
}

// Compare only after identity or visual similarity is established. A larger
// external original can be imported without deleting the existing edited item.
struct PhotoQuality: Comparable {
    let size: PhotoSize
    let edited: Bool
    let bytes: Int

    init(width: Int, height: Int, edited: Bool = false, bytes: Int) {
        size = PhotoSize(width, height)
        self.edited = edited
        self.bytes = bytes
    }

    init(_ fp: Fingerprint, edited: Bool = false, bytes: Int) {
        self.init(width: fp.width, height: fp.height, edited: edited, bytes: bytes)
    }

    private var rank: (Int, Int, Int) { (size.pixels, edited ? 1 : 0, bytes) }
    static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }
    static func == (a: Self, b: Self) -> Bool { a.rank == b.rank }

    func canReplace(_ old: Self, score: Float) -> Bool {
        self > old && size.covers(old.size, score: score, protectingEdits: old.edited)
    }
}

// A historical or edited image can explain a skip but never authorize removal.
struct PhotoReference {
    let id: String
    let quality: PhotoQuality
    var present = true
    var original = true
}

struct PhotoMatch {
    private(set) var winner: PhotoReference?
    private(set) var lower = [String]()
    var preferred: String?
    var deferred = false

    mutating func consider(_ candidate: PhotoReference, source: PhotoQuality, score: Float) {
        let quality = candidate.quality
        if quality >= source && quality.size.covers(source.size, score: score) {
            if let winner {
                if quality != winner.quality {
                    guard quality > winner.quality else { return }
                } else if (candidate.id == preferred) != (winner.id == preferred) {
                    guard candidate.id == preferred else { return }
                } else if candidate.present != winner.present {
                    guard candidate.present else { return }
                } else if candidate.id >= winner.id { return }
            }
            self.winner = candidate
            lower.removeAll()
        } else if winner == nil && candidate.present && candidate.original && source.canReplace(quality, score: score) {
            lower.append(candidate.id)
        }
    }
}

struct Match {
    let target: String
    let reason: SkipReason
    var matchedID: String?
}

enum OriginalMatch { case identical(Match), missingEvidence, noMatch }

// Raw values are part of the existing file history and log format.
enum SkipReason: String {
    case original = "原件内容相同"
    case edited = "与图库编辑版内容相同"
    case visual = "视觉匹配且尺寸覆盖"
    case sameVideo = "同名视频且无明确冲突"
    case live = "已有对应实况照片"
    case removedLive = "已移除的实况照片"
}

struct BatchMatcher {
    enum Decision {
        case skip(Match)
        case waitForModel
        case waitForOriginal
        case save(replacing: [String])
    }

    // Matrix results describe the start of the batch. Only successful saves
    // can add references before the next matrix query.
    private var saved = [(id: String, print: Fingerprint, quality: PhotoQuality)]()

    // Preserve the positions of videos and exact-only images.
    static func prioritized(_ inputs: [Candidate]) -> [Candidate] {
        let photos = inputs.indices.compactMap { i in
            inputs[i].analysis.print.map { (slot: i, quality: PhotoQuality($0, bytes: inputs[i].file.byteCount)) }
        }
        guard photos.count > 1 else { return inputs }
        let ordered = photos.sorted { $0.quality > $1.quality }
        var result = inputs
        for (photo, preferred) in zip(photos, ordered) { result[photo.slot] = inputs[preferred.slot] }
        return result
    }

    func decide(_ input: Candidate, original: OriginalMatch, photo: PhotoMatch,
                modelAvailable: Bool, sameVideo: String?) -> Decision {
        if case let .identical(match) = original { return .skip(match) }
        if input.file.kind == .video {
            if let sameVideo { return .skip(Match(target: sameVideo, reason: .sameVideo)) }
            if case .missingEvidence = original { return .waitForOriginal }
            return .save(replacing: [])
        }
        if !modelAvailable && (!input.analysis.visualChecked || input.analysis.print != nil) {
            return .waitForModel
        }
        let visual = match(input, library: photo)
        if let winner = visual.winner { return .skip(Match(target: winner.id, reason: .visual)) }
        if case .missingEvidence = original { return .waitForOriginal }
        return .save(replacing: visual.lower)
    }

    mutating func register(_ target: Asset, from input: Candidate) {
        guard let fp = input.analysis.print else { return }
        saved.append((target.id, fp, PhotoQuality(fp, edited: target.edited, bytes: input.file.byteCount)))
    }

    private func match(_ input: Candidate, library: PhotoMatch) -> PhotoMatch {
        guard let fp = input.analysis.print else { return library }
        let source = PhotoQuality(fp, bytes: input.file.byteCount)
        var result = library
        for photo in saved {
            result.consider(PhotoReference(id: photo.id, quality: photo.quality), source: source,
                            score: Matching.similarity(fp, photo.print))
        }
        return result
    }
}

enum Matching {
    static let threshold: Float = 0.98

    static func covers(_ candidate: Fingerprint, source: Fingerprint, edited: Bool = false) -> Bool {
        candidate.size.covers(source.size, score: similarity(candidate, source), protectingEdits: edited)
    }

    static func similarity(_ a: Fingerprint, _ b: Fingerprint) -> Float {
        guard a.vector.count == b.vector.count, !a.vector.isEmpty else { return 0 }
        return vDSP.dot(a.vector, b.vector)
    }

    static func sameVideo(_ a: MediaInfo, _ b: MediaInfo) -> Bool {
        if let lhs = a.camera, let rhs = b.camera, lhs != rhs { return false }
        if let lhs = a.second, let rhs = b.second, lhs != rhs { return false }
        return true
    }
}
