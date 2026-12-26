import UserNotifications
import TipKit
import OrcaCore
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
  func application(
    _ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    ScrollEdges.install()
    RotationLock.install()
    try? Tips.configure()
    // Before launch finishes: a tap that launched the app is delivered to whoever is the delegate by then.
    UNUserNotificationCenter.current().delegate = PushCenter.shared
    NightUpdates.shared.register()
    UsageWidgetFeed.shared.start()
    CrashReports.shared.start()
    AppStallLog.shared.start()
    Announcer.followCopies()
    return true
  }

  func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    PushCenter.shared.didRegister(deviceToken: deviceToken)
  }

  func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
    // No push entitlement in this signature, or no network: the app still updates while it runs.
    NSLog("APNs registration failed: %@", error.localizedDescription)
    PushCenter.shared.didFailToRegister(error)
  }

  func application(
    _ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
    options: UIScene.ConnectionOptions
  ) -> UISceneConfiguration {
    UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
  }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?

  func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
    guard let scene = scene as? UIWindowScene else { return }
    let window = UIWindow(windowScene: scene)
    #if DEBUG && targetEnvironment(simulator)
    if ProcessInfo.processInfo.arguments.contains("--preview-bot-group"), let room = BotGroupPreview.make() {
      window.rootViewController = UINavigationController(rootViewController: room)
      window.tintColor = Palette.accentBlue
      window.makeKeyAndVisible()
      self.window = window
      return
    }
    #endif
    window.rootViewController = HomeTabController()
    window.backgroundColor = Palette.bgBase
    window.tintColor = Palette.accentBlue
    window.makeKeyAndVisible()
    self.window = window
    RotationLock.follow(scene)
    PiPCenter.shared.attachCompact(to: window)
    // First launch: who makes this app, notifications, and its license, before anything else.
    if !WelcomeViewController.seen {
      let welcome = WelcomeViewController()
      welcome.modalPresentationStyle = .fullScreen
      welcome.onFinish = { [weak welcome] in welcome?.dismiss(animated: true) }
      DispatchQueue.main.async { window.rootViewController?.present(welcome, animated: false) }
    }
    AppearanceViewController.Theme.apply()
    var urls = connectionOptions.urlContexts.map(\.url)
    // A link or a tapped notification says where to go; otherwise back to where the app was left.
    if urls.isEmpty, connectionOptions.notificationResponse == nil, WelcomeViewController.seen,
      let tabs = window.rootViewController as? HomeTabController, let place = LaunchPlace.restore(in: tabs)
    {
      urls = [place]
    }
    NotificationCenter.default.addObserver(forName: .orcaOpenURL, object: nil, queue: .main) { [weak self] note in
      guard let url = note.object as? URL else { return }
      MainActor.assumeIsolated { self?.open(url) }
    }
    // The system may hand a crash over some time after launch.
    NotificationCenter.default.addObserver(forName: CrashReports.didChange, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { CrashReportPrompt.offerNext(in: self?.window) }
    }
    Task {
      await AppModel.shared.load()
      AgentActivityCenter.shared.start(model: AppModel.shared)
      AgentActivityCenter.shared.startSampleIfRequested()
      PushCenter.shared.start(model: AppModel.shared)
      for url in urls { open(url) }
    }
  }

  private var background: UIBackgroundTaskIdentifier = .invalid

  /// Keeps the connections a little after leaving, so Live Activities get the agent's next steps.
  func sceneDidEnterBackground(_ scene: UIScene) {
    if let tabs = window?.rootViewController as? HomeTabController { LaunchPlace.save(tabs) }
    AppModel.shared.enteredBackground()
    background = UIApplication.shared.beginBackgroundTask(withName: "orca.liveActivities") { [weak self] in
      Task { @MainActor in
        // Picture in Picture keeps the app running, and its picture needs the connections.
        if !PiPCenter.shared.isActive, UIApplication.shared.applicationState == .background { await AppModel.shared.park() }
        guard let self, self.background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(self.background)
        self.background = .invalid
      }
    }
  }

  func sceneWillResignActive(_ scene: UIScene) {
    PiPCenter.shared.appWillResignActive()
  }

  func sceneWillEnterForeground(_ scene: UIScene) {
    PiPCenter.shared.appBecameActive()
    if background != .invalid {
      UIApplication.shared.endBackgroundTask(background)
      background = .invalid
    }
  }

  func windowScene(_ windowScene: UIWindowScene, didUpdateEffectiveGeometry previous: UIWindowScene.Geometry) {
    RotationLock.follow(windowScene)
  }

  func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
    for context in contexts { open(context.url) }
  }

  func sceneDidBecomeActive(_ scene: UIScene) {
    PiPCenter.shared.appBecameActive()
    AppModel.shared.becameActive()
    AppUpdateChecker.shared.checkIfDue()
    CrashReportPrompt.offerNext(in: window)
  }

  /// orca://pair?code=… asks before pairing; orca://open?host=&worktree=
  /// (a tapped Live Activity) opens that workspace's session.
  private func open(_ url: URL) {
    if url.host == "open" {
      openWorkspace(url)
      return
    }
    if let workspace = PageDeepLink(url)?.workspaceURL {
      openWorkspace(workspace)
      return
    }
    if let link = ConnectorReturnLink(url) {
      ConnectorReturns.shared.receive(link)
      return
    }
    if let link = BotDeepLink(url), let tabs = window?.rootViewController as? HomeTabController {
      BotLinkRouter.shared.open(link, in: tabs)
      return
    }
    guard url.host == "pair", let root = window?.rootViewController else { return }
    var presenter = root
    while let next = presenter.presentedViewController, !next.isBeingDismissed { presenter = next }
    let confirm = PairConfirmViewController(link: url.absoluteString)
    presenter.present(UINavigationController(rootViewController: confirm), animated: true)
  }

  private func openWorkspace(_ url: URL, attempt: Int = 0) {
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    func item(_ name: String) -> String? { items.first { $0.name == name }?.value }
    guard let hostId = item("host").flatMap(UUID.init(uuidString:)),
      let tabs = window?.rootViewController as? HomeTabController
    else { return }
    func retry() {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.openWorkspace(url, attempt: attempt + 1) }
    }
    // Opened from a notification at launch, the paired desktops are still loading: try again shortly.
    guard let computer = AppModel.shared.session(for: hostId) else {
      if attempt < 20 { retry() }
      return
    }
    // A server behind it may only be listed once it connects; one it no longer lists leaves its own page.
    let server = item("server")
    let behind = server.flatMap(computer.session(forServer:))
    if server != nil, behind == nil, attempt < 20 {
      computer.connect()
      retry()
      return
    }
    let session = behind ?? computer
    let reachable = server == nil || behind != nil
    if behind != nil { session.connect() }
    let worktreeId = reachable ? item("worktree") : nil
    let page = item("page").flatMap(PageDeepLink.Page.init)
    // Already looking at it (the banner came while it was open, or the app was left on it): stay, on the
    // tab that raised it.
    if let worktreeId, PushCenter.isViewing(hostId: (session.computer ?? session).host.id, worktreeId: worktreeId, server: session.server?.id) {
      if item("pane") != nil || item("session") != nil {
        SessionViewController.visible?.focus(sessionId: item("session"), paneKey: item("pane"))
      }
      if let page { SessionViewController.visible?.open(page) }
      return
    }
    // A group's room opens from the desktop's list of groups, which arrives after it connects.
    let groupId = reachable ? item("group") : nil
    let group = groupId.flatMap { id in session.botGroups.first { $0.id == id } }
    if groupId != nil, group == nil, attempt < 20 {
      retry()
      return
    }
    // The first-launch welcome page closes first.
    if let welcome = tabs.presentedViewController as? WelcomeViewController { WelcomeViewController.seen = true; welcome.dismiss(animated: false) }
    tabs.presentedViewController?.dismiss(animated: false)
    tabs.selectedTab = tabs.tabs.first
    guard let navigation = tabs.selectedList else { return }
    navigation.popToRootViewController(animated: false)
    let destination: UIViewController? =
      if let group {
        BotGroupViewController(session: session, group: group)
      } else if let worktreeId {
        SessionViewController(session: session, worktreeId: worktreeId, sessionId: item("session"), paneKey: item("pane"))
      } else {
        nil
      }
    if session.server != nil { navigation.pushViewController(HostViewController(session: session.computer ?? computer), animated: false) }
    navigation.pushViewController(HostViewController(session: session), animated: destination == nil)
    if let destination { navigation.pushViewController(destination, animated: page == nil) }
    if let page, let chat = destination as? SessionViewController { DispatchQueue.main.async { chat.open(page) } }
  }
}
