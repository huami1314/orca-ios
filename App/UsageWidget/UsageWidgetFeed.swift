import Observation
import OrcaCore
import UIKit
import WidgetKit

/// Keeps the usage widget's file current: each computer's limits when it connects and whenever the Usage tab or the
/// Accounts page reads them, and a fresh reading when the widget's button asks for one.
@MainActor
final class UsageWidgetFeed {
  static let shared = UsageWidgetFeed()

  private var data = UsageWidgetData.load() ?? UsageWidgetData()
  private var refreshing: [Reading: Task<Void, Never>] = [:]
  private var follow: Task<Void, Never>?

  private init() {}

  /// Before launch finishes: a tap that launched the app runs right after.
  func start() {
    guard AppGroup.container != nil else { return }
    UsageRefresh.run = { [weak self] in await self?.refresh($0, agent: $1) }
    NotificationCenter.default.addObserver(forName: UsagePercentageDisplay.changed, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.save() }
    }
    follow = Task { [weak self] in
      let model = AppModel.shared
      var readAt: [PairedHost.ID: Date] = [:]
      let changes = Observations { () -> [Computer]? in
        guard model.loaded, !model.credentialsUnavailable else { return nil }
        return model.orderedHosts.map { host in
          let session = model.session(for: host.id)
          let connectedAt = session?.connectionState == .connected ? session?.lastConnectedAt : nil
          return Computer(id: host.id, name: session?.name ?? host.name, connectedAt: connectedAt)
        }
      }
      for await computers in changes {
        guard let self, let computers else { continue }
        list(computers)
        for computer in computers {
          guard let connectedAt = computer.connectedAt, readAt[computer.id] != connectedAt,
            !refreshing.keys.contains(where: { $0.computer == computer.id }),
            let session = model.session(for: computer.id)
          else { continue }
          readAt[computer.id] = connectedAt
          Task {
            guard let accounts = try? await session.api.currentUsage() else { return }
            self.take(accounts, from: session)
          }
        }
      }
    }
  }

  private struct Computer: Equatable {
    var id: PairedHost.ID
    var name: String
    var connectedAt: Date?
  }

  /// A reading of `session`'s, from wherever in the app it was made; `refreshed` is the agent the widget's button asked for.
  func take(_ accounts: AccountsSnapshot, from session: HostSession, refreshed: String? = nil) {
    let readings = Self.readings(accounts)
    edit(session.host.id) { computer in
      let readAt = Dictionary(computer.agents.map { ($0.id, $0.readAt) }, uniquingKeysWith: { first, _ in first })
      computer.agents = readings.map(Self.agent)
      // Another agent's answer says nothing about one that failed.
      computer.failed.formIntersection(computer.agents.filter { readAt[$0.id] == $0.readAt }.map(\.id))
      guard let refreshed else { return }
      // The desktop answers with the old numbers when the provider gave it no new ones.
      if readings.contains(where: { $0.id == refreshed && $0.usage?.status == "error" }) {
        computer.failed.insert(refreshed)
      } else {
        computer.failed.remove(refreshed)
      }
    }
  }

  // MARK: The file

  /// The paired computers as they are now; one that was removed takes its numbers along.
  private func list(_ computers: [Computer]) {
    let known = Dictionary(data.computers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    data.computers = computers.map { computer in
      var entry = known[computer.id] ?? UsageWidgetData.Computer(id: computer.id, name: computer.name)
      entry.name = computer.name
      return entry
    }
    save()
  }

  private func edit(_ id: PairedHost.ID, _ change: (inout UsageWidgetData.Computer) -> Void) {
    guard let index = data.computers.firstIndex(where: { $0.id == id }) else { return }
    change(&data.computers[index])
    save()
  }

  private func save() {
    data.showsRemaining = UsagePercentageDisplay.current == .remaining
    data.language = Self.pickedLanguage
    guard data != UsageWidgetData.load() else { return }
    do {
      try data.save()
      WidgetCenter.shared.reloadTimelines(ofKind: UsageWidgetData.widgetKind)
    } catch {
      NSLog("usage widget not updated: %@", "\(error)")
    }
  }

  /// Picked in Settings › Appearance or in the system's settings for the app; it holds from launch on, as the app's text does.
  private static let pickedLanguage: String? = {
    guard let id = Bundle.main.bundleIdentifier,
      UserDefaults.standard.persistentDomain(forName: id)?["AppleLanguages"] != nil
    else { return nil }
    return Bundle.main.preferredLocalizations.first
  }()

  private static func readings(_ accounts: AccountsSnapshot) -> [(id: String, usage: ProviderUsage?)] {
    let usage = HomeUsage(accounts)
    return usage.providers.map { ($0.id, $0.logins.first { $0.active }?.usage) } + usage.others.map { ($0.provider, $0) }
  }

  private static func agent(_ id: String, _ usage: ProviderUsage?) -> UsageWidgetData.Agent {
    let mark = AgentMark.menuImage(for: id, size: 20)
    return UsageWidgetData.Agent(
      id: id, name: UsageCopy.providerName(id), mark: mark.pngData(), markIsTemplate: mark.renderingMode != .alwaysOriginal,
      readAt: usage?.updatedAt.flatMap { $0 > 0 ? date($0) : nil },
      windows: ProviderUsage.sections(of: usage, showsEmpty: false).compactMap { section in
        section.window.map { window in
          UsageWidgetData.Window(
            label: UsageCopy.label(section.label), used: min(100, max(0, window.usedPercent.rounded())), resetsAt: window.resetsAt.map(date))
        }
      })
  }

  private static func date(_ milliseconds: Double) -> Date { Date(timeIntervalSince1970: milliseconds / 1000) }

  // MARK: The button

  private struct Reading: Hashable {
    var computer: PairedHost.ID
    var agent: String?
  }

  /// Within the time the system gives an intent, 30 seconds.
  private static let refreshLimit = Duration.seconds(25)
  /// A computer that is asleep or off never answers: say so while the tap is still remembered.
  private static let connectLimit = Duration.seconds(12)

  /// Ends when the numbers are in, or can't be had.
  private func refresh(_ asked: PairedHost.ID?, agent: String?) async {
    // The file lists the computers even before a launch in the background has read the pairings.
    guard let id = data.computers.first(where: { $0.id == asked })?.id ?? data.computers.first?.id else { return }
    let reading = Reading(computer: id, agent: agent)
    // Two widgets can show the same agent.
    if let running = refreshing[reading] { return await running.value }
    let work = Task {
      let read = await read(reading)
      refreshing[reading] = nil
      if !read { edit(id) { $0.failed.insert(agent ?? UsageWidgetData.Computer.noAgent) } }
      if refreshing.isEmpty { await AppModel.shared.rest() }
    }
    refreshing[reading] = work
    await work.value
  }

  /// Has the computer read its limits again, and waits for them. False when it can't be reached.
  private func read(_ reading: Reading) async -> Bool {
    let model = AppModel.shared
    let began = ContinuousClock.now
    await model.load()
    // The scene may be reading the pairings already.
    while !model.loaded, began.duration(to: .now) < Self.connectLimit { try? await Task.sleep(for: .milliseconds(50)) }
    guard let session = model.session(for: reading.computer) else { return false }
    await model.wake(session)
    // Disconnected by hand, it stays so.
    guard !session.isHeldByUser else { return false }
    while began.duration(to: .now) < Self.connectLimit, session.connectionState != .authFailed {
      if session.connectionState == .connected {
        do {
          // A request outlives its task's cancellation, so it is given what is left of the time.
          try await reread(reading.agent, on: session, timeout: Self.refreshLimit - began.duration(to: .now))
          return true
        } catch is RPCError {
          return false
        } catch {}
      }
      // Not connected yet, or over a socket that died while the app was suspended.
      try? await Task.sleep(for: .milliseconds(100))
    }
    return false
  }

  private func reread(_ agent: String?, on session: HostSession, timeout: Duration) async throws {
    let api = session.api
    // Without an agent there is nothing on the widget yet: what the computer has will do.
    let accounts = if let agent { try await api.refreshUsage(of: agent, timeout: timeout) } else { try await api.currentUsage(timeout: timeout) }
    take(accounts, from: session, refreshed: agent)
  }
}
