import OrcaCore
import UIKit

/// The chat composer: the official card's layout (text, then + · model · … · mic · send) on a Liquid Glass
/// surface, with a send button that changes with the chat's state.
final class ChatComposerView: UIView, UITextViewDelegate, UIDropInteractionDelegate, UIGestureRecognizerDelegate {
  enum Action: Equatable {
    case send, stop, loading, dictate
  }

  /// The text and attachments, and whether they go the other way than a tap does while the agent works.
  var onSend: ((String, [OutgoingAttachment], Bool) -> Void)?
  /// Whether a message sent now would wait for the turn to end; the argument asks about the hold menu's other way.
  var queuesSend: ((Bool) -> Bool)?
  /// The words or the attachments changed.
  var onDraftChange: (() -> Void)?
  /// Skills picked from the menu for this message.
  var skills: [PickedSkill] = []
  /// Rows of the + menu that are the chat's: workspace files, commands, modes.
  var moreAttachChoices: (() -> [UIMenuElement])?
  /// Characters nobody can see were taken out of text that was put in.
  var onHiddenCharacters: ((HiddenCharacters) -> Void)?
  /// Takes the placeholder's place while the field is for something else, such as a goal.
  var hint: String? { didSet { if hint != oldValue { refresh() } } }
  /// The message the agent expects next, shown in the empty field; a swipe to the right takes it.
  var suggestion: String? { didSet { if suggestion != oldValue { refresh() } } }
  /// A stop is on its way.
  var isStopping = false { didSet { if isStopping != oldValue { refresh() } } }
  /// Stop takes Send's place once a message is out, so a double tap on Send would cancel what it started.
  private var sentAt: Date?
  /// A queued message is open here: sending saves it.
  private(set) var isEditingMessage = false
  var isTyping: Bool { textView.isFirstResponder }
  private var takesAttachments = true
  var onStop: (() -> Void)?
  var onHeightChange: (() -> Void)?
  /// The + menu's sources: photos, the camera, files. The composer pastes on its own.
  var onPickPhotos: (() -> Void)?
  var onTakePhoto: (() -> Void)?
  var onPickFiles: (() -> Void)?
  /// An image chip was tapped: the images waiting to go, and which one.
  var onOpenImages: (([UIImage], Int) -> Void)?
  /// A text chip was tapped: its name and what it holds.
  var onOpenText: ((String, String) -> Void)?
  /// Something the composer can't do, said by its screen.
  var onError: ((String) -> Void)?
  var onAttachmentEdit: (() -> Void)?
  /// The computer dictation may go to, and the workspace whose words it knows.
  var dictationPlace: (() -> (host: HostSession?, worktreeId: String?))?
  /// The chat the words are for, so it can be left and found again; without one, leaving ends the dictation.
  var dictationHome: (() -> Dictation.Home?)?
  /// The computer needs dictation set up.
  var onDictationSetup: ((HostSession) -> Void)?
  /// Words that came after the composer was gone.
  var onLateDictation: ((String) -> Void)?
  /// Over the controls row while this composer dictates.
  private(set) var dictationStrip: ChatDictationStrip?
  /// The words so far, under the field until they go in.
  private let dictationWords = TextLabel(size: 16, color: Palette.textMuted, lines: 3)
  private var rowTop: NSLayoutConstraint!

