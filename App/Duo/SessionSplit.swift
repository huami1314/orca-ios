import OrcaCore
import UIKit

/// Two of a workspace's tabs at once. The second pane is a page of the same workspace without bars of its own: it
/// takes its tabs from the first, and the strip, the bar and the menus above both speak for the one last touched.
/// Too narrow for two (folded, or an ordinary phone upright), that one has the page to itself until there is room.
@MainActor
final class SessionSplit: NSObject {
  unowned let page: SessionViewController
  private(set) var second: SessionViewController?
  /// The second pane stands on the leading side.
  private var secondLeads = false
  /// The second pane was the last one touched.
  private var secondInFront = false
  private var secondLeading: NSLayoutConstraint?
  private var secondTrailing: NSLayoutConstraint?
  private let edge = UIScrollEdgeElementContainerInteraction()
  private let divider = SplitDivider()
  private lazy var resize = SplitResize(divider)
  private let slot = SplitSlot()
  private var restored = false

  private static let gap: CGFloat = 12
  private static let narrowest: CGFloat = 200
  private static let stops: [CGFloat] = [1 / 3, 0.5, 2 / 3]

  /// The leading pane's share of the width, as last dragged; the same for every workspace.
  private var share = UserDefaults.standard.object(forKey: "orca.split.share") as? CGFloat ?? 0.5
  /// The divider was moved off a crease that is still there.
  private var leftCrease = false

  init(page: SessionViewController) {
    self.page = page
    super.init()
    edge.edge = .top
  }

  /// The pane last touched.
  var front: SessionViewController { secondInFront ? second ?? page : page }
  /// The tab in the other pane, while both are on screen.
  var otherTabId: String? { second != nil && isWide ? (secondInFront ? page : second)?.shownTabId : nil }
  /// Room for two; a folded phone has one pane even on its side, and beside a list they may be as narrow as they come.
  var isWide: Bool { area.width >= (page.columns?.isCollapsed == false ? 2 * Self.narrowest + Self.gap : 600) }
  private var area: CGRect { page.view.safeAreaLayoutGuide.layoutFrame }

  func shows(_ tab: SessionTab) -> SessionViewController? {
    [page, second].compactMap { $0 }.first { pane in pane.shownTab?.desktopKey == tab.desktopKey }
  }

  func install() {
    page.strip.addInteraction(edge)
    page.view.addInteraction(UIDropInteraction(delegate: self))
    let touches = TouchWatcher { [weak self] point in self?.touched(at: point) }
    page.view.addGestureRecognizer(touches)
    divider.isHidden = true
    resize.stage = { [weak self] in self?.stage }
    resize.onDrop = { [weak self] in self?.dropDivider($0) }
    divider.onReset = { [weak self] in self?.change { $0.share = 0.5; $0.leftCrease = false } }
    slot.alpha = 0
    [divider, slot].forEach(page.view.addSubview)
  }

  // MARK: Opening and closing

  /// Whether `tab` could stand beside another.
  func canOpen(_ tab: SessionTab) -> Bool {
    isWide && page.listedTabs.contains { $0.desktopKey != tab.desktopKey }
  }

  /// Puts `tab` on one side, and keeps what is on screen on the other.
  func open(_ tab: SessionTab, leading: Bool) {
    guard canOpen(tab) else { return }
    change { $0.place(tab, leading: leading) }
  }

  private func place(_ tab: SessionTab, leading: Bool) {
    if second != nil {
      if let pane = shows(tab) {
        secondInFront = pane === second
        // Already on screen: at most the sides change places.
        if secondInFront != (secondLeads == leading) {
          secondLeads.toggle()
          share = 1 - share
        }
        // The tab may be another terminal of the split in that pane.
        pane.pick(tab, routed: true)
      } else {
        secondInFront = secondLeads == leading
        front.pick(tab, routed: true)
      }
    } else {
      share = 0.5
      if page.shownTab?.desktopKey == tab.desktopKey {
        guard let other = neighbor(of: tab) else { return }
        show(other, leading: !leading)
        secondInFront = false
      } else {
        show(tab, leading: leading)
        secondInFront = true
      }
    }
    changed()
  }

