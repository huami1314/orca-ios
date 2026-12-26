import Foundation

/// One rate-limit window (`session` is the 5-hour one, `weekly` the 7-day one).
public struct UsageWindow: Sendable, Equatable {
  public var usedPercent: Double
  public var windowMinutes: Int
  /// Epoch milliseconds.
  public var resetsAt: Double?
  public var resetDescription: String?

  init?(_ json: JSONValue?) {
    guard let json, let used = json["usedPercent"]?.doubleValue else { return nil }
    usedPercent = max(0, min(100, used))
    windowMinutes = json["windowMinutes"]?.intValue ?? 0
    resetsAt = json["resetsAt"]?.doubleValue
    resetDescription = json["resetDescription"]?.stringValue
  }
}

/// A named pool (one of Antigravity's models), possibly one of several windows on the same `group`.
public struct UsageBucket: Sendable, Equatable {
  public var name: String
  public var group: String?
  public var windowName: String?
  public var window: UsageWindow
}

/// Money paid ahead, for a provider billed that way (DeepSeek).
public struct PrepaidBalance: Sendable, Equatable {
  public struct Entry: Sendable, Equatable {
    public var currency: String
    public var total: Double
    public var granted: Double
    public var toppedUp: Double
  }

  /// Whether what is left still pays for calls.
  public var available: Bool
  public var entries: [Entry]

  init?(_ json: JSONValue?) {
    guard let json, let available = json["available"]?.boolValue else { return nil }
    self.available = available
    entries = (json["entries"]?.arrayValue ?? []).compactMap { entry in
      guard let currency = entry["currencyCode"]?.stringValue, let total = entry["total"]?.doubleValue else { return nil }
      return Entry(
        currency: currency, total: total, granted: entry["granted"]?.doubleValue ?? 0, toppedUp: entry["toppedUp"]?.doubleValue ?? 0)
    }
  }
}

/// The login a reading is about: a saved account or (nil) the runtime's own login.
public struct UsageSlot: Sendable, Equatable {
  public var accountId: String?
  public var runtime: String
  public var wslDistro: String?

  init(accountId: String?, runtime: String, wslDistro: String?) {
    self.accountId = accountId
    self.runtime = runtime
    self.wslDistro = wslDistro
  }

  init?(_ json: JSONValue?) {
    guard let json, let runtime = json["runtime"]?.stringValue else { return nil }
    self.init(accountId: json["accountId"]?.stringValue, runtime: runtime, wslDistro: json["wslDistro"]?.stringValue)
  }

  /// nil for a WSL slot with no distro: it is never whichever distro is the default.
  var key: String? {
    if runtime == "host" { return "host\n\(accountId ?? "")" }
    guard let wslDistro, !wslDistro.isEmpty else { return nil }
    return "wsl\n\(wslDistro.lowercased())\n\(accountId ?? "")"
  }
}

/// How the desktop came by a reading, or why it couldn't.
public struct UsageMetadata: Sendable, Equatable {
  public var readingAccount: UsageSlot?
  public var attemptedAccount: UsageSlot?
  public var authFailureAccount: UsageSlot?
  /// The reading says whose it is, even if it names no one.
  var stamped = false
  public var failureKind: String?
  public var credentialSource: String?
  public var refreshNeedsGhSetup = false
  public var unverifiableOwner = false
  public var unsupportedUsage = false
  /// The chat pays by use, so there is no quota to show.
  public var isPayPerUse = false
  /// `system` when an older Claude host read the machine's own login.
  var authProvenance: String?
  /// Antigravity: the saved account the reading is of; `.some(nil)` for one that isn't saved.
  var account: String??
  /// Set when the server that owns the usage isn't set up for it: its name, and whether it is Claude's.
  public var ownerLabel: String?
  public var ownerIsClaudeUnknown = false