  let textView = ComposerTextView()
  /// What goes with the next message, shown as chips above the text.
  private(set) var attachments: [OutgoingAttachment] = [] {
    didSet {
      drawAttachments()
      onDraftChange?()
    }
  }
  private let attachmentStrip = UIScrollView()
  private let attachmentRow = UIStackView()
  private let placeholder = TextLabel(size: 16, color: Palette.textMuted, lines: 1)
  private static let placeholderText = String(
    localized: "chat.composer.placeholder", defaultValue: "Ask anything, @ to mention files, / for commands")
  private static let shortPlaceholder = String(localized: "chat.composer.shortPlaceholder", defaultValue: "Ask anything")
  private static let hintWidth = ceil(
    (placeholderText as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 16)]).width)
  private var readOnlyPlaceholder: (title: String, color: UIColor)?
  private let container = UIVisualEffectView(effect: UIGlassContainerEffect())
  private let surface = UIVisualEffectView()
  private let attach = UIButton(configuration: .glass())
  /// The +: what it opens grows out of it.
  var attachButton: UIView { attach }
  private let mention = UIButton(configuration: .glass())
  let modelChip = MenuHoldingButton(configuration: .glass())
  /// Where hints about sending point.
  var sendAnchor: UIView { sendButton }
  /// How full the context window is; the chat opens the breakdown from it.
  let contextRing = ContextRingButton()
  private let mic = UIButton(configuration: .plain())
  private let sendButton = SendButton()
  private var textHeight: NSLayoutConstraint!
  /// The composer: one line at rest (+, the field, the mic and send), a card with its controls row while
  /// editing or holding a draft, and, dragged up by its grabber, the whole screen for writing.
  private let row = UIStackView()
  private var compactControls = false
  /// The row's flexible gap; in the one-line state the field fills it, whichever controls follow.
  private let rowSpacer = UIView()
  private let grabber = UIView()
  private let grabberArea = UIView()
  private let linePull = UIPanGestureRecognizer()
  private var expandedSet: [NSLayoutConstraint] = []
  private var collapsedSet: [NSLayoutConstraint] = []
  /// One line between + and the mic, on the keyboard of a phone standing like a laptop: what is read keeps its half.
  private var slimSet: [NSLayoutConstraint] = []
  /// How wide the field is on that one line; words longer than it get the card.
  private var slimWidth: CGFloat = 0
  /// Pulled up out of the one line.
  private var isPulled = false
  private var grabberTop: NSLayoutConstraint!
  private var rowBottom: NSLayoutConstraint!
  private var chipHeight: NSLayoutConstraint!
  private enum Shape { case rest, slim, card }
  private var shape: Shape?
  var isCollapsed: Bool { shape == .rest }
  var isSlim = false {
    didSet { if isSlim != oldValue { updateShape(animated: window != nil) } }
  }
  /// 0 inline, 1 full screen; in between while dragged.
  private(set) var fullScreenProgress: CGFloat = 0
  private var dragStart: CGFloat = 0
  /// The tallest the field may grow, from the chat (the space above the composer).
  var fullTextHeight: (() -> CGFloat)?
  /// The full-screen progress changed: the chat dims behind it.
  var onFullScreen: ((CGFloat) -> Void)?
  private var textTop: NSLayoutConstraint!
  private var textUnderChips: NSLayoutConstraint!
  private var working = false
  var isWorking: Bool { working }
  /// Set for good at init: a room's or an item's box, without a chat's own controls. Only its words change.
  var groupPlaceholder: String? { didSet { placeholder.text = groupPlaceholder ?? Self.placeholderText } }
  private var sendAvailable = true
  private var sending = false
  private var groupAttachmentNotice: String?

  init(groupPlaceholder: String? = nil) {
    self.groupPlaceholder = groupPlaceholder
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    (container.effect as? UIGlassContainerEffect)?.spacing = 8
    container.translatesAutoresizingMaskIntoConstraints = false
    let glass = UIGlassEffect(style: .regular)
    // Not interactive: an interactive glass takes the text view's long press, and with it Paste.
    glass.isInteractive = false
    surface.effect = glass
    surface.cornerConfiguration = .uniformCorners(radius: .fixed(Radius.floating))
    surface.translatesAutoresizingMaskIntoConstraints = false
    addSubview(container)
    container.contentView.addSubview(surface)

    textView.font = .systemFont(ofSize: 16)
    textView.textColor = Palette.textPrimary
    textView.backgroundColor = .clear
    // One line sits in the middle of the 32 pt field: the inset is half of what the line leaves.
    let inset = floor((32 - (UIFont.systemFont(ofSize: 16).lineHeight)) / 2)
    textView.textContainerInset = UIEdgeInsets(top: inset, left: 0, bottom: inset, right: 0)
    textView.textContainer.lineFragmentPadding = 0
    textView.isScrollEnabled = false
    textView.delegate = self
    textView.translatesAutoresizingMaskIntoConstraints = false
    textView.keyboardDismissMode = .interactive
    // A long draft must never squeeze the buttons beside the one-line field.
    textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    textView.setContentHuggingPriority(.defaultLow, for: .horizontal)
    placeholder.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    placeholder.text = groupPlaceholder ?? Self.placeholderText
    placeholder.isUserInteractionEnabled = false

    attach.configuration?.image = Lucide.plus.image(size: 20, strokeWidth: 2)
    attach.configuration?.baseForegroundColor = Palette.textPrimary
    attach.configuration?.cornerStyle = .capsule
    attach.configuration?.contentInsets = .init(top: 10, leading: 10, bottom: 10, trailing: 10)
    attach.accessibilityLabel = String(localized: "chat.composer.addToMessage", defaultValue: "Add to message")
    // The system menu, grown out of the + itself; built as it opens so Paste and the panel follow the moment.
    attach.showsMenuAsPrimaryAction = true
    attach.preferredMenuElementOrder = .fixed
    attach.menu = UIMenu(children: [
      UIDeferredMenuElement.uncached { [weak self] completion in
        guard let self else { return completion([]) }
        if let groupAttachmentNotice {
          return completion([UIAction(title: groupAttachmentNotice, attributes: .disabled) { _ in }])
        }
        let sources: [UIMenuElement] = self.attachChoices().map { choice in
          UIAction(title: choice.title, image: choice.image) { _ in choice.run() }
        }
        let more = isEditingMessage ? [] : moreAttachChoices?() ?? []
        completion(sources + (more.isEmpty ? [] : [UIMenu(options: .displayInline, children: more)]))
      }
    ])
    if groupPlaceholder == nil {
      textView.onPasteAttachments = { [weak self] providers in self?.take(providers) }
      textView.onPasteText = { [weak self] text in
        guard let self else { return }
        let stripped = HiddenCharacters.strip(text)
        if let removed = stripped.removed { onHiddenCharacters?(removed) }
        // Nothing left to send once the hidden characters are gone.
        if !stripped.text.isEmpty { add([AttachmentIntake.textFile(stripped.text)]) }
      }
      let swipe = UISwipeGestureRecognizer(target: self, action: #selector(acceptSuggestion))
      swipe.direction = .right
      swipe.delegate = self
      surface.addGestureRecognizer(swipe)
      addInteraction(UIDropInteraction(delegate: self))
    } else {
      mention.showsMenuAsPrimaryAction = true
      mention.accessibilityLabel = String(localized: "bots.groups.mention", defaultValue: "Mention a bot")
      textView.font = .preferredFont(forTextStyle: .body)
      textView.adjustsFontForContentSizeCategory = true
    }
    mention.isHidden = true

    attachmentStrip.showsHorizontalScrollIndicator = false
    attachmentStrip.translatesAutoresizingMaskIntoConstraints = false
    attachmentRow.spacing = Spacing.sm
    attachmentRow.alignment = .center
    attachmentRow.translatesAutoresizingMaskIntoConstraints = false
    attachmentStrip.addSubview(attachmentRow)
    attachmentStrip.isHidden = true

    modelChip.configuration?.cornerStyle = .capsule
    modelChip.configuration?.baseForegroundColor = Palette.textPrimary
    // Don't let a long model name turn the toolbar into a column of individual characters.
    modelChip.configuration?.titleLineBreakMode = .byTruncatingTail
    modelChip.titleLabel?.adjustsFontSizeToFitWidth = true
    modelChip.titleLabel?.minimumScaleFactor = 0.82
    modelChip.configuration?.imagePadding = 6
    modelChip.configuration?.contentInsets = .init(top: 10, leading: 12, bottom: 10, trailing: 14)
    modelChip.showsMenuAsPrimaryAction = true
    // The menu opens upward; keep the model first, as it reads.
    modelChip.preferredMenuElementOrder = .fixed
    modelChip.isHidden = true
    modelChip.setContentHuggingPriority(.defaultHigh, for: .horizontal)
    rowSpacer.setContentHuggingPriority(.init(1), for: .horizontal)

    mic.configuration?.image = Lucide.mic.image(size: 20, strokeWidth: 2)
    mic.configuration?.baseForegroundColor = Palette.textSecondary
    mic.accessibilityLabel = String(localized: "dictation.controls.start", defaultValue: "Dictate")
    mic.addAction(UIAction { [weak self] _ in self?.startDictation() }, for: .primaryActionTriggered)
    let hold = UILongPressGestureRecognizer(target: self, action: #selector(micHeld(_:)))
    hold.minimumPressDuration = 0.35
    mic.addGestureRecognizer(hold)
    dictationWords.lineBreakMode = .byTruncatingHead
    dictationWords.isHidden = true

    sendButton.addAction(UIAction { [weak self] _ in self?.primaryTapped() }, for: .touchUpInside)
    // Holding send while the agent works offers the other way to send (MobileNativeChatSendButton.tsx).
    sendButton.addInteraction(UIContextMenuInteraction(delegate: self))

    [attach, modelChip, rowSpacer, contextRing, mention, mic, sendButton].forEach { row.addArrangedSubview($0) }
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = Spacing.sm
    // Two pieces of glass side by side stay apart where a narrow screen closes the other gaps up.
    row.setCustomSpacing(Spacing.sm, after: attach)
    row.isLayoutMarginsRelativeArrangement = true
    row.insetsLayoutMarginsFromSafeArea = false
    attachmentStrip.contentInsetAdjustmentBehavior = .never
    row.directionalLayoutMargins = .init(top: 0, leading: Spacing.md, bottom: 0, trailing: Spacing.md)
    row.translatesAutoresizingMaskIntoConstraints = false
    for view in [attachmentStrip, textView, placeholder, dictationWords, row, grabberArea] as [UIView] { surface.contentView.addSubview(view) }
    // In the one-line state the field sits inside the controls row's span; it must take its own touches.
    surface.contentView.bringSubviewToFront(textView)
    grabber.backgroundColor = Palette.textMuted.withAlphaComponent(0.5)
    grabber.layer.cornerRadius = 2.5
    grabber.translatesAutoresizingMaskIntoConstraints = false
    grabberArea.translatesAutoresizingMaskIntoConstraints = false
    grabberArea.addSubview(grabber)
    grabberArea.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragged(_:))))
    // One line is too low for a grabber anyone could hit: all of it pulls up.
    linePull.addTarget(self, action: #selector(dragged(_:)))
    linePull.delegate = self
    surface.addGestureRecognizer(linePull)
    grabberArea.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(toggleFullScreen)))
    grabberArea.isAccessibilityElement = true
    grabberArea.accessibilityTraits = .button
    grabberArea.accessibilityLabel = String(localized: "orcaios.composer.fullScreen", defaultValue: "Full screen editor")
    textView.onHardwareReturn = { [weak self] in
      guard self?.sendButton.action == .send else { return }
      self?.send(alternate: false)
    }
    // The text sits under the attachment chips when there are any.
    textTop = textView.topAnchor.constraint(equalTo: surface.contentView.topAnchor, constant: Spacing.md + 2)
    textUnderChips = textView.topAnchor.constraint(equalTo: attachmentStrip.bottomAnchor, constant: Spacing.sm)

    textHeight = textView.heightAnchor.constraint(equalToConstant: 32)
    chipHeight = modelChip.heightAnchor.constraint(equalToConstant: 44)
    grabberTop = grabber.topAnchor.constraint(equalTo: grabberArea.topAnchor, constant: 6)
    rowBottom = row.bottomAnchor.constraint(equalTo: surface.contentView.bottomAnchor, constant: -Spacing.md)
    NSLayoutConstraint.activate([
      container.topAnchor.constraint(equalTo: topAnchor),
      container.leadingAnchor.constraint(equalTo: leadingAnchor),
      container.trailingAnchor.constraint(equalTo: trailingAnchor),
      container.bottomAnchor.constraint(equalTo: bottomAnchor),
      surface.topAnchor.constraint(equalTo: container.contentView.topAnchor),
      surface.leadingAnchor.constraint(equalTo: container.contentView.leadingAnchor, constant: Spacing.md),
      surface.trailingAnchor.constraint(equalTo: container.contentView.trailingAnchor, constant: -Spacing.md),
      surface.bottomAnchor.constraint(equalTo: container.contentView.bottomAnchor, constant: -Spacing.sm),
      textTop,
      attachmentStrip.topAnchor.constraint(equalTo: surface.contentView.topAnchor, constant: Spacing.md),
      attachmentStrip.leadingAnchor.constraint(equalTo: surface.contentView.leadingAnchor, constant: Spacing.md),
      attachmentStrip.trailingAnchor.constraint(equalTo: surface.contentView.trailingAnchor, constant: -Spacing.md),
      attachmentStrip.heightAnchor.constraint(equalToConstant: 56),
      attachmentRow.leadingAnchor.constraint(equalTo: attachmentStrip.contentLayoutGuide.leadingAnchor),
      attachmentRow.trailingAnchor.constraint(equalTo: attachmentStrip.contentLayoutGuide.trailingAnchor),
      attachmentRow.topAnchor.constraint(equalTo: attachmentStrip.contentLayoutGuide.topAnchor),
      attachmentRow.bottomAnchor.constraint(equalTo: attachmentStrip.contentLayoutGuide.bottomAnchor),
      attachmentRow.heightAnchor.constraint(equalTo: attachmentStrip.frameLayoutGuide.heightAnchor),
      textHeight,
      placeholder.leadingAnchor.constraint(equalTo: textView.leadingAnchor),
      placeholder.trailingAnchor.constraint(lessThanOrEqualTo: textView.trailingAnchor),
      // On the first line, however tall the field grows.
      placeholder.topAnchor.constraint(equalTo: textView.topAnchor, constant: textView.textContainerInset.top),
      dictationWords.topAnchor.constraint(equalTo: textView.bottomAnchor, constant: Spacing.sm),
      dictationWords.leadingAnchor.constraint(equalTo: textView.leadingAnchor),
      dictationWords.trailingAnchor.constraint(equalTo: textView.trailingAnchor),
      row.leadingAnchor.constraint(equalTo: surface.contentView.leadingAnchor),
      row.trailingAnchor.constraint(equalTo: surface.contentView.trailingAnchor),
      rowSpacer.widthAnchor.constraint(greaterThanOrEqualToConstant: 0),
      chipHeight,
      rowBottom,
      mic.widthAnchor.constraint(equalToConstant: 44),
      attach.widthAnchor.constraint(equalToConstant: 44),
      attach.heightAnchor.constraint(equalToConstant: 44),
      mic.heightAnchor.constraint(equalToConstant: 44),
      grabberArea.topAnchor.constraint(equalTo: surface.contentView.topAnchor),
      grabberArea.centerXAnchor.constraint(equalTo: surface.contentView.centerXAnchor),
      grabberArea.widthAnchor.constraint(equalToConstant: 120),
      grabberArea.heightAnchor.constraint(equalToConstant: 18),
      grabber.centerXAnchor.constraint(equalTo: grabberArea.centerXAnchor),
      grabberTop,
      grabber.widthAnchor.constraint(equalToConstant: 36),
      grabber.heightAnchor.constraint(equalToConstant: 5),
    ])
    rowTop = row.topAnchor.constraint(equalTo: textView.bottomAnchor, constant: Spacing.sm)
    // The card: the field across the surface, its controls row under it.
    expandedSet = [
      textView.leadingAnchor.constraint(equalTo: surface.contentView.leadingAnchor, constant: Spacing.lg + 2),
      textView.trailingAnchor.constraint(equalTo: surface.contentView.trailingAnchor, constant: -Spacing.lg),
      rowTop,
    ]
    // At rest: one line, the field between + and the mic.
    collapsedSet = [
      textView.leadingAnchor.constraint(equalTo: attach.trailingAnchor, constant: Spacing.xs),
      textView.trailingAnchor.constraint(equalTo: rowSpacer.trailingAnchor, constant: -Spacing.xs),
      textView.centerYAnchor.constraint(equalTo: row.centerYAnchor),
      row.topAnchor.constraint(equalTo: surface.contentView.topAnchor, constant: Spacing.sm),
    ]
    let room = rowSpacer.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.lineRoom)
    room.priority = .init(999)
    slimSet = [
      textView.leadingAnchor.constraint(equalTo: rowSpacer.leadingAnchor, constant: Spacing.xs),
      textView.trailingAnchor.constraint(equalTo: rowSpacer.trailingAnchor, constant: -Spacing.xs),
      textView.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -6),
      textView.topAnchor.constraint(equalTo: surface.contentView.topAnchor, constant: 10),
      room,
    ]
    NSLayoutConstraint.activate(expandedSet)
    refresh()
    updateShape(animated: false)
  }

  // MARK: Rest, card and full screen

  func showReadOnly(_ title: String, color: UIColor) {
    readOnlyPlaceholder = (title, color)
    textView.isEditable = false
    textView.isSelectable = false
    attach.isEnabled = false
    mic.isEnabled = false
    sendButton.isEnabled = false
    isUserInteractionEnabled = false
    isAccessibilityElement = true
    accessibilityLabel = title
    accessibilityTraits = .staticText
    refresh()
  }

  func textViewDidBeginEditing(_ textView: UITextView) {
    updateShape(animated: true)
    if groupPlaceholder != nil { reportToken() }
  }

  func textViewDidEndEditing(_ textView: UITextView) {
    isPulled = false
    updateShape(animated: true)
    if groupPlaceholder != nil {
      lastToken = nil
      onToken?(nil)
    }
  }

  /// One line when nothing is being written; the card otherwise.
  /// At rest the + is a bare glyph inside the bar; while writing it sits on its own glass.
  private func styleAttach(collapsed: Bool) {
    var configuration: UIButton.Configuration = collapsed ? .plain() : .glass()
    configuration.image = Lucide.plus.image(size: 20, strokeWidth: 2)
    configuration.baseForegroundColor = Palette.textPrimary
    configuration.cornerStyle = .capsule
    configuration.contentInsets = .init(top: 10, leading: 10, bottom: 10, trailing: 10)
    attach.configuration = configuration
    configuration.image = Lucide.atSign.image(size: 20, strokeWidth: 2)
    mention.configuration = configuration
  }

  private var shouldCollapse: Bool {
    !isDictating && !textView.isFirstResponder && fullScreenProgress == 0 && (groupPlaceholder == nil || (attachments.isEmpty && reading == 0))
  }

  /// How tall the field grows before it scrolls, in lines: the official field's six.
  private var lines: CGFloat { shape == .slim ? 1 : 6 }

  /// What the composer adds to its field, from its constraints: sizes read back during a layout would chase it round.
  private var heightAroundText: CGFloat {
    if shape == .slim { return 16 + Spacing.sm }
    let above = attachments.isEmpty && reading == 0 ? Spacing.md + 2 : Spacing.md + 56 + Spacing.sm
    return above + Spacing.sm + 44 + Spacing.md + Spacing.sm
  }

  /// How tall the whole composer may be over the keyboard; past it the field scrolls.
  var room: CGFloat = .infinity {
    didSet { if abs(room - oldValue) > 0.5 || room.isInfinite != oldValue.isInfinite { DispatchQueue.main.async { [weak self] in self?.refresh() } } }
  }

  /// Resting means not being written in: a draft rests too, as one line of its words.
  private var fittingShape: Shape {
    let slim = isSlim && hasLineRoom && !isPulled && !isDictating && fullScreenProgress == 0 && attachments.isEmpty && reading == 0 && fitsLine
    // Beside a pane being typed into it is the same one line.
    if shouldCollapse, !slim { return .rest }
    return slim ? .slim : .card
  }

  /// The least the words have on the one line.
  private static let lineRoom: CGFloat = 180

  /// Whether one line holds the buttons, the model's name and room for words. Where it can't, as beside the list,
  /// writing takes the card: squeezed to nothing, the chip would still draw its name over the words.
  private var hasLineRoom: Bool {
    guard bounds.width > 0 else { return true }
    // The margins of the card and its row, three buttons, the context ring and the gaps between them.
    var taken = Spacing.md * 4 + 44 * 3 + 36 + Spacing.sm * 5
    if modelChip.menu != nil, let title = modelWords.title {
      // As the chip draws it on one line: the model alone, its insets, and its image with the padding after it.
      taken += ceil((title as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 14, weight: .medium)]).width) + 26
      if modelChip.configuration?.image != nil { taken += 15 + 6 }
    }
    return bounds.width >= taken + Self.lineRoom
  }

  /// Whether the words fit between the buttons. Once they didn't, a word less isn't enough to go back.
  private var fitsLine: Bool {
    let words = textView.text ?? ""
    guard !words.isEmpty else { return true }
    guard words.utf16.count < 200, !words.contains(where: \.isNewline) else { return false }
    let room = slimWidth > 0 ? slimWidth : max(120, bounds.width - 280)
    let width = (words as NSString).size(withAttributes: [.font: textView.font ?? .systemFont(ofSize: 16)]).width
    return width < (shape == .card ? room - 40 : room - 4)
  }

  private var hidesModel: Bool { isCollapsed }
  /// On one line of a narrow screen the chip names the model alone, and the words have the rest of its room.
  private var shortensModel: Bool { shape == .slim && bounds.width < 760 }
  private var modelWords: (title: String?, detail: String?) = (nil, nil)
  private var modelIsShort = false

  private func titleModel() {
    let short = shortensModel
    modelIsShort = short
    var configuration = modelChip.configuration
    configuration?.attributedTitle = modelWords.title.map {
      let size: CGFloat = short ? 14 : 15
      var text = AttributedString($0, attributes: AttributeContainer([.font: UIFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: Palette.textPrimary]))
      if let detail = modelWords.detail, !short {
        text += AttributedString(" \(detail)", attributes: AttributeContainer([.font: UIFont.systemFont(ofSize: size), .foregroundColor: Palette.textMuted]))
      }
      return text
    }
    modelChip.configuration = configuration
    modelChip.invalidateIntrinsicContentSize()
  }

  /// In or out of the row at once, so the field never slides under its words. A stack view told the same thing twice
  /// during an animation loses count and draws it over the field.
  private func placeModel() {
    if modelIsShort != shortensModel, !modelChip.isMenuOpen { UIView.performWithoutAnimation { titleModel() } }
    let hidden = hidesModel || modelChip.menu == nil
    guard modelChip.isHidden != hidden else { return }
    UIView.performWithoutAnimation {
      modelChip.isHidden = hidden
      row.layoutIfNeeded()
    }
  }

  private func updateShape(animated: Bool) {
    let next = fittingShape
    guard next != shape else { return }
    shape = next
    let collapse = next == .rest
    styleAttach(collapsed: next != .card)
    let change = {
      NSLayoutConstraint.deactivate(self.expandedSet + self.collapsedSet + self.slimSet + [self.textTop, self.textUnderChips])
      NSLayoutConstraint.activate(collapse ? self.collapsedSet : next == .slim ? self.slimSet : self.expandedSet)
      self.rowBottom.constant = next == .slim ? 0 : -Spacing.md
      // Room around it inside the one line.
      self.chipHeight.constant = next == .slim ? 32 : 44
      if next == .card {
        let chips = !self.attachments.isEmpty || self.reading > 0
        self.textTop.isActive = !chips
        self.textUnderChips.isActive = chips
      }
      self.grabberArea.alpha = next == .rest ? 0 : 1
      self.grabberTop.constant = next == .slim ? 3 : 6
      self.layoutIfNeeded()
      self.superview?.layoutIfNeeded()
    }
    placeModel()
    refresh()
    if animated { UIView.animate(withDuration: 0.24, delay: 0, options: .curveEaseOut, animations: change) } else { change() }
    refresh()
    onHeightChange?()
  }

  @objc private func toggleFullScreen() {
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    settleFullScreen(fullScreenProgress < 0.5)
  }

  @objc private func dragged(_ pan: UIPanGestureRecognizer) {
    let range = max(1, fullHeight - inlineHeight)
    switch pan.state {
    case .began:
      dragStart = fullScreenProgress
      if shape == .slim {
        isPulled = true
        updateShape(animated: true)
      }
    case .changed:
      let progress = min(1, max(0, dragStart - pan.translation(in: self).y / range))
      setFullScreen(progress)
    case .ended, .cancelled:
      let velocity = pan.velocity(in: self).y
      let dragged = pan.translation(in: self).y
      // Pulled down from the inline card: put the keyboard away.
      if dragStart == 0, dragged > 60 {
        isPulled = false
        settleFullScreen(false)
        textView.resignFirstResponder()
        return
      }
      settleFullScreen(abs(velocity) > 600 ? velocity < 0 : fullScreenProgress > 0.5)
    default: break
    }
  }

  private var inlineHeight: CGFloat { (textView.font?.lineHeight ?? 20) * lines + 8 }
  private var fullHeight: CGFloat { max(inlineHeight, fullTextHeight?() ?? inlineHeight) }

  private func setFullScreen(_ progress: CGFloat) {
    fullScreenProgress = progress
    textView.isScrollEnabled = true
    textHeight.constant = max(32, fittingHeight(capped: inlineHeight)) + (fullHeight - max(32, fittingHeight(capped: inlineHeight))) * progress
    onFullScreen?(progress)
    onHeightChange?()
    superview?.layoutIfNeeded()
  }

  private func settleFullScreen(_ full: Bool) {
    // A small pull opens the card; coming back from the whole screen it is what the words need again.
    if full { isPulled = false }
    if full, !textView.isFirstResponder { textView.becomeFirstResponder() }
    UIView.animate(springDuration: 0.42, bounce: 0) {
      self.setFullScreen(full ? 1 : 0)
    } completion: { _ in
      if !full { self.refresh() }
    }
  }

  private func fittingHeight(capped: CGFloat) -> CGFloat {
    let width = max(textView.bounds.width, 100)
    return min(ceil(textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height), capped)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// The model chip's label and menu, from the session's options.
  /// "Opus 5.5 Med": the model in the primary colour, its effort muted, as the official chip.
  /// A shield marks a chat that asks for no approvals.
  func setModel(title: String?, detail: String? = nil, fullAccess: Bool = false, waits: Bool = false, menu: UIMenu?) {
    guard !modelChip.isMenuOpen else {
      modelChip.whenClosed = { [weak self] in self?.setModel(title: title, detail: detail, fullAccess: fullAccess, waits: waits, menu: menu) }
      return
    }
    modelWords = (title, detail)
    titleModel()
    var configuration = modelChip.configuration
    configuration?.image = waits
      ? Lucide.clock.image(size: 15, strokeWidth: 2).withTintColor(Palette.textMuted, renderingMode: .alwaysOriginal) : fullAccess
      ? Lucide.shieldAlert.image(size: 15, strokeWidth: 2).withTintColor(Palette.statusAmber, renderingMode: .alwaysOriginal) : nil
    modelChip.configuration = configuration
    modelChip.accessibilityLabel = title.map { name in
      let value = [name, detail].compactMap { $0 }.joined(separator: " ")
      return String(
        format: fullAccess
          ? String(localized: "chat.sessionOptionPickers.modelFullAccessLabel", defaultValue: "Model, %1$@, full access")
          : String(localized: "chat.sessionOptionPickers.modelLabel", defaultValue: "Model, %1$@"), value)
    }
    modelChip.menu = menu
    placeModel()
    // A longer name may not leave the words their room.
    if shape != fittingShape { refresh() }
  }

  func setWorking(_ working: Bool) {
    self.working = working
    refresh()
  }

  func setGroupSendState(available: Bool, sending: Bool) {
    guard sendAvailable != available || self.sending != sending else { return }
    sendAvailable = available
    self.sending = sending
    // A draft remains editable while offline and stays in the field until acknowledged.
    textView.isEditable = !sending
    attach.isEnabled = !sending
    mention.isEnabled = !sending
    refresh()
  }

  /// Off, a draft can be written but not sent.
  func setSendAvailable(_ available: Bool) {
    guard sendAvailable != available else { return }
    sendAvailable = available
    refresh()
  }

  func setGroupAttachmentNotice(_ message: String?) { groupAttachmentNotice = message }

  func setMentionMenu(_ menu: UIMenu?) {
    mention.menu = menu
    mention.isHidden = menu == nil
  }

  func insertMention(_ name: String) {
    guard textView.isEditable else { return }
    focus()
    if let token = ComposerToken.at(textView.text ?? "", cursor: textView.selectedRange.location), case .file = token {
      complete(token, with: "@" + name)
      return
    }
    let source = (textView.text ?? "") as NSString
    let cursor = textView.selectedRange.location
    guard cursor <= source.length else { return }
    let spacing = source.substring(to: cursor).last.map { $0.isWhitespace ? "" : " " } ?? ""
    textView.insertText("\(spacing)@\(name) ")
    textViewDidChange(textView)
  }

  /// Whatever is put in from outside (a paste, a drop) goes in without the characters that hide text.
  func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
    if editsMention(range, with: text) { return false }
    guard textView.markedTextRange == nil, !text.isEmpty else { return true }
    let whole = (textView.text ?? "") as NSString
    guard NSMaxRange(range) <= whole.length else { return true }
    let stripped = HiddenCharacters.strip(
      text, before: whole.substring(to: range.location), after: whole.substring(from: NSMaxRange(range)))
    guard let removed = stripped.removed else { return true }
    onHiddenCharacters?(removed)
    if let start = textView.position(from: textView.beginningOfDocument, offset: range.location),
      let end = textView.position(from: start, offset: range.length), let place = textView.textRange(from: start, to: end)
    {
      textView.replace(place, withText: stripped.text)
      textViewDidChange(textView)
    }
    return false
  }

  /// The desktop takes a message of 256 KB; past that the words go as a file, which the agent reads whole.
  private static let longestMessage = 240 * 1024

  private func fileOverlongText() {
    guard groupPlaceholder == nil, !isEditingMessage, textView.text.utf8.count > Self.longestMessage else { return }
    let words = textView.text ?? ""
    fill("")
    add([AttachmentIntake.textFile(words)])
  }

  func textViewDidChange(_ textView: UITextView) {
    if textView.markedTextRange == nil { fileOverlongText() }
    settleMentions()
    refresh()
    reportToken()
    onDraftChange?()
  }

  func textViewDidChangeSelection(_ textView: UITextView) {
    keepCaretOutOfMentions()
    reportToken()
  }

  /// A `/command` or `@mention` being typed, for the suggestion panel; nil when there is none.
  var onToken: ((ComposerToken?) -> Void)?
  private var lastToken: ComposerToken?
  var token: ComposerToken? { lastToken }
  /// Where the caret was, to step over a mention the way it was going.
  var lastCaret = 0

  /// Whether an `@` with a space in it still names a bot.
  var keepsMentionOpen: ((_ query: String, _ start: Int) -> Bool)?

  private func reportToken() {
    let token = ComposerToken.at(typedText, cursor: textView.selectedRange.location, keepsOpen: keepsMentionOpen)
    // A room also reads commands after the names a draft opens with, which no token tells of.
    guard token != lastToken || groupPlaceholder != nil else { return }
    lastToken = token
    onToken?(token)
  }

  /// Puts a picked command, file or bot in place of the token being typed, with a space after it.
  func complete(_ token: ComposerToken, with insert: String, mention: BotMention? = nil) {
    let ns = (textView.text ?? "") as NSString
    guard NSMaxRange(token.range) <= ns.length else { return }
    // Agents read an `@` only after a space, so one picked right after a word (unspaced prose) gets one.
    let before = ns.substring(to: token.range.location)
    let picked = NSMutableAttributedString(string: before.last.map { $0.isWhitespace } ?? true ? "" : " ", attributes: Self.draftAttributes)
    picked.append(mention.map(Self.mark) ?? NSAttributedString(string: insert, attributes: Self.draftAttributes))
    picked.append(NSAttributedString(string: " ", attributes: Self.draftAttributes))
    var replaced = token.range
    if ns.substring(from: NSMaxRange(replaced)).hasPrefix(" ") { replaced.length += 1 }
    textView.textStorage.replaceCharacters(in: replaced, with: picked)
    textView.selectedRange = NSRange(location: token.range.location + picked.length, length: 0)
    textView.typingAttributes = Self.draftAttributes
    refresh()
    reportToken()
    onDraftChange?()
  }

  private var currentText: String { textView.text.trimmingCharacters(in: .whitespacesAndNewlines) }

  func refresh() {
    // At rest a draft reads as one line (its attachments counted first), drawn by the placeholder label
    // over the field's own text, which goes clear so a tap still lands in the field.
    let summarizing = isCollapsed && (!currentText.isEmpty || !attachments.isEmpty)
    textView.textColor = summarizing ? .clear : Palette.textPrimary
    if !summarizing { colorMentions() }
    attachmentStrip.isHidden = isCollapsed || (attachments.isEmpty && (groupPlaceholder == nil || reading == 0))
    if summarizing {
      let words = currentText.replacingOccurrences(of: "\n", with: " ")
      var files = attachments.isEmpty && reading == 0 ? nil : "📎 \(attachments.count + reading)"
      if !uploadTasks.isEmpty || reading > 0 {
        files = (files ?? "") + " " + String(localized: "orcaios.composer.uploading", defaultValue: "Uploading…")
      }
      placeholder.text = [files, words.isEmpty ? nil : words].compactMap { $0 }.joined(separator: "  ")
      placeholder.textColor = Palette.textPrimary
      placeholder.isHidden = false
    } else {
      // Show the command hints when editing. A resting draft always takes precedence over this hint.
      let useShortHint = shape != .card && textView.bounds.width < Self.hintWidth
      placeholder.text =
        readOnlyPlaceholder?.title ?? groupPlaceholder ?? hint ?? shownSuggestion ?? (useShortHint ? Self.shortPlaceholder : Self.placeholderText)
      placeholder.textColor = readOnlyPlaceholder?.color ?? Palette.textMuted
      placeholder.isHidden = !textView.text.isEmpty
    }
    placeholder.numberOfLines = shape != .card || shownSuggestion == nil ? 1 : 3
    textView.accessibilityHint = shownSuggestion.map { _ in
      String(localized: "chat.composer.promptSuggestionHint", defaultValue: "Swipe right to accept suggestion")
    }
    textView.accessibilityCustomActions = shownSuggestion.map { _ in
      [UIAccessibilityCustomAction(name: String(localized: "chat.composer.acceptPromptSuggestion", defaultValue: "Accept suggestion")) {
        [weak self] _ in
        self?.acceptSuggestion()
        return true
      }]
    }
    let action: Action = !currentText.isEmpty || !attachments.isEmpty || isEditingMessage
      ? .send : working ? (isStopping ? .loading : .stop) : .dictate
    sendButton.stops = !sending && isStopping
    sendButton.set(sending ? .loading : action)
    // Held until every attachment is on the host.
    let waitingForUpload = action == .send && (reading > 0 || attachments.contains { $0.uploadedPath == nil })
    let unavailableGroupSend = action == .send && !sendAvailable
    sendButton.alpha = readOnlyPlaceholder != nil || waitingForUpload || (unavailableGroupSend && !sending) ? 0.4 : 1
    if groupPlaceholder != nil {
      sendButton.isEnabled = !sending && !unavailableGroupSend
      mic.isEnabled = !sending
    }
    // Full screen holds its height; the drag owns it.
    guard fullScreenProgress == 0 else { return }
    if shape != fittingShape {
      DispatchQueue.main.async { self.updateShape(animated: true) }
    }
    if isCollapsed {
      textView.isScrollEnabled = false
      if textHeight.constant != 32 {
        textHeight.constant = 32
        onHeightChange?()
      }
      return
    }
    // Grow up to six lines, then scroll, as the official field does.
    let width = max(textView.bounds.width, 100)
    let fitting = textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
    let line = textView.font?.lineHeight ?? 20
    let maximum = line * max(2, min(lines, floor((room - heightAroundText - 8) / line))) + 8
    // A suggestion longer than a line needs its room too.
    let ghost = shownSuggestion == nil ? 0 : placeholder.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
      + textView.textContainerInset.top * 2
    let height = min(max(32, ceil(fitting), ceil(ghost)), maximum)
    textView.isScrollEnabled = fitting > maximum
    if textHeight.constant != height {
      textHeight.constant = height
      onHeightChange?()
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    placeModel()
    if shape == .slim, textView.bounds.width > 0 { slimWidth = textView.bounds.width }
    // Preserve the tap targets and the context meter. Reclaim padding first on a zoomed phone.
    let compact = bounds.width > 0 && bounds.width < 390
    if compact != compactControls {
      compactControls = compact
      let margin = compact ? Spacing.xs : Spacing.md
      row.directionalLayoutMargins = .init(top: 0, leading: margin, bottom: 0, trailing: margin)
      row.spacing = compact ? Spacing.xxs : Spacing.sm
      var configuration = modelChip.configuration
      configuration?.imagePadding = compact ? 3 : 6
      configuration?.contentInsets = .init(
        top: 10, leading: compact ? 5 : 12, bottom: 10, trailing: compact ? 5 : 14)
      modelChip.configuration = configuration
      modelChip.invalidateIntrinsicContentSize()
    }
    refresh()
  }

  private func primaryTapped() {
    switch sendButton.action {
    case .send:
      send(alternate: false)
    case .stop:
      if let sentAt, Date().timeIntervalSince(sentAt) < 1 { return }
      UIImpactFeedbackGenerator(style: .medium).impactOccurred()
      onStop?()
    case .dictate:
      startDictation()
    case .loading:
      break
    }
  }

  private func send(alternate: Bool) {
    let text = draftText
    guard sendAvailable, !sending, !currentText.isEmpty || !attachments.isEmpty else { return }
    if !failedGroupUploads.isEmpty { return }
    if let waiting = attachments.first(where: { uploadTasks[$0.id] != nil }) ?? (reading > 0 ? attachments.first : nil) {
      UINotificationFeedbackGenerator().notificationOccurred(.warning)
      onError?(String(format: String(localized: "bots.failures.attachmentUploading", defaultValue: "%1$@ is still uploading."), waiting.name))
      return
    }
    if reading > 0 { return }
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    // Words still on their way would land in the emptied field.
    if isDictating { Dictation.shared.cancel() }
    let outgoing = attachments
    if groupPlaceholder == nil {
      fill("")
      attachments = []
      refresh()
    }
    sentAt = Date()
    onSend?(text, outgoing, alternate)
    isPulled = false
    if fullScreenProgress > 0 { settleFullScreen(false) }
  }

  /// Puts a saved draft back, without raising the keyboard.
  func restore(text: String, attachments saved: [OutgoingAttachment]) {
    if groupPlaceholder != nil {
      let kept = Set(saved.map(\.id))
      for id in Set(uploadTasks.keys).union(failedGroupUploads).subtracting(kept) { cancelUpload(id) }
    }
    fill(text)
    attachments = saved
    saved.forEach(startUpload)
    refresh()
  }

  /// Starts an `@` or `/` in the field, which opens its suggestions.
  func start(_ sign: String) {
    focus()
    if sign == "/" {
      // A command is the message's first word.
      textView.selectedRange = NSRange(location: 0, length: 0)
      if draftText.first.map({ !$0.isWhitespace }) ?? false {
        textView.insertText("/ ")
        textView.selectedRange = NSRange(location: 1, length: 0)
      } else {
        textView.insertText(sign)
      }
    } else {
      let before = ((textView.text ?? "") as NSString).substring(to: textView.selectedRange.location)
      textView.insertText((before.last.map { $0.isWhitespace } ?? true ? "" : " ") + sign)
    }
    textViewDidChange(textView)
  }

  private var shownSuggestion: String? {
    guard let suggestion, hint == nil, draftText.isEmpty, attachments.isEmpty, !isDictating,
      !suggestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return nil }
    return suggestion
  }

  @objc private func acceptSuggestion() {
    guard let shownSuggestion else { return }
    Haptics.select()
    setText(shownSuggestion)
  }

  /// Raises the keyboard in the field, as after choosing to quote something.
  func focus() {
    textView.becomeFirstResponder()
  }

  /// Gives a message back to the field, after anything already written there.
  func restore(_ message: String) {
    let typed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
    setText(typed.isEmpty ? message : typed + "\n\n" + message)
  }

  /// Puts text in the field (a rewound message, ready to edit), with the keyboard up.
  func setText(_ value: String) {
    fill(value)
    fileOverlongText()
    refresh()
    onDraftChange?()
    textView.becomeFirstResponder()
  }

  /// Opens or closes a queued message in the field. `takesAttachments`: whether its images can change too.
  func setEditingMessage(_ editing: Bool, takesAttachments: Bool = true) {
    isEditingMessage = editing
    self.takesAttachments = takesAttachments
    attach.isEnabled = takesAttachments
    sendButton.savesEdit = editing
    refresh()
  }

  // MARK: Dictation

  /// Puts the strip over the controls; the row keeps its place, so a finger holding the mic isn't let go.
  func showDictation() {
    guard dictationStrip == nil else { return }
    let strip = ChatDictationStrip()
    strip.translatesAutoresizingMaskIntoConstraints = false
    surface.contentView.addSubview(strip)
    NSLayoutConstraint.activate([
      strip.leadingAnchor.constraint(equalTo: row.leadingAnchor),
      strip.trailingAnchor.constraint(equalTo: row.trailingAnchor),
      strip.topAnchor.constraint(equalTo: row.topAnchor),
      strip.bottomAnchor.constraint(equalTo: row.bottomAnchor),
    ])
    dictationStrip = strip
    row.alpha = 0
    row.accessibilityElementsHidden = true
    updateShape(animated: true)
  }

  func dictationChanged() {
    guard let strip = dictationStrip else { return }
    let dictation = Dictation.shared
    let ended = dictation.phase == .idle
    if ended {
      strip.update()
      strip.removeFromSuperview()
      dictationStrip = nil
      row.alpha = 1
      row.accessibilityElementsHidden = false
    } else {
      strip.update()
    }
    let words = ended ? "" : dictation.words
    dictationWords.text = words
    dictationWords.isHidden = words.isEmpty
    let height = words.isEmpty
      ? 0 : ceil(dictationWords.sizeThatFits(CGSize(width: max(textView.bounds.width, 100), height: .greatestFiniteMagnitude)).height) + Spacing.sm
    if rowTop.constant != Spacing.sm + height {
      rowTop.constant = Spacing.sm + height
      onHeightChange?()
    }
    if ended { updateShape(animated: true) }
    refresh()
  }

  // MARK: Attachments

  /// Uploads an attachment to the host, reporting progress; set by the chat.
  var upload: ((OutgoingAttachment, @escaping @Sendable (Double) -> Void) async throws -> String)?
  /// Attachments on their way to the host; the message can't go until they're there.
  private var uploadTasks: [UUID: Task<Void, Never>] = [:]
  private var lastGroupUpload: Task<Void, Never>?
  private var failedGroupUploads: Set<UUID> = []
  private var uploadProgress: [UUID: Double] = [:]
  private var progressRings: [UUID: UploadRing] = [:]
  /// Picks still being read off the device (a video from Photos takes a moment), each a spinning chip.
  private var reading = 0 { didSet { drawAttachments() } }

  func add(_ new: [OutgoingAttachment]) {
    guard !new.isEmpty, takesAttachments else { return }
    if groupPlaceholder != nil {
      guard !sending else { return }
      if let groupAttachmentNotice {
        onError?(groupAttachmentNotice)
        return
      }
      do { try BotGroupPost.validateImageLimits(attachments + new) }
      catch {
        onError?(ChatViewController.uploadWords(error))
        return
      }
      onAttachmentEdit?()
    }
    var new = new
    let images = attachments.count { $0.kind == .image }
    let room = max(0, AttachmentLimits.maxImagesPerMessage - images)
    if new.count(where: { $0.kind == .image }) > room {
      // A picture cut into pieces goes whole or not at all, so the pick is refused as one.
      new.removeAll { $0.kind == .image }
      onError?(
        String(
          format: String(
            localized: "chat.useImageUpload.imageCountLimit",
            defaultValue: "Up to %1$@ images per message. Remove other images or split the screenshot."),
          "\(AttachmentLimits.maxImagesPerMessage)"))
      guard !new.isEmpty else { return }
    }
    attachments += new
    new.forEach(startUpload)
    refresh()
  }

  /// Shows a spinning chip while `load` reads the picked items, then adds them.
  func adding(expectedCount: Int? = nil, _ load: @escaping () async -> [OutgoingAttachment]) {
    reading += 1
    refresh()
    Task {
      let loaded = await load()
      reading -= 1
      add(loaded)
      if let expectedCount, loaded.count < expectedCount { onError?(Self.unreadableAttachment) }
      refresh()
    }
  }

  /// The same, saying what couldn't be read.
  func attach(_ load: @escaping () async -> AttachmentIntake.Loaded) {
    reading += 1
    refresh()
    Task {
      let loaded = await load()
      reading -= 1
      add(loaded.attachments)
      if let failure = loaded.failure { onError?(failure.words) }
      refresh()
    }
  }

  static let unreadableAttachment = String(localized: "bots.groups.attachmentUnreadable", defaultValue: "Couldn’t open the attachment. Check the file and its size, then try again.")

  private func startUpload(_ attachment: OutgoingAttachment) {
    guard attachment.uploadedPath == nil, uploadTasks[attachment.id] == nil, let upload else { return }
    let id = attachment.id
    let isGroup = groupPlaceholder != nil
    // The attachment store limits simultaneous staged uploads, including those from other rooms.
    let previous = isGroup ? lastGroupUpload : nil
    uploadProgress[id] = 0
    failedGroupUploads.remove(id)
    let task = Task { [weak self] in
      await previous?.value
      guard !Task.isCancelled, self != nil else { return }
      do {
        let path = try await upload(attachment) { [weak self] progress in
          Task { @MainActor in
            guard let self, self.uploadProgress[id] != nil else { return }
            self.uploadProgress[id] = progress
            self.progressRings[id]?.show(progress)
          }
        }
        guard let self, !Task.isCancelled else { return }
        if let index = attachments.firstIndex(where: { $0.id == id }) { attachments[index].uploadedPath = path }
      } catch {
        guard let self, !Task.isCancelled else { return }
        if isGroup { failedGroupUploads.insert(id) }
        else { attachments.removeAll { $0.id == id } }
        onError?(ChatViewController.uploadWords(error, name: attachment.name))
      }
      guard let self, !Task.isCancelled else { return }
      uploadTasks.removeValue(forKey: id)
      uploadProgress.removeValue(forKey: id)
      drawAttachments()
      refresh()
    }
    uploadTasks[id] = task
    if isGroup { lastGroupUpload = task }
    drawAttachments()
    refresh()
  }

  private func cancelUpload(_ id: UUID) {
    uploadTasks.removeValue(forKey: id)?.cancel()
    failedGroupUploads.remove(id)
    uploadProgress.removeValue(forKey: id)
  }

  private func retryUpload(_ attachment: OutgoingAttachment) {
    guard !sending else { return }
    if let groupAttachmentNotice {
      onError?(groupAttachmentNotice)
      return
    }
    onAttachmentEdit?()
    startUpload(attachment)
  }

  private func take(_ providers: [NSItemProvider]) {
    attach { await AttachmentIntake.load(providers) }
  }

  /// One row of the attach card.
  struct AttachChoice {
    let title: String
    let image: UIImage?
    /// Opens in place (the photo panel grows out of the +).
    let run: () -> Void
  }


  /// Camera, Photos, Files, as ChatGPT lists them; Paste when the clipboard holds something to attach.
  private func attachChoices() -> [AttachChoice] {
    var rows: [AttachChoice] = []
    if UIImagePickerController.isSourceTypeAvailable(.camera) {
      rows.append(
        AttachChoice(
          title: String(localized: "orcaios.composer.camera", defaultValue: "Take Photo"), image: UIImage(systemName: "camera")
        ) { [weak self] in self?.onTakePhoto?() })
    }
    rows.append(
      AttachChoice(
        title: String(localized: "session.nativeChatAttachActions.photos", defaultValue: "Photos"),
        image: UIImage(systemName: "photo.on.rectangle")
      ) { [weak self] in self?.onPickPhotos?() })
    rows.append(
      AttachChoice(
        title: String(localized: "session.nativeChatAttachActions.files", defaultValue: "Files"), image: UIImage(systemName: "paperclip")
      ) { [weak self] in self?.onPickFiles?() })
    let pasteboard = UIPasteboard.general
    if groupPlaceholder == nil, pasteboard.hasImages || AttachmentIntake.canAttach(pasteboard.itemProviders) {
      rows.append(
        AttachChoice(
          title: String(localized: "session.accessoryKeys.pasteFromClipboard", defaultValue: "Paste from clipboard"),
          image: UIImage(systemName: "doc.on.clipboard")
        ) { [weak self] in self?.take(UIPasteboard.general.itemProviders) })
    }
    return rows
  }

  /// Where the attach card grows from.
  var attachAnchor: UIView { attach }

  private func drawAttachments() {
    progressRings.removeAll()
    attachmentRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
    for attachment in attachments {
      let chip = chip(for: attachment)
      if uploadTasks[attachment.id] != nil {
        let label = attachment.kind == .image
          ? String(localized: "chat.composerAttachments.uploadingImage", defaultValue: "Uploading image")
          : String(format: String(localized: "chat.composerAttachments.uploadingFile", defaultValue: "Uploading %1$@"), attachment.name)
        let ring = UploadRing()
        ring.accessibilityLabel = label
        ring.show(uploadProgress[attachment.id] ?? 0, animated: false)
        Self.cover(chip, with: ring, label: label)
        progressRings[attachment.id] = ring
      }
      attachmentRow.addArrangedSubview(chip)
    }
    for _ in 0..<reading {
      let chip = UIView()
      chip.backgroundColor = Palette.bgRaised
      chip.layer.cornerRadius = Radius.control
      chip.layer.cornerCurve = .continuous
      chip.translatesAutoresizingMaskIntoConstraints = false
      NSLayoutConstraint.activate([
        chip.widthAnchor.constraint(equalToConstant: 48), chip.heightAnchor.constraint(equalToConstant: 48),
      ])
      Self.spin(over: chip, label: String(localized: "chat.composerAttachments.uploadingFile", defaultValue: "Uploading %1$@")
        .replacingOccurrences(of: "%1$@", with: "").trimmingCharacters(in: .whitespaces))
      attachmentRow.addArrangedSubview(chip)
    }
    let shown = !attachments.isEmpty || reading > 0
    attachmentStrip.isHidden = !shown || isCollapsed
    if !isCollapsed {
      textTop.isActive = !shown
      textUnderChips.isActive = shown
    }
    onHeightChange?()
  }

  /// Dims a chip under a spinner while it is read.
  private static func spin(over chip: UIView, label: String) {
    let spinner = UIActivityIndicatorView(style: .medium)
    spinner.color = .white
    spinner.startAnimating()
    cover(chip, with: spinner, label: label)
  }

  private static func cover(_ chip: UIView, with mark: UIView, label: String) {
    let shade = UIView()
    shade.backgroundColor = UIColor.black.withAlphaComponent(0.45)
    shade.isUserInteractionEnabled = false
    shade.translatesAutoresizingMaskIntoConstraints = false
    mark.translatesAutoresizingMaskIntoConstraints = false
    chip.addSubview(shade)
    shade.pin(to: chip)
    shade.addSubview(mark)
    NSLayoutConstraint.activate([
      mark.centerXAnchor.constraint(equalTo: shade.centerXAnchor),
      mark.centerYAnchor.constraint(equalTo: shade.centerYAnchor),
    ])
    chip.accessibilityLabel = label
  }

  private func openImage(_ id: UUID) {
    let images = attachments.filter { $0.kind == .image }
    let decoded = images.compactMap { attachment in UIImage(data: attachment.data).map { (attachment.id, $0) } }
    guard let index = decoded.firstIndex(where: { $0.0 == id }) else { return }
    onOpenImages?(decoded.map(\.1), index)
  }

  /// A 48 pt thumbnail, or a file's name, with an x to take it back out.
  private func chip(for attachment: OutgoingAttachment) -> UIView {
    let chip = UIView()
    chip.translatesAutoresizingMaskIntoConstraints = false
    chip.backgroundColor = Palette.bgRaised
    chip.layer.cornerRadius = Radius.control
    chip.layer.cornerCurve = .continuous
    chip.clipsToBounds = true
    if let thumbnail = AttachmentIntake.thumbnail(for: attachment, maxPixel: 160) {
      let image = UIImageView(image: thumbnail)
      image.contentMode = .scaleAspectFill
      image.translatesAutoresizingMaskIntoConstraints = false
      chip.addSubview(image)
      image.pin(to: chip)
      chip.widthAnchor.constraint(equalToConstant: 48).isActive = true
      if AttachmentIntake.isVideo(attachment) {
        let play = UIImageView(image: UIImage(systemName: "play.fill"))
        play.tintColor = .white
        play.layer.shadowOpacity = 0.5
        play.layer.shadowRadius = 2
        play.layer.shadowOffset = .zero
        play.translatesAutoresizingMaskIntoConstraints = false
        chip.addSubview(play)
        NSLayoutConstraint.activate([
          play.centerXAnchor.constraint(equalTo: chip.centerXAnchor), play.centerYAnchor.constraint(equalTo: chip.centerYAnchor),
        ])
      }
      let id = attachment.id
      let open = UIButton(primaryAction: UIAction { [weak self] _ in self?.openImage(id) })
      open.accessibilityLabel = String(localized: "chat.nativeChatProse.attachedImage", defaultValue: "Attached image")
      open.translatesAutoresizingMaskIntoConstraints = false
      chip.addSubview(open)
      open.pin(to: chip)
    } else {
      let icon = LucideView(.fileText, size: 16, strokeWidth: 2, color: Palette.textSecondary)
      let title = attachment.name == AttachmentIntake.pastedTextName
        ? String(localized: "chat.textAttachmentPreview.pastedText", defaultValue: "Pasted text") : attachment.name
      let name = TextLabel(title, size: 13, color: Palette.textPrimary, lines: 1)
      name.lineBreakMode = .byTruncatingMiddle
      let facts = TextLabel(AttachmentIntake.facts(attachment), size: 11, color: Palette.textMuted, lines: 1)
      facts.isHidden = (facts.text ?? "").isEmpty
      let words = UIStackView(arrangedSubviews: [name, facts])
      words.axis = .vertical
      let row = UIStackView(arrangedSubviews: [icon, words])
      row.spacing = 6
      row.alignment = .center
      row.translatesAutoresizingMaskIntoConstraints = false
      chip.addSubview(row)
      NSLayoutConstraint.activate([
        row.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 10),
        row.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -26),
        row.centerYAnchor.constraint(equalTo: chip.centerYAnchor),
        chip.widthAnchor.constraint(lessThanOrEqualToConstant: 200),
      ])
      if let text = AttachmentIntake.text(of: attachment) {
        let open = UIButton(primaryAction: UIAction { [weak self] _ in self?.onOpenText?(title, text) })
        open.accessibilityLabel = title
        open.translatesAutoresizingMaskIntoConstraints = false
        chip.addSubview(open)
        open.pin(to: chip)
      }
    }
    chip.heightAnchor.constraint(equalToConstant: 48).isActive = true
    var close = UIButton.Configuration.filled()
    close.image = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 8, weight: .bold))
    close.baseBackgroundColor = UIColor.black.withAlphaComponent(0.6)
    close.baseForegroundColor = .white
    close.cornerStyle = .capsule
    close.contentInsets = .init(top: 4, leading: 4, bottom: 4, trailing: 4)
    let id = attachment.id
    let remove = UIButton(configuration: close, primaryAction: UIAction { [weak self] _ in
      guard let self, !sending else { return }
      cancelUpload(id)
      attachments.removeAll { $0.id == id }
      onAttachmentEdit?()
      refresh()
    })
    remove.accessibilityLabel = String(localized: "common.remove", defaultValue: "Remove")
    remove.translatesAutoresizingMaskIntoConstraints = false
    chip.addSubview(remove)
    NSLayoutConstraint.activate([
      remove.topAnchor.constraint(equalTo: chip.topAnchor, constant: 3),
      remove.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -3),
    ])
    if failedGroupUploads.contains(id) {
      var warning = close
      warning.image = UIImage(systemName: "arrow.clockwise", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16))
      warning.baseBackgroundColor = Palette.statusRed
      let retry = UIButton(configuration: warning, primaryAction: UIAction { [weak self] _ in self?.retryUpload(attachment) })
      retry.accessibilityLabel = String(localized: "bots.groups.retryAttachment", defaultValue: "Retry attachment upload")
      retry.translatesAutoresizingMaskIntoConstraints = false
      chip.addSubview(retry)
      NSLayoutConstraint.activate([
        retry.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 3),
        retry.bottomAnchor.constraint(equalTo: chip.bottomAnchor, constant: -3),
      ])
    }
    return chip
  }

  // MARK: Suggestion

  /// Not from the screen's edge, where the same swipe goes back.
  override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
    if recognizer === linePull {
      let way = linePull.velocity(in: self)
      return shape == .slim && textView.isFirstResponder && way.y < 0 && -way.y > abs(way.x) * 1.5
    }
    guard recognizer is UISwipeGestureRecognizer else { return super.gestureRecognizerShouldBegin(recognizer) }
    return shownSuggestion != nil && recognizer.location(in: nil).x > 20
  }

  // MARK: Drop

  func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
    AttachmentIntake.canAttach(session.items.map(\.itemProvider))
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
    UIDropProposal(operation: .copy)
  }

  func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
    take(session.items.map(\.itemProvider))
  }
}

