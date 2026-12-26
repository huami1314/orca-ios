import Foundation
import Observation
import Network
import OrcaCore
import UIKit

/// The paired desktops and a live session for each. Screens read it; UIKit's observation tracking redraws them.
@MainActor
@Observable
final class AppModel {
  static let shared = AppModel()

  private(set) var hosts: [PairedHost] = []
  private(set) var sessions: [PairedHost.ID: HostSession] = [:]
  /// False until the initial Keychain read finishes. A failed read is distinct from an empty list.
  private(set) var loaded = false
  /// Set when the Keychain could not be read (a locked phone right after a restart).
  private(set) var credentialsUnavailable = false
  @ObservationIgnored private var foreground = true
  /// Set while the app is in the background, to tell a return from a glance at Control Center.
  @ObservationIgnored private var leftForeground = false
  /// Until the app is on screen, and again once the system is about to suspend it: whatever wakes it in the background
  /// parks the connections again when it is done.
  @ObservationIgnored private var rests = true
  @ObservationIgnored private let network = NetworkWatcher()

  @ObservationIgnored private var loadingHosts = false
  @ObservationIgnored private let store = PairedHostStore()
  /// Last connections as saved at launch, so rows don't trade places while each computer answers.
  @ObservationIgnored private var seenBeforeLaunch: [PairedHost.ID: Date] = [:]
  /// One identity for this install, as the official app's device id.
  @ObservationIgnored let clientId: String = {
    let key = "orca.clientId"
    if let existing = UserDefaults.standard.string(forKey: key) { return existing }
    let id = UUID().uuidString.lowercased()
    UserDefaults.standard.set(id, forKey: key)
    return id
  }()

  /// The agents teammates shared with the paired desktops' accounts.
  @ObservationIgnored private(set) lazy var sharedAgents = SharedAgents(clientId: clientId)

  private init() {}

  func load() async {
    // Foreground and manual retries can overlap. Only a failed load should read the list again.
    guard !loadingHosts, !loaded || credentialsUnavailable else {
      return
    }
    loadingHosts = true
    defer { loadingHosts = false }
    do {
      hosts = try await store.hosts()
      seenBeforeLaunch = hosts.reduce(into: [:]) { $0[$1.id] = $1.lastConnectedAt }
      credentialsUnavailable = false
    } catch {
      credentialsUnavailable = true
    }
    loaded = true
    if credentialsUnavailable { sharedAgents.load() } else { sharedAgents.clearLeftovers(pairedWith: Set(hosts.map(\.id))) }
    let fresh = hosts.filter { sessions[$0.id] == nil }.map(makeSession)
    let turns = Set(admitted())
    for session in fresh {
      if !turns.contains(session.host.id) { session.waitForTurn() }
      session.start()
    }
    network.start { [weak self] in
      guard let self, foreground else { return }
      for session in sessions.values { session.revive(.networkChange) }
      sharedAgents.revive(.networkChange)
    }
    if !credentialsUnavailable { recoverPairing() }
    // Two weeks without a write means nothing here has been opened in as long.
    Task.detached(priority: .background) { FrameCache.removeStale() }
  }

  /// Hosts in the official Computers order: the most recently connected first.
  var orderedHosts: [PairedHost] {
    let seen = { (host: PairedHost) in max(self.seenBeforeLaunch[host.id] ?? host.pairedAt, host.pairedAt) }
    return hosts.sorted { seen($0) > seen($1) }
  }

  /// Also finds a server behind a desktop, by the id of its own that links and saved places carry.
  func session(for id: PairedHost.ID) -> HostSession? {
    sessions[id] ?? sessions.values.lazy.compactMap { $0.serverSession(id: id) }.first
  }

  /// The computer, or the server behind one, that `link` leads to.
  func session(over link: HostLink) -> HostSession? {
    sessions.values.lazy.flatMap { [$0] + $0.openServerSessions }.first { $0.api.connection === link }
  }

