import MarkdownParser
import MarkdownView
import OrcaCore
import UIKit

/// A file drawn by MarkdownView in a scroll view: a Markdown file rendered, or source code as one
/// highlighted block (Xcode's palette, line numbers). The text views lay out for the scroll view's safe
/// width and only draw what is on screen; pictures standing on their own lines sit between them.
final class FileMarkdownView: UIScrollView {
  /// Highlighting a very long file costs more than it reads; past this many lines code shows plain.
  static let highlightLineLimit = 4000

  /// Opens a link as it was written.
  var onLink: ((String) -> Void)?
  var loadPicture: ((String) async -> UIImage?)?
  var onPicture: ((UIImage) -> Void)?

  private var pieces: [UIView] = []
  private var laidOutWidth: CGFloat = 0
  private var laidOutLeft: CGFloat = 0
  private let theme: MarkdownTheme = {
    var theme = MarkdownTheme()
    theme.fonts.code = Typography.mono(12)
    theme.fonts.codeInline = Typography.mono(13)
    theme.colors.body = Palette.textPrimary
    theme.colors.highlight = Palette.accentBlue
    theme.colors.codeBackground = Palette.bgRaised
    theme.colors.codeBlockBackground = Palette.bgRaised
    return theme
  }()

  init() {
    super.init(frame: .zero)
    backgroundColor = Palette.bgBase
    alwaysBounceVertical = true
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// A Markdown file as its rendered document.
  func showMarkdown(_ text: String) {
    show(
      MarkdownPiece.split(text).map { piece in
        switch piece {
        case .text(let text): return textView(text)
        case .pictures(let pictures): return picturesView(pictures)
        }
      })
  }

  /// Source code as one highlighted block, in the language its extension names.
  func showCode(_ text: String, language: String) {
    // Longer than any run of backticks inside, so the code can't close it.
    var longest = 0
    var run = 0
    for unit in text.utf8 {
      run = unit == 96 ? run + 1 : 0
      longest = max(longest, run)
    }
    let fence = String(repeating: "`", count: max(3, longest + 1))
    show([textView("\(fence)\(language)\n\(text)\n\(fence)")])
  }

  private func show(_ views: [UIView]) {
    pieces.forEach { $0.removeFromSuperview() }
    pieces = views
    views.forEach(addSubview)
    laidOutWidth = 0
    setNeedsLayout()
  }

  private func textView(_ text: String) -> UIView {
    let markdown = MarkdownTextView()
    markdown.theme = theme
    markdown.throttleInterval = nil
    markdown.trackedScrollView = self
    markdown.linkHandler = { [weak self] payload, _, _ in
      switch payload {
      case .url(let url): self?.onLink?(url.absoluteString)
      case .string(let text): self?.onLink?(text)
      }
    }
    markdown.setContentImmediately(MarkdownContent(markdown: text, theme: theme))
    return markdown
  }

  private func picturesView(_ pictures: [MarkdownPiece.Picture]) -> UIView {
    let flow = MarkdownPicturesView(pictures) { [weak self] in await self?.loadPicture?($0) }
    flow.onResize = { [weak self] in
      self?.laidOutWidth = 0
      self?.setNeedsLayout()
    }
    flow.onOpen = { [weak self] picture, image in
      if let link = picture.link { self?.onLink?(link) } else { self?.onPicture?(image) }
    }
    return flow
  }

  override func safeAreaInsetsDidChange() {
    super.safeAreaInsetsDidChange()
    setNeedsLayout()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let left = safeAreaInsets.left + Spacing.md
    let width = bounds.width - left - safeAreaInsets.right - Spacing.md
    guard width > 0, abs(width - laidOutWidth) > 0.5 || left != laidOutLeft else { return }
    laidOutWidth = width
    laidOutLeft = left
    var y = Spacing.md
    for piece in pieces {
      let height =
        (piece as? MarkdownTextView)?.boundingSize(for: width).height
        ?? (piece as? MarkdownPicturesView)?.height(for: width) ?? 0
      piece.frame = CGRect(x: left, y: y, width: width, height: height)
      y += height + Spacing.md
    }
    contentSize = CGSize(width: bounds.width, height: y - Spacing.md + Spacing.xl)
  }

  /// The fence language for a file's extension, or nil when it isn't code worth highlighting.
  static func language(for path: String) -> String? {
    let ext = (path as NSString).pathExtension.lowercased()
    let map: [String: String] = [
      "swift": "swift", "ts": "typescript", "tsx": "tsx", "js": "javascript", "jsx": "jsx", "mjs": "javascript",
      "cjs": "javascript", "py": "python", "rb": "ruby", "go": "go", "rs": "rust", "java": "java", "kt": "kotlin",
      "c": "c", "h": "c", "m": "objectivec", "mm": "objectivec", "cpp": "cpp", "cc": "cpp", "hpp": "cpp", "cs": "csharp",
      "php": "php", "sh": "bash", "bash": "bash", "zsh": "bash", "fish": "bash", "json": "json", "yaml": "yaml",
      "yml": "yaml", "toml": "toml", "xml": "xml", "html": "html", "htm": "html", "svg": "xml", "css": "css", "scss": "scss",
      "sql": "sql", "lua": "lua", "dart": "dart", "vue": "html", "svelte": "html", "graphql": "graphql",
      "dockerfile": "dockerfile", "ets": "typescript", "jinja": "html", "j2": "html", "md": "markdown", "markdown": "markdown",
      "mdx": "markdown",
    ]
    if (path as NSString).lastPathComponent.lowercased() == "dockerfile" { return "dockerfile" }
    return map[ext]
  }

  static func isMarkdown(_ path: String) -> Bool {
    ["md", "markdown", "mdx"].contains((path as NSString).pathExtension.lowercased())
  }
}

/// Pictures side by side, wrapping: a README's badges, or one screenshot as wide as it fits.
private final class MarkdownPicturesView: UIView {
  var onResize: (() -> Void)?
  var onOpen: ((MarkdownPiece.Picture, UIImage) -> Void)?