/// The send button: a 30 pt circle in a 44 pt target, morphing between send, stop, loading and dictate.
final class SendButton: UIControl {
  private(set) var action: ChatComposerView.Action = .dictate
  /// Sending saves a queued message instead.
  var savesEdit = false { didSet { if savesEdit != oldValue { apply(action, animated: false) } } }
  /// What it waits for is a stop, not a send.
  var stops = false
  private let circle = UIView()
  private let glyph = UIImageView()
  private let arc = CAShapeLayer()

  override init(frame: CGRect) {
    super.init(frame: frame)
    translatesAutoresizingMaskIntoConstraints = false
    circle.translatesAutoresizingMaskIntoConstraints = false
    circle.isUserInteractionEnabled = false
    circle.layer.cornerRadius = 15
    glyph.translatesAutoresizingMaskIntoConstraints = false
    glyph.contentMode = .center
    arc.fillColor = nil
    arc.lineWidth = 2.25
    arc.lineCap = .round
    arc.strokeColor = UIColor.white.cgColor
    addSubview(circle)
    circle.addSubview(glyph)
    circle.layer.addSublayer(arc)
    NSLayoutConstraint.activate([
      widthAnchor.constraint(equalToConstant: 44),
      heightAnchor.constraint(equalToConstant: 44),
      circle.widthAnchor.constraint(equalToConstant: 30),
      circle.heightAnchor.constraint(equalToConstant: 30),
      circle.centerXAnchor.constraint(equalTo: centerXAnchor),
      circle.centerYAnchor.constraint(equalTo: centerYAnchor),
      glyph.centerXAnchor.constraint(equalTo: circle.centerXAnchor),
      glyph.centerYAnchor.constraint(equalTo: circle.centerYAnchor),
    ])
    let path = UIBezierPath(arcCenter: CGPoint(x: 15, y: 15), radius: 7.5, startAngle: 0, endAngle: .pi * 1.5, clockwise: true)
    arc.path = path.cgPath
    arc.frame = CGRect(x: 0, y: 0, width: 30, height: 30)
    apply(.dictate, animated: false)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func set(_ next: ChatComposerView.Action) {
    guard next != action else { return }
    apply(next, animated: window != nil)
  }

  private func apply(_ next: ChatComposerView.Action, animated: Bool) {
    action = next
    let changes = {
      switch next {
      case .send:
        self.circle.backgroundColor = Palette.surfaceBright
        self.glyph.image = (self.savesEdit ? Lucide.check : .arrowUp).image(size: 16, strokeWidth: 2.6)
          .withTintColor(Palette.bgBase, renderingMode: .alwaysOriginal)
      case .stop:
        self.circle.backgroundColor = Palette.surfaceBright
        self.glyph.image = UIImage(systemName: "stop.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold))?
          .withTintColor(Palette.bgBase, renderingMode: .alwaysOriginal)
      case .loading:
        self.circle.backgroundColor = .systemGray
        self.glyph.image = nil
      case .dictate:
        self.circle.backgroundColor = Palette.translucentFill
        self.glyph.image = Lucide.arrowUp.image(size: 16, strokeWidth: 2.4).withTintColor(Palette.textMuted, renderingMode: .alwaysOriginal)
      }
      self.arc.isHidden = next != .loading
    }
    accessibilityLabel =
      switch next {
      case .send where savesEdit: String(localized: "chat.composer.saveEditedMessage", defaultValue: "Save edited message")
      case .send: String(localized: "chat.composer.sendMessage", defaultValue: "Send message")
      case .stop: String(localized: "chat.stopButton.stopAgent", defaultValue: "Stop the agent")
      case .loading where stops: String(localized: "chat.stopButton.stoppingState", defaultValue: "Stopping…")
      case .loading: String(localized: "session.terminalMoreKeys.sending", defaultValue: "Sending…")
      case .dictate: String(localized: "chat.composer.sendMessage", defaultValue: "Send message")
      }
    isEnabled = next == .send || next == .stop
    if next == .loading {
      let spin = CABasicAnimation(keyPath: "transform.rotation.z")
      spin.toValue = CGFloat.pi * 2
      spin.duration = 0.8
      spin.repeatCount = .infinity
      arc.add(spin, forKey: "spin")
    } else {
      arc.removeAllAnimations()
    }
    guard animated else {
      changes()
      return
    }
    // A cross-dissolve with a keyframe pop: down to 0.72 over the first 45%, back to identity after.
    UIView.transition(with: circle, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction], animations: changes)
    if !UIAccessibility.isReduceMotionEnabled {
      UIView.animateKeyframes(withDuration: 0.2, delay: 0, options: [.allowUserInteraction]) {
        UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: 0.45) {
          self.circle.transform = CGAffineTransform(scaleX: 0.72, y: 0.72)
        }
        UIView.addKeyframe(withRelativeStartTime: 0.45, relativeDuration: 0.55) { self.circle.transform = .identity }
      }
    }
  }

}

