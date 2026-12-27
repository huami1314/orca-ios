import TipKit
import OrcaCore
import PhotosUI
import UIKit
import UniformTypeIdentifiers

/// One agent chat: the transcript over the glass composer.
final class ChatViewController: UIViewController {
  let model: ChatSessionModel
  private let transcriptGround: UIColor
  /// An older page was asked for and its rows are not in yet.
  private var olderPending = false
  private var lastInvisiblePage: TranscriptCursor?

  lazy var collection = UICollectionView(frame: .zero, collectionViewLayout: Self.layout())
  /// Runs under the navigation bar and the tab strip, which blur it with the soft scroll edge.
  var edgeScrollView: UIScrollView { collection }
  private var dataSource: UICollectionViewDiffableDataSource<Int, ChatLine>!
  let composer = ChatComposerView()
  /// What the next message quotes, shown over the composer until sent or dismissed.
  let trays = ChatTrays()
  let composerParts = ChatComposerParts()
  let quoteBar = ChatQuoteBar()
  private let dock = ChatDockView()
  let suggestions = ChatSuggestionPanel()
  lazy var mentions = ChatMentionMenu(
    .init(
      host: { [weak self] in self.flatMap { $0.model.isTerminalChat ? nil : $0.model.host } }, api: { [weak self] in self?.model.api },
      capabilities: { [weak self] in self?.model.capabilities ?? [] }, botId: { [weak self] in self?.botId },
      sessionId: { [weak self] in self.flatMap { $0.isBotChat ? $0.model.sessionId : nil } }))
  /// Dims the chat behind a full-screen composer.
  private let dim = UIView()
  var suggestionTask: Task<Void, Never>?
  /// The workspace this chat runs in: what agents it can switch to depends on it.
  var worktreeId: String?
  var terminalOptionsMenu: UIMenu?
  /// The options of the agents picked to switch to, by agent, as the host lists them here.
  private var targetOptions: [String: ChatOptions] = [:]
  private var loadingTargets: Set<String> = []
  private var lastAgent: String?
  private var lastCapabilities: Set<String>?
  /// Workspace files matching a query, for @ mentions.
  var searchFiles: ((String) async -> [String])?
  private let toBottom = UIButton(configuration: .glass())
  /// The composer is on its way over the bars, 1 once it has the whole screen; the page that has them fades them.
  var onWriting: ((CGFloat) -> Void)?
  /// Half open like a laptop: the conversation above the crease, everything typed or answered below it.
  private let creaseLayout = CreaseLayout()
  /// Where what floats over the transcript ends: the composer's top, or the crease above it.
  private let deck = UILayoutGuide()
  private(set) var projection = ChatProjection(rows: [], expanded: [], transcript: ChatTranscript()) {
    didSet { lineIndex = Dictionary(projection.lines.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first }) }
  }
  private var lineIndex: [ChatLine: Int] = [:]
  /// Every row's height, measured before the row shows and kept until what it draws changes.
  private var heights: [ChatLine: (stamp: RowStamp, height: CGFloat)] = [:]
  /// What a row off screen stands at until it is measured: its height at the last width, fitted to this one.
  private var guesses: [ChatLine: CGFloat] = [:]
  /// Many rows want measuring at once (a long chat opened, a new width): those near the reader first, the
  /// others a few a frame, so the page shows without waiting for all of them.
  private var measureLink: CADisplayLink?
  /// The list spans the screen, so the bar's soft edge does too; its rows keep clear of a bar at the side and a list
  /// beside the page.
  private var rowWidth: CGFloat { max(0, collection.bounds.inset(by: collection.safeAreaInsets).width) }
  private var measuredWidth: CGFloat = 0
  /// When that width last changed: the list puts its old offset back as the columns come to rest.
  private var widthChangedAt = ContinuousClock.now - .seconds(10)
  private var resizeAnchor: (line: ChatLine, y: CGFloat)?
  private var isResizing: Bool { widthChangedAt.duration(to: .now) < .seconds(1) }
  /// Where the reader is, to hold them there: before the width began to change, if it still does.
  private var heldAnchor: (line: ChatLine, y: CGFloat)? {
    if isResizing, let resizeAnchor, lineIndex[resizeAnchor.line] != nil { return resizeAnchor }
    return visibleAnchor()
  }
  /// Measures a row on a copy of its view that never shows.
  private var measureRow: (ChatLine, CGFloat) -> CGFloat = { _, _ in 1 }
  /// Rows on screen whose words type out or stream: these report their own height as it grows.
  private var liveRows: [ChatLine: UICollectionViewCell] = [:]
  private var expanded: Set<String> = []
  private var openThoughts: Set<String> = []
  /// Activity lines opened to their calls, and calls opened to their input and output.
  /// The runs the reader opened or closed themselves.
  private var openRuns: [String: Bool] = [:]
  /// Changed-files cards folded away, and those showing every file.
  private var foldedChanges: Set<String> = []
  private var allChanges: Set<String> = []
  /// The workspace's folder on its computer: an edit may spell a file whole or from there.
  var rootPath: String?
  /// Which paths in the chat's words are files; without it a path is a link by its looks.
  var fileLinks: ChatFileLinks?
  /// Waiting agent mail VoiceOver has been told of; nil until the chat has loaded.
  var heardMail: Set<String>?
  /// Long messages of the person's shown in full.
  private var openUserMessages: Set<String> = []
  private var lastWorking: Bool?
  /// Ticks each second while a line on screen counts time.
  private var liveClock: Timer?
  var followsBottom = true
  private var landing: Task<Void, Never>?
  let links = ChatLinkHandler()
  private let touchSpot = TouchSpot()
  /// Called when the agent starts or stops, or its latest words change: (working, latest text).
  var onActivity: ((Bool, String?) -> Void)?
  /// Types a command in a new terminal on the computer, such as an agent's login.
  var onRunInTerminal: ((String) -> Void)?
  var onSwitchAccount: (() -> Void)?
  private var askedLimit: String?
  /// Signs the account this agent runs on in again on its computer; nil where the phone can't.
  /// Signs the agent's account in again on its computer; the closure runs once it has.
  var onSignInAccount: ((String, @escaping () -> Void) -> Void)?
  /// The notice whose Sign in went through: it now only asks to send again.
  var signedInNotice: String?
  /// A new chat with the same agent, these words and images waiting in its composer.
  var onNewChat: ((String, [OutgoingAttachment]) -> Void)?
  /// Shows this chat's terminal in its place.
  var onShowTerminal: (() -> Void)?
  /// Another chat this one names, such as the one it was forked from.
  var onOpenChat: ((String) -> Void)?
  var onOpenSender: ((AgentMail.Sender, _ messageIds: [String]) -> Void)?
  /// A file path tapped in the transcript, as written there.
  var onOpenPath: ((String) -> Void)?
  var onOpenItem: ((String) -> Void)?
  /// What this chat is called and the link that opens it, for a dictation left running.
  var place: (() -> (title: String, link: URL?))?
  /// Fork from a response: a new chat holding this one through that item.
  var onFork: ((String) -> Void)?
  /// Read-only transcript for `/btw` answers.
  var readOnly = false
  private let emptyState = ChatEmptyStateView()
  /// `/btw question`: fork through the newest finished answer and ask there, beside this chat.
  var onSideQuestion: ((_ question: String, _ throughItemId: String) -> Void)?
  /// False while a teammate's agent can't be reached: nothing is queued for its host.
  var canReachAgent = true { didSet { composer.setSendAvailable(canReachAgent) } }
  /// Reads the images messages point at from the workspace's host.
  /// The bot whose chat this is.
  var botId: String?
  /// A bot's chat: its quiet answers (NO_REPLY) don't show their marker.
  var isBotChat = false
  private(set) lazy var cards = ChatCardStore(model: model)
  /// Where a card leads. One left nil keeps its button off the card.
  var onOpenAutomation: ((String) -> Void)?
  var onOpenBotAutomations: (() -> Void)?
  var onOpenBot: ((String) -> Void)?
  var onOpenBotPage: ((_ botId: String, _ page: ChatBotPage) -> Void)?
  var onGoogleSignIn: ((GoogleSetupRun) -> Void)?
  /// Reads the images messages point at from the workspace's host.
  var imageLoader: ChatImageLoader? {
    didSet {
      model.onImageUploaded = { [weak imageLoader] path, data in
        Task { @MainActor in imageLoader?.remember(path, data: data) }
      }
      imageLoader?.savedCopy = { [weak model] path in
        model.flatMap { ChatProjection.savedCopy(of: path, in: $0.transcript.items) }
      }
    }
  }
  private var lastReported: (Bool, String?)?

  init(model: ChatSessionModel, terminalGround: UIColor? = nil) {
    self.model = model
    transcriptGround = terminalGround ?? Palette.bgBase
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = transcriptGround
    collection.backgroundColor = transcriptGround
    collection.keyboardDismissMode = .interactive
    collection.delegate = self
    collection.alwaysBounceVertical = true
    view.addSubview(collection)
    collection.addGestureRecognizer(touchSpot)
    view.addSubview(composer)
    dim.backgroundColor = .black
    dim.alpha = 0
    dim.isUserInteractionEnabled = false
    dim.translatesAutoresizingMaskIntoConstraints = false
    view.insertSubview(dim, aboveSubview: collection)
    view.addSubview(dock)
    quoteBar.isHidden = true
    quoteBar.onDismiss = { [weak self] in self?.setQuote(nil) }
    view.addSubview(quoteBar)
    view.addSubview(trays)
    view.addSubview(suggestions)
    collection.translatesAutoresizingMaskIntoConstraints = false

    toBottom.configuration?.image = UIImage(
      systemName: "arrow.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .bold))
    toBottom.configuration?.baseForegroundColor = Palette.textPrimary
    toBottom.configuration?.cornerStyle = .capsule
    toBottom.configuration?.contentInsets = .init(top: 8, leading: 8, bottom: 8, trailing: 8)
    toBottom.translatesAutoresizingMaskIntoConstraints = false
    toBottom.alpha = 0
    toBottom.accessibilityLabel = String(localized: "chat.scrollToBottom", defaultValue: "Scroll to bottom")
    toBottom.addAction(
      UIAction { [weak self] _ in
        guard let self else { return }
        self.collection.setContentOffset(self.collection.contentOffset, animated: false)
        self.unpin()
        self.followsBottom = true
        self.scrollToBottom(animated: true)
      }, for: .primaryActionTriggered)
    view.addSubview(toBottom)
    view.addLayoutGuide(deck)

    // The list spans the page; everything else stays clear of a bar at the side.
    let safe = view.safeAreaLayoutGuide
    toBottomEdge = toBottom.bottomAnchor.constraint(equalTo: view.topAnchor)
    // With the keyboard up on a wide screen there is little room: the queue scrolls in what is left.
    let trayRoom = dock.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor)
    trayRoom.priority = .init(710)
    NSLayoutConstraint.activate([
      collection.topAnchor.constraint(equalTo: view.topAnchor),
      collection.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      collection.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      composer.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
      composer.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
      deck.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
      deck.widthAnchor.constraint(equalTo: safe.widthAnchor),
      deck.heightAnchor.constraint(equalToConstant: 0),
      toBottom.centerXAnchor.constraint(equalTo: composer.centerXAnchor),
      toBottom.widthAnchor.constraint(equalToConstant: 44),
      toBottom.heightAnchor.constraint(equalToConstant: 44),
      toBottomEdge,
      suggestions.bottomAnchor.constraint(equalTo: deck.bottomAnchor),
      dock.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
      quoteBar.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: Spacing.lg),
      quoteBar.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -Spacing.lg),
      quoteBar.bottomAnchor.constraint(equalTo: deck.bottomAnchor, constant: -Spacing.xs),
      trays.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
      trays.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
      trayRoom,

      suggestions.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
      suggestions.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
      dim.topAnchor.constraint(equalTo: view.topAnchor),
      dim.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      dim.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      dim.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    dockAboveQuote = trays.bottomAnchor.constraint(equalTo: deck.bottomAnchor)
    dockAboveQuote?.isActive = true
    dockStacked = [dock.leadingAnchor.constraint(equalTo: safe.leadingAnchor), dock.bottomAnchor.constraint(equalTo: trays.topAnchor)]
    NSLayoutConstraint.activate(dockStacked)
    view.keyboardLayoutGuide.usesBottomSafeArea = true
    creaseLayout.rest = [
      collection.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      // Rides the keyboard; at rest it sits on the home indicator's safe area.
      composer.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
      deck.bottomAnchor.constraint(equalTo: composer.topAnchor),
    ]
    NSLayoutConstraint.activate(creaseLayout.rest)
    registerForTraitChanges([CreaseTrait.self]) { (self: Self, _) in self.view.setNeedsLayout() }

    setUpComposer()
    composer.onToken = { [weak self] token in self?.suggest(token) }
    composer.keepsMentionOpen = { [weak self] query, start in self?.mentions.keepsOpen(query, start) ?? false }
    let uploader = model
    composer.upload = { attachment, progress in try await uploader.upload(attachment, progress: progress) }
    // Full screen: the field grows over the bars to the top of the screen, the chat dims behind it.
    composer.fullTextHeight = { [weak self] in
      guard let self else { return 0 }
      var top = self.view.safeAreaInsets.top + Spacing.md
      if self.onWriting != nil, let window = self.view.window {
        top = max(0, self.view.convert(CGPoint(x: 0, y: window.safeAreaInsets.top), from: window).y) + Spacing.sm
      }
      let room = self.composer.frame.maxY - top
      return room - (self.composer.frame.height - self.composer.textView.frame.height)
    }
    composer.onFullScreen = { [weak self] progress in
      // Faded and out of the way; holding them under the bar would push the composer below the keys.
      trayRoom.isActive = progress == 0
      self?.dim.alpha = 0.22 * progress
      self?.dock.alpha = 1 - progress
      self?.trays.alpha = 1 - progress
      self?.onWriting?(progress)
    }
    composer.contextRing.addAction(
      UIAction { [weak self] _ in
        guard let self, let usage = self.composer.contextRing.usage else { return }
        let compact = self.canCompact ? { [weak self] in self?.compact() } as (() -> Void) : nil
        self.present(ContextUsageViewController.sheet(usage, onCompact: compact), animated: true)
      }, for: .touchUpInside)  // A bare UIControl never sends primaryActionTriggered.
    composer.onPickPhotos = { [weak self] in self?.pickPhotos() }
    composer.onTakePhoto = { [weak self] in self?.takePhoto() }
    composer.onPickFiles = { [weak self] in self?.pickFiles() }
    composer.onOpenImages = { [weak self] images, index in
      self?.present(ImageViewerController(sources: images.map { .image($0) }, index: index), animated: true)
    }
    composer.onError = { [weak self] message in self?.say(message) }
    dock.onOpen = { [weak self] task in self?.openBackgroundTask(task) }
    dock.onSubagent = { [weak self] agent in self?.openSubagent(agent) }
    dock.onWorker = { [weak self] worker in self?.openWorker(worker.id) }
    dock.onRunning = { [weak self] in self?.showRunning() }
    dock.onCancelSwitch = { [weak self] in self?.pickAgent(nil) }
    dock.onGoal = { [weak self] change in
      guard let self else { return }
      Task { if let refusal = await self.model.changeGoal(change) { self.say(refusal) } }
    }
    dock.onStop = { [weak self] taskId in
      guard let self else { return }
      Task { if let refusal = await self.model.stopBackgroundTask(taskId) { self.say(refusal) } }
    }
    composer.onStop = { [weak self] in
      if self?.model.isTerminalChat == true {
        Task { if let self, let failure = await self.model.stopTerminal() { self.say(Self.words(for: failure, sending: .stop)) } }
        return
      }
      Task { if let refusal = await self?.model.stopTurn() { self?.say(refusal) } }
    }
    composer.onHeightChange = { [weak self] in self?.view.setNeedsLayout() }
    configureDataSource()
    // Text size, font or spacing changed: every row lays out again.
    NotificationCenter.default.addObserver(forName: ChatTextSettings.changed, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        var snapshot = self.dataSource.snapshot()
        snapshot.reconfigureItems(snapshot.itemIdentifiers)
        self.dataSource.apply(snapshot, animatingDifferences: false)
        self.heights.removeAll()
        self.relayout()
      }
    }
    emptyState.translatesAutoresizingMaskIntoConstraints = false
    view.insertSubview(emptyState, aboveSubview: collection)
    NSLayoutConstraint.activate([
      emptyState.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      emptyState.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
      emptyState.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
    ])
    let emptyBottom = emptyState.bottomAnchor.constraint(equalTo: readOnly ? view.safeAreaLayoutGuide.bottomAnchor : deck.bottomAnchor)
    // A composer over the whole screen ends it above its own start.
    emptyBottom.priority = .init(740)
    emptyBottom.isActive = true
    let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
    pinch.delaysTouchesBegan = false
    collection.addGestureRecognizer(pinch)
    model.start()
    if !model.isTerminalChat { Task { await model.loadOptions() } }
    if readOnly {
      composer.isHidden = true
      dock.isHidden = true
      quoteBar.isHidden = true
    }
  }

  private var pinchedFrom = ChatTextSettings.defaultSize

  /// Two fingers step the chat's text size a point at a time, in every chat (mobile-native-chat-pinch-zoom.tsx).
  @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
    switch pinch.state {
    case .began: pinchedFrom = ChatTextSettings.current.size
    case .changed:
      let size = min(ChatTextSettings.maxSize, max(ChatTextSettings.minSize, Int((CGFloat(pinchedFrom) * pinch.scale).rounded())))
      guard size != ChatTextSettings.current.size else { return }
      UISelectionFeedbackGenerator().selectionChanged()
      ChatTextSettings.current.size = size
    default: break
    }
  }

  override func viewWillLayoutSubviews() {
    super.viewWillLayoutSubviews()
    // Read above, typed below: scrolling what is read leaves the keyboard be.
    collection.keyboardDismissMode = view.crease == nil ? .interactive : .none
    creaseLayout.update(view) { band, keys in
      let end = deck.bottomAnchor.constraint(equalTo: view.topAnchor, constant: band.minY)
      end.priority = .defaultHigh
      deckEnd = end
      return [
        composer.bottomAnchor.constraint(equalTo: view.topAnchor, constant: keys), end,
        deck.bottomAnchor.constraint(lessThanOrEqualTo: composer.topAnchor),
        collection.bottomAnchor.constraint(equalTo: view.topAnchor, constant: band.minY),
      ]
    }
    settleDeck()
    let keys = creaseLayout.band != nil ? creaseLayout.keys : view.keyboardLayoutGuide.layoutFrame.minY
    // Never so tall that nothing is left of the chat, nor past the keys.
    let atRest = keys >= view.bounds.maxY - view.safeAreaInsets.bottom - 1
    composer.room = atRest ? .infinity : (keys - view.safeAreaInsets.top) * 0.65
    // Beside a list, the card rests level with the list's bar, which sits in the home indicator's margin.
    let beside = creaseLayout.band == nil && atRest && splitViewController?.isCollapsed == false
    let level = beside ? max(0, view.safeAreaInsets.bottom - Self.barMargin) : 0
    if let rest = creaseLayout.rest.first(where: { $0.firstItem === composer }), rest.constant != level { rest.constant = level }
  }

  /// How far the system's bottom bar keeps its buttons from the screen's edge, less the composer's own margin.
  private static let barMargin: CGFloat = 16

  /// The way to the end sits just over whatever is over the composer: a dock that is hidden still has its frame.
  private var toBottomEdge: NSLayoutConstraint!
  /// The dock on a line of its own over the cards, or on the pills' line.
  private var dockStacked: [NSLayoutConstraint] = []
  private var dockBeside: [NSLayoutConstraint] = []
  /// Where what sits over the composer ends in the laptop posture.
  private var deckEnd: NSLayoutConstraint?

  /// Standing like a laptop, the pills take the crease itself, in one line, where nothing is read; a card's words
  /// stay above it.
  private func settleDeck() {
    let pills = composerParts.pills
    let last = trays.arrangedSubviews.last { !$0.isHidden }
    let onCrease = creaseLayout.band != nil && quoteBar.isHidden && (last == nil || last === pills)
    if let band = creaseLayout.band {
      let end = onCrease ? band.maxY + Spacing.sm : band.minY
      if deckEnd?.constant != end { deckEnd?.constant = end }
    }
    let beside = onCrease && last != nil
    guard beside == dockBeside.isEmpty else { return }
    NSLayoutConstraint.deactivate(beside ? dockStacked : dockBeside)
    // The dock keeps a margin before its glass.
    dockBeside = beside
      ? [dock.leadingAnchor.constraint(equalTo: pills.end, constant: Spacing.sm - Spacing.lg), dock.bottomAnchor.constraint(equalTo: pills.bottomAnchor)] : []
    NSLayoutConstraint.activate(beside ? dockBeside : dockStacked)
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    // The transcript scrolls under the composer; its last row stops above it.
    // The docked strips sit over the transcript's tail too.
    let top: CGFloat
    if readOnly {
      top = view.bounds.height - view.safeAreaInsets.bottom
    } else {
      top = min(
        dock.isHidden ? .infinity : dock.frame.minY, trays.frame.minY, quoteBar.isHidden ? composer.frame.minY : quoteBar.frame.minY)
    }
    if abs(toBottomEdge.constant - (top - Spacing.sm)) > 0.5 { toBottomEdge.constant = top - Spacing.sm }
    // The list ends at a crease; its controls reach over it only when the keyboard has the lower half.
    let bottom =
      Spacing.sm
      + (creaseLayout.band.map { max(0, $0.minY - top) } ?? view.bounds.height - top - view.safeAreaInsets.bottom)
    // Rows wrap at the list's width: a new width measures them all again.
    if rowWidth != measuredWidth {
      // Unfolding changes the width a few times over: the row read before the first is the one to come back to.
      if !isResizing { resizeAnchor = followsBottom ? nil : visibleAnchor() }
      let scale = measuredWidth / max(1, rowWidth)
      measuredWidth = rowWidth
      widthChangedAt = .now
      // One line stays one line; words over several take more or fewer.
      for (line, known) in heights { guesses[line] = known.height > 48 ? max(48, known.height * scale) : known.height }
      heights.removeAll()
      if SplitResize.isLive {
        relayoutLive()
      } else {
        measuresLive = false
        relayout()
        // As the columns beside it move, the list skips that pass; asked again after the layout, it takes the new width.
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          relayout()
          fitPinRoom()
          if followsBottom, !isPinning { scrollToBottom(animated: false) }
        }
      }
    }
    if tailInset != bottom {
      keepTailInSight(over: bottom)
      collection.verticalScrollIndicatorInsets.bottom = bottom
      fitPinRoom()
      if followsBottom, !isPinning {
        if .now < tailGlidesUntil { glideToBottom() } else { scrollToBottom(animated: false) }
      }
    }
  }

  /// The composer rose, with the keyboard or by a line: what stood over it stands over it still. Seeing the end is
  /// following it, also after a scroll by hand and with a sent message held at the top.
  private func keepTailInSight(over bottom: CGFloat) {
    let offset = collection.contentOffset.y
    let sawEnd = offset >= plainEnd - 8
    let rise = bottom - tailInset
    tailInset = bottom
    guard rise > 0, view.window != nil, !collection.isTracking, !isPinning else { return }
    if sawEnd {
      guard plainEnd > offset + 1 else { return }
      isPinned = false
      followsBottom = true
    } else if !followsBottom, rise > 100 {
      fitPinRoom()
      stopFollowing()
      collection.contentOffset.y = min(offset + rise, max(offset, plainEnd))
    }
  }

  /// The queue over the composer just grew or shrank: the conversation glides to its new end with it. The cards
  /// can take more than one pass to settle.
  var tailGlidesUntil = ContinuousClock.now

  private func glideToBottom() {
    stopFollowing()
    collection.layoutIfNeeded()
    fitPinRoom()
    let target = bottomOffset
    guard abs(target - collection.contentOffset.y) < collection.bounds.height else { return settleAtBottom() }
    UIView.animate(springDuration: 0.34, bounce: 0, options: .allowUserInteraction) { self.collection.contentOffset.y = target }
  }

  private var wasConnected = true
  private var updatedAt = ContinuousClock.now
  private var updateWaits = false

  /// While the list scrolls, what streams in is drawn a few times a second: the scroll gets the frames.
  private func waitsForScroll() -> Bool {
    guard collection.isDragging || collection.isDecelerating, !animatesNextChange, pinExpected == nil else { return false }
    let left = .milliseconds(250) - updatedAt.duration(to: .now)
    guard left > .zero else { return false }
    if !updateWaits {
      updateWaits = true
      Task { [weak self] in
        try? await Task.sleep(for: left)
        self?.updateWaits = false
        self?.setNeedsUpdateProperties()
      }
    }
    return true
  }

  override func updateProperties() {
    super.updateProperties()
    guard !waitsForScroll() else { return }
    defer { updatedAt = .now }
    let connected = model.host.map { $0.connectionState == .connected } ?? true
    if connected, !wasConnected {
      imageLoader?.retryFailed()
      fileLinks?.recheck()
    }
    wasConnected = connected
    projection = ChatProjection(
      rows: model.rows, expanded: expanded, openThoughts: openThoughts, openRuns: openRuns, transcript: model.transcript,
      showsQuestionCalls: model.isTerminalChat, speaksUp: liveLineSpeaksUp, older: showsOlder, showsChanges: !isBotChat, root: rootPath, workers: model.workers,
      cards: ChatCardScope(isBotChat: isBotChat, answeredMail: answeredMail, attention: Set(model.dockWorkers.filter(\.staysInSight).map(\.dispatchId)),
        receipts: model.workerReceipts.map(\.askedAt)), waitingMail: model.waitingMail)
    projection.place(model.workerReceipts)
    announceWaitingMail()
    showEmptyState()
    if let open = retrySheet, !(projection.pending[open.id].map(Self.isStuck) ?? false) {
      retrySheet = nil
      if presentedViewController === open.sheet { dismiss(animated: true) }
    }
    var snapshot = NSDiffableDataSourceSnapshot<Int, ChatLine>()
    snapshot.appendSections([0])
    snapshot.appendItems(projection.lines)
    snapshot.reconfigureItems(projection.lines)
    // A turn ending folds its thoughts and calls into one line: animated, so they gather rather than vanish.
    let folding = lastWorking == true && !model.isWorking && fadesNewLines
    // A tap that opens or closes a row animates it, so its contents unfold instead of popping in.
    let animated = folding || animatesNextChange
    animatesNextChange = false
    let firstLine = dataSource.snapshot().itemIdentifiers.first
    let stale = dropStaleHeights()
    measureNear()
    if animated {
      dataSource.apply(snapshot, animatingDifferences: true) { [weak self] in
        guard let self else { return }
        if self.followsBottom { self.scrollToBottom(animated: false) } else { self.clampOffset() }
      }
      // Rows that only changed height move to it with the rest.
      if stale { collection.performBatchUpdates(nil) }
    } else {
      // Whatever changes above the reader (an older page read in, a row resized), the row they are on stays put.
      let anchor = followsBottom ? visibleAnchor() : heldAnchor
      dataSource.apply(snapshot, animatingDifferences: false)
      collection.layoutIfNeeded()
      if readLiveHeights() || stale {
        collection.collectionViewLayout.invalidateLayout()
        collection.layoutIfNeeded()
      }
      hold(anchor)
    }
    pinSentMessage()
    if olderPending, projection.lines.first != firstLine {
      olderPending = false
      // Still near the top: the next page now, not when the reader hits the edge.
      DispatchQueue.main.async { [weak self] in self?.loadOlderNearTop() }
    }
    composer.setWorking(model.isWorking)
    if model.isTerminalChat { composer.setSendAvailable(model.takesTerminalInput) }
    // A turn's end moves the goal's time and status; read them again.
    if lastWorking == true, !model.isWorking {
      settlePin()
      Task { await model.refreshOptions() }
      buzzPending = true
      DispatchQueue.main.async { [weak self] in self?.buzzIfDone() }
    }
    // The host offers another account only once the limit has cut the turn.
    if let cut = model.usageLimit?.turnItemId, cut != askedLimit {
      askedLimit = cut
      Task { await model.refreshOptions() }
    }
    if lastWorking == true, !model.isWorking { fileLinks?.recheck() }
    lastWorking = model.isWorking
    updateLiveClock()
    if !readOnly {
      dock.show(
        // Like background tasks, only what still runs: stopped ones stay in the transcript, not here.
        tasks: model.transcript.backgroundTasks,
        subagents: model.transcript.subagents.map(currentSubagent).filter { $0.state == "working" },
        workers: model.dockWorkers.isEmpty ? model.workers.filter(\.isWorking) : [], docked: model.dockWorkers,
        asking: Set(model.workerApprovals.map(\.dispatchId)), stopsAll: model.stopsBackgroundTasks,
        unlisted: model.transcript.hasUnlistedTasks, goal: model.goal,
        pending: model.pendingSwitch.map { target in
          ChatDockView.PendingAgent(
            agent: target.agent, name: Self.agentName(target.agent), viaCli: target.via == "cli",
            cancellable: !model.isSwitchingAgent)
        })
    }
    if projection.lines.isEmpty, model.transcript.hasOlder, let cursor = model.transcript.oldestCursor,
      cursor != lastInvisiblePage, !model.isLoadingOlder {
      lastInvisiblePage = cursor
      let model = model
      Task { await model.loadOlder() }
    }
    view.setNeedsLayout()
    updateTrays()
    updateModelChip()
    composer.contextRing.show(model.contextUsage)
    // The newest words of the agent in this turn; before its first there are none, never the last turn's reply.
    var latest: String?
    search: for line in projection.lines.reversed() {
      switch line {
      case .answer(let id):
        guard case .message(let message)? = projection.items[id]?.body, !message.text.isEmpty else { continue }
        latest = BotMention.plain(message.text)
        break search
      case .user: break search
      default: continue
      }
    }
    let report = (model.isWorking, latest.map { String($0.suffix(2000)) })
    if lastReported.map({ $0.0 != report.0 || $0.1 != report.1 }) ?? true {
      lastReported = report
      onActivity?(report.0, report.1)
    }
  }

  /// The running turn's clock and a retry's countdown move by the second; a usage limit's card changes once,
  /// when it resets.
  private func updateLiveClock() {
    let counts = projection.lines.contains { line in
      switch line {
      case .working: model.transcript.retry?.retryAt != nil
      case .work(let key): projection.work[key]?.running == true
      default: false
      }
    }
    let reset = model.usageLimit?.resumesAt.map { $0 / 1000 - Date().timeIntervalSince1970 }.flatMap { $0 > 0 ? $0 : nil }
    guard view.window != nil, counts || reset != nil else {
      liveClock?.invalidate()
      liveClock = nil
      return
    }
    let interval = counts ? 1 : min(reset ?? 1, 3600) + 0.5
    if let liveClock, liveClock.isValid, abs(liveClock.timeInterval - interval) < 5 { return }
    liveClock?.invalidate()
    liveClock = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
  }

  private func tick() {
    // Redrawing under a finger would stop the scroll it is making.
    guard !collection.isDragging, !collection.isDecelerating else { return }
    var snapshot = dataSource.snapshot()
    let ticking = snapshot.itemIdentifiers.filter { line in
      switch line {
      case .working: true
      case .work(let key): projection.work[key]?.running == true
      case .status(let id): id == model.usageLimit?.noticeId
      default: false
      }
    }
    for case .status(let id) in ticking { heights[.status(id: id)] = nil }
    snapshot.reconfigureItems(ticking)
    dataSource.apply(snapshot, animatingDifferences: false)
  }

  private func showEmptyState() {
    let state = ChatEmptyState(model, isEmpty: projection.lines.isEmpty)
    emptyState.show(state)
    // Nothing can be sent to a chat that can never be read.
    guard !readOnly, state?.isFinal == true || collection.isHidden else { return }
    let final = state?.isFinal == true
    if final { view.endEditing(true) }
    for part in [collection, composer] { part.isHidden = final }
  }

  static func agentName(_ agent: String) -> String { NewWorkspaceViewController.agentNames[agent] ?? agent }

  private func updateModelChip() {
    if let settings = model.terminalSettings { return showTerminalOptions(settings) }
    sayRefusedPick()
    let capabilities = model.capabilities
    if capabilities != lastCapabilities {
      // An updated Orca, or the first answer of one just opened: what the chat may do is different.
      if lastCapabilities != nil { Task { await model.hostChanged() } }
      lastCapabilities = capabilities
    }
    if let agent = model.agent, agent != lastAgent {
      // The chat runs another agent now: its models and levels are different.
      if lastAgent != nil { Task { await model.loadOptions() } }
      lastAgent = agent
    }
    if let target = model.pendingSwitch {
      loadTarget(target.agent)
      let options = targetOptions[target.agent]?.applying(target)
      let title = options?.currentModel?.label ?? target.modelLabel ?? Self.agentName(target.agent)
      composer.setModel(
        title: title, detail: options.flatMap(Self.chipEffort), fullAccess: target.permissionMode == ChatPermissionMode.fullAccess.rawValue,
        menu: optionsMenu(options) { [weak self] key, value in
          guard let self, let listed = self.targetOptions[target.agent], let target = self.model.pendingSwitch else { return }
          self.pickAgent(listed.changing(key, to: value, in: target))
        })
      return
    }
    guard let options = model.shownOptions else {
      let agent = model.canSwitchAgent ? model.agent : nil
      composer.setModel(title: agent.map(Self.agentName), menu: agent == nil ? nil : optionsMenu(nil) { _, _ in })
      return
    }
    // "Opus 5.5 Med": the model's label, then the effort's.
    composer.setModel(
      title: options.currentModel?.label ?? (model.canSwitchAgent ? model.agent.map(Self.agentName) : nil),
      detail: Self.chipEffort(options), fullAccess: model.permissions?.isFullAccess == true, waits: model.holdsPicks,
      menu: optionsMenu(options) { [weak self] key, value in self?.setOption(key, value) })
  }

  /// The chip uses the short effort names: Med, XHigh (native-chat-session-option-labels.ts).
  static func chipEffort(_ options: ChatOptions) -> String? {
    let choice = options.currentModel?.efforts.first { $0.id == options.effort }
    return switch choice?.id {
    case "medium": "Med"
    case "xhigh": "XHigh"
    default: choice?.label
    }
  }

  /// The models and levels of the agent the chat switches to, read once.
  private func loadTarget(_ agent: String) {
    guard targetOptions[agent] == nil, loadingTargets.insert(agent).inserted else { return }
    let selector = worktreeId.flatMap { $0 == "global-floating-terminal" || $0.hasPrefix("shared:") ? nil : "id:\($0)" }
    Task { [weak self] in
      let options = try? await self?.model.modelCatalog(agent: agent, worktree: selector)
      guard let self else { return }
      self.loadingTargets.remove(agent)
      guard let options else { return }
      self.targetOptions[agent] = options
      self.updateModelChip()
    }
  }

  private func pickAgent(_ target: ChatTargetSelection?) {
    UISelectionFeedbackGenerator().selectionChanged()
    Task {
      if let refusal = await model.pickAgent(target) { say(refusal) }
    }
  }

  /// The agents this chat can go to with its next message, asked for as the menu opens.
  private func agentMenu() -> UIMenu? {
    guard !model.isTerminalChat, let current = model.agent, let worktreeId else { return nil }
    guard model.canSwitchAgent else {
      // The row says why, and what would let it.
      let host = model.host?.name ?? ""
      guard !host.isEmpty else { return nil }
      let row = UIAction(
        title: Self.agentName(current),
        subtitle: model.host?.connectionState == .connected
          ? String(localized: "chat.harnessSwitch.hostOutdated", defaultValue: "Switching needs a newer version on \(host)")
          : String(localized: "chat.harnessSwitch.hostUnreachable", defaultValue: "Can't reach \(host)"),
        image: AgentMark.menuImage(for: current, size: 18), attributes: .disabled, state: .on
      ) { _ in }
      let menu = UIMenu(
        title: String(localized: "chat.sessionOptionPickers.agent", defaultValue: "Agent"), image: Lucide.bot.image(size: 18), children: [row])
      menu.subtitle = Self.agentName(current)
      return menu
    }
    let selected = model.pendingSwitch?.agent ?? current
    let menu = UIMenu(
      title: String(localized: "chat.sessionOptionPickers.agent", defaultValue: "Agent"), image: Lucide.bot.image(size: 18),
      children: [
        UIDeferredMenuElement.uncached { [weak self] done in
          Task {
            guard let self else { return done([]) }
            let listed = await self.model.chatAgents(worktreeId: worktreeId)
            var agents = listed ?? []
            if !agents.contains(current) { agents.insert(current, at: 0) }
            var rows: [UIMenuElement] = agents.map { agent in
              UIAction(
                title: Self.agentName(agent),
                subtitle: agent == current && selected != current
                  ? String(localized: "chat.harnessSwitch.currentAgent", defaultValue: "Current") : nil,
                image: AgentMark.menuImage(for: agent, size: 18), attributes: self.model.isSwitchingAgent ? .disabled : [],
                state: agent == selected ? .on : .off
              ) { [weak self] _ in
                guard agent != selected else { return }
                self?.pickAgent(agent == current ? nil : ChatTargetSelection(agent: agent))
              }
            }
            if listed == nil {
              rows.append(
                UIAction(
                  title: String(localized: "chat.harnessSwitch.loadFailed", defaultValue: "Couldn't load agents"),
                  attributes: .disabled) { _ in })
            }
            done(rows)
          }
        }
      ])
    menu.subtitle = Self.agentName(selected)
    return menu
  }

  /// The models to pick from: the newest of each family and the one in use, then the rest under More.
  func modelItems(_ options: ChatOptions, agent: String?, set: @escaping (String, String) -> Void) -> [UIMenuElement] {
    let current = options.currentModel
    let action: (ChatOptions.Model) -> UIAction = { choice in
      UIAction(title: choice.label, subtitle: ChatModelSearchController.detail(choice), state: choice.id == current?.id ? .on : .off) {
        _ in set("model", choice.id)
      }
    }
    let groups = ChatModelGroups(options.models, agent: agent, selected: current?.id)
    var items: [UIMenuElement] = groups.current.map(action)
    if let search = modelSearch(options, set: set) { items.insert(UIMenu(options: .displayInline, children: [search]), at: 0) }
    if !groups.legacy.isEmpty {
      items.append(
        UIMenu(
          title: String(localized: "chat.sessionOptionRows.moreModels", defaultValue: "More models"),
          image: UIImage(systemName: "ellipsis.circle"), children: groups.legacy.map(action)))
    }
    return items
  }

  /// The chip's menu (native-chat session options), in levels: the agent, the model and the effort as submenus
  /// naming the current choice, the toggles beside them. Under Model, the newest of each family and the one in
  /// use; the rest under More. Without `options`, only the agent.
  private func optionsMenu(_ options: ChatOptions?, set: @escaping (String, String) -> Void) -> UIMenu {
    let title = String(localized: "chat.sessionOptionCopy.sessionOptions", defaultValue: "Session options")
    let agents = agentMenu()
    guard let options else { return UIMenu(title: title, children: [agents].compactMap { $0 }) }
    let current = options.currentModel
    let all = options.models.filter { !$0.id.isEmpty }
    let modelItems = modelItems(options, agent: model.pendingSwitch?.agent ?? model.agent, set: set)
    let modelMenu = UIMenu(
      title: String(localized: "chat.sessionOptionCopy.model", defaultValue: "Model"), image: UIImage(systemName: "cpu"),
      children: modelItems)
    modelMenu.subtitle = current?.label
    var children: [UIMenuElement] = [agents].compactMap { $0 }
    if !all.isEmpty { children.append(modelMenu) }
    if let efforts = current?.efforts, !efforts.isEmpty {
      let effortMenu = UIMenu(
        title: String(localized: "chat.sessionOptionCopy.effort", defaultValue: "Effort"), image: UIImage(systemName: "gauge.with.dots.needle.50percent"),
        children: efforts.map { effort in
          UIAction(title: Self.effortLabel(effort), state: effort.id == options.effort ? .on : .off) { _ in
            set("effort", effort.id)
          }
        })
      effortMenu.subtitle = efforts.first { $0.id == options.effort }.map(Self.effortLabel)
      children.append(effortMenu)
    }
    if let permissions = permissionMenu(set) { children.append(permissions) }
    var toggles: [UIMenuElement] = []
    // Codex: a lone Fast tier is a toggle like Claude's; several tiers are picked from Speed.
    if let current, !current.serviceTiers.isEmpty {
      let tier = options.serviceTier ?? "default"
      if let fast = current.loneFastTier {
        let on = tier == fast.id
        toggles.append(
          UIAction(
            title: String(localized: "chat.sessionOptionCopy.fastMode", defaultValue: "Fast mode"), image: UIImage(systemName: "hare"),
            state: on ? .on : .off
          ) { _ in set("serviceTier", on ? "default" : fast.id) })
      } else {
        let standard = (id: "default", label: String(localized: "chat.sessionOptionCopy.standard", defaultValue: "Standard"))
        let speeds = [standard] + current.serviceTiers.map { (id: $0.id, label: $0.label) }
        let speedMenu = UIMenu(
          title: String(localized: "chat.sessionOptionCopy.speed", defaultValue: "Speed"), image: UIImage(systemName: "hare"),
          children: speeds.map { speed in
            UIAction(title: speed.label, state: speed.id == tier ? .on : .off) { _ in
              set("serviceTier", speed.id)
            }
          })
        speedMenu.subtitle = speeds.first { $0.id == tier }?.label
        children.append(speedMenu)
      }
    } else if options.fastModeSupported, current?.supportsFastMode ?? true {
      let on = options.fastMode == true
      toggles.append(
        UIAction(
          title: String(localized: "chat.sessionOptionCopy.fastMode", defaultValue: "Fast mode"), image: UIImage(systemName: "hare"),
          state: on ? .on : .off
        ) { _ in set("fastMode", on ? "false" : "true") })
    }
    if options.planModeSupported {
      let planning = options.interactionMode == "plan"
      toggles.append(
        UIAction(
          title: String(localized: "chat.notice.plan", defaultValue: "Plan"), image: UIImage(systemName: "list.bullet.clipboard"),
          state: planning ? .on : .off
        ) { _ in set("interactionMode", planning ? "default" : "plan") })
    }
    if !toggles.isEmpty { children.append(UIMenu(options: .displayInline, children: toggles)) }
    let menu = UIMenu(title: title, children: children)
    if model.pendingSwitch == nil {
      menu.subtitle =
        !model.isReachable
        ? String(localized: "chat.sessionOptionPickers.onAttach", defaultValue: "Applies when the chat attaches")
        : model.pickedOptions.isEmpty ? nil : String(localized: "chat.sessionOptionPickers.applying", defaultValue: "Applying…")
    }
    return menu
  }

  /// "Opus isn't available in this chat. Kept Sonnet.", for a pick held until the computer was back.
  private func sayRefusedPick() {
    guard let refused = model.refusedPick, let options = model.options else { return }
    model.clearRefusedPick()
    func name(_ value: String?) -> String {
      let label: String? =
        switch refused.key {
        case "model": options.models.first { $0.id == value }?.label
        case "effort": options.currentModel?.efforts.first { $0.id == value }.map(Self.effortLabel)
        case "permissionMode": value.map { Self.permissionName($0, agent: model.agent ?? "") }
        default: nil
        }
      return label ?? value ?? ""
    }
    let kept: String? =
      switch refused.key {
      case "model": options.currentModel?.id
      case "effort": options.effort
      case "permissionMode": options.permissionMode
      case "serviceTier": options.serviceTier
      case "fastMode": options.fastMode.map { $0 ? "true" : "false" }
      default: options.interactionMode
      }
    say(
      String(
        localized: "chat.sessionOptionPickers.heldPickRefused",
        defaultValue: "\(name(refused.picked)) isn't available in this chat. Kept \(name(kept))."))
  }

  static func effortLabel(_ effort: ChatOptions.Choice) -> String { effortLabel(id: effort.id, label: effort.label) }

  /// An effort as the official picker names it, by its id.
  static func effortLabel(id: String, label: String? = nil) -> String {
    let known = ["none", "off", "minimal", "low", "medium", "high", "xhigh", "max", "ultra", "ultracode"]
    if id == "persistent" { return String(localized: "chat.sessionOptionCopy.persistent", defaultValue: "Persistent") }
    guard known.contains(id) else { return label ?? id }
    return Bundle.main.localizedString(forKey: "chat.sessionOptionCopy.\(id)", value: label ?? id, table: nil)
  }

  /// Sets an option; a model or effort picked by hand is also what the next new chat starts with.
  func pick(_ key: String, _ value: String) async -> ChatWriteRefusal? {
    let refusal = await model.setOption(key, value)
    if refusal == nil, botId == nil, let agent = model.agent, let host = model.host?.host.id {
      NewChatModel.remember(key, value, running: model.options, agent: agent, host: host)
    }
    return refusal
  }

  private func setOption(_ key: String, _ value: String) {
    UISelectionFeedbackGenerator().selectionChanged()
    Task { if let refusal = await pick(key, value) { say(refusal) } }
  }

  /// A link from the transcript, where Settings › Browser says.
  func open(_ url: URL) {
    links.open(url, from: self, anchor: collection, spot: touchSpot.rect, onItem: onOpenItem)
  }

  func currentSubagent(_ entry: ChatSubagent) -> ChatSubagent {
    var agent = entry
    if let task = model.transcript.backgroundTasks.first(where: { $0.kind == "agent" && $0.id == agent.id }) {
      if agent.label.isEmpty { agent.label = task.label }
      if agent.state == "unverifiable", let state = task.state { agent.state = state }
      if agent.tokens == nil { agent.tokens = task.totalTokens }
      if agent.startedAt == nil { agent.startedAt = task.startedAt }
    }
    if agent.state == "working", model.transcript.cursor == nil { agent.state = "unverifiable" }
    return agent
  }

  func subagent(itemId: String, agentId: String) -> ChatSubagent? {
    if let current = model.transcript.subagents.first(where: { $0.id == agentId }) {
      return currentSubagent(current)
    }
    guard let item = projection.items[itemId], case .message(let message) = item.body else { return nil }
    return message.subagents.first { $0.id == agentId }.map(currentSubagent)
  }

  /// A background task's row opens the call that started it: a subagent's task and what it returned, or a
  /// shell's command and its output so far. Matched by call id, by the id a background shell's output names,
  /// or by the label the strip shows; older pages are read in until it turns up. Without a match the task's
  /// own facts show.
  func openBackgroundTask(_ task: OrcaCore.BackgroundTask) {
    // A subagent's own words and calls, when the journal carries them under its id.
    let own = task.kind == "agent" ? model.subagentItems(task.id) : []
    if !own.isEmpty {
      var call = backgroundTaskCall(task)?.1 ?? Self.placeholderCall(for: task)
      call.output = Self.transcriptText(own)
      present(ToolOutputViewController.sheet(call: call, load: nil), animated: true)
      return
    }
    let model = self.model
    if let (id, call) = backgroundTaskCall(task) {
      present(
        ToolOutputViewController.sheet(call: call) {
          guard let full = await model.fullItem(id), case .toolCall(let whole) = full.body else { return nil }
          return whole
        }, animated: true)
      return
    }
    // Its call is on an older page: the page opens at once with what the strip knows, and older history is
    // read in behind it until the call turns up.
    present(
      ToolOutputViewController.sheet(call: Self.placeholderCall(for: task), load: { [weak self] in
        var pages = 0
        while let self, self.backgroundTaskCall(task) == nil, model.transcript.hasOlder, pages < 8 {
          await model.loadOlder()
          pages += 1
        }
        guard let (id, call) = self?.backgroundTaskCall(task) else { return nil }
        if let full = await model.fullItem(id), case .toolCall(let whole) = full.body { return whole }
        return call
      }, alwaysLoad: true), animated: true)
  }

  private func backgroundTaskCall(_ task: OrcaCore.BackgroundTask) -> (String, TranscriptItem.ToolCall)? {
    let label = task.label.trimmingCharacters(in: .whitespacesAndNewlines)
    for item in model.transcript.items.reversed() {
      guard case .toolCall(let call) = item.body else { continue }
      if call.callId == task.id { return (item.id, call) }
      // "Command running in background with ID: b3jmij2mn."
      if let output = call.output, output.contains("ID: \(task.id)") { return (item.id, call) }
      if !label.isEmpty,
        ["description", "command", "prompt"].contains(where: {
          call.input[$0]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) == label
        })
      {
        return (item.id, call)
      }
    }
    return nil
  }

  /// A subagent's rows as plain text: its words, its calls with their arguments, its thoughts marked.
  static func transcriptText(_ items: [TranscriptItem]) -> String {
    items.compactMap { item -> String? in
      switch item.body {
      case .message(let message) where message.role == "reasoning": return "› " + BotMention.plain(message.text)
      case .message(let message): return BotMention.plain(message.text)
      case .toolCall(let call):
        let head = "$ \(call.name) \(call.summary)"
        return [head, call.output].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
      default: return nil
      }
    }.joined(separator: "\n\n")
  }

  /// What the strip knows of a task whose starting call is out of reach: its label, kind and running time.
  private static func placeholderCall(for task: OrcaCore.BackgroundTask) -> TranscriptItem.ToolCall {
    var facts = [task.kind]
    if let started = task.startedAt, started > 0 {
      facts.append(WorkSummaryView.duration(max(1, Int(Date().timeIntervalSince1970 - started / 1000))))
    }
    if let tokens = task.totalTokens, tokens > 0 { facts.append("\(ChatDockView.compact(tokens)) tokens") }
    return TranscriptItem.ToolCall(
      name: task.label.isEmpty ? task.kind : task.label, input: .string(facts.joined(separator: " · ")),
      output: nil)
  }

  /// A row typing out or streaming needs another height. Waits for the next turn of the main loop: a row
  /// can report while the collection view is still preparing it, and laying the collection out from
  /// inside that is an assertion. Several reports in one turn settle once.
  func rowGrew(relayout always: Bool = false) {
    if always { relayoutPending = true }
    guard !rowGrowthPending else { return }
    rowGrowthPending = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.rowGrowthPending = false
      let changed = self.readLiveHeights()
      if changed || self.relayoutPending { self.relayout() }
      self.relayoutPending = false
    }
  }

  private var rowGrowthPending = false
  private var relayoutPending = false

  /// What a row draws that its height depends on. A row is measured again only when this changes.
  private enum RowStamp: Equatable {
    case fixed
    case words(String, images: Int, settled: Bool, marks: UserMessageView.Marks? = nil, open: Bool = false, whole: ChatSessionModel.WholeState? = nil,
      cards: [ChatCardLook] = [])
    case card([ChatCardLook])
    case item(TranscriptItem)
    case status(ChatNoticeLook)
    case divider(NoticeDividerView.Look)
    case activity(ActivityLook)
    case images(Int)
    case files([ChatEdit.TurnFile], folded: Bool, all: Bool)
    case tasks(ChatTasks?, since: ChatTasks?)
    case backgroundRun(ChatBackgroundRun?)
    case work(running: Bool)
  }

  private func stamp(_ line: ChatLine) -> RowStamp {
    switch line {
    case .user(let id):
      guard let item = projection.items[id], case .message(let message) = item.body else { return .fixed }
      return .words(
        message.text, images: message.imagePaths.count, settled: true, marks: marks(item, message), open: openUserMessages.contains(id),
        whole: model.wholeState(id))
    case .pending(let id):
      guard let send = projection.pending[id] else { return .fixed }
      return .words(
        send.text, images: send.attachments.count, settled: false, marks: .init(isProblem: Self.isStuck(send)),
        open: openUserMessages.contains(id))
    case .answer(let id), .thoughtText(let id):
      guard let item = projection.items[id], case .message(let message) = item.body else { return .fixed }
      let settled = if case .answer = line { projection.finalAnswers.contains(id) } else { !message.isStreaming }
      return .words(message.text, images: 0, settled: settled, whole: model.wholeState(id), cards: webhookLooks(in: message.text))
    case .card(let key):
      return .card(cardLooks(key))
    case .workItem(let id):
      return projection.items[id].map(RowStamp.item) ?? .fixed
    case .call, .edit:
      return .fixed
    case .tasks(let id):
      return .tasks(projection.items[id]?.step.flatMap(ChatTasks.init), since: projection.earlierTasks[id])
    case .backgroundRun(let id):
      return .backgroundRun(projection.backgroundRuns[id])
    case .viewedImages(let key):
      return .images(projection.viewedImages[key]?.count ?? 0)
    case .files(let key):
      return .files(projection.files[key] ?? [], folded: foldedChanges.contains(key), all: allChanges.contains(key))
    case .work(let key):
      return .work(running: projection.work[key]?.running ?? false)
    case .run, .thoughts, .prompt, .subagent, .subagents, .subagentOf, .agentStarted, .agentMail, .workerReceipt, .working:
      return activityLook(line).map(RowStamp.activity) ?? .fixed
    case .notice(let id):
      return projection.items[id].flatMap(dividerLook).map(RowStamp.divider) ?? .fixed
    case .status(let id):
      return projection.items[id].map { .status(noticeLook($0)) } ?? .fixed
    case .document(let id):
      return projection.items[id].map(RowStamp.item) ?? .fixed
    case .older:
      return .fixed
    }
  }

  /// Forgets the height of each row whose content changed, so it is measured again before it shows.
  /// Rows that size themselves on screen keep theirs until they report.
  private func dropStaleHeights() -> Bool {
    var stale = false
    var kept: [ChatLine: (stamp: RowStamp, height: CGFloat)] = [:]
    kept.reserveCapacity(heights.count)
    for line in projection.lines {
      guard let known = heights[line] else { continue }
      if liveRows[line] != nil || known.stamp == stamp(line) {
        kept[line] = known
      } else {
        stale = true
      }
    }
    heights = kept
    return stale
  }

  private static func fit(_ row: UIView, width: CGFloat) -> CGFloat {
    let height = row.systemLayoutSizeFitting(
      CGSize(width: width, height: 0), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
    ).height
    return min(max(1, ceil(height)), 100_000)
  }

  /// Reads what each typing or streaming row on screen needs now; true when one changed.
  private func readLiveHeights() -> Bool {
    let width = rowWidth
    guard width > 0 else { return false }
    var changed = false
    for (line, cell) in liveRows {
      guard let row = cell.contentView.subviews.first else { continue }
      let height = Self.fit(row, width: width)
      if heights[line].map({ abs($0.height - height) > 0.5 }) ?? true { changed = true }
      heights[line] = (stamp(line), height)
    }
    return changed
  }

  /// The first row on screen that is still in the list, and how far below the top of the screen it sits.
  private func visibleAnchor() -> (line: ChatLine, y: CGFloat)? {
    var paths = collection.indexPathsForVisibleItems
    if paths.isEmpty {
      // Between two columns, it has rows but no cells.
      let shown = CGRect(origin: collection.contentOffset, size: collection.bounds.size)
      paths = collection.collectionViewLayout.layoutAttributesForElements(in: shown)?.map(\.indexPath) ?? []
    }
    for indexPath in paths.sorted() {
      guard let line = dataSource.itemIdentifier(for: indexPath), lineIndex[line] != nil,
        let frame = collection.layoutAttributesForItem(at: indexPath)?.frame
      else { continue }
      return (line, frame.minY - collection.contentOffset.y)
    }
    return nil
  }

  /// After the rows were laid out again: at the end if the reader follows it, else the row they were on
  /// back where it was. The offset is assigned rather than scrolled to, which leaves a fling running.
  private func hold(_ anchor: (line: ChatLine, y: CGFloat)?) {
    // At a new width every row is another height: the end is where it is, with nothing to glide from.
    if followsBottom, isResizing { return scrollToBottom(animated: false) }
    stopSystemScroll()
    if let anchor, let indexPath = dataSource.indexPath(for: anchor.line),
      let frame = collection.layoutAttributesForItem(at: indexPath)?.frame
    {
      let target = frame.minY - anchor.y
      // Springing back from past the end, an offset set by hand would stop it half way.
      if abs(target - collection.contentOffset.y) > 0.5, !isPastEnd { collection.contentOffset.y = target }
    }
    // Only what grew at the end is glided to; rows that came in above are already made up for.
    if followsBottom { followBottom() } else { clampOffset() }
  }

  /// When a layout changes the content's height, the collection view may start scrolling to where it takes the end to
  /// be. The end is followed here instead; left running, that scroll carries the reader away from it. Up in the chat,
  /// a scroll is the reader's own, as a tap on the status bar is.
  private func stopSystemScroll() {
    guard followsBottom, !isPinning, !collection.isTracking, !collection.isDragging, !collection.isDecelerating else { return }
    collection.setContentOffset(collection.contentOffset, animated: false)
  }

  /// Heights changed: lays the rows out again without moving what the reader is looking at.
  /// A row's own button opened or closed it.
  private func unfold() {
    followsBottom = false
    animatesNextChange = true
    setNeedsUpdateProperties()
  }

  private func relayout() {
    guard isViewLoaded, dataSource != nil else { return }
    measureNear()
    let anchor = followsBottom ? visibleAnchor() : heldAnchor
    collection.collectionViewLayout.invalidateLayout()
    collection.layoutIfNeeded()
    hold(anchor)
  }

  /// Unmeasured rows keep a guess: the line beside the chat is being dragged.
  private var measuresLive = false
  private var watchesLive = false

  @objc private func liveEnded() {
    guard measuresLive else { return }
    measuresLive = false
    relayout()
  }

  /// One width of many on the line's way: only the rows in view are measured for it, the rest when it rests.
  private func relayoutLive() {
    guard isViewLoaded, dataSource != nil else { return }
    if !watchesLive {
      watchesLive = true
      NotificationCenter.default.addObserver(self, selector: #selector(liveEnded), name: SplitResize.didEnd, object: nil)
    }
    measuresLive = true
    let width = rowWidth
    let lines = projection.lines
    if width > 0, let start = readerIndex, lines.indices.contains(start) {
      let room = collection.bounds.height
      for side in [Array(lines[...start].reversed()), Array(lines[(start + 1)...])] {
        var covered: CGFloat = 0
        for line in side {
          guard covered < room else { break }
          covered += heights[line]?.height ?? measure(line, width)
        }
      }
    }
    let anchor = followsBottom ? nil : heldAnchor
    collection.collectionViewLayout.invalidateLayout()
    collection.layoutIfNeeded()
    hold(anchor)
  }

  // MARK: Measuring a long chat

  private func measure(_ line: ChatLine, _ width: CGFloat) -> CGFloat {
    let height = measureRow(line, width)
    heights[line] = (stamp(line), height)
    guesses[line] = nil
    return height
  }

  /// The row the reader is at: the pinned message, the end they follow, else the first on screen.
  private var readerIndex: Int? {
    let end = projection.lines.indices.last
    if followsBottom { return (isPinned ? newestOwnLine.flatMap { lineIndex[$0] } : nil) ?? end }
    return heldAnchor.flatMap { lineIndex[$0.line] } ?? end
  }

  /// With many rows to measure, measures the screens around the reader now and leaves the rest for later.
  private func measureNear(_ index: Int? = nil) {
    let width = rowWidth
    let lines = projection.lines
    guard width > 0, measureLink != nil || lines.lazy.filter({ self.heights[$0] == nil }).prefix(40).count == 40,
      let start = index ?? readerIndex
    else { return }
    let reach = collection.bounds.height * 1.5
    for side in [Array(lines[...start].reversed()), Array(lines[(start + 1)...])] {
      var covered: CGFloat = 0
      for line in side {
        guard covered < reach else { break }
        covered += heights[line]?.height ?? measure(line, width)
      }
    }
    guard measureLink == nil else { return }
    let link = CADisplayLink(target: self, selector: #selector(measureSome))
    link.add(to: .main, forMode: .common)
    measureLink = link
  }

  @objc private func measureSome() {
    guard view.window != nil else { return stopMeasuring() }
    // The columns are still moving: their frames come first.
    guard widthChangedAt.duration(to: .now) > .milliseconds(600), presentedViewController?.isBeingPresented != true else { return }
    let width = rowWidth
    let lines = projection.lines
    guard width > 0, !lines.isEmpty else { return stopMeasuring() }
    let anchor = visibleAnchor()
    let start = anchor.flatMap { lineIndex[$0.line] } ?? lines.count - 1
    let until = CACurrentMediaTime() + 0.004
    var above: CGFloat = 0
    var below: CGFloat = 0
    var changed = false
    // Outwards from the reader, one row each way.
    var up = start - 1
    var down = start
    while up >= 0 || down < lines.count, CACurrentMediaTime() < until {
      if down < lines.count {
        let line = lines[down]
        if heights[line] == nil {
          let guess = guesses[line] ?? Self.guess
          below += measure(line, width) - guess
          changed = true
        }
        down += 1
      }
      if up >= 0 {
        let line = lines[up]
        if heights[line] == nil {
          let guess = guesses[line] ?? Self.guess
          above += measure(line, width) - guess
          changed = true
        }
        up -= 1
      }
    }
    let done = up < 0 && down >= lines.count
    if changed {
      let context = UICollectionViewFlowLayoutInvalidationContext()
      context.invalidateFlowLayoutDelegateMetrics = true
      // Moves with the rows above the reader, so nothing on screen does. The height goes along: past the old end, the
      // offset would be pulled back for a moment, and the blur under the top bar would flash.
      context.contentOffsetAdjustment = CGPoint(x: 0, y: above)
      context.contentSizeAdjustment = CGSize(width: 0, height: above + below)
      collection.collectionViewLayout.invalidateLayout(with: context)
      collection.layoutIfNeeded()
      stopSystemScroll()
      if let anchor, let indexPath = dataSource.indexPath(for: anchor.line),
        let frame = collection.layoutAttributesForItem(at: indexPath)?.frame
      {
        let target = frame.minY - anchor.y
        if abs(target - collection.contentOffset.y) > 0.5 { collection.contentOffset.y = target }
      }
      fitPinRoom()
    }
    if done { stopMeasuring() }
  }

  private func stopMeasuring() {
    measureLink?.invalidate()
    measureLink = nil
  }

  private static let guess: CGFloat = 44

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    composer.leaveDictation()
    saveDraft()
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    stopMeasuring()
    liveClock?.invalidate()
    liveClock = nil
    model.stopWatchingWorkers()
  }

  /// Adds words to what is typed, unsent.
  func appendDraft(_ text: String) {
    let typed = composer.draftText
    composer.restore(text: typed.isEmpty ? text : typed + "\n\n" + text, attachments: composer.attachments)
    saveDraft()
  }


  /// The chat for picture in picture: what the agent is doing now, then its newest words, calls and thoughts.
  func pipLines() -> (working: Bool, lines: [(text: String, style: PiPFrame.Style)]) {
    var lines: [(text: String, style: PiPFrame.Style)] = []
    let items = Array(model.transcript.items.reversed().lazy.filter { $0.agentId == nil }.prefix(24).reversed())
    let detailed = PiPCenter.showsCommands
    var index = 0
    while index < items.count {
      let item = items[index]
      switch item.body {
      case .toolCall, .diff:
        guard let call = item.step else { break }
        if detailed {
          lines.append(("$ " + ToolStepWords.sentence(call.line).prefix(120), .call))
          break
        }
        // As the chat draws them: a run of calls is one line saying what it did.
        var calls = [call]
        while index + 1 < items.count, let next = items[index + 1].step {
          calls.append(next)
          index += 1
        }
        let running = model.isWorking && index == items.count - 1
        lines.append((ToolCategory.sentence(for: calls, live: running), .muted))
      case .message(let message) where message.role == "reasoning":
        if detailed {
          let thought = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
          if !thought.isEmpty { lines.append((String(thought.suffix(240)), .muted)) }
        } else {
          // Consecutive thoughts read as one "Thought" line.
          while index + 1 < items.count, case .message(let next) = items[index + 1].body, next.role == "reasoning" { index += 1 }
          let live = model.isWorking && index == items.count - 1
          lines.append((live ? String(localized: "chat.turnStatus.thinking", defaultValue: "Thinking") : String(localized: "orcaios.chat.thought", defaultValue: "Thought"), .muted))
        }
      case .message(let message) where message.agentSenders != nil:
        lines.append((mailNames(item.mail?.senders ?? []) + " · " + Self.plain(item.mail?.text ?? message.text), .body))
      case .message(let message) where message.isSubagentNotice:
        break
      case .message(let message) where message.role == "user":
        let words = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !words.isEmpty { lines.append(("› " + String(words.prefix(160)), .muted)) }
      case .message(let message):
        // A bot's quiet marker goes before the Markdown is flattened, as the chat hides it.
        let text = isBotChat ? BotQuietResult.strip(message.text).words : message.text
        let words = Self.plain(text)
        if !words.isEmpty { lines.append((String(words.suffix(600)), .body)) }
      default: break
      }
      index += 1
    }
    let subagent = model.transcript.subagents.reversed().first { currentSubagent($0).state == "working" }.map(currentSubagent)
    let worker = model.workers.first(where: \.isWorking)
    if let activity = model.transcript.activity, model.isWorking, !activity.isEmpty {
      lines.append(("… " + activity, .muted))
    } else if let subagent, !model.isWorking || lines.isEmpty {
      let detail = subagent.operation ?? subagent.lastMessage
      lines.append(([ChatDockView.name(subagent), detail].compactMap { $0 }.joined(separator: " · "), .body))
    } else if let worker, !model.isWorking || lines.isEmpty {
      lines.append((worker.title.isEmpty ? worker.agent ?? ChatDockView.unnamedAgent : worker.title, .body))
    }
    // Subagents and workers show here, but only the chat's own turn counts as working: one left running in
    // the background shouldn't open picture in picture on leaving, as with background tasks.
    return (model.isWorking, lines)
  }

  /// Markdown read as plain words: markers and fences dropped, list items as bullets, a table's rows as
  /// their cells joined with a dot.
  private static func plain(_ markdown: String) -> String {
    BotMention.plain(markdown).replacingOccurrences(of: "```[a-zA-Z0-9]*", with: "", options: .regularExpression)
      .replacingOccurrences(of: "(?m)^\\s*\\|?\\s*:?-{2,}:?\\s*(\\|\\s*:?-{2,}:?\\s*)*\\|?\\s*$\\n?", with: "", options: .regularExpression)
      .replacingOccurrences(of: "(?m)^\\s*\\|\\s*(.*?)\\s*\\|\\s*$", with: "$1", options: .regularExpression)
      .replacingOccurrences(of: "\\s*\\|\\s*", with: " · ", options: .regularExpression)
      .replacingOccurrences(of: "(?m)^\\s*[-*+]\\s+", with: "• ", options: .regularExpression)
      .replacingOccurrences(of: "[*_`#>]", with: "", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Where a relative path the agent wrote may live on the desktop, most likely first: absolute paths it
  /// read or wrote that end with it, then the directories its commands changed into, joined with it.
  func candidatePaths(for relative: String) -> [String] {
    guard !relative.hasPrefix("/"), !relative.hasPrefix("~") else { return [] }
    var exact: [String] = []
    var joined: [String] = []
    let cd = try! NSRegularExpression(pattern: #"(?:^|[;&|]\s*)cd\s+("[^"]+"|'[^']+'|[^\s;&|]+)"#)
    for item in model.transcript.items.reversed() {
      guard case .toolCall(let call) = item.body else { continue }
      for key in ["file_path", "path", "notebook_path"] {
        if let value = call.input[key]?.stringValue, value.hasSuffix("/" + relative) { exact.append(value) }
      }
      if let command = call.input["command"]?.stringValue {
        let ns = command as NSString
        for match in cd.matches(in: command, range: NSRange(location: 0, length: ns.length)) {
          let dir = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
          guard dir.hasPrefix("/") || dir.hasPrefix("~") else { continue }
          joined.append((dir.hasSuffix("/") ? dir : dir + "/") + relative)
        }
      }
    }
    var seen = Set<String>()
    return (exact + joined).filter { seen.insert($0).inserted }.prefix(6).map { $0 }
  }

  /// Whether a line sits on the turn's activity thread: calls, thoughts, notes, questions and the working
  /// line do; the person's words, the agent's words and cards break it.
  private static func onThread(_ line: ChatLine?) -> Bool {
    switch line {
    case .run, .thoughts, .thoughtText, .call, .edit, .tasks, .viewedImages, .prompt, .workItem, .status, .agentStarted, .agentMail, .workerReceipt, .working: true
    default: false
    }
  }

  /// Which neighbours a line joins on the thread.
  private func threadJoins(_ line: ChatLine) -> (up: Bool, down: Bool) {
    // A row with no mark has nothing for the thread to run through.
    guard Self.onThread(line), let index = lineIndex[line] else { return (false, false) }
    let lines = projection.lines
    return (
      index > 0 && Self.onThread(lines[index - 1]),
      index + 1 < lines.count && Self.onThread(lines[index + 1])
    )
  }

  func imageSources(_ paths: [String]) -> [ImageViewerController.Source] {
    guard let loader = imageLoader else { return [] }
    return paths.map { path in
      if let image = loader.cached(path) { return .image(image) }
      return .load { again in await loader.image(path, again: again) }
    }
  }

  /// Stand-ins that take a thumbnail's room, for measuring.
  private static func blankImages(_ count: Int) -> [ImageViewerController.Source] {
    (0..<count).map { _ in .image(UIImage()) }
  }

  private static func localImages(_ attachments: [OutgoingAttachment]) -> [ImageViewerController.Source] {
    attachments.filter { $0.kind == .image }.compactMap { UIImage(data: $0.data) }.map { .image($0) }
  }

  /// Opens the viewer on one picture, with every picture in the chat to swipe through in order.
  func openImage(_ path: String, in ownerId: String? = nil) {
    var all: [ImageViewerController.Source] = []
    var start: Int?
    func add(_ paths: [String], _ owner: String) {
      for one in paths {
        if one == path, ownerId == nil ? start == nil : ownerId == owner { start = all.count }
        all += imageSources([one])
      }
    }
    for item in model.transcript.items {
      if let call = item.step {
        add(ChatProjection.viewedImagePaths([call]), item.id)
      } else if case .message(let message) = item.body {
        add(message.imagePaths, item.id)
        if message.role == "assistant" { add(Self.pictures(message.text), item.id) }
      }
    }
    // One the chat doesn't list, such as a read still running: on its own.
    if start == nil { all = imageSources([path]) }
    guard !all.isEmpty else { return }
    // A table opened on its own covers the chat.
    var top: UIViewController = self
    while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
    top.present(ImageViewerController(sources: all, index: start ?? 0), animated: true)
  }

  /// The pictures an answer's words show. One on the web the reader hasn't loaded stays out.
  private static func pictures(_ text: String) -> [String] {
    guard text.contains("![") else { return [] }
    return AnswerSegment.parse(text, streaming: false).flatMap { segment -> [String] in
      switch segment {
      case .image(let image): [image.source]
      case .carousel(let images): images.map(\.source)
      case .callout(_, let body), .details(_, _, let body): pictures(body)
      case .prose(let words): AnswerSegment.tablePictures(words).map(\.source)
      default: []
      }
    }.filter { !AnswerPicture.isGated($0) || AnswerServices.approved.contains($0) }
  }

  /// A message still on its way: its pictures are on the phone.
  private func openPendingImage(_ send: PendingSend, index: Int) {
    let images = Self.localImages(send.attachments)
    guard images.indices.contains(index) else { return }
    present(ImageViewerController(sources: images, index: index), animated: true)
  }

  private lazy var answerServices: AnswerServices = {
    let services = AnswerServices()
    services.images = imageLoader
    services.links = fileLinks
    if case let sessionId = model.sessionId, !model.isTerminalChat, !sessionId.isEmpty {
      services.visuals = ChatVisualLoader(api: model.api, sessionId: sessionId)
    }
    services.openImage = { [weak self] in self?.openImage($0) }
    services.present = { [weak self] in self?.present($0, animated: true) }
    services.webhookCard = { [weak self] in self?.webhookBlock($0) ?? ChatCardView(inset: false) }
    return services
  }()

  private func toggleFold(_ id: String) {
    followsBottom = false
    if openUserMessages.contains(id), ![.available, .failed].contains(model.wholeState(id)) {
      openUserMessages.remove(id)
    } else {
      openUserMessages.insert(id)
      if model.wholeState(id) != nil { return loadWhole(id) }
    }
    animatesNextChange = true
    setNeedsUpdateProperties()
  }

  private func loadWhole(_ id: String) {
    followsBottom = false
    Task {
      await model.loadWhole(id)
      // Too long for the chat even now: straight to its own page.
      guard model.wholeState(id) == nil, view.window != nil, let text = model.wholeText(id), UserMessageView.readsApart(text),
        model.transcript.item(id).map({ if case .message(let message) = $0.body { message.role == "user" } else { false } }) == true
      else { return }
      UserMessageView.read(text, from: self)
    }
  }

  /// A send that neither went nor is on its way: the host refused it, or its reply never came.
  private static func isStuck(_ send: PendingSend) -> Bool {
    switch send.state {
    case .failed, .notUploaded, .refused, .unconfirmed: true
    default: false
    }
  }

  /// A message that didn't go: send it again, or take it out of the chat.
  private func offerRetry(_ send: PendingSend) {
    let reason: String? =
      switch send.state {
      case .failed(let reason): reason.isEmpty ? nil : HostText.localized(reason)
      case .notUploaded(let problem): Self.words(for: problem)
      case .refused(let refusal): words(for: refusal, hasRetry: true)
      default: String(localized: "session.failure.unconfirmed", defaultValue: "Couldn't confirm whether this was sent. It hasn't been resent.")
      }
    let sheet = UIAlertController(
      title: String(localized: "session.structuredSendDelivery.messageNotSent", defaultValue: "Message not sent"), message: reason,
      preferredStyle: .actionSheet)
    sheet.addAction(
      UIAlertAction(title: String(localized: "common.retry", defaultValue: "Retry"), style: .default) { [weak self] _ in
        guard let self else { return }
        self.followsBottom = true
        Task { await self.model.retry(send.id) }
      })
    sheet.addAction(
      UIAlertAction(title: String(localized: "common.delete", defaultValue: "Delete"), style: .destructive) { [weak self] _ in
        self?.model.discard(send.id)
      })
    sheet.addAction(UIAlertAction(title: String(localized: "common.cancel", defaultValue: "Cancel"), style: .cancel))
    sheet.popoverPresentationController?.sourceView = composer
    retrySheet = (send.id, sheet)
    present(sheet, animated: true)
  }

  /// The sheet offering to resend a message, closed if the message goes on its own meanwhile.
  private var retrySheet: (id: String, sheet: UIAlertController)?

  // MARK: Attach

  /// Writing (the keyboard up): the system's picker as a sheet. At rest: photos open in place of the
  /// composer, as ChatGPT's do.
  private func pickPhotos() {
    guard composer.isCollapsed else { return presentPhotoPicker() }
    // Without the library, the system covers the open photos with a notice every time they are shown. Asked once;
    // refused, picking works all the same.
    guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined else { return showPhotoPanel() }
    PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in
      DispatchQueue.main.async { [weak self] in self?.showPhotoPanel() }
    }
  }

  private func presentPhotoPicker(preselected: [String] = []) {
    let picker = PHPickerViewController(configuration: ChatPhotoPanel.configuration(preselected: preselected))
    picker.delegate = self
    picker.preferredTransition = .zoom { [weak self] _ in self?.composer.attachButton }
    present(picker, animated: true)
  }

  /// The open photos, in a card that grows out of the composer's + and goes back into it.
  private var photoPanel: (page: ChatPhotoPanel, card: UIView, open: [NSLayoutConstraint])?
  /// Around the open photos: a touch there puts them away.
  private lazy var photoBackdrop: UIControl = {
    let backdrop = UIControl()
    backdrop.addAction(UIAction { [weak self] _ in self?.hidePhotoPanel() }, for: .touchDown)
    backdrop.accessibilityLabel = String(localized: "common.close", defaultValue: "Close")
    backdrop.translatesAutoresizingMaskIntoConstraints = false
    return backdrop
  }()

  private func showPhotoPanel() {
    guard photoPanel == nil else { return }
    let panel = ChatPhotoPanel()
    panel.onClose = { [weak self] in self?.hidePhotoPanel() }
    panel.onAdd = { [weak self] load in
      self?.composer.attach(load)
      self?.hidePhotoPanel()
    }
    panel.onExpand = { [weak self] chosen in
      self?.hidePhotoPanel()
      self?.presentPhotoPicker(preselected: chosen)
    }
    let card = UIView()
    card.backgroundColor = Palette.bgRaised
    card.layer.cornerCurve = .continuous
    card.clipsToBounds = true
    card.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(photoBackdrop)
    photoBackdrop.pin(to: view)
    view.addSubview(card)
    addChild(panel)
    panel.view.layer.cornerRadius = 0
    panel.view.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(panel.view)
    let open = [
      card.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: Spacing.sm),
      card.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -Spacing.sm),
      card.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
      card.heightAnchor.constraint(equalTo: view.heightAnchor, multiplier: 0.5),
    ]
    // Its full size throughout: the card uncovers it rather than squeezing it.
    NSLayoutConstraint.activate([
      panel.view.leadingAnchor.constraint(equalTo: card.leadingAnchor),
      panel.view.bottomAnchor.constraint(equalTo: card.bottomAnchor),
      panel.view.widthAnchor.constraint(equalTo: view.safeAreaLayoutGuide.widthAnchor, constant: -Spacing.sm * 2),
      panel.view.heightAnchor.constraint(equalTo: view.heightAnchor, multiplier: 0.5),
    ])
    panel.didMove(toParent: self)
    photoPanel = (panel, card, open)
    let closed = onAttach(card)
    NSLayoutConstraint.activate(closed)
    card.layer.cornerRadius = 22
    panel.view.alpha = 0
    view.layoutIfNeeded()
    UIView.animate(withDuration: 0.16) { panel.view.alpha = 1 }
    UIView.animate(springDuration: 0.42, bounce: 0.12) {
      NSLayoutConstraint.deactivate(closed)
      NSLayoutConstraint.activate(open)
      card.layer.cornerRadius = 34
      self.view.layoutIfNeeded()
      self.showComposer(false)
    }
  }

  /// The composer's + as the place of `card`.
  private func onAttach(_ card: UIView) -> [NSLayoutConstraint] {
    let place = composer.attachButton.convert(composer.attachButton.bounds, to: view)
    return [
      card.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: place.minX),
      card.topAnchor.constraint(equalTo: view.topAnchor, constant: place.minY),
      card.widthAnchor.constraint(equalToConstant: place.width),
      card.heightAnchor.constraint(equalToConstant: place.height),
    ]
  }

  private func showComposer(_ shown: Bool) {
    for part in [composer, dock, quoteBar, trays] as [UIView] { part.alpha = shown ? 1 : 0 }
  }

  private func hidePhotoPanel() {
    guard let (panel, card, open) = photoPanel else { return }
    photoPanel = nil
    photoBackdrop.removeFromSuperview()
    card.isUserInteractionEnabled = false
    view.layoutIfNeeded()
    let closed = onAttach(card)
    UIView.animate(springDuration: 0.38, bounce: 0) {
      NSLayoutConstraint.deactivate(open)
      NSLayoutConstraint.activate(closed)
      card.layer.cornerRadius = 22
      self.view.layoutIfNeeded()
    } completion: { _ in
      panel.willMove(toParent: nil)
      card.removeFromSuperview()
      panel.removeFromParent()
    }
    // The + comes back as the card reaches it.
    UIView.animate(withDuration: 0.18, delay: 0.14) {
      self.showComposer(true)
      card.alpha = 0
    }
  }

  private func takePhoto() {
    guard UIImagePickerController.isSourceTypeAvailable(.camera) else { return }
    let picker = UIImagePickerController()
    picker.sourceType = .camera
    picker.delegate = self
    present(picker, animated: true)
  }

  /// UIDocumentPickerViewController rather than fileImporter: the latter fails under self-signed installs.
  private func pickFiles() {
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
    picker.allowsMultipleSelection = true
    picker.delegate = self
    present(picker, animated: true)
  }

  /// Full-width rows one under another, each at the height `sizeForItemAt` measured for it. No estimates:
  /// a list that sizes rows as they appear moves the content whenever a guess turns out wrong.
  private static func layout() -> UICollectionViewLayout {
    let flow = UICollectionViewFlowLayout()
    flow.minimumLineSpacing = 0
    flow.minimumInteritemSpacing = 0
    flow.estimatedItemSize = .zero
    flow.sectionInsetReference = .fromSafeArea
    return flow
  }

  func activityLook(_ line: ChatLine) -> ActivityLook? {
    switch line {
    case .run(let key):
      guard let run = projection.runs[key] else { return nil }
      let calls = run.calls
      // A running run names the step it is on; a settled one counts what it did.
      if run.running, let step = calls.last {
        return ActivityLook(
          icon: step.category.icon, text: ToolStepWords.sentence(step.line), running: true, expanded: projection.opened.contains(key))
      }
      let failed = calls.count { $0.outcome == .failed }
      let stopped = calls.count { $0.outcome == .stopped }
      return ActivityLook(
        icon: failed > 0 ? .circleAlert : ToolCategory.icon(for: calls), text: ToolCategory.sentence(for: calls, live: false),
        detail: stopped == 0 ? nil
          : String(format: String(localized: "chat.toolActivity.interruptedCount", defaultValue: "%1$@ interrupted"), "\(stopped)"),
        failure: failed == 0 ? nil
          : String(format: String(localized: "chat.toolActivity.failedCount", defaultValue: "%1$@ failed"), "\(failed)"),
        running: false, expanded: projection.opened.contains(key))
    case .thoughts(let key):
      guard let group = projection.thoughts[key] else { return nil }
      let text = group.live
        ? String(localized: "chat.turnStatus.thinking", defaultValue: "Thinking")
        : group.seconds.map { String(format: String(localized: "orcaios.chat.thoughtFor", defaultValue: "Thought for %1$@"), WorkSummaryView.duration($0)) }
          ?? (group.items.contains { $0.reasoning == nil }
            ? String(localized: "orcaios.chat.reasoning", defaultValue: "Reasoning")
            : String(localized: "orcaios.chat.thought", defaultValue: "Thought"))
      // While it thinks, its newest words stream beside it; settled, it folds to its time.
      let latest = group.live ? group.items.last.flatMap(Self.latestThought) : nil
      return ActivityLook(
        icon: .brain, text: text, detail: latest, running: group.live, opens: !group.live,
        expanded: openThoughts.contains(key))
    case .prompt(let id): return projection.items[id].map(Self.promptLook)
    case .subagent(let itemId, let agentId): return subagent(itemId: itemId, agentId: agentId).map { subagentLook($0, grouped: false) }
    case .workerReceipt(let id): return model.workerReceipts.first { $0.id == id }.map(Self.receiptLook)
    case .subagents(let key): return projection.subagentGroups[key].map { groupLook(key, $0.map(\.agent)) }
    case .subagentOf(let itemId, let agentId):
      return subagent(itemId: itemId, agentId: agentId).map { subagentLook($0, grouped: true) }
    case .agentStarted(let id), .agentMail(let id): return projection.items[id].flatMap(mailLook)
    case .working:
      let live = liveLine
      return ActivityLook(icon: live.icon, text: live.text, running: live.spins, opens: false)
    default: return nil
    }
  }

  private func configureDataSource() {
    let ground = transcriptGround
    typealias Row = (
      cell: UICollectionView.CellRegistration<UICollectionViewCell, ChatLine>, height: (ChatLine, CGFloat) -> CGFloat
    )
    /// `configure` also fills the copy that measures rows; `measuring` is true then, and it should only
    /// set what the height depends on: nothing that loads, animates or remembers the row was shown.
    func registration<View: UIView>(
      _ make: @escaping () -> View, configure: @escaping (View, ChatLine, _ measuring: Bool) -> Void
    ) -> Row {
      let cell = UICollectionView.CellRegistration<UICollectionViewCell, ChatLine> { cell, _, line in
        let host: HostedRowView<View>
        if let existing = cell.contentView.subviews.first as? HostedRowView<View> {
          host = existing
        } else {
          cell.contentView.subviews.forEach { $0.removeFromSuperview() }
          host = HostedRowView(make())
          cell.contentView.addSubview(host)
          host.fill(cell.contentView)
        }
        configure(host.content, line, false)
        var background = UIBackgroundConfiguration.clear()
        background.backgroundColor = ground
        cell.backgroundConfiguration = background
      }
      var sizing: View?
      return (
        cell,
        { line, width in
          let view = sizing ?? make()
          sizing = view
          configure(view, line, true)
          // A wrapping label remembers the width it was last laid out at, and would wrap the next row's words
          // at the last row's: lay the copy out at this width first, as a cell on screen is.
          view.frame = CGRect(x: 0, y: 0, width: width, height: 10_000)
          view.setNeedsLayout()
          view.layoutIfNeeded()
          return Self.fit(view, width: width)
        }
      )
    }
    let user = registration(UserMessageView.init) { [weak self] view, line, measuring in
      guard let self else { return }
      switch line {
      case .user(let id):
        if let item = self.projection.items[id], case .message(let message) = item.body {
          // Measuring needs the thumbnails' room, not the pictures: nothing is read from the host for it.
          let images = measuring ? Self.blankImages(message.imagePaths.count) : self.imageSources(message.imagePaths)
          view.show(
            text: message.text, images: images, drawn: message.imagePaths, at: item.observedAt, sending: false, marks: self.marks(item, message),
            width: self.rowWidth, open: self.openUserMessages.contains(id), whole: self.model.wholeState(id))
          view.onFold = { [weak self] in self?.toggleFold(id) }
          view.onEarlier = { [weak self] in self?.openEarlier(message.asker, at: item.observedAt) }
          view.onOpenURL = { [weak self] url in self?.open(url) }
          view.onOpenFile = { [weak self] path in self?.openPath(path) }
          view.moreActions = { [weak self] in self?.userActions(item, message) ?? [] }
          view.noticeActions = { [weak self] in self?.unpostedMenu(id, message.text) }
          view.onOpenImage = { [weak self] index in
            guard message.imagePaths.indices.contains(index) else { return }
            self?.openImage(message.imagePaths[index], in: id)
          }
        }
      case .pending(let id):
        if let send = self.projection.pending[id] {
          let stuck = Self.isStuck(send)
          view.show(
            text: send.text, images: Self.localImages(send.attachments),
            files: send.attachments.filter { $0.kind == .file }.map(\.name), at: nil, sending: true,
            notice: stuck ? String(localized: "session.structuredSendDelivery.messageNotSent", defaultValue: "Message not sent") : nil,
            width: self.rowWidth, open: self.openUserMessages.contains(id))
          view.onFold = { [weak self] in self?.toggleFold(id) }
          view.moreActions = nil
          view.onOpenImage = { [weak self] index in self?.openPendingImage(send, index: index) }
        }
      default: break
      }
    }
    let work = registration(WorkSummaryView.init) { [weak self] view, line, _ in
      guard let self, case .work(let key) = line, let summary = self.projection.work[key] else { return }
      view.show(summary, expanded: self.expanded.contains(key), waitsOnYou: !self.projection.waiting.isEmpty)
    }
    let workItem = registration(WorkItemView.init) { [weak self] view, line, _ in
      guard let self, case .workItem(let id) = line, let item = self.projection.items[id] else { return }
      view.show(item)
      let joins = self.threadJoins(line)
      view.connect(up: joins.up, down: joins.down)
    }
    let status = registration(ChatNoticeView.init) { [weak self] view, line, _ in
      guard let self, case .status(let id) = line, let item = self.projection.items[id] else { return }
      view.show(self.noticeLook(item))
      view.onAction = { [weak self] action, button in self?.act(action, on: item, from: button) }
    }
    let document = registration(ChatDocumentView.init) { [weak self] view, line, _ in
      guard let self, case .document(let id) = line, let item = self.projection.items[id], let notice = item.notice else { return }
      view.onOpenURL = { [weak self] url in self?.open(url) }
      view.show(notice.text, isPlan: notice.look == .plan, id: id, width: self.rowWidth)
    }
    let older = registration(OlderRowView.init) { [weak self] view, _, measuring in
      view.show(self?.model.olderFailure, animated: !measuring)
      view.onRetry = { [weak self] in
        guard let model = self?.model else { return }
        Task { await model.loadOlder(retrying: true) }
      }
    }
    let answer = registration(AnswerView.init) { [weak self] view, line, measuring in
      guard let self, case .answer(let id) = line, let item = self.projection.items[id],
        case .message(let message) = item.body
      else { return }
      // Only a turn's last words carry the time and actions, once it has ended.
      let streaming = !self.projection.finalAnswers.contains(id)
      var text = message.text
      if self.isBotChat {
        let quiet = BotQuietResult.strip(text)
        if quiet.quiet {
          // Only a turn's last words say there was nothing to report; mid-turn the marker just goes.
          text = quiet.words.isEmpty && !streaming
            ? String(localized: "bots.chat.nothingToReport", defaultValue: "Nothing to report")
            : quiet.words
        }
      }
      let whole = self.model.wholeState(id)
      view.services = self.answerServices
      if measuring {
        view.measures = true
        view.show(markdown: text, id: id, at: item.observedAt, streaming: streaming, width: self.rowWidth, whole: whole)
        return
      }
      // A reply arriving now types out; one already read when the chat opened just shows.
      if !self.fadesNewLines { self.settledAnswers.insert(id) }
      view.reveals = !self.settledAnswers.contains(id)
      view.onRevealFinished = { [weak self] in
        self?.settledAnswers.insert(id)
        self?.buzzIfDone()
      }
      view.show(markdown: text, id: id, at: item.observedAt, streaming: streaming, width: self.rowWidth, whole: whole)
      if !streaming, !view.isRevealing { self.settledAnswers.insert(id) }
      view.onHeightChange = { [weak self] in self?.rowGrew() }
      view.onOpenURL = { [weak self] url in self?.open(url) }
      view.onWhole = { [weak self] in self?.loadWhole(id) }
      view.moreActions = { [weak self] in self?.forkAction(id).map { [$0] } ?? [] }
      view.onOpenPath = { [weak self] path in self?.openPath(path) }
      view.onQuote = { [weak self] text in self?.quote(text) }
    }
    let activity = registration(ActivityRowView.init) { [weak self] view, line, _ in
      guard let self else { return }
      let joins = self.threadJoins(line)
      view.connect(up: joins.up, down: joins.down)
      guard let look = self.activityLook(line) else { return }
      view.show(look)
    }
    let thoughtText = registration(ThoughtTextView.init) { [weak self] view, line, measuring in
      guard let self, case .thoughtText(let id) = line, let item = self.projection.items[id], case .message(let message) = item.body else { return }
      view.onHeightChange = { [weak self] in self?.rowGrew() }
      view.onOpenURL = { [weak self] in self?.open($0) }
      view.onOpenPath = { [weak self] in self?.openPath($0) }
      view.onQuote = self.readOnly ? nil : { [weak self] in self?.quote($0) }
      view.links = self.fileLinks
      view.show(message.text, id: id, streaming: message.isStreaming, measuring: measuring, width: self.rowWidth)
    }
    let files = registration(ChangedFilesView.init) { [weak self] view, line, _ in
      guard let self, case .files(let key) = line, let list = self.projection.files[key] else { return }
      view.show(list, folded: self.foldedChanges.contains(key), all: self.allChanges.contains(key))
      view.onOpen = { [weak self] file in self?.openChanges(file) }
      view.onFold = { [weak self] in
        guard let self else { return }
        self.foldedChanges.formSymmetricDifference([key])
        self.unfold()
      }
      view.onShowAll = { [weak self] in
        self?.allChanges.insert(key)
        self?.unfold()
      }
    }
    let step = registration(ToolStepView.init) { [weak self] view, line, _ in
      guard let self else { return }
      switch line {
      case .call(let id):
        guard let call = self.projection.items[id]?.step else { return }
        let task = self.launchedTask(call)
        view.show(call, task: task, opens: ToolStepController.hasDetail(call, task: task) || call.line.filePath != nil)
      case .edit(let id, let index):
        if let file = self.editedFile(id, index) { view.show(file) }
      default: break
      }
    }
    let tasks = registration({ TaskListView() }) { [weak self] view, line, _ in
      guard let self, case .tasks(let id) = line, let list = self.projection.items[id]?.step.flatMap(ChatTasks.init) else { return }
      view.show(list, since: self.projection.earlierTasks[id])
    }
    let backgroundRun = registration(BackgroundRunView.init) { [weak self] view, line, _ in
      guard let self, case .backgroundRun(let id) = line, let run = self.projection.backgroundRuns[id] else { return }
      view.show(run)
    }
    let viewed = registration(ViewedImagesView.init) { [weak self] view, line, measuring in
      guard let self, case .viewedImages(let key) = line, let paths = self.projection.viewedImages[key] else { return }
      let sources = measuring ? Self.blankImages(paths.count) : self.imageSources(paths)
      view.stack.show(sources)
      view.stack.onOpen = { [weak self] index in
        guard paths.indices.contains(index) else { return }
        self?.openImage(paths[index])
      }
      let joins = self.threadJoins(line)
      view.connect(up: joins.up, down: joins.down)
    }
    let card = registration({ ChatCardView() }) { [weak self] view, line, _ in
      guard let self, case .card(let key) = line else { return }
      view.show(self.cardLooks(key))
      view.onAction = { [weak self] part, action, source in self?.pressCard(key, part: part, action: action, from: source) }
    }
    let notice = registration(NoticeDividerView.init) { [weak self] view, line, _ in
      guard let self, case .notice(let id) = line, let item = self.projection.items[id] else { return }
      if let change = item.harnessSwitch {
        view.show(change)
      } else if let look = self.dividerLook(item) {
        view.show(look)
      }
    }
    func row(_ line: ChatLine) -> Row {
      switch line {
      case .notice: notice
      case .user, .pending: user
      case .work: work
      case .workItem: workItem
      case .status: status
      case .document: document
      case .older: older
      case .answer: answer
      case .run, .thoughts, .prompt, .subagent, .subagents, .subagentOf, .agentStarted, .agentMail, .workerReceipt, .working: activity
      case .thoughtText: thoughtText
      case .call, .edit: step
      case .tasks: tasks
      case .backgroundRun: backgroundRun
      case .viewedImages: viewed
      case .files: files
      case .card: card
      }
    }
    measureRow = { line, width in row(line).height(line, width) }
    dataSource = UICollectionViewDiffableDataSource(collectionView: collection) { collection, indexPath, line in
      collection.dequeueConfiguredReusableCell(using: row(line).cell, for: indexPath, item: line)
    }
  }

  // MARK: Pin a sent message

  /// What sits over the list's tail: the composer, the docked strips, the safe area.
  private var tailInset: CGFloat = 0
  /// The newest message of the person's eases to the top of the view when sent, and its reply streams in
  /// under it, instead of being pushed up by it (mobile-native-chat-send-pin.ts).
  private var isPinned = false
  /// A send whose row hasn't drawn yet: the newest one before it, and when it was sent.
  private var pinExpected: (after: ChatLine?, at: Date)?
  /// The pinned row is easing to its place.
  private var isPinning = false

  private var newestOwnLine: ChatLine? {
    projection.lines.last { line in
      switch line {
      case .user, .pending: true
      default: false
      }
    }
  }

  func expectPin() {
    pinExpected = (newestOwnLine, .now)
  }

  /// The scroll offset that puts the pinned message under the top of the view.
  private var pinOffset: CGFloat? {
    guard isPinned, let line = newestOwnLine, let indexPath = dataSource.indexPath(for: line),
      let frame = collection.layoutAttributesForItem(at: indexPath)?.frame
    else { return nil }
    return max(-collection.adjustedContentInset.top, frame.minY - collection.adjustedContentInset.top)
  }

  private func pinSentMessage() {
    if let expected = pinExpected {
      if let line = newestOwnLine, line != expected.after {
        pinExpected = nil
        // The first message of a chat is at the top already.
        isPinned = true
        fitPinRoom()
        easeToPin()
        return
      }
      // It went to the queue, or a command took it: nothing to pin.
      if Date().timeIntervalSince(expected.at) > 4 { pinExpected = nil }
    }
    // The last of a reply can land after its turn's end.
    if !model.isWorking { settlePin() }
    fitPinRoom()
    updateToBottomButton()
  }

  private func easeToPin() {
    guard let target = pinOffset, followsBottom else { return }
    stopFollowing()
    let distance = abs(target - collection.contentOffset.y)
    guard view.window != nil, distance > 1, !UIAccessibility.isReduceMotionEnabled else {
      collection.contentOffset.y = target
      return
    }
    isPinning = true
    let duration = 0.2 + 0.25 * min(1, distance / max(1, collection.bounds.height))
    UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
      self.collection.contentOffset.y = target
    } completion: { _ in
      self.isPinning = false
      // Its row may have been replaced by the journal's own meanwhile.
      if self.followsBottom { self.settleAtBottom() }
    }
  }

  /// Room below the last row, so the pinned message can reach the top before its reply fills the view.
  private func fitPinRoom() {
    // While the person writes, the newest words stay right over the composer: a reply that outgrew the view is
    // followed to its end instead of being held by its top.
    if isPinned, followsBottom, !isPinning, composer.isTyping, let top = pinOffset, plainEnd > top + 1 { isPinned = false }
    let end = collection.contentSize.height + tailInset + collection.safeAreaInsets.bottom - collection.bounds.height
    let room = max(0, (pinOffset ?? -.greatestFiniteMagnitude) - end)
    let inset = tailInset + room
    if abs(collection.contentInset.bottom - inset) > 0.5 { collection.contentInset.bottom = inset }
  }

  /// The reply ended. One that fits stays where it is; a longer one is the reader's to scroll.
  private func settlePin() {
    guard isPinned, let top = pinOffset else { return }
    if plainEnd > top + 1 {
      if followsBottom { followsBottom = plainEnd - collection.contentOffset.y <= 1 }
      isPinned = false
      fitPinRoom()
    }
  }

  private func unpin() {
    isPinned = false
    pinExpected = nil
    fitPinRoom()
  }

  /// Where the last row sits over the composer.
  private var plainEnd: CGFloat {
    max(
      -collection.adjustedContentInset.top,
      collection.contentSize.height + tailInset + collection.safeAreaInsets.bottom - collection.bounds.height)
  }

  /// Where following the chat keeps the view: its end, or the message pinned at the top.
  private var bottomOffset: CGFloat {
    pinOffset ?? plainEnd
  }

  /// Shows the row a link names, reading back a few pages for it: its card when it still waits, else the row itself.
  func land(on itemId: String) {
    landing?.cancel()
    landing = Task { [weak self] in
      let start = ContinuousClock.now
      var pages = 0
      while ContinuousClock.now - start < .seconds(15), !Task.isCancelled {
        guard let self else { return }
        if self.isViewLoaded, self.view.window != nil, self.model.phase == .ready, !self.model.isLoadingOlder {
          self.updatePropertiesIfNeeded()
          if self.model.waitingPrompts.contains(where: { $0.id == itemId }) { return self.showPrompt(itemId) }
          if let line = self.projection.line(of: itemId) {
            if case .work(let key) = line, !self.expanded.contains(key) {
              self.expanded.insert(key)
              self.setNeedsUpdateProperties()
              continue
            }
            return self.show(line)
          }
          guard self.model.transcript.hasOlder, self.model.olderFailure == nil, pages < 8 else { break }
          pages += 1
          await self.model.loadOlder()
          self.setNeedsUpdateProperties()
          continue
        }
        try? await Task.sleep(for: .milliseconds(100))
      }
      guard !Task.isCancelled else { return }
      Toast.shared.show(
        String(localized: "session.nativeChatView.linkedMessageMissing", defaultValue: "Couldn’t find that message."), kind: .error)
    }
  }

  /// Brings a line near the top of the view and leaves the reader there.
  private func show(_ line: ChatLine) {
    guard let indexPath = dataSource.indexPath(for: line) else { return }
    followsBottom = false
    unpin()
    stopFollowing()
    if measureLink != nil {
      measureNear(lineIndex[line])
      collection.collectionViewLayout.invalidateLayout()
    }
    collection.layoutIfNeeded()
    guard let frame = collection.layoutAttributesForItem(at: indexPath)?.frame else { return }
    let top = -collection.adjustedContentInset.top
    collection.contentOffset.y = min(max(top, frame.minY + top - Spacing.xl), max(top, plainEnd))
    updateToBottomButton()
  }

  private func scrollToBottom(animated: Bool) {
    stopFollowing()
    if animated {
      UIView.animate(withDuration: 0.3) { self.settleAtBottom() }
    } else {
      settleAtBottom()
    }
  }

  private func settleAtBottom() {
    collection.layoutIfNeeded()
    fitPinRoom()
    guard !isPinning else { return }
    let target = bottomOffset
    if abs(target - collection.contentOffset.y) > 0.5 { collection.contentOffset.y = target }
  }

  /// The end moved while the reader follows it. Words arriving a line at a time are glided to, a frame at a
  /// time, so the text rises instead of stepping; anything bigger, or the list getting shorter, lands at once.
  private func followBottom() {
    collection.layoutIfNeeded()
    fitPinRoom()
    guard !isPinning else { return }
    let gap = bottomOffset - collection.contentOffset.y
    guard fadesNewLines, view.window != nil, !UIAccessibility.isReduceMotionEnabled,
      gap > 0.5, gap < collection.bounds.height * 0.6
    else {
      scrollToBottom(animated: false)
      return
    }
    guard followLink == nil else { return }
    let link = CADisplayLink(target: self, selector: #selector(followStep))
    followTime = CACurrentMediaTime()
    link.add(to: .main, forMode: .common)
    followLink = link
  }

  @objc private func followStep(_ link: CADisplayLink) {
    let elapsed = min(1.0 / 30, max(0, link.targetTimestamp - followTime))
    followTime = link.targetTimestamp
    guard followsBottom, !collection.isDragging, !collection.isDecelerating else { return stopFollowing() }
    let gap = bottomOffset - collection.contentOffset.y
    // Closes most of the distance in a few frames, at least a pixel a frame.
    let step = max(gap * (1 - exp(-elapsed / 0.06)), 1 / traitCollection.displayScale)
    guard gap > 0.5, step < gap else {
      collection.contentOffset.y = bottomOffset
      return stopFollowing()
    }
    collection.contentOffset.y += step
  }

  private func stopFollowing() {
    followLink?.invalidate()
    followLink = nil
  }

  private var springBack: DispatchWorkItem?
  private var followLink: CADisplayLink?
  private var followTime: CFTimeInterval = 0

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    // Rows left unmeasured when the page went away.
    if projection.lines.contains(where: { heights[$0] == nil }) { relayout() }
    composer.resumeDictation()
    updateLiveClock()
    model.watchWorkers()
    if followsBottom { scrollToBottom(animated: false) }
    if !model.isTerminalChat { watchSendTip() }
    PhotoGrid.warmUp()
    // Turning or folding the phone moves the page to another column, and it appears again.
    guard !hasSettled else { return }
    hasSettled = true
    // What was there on opening just shows; what arrives after fades in.
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
      self?.fadesNewLines = true
      // One page back read ahead of time, so the first scroll up doesn't wait for it.
      self?.loadOlderNearTop(force: true)
    }
  }

  /// The send hint, once: shortly after the first chat settles on screen, unless something else is up.
  /// Tracked here rather than by TipKit's own rules, which could spend the one showing on a chat that
  /// never made it on screen. Settings › Orca iOS can bring it back.
  private func watchSendTip() {
    guard !SendHoldTip.seen else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
      guard let self, !SendHoldTip.seen, self.view.window != nil, self.presentedViewController == nil,
        self.parent?.presentedViewController == nil
      else { return }
      SendHoldTip.seen = true
      let popover = TipUIPopoverViewController(SendHoldTip(), sourceItem: self.composer.sendAnchor) { [weak self] action in
        self?.dismiss(animated: true)
        if action.id == "settings" {
          self?.navigationController?.pushViewController(OrcaIOSSettingsViewController(), animated: true)
        }
      }
      popover.popoverPresentationController?.permittedArrowDirections = .down
      self.present(popover, animated: true)
      // The popover's close button only invalidates the tip; the popover stays up until told otherwise.
      Task { [weak self, weak popover] in
        for await status in SendHoldTip().statusUpdates {
          guard case .invalidated = status else { continue }
          if let popover, popover.presentingViewController != nil { self?.dismiss(animated: true) }
          return
        }
      }
    }
  }

  /// Asks `/btw`'s question in a fork through the newest finished answer; while a reply runs, or before
  /// the first, says why not and keeps the draft.
  func askAside(_ question: String, typed: String, attachments: [OutgoingAttachment]) {
    let refuse = { (reason: String) in
      self.composer.restore(text: typed, attachments: attachments)
      self.say(reason)
    }
    guard !question.isEmpty else {
      return refuse(String(localized: "components.native-chat.sideChat.argumentHint", defaultValue: "<question>"))
    }
    guard attachments.isEmpty else {
      return refuse(
        String(
          localized: "components.native-chat.sideChat.textOnly",
          defaultValue: "Side chats take text only. Remove attachments, then send it again."))
    }
    guard !model.isWorking else {
      return refuse(
        String(localized: "components.native-chat.sideChat.replyRunning", defaultValue: "Available when this reply finishes."))
    }
    guard let through = projection.finalAnswers.compactMap({ projection.items[$0] }).max(by: { $0.observedAt < $1.observedAt })?.id
    else {
      return refuse(
        String(localized: "components.native-chat.sideChat.noReply", defaultValue: "Available after the first reply."))
    }
    ChatDraftStore.save(model.sessionId, text: "", attachments: [])
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    onSideQuestion?(question, through)
  }

  /// Selected words, quoted into the next message.
  private func quote(_ text: String) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    Haptics.select()
    setQuote(trimmed)
    composer.focus()
  }

  func setQuote(_ text: String?) {
    let stripped = text.map { HiddenCharacters.strip($0) }
    if let removed = stripped?.removed { composer.onHiddenCharacters?(removed) }
    let text = stripped?.text
    quoteBar.show(text)
    dockAboveQuote?.isActive = false
    dockAboveQuote = trays.bottomAnchor.constraint(equalTo: text == nil ? deck.bottomAnchor : quoteBar.topAnchor, constant: text == nil ? 0 : -Spacing.xs)
    dockAboveQuote?.isActive = true
    UIView.animate(withDuration: 0.25) { self.view.layoutIfNeeded() }
  }

  private var dockAboveQuote: NSLayoutConstraint?

  /// The last thing a thought said: its final non-empty line, without markdown emphasis.
  private static func latestThought(_ item: TranscriptItem) -> String? {
    guard case .message(let message) = item.body else { return nil }
    let line = message.text.split(whereSeparator: \.isNewline).last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    return line.map { String($0).replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces) }
  }

  /// Lines already shown once; a line seen for the first time after the chat has loaded fades in rather
  /// than popping, so a turn's new thoughts, calls and words arrive smoothly.
  private var shownLines: Set<ChatLine> = []
  /// Replies shown in full; others type out as they arrive.
  private var settledAnswers: Set<String> = []
  /// The turn just ended: one tap of the Taptic Engine once its reply is fully on screen.
  private var buzzPending = false

  private func buzzIfDone() {
    guard buzzPending, view.window != nil else { return }
    let typing = collection.visibleCells.contains { cell in
      (cell.contentView.subviews.first as? HostedRowView<AnswerView>)?.content.isRevealing ?? false
    }
    guard !typing else { return }
    buzzPending = false
    UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: 0.9)
  }
  /// Set by a tap that opens or closes a row; the next change to the list animates.
  private var animatesNextChange = false
  private var hasSettled = false
  private var fadesNewLines = false

  func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
    guard let line = dataSource.itemIdentifier(for: indexPath) else { return }
    switch line {
    case .answer, .thoughtText:
      liveRows[line] = cell
      // Typing out from nothing, it needs less than the whole reply it was measured with.
      if !isSettled(line) { rowGrew() }
    default: break
    }
    let new = shownLines.insert(line).inserted
    guard new, fadesNewLines else {
      // A reused cell may carry a fade cut short.
      cell.contentView.layer.removeAllAnimations()
      cell.contentView.alpha = 1
      cell.contentView.transform = .identity
      return
    }
    cell.contentView.alpha = 0
    cell.contentView.transform = CGAffineTransform(translationX: 0, y: 6)
    UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
      cell.contentView.alpha = 1
      cell.contentView.transform = .identity
    }
  }

  func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
    guard let line = liveRows.first(where: { $0.value === cell })?.key else { return }
    liveRows[line] = nil
    // Off screen it stops typing: back in view it shows whole, at the height the whole of it measures.
    if !isSettled(line) {
      heights[line] = nil
      if case .answer(let id) = line { settledAnswers.insert(id) }
      rowGrew(relayout: true)
    }
  }

  /// Whether a row that can type out or stream shows all its words, at rest.
  private func isSettled(_ line: ChatLine) -> Bool {
    switch line {
    case .answer(let id): settledAnswers.contains(id) && projection.finalAnswers.contains(id)
    case .thoughtText(let id):
      if let item = projection.items[id], case .message(let message) = item.body { !message.isStreaming } else { true }
    default: true
    }
  }

  private var distanceFromBottom: CGFloat { plainEnd - collection.contentOffset.y }
  /// Reaching the end by hand follows it again; the end is where a sent message holds the view, as long as its reply
  /// fits under it.
  private func resumeFollowing() {
    guard collection.contentOffset.y >= lastOffset - 1 else { return }
    followsBottom = true
    if isPinned, plainEnd > (pinOffset ?? plainEnd) + 1 {
      isPinned = false
      fitPinRoom()
    }
  }

  private func updateToBottomButton() {
    let show = (!followsBottom || isPinned) && distanceFromBottom > 80
    guard (toBottom.alpha > 0) != show else { return }
    UIView.animate(withDuration: 0.2) { self.toBottom.alpha = show ? 1 : 0 }
  }
}

