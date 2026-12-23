import Foundation
import Observation

/// One paired desktop while the app is using it: its connection, status and workspace list.
/// Screens observe it; nothing here touches UIKit.
@MainActor
@Observable
public final class HostSession {
  public private(set) var host: PairedHost
  public let api: HostAPI

  public private(set) var connectionState: ConnectionState = .disconnected
  public private(set) var status: HostStatus?
  public private(set) var worktrees: [Worktree] = []
  /// A catalog read succeeded on the current connection. Disk and previous connection data don't qualify.
  public private(set) var hasLiveWorktrees = false
  public private(set) var repos: [Repo] = []
  /// The host's bots; empty on a host without them.
  public private(set) var bots = BotsListing()
  /// True until the first workspace list arrives.
  public private(set) var isLoading = true
  public private(set) var loadError: String?
  /// The newest steps of dialing this desktop, oldest first, for Network diagnostics: kept across launches.
  public private(set) var connectionLog: [ConnectionLogEntry] = []
  @ObservationIgnored private let logStore: PersistedConnectionLog?
  /// When the connection last came up, for the diagnostics report.
  public private(set) var lastConnectedAt: Date?

  @ObservationIgnored private var catalog = WorktreeCatalog()
  @ObservationIgnored private var tasks: [Task<Void, Never>] = []
  @ObservationIgnored private var statusTask: Task<Void, Never>?
  @ObservationIgnored private var eventsTask: Task<Void, Never>?
  @ObservationIgnored private var refreshTask: Task<Void, Never>?
  @ObservationIgnored private var refreshQueued = false

  /// How often the list is read again even when no event asked for it.
  static let pollInterval: Duration = .seconds(20)

  public private(set) var path: ConnectionPath?

  /// `onRelayUpdate` receives relay assignments and credentials to save with the host.
  public init(
    host: PairedHost, clientId: String, dialer: any WebSocketDialer = URLSessionWebSocketDialer(),
    logStore: PersistedConnectionLog? = .shared,
    onRelayUpdate: (@Sendable (RelayEndpoint, RelayCredentialBundle) -> Void)? = nil
  ) {
    self.host = host
    self.logStore = logStore
    connectionLog = PersistedConnectionLog.merge(stored: logStore?.load(hostId: host.id.uuidString) ?? [], live: [])
    var configuration = host.connectionConfiguration
    configuration.clientCapabilities = ClientCapability.all
    configuration.onRelayUpdate = onRelayUpdate
    api = HostAPI(connection: OrcaConnection(configuration: configuration, dialer: dialer), clientId: clientId)
    restoreFromCache()
  }

  // MARK: Cache

  /// The lists as last read, kept on disk: a desktop's workspaces and bots show at once, before it answers.
  @ObservationIgnored private lazy var cache = FrameCache(name: "host-" + host.id.uuidString, maxBytes: 8 * 1024 * 1024)

  private func restoreFromCache() {
    guard let saved = cache.load().last else { return }
    if let rows = saved["worktrees"]?.arrayValue, let restored = WorktreeCatalog.restored(rows: rows) {
      catalog = restored
      worktrees = restored.worktrees
      // A list is on screen; the desktop's answer refreshes it rather than replacing a spinner.
      isLoading = false
    }
    // Kept as read, so a save before the desktop answers again doesn't drop them.
    if let repos = saved["repos"] {
      savedRepos = repos
      self.repos = (repos["repos"]?.arrayValue ?? []).compactMap(Repo.init)
    }
    if let bots = saved["bots"] {
      savedBots = bots
      self.bots = BotsListing(bots)
    }
  }

  @ObservationIgnored private var savedRepos: JSONValue?
  @ObservationIgnored private var savedBots: JSONValue?

  private func saveToCache() {
    var saved: [String: JSONValue] = ["worktrees": .array(catalog.rawRows.filter { $0 != .null })]
    if let savedRepos { saved["repos"] = savedRepos }
    if let savedBots { saved["bots"] = savedBots }
    cache.record(.object(saved), isSnapshot: true)
  }

  public func start() {
    guard tasks.isEmpty else {
      return
    }
    let connection = api.connection
    tasks.append(Task { [weak self] in
      for await entry in await connection.logEvents() {
        guard let self else {
          return
        }
        self.connectionLog = PersistedConnectionLog.trimmed(self.connectionLog + [entry.redacted()])
        self.logStore?.save(hostId: self.host.id.uuidString, entries: self.connectionLog)
      }
    })
    tasks.append(Task { [weak self] in
      await connection.start()
      for await state in await connection.states() {
        guard let self else {
          return
        }
        let wasConnected = self.connectionState == .connected
        self.connectionState = state
        if state != .connected {
          self.hasLiveWorktrees = false
          self.statusTask?.cancel()
        }
        self.path = await connection.path
        if state == .connected, !wasConnected {
          self.lastConnectedAt = Date()
          self.connected()
        }
      }
    })
    tasks.append(Task { [weak self] in
      while (try? await Task.sleep(for: Self.pollInterval)) != nil {
        self?.scheduleRefresh()
      }
    })
  }

