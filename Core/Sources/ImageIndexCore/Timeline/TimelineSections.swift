import Foundation

public enum TimelineGrouping: String, CaseIterable, Sendable {
    case day, week, month
}

public struct TimelineSection: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let items: [AssetStub]

    public init(id: String, title: String, items: [AssetStub]) {
        self.id = id
        self.title = title
        self.items = items
    }
}

/// Pure section builder: stubs (already sorted by day_key, taken_at, id)
/// → contiguous day/week/month sections with display titles.
/// Safe to call off the main actor; formatters are created per call.
public enum TimelineSectionBuilder {
    public static func build(
        stubs: [AssetStub],
        grouping: TimelineGrouping,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [TimelineSection] {
        switch grouping {
        case .day:
            return buildDays(stubs: stubs, now: now, calendar: calendar)
        case .week:
            return buildWeeks(stubs: stubs, calendar: calendar)
        case .month:
            return buildMonths(stubs: stubs)
        }
    }

    // MARK: Day

    private static func buildDays(stubs: [AssetStub], now: Date, calendar: Calendar) -> [TimelineSection] {
        let formatter = DateFormatter()
        formatter.dateStyle = .full
        formatter.timeStyle = .none

        let todayKey = DayKey.make(from: now)
        let yesterdayKey = calendar.date(byAdding: .day, value: -1, to: now).map { DayKey.make(from: $0) }

        return group(stubs: stubs, idPrefix: "d:") { stub in
            stub.dayKey
        } makeTitle: { key, _ in
            if key == todayKey { return "Today" }
            if key == yesterdayKey { return "Yesterday" }
            guard let date = DayKey.date(from: key) else { return "Unknown date" }
            return formatter.string(from: date)
        }
    }

    // MARK: Week

    private static func buildWeeks(stubs: [AssetStub], calendar: Calendar) -> [TimelineSection] {
        let formatter = DateIntervalFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none

        // Week starts are computed once per unique day, not per photo.
        var weekStartByDay: [String: (key: String, start: Date)] = [:]
        func weekInfo(forDayKey dayKey: String) -> (key: String, start: Date)? {
            if let cached = weekStartByDay[dayKey] { return cached }
            guard let dayDate = DayKey.date(from: dayKey) else { return nil }
            let start = calendar.dateInterval(of: .weekOfYear, for: dayDate)?.start ?? dayDate
            let info = (DayKey.make(from: start), start)
            weekStartByDay[dayKey] = info
            return info
        }

        return group(stubs: stubs, idPrefix: "w:") { stub in
            weekInfo(forDayKey: stub.dayKey)?.key ?? "unknown"
        } makeTitle: { _, stub in
            guard let start = weekInfo(forDayKey: stub.dayKey)?.start else { return "Unknown date" }
            let end = calendar.date(byAdding: .day, value: 6, to: start) ?? start
            return formatter.string(from: start, to: end)
        }
    }

    // MARK: Month

    private static func buildMonths(stubs: [AssetStub]) -> [TimelineSection] {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMM y")

        return group(stubs: stubs, idPrefix: "m:") { stub in
            String(stub.dayKey.prefix(7))
        } makeTitle: { _, stub in
            guard let date = DayKey.date(from: stub.dayKey) else { return "Unknown date" }
            return formatter.string(from: date)
        }
    }

    // MARK: Shared grouping walk

    private static func group(
        stubs: [AssetStub],
        idPrefix: String,
        key: (AssetStub) -> String,
        makeTitle: (String, AssetStub) -> String
    ) -> [TimelineSection] {
        var sections: [TimelineSection] = []
        var currentKey: String?
        var currentTitle = ""
        var currentItems: [AssetStub] = []

        for stub in stubs {
            let k = key(stub)
            if k != currentKey {
                if let currentKey, !currentItems.isEmpty {
                    sections.append(TimelineSection(id: idPrefix + currentKey, title: currentTitle, items: currentItems))
                }
                currentKey = k
                currentTitle = makeTitle(k, stub)
                currentItems = [stub]
            } else {
                currentItems.append(stub)
            }
        }
        if let currentKey, !currentItems.isEmpty {
            sections.append(TimelineSection(id: idPrefix + currentKey, title: currentTitle, items: currentItems))
        }
        return sections
    }
}