  init(_ json: JSONValue?) {
    guard let json else { return }
    readingAccount = UsageSlot(json["readingAccount"])
    attemptedAccount = UsageSlot(json["attemptedAccount"])
    authFailureAccount = UsageSlot(json["authFailureAccount"])
    let fields = json.objectValue ?? [:]
    stamped = ["readingAccount", "attemptedAccount", "authFailureAccount"].contains { fields[$0] != nil }
    failureKind = json["failureKind"]?.stringValue
    credentialSource = json["credentialSource"]?.stringValue
    refreshNeedsGhSetup = json["refreshNeedsGhSetup"]?.boolValue ?? false
    unverifiableOwner = json["unverifiableOwner"]?.boolValue ?? false
    unsupportedUsage = json["unsupportedUsage"]?.boolValue ?? false
    isPayPerUse = json["chatBilledMethod"]?.stringValue?.isEmpty == false
    authProvenance = json["authProvenance"]?.stringValue
    if let account = fields["account"], account.objectValue != nil { self.account = .some(account["id"]?.stringValue) }
    if let owner = json["ownerNotSetUp"], owner.objectValue != nil {
      ownerLabel = owner["ownerLabel"]?.stringValue ?? ""
      ownerIsClaudeUnknown = owner["kind"]?.stringValue == "claude-unknown"
    }
  }
}

/// Codex's earned rate-limit resets, still to be spent.
public struct ResetCredits: Sendable, Equatable {
  public var count: Int
  /// Epoch milliseconds.
  public var nextExpiresAt: Double?
}

/// A provider's limits as the desktop last polled them.
public struct ProviderUsage: Sendable, Equatable {
  public var provider: String
  public var session: UsageWindow?
  public var weekly: UsageWindow?
  /// Claude's separate 7-day window for Fable.
  public var fableWeekly: UsageWindow?
  public var monthly: UsageWindow?
  /// Named pools, in the host's order.
  public var buckets: [UsageBucket]
  public var prepaidBalance: PrepaidBalance?
  public var resetCredits: ResetCredits?
  /// Paid usage past the limits is on, so a spent window doesn't stop the account.
  public var hasOverage = false
  /// The offer to spend a reset, exactly as the desktop spells the one it would honour.
  var offerRevision: String?
  /// Epoch milliseconds.
  public var updatedAt: Double?
  /// `idle`, `fetching`, `ok`, `error`, `unavailable`.
  public var status: String
  public var error: String?
  public var metadata: UsageMetadata

  /// Anything to draw (usage-provider-windows.ts hasWindowsOrPrepaidBalance).
  public var hasUsageData: Bool {
    session != nil || weekly != nil || fableWeekly != nil || monthly != nil || !buckets.isEmpty || prepaidBalance != nil
  }

  private var accountWide: [UsageWindow] { [session, weekly, monthly].compactMap { $0 } }

  /// How full the account's fullest window is; nil when it reports none. One model's own window doesn't count.
  public var fullestPercent: Double? { accountWide.map(\.usedPercent).max() }

  /// When the spent windows have all reset; nil when nothing stops the account, or its reset is unknown.
  public var outUntil: Double? {
    let spent = accountWide.filter { $0.usedPercent >= 100 }
    guard !hasOverage, !spent.isEmpty, spent.allSatisfy({ $0.resetsAt != nil }) else { return nil }
    return spent.compactMap(\.resetsAt).max()
  }

