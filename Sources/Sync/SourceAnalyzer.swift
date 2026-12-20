import Foundation

struct SourceAnalyzer {
    let store: Store
    let encoder: VisualEncoder
    let budget: Int
    let reads: SourceReads
    let knownPhotos: PhotoContentIndex
    let allowed: () -> Bool

    private func check() throws {
        try Task.checkCancellation()
        if !allowed() { throw CancellationError() }
    }

    // Only the caller of a completed read may publish results to the store.
    func analyze(_ file: SourceFile) async throws -> Candidate {
        let prior = try store.cached(file.fileKey, part: .original, version: file.stamp)
        // Only a decoded image or an identified format can clear source filtering.
        let needInfo = prior.info == nil || (file.kind == .photo && prior.info?.imageType == nil &&
            !(prior.visualReady && prior.previous != nil))
        let needPrint = file.kind == .photo && !prior.visualReady && prior.limitedAt < budget
        let needContent = file.kind == .photo && prior.content == nil
        let knownCopy = prior.content.map { matchedPhoto($0, live: prior.info?.liveID != nil) } == true
        if let known = prior.info, !needInfo, (!needContent && (!needPrint || knownCopy)) || known.excludedFromSources {
            try await reads.validate(file)
            try check()
            return Candidate(file: file, analysis: Analysis(info: known, content: prior.content))
        }
        let (info, input) = try await reads.perform(file, for: .metadata) { [reads] progress in
            let input = file.kind == .photo
                ? try reads.openImage(file, progress) : Resource(file.url)
            if let known = prior.info, !needInfo { return (known, input) }
            let info = try await Media.inspect(input.url, kind: file.kind,
                                               onPreciseTiming: { reads.beginPreciseTiming(file) }, progress: progress)
            return (info, input)
        }
        try check()
        if needInfo { try store.saveInfo(info, key: file.fileKey, part: .original, version: file.stamp) }
        var item = Candidate(file: file, analysis: Analysis(info: info, content: prior.content))
        guard !info.excludedFromSources else { return item }
        if needContent { item.analysis.content = try await content(of: file, input: input) }
        guard needPrint else { return item }
        if let id = item.analysis.content, matchedPhoto(id, live: info.liveID != nil) { return item }
        do {
            let print = try await reads.perform(file, for: .pixels) { [encoder, budget] progress in
                defer { withExtendedLifetime(input) {} }
                return try await encoder.encode(input.url, budget: budget, previous: prior.previous,
                                                directSource: input.url == file.url, progress: progress)
            }
            try check()
            try store.savePrint(print, key: file.fileKey, part: .original, version: file.stamp)
        } catch MediaError.unavailable {
            item.needsModel = true
        } catch MediaError.overBudget {
            try check()
            try store.noteLimit(budget, key: file.fileKey, part: .original, version: file.stamp)
        }
        return item
    }

    private func matchedPhoto(_ id: ContentID, live: Bool) -> Bool {
        live ? knownPhotos.liveStill(id) != nil : knownPhotos.contains(id)
    }

    func content(of file: SourceFile, input: Resource) async throws -> ContentID {
        if file.kind == .video, let id = try store.cached(file.fileKey, part: .original, version: file.stamp).content {
            try await reads.validate(file)
            return id
        }
        let id = try await reads.perform(file, for: .content) { progress in
            try input.contentID(progress: progress)
        }
        try check()
        guard id.byteCount == file.byteCount else { throw SyncProblem("来源文件大小已变化") }
        try store.saveContent(id, key: file.fileKey, part: .original, version: file.stamp)
        return id
    }

    // A large directory can have many pending pairs. Keep their signatures
    // on disk until a complete group is ready to compare.
    func loadPrints(for group: inout [Candidate]) throws -> SourceFile? {
        for i in group.indices where group[i].file.kind == .photo {
            let file = group[i].file
            let prior = try store.cached(file.fileKey, part: .original, version: file.stamp)
            if prior.visualReady {
                group[i].analysis.visualChecked = true
                group[i].analysis.print = prior.previous
            } else if let id = prior.content, let target = knownPhotos.liveStill(id) {
                let library = try store.cached(target.key, part: .original, version: target.revision)
                if library.visualReady { group[i].analysis.print = library.previous }
            } else if prior.limitedAt >= budget && prior.content.map(knownPhotos.contains) != true {
                return file
            }
        }
        return nil
    }
}
