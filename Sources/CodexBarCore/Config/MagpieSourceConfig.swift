import Foundation

/// Top-level magpie unified-source configuration. While enabled, every provider the gateway
/// reports is read from magpie only — CodexBar never touches that provider's local credentials,
/// Keychain items, browser cookies, CLIs, or local databases, and cost/credits/history surfaces
/// stay empty for it rather than showing stale or zero values.
public struct MagpieSourceConfig: Codable, Sendable, Equatable {
    public var enabled: Bool?
    public var quotasURL: String?
    /// Other computers' magpie gateways whose usage the Overview card adds to this one's.
    public var remoteGateways: [MagpieRemoteGatewayConfig]?

    public init(
        enabled: Bool? = nil,
        quotasURL: String? = nil,
        remoteGateways: [MagpieRemoteGatewayConfig]? = nil)
    {
        self.enabled = enabled
        self.quotasURL = quotasURL
        self.remoteGateways = remoteGateways
    }

    public var sanitizedQuotasURL: String? {
        SettingsValue.cleaned(self.quotasURL)
    }

    /// Legacy Claude-only keys migrated into this config. Migration runs only when the legacy
    /// switch was explicitly on; an explicit off stays off by simply not creating the config.
    static func migrating(from providers: [ProviderConfig]) -> MagpieSourceConfig? {
        // Provider-specific by design: only the former Claude source switch has legacy keys to migrate.
        guard let claude = providers.first(where: { $0.id.firstPartyProvider == .claude }),
              claude.claudeMagpieEnabled == true
        else { return nil }
        return MagpieSourceConfig(enabled: true, quotasURL: claude.sanitizedClaudeMagpieQuotasURL)
    }

    /// Removes the legacy Claude-scoped keys so saves write only the new top-level config.
    public static func stripLegacyKeys(from providers: inout [ProviderConfig]) {
        for index in providers.indices where providers[index].id.firstPartyProvider == .claude {
            providers[index].claudeMagpieEnabled = nil
            providers[index].claudeMagpieQuotasURL = nil
        }
    }
}

/// A magpie gateway on another computer, read for its usage totals only.
public struct MagpieRemoteGatewayConfig: Codable, Sendable, Equatable {
    /// The gateway's `GET /v1/magpie/usage` URL.
    public var usageURL: String
    /// A gateway key the remote magpie lets read its whole usage: a read-only or unrestricted key,
    /// as a key held to a budget, models or accounts is refused the summary.
    public var apiKey: String?
    /// The provider on this computer's magpie that forwards calls to that gateway. Both gateways
    /// log those calls, so this one's count of them is left out of the sum.
    public var forwardingProvider: String?

    public init(usageURL: String, apiKey: String? = nil, forwardingProvider: String? = nil) {
        self.usageURL = usageURL
        self.apiKey = apiKey
        self.forwardingProvider = forwardingProvider
    }
}
