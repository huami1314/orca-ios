import AppIntents
import SwiftUI
import WidgetKit

// The app's tokens (App/Design/Theme.swift), for light and dark.
private enum UsageColor {
  static let green = pair(0x147638, 0x86efac)
  static let amber = pair(0xca8a04, 0xeab308)
  static let red = pair(0xe40014, 0xff6568)
  static let track = Color(uiColor: .systemFill)

  /// By what is used, whichever way the percentage reads (UsageBarRow).
  static func bar(_ used: Double) -> Color { used >= 80 ? red : used >= 60 ? amber : green }

  private static func pair(_ light: UInt32, _ dark: UInt32) -> Color {
    func color(_ hex: UInt32) -> UIColor {
      UIColor(red: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }
    return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? color(dark) : color(light) })
  }
}

// MARK: What it shows

/// Edit Widget: whose limits, on which computer. Left alone, it is the app's first of each.
struct UsageWidgetIntent: WidgetConfigurationIntent {
  static let title: LocalizedStringResource = "Usage"

  @Parameter(title: "Computer") var computer: UsageComputer?
  @Parameter(title: "Agent") var agent: UsageAgent?
}

struct UsageComputer: AppEntity {
  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Computer"
  static let defaultQuery = ComputerQuery()
  var id: UUID
  var name: String
  var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }

  struct ComputerQuery: EntityQuery {
    func suggestedEntities() -> [UsageComputer] {
      (UsageWidgetData.load()?.computers ?? []).map { UsageComputer(id: $0.id, name: $0.name) }
    }

    func entities(for ids: [UUID]) -> [UsageComputer] { suggestedEntities().filter { ids.contains($0.id) } }
  }
}

struct UsageAgent: AppEntity {
  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Agent"
  static let defaultQuery = AgentQuery()
  var id: String
  var name: String
  var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }

  struct AgentQuery: EntityQuery {
    func suggestedEntities() -> [UsageAgent] {
      var seen: Set<String> = []
      return (UsageWidgetData.load()?.computers ?? []).flatMap(\.agents).filter { seen.insert($0.id).inserted }
        .map { UsageAgent(id: $0.id, name: $0.name) }
    }

    /// One the computer has stopped reporting stays chosen, by its id.
    func entities(for ids: [String]) -> [UsageAgent] {
      let known = suggestedEntities()
      return ids.map { id in known.first { $0.id == id } ?? UsageAgent(id: id, name: id) }
    }
  }
}

/// A tap on the agent's name: the widget goes on to the computer's next one. It runs in the widget's own process, so the
/// app stays asleep.
struct ShowUsageAgentIntent: AppIntent {
  static let title: LocalizedStringResource = "Next agent"
  static let isDiscoverable = false

  @Parameter(title: "Usage") var widget: String
  @Parameter(title: "Agent") var agent: String

  init() {}

  init(widget: String, agent: String) {
    self.widget = widget
    self.agent = agent
  }

  func perform() async throws -> some IntentResult {
    UsageAgentChoices.save(agent, for: widget)
    return .result()
  }
}

/// The agent each widget was tapped on to. Those of one size with the same choices in Edit Widget go together: the system
/// gives them one timeline and doesn't tell them apart.
private enum UsageAgentChoices {
  private static var file: URL? { AppGroup.container?.appendingPathComponent("orca-usage-widget-agents.json") }

  static func key(_ family: WidgetFamily, _ choice: UsageWidgetIntent) -> String {
    "\(family.rawValue)|\(choice.computer?.id.uuidString ?? "")|\(choice.agent?.id ?? "")"
  }

  static func load() -> [String: String] {
    guard let file, let data = try? Data(contentsOf: file) else { return [:] }
    return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
  }

  static func save(_ agent: String, for widget: String) {
    guard let file else { return }
    var choices = load()
    choices[widget] = agent
    try? JSONEncoder().encode(choices).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }
}

struct UsageEntry: TimelineEntry {
  var date: Date
  var computer: UsageWidgetData.Computer?
  var agent: UsageWidgetData.Agent?
  var showsRemaining = false
  var locale = Locale.current
  /// Names the widget in `UsageAgentChoices`.
  var widget: String

  init(date: Date, data: UsageWidgetData?, choice: UsageWidgetIntent, family: WidgetFamily) {
    self.date = date
    computer = data?.computers.first { $0.id == choice.computer?.id } ?? data?.computers.first
    let agents = computer?.agents ?? []
    widget = UsageAgentChoices.key(family, choice)
    let ids = [UsageAgentChoices.load()[widget], choice.agent?.id]
    agent = ids.lazy.compactMap { id in agents.first { $0.id == id } }.first ?? agents.first
    showsRemaining = data?.showsRemaining ?? false
    locale = Self.locale(data?.language)
  }