/// The composer's text view: Paste takes images and files as attachments, and very long text as a file,
/// leaving ordinary text to the editor.
final class ComposerTextView: UITextView {
  var onPasteAttachments: (([NSItemProvider]) -> Void)?
  /// Return on a hardware keyboard sends; Shift-Return is a new line.
  var onHardwareReturn: (() -> Void)?

  override var keyCommands: [UIKeyCommand]? {
    // While an input method composes, Return is its own.
    guard markedTextRange == nil else { return nil }
    let send = UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(hardwareReturn))
    send.wantsPriorityOverSystemBehavior = true
    let newline = UIKeyCommand(input: "\r", modifierFlags: .shift, action: #selector(hardwareNewline))
    newline.wantsPriorityOverSystemBehavior = true
    return [send, newline]
  }

  @objc private func hardwareReturn() {
    onHardwareReturn?()
  }

  @objc private func hardwareNewline() { insertText("\n") }

  override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
    if action == #selector(paste(_:)) {
      let pasteboard = UIPasteboard.general
      return pasteboard.hasStrings || pasteboard.hasURLs
        || (onPasteAttachments != nil && (pasteboard.hasImages || AttachmentIntake.canAttach(pasteboard.itemProviders)))
    }
    return super.canPerformAction(action, withSender: sender)
  }

  override func paste(_ sender: Any?) {
    let pasteboard = UIPasteboard.general
    let providers = pasteboard.itemProviders
    if let onPasteAttachments, AttachmentIntake.canAttach(providers) {
      onPasteAttachments(providers)
      return
    }
    if let onPasteText, let text = pasteboard.string, AttachmentIntake.shouldPromotePastedText(text) {
      onPasteText(text)
      return
    }
    super.paste(sender)
  }

  /// Text long enough to flood the composer, which goes as a file instead.
  var onPasteText: ((String) -> Void)?
}

