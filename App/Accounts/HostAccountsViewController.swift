import OrcaCore
import UIKit

/// A desktop's Accounts page (`/h/<id>/accounts`, accounts/MobileAccountsScreen.tsx): Claude's and Codex's
/// accounts as picker groups, System default first, each with its usage windows and a check on the selected one;
/// then every other agent's usage, and where to add accounts.
final class HostAccountsViewController: UIViewController {
  private let session: HostSession
  private let scroll = UIScrollView()
  private let stack = UIStackView()
  private let stateView = AccountsStateView()
  private var snapshot: AccountsSnapshot?
  /// `snapshot` was read on the connection that is up now, so its numbers and selections hold.
  private var live = false
  private var order = AccountOrder()
  private var antigravity: AntigravityAccounts?
  private var antigravitySwitch: AntigravityAccounts.PendingSwitch?
  /// The account the list was last read again for, so one the desktop never lists isn't asked for forever.
  private var antigravityMissing: String?
  private var loadError: String?
  private var loading = false
  /// The row being switched to: an account id, `<provider>:default`, or `<provider>:<id>` for the other agents.
  private var switching: String?
  private var resetting = false
  private var updates: Task<Void, Never>?
  private var wasConnected = false
  private var refreshItem: UIBarButtonItem!
  private lazy var refreshLine = RefreshLine(over: view)
  private var clock: Timer?

  init(session: HostSession) {
    self.session = session
    super.init(nibName: nil, bundle: nil)
    hidesBottomBarWhenPushed = true
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private var connected: Bool { session.connectionState == .connected }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = Palette.bgBase
    snapshot = session.api.savedAccounts()
    title = String(localized: "accounts.screen.title", defaultValue: "Accounts")
    navigationItem.largeTitleDisplayMode = .never
    refreshItem = UIBarButtonItem(
      image: Lucide.refreshCw.image(size: 20, strokeWidth: 2), primaryAction: UIAction { [weak self] _ in self?.load() })
    refreshItem.accessibilityLabel = String(localized: "accounts.screen.refreshAccounts", defaultValue: "Refresh accounts")
    navigationItem.rightBarButtonItem = refreshItem
    NotificationCenter.default.addObserver(forName: UsagePercentageDisplay.changed, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.render() }
    }

