import CryptoKit
import Darwin
import Foundation

/// The extension can be killed between parking and naming a replacement. The lock is released by the
/// kernel on exit; only an abandoned transaction is eligible for conservative recovery.
final class ProviderRecovery: @unchecked Sendable {
    private struct Record: Codable {
        let original: URL
        let backup: URL
        let target: URL?
        let deleting: Bool
        var backupSHA256: Data?
        var preparingDeletion: Bool?
    }
    private let file: URL
    private let descriptor: Int32
    private let armedRecord: Data?

    static func recordCount(_ c: DAVAccessCredentials) throws -> Int {
        try FileManager.default.contentsOfDirectory(at: directory(c), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("MochiMount-Recovery-") || $0.lastPathComponent.hasPrefix("KCloud-Recovery-") }.count
    }

    static func directory(_ c: DAVAccessCredentials) throws -> URL {
        let address = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let identity = Data([c.connectionID, c.username, c.endpoint.absoluteString].joined(separator: "\u{0}").utf8)
        let key = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        let dir = address.appendingPathComponent("KCloud+Provider/Recovery/" + key, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    init(_ source: URL, backup: URL, to target: URL?, deleting: Bool, credentials: DAVAccessCredentials, backupSHA256: Data? = nil) throws {
        let dir = try Self.directory(credentials)
        let file = dir.appendingPathComponent(backup.lastPathComponent)
        let descriptor = open(file.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_RDWR | O_EXLOCK, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        do {
            var record = Record(original: source, backup: backup, target: target, deleting: deleting, backupSHA256: backupSHA256)
            if deleting && backupSHA256 != nil {
                self.armedRecord = try JSONEncoder().encode(record)
                record.preparingDeletion = true
            } else { self.armedRecord = nil }
            let bytes = try JSONEncoder().encode(record)
            try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).write(contentsOf: bytes)
            guard fsync(descriptor) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            unlink(file.path)
            close(descriptor)
            throw error
        }
        self.file = file
        self.descriptor = descriptor
    }

    /// Persist the point of no automatic restoration before sending DELETE. The exclusive
    /// descriptor stays locked throughout. An interrupted rewrite is deliberately unreadable.
    func armDeletion() throws {
        guard let armedRecord else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        try handle.truncate(atOffset: 0)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: armedRecord)
        guard fsync(descriptor) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    func resolved() { _ = unlink(file.path) }
    deinit { close(descriptor) }

    /// If a replacement's original name is empty and the commit target is also absent, move the
    /// parked original back with Overwrite:F. Ambiguous states and acknowledged deletes stay intact.
    static func recover(_ c: DAVAccessCredentials, authorize: () async throws -> Void = {}) async {
        guard let dir = try? directory(c), let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for file in files {
            guard !Task.isCancelled else { return }
            // Previous releases may still have a journal and its matching remote backup.
            let name = file.lastPathComponent
            guard let prefix = ["MochiMount-Recovery-", "KCloud-Recovery-"].first(where: name.hasPrefix),
                  UUID(uuidString: String(name.dropFirst(prefix.count))) != nil else { continue }
            let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_EXLOCK)
            guard fd >= 0 else { continue }
            do {
                defer { close(fd) }
                guard let data = try FileHandle(fileDescriptor: fd,closeOnDealloc: false).read(upToCount: 32769),
                      data.count <= 32768, let record = try? JSONDecoder().decode(Record.self, from: data),
                      record.backup.lastPathComponent == file.lastPathComponent,
                      record.original.deletingLastPathComponent().pathComponents == record.backup.deletingLastPathComponent().pathComponents else { continue }
                try DAVFiles.validateTarget(record.original, under: c.endpoint)
                try DAVFiles.validateTarget(record.backup, under: c.endpoint)
                if let target = record.target { try DAVFiles.validateTarget(target, under: c.endpoint) }
                guard let parked = try await DAVFiles.metadata(at: record.backup, credentials: c) else { _ = unlink(file.path); continue }
                guard !record.deleting || (record.preparingDeletion == true && record.backupSHA256 != nil),
                      try await DAVFiles.metadata(at: record.original, credentials: c) == nil else { continue }
                if let target = record.target, target.pathComponents != record.original.pathComponents,
                   try await DAVFiles.metadata(at: target, credentials: c) != nil { continue }
                if let expected = record.backupSHA256 {
                    guard try await ProviderDAVWrites.fingerprint(parked, c) == expected else { continue }
                }
                do { try await authorize(); try Task.checkCancellation() }
                catch { return }
                try await DAVFiles.move(parked, to: record.original, credentials: c)
                _ = unlink(file.path)
            } catch { continue }
        }
    }
}