extension ChatComposerView: UIContextMenuInteractionDelegate {
  func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint)
    -> UIContextMenuConfiguration?
  {
    guard working, !isEditingMessage, sendButton.action == .send else { return nil }
    return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
      guard let self else { return nil }
      // What a tap does comes first, checked.
      return UIMenu(options: .singleSelection, children: [false, true].map { self.sendChoice(alternate: $0) })
    })
  }

  private func sendChoice(alternate: Bool) -> UIAction {
    let queues = queuesSend?(alternate) ?? alternate
    return UIAction(
      title: queues
        ? String(localized: "chat.composer.sendQueue", defaultValue: "Queue") : String(localized: "chat.composer.sendSteer", defaultValue: "Steer"),
      subtitle: queues
        ? String(localized: "chat.composer.sendQueueHint", defaultValue: "Runs after the current turn")
        : String(localized: "chat.composer.sendSteerHint", defaultValue: "Goes into what the agent is doing now"),
      image: (queues ? Lucide.listEnd : .cornerDownRight).image(size: 18), state: alternate ? .off : .on
    ) { [weak self] _ in self?.send(alternate: alternate) }
  }
}

/// A button that knows its menu is open. Changed meanwhile, it would send the menu back to its first level.
final class MenuHoldingButton: UIButton {
  private(set) var isMenuOpen = false
  /// Runs once, as the menu goes.
  var whenClosed: (() -> Void)?