  /// Pairs with the desktop that showed `offer`; re-pairing the same desktop renews its entry in place.
  func pair(_ offer: PairingOffer, onLog: (@Sendable (ConnectionLogEntry) -> Void)? = nil) async throws -> PairedHost {
    // One left unfinished may be of this very desktop; a new code doesn't wait on it for long.
    await settlePairing(within: .seconds(8))
    let paired: PairedHost
    do {
      paired = try await PairingFlow.pair(
        offer, name: nextHostName, deviceLabel: Self.deviceLabel, journals: journals, onLog: onLog)
    } catch {
      if !Task.isCancelled { recoverPairing() }
      throw error
    }
    try Task.checkCancellation()
    let host = try await adopt(paired)
    if let journal = try? await journals.load(), journal.offer.publicKeyB64 == paired.publicKeyB64 { try? await journals.clear(journal.id) }
    return host
  }

  private func adopt(_ paired: PairedHost) async throws -> PairedHost {
    hosts = try await store.add(paired)
    guard let host = hosts.first(where: { $0.publicKeyB64 == paired.publicKeyB64 }) else { return paired }
    sessions.removeValue(forKey: host.id)?.stop()
    PushCenter.shared.forget(host.id)
    startSession(for: host)
    return host
  }

  @ObservationIgnored private let journals = PairingJournalStore()
  @ObservationIgnored private var recovery: Task<Void, Never>?

  /// Finishes a pairing cut off midway: by a kill, or by a connection that dropped once the desktop had agreed.
  private func recoverPairing() {
    guard recovery == nil else { return }
    recovery = Task {
      defer { recovery = nil }
      guard let journal = try? await journals.load() else { return }
      if hosts.contains(where: { $0.publicKeyB64 == journal.offer.publicKeyB64 && $0.pairedAt >= journal.startedAt }) {
        try? await journals.clear(journal.id)
        return
      }
      switch await PairingFlow.recover(journal, in: journals, deviceLabel: Self.deviceLabel) {
      case .recovered(let host):
        // A code scanned since then took its place.
        guard (try? await journals.load())?.id == journal.id, (try? await adopt(host)) != nil else { return }
        try? await journals.clear(journal.id)
      case .abandoned: try? await journals.clear(journal.id)
      case .deferred: break
      }
    }
  }

  private func settlePairing(within limit: Duration) async {
    recoverPairing()
    let deadline = ContinuousClock.now + limit
    while recovery != nil, ContinuousClock.now < deadline, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
  }

  /// "Host 2" for a desktop that gives no name of its own (host-name-identity.ts).
  private var nextHostName: String {
    let taken = Set(hosts.map(\.name))
    var number = 1
    while taken.contains("Host \(number)") { number += 1 }
    return "Host \(number)"
  }

  func remove(_ id: PairedHost.ID) async throws {
    // The desktop hears that this phone wants no more alerts while the connection can still say so.
    await PushCenter.shared.unregister(removed: id)
    let kept = sessions[id]?.savedIds ?? [id]
    sharedAgents.forget(pairedHostId: id)
    hosts = try await store.remove(id)
    sessions.removeValue(forKey: id)?.stop()
    takeTurns()
    // A removed host's history goes with it, as the official discardConnectionLogs.
    PersistedConnectionLog.shared.discard(hostId: id.uuidString)
    for id in kept { FrameCache.removeAll(containing: id.uuidString) }
    HostPathMemory(hostId: id).forget()
  }

  /// Keys of a removed computer the Keychain may still hold.
  var leftoverCredentials: SharedAgents.Leftovers { sharedAgents.leftovers(pairedWith: Set(hosts.map(\.id))) }

  func clearLeftoverCredentials() -> SharedAgents.Leftovers {
    sharedAgents.clearLeftovers(pairedWith: Set(hosts.map(\.id)))
  }

  /// Save edits before changing the live connection. Relay credentials belong to the connection.
  func update(_ host: PairedHost) async throws {
    hosts = try await store.updateSettings(host)
    if let saved = hosts.first(where: { $0.id == host.id }) {
      sessions[host.id]?.update(saved)
    }
  }

