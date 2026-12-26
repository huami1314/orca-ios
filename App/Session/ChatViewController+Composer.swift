import OrcaCore
import UIKit

/// The cards over the composer, and what is kept while a queued message is open in it.
@MainActor
final class ChatComposerParts {
  let error = ChatErrorBar()
  let prompt = ChatPromptCard()
  let queue = ChatQueueView()
  let editing = ChatEditingBar()
  let answering = ChatLineBar(closes: true, closeLabel: String(localized: "chat.question.stopAnswering", defaultValue: "Stop answering"))
  /// The bot's question the field answers.
  var question: AnsweredQuestion?
  let plan = ChatPlanCard()
  let context = ChatPill()
  /// The folded queue and the context left share a line.
  private(set) lazy var pills = ChatPillRow([queue.pill, context])
  let outage = ChatLineBar()
  let hidden = ChatLineBar(closes: true)
  let modes = ChatModeBar()
  let slack = ChatSlackMirrorBar()
  /// The next message is the chat's goal.
  var isSettingGoal = false
  var isCompacting = false
  /// The list was opened for skills alone, from the + menu.
  var picksSkill = false
  /// What was taken out of the text put in this draft.
  var removed: HiddenCharacters?
  /// The draft put aside for the message being edited.
  var stash: ComposerStore.Draft?
  var saving: Task<Void, Never>?
  /// The request opened from its row, ahead of the oldest.
  var preferredPrompt: String?
}

