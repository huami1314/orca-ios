import OrcaCore
import QuickLook
import UIKit

/// A workspace file (files/MobileFilePreviewScreen.tsx): Markdown, pages and drawings as they render, code
/// highlighted, images zoomable, PDFs, Office files and audio/video copied to the phone and shown by Quick Look.
/// Whole text can be edited and saved while disk still holds what was read. Also a session's Markdown tab,
/// which reads and saves the desktop editor's own text.
final class FilePreviewViewController: UIViewController, QLPreviewControllerDataSource, UITextViewDelegate, CreaseReader, DetailPage {
  enum Kind {
    case text, image, media

    /// mobile-artifact-kind.ts and mobile-file-media.ts: images by extension, documents and audio/video as media.
    init(path: String) {
      switch (path as NSString).pathExtension.lowercased() {
      case "png", "jpg", "jpeg", "jfif", "gif", "webp", "bmp", "ico", "avif", "heic": self = .image
      case "pdf", "doc", "docx", "ppt", "pptx", "xls", "xlsx", "mp3", "wav", "m4a", "aac", "ogg", "oga", "flac", "opus", "mp4",
        "m4v", "mov", "webm", "zip":
        self = .media
      default: self = .text
      }
    }
  }

  private enum Rendering {
    case markdown, page, drawing

    init?(path: String) {
      if FileMarkdownView.isMarkdown(path) {
        self = .markdown
      } else {
        switch (path as NSString).pathExtension.lowercased() {
        case "html", "htm": self = .page
        case "svg": self = .drawing
        default: return nil
        }
      }
    }
  }

  private enum Mode { case rendered, source, editing }

  private struct LoadedText {
    var text: String
    var truncated = false
    var byteLength: Int?
    /// Read past what one save can carry, so it shows but doesn't edit.
    var readOnly = false
  }

  private let session: HostSession
  private let worktreeId: String
  private let path: String
  private let kind: Kind
  private let rendering: Rendering?
  /// Set for a file outside the workspace that the host granted (a `~/…` or absolute path from a chat).
  private let artifact: ResolvedPath.Grant?
  /// Set for a session's Markdown tab.
  private let tabId: String?
  private let target: (line: Int, column: Int)?
  private var startsEditing: Bool
  private var mode: Mode
  private var loaded: LoadedText?
  private let edit: DocumentEdit?
  /// What the session's tab says about itself: changed on the desktop, or not editable.
  private var tabStatus: (text: String, canEdit: Bool)?
  private var targetNote: String?
  private var mediaURL: URL?
  private var loadTask: Task<Void, Never>?
  private var isLoading = false
  private var loadError: Error?
  private var content: UIView?
  private var imageView: UIImageView?
  private weak var editor: UITextView?
  private weak var formatBar: MarkdownFormatBar?
  private var isUnavailable = false
  private var itemsKey: [String] = []
  private let bar = DocumentBar()
  private let dock = PassthroughStackView()
  private let floating = PassthroughStackView()

  private static let maxEditedBytes = 512 * 1024

  var shelf = CreaseShelf()
  /// Loading, offline or what went wrong, in the middle of what the page has of the screen.
  private var notice: UIContentUnavailableConfiguration? {
    didSet { placeNotice() }
  }

