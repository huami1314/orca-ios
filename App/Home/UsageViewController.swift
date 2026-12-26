import OrcaCore
import UIKit

/// The Usage tab (home/tabs/MobileHomeUsageTab.tsx): the stats of every computer added up, then each agent login
/// on one computer with its limits.
final class UsageViewController: UIViewController {
  private let model = AppModel.shared
  private let host = HomeTabHost(tab: .usage, menuTitle: String(localized: "home.usage.showUsageFor", defaultValue: "Show usage for"))
  private let scroll = UIScrollView()
  private let stack = UIStackView()
  /// Each computer's last stats this launch: one that fails to answer keeps what it said before.
  private var statsByHost: [PairedHost.ID: StatsSummary] = [:]
  /// The connection each computer's stats were last read on.
  private var statsReadAt: [PairedHost.ID: Date] = [:]
  private var session: HostSession?
  private var accounts: AccountsSnapshot?
  private var updates: Task<Void, Never>?
  private var refreshing: PairedHost.ID?
  private var clock: Timer?
  private var refreshItem: UIBarButtonItem!

  override func viewDidLoad() {
    super.viewDidLoad()
    NotificationCenter.default.addObserver(forName: UsagePercentageDisplay.changed, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.render() }
    }
    title = HomeTab.usage.title
    view.backgroundColor = Palette.bgBase
    navigationItem.largeTitleDisplayMode = .inline
    refreshItem = UIBarButtonItem(
      image: Lucide.refreshCw.image(size: 20, strokeWidth: 2), primaryAction: UIAction { [weak self] _ in self?.refresh() })
    refreshItem.accessibilityLabel = String(localized: "home.usage.refresh", defaultValue: "Refresh usage")
    navigationItem.rightBarButtonItem = refreshItem

