import UIKit

/// The band the crease takes while the device stands half open like a laptop, in window coordinates; nil in every
/// other posture and on every other device. Set by the columns, read by any page under them.
struct CreaseTrait: UITraitDefinition {
  static let defaultValue: CGRect? = nil
  static let name = "Crease"
}

extension UITraitCollection {
  var crease: CGRect? { self[CreaseTrait.self] }
}

extension UIMutableTraits {
  var crease: CGRect? {
    get { self[CreaseTrait.self] }
    set { self[CreaseTrait.self] = newValue }
  }
}

extension UIView {
  /// The laptop posture's crease in this view, when it runs through it: what is read goes above, what is touched below.
  var crease: CGRect? {
    guard let band = traitCollection.crease, let window, window.bounds.contains(band) else { return nil }
    let own = convert(band, from: window)
    return own.minY > bounds.minY && own.maxY < bounds.maxY ? own : nil
  }
}

extension UIView {
  /// The crease while the keyboard has the lower half; a page with nothing to type into below keeps the whole screen.
  var typingCrease: CGRect? {
    guard let band = crease, keyboardLayoutGuide.layoutFrame.minY < band.maxY + 80 else { return nil }
    return band
  }
}

extension UIView {
  /// Where the keys begin under the crease. The system counts the whole lower half as keyboard but draws it at the
  /// foot, and says nothing of the room between: these are the heights it draws, with its row of suggestions, and
  /// without for a keyboard someone installed.
  fileprivate func keysTop(under band: CGRect) -> CGFloat {
    guard let window else { return band.minY }
    let mode = focused?.textInputMode
    let installed = mode.map { String(describing: type(of: $0)).contains("Extension") } ?? false
    let top = convert(CGPoint(x: 0, y: window.bounds.maxY - (installed ? 403 : 444)), from: window).y
    return max(band.minY, top)
  }

  private var focused: UIView? {
    if isFirstResponder { return self }
    for view in subviews { if let found = view.focused { return found } }
    return nil
  }
}

/// A page someone types into: standing like a laptop, its keyboard is up without a tap, under what they read.
@MainActor
protocol CreaseTyper: UIViewController {
  func startTyping()
  func stopTyping()
}

/// Raises the keyboard once as a page comes to stand like a laptop. Put away by hand, it stays away.
@MainActor
final class CreaseTyping {
  private weak var page: CreaseTyper?

  /// Call as the page's view lays out, and when another page takes its place.
  func follow(_ next: CreaseTyper?, in view: UIView) {
    guard view.window != nil else { return }
    guard view.crease != nil else {
      let page = page
      self.page = nil
      if let page { DispatchQueue.main.async { page.stopTyping() } }
      return
    }
    guard let next, next !== page else { return }
    page = next
    // Once the page has settled in its new place: moving takes the keyboard from it.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
      // Not from under a sheet, nor for a page left behind.
      guard self?.page === next, next.viewIfLoaded?.window != nil, next.view.window?.rootViewController?.presentedViewController == nil else { return }
      next.startTyping()
    }
  }
}

extension UIView {
  /// Puts the bar someone types into on the keys, and ends what they read, `end`, at the crease: higher only
  /// where the bar reaches past it.
  func split(at band: CGRect, keys: CGFloat, typing bar: UIView, lift: CGFloat = 0, reading end: NSLayoutYAxisAnchor, gap: CGFloat = 0) -> [NSLayoutConstraint] {
    let rests = end.constraint(equalTo: topAnchor, constant: band.minY)
    rests.priority = .defaultHigh
    return [
      bar.bottomAnchor.constraint(equalTo: topAnchor, constant: keys - lift),
      rests, end.constraint(lessThanOrEqualTo: topAnchor, constant: band.minY),
      end.constraint(lessThanOrEqualTo: bar.topAnchor, constant: -gap),
    ]
  }
}

