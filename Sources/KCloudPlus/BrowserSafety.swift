import Foundation

/// Browser actions must never escape the currently enabled Finder domain.
/// Only Finder can resolve pending local edits and dispatch a protected deletion.
enum BrowserSafety {
    static func relative(_ remote: URL, endpoint: URL) throws -> [String] {
        try DAVFiles.validateTarget(remote, under: endpoint)
        let path = Array(remote.pathComponents.dropFirst(endpoint.pathComponents.count))
        guard !path.isEmpty, path.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.utf8.contains(0) }) else {
            throw DAVFileError.invalidPath
        }
        return path
    }

    static func finderSelection(_ path: [String], in root: URL, rules: FinderTrashSnapshot) throws -> URL {
        guard root.isFileURL, !path.isEmpty, path.first != rules.reservedDirectory,
              path.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") }) else {
            throw DAVFileError.invalidPath
        }
        let candidate = path.reduce(root) { $0.appendingPathComponent($1) }
        guard candidate.standardizedFileURL.pathComponents == root.standardizedFileURL.pathComponents + path else {
            throw DAVFileError.invalidPath
        }
        return candidate
    }

    // With no provider to consult, refuse writes to possible recovery vaults.
    static func possibleVault(_ path: [String]) -> Bool {
        guard let first = path.first else { return false }
        let prefix = "MochiMount-回收区-"
        return first.hasPrefix(prefix) && UUID(uuidString: String(first.dropFirst(prefix.count))) != nil
    }
}