    scroll.alwaysBounceVertical = true
    scroll.refreshControl = UIRefreshControl(frame: .zero, primaryAction: UIAction { [weak self] _ in self?.refresh() })
    view.addSubview(scroll)
    scroll.pin(to: view)
    stack.axis = .vertical
    stack.spacing = 0
    stack.alignment = .fill
    stack.translatesAutoresizingMaskIntoConstraints = false
    scroll.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: Spacing.xs),
      stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: Spacing.lg),
      stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -Spacing.lg),
      stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -Spacing.xl),
    ])
    host.onPick = { [weak self] in self?.setNeedsUpdateProperties() }
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    // Resets count down by the minute between the desktop's own pushes.
    clock = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.render() }
    }
    render()
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    clock?.invalidate()
  }

  isolated deinit { updates?.cancel() }

  override func updateProperties() {
    super.updateProperties()
    let next = host.session()
    if next !== session {
      updates?.cancel()
      updates = nil
      accounts = nil
      session = next
    }
    if connected {
      follow()
    } else {
      // Every number is of the connection it came over.
      accounts = nil
    }
    readStats()
    render()
  }

  private var connected: Bool { session?.connectionState == .connected }

  private func readStats() {
    for host in model.orderedHosts {
      // As it last said, until it is reached.
      if statsReadAt[host.id] == nil, statsByHost[host.id] == nil, let kept = model.session(for: host.id)?.api.kept("stats") {
        Task {
          guard let stats = try? await kept.stats(), statsByHost[host.id] == nil else { return }
          statsByHost[host.id] = stats
          render()
        }
      }
      guard let session = model.session(for: host.id), session.connectionState == .connected, let connectedAt = session.lastConnectedAt,
        statsReadAt[host.id] != connectedAt
      else { continue }
      statsReadAt[host.id] = connectedAt
      let api = session.api
      Task {
        guard let stats = try? await api.keeping("stats").stats() else { return }
        statsByHost[host.id] = stats
        render()
      }
    }
  }

  /// Follows the computer's readings; the subscription outlives a reconnect. One without it is read once.
  private func follow() {
    guard updates == nil, let session else { return }
    let api = session.api
    updates = Task { [weak self] in
      do {
        for try await update in await api.accountUpdates() {
          guard let self, self.session === session else { return }
          switch update {
          case .snapshot(let next):
            accounts = connected ? next : nil
            UsageWidgetFeed.shared.take(next, from: session)
          case .invalid, .failed: accounts = await read(session)
          }
          render()
        }
        self?.updates = nil
      } catch {
        guard let self, !Task.isCancelled, self.session === session else { return }
        accounts = await read(session)
        updates = nil
        render()
      }
    }
  }

  private func read(_ session: HostSession) async -> AccountsSnapshot? {
    guard let next = try? await session.api.accounts() else { return nil }
    UsageWidgetFeed.shared.take(next, from: session)
    return next
  }

  private func refresh() {
    guard let session, connected, refreshing != session.host.id else {
      scroll.refreshControl?.endRefreshing()
      return
    }
    let id = session.host.id
    let api = session.api
    let shown = accounts.map { HomeUsage($0).providers.map(\.id) } ?? []
    refreshing = id
    statsReadAt[id] = nil
    readStats()
    refreshItem.isEnabled = false
    Task {
      // The new numbers come over the stream; a failed refresh leaves what is on screen.
      try? await api.refreshUsage(of: shown)
      if refreshing == id { refreshing = nil }
      scroll.refreshControl?.endRefreshing()
      render()
    }
    // A quick refresh shows no spinner.
    Task {
      try? await Task.sleep(for: .milliseconds(300))
      showRefreshing()
    }
  }

  private func showRefreshing() {
    let busy = refreshing != nil && refreshing == session?.host.id
    refreshItem.isEnabled = connected && !busy
    guard busy, scroll.refreshControl?.isRefreshing != true else {
      navigationItem.rightBarButtonItem = refreshItem
      return
    }
    guard navigationItem.rightBarButtonItem === refreshItem else { return }
    let spinner = UIActivityIndicatorView(style: .medium)
    spinner.startAnimating()
    navigationItem.rightBarButtonItem = UIBarButtonItem(customView: spinner)
  }

  private func render() {
    if refreshing != session?.host.id || refreshing == nil { showRefreshing() }
    stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
    if session != nil { addHostPicker() }
    let paired = Set(model.orderedHosts.map(\.id))
    if let total = StatsSummary.total(statsByHost.filter { paired.contains($0.key) }.map(\.value)) {
      stack.addArrangedSubview(heading(String(localized: "home.stats.heading", defaultValue: "Your stats"), aside: nil, top: 20))
      stack.addArrangedSubview(StatsCard(stats: total))
    }
    guard let session else {
      if model.loaded {
        addEmpty(String(localized: "home.usage.pairComputer", defaultValue: "Pair a computer to see agent account usage."))
      }
      return
    }
    guard connected || HomeListState.isReaching(session) else {
      return addEmpty(
        String(
          format: String(localized: "home.usage.connectDesktop", defaultValue: "Connect %1$@ to see agent account usage."), session.name))
    }
    guard let usage = accounts.map(HomeUsage.init) else {
      return addState(
        HomeListState.view(String(localized: "accounts.screen.loadingAccounts", defaultValue: "Loading accounts…"), loading: true))
    }
    guard !usage.isEmpty else {
      return addEmpty(
        String(
          localized: "home.usage.addAccountsOnComputer",
          defaultValue: "Add accounts in Orca on your computer, in Settings → Accounts."))
    }
    let now = Date().timeIntervalSince1970 * 1000
    for provider in usage.providers {
      stack.addArrangedSubview(heading(UsageCopy.providerName(provider.id), aside: Self.updated(provider.updatedAt), top: 20))
      let accounts = provider.logins.compactMap(\.account)
      addGroup(
        provider.logins.map { login in
          UsageCard(login: login, provider: provider.id, among: accounts, now: now)
        })
    }
    if !usage.others.isEmpty {
      let title =
        usage.providers.isEmpty
        ? String(localized: "home.tabs.agents", defaultValue: "Agents")
        : String(localized: "accounts.screen.otherAgents", defaultValue: "Other agents")
      stack.addArrangedSubview(heading(title, aside: nil, top: 20))
      addGroup(usage.others.map { UsageCard(other: $0, updated: Self.updated($0.updatedAt), now: now) })
    }
  }

  private func addState(_ state: UIView) {
    state.heightAnchor.constraint(greaterThanOrEqualToConstant: 280).isActive = true
    stack.addArrangedSubview(state)
  }

  private func addEmpty(_ message: String) {
    addState(HomeListState.view(String(localized: "home.usage.emptyTitle", defaultValue: "No usage yet"), message))
  }

  /// Cards on one panel with hairlines between; each opens the computer's accounts.
  private func addGroup(_ cards: [UsageCard]) {
    let group = UIStackView()
    group.axis = .vertical
    group.backgroundColor = Palette.bgPanel
    group.layer.cornerRadius = Radius.surface
    group.layer.cornerCurve = .continuous
    group.clipsToBounds = true
    for (index, card) in cards.enumerated() {
      if index > 0 { group.addArrangedSubview(Hairline()) }
      card.onPress = { [weak self] in
        guard let self, let session else { return }
        Haptics.select()
        navigationController?.pushViewController(HostAccountsViewController(session: session), animated: true)
      }
      group.addArrangedSubview(card)
    }
    stack.addArrangedSubview(group)
  }

  private static func updated(_ at: Double?) -> String? {
    guard let at, at > 0 else { return nil }
    guard Date().timeIntervalSince1970 - at / 1000 >= 60 else {
      return String(localized: "home.usage.updatedJustNow", defaultValue: "Updated just now")
    }
    return String(format: String(localized: "home.usage.updatedAgo", defaultValue: "Updated %1$@ ago"), RelativeTime.short(at) ?? "")
  }

  private func addHostPicker() {
    let hostRow = UIView()
    hostRow.addSubview(host.button)
    host.button.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      host.button.leadingAnchor.constraint(equalTo: hostRow.leadingAnchor),
      host.button.topAnchor.constraint(equalTo: hostRow.topAnchor),
      host.button.bottomAnchor.constraint(equalTo: hostRow.bottomAnchor),
    ])
    stack.addArrangedSubview(hostRow)
  }

  private func heading(_ text: String, aside: String?, top: CGFloat) -> UIView {
    let row = UIView()
    // home-list-styles.ts sectionHeading: 15 pt semibold, 7 pt above its group.
    let label = TextLabel(text, size: 15, weight: .semibold)
    row.addSubview(label)
    var constraints = [
      label.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: Spacing.xs),
      label.topAnchor.constraint(equalTo: row.topAnchor, constant: top),
      label.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -7),
    ]
    if let aside {
      let note = TextLabel(aside, size: 14, color: Palette.textMuted)
      row.addSubview(note)
      constraints += [
        note.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -Spacing.xs),
        note.firstBaselineAnchor.constraint(equalTo: label.firstBaselineAnchor),
      ]
    }
    NSLayoutConstraint.activate(constraints)
    return row
  }
}