extension ChatViewController: UICollectionViewDelegateFlowLayout {
  func collectionView(
    _ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath
  ) -> CGSize {
    let width = rowWidth
    guard width > 0, let line = dataSource.itemIdentifier(for: indexPath) else { return CGSize(width: max(width, 1), height: 1) }
    if let known = heights[line] { return CGSize(width: width, height: known.height) }
    if measureLink != nil || measuresLive { return CGSize(width: width, height: guesses[line] ?? Self.guess) }
    return CGSize(width: width, height: measure(line, width))
  }

  func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
    resizeAnchor = nil
    followsBottom = false
    isPinning = false
    stopFollowing()
  }

  func scrollViewDidScroll(_ scrollView: UIScrollView) {
    if followsBottom, !isPinning, !collection.isTracking, isResizing,
      abs(bottomOffset - collection.contentOffset.y) > 0.5
    {
      collection.contentOffset.y = bottomOffset
    }
    if !collection.isTracking { springBackLater() }
    updateToBottomButton()
    loadOlderNearTop()
  }

  /// As the bars over it go or come back, the system moves the list by their height: someone reading its end stays there.
  func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
    guard followsBottom, !isPinning, !collection.isTracking, view.window != nil,
      abs(bottomOffset - collection.contentOffset.y) > 0.5
    else { return }
    collection.contentOffset.y = bottomOffset
  }

  /// Nearing the top of what is loaded reads the page before it, well ahead of the top (a few screens), so
  /// the rows are in place before the reader gets there; it keeps reading while they are still near.
  private func loadOlderNearTop(force: Bool = false) {
    let ahead = max(1600, collection.bounds.height * 3)
    guard model.transcript.hasOlder, !model.isLoadingOlder, !olderPending, model.olderFailure == nil,
      force || collection.contentOffset.y + collection.adjustedContentInset.top < ahead
    else { return }
    olderPending = true
    let model = model
    Task { [weak self] in
      await model.loadOlder()
      // Nothing came: let the next scroll ask again.
      try? await Task.sleep(for: .milliseconds(300))
      self?.olderPending = false
    }
  }

  /// The transcript got shorter under a reader scrolled past its new end (a fresh snapshot, rows folding):
  /// back to the end, rather than a screen of nothing.
  private func clampOffset() {
    // Pulled past the end by hand, it springs back by itself.
    guard !collection.isTracking, !collection.isDragging, !collection.isDecelerating else { return springBackLater() }
    if isPastEnd { collection.contentOffset.y = lastOffset }
  }

  /// The furthest the view goes: the chat's end, or the message held at the top.
  private var lastOffset: CGFloat { max(plainEnd, pinOffset ?? -.greatestFiniteMagnitude) }
  private var isPastEnd: Bool { collection.contentOffset.y > lastOffset + 1 }

  /// Rows that change under a list springing back can stop it where it is: once it stands still past the end, it is
  /// brought back.
  private func springBackLater() {
    springBack?.cancel()
    guard isPastEnd else { return springBack = nil }
    let check = DispatchWorkItem { [weak self] in
      guard let self else { return }
      springBack = nil
      guard !collection.isTracking, isPastEnd else { return }
      UIView.animate(springDuration: 0.3, bounce: 0, options: .allowUserInteraction) { self.collection.contentOffset.y = self.lastOffset }
    }
    springBack = check
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: check)
  }

  func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
    clampOffset()
    resumeFollowing()
    updateToBottomButton()
  }

  func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
    guard !decelerate else { return springBackLater() }
    clampOffset()
    resumeFollowing()
  }

  func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
    switch dataSource.itemIdentifier(for: indexPath) {
    case .work, .run, .call, .edit, .backgroundRun, .subagents, .subagent, .subagentOf, .agentStarted, .agentMail, .workerReceipt: return true
    // A live thought opens too, and its words stream in under it.
    case .thoughts: return true
    case .prompt(let id): return projection.items[id].map { Self.promptLook($0).opens } ?? false
    case .pending(let id): return projection.pending[id].map(Self.isStuck) ?? false
    case .status(let id): return projection.items[id].map { noticeLook($0).opens } ?? false
    case .notice(let id): return projection.items[id].map(dividerOpens) ?? false
    default: return false
    }
  }

  func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
    collectionView.deselectItem(at: indexPath, animated: false)
    switch dataSource.itemIdentifier(for: indexPath) {
    case .work(let key):
      // Opening work is reading, not following the tail.
      followsBottom = false
      UISelectionFeedbackGenerator().selectionChanged()
      if expanded.contains(key) { expanded.remove(key) } else { expanded.insert(key) }
      animatesNextChange = true
      setNeedsUpdateProperties()
    case .thoughts(let key):
      followsBottom = false
      UISelectionFeedbackGenerator().selectionChanged()
      if openThoughts.contains(key) { openThoughts.remove(key) } else { openThoughts.insert(key) }
      animatesNextChange = true
      setNeedsUpdateProperties()
    case .run(let key):
      // Opens in place to its calls, as the official tool lines do.
      followsBottom = false
      UISelectionFeedbackGenerator().selectionChanged()
      openRuns[key] = !projection.opened.contains(key)
      animatesNextChange = true
      setNeedsUpdateProperties()
    case .call(let id):
      openStep(id)
    case .edit(let id, let index):
      openEdit(id, index)
    case .backgroundRun(let id):
      if let run = projection.backgroundRuns[id] { openBackgroundRun(run) }
    case .prompt(let id):
      guard let item = projection.items[id] else { return }
      if ChatProjection.isWaiting(item) { showPrompt(id) } else if case .toolCall = item.body { openStep(id) } else { openReceipt(item) }
    case .workerReceipt(let id):
      if let receipt = model.workerReceipts.first(where: { $0.id == id }) { openReceipt(receipt) }
    case .pending(let id):
      if let send = projection.pending[id] { offerRetry(send) }
    case .status(let id):
      if let item = projection.items[id] { openNotice(item) }
    case .notice(let id):
      if let item = projection.items[id] { openDivider(item) }
    case .subagents(let key):
      followsBottom = false
      UISelectionFeedbackGenerator().selectionChanged()
      openRuns[key] = !projection.opened.contains(key)
      animatesNextChange = true
      setNeedsUpdateProperties()
    case .subagent(let itemId, let agentId), .subagentOf(let itemId, let agentId):
      if let agent = subagent(itemId: itemId, agentId: agentId) { openSubagent(agent) }
    case .agentStarted(let id), .agentMail(let id):
      if let item = projection.items[id] { openMail(item) }
    default:
      break
    }
  }
}