    scroll.alwaysBounceVertical = true
    view.addSubview(scroll)
    scroll.pin(to: view)
    stack.axis = .vertical
    stack.translatesAutoresizingMaskIntoConstraints = false
    scroll.addSubview(stack)
    stateView.onAction = { [weak self] in self?.recover() }
    view.addSubview(stateView)
    NSLayoutConstraint.activate([
      // mobile-accounts-screen-styles.ts scroll: 16 at the sides, 8 above, 24 below.
      stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: Spacing.sm),
      stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -Spacing.xl),
      stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: Spacing.lg),
      stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -Spacing.lg),
      stateView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: Spacing.xl),
      stateView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -Spacing.xl),
      stateView.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
    ])
    render()
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    // Resets count down by the minute between the desktop's own pushes.
    clock = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.render() }
    }
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    clock?.invalidate()
    guard isMovingFromParent || navigationController?.isBeingDismissed == true else { return }
    updates?.cancel()
  }

  isolated deinit { updates?.cancel() }

  override func updateProperties() {
    super.updateProperties()
    navigationItem.subtitle = session.name
    _ = session.status
    guard connected != wasConnected else {
      render()
      return
    }
    wasConnected = connected
    if connected {
      follow()
      load()
    } else {
      // Rows read before stay up, without numbers that belong to the moment they were read.
      live = false
      snapshot = snapshot?.withoutUsage
      antigravitySwitch = nil
      render()
    }
  }

  // MARK: Loading and switching

  /// Follows the desktop's readings and switches. The subscription outlives a reconnect; a desktop without it
  /// is read once per connection.
  private func follow() {
    guard updates == nil else { return }
    let api = session.api
    updates = Task { [weak self] in
      do {
        for try await update in await api.accountUpdates() {
          guard let self else { return }
          switch update {
          case .snapshot(let next): show(next)
          case .invalid:
            snapshot = nil
            live = false
            loadError = String(localized: "accounts.screen.invalidSnapshot", defaultValue: "Invalid accounts snapshot from host")
            render()
          case .failed: load()
          }
        }
      } catch {}
      self?.updates = nil
    }
  }

  private func show(_ next: AccountsSnapshot) {
    snapshot = next
    UsageWidgetFeed.shared.take(next, from: session)
    live = connected
    loadError = nil
    loading = false
    let active = AntigravityAccounts.section(antigravity, snapshot: next, pending: nil).streamedActiveId
    if let pending = antigravitySwitch, active != pending.priorActiveId || active == pending.targetId { antigravitySwitch = nil }
    let missing = AntigravityAccounts.section(antigravity, snapshot: next, pending: antigravitySwitch).missingActiveId
    if missing != nil, missing != antigravityMissing { loadAntigravity() }
    antigravityMissing = missing
    render()
  }

  private func supports(_ capability: String) -> Bool { session.status?.supports(capability) == true }

  private func load() {
    guard connected, !loading else { return }
    loading = true
    render()
    let api = session.api
    Task {
      do {
        show(try await api.accounts())
      } catch {
        // The stream may have answered meanwhile.
        if !live { loadError = (error as? RPCError)?.message ?? error.localizedDescription }
      }
      loading = false
      render()
    }
    Task {
      guard let next = try? await api.accountOrder(), next != order else { return }
      order = next
      render()
    }
    loadAntigravity()
  }

  private func loadAntigravity() {
    let api = session.api
    Task {
      var status = session.status
      if status == nil { status = try? await api.status() }
      guard let status, status.supports(HostCapability.providerSwitch), status.supports(HostCapability.antigravityAccounts) else {
        antigravity = nil
        return
      }
      let before = antigravity
      // A failed read keeps the last list, and a switch made meanwhile outranks an older read.
      guard let next = try? await api.antigravityAccounts(), antigravity == before else { return }
      antigravity = next
      if let pending = antigravitySwitch, next.activeId != pending.targetId { antigravitySwitch = nil }
      render()
    }
  }

  /// The state's one button: read again, reconnect, or pair again.
  private func recover() {
    if case .authFailed = session.connectionState {
      present(UINavigationController(rootViewController: PairingViewController()), animated: true)
    } else if connected {
      load()
    } else {
      session.connect()
    }
  }

  private func select(_ provider: String, accountId: String?) {
    guard let snapshot else { return }
    let accounts = provider == "claude" ? snapshot.claude : snapshot.codex
    change(accountId ?? "\(provider):default") { api in
      try await api.selectAccount(provider: provider, accountId: accountId, in: accounts)
    }
  }

  private func selectProfile(_ provider: String, profileId: String?) {
    change("\(provider):\(profileId ?? "default")") { try await $0.selectProfile(provider: provider, profileId: profileId) }
  }

  private func selectAntigravity(_ id: String, streamedActive: String?) {
    change(
      "antigravity:\(id)",
      failed: String(localized: "accounts.screen.antigravitySwitchFailed", defaultValue: "Antigravity account update failed.")
    ) { [weak self] api in
      let next = try await api.selectAntigravityAccount(id)
      guard let self else { return }
      antigravity = next
      antigravitySwitch = streamedActive != next.activeId ? .init(targetId: next.activeId, priorActiveId: streamedActive) : nil
      let account = next.accounts.first { $0.id == id }
      let name = account?.displayName ?? account?.email ?? account?.subject ?? Self.savedGoogleAccount
      Toast.shared.show(
        String(
          format: String(
            localized: "accounts.screen.antigravitySwitched",
            defaultValue: "Switched to %1$@. New chats use it now. Chats running a turn switch at their next message."), name))
    }
  }

  private static let savedGoogleAccount = String(
    localized: "accounts.screen.antigravitySaved", defaultValue: "Saved Google account")

  private func change(_ row: String, failed: String? = nil, _ write: @escaping @MainActor (HostAPI) async throws -> Void) {
    guard switching == nil, !resetting else { return }
    Haptics.select()
    switching = row
    render()
    let api = session.api
    Task {
      do {
        try await write(api)
        show(try await api.accounts())
      } catch {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        notice(
          failed ?? String(localized: "accounts.screen.switchFailed", defaultValue: "Could not switch account"),
          (error as? RPCError)?.message ?? error.localizedDescription)
      }
      switching = nil
      render()
    }
  }

  private func notice(_ title: String, _ message: String?) {
    let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: String(localized: "common.ok", defaultValue: "OK"), style: .default))
    present(alert, animated: true)
  }

  // MARK: Signing in

  private func signIn(_ provider: String, account: AgentAccount? = nil) {
    guard presentedViewController == nil else { return }
    let known = Set((provider == "claude" ? snapshot?.claude : snapshot?.codex)?.accounts.map(\.id) ?? [])
    let sheet = AccountSignInViewController(session: session, provider: provider, accountId: account?.id) { [weak self] status in
      let saved = status.accounts.first { account == nil ? !known.contains($0.id) : $0.id == account?.id }
      if let saved {
        Toast.shared.show(
          String(format: String(localized: "accounts.hostSignIn.signedInAs", defaultValue: "Signed in as %1$@"), saved.primaryLabel))
      }
      self?.load()
    }
    let navigation = UINavigationController(rootViewController: sheet)
    navigation.sheetPresentationController?.detents = [.medium(), .large()]
    present(navigation, animated: true)
  }

  // MARK: Codex resets

  private func confirmReset(_ scope: CodexResetScope, identity: String?, from button: UIView) {
    let wsl = scope.target.wslDistro
    let message: String =
      switch (identity, wsl) {
      case (let identity?, nil):
        String(
          format: String(
            localized: "components.useCodexResetCreditAction.hostAccountConfirmMessage",
            defaultValue:
              "This spends one earned reset for %1$@ on the host and immediately resets eligible rate-limit windows."), identity)
      case (let identity?, let distro?):
        String(
          format: String(
            localized: "components.useCodexResetCreditAction.wslAccountConfirmMessage",
            defaultValue:
              "This spends one earned reset for %1$@ on WSL %2$@ and immediately resets eligible rate-limit windows."), identity, distro)
      default:
        String(
          localized: "components.useCodexResetCreditAction.hostSelectedAccountConfirmMessage",
          defaultValue:
            "This spends one earned reset for the selected managed account on the host and immediately resets eligible rate-limit windows.")
      }
    let sheet = UIAlertController(
      title: String(localized: "components.useCodexResetCreditAction.confirmTitle", defaultValue: "Use a rate-limit reset?"),
      message: message, preferredStyle: .actionSheet)
    sheet.addAction(
      UIAlertAction(title: String(localized: "accounts.screen.useReset", defaultValue: "Use reset"), style: .default) {
        [weak self] _ in self?.reset(scope)
      })
    sheet.addAction(UIAlertAction(title: String(localized: "common.cancel", defaultValue: "Cancel"), style: .cancel))
    sheet.popoverPresentationController?.sourceView = button
    sheet.popoverPresentationController?.sourceRect = button.bounds
    present(sheet, animated: true)
  }

  private func reset(_ scope: CodexResetScope) {
    guard !resetting, switching == nil else { return }
    resetting = true
    render()
    let api = session.api
    Task {
      do {
        let result = try await api.useCodexReset(scope)
        show(result.snapshot)
        let copy = Self.resetCopy(result.outcome)
        notice(copy.title, copy.message)
      } catch {
        notice(
          String(localized: "components.useCodexResetCreditAction.resetFailed", defaultValue: "Could not reset rate limits"),
          error is InvalidCodexResetReply
            ? String(localized: "components.codexResetCredit.invalidResponse", defaultValue: "Invalid reset response from host")
            : (error as? RPCError)?.message ?? error.localizedDescription)
      }
      resetting = false
      render()
    }
  }

  private static func resetCopy(_ outcome: CodexResetOutcome) -> (title: String, message: String) {
    let refreshed = String(localized: "components.codexResetCredit.refresh", defaultValue: "Codex usage has been refreshed.")
    switch outcome {
    case .reset: return (String(localized: "components.codexResetCredit.resetTitle", defaultValue: "Rate limits reset"), refreshed)
    case .alreadyRedeemed:
      return (String(localized: "components.codexResetCredit.alreadyAppliedTitle", defaultValue: "Reset already applied"), refreshed)
    case .nothingToReset:
      return (
        String(localized: "components.codexResetCredit.nothingToResetTitle", defaultValue: "Nothing to reset"),
        String(
          localized: "components.codexResetCredit.nothingToResetMessage",
          defaultValue: "No eligible Codex rate-limit window is exhausted.")
      )
    case .noCredit:
      return (
        String(localized: "components.codexResetCredit.noResetTitle", defaultValue: "No reset available"),
        String(
          localized: "components.codexResetCredit.noResetMessage",
          defaultValue: "This account has no earned reset credits available.")
      )
    case .changed:
      return (
        String(localized: "components.useCodexResetCreditAction.detailsChanged", defaultValue: "Reset details changed"),
        String(
          localized: "components.useCodexResetCreditAction.detailsChangedMessage",
          defaultValue:
            "The account or reset offer changed before the host contacted Codex. Review the updated details, then confirm again.")
      )
    }
  }

  // MARK: Drawing

  private func render() {
    guard isViewLoaded else { return }
    refreshItem.isEnabled = connected && !loading
    refreshLine.set(loading && snapshot != nil)
    for view in stack.arrangedSubviews { view.removeFromSuperview() }
    // Accounts read before stay up while offline; a failed read on a live connection says so instead.
    guard let snapshot = snapshot?.arranged(order), !(connected && loadError != nil) else {
      scroll.isHidden = true
      stateView.isHidden = false
      if let loadError, connected {
        stateView.show(
          icon: .circleAlert, title: loadError, message: nil,
          action: String(localized: "common.retry", defaultValue: "Retry"))
      } else if case .authFailed = session.connectionState {
        stateView.show(
          icon: .circleAlert, title: String(localized: "components.hostCard.pairingInvalid", defaultValue: "Pairing invalid"),
          message: String(
            localized: "accounts.screen.pairingInvalidMessage",
            defaultValue: "Re-pair this phone with your desktop to see its accounts."),
          action: String(localized: "components.authFailedBannerActions.repair", defaultValue: "Re-pair"))
      } else if case .disconnected = session.connectionState {
        offline()
      } else if case .reconnecting = session.connectionState {
        offline()
      } else if !connected {
        stateView.show(
          loading: true,
          title: String(
            format: String(localized: "accounts.screen.connectingTo", defaultValue: "Connecting to %1$@…"), session.name))
      } else {
        stateView.show(loading: true, title: String(localized: "accounts.screen.loadingAccounts", defaultValue: "Loading accounts…"))
      }
      return
    }
    scroll.isHidden = false
    stateView.isHidden = true
    let now = Date().timeIntervalSince1970 * 1000
    if !connected {
      // The rows below are from before the connection dropped.
      stack.addArrangedSubview(note(.wifiOff, HostConnectionPresentation(session).label))
    }
    // Stored rows may name a selection the desktop has since changed, so switching waits for a live read.
    let blocked = switching != nil || resetting || !live
    stack.addArrangedSubview(providerSection("claude", snapshot.claude, snapshot: snapshot, blocked: blocked, now: now))
    stack.addArrangedSubview(providerSection("codex", snapshot.codex, snapshot: snapshot, blocked: blocked, now: now))
    if supports(HostCapability.providerSwitch) {
      for (provider, name, profiles) in [("opencode", "OpenCode", snapshot.opencode), ("devin", "Devin", snapshot.devin)] {
        guard let profiles, !profiles.profiles.isEmpty else { continue }
        stack.addArrangedSubview(profileSection(provider, name: name, profiles, blocked: blocked))
      }
    }
    let agy = AntigravityAccounts.section(antigravity, snapshot: snapshot, pending: antigravitySwitch)
    if !agy.rows.isEmpty { stack.addArrangedSubview(antigravitySection(agy, blocked: blocked, now: now)) }
    let others = snapshot.others.filter { !(agy.showsLiveUsage && $0.provider == "antigravity") }
    if !others.isEmpty {
      stack.addArrangedSubview(
        AccountsSectionHeader(title: String(localized: "accounts.screen.otherAgents", defaultValue: "Other agents"), agent: nil))
      stack.addArrangedSubview(
        AccountsGroup(
          rows: others.map { usage in
            AccountRow(
              title: UsageCopy.providerName(usage.provider), agent: usage.provider,
              windows: UsageWindowsView.make(usage: usage, fetching: nil, showsEmpty: false, now: now), usage: usage)
          }))
    }
    if live, !supports(HostCapability.accountSignIn) {
      stack.addArrangedSubview(
        note(
          .user,
          String(
            localized: "accounts.screen.manageAccountsHint",
            defaultValue: "Add or re-authenticate accounts from desktop Settings → Accounts.")))
    }
  }

  /// A quiet line under or over the groups.
  private func note(_ icon: Lucide, _ text: String) -> UIView {
    let hint = UIStackView(arrangedSubviews: [
      LucideView(icon, size: 14, color: Palette.textMuted),
      TextLabel(text, size: Typography.metaSize, color: Palette.textMuted, lineHeight: 18, lines: 0),
    ])
    hint.alignment = .top
    hint.spacing = Spacing.sm
    hint.isLayoutMarginsRelativeArrangement = true
    hint.directionalLayoutMargins = .init(top: Spacing.md, leading: Spacing.lg, bottom: Spacing.xs, trailing: Spacing.lg)
    return hint
  }

  private func offline() {
    stateView.show(
      icon: .wifiOff,
      title: String(format: String(localized: "common.offline.waitingFor", defaultValue: "Waiting for %1$@"), session.name),
      message: String(localized: "common.offline.message", defaultValue: "Check that the host is awake and Orca is running."),
      action: String(localized: "common.offline.reconnect", defaultValue: "Reconnect"))
  }

  /// A provider's picker group: System default, then each saved account, the selected one checked.
  private func providerSection(
    _ provider: String, _ accounts: ProviderAccounts, snapshot: AccountsSnapshot, blocked: Bool, now: Double
  ) -> UIView {
    let selectedId = accounts.selectedAccountId
    let canSignIn = live && supports(HostCapability.accountSignIn)
    let system = accounts.systemDefaultUsage(provider: provider)
    let showsSystemUsage = system.usage.map { $0.hasUsageData || $0.status == "ok" } ?? false
    var rows: [UIView] = [
      AccountRow(
        title: String(localized: "accounts.screen.default", defaultValue: "System default"),
        subtitle: String(localized: "accounts.screen.agentLogin", defaultValue: "Use the agent's own login"),
        windows: showsSystemUsage
          ? UsageWindowsView.make(usage: system.usage, fetching: system.fetching, showsEmpty: true, now: now) : nil,
        selected: selectedId == nil, busy: switching == "\(provider):default",
        onPress: blocked || selectedId == nil ? nil : { [weak self] in self?.select(provider, accountId: nil) })
    ]
    for account in accounts.accounts {
      let active = account.id == selectedId
      let title = account.primaryLabel
      let detail = provider == "codex" ? Self.codexDetail(account, among: accounts.accounts) : nil
      let subtitle = [title == account.email ? nil : account.email, detail].compactMap { $0 }.joined(separator: " · ")
      if accounts.isSignedOut(account) {
        rows.append(
          AccountRow(
            title: title, subtitle: subtitle.isEmpty ? nil : subtitle, signedOut: true, selected: canSignIn ? nil : active,
            busy: switching == account.id, action: canSignIn ? String(localized: "accounts.screen.signIn", defaultValue: "Sign in") : nil,
            onPress: canSignIn && !blocked
              ? { [weak self] in self?.signIn(provider, account: account) }
              : blocked || active ? nil : { [weak self] in self?.select(provider, accountId: account.id) }))
        continue
      }
      let (usage, fetching) = accounts.usage(of: account)
      rows.append(
        AccountRow(
          title: title, subtitle: subtitle.isEmpty ? nil : subtitle,
          // Only a live read can say there is nothing to show.
          windows: live ? UsageWindowsView.make(usage: usage, fetching: fetching, showsEmpty: true, now: now) : nil, usage: usage,
          selected: active, busy: switching == account.id,
          onPress: blocked || active ? nil : { [weak self] in self?.select(provider, accountId: account.id) }))
    }
    if provider == "codex", live, supports(HostCapability.codexResetCredit), let scope = CodexResetScope(snapshot),
      let credits = accounts.usage?.resetCredits
    {
      let account = accounts.accounts.first { $0.id == scope.accountId }
      rows.append(
        ResetCreditRow(credits: credits, scope: scope, identity: account?.primaryLabel, resetting: resetting, enabled: !blocked, now: now) {
          [weak self] button in self?.confirmReset(scope, identity: account?.primaryLabel, from: button)
        })
    }
    if canSignIn {
      rows.append(
        AccountAddRow(title: String(localized: "accounts.screen.addAccount", defaultValue: "Add account")) { [weak self] in
          self?.signIn(provider)
        })
    }
    return section(UsageCopy.providerName(provider), agent: provider, rows: rows, first: provider == "claude")
  }

  private func section(_ title: String, agent: String, rows: [UIView], first: Bool = false) -> UIStackView {
    let section = UIStackView(arrangedSubviews: [AccountsSectionHeader(title: title, agent: agent, first: first), AccountsGroup(rows: rows)])
    section.axis = .vertical
    return section
  }

  /// An agent that keeps several profiles on the desktop; they are added and removed there.
  private func profileSection(_ provider: String, name: String, _ profiles: AgentProfiles, blocked: Bool) -> UIView {
    let system = AccountRow(
      title: String(localized: "accounts.screen.default", defaultValue: "System default"),
      subtitle: String(localized: "accounts.screen.agentLogin", defaultValue: "Use the agent's own login"),
      selected: profiles.activeId == nil, busy: switching == "\(provider):default",
      onPress: blocked || profiles.activeId == nil ? nil : { [weak self] in self?.selectProfile(provider, profileId: nil) })
    let rows = profiles.profiles.map { profile in
      let selected = profile.id == profiles.activeId
      return AccountRow(
        title: profile.label, subtitle: profile.integrations.isEmpty ? nil : profile.integrations.joined(separator: ", "),
        selected: selected, busy: switching == "\(provider):\(profile.id)",
        onPress: blocked || selected ? nil : { [weak self] in self?.selectProfile(provider, profileId: profile.id) })
    }
    return section(name, agent: provider, rows: [system] + rows)
  }

  private func antigravitySection(_ agy: AntigravityAccounts.Section, blocked: Bool, now: Double) -> UIView {
    let rows = agy.rows.map { row in
      let title = [row.displayName, row.email].compactMap { $0?.isEmpty == false ? $0 : nil }.first ?? Self.savedGoogleAccount
      let note: String? =
        switch row.note {
        case .launchesUse:
          String(localized: "accounts.screen.antigravityLaunchesUse", defaultValue: "New agy launches use this account")
        case .loginNow: String(localized: "accounts.screen.antigravityLoginNow", defaultValue: "agy's login right now")
        case nil: nil
        }
      let subtitle = [row.email == title ? nil : row.email, note].compactMap { $0 }.joined(separator: " · ")
      return AccountRow(
        title: title, subtitle: subtitle.isEmpty ? nil : subtitle,
        windows: row.usage.flatMap { UsageWindowsView.make(usage: $0, fetching: row.fetching, showsEmpty: false, now: now) },
        usage: row.usageIsLive ? row.usage : nil, selected: row.active,
        busy: switching == "antigravity:\(row.id)" || row.fetching && row.usage == nil,
        onPress: blocked || row.current
          ? nil : { [weak self] in self?.selectAntigravity(row.id, streamedActive: agy.streamedActiveId) })
    }
    let section = section(UsageCopy.providerName("antigravity"), agent: "antigravity", rows: rows)
    if agy.changed {
      section.addArrangedSubview(
        note(
          .circleAlert,
          String(
            localized: "accounts.screen.antigravityChanged",
            defaultValue: "The native account changed. Select a saved account again before launching agy.")))
    }
    return section
  }

  /// What tells Codex logins sharing an email apart: the workspace, else enough of the id (getCodexAccountDisplayDetail).
  static func codexDetail(_ account: AgentAccount, among accounts: [AgentAccount]) -> String? {
    func normalized(_ email: String) -> String { email.trimmingCharacters(in: .whitespaces).lowercased() }
    func label(_ account: AgentAccount) -> String? {
      let trimmed = account.workspaceLabel?.trimmingCharacters(in: .whitespaces) ?? ""
      return trimmed.isEmpty ? nil : trimmed
    }
    let workspace = label(account)
    let peers = accounts.filter { $0.id != account.id && normalized($0.email) == normalized(account.email) }
    let workspaces = [workspace] + peers.map(label)
    if peers.isEmpty || (workspaces.allSatisfy { $0 != nil } && Set(workspaces).count == workspaces.count) { return workspace }
    var length = min(8, account.id.count)
    while length < account.id.count, peers.contains(where: { $0.id.prefix(length) == account.id.prefix(length) }) { length += 1 }
    let identifier = String(account.id.prefix(length))
    return workspace.map { "\($0) · \(identifier)" } ?? identifier
  }
}

