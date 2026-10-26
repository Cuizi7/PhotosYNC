import Foundation

public enum LivePhotoRetirementDecision: Equatable, Sendable { case eligible, retain(reasons: [String]) }

public enum LivePhotoRetirementPolicy {
    static let version = 2

    public static func evaluate(old: LivePhotoPreservationSnapshot, resourcePreserved: Bool) -> LivePhotoRetirementDecision {
        var reasons = [String]()
        if !resourcePreserved { reasons.append("原资源尚未核实") }
        if old.hasAdjustments != .value(false) || old.hasExtraResources != .value(false) || old.isSharedAlbum != .value(false) { reasons.append("旧项目包含不能迁移的内容或关联") }
        return reasons.isEmpty ? .eligible : .retain(reasons: reasons)
    }
    public static func mergeForCreation(photo: LivePhotoPreservationSnapshot, motion: LivePhotoPreservationSnapshot) -> LivePhotoPreservationSnapshot {
        var result = photo
        result.favorite = or(photo.favorite, motion.favorite); result.hidden = or(photo.hidden, motion.hidden)
        result.albumIDs = union(photo.albumIDs, motion.albumIDs); result.keywords = union(photo.keywords, motion.keywords)
        result.rating = merge(photo.rating, motion.rating); result.title = merge(photo.title, motion.title); result.caption = merge(photo.caption, motion.caption)
        return result
    }
    private static func merge<T>(_ a: PreservedField<T>, _ b: PreservedField<T>) -> PreservedField<T> {
        if a == b { return a }; if a == .emptyOrNotApplicable { return b }; if b == .emptyOrNotApplicable { return a }; return .unknown
    }
    private static func or(_ a: PreservedField<Bool>, _ b: PreservedField<Bool>) -> PreservedField<Bool> {
        if a == .value(true) || b == .value(true) { return .value(true) }
        if a.isKnown && b.isKnown { return .value(false) }; return .unknown
    }
    private static func union(_ a: PreservedField<[String]>, _ b: PreservedField<[String]>) -> PreservedField<[String]> {
        func values(_ f: PreservedField<[String]>) -> [String]? { switch f { case .value(let v): return v; case .emptyOrNotApplicable: return []; case .unknown: return nil } }
        guard let a = values(a), let b = values(b) else { return .unknown }; return .value(Set(a + b).sorted())
    }
    static var empty: LivePhotoPreservationSnapshot {
        var s = LivePhotoPreservationSnapshot(revision: "new")
        s.creationDate = .emptyOrNotApplicable; s.location = .emptyOrNotApplicable; s.favorite = .value(false); s.hidden = .value(false)
        s.rating = .emptyOrNotApplicable; s.title = .emptyOrNotApplicable; s.caption = .emptyOrNotApplicable; s.keywords = .value([]); s.albumIDs = .value([])
        s.hasAdjustments = .value(false); s.hasExtraResources = .value(false); s.isSharedAlbum = .value(false)
        return s
    }
}
