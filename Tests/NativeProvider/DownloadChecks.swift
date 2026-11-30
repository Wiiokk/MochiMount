import FileProvider
import Foundation

private struct Row: Decodable {
    let id: UUID
    let name: String
    let direction: String?
    let done: Int64
    let total: Int64?
    let state: String
    let cancellable: Bool?
    let retryKind: String?
    let issueKind: String?
    let itemID: String?
    let parentID: String?
}

@main enum DownloadChecks {
    static func main() async throws {
        let endpoint = URL(string: CommandLine.arguments[1])!
        let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let domain = NSFileProviderDomain(identifier: .init(UUID().uuidString), displayName: "Fixture")
        let activity = ProviderActivity(notificationName: .init("test.mochimount." + UUID().uuidString), directory: { _ in directory })
        let snapshot = directory.appendingPathComponent("activity.json")
        let legacy = #"{"id":"00000000-0000-0000-0000-000000000001","name":"old","done":3,"total":3,"state":"succeeded","message":"","started":1}"#
        try Data(("[" + legacy + "]").utf8).write(to: snapshot)
        let credentials = DAVAccessCredentials(endpoint: endpoint, username: "fixture", password: "fixture", connectionID: "synthetic")
        let size: Int64 = 1_048_576
        func rows() throws -> [Row] { try JSONDecoder().decode([Row].self, from: activity.snapshot(domain)) }
        func fetch(_ name: String, to url: URL) -> Task<(URL, ProviderItem), Error> {
            let progress = Progress(totalUnitCount: 1)
            let task = Task {
                try await ProviderDownload.fetch(endpoint.appendingPathComponent(name), credentials: credentials, requestedVersion: nil,
                    domain: domain, progress: progress, activity: activity, destination: { url }, makeItem: { entry in
                        try ProviderItem(id: .init(entry.name), parent: .rootContainer, entry: entry, domain: domain,
                                         readOnly: false, cachedLocal: .init(), cachedPinned: false)
                    })
            }
            progress.cancellationHandler = { task.cancel() }
            return task
        }
        @Sendable func observe(_ name: String, unknown: Bool = false) async throws -> Row {
            let deadline = ContinuousClock.now + .seconds(8)
            while ContinuousClock.now < deadline {
                let disk = try JSONDecoder().decode([Row].self, from: Data(contentsOf: snapshot))
                if let row = disk.first(where: { $0.name == name && $0.state == "running" && $0.done > 0 && $0.done < size }) {
                    precondition(row.direction == "download" && row.total == (unknown ? nil : size))
                    return row
                }
                try await Task.sleep(for: .milliseconds(40))
            }
            fatalError("No intermediate on-disk byte count for " + name)
        }
        func control(_ action: String) async throws {
            var request = URLRequest(url: endpoint.deletingLastPathComponent().appendingPathComponent(action))
            request.httpMethod = "POST"
            let (_, response) = try await URLSession.shared.data(for: request)
            precondition((response as? HTTPURLResponse)?.statusCode == 204)
        }
        let initialRows = try rows()
        precondition(initialRows.count == 1 && initialRows[0].direction == nil)
        let folder = ProviderTransferProgress(domain, "metadata-only", direction: .upload, activity: activity, reportsFailure: false)
        folder.finish()
        let upload = ProviderTransferProgress(domain, "upload", direction: .upload, activity: activity)
        upload.update(123, 456)
        let complete = directory.appendingPathComponent("received")
        let known = fetch("slow", to: complete)
        let unknownURL = directory.appendingPathComponent("indeterminate")
        let unknown = fetch("unknown", to: unknownURL)
        async let knownSample = observe("slow")
        async let unknownSample = observe("unknown", unknown: true)
        let samples = try await [knownSample, unknownSample]
        precondition(samples[0].id != samples[1].id)
        let concurrent = try rows()
        precondition(concurrent.filter { $0.state == "running" && $0.direction == "download" }.count == 2)
        precondition(concurrent.contains { $0.direction == "upload" && $0.done == 123 && $0.total == 456 })
        upload.update(456, 456)
        upload.finish()
        upload.update(1, 456) // A delayed observation cannot reopen a completed transfer.
        _ = try await (known.value, unknown.value)
        for file in [complete, unknownURL] {
            let bytes = try Data(contentsOf: file)
            precondition(bytes == Data(repeating: 1, count: Int(size)))
        }
        let completed = try rows()
        precondition(completed.count == 4)
        for id in samples.map(\.id) {
            let row = completed.first { $0.id == id }
            precondition(row?.state == "succeeded" && row?.done == size && row?.total == size)
        }
        print("Intermediate bytes from real GETs: \(samples[0].done)/\(size) and \(samples[1].done)/unknown; verified contents and concurrent upload direction.")

        let cancelledURL = directory.appendingPathComponent("cancelled")
        let cancel = fetch("cancel-slow", to: cancelledURL)
        let cancelRow = try await observe("cancel-slow")
        let other = NSFileProviderDomain(identifier: .init(UUID().uuidString), displayName: "Other")
        precondition(cancelRow.cancellable == true && !activity.cancelDownload(other, id: cancelRow.id))
        precondition(activity.cancelDownload(domain, id: cancelRow.id))
        do { _ = try await cancel.value; fatalError("Cancellation should fail") } catch is CancellationError {}
        let afterCancel = try rows().first { $0.id == cancelRow.id }
        precondition(afterCancel?.cancellable == false && !activity.cancelDownload(domain, id: cancelRow.id))
        precondition(afterCancel?.state == "cancelled" && (afterCancel?.done ?? -1) >= cancelRow.done)
        precondition(!FileManager.default.fileExists(atPath: cancelledURL.path))

        let lateURL = directory.appendingPathComponent("changed")
        let change = fetch("change-slow", to: lateURL)
        let changeRow = try await observe("change-slow")
        try await control("change")
        do { _ = try await change.value; fatalError("Changed version should fail") }
        catch { let error = error as NSError; precondition(error.domain == NSFileProviderErrorDomain && error.code == NSFileProviderError.versionNoLongerAvailable.rawValue) }
        let changed = try rows().first { $0.id == changeRow.id }
        precondition(changed?.state == "failed" && changed?.done == size && !FileManager.default.fileExists(atPath: lateURL.path))
        precondition(changed?.retryKind == "download" && changed?.itemID == "change-slow" &&
                     changed?.parentID == NSFileProviderItemIdentifier.rootContainer.rawValue && changed?.issueKind == "failed")

        try await control("break-length")
        let shortURL = directory.appendingPathComponent("short")
        do { _ = try await fetch("short", to: shortURL).value; fatalError("Size mismatch should fail") }
        catch FileCacheError.wrongLength {}
        let final = try rows()
        precondition(final.count == 7 && Set(final.map(\.id)).count == 7)
        let short = final.first { $0.name == "short" }
        precondition(short?.state == "failed" && short?.done == 15 && short?.total == size)
        precondition(!FileManager.default.fileExists(atPath: shortURL.path))
        precondition(!final.contains { $0.name == "metadata-only" })
        let (count, _) = try await URLSession.shared.data(from: endpoint.deletingLastPathComponent().appendingPathComponent("gets"))
        precondition(String(decoding: count, as: UTF8.self) == "5")
        let note = UUID()
        activity.record(domain: domain, id: note, name: "delete", message: "synthetic recovery", recoveryOnly: true)
        let activeDelete = try rows()
        precondition(!activeDelete.contains { $0.id == note })
        let restarted = ProviderActivity(directory: { _ in directory })
        let recovered = try JSONDecoder().decode([Row].self, from: restarted.snapshot(domain)).first { $0.id == note }
        precondition(recovered?.state == "failed" && recovered?.issueKind == "interrupted" && recovered?.retryKind == nil)
        activity.record(domain: domain, id: note, name: "delete", state: "succeeded", recoveryOnly: true)
        let afterDelete = try rows()
        precondition(afterDelete.count == 7)
        print("Five GETs, five download rows; legacy records, deletion recovery, cancellation, size rejection, and post-GET version conflict passed.")
    }
}
