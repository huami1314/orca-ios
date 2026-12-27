import OrcaCore
import UIKit

/// A workspace's session (session/MobileSessionRouteScreen.tsx): the system navigation bar with the branch
/// as subtitle, the official tab strip, and the active tab's content (a chat for agent sessions).
final class SessionViewController: UIViewController, DetailPage {
  let session: HostSession
  let worktreeId: String
  let strip = SessionTabStrip()
  let content = UIView()
  /// Over the picture in picture window's source, which lies at the very back and spans the screen: all but a chat stops
  /// at the column the system keeps at the side of a folded phone, and the source would show there.
  private let backdrop = UIView()
  private let stripEdge = UIScrollEdgeElementContainerInteraction()
  private(set) var tabs = SessionTabs()
  /// The desktop's own list, before the tabs being closed here are left out of it.
  private var hostTabs = SessionTabs()
  /// Tabs closed here that the desktop may still list: left out of the strip at once, whether or not the
  /// desktop can be reached. `sending` while the close is on its way; `acceptedAt` once the desktop took it.
  private var closing: [String: (sending: Bool, acceptedAt: Date?)] = [:]
  private var sentCloses: Set<String> = []
  private var tabsTask: Task<Void, Never>?
  private(set) var shownTabId: String?
  private var chats: [String: ChatViewController] = [:]
  private(set) var current: UIViewController?
  /// What fills the lower half while the device stands half open like a laptop (App/Duo/SessionShelf.swift).
  let creaseTyping = CreaseTyping()
  let immersion = CreaseImmersion()
  /// The bar made to fade for the composer; the page may have moved to another stack since.
  weak var fadedBar: UINavigationBar?
  private(set) var stripTop: NSLayoutConstraint?
  var pageBottom: NSLayoutConstraint?
  /// The page this is the second pane of (App/Duo/SessionSplit.swift).
  private(set) weak var main: SessionViewController?
  private(set) lazy var split = SessionSplit(page: self)
  /// The page the bars above belong to.
  var page: SessionViewController { main ?? self }
  private(set) var contentSides: (leading: NSLayoutConstraint, trailing: NSLayoutConstraint)?
  private var resolvingPath = false
  private var findingAccount = false
  private var shownTabKind: SessionTab.Kind?
  private var shownTerminalChat: TerminalChatSource?
  /// Terminal tabs switched here between their chat and the terminal, kept on this phone; the rest open as
  /// Settings › Chat UI says.
  var tabViews: [String: Bool] = [:] {
    didSet { if tabViews != oldValue { UserDefaults.standard.set(tabViews.isEmpty ? nil : tabViews, forKey: tabViewsKey) } }
  }
  private var tabViewsKey: String { "orca.tabViews.\(session.host.id.uuidString).\(worktreeId)" }
  /// The tab this phone is on, whatever the desktop shows; nil until the first list, which says where it was.
  private var pickedTabId: String?
  /// A tab asked for that the host hasn't listed yet.
  var pending: PendingTab?
  var pageAwaitingAddress: String?
  var creating = false
  var createFailure: String?
  var newTabAgents: NewTabAgents?
  weak var tabsSheet: SessionTabsSheet?
  /// The pane last open in each split, where a swipe lands.
  var lastPane: [String: String] = [:]
  var titleSwipes: [UISwipeGestureRecognizer] = []
  /// Turns already marked read, by pane.
  var readTurns: [String: Double] = [:]
  private(set) lazy var workerStrip = WorkerAutoCloseStrip(api: session.api)
  private let tabsButton = UIBarButtonItem()
  private let moreButton = UIBarButtonItem()
  /// The new-tab agents are read ahead, and looked for again, once a connection.
  var askedNewTabAgents = false
  var rescannedNewTabAgents = false
  private var stallTask: Task<Void, Never>?
  private var tabsStalled = false
  /// The tab whose terminal was last asked to start.
  private var startedTabId: String?
  private var startTask: Task<Void, Never>?
  private var focusTask: Task<Void, Never>?
  private var terminalGround: UIColor?
  private var groundIsPane = false
  /// One of two on the page.
  private var isPane: Bool { main != nil || split.second != nil }
  private var shownTerminalColors: [String: String]?
  /// The bars wearing the terminal's light or dark, with what each had before.
  private var groundedBars: [(controller: UIViewController, style: UIUserInterfaceStyle)] = []
  private(set) var workspaceVisible = false
  /// The host has answered with its tabs, so none means none rather than not yet.
  private var tabsLoaded = false

  /// The chat to bring to the front once the tabs arrive, as an item or a past session asked.
  private var focusSessionId: String?
  private var focusPaneKey: String?
  /// A row a link names, until its chat is on screen.
  private var landing: (sessionId: String, itemId: String)?
  private static let floatingWorkspaceId = "global-floating-terminal"
  /// A chat the host says it brought back, asked for only once.
  private var revealedSessionId: String?
  private var openTask: Task<Void, Never>?
  /// The title for a workspace the list doesn't carry, such as the Floating Workspace.
  var fallbackTitle: String?
  let terminals: TerminalPanesController

  init(session: HostSession, worktreeId: String, sessionId: String? = nil, paneKey: String? = nil, beside main: SessionViewController? = nil) {
    self.session = session
    self.worktreeId = worktreeId
    self.main = main
    terminals = TerminalPanesController(api: session.api)
    focusSessionId = sessionId
    focusPaneKey = paneKey
    super.init(nibName: nil, bundle: nil)
    hidesBottomBarWhenPushed = true
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  deinit {
    tabsTask?.cancel()
    stallTask?.cancel()
    startTask?.cancel()
    focusTask?.cancel()
  }

  var selector: String { "id:\(worktreeId)" }

  /// The bot whose home this workspace is, if any.
  var bot: Bot? { session.bots.bots.first { $0.homeWorktreeId == worktreeId } }
  private lazy var botTitle = BotTitleView()

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    if main == nil { split.arrange() }
    followCrease()
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    registerForTraitChanges([CreaseTrait.self]) { (self: Self, _) in self.view.setNeedsLayout() }
    if main == nil {
      session.connect()
      LastVisitedWorkspace.record(worktreeId, on: session)
    }
    view.backgroundColor = Palette.bgBase
    backdrop.backgroundColor = Palette.bgBase
    backdrop.frame = view.bounds
    backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(backdrop)
    navigationItem.largeTitleDisplayMode = .never
    // Built as it opens: its toggles read their current state.
    moreButton.image = Lucide.ellipsis.image(size: 20, strokeWidth: 2)
    moreButton.menu = UIMenu(children: [
      UIDeferredMenuElement.uncached { [weak self] completion in completion(self?.split.front.moreMenu().children ?? []) }
    ])
    if bot != nil {
      // A bot's home: its items instead of source control, and its face beside its name.
      let items = UIBarButtonItem(
        image: Lucide.listChecks.image(size: 20, strokeWidth: 2), primaryAction: UIAction { [weak self] _ in self?.openPanel() })
      items.accessibilityLabel = String(localized: "session.header.items", defaultValue: "Items")
      navigationItem.rightBarButtonItems = [moreButton, tabsButton, items]
      navigationItem.titleView = botTitle
    } else {
      let branch = UIBarButtonItem(
        image: Lucide.gitBranch.image(size: 20, strokeWidth: 2), primaryAction: UIAction { [weak self] _ in self?.openSourceControl() })
      branch.accessibilityLabel = String(localized: "session.header.sourceControl", defaultValue: "Source control")
      navigationItem.rightBarButtonItems = [moreButton, tabsButton, branch]
    }

    wireTerminals()
    tabsButton.primaryAction = UIAction { [weak self] _ in self?.openTabs() }
    tabViews = UserDefaults.standard.dictionary(forKey: tabViewsKey) as? [String: Bool] ?? [:]
    strip.onSelect = { [weak self] tab in self?.pick(tab) }
    strip.onClose = { [weak self] tab, source in self?.close(tab, asking: source) }
    strip.onNewTab = { [weak self] in self?.openNewTab() }
    strip.menu = { [weak self] tab, source in (self?.split.shows(tab) ?? self)?.menu(for: tab, at: source) }
    strip.canDrag = { [weak self] in self?.split.canOpen($0) ?? false }
    stripEdge.edge = .top
    if main == nil { strip.addInteraction(stripEdge) }
    content.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(content)
    view.addSubview(strip)
    view.addSubview(workerStrip)
    let stripTop = strip.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor)
    self.stripTop = stripTop
    immersion.onChange = { [weak self] on in self?.showStrip(!on) }
    let sides = (
      // Beside a list the page still spans the screen, under it and under the bar at the side.
      leading: content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      trailing: content.trailingAnchor.constraint(equalTo: view.trailingAnchor)
    )
    contentSides = sides
    NSLayoutConstraint.activate([
      stripTop,
      // Within the safe area: on the outer screen of a folding phone the system keeps a column at one side.
      strip.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
      strip.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
      // Under the bar and the strip: a chat scrolls beneath both and the soft edge fades it.
      content.topAnchor.constraint(equalTo: view.topAnchor),
      sides.leading, sides.trailing,
      content.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      workerStrip.topAnchor.constraint(equalTo: strip.bottomAnchor, constant: Spacing.xs),
      workerStrip.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
    ])
    NotificationCenter.default.addObserver(self, selector: #selector(becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(enteredBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged(_:)), name: .orcaSettingsChanged, object: nil)
    if main != nil {
      // The bars are the first pane's, and so is the reading of tabs.
      showStrip(false)
      workerStrip.isHidden = true
      return
    }
    split.install()
    let api = session.api
    let selector = selector
    if worktreeId != Worktree.floatingId {
      Task {
        guard await !api.activate(worktree: selector) else { return }
        Toast.shared.show(
          String(localized: "session.useStartup.wakeAgents", defaultValue: "Open Orca on the host to wake sleeping agents."),
          seconds: 5)
      }
    }
    session.watchChatStatuses()
    // The tabs this workspace had last time show at once, so its chat opens without waiting for the desktop.
    let tabsCache = FrameCache(name: "tabs-" + session.host.id.uuidString + "-" + worktreeId)
    if let cached = tabsCache.load().last {
      let restored = SessionTabs(cached)
      if !restored.tabs.isEmpty, !restored.removed { apply(restored, cached: true) }
    }
    self.tabsCache = tabsCache
    if current == nil { show(nil) }
    readTabs()
  }