  /// The tab to stand beside `tab`: the next in the strip, else the one before.
  private func neighbor(of tab: SessionTab) -> SessionTab? {
    let tabs = page.listedTabs
    guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return nil }
    return tabs[index...].first { $0.desktopKey != tab.desktopKey } ?? tabs[..<index].last { $0.desktopKey != tab.desktopKey }
  }

  private func show(_ tab: SessionTab, leading: Bool) {
    let pane = SessionViewController(session: page.session, worktreeId: page.worktreeId, beside: page)
    second = pane
    secondLeads = leading
    pane.fallbackTitle = page.fallbackTitle
    page.addChild(pane)
    pane.view.translatesAutoresizingMaskIntoConstraints = false
    page.view.insertSubview(pane.view, belowSubview: page.strip)
    let start = pane.view.leadingAnchor.constraint(equalTo: page.view.leadingAnchor)
    let end = pane.view.trailingAnchor.constraint(equalTo: page.view.trailingAnchor)
    secondLeading = start
    secondTrailing = end
    NSLayoutConstraint.activate([
      start, end, pane.view.topAnchor.constraint(equalTo: page.view.topAnchor),
      pane.view.bottomAnchor.constraint(equalTo: page.view.bottomAnchor),
    ])
    pane.additionalSafeAreaInsets.top = page.immersion.isOn ? 0 : SessionTabStrip.height
    pane.didMove(toParent: page)
    page.handNote(of: tab, to: pane)
    pane.take(page.tabs, picking: tab)
    page.columns?.makeRoom(true)
  }

  /// One pane again: the one that isn't `closing`, on the whole page.
  func close(_ closing: SessionViewController? = nil) {
    guard second != nil else { return }
    let closing = closing ?? (secondInFront ? page : second)
    change { $0.remove(closing) }
  }

  private func remove(_ closing: SessionViewController?) {
    guard let pane = second else { return }
    let kept = closing === page ? pane.shownTab : nil
    for tab in pane.tabs.tabs { pane.handNote(of: tab, to: page) }
    second = nil
    secondInFront = false
    pane.willMove(toParent: nil)
    pane.endPane()
    pane.view.removeFromSuperview()
    pane.removeFromParent()
    if let kept { page.pick(kept, routed: true) }
    page.columns?.makeRoom(false)
    changed()
  }

  // MARK: Following the first pane

  /// The workspace's tabs changed. Closing what a pane shows leaves the other on its own.
  func follow(_ tabs: SessionTabs) {
    if let second {
      if let shown = second.shownTabId, second.pending == nil, !tabs.tabs.contains(where: { $0.id == shown }) {
        close(second)
      } else {
        second.take(tabs)
      }
    } else if !restored {
      restored = true
      guard let saved = UserDefaults.standard.dictionary(forKey: key), let id = saved["tab"] as? String,
        let tab = tabs.tabs.first(where: { $0.id == id })
      else { return }
      // Once the first pane has its own.
      DispatchQueue.main.async { [self] in
        guard second == nil, let shown = page.shownTab, shown.desktopKey != tab.desktopKey else { return }
        show(tab, leading: saved["leads"] as? Bool ?? false)
        changed()
      }
    }
  }

  /// Whether a tab asked for was dealt with by the second pane.
  func takes(_ tab: SessionTab) -> Bool {
    guard let second else { return false }
    let pane = shows(tab)
    let inFront = pane.map { $0 === second } ?? secondInFront
    if inFront != secondInFront {
      secondInFront = inFront
      changed()
    }
    guard inFront else { return false }
    if pane == nil { page.handNote(of: tab, to: second) }
    page.handLanding(to: second)
    second.pick(tab, routed: true)
    changed()
    return true
  }

  private var key: String { "orca.split.\(page.session.host.id.uuidString).\(page.worktreeId)" }

  private func changed() {
    let saved: [String: Any]? = second?.shownTabId.map { ["tab": $0, "leads": secondLeads] }
    if restored { UserDefaults.standard.set(saved, forKey: key) }
    UserDefaults.standard.set(Double(share), forKey: "orca.split.share")
    page.frontChanged()
    arrange()
  }

  private func touched(at point: CGPoint) {
    guard let second, isWide, point.y > page.strip.frame.maxY else { return }
    let inSecond = second.view.frame.contains(point)
    guard inSecond || page.content.frame.contains(point), inSecond != secondInFront else { return }
    secondInFront = inSecond
    changed()
  }

  // MARK: Layout

  /// The panes change places at once, under a picture of how it was that fades: text wrapped anew on every frame of
  /// the way would only flicker.
  private func change(_ change: (SessionSplit) -> Void) {
    let whole: UIView = page.columns?.view ?? page.view
    let before = whole.window == nil ? nil : whole.snapshotView(afterScreenUpdates: false)
    if let before {
      before.isUserInteractionEnabled = false
      before.frame = whole.bounds
      whole.addSubview(before)
    }
    UIView.performWithoutAnimation {
      change(self)
      landing = nil
      slot.alpha = 0
      arrange()
      whole.layoutIfNeeded()
      if let before { whole.bringSubviewToFront(before) }
    }
    UIView.animate(withDuration: 0.3, delay: 0.05, options: .curveEaseInOut) { before?.alpha = 0 } completion: { _ in before?.removeFromSuperview() }
    UserDefaults.standard.set(Double(share), forKey: "orca.split.share")
  }

  /// Where the two meet, from the area's leading edge: the end of one and the start of the other.
  private var seam: (end: CGFloat, start: CGFloat) {
    let width = area.width
    if let crease = page.columns?.bookCrease.map({ page.view.convert($0, from: page.columns?.view) }), !leftCrease {
      let end = crease.minX - area.minX
      if end > Self.narrowest, width - end - crease.width > Self.narrowest { return (end, end + crease.width) }
    }
    let free = width - Self.gap
    let end = min(max(free * share, Self.narrowest), free - Self.narrowest).rounded()
    return (end, end + Self.gap)
  }

  /// Each pane's insets from the page's own edges: it reaches the one on its outer side, and meets the other pane at
  /// the seam, given from the area's leading edge.
  private func sides(end: CGFloat, start: CGFloat) -> (leading: (CGFloat, CGFloat), trailing: (CGFloat, CGFloat)) {
    let area = area
    return ((0, area.minX + end - page.view.bounds.width), (area.minX + start, 0))
  }

  /// Call as the page lays out.
  func arrange() {
    // The drag lays the panes out itself.
    guard let first = page.contentSides, !resize.isDragging else { return }
    if page.columns?.bookCrease == nil { leftCrease = false }
    let split = second != nil && isWide
    let area = area
    let seam = seam
    var firstSides: (CGFloat, CGFloat) = (0, 0)
    if split {
      let (leading, trailing) = sides(end: seam.end, start: seam.start)
      firstSides = secondLeads ? trailing : leading
      let secondSides = secondLeads ? leading : trailing
      set(secondLeading, secondSides.0)
      set(secondTrailing, secondSides.1)
      let top = page.immersion.isOn ? page.view.safeAreaInsets.top : page.strip.frame.maxY
      let middle = area.minX + (seam.end + seam.start) / 2
      divider.frame = CGRect(x: middle - SplitDivider.width / 2, y: top, width: SplitDivider.width, height: max(0, page.view.bounds.maxY - top))
    } else if second != nil {
      set(secondLeading, 0)
      set(secondTrailing, 0)
    }
    set(first.leading, firstSides.0)
    set(first.trailing, firstSides.1)
    divider.isHidden = !split
    if let second {
      let hidesFirst = !split && secondInFront
      let hidesSecond = !split && !secondInFront
      if page.content.isHidden != hidesFirst { page.content.isHidden = hidesFirst }
      if second.view.isHidden != hidesSecond { second.view.isHidden = hidesSecond }
      edge.scrollView = hidesSecond ? nil : (second.current as? ChatViewController)?.edgeScrollView
    } else {
      if page.content.isHidden { page.content.isHidden = false }
      edge.scrollView = nil
    }
  }

  private func set(_ constraint: NSLayoutConstraint?, _ constant: CGFloat) {
    if let constraint, constraint.constant != constant { constraint.constant = constant }
  }

  // MARK: The divider

  private var stage: SplitResize.Stage? {
    guard second != nil, isWide else { return nil }
    let seam = seam
    let top = divider.frame.minY
    let height = page.view.bounds.maxY - top
    let area = area
    let free = area.width - Self.gap
    return SplitResize.Stage(
      host: page.view, below: divider, area: CGRect(x: area.minX, y: top, width: area.width, height: height),
      end: seam.end, start: seam.start, narrowest: Self.narrowest, stops: Self.stops.map { $0 * free + Self.gap / 2 },
      relay: { [weak self] in self?.relay($0) })
  }

  /// Both panes for the line being here, while it is dragged.
  private func relay(_ line: CGFloat) {
    guard let first = page.contentSides else { return }
    let (leading, trailing) = sides(end: line - Self.gap / 2, start: line + Self.gap / 2)
    let (firstSides, secondSides) = secondLeads ? (trailing, leading) : (leading, trailing)
    set(secondLeading, secondSides.0)
    set(secondTrailing, secondSides.1)
    set(first.leading, firstSides.0)
    set(first.trailing, firstSides.1)
    page.view.layoutIfNeeded()
  }

  /// The panes are laid out once, where the line was let go.
  private func dropDivider(_ drop: SplitResize.Drop) {
    switch drop {
    case .at(let x):
      leftCrease = page.columns?.bookCrease != nil
      share = (x - Self.gap / 2) / (area.width - Self.gap)
      UIView.performWithoutAnimation {
        changed()
        page.view.layoutIfNeeded()
      }
    case .away(let leading):
      share = 0.5
      close(leading == secondLeads ? second : page)
    }
  }

  // MARK: Dropping a tab

  private enum Side { case leading, trailing }
  private var landing: Side?

  private func frame(of side: Side) -> CGRect {
    let top = page.strip.frame.maxY
    let seam = second == nil ? ((area.width - Self.gap) / 2, (area.width + Self.gap) / 2) : self.seam
    let x = side == .leading ? area.minX : area.minX + seam.1
    let width = side == .leading ? seam.0 : area.width - seam.1
    return CGRect(x: x, y: top, width: width, height: page.view.bounds.maxY - top).insetBy(dx: 8, dy: 8)
  }

  private func aim(at side: Side?) {
    guard side != landing else { return }
    let was = landing
    landing = side
    guard let side else {
      UIView.animate(withDuration: 0.2) { self.slot.alpha = 0 }
      return
    }
    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    let frame = frame(of: side)
    slot.show(leading: side == .leading)
    if was == nil {
      // It grows out of the edge it stands for.
      slot.frame = CGRect(x: side == .leading ? frame.minX : frame.maxX - 56, y: frame.minY, width: 56, height: frame.height)
      slot.layoutIfNeeded()
    }
    UIView.animate(springDuration: 0.38, bounce: 0.24) {
      slot.alpha = 1
      slot.frame = frame
      slot.layoutIfNeeded()
    }
  }
}