/// Wraps a plain view so a list cell can host it and keep it across reconfigures.
private final class HostedRowView<Content: UIView>: UIView {
  let content: Content

  init(_ content: Content) {
    self.content = content
    super.init(frame: .zero)
    content.translatesAutoresizingMaskIntoConstraints = false
    addSubview(content)
    content.pin(to: self)
  }

  /// Fills a cell whose height the list has already decided. The bottom gives way rather than break when a
  /// row is, for a frame, between two heights.
  func fill(_ container: UIView) {
    translatesAutoresizingMaskIntoConstraints = false
    let bottom = bottomAnchor.constraint(equalTo: container.bottomAnchor)
    bottom.priority = UILayoutPriority(999)
    NSLayoutConstraint.activate([
      topAnchor.constraint(equalTo: container.topAnchor),
      leadingAnchor.constraint(equalTo: container.leadingAnchor),
      trailingAnchor.constraint(equalTo: container.trailingAnchor),
      bottom,
    ])
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

extension ChatViewController: PHPickerViewControllerDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate,
  UIDocumentPickerDelegate
{
  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    let providers = results.map(\.itemProvider)
    composer.attach { await AttachmentIntake.load(providers) }
  }

  func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
    picker.dismiss(animated: true)
    guard let image = info[.originalImage] as? UIImage, let data = image.jpegData(compressionQuality: 0.9),
      let attachment = AttachmentIntake.image(data, name: "Photo.jpg")
    else { return }
    composer.add([attachment])
  }

  func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
    picker.dismiss(animated: true)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    composer.attach { await Task.detached { AttachmentIntake.read(files: urls) }.value }
  }
}

extension ChatViewController: CreaseTyper {
  func startTyping() { if !readOnly, currentPrompt() == nil { composer.focus() } }
  func stopTyping() { view.endEditing(true) }
}