  private var tabsCache: FrameCache?

  /// Follows the workspace's tabs. Asked again by Retry, when the first list is slow to come.
  private func readTabs() {
    let api = session.api
    let selector = selector
    tabsStalled = false
    tabsTask?.cancel()
    tabsTask = Task { [weak self] in
      let subscription = await api.tabs(worktree: selector)
      do {
        for try await frame in subscription.events {
          self?.tabsCache?.record(frame, isSnapshot: true)
          self?.apply(SessionTabs(frame))
        }
      } catch {}
    }
    stallTask?.cancel()
    stallTask = Task { [weak self] in
      guard (try? await Task.sleep(for: .seconds(12))) != nil, let self, !self.tabsLoaded else { return }
      self.tabsStalled = true
      self.refreshBodyState()
    }
  }

  /// The body while no tab shows, or while the tab's terminal hasn't started.
  private var bodyState: SessionStateViewController.State {
    let tab = tabs.tabs.first { $0.id == shownTabId }
    let starts = if case .terminal(nil) = tab?.kind { true } else { false }
    if tab != nil, !starts { return .unsupported }
    let host = session.name
    switch session.connectionState {
    case .connected: break
    case .connecting, .handshaking: return .connecting(host: host)
    default: return .offline(host: host, asOf: tabs.tabs.isEmpty ? nil : tabsCache?.savedAt)
    }
    if let tab { return startStalled ? .terminalStalled : .loadingTerminal(title: tab.plainTitle) }
    guard tabsLoaded else { return tabsStalled ? .tabsStalled : .loadingTabs }
    if creating { return .creating }
    return session.hidesChats ? .chatsHidden(failure: createFailure) : .noTabs(failure: createFailure)
  }

  func refreshBodyState() {
    (current as? SessionStateViewController)?.state = bodyState
  }

  private func bodyAction() {
    switch bodyState {
    case .offline: session.nudge(retryRelay: true)
    case .tabsStalled:
      readTabs()
      refreshBodyState()
    case .terminalStalled:
      startedTabId = nil
      startStalled = false
      refreshBodyState()
      if let tab = tabs.tabs.first(where: { $0.id == shownTabId }) { startTerminal(of: tab) }
    case .noTabs, .chatsHidden: openNewTab()
    default: break
    }
  }

  /// A terminal the host has listed but not started starts once its tab is activated.
  private var startStalled = false
  private func startTerminal(of tab: SessionTab) {
    guard tabsLoaded, session.connectionState == .connected, startedTabId != tab.id else { return }
    startedTabId = tab.id
    startStalled = false
    startTask?.cancel()
    startTask = Task { [weak self, api = session.api, selector] in
      if let next = await api.activateTab(tab.id, leaf: tab.leafId, worktree: selector) { self?.apply(next) }
      // The stream can miss the moment its terminal appears.
      for wait in [300, 900, 10_800] {
        guard (try? await Task.sleep(for: .milliseconds(wait))) != nil, let self, self.shownTabId == tab.id,
          self.tabs.tabs.first(where: { $0.id == tab.id })?.terminalHandle == nil
        else { return }
        if let next = try? await api.listTabs(worktree: selector), !Task.isCancelled { self.apply(next) }
      }
      guard let self, self.shownTabId == tab.id else { return }
      self.startStalled = true
      self.refreshBodyState()
    }
  }

  @objc private func becameActive() {
    markShownRead()
    noteOnScreen()
  }

  @objc private func enteredBackground() { noteOnScreen() }

  @objc private func settingsChanged(_ note: Notification) {
    guard note.object as? String == "openSessionsInChat", let tab = tabs.tabs.first(where: { $0.id == shownTabId }) else { return }
    show(tab)
  }

  /// Only the chat on screen streams its reply word by word.
  private func noteOnScreen() {
    let active = workspaceVisible && UIApplication.shared.applicationState != .background
    for chat in chats.values { chat.model.setOnScreen(active && chat === current) }
  }

  override func updateProperties() {
    super.updateProperties()
    if let active = tabs.tabs.first(where: { $0.id == shownTabId }), active.terminalHandle != nil {
      show(active)
    }
    let worktree = session.worktree(id: worktreeId)
    title = worktree?.displayName ?? fallbackTitle
    let status = HostConnectionPresentation(session)
    // "● 正在工作 · main": what the agent is doing in words, then the branch; offline, the connection's state.
    let state = shownState(worktree)
    let word: String =
      switch state {
      case "working", "monitoring": String(localized: "sidebar.cardSlot.working", defaultValue: "Working")
      case "permission", "waiting", "blocked": String(localized: "workspace.activity.permission", defaultValue: "Needs permission")
      default: String(localized: "bots.row.idle", defaultValue: "Idle")
      }
    let branch = (worktree?.branch ?? "").replacingOccurrences(of: "refs/heads/", with: "")
    let line = ([status.connected ? word : status.label] + (status.connected && !branch.isEmpty ? [branch] : []))
      .joined(separator: " · ")
    let subtitle = NSMutableAttributedString(
      string: "● ",
      attributes: [
        .foregroundColor: status.connected ? AgentStatusDot.color(for: state == "idle" ? "done" : state) : status.dot,
        .font: UIFont.systemFont(ofSize: 11),
      ])
    subtitle.append(NSAttributedString(string: line, attributes: [.foregroundColor: Palette.textSecondary]))
    navigationItem.attributedSubtitle = AttributedString(subtitle)
    if let bot {
      // The title view carries the bot's own line; the branch is the bot's business.
      navigationItem.attributedSubtitle = nil
      botTitle.show(bot: bot, status: BotRowText.statusWord(bot, home: worktree), dot: status.dot)
    }
    updateStrip()
    refreshBodyState()
    guardUnsavedNote()
    prefetchNewTabAgents()
    if let tab = tabs.tabs.first(where: { $0.id == shownTabId }), case .terminal(nil) = tab.kind { startTerminal(of: tab) }
    if session.connectionState != .connected {
      startedTabId = nil
      askedNewTabAgents = false
      rescannedNewTabAgents = false
    }
  }

  /// `cached`: the tabs from last time, shown until the desktop's own list arrives; an empty workspace isn't
  /// concluded from them.
  private func apply(_ next: SessionTabs, cached: Bool = false) {
    hostTabs = next
    var next = next
    if !closing.isEmpty {
      let listed = Set(next.tabs.map(\.id))
      for (id, state) in closing where !cached {
        if !listed.contains(id) {
          // Gone from the desktop's list: closed.
          closing[id] = nil
        } else if let acceptedAt = state.acceptedAt {
          // Taken but still listed after a while: the desktop kept it after all, so it shows again.
          if Date().timeIntervalSince(acceptedAt) > 10 { closing[id] = nil }
        } else if !state.sending {
          // The close never got there (the desktop wasn't reachable): it goes now that its list is back.
          sendClose(id)
        }
      }
      next.tabs.removeAll { closing[$0.id] != nil }
      if let active = next.activeTabId, closing[active] != nil { next.activeTabId = nil }
    }
    if tabsLoaded && !cached { next.retainTerminalChats(from: tabs) }
    tabs = next
    tabsLoaded = !cached
    if !cached {
      let terminalIDs = Set(next.tabs.compactMap { tab in
        if case .terminal = tab.kind { return tab.id }
        return nil
      })
      tabViews = tabViews.filter { terminalIDs.contains($0.key) }
      stallTask?.cancel()
      tabsStalled = false
    }
    if next.removed {
      if main == nil { closePage() }
      return
    }
    if main == nil, !cached {
      // What this pane shows is gone: the other pane's tab takes the page.
      if let second = split.second, let shown = shownTabId, !next.tabs.contains(where: { $0.id == shown }),
        next.tabs.contains(where: { $0.id == second.shownTabId })
      {
        split.close(self)
      }
      split.follow(next)
    }
    if let tab = next.agentTab(sessionId: focusSessionId, paneKey: focusPaneKey) {
      if !cached {
        focusTask?.cancel()
        focusSessionId = nil
        focusPaneKey = nil
        revealedSessionId = nil
        pending = nil
        pick(tab)
      } else {
        show(tab)
        updateStrip()
      }
      return
    }
    if !cached, focusSessionId != nil || focusPaneKey != nil { awaitFocus() }
    if let wanted = pending, let tab = wanted.find(in: next) {
      pending = nil
      if case .launch(_, let terminalView) = wanted, terminalView, tab.chatSessionId == nil, PhoneSettings.openSessionsInChat {
        tabViews[tab.id] = false
      }
      pick(tab)
      return
    }
    if next.follow, main == nil, split.second.map({ $0.shownTabId != next.activeTabId }) ?? true { pickedTabId = nil }
    let picked = next.tabs.first { $0.id == pickedTabId }
    let active = picked ?? next.tabs.first { $0.id == next.activeTabId } ?? next.tabs.first
    if !cached, let active { pickedTabId = active.id }
    show(active)
    updateStrip()
    markShownRead()
  }