extension SessionSplit: UIDropInteractionDelegate {
  private func tab(in session: any UIDropSession) -> SessionTab? {
    guard let drag = session.localDragSession?.items.first?.localObject as? SessionTabDrag, drag.strip === page.strip else { return nil }
    return page.listedTabs.first { $0.id == drag.id }
  }

  func dropInteraction(_ interaction: UIDropInteraction, canHandle session: any UIDropSession) -> Bool {
    tab(in: session).map(canOpen) ?? false
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: any UIDropSession) -> UIDropProposal {
    let point = session.location(in: page.view)
    // Back over the tabs, letting go puts it back.
    guard point.y > page.strip.frame.maxY else {
      aim(at: nil)
      return UIDropProposal(operation: .cancel)
    }
    // Past the middle by a little before the side changes, so it doesn't flicker there.
    let middle = second == nil ? area.midX : area.minX + (seam.end + seam.start) / 2
    let slack: CGFloat = landing == nil ? 0 : landing == .leading ? 24 : -24
    aim(at: point.x < middle + slack ? .leading : .trailing)
    return UIDropProposal(operation: .move)
  }

  func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: any UIDropSession) { aim(at: nil) }
  func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: any UIDropSession) { aim(at: nil) }

  func dropInteraction(_ interaction: UIDropInteraction, performDrop session: any UIDropSession) {
    guard let tab = tab(in: session), let landing else { return }
    UINotificationFeedbackGenerator().notificationOccurred(.success)
    open(tab, leading: landing == .leading)
  }

  func dropInteraction(
    _ interaction: UIDropInteraction, previewForDropping item: UIDragItem, withDefault defaultPreview: UITargetedDragPreview
  ) -> UITargetedDragPreview? {
    guard let landing else { return defaultPreview }
    let frame = frame(of: landing)
    return defaultPreview.retargetedPreview(with: UIDragPreviewTarget(container: page.view, center: CGPoint(x: frame.midX, y: frame.midY)))
  }
}

