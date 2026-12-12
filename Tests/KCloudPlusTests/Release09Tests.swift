import Foundation
import Testing
@testable import KCloudPlus

struct Release09Tests {
    @Test func retryPagesDrainAndBackOff() {
        let now = Date()
        let ids = (0..<37).map { _ in UUID() }
        var checks = Dictionary(uniqueKeysWithValues: ids.map { ($0, UploadCloudCheck(result: .unavailable, checkedAt: now, name: nil, failure: .transient)) })
        checks[ids[34]]?.failure = .authorization
        checks[ids[35]] = UploadCloudCheck(result: .contentMismatch, checkedAt: now, name: nil)
        checks[ids[36]] = UploadCloudCheck(result: .unavailable, checkedAt: now.addingTimeInterval(-700000), name: nil, failure: .transient)
        var queue = ReceiptBackoff()
        var seen = Set<UUID>()
        for count in [12, 12, 10, 0] {
            let page = queue.page(ids: ids + ids, checks: checks, at: now)
            #expect(page.count == count)
            for id in page {
                #expect(seen.insert(id).inserted)
                queue.sent(id, at: now)
            }
        }
        #expect(seen == Set(ids.prefix(34)))
        #expect(queue.page(ids: ids, checks: checks, at: now.addingTimeInterval(29)).isEmpty)
        let later = now.addingTimeInterval(35)
        #expect(queue.page(ids: ids, checks: checks, at: later).count == 12)
        for _ in 0..<3 { queue.sent(ids[0], at: now) }
        #expect(queue.page(ids: [ids[0]], checks: checks, at: now.addingTimeInterval(86400)).isEmpty)
    }

    @Test func estimateDoesNotChangeVerificationOrChargeOtherDomains() throws {
        let suite = UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        TrafficMeter.record(812, kind: .verification, account: "fixture", defaults: prefs)
        TrafficMeter.record(123, kind: .upload, account: "fixture", defaults: prefs)
        TrafficMeter.record(12, kind: .download, account: "fixture", defaults: prefs)
        #expect(TrafficMeter.read("other", defaults: prefs).last?.total == 0)
        let rows = TrafficMeter.read("fixture", defaults: prefs)
        #expect(rows.count == 7)
        #expect(rows.last?.verification == 812)
        #expect(rows.last?.total == 947)
        let combined = TrafficMeter.week(rows + rows + [.init(date: .distantPast, upload: 700)])
        #expect(combined.last?.total == 1894)
        #expect(combined.first?.total == 0)
    }

    @Test func networkPreferencesRespectExplicitMode() {
        #expect(NetworkMode.standard.effective(automatic: true, expensive: true, lowPower: true) == .saving)
        #expect(NetworkMode.standard.effective(automatic: true, expensive: false, lowPower: true) == .battery)
        #expect(NetworkMode.standard.effective(automatic: false, expensive: true, lowPower: true) == .standard)
        #expect(NetworkMode.foreground.effective(automatic: true, expensive: true, lowPower: false) == .foreground)
    }

    @Test func nameSearchUsesPinyinAndExcludesRecoveryFiles() async throws {
        let index = SearchIndex()
        let folder = IndexHit(parts: ["附件"], directory: true, size: nil, modified: nil)
        let good = IndexHit(parts: ["附件", "课程报告.pdf"], directory: false, size: 400, modified: nil)
        let large = IndexHit(parts: ["视频.mov"], directory: false, size: 100_000_000, modified: nil)
        let unsafe = ["..", ".kcloud-upload-foo.part", "MochiMount-回收区-1", "/", "", "a/b"].map {
            IndexHit(parts: [$0, "课程报告.pdf"], directory: false, size: 200, modified: nil)
        }
        let all = [folder,good,large] + unsafe
        let matches = try await index.filtered(all, query: "附件 kcbg PDF", kind: 2, order: 0)
        let videos = try await index.filtered(all, query: "", kind: 3, order: 2)
        let folders = try await index.filtered(all, query: "", kind: 1, order: 0)
        #expect(matches == [good])
        #expect(videos == [large])
        #expect(folders == [folder])
    }

    @Test func portablePreferencesValidateScopeAndPaths() throws {
        let p = ConnectionProfile(endpoint: URL(string:"https://example.test/scope")!, username:"fixture",credentialID:"test")
        func pack(_ path: [String]) -> SettingsArchive {
            .init(format:1, owner:SettingsArchive.identity(p), favorites:[path], rules:nil, cacheHours:24, diskGiB:0,
                  interval:180, autoRecover:true, mountOnLaunch:false, quietLogin:true, mode:.standard, automatic:true,
                  hideNames:true, upload:5, download:0)
        }
        let x = pack(["课件"])
        try x.validate(p)
        let other = ConnectionProfile(endpoint: p.endpoint, username:"user2",credentialID:p.credentialID)
        #expect(throws: CloudFailure.self) { try x.validate(other) }
        #expect(throws: CloudFailure.self) { try pack([".."]).validate(p) }
        #expect(throws: CloudFailure.self) { try pack(["MochiMount-回收区-" + UUID().uuidString]).validate(p) }
        let body = String(decoding: try JSONEncoder().encode(x), as: UTF8.self)
        #expect(!body.contains("fixture") && !body.contains("example.test") && !body.contains("credentialID"))
    }

    @Test func scheduledDateSurvivesRestartAndSentIsNotConfirmed() throws {
        let object:[String:Any] = ["name":"case.txt","state":"queued","id":UUID().uuidString,"bytesDone":0,
            "account":"fixture","date":1234.0,"message":"","isFinder":false,"direction":"upload","notBefore":Date.distantFuture.timeIntervalSinceReferenceDate]
        var decoded = try JSONDecoder().decode(CloudTransferItem.self, from: JSONSerialization.data(withJSONObject: object))
        let roundtrip = try JSONDecoder().decode(CloudTransferItem.self, from: JSONEncoder().encode(decoded))
        #expect(roundtrip.notBefore == .distantFuture)
        decoded.state = .running; decoded.bytesDone = 100; decoded.totalBytes = 100
        #expect(decoded.awaitingReceipt)
        #expect(decoded.stage == "等待云端确认")
        decoded.message = "正在回读云端内容"
        #expect(decoded.stage == "回读校验中")
        decoded.state = .succeeded
        #expect(!decoded.awaitingReceipt)
    }
}