  /// Goes to a tab, here only: the desktop and other phones stay where they are.
  /// `routed`: the pane it goes to is settled; else it is the one last touched, or the one showing it already.
  func pick(_ tab: SessionTab, routed: Bool = false) {
    if !routed {
      if let main { return main.pick(tab) }
      if split.takes(tab) { return }
    }
    pickedTabId = tab.id
    pending = nil
    let listed = listedTabs
    let from = listed.firstIndex { $0.id == shownTabId }
    let to = listed.firstIndex { $0.id == tab.id }
    if let from, let to, from != to {
      // From the side its tab is on.
      PageTurn.run(in: content, over: content.bounds, from: CGVector(dx: to > from ? 36 : -36, dy: 0)) {
        show(tab)
        return current?.view
      }
    } else {
      show(tab)
    }
    updateStrip()
    markShownRead()
    // A terminal that hasn't started is activated by `startTerminal`.
    if case .terminal(nil) = tab.kind { return }
    Task { [api = session.api, selector] in await api.activateTab(tab.id, leaf: tab.leafId, worktree: selector) }
  }

  /// Shows a tab as soon as it is listed.
  func expect(_ tab: PendingTab) {
    pending = tab
    apply(hostTabs, cached: !tabsLoaded)
  }

  /// Shows an agent's tab, brought back first when it has none.
  /// Whether the tab on screen is this agent's.
  func shows(sessionId: String?, paneKey: String?) -> Bool {
    let id = tabs.agentTab(sessionId: sessionId, paneKey: paneKey)?.id
    return id != nil && (id == shownTabId || id == split.second?.shownTabId)
  }

  /// The list beside marks what is on screen here.
  private func pageShownChanged() {
    (splitViewController as? ColumnsController)?.pageChanged()
  }

  func focus(sessionId: String?, paneKey: String?) {
    focusTask?.cancel()
    focusTask = nil
    focusSessionId = sessionId
    focusPaneKey = paneKey
    apply(hostTabs, cached: !tabsLoaded)
  }

  /// The agent asked for isn't among the tabs. A tab just made may still be on its way; after that a chat is asked
  /// back by its session, and a closed terminal is said to be gone.
  private func awaitFocus() {
    guard focusTask == nil || focusTask?.isCancelled == true else { return }
    focusTask = Task { [weak self] in
      guard (try? await Task.sleep(for: .seconds(2.5))) != nil, let self else { return }
      let sessionId = self.focusPaneKey.flatMap(PaneKey.init)?.chatSessionId ?? self.focusSessionId
      self.focusTask = nil
      self.focusPaneKey = nil
      self.focusSessionId = nil
      if let sessionId, sessionId != self.revealedSessionId {
        self.openChat(sessionId)
      } else {
        self.revealedSessionId = nil
        self.tell(
          String(localized: "session.structuredOpen.paneUnavailable", defaultValue: "Agent's pane is no longer available."))
      }
    }
  }

  /// The state the header and tab show. With a chat on screen, it is whether that chat's agent is running a
  /// turn: the desktop's workspace state also counts background tasks and an active goal as working, which
  /// leaves "Working" up while nothing runs. Otherwise the workspace's own state.
  private func shownState(_ worktree: Worktree?) -> String {
    if let chat = split.front.current as? ChatViewController {
      let waiting = worktree?.displayStatus == "permission"
      return waiting ? "permission" : chat.model.isWorking ? "working" : "idle"
    }
    let state = worktree?.displayStatus ?? "idle"
    return state == "monitoring" ? "idle" : state
  }

  /// Closes tabs: they leave the strip now, and the desktop is told as soon as it can be.
  func close(_ closed: [SessionTab]) {
    if let main { return main.close(closed) }
    // What shows next is the reader's choice, not the desktop's last word on it: the tab they are on if
    // another was closed, else the one beside the closed tab.
    let ids = Set(closed.map(\.id))
    let open = tabs.tabs
    if let shown = shownTabId, ids.contains(shown), let index = open.firstIndex(where: { $0.id == shown }) {
      let next = open[index...].first { !ids.contains($0.id) } ?? open[..<index].last { !ids.contains($0.id) }
      pickedTabId = next?.id
      hostTabs.activeTabId = next?.id
    }
    for tab in closed {
      closing[tab.id] = (false, nil)
      sendClose(tab.id)
    }
    apply(hostTabs, cached: !tabsLoaded)
  }

  func isSendingClose(_ id: String) -> Bool { closing[id]?.sending == true }

  private func sendClose(_ id: String) {
    closing[id]?.sending = true
    let api = session.api
    let selector = selector
    // The first close may have been taken without its answer getting back.
    let replay = !sentCloses.insert(id).inserted && session.status?.supports(HostCapability.closeReplay) == true
    let sessionId = hostTabs.tabs.first { $0.id == id }?.chatSessionId
    Task { [weak self] in
      do {
        let reply = try await api.closeTab(id, worktree: selector, replay: replay)
        if reply.retired, let sessionId { ChatDraftStore.save(sessionId, text: "", attachments: []) }
        guard let self, self.closing[id] != nil else { return }
        if reply.closed {
          self.closing[id] = (false, Date())
        } else {
          self.keepTab(id, code: nil)
        }
      } catch let error as RPCError {
        // Somebody else closed it first.
        if error.message.contains("tab_not_found") || error.code == "tab_not_found" {
          if self?.closing[id] != nil { self?.closing[id] = (false, Date()) }
          return
        }
        self?.keepTab(id, code: error.code)
      } catch {
        // Not reached. It stays out of the strip and is sent again when the desktop's list arrives.
        self?.closing[id]?.sending = false
      }
    }
  }

  /// The desktop answered that the tab stays: it comes back, with why.
  private func keepTab(_ id: String, code: String?) {
    guard closing.removeValue(forKey: id) != nil else { return }
    sentCloses.remove(id)
    apply(hostTabs, cached: !tabsLoaded)
    let message = code == "runtime_unavailable"
      ? String(
        localized: "session.useCloseActions.closeFailedDesktopNotReady",
        defaultValue: "Couldn't close the tab. Orca on your computer is still loading. Try again in a moment.")
      : String(localized: "session.useCloseActions.closeFailed", defaultValue: "Couldn't close the tab. Try again.")
    tell(message)
  }

  /// The tabs the strip and the sheet show. A /btw fork lives in its sheet.
  var listedTabs: [SessionTab] {
    let aside = split.second.map { sideSessions.union($0.sideSessions) } ?? sideSessions
    return tabs.tabs.filter { tab in tab.chatSessionId.map(aside.contains) != true }
  }

  /// Whether the repo's pull requests have checks to show; asked once per page, again after a lost answer.
  private(set) var hasChecks = false
  private var checksRead: Task<Void, Never>?

  private func readHasChecks() {
    guard checksRead == nil, session.connectionState == .connected, worktreeId != Worktree.floatingId,
      !worktreeId.hasPrefix("folder:"), session.worktree(id: worktreeId)?.isFolderWorkspace != true
    else { return }
    checksRead = Task { [weak self, api = session.api, worktreeId] in
      let has = await api.hasReviewPage(worktreeId: worktreeId)
      self?.hasChecks = has == true
      if has == nil, self?.session.connectionState != .connected { self?.checksRead = nil }
    }
  }

  private(set) lazy var marks: TabMarks = {
    let marks = TabMarks()
    marks.onLoad = { [weak self] in self?.updateStrip() }
    return marks
  }()

  private func updateStrip() {
    if let main {
      main.updateStrip()
      main.setNeedsUpdateProperties()
      return
    }
    readHasChecks()
    let listed = listedTabs
    let now = Date().timeIntervalSince1970 * 1000
    strip.show(
      tabs: listed, shownId: split.front.shownTabId, otherId: split.otherTabId, agentState: shownState(session.worktree(id: worktreeId)),
      states: listed.reduce(into: [:]) { $0[$1.id] = $1.state(now: now) }, homeId: homeTabId, marks: tabMarks)
    updateTabsButton(listed, now: now)
    tabsSheet?.reload()
    let shown = listed.first { $0.id == split.front.shownTabId }
    let follows = workspaceVisible && session.connectionState == .connected && session.status?.supports(HostCapability.workerKeepOpen) == true
    workerStrip.follow(follows ? shown.flatMap(TabSubject.init) : nil)
  }

  private func updateTabsButton(_ listed: [SessionTab], now: Double) {
    let entries = listed.entries(now: now)
    let waiting = entries.filter { entry in
      entry.group == .needsYou && !entry.panes.contains { $0.id == shownTabId || $0.id == split.otherTabId }
    }.count
    let count = entries.count
    tabsButton.isHidden = count == 0
    tabsButton.image = UIImage(systemName: (1...50).contains(count) ? "\(count).square" : "square.on.square")
    tabsButton.badge = waiting > 0 ? .count(waiting) : nil
    let words =
      count == 1
      ? String(localized: "session.tabBar.oneTab", defaultValue: "1 tab")
      : String(format: String(localized: "session.tabBar.tabCount", defaultValue: "%1$lld tabs"), count)
    tabsButton.accessibilityLabel = waiting > 0 ? "\(words), \(SessionTabsSheet.needYou(waiting))" : words
  }

  func showsAsChat(_ tab: SessionTab) -> Bool { tabViews[tab.id] ?? PhoneSettings.openSessionsInChat }

  /// Notes with unsaved text whose tab isn't the one on screen, by tab.
  private var unsavedNotes: [String: FilePreviewViewController] = [:]

  /// Reads the shown document again.
  func showAgain() {
    // Unsaved text stays; a document changed under it says so.
    if let note = current as? FilePreviewViewController, note.unsavedName != nil { return note.readAgain() }
    guard let tab = tabs.tabs.first(where: { $0.id == shownTabId }) else { return }
    shownTabKind = nil
    show(tab)
  }

  var shownTab: SessionTab? { tabs.tabs.first { $0.id == shownTabId } }

  // MARK: Beside another pane

  /// The first pane's tabs, for the second; `picking` is the one it opens on.
  func take(_ next: SessionTabs, picking tab: SessionTab? = nil) {
    if let tab { pickedTabId = tab.id }
    apply(next)
  }

  /// A note with unsaved text goes along with its tab.
  func handNote(of tab: SessionTab, to pane: SessionViewController) {
    if tab.id == shownTabId, let note = current as? FilePreviewViewController, note.unsavedName != nil {
      leaveCurrent()
      pane.unsavedNotes[tab.id] = note
    } else if let note = unsavedNotes.removeValue(forKey: tab.id) {
      pane.unsavedNotes[tab.id] = note
    }
  }

