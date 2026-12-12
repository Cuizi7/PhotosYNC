import Foundation
struct Fingerprint: Equatable, Sendable {
    let width, height: Int
    let vector: [Float]
    let digest: Data
}

import Accelerate

enum Matching {
    static func covers(_ candidate: Fingerprint, source: Fingerprint) -> Bool {
        candidate.coversSize(of: source) && similarity(candidate, source) >= 0.98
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

extension Fingerprint {
    func coversSize(of other: Fingerprint) -> Bool {
        other.width > 0 && other.height > 0 &&
        min(width, height) >= min(other.width, other.height) &&
        max(width, height) >= max(other.width, other.height)
    }
}