  private final class Slot: UIControl {
    let picture: MarkdownPiece.Picture
    let image = UIImageView()
    let note = TextLabel("", size: Typography.metaSize, color: Palette.textSecondary, lines: 2)

    init(_ picture: MarkdownPiece.Picture) {
      self.picture = picture
      super.init(frame: .zero)
      image.contentMode = .scaleAspectFit
      addSubview(image)
      addSubview(note)
      isAccessibilityElement = true
      accessibilityTraits = .image
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func size(for width: CGFloat) -> CGSize {
      guard let shown = image.image else {
        let fitting = note.sizeThatFits(CGSize(width: width - Spacing.md * 2, height: .greatestFiniteMagnitude))
        return CGSize(width: min(width, fitting.width + Spacing.md * 2), height: max(44, fitting.height + Spacing.sm * 2))
      }
      let natural = max(1, shown.size.width)
      let drawn = min(width, picture.width.map { CGFloat($0) } ?? natural)
      return CGSize(width: drawn, height: (shown.size.height * drawn / natural).rounded(.up))
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      image.frame = bounds
      note.frame = bounds.insetBy(dx: Spacing.md, dy: 0)
    }
  }

  private let slots: [Slot]
  private let load: (String) async -> UIImage?

  init(_ pictures: [MarkdownPiece.Picture], load: @escaping (String) async -> UIImage?) {
    slots = pictures.map(Slot.init)
    self.load = load
    super.init(frame: .zero)
    for slot in slots {
      addSubview(slot)
      slot.addAction(
        UIAction { [weak self, weak slot] _ in
          guard let self, let slot else { return }
          if let image = slot.image.image { onOpen?(slot.picture, image) } else { read(slot) }
        }, for: .touchUpInside)
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private var started = false

  override func didMoveToWindow() {
    super.didMoveToWindow()
    guard window != nil, !started else { return }
    started = true
    slots.forEach(read)
  }

  private func read(_ slot: Slot) {
    let alt = slot.picture.alt
    slot.note.text = alt.isEmpty ? "…" : alt
    slot.accessibilityLabel =
      alt.isEmpty ? String(localized: "files.markdownPreviewImage.imageLabel", defaultValue: "Markdown image") : alt
    Task { [weak self, weak slot, load] in
      let image = await load(slot?.picture.source ?? "")
      guard let self, let slot else { return }
      slot.image.image = image
      slot.note.isHidden = image != nil
      if image == nil {
        slot.note.text = [
          alt, String(localized: "files.markdownPreviewImage.loadFailed", defaultValue: "Unable to load image"),
        ].filter { !$0.isEmpty }.joined(separator: " · ")
      }
      onResize?()
    }
  }

  func height(for width: CGFloat) -> CGFloat {
    var x: CGFloat = 0
    var y: CGFloat = 0
    var row: CGFloat = 0
    for slot in slots {
      let size = slot.size(for: width)
      if x > 0, x + size.width > width {
        x = 0
        y += row + Spacing.sm
        row = 0
      }
      slot.frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
      x += size.width + Spacing.sm
      row = max(row, size.height)
    }
    return y + row
  }
}
