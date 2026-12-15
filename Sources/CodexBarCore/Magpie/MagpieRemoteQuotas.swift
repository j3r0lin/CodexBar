import Foundation

/// An agy login holds one Google account per computer, and a gateway only reads quotas for the account
/// its own computer is signed in to. Each computer's gateway therefore has a fresh reading for some
/// accounts and a frozen one for the rest, so an account's quota is the newest reading across gateways.
extension MagpieQuotasReader {
    /// Reads this computer's quota rows, then replaces each account's reading with a newer one a remote
    /// gateway holds. Only accounts this computer's gateway already lists are touched: a remote
    /// gateway adds no rows, and one that cannot be read leaves the local rows as they were.
    public static func readRows(
        quotasURL configured: String?,
        remotes: [MagpieRemoteGatewayConfig],
        transport: @escaping Transport = Self.urlSessionTransport) async throws -> [MagpieQuotaRow]
    {
        guard !remotes.isEmpty else { return try await self.readRows(quotasURL: configured, transport: transport) }
        // This computer's read is required and the remotes' is best effort: both run in one group so a
        // failed local read cancels the remote requests and a cancelled refresh cancels both.
        return try await withThrowingTaskGroup(of: Reading.self) { group in
            group.addTask {
                let rows = try await self.readRows(quotasURL: configured, transport: transport)
                return .local(rows)
            }
            group.addTask {
                let rows = await self.readRemoteRows(remotes, transport: transport)
                return .remote(rows)
            }
            var local: [MagpieQuotaRow] = []
            var remote: [MagpieQuotaRow] = []
            for try await reading in group {
                switch reading {
                case let .local(rows): local = rows
                case let .remote(rows): remote = rows
                }
            }
            return self.merged(local, with: remote)
        }
    }

    private enum Reading: Sendable {
        case local([MagpieQuotaRow])
        case remote([MagpieQuotaRow])
    }

    /// The quotas endpoint that sits beside a remote gateway's configured usage endpoint.
    static func quotasURL(fromUsageURL configured: String) -> URL? {
        guard !configured.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let usage = self.quotasURL(from: configured),
              var components = URLComponents(url: usage, resolvingAgainstBaseURL: false)
        else { return nil }
        var parts = components.path.split(separator: "/", omittingEmptySubsequences: true)
        if parts.last == "usage" {
            parts.removeLast()
        }
        parts.append("quotas")
        components.path = "/" + parts.joined(separator: "/")
        components.queryItems = nil
        return components.url
    }

    /// Every row the remotes returned; a remote that cannot be read contributes none.
    private static func readRemoteRows(
        _ remotes: [MagpieRemoteGatewayConfig],
        transport: @escaping Transport) async -> [MagpieQuotaRow]
    {
        await withTaskGroup(of: [MagpieQuotaRow].self) { group in
            for remote in remotes {
                group.addTask {
                    guard let url = self.quotasURL(fromUsageURL: remote.usageURL),
                          let data = try? await self.get(
                              url,
                              limit: self.maxResponseBytes,
                              transport: transport,
                              apiKey: SettingsValue.cleaned(remote.apiKey))
                    else { return [] }
                    return (try? self.rows(from: data)) ?? []
                }
            }
            var all: [MagpieQuotaRow] = []
            for await rows in group {
                all += rows
            }
            return all
        }
    }

    private static func merged(_ local: [MagpieQuotaRow], with remote: [MagpieQuotaRow]) -> [MagpieQuotaRow] {
        let candidates = remote.filter { $0.error == nil && !$0.windows.isEmpty && $0.readAt != nil }
        return local.map { row in
            guard !row.email.isEmpty else { return row }
            var newest = row
            for candidate in candidates where candidate.isSameAccount(as: row) {
                if let read = candidate.readAt, read > (newest.readAt ?? .distantPast) {
                    newest = row.replacingReading(with: candidate)
                }
            }
            return newest
        }
    }
}

extension MagpieQuotaRow {
    /// The same provider, email and organization, compared case-insensitively, as the account projection does.
    fileprivate func isSameAccount(as other: MagpieQuotaRow) -> Bool {
        self.provider == other.provider
            && self.email.lowercased() == other.email.lowercased()
            && self.organization.lowercased() == other.organization.lowercased()
    }

    /// This row with the quota reading of `other`. Which account is the active one and how it is
    /// named stay this computer's: those describe this gateway, not the account.
    fileprivate func replacingReading(with other: MagpieQuotaRow) -> MagpieQuotaRow {
        MagpieQuotaRow(
            provider: self.provider,
            email: self.email,
            organization: self.organization,
            alias: self.alias,
            isLast: self.isLast,
            readAt: other.readAt,
            windows: other.windows,
            error: other.error,
            resetCredits: other.resetCredits,
            name: self.name,
            plan: other.plan ?? self.plan)
    }
}
