import Foundation

// An observation made after enumeration can invalidate a match, but cannot
// turn a live link into a deletion. The next complete catalog decides that.
final class IndexChanges {
    private(set) var summary = LibraryChanges()
    private(set) var hasUnidentifiedLive = false
    private var invalid = [String: RelationshipPresence.State]()
    private var digests = Set<ContentID>()
    private var identities = Set<String>()
    private var names = Set<String>()
    private var sizes = [MediaKind: Set<Int?>]()

    func isInvalid(_ id: String) -> Bool { invalid[id] != nil }
    func presence(_ id: String) -> RelationshipPresence.State? { invalid[id] }
    func refreshed() { summary.refreshed += 1 }
    func deferDecision() { summary.deferred += 1 }

    func invalidate(_ asset: Asset, current: Asset?) {
        guard !isInvalid(asset.id) else { return }
        if let current {
            invalid[asset.id] = .present
            // An undated notification alone is not a changed catalog. If
            // anything depends on the item, that decision will be deferred.
            if asset.revision != nil || current != asset { deferDecision() }
            // Only objects that still exist can make an unknown size block a
            // whole class of inputs. A disappearance needs a direct connection.
            sizes[current.kind, default: []].insert(current.resourceSizes[.original])
            if current.kind == .video { names.insert(current.name) }
            if current.parts.contains(.motion) { sizes[.video, default: []].insert(current.resourceSizes[.motion]) }
            if current.live { hasUnidentifiedLive = true }
        } else {
            invalid[asset.id] = .unknown
            summary.disappeared += 1
        }
    }

    func hold(_ content: ContentID?) {
        if let content { digests.insert(content) }
    }

    func holds(_ content: ContentID) -> Bool { digests.contains(content) }

    func holdPair(_ identity: String?) {
        if let identity { identities.insert(identity) }
    }

    func holdVideo(_ name: String) { names.insert(name) }
    func affectsPair(_ identity: String) -> Bool { hasUnidentifiedLive || identities.contains(identity) }

    func affects(_ input: Candidate) -> Bool {
        if let content = input.analysis.content, digests.contains(content) { return true }
        if input.file.kind == .video && names.contains(input.file.name) { return true }
        if let id = input.info.liveID, affectsPair(id) { return true }
        guard let lengths = sizes[input.file.kind] else { return false }
        return lengths.contains(input.file.byteCount) || lengths.contains(nil)
    }
}
