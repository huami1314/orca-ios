import AppIntents

/// The usage widget's button. It runs in the app, launched in the background when it has to be: the app holds the
/// pairings and the connections.
@available(iOS 27, *)
struct RefreshUsageIntent: AppIntent {
  static let title: LocalizedStringResource = "Refresh usage"
  static let isDiscoverable = false
  static var allowedExecutionTargets: IntentExecutionTargets { .main }

  /// The computer to read; nil is the app's first.
  @Parameter(title: "Computer") var computer: String?
  /// Whose limits; nil while the widget has none to show.
  @Parameter(title: "Agent") var agent: String?

  init() {}

  init(computer: UUID, agent: String?) {
    self.computer = computer.uuidString
    self.agent = agent
  }

  /// Returns once the numbers are in: the system lets the app run in the background only until then.
  func perform() async throws -> some IntentResult {
    await UsageRefresh.run?(computer.flatMap(UUID.init(uuidString:)), agent)
    return .result()
  }
}

/// The same before iOS 27, where only a `LiveActivityIntent` is sure to run in the app. The system holds its end back
/// for three seconds, waiting for a Live Activity.
struct RefreshUsageInAppIntent: LiveActivityIntent {
  static let title: LocalizedStringResource = "Refresh usage"
  static let isDiscoverable = false

  @Parameter(title: "Computer") var computer: String?
  @Parameter(title: "Agent") var agent: String?

  init() {}

  init(computer: UUID, agent: String?) {
    self.computer = computer.uuidString
    self.agent = agent
  }

  func perform() async throws -> some IntentResult {
    await UsageRefresh.run?(computer.flatMap(UUID.init(uuidString:)), agent)
    return .result()
  }
}

@MainActor enum UsageRefresh {
  /// Set by the app before its launch finishes.
  static var run: ((_ computer: UUID?, _ agent: String?) async -> Void)?
}