/// A page's constraints for the laptop posture, in place of the ones it has otherwise.
@MainActor
final class CreaseLayout {
  /// What the page uses in every other posture.
  var rest: [NSLayoutConstraint] = []
  private var folded: [NSLayoutConstraint] = []
  private(set) var band: CGRect?
  /// The top of the keys then.
  private(set) var keys: CGFloat = 0
  private var observer: (any NSObjectProtocol)?

  deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

  /// Whether the posture changed. Call as the page lays out; `make` builds the constraints around the crease and
  /// the top of the keys.
  @discardableResult
  func update(_ view: UIView, _ make: (CGRect, CGFloat) -> [NSLayoutConstraint]) -> Bool {
    if observer == nil {
      // Another keyboard may be another height.
      observer = NotificationCenter.default.addObserver(
        forName: UITextInputMode.currentInputModeDidChangeNotification, object: nil, queue: .main
      ) { [weak view] _ in MainActor.assumeIsolated { if view?.crease != nil { view?.setNeedsLayout() } } }
    }
    let band = view.typingCrease
    let keys = band.map(view.keysTop(under:)) ?? 0
    guard band != self.band || keys != self.keys else { return false }
    self.band = band
    self.keys = keys
    NSLayoutConstraint.deactivate(folded)
    if let band {
      NSLayoutConstraint.deactivate(rest)
      folded = make(band, keys)
      NSLayoutConstraint.activate(folded)
    } else {
      folded = []
      NSLayoutConstraint.activate(rest)
    }
    return true
  }
}

extension UIView {
  /// The keyboard leaves little to read over it, as on a folded iPhone Duo.
  var isTightForTyping: Bool {
    guard let window, traitCollection.crease == nil, let field = typingRoot.focused else { return false }
    let keys = keyboardLayoutGuide.layoutFrame
    if bounds.maxY - keys.minY > 180, convert(keys, to: window).minY < 420 {
      TightTyping.shared.hold(field, window.bounds.size)
      return true
    }
    return TightTyping.shared.holds(field, window.bounds.size)
  }

  /// Two panes side by side are one page to the keyboard, whichever is typed into.
  private var typingRoot: UIView {
    var root = self
    var view = self
    while let next = view.superview {
      if next.next is SessionViewController { root = next }
      view = next
    }
    return root
  }
}

/// A keyboard that changes height as it is used, as one listening to a voice does, leaves the page as it was until
/// it is put away.
@MainActor
private final class TightTyping {
  static let shared = TightTyping()
  private weak var field: UIView?
  private var screen = CGSize.zero

  private init() {
    NotificationCenter.default.addObserver(forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { TightTyping.shared.field = nil }
    }
  }

  func hold(_ field: UIView, _ screen: CGSize) {
    self.field = field
    self.screen = screen
  }

  func holds(_ field: UIView, _ screen: CGSize) -> Bool { self.field === field && self.screen == screen }
}