/// Sending, queueing and answering: everything between the composer and the chat.
extension ChatViewController {
  func setUpComposer() {
    let parts = composerParts
    for card in [parts.error, parts.prompt, parts.queue, parts.editing, parts.answering] as [ChatTrayCard] { trays.addArrangedSubview(card) }
    setUpBars()
    parts.error.onChange = { [weak self] in self?.traysChanged() }
    parts.prompt.onChange = { [weak self] in self?.traysChanged() }
    parts.queue.onFold = { [weak self] in
      guard let self else { return }
      composerParts.pills.update()
      traysChanged()
      // On a small screen the keyboard has the room the messages need.
      if composerParts.queue.isCramped { view.endEditing(true) }
    }
    parts.prompt.onOpenURL = { [weak self] url in self.map { $0.links.open(url, from: $0, anchor: $0.composerParts.prompt) } }
    parts.prompt.onOpenWorker = { [weak self] prompt in
      if let worker = prompt.worker { self?.openWorker(worker, name: prompt.agentName) }
    }
    parts.prompt.onRespond = { [weak self] prompt, response in await self?.respond(prompt, response) }
    parts.prompt.onAttach = { [weak self] anchor in await self?.pickAnswerFiles(from: anchor) ?? [] }
    parts.queue.onRow = { [weak self] id, action in self?.act(on: id, action) }
    parts.queue.onQueue = { [weak self] action in self?.act(onQueue: action) }
    parts.editing.onCancel = { [weak self] in self?.endEditingMessage() }
    parts.editing.isHidden = true
    parts.answering.isHidden = true
    parts.answering.onClose = { [weak self] in self?.stopAnswering() }

    model.isBotChat = isBotChat
    model.followUpOverride = SendWhileWorking.current.queues
    // What was written here before, and not sent, comes back.
    let draft = ChatDraftStore.load(model.sessionId)
    composer.skills = draft.skills
    composer.restore(text: draft.text, attachments: draft.attachments)
    NotificationCenter.default.addObserver(self, selector: #selector(saveDraft), name: UIApplication.willResignActiveNotification, object: nil)
    composer.onDraftChange = { [weak self] in
      self?.saveDraftSoon()
      if self?.composerParts.removed != nil { self?.updateBars() }
    }
    composer.queuesSend = { [weak self] alternate in
      guard let self else { return alternate }
      self.model.followUpOverride = SendWhileWorking.current.queues
      return self.model.queues(alternate: alternate)
    }
    composer.dictationPlace = { [weak self] in
      guard let self else { return (nil, nil) }
      return (self.hostSession, self.worktreeId.flatMap { $0 == "global-floating-terminal" || $0.hasPrefix("shared:") ? nil : $0 })
    }
    composer.dictationHome = { [weak self] in
      guard let self, let place = self.place?() else { return nil }
      return .init(key: self.model.sessionId, title: place.title, link: place.link)
    }
    composer.onDictationSetup = { [weak self] host in self?.present(VoiceSettingsViewController.sheet(for: host), animated: true) }
    composer.onLateDictation = { [sessionId = model.sessionId] words in ChatDraftStore.add(words, to: sessionId) }
    composer.onSend = { [weak self] typed, attachments, alternate in self?.send(typed, attachments, alternate: alternate) }
  }

  /// The computer this chat runs on.
  var hostSession: HostSession? {
    AppModel.shared.session(over: model.api.connection)
  }

  // MARK: Draft

  @objc func saveDraft() {
    composerParts.saving?.cancel()
    composerParts.saving = nil
    // A queued message open in the field is the host's; the draft is what it displaced.
    let draft = composerParts.stash ?? .init(text: composer.draftText, attachments: composer.attachments, skills: composer.skills)
    ChatDraftStore.save(model.sessionId, text: draft.text, attachments: draft.attachments, skills: draft.skills)
  }

  /// Shortly after the last change, so being killed loses at most a moment's typing.
  private func saveDraftSoon() {
    composerParts.saving?.cancel()
    composerParts.saving = Task { [weak self] in
      guard (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
      self?.saveDraft()
    }
  }

  // MARK: Send

  private func send(_ typed: String, _ attachments: [OutgoingAttachment], alternate: Bool) {
    if model.queueEdit != nil {
      saveEditedMessage(typed, attachments)
      return
    }
    if let question = ChatCommand.sideQuestion(typed), onSideQuestion != nil {
      askAside(question, typed: typed, attachments: attachments)
      return
    }
    if !model.isTerminalChat, runCommand(typed, attachments) {
      saveDraft()
      return
    }
    let skills = composer.skills
    composer.skills = []
    if composerParts.question != nil, !ChatCommand.isCommand(typed, in: model.commands) {
      sendAnswer(typed, attachments, skills: skills)
      return
    }
    // A quote goes first, as a Markdown block quote the agent reads as quoted.
    let text = ChatQuote.wrap(quoteBar.quoted, around: typed)
    setQuote(nil)
    saveDraft()
    TerminalInputHistory.shared.record(BotMention.plain(typed), source: .chat)
    model.followUpOverride = SendWhileWorking.current.queues
    // One that waits its turn goes to the queue over the composer: the conversation stays where it is.
    if !model.waitsOverComposer(alternate: alternate) {
      followsBottom = true
      expectPin()
    }
    let opensTerminal = model.isTerminalChat && TerminalAgentCommand.opensInTerminal(text, agent: model.agent)
    // At once, so the emptied field and the message's new place are one change on screen.
    Task.immediate {
      if let refusal = await model.submit(text: text, attachments: attachments, skills: skills, alternate: alternate) { say(refusal) }
      if opensTerminal, model.terminalFailure == nil { onShowTerminal?() }
    }
  }

  /// Why something didn't happen: beside the composer while it shows, else over the screen.
  func say(_ message: String) {
    guard !message.isEmpty else { return }
    if !readOnly, view.window != nil, presentedViewController == nil, !composer.isHidden {
      composerParts.error.show(message)
    } else {
      Toast.shared.show(message, kind: .error)
    }
  }

  func say(_ refusal: ChatWriteRefusal) { say(words(for: refusal)) }

  func words(for refusal: ChatWriteRefusal, hasRetry: Bool = false) -> String {
    Self.words(for: refusal, agent: model.agent, hasRetry: hasRetry)
  }

  /// The host's `message` is for logs; its code and details say what a person reads.
  static func words(for refusal: ChatWriteRefusal, agent: String?, hasRetry: Bool = false) -> String {
    if refusal.code == ChatWriteRefusal.unknownOutcome, refusal.write == .stop {
      return String(localized: "session.useNativeChatStop.stopUnconfirmed", defaultValue: "Stop unconfirmed — check chat before retrying")
    }
    if let block = QueueBatchBlock(rawValue: refusal.message) { return words(for: block) }
    if refusal.code == ChatWriteRefusal.said { return HostText.localized(refusal.message) }
    return HostText.words(refusal.sentences(agent: agent, hasRetry: hasRetry, name: agentName))
  }

  static func uploadWords(_ error: any Error, name: String = "") -> String { words(for: ChatSessionModel.problem(error, name: name)) }

  static func words(for problem: PendingSend.UploadProblem) -> String {
    switch problem {
    case .tooMany:
      String(
        format: String(
          localized: "chat.useImageUpload.imageCountLimit",
          defaultValue: "Up to %1$@ images per message. Remove other images or split the screenshot."),
        AttachmentLimits.maxImagesPerMessage.formatted())
    case .failed(name: ""): String(localized: "chat.useImageUpload.attachFailed", defaultValue: "Attach failed")
    case .tooLarge: String(localized: "orcaios.chat.attachmentTooLarge", defaultValue: "An attachment is too large to send.")
    case .unsupported:
      String(localized: "orcaios.chat.attachmentsNeedUpdate", defaultValue: "Update Orca on the computer to attach files from a phone.")
    case .disconnected: String(localized: "chat.useImageUpload.disconnected", defaultValue: "Attach failed (disconnected)")
    case .failed(let name):
      String(format: String(localized: "chat.fileAttachment.uploadFailed", defaultValue: "Couldn't upload %1$@"), name)
    }
  }

  static func words(for block: QueueBatchBlock) -> String {
    switch block {
    case .changed:
      String(localized: "queueBatch.changed", defaultValue: "The queue changed. Check the latest messages and try again.")
    case .stopping: String(localized: "queueBatch.stopping", defaultValue: "Wait for the agent to stop before sending the queue.")
    case .working: String(localized: "queueBatch.working", defaultValue: "Wait for the agent to finish before sending the queue.")
    case .unavailable:
      String(localized: "queueBatch.unavailable", defaultValue: "Wait for the conversation to be ready before sending the queue.")
    case .prompt: String(localized: "queueBatch.prompt", defaultValue: "Answer the pending request before sending the queue.")
    case .editing: String(localized: "queueBatch.editing", defaultValue: "Finish editing the queued message before sending the queue.")
    case .held: String(localized: "queueBatch.held", defaultValue: "A queued message is held and must be sent on its own.")
    case .command: String(localized: "queueBatch.command", defaultValue: "Queued slash commands must be sent on their own.")
    case .separate: String(localized: "queueBatch.separate", defaultValue: "A queued message must be delivered separately.")
    case .settings: String(localized: "queueBatch.settings", defaultValue: "Queued messages use different settings.")
    case .limits: String(localized: "queueBatch.limits", defaultValue: "The queued messages exceed the limits for one message.")
    case .incomplete: String(localized: "queueBatch.incomplete", defaultValue: "The full queue must be loaded to send all messages.")
    }
  }

  // MARK: What the cards show

  func traysChanged() {
    view.setNeedsLayout()
    guard view.window != nil else { return }
    UIView.animate(withDuration: 0.22, delay: 0, options: .curveEaseOut) { self.view.layoutIfNeeded() }
  }

  /// Follows the model: called from `updateProperties`, which reads everything here.
  func updateTrays() {
    guard !readOnly else { return }
    let parts = composerParts
    // The request keeps to about two fifths of what the keyboard and the bars leave.
    parts.prompt.maxBodyHeight = max(120, (view.keyboardLayoutGuide.layoutFrame.minY - view.safeAreaInsets.top) * 0.42)
    let prompt = currentPrompt()
    parts.prompt.show(prompt)
    let queued = parts.queue.rowCount
    parts.queue.show(queueContent(isFolded: prompt != nil))
    if parts.queue.rowCount != queued { queueChanged(from: queued) }
    updateBars()
    updateAnswering()
    if let back = model.handedBack {
      model.clearHandedBack()
      giveBack(back.text, back.attachments, skills: back.skills)
      if !model.isTerminalChat { say(String(localized: "chat.sendError.deliveryUnconfirmedRestored", defaultValue: "Not confirmed. Restored to the box.")) }
    }
    if let failure = model.terminalFailure {
      model.terminalFailure = nil
      say(Self.words(for: failure, sending: .message))
    }
    if model.queueEdit?.isLost == true { editWasLost(composer.draftText, composer.attachments, alreadySent: false) }
  }

  /// A message joined or left the queue: it rises out of the composer, and the conversation glides to its new end.
  private func queueChanged(from count: Int) {
    guard view.window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
    let queue = composerParts.queue
    let folded = queue.isHidden
    tailGlidesUntil = .now + .milliseconds(200)
    view.setNeedsLayout()
    guard queue.rowCount > count, let entering = folded ? (count == 0 ? queue.pill : nil) : count == 0 ? queue : queue.lastRow else { return }
    entering.alpha = 0
    entering.transform = CGAffineTransform(translationX: 0, y: count == 0 ? 28 : 14)
    UIView.animate(springDuration: 0.34, bounce: 0, options: .allowUserInteraction) {
      entering.alpha = 1
      entering.transform = .identity
    }
  }

  /// Puts words back in the field after whatever is there.
  private func giveBack(_ text: String, _ attachments: [OutgoingAttachment], skills: [PickedSkill] = []) {
    let typed = composer.draftText.trimmingCharacters(in: .whitespacesAndNewlines)
    composer.skills += skills
    composer.restore(
      text: [typed, text].filter { !$0.isEmpty }.joined(separator: "\n\n"), attachments: composer.attachments + attachments)
    saveDraft()
  }

  private func queueContent(isFolded: Bool) -> ChatQueueView.Content {
    let cards = model.composerCards.filter { $0.id != model.queueEdit?.messageId }
    var content = ChatQueueView.Content()
    let reorders = model.canReorderQueue && model.queueEdit == nil
    content.rows = cards.enumerated().map { index, card in
      ChatQueueView.Row(
        id: card.id, text: BotMention.plain(card.message.text), images: card.message.images.count, caption: caption(card),
        needsAttention: card.message.needsAttention, send: card.waitsForAgent ? nil : sendTitle(card), sendHint: sendHint(card),
        edits: card.message.isEditable && model.queueEdit == nil, movesUp: reorders && index > 0, movesDown: reorders && index < cards.count - 1)
    }
    content.rows += model.joiningQueue.map { send in
      ChatQueueView.Row(
        id: send.id, text: BotMention.plain(send.text), images: send.attachments.count(where: { $0.kind == .image }), deletes: false,
        // On its way to the computer, which lists it before it can be sent on or changed: the row says it is waiting.
        isSending: true)
    }
    let blocked = model.offline.first?.hold != nil
    content.rows += model.offline.enumerated().map { index, send in
      ChatQueueView.Row(
        id: send.id, text: send.text, images: send.attachments.count, caption: caption(send, isBehind: blocked && index > 0),
        needsAttention: send.hold != nil,
        send: send.hold != nil && index == 0 ? String(localized: "chat.ask.send", defaultValue: "Send") : nil,
        edits: model.queueEdit == nil, isSending: send.isSending)
    }
    content.isPaused = model.transcript.queuePause != nil && cards.contains(where: \.isQueuePaused)
    content.resumes = model.transcript.canResumeQueue
    content.deletesAll = cards.count > 1
    content.isFolded = isFolded
    switch model.queueBatch {
    case .success?: content.sendsAll = .ready
    case .failure(let refusal)?: content.sendsAll = .blocked(Self.words(for: refusal.block))
    case nil: break
    }
    return content
  }

  private func sendTitle(_ card: QueuedCard) -> String {
    if model.isWorking, card.steers { return String(localized: "chat.composer.sendSteer", defaultValue: "Steer") }
    if model.isWorking, !card.message.needsAttention {
      return String(localized: "session.queuedMessageCardRow.interrupt", defaultValue: "Interrupt & send")
    }
    return String(localized: "session.queuedMessageCardRow.sendNow", defaultValue: "Send now")
  }

  private func sendHint(_ card: QueuedCard) -> String? {
    if card.message.needsAttention {
      return String(localized: "session.queuedMessageCardRow.sendAgainHint", defaultValue: "Send this message again")
    }
    guard model.isWorking else { return nil }
    return card.steers
      ? String(localized: "session.queuedMessageCardRow.steerHint", defaultValue: "Submit without interrupting the model")
      : String(
        localized: "session.queuedMessageCardRow.interruptHint", defaultValue: "Stop the agent's current turn and send this message now")
  }

  private func caption(_ card: QueuedCard) -> String? {
    var words: String?
    switch card.caption {
    case .queued: words = nil
    // The header says it for the whole queue.
    case .paused: words = card.isQueuePaused ? nil : String(localized: "chat.queuedMessages.pausedState", defaultValue: "Paused")
    case .stopped: words = String(localized: "chat.queuedMessages.stoppedBeforeSent", defaultValue: "Stopped before it was sent")
    case .failed: words = String(localized: "chat.offlineQueue.failed", defaultValue: "Couldn't send — tap Send to retry")
    case .failedUntilIdle:
      words = String(
        localized: "chat.queuedMessages.sendFailedWaitForAgent", defaultValue: "Couldn't send — tap Send to retry once the agent finishes")
    case .automationFailed(let later):
      words = later
        ? String(localized: "chat.queuedMessages.couldNotSendRetryAfterTurn", defaultValue: "Couldn't send · retry after this turn")
        : String(localized: "chat.queuedMessages.couldNotSend", defaultValue: "Couldn't send")
    case .returned(let reason): words = reason
    case .switches(let agent, let waits):
      words = String(
        format: String(localized: "session.queuedMessageCardRow.switchesTo", defaultValue: "Switches to %1$@"), Self.agentName(agent))
      if waits {
        words! += " · " + String(localized: "session.writeNotice.backgroundTasksRunning", defaultValue: "Background tasks are still running.")
      }
    }
    let who = card.message.isAutomationRun
      ? String(localized: "session.queuedMessageCardRow.automation", defaultValue: "Automation") : nil
    let all = [who, words].compactMap { $0 }
    return all.isEmpty ? nil : all.joined(separator: " · ")
  }

  private func caption(_ send: OfflineSend, isBehind: Bool) -> String? {
    if send.isSending { return nil }
    switch send.hold {
    case .failed: return String(localized: "chat.offlineQueue.failed", defaultValue: "Couldn't send — tap Send to retry")
    case .closed: return String(localized: "chat.offlineQueue.closed", defaultValue: "Not sent before Orca closed")
    case nil where isBehind:
      return String(localized: "chat.offlineQueue.behind", defaultValue: "Waiting — a message ahead needs attention")
    case nil:
      guard let host = model.host?.name, !host.isEmpty else {
        return String(localized: "chat.offlineQueue.waiting", defaultValue: "Sends when the desktop is back")
      }
      return String(format: String(localized: "chat.offlineQueue.waitingFor", defaultValue: "Sends when %1$@ is back"), host)
    }
  }

  // MARK: Acting on the queue

  private func act(on id: String, _ action: ChatQueueView.RowAction) {
    if let waiting = model.offline.first(where: { $0.id == id }) {
      switch action {
      case .send: model.retryOffline(id)
      case .delete: model.takeOffline(id)
      case .edit:
        guard model.takeOffline(id) != nil else { return }
        giveBack(waiting.text, waiting.attachments, skills: waiting.skills)
        composer.focus()
      case .moveUp, .moveDown, .move: break
      }
      return
    }
    let cards = model.composerCards
    guard let index = cards.firstIndex(where: { $0.id == id }) else { return }
    Task {
      switch action {
      case .send:
        followsBottom = true
        if let refusal = await model.sendQueued(id) { say(refusal) }
      case .delete:
        switch await model.deleteQueued(id) {
        case .removed: break
        case .alreadySent: say(String(localized: "chat.queuedMessages.alreadySent", defaultValue: "This message was already sent."))
        case .refused(let refusal): say(refusal)
        }
      case .edit: await edit(cards[index].message)
      case .moveUp: await move(id, before: cards[index - 1].id)
      case .moveDown: await move(id, before: index + 2 < cards.count ? cards[index + 2].id : nil)
      case .move(let next): await move(id, before: next)
      }
    }
  }

  private func move(_ id: String, before next: String?) async {
    Haptics.select()
    switch await model.moveQueued(id, before: next) {
    case .success(true): break
    case .success(false):
      composerParts.queue.redraw()
      say(String(localized: "chat.queuedMessages.queueChangedMove", defaultValue: "This queue changed. Try moving the message again."))
    case .failure(let refusal):
      composerParts.queue.redraw()
      say(refusal)
    }
  }

  private func act(onQueue action: ChatQueueView.QueueAction) {
    Task {
      let refusal =
        switch action {
        case .resume: await model.resumeQueue()
        case .sendAll: await model.sendWholeQueue()
        case .deleteAll: await model.deleteAllQueued()
        }
      if let refusal { say(refusal) }
    }
  }

  // MARK: Editing a queued message

  private func edit(_ message: QueuedMessage) async {
    stopAnswering()
    guard model.isReachable else {
      say(String(localized: "chat.queuedMessages.reconnectToEdit", defaultValue: "Reconnect to edit."))
      return
    }
    // Read before the message leaves the queue, so its images are never lost with it.
    var images: [OutgoingAttachment] = []
    for path in message.imagePaths {
      let data = await model.attachmentData(path)
      images.append(OutgoingAttachment(kind: .image, name: (path as NSString).lastPathComponent, data: data ?? Data(), uploadedPath: path))
    }
    let draft = ComposerStore.Draft(text: composer.draftText, attachments: composer.attachments, skills: composer.skills)
    switch await model.beginQueueEdit(message) {
    case .editing(let edit):
      composerParts.stash = draft
      composer.skills = []
      composer.restore(text: message.text, attachments: edit.canChangeImages ? images : [])
      composer.setEditingMessage(true, takesAttachments: edit.canChangeImages)
      composerParts.editing.isHidden = false
      traysChanged()
      composer.focus()
    case .takenOut:
      giveBack(message.text, images)
      composer.focus()
    case .alreadySent:
      say(String(localized: "chat.queuedMessages.alreadySent", defaultValue: "This message was already sent."))
    case .notEditable: say(String(localized: "chat.queuedMessages.cannotEdit", defaultValue: "This message can't be edited."))
    case .refused(let refusal):
      say(
        refusal.code == "changed"
          ? String(localized: "chat.queuedMessages.cannotEdit", defaultValue: "This message can't be edited.") : words(for: refusal))
    }
  }

  private func saveEditedMessage(_ typed: String, _ attachments: [OutgoingAttachment]) {
    func reopen() {
      composer.restore(text: typed, attachments: attachments)
      composer.focus()
    }
    if attachments.isEmpty, ChatCommand.isCommand(typed, in: model.commands) {
      reopen()
      say(String(localized: "session.queuedMessageComposer.commandsNotAllowed", defaultValue: "Commands can't be saved in a queued message."))
      return
    }
    Task {
      let save = await model.saveQueueEdit(
        text: typed, filePaths: attachments.filter { $0.kind == .file }.compactMap(\.uploadedPath),
        imagePaths: attachments.filter { $0.kind == .image }.compactMap(\.uploadedPath))
      switch save {
      case .saved: endEditingMessage()
      case .alreadySent: editWasLost(typed, attachments, alreadySent: true)
      case .lost: editWasLost(typed, attachments, alreadySent: false)
      case .refused(let refusal):
        reopen()
        say(refusal)
      }
    }
  }

  /// Puts the draft back that the edited message displaced.
  func endEditingMessage() {
    model.endQueueEdit()
    composerParts.editing.isHidden = true
    composer.setEditingMessage(false)
    let draft = composerParts.stash ?? .init()
    composerParts.stash = nil
    composer.skills = draft.skills
    composer.restore(text: draft.text, attachments: draft.attachments)
    saveDraft()
    traysChanged()
  }

  /// The message went out or changed while it was open: the words typed stay in the composer.
  private func editWasLost(_ typed: String, _ attachments: [OutgoingAttachment], alreadySent: Bool) {
    endEditingMessage()
    giveBack(typed, attachments)
    say(
      alreadySent
        ? String(localized: "chat.queuedMessages.alreadySentInComposer", defaultValue: "Already sent — your text is still in the composer.")
        : String(localized: "chat.queuedMessages.editInChatBox", defaultValue: "Your edit is in the chat box."))
  }
}