  func handLanding(to pane: SessionViewController) {
    if let landing { pane.landing = landing }
    landing = nil
  }

  /// The second pane goes: what it streams stops.
  func endPane() {
    (current as? WorkspaceContent)?.close()
    if let chat = current as? ChatViewController, chat.model.isTerminalChat { chat.model.stop() }
  }

  /// Another pane is the one the bars speak for.
  func frontChanged() {
    updateStrip()
    show(shownTab)
    setNeedsUpdateProperties()
    pageShownChanged()
    view.setNeedsLayout()
  }

  private func leaveCurrent() {
    guard let current else { return }
    current.willMove(toParent: nil)
    current.view.removeFromSuperview()
    current.removeFromParent()
    self.current = nil
    fadeBars()
  }

  private func show(_ tab: SessionTab?) {
    let readable = tab.flatMap(readableTerminalChat)
    let useChat = tab.map(showsAsChat) ?? false
    let terminalChat = useChat ? readable : nil
    let matchTerminal = tab?.terminalHandle != nil || (!tabsLoaded && tab?.terminalChat != nil)
    // A terminal's conversation shares its bars with the pane beside, so it looks like any chat there.
    let ground = matchTerminal && !(isPane && terminalChat != nil) ? TerminalAppearance.background(for: traitCollection, colors: tab?.terminalColors) : nil
    let terminalColors = matchTerminal ? tab?.terminalColors : nil
    let appearanceChanged = ground != terminalGround || (terminalChat == nil && terminalColors != shownTerminalColors)
    setTerminalGround(ground)
    shownTerminalColors = terminalColors
    // A browser tab's address and back/forward change under the same page; the pane on screen takes them.
    if let tab, tab.id == shownTabId, let state = tab.browser {
      (current as? BrowserTabViewController)?.apply(state, capabilities: session.status?.capabilities)
      (current as? BrowserElsewhereViewController)?.apply(state)
    }
    if current === terminals, tab?.id == shownTabId { terminals.refresh(tabs.tabs) }
    if tab?.id == shownTabId, let chat = current as? ChatViewController { chat.model.follow(tab) }
    // The same tab is shown again when what it holds changed: a new terminal tab gets its terminal a moment
    // after it appears.
    guard
      tab?.id != shownTabId || tab?.kind != shownTabKind || terminalChat != shownTerminalChat || appearanceChanged
        || current == nil || (tab?.browser).map { (current is BrowserElsewhereViewController) != ($0.elsewhere != nil) } == true
    else {
      refreshBodyState()
      return
    }
    defer { pageShownChanged() }
    // A note left with unsaved text waits as it was, for its tab or for leaving the workspace.
    if let note = current as? FilePreviewViewController, note.unsavedName != nil, let shownTabId, shownTabId != tab?.id {
      unsavedNotes[shownTabId] = note
    }
    let keptNote = tab.flatMap { unsavedNotes.removeValue(forKey: $0.id) }
    shownTabId = tab?.id
    shownTabKind = tab?.kind
    shownTerminalChat = terminalChat
    let next: UIViewController
    switch tab?.kind {
    case .agentSession(let sessionId, let agentId):
      if let existing = chats[sessionId] {
        next = existing
      } else {
        let worktree = session.worktree(id: worktreeId)
        let model = ChatSessionModel(
          api: session.api, sessionId: sessionId, capabilities: session.status?.capabilities ?? [],
          connectionId: worktree.flatMap { session.repo(id: $0.repoId)?.connectionId }, host: session, agent: agentId)
        let chat = ChatViewController(model: model)
        chat.worktreeId = worktreeId
        chat.rootPath = worktree?.path
        chat.fileLinks = ChatFileLinks(api: session.api, worktreeId: worktreeId, root: worktree?.path, repoId: worktree?.repoId)
        chat.imageLoader = ChatImageLoader(api: session.api, worktreeId: worktreeId)
        chat.isBotChat = bot != nil
        chat.botId = bot?.id
        chat.onOpenAutomation = { [weak self] id in self?.openAutomation(id) }
        chat.onOpenBotAutomations = { [weak self] in
          guard let self else { return }
          self.navigationController?.pushViewController(HostAutomationsViewController(session: self.session), animated: true)
        }
        chat.onOpenBot = { [weak self] id in
          guard let self, let bot = self.session.bots.bots.first(where: { $0.id == id }) else { return }
          self.navigationController?.pushViewController(SessionViewController(session: self.session, worktreeId: bot.homeWorktreeId), animated: true)
        }
        let api = session.api
        let searchIn = worktreeId
        chat.searchFiles = { query in (try? await api.searchPaths(worktreeId: searchIn, query: query)) ?? [] }
        let agentType: String? = { if case .agentSession(_, let agent) = tab?.kind { return agent } else { return nil } }()
        chat.onActivity = { [weak self] working, detail in
          guard let self, let worktree = self.session.worktree(id: self.worktreeId) else { return }
          // The header and tab follow the chat's own turn.
          self.updateStrip()
          self.setNeedsUpdateProperties()
          AgentActivityCenter.shared.reportChat(
            hostId: self.session.host.id, hostName: self.session.name, worktree: worktree, agentType: agentType,
            working: working, detail: detail)
        }
        chat.onWriting = { [weak self] _ in self?.fadeBars() }
        chat.onOpenPath = { [weak self] path in self?.openPath(path) }
        chat.onRunInTerminal = { [weak self] command in
          guard let self else { return }
          let selector = self.selector
          let after = self.shownTabId
          self.createTab {
            try await api.createTerminalTab(worktree: selector, running: command, after: after).id.map(PendingTab.tab)
          }
        }
        chat.onSwitchAccount = { [weak self] in
          guard let self else { return }
          ChatAccountPicker.open(agent: agentId ?? "", session: session, sessionId: sessionId, from: self) { [weak self] in
            guard let self else { return }
            self.navigationController?.pushViewController(HostAccountsViewController(session: self.session), animated: true)
          }
        }
        if session.status?.supports(HostCapability.accountSignIn) == true, worktree.flatMap({ session.repo(id: $0.repoId)?.connectionId }) == nil {
          chat.onSignInAccount = { [weak self] agent, done in self?.signInAccount(agent, done: done) }
        }
        chat.onOpenChat = { [weak self] sessionId in self?.openChat(sessionId) }
        chat.place = { [weak self] in
          let title = self?.tabs.tabs.first { if case .agentSession(sessionId, _) = $0.kind { true } else { false } }?.title
          return (title ?? "", self.flatMap { $0.openLink($0.session, ["worktree": $0.worktreeId, "session": sessionId]) })
        }
        chat.onOpenSender = { [weak self] sender, messageIds in self?.openSender(sender, messageIds: messageIds) }
        chat.links.openWeb = { [weak self] in self?.openLink($0, at: $1, $2) }
        chat.onOpenBotPage = { [weak self] botId, page in self?.openBotPage(botId, page) }
        chat.onGoogleSignIn = { [weak self] run in self?.signInToGoogle(run) }
        if bot != nil {
          chat.onOpenItem = { [weak self] reference in
            guard let self else { return }
            ChatLinkHandler.openBotItem(reference, session: session, from: self)
          }
        }
        // Fork from a response: a new chat with the same agent, holding this one through that answer.
        chat.onFork = { [weak self, weak chat] itemId in
          guard let self, let chat else { return }
          self.moves.fork(sessionId, through: itemId, agent: chat.model.agent ?? agentType ?? "claude")
        }
        chat.onNewChat = { [weak self, weak chat] text, images in
          self?.moves.startChat(agent: chat?.model.agent ?? agentType ?? "claude", text: text, images: images)
        }
        chat.onSideQuestion = { [weak self, weak chat] question, itemId in
          guard let self else { return }
          let api = self.session.api
          let selector = self.selector
          let worktree = self.session.worktree(id: self.worktreeId)
          let model = { (id: String) in
            ChatSessionModel(
              api: api, sessionId: id, capabilities: self.session.status?.capabilities ?? [],
              connectionId: worktree.flatMap { self.session.repo(id: $0.repoId)?.connectionId })
          }
          self.run {
            let side = try await api.createChat(
              agent: chat?.model.agent ?? agentType ?? "claude", worktree: selector, forkFrom: (sessionId, itemId),
              firstMessage: question)
            self.presentSideAnswer(question: question, model: model(side))
          }
        }
        chats[sessionId] = chat
        next = chat
      }
      if let landing, landing.sessionId == sessionId, let chat = next as? ChatViewController {
        self.landing = nil
        chat.land(on: landing.itemId)
      }
    case .terminal(nil):
      // The desktop is still starting this tab's terminal; the tab shows it once it has a handle.
      next = SessionStateViewController(bodyState) { [weak self] _ in self?.bodyAction() }
      if let tab { startTerminal(of: tab) }
    case .terminal(.some):
      if let terminalChat {
        let chat = ChatViewController(model: ChatSessionModel(api: session.api, terminal: terminalChat), terminalGround: ground)
        chat.worktreeId = worktreeId
        chat.model.follow(tab)
        let api = session.api
        let searchIn = worktreeId
        chat.searchFiles = { query in (try? await api.searchPaths(worktreeId: searchIn, query: query)) ?? [] }
        chat.onShowTerminal = { [weak self] in
          guard let self, let tab = self.tabs.tabs.first(where: { $0.id == self.shownTabId }) else { return }
          self.tabViews[tab.id] = false
          self.pick(tab)
        }
        let worktree = session.worktree(id: worktreeId)
        chat.rootPath = worktree?.path
        chat.fileLinks = ChatFileLinks(api: session.api, worktreeId: worktreeId, root: worktree?.path, repoId: worktree?.repoId)
        chat.imageLoader = ChatImageLoader(api: session.api, worktreeId: worktreeId)
        chat.onOpenPath = { [weak self] in self?.openPath($0) }
        chat.links.openWeb = { [weak self] in self?.openLink($0, at: $1, $2) }
        chat.onActivity = { [weak self] _, _ in self?.setNeedsUpdateProperties() }
        next = chat
      } else {
        if let tab { terminals.show(tab, among: tabs.tabs) }
        next = terminals
      }
    case .markdown(let path):
      // The desktop editor's text, unsaved edits included.
      next = keptNote ?? FilePreviewViewController(session: session, worktreeId: worktreeId, path: path, tabId: tab?.id)
    case .file(let path, _):
      if let change = tab?.diffEntry {
        next = GitDiffViewController(session: session, worktreeId: worktreeId, items: [.change(change)], open: .change(change))
      } else {
        next = keptNote ?? FilePreviewViewController(session: session, worktreeId: worktreeId, path: path)
      }
    case .browser:
      // The desktop's page, streamed; nil support means the host's capabilities haven't been read yet.
      if let page = tab?.browser, page.elsewhere != nil {
        next = BrowserElsewhereViewController(page)
      } else {
        next = BrowserTabViewController(
          api: session.api, worktreeId: worktreeId, tab: tab?.browser ?? BrowserTabState([:]),
          capabilities: session.status?.capabilities, hostPlatform: session.status?.hostPlatform)
      }
    default:
      next = SessionStateViewController(bodyState) { [weak self] _ in self?.bodyAction() }
    }
    if next === current {
      setNeedsUpdateProperties()
      return
    }
    (current as? WorkspaceContent)?.close()
    if let chat = current as? ChatViewController, chat.model.isTerminalChat { chat.model.stop() }
    leaveCurrent()
    addChild(next)
    // A chat has a text size of its own (Settings › Chat), and its answers are drawn in it.
    if next is ChatViewController { next.traitOverrides.preferredContentSizeCategory = .large }
    content.addSubview(next.view)
    next.view.translatesAutoresizingMaskIntoConstraints = false
    let chat = (next as? ChatViewController)?.edgeScrollView
    // A chat runs under the bar, whose soft edge is only as wide as the list below it.
    let leading = chat != nil ? content.leadingAnchor : content.safeAreaLayoutGuide.leadingAnchor
    let trailing = chat != nil ? content.trailingAnchor : content.safeAreaLayoutGuide.trailingAnchor
    NSLayoutConstraint.activate([
      next.view.topAnchor.constraint(equalTo: chat != nil ? content.topAnchor : strip.bottomAnchor),
      next.view.leadingAnchor.constraint(equalTo: leading),
      next.view.trailingAnchor.constraint(equalTo: trailing),
    ])
    pageBottom = next.view.bottomAnchor.constraint(equalTo: content.bottomAnchor)
    pageBottom?.isActive = true
    // A chat starts below the strip and scrolls under it; the strip joins the bar's soft edge.
    next.additionalSafeAreaInsets.top = chat != nil && main == nil && !immersion.isOn ? SessionTabStrip.height : 0
    stripEdge.scrollView = chat
    next.didMove(toParent: self)
    current = next
    if main != nil { page.view.setNeedsLayout() }
    followCrease()
    noteOnScreen()
    if let page = tab?.browser?.pageId, page == pageAwaitingAddress {
      pageAwaitingAddress = nil
      (next as? BrowserTabViewController)?.editAddress()
    }
    setNeedsUpdateProperties()
  }

