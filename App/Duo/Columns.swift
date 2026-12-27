import UIKit

/// A page that opens beside the list on a wide screen (an unfolded iPhone Duo, an iPad) instead of over it.
@MainActor
protocol DetailPage: UIViewController {}

/// One home tab on any screen: its list, and on a wide screen the page opened from it alongside.
///
/// Folded, held upright, or on a narrow phone, this is the list's navigation stack and nothing else. Unfolded, a `DetailPage`
/// pushed from the list lands in the second column; folding again puts it back on top of the list, so the page
/// someone was reading stays in front through either move.
final class ColumnsController: UISplitViewController, UISplitViewControllerDelegate {
  let list: ListNavigationController
  /// Set while the system moves pages between columns, so the list doesn't reroute them.
  fileprivate var movingColumns = false {
    didSet {
      guard movingColumns != oldValue else { return }
      if movingColumns { CreaseImmersion.pause() } else { CreaseImmersion.resume() }
    }
  }
  private var hinge: Any?
  /// The list's stack as it should be once folded, noted just before the system merges the columns.
  fileprivate var foldedStack: [UIViewController]?
  /// The open page's stack, held over the list during a turn.
  private var inFront: UIView?
  /// The crease's centre in this view while the device is held partly open, else nil.
  private var crease: CGFloat?
  private var creaseSeen: ContinuousClock.Instant?
  /// The band the crease takes then.
  private(set) var bookCrease: CGRect?

  /// The list's width with the device flat, until it is dragged to another.
  private static let flatListFraction: CGFloat = 0.38
  private static let widthKey = "orca.list.share"
  /// The list's share of the screen, as last dragged.
  private var listShare = UserDefaults.standard.object(forKey: widthKey) as? CGFloat ?? flatListFraction
  /// As far as either column goes.
  private static let narrowest: CGFloat = 200