  public func stop() {
    for task in tasks {
      task.cancel()
    }
    tasks = []
    statusTask?.cancel()
    eventsTask?.cancel()
    refreshTask?.cancel()
    let connection = api.connection
    Task { await connection.close() }
  }

  /// A manual Reconnect can recheck relay credentials. Foreground refreshes just wake backoff.
  public func nudge(retryRelay: Bool = false) {
    let connection = api.connection
    Task { await connection.nudge(retryRelay: retryRelay) }
    scheduleRefresh()
  }

  /// Reads the workspace list now. Calls made while one read is running fold into a single follow-up.
  public func refresh() async {
    scheduleRefresh()
    await refreshTask?.value
  }

  public func worktree(id: String) -> Worktree? {
    worktrees.first { $0.id == id }
  }

  public func repo(id: String) -> Repo? {
    repos.first { $0.id == id }
  }

  /// The name this phone gave the desktop, else the one it reports.
  public var name: String {
    host.personalName ?? status?.machineName ?? host.name
  }

  /// Apply the address and mode together. Credential renewals and name edits leave the socket alone.
  public func update(_ host: PairedHost) {
    let routingChanged = host.endpoint != self.host.endpoint || host.connectionMode != self.host.connectionMode
    self.host = host
    guard routingChanged else {
      return
    }
    Task {
      // Read the latest values in case two saves completed before this task ran.
      await api.connection.updateRouting(endpoint: self.host.endpoint, mode: self.host.connectionMode)
    }
  }

  private func connected() {
    let api = api
    statusTask?.cancel()
    statusTask = Task { [weak self] in
      if let status = try? await api.status(), !Task.isCancelled {
        self?.status = status
      }
    }
    scheduleRefresh()

    // OrcaConnection replays open streams. Start a new one only if the host ended the old one.
    guard eventsTask == nil else {
      return
    }
    eventsTask = Task { [weak self] in
      defer { self?.eventsTask = nil }
      let events = await api.clientEvents()
      do {
        for try await event in events.events {
          switch event["type"]?.stringValue {
          case "ready", "worktreesChanged", "reposChanged", "worktreeRowsChanged", "agentListChanged", "workspaceMetadataSet",
            "botsChanged":
            self?.scheduleRefresh()
          default:
            break
          }
        }
      } catch {
        // The poll keeps the list fresh on a host without this stream.
      }
    }
  }

  private func scheduleRefresh() {
    guard connectionState == .connected else {
      return
    }
    if refreshTask != nil {
      refreshQueued = true
      return
    }
    refreshTask = Task { [weak self] in
      repeat {
        self?.refreshQueued = false
        await self?.load()
      } while self?.refreshQueued == true && !Task.isCancelled
      self?.refreshTask = nil
    }
  }

  private func load() async {
    // Also when a reply from a dropped connection is thrown away below.
    defer { isLoading = false }
    var catalog = catalog
    let connectedAt = lastConnectedAt
    do {
      async let repos = api.reposReply()
      async let bots = api.botsReply()
      try await api.refresh(&catalog)
      guard connectionState == .connected, lastConnectedAt == connectedAt, !Task.isCancelled else { return }
      self.catalog = catalog
      if !hasLiveWorktrees { hasLiveWorktrees = true }
      if worktrees != catalog.worktrees {
        worktrees = catalog.worktrees
      }
      // An old host without `repo.list` still has a usable workspace list.
      let repoReply = try? await repos
      let botReply = try? await bots
      // The two optional replies can finish after a reconnect. Do not mix them into the new cache.
      guard connectionState == .connected, lastConnectedAt == connectedAt, !Task.isCancelled else {
        return
      }
      if let repos = repoReply {
        savedRepos = repos.raw
        if repos.repos != self.repos { self.repos = repos.repos }
      }
      // A host from before bots answers with an unknown method; it simply has none.
      if let bots = botReply {
        savedBots = bots.raw
        if bots.bots != self.bots { self.bots = bots.bots }
      }
      loadError = nil
      saveToCache()
    } catch {
      guard connectionState == .connected, lastConnectedAt == connectedAt, !Task.isCancelled else { return }
      hasLiveWorktrees = false
      loadError = Self.describe(error)
    }
  }

  static func describe(_ error: Error) -> String {
    switch error {
    case let error as RPCError:
      return error.message.isEmpty ? error.code : error.message
    case ConnectionError.timedOut:
      return "The desktop did not answer in time."
    case ConnectionError.authenticationRejected:
      return "This phone is no longer paired with the desktop."
    case is ConnectionError:
      return "The connection to the desktop was interrupted."
    default:
      return error.localizedDescription
    }
  }
}
