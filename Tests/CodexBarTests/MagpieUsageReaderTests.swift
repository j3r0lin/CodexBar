import Foundation
import Testing
@testable import CodexBar
@testable import CodexBarCore

struct MagpieUsageReaderTests {
    /// The requests a fake gateway saw, so a test can check what was asked for and with which key.
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [URLRequest] = []

        func record(_ request: URLRequest) {
            self.lock.withLock { self.seen.append(request) }
        }

        var all: [URLRequest] {
            self.lock.withLock { self.seen }
        }
    }

    private static let local = URL(string: "http://127.0.0.1:3425/v1/magpie/usage")!
    private static let tars = URL(string: "http://tars.local:3425/v1/magpie/usage")!

    /// Shape of magpie `GET /v1/magpie/usage`: totals at the top, each model's share beside them,
    /// and a series; a quiet stretch's cost arrives as `0` and a busy one's as a decimal.
    private static func usageJSON(
        cost: String,
        input: Int,
        output: Int,
        cacheRead: Int,
        cacheWrite: Int,
        models: String = "[]") -> Data
    {
        Data("""
        {"period":"last:43320s","since":"2026-10-30T00:00:00+08:00","calls":125741,"errors":1688,
         "input":\(input),"output":\(output),"cache_read":\(cacheRead),"cache_write":\(cacheWrite),
         "cache_write_1h":250000000,"reasoning":20811284,"cost":\(cost),"unpriced":707,
         "bucket":"hour","series":[{"label":"00:00","time":"2026-10-30T00:00:00+08:00","calls":0,"cost":0}],
         "models":\(models)}
        """.utf8)
    }

    /// A body whose tokens are all cache reads, so a sum is easy to follow.
    private static func cacheReads(cost: String, _ tokens: Int, models: String = "[]") -> Data {
        self.usageJSON(cost: cost, input: 0, output: 0, cacheRead: tokens, cacheWrite: 0, models: models)
    }

    /// A gateway per host, answering each `period` with that window's body.
    private static func transport(
        _ bodies: [String: (today: Data, window: Data)],
        requests: Requests = Requests()) -> MagpieQuotasReader.Transport
    {
        { request in
            requests.record(request)
            let url = try #require(request.url)
            let period = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "period" }?.value
            guard let host = url.host, let gateway = bodies[host] else {
                return (Data(), HTTPURLResponse(url: url, statusCode: 502, httpVersion: nil, headerFields: nil)!)
            }
            // 12:02 after Shanghai midnight, the read time of every test here.
            let isToday = period == "last:43320s"
            return (
                isToday ? gateway.today : gateway.window,
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private static func calendar(_ identifier: String = "Asia/Shanghai") -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: identifier)!
        return calendar
    }

    private static let now = ISO8601DateFormatter().date(from: "2026-10-30T12:02:00+08:00")!

    private static let localToday = Self.usageJSON(
        cost: "85.1",
        input: 2_000_000,
        output: 700_000,
        cacheRead: 96_000_000,
        cacheWrite: 2_000_000)
    private static let localWindow = Self.usageJSON(
        cost: "5193.252665556741",
        input: 233_018_488,
        output: 77_983_676,
        cacheRead: 11_017_017_596,
        cacheWrite: 420_000_000)

    private static func read(
        _ gateways: [MagpieUsageGateway],
        bodies: [String: (today: Data, window: Data)],
        requests: Requests = Requests()) async throws -> MagpieUsageSummary
    {
        try await MagpieUsageReader.readSummary(
            gateways: gateways,
            now: self.now,
            calendar: self.calendar(),
            transport: self.transport(bodies, requests: requests))
    }

    @Test
    func `this computer's today and window fill the card`() async throws {
        let summary = try await Self.read(
            [MagpieUsageGateway(usageURL: Self.local)],
            bodies: ["127.0.0.1": (Self.localToday, Self.localWindow)])
        let model = OverviewUsageCardModel(summary: summary, now: Self.now, calendar: Self.calendar())

        #expect(model.titleText == "Usage & Spend")
        // Today's tokens count the cache: 2M + 0.7M + 96M read + 2M written.
        #expect(model.today == .init(
            labelText: "Today",
            spendText: "$85.10",
            tokenCountText: "101M",
            detailText: "tokens · 96% cached"))
        // Window tokens count the cache: 233M input + 78M output + 11.0B read + 420M written.
        #expect(model.period == .init(
            labelText: "30d",
            spendText: "$5,193.25",
            tokenCountText: "11.7B",
            detailText: "tokens · 94% cached"))
    }

    @Test
    func `a remote gateway's usage is added and the calls forwarded to it are counted once`() async throws {
        // This computer forwarded $1 and 10M cache reads to tars through its `tars` provider; tars
        // logged those calls too, in its own totals.
        // Its share is split over two of tars' models, which add up to it.
        let forwarded = #"[{"id":"tars/a","provider":"tars","cost":0.25,"cache_read":4000000},"#
            + #"{"id":"tars/b","provider":"tars","cost":0.75,"cache_read":6000000},"#
            + #"{"id":"kimi/k3","provider":"kimi","cost":20,"input":1,"output":1,"cache_read":1}]"#
        let summary = try await Self.read(
            [
                MagpieUsageGateway(usageURL: Self.local, forwardingProviders: ["tars"]),
                MagpieUsageGateway(usageURL: Self.tars, apiKey: "sk-read-only"),
            ],
            bodies: [
                "127.0.0.1": (
                    Self.cacheReads(cost: "11", 30_000_000, models: forwarded),
                    Self.cacheReads(cost: "101", 300_000_000, models: forwarded)),
                "tars.local": (
                    Self.cacheReads(cost: "4", 15_000_000),
                    Self.cacheReads(cost: "50", 100_000_000)),
            ])
        let model = OverviewUsageCardModel(summary: summary, now: Self.now, calendar: Self.calendar())

        // Today: this computer's $11 and 30M less the forwarded $1 and 10M, plus tars' $4 and 15M.
        #expect(model.today.spendText == "$14.00")
        #expect(model.today.tokenCountText == "35M")
        // Window: $101 - $1 + $50, and 300M - 10M + 100M.
        #expect(model.period.spendText == "$150.00")
        #expect(model.period.tokenCountText == "390M")
    }

    @Test
    func `only the remote gateway is sent a key`() async throws {
        let requests = Requests()
        _ = try await Self.read(
            [MagpieUsageGateway(usageURL: Self.local), MagpieUsageGateway(usageURL: Self.tars, apiKey: "sk-read-only")],
            bodies: [
                "127.0.0.1": (Self.localToday, Self.localWindow),
                "tars.local": (Self.localToday, Self.localWindow),
            ],
            requests: requests)

        let keys = Dictionary(grouping: requests.all) { $0.url?.host ?? "" }
            .mapValues { Set($0.map { $0.value(forHTTPHeaderField: "Authorization") }) }
        #expect(keys["127.0.0.1"] == [nil])
        #expect(keys["tars.local"] == ["Bearer sk-read-only"])
    }

    @Test
    func `every gateway is asked for the same instants, from this Mac's midnight`() async throws {
        // tars keeps Pacific time, where it is still Oct 29; its own `today` would be another day.
        let requests = Requests()
        _ = try await Self.read(
            [MagpieUsageGateway(usageURL: Self.local), MagpieUsageGateway(usageURL: Self.tars, apiKey: "k")],
            bodies: [
                "127.0.0.1": (Self.localToday, Self.localWindow),
                "tars.local": (Self.localToday, Self.localWindow),
            ],
            requests: requests)

        let periods = Dictionary(grouping: requests.all) { $0.url?.host ?? "" }.mapValues {
            Set($0.compactMap { request in
                request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first?.value }
            })
        }
        // 12:02 after Shanghai midnight is 43,320 s; the window adds 29 whole days before it.
        let expected: Set = ["last:43320s", "last:\(29 * 86400 + 43320)s"]
        #expect(periods["127.0.0.1"] == expected)
        #expect(periods["tars.local"] == expected)
    }

    @Test
    func `a summary kept past midnight shows nothing for the new day yet`() async throws {
        // A gateway that stays unreachable keeps the last summary on the card; past midnight its
        // today belongs to yesterday.
        let summary = try await Self.read(
            [MagpieUsageGateway(usageURL: Self.local)],
            bodies: ["127.0.0.1": (Self.localToday, Self.localWindow)])
        let nextMorning = try #require(ISO8601DateFormatter().date(from: "2026-10-31T00:05:00+08:00"))
        let model = OverviewUsageCardModel(summary: summary, now: nextMorning, calendar: Self.calendar())

        #expect(model.today.spendText == "$0.00")
        #expect(model.period.spendText == "$5,193.25")
    }

    @Test
    func `the first second after midnight still asks for a window, not magpie's default`() throws {
        let midnight = try #require(ISO8601DateFormatter().date(from: "2026-10-30T00:00:00+08:00"))

        #expect(MagpieUsageReader.periods(now: midnight, calendar: Self.calendar()).today == "last:1s")
    }

    @Test
    func `an unreachable remote gateway fails the read instead of shrinking the sum`() async {
        await #expect(throws: MagpieQuotasReaderError.self) {
            _ = try await Self.read(
                [MagpieUsageGateway(usageURL: Self.local), MagpieUsageGateway(usageURL: Self.tars, apiKey: "k")],
                bodies: ["127.0.0.1": (Self.localToday, Self.localWindow)])
        }
    }

    @Test
    func `a body that decodes but carries no usage fields is rejected`() async {
        // The quota shape decodes cleanly here; showing it as a zeroed usage window would hide the
        // wrong endpoint behind a plausible card.
        let quotas = Data("""
        {"data":[{"provider":"claude","windows":[{"name":"5 hours","used":1}]}]}
        """.utf8)
        var caught = false
        do {
            _ = try await Self.read(
                [MagpieUsageGateway(usageURL: Self.local)],
                bodies: ["127.0.0.1": (quotas, quotas)])
        } catch MagpieQuotasReaderError.malformedUsageResponse {
            caught = true
        } catch {}
        #expect(caught)
    }

    @Test
    func `the configured remotes follow this computer's gateway`() throws {
        let gateways = try MagpieUsageReader.gateways(
            quotasURL: nil,
            remotes: [MagpieRemoteGatewayConfig(
                usageURL: "http://tars.local:3425/v1/magpie/usage",
                apiKey: " sk-read-only ",
                forwardingProvider: "tars")])

        #expect(gateways == [
            MagpieUsageGateway(usageURL: Self.local, forwardingProviders: ["tars"]),
            MagpieUsageGateway(usageURL: Self.tars, apiKey: "sk-read-only"),
        ])
        #expect(throws: MagpieQuotasReaderError.self) {
            _ = try MagpieUsageReader.gateways(
                quotasURL: nil,
                remotes: [MagpieRemoteGatewayConfig(usageURL: "")])
        }
    }

    @Test
    func `the usage endpoint sits beside the configured quotas endpoint`() {
        #expect(
            MagpieUsageReader.usageURL(fromQuotasURL: nil)
                == URL(string: "http://127.0.0.1:3425/v1/magpie/usage"))
        #expect(
            MagpieUsageReader.usageURL(fromQuotasURL: "http://magpie.lan:9000/gw/magpie/quotas")
                == URL(string: "http://magpie.lan:9000/gw/magpie/usage"))
        #expect(MagpieUsageReader.usageURL(fromQuotasURL: "not a url") == nil)
    }
}