  /// The terminal with the keys, when the tab on screen is one.
  private var shownTerminal: TerminalTabController? { current === terminals ? terminals.focused : nil }

  private func wireTerminals() {
    terminals.makeTerminal = { [weak self] tab, handle in
      guard let self else { return nil }
      let terminal = TerminalTabController(
        api: self.session.api, worktreeId: self.worktreeId, handle: handle, features: TerminalHostFeatures(self.session.status),
        colors: tab.terminalColors, contrast: tab.terminalMinimumContrast)
      terminal.onOpenFile = { [weak self] path in
        guard let self else { return }
        path.open(in: self.session, worktreeId: self.worktreeId, from: self)
      }
      terminal.place = { [weak self] in
        let tab = self?.tabs.tabs.first { $0.terminalHandle == handle }
        var items = ["worktree": self?.worktreeId ?? ""]
        if let parent = tab?.parentTabId, let leaf = tab?.leafId { items["pane"] = "\(parent):\(leaf)" }
        return (tab?.title ?? "", self.flatMap { $0.openLink($0.session, items) })
      }
      terminal.onOpenLink = { [weak self] url, anchor in self?.openLink(url, at: anchor) }
      terminal.onQuickCommands = { [weak self] in self?.openQuickCommands(runsHere: true) }
      return terminal
    }
    terminals.onSelect = { [weak self] id in
      guard let self, let tab = self.tabs.tabs.first(where: { $0.id == id }) else { return }
      self.pick(tab)
    }
  }

  func openQuickCommands(runsHere: Bool = false) {
    let launcher = QuickCommandLauncher(session: session, worktreeId: worktreeId, terminal: shownTerminal) {
      [weak self] launched in
      guard let self else { return }
      self.focus(sessionId: launched.sessionId, paneKey: launched.paneKey)
    }
    if let sheet = QuickCommands.sheet(launcher: launcher, runsHere: runsHere) { present(sheet, animated: true) }
  }

  func readableTerminalChat(_ tab: SessionTab) -> TerminalChatSource? {
    guard tabsLoaded, let source = tab.terminalChat else { return nil }
    let repo = session.worktree(id: worktreeId).flatMap { session.repo(id: $0.repoId) }
    return source.isReadable(connectionId: repo?.connectionId, locationKnown: repo != nil) ? source : nil
  }

  private func setTerminalGround(_ ground: UIColor?) {
    guard ground != terminalGround || isPane != groundIsPane else { return }
    terminalGround = ground
    groundIsPane = isPane
    let pageGround = isPane ? nil : ground
    // One bar over a light pane and a dark one can suit neither: only the terminal itself takes its colours.
    terminals.loadViewIfNeeded()
    terminals.view.backgroundColor = isPane ? ground : .clear
    terminals.overrideUserInterfaceStyle = isPane ? ground.map(TerminalAppearance.interfaceStyle(for:)) ?? .unspecified : .unspecified
    view.backgroundColor = pageGround ?? Palette.bgBase
    backdrop.backgroundColor = view.backgroundColor
    let style = pageGround.map(TerminalAppearance.interfaceStyle(for:)) ?? .unspecified
    overrideUserInterfaceStyle = style
    strip.useTerminalAppearance(style)
    updateNavigationAppearance()
  }

  private func updateNavigationAppearance() {
    guard main == nil, let navigation = navigationController else { return }
    for (controller, style) in groundedBars { controller.overrideUserInterfaceStyle = style }
    groundedBars = []
    if workspaceVisible, overrideUserInterfaceStyle != .unspecified {
      // A folded phone's outer screen draws this page's bar buttons in the tab bar's rail, out of the stack's reach.
      // Unfolded, that rail and the list's own toolbar share one look, so it stays the list's.
      let alone = splitViewController?.isCollapsed ?? true
      for controller in [navigation, alone ? tabBarController : nil].compactMap({ $0 }) {
        groundedBars.append((controller, controller.overrideUserInterfaceStyle))
        controller.overrideUserInterfaceStyle = overrideUserInterfaceStyle
      }
    }
    navigation.setNeedsStatusBarAppearanceUpdate()
  }

  // MARK: Side questions

