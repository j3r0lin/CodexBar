import Foundation

/// Spend and token counts for one stretch of magpie's usage: today, or the whole window.
public struct MagpieUsageTotals: Sendable, Equatable {
    public let cost: Double
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheReadTokens: Int
    public let cacheWriteTokens: Int

    public static let zero = MagpieUsageTotals(
        cost: 0, inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: 0)

    public init(cost: Double, inputTokens: Int, outputTokens: Int, cacheReadTokens: Int, cacheWriteTokens: Int) {
        self.cost = cost
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
    }

    /// Every token the gateway moved. magpie's `input` excludes cached prompt tokens, so leaving the
    /// cache counts out would report a few percent of the real volume.
    public var tokenCount: Int {
        self.inputTokens + self.outputTokens + self.cacheReadTokens + self.cacheWriteTokens
    }

    /// The share of prompt tokens served from cache, or nil when no prompt tokens were sent.
    public var cacheHitRate: Double? {
        let prompt = self.inputTokens + self.cacheReadTokens + self.cacheWriteTokens
        guard prompt > 0 else { return nil }
        return Double(self.cacheReadTokens) / Double(prompt)
    }

    static func + (lhs: Self, rhs: Self) -> Self {
        Self(
            cost: lhs.cost + rhs.cost,
            inputTokens: lhs.inputTokens + rhs.inputTokens,
            outputTokens: lhs.outputTokens + rhs.outputTokens,
            cacheReadTokens: lhs.cacheReadTokens + rhs.cacheReadTokens,
            cacheWriteTokens: lhs.cacheWriteTokens + rhs.cacheWriteTokens)
    }

    static func += (lhs: inout Self, rhs: Self) {
        lhs = lhs + rhs
    }

    /// `self` without `part`, never below zero: a provider's share and the total are summed by
    /// magpie separately, so rounding must not push a count negative.
    func subtracting(_ part: Self) -> Self {
        Self(
            cost: max(0, self.cost - part.cost),
            inputTokens: max(0, self.inputTokens - part.inputTokens),
            outputTokens: max(0, self.outputTokens - part.outputTokens),
            cacheReadTokens: max(0, self.cacheReadTokens - part.cacheReadTokens),
            cacheWriteTokens: max(0, self.cacheWriteTokens - part.cacheWriteTokens))
    }
}

/// magpie's spend and token totals for today and the usage window, summed over every gateway read.
public struct MagpieUsageSummary: Sendable, Equatable {
    public let periodDays: Int
    /// The midnight `today` counts from, so a summary kept past it is not shown as the new day's.
    public let dayStart: Date
    public let today: MagpieUsageTotals
    public let total: MagpieUsageTotals

    public init(periodDays: Int, dayStart: Date, today: MagpieUsageTotals, total: MagpieUsageTotals) {
        self.periodDays = periodDays
        self.dayStart = dayStart
        self.today = today
        self.total = total
    }

    /// Today's totals as of `now`: nothing yet when the summary was read before `now`'s midnight.
    public func today(asOf now: Date, calendar: Calendar) -> MagpieUsageTotals {
        calendar.startOfDay(for: now) == self.dayStart ? self.today : .zero
    }
}

/// One magpie gateway whose usage the summary counts.
public struct MagpieUsageGateway: Sendable, Equatable {
    public let usageURL: URL
    public let apiKey: String?
    /// This gateway's providers that forward calls to another gateway in the same read: that
    /// gateway logs those calls too, so they are counted there and not here.
    public let forwardingProviders: Set<String>

    public init(usageURL: URL, apiKey: String? = nil, forwardingProviders: Set<String> = []) {
        self.usageURL = usageURL
        self.apiKey = apiKey
        self.forwardingProviders = forwardingProviders
    }
}

/// Reads the usage totals from the magpie endpoint that sits beside its quotas endpoint, and from
/// the gateways of other computers configured beside it.
///
/// This computer's gateway is read without credentials; another computer's needs a gateway key.
public enum MagpieUsageReader {
    public typealias Transport = MagpieQuotasReader.Transport