/// A tab on its way out of its strip.
struct SessionTabDrag {
  weak var strip: SessionTabStrip?
  let id: String
}

/// Where a dragged tab would open: the half it would take, said in words.
private final class SplitSlot: UIVisualEffectView {
  private let icon = UIImageView()
  private let words = TextLabel(size: 15, weight: .semibold)

  init() {
    // What is under it blurs, so the words read.
    super.init(effect: UIBlurEffect(style: .systemThinMaterial))
    isUserInteractionEnabled = false
    clipsToBounds = true
    layer.cornerRadius = 28
    layer.cornerCurve = .continuous
    layer.borderWidth = 2
    contentView.backgroundColor = Palette.accentBlue.withAlphaComponent(0.14)
    icon.tintColor = Palette.accentBlue
    icon.preferredSymbolConfiguration = .init(pointSize: 30, weight: .medium)
    words.textColor = Palette.accentBlue
    let column = UIStackView(arrangedSubviews: [icon, words])
    column.axis = .vertical
    column.alignment = .center
    column.spacing = 10
    column.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(column)
    NSLayoutConstraint.activate([
      column.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
      // Over where the tab lands.
      column.centerYAnchor.constraint(equalTo: contentView.centerYAnchor, constant: -64),
    ])
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func show(leading: Bool) {
    layer.borderColor = Palette.accentBlue.resolvedColor(with: traitCollection).withAlphaComponent(0.7).cgColor
    icon.image = UIImage(systemName: leading ? "rectangle.lefthalf.filled" : "rectangle.righthalf.filled")
    words.text = leading
      ? String(localized: "orcaios.split.dropLeft", defaultValue: "Open on the left")
      : String(localized: "orcaios.split.dropRight", defaultValue: "Open on the right")
  }
}

/// Hears where a touch lands and leaves it to whatever is there.
private final class TouchWatcher: UIGestureRecognizer {
  private let heard: (CGPoint) -> Void

  init(_ heard: @escaping (CGPoint) -> Void) {
    self.heard = heard
    super.init(target: nil, action: nil)
    cancelsTouchesInView = false
    delaysTouchesEnded = false
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    if let touch = touches.first, let view { heard(touch.location(in: view)) }
    state = .failed
  }
}

extension SessionViewController {
  var columns: ColumnsController? { splitViewController as? ColumnsController }
}