  /// The language alone is changed: the region and the 12- or 24-hour clock stay the phone's.
  private static func locale(_ picked: String?) -> Locale {
    // This process can keep a language the app has since left, so the phone's is read from where it is set.
    let phone = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String]
    guard let language = picked ?? phone.flatMap({ Bundle.preferredLocalizations(from: Bundle.main.localizations, forPreferences: $0).first })
    else { return .current }
    var components = Locale.Components(locale: .current)
    components.languageComponents = Locale.Language.Components(identifier: language)
    components.hourCycle = Locale.current.hourCycle
    return Locale(components: components)
  }

  /// The one a tap on the name goes to; nil when there is no other.
  var nextAgent: UsageWidgetData.Agent? {
    guard let agents = computer?.agents, agents.count > 1, let index = agents.firstIndex(where: { $0.id == agent?.id }) else { return nil }
    return agents[(index + 1) % agents.count]
  }

  var refreshFailed: Bool { computer?.failed.contains(agent?.id ?? UsageWidgetData.Computer.noAgent) == true }

  static let sample: UsageEntry = {
    let now = Date()
    let agent = UsageWidgetData.Agent(
      id: "claude", name: "Claude", markIsTemplate: true, readAt: now,
      windows: [.init(label: "5h", used: 26, resetsAt: now + 2 * 3600), .init(label: "7d", used: 65, resetsAt: now + 3 * 86400)])
    var entry = UsageEntry(date: now, data: nil, choice: UsageWidgetIntent(), family: .systemMedium)
    entry.computer = UsageWidgetData.Computer(id: UUID(), name: "", agents: [agent])
    entry.agent = agent
    return entry
  }()
}

struct UsageTimeline: AppIntentTimelineProvider {
  func placeholder(in context: Context) -> UsageEntry { .sample }

  func snapshot(for choice: UsageWidgetIntent, in context: Context) async -> UsageEntry {
    let entry = UsageEntry(date: Date(), data: .load(), choice: choice, family: context.family)
    return context.isPreview && entry.agent == nil ? .sample : entry
  }

  /// The app reloads it when the numbers change; by itself it only changes as time passes.
  func timeline(for choice: UsageWidgetIntent, in context: Context) async -> Timeline<UsageEntry> {
    let data = UsageWidgetData.load()
    let now = UsageEntry(date: Date(), data: data, choice: choice, family: context.family)
    var dates = now.agent?.windows.compactMap(\.resetsAt) ?? []
    // Times of day read as today's until midnight.
    let calendar = Calendar.current
    dates += (1...7).compactMap { calendar.date(byAdding: .day, value: $0, to: calendar.startOfDay(for: now.date)) }
    let later = Set(dates.filter { $0 > now.date }).sorted().map { UsageEntry(date: $0, data: data, choice: choice, family: context.family) }
    return Timeline(entries: [now] + later, policy: .never)
  }
}

// MARK: How it looks