  init(
    session: HostSession, worktreeId: String, path: String, artifact: ResolvedPath.Grant? = nil, tabId: String? = nil,
    line: Int? = nil, column: Int? = nil, startsEditing: Bool = false
  ) {
    self.session = session
    self.worktreeId = worktreeId
    self.path = artifact?.absolutePath ?? path
    self.artifact = artifact
    self.tabId = tabId
    self.startsEditing = startsEditing
    target = line.map { ($0, column ?? 1) }
    rendering = Rendering(path: self.path)
    let kind = Kind(path: self.path)
    let copiesArtifacts = session.status?.supports(HostCapability.artifactChunks) == true
    self.kind = tabId != nil || artifact != nil && kind == .media && !copiesArtifacts ? .text : kind
    mode = rendering != nil && line == nil ? .rendered : .source
    let source: DocumentEdit.Source =
      if let tabId {
        .tab(worktreeId: worktreeId, tabId: tabId)
      } else if let artifact {
        .artifact(worktreeId: worktreeId, artifact)
      } else {
        .file(worktreeId: worktreeId, path: path)
      }
    let canSave =
      switch source {
      case .tab: true
      case .artifact(_, let grant): !grant.readOnly
      case .file: session.status?.supports(HostCapability.writeIfUnchanged) == true
      }
    edit =
      canSave && self.kind == .text
      ? DocumentEdit(source: source, api: session.api, hostId: session.host.id.uuidString, drafts: Self.drafts) : nil
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private static let drafts = DocumentDraftStore(
    folder: URL.applicationSupportDirectory.appendingPathComponent("DocumentDrafts", isDirectory: true))

  deinit {
    loadTask?.cancel()
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = FilePaths.name(path)
    let folder = FilePaths.parent(path)
    navigationItem.subtitle = folder.isEmpty ? nil : folder
    navigationItem.largeTitleDisplayMode = .never
    view.backgroundColor = Palette.bgBase
    shelf.install(in: self)
    floating.spacing = Spacing.sm
    floating.addArrangedSubview(UIView())
    dock.axis = .vertical
    dock.spacing = Spacing.sm
    dock.addArrangedSubview(floating)
    dock.addArrangedSubview(bar)
    dock.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(dock)
    NSLayoutConstraint.activate([
      dock.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: Spacing.md),
      dock.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -Spacing.md),
      dock.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -Spacing.sm),
    ])
    let dockEnd = dock.bottomAnchor.constraint(equalTo: shelf.end.topAnchor, constant: -Spacing.sm)
    dockEnd.priority = .defaultHigh
    dockEnd.isActive = true
    bar.show(nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(keepDraft), name: UIApplication.didEnterBackgroundNotification, object: nil)
    load()
  }

  @objc private func keepDraft() { edit?.keepDraftNow() }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    itemsKey = []
    setNeedsUpdateProperties()
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    keepDraft()
    setPopGesture(true)
  }

  override func updateProperties() {
    super.updateProperties()
    let connected = session.connectionState == .connected
    if loaded == nil, mediaURL == nil, imageView == nil, !isUnavailable, !isLoading {
      if connected, loadError is ConnectionError { load() } else if !connected { showOffline() }
    }
    updateItems()
    updateBar()
  }

  /// Inside a session's tab, where the bar over it is the session's.
  private var isEmbedded: Bool { !(parent is UINavigationController) }

  private var canEdit: Bool {
    guard edit != nil, let loaded else { return false }
    return !loaded.truncated && !loaded.readOnly && !loaded.text.contains("\u{FFFD}") && tabStatus?.canEdit != false
  }

  // MARK: Commands

  private func updateItems() {
    // Typing changes the text on every key; the buttons only when one of these does.
    let key = [
      "\(mode)", "\(isEmbedded)", "\(loaded != nil)", "\(canEdit)", "\(edit?.isDirty == true)", "\(edit?.isSaving == true)",
      "\(edit?.conflict != nil)",
    ]
    guard key != itemsKey else { return }
    itemsKey = key
    let more = UIBarButtonItem(
      image: Lucide.ellipsis.image(size: 20),
      menu: UIMenu(children: [
        UIDeferredMenuElement.uncached { [weak self] completion in completion(self?.menu() ?? []) }
      ]))
    more.accessibilityLabel = String(localized: "files.filePreviewScreen.fileActions", defaultValue: "More file actions")
    let commands = documentCommands()
    if isEmbedded {
      showFloating(commands)
      return
    }
    floating.isHidden = true
    navigationItem.rightBarButtonItems =
      [more]
      + commands.map { command in
        let item = UIBarButtonItem(image: command.icon.image(size: 20), primaryAction: UIAction { _ in command.run() })
        item.accessibilityLabel = command.label
        item.isEnabled = command.isEnabled
        if command.isProminent { item.style = .prominent }
        return item
      }
    let dirty = edit?.isDirty == true
    navigationItem.backAction = dirty ? UIAction { [weak self] _ in self?.confirmLeaving() } : nil
    if viewIfLoaded?.window != nil { setPopGesture(!dirty) }
  }

  /// A swipe back would drop the typed text without asking.
  private func setPopGesture(_ enabled: Bool) {
    guard !isEmbedded else { return }
    navigationController?.interactivePopGestureRecognizer?.isEnabled = enabled
    navigationController?.interactiveContentPopGestureRecognizer?.isEnabled = enabled
  }

  private struct Command {
    var icon: Lucide
    var label: String
    var isEnabled = true
    var isProminent = false
    var run: () -> Void
  }

  /// Edit or save, and the switch between a document and its source.
  private func documentCommands() -> [Command] {
    guard loaded != nil else { return [] }
    var commands: [Command] = []
    if canEdit, let edit {
      if mode == .editing {
        commands.append(
          Command(
            icon: .save,
            label: artifact == nil
              ? String(localized: "files.filePreviewScreen.saveFile", defaultValue: "Save file")
              : String(localized: "files.filePreviewScreen.saveArtifact", defaultValue: "Save terminal artifact"),
            isEnabled: edit.isDirty && !edit.isSaving && edit.conflict == nil, isProminent: true
          ) { [weak self] in self?.save() })
      } else {
        commands.append(
          Command(icon: .pencil, label: String(localized: "files.filePreviewScreen.editFile", defaultValue: "Edit file")) {
            [weak self] in self?.setMode(.editing)
          })
      }
    }
    if rendering != nil {
      let rendered = mode == .rendered
      commands.append(
        Command(
          icon: rendered ? .code : .eye,
          label: rendered
            ? String(localized: "files.fileMarkdownPreview.sourceMode", defaultValue: "Source")
            : String(localized: "files.fileMarkdownPreview.previewMode", defaultValue: "Preview")
        ) { [weak self] in self?.setMode(rendered ? .source : .rendered) })
    }
    return commands
  }

  private func showFloating(_ commands: [Command]) {
    floating.arrangedSubviews.dropFirst().forEach { $0.removeFromSuperview() }
    // The bar under it saves and discards.
    let shown = commands.filter { !$0.isProminent }
    floating.isHidden = shown.isEmpty
    for command in shown.reversed() {
      let button = UIButton(configuration: .glass(), primaryAction: UIAction { _ in command.run() })
      button.configuration?.image = command.icon.image(size: 20)
      button.configuration?.cornerStyle = .capsule
      button.accessibilityLabel = command.label
      button.widthAnchor.constraint(equalToConstant: 48).isActive = true
      button.heightAnchor.constraint(equalToConstant: 48).isActive = true
      floating.addArrangedSubview(button)
    }
  }

  private func menu() -> [UIMenuElement] {
    var children: [UIMenuElement] = []
    if let loaded {
      children.append(
        UIAction(
          title: loaded.truncated
            ? String(localized: "session.markdownReader.copyLoaded", defaultValue: "Copy loaded")
            : String(localized: "common.copy", defaultValue: "Copy"), image: Lucide.copy.image(size: 18)
        ) { [weak self] _ in
          UIPasteboard.general.string = self?.shownText
          Toast.shared.show(String(localized: "common.copied", defaultValue: "Copied"))
        })
    }
    children.append(
      UIAction(
        title: String(localized: "files.fileExplorerRowActions.copyRelativePath", defaultValue: "Copy path"),
        image: Lucide.link.image(size: 18)
      ) { [path] _ in
        UIPasteboard.general.string = path
        Toast.shared.show(String(localized: "common.copied", defaultValue: "Copied"))
      })
    if canShare {
      children.append(
        UIAction(
          title: String(localized: "files.fileExplorerRowActions.share", defaultValue: "Share"), image: Lucide.share.image(size: 18)
        ) { [weak self] _ in self?.share() })
    }
    if artifact == nil {
      let dirty = edit?.isDirty == true
      children.append(
        UIAction(
          title: String(localized: "files.filePreviewActions.openInSession", defaultValue: "Open in session"),
          subtitle: dirty ? String(localized: "files.filePreviewActions.saveFirst", defaultValue: "Save your changes first") : nil,
          image: Lucide.externalLink.image(size: 18), attributes: dirty ? .disabled : []
        ) { [weak self] _ in self?.openInSession() })
    }
    return children
  }

  private var copiesArtifact: Bool { session.status?.supports(HostCapability.artifactChunks) == true }

  private var canShare: Bool { artifact == nil || copiesArtifact || loaded != nil || imageView?.image != nil }

  private func share() {
    let anchor = navigationItem.rightBarButtonItems?.first
    if artifact != nil, !copiesArtifact {
      // Only what the preview already holds can leave the desktop for a file outside the workspace.
      let items: [Any] = [imageView?.image as Any?, loaded?.text as Any?].compactMap { $0 }
      let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
      sheet.popoverPresentationController?.sourceItem = anchor ?? view
      present(sheet, animated: true)
      return
    }
    FileShare.share(
      session: session, worktreeId: worktreeId, path: path, artifact: artifact,
      fallbackText: loaded.flatMap { $0.truncated ? nil : $0.text }, from: self, source: anchor)
  }

  private func openInSession() {
    Task { [weak self, api = session.api, worktreeId, path] in
      do {
        try await api.openFileTab(worktreeId: worktreeId, path: path)
      } catch {
        Toast.shared.show(FileExplorerViewController.reason(error), kind: .error)
        return
      }
      guard let self, let navigation = navigationController else { return }
      // The session follows the tab the desktop just opened.
      if let open = navigation.viewControllers.last(where: { ($0 as? SessionViewController)?.worktreeId == worktreeId }) {
        navigation.popToViewController(open, animated: true)
      } else {
        navigation.pushViewController(SessionViewController(session: session, worktreeId: worktreeId), animated: true)
      }
    }
  }

  // MARK: Editing

  private var shownText: String { edit.map { canEdit ? $0.draft : loaded?.text ?? "" } ?? loaded?.text ?? "" }

  private func setMode(_ next: Mode) {
    if next != .editing { view.endEditing(true) }
    mode = next
    showText()
    if next == .editing { editor?.becomeFirstResponder() }
    setNeedsUpdateProperties()
  }

  func textViewDidChange(_ textView: UITextView) { edit?.draft = textView.text }

  func textViewDidChangeSelection(_ textView: UITextView) { formatBar?.refresh() }

  private func askAddress(_ format: MarkdownFormat, then: @escaping (String) -> Void) {
    let title =
      format == .link
      ? String(localized: "components.richMarkdownEditor.linkUrl", defaultValue: "Link URL")
      : String(localized: "components.richMarkdownEditor.imageUrl", defaultValue: "Image URL")
    let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
    alert.addTextField { field in
      field.placeholder = "https://"
      field.keyboardType = .URL
      field.autocapitalizationType = .none
      field.autocorrectionType = .no
    }
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", defaultValue: "Cancel"), style: .cancel))
    alert.addAction(
      UIAlertAction(title: String(localized: "components.richMarkdownEditor.insert", defaultValue: "Insert"), style: .default) { [weak alert] _ in
        let address = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !address.isEmpty { then(address) }
      })
    present(alert, animated: true)
  }

  private func save(overwrite: Bool = false) {
    guard let edit else { return }
    Task { [weak self] in
      let saved = await edit.save(overwrite: overwrite)
      guard let self else { return }
      guard saved else {
        // A tab refused for its version: read it again, which shows what stands against the draft.
        if tabId != nil { load() }
        return
      }
      loaded?.text = edit.savedText
      Haptics.select()
      if isEmbedded { Toast.shared.show(String(localized: "bots.tools.valueSaved", defaultValue: "Saved")) }
      // Typing went on during the save, so the editor stays.
      if !edit.isDirty { setMode(rendering == nil ? .source : .rendered) }
    }
  }

  /// The note's name while a session's tab holds text that reached nothing but this phone.
  var unsavedName: String? { isEmbedded && edit?.isDirty == true ? FilePaths.name(path) : nil }

  func saveBeforeLeaving() async -> Bool { await edit?.save() ?? true }

  func dropUnsaved() { edit?.discard() }

  func readAgain() { load() }

  private func confirmLeaving() {
    let saving = edit?.isSaving == true
    let alert = UIAlertController(
      title: String(localized: "files.filePreviewScreen.discardTitle", defaultValue: "Discard changes?"),
      message: saving
        ? String(
          localized: "files.filePreviewScreen.discardMessageSaving",
          defaultValue: "The save in progress may not finish. Unsaved edits will be lost.")
        : String(localized: "files.filePreviewScreen.discardMessage", defaultValue: "Unsaved edits will be lost."),
      preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: String(localized: "files.filePreviewScreen.stay", defaultValue: "Stay"), style: .cancel))
    alert.addAction(
      UIAlertAction(title: String(localized: "files.filePreviewScreen.discard", defaultValue: "Discard"), style: .destructive) {
        [weak self] _ in
        self?.edit?.discard()
        self?.closePage()
      })
    present(alert, animated: true)
  }

  private func confirmReload() {
    let sheet = UIAlertController(
      title: String(localized: "files.filePreviewScreen.reloadConfirmTitle", defaultValue: "Discard your changes and load the latest?"),
      message: nil, preferredStyle: .actionSheet)
    sheet.addAction(
      UIAlertAction(title: String(localized: "files.filePreviewScreen.discard", defaultValue: "Discard"), style: .destructive) {
        [weak self] _ in
        self?.edit?.discard()
        self?.setMode(self?.rendering == nil ? .source : .rendered)
        self?.load()
      })
    sheet.addAction(UIAlertAction(title: String(localized: "common.cancel", defaultValue: "Cancel"), style: .cancel))
    sheet.popoverPresentationController?.sourceItem = bar
    present(sheet, animated: true)
  }

  private func updateBar() {
    bar.show(barContent())
    view.setNeedsLayout()
  }

  private func barContent() -> DocumentBar.Content? {
    guard let loaded else { return nil }
    let discard = String(localized: "files.filePreviewScreen.discard", defaultValue: "Discard")
    if let edit, let conflict = edit.conflict {
      return DocumentBar.Content(
        text: String(
          format: conflict == .changed
            ? String(localized: "files.filePreviewScreen.changedOnComputer", defaultValue: "Changed on %1$@")
            : String(localized: "files.filePreviewScreen.deletedOnComputer", defaultValue: "Deleted on %1$@"), session.name),
        color: Palette.statusAmber,
        quiet: .init(title: String(localized: "files.filePreviewScreen.reload", defaultValue: "Reload")) { [weak self] in
          self?.confirmReload()
        },
        primary: .init(
          title: String(localized: "files.filePreviewScreen.overwrite", defaultValue: "Overwrite"), isBusy: edit.isSaving
        ) { [weak self] in self?.save(overwrite: true) })
    }
    if let edit, let offer = edit.offer {
      let time = offer.savedAt.formatted(
        date: Calendar.current.isDateInToday(offer.savedAt) ? .omitted : .abbreviated, time: .shortened)
      return DocumentBar.Content(
        text: String(
          format: offer.fits
            ? String(localized: "files.unsavedEditsOffer.unsavedFrom", defaultValue: "Unsaved edits from %1$@")
            : String(
              localized: "files.unsavedEditsOffer.changedSince", defaultValue: "Changed on desktop since your edits from %1$@"), time),
        color: offer.fits ? Palette.textSecondary : Palette.statusAmber,
        quiet: .init(title: discard) { edit.discardOffer() },
        primary: offer.fits && canEdit
          ? .init(title: String(localized: "files.unsavedEditsOffer.restore", defaultValue: "Restore")) { [weak self] in
            edit.restoreOffer()
            self?.setMode(.editing)
          }
          : .init(title: String(localized: "files.unsavedEditsOffer.copyMyEdits", defaultValue: "Copy my edits")) {
            UIPasteboard.general.string = offer.text
            Toast.shared.show(String(localized: "common.copied", defaultValue: "Copied"))
          })
    }
    let failure = edit?.failure.map(Self.text)
    if let edit, isEmbedded, edit.isDirty {
      return DocumentBar.Content(
        text: failure, color: Palette.statusRed,
        quiet: edit.isSaving
          ? nil
          : .init(title: discard) { [weak self] in
            edit.discard()
            self?.setMode(self?.rendering == nil ? .source : .rendered)
          },
        primary: .init(title: String(localized: "common.save", defaultValue: "Save"), isBusy: edit.isSaving) { [weak self] in
          self?.save()
        })
    }
    if let failure { return DocumentBar.Content(text: failure, color: Palette.statusRed) }
    if loaded.truncated {
      let size =
        loaded.byteLength.map(FileShare.byteText)
        ?? String(localized: "files.filePreviewResponse.unknownSize", defaultValue: "unknown size")
      let note = String(
        format: String(
          localized: "files.filePreviewSourceText.truncatedNote", defaultValue: "Preview truncated. File size: %1$@."), size)
      return DocumentBar.Content(text: [note, targetNote].compactMap { $0 }.joined(separator: " "))
    }
    if let targetNote { return DocumentBar.Content(text: targetNote) }
    if let tabStatus, mode != .editing {
      return DocumentBar.Content(
        text: tabStatus.text,
        primary: .init(title: String(localized: "common.refresh", defaultValue: "Refresh"), isBusy: isLoading) { [weak self] in
          self?.load()
        })
    }
    return nil
  }

  private static func text(_ failure: DocumentEdit.Failure) -> String {
    switch failure {
    case .notUTF8:
      String(localized: "files.filePreviewScreen.notUtf8", defaultValue: "This file isn't UTF-8 text, so it can't be saved here")
    case .cannotOverwrite:
      String(
        localized: "files.filePreviewScreen.cannotOverwrite", defaultValue: "The file on disk can't be edited here anymore")
    case .changedReload:
      String(
        localized: "files.filePreviewResponse.fileChanged",
        defaultValue: "File changed on desktop. Reload preview before saving")
    case .host(let message):
      message.isEmpty ? String(localized: "files.filePreviewScreen.saveFailed", defaultValue: "Unable to save file") : message
    }
  }

  // MARK: Loading

  private func load() {
    loadTask?.cancel()
    isLoading = true
    loadError = nil
    // A second read replaces what is shown only once it has arrived.
    if loaded == nil {
      showLoading(
        kind == .media
          ? String(localized: "files.fileMediaPreview.loading", defaultValue: "Loading media...")
          : String(localized: "files.filePreviewScreen.loading", defaultValue: "Loading preview..."))
    }
    loadTask = Task { [weak self] in
      do {
        try await self?.read()
      } catch {
        guard !Task.isCancelled, let self else { return }
        isLoading = false
        if loaded == nil {
          showFailure(error)
        } else {
          Toast.shared.show(FileExplorerViewController.reason(error), kind: .error)
        }
      }
      guard !Task.isCancelled, let self else { return }
      isLoading = false
      setNeedsUpdateProperties()
    }
  }

  private func read() async throws {
    let api = session.api
    if let tabId {
      if let document = try await api.readMarkdownTab(worktreeId: worktreeId, tabId: tabId) {
        try Task.checkCancellation()
        let readOnly = String(localized: "session.markdownReader.readOnly", defaultValue: "Read only")
        let changed = String(localized: "session.markdownReader.changedOnDesktop", defaultValue: "Changed on desktop")
        tabStatus = document.isEditable ? (document.isDirty ? (changed, true) : nil) : (readOnly, false)
        accept(
          LoadedText(text: document.content, truncated: document.truncated, byteLength: document.byteLength),
          version: document.version)
        return
      }
      // No desktop window holds the tab: the file on disk, to read only.
      tabStatus = (String(localized: "session.markdownReader.readOnly", defaultValue: "Read only"), false)
    }
    switch kind {
    case .media: try await readMedia()
    case .image, .text:
      do {
        let preview = try await api.readFilePreview(
          worktreeId: worktreeId, path: path, asImage: kind == .image, artifact: artifact)
        try Task.checkCancellation()
        switch preview {
        case .text(let text, let truncated, let byteLength):
          var next = LoadedText(text: text, truncated: truncated, byteLength: byteLength)
          if truncated, rendering == .page || rendering == .drawing, let whole = try? await readWhole() {
            next = LoadedText(text: whole, byteLength: byteLength, readOnly: true)
          }
          accept(next)
        case .image(let data, _):
          guard let image = UIImage(data: data) else { return showBinary() }
          showImage(image)
        case .binary: showBinary()
        }
      } catch let error as RPCError where kind == .image && error.saysTooLarge && (artifact == nil || copiesArtifact) {
        // One reply can't carry it; the copy Quick Look shows can.
        try await readMedia(maxBytes: 25 * 1024 * 1024)
      }
    }
  }

  /// A page cut short renders broken, so it is read in pieces instead.
  private func readWhole() async throws -> String? {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("page-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: file) }
    try await session.api.downloadFile(
      worktreeId: worktreeId, path: path, to: file, maxBytes: 10 * 1024 * 1024, artifact: artifact)
    return try String(data: Data(contentsOf: file), encoding: .utf8)
  }

  private func readMedia(maxBytes: Int = 256 * 1024 * 1024) async throws {
    let report: @MainActor @Sendable (String) -> Void = { [weak self] in
      if self?.mediaURL == nil { self?.showLoading($0) }
    }
    // The copy Share hands on too.
    let file = try await FileDownloads.shared.file(
      session.api, host: session.host.id, worktreeId: worktreeId, path: path, artifact: artifact, maxBytes: maxBytes
    ) { read, total in
      let text = String(
        format: String(localized: "files.fileMediaPreview.downloading", defaultValue: "Downloading %1$@ of %2$@"),
        FileShare.byteText(read), FileShare.byteText(total))
      Task { @MainActor in report(text) }
    }
    try Task.checkCancellation()
    mediaURL = file
    showQuickLook()
  }

  private func accept(_ next: LoadedText, version: String = "") {
    var next = next
    if next.text.utf8.count > Self.maxEditedBytes { next.readOnly = true }
    loaded = next
    if !next.readOnly, !next.truncated { edit?.accept(next.text, version: version) }
    if startsEditing, canEdit {
      startsEditing = false
      setMode(.editing)
    } else if mode != .editing || editor == nil {
      showText()
    }
  }

  // MARK: Content

  private func replaceContent(with view: UIView?) {
    content?.removeFromSuperview()
    children.filter { !($0 is ShelfNavigationController) }.forEach {
      $0.willMove(toParent: nil)
      $0.view.removeFromSuperview()
      $0.removeFromParent()
    }
    content = view
    guard let view else { return }
    view.translatesAutoresizingMaskIntoConstraints = false
    self.view.insertSubview(view, belowSubview: dock)
    NSLayoutConstraint.activate([
      view.topAnchor.constraint(equalTo: self.view.topAnchor),
      view.leadingAnchor.constraint(equalTo: self.view.leadingAnchor),
      view.trailingAnchor.constraint(equalTo: self.view.trailingAnchor),
    ])
    // The editor ends at the keyboard; everything else runs under the bars.
    if mode == .editing, loaded != nil {
      view.bottomAnchor.constraint(lessThanOrEqualTo: self.view.keyboardLayoutGuide.topAnchor).isActive = true
    }
    let end = view.bottomAnchor.constraint(equalTo: shelf.end.topAnchor)
    end.priority = .defaultHigh
    end.isActive = true
  }

  private func placeNotice() {
    var placed = notice
    if shelf.isUp, let band = view.crease { placed?.directionalLayoutMargins.bottom += view.bounds.height - band.minY }
    contentUnavailableConfiguration = placed
  }

  override func viewWillLayoutSubviews() {
    super.viewWillLayoutSubviews()
    if shelf.follow(self) { placeNotice() }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    // A text view wraps at its own width, under a bar at the side.
    if let textView = content as? UITextView {
      let left = view.safeAreaInsets.left + Spacing.md
      let right = view.safeAreaInsets.right + Spacing.md
      if textView.textContainerInset.left != left { textView.textContainerInset.left = left }
      if textView.textContainerInset.right != right { textView.textContainerInset.right = right }
    }
    guard let scroll = (content as? UIScrollView) ?? (content as? FileWebView)?.scrollView, scroll !== imageView?.superview else { return }
    let covered = bar.isHidden && floating.isHidden ? 0 : dock.bounds.height + Spacing.md
    if abs(scroll.contentInset.bottom - covered) > 0.5 {
      scroll.contentInset.bottom = covered
      scroll.verticalScrollIndicatorInsets.bottom = covered
    }
  }

  private func showLoading(_ text: String) {
    replaceContent(with: nil)
    var config = UIContentUnavailableConfiguration.loading()
    config.text = text
    notice = config
  }

  private func showOffline() {
    replaceContent(with: nil)
    notice = FileState.offline(session)
  }

  private func showText() {
    guard let loaded else { return }
    notice = nil
    let text = shownText
    guard mode != .editing else {
      showEditor(text)
      return
    }
    guard !text.isEmpty else {
      replaceContent(with: nil)
      var config = UIContentUnavailableConfiguration.empty()
      config.image = Lucide.fileText.image(size: 32)
      config.text = String(localized: "files.filePreviewBody.emptyFile", defaultValue: "Empty file")
      notice = config
      return
    }
    if mode == .rendered, !loaded.truncated || rendering == .markdown {
      switch rendering {
      case .page:
        let web = FileWebView()
        web.showPage(text)
        replaceContent(with: web)
        return
      case .drawing:
        let web = FileWebView()
        web.showDrawing(text)
        replaceContent(with: web)
        return
      case .markdown:
        let rendered = markdownView()
        rendered.showMarkdown(text)
        replaceContent(with: rendered)
        return
      case nil: break
      }
    }
    let lines = text.utf8.reduce(into: 0) { count, unit in if unit == 10 { count += 1 } }
    // A line to go to needs a view that can find it.
    if target == nil, lines < FileMarkdownView.highlightLineLimit {
      let code = markdownView()
      code.showCode(text, language: FileMarkdownView.language(for: path) ?? "text")
      replaceContent(with: code)
      return
    }
    let textView = sourceView(text.replacingOccurrences(of: "\t", with: "    "))
    textView.isEditable = false
    textView.accessibilityLabel = String(localized: "files.filePreviewSourceText.previewLabel", defaultValue: "File preview")
    replaceContent(with: textView)
    goToTarget(in: textView, original: text)
  }

  private func markdownView() -> FileMarkdownView {
    let view = FileMarkdownView()
    view.onLink = { [weak self] in self?.openLink($0) }
    view.loadPicture = { [weak self] in await self?.picture($0) }
    view.onPicture = { [weak self] in self?.present(ImageViewerController(sources: [.image($0)], index: 0), animated: true) }
    return view
  }

  private func sourceView(_ text: String) -> UITextView {
    let textView = UITextView()
    textView.backgroundColor = Palette.bgBase
    textView.textColor = Palette.textPrimary
    textView.font = Typography.mono(12)
    textView.textContainerInset = UIEdgeInsets(top: Spacing.md, left: Spacing.md, bottom: Spacing.xl, right: Spacing.md)
    textView.alwaysBounceVertical = true
    textView.dataDetectorTypes = []
    textView.text = text
    return textView
  }

  private func showEditor(_ text: String) {
    if let editor, editor === content {
      if editor.text != text { editor.text = text }
      return
    }
    let textView = sourceView(text)
    textView.autocapitalizationType = .none
    textView.autocorrectionType = .no
    textView.spellCheckingType = .no
    textView.smartQuotesType = .no
    textView.smartDashesType = .no
    textView.smartInsertDeleteType = .no
    textView.keyboardDismissMode = .interactive
    textView.isFindInteractionEnabled = true
    textView.delegate = self
    textView.accessibilityLabel = String(
      format: String(localized: "files.filePreviewEditableSource.editorLabel", defaultValue: "%1$@ editor"), title ?? "")
    if FileMarkdownView.isMarkdown(path) {
      let bar = MarkdownFormatBar(textView)
      bar.askAddress = { [weak self] in self?.askAddress($0, then: $1) }
      textView.inputAccessoryView = bar
      formatBar = bar
    }
    editor = textView
    replaceContent(with: textView)
    goToTarget(in: textView, original: text)
  }

  /// Puts the line asked for near the top, marked; past the end, the end and a note.
  private func goToTarget(in textView: UITextView, original: String) {
    targetNote = nil
    guard let target else { return }
    let shown = textView.text as NSString
    var start = 0
    var line = 1
    while line < target.line {
      let next = shown.range(of: "\n", range: NSRange(location: start, length: shown.length - start))
      guard next.location != NSNotFound else { break }
      start = NSMaxRange(next)
      line += 1
    }
    if line < target.line {
      targetNote = String(
        format: loaded?.truncated == true
          ? String(
            localized: "files.filePreviewSourceText.lineNotLoaded",
            defaultValue: "Line %1$@ isn't in the loaded part. Showing the end.")
          : String(
            localized: "files.filePreviewSourceText.linePastEnd",
            defaultValue: "Line %1$@ is past the end of the file. Showing the end."), "\(target.line)")
    }
    let row = shown.lineRange(for: NSRange(location: start, length: 0))
    if textView.isEditable {
      textView.selectedRange = NSRange(location: min(start + target.column - 1, NSMaxRange(row)), length: 0)
    } else if row.length > 0, line == target.line {
      textView.textStorage.addAttribute(.backgroundColor, value: Palette.statusAmber.withAlphaComponent(0.22), range: row)
    }
    // Laid out first, or the text view has no height to scroll.
    DispatchQueue.main.async { [weak textView] in
      textView?.layoutIfNeeded()
      textView?.scrollRangeToVisible(row)
    }
    setNeedsUpdateProperties()
  }

  // MARK: Links and pictures in a document

  private func openLink(_ href: String) {
    guard let link = FileLink(href) else {
      if !href.hasPrefix("#"), let url = URL(string: href) { UIApplication.shared.open(url) }
      return
    }
    if artifact == nil, let target = link.path(from: path) {
      navigationController?.pushViewController(
        link.path.hasSuffix("/")
          ? FileExplorerViewController(session: session, worktreeId: worktreeId, path: target)
          : FilePreviewViewController(session: session, worktreeId: worktreeId, path: target, line: link.line, column: link.column),
        animated: true)
      return
    }
    // Outside the workspace: the desktop says what is there and grants it.
    let asked = link.path.hasPrefix("/") || link.path.hasPrefix("~") ? link.path : FilePaths.child(FilePaths.parent(path), link.path)
    Task { [weak self, session, worktreeId] in
      @MainActor func say(_ format: String) { Toast.shared.show(String(format: format, link.path), kind: .error, lines: 3) }
      do {
        let found = try await session.api.resolvePath(worktreeId: worktreeId, pathText: asked)
        guard let self else { return }
        switch found {
        case .worktree(let id, let relative, false):
          navigationController?.pushViewController(
            FilePreviewViewController(session: session, worktreeId: id, path: relative, line: link.line, column: link.column),
            animated: true)
        case .worktree(let id, let relative, true):
          navigationController?.pushViewController(
            FileExplorerViewController(session: session, worktreeId: id, path: relative), animated: true)
        case .absolute(let grant):
          navigationController?.pushViewController(
            FilePreviewViewController(
              session: session, worktreeId: worktreeId, path: grant.absolutePath, artifact: grant, line: link.line,
              column: link.column), animated: true)
        case nil:
          say(String(localized: "files.markdownFileLink.notFound", defaultValue: "File not found on host: %1$@"))
        }
      } catch ConnectionError.timedOut {
        say(String(localized: "files.markdownFileLink.timedOut", defaultValue: "Timed out opening %1$@"))
      } catch {
        say(String(localized: "files.markdownFileLink.openFailed", defaultValue: "Couldn't open %1$@"))
      }
    }
  }

  /// A picture beside the document in the workspace, or one on the web, which the desktop fetches.
  private func picture(_ source: String) async -> UIImage? {
    if source.lowercased().hasPrefix("http://") || source.lowercased().hasPrefix("https://") {
      return (try? await session.api.remoteImage(source)).flatMap { $0.flatMap(UIImage.init(data:)) }
    }
    guard artifact == nil, let file = FileLink(source)?.path(from: path), Kind(path: file) == .image,
      case .image(let data, _)? = try? await session.api.readFilePreview(worktreeId: worktreeId, path: file, asImage: true)
    else { return nil }
    return UIImage(data: data)
  }

  private func showImage(_ image: UIImage) {
    notice = nil
    let zoom = ZoomImageView(image)
    zoom.imageView.accessibilityLabel = String(
      format: String(localized: "files.filePreviewBody.imageLabel", defaultValue: "%1$@ image"),
      (path as NSString).lastPathComponent)
    replaceContent(with: zoom)
    imageView = zoom.imageView
  }

  private func showQuickLook() {
    notice = nil
    replaceContent(with: nil)
    let preview = QLPreviewController()
    preview.dataSource = self
    addChild(preview)
    preview.view.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(preview.view)
    NSLayoutConstraint.activate([
      preview.view.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
      preview.view.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
      preview.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      preview.view.bottomAnchor.constraint(equalTo: shelf.end.topAnchor),
    ])
    preview.didMove(toParent: self)
  }

  func numberOfPreviewItems(in controller: QLPreviewController) -> Int { mediaURL == nil ? 0 : 1 }

  func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
    (mediaURL ?? URL(fileURLWithPath: "/")) as NSURL
  }

  private func showBinary() {
    showUnavailable(
      String(localized: "files.filePreviewResponse.binaryUnavailable", defaultValue: "Binary preview unavailable"))
  }

  /// The file is there but this phone can't show it: say so and offer to share it.
  private func showUnavailable(_ message: String) {
    isUnavailable = true
    replaceContent(with: nil)
    var config = UIContentUnavailableConfiguration.empty()
    config.image = Lucide.file.image(size: 32)
    config.text = message
    if artifact == nil || copiesArtifact {
      config.button = .glass()
      config.button.title = String(localized: "files.fileExplorerRowActions.share", defaultValue: "Share")
      config.button.image = Lucide.share.image(size: 16)
      config.button.imagePadding = Spacing.sm
      config.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.share() }
    }
    notice = config
  }

  /// previewError in mobile-file-preview-response.ts: binary and oversized files can still be shared.
  private func showFailure(_ error: Error) {
    loadError = error
    let normalized = ((error as? RPCError).map { "\($0.code) \($0.message)" } ?? "").lowercased()
    if normalized.contains("binary_file") {
      showBinary()
      return
    }
    if (error as? RPCError)?.saysTooLarge == true || error as? FileDownloadError == .tooLarge {
      showUnavailable(
        String(localized: "files.filePreviewResponse.fileTooLarge", defaultValue: "File too large for mobile preview"))
      return
    }
    guard session.connectionState == .connected else {
      showOffline()
      return
    }
    replaceContent(with: nil)
    var config = UIContentUnavailableConfiguration.empty()
    config.image = Lucide.file.image(size: 32)
    var reconnects = false
    if ["remote connection dropped", "provider unavailable", "disconnected", "reconnect the ssh target"]
      .contains(where: normalized.contains)
    {
      config.text = String(
        localized: "files.filePreviewResponse.filesystemUnreachable", defaultValue: "Unable to reach the desktop filesystem")
      reconnects = true
    } else if ["enoent", "no such file", "not found", "does not exist"].contains(where: normalized.contains) {
      config.text = String(localized: "files.filePreviewResponse.fileNotFound", defaultValue: "File not found")
    } else if error as? FileDownloadError == .changed {
      config.text = String(
        localized: "files.fileMediaPreview.changed", defaultValue: "File changed during download. Retry the preview")
    } else if kind == .media {
      config.text = String(localized: "files.fileMediaPreview.loadFailed", defaultValue: "Unable to load media")
      config.secondaryText = FileExplorerViewController.reason(error)
    } else {
      config.text = String(localized: "files.filePreviewResponse.loadFailed", defaultValue: "Unable to load preview")
      config.secondaryText = FileExplorerViewController.reason(error)
    }
    config.button = .glass()
    config.button.title =
      reconnects
      ? String(localized: "common.offline.reconnect", defaultValue: "Reconnect") : String(localized: "common.retry", defaultValue: "Retry")
    config.buttonProperties.primaryAction = UIAction { [weak self] _ in
      if reconnects { self?.session.nudge(retryRelay: true) }
      self?.load()
    }
    notice = config
  }
}

extension RPCError {
  fileprivate var saysTooLarge: Bool { "\(code) \(message)".lowercased().contains("too_large") }
}