  init(list: ListNavigationController) {
    self.list = list
    super.init(style: .doubleColumn)
    delegate = self
    preferredDisplayMode = .oneBesideSecondary
    preferredSplitBehavior = .tile
    presentsWithGesture = false
    displayModeButtonVisibility = .never
    minimumPrimaryColumnWidth = Self.narrowest
    minimumSecondaryColumnWidth = Self.narrowest
    maximumPrimaryColumnWidth = 2000
    preferredPrimaryColumnWidthFraction = listShare
    grip.isHidden = true
    grip.showsLine = false
    resize.stage = { [weak self] in self?.stage }
    resize.onDrop = { [weak self] in self?.dropList($0) }
    grip.onReset = { [weak self] in self?.resetList() }
    setViewController(list, for: .primary)
    setViewController(EmptyDetailViewController(), for: .secondary)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = Palette.bgBase
    if #available(iOS 27.1, *) {
      // Held partly open like a book, each half of the screen is its own page: the list ends at the crease.
      let hinge = UIHingeInteraction { [weak self] _, _ in self?.settle() }
      view.addInteraction(hinge)
      self.hinge = hinge
    }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    placeList()
    placeGrip()
    settle()
  }

  // MARK: The list's width

  /// The line between the columns, dragged by this rather than the system's own, which keeps the width of an earlier
  /// drag over any asked for later.
  private let grip = SplitDivider()
  private lazy var resize = SplitResize(grip)
  /// The screen's width the list was last placed for.
  private var placedWidth: CGFloat = 0
  private static let stops: [CGFloat] = [1 / 3, flatListFraction, 0.5]

  /// Held at exactly this width, or the system would put the one it remembers over it.
  private func setList(_ width: CGFloat) {
    preferredPrimaryColumnWidth = width
    minimumPrimaryColumnWidth = width
    maximumPrimaryColumnWidth = width
  }

  private func placeList() {
    let whole = view.bounds.width
    guard whole != placedWidth, !isCollapsed, crease == nil else { return }
    placedWidth = whole
    DispatchQueue.main.async { [self] in
      guard crease == nil, view.bounds.width == whole else { return }
      setList(fitting(listShare * whole))
    }
  }

  private func fitting(_ width: CGFloat) -> CGFloat {
    let room = view.bounds.width - view.safeAreaInsets.right
    return max(Self.narrowest, min(width, room - Self.narrowest)).rounded()
  }

  fileprivate func placeGrip() {
    guard !resize.isDragging else { return }
    grip.isHidden = isCollapsed || displayMode != .oneBesideSecondary || crease != nil || detailPage == nil
    guard !grip.isHidden else { return }
    if grip.superview !== view { view.addSubview(grip) }
    view.bringSubviewToFront(grip)
    let top = view.safeAreaInsets.top
    let edge = list.view.convert(list.view.bounds, to: view).maxX
    grip.frame = CGRect(x: edge - SplitDivider.width / 2, y: top, width: SplitDivider.width, height: view.bounds.height - top)
  }

  private var stage: SplitResize.Stage? {
    guard !grip.isHidden else { return nil }
    let edge = grip.center.x
    // The rail at the side stays as it is.
    let area = CGRect(x: 0, y: 0, width: view.bounds.width - view.safeAreaInsets.right, height: view.bounds.height)
    return SplitResize.Stage(
      host: view, below: grip, area: area, end: edge, start: edge, narrowest: Self.narrowest,
      stops: Self.stops.map { $0 * view.bounds.width }, keepsTrailing: true,
      relay: { [weak self] line in
        guard let self else { return }
        setList(line)
        view.setNeedsLayout()
        view.layoutIfNeeded()
      })
  }

  private func dropList(_ drop: SplitResize.Drop) {
    switch drop {
    case .at(let x):
      let width = fitting(x)
      listShare = width / view.bounds.width
      UserDefaults.standard.set(Double(listShare), forKey: Self.widthKey)
      UIView.performWithoutAnimation {
        setList(width)
        view.setNeedsLayout()
        view.layoutIfNeeded()
      }
    case .away:
      hidesList = true
      fadeOver { showList(false) }
      // What the drag left it at is not what it comes back at.
      setList(fitting(listShare * view.bounds.width))
    }
  }

  /// The columns change at once, under a picture of how they were that fades.
  private func fadeOver(_ change: () -> Void) {
    let before = view.snapshotView(afterScreenUpdates: false)
    if let before {
      before.isUserInteractionEnabled = false
      view.addSubview(before)
    }
    UIView.performWithoutAnimation {
      change()
      view.layoutIfNeeded()
      if let before { view.bringSubviewToFront(before) }
    }
    UIView.animate(withDuration: 0.3) { before?.alpha = 0 } completion: { _ in before?.removeFromSuperview() }
  }

  private func resetList() {
    listShare = Self.flatListFraction
    UserDefaults.standard.removeObject(forKey: Self.widthKey)
    UIView.animate(springDuration: 0.42, bounce: 0.16) {
      setList(fitting(listShare * view.bounds.width))
      view.layoutIfNeeded()
    }
  }

  private var settling = false

  /// After the layout under way: a list told of its new width inside another layout keeps the rows of the old one.
  private func settle() {
    guard !settling else { return }
    settling = true
    DispatchQueue.main.async { [self] in
      settling = false
      followCrease()
      // The second column's stack can sleep through a change of safe area, its page laid out for the last posture.
      detailNavigation?.view.setNeedsLayout()
      detailPage?.viewIfLoaded?.setNeedsLayout()
      trimDock()
    }
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    // Dragged under another tab.
    if let kept = UserDefaults.standard.object(forKey: Self.widthKey) as? CGFloat, abs(kept - listShare) > 0.001 {
      listShare = kept
      placedWidth = 0
    }
    list.updateTabBar(animated: false)
  }

  /// An unfolded iPhone Duo held upright: tall, and too narrow for a list with a page beside it. An iPad upright is wider.
  private static func isUpright(_ size: CGSize) -> Bool { size.height > size.width && size.width < 740 }

  /// One page on the whole screen, as on a phone, in place of the columns.
  private func showOnePage(_ single: Bool) {
    guard single != traitOverrides.contains(UITraitHorizontalSizeClass.self) else { return }
    if single { traitOverrides.horizontalSizeClass = .compact } else { traitOverrides.remove(UITraitHorizontalSizeClass.self) }
  }

  override func viewIsAppearing(_ animated: Bool) {
    super.viewIsAppearing(animated)
    if Self.isUpright(view.bounds.size) { showOnePage(true) }
  }

  override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
    CreaseImmersion.pause()
    turning += 1
    coordinator.animate(alongsideTransition: nil) { [self] _ in
      turning -= 1
      CreaseImmersion.resume()
    }
    // Ahead of the turn, so the page arrives at its new width once. Turning back waits for the crease to be known.
    let open = detailPage == nil ? nil : detailNavigation
    if Self.isUpright(size) { showOnePage(true) }
    super.viewWillTransition(to: size, with: coordinator)
    if let open, isCollapsed, foldedStack != nil { keepInFront(open) }
  }

  /// The columns merge only once the turn is over, and until then the system shows the bare list: the open page's own
  /// stack stays over it, already laid out for the whole screen.
  private func keepInFront(_ open: UINavigationController) {
    inFront = open.view
    open.view.translatesAutoresizingMaskIntoConstraints = true
    open.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    open.view.frame = view.bounds
    view.addSubview(open.view)
  }

  private func followCrease() {
    var found: CGFloat?
    var book: CGRect?
    var across: CGRect?
    if #available(iOS 27.1, *), let region = view.reservedRegions(kind: .division).first(where: \.isActive)?.frame {
      if region.height > region.width {
        found = isCollapsed ? nil : region.midX
        book = isCollapsed ? nil : region
      } else if view.bounds.contains(region) {
        // Stood up like a laptop, a page has the whole width: what is read above the crease, what is touched below.
        across = view.convert(region, to: nil)
      }
    }
    if traitCollection.crease != across { traitOverrides.crease = across }
    showOnePage(across != nil || Self.isUpright(view.bounds.size))
    bookCrease = book
    guard found != crease else {
      creaseSeen = nil
      return
    }
    // Opening or closing passes through half open: the columns move only for a crease that is held.
    if found != nil, crease == nil {
      let seen = creaseSeen ?? .now
      creaseSeen = seen
      guard seen.duration(to: .now) >= .milliseconds(350) else {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.36) { [weak self] in self?.settle() }
        return
      }
    }
    creaseSeen = nil
    crease = found
    UIView.animate(withDuration: 0.3) { [self] in
      setList(found ?? fitting(listShare * view.bounds.width))
      view.layoutIfNeeded()
    }
  }

  /// Opens a page in the second column, replacing whatever was open there.
  func showDetail(_ page: UIViewController) {
    closeDock()
    let change = { [self] in
      setViewController(page, for: .secondary)
      show(.secondary)
      pageChanged()
    }
    guard !isCollapsed, detailPage != nil, let old = detailNavigation?.view, old.window != nil else { return change() }
    PageTurn.run(in: view, over: old.convert(old.bounds, to: view), below: grip, from: CGVector(dx: 0, dy: 18)) {
      change()
      return page.viewIfLoaded
    }
  }

  /// The lists mark the row whose page is open beside them.
  func pageChanged() {
    list.openRowChanged()
    view.setNeedsLayout()
    // The list can be put away only for a page to read instead.
    let open = detailPage != nil
    displayModeButtonVisibility = open ? .always : .never
    showList(!open || !(hidesList || makesRoom))
  }

  /// Away while the page has two panes that need its room, until asked back.
  private var makesRoom = false

  func makeRoom(_ needed: Bool) {
    guard needed != makesRoom else { return }
    makesRoom = needed
    guard !isCollapsed else { return }
    UIView.animate(withDuration: 0.3) { [self] in
      showList(detailPage == nil || !(hidesList || makesRoom))
      view.layoutIfNeeded()
    }
  }

  /// Put away by the button in the page's bar, and back by it; kept so through a fold or a turn.
  private var hidesList = false
  /// Turns and folds under way.
  private var turning = 0

  private func showList(_ shown: Bool) {
    let mode = shown ? UISplitViewController.DisplayMode.oneBesideSecondary : .secondaryOnly
    guard preferredDisplayMode != mode else { return }
    asked = mode
    preferredDisplayMode = mode
    if !shown { grip.isHidden = true }
  }

  /// A change made here, not by the button.
  private var asked: UISplitViewController.DisplayMode?

  func splitViewController(_ svc: UISplitViewController, willChangeTo displayMode: UISplitViewController.DisplayMode) {
    defer { asked = nil }
    guard displayMode != asked else { return }
    // On the way to one page the system brings the list back itself.
    guard turning == 0, !isCollapsed, !movingColumns, detailPage != nil, traitCollection.horizontalSizeClass != .compact,
      !traitOverrides.contains(UITraitHorizontalSizeClass.self)
    else { return }
    makesRoom = false
    hidesList = displayMode == .secondaryOnly
    showList(!hidesList)
  }

  /// Back to the placeholder: the page on show went away (its workspace was deleted, its tab closed).
  func closeDetail() {
    closeDock()
    setViewController(EmptyDetailViewController(), for: .secondary)
    pageChanged()
  }

  /// The second column's own stack, when the columns are side by side.
  var detailNavigation: UINavigationController? {
    isCollapsed ? nil : viewController(for: .secondary)?.navigationController
  }

  /// The page in front in the second column, if one is open.
  var detailPage: UIViewController? {
    guard let top = detailNavigation?.viewControllers.first, !(top is EmptyDetailViewController) else { return nil }
    return top
  }

  // MARK: Folding and unfolding

  func splitViewController(
    _ svc: UISplitViewController, topColumnForCollapsingToProposedTopColumn proposedTopColumn: UISplitViewController.Column
  ) -> UISplitViewController.Column {
    movingColumns = true
    // The system's own merge drops pages pushed on the list, so the folded stack is put together here:
    // the list's pages, then whatever was open beside them.
    let secondary = viewController(for: .secondary)
    let beside = secondary?.navigationController?.viewControllers ?? [secondary].compactMap { $0 }
    foldedStack = list.viewControllers + beside.filter { !($0 is EmptyDetailViewController) } + takeDockedPages()
    list.updateTabBar(animated: false)
    return .primary
  }

  func splitViewControllerDidCollapse(_ svc: UISplitViewController) {
    inFront?.removeFromSuperview()
    inFront = nil
    if let foldedStack, foldedStack.map(ObjectIdentifier.init) != list.viewControllers.map(ObjectIdentifier.init) {
      // Out of the second column before they join the list's stack: a page has one parent.
      if foldedStack.count > list.viewControllers.count {
        let left = viewController(for: .secondary)?.navigationController
        setViewController(EmptyDetailViewController(), for: .secondary)
        settle(left)
      }
      list.setViewControllers(foldedStack, animated: false)
    }
    foldedStack = nil
    closeDock()
    movingColumns = false
    pageChanged()
    list.updateTabBar(animated: false)
  }

  func splitViewController(
    _ svc: UISplitViewController, displayModeForExpandingToProposedDisplayMode proposedDisplayMode: UISplitViewController.DisplayMode
  ) -> UISplitViewController.DisplayMode {
    movingColumns = true
    return (hidesList || makesRoom) && list.viewControllers.contains { $0 is DetailPage } ? .secondaryOnly : .oneBesideSecondary
  }

  /// A stack lets go of its old page on its next layout. Left until then, a page that has moved hears "gone" after
  /// "here", and its title view is pulled out of the bar it moved to.
  private func settle(_ stack: UINavigationController?) {
    stack?.view.setNeedsLayout()
    stack?.view.layoutIfNeeded()
  }

  func splitViewControllerDidExpand(_ svc: UISplitViewController) {
    defer {
      movingColumns = false
      list.updateTabBar(animated: false)
      view.setNeedsLayout()
      pageChanged()
    }
    // Unfolded while a detail page was on top of the list: it moves beside the list with everything pushed on it.
    let stack = list.viewControllers
    guard let index = stack.indices.dropFirst().first(where: { ListNavigationController.opensBeside(stack[$0], over: stack[$0 - 1]) })
    else { return }
    let moved = Array(stack[index...])
    list.setViewControllers(Array(stack[..<index]), animated: false)
    settle(list)
    setViewController(moved[0], for: .secondary)
    if moved.count > 1, let navigation = moved[0].navigationController {
      navigation.setViewControllers(moved, animated: false)
    }
  }
}