    static let periodDays = 30
    /// The usage body carries magpie's session list; it is as large as the history read's and gets
    /// the same cap, which the quotas endpoint's 1 MiB would reject today.
    static let maxResponseBytes = MagpieQuotasReader.maxHistoryResponseBytes

    /// The usage endpoint is the sibling of the configured quotas endpoint, so both come from one
    /// gateway address.
    public static func usageURL(fromQuotasURL configured: String?) -> URL? {
        guard let quotas = MagpieQuotasReader.quotasURL(from: configured),
              var components = URLComponents(url: quotas, resolvingAgainstBaseURL: false)
        else { return nil }
        var parts = components.path.split(separator: "/", omittingEmptySubsequences: true)
        if parts.last == "quotas" {
            parts.removeLast()
        }
        parts.append("usage")
        components.path = "/" + parts.joined(separator: "/")
        components.queryItems = nil
        return components.url
    }

    /// The gateways the card sums: this computer's, beside its quotas endpoint, then each remote.
    public static func gateways(
        quotasURL configured: String?,
        remotes: [MagpieRemoteGatewayConfig]) throws -> [MagpieUsageGateway]
    {
        guard let local = self.usageURL(fromQuotasURL: configured) else {
            throw MagpieQuotasReaderError.invalidURL
        }
        let forwarding = Set(remotes.compactMap { SettingsValue.cleaned($0.forwardingProvider) })
        var gateways = [MagpieUsageGateway(usageURL: local, forwardingProviders: forwarding)]
        for remote in remotes {
            // The same scheme and host rules as the quotas URL; only the path differs.
            guard let url = MagpieQuotasReader.quotasURL(from: remote.usageURL),
                  !remote.usageURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw MagpieQuotasReaderError.invalidURL }
            gateways.append(MagpieUsageGateway(usageURL: url, apiKey: SettingsValue.cleaned(remote.apiKey)))
        }
        return gateways
    }

    /// Reads today and the window from every gateway and sums them. Any gateway that fails fails the
    /// read: a sum missing one gateway would show as a sudden drop, not as an error.
    public static func readSummary(
        gateways: [MagpieUsageGateway],
        now: Date = Date(),
        calendar: Calendar = .current,
        transport: @escaping Transport = MagpieQuotasReader.urlSessionTransport) async throws -> MagpieUsageSummary
    {
        let periods = self.periods(now: now, calendar: calendar)
        let windows = try await withThrowingTaskGroup(
            of: (isToday: Bool, totals: MagpieUsageTotals).self)
        { group in
            for gateway in gateways {
                for (isToday, period) in [(true, periods.today), (false, periods.window)] {
                    group.addTask {
                        let window = try await self.readWindow(gateway, period: period, transport: transport)
                        return (isToday, window.counted(without: gateway.forwardingProviders))
                    }
                }
            }
            var today = MagpieUsageTotals.zero
            var total = MagpieUsageTotals.zero
            for try await result in group {
                if result.isToday {
                    today += result.totals
                } else {
                    total += result.totals
                }
            }
            return (today, total)
        }
        return MagpieUsageSummary(
            periodDays: self.periodDays,
            dayStart: calendar.startOfDay(for: now),
            today: windows.0,
            total: windows.1)
    }

    /// The `period` values for today and the window, as rolling windows ending now that begin at
    /// this Mac's midnight. magpie's own `today` and `30d` begin at the gateway's midnight, and a
    /// gateway in another zone would then count a different day.
    static func periods(now: Date, calendar: Calendar) -> (today: String, window: String) {
        let midnight = calendar.startOfDay(for: now)
        let windowStart = calendar.date(byAdding: .day, value: -(self.periodDays - 1), to: midnight) ?? midnight
        func last(since start: Date) -> String {
            // magpie reads a window of zero as no window at all and answers its 30-day default.
            "last:\(max(1, Int(now.timeIntervalSince(start).rounded(.up))))s"
        }
        return (last(since: midnight), last(since: windowStart))
    }

    private static func readWindow(
        _ gateway: MagpieUsageGateway,
        period: String,
        transport: Transport) async throws -> MagpieUsageWindow
    {
        guard var components = URLComponents(url: gateway.usageURL, resolvingAgainstBaseURL: false) else {
            throw MagpieQuotasReaderError.invalidURL
        }
        components.queryItems = [URLQueryItem(name: "period", value: period)]
        guard let url = components.url else { throw MagpieQuotasReaderError.invalidURL }
        let data = try await MagpieQuotasReader.get(
            url,
            limit: self.maxResponseBytes,
            transport: transport,
            apiKey: gateway.apiKey)
        return try self.window(from: data)
    }

    static func window(from data: Data) throws -> MagpieUsageWindow {
        let response: Response
        do {
            response = try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw MagpieQuotasReaderError.malformedUsageResponse
        }
        // A body with none of the usage fields is some other endpoint's answer (the quotas shape has
        // `data` and nothing else in common), not a usage window worth showing as zero.
        guard response.counts.cost != nil || response.calls != nil || response.series != nil else {
            throw MagpieQuotasReaderError.malformedUsageResponse
        }
        // Each provider's share is summed from its models: magpie's own `providers` list leaves out
        // a provider switched off since, whose calls in the window still count in the total. A
        // non-finite cost would poison every total, so such a model is dropped.
        var providers: [String: MagpieUsageTotals] = [:]
        for model in (response.models ?? []).compactMap(\.value) {
            guard let provider = model.provider, let totals = Self.totals(model.counts) else { continue }
            providers[provider, default: .zero] += totals
        }
        return MagpieUsageWindow(total: Self.totals(response.counts) ?? .zero, providers: providers)
    }

    /// magpie sends a cost as an integer when nothing was spent and a decimal otherwise; both decode
    /// as Double. Missing counts are zero.
    private static func totals(_ counts: Counts) -> MagpieUsageTotals? {
        let cost = counts.cost ?? 0
        guard cost.isFinite else { return nil }
        return MagpieUsageTotals(
            cost: cost,
            inputTokens: counts.input ?? 0,
            outputTokens: counts.output ?? 0,
            cacheReadTokens: counts.cacheRead ?? 0,
            cacheWriteTokens: counts.cacheWrite ?? 0)
    }

    // MARK: - Wire format

    /// The counts magpie writes for the whole window and for each provider's share of it.
    private struct Counts: Decodable {
        let cost: Double?
        let input: Int?
        let output: Int?
        let cacheRead: Int?
        let cacheWrite: Int?

        enum CodingKeys: String, CodingKey {
            case cost, input, output
            case cacheRead = "cache_read"
            case cacheWrite = "cache_write"
        }
    }

    private struct Response: Decodable {
        let calls: Int?
        /// Only checked for presence: a usage answer carries it, other endpoints' do not.
        let series: [Lenient<Ignored>]?
        let models: [Lenient<ModelGroup>]?
        let counts: Counts

        enum CodingKeys: String, CodingKey {
            case calls, series, models
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.calls = try container.decodeIfPresent(Int.self, forKey: .calls)
            self.series = try container.decodeIfPresent([Lenient<Ignored>].self, forKey: .series)
            self.models = try container.decodeIfPresent([Lenient<ModelGroup>].self, forKey: .models)
            self.counts = try Counts(from: decoder)
        }
    }

    private struct Ignored: Decodable {}

    private struct ModelGroup: Decodable {
        let provider: String?
        let counts: Counts

        enum CodingKeys: String, CodingKey {
            case provider
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.provider = try container.decodeIfPresent(String.self, forKey: .provider)
            self.counts = try Counts(from: decoder)
        }
    }
}

/// One gateway's answer for one period: its totals and each provider's share of them.
struct MagpieUsageWindow: Equatable {
    let total: MagpieUsageTotals
    let providers: [String: MagpieUsageTotals]

    func counted(without forwarding: Set<String>) -> MagpieUsageTotals {
        forwarding.reduce(self.total) { total, id in
            self.providers[id].map(total.subtracting) ?? total
        }
    }
}