  init?(_ json: JSONValue?) {
    guard let json, let provider = json["provider"]?.stringValue else { return nil }
    self.provider = provider
    session = UsageWindow(json["session"])
    weekly = UsageWindow(json["weekly"])
    fableWeekly = UsageWindow(json["fableWeekly"])
    monthly = UsageWindow(json["monthly"])
    buckets = (json["buckets"]?.arrayValue ?? []).compactMap { bucket in
      guard let name = bucket["name"]?.stringValue, !name.isEmpty, let window = UsageWindow(bucket) else { return nil }
      return UsageBucket(
        name: name, group: bucket["group"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
        windowName: bucket["windowName"]?.stringValue, window: window)
    }
    prepaidBalance = PrepaidBalance(json["prepaidBalance"])
    if let credits = json["rateLimitResetCredits"], let count = credits["availableCount"]?.intValue, count > 0 {
      resetCredits = ResetCredits(count: count, nextExpiresAt: credits["nextExpiresAt"]?.doubleValue)
      offerRevision = Self.offerRevision(json)
    }
    hasOverage = json["extraUsage"]?["enabled"]?.boolValue ?? false
    updatedAt = json["updatedAt"]?.doubleValue
    status = json["status"]?.stringValue ?? "idle"
    error = json["error"]?.stringValue
    metadata = UsageMetadata(json["usageMetadata"])
  }

  /// codex-reset-credit-scope.ts buildOfferRevision, over the numbers as they came.
  private static func offerRevision(_ json: JSONValue) -> String {
    let credits = json["rateLimitResetCredits"]
    func window(_ key: String) -> JSONValue {
      guard let window = json[key], window.objectValue != nil else { return .null }
      return .array([window["usedPercent"] ?? .null, window["windowMinutes"] ?? .null, window["resetsAt"] ?? .null])
    }
    let rows = (credits?["credits"]?.arrayValue ?? []).map {
      JSONValue.array([$0["status"] ?? .null, $0["expiresAt"] ?? .null, $0["grantedAt"] ?? .null])
    }.sorted { CanonicalJSON.string($0).utf16.lexicographicallyPrecedes(CanonicalJSON.string($1).utf16) }
    let revision = JSONValue.array([
      credits?["availableCount"] ?? .number(0), credits?["totalEarnedCount"] ?? .null, credits?["nextExpiresAt"] ?? .null,
      .array(rows), window("session"), window("weekly"), json["updatedAt"] ?? .null,
    ])
    return "v1:" + CanonicalJSON.string(revision)
  }

  /// The login this reading is of, with the numbers that are its own. Windows kept through a failed attempt
  /// may be another account's; the failure itself is the tried account's.
  fileprivate var attributed: (slot: UsageSlot, usage: ProviderUsage)? {
    if let slot = metadata.readingAccount { return (slot, self) }
    guard status != "ok", let slot = metadata.attemptedAccount ?? metadata.authFailureAccount else { return nil }
    var usage = self
    usage.session = nil
    usage.weekly = nil
    usage.fableWeekly = nil
    usage.monthly = nil
    usage.buckets = []
    usage.resetCredits = nil
    usage.offerRevision = nil
    return (slot, usage)
  }
}

/// A managed agent account the desktop can switch to.
public struct AgentAccount: Sendable, Equatable, Identifiable {
  public var id: String
  public var email: String
  public var displayName: String?
  /// Codex: the ChatGPT workspace it signs in to.
  public var workspaceLabel: String?
  /// Claude: its saved login no longer works.
  public var needsSignIn: Bool
  /// Where it signs in: the host, or a WSL distro on it.
  public var runtime: String
  public var wslDistro: String?
  /// Epoch milliseconds; changes with the account's login.
  public var updatedAt: Double?

  init?(_ json: JSONValue) {
    guard let id = json["id"]?.stringValue, let email = json["email"]?.stringValue else { return nil }
    self.id = id
    self.email = email
    displayName = json["displayName"]?.stringValue
    workspaceLabel = json["workspaceLabel"]?.stringValue
    needsSignIn = json["needsSignIn"]?.boolValue ?? false
    runtime = json["managedHomeRuntime"]?.stringValue ?? json["managedAuthRuntime"]?.stringValue ?? "host"
    wslDistro = json["wslDistro"]?.stringValue
    updatedAt = json["updatedAt"]?.doubleValue
  }

  /// The row's name: the user's own for it, else the sign-in email (getManagedAccountPrimaryLabel).
  public var primaryLabel: String {
    let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return name.isEmpty ? email : name
  }
}

/// An account that isn't selected, with the limits the desktop last read for it.
public struct InactiveAccountUsage: Sendable, Equatable {
  public var accountId: String
  public var usage: ProviderUsage?
  public var isFetching: Bool
}

/// The runtime a provider's selection and limits are for: the host, or a WSL distro on it.
public struct RateLimitTarget: Sendable, Equatable {
  /// `host` or `wsl`.
  public var runtime: String
  public var wslDistro: String?