private struct UsageView: View {
  let entry: UsageEntry
  @Environment(\.widgetFamily) private var family
  @Environment(\.locale) private var locale

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      header
      if let agent = entry.agent, !agent.windows.isEmpty {
        Spacer(minLength: 6)
        ForEach(Array(agent.windows.prefix(2).enumerated()), id: \.offset) { index, window in
          if index > 0 { Spacer(minLength: 6) }
          UsageBar(window: window, now: entry.date, showsRemaining: entry.showsRemaining, compact: family == .systemSmall)
        }
        if refreshesBelow {
          Spacer(minLength: 6)
          refresh
        }
      } else {
        Spacer(minLength: 6)
        Text(explanation).font(.system(size: 13)).foregroundStyle(.secondary).minimumScaleFactor(0.8)
        Spacer(minLength: 0)
      }
    }
    .containerBackground(for: .widget) { Color(uiColor: .systemBackground) }
  }

  // A tap counts within a control's own frame, and the system adds ten points or so by itself. So a control takes the
  // room out to the widget's edges and none towards what is close, and gives it back outside its frame.
  private static let nameMargins = EdgeInsets(top: 16, leading: 16, bottom: 0, trailing: 12)
  private static let tabMargins = EdgeInsets(top: 12, leading: 0, bottom: 0, trailing: 0)

  /// The small one has its refresh button under the limits, when there are any.
  private var refreshesBelow: Bool { family == .systemSmall && entry.agent?.windows.isEmpty == false }

  private var header: some View {
    HStack(spacing: 6) {
      if family != .systemSmall, let agents = entry.computer?.agents, (2...3).contains(agents.count) {
        HStack(spacing: 0) {
          ForEach(agents) { tab($0) }
        }
        // The mark lines up with what is below, not the shape around it.
        .padding(.leading, -8).layoutPriority(1)
      } else if let next = entry.nextAgent {
        Button(intent: ShowUsageAgentIntent(widget: entry.widget, agent: next.id)) {
          HStack(spacing: 6) {
            name(entry.agent)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
              .accessibilityHidden(true)
          }
          .padding(Self.nameMargins)
        }
        .buttonStyle(.plain).padding(Self.nameMargins.negated).layoutPriority(1).accessibilityHint("Next agent")
      } else {
        name(entry.agent).layoutPriority(1)
      }
      if refreshesBelow { Spacer(minLength: 0) } else { refresh }
    }
  }

  /// One of the few agents that fit side by side: the shown one with its name, the others a tap away.
  private func tab(_ agent: UsageWidgetData.Agent) -> some View {
    let isShown = agent.id == entry.agent?.id
    return Button(intent: ShowUsageAgentIntent(widget: entry.widget, agent: agent.id)) {
      Group {
        if isShown { name(agent) } else { mark(agent).opacity(0.6) }
      }
      .padding(.horizontal, 8).frame(height: 28)
      .background { if isShown { Capsule().fill(UsageColor.track) } }
      .padding(Self.tabMargins)
    }
    .buttonStyle(.plain).padding(Self.tabMargins.negated).accessibilityLabel(agent.name).accessibilityAddTraits(isShown ? .isSelected : [])
  }

  @ViewBuilder private func mark(_ agent: UsageWidgetData.Agent) -> some View {
    if let image = agent.mark.flatMap({ UIImage(data: $0, scale: 3) }) {
      Image(uiImage: image).renderingMode(agent.markIsTemplate ? .template : .original).resizable().frame(width: 18, height: 18)
        .accessibilityHidden(true)
    }
  }

  private func name(_ agent: UsageWidgetData.Agent?) -> some View {
    HStack(spacing: 6) {
      if let agent { mark(agent) }
      (agent.map { Text(verbatim: $0.name) } ?? Text("Usage")).font(.system(size: 16, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.75)
    }
  }

  /// A toggle, as only a toggle changes at the tap: the system shows nothing new until the numbers are in.
  @ViewBuilder private var refresh: some View {
    if let computer = entry.computer {
      let margins = EdgeInsets(top: refreshesBelow ? 0 : 16, leading: 0, bottom: refreshesBelow ? 16 : 4, trailing: 16)
      GeometryReader { space in
        Group {
          if #available(iOS 27, *) {
            Toggle(isOn: false, intent: RefreshUsageIntent(computer: computer.id, agent: entry.agent?.id)) { status }
          } else {
            Toggle(isOn: false, intent: RefreshUsageInAppIntent(computer: computer.id, agent: entry.agent?.id)) { status }
          }
        }
        .toggleStyle(RefreshToggleStyle(width: space.size.width, alignment: refreshesBelow ? .leading : .trailing, margins: margins))
        .padding(margins.negated)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityLabel("Refresh usage")
      }
      .frame(height: RefreshToggleStyle.arrow)
    }
  }

  @ViewBuilder private var status: some View {
    if entry.refreshFailed {
      Text("Couldn’t refresh").foregroundStyle(UsageColor.amber)
    } else if let readAt = entry.agent?.readAt {
      let moment = UsageBar.moment(readAt, now: entry.date, locale: locale)
      ViewThatFits(in: .horizontal) {
        Text("Updated \(moment)")
        Text(verbatim: moment).accessibilityLabel("Updated \(moment)")
      }
    }
  }

  private var explanation: LocalizedStringKey {
    if AppGroup.container == nil { return "This copy of Orca was signed without an app group, so its widgets can’t show usage." }
    if entry.computer == nil { return "Open Orca and pair a computer to see usage." }
    return entry.agent == nil && entry.computer?.agents.isEmpty == true ? "Open Orca to load usage." : "No usage yet"
  }
}

private extension EdgeInsets {
  var negated: EdgeInsets { EdgeInsets(top: -top, leading: -leading, bottom: -bottom, trailing: -trailing) }
}