/// A section's label above a group (ListGroup.tsx SectionHeader): an optional 14 pt mark, then 13 pt medium
/// secondary text, 16 pt in, 16 above (4 for the first) and 6 below.
private final class AccountsSectionHeader: UIView {
  init(title: String, agent: String?, first: Bool = false) {
    super.init(frame: .zero)
    let row = UIStackView()
    row.alignment = .center
    row.spacing = 6
    if let agent { row.addArrangedSubview(UIImageView(image: AgentMark.menuImage(for: agent, size: 14))) }
    row.tintColor = Palette.textSecondary
    row.addArrangedSubview(TextLabel(title, size: 13, weight: .medium, color: Palette.textSecondary))
    addSubview(row)
    row.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.lg),
      row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Spacing.lg),
      row.topAnchor.constraint(equalTo: topAnchor, constant: first ? Spacing.xs : Spacing.lg),
      row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
    ])
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// Rows on one rounded panel with hairlines between them, 16 pt in (ListGroup).
private final class AccountsGroup: UIView {
  init(rows: [UIView]) {
    super.init(frame: .zero)
    backgroundColor = Palette.bgPanel
    layer.cornerRadius = Radius.surface
    layer.cornerCurve = .continuous
    clipsToBounds = true
    let column = UIStackView()
    column.axis = .vertical
    for (index, row) in rows.enumerated() {
      if index > 0 {
        let line = Hairline()
        let inset = UIView()
        inset.addSubview(line)
        line.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
          line.leadingAnchor.constraint(equalTo: inset.leadingAnchor, constant: Spacing.lg),
          line.trailingAnchor.constraint(equalTo: inset.trailingAnchor),
          line.topAnchor.constraint(equalTo: inset.topAnchor),
          line.bottomAnchor.constraint(equalTo: inset.bottomAnchor),
        ])
        column.addArrangedSubview(inset)
      }
      column.addArrangedSubview(row)
    }
    addSubview(column)
    column.pin(to: self)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// One account (ListGroup.tsx ListRow): the name, its email under it, the usage windows, then a spinner while