/// A tab's list stack. On a wide screen it hands detail pages to the column beside it.
final class ListNavigationController: UINavigationController, UINavigationControllerDelegate {
  private var columns: ColumnsController? { splitViewController as? ColumnsController }

  override func viewDidLoad() {
    super.viewDidLoad()
    delegate = self
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    columns?.placeGrip()
  }

  func navigationController(_ navigationController: UINavigationController, willShow viewController: UIViewController, animated: Bool) {
    updateTabBar(animated: animated)
    // A swipe back let go halfway never shows the page it was heading for.
    transitionCoordinator?.notifyWhenInteractionChanges { [weak self] context in
      if context.isCancelled { DispatchQueue.main.async { self?.updateTabBar(animated: true) } }
    }
  }

  func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
    updateTabBar(animated: animated)
    // Settings left: the page it led to goes with it.
    if let columns, let page = columns.detailPage, !(page is DetailPage), !viewControllers.contains(where: { $0 is SettingsViewController }) {
      columns.closeDetail()
    }
  }

  /// `hidesBottomBarWhenPushed` reaches the tab bar only from a stack directly inside it; with the columns between
  /// them, the stack says so itself. Side by side the list stays on screen, and so do the tabs.
  func updateTabBar(animated: Bool, pushing page: UIViewController? = nil) {
    guard let tabBarController, let columns, tabBarController.selectedViewController === columns else { return }
    let folded = columns.foldedStack ?? (columns.isCollapsed ? viewControllers + [page].compactMap(\.self) : [])
    let hidden = folded.dropFirst().contains(where: \.hidesBottomBarWhenPushed)
    if tabBarController.isTabBarHidden != hidden { tabBarController.setTabBarHidden(hidden, animated: animated) }
  }

  /// Pages to read or work in, and whatever Settings leads to.
  static func opensBeside(_ page: UIViewController, over top: UIViewController?) -> Bool {
    top != nil && (page is DetailPage || top is SettingsViewController)
  }

  override func pushViewController(_ viewController: UIViewController, animated: Bool) {
    if let columns, !columns.isCollapsed, !columns.movingColumns, Self.opensBeside(viewController, over: topViewController) {
      columns.showDetail(viewController)
      return
    }
    // The tabs leave before the push begins: leaving during it, they take away the blur under the page's top bar
    // until the push ends.
    updateTabBar(animated: animated, pushing: viewController)
    super.pushViewController(viewController, animated: animated)
  }

  override func popToRootViewController(animated: Bool) -> [UIViewController]? {
    if let columns, !columns.isCollapsed { columns.closeDetail() }
    return super.popToRootViewController(animated: animated)
  }
}

/// What the second column shows before anything is opened: the mark, and nothing to read.
final class EmptyDetailViewController: UIViewController {
  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = Palette.bgBase
    let mark = OrcaLogoView(size: 56)
    mark.alpha = 0.18
    mark.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(mark)
    NSLayoutConstraint.activate([
      mark.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
      mark.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
    ])
  }
}

extension UIViewController {
  /// The list stack of the tab this page belongs to, whichever column the page is in.
  var listNavigation: UINavigationController? {
    if let columns = splitViewController as? ColumnsController { return columns.list }
    return navigationController
  }

  /// Leaves this page: back on a phone; on a wide screen, where it has the column to itself, the column empties.
  func closePage(animated: Bool = true) {
    if let columns = splitViewController as? ColumnsController, !columns.isCollapsed,
      let navigation = navigationController, navigation !== columns.list, navigation.viewControllers.first === self
    {
      columns.closeDetail()
    } else {
      navigationController?.popViewController(animated: animated)
    }
  }
}
