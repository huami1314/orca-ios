import Foundation

/// What the usage widget draws. The app writes it, the widget only reads it.
struct UsageWidgetData: Codable, Equatable {
  struct Window: Codable, Equatable {
    var label: String
    /// 0 to 100.
    var used: Double
    var resetsAt: Date?
  }

  struct Agent: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    /// A PNG; one without a colour of its own takes the text's.
    var mark: Data?
    var markIsTemplate: Bool
    var readAt: Date?
    var windows: [Window]
  }

  struct Computer: Codable, Equatable, Identifiable {
    var id: UUID
    var name: String
    var agents: [Agent] = []
    /// The agents whose last refresh from the widget failed, and that weren't read since; `noAgent` before any is known.
    var failed: Set<String> = []

    static let noAgent = ""
  }

  /// In the app's order.
  var computers: [Computer] = []
  /// Percentages show what is left, as Settings › Appearance has it.
  var showsRemaining = false
  /// The app's language when one was picked for it alone, which the widget's own process can't see; nil follows the system's.
  var language: String?

  static let widgetKind = "Usage"

  private static var file: URL? { AppGroup.container?.appendingPathComponent("orca-usage-widget.json") }

  static func load() -> UsageWidgetData? {
    guard let file, let data = try? Data(contentsOf: file) else { return nil }
    return try? JSONDecoder().decode(UsageWidgetData.self, from: data)
  }

  func save() throws {
    guard let file = Self.file else { return }
    try JSONEncoder().encode(self).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }
}
