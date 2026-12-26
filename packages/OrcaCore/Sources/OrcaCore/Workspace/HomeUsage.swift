import Foundation

/// The Usage tab's cards on one desktop (home/tabs/home-usage-cards.ts).
public struct HomeUsage: Sendable, Equatable {
  /// One login of Claude's or Codex's; a nil account is the system default.
  public struct Login: Sendable, Equatable {
    public var account: AgentAccount?
    public var active: Bool
    public var usage: ProviderUsage?
    public var fetching: Bool
    /// The system default draws bars only once its login has reported quota.
    public var metered: Bool
  }

  public struct Provider: Sendable, Equatable {
    /// `claude` or `codex`.
    public var id: String
    /// When the active login was last read, epoch milliseconds.
    public var updatedAt: Double?
    /// Active first.
    public var logins: [Login]
  }

  public var providers: [Provider]
  public var others: [ProviderUsage]

  public var isEmpty: Bool { providers.isEmpty && others.isEmpty }

  public init(_ snapshot: AccountsSnapshot) {
    providers = [("claude", snapshot.claude), ("codex", snapshot.codex)].compactMap { id, provider in
      guard !provider.accounts.isEmpty || provider.usage.map(Self.hasQuota) == true else { return nil }
      return Provider(
        id: id, updatedAt: provider.usage?.updatedAt.flatMap { $0 > 0 ? $0 : nil }, logins: Self.logins(id, provider))
    }
    others = snapshot.others
  }

  private static func hasQuota(_ usage: ProviderUsage) -> Bool { usage.hasUsageData || usage.status == "ok" }

  private static func logins(_ id: String, _ provider: ProviderAccounts) -> [Login] {
    let activeId = provider.selectedAccountId
    let system = provider.systemDefaultUsage(provider: id)
    let systemMetered = system.usage.map(hasQuota) ?? false
    var logins: [Login] = []
    if activeId == nil || systemMetered {
      logins.append(Login(active: activeId == nil, usage: system.usage, fetching: system.fetching, metered: systemMetered))
    }
    for account in provider.accounts {
      let (usage, fetching) = provider.usage(of: account)
      logins.append(Login(account: account, active: account.id == activeId, usage: usage, fetching: fetching, metered: true))
    }
    return logins.filter(\.active) + logins.filter { !$0.active }
  }
}

extension StatsSummary {
  /// The sum over every desktop that has answered; nil when none has (stats/home-stats-total.ts).
  public static func total(_ desktops: [StatsSummary]) -> StatsSummary? {
    guard var total = desktops.first else { return nil }
    for desktop in desktops.dropFirst() {
      total.agentsSpawned = add(total.agentsSpawned, desktop.agentsSpawned)
      total.prsCreated = add(total.prsCreated, desktop.prsCreated)
      total.agentTimeMs = add(total.agentTimeMs, desktop.agentTimeMs)
    }
    return total
  }

  private static func add<Value: AdditiveArithmetic>(_ first: Value?, _ second: Value?) -> Value? {
    guard let first, let second else { return first ?? second }
    return first + second
  }
}

extension HostAPI {
  /// Has the desktop read limits again for `providers`; the new numbers come over `accountUpdates`.
  public func refreshUsage(of providers: [String]) async throws {
    _ = try await connection.request(
      "accounts.list", ["refreshUsage": true, "displayedAccounts": .array(providers.map(JSONValue.string))])
  }

  /// The limits as the desktop has them; it reads again only those that have grown old. A plain `accounts` has it read
  /// every provider, and some take seconds.
  public func currentUsage(timeout: Duration? = nil) async throws -> AccountsSnapshot {
    try await accounts(["refreshUsage": false, "refreshStaleUsage": true], timeout: timeout)
  }

  /// Reads one provider's limits again and answers with them, without waiting for the other providers.
  public func refreshUsage(of provider: String, timeout: Duration? = nil) async throws -> AccountsSnapshot {
    do {
      return try await accounts(["refreshProvider": .string(provider)], timeout: timeout)
    } catch is RPCError {
      // One the desktop doesn't read by itself.
      return try await accounts(["refreshUsage": true], timeout: timeout)
    }
  }
}