/// The refresh arrow and, before it, how the last reading went; on from the tap until the new numbers. A tap counts
/// within the toggle's own frame: that is the arrow with a finger's worth of room, and the words hang out of it, for a tap
/// there to open the app like one anywhere else.
private struct RefreshToggleStyle: ToggleStyle {
  static let arrow: CGFloat = 17
  private static let spacing: CGFloat = 8

  /// Of the words and the arrow together.
  let width: CGFloat
  let alignment: Alignment
  /// Around the arrow, for the finger.
  let margins: EdgeInsets

  func makeBody(configuration: Configuration) -> some View {
    let words = max(0, width - Self.arrow - Self.spacing)
    Image(systemName: "arrow.clockwise").font(.system(size: 14, weight: .semibold)).opacity(configuration.isOn ? 0.35 : 1)
      .frame(width: Self.arrow, height: Self.arrow, alignment: .trailing)
      .overlay(alignment: .leading) {
        Group {
          if configuration.isOn {
            // The system's pulse nearly puts the words out; a still copy beneath keeps it gentle.
            Text("Refreshing…").invalidatableContent()
              .background { Text("Refreshing…").opacity(0.6).accessibilityHidden(true) }
          } else {
            configuration.label
          }
        }
        .font(.system(size: 12)).lineLimit(1).minimumScaleFactor(0.8)
        .frame(width: words, alignment: alignment)
        .offset(x: -Self.spacing - words)
        .allowsHitTesting(false)
      }
      .padding(margins)
      .foregroundStyle(.secondary)
  }
}

/// A limit window: its name, when it resets and how full it is, over the bar.
private struct UsageBar: View {
  let window: UsageWidgetData.Window
  let now: Date
  let showsRemaining: Bool
  let compact: Bool
  @Environment(\.locale) private var locale

  /// Past its reset, the last reading says nothing about the window now running.
  private var isOver: Bool { window.resetsAt.map { $0 <= now } ?? false }
  private var shown: Double { showsRemaining ? 100 - window.used : window.used }

  var body: some View {
    VStack(spacing: 5) {
      HStack(alignment: .firstTextBaseline, spacing: 5) {
        Text(window.label).foregroundStyle(.secondary)
        Spacer(minLength: 4)
        if !compact, !isOver, let resetsAt = window.resetsAt {
          Text("Resets \(Self.moment(resetsAt, now: now, locale: locale))").foregroundStyle(.secondary)
          // Drawn, as a “·” by itself sits higher in some languages than in others.
          Circle().fill(.secondary).frame(width: 2, height: 2).padding(.horizontal, 2)
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }.accessibilityHidden(true)
        }
        Text(verbatim: isOver ? "—" : "\(Int(shown))%").fontWeight(.semibold).monospacedDigit()
          .contentTransition(.numericText(value: shown))
      }
      .font(.system(size: 14)).lineLimit(1).minimumScaleFactor(0.8)
      Capsule().fill(UsageColor.track).frame(height: 6)
        .overlay(alignment: .leading) {
          GeometryReader { track in
            Capsule().fill(UsageColor.bar(window.used)).frame(width: isOver ? 0 : track.size.width * shown / 100).widgetAccentable()
          }
        }
        .clipShape(.capsule)
        .accessibilityHidden(true)
    }
    .accessibilityElement(children: .combine)
  }

  /// The time today; “tomorrow” or “yesterday” with it a day away, the weekday within a week, only the date beyond.
  static func moment(_ date: Date, now: Date, locale: Locale) -> String {
    let calendar = Calendar.current
    let style = Date.FormatStyle(locale: locale)
    if calendar.isDate(date, inSameDayAs: now) { return date.formatted(style.hour().minute()) }
    // Counted from `now`, as an entry is drawn before its time.
    let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
    if abs(days) == 1 {
      let day = RelativeDateTimeFormatter()
      day.locale = locale
      day.dateTimeStyle = .named
      day.formattingContext = .middleOfSentence
      return "\(day.localizedString(from: DateComponents(day: days))) \(date.formatted(style.hour().minute()))"
    }
    let near = abs(date.timeIntervalSince(now)) < 6 * 86400
    return date.formatted(near ? style.weekday(.abbreviated).hour().minute() : style.month(.abbreviated).day())
  }
}

struct UsageWidget: Widget {
  var body: some WidgetConfiguration {
    AppIntentConfiguration(kind: UsageWidgetData.widgetKind, intent: UsageWidgetIntent.self, provider: UsageTimeline()) {
      UsageView(entry: $0).environment(\.locale, $0.locale)
    }
    .configurationDisplayName("Usage")
    .description("An agent’s limits on your computer, and when they reset.")
    .supportedFamilies([.systemSmall, .systemMedium])
  }
}