/// switching and a check on the selected one. A row that can't be picked drops its press without dimming.
private final class AccountRow: PressableControl {
  /// `usage` is only for its status note; `action` is a trailing word in place of the check.
  init(
    title: String, subtitle: String? = nil, signedOut: Bool = false, agent: String? = nil, windows: UIView? = nil,
    usage: ProviderUsage? = nil, selected: Bool? = nil, busy: Bool = false, action: String? = nil, onPress: (() -> Void)? = nil
  ) {
    super.init(frame: .zero)
    let main = UIStackView()
    main.axis = .vertical
    main.spacing = 2
    let twoLine = subtitle != nil || signedOut
    // 15 pt, medium when a subtitle follows. An email gives up its middle, not its domain.
    let name = TextLabel(title, size: 15, weight: twoLine ? .medium : .regular, lines: 1)
    name.lineBreakMode = title.contains("@") ? .byTruncatingMiddle : .byTruncatingTail
    main.addArrangedSubview(name)
    let signedOutWord = String(localized: "accounts.screen.signedOut", defaultValue: "Signed out")
    if signedOut {
      let line = TextLabel(size: 13, color: Palette.textSecondary)
      line.runs = (subtitle.map { [($0 + " · ", Palette.textSecondary)] } ?? []) + [(signedOutWord, Palette.statusRed)]
      main.addArrangedSubview(line)
    } else if let subtitle {
      main.addArrangedSubview(TextLabel(subtitle, size: 13, color: Palette.textSecondary, lines: 2))
    }
    if let windows {
      main.addArrangedSubview(windows)
      // ProviderUsageWindows: 4 pt more above the bars.
      main.setCustomSpacing(Spacing.xs + 2, after: main.arrangedSubviews[main.arrangedSubviews.count - 2])
    }
    if let note = usage.flatMap({ UsageCopy.note(for: $0) }) {
      if let earlier = usage.flatMap(UsageCopy.earlierReading) {
        main.addArrangedSubview(TextLabel(earlier, size: Typography.metaSize, color: Palette.textMuted))
      }
      if let label = note.label { main.addArrangedSubview(TextLabel(label, size: Typography.metaSize, color: Palette.textSecondary)) }
      main.addArrangedSubview(TextLabel(note.message, size: Typography.metaSize, color: Palette.textMuted, lines: 3))
    }
    let row = UIStackView()
    row.alignment = .center
    row.spacing = Spacing.md
    row.isUserInteractionEnabled = false
    if let agent {
      let icon = UIImageView(image: AgentMark.menuImage(for: agent, size: 16))
      icon.tintColor = Palette.textSecondary
      icon.translatesAutoresizingMaskIntoConstraints = false
      let slot = UIView()
      slot.addSubview(icon)
      NSLayoutConstraint.activate([
        slot.widthAnchor.constraint(equalToConstant: 24),
        slot.heightAnchor.constraint(equalToConstant: 16),
        icon.centerXAnchor.constraint(equalTo: slot.centerXAnchor),
        icon.centerYAnchor.constraint(equalTo: slot.centerYAnchor),
      ])
      row.addArrangedSubview(slot)
    }
    row.addArrangedSubview(main)
    if busy {
      let spinner = UIActivityIndicatorView(style: .medium)
      spinner.color = Palette.textSecondary
      spinner.startAnimating()
      spinner.keepWidth()
      row.addArrangedSubview(spinner)
    }
    if let action {
      let word = TextLabel(action, size: 15, color: onPress == nil ? Palette.textMuted : Palette.accentBlue)
      word.setContentCompressionResistancePriority(.required, for: .horizontal)
      row.addArrangedSubview(word)
    }
    if let selected {
      let check = LucideView(.check, size: 17, strokeWidth: 2.4, color: Palette.textPrimary)
      check.alpha = selected ? 1 : 0
      row.addArrangedSubview(check)
    }
    addSubview(row)
    row.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.lg),
      row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Spacing.lg),
      row.topAnchor.constraint(equalTo: topAnchor, constant: Spacing.sm),
      row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Spacing.sm),
      heightAnchor.constraint(greaterThanOrEqualToConstant: twoLine ? 60 : 48),
    ])
    self.onPress = onPress
    isUserInteractionEnabled = onPress != nil
    onPressedChange = { [weak self] pressed in self?.backgroundColor = pressed ? Palette.translucentFill : nil }
    isAccessibilityElement = true
    accessibilityLabel = title
    accessibilityValue = [subtitle, signedOut ? signedOutWord : nil, action].compactMap { $0 }.joined(separator: ", ")
    accessibilityTraits = selected == true ? [.button, .selected] : .button
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// The blue row that ends a group and adds to it.
private final class AccountAddRow: PressableControl {
  init(title: String, onPress: @escaping () -> Void) {
    super.init(frame: .zero)
    let row = UIStackView(arrangedSubviews: [
      LucideView(.plus, size: 17, color: Palette.accentBlue), TextLabel(title, size: 15, color: Palette.accentBlue), UIView(),
    ])
    row.alignment = .center
    row.spacing = Spacing.sm
    row.isUserInteractionEnabled = false
    addSubview(row)
    row.pin(to: self, insets: UIEdgeInsets(top: 0, left: Spacing.lg, bottom: 0, right: Spacing.lg))
    heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
    self.onPress = onPress
    onPressedChange = { [weak self] pressed in self?.backgroundColor = pressed ? Palette.translucentFill : nil }
    isAccessibilityElement = true
    accessibilityLabel = title
    accessibilityTraits = .button
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// Codex's earned resets (CodexResetCreditAction.tsx): how many, when they run out, whose, and the button.
private final class ResetCreditRow: UIView {
  init(
    credits: ResetCredits, scope: CodexResetScope, identity: String?, resetting: Bool, enabled: Bool, now: Double,
    onUse: @escaping (UIView) -> Void
  ) {
    super.init(frame: .zero)
    let title = String.localizedStringWithFormat(
      String(localized: "components.codexResetCredit.available", defaultValue: "%1$lld resets available"), credits.count)
    let owner: String =
      switch (identity, scope.target.wslDistro) {
      case (let identity?, nil):
        String(format: String(localized: "components.useCodexResetCreditAction.hostAccount", defaultValue: "%1$@ on the host"), identity)
      case (let identity?, let distro?):
        String(
          format: String(localized: "components.useCodexResetCreditAction.wslAccount", defaultValue: "%1$@ on WSL %2$@"), identity, distro)
      default:
        String(
          localized: "components.useCodexResetCreditAction.hostSelectedAccount", defaultValue: "the selected managed account on the host")
      }
    let expiry = credits.nextExpiresAt.map { Self.expiry($0 - now, count: credits.count) }
    let main = UIStackView(arrangedSubviews: [
      TextLabel(title, size: 15, weight: .medium),
      TextLabel([expiry, owner].compactMap { $0 }.joined(separator: " · "), size: 13, color: Palette.textSecondary, lines: 2),
    ])
    main.axis = .vertical
    main.spacing = 2
    var configuration = UIButton.Configuration.glass()
    configuration.title =
      resetting
      ? String(localized: "components.codexResetCreditAction.resetting", defaultValue: "Resetting…")
      : String(localized: "components.codexResetCreditAction.useReset", defaultValue: "Use reset")
    configuration.titleTextAttributesTransformer = .init { attributes in
      var attributes = attributes
      attributes.font = .systemFont(ofSize: 14, weight: .medium)
      return attributes
    }
    configuration.image = Lucide.rotateCcw.image(size: 14)
    configuration.imagePadding = 6
    configuration.showsActivityIndicator = resetting
    configuration.buttonSize = .small
    let button = UIButton(configuration: configuration)
    button.isEnabled = enabled && !resetting
    button.addAction(UIAction { [weak button] _ in if let button { onUse(button) } }, for: .touchUpInside)
    button.setContentCompressionResistancePriority(.required, for: .horizontal)
    button.setContentHuggingPriority(.required, for: .horizontal)
    let row = UIStackView(arrangedSubviews: [main, button])
    row.alignment = .center
    row.spacing = Spacing.md
    addSubview(row)
    row.pin(to: self, insets: UIEdgeInsets(top: Spacing.sm, left: Spacing.lg, bottom: Spacing.sm, right: Spacing.lg))
    heightAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private static func expiry(_ milliseconds: Double, count: Int) -> String {
    let single = count == 1
    guard milliseconds > 0 else {
      return single
        ? String(localized: "components.codexResetCredit.expiryNowSingle", defaultValue: "Expires now")
        : String(localized: "components.codexResetCredit.expiryNowMultiple", defaultValue: "Next expires now")
    }
    let minutes = Int(milliseconds / 60_000)
    let (days, hours, rest) = (minutes / 1_440, minutes / 60 % 24, minutes % 60)
    if minutes < 60 {
      return String(
        format: single
          ? String(localized: "components.codexResetCredit.expiryMinutesSingle", defaultValue: "Expires in %1$@m")
          : String(localized: "components.codexResetCredit.expiryMinutesMultiple", defaultValue: "Next expires in %1$@m"), "\(minutes)")
    }
    if days == 0, rest == 0 {
      return String(
        format: single
          ? String(localized: "components.codexResetCredit.expiryHoursSingle", defaultValue: "Expires in %1$@h")
          : String(localized: "components.codexResetCredit.expiryHoursMultiple", defaultValue: "Next expires in %1$@h"), "\(hours)")
    }
    if hours == 0, days > 0 {
      return String(
        format: single
          ? String(localized: "components.codexResetCredit.expiryDaysSingle", defaultValue: "Expires in %1$@d")
          : String(localized: "components.codexResetCredit.expiryDaysMultiple", defaultValue: "Next expires in %1$@d"), "\(days)")
    }
    if days == 0 {
      return String(
        format: single
          ? String(localized: "components.codexResetCredit.expiryHoursMinutesSingle", defaultValue: "Expires in %1$@h %2$@m")
          : String(localized: "components.codexResetCredit.expiryHoursMinutesMultiple", defaultValue: "Next expires in %1$@h %2$@m"),
        "\(hours)", "\(rest)")
    }
    return String(
      format: single
        ? String(localized: "components.codexResetCredit.expiryDaysHoursSingle", defaultValue: "Expires in %1$@d %2$@h")
        : String(localized: "components.codexResetCredit.expiryDaysHoursMultiple", defaultValue: "Next expires in %1$@d %2$@h"),
      "\(days)", "\(hours)")
  }
}

/// Money paid ahead (ProviderBalanceRows.tsx): the total per currency, and how much of it was bought or given.
final class PrepaidBalanceView: UIStackView {
  init(_ balance: PrepaidBalance) {
    super.init(frame: .zero)
    axis = .vertical
    spacing = Spacing.xs
    let insufficient = String(localized: "accounts.usage.insufficientBalance", defaultValue: "Insufficient balance for API calls")
    guard !balance.entries.isEmpty else {
      let text = balance.available ? String(localized: "accounts.usage.noBalanceReported", defaultValue: "No balance reported") : insufficient
      addArrangedSubview(TextLabel(text, size: Typography.metaSize, color: Palette.textMuted, lines: 0))
      return
    }
    for entry in balance.entries {
      let name =
        balance.entries.count > 1
        ? String(format: String(localized: "accounts.usage.currencyBalance", defaultValue: "Balance (%1$@)"), entry.currency)
        : String(localized: "accounts.usage.balance", defaultValue: "Balance")
      let total = TextLabel(UsageCopy.currency(entry.total, entry.currency), size: 15, weight: .semibold, tabular: true)
      let row = UIStackView(arrangedSubviews: [TextLabel(name, size: Typography.metaSize, color: Palette.textSecondary), UIView(), total])
      row.alignment = .firstBaseline
      addArrangedSubview(row)
      addArrangedSubview(
        TextLabel(
          String(
            format: String(localized: "accounts.usage.balanceBreakdown", defaultValue: "Topped up %1$@ · Granted %2$@"),
            UsageCopy.currency(entry.toppedUp, entry.currency), UsageCopy.currency(entry.granted, entry.currency)),
          size: Typography.metaSize, color: Palette.textMuted, lines: 0, tabular: true))
    }
    if !balance.available {
      addArrangedSubview(TextLabel(insufficient, size: Typography.metaSize, color: Palette.statusAmber, lines: 0))
    }
  }

  required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// A provider's usage windows (ProviderUsageWindows.tsx): two to a line, a named pool on its own.
final class UsageWindowsView: UIStackView {
  /// The bars, a prepaid provider's balance, or nil when there is nothing to draw: an empty stack breaks its row.
  static func make(usage: ProviderUsage?, fetching: Bool?, showsEmpty: Bool, now: Double) -> UIView? {
    let sections = ProviderUsage.sections(of: usage, showsEmpty: showsEmpty)
    guard sections.isEmpty else {
      // getUsageBarState: an idle or fetching reading still loads its empty windows.
      let loading = fetching ?? (usage?.status == "fetching" || usage?.status == "idle")
      return UsageWindowsView(sections: sections, loading: loading, now: now)
    }
    return usage?.prepaidBalance.map(PrepaidBalanceView.init)
  }

  private init(sections: [UsageSection], loading: Bool, now: Double) {
    super.init(frame: .zero)
    axis = .vertical
    spacing = Spacing.sm

    // Two narrow windows share a line; a wide one, or the odd one out, takes a line to itself.
    var line: [UIView] = []
    func flush() {
      guard !line.isEmpty else { return }
      let row = UIStackView(arrangedSubviews: line)
      row.alignment = .top
      row.distribution = .fillEqually
      row.spacing = Spacing.md
      addArrangedSubview(row)
      line = []
    }
    for section in sections {
      let bar = UsageBarView(
        label: UsageCopy.label(section.label), window: section.window, loading: loading && section.window == nil, wide: section.isPool,
        now: now)
      if section.isPool {
        flush()
        line = [bar]
        flush()
      } else {
        line.append(bar)
        if line.count == 2 { flush() }
      }
    }
    flush()
  }

  required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// One window (accounts/usage/UsageBar.tsx): the label, a 6 pt track filled by the shown percent in its
/// consumption colour, the value, and the reset countdown under the track.
private final class UsageBarView: UIView {
  init(label: String, window: UsageWindow?, loading: Bool, wide: Bool, now: Double) {
    super.init(frame: .zero)
    let display = UsagePercentageDisplay.current
    let used = window.map { min(100, max(0, $0.usedPercent.rounded())) }
    let shown = used.map { display == .used ? $0 : 100 - $0 }
    let name = TextLabel(label, size: Typography.metaSize, color: Palette.textMuted, lines: 1)
    let track = UIView()
    track.translatesAutoresizingMaskIntoConstraints = false
    track.backgroundColor = Palette.bgRaised
    track.layer.cornerRadius = 3
    track.clipsToBounds = true
    let fill = UIView()
    fill.translatesAutoresizingMaskIntoConstraints = false
    fill.layer.cornerRadius = 3
    // Green under 60, amber under 80, red from 80; the colour follows what is used either way.
    fill.backgroundColor =
      used.map { $0 >= 80 ? Palette.statusRed : $0 >= 60 ? Palette.statusAmber : Palette.statusGreen } ?? Palette.textMuted
    track.addSubview(fill)
    let value: UIView
    if loading {
      let spinner = UIActivityIndicatorView(style: .medium)
      spinner.color = Palette.textSecondary
      spinner.startAnimating()
      spinner.transform = CGAffineTransform(scaleX: 0.7, y: 0.7)
      value = spinner
    } else {
      let text =
        shown.map {
          display == .remaining
            ? String(format: String(localized: "accounts.usage.percentLeft", defaultValue: "%1$@%% left"), "\(Int($0))")
            : "\(Int($0))%"
        } ?? "—"
      value = TextLabel(text, size: Typography.metaSize, color: Palette.textSecondary, alignment: .right, tabular: true)
    }
    value.translatesAutoresizingMaskIntoConstraints = false
    let bar = UIView()
    bar.translatesAutoresizingMaskIntoConstraints = false
    bar.addSubview(track)
    bar.addSubview(value)
    // The countdown in desktop's English (formatResetCountdown), as the official page shows it.
    let reset = window?.resetsAt.map { TextLabel(Self.countdown($0 - now), size: Typography.metaSize, color: Palette.textMuted) }
    for view in [name, bar] + (reset.map { [$0] } ?? []) as [UIView] { addSubview(view) }

    NSLayoutConstraint.activate([
      track.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
      track.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
      track.heightAnchor.constraint(equalToConstant: 6),
      track.trailingAnchor.constraint(equalTo: value.leadingAnchor, constant: -Spacing.xs),
      value.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
      value.topAnchor.constraint(equalTo: bar.topAnchor),
      value.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
      value.widthAnchor.constraint(greaterThanOrEqualToConstant: 36),
      fill.leadingAnchor.constraint(equalTo: track.leadingAnchor),
      fill.topAnchor.constraint(equalTo: track.topAnchor),
      fill.bottomAnchor.constraint(equalTo: track.bottomAnchor),
      fill.widthAnchor.constraint(equalTo: track.widthAnchor, multiplier: max(0.0001, (shown ?? 0) / 100)),
      bar.trailingAnchor.constraint(equalTo: trailingAnchor),
      name.leadingAnchor.constraint(equalTo: leadingAnchor),
    ])
    if wide {
      // A long pool name sits on its own line above the track.
      NSLayoutConstraint.activate([
        name.topAnchor.constraint(equalTo: topAnchor),
        name.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
        bar.leadingAnchor.constraint(equalTo: leadingAnchor),
        bar.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 2),
      ])
    } else {
      name.setContentHuggingPriority(.required, for: .horizontal)
      name.setContentCompressionResistancePriority(.required, for: .horizontal)
      NSLayoutConstraint.activate([
        name.widthAnchor.constraint(greaterThanOrEqualToConstant: 22),
        name.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        bar.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: Spacing.xs),
        bar.topAnchor.constraint(equalTo: topAnchor),
      ])
    }
    if let reset {
      NSLayoutConstraint.activate([
        reset.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
        reset.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
        reset.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 2),
        reset.bottomAnchor.constraint(equalTo: bottomAnchor),
      ])
    } else {
      bar.bottomAnchor.constraint(equalTo: bottomAnchor).isActive = true
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// "3 小时 54 分钟后重置", whole units rounded down, in the same words as the usage tab.
  private static func countdown(_ milliseconds: Double) -> String {
    let minutes = max(0, Int(milliseconds / 60_000))
    guard minutes >= 60 else {
      return String(format: String(localized: "orcaios.usage.resetsInMinutes", defaultValue: "Resets in %1$@m"), "\(minutes)")
    }
    guard minutes >= 24 * 60 else {
      return String(
        format: String(localized: "orcaios.usage.resetsInHours", defaultValue: "Resets in %1$@h %2$@m"), "\(minutes / 60)",
        "\(minutes % 60)")
    }
    return String(
      format: String(localized: "orcaios.usage.resetsInDays", defaultValue: "Resets in %1$@d %2$@h"), "\(minutes / (24 * 60))",
      "\(minutes / 60 % 24)")
  }
}

/// Accounts before its first read (MobileAccountsLoadState.tsx): connecting or loading with a spinner, offline,
/// re-pair, or a failed read with Retry.
private final class AccountsStateView: UIStackView {
  var onAction: (() -> Void)?
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let icon = LucideView(.circleAlert, size: 28, color: Palette.textMuted)
  private let title = TextLabel(size: 16, weight: .semibold, alignment: .center, lines: 0)
  private let message = TextLabel(size: Typography.bodySize, color: Palette.textSecondary, lineHeight: 20, alignment: .center, lines: 0)
  private let button = AccountsButton()

  init() {
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    axis = .vertical
    alignment = .center
    spacing = Spacing.sm
    spinner.color = Palette.textSecondary
    for view in [spinner, icon, title, message, button] as [UIView] { addArrangedSubview(view) }
    setCustomSpacing(Spacing.md, after: spinner)
    setCustomSpacing(Spacing.md, after: icon)
    setCustomSpacing(Spacing.lg, after: message)
    button.onPress = { [weak self] in self?.onAction?() }
  }

  required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func show(loading: Bool = false, icon: Lucide? = nil, title: String, message: String? = nil, action: String? = nil) {
    spinner.isHidden = !loading
    if loading { spinner.startAnimating() } else { spinner.stopAnimating() }
    self.icon.isHidden = icon == nil
    if let icon { self.icon.icon = icon }
    self.title.text = title
    self.message.text = message
    self.message.isHidden = message == nil
    button.isHidden = action == nil
    button.label = action ?? ""
  }
}
