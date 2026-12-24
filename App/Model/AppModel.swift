import Foundation
import Observation
import OrcaCore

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
  @ObservationIgnored private var botGroupsForeground = true

  @ObservationIgnored private var loadingHosts = false
  @ObservationIgnored private let store = PairedHostStore()
  /// One identity for this install, as the official app's device id.
  @ObservationIgnored let clientId: String = {
    let key = "orca.clientId"
    if let existing = UserDefaults.standard.string(forKey: key) { return existing }
    let id = UUID().uuidString.lowercased()
    UserDefaults.standard.set(id, forKey: key)
    return id
  }()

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
      credentialsUnavailable = false
    } catch {
      credentialsUnavailable = true
    }
    loaded = true
    for host in hosts { startSession(for: host) }
  }

  /// Hosts in the official Desktops order: the most recently paired first.
  var orderedHosts: [PairedHost] {
    hosts.sorted { $0.pairedAt > $1.pairedAt }
  }

  func session(for id: PairedHost.ID) -> HostSession? { sessions[id] }

  /// Pairs with the desktop that showed `offer`; re-pairing the same desktop replaces its old entry.
  func pair(_ offer: PairingOffer) async throws -> PairedHost {
    let host = try await PairingFlow.pair(offer, name: String(localized: "Desktop"))
    let replaced = hosts.first { $0.publicKeyB64 == host.publicKeyB64 }
    if let replaced {
      sessions[replaced.id]?.stop()
      sessions[replaced.id] = nil
      hosts = try await store.remove(replaced.id)
      PersistedConnectionLog.shared.discard(hostId: replaced.id.uuidString)
    }
    hosts = try await store.add(host)
    startSession(for: host)
    return host
  }

  func remove(_ id: PairedHost.ID) async throws {
    sessions[id]?.stop()
    sessions[id] = nil
    hosts = try await store.remove(id)
    // A removed host's history goes with it, as the official discardConnectionLogs.
    PersistedConnectionLog.shared.discard(hostId: id.uuidString)
  }

  /// Save edits before changing the live connection. Relay credentials belong to the connection.
  func update(_ host: PairedHost) async throws {
    hosts = try await store.updateSettings(host)
    if let saved = hosts.first(where: { $0.id == host.id }) {
      sessions[host.id]?.update(saved)
    }
  }

  /// On activation the Keychain may have become readable since launch. Restore missing sessions first.
  func nudgeAll() {
    if credentialsUnavailable {
      Task { await load() }
    }
    for session in sessions.values { session.nudge() }
  }

  func setBotGroupsForeground(_ foreground: Bool) {
    botGroupsForeground = foreground
    for session in sessions.values { session.setBotGroupsForeground(foreground) }
  }

  private func startSession(for host: PairedHost) {
    guard sessions[host.id] == nil else { return }
    let id = host.id
    let session = HostSession(host: host, clientId: clientId) { [weak self] relay, credentials in
      Task { @MainActor in
        guard let self,
          let updated = try? await self.store.updateRelay(for: id, endpoint: relay, credentials: credentials),
          let saved = updated.first(where: { $0.id == id })
        else {
          return
        }
        self.hosts = updated
        self.sessions[id]?.update(saved)
      }
    }
    sessions[host.id] = session
    session.setBotGroupsForeground(botGroupsForeground)
    session.start()
  }
}