  /// A `/btw` answer in a half sheet over the chat, read once: closing it closes the fork's tab too.
  private func presentSideAnswer(question: String, model: ChatSessionModel) {
    let chat = ChatViewController(model: model)
    chat.readOnly = true
    chat.imageLoader = ChatImageLoader(api: session.api, worktreeId: worktreeId)
    chat.title = question
    let navigation = UINavigationController(rootViewController: chat)
    navigation.navigationBar.prefersLargeTitles = false
    chat.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self, weak navigation] _ in
      navigation?.dismiss(animated: true)
      self?.closeSideChat(model.sessionId)
    })
    if let sheet = navigation.sheetPresentationController {
      sheet.detents = [.medium(), .large()]
      sheet.prefersGrabberVisible = true
      sheet.prefersScrollingExpandsWhenScrolledToEdge = false
    }
    let sideId = model.sessionId
    sideSessions.insert(sideId)
    updateStrip()
    sideCloser = SheetCloser { [weak self] in self?.closeSideChat(sideId) }
    navigation.presentationController?.delegate = sideCloser
    present(navigation, animated: true)
  }

  private var sideCloser: SheetCloser?
  /// /btw forks, kept out of the strip until their tab is closed.
  fileprivate var sideSessions: Set<String> = []

  /// The side chat's tab goes once its answer has been read.
  private func closeSideChat(_ sessionId: String) {
    sideCloser = nil
    let api = session.api
    let selector = selector
    let tabId = tabs.tabs.first { if case .agentSession(sessionId, _) = $0.kind { true } else { false } }?.id
    Task {
      var id = tabId
      // The tab may not have reached the strip yet when the sheet closed fast.
      if id == nil { try? await Task.sleep(for: .seconds(1)) }
      id = id ?? self.tabs.tabs.first { if case .agentSession(sessionId, _) = $0.kind { true } else { false } }?.id
      if let id { try? await api.closeTab(id, worktree: selector) }
      // Closed (or never listed): it may show in the strip again if the close didn't take.
      self.sideSessions.remove(sessionId)
      self.updateStrip()
    }
  }

  // MARK: Panels

  /// The account new `agent` chats start on, signed in again; without one, the computer's accounts.
  private func signInAccount(_ agent: String, done: @escaping () -> Void) {
    guard !findingAccount else { return }
    findingAccount = true
    Task { [weak self] in
      let accounts = try? await self?.session.api.accounts()
      guard let self else { return }
      findingAccount = false
      guard view.window != nil, presentedViewController == nil else { return }
      let provider = agent == "claude" ? accounts?.claude : accounts?.codex
      guard let account = provider?.activeByRuntime?["host"]?.stringValue ?? provider?.activeAccountId else {
        navigationController?.pushViewController(HostAccountsViewController(session: session), animated: true)
        return
      }
      let sheet = AccountSignInViewController(session: session, provider: agent, accountId: account) { status in
        done()
        guard let saved = status.accounts.first(where: { $0.id == account }) else { return }
        Toast.shared.show(
          String(format: String(localized: "accounts.hostSignIn.signedInAs", defaultValue: "Signed in as %1$@"), saved.primaryLabel))
      }
      let navigation = UINavigationController(rootViewController: sheet)
      navigation.sheetPresentationController?.detents = [.medium(), .large()]
      present(navigation, animated: true)
    }
  }

  /// A path from a chat, resolved by the desktop as the official file tap does: relative, absolute or `~/…`,
  /// in this workspace, a sibling one, or anywhere the desktop grants a read.
  private func openPath(_ written: String) {
    // One lookup at a time: taps while it runs (or a tap reaching here twice) are dropped.
    guard !resolvingPath else { return }
    if ChatAttachmentReferences.isStored(written) {
      navigationController?.pushViewController(ChatAttachmentViewController(api: session.api, path: written), animated: true)
      return
    }
    // The line it names stays with the file it opens.
    let reference = ChatPathReference(written)
    let path = reference.path
    resolvingPath = true
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    let api = session.api
    let worktreeId = worktreeId
    // The chat on screen, whose agent wrote the path.
    let shown = tabs.tabs.first { $0.id == shownTabId }
    let chat: (tabId: String, sessionId: String)? = shown.flatMap { tab in
      if case .agentSession(let sessionId, _) = tab.kind { return (tab.id, sessionId) }
      return nil
    }
    let candidates = chat.flatMap { chats[$0.sessionId]?.candidatePaths(for: path) } ?? []
    let others = session.worktrees.filter { $0.id != worktreeId && !$0.isArchived }.map(\.id)
    let relative = !path.hasPrefix("/") && !path.hasPrefix("~")
    Task { [weak self] in
      defer { self?.resolvingPath = false }
      var failure: Error?
      var found: ResolvedPath?
      do {
        found = try await api.resolvePath(worktreeId: worktreeId, pathText: path, chat: chat)
      } catch {
        failure = error
      }
      // Not in this workspace: where the agent was working (its commands and files say), then the desktop's
      // other workspaces. All asked at once; the likeliest answer wins.
      if found == nil, relative {
        found = await withTaskGroup(of: (Int, ResolvedPath?).self) { group in
          for (rank, candidate) in candidates.enumerated() {
            group.addTask { (rank, try? await api.resolvePath(worktreeId: worktreeId, pathText: candidate, chat: chat)) }
          }
          for (index, other) in others.enumerated() {
            group.addTask { (candidates.count + index, try? await api.resolvePath(worktreeId: other, pathText: path)) }
          }
          var best: (Int, ResolvedPath)?
          for await (rank, hit) in group {
            if let hit, best == nil || rank < best!.0 { best = (rank, hit) }
          }
          return best?.1
        }
      }
      guard let self else { return }
      // A desktop that can't resolve paths: a relative path is read in this workspace as written.
      if found == nil, let failure {
        guard relative else {
          let message = (failure as? RPCError).map { $0.message.isEmpty ? $0.code : $0.message } ?? failure.localizedDescription
          self.sayOnce(title: path, message: message)
          return
        }
        found = .worktree(worktreeId: worktreeId, relativePath: self.relativeToWorkspace(path), isDirectory: false)
      }
      switch found {
      case .worktree(let id, let relative, false):
        self.navigationController?.pushViewController(
          FilePreviewViewController(session: self.session, worktreeId: id, path: relative, line: reference.line, column: reference.column),
          animated: true)
      case .worktree(let id, let relative, true):
        self.navigationController?.pushViewController(
          FileExplorerViewController(session: self.session, worktreeId: id, path: relative), animated: true)
      case .absolute(let grant):
        self.navigationController?.pushViewController(
          FilePreviewViewController(
            session: self.session, worktreeId: worktreeId, path: grant.absolutePath, artifact: grant, line: reference.line,
            column: reference.column),
          animated: true)
      case nil:
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        self.sayOnce(title: String(localized: "files.filePreviewResponse.fileNotFound", defaultValue: "File not found"), message: path)
      }
    }
  }

  /// An alert, unless one is already up.
  private func sayOnce(title: String, message: String) {
    guard presentedViewController == nil else { return }
    let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: String(localized: "common.ok", defaultValue: "OK"), style: .default))
    present(alert, animated: true)
  }

  private func relativeToWorkspace(_ path: String) -> String {
    guard let root = session.worktree(id: worktreeId)?.path, !root.isEmpty, path.hasPrefix(root) else { return path }
    return String(path.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
  }

  /// The page a link asked for. One already beside the chat stays: opening it again would close it.
  func open(_ page: PageDeepLink.Page) {
    loadViewIfNeeded()
    if (splitViewController as? ColumnsController)?.isDocked(page.rawValue) == true { return }
    switch page {
    case .session: break
    case .changes: openSourceControl()
    case .pr: openChecks()
    case .files: openFiles()
    }
  }

  func openSourceControl() {
    openAlongside(FolderSourceControlViewController.page(session: session, worktreeId: worktreeId), as: "changes")
  }

  func openChecks() {
    openAlongside(SourceControlViewController(session: session, worktreeId: worktreeId, showsPullRequest: true), as: "pr")
  }

  func openFiles() {
    openAlongside(FileExplorerViewController(session: session, worktreeId: worktreeId), as: "files")
  }

  private func openAutomation(_ id: String) {
    Task {
      do {
        guard try await session.api.automations().contains(where: { $0.id == id }) else {
          return Toast.shared.show(String(localized: "orcaios.card.automationDeleted", defaultValue: "This automation was deleted"))
        }
        navigationController?.pushViewController(HostAutomationsViewController(session: session, focus: id), animated: true)
      } catch { Toast.shared.show(ChatCardFailure.words(error, session)) }
    }
  }

  /// Another chat, its tab brought back first when it has none; one in another workspace opens there.
  func openChat(_ sessionId: String) {
    if let tab = tabs.agentTab(sessionId: sessionId, paneKey: nil) {
      pick(tab)
      return
    }
    open(agent: session.worktrees.lazy.flatMap(\.agents).first { $0.orcaSessionId == sessionId }?.agentType) { api in
      try await api.openChat(sessionId)
    }
  }

  /// Whoever sent a message between agents: its chat, its terminal, or the group it answers in.
  func openSender(_ sender: AgentMail.Sender, messageIds: [String]) {
    if let tab = sender.sessionId.flatMap({ tabs.agentTab(sessionId: $0, paneKey: nil) }) {
      pick(tab)
      return
    }
    open(agent: sender.shownName) { api in try await api.openSender(sender, messageIds: messageIds) }
  }

  private func open(agent: String?, _ find: @escaping (HostAPI) async throws -> ChatPlace) {
    guard openTask == nil else { return }
    openTask = Task {
      defer { openTask = nil }
      do {
        let place = try await find(session.api)
        // Left while the host looked: the page the user is on now stays.
        guard navigationController?.topViewController === page else { return }
        switch place {
        case .chat(let workspaceId, let sessionId) where workspaceId == worktreeId:
          revealedSessionId = sessionId
          focus(sessionId: sessionId, paneKey: nil)
        case .terminal(let workspaceId, let paneKey) where workspaceId == worktreeId:
          focus(sessionId: nil, paneKey: paneKey)
        case .chat(let workspaceId, let sessionId):
          navigationController?.pushViewController(
            SessionViewController(session: session, worktreeId: workspaceId, sessionId: sessionId), animated: true)
        case .terminal(let workspaceId, let paneKey):
          navigationController?.pushViewController(
            SessionViewController(session: session, worktreeId: workspaceId, paneKey: paneKey), animated: true)
        case .room(let group, let threadId):
          navigationController?.pushViewController(
            BotGroupViewController(session: session, group: group, threadId: threadId), animated: true)
        }
      } catch let failure as ChatOpenFailure {
        guard navigationController?.topViewController === page else { return }
        if failure.reason == .unsupported { return HostUpdateNotice.toast(session, from: self) }
        tell(ChatOpenWords.text(failure, agent: agent))
      } catch {}
    }
  }

  /// Past agent sessions here; what one opens in this workspace shows on this page.
  private func openHistory() {
    let history = AgentHistoryViewController(session: session, worktreeId: worktreeId)
    history.actions.onOpen = { [weak self] place in
      guard let self else { return }
      if place.worktreeId == self.worktreeId {
        self.navigationController?.popToViewController(self.page, animated: true)
        self.focus(sessionId: place.sessionId, paneKey: place.paneKey)
      } else {
        self.navigationController?.pushViewController(
          SessionViewController(
            session: self.session, worktreeId: place.worktreeId, sessionId: place.sessionId, paneKey: place.paneKey),
          animated: true)
      }
    }
    navigationController?.pushViewController(history, animated: true)
  }

  /// The bot's panel; what it opens in a chat shows here, in its home.
  func openPanel() {
    guard let bot else { return }
    openAlongside(BotPanelViewController(session: session, botId: bot.id, home: self), as: "items")
  }

  // MARK: Bot home

  /// Brings a chat of this workspace to the front, opening its tab when it has none. `draft` is added to what is
  /// already typed there, unsent.
  func showChat(_ sessionId: String, draft: String? = nil) {
    if let draft { addDraft(draft, to: sessionId) }
    if navigationController?.topViewController !== page, navigationController?.viewControllers.contains(page) == true {
      navigationController?.popToViewController(page, animated: true)
    }
    focusSessionId = sessionId
    focusPaneKey = nil
    guard isViewLoaded else { return }
    apply(hostTabs, cached: !tabsLoaded)
    guard focusSessionId != nil, tabs.agentTab(sessionId: sessionId, paneKey: nil) == nil else { return }
    let api = session.api
    run { try await api.revealChat(sessionId) }
  }

  /// Shows one row of a chat this page opens, or has open.
  func land(on itemId: String, in sessionId: String) {
    if let second = split.second, second.shownTab?.chatSessionId == sessionId { return second.land(on: itemId, in: sessionId) }
    if let chat = current as? ChatViewController, chat.model.sessionId == sessionId, !chat.model.isTerminalChat {
      chat.land(on: itemId)
    } else {
      landing = (sessionId, itemId)
    }
  }

  /// Starts the bot's Home Chat if it has none, and shows it unless another tab was picked meanwhile.
  func startHomeChat(of bot: Bot, draft: String? = nil) {
    let api = session.api
    let shown = shownTabId
    Task { [weak self] in
      // A refusal still leaves the workspace open, which beats not opening it.
      guard let id = (try? await api.openBotHomeChat(botId: bot.id)) ?? (draft == nil ? nil : bot.chatSessionId), let self
      else { return }
      if let draft { self.addDraft(draft, to: id) }
      guard draft != nil || self.shownTabId == shown || shown == nil else { return }
      self.focusSessionId = id
      self.focusPaneKey = nil
      if self.tabsLoaded { self.apply(self.hostTabs) }
    }
  }

  private func addDraft(_ text: String, to sessionId: String) {
    if let second = split.second, second.shownTab?.chatSessionId == sessionId { return second.addDraft(text, to: sessionId) }
    if let chat = current as? ChatViewController, chat.model.sessionId == sessionId, !chat.model.isTerminalChat {
      chat.appendDraft(text)
      return
    }
    let draft = ChatDraftStore.load(sessionId)
    ChatDraftStore.save(
      sessionId, text: draft.text.isEmpty ? text : draft.text + "\n\n" + text, attachments: draft.attachments)
  }

  func confirmNewHomeChat(_ bot: Bot) {
    let alert = UIAlertController(
      title: String(localized: "bots.newHomeChat.title", defaultValue: "Start a new Home Chat?"),
      message: String(
        localized: "bots.newHomeChat.description", defaultValue: "\(bot.name) keeps its soul and memory, but not this conversation."),
      preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", defaultValue: "Cancel"), style: .cancel))
    let start = UIAlertAction(title: String(localized: "bots.newHomeChat.action", defaultValue: "New Home Chat"), style: .default) {
      [weak self] _ in
      guard let self else { return }
      openBotChat { [api = session.api] in try await api.resetBotHomeChat(botId: bot.id) }
    }
    alert.addAction(start)
    alert.preferredAction = start
    present(alert, animated: true)
  }

  /// Shows the chat the desktop made, unless another tab was picked meanwhile.
  func openBotChat(_ ask: @escaping () async throws -> String) {
    let shown = shownTabId
    Task { [weak self, session] in
      do {
        let id = try await ask()
        await session.refresh()
        guard let self, shownTabId == shown else { return }
        focusSessionId = id
        focusPaneKey = nil
        if tabsLoaded { apply(hostTabs) }
      } catch {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        // A refused chat says why; the desktop's other errors are codes.
        Toast.shared.show(
          HostText.start(ChatWriteRefusal(named: error), agent: nil) ?? String(localized: "bots.chatStartFailed", defaultValue: "Couldn’t start the chat"), kind: .error)
      }
    }
  }

  private var canOpenBrowser: Bool {
    guard let status = session.status, status.supports(BrowserCapability.screencast) else { return false }
    return worktreeId != Self.floatingWorkspaceId || status.supports(BrowserCapability.floatingWorkspace)
  }

  /// A new browser tab, blank with its address ready to type unless a link says where. Hosts that can't stream a
  /// page to the phone don't get one opened from it.
  func openBrowser(_ url: String = "about:blank", profileId: String? = nil) {
    guard canOpenBrowser else {
      Toast.shared.show(
        String(
          localized: "session.useContentCreateActions.browserStreamingUnavailable",
          defaultValue: "This host can't stream browser tabs"), kind: .error)
      return
    }
    // Named here, so the tab is known as this phone's when it arrives before the answer.
    let pageId = UUID().uuidString.lowercased()
    BrowserPages.markOpenedHere(page: pageId, worktree: worktreeId)
    let api = session.api
    let selector = selector
    let worktreeId = worktreeId
    createTab { [weak self] in
      let page = try await api.createBrowserTab(worktree: selector, url: url, pageId: pageId, profileId: profileId) ?? pageId
      BrowserPages.markOpenedHere(page: page, worktree: worktreeId)
      // A blank page asks for its address.
      if BrowserURL.isBlank(url) { self?.pageAwaitingAddress = page }
      return .page(page)
    }
  }

  /// A web link from a terminal or a chat, by Settings › Browser. One naming the computer that printed it opens
  /// there: on the phone it would be the phone.
  private func openLink(_ url: URL, at anchor: UIView, _ spot: CGRect? = nil) {
    let text = url.absoluteString
    let inOrca = canOpenBrowser && session.connectionState == .connected
    if inOrca, BrowserURL.isLoopback(text) { return openBrowser(text) }
    switch PhoneSettings.linkOpenMode {
    case .orcaBrowser where inOrca: openBrowser(text)
    case .orcaBrowser, .phoneBrowser: UIApplication.shared.open(url)
    case .ask:
      let alert = UIAlertController(title: nil, message: text, preferredStyle: .actionSheet)
      alert.popoverPresentationController?.sourceView = anchor
      if let spot { alert.popoverPresentationController?.sourceRect = spot }
      if inOrca {
        alert.addAction(
          UIAlertAction(
            title: String(localized: "session.linkActionSheet.openInOrca", defaultValue: "Open in Orca browser"), style: .default
          ) { [weak self] _ in self?.openBrowser(text) })
      }
      alert.addAction(
        UIAlertAction(
          title: String(localized: "session.linkActionSheet.openInBrowser", defaultValue: "Open in system browser"), style: .default
        ) { _ in UIApplication.shared.open(url) })
      alert.addAction(
        UIAlertAction(title: String(localized: "session.linkActionSheet.copyLink", defaultValue: "Copy link"), style: .default) { _ in
          UIPasteboard.general.string = text
        })
      alert.addAction(UIAlertAction(title: String(localized: "common.cancel", defaultValue: "Cancel"), style: .cancel))
      present(alert, animated: true)
    }
  }

  /// Forks, and conversations moving between a terminal and a chat.
  private(set) lazy var moves = ConversationMoves(
    session: session, worktreeId: worktreeId, tabs: { [weak self] in self?.tabs.tabs ?? [] }, presenter: self
  ) { [weak self] sessionId, paneKey in
    self?.focus(sessionId: sessionId, paneKey: paneKey)
  }

  /// A tab write; the tabs subscription shows its result, and a refusal is said.
  private func run(_ write: @escaping () async throws -> Void) {
    Task {
      do {
        try await write()
      } catch {
        tell(Self.words(error))
      }
    }
  }

  // While this workspace is on screen, its own pushes don't alert (Settings › Notifications › Suppress while
  // focused).
  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    workspaceVisible = true
    fadeBars()
    updateNavigationAppearance()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if main != nil {
      markShownRead()
      noteOnScreen()
      return
    }
    PushCenter.viewing = (
      hostKey: (session.computer ?? session).host.id.uuidString, worktreeId: worktreeId, executionHost: session.server?.id)
    Self.visible = self
    setBackSwipe(navigationItem.backAction == nil)
    PiPCenter.shared.attachTranscript(to: view) { [weak self] in self?.pipFrame() }
    watchTitleSwipes(true)
    markShownRead()
    noteOnScreen()
    workerStrip.resume()
    updateStrip()
  }

  /// The session on screen, for a tapped alert about the workspace already open.
  private(set) static weak var visible: SessionViewController?

  /// The tab on screen as a picture-in-picture frame.
  private func pipFrame() -> PiPFrame? {
    let worktree = session.worktree(id: worktreeId)
    let name = bot?.name ?? worktree?.displayName ?? ""
    let workspaceWorking = worktree?.displayStatus == "working"
    let word = { (working: Bool) in
      working
        ? String(localized: "sidebar.cardSlot.working", defaultValue: "Working")
        : String(localized: "bots.row.idle", defaultValue: "Idle")
    }
    if let chat = split.front.current as? ChatViewController {
      let tail = chat.pipLines()
      // A terminal's transcript can lag behind the workspace's live agent status.
      let working = tail.working || (chat.model.isTerminalChat && workspaceWorking)
      return PiPFrame(title: name, status: word(working), working: working, lines: tail.lines, terminal: false)
    }
    if let terminal = split.front.shownTerminal {
      return PiPFrame(
        title: name, status: word(workspaceWorking), working: workspaceWorking,
        lines: terminal.pipLines().map { ($0, .terminal) }, terminal: true)
    }
    return nil
  }

  // MARK: Leaving with unsaved notes

  /// The open notes holding unsaved text, in the strip's order; one whose tab closed is dropped.
  private func openNotes() -> [(name: String, page: FilePreviewViewController)] {
    (split.second?.openNotes() ?? []) + tabs.tabs.compactMap { tab in
      let page = tab.id == shownTabId ? current as? FilePreviewViewController : unsavedNotes[tab.id]
      return page.flatMap { page in page.unsavedName.map { ($0, page) } }
    }
  }

  private func guardUnsavedNote() {
    if tabsLoaded, !unsavedNotes.isEmpty {
      let open = Set(hostTabs.tabs.map(\.id))
      unsavedNotes = unsavedNotes.filter { open.contains($0.key) }
    }
    if let main { return main.guardUnsavedNote() }
    let clean = openNotes().isEmpty
    guard clean == (navigationItem.backAction != nil) else { return }
    navigationItem.backAction = clean ? nil : UIAction { [weak self] _ in self?.askAboutUnsavedNotes() }
    if viewIfLoaded?.window != nil { setBackSwipe(clean) }
  }

  /// A swipe back would leave without asking.
  private func setBackSwipe(_ enabled: Bool) {
    navigationController?.interactivePopGestureRecognizer?.isEnabled = enabled
    navigationController?.interactiveContentPopGestureRecognizer?.isEnabled = enabled
  }

  /// Leaves only once every note is saved (MobileSessionLeaveDraftsSheet.tsx).
  private func askAboutUnsavedNotes() {
    let notes = openNotes()
    guard let first = notes.first else {
      navigationController?.popViewController(animated: true)
      return
    }
    let alert = UIAlertController(
      title: notes.count == 1
        ? String(format: String(localized: "session.sheets.saveChangesTo", defaultValue: "Save changes to %1$@?"), first.name)
        : String(localized: "session.sheets.saveChangesToNotes", defaultValue: "Save changes to \(notes.count) notes?"),
      message: String(localized: "session.sheets.editsOnPhone", defaultValue: "Your edits are only on this phone."),
      preferredStyle: .alert)
    let save = UIAlertAction(
      title: notes.count == 1
        ? String(localized: "common.save", defaultValue: "Save") : String(localized: "session.sheets.saveAll", defaultValue: "Save all"),
      style: .default
    ) { [weak self] _ in
      Task {
        let saves = notes.map { note in Task { await note.page.saveBeforeLeaving() } }
        var failed: [String] = []
        for (note, save) in zip(notes, saves) where await !save.value { failed.append(note.name) }
        guard let self, self.navigationController?.topViewController === self.page else { return }
        guard failed.isEmpty else {
          Toast.shared.show(
            failed.count == 1
              ? String(format: String(localized: "session.useMarkdownActions.saveNoteFailed", defaultValue: "Couldn't save %1$@"), failed[0])
              : String(localized: "session.useMarkdownActions.saveNotesFailed", defaultValue: "Couldn't save \(failed.count) notes"),
            kind: .error)
          return
        }
        self.navigationController?.popViewController(animated: true)
      }
    }
    alert.addAction(save)
    alert.addAction(
      UIAlertAction(title: String(localized: "session.sheets.dontSave", defaultValue: "Don’t save"), style: .destructive) {
        [weak self] _ in
        notes.forEach { $0.page.dropUnsaved() }
        self?.navigationController?.popViewController(animated: true)
      })
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", defaultValue: "Cancel"), style: .cancel))
    alert.preferredAction = save
    present(alert, animated: true)
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    workspaceVisible = false
    if main != nil { return noteOnScreen() }
    setBackSwipe(true)
    immersion.end()
    fadeBars(restoring: true)
    updateNavigationAppearance()
    if PushCenter.viewing?.worktreeId == worktreeId { PushCenter.viewing = nil }
    PiPCenter.shared.detachTranscript(from: view)
    watchTitleSwipes(false)
    noteOnScreen()
    workerStrip.pause()
  }

  /// Text size for what is on screen: the terminal's font in a terminal tab, the chat's text otherwise.
  private func openTextSize() {
    guard shownTerminal != nil else {
      present(ChatTextSettingsController.sheet(), animated: true)
      return
    }
    let navigation = UINavigationController(rootViewController: TerminalFontSettingsViewController())
    navigation.topViewController?.title = String(localized: "session.textSizeSheet.terminalTitle", defaultValue: "Terminal text")
    navigation.topViewController?.navigationItem.rightBarButtonItem = UIBarButtonItem(
      systemItem: .done, primaryAction: UIAction { [weak navigation] _ in navigation?.dismiss(animated: true) })
    if let sheet = navigation.sheetPresentationController {
      sheet.detents = [.medium(), .large()]
      sheet.prefersGrabberVisible = true
    }
    present(navigation, animated: true)
  }

  private func terminalMenu() -> [UIMenuElement] {
    var items = shownTerminal?.menuItems() ?? []
    if shownTerminal != nil, let layout = terminals.layoutMenu() { items.append(layout) }
    guard QuickCommands.areOffered(session: session, worktreeId: worktreeId) else { return items }
    return [
      UIAction(
        title: String(localized: "session.header.quickCommands", defaultValue: "Quick commands"), image: Lucide.squareChevronRight.image(size: 18)
      ) { [weak self] _ in self?.openQuickCommands() }
    ] + items
  }

  private func moreMenu() -> UIMenu {
    let shown = tabs.tabs.first { $0.id == shownTabId }
    // The desktop keeps no history for a plain folder or the Floating Workspace.
    let keepsHistory = worktreeId != Worktree.floatingId && !worktreeId.hasPrefix("folder:")
    var sections: [UIMenuElement] = []
    if session.connectionState == .connected, !creating {
      if let shown { sections += menu(for: shown, at: moreButton).children.prefix(1) }
      sections.append(UIMenu(options: .displayInline, children: terminalMenu()))
      sections.append(
        UIMenu(
          options: .displayInline,
          children: [
            UIAction(
              title: String(localized: "session.sheets.newTab", defaultValue: "New tab"), image: Lucide.plus.image(size: 18)
            ) { [weak self] _ in self?.openNewTab() }
          ]))
    } else if session.connectionState != .connected {
      sections.append(
        UIAction(
          title: String(localized: "session.header.reconnectToDesktop", defaultValue: "Reconnect to desktop"),
          image: Lucide.refreshCw.image(size: 18)
        ) { [weak self] _ in self?.session.nudge(retryRelay: true) })
    }
    var pages: [UIMenuElement] = [
      UIAction(
        title: String(localized: "session.header.fileExplorer", defaultValue: "File explorer"),
        image: Lucide.folderTree.image(size: 18)) { [weak self] _ in self?.openFiles() }
    ]
    if keepsHistory {
      pages.append(
        UIAction(
          title: String(localized: "session.headerMoreActionsSheet.agentHistory", defaultValue: "Agent history"),
          image: Lucide.history.image(size: 18)) { [weak self] _ in self?.openHistory() })
    }
    pages.append(
      UIAction(
        title: String(localized: "session.header.textSize", defaultValue: "Text size"),
        image: Lucide.aLargeSmall.image(size: 18)) { [weak self] _ in self?.openTextSize() })
    pages.append(
      UIAction(
        title: String(localized: "orcaios.rotationLock", defaultValue: "Lock screen orientation"),
        image: UIImage(systemName: "lock.rotation"), state: RotationLock.isOn ? .on : .off
      ) { [weak self] _ in RotationLock.toggle(in: self?.view.window?.windowScene) })
    if PiPCenter.shared.isSupported { pages.append(pipMenu()) }
    sections.append(UIMenu(options: .displayInline, children: pages))
    if let shown { sections.append(closeMenu(shown, at: moreButton)) }
    return UIMenu(children: sections)
  }

  private func pipMenu() -> UIMenu {
    UIMenu(
      title: String(localized: "orcaios.pip.start", defaultValue: "Picture in Picture"),
      image: UIImage(systemName: "pip"),
      children: [
        UIAction(
          title: String(localized: "orcaios.pip.open", defaultValue: "Open now"), image: UIImage(systemName: "pip.enter")
        ) { _ in PiPCenter.shared.start() },
        UIAction(
          title: String(localized: "orcaios.pip.onLeave", defaultValue: "Picture in Picture on leaving"),
          image: UIImage(systemName: "rectangle.on.rectangle"), state: PiPCenter.startsOnLeave ? .on : .off
        ) { _ in PiPCenter.startsOnLeave.toggle() },
        UIAction(
          title: String(localized: "orcaios.pip.compact", defaultValue: "Mini status bar"),
          image: UIImage(systemName: "rectangle.compress.vertical"), state: PiPCenter.usesCompactLayout ? .on : .off
        ) { _ in PiPCenter.usesCompactLayout.toggle() },
        UIAction(
          title: String(localized: "orcaios.pip.commands", defaultValue: "Show each command in Picture in Picture"),
          image: UIImage(systemName: "list.bullet.rectangle"), attributes: PiPCenter.usesCompactLayout ? .hidden : [],
          state: PiPCenter.showsCommands ? .on : .off
        ) { _ in PiPCenter.showsCommands.toggle() },
      ])
  }
}