  init(_ json: JSONValue?) {
    runtime = json?["runtime"]?.stringValue ?? "host"
    wslDistro = json?["wslDistro"]?.stringValue
  }

  var json: JSONValue { ["runtime": .string(runtime), "wslDistro": wslDistro.map(JSONValue.string) ?? .null] }
}

/// One provider's accounts: the managed ones, which is active (nil is the system default), and the limits.
public struct ProviderAccounts: Sendable, Equatable {
  public var accounts: [AgentAccount]
  public var activeAccountId: String?
  public var usage: ProviderUsage?
  /// Unselected accounts' limits, by account id (and Claude's system default under its own key).
  public var inactive: [InactiveAccountUsage] = []
  public var target = RateLimitTarget(nil)
  /// Codex's selection per runtime (`{ host, wsl: { distro: id } }`), from a host that keeps one per runtime.
  public var activeByRuntime: JSONValue?

  /// The selected account for the runtime the limits are read for; nil is the system default.
  public var selectedAccountId: String? {
    guard let activeByRuntime else { return activeAccountId }
    // codex-reset-credit-scope.ts getActiveCodexAccountIdForRateLimitTarget.
    if target.runtime == "host" { return target.wslDistro == nil ? activeByRuntime["host"]?.stringValue : nil }
    guard let distro = target.wslDistro?.trimmingCharacters(in: .whitespaces), !distro.isEmpty else { return nil }
    return activeByRuntime["wsl"]?[distro]?.stringValue
  }

  func inactiveUsage(_ accountId: String) -> InactiveAccountUsage? {
    inactive.first { $0.accountId == accountId }
  }

  /// Each account's limits come from the readings that name it, never from which account is selected: the
  /// selection can change while a read is in flight (account-usage-observations.ts).
  public func usage(of account: AgentAccount) -> (usage: ProviderUsage?, fetching: Bool) {
    let slot = UsageSlot(accountId: account.id, runtime: account.runtime, wslDistro: account.wslDistro)
    let fetching = account.id == selectedAccountId ? usage?.status == "fetching" : inactiveUsage(account.id)?.isFetching == true
    if let observed = observed(slot) { return (observed, fetching) }
    // Hosts that predate the stamp say whose reading it is only by where they put it.
    let unstamped = account.id == selectedAccountId ? usage : inactiveUsage(account.id)?.usage
    return (unstamped?.metadata.stamped == false ? unstamped : nil, fetching)
  }

  /// The runtime's own login's limits.
  public func systemDefaultUsage(provider: String) -> (usage: ProviderUsage?, fetching: Bool) {
    let selected = selectedAccountId == nil
    let named = usage?.metadata.readingAccount ?? usage?.metadata.attemptedAccount
    let observed = observed(
      UsageSlot(accountId: nil, runtime: target.runtime, wslDistro: target.runtime == "wsl" ? target.wslDistro ?? named?.wslDistro : nil))
    let live = usage?.metadata.stamped == false ? usage : nil
    if selected { return (observed ?? live, usage?.status == "fetching") }
    // Only the host's own login has a kept reading, under a reserved id.
    let kept = target.runtime == "wsl" ? nil : inactiveUsage("\(provider)-system-default")
    let own = provider == "claude" && target.runtime == "host" && live?.metadata.authProvenance == "system" ? live : nil
    let legacy = [own, kept?.usage?.metadata.stamped == false ? kept?.usage : nil].compactMap { $0 }
      .max { ($0.updatedAt ?? 0) < ($1.updatedAt ?? 0) }
    return (observed ?? legacy, kept?.isFetching == true)
  }

  private func observed(_ slot: UsageSlot) -> ProviderUsage? {
    guard let key = slot.key else { return nil }
    var readings = [usage?.attributed].compactMap { $0 }
    for entry in inactive {
      // A kept reading must name the account it is kept under.
      let id = entry.accountId.hasSuffix("-system-default") ? nil : entry.accountId
      if let reading = entry.usage?.attributed, reading.slot.accountId == id { readings.append(reading) }
    }
    return readings.filter { $0.slot.key == key }.max { ($0.usage.updatedAt ?? 0) < ($1.usage.updatedAt ?? 0) }?.usage
  }