/// Typing while the phone stands like a laptop, or on a screen too short for both, the page has what is left to itself: its bars go, and a small button in
/// their place brings them back until the keyboard is next put away.
@MainActor
final class CreaseImmersion {
  private(set) var isOn = false
  /// The bars are away: they follow `isOn` a turn later.
  private var isApplied = false
  private var keepsBars = false
  /// The keys are on their way out, still in the way as far as a layout can tell.
  private var keysLeave = false
  private weak var page: UIViewController?
  private lazy var restore: UIButton = {
    var configuration = UIButton.Configuration.glass()
    configuration.image = UIImage(systemName: "arrow.down.right.and.arrow.up.left")
    configuration.preferredSymbolConfigurationForImage = .init(pointSize: 13, weight: .semibold)
    configuration.baseForegroundColor = Palette.textPrimary
    configuration.cornerStyle = .capsule
    let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
      guard let self, let page else { return }
      keepsBars = true
      update(page)
    })
    button.accessibilityLabel = String(localized: "orcaios.crease.showBars", defaultValue: "Show Toolbars")
    button.translatesAutoresizingMaskIntoConstraints = false
    return button
  }()
  /// The page's own bars, beside the navigation bar.
  var onChange: ((Bool) -> Void)?
  private var observers: [any NSObjectProtocol] = []

  private static let all = NSHashTable<CreaseImmersion>.weakObjects()
  private static var holds = 0

  init() { Self.all.add(self) }

  /// While pages change columns every bar is back in place and still: one left hidden, or on its way, as its page
  /// moves to another stack is laid out for a page it no longer has, which the system ends the app for.
  static func pause() {
    holds += 1
    for immersion in all.allObjects where immersion.isOn {
      immersion.isOn = false
      immersion.apply(false, animated: false)
    }
  }

  static func resume() {
    holds -= 1
    guard holds == 0 else { return }
    for immersion in all.allObjects { immersion.page?.viewIfLoaded?.setNeedsLayout() }
  }

  deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) } }

  /// A page isn't laid out for the keyboard unless something in it follows the keys.
  private func watchKeyboard() {
    guard observers.isEmpty else { return }
    for name in [UIResponder.keyboardWillShowNotification, UIResponder.keyboardDidShowNotification, UIResponder.keyboardDidHideNotification] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.keysLeave = false
          guard let view = self?.page?.viewIfLoaded else { return }
          view.setNeedsLayout()
        }
      })
    }
    observers.append(NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.leaveWithKeys() }
    })
  }

  /// The bars come back as the keys start to leave, before the list moves with them: once it moves, their soft edge
  /// is placed for where the list was or will be, and drifts over the words until it comes to rest.
  private func leaveWithKeys() {
    guard isApplied, let page else { return }
    keysLeave = true
    isOn = false
    let root = stack?.view ?? page.view
    apply(false, animated: true)
    UIView.performWithoutAnimation { root?.layoutIfNeeded() }
  }

  /// Call as the page lays out.
  func update(_ page: UIViewController) {
    self.page = page
    watchKeyboard()
    let typing = !keysLeave && (page.view.typingCrease != nil || page.view.isTightForTyping)
    if !typing { keepsBars = false }
    set(typing && !keepsBars && Self.holds == 0 && page.navigationController?.topViewController === page)
  }

  /// The way back to the bars goes too while the composer covers everything.
  func fade(_ shown: CGFloat) { restore.alpha = shown }

  /// The page is leaving; the next one has its bar.
  func end() {
    guard isOn else { return }
    isOn = false
    apply(false, animated: false)
  }

  private func set(_ on: Bool) {
    // The bar comes back also for a page already gone: the next one stands under it.
    guard on != isOn, page != nil || !on else { return }
    isOn = on
    // Not from inside the layout pass that asked.
    DispatchQueue.main.async { [self] in if isOn == on, isApplied != on { apply(on, animated: true) } }
  }

  /// The stack whose bar is away.
  private weak var stack: UINavigationController?

  private func apply(_ on: Bool, animated: Bool) {
    if on {
      guard let page else { return }
      isApplied = true
      page.view.addSubview(restore)
      NSLayoutConstraint.activate([
        restore.leadingAnchor.constraint(equalTo: page.view.safeAreaLayoutGuide.leadingAnchor, constant: Spacing.md),
        restore.topAnchor.constraint(equalTo: page.view.topAnchor, constant: Spacing.md),
        restore.widthAnchor.constraint(equalToConstant: 44),
        restore.heightAnchor.constraint(equalToConstant: 44),
      ])
      stack = page.navigationController
      stack?.setNavigationBarHidden(true, animated: animated)
    } else {
      isApplied = false
      restore.removeFromSuperview()
      stack?.setNavigationBarHidden(false, animated: animated)
      if !animated { stack?.navigationBar.layer.removeAllAnimations() }
      stack = nil
    }
    onChange?(on)
  }
}