  /// The app is on screen again, from the background or from under a system panel.
  func becameActive() {
    // The Keychain may have become readable since launch: restore missing sessions first.
    if credentialsUnavailable {
      Task { await load() }
    }
    setForeground(true)
    if loaded, !credentialsUnavailable { recoverPairing() }
    let reason: RevivalReason = leftForeground ? .appResume : .focus
    leftForeground = false
    rests = false
    for session in sessions.values {
      Task { await session.setParked(false) }
      session.revive(reason)
    }
    Task { await sharedAgents.setParked(false) }
    sharedAgents.revive(reason)
  }

  func enteredBackground() {
    leftForeground = true
    setForeground(false)
  }

  /// The system is about to suspend the app: stop redialing. Sockets that are up are kept for the return.
  func park() async {
    rests = true
    for session in sessions.values { await session.setParked(true) }
    await sharedAgents.setParked(true)
  }

  /// Has `session` dial for work in the background; `rest` ends it.
  func wake(_ session: HostSession) async {
    if rests { await session.setParked(false) }
    if session.isWaiting { session.connect() } else { session.revive(rests ? .appResume : .focus) }
  }

  func rest() async {
    if rests, UIApplication.shared.applicationState == .background { await park() }
  }

  private func setForeground(_ foreground: Bool) {
    self.foreground = foreground
    for session in sessions.values { session.setForeground(foreground) }
    sharedAgents.setForeground(foreground)
  }

  private static var deviceLabel: String {
    DeviceLabel.resolve(deviceName: UIDevice.current.name, isPad: UIDevice.current.userInterfaceIdiom == .pad)
  }

  // MARK: Whose turn it is to be dialed

  @ObservationIgnored private var autoConnect = AutoConnect()
  @ObservationIgnored private var turnsQueued = false

  private func admitted() -> [PairedHost.ID] {
    autoConnect.admit(sessions.values.compactMap(\.turn), online: network.online)
  }

  /// Dials the next desktop when one in front of it isn't answering. One already dialed stays so.
  private func takeTurns() {
    guard !turnsQueued else { return }
    turnsQueued = true
    Task {
      turnsQueued = false
      for id in admitted() where sessions[id]?.isWaiting == true { sessions[id]?.connect() }
    }
  }

  private func startSession(for host: PairedHost) {
    guard sessions[host.id] == nil else { return }
    makeSession(for: host).start()
  }

  private func makeSession(for host: PairedHost) -> HostSession {
    let (id, pairedAt, store) = (host.id, host.pairedAt, store)
    let session = HostSession(host: host, clientId: clientId, deviceLabel: Self.deviceLabel) { [weak self] edit in
      guard let updated = try? await store.change(id, pairedAt: pairedAt, edit) else { return false }
      await self?.adopt(updated, for: id)
      return true
    }
    sessions[host.id] = session
    session.setForeground(foreground)
    session.onConnectionChange = { [weak self] in self?.takeTurns() }
    sharedAgents.follow(session)
    return session
  }

  private func adopt(_ updated: [PairedHost], for id: PairedHost.ID) {
    hosts = updated
    if let saved = updated.first(where: { $0.id == id }) { sessions[id]?.update(saved) }
  }
}

/// Notices that the phone joined another network or was given another address there
/// (diagnostics/connection/connection-revival-triggers.ts).
@MainActor
final class NetworkWatcher {
  private let monitor = NWPathMonitor()
  private var last: State?
  private var started = false
  /// True until the system says otherwise.
  var online: Bool { last?.online ?? true }

  private struct State: Equatable {
    var online: Bool
    var kind: NWInterface.InterfaceType?
    var address: String?
  }

  func start(onChange: @escaping @MainActor () -> Void) {
    guard !started else { return }
    started = true
    monitor.pathUpdateHandler = { [weak self] path in
      let kind = [NWInterface.InterfaceType.wifi, .wiredEthernet, .cellular, .other].first(where: path.usesInterfaceType)
      let next = State(online: path.status == .satisfied, kind: kind, address: NetworkFingerprint.current().address)
      Task { @MainActor in
        guard let self else { return }
        let previous = self.last
        self.last = next
        // The first report only says where the phone already was; going offline leaves nothing to dial.
        guard let previous, next.online, next != previous else { return }
        onChange()
      }
    }
    monitor.start(queue: .global(qos: .utility))
  }
}
