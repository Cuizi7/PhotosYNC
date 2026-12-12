import Foundation

final class FixtureDirectory {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    var database: URL { root.appendingPathComponent("records.sqlite") }

    init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }

    func directory(_ path: String) throws -> URL {
        let dir = root.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    func put(_ path: String, _ original: String = "plain.jpg") throws -> URL {
        let target = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Fixtures.original(original), to: target)
        return target
    }

    deinit { try? FileManager.default.removeItem(at: root) }
}