  /// Whether a saved account has to sign in again before it can be used.
  public func isSignedOut(_ account: AgentAccount) -> Bool {
    if account.needsSignIn { return true }
    // Codex says so in a failed read; only the login that read tried is signed out.
    guard let usage, usage.provider == "codex", usage.status == "error", CodexAuthError.matches(usage.error),
      let tried = usage.metadata.attemptedAccount ?? usage.metadata.authFailureAccount, tried.accountId == account.id
    else { return false }
    let distro = target.wslDistro ?? tried.wslDistro
    guard target.runtime == account.runtime, tried.runtime == target.runtime else { return false }
    return target.runtime == "host"
      || distro?.lowercased() == tried.wslDistro?.lowercased()
        && (account.wslDistro == nil || account.wslDistro?.lowercased() == distro?.lowercased())
  }

  /// The user's own order from the desktop, then any account it doesn't name.
  mutating func arrange(_ ids: [String]) {
    guard !ids.isEmpty else { return }
    var remaining = accounts
    var ordered: [AgentAccount] = []
    for id in ids {
      if let index = remaining.firstIndex(where: { $0.id == id }) { ordered.append(remaining.remove(at: index)) }
    }
    accounts = ordered + remaining
  }
}

extension ProviderUsage {
  /// Only signing in to the same Codex account again fixes this read.
  public var needsCodexSignIn: Bool {
    guard provider == "codex", let error, !metadata.unverifiableOwner else { return false }
    if let kind = metadata.failureKind { return kind == "stale-token" }
    let rejected = [#"\btoken_(?:revoked|expired|invalidated)\b"#, "invalidated oauth token", #"backend-api/wham/usage failed: 401\b"#]
    return CodexAuthError.matches(error)
      || rejected.contains { error.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
  }

  /// The error is about a sign-in, whose details (routes, token names) help no one here.
  public var isAuthenticationError: Bool {
    guard let error else { return false }
    let secret = "(?:(?:oauth )?(?:access token|refresh token|token|credentials?|auth(?:entication)? session|auth cookie))"
    let patterns = [
      #"\binvalid (?:authentication )?credentials?\b"#, #"\b(?:no|missing|invalid|expired|stale|unavailable) "# + secret + #"\b"#,
      #"\b"# + secret
        + #" (?:is |are |was |were |could not be |cannot be |can't be )?(?:missing|unavailable|invalid|expired|stale|used|refreshed|loaded|found)\b"#,
      #"\bcredentials?[ -]file (?:is |was )?(?:missing|unavailable|invalid|expired|stale)\b"#,
      #"\b"# + secret + #" not (?:found|available)\b"#, #"\b(?:token data|tokens?) (?:is |are )?not available\b"#,
      #"\bauth (?:is missing|tokens are missing|does not expose)\b"#, #"\bunauthori[sz]ed\b"#, #"\bunauthenticated\b"#,
      #"\bauthentication required\b"#, #"\bplease reauthenticate\b"#, #"\bsign in\b"#, #"\blogged in to another account\b"#,
      #"\bnot logged in\b"#, #"\blog[ -]?in\b"#, #"\blog(?:ged)? out\b"#,
    ]
    return patterns.contains { error.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
  }
}

/// What Codex says when a login needs signing in again (codex-auth-errors.ts).
enum CodexAuthError {
  static func matches(_ error: String?) -> Bool {
    guard let error else { return false }
    let patterns = [
      "access token could not be refreshed", "authentication session could not be refreshed",
      "refresh token (?:has expired|was already used|was revoked)", "you have since logged out or signed in to another account",
      "please (?:log out and )?sign in again", "please reauthenticate", "not logged in", "sign in with chatgpt",
      "token data is not available", "auth (?:is missing|tokens are missing|does not expose)", "chatgpt authentication required",
    ]
    return patterns.contains { error.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
  }
}

/// A profile of an agent that keeps several on the desktop (OpenCode, Devin).
public struct AgentProfile: Sendable, Equatable, Identifiable {
  public var id: String
  public var label: String
  public var integrations: [String]
}

public struct AgentProfiles: Sendable, Equatable {
  public var profiles: [AgentProfile]
  public var activeId: String?

  init?(_ json: JSONValue?) {
    guard let json, let accounts = json["accounts"]?.arrayValue else { return nil }
    profiles = accounts.compactMap { account in
      guard let id = account["id"]?.stringValue, let label = account["label"]?.stringValue else { return nil }
      return AgentProfile(
        id: id, label: label,
        integrations: (account["integrations"]?.arrayValue ?? []).compactMap(\.stringValue)
          .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
    }
    activeId = json["activeAccountId"]?.stringValue
  }
}

/// `accounts.list`: Claude's and Codex's accounts and limits, and other agents' limits.
public struct AccountsSnapshot: Sendable, Equatable {
  public var claude: ProviderAccounts
  public var codex: ProviderAccounts
  /// Every other provider with limits to show, by provider id (getOtherUsageProviders).
  public var others: [ProviderUsage]
  public var opencode: AgentProfiles?
  public var devin: AgentProfiles?
  /// The live Antigravity reading and what the desktop streams about its saved accounts, for the host's own agy.
  var antigravity: ProviderUsage?
  var antigravityAccounts: [StreamedAntigravityAccount]

  struct StreamedAntigravityAccount: Sendable, Equatable {
    var id: String
    var displayName: String?
    var active: Bool
    var selected: Bool
    var usage: ProviderUsage?
  }

  /// The desktop lists providers in this order; ones it learned later follow by name.
  private static let order = [
    "gemini", "opencode-go", "kimi", "antigravity", "minimax", "grok", "zcode", "cursor", "copilot", "muse", "deepseek", "mistral-vibe",
  ]

  public init(_ json: JSONValue) {
    let limits = json["rateLimits"]
    func provider(_ key: String, inactive: String, target: String) -> ProviderAccounts {
      ProviderAccounts(
        accounts: (json[key]?["accounts"]?.arrayValue ?? []).compactMap(AgentAccount.init),
        activeAccountId: json[key]?["activeAccountId"]?.stringValue,
        usage: ProviderUsage(limits?[key]),
        inactive: (limits?[inactive]?.arrayValue ?? []).compactMap { entry in
          guard let id = entry["accountId"]?.stringValue else { return nil }
          return InactiveAccountUsage(
            accountId: id, usage: ProviderUsage(entry["rateLimits"]), isFetching: entry["isFetching"]?.boolValue ?? false)
        },
        target: RateLimitTarget(limits?[target]),
        activeByRuntime: json[key]?["activeAccountIdsByRuntime"])
    }
    claude = provider("claude", inactive: "inactiveClaudeAccounts", target: "claudeTarget")
    codex = provider("codex", inactive: "inactiveCodexAccounts", target: "codexTarget")
    opencode = AgentProfiles(json["opencode"])
    devin = AgentProfiles(json["devin"])
    if RateLimitTarget(limits?["antigravityTarget"]).runtime == "host" {
      antigravity = ProviderUsage(limits?["antigravity"])
      antigravityAccounts = (limits?["antigravityAccounts"]?.arrayValue ?? []).compactMap { account in
        guard let id = account["accountId"]?.stringValue else { return nil }
        return StreamedAntigravityAccount(
          id: id, displayName: account["displayName"]?.stringValue, active: account["active"]?.boolValue ?? false,
          selected: account["selected"]?.boolValue ?? false, usage: ProviderUsage(account["rateLimits"]))
      }
    } else {
      antigravityAccounts = []
    }
    let own: Set = ["claude", "codex", "claudeTarget", "codexTarget", "inactiveClaudeAccounts", "inactiveCodexAccounts"]
    var seen: Set = ["claude", "codex"]
    // Hidden or signed-out providers come back idle or unavailable with no windows; one that says it can't
    // report usage at all says so.
    others = (limits?.objectValue ?? [:]).filter { !own.contains($0.key) }.compactMap { ProviderUsage($0.value) }
      .filter { usage in
        usage.hasUsageData || usage.status == "error"
          || usage.status == "unavailable" && usage.error?.isEmpty == false && usage.metadata.unsupportedUsage
      }
      .sorted { first, second in
        let ranks = [first, second].map { Self.order.firstIndex(of: $0.provider) ?? Self.order.count }
        return ranks[0] == ranks[1] ? first.provider < second.provider : ranks[0] < ranks[1]
      }
      .filter { seen.insert($0.provider).inserted }
  }

  /// Puts saved accounts in the order the user gave them on the desktop.
  public func arranged(_ order: AccountOrder) -> AccountsSnapshot {
    var copy = self
    copy.claude.arrange(order.claude)
    copy.codex.arrange(order.codex)
    return copy
  }

  /// Every number is of the moment it was read: a snapshot kept through a disconnect keeps only the accounts.
  public var withoutUsage: AccountsSnapshot {
    var copy = self
    for path in [\AccountsSnapshot.claude, \AccountsSnapshot.codex] {
      copy[keyPath: path].usage = nil
      copy[keyPath: path].inactive = []
    }
    copy.others = []
    copy.antigravity = nil
    copy.antigravityAccounts = []
    return copy
  }
}

/// The order the user keeps saved accounts in on the desktop (`settings.providerAccountOrder`).
public struct AccountOrder: Sendable, Equatable {
  public var claude: [String] = []
  public var codex: [String] = []

  public init() {}

  init(settings: JSONValue?) {
    // A host with the retired experiment switched off keeps an order it doesn't use.
    guard settings?["automaticAccountSwitching"]?.boolValue != nil || settings?["experimentalAccountSwitching"]?.boolValue != false
    else { return }
    func ids(_ key: String) -> [String] {
      (settings?["providerAccountOrder"]?[key]?.arrayValue ?? []).compactMap(\.stringValue)
    }
    claude = ids("claude")
    codex = ids("codex")
  }
}

/// `accounts.subscribe`: whole snapshots, then only the readings that changed.
public struct AccountsStream: Sendable {
  private var raw: JSONValue?
  private var rosterRevision: Double?

  public init() {}

  public enum Update: Sendable, Equatable {
    case snapshot(AccountsSnapshot)
    /// The host sent something this app can't place: what it showed no longer holds.
    case invalid
    case failed
  }

  mutating func read(_ payload: JSONValue) -> Update? {
    switch payload["type"]?.stringValue {
    case "ready", "snapshot":
      guard let snapshot = payload["snapshot"], snapshot["claude"]?.objectValue != nil, snapshot["codex"]?.objectValue != nil else {
        raw = nil
        return .invalid
      }
      raw = snapshot
      rosterRevision = payload["rosterRevision"]?.doubleValue
      return .snapshot(AccountsSnapshot(snapshot))
    case "usageDelta":
      guard let raw, let revision = payload["rosterRevision"]?.doubleValue, revision == rosterRevision,
        let updates = payload["updates"]?.arrayValue, let next = Self.apply(updates, to: raw)
      else {
        self.raw = nil
        return .invalid
      }
      self.raw = next
      return .snapshot(AccountsSnapshot(next))
    case "error":
      raw = nil
      return .failed
    default:
      return nil
    }
  }

  private static func apply(_ updates: [JSONValue], to snapshot: JSONValue) -> JSONValue? {
    guard var fields = snapshot.objectValue, var limits = fields["rateLimits"]?.objectValue else { return nil }
    for update in updates {
      guard let provider = update["provider"]?.stringValue, provider == "claude" || provider == "codex",
        let reading = update["rateLimits"], reading["provider"]?.stringValue == provider,
        let updatedAt = reading["updatedAt"], updatedAt.doubleValue != nil, let isFetching = update["isFetching"],
        isFetching.boolValue != nil
      else { return nil }
      guard let id = update["accountId"]?.stringValue else {
        limits[provider] = reading
        continue
      }
      let key = provider == "claude" ? "inactiveClaudeAccounts" : "inactiveCodexAccounts"
      let row: JSONValue = ["accountId": .string(id), "rateLimits": reading, "updatedAt": updatedAt, "isFetching": isFetching]
      var rows = limits[key]?.arrayValue ?? []
      if let index = rows.firstIndex(where: { $0["accountId"]?.stringValue == id }) { rows[index] = row } else { rows.append(row) }
      limits[key] = .array(rows)
    }
    fields["rateLimits"] = .object(limits)
    return .object(fields)
  }
}

/// `stats.summary`: the desktop's running totals.
public struct StatsSummary: Sendable, Equatable {
  /// Each nil when the desktop did not say, which is not zero.
  public var agentsSpawned: Int?
  public var prsCreated: Int?
  public var agentTimeMs: Double?

  /// Nil when the reply has none of them: a desktop without stats.
  init?(_ json: JSONValue) {
    agentsSpawned = json["totalAgentsSpawned"]?.intValue
    prsCreated = json["totalPRsCreated"]?.intValue
    agentTimeMs = json["totalAgentTimeMs"]?.doubleValue
    if agentsSpawned == nil, prsCreated == nil, agentTimeMs == nil { return nil }
  }
}

extension HostAPI {
  public func accounts() async throws -> AccountsSnapshot { try await accounts([:]) }

  func accounts(_ params: JSONValue, timeout: Duration? = nil) async throws -> AccountsSnapshot {
    let result = try await connection.request("accounts.list", params, timeout: timeout)
    // Some hosts wrap the snapshot; older ones return it bare.
    let snapshot = result["snapshot"] ?? result
    answers?.save(snapshot, as: Self.accountsAnswer)
    return AccountsSnapshot(snapshot)
  }

  private static let accountsAnswer = "accounts"

  /// The accounts as last read, without the numbers: those belong to the moment they were read.
  public func savedAccounts() -> AccountsSnapshot? {
    answers?.saved(Self.accountsAnswer).map { AccountsSnapshot($0).withoutUsage }
  }

  /// Accounts and limits as they change, starting with where they stand. Resumes by itself over a reconnect.
  public func accountUpdates() async -> AsyncThrowingStream<AccountsStream.Update, Error> {
    let subscription = await connection.subscribe("accounts.subscribe", release: .readyId(method: "accounts.unsubscribe"))
    return AsyncThrowingStream { continuation in
      let task = Task {
        var reader = AccountsStream()
        do {
          for try await payload in subscription.events {
            guard let update = reader.read(payload) else { continue }
            if case .snapshot = update, payload["type"]?.stringValue != "usageDelta", let snapshot = payload["snapshot"] {
              answers?.save(snapshot, as: Self.accountsAnswer)
            }
            continuation.yield(update)
          }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  public func accountOrder() async throws -> AccountOrder {
    AccountOrder(settings: try await connection.request("settings.get")["settings"])
  }

  /// Switches an agent's profile; nil goes back to its own login.
  public func selectProfile(provider: String, profileId: String?) async throws {
    _ = try await connection.request(
      "accounts.selectData", ["provider": .string(provider), "accountId": profileId.map(JSONValue.string) ?? .null])
  }

  /// Switches the agent's account; nil goes back to the system default. A Codex selection for a WSL runtime names
  /// it through its own method, so an old host that would drop the target refuses instead.
  public func selectAccount(provider: String, accountId: String?, in accounts: ProviderAccounts) async throws {
    let id: JSONValue = accountId.map(JSONValue.string) ?? .null
    if provider == "claude" {
      _ = try await connection.request("accounts.selectClaude", ["accountId": id])
    } else if accounts.target.runtime == "wsl" {
      _ = try await connection.request("accounts.selectCodexForTarget", ["accountId": id, "target": accounts.target.json])
    } else {
      _ = try await connection.request("accounts.selectCodex", ["accountId": id])
    }
  }

  public func stats() async throws -> StatsSummary? {
    StatsSummary(try await connection.request("stats.summary", [:]))
  }
}