/// Agents spawned · Agent time · PRs created, in three cells with hairlines between.
private final class StatsCard: UIView {
  init(stats: StatsSummary?) {
    super.init(frame: .zero)
    backgroundColor = Palette.bgPanel
    layer.cornerRadius = Radius.surface
    // home/MobileHomeStats.tsx: minutes, then hours, then days.
    let minutes = Int((stats?.agentTimeMs ?? 0) / 60_000)
    let time: String =
      minutes >= 24 * 60
      ? String(format: String(localized: "home.stats.days", defaultValue: "%1$@ d"), "\(minutes / (24 * 60))")
      : minutes >= 60
        ? String(format: String(localized: "home.stats.hours", defaultValue: "%1$@ h"), "\(minutes / 60)")
        : String(format: String(localized: "home.stats.minutes", defaultValue: "%1$@ min"), "\(minutes)")
    let cells: [(String, String)] = [
      (stats?.agentsSpawned.map { $0.formatted() } ?? "–", String(localized: "home.stats.agentsSpawned", defaultValue: "Agents spawned")),
      (stats?.agentTimeMs == nil ? "–" : time, String(localized: "home.stats.agentTime", defaultValue: "Agent time")),
      (stats?.prsCreated.map { $0.formatted() } ?? "–", String(localized: "home.stats.prsCreated", defaultValue: "PRs created")),
    ]
    let row = UIStackView()
    row.distribution = .fillEqually
    row.translatesAutoresizingMaskIntoConstraints = false
    addSubview(row)
    row.pin(to: self)
    for (index, (value, label)) in cells.enumerated() {
      let cell = UIView()
      // MobileHomeStats.tsx: a 20/25 semibold value over a 13/17 label, 13 pt above and 12 below.
      let number = TextLabel(
        value, size: 20, weight: .semibold, lineHeight: 25, letterSpacing: -0.2, alignment: .center, tabular: true)
      let caption = TextLabel(label, size: 13, color: Palette.textSecondary, lineHeight: 17, alignment: .center)
      cell.addSubview(number)
      cell.addSubview(caption)
      NSLayoutConstraint.activate([
        number.topAnchor.constraint(equalTo: cell.topAnchor, constant: 13),
        number.centerXAnchor.constraint(equalTo: cell.centerXAnchor),
        caption.topAnchor.constraint(equalTo: number.bottomAnchor, constant: 2),
        caption.centerXAnchor.constraint(equalTo: cell.centerXAnchor),
        caption.leadingAnchor.constraint(greaterThanOrEqualTo: cell.leadingAnchor, constant: Spacing.sm),
        caption.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -12),
      ])
      if index > 0 {
        let line = UIView()
        line.translatesAutoresizingMaskIntoConstraints = false
        line.backgroundColor = Palette.borderSubtle
        cell.addSubview(line)
        NSLayoutConstraint.activate([
          line.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
          line.topAnchor.constraint(equalTo: cell.topAnchor),
          line.bottomAnchor.constraint(equalTo: cell.bottomAnchor),
          line.widthAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
        ])
      }
      row.addArrangedSubview(cell)
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// One login's card (MobileHomeUsageTab.tsx UsageCard), or another agent's: whose it is, then a bar per limit window,
/// a prepaid balance, and what the desktop said when it couldn't read them.
private final class UsageCard: PressableControl {
  convenience init(login: HomeUsage.Login, provider: String, among accounts: [AgentAccount], now: Double) {
    var title = String(localized: "accounts.screen.default", defaultValue: "System default")
    var subtitle: String? = String(localized: "accounts.screen.agentLogin", defaultValue: "Use the agent's own login")
    if let account = login.account {
      title = account.primaryLabel
      let detail = provider == "codex" ? HostAccountsViewController.codexDetail(account, among: accounts) : nil
      subtitle = [title == account.email ? nil : account.email, detail].compactMap { $0 }.joined(separator: " · ")
    }
    self.init(
      agent: provider, title: title, subtitle: subtitle, active: login.active, usage: login.usage,
      sections: login.metered ? ProviderUsage.sections(of: login.usage, showsEmpty: true) : [], fetching: login.fetching,
      showsNote: login.metered, now: now)
  }

  convenience init(other usage: ProviderUsage, updated: String?, now: Double) {
    self.init(
      agent: usage.provider, title: UsageCopy.providerName(usage.provider), subtitle: usage.hasUsageData ? updated : nil, active: false,
      usage: usage, sections: ProviderUsage.sections(of: usage, showsEmpty: false), fetching: usage.status == "fetching", showsNote: true,
      now: now)
  }

  private init(
    agent: String, title: String, subtitle: String?, active: Bool, usage: ProviderUsage?, sections: [UsageSection], fetching: Bool,
    showsNote: Bool, now: Double
  ) {
    super.init(frame: .zero)
    let column = UIStackView()
    column.axis = .vertical
    column.spacing = 6
    column.isUserInteractionEnabled = false
    column.translatesAutoresizingMaskIntoConstraints = false
    addSubview(column)
    // mobile-home-usage-styles.ts: 14 pt above and below, 16 at the sides.
    column.pin(to: self, insets: UIEdgeInsets(top: 14, left: Spacing.lg, bottom: 14, right: Spacing.lg))

    let tile = UIView()
    tile.translatesAutoresizingMaskIntoConstraints = false
    tile.backgroundColor = Palette.bgRaised
    tile.layer.cornerRadius = Radius.tile
    let icon = UIImageView(image: AgentMark.menuImage(for: agent, size: 16))
    icon.tintColor = Palette.textSecondary
    icon.translatesAutoresizingMaskIntoConstraints = false
    tile.addSubview(icon)
    let name = TextLabel(title, size: 16, lineHeight: 22, lines: 1)
    name.lineBreakMode = title.contains("@") ? .byTruncatingMiddle : .byTruncatingTail
    let names = UIStackView(arrangedSubviews: [name])
    names.axis = .vertical
    names.spacing = 1
    if let subtitle, !subtitle.isEmpty {
      names.addArrangedSubview(TextLabel(subtitle, size: 13, color: Palette.textSecondary, lineHeight: 17, lines: 1))
    }
    let header = UIStackView(arrangedSubviews: [tile, names])
    header.alignment = .center
    header.spacing = 10
    let activeWord = String(localized: "home.usage.active", defaultValue: "Active")
    if active { header.addArrangedSubview(PaddedLabel(activeWord)) }
    NSLayoutConstraint.activate([
      tile.widthAnchor.constraint(equalToConstant: 28), tile.heightAnchor.constraint(equalToConstant: 28),
      icon.centerXAnchor.constraint(equalTo: tile.centerXAnchor), icon.centerYAnchor.constraint(equalTo: tile.centerYAnchor),
    ])
    column.addArrangedSubview(header)
    // The head's 4 pt below it and the first meter's own 6 above.
    column.setCustomSpacing(10, after: header)

    for section in sections {
      column.addArrangedSubview(
        UsageBarRow(
          label: UsageCopy.label(section.label), window: section.window, loading: fetching && section.window == nil, named: section.isPool,
          now: now))
    }
    if sections.isEmpty, let balance = usage?.prepaidBalance { column.addArrangedSubview(PrepaidBalanceView(balance)) }
    if showsNote, let note = usage.flatMap({ UsageCopy.note(for: $0) }) {
      let text = [usage.flatMap(UsageCopy.earlierReading), note.label, note.message].compactMap { $0 }.joined(separator: "\n")
      column.addArrangedSubview(TextLabel(text, size: 13, color: Palette.textSecondary, lineHeight: 18, lines: 0))
    }
    onPressedChange = { [weak self] pressed in self?.backgroundColor = pressed ? Palette.translucentFill : nil }
    isAccessibilityElement = true
    accessibilityTraits = .button
    accessibilityLabel = [title, subtitle, active ? activeWord : nil].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    accessibilityValue = sections.compactMap { section in
      section.window.map { "\(UsageCopy.label(section.label)) \(UsageBarRow.value($0))" }
    }.joined(separator: ", ")
    accessibilityHint = String(localized: "home.usage.openComputerAccountsHint", defaultValue: "Opens this computer’s accounts")
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// A limit window (accounts/usage/UsageBar.tsx): its name, the bar coloured by how much is used, the percent,
/// and when it resets. A pool's own name (`named`) is too long for the label column and goes on a line above.
private final class UsageBarRow: UIView {
  init(label: String, window: UsageWindow?, loading: Bool, named: Bool, now: Double) {
    super.init(frame: .zero)
    // mobile-home-usage-styles.ts meter: a 26 pt 13 pt label, a 6 pt track 10 pt either side, a 13 pt value,
    // the reset 12 pt under the track.
    let title = TextLabel(named ? label : nil, size: 13, color: Palette.textSecondary, lines: 1)
    title.lineBreakMode = .byTruncatingTail
    let name = TextLabel(named ? nil : label, size: 13, color: Palette.textSecondary, lines: 1)
    name.setContentHuggingPriority(.required, for: .horizontal)
    name.setContentCompressionResistancePriority(.required, for: .horizontal)
    name.adjustsFontSizeToFitWidth = true
    name.minimumScaleFactor = 0.7
    let track = UIView()
    track.translatesAutoresizingMaskIntoConstraints = false
    track.backgroundColor = Palette.translucentFill
    track.layer.cornerRadius = 3
    track.clipsToBounds = true
    let fill = UIView()
    fill.translatesAutoresizingMaskIntoConstraints = false
    fill.layer.cornerRadius = 3
    // UsageBar.tsx: rounded and clamped first, then green under 60, amber under 80, red from 80.
    let used = window.map(Self.used) ?? 0
    fill.backgroundColor = used >= 80 ? Palette.statusRed : used >= 60 ? Palette.statusAmber : Palette.statusGreen
    track.addSubview(fill)
    let percent = TextLabel(window.map(Self.value) ?? (loading ? " " : "—"), size: 13, alignment: .right, tabular: true)
    if window == nil { percent.textColor = Palette.textMuted }
    let reset = TextLabel(window.map { Self.resetText($0, now: now) }, size: 12, color: Palette.textMuted)
    for view in [title, name, track, percent, reset] as [UIView] { addSubview(view) }
    NSLayoutConstraint.activate([
      title.leadingAnchor.constraint(equalTo: leadingAnchor),
      title.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
      title.topAnchor.constraint(equalTo: topAnchor),
      name.leadingAnchor.constraint(equalTo: leadingAnchor),
      name.centerYAnchor.constraint(equalTo: percent.centerYAnchor),
      // Longer window names push the track in rather than being cut.
      named ? name.widthAnchor.constraint(equalToConstant: 0) : name.widthAnchor.constraint(greaterThanOrEqualToConstant: 26),
      track.leadingAnchor.constraint(equalTo: leadingAnchor, constant: named ? 0 : 36),
      track.centerYAnchor.constraint(equalTo: percent.centerYAnchor),
      track.heightAnchor.constraint(equalToConstant: 6),
      track.trailingAnchor.constraint(equalTo: percent.leadingAnchor, constant: -10),
      percent.trailingAnchor.constraint(equalTo: trailingAnchor),
      named ? percent.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4) : percent.topAnchor.constraint(equalTo: topAnchor),
      percent.widthAnchor.constraint(greaterThanOrEqualToConstant: 40),
      fill.leadingAnchor.constraint(equalTo: track.leadingAnchor),
      fill.topAnchor.constraint(equalTo: track.topAnchor),
      fill.bottomAnchor.constraint(equalTo: track.bottomAnchor),
      fill.widthAnchor.constraint(equalTo: track.widthAnchor, multiplier: max(0.001, Self.shown(window) / 100)),
      reset.leadingAnchor.constraint(equalTo: track.leadingAnchor),
      reset.topAnchor.constraint(equalTo: percent.bottomAnchor, constant: 2),
      reset.bottomAnchor.constraint(equalTo: bottomAnchor),
      name.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
    ])
    if loading {
      let spinner = UIActivityIndicatorView(style: .medium)
      spinner.color = Palette.textSecondary
      spinner.transform = CGAffineTransform(scaleX: 0.7, y: 0.7)
      spinner.startAnimating()
      spinner.translatesAutoresizingMaskIntoConstraints = false
      addSubview(spinner)
      NSLayoutConstraint.activate([
        spinner.trailingAnchor.constraint(equalTo: percent.trailingAnchor),
        spinner.centerYAnchor.constraint(equalTo: percent.centerYAnchor),
      ])
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private static func used(_ window: UsageWindow) -> Double { min(100, max(0, window.usedPercent.rounded())) }

  /// Used or left, as Settings › Appearance says; the colour always follows what is used.
  private static func shown(_ window: UsageWindow?) -> Double {
    guard let window else { return 0 }
    return UsagePercentageDisplay.current == .used ? used(window) : 100 - used(window)
  }

  static func value(_ window: UsageWindow) -> String { "\(Int(shown(window)))%" }

  private static func resetText(_ window: UsageWindow, now: Double) -> String {
    // The countdown from resetsAt, as the official bar reads; the host's own wording only without it.
    guard let resetsAt = window.resetsAt else { return window.resetDescription ?? "" }
    let minutes = max(0, Int((resetsAt - now) / 60_000))
    guard minutes >= 60 else {
      return String(format: String(localized: "orcaios.usage.resetsInMinutes", defaultValue: "Resets in %1$@m"), "\(minutes)")
    }
    // A day or more counts days and hours: "6 天 23 小时后重置", not 167 hours.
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

/// A small tinted label pill, as the official In use tag.
final class PaddedLabel: UIView {
  init(_ text: String, color: UIColor = Palette.accentBlue, fill: UIColor = Palette.skillTokenSurface) {
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    backgroundColor = fill
    layer.cornerRadius = 9
    // mobile-home-usage-styles.ts badge: 12 pt, 8 pt at the sides and 2 above and below.
    let label = TextLabel(text, size: 12, color: color)
    addSubview(label)
    label.pin(to: self, insets: UIEdgeInsets(top: 2, left: Spacing.sm, bottom: 2, right: Spacing.sm))
    // The pill has no size of its own; the text's holds it.
    label.setContentHuggingPriority(.required, for: .horizontal)
    label.setContentCompressionResistancePriority(.required, for: .horizontal)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

extension UsageViewController: HostScoped {
  func show(hostId: PairedHost.ID) { host.pick(hostId) }
}