/// A bot home's title: its face beside its name, then its state under them (MobileSessionTitleBlock.tsx).
private final class BotTitleView: UIView {
  private let avatar = BotAvatarView(size: 20)
  private let name = TextLabel(size: 17, weight: .semibold)
  private let status = UILabel()

  init() {
    super.init(frame: .zero)
    let top = UIStackView(arrangedSubviews: [avatar, name])
    top.spacing = 6
    top.alignment = .center
    let column = UIStackView(arrangedSubviews: [top, status])
    column.axis = .vertical
    column.alignment = .center
    column.spacing = 1
    column.translatesAutoresizingMaskIntoConstraints = false
    addSubview(column)
    column.pin(to: self)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func show(bot: Bot, status word: String, dot: UIColor) {
    avatar.show(bot)
    name.text = bot.name
    let line = NSMutableAttributedString(
      string: "●  ", attributes: [.foregroundColor: dot, .font: UIFont.systemFont(ofSize: 11)])
    line.append(NSAttributedString(string: word, attributes: [.foregroundColor: Palette.textSecondary, .font: UIFont.systemFont(ofSize: 13)]))
    status.attributedText = line
    accessibilityLabel = "\(bot.name), \(word)"
    isAccessibilityElement = true
  }
}

/// Calls back when a sheet is swiped away.
final class SheetCloser: NSObject, UIAdaptivePresentationControllerDelegate {
  private let closed: () -> Void
  init(_ closed: @escaping () -> Void) { self.closed = closed }
  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { closed() }
}

extension SessionViewController: LaunchPlaceProviding {
  var launchPlace: URL? { openLink(session, ["worktree": worktreeId]) }
}