  override func contextMenuInteraction(
    _ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
    animator: (any UIContextMenuInteractionAnimating)?
  ) {
    super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
    isMenuOpen = true
  }

  override func contextMenuInteraction(
    _ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
    animator: (any UIContextMenuInteractionAnimating)?
  ) {
    super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
    isMenuOpen = false
    let run = whenClosed
    whenClosed = nil
    run?()
  }
}

/// How far an attachment's upload has come: a ring filling round its percentage.
private final class UploadRing: UIView {
  private let track = CAShapeLayer()
  private let filled = CAShapeLayer()
  private let percent = UILabel()

  init() {
    super.init(frame: .zero)
    isUserInteractionEnabled = false
    isAccessibilityElement = true
    accessibilityTraits = .updatesFrequently
    for layer in [track, filled] {
      layer.fillColor = nil
      layer.lineWidth = 2.5
      layer.lineCap = .round
      layer.strokeColor = UIColor.white.cgColor
      self.layer.addSublayer(layer)
    }
    track.strokeColor = UIColor.white.withAlphaComponent(0.3).cgColor
    percent.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
    percent.textColor = .white
    percent.textAlignment = .center
    percent.translatesAutoresizingMaskIntoConstraints = false
    addSubview(percent)
    percent.pin(to: self)
    NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 32), heightAnchor.constraint(equalToConstant: 32)])
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layoutSubviews() {
    super.layoutSubviews()
    let circle = UIBezierPath(
      arcCenter: CGPoint(x: bounds.midX, y: bounds.midY), radius: bounds.width / 2 - 1.25, startAngle: -.pi / 2, endAngle: .pi * 1.5,
      clockwise: true
    ).cgPath
    track.path = circle
    filled.path = circle
  }

  func show(_ progress: Double, animated: Bool = true) {
    let part = min(1, max(0, progress))
    CATransaction.begin()
    CATransaction.setDisableActions(!animated)
    filled.strokeEnd = part
    CATransaction.commit()
    percent.text = "\(Int(part * 100))"
    accessibilityValue = part.formatted(.percent.precision(.fractionLength(0)))
  }
}
