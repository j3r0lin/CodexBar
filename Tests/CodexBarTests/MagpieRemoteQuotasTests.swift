import Foundation
import Testing
@testable import CodexBarCore

struct MagpieRemoteQuotasTests {
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [URLRequest] = []

        func record(_ request: URLRequest) {
            self.lock.withLock { self.seen.append(request) }
        }

        func requests(toHost host: String) -> [URLRequest] {
            self.lock.withLock { self.seen.filter { $0.url?.host == host } }
        }
    }

    private static let remote = MagpieRemoteGatewayConfig(
        usageURL: "http://tars.local:3425/v1/magpie/usage",
        apiKey: "sk-remote-key")

    /// One magpie quota row: its 7-day Gemini window reads `used` percent at `readAt`.
    private static func row(
        user: String,
        used: Double,
        readAt: String,
        last: Bool = false,
        alias: String? = nil,
        error: String? = nil) -> String
    {
        let windows = error == nil
            ? #"[{"name":"7 days","used":\#(used),"resetsAt":"2026-12-21T06:31:30Z","pool":"Gemini"}]"#
            : "[]"
        let errorField = error.map { #","error":"\#($0)""# } ?? ""
        let aliasField = alias.map { #","alias":"\#($0)""# } ?? ""
        return #"{"provider":"agy-cli","user":"\#(user)","last":\#(last),"readAt":"\#(readAt)""#
            + #","windows":\#(windows)\#(errorField)\#(aliasField)}"#
    }

    private static func body(_ rows: [String]) -> Data {
        Data(#"{"data":[\#(rows.joined(separator: ","))]}"#.utf8)
    }

    /// A gateway per host; a host that is not listed answers 502.
    private static func transport(
        _ bodies: [String: Data],
        requests: Requests = Requests()) -> MagpieQuotasReader.Transport
    {
        { request in
            requests.record(request)
            let url = try #require(request.url)
            guard let host = url.host, let data = bodies[host] else {
                return (Data(), HTTPURLResponse(url: url, statusCode: 502, httpVersion: nil, headerFields: nil)!)
            }
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private static func read(
        local: [String],
        tars: [String]?,
        requests: Requests = Requests()) async throws -> [MagpieQuotaRow]
    {
        var bodies = ["127.0.0.1": self.body(local)]
        if let tars { bodies["tars.local"] = self.body(tars) }
        return try await MagpieQuotasReader.readRows(
            quotasURL: nil,
            remotes: [self.remote],
            transport: self.transport(bodies, requests: requests))
    }

    private static func used(_ rows: [MagpieQuotaRow], _ user: String) -> Double? {
        rows.first { $0.email == user }?.windows.first?.usedPercent
    }

    @Test
    func `an account this computer stopped reading takes the newer reading from the remote`() async throws {
        let rows = try await Self.read(
            local: [
                Self.row(user: "a@example.com", used: 14.8, readAt: "2026-12-15T09:38:32+08:00", last: true),
                Self.row(user: "b@example.com", used: 0, readAt: "2026-12-14T10:14:21+08:00"),
            ],
            tars: [
                Self.row(user: "a@example.com", used: 14.8, readAt: "2026-12-14T01:25:01-08:00"),
                Self.row(user: "b@example.com", used: 15.7, readAt: "2026-12-14T17:50:10-08:00", last: true),
            ])

        #expect(Self.used(rows, "b@example.com") == 15.7)
        #expect(Self.used(rows, "a@example.com") == 14.8)
        #expect(rows.first { $0.email == "b@example.com" }?.readAt
            == ISO8601DateParser.parse("2026-12-14T17:50:10-08:00"))
    }

    @Test
    func `the active account and its alias stay this computer's`() async throws {
        let rows = try await Self.read(
            local: [
                Self.row(user: "a@example.com", used: 14.8, readAt: "2026-12-15T09:38:32+08:00", last: true),
                Self.row(user: "b@example.com", used: 0, readAt: "2026-12-14T10:14:21+08:00", alias: "mine"),
            ],
            tars: [
                Self.row(user: "b@example.com", used: 15.7, readAt: "2026-12-14T17:50:10-08:00", last: true),
            ])

        let merged = try #require(rows.first { $0.email == "b@example.com" })
        #expect(merged.isLast == false)
        #expect(merged.alias == "mine")
        #expect(rows.first { $0.email == "a@example.com" }?.isLast == true)
    }

    @Test
    func `an older remote reading does not replace this computer's`() async throws {
        let rows = try await Self.read(
            local: [Self.row(user: "a@example.com", used: 14.8, readAt: "2026-12-15T09:38:32+08:00")],
            tars: [Self.row(user: "a@example.com", used: 3, readAt: "2026-12-14T01:25:01-08:00")])

        #expect(Self.used(rows, "a@example.com") == 14.8)
    }

    @Test
    func `the same account matches by email in any letter case`() async throws {
        let rows = try await Self.read(
            local: [Self.row(user: "Mixed@Example.com", used: 0, readAt: "2026-12-14T10:14:21+08:00")],
            tars: [Self.row(user: "mixed@example.com", used: 15.7, readAt: "2026-12-14T17:50:10-08:00")])

        #expect(Self.used(rows, "Mixed@Example.com") == 15.7)
    }

    @Test
    func `a remote row that failed to read does not replace a reading`() async throws {
        let rows = try await Self.read(
            local: [Self.row(user: "b@example.com", used: 9, readAt: "2026-12-14T10:14:21+08:00")],
            tars: [Self.row(
                user: "b@example.com", used: 0, readAt: "2026-12-14T17:50:10-08:00", error: "not signed in")])

        #expect(Self.used(rows, "b@example.com") == 9)
        #expect(rows.first?.error == nil)
    }

    @Test
    func `an account only the remote lists is not added`() async throws {
        let rows = try await Self.read(
            local: [Self.row(user: "a@example.com", used: 14.8, readAt: "2026-12-15T09:38:32+08:00")],
            tars: [Self.row(user: "only-remote@example.com", used: 50, readAt: "2026-12-14T17:50:10-08:00")])

        #expect(rows.map(\.email) == ["a@example.com"])
    }

    @Test
    func `an unreachable remote leaves this computer's rows as they were`() async throws {
        let rows = try await Self.read(
            local: [Self.row(user: "a@example.com", used: 14.8, readAt: "2026-12-15T09:38:32+08:00")],
            tars: nil)

        #expect(Self.used(rows, "a@example.com") == 14.8)
    }

    @Test
    func `the remote is asked for its quotas with its gateway key and this computer without one`() async throws {
        let requests = Requests()
        _ = try await Self.read(
            local: [Self.row(user: "a@example.com", used: 14.8, readAt: "2026-12-15T09:38:32+08:00")],
            tars: [],
            requests: requests)

        let remoteRequest = try #require(requests.requests(toHost: "tars.local").first)
        #expect(remoteRequest.url?.path == "/v1/magpie/quotas")
        #expect(remoteRequest.value(forHTTPHeaderField: "Authorization") == "Bearer sk-remote-key")
        let localRequest = try #require(requests.requests(toHost: "127.0.0.1").first)
        #expect(localRequest.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test
    func `this computer's own read failing still fails the read`() async throws {
        await #expect(throws: MagpieQuotasReaderError.self) {
            _ = try await MagpieQuotasReader.readRows(
                quotasURL: nil,
                remotes: [Self.remote],
                transport: Self.transport(["tars.local": Self.body([])]))
        }
    }
}
