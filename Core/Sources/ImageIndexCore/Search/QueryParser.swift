import Foundation
import FoundationModels

public struct ParsedQuery: Sendable, Equatable {
    public var freeText: String
    public var dayRange: DayRange?

    public init(freeText: String, dayRange: DayRange? = nil) {
        self.freeText = freeText
        self.dayRange = dayRange
    }
}

@Generable
private struct DateExtraction {
    @Guide(description: "The search query with all dates and time references removed, keeping only the visual description. Empty if the query is only about a time period.")
    var freeText: String
    @Guide(description: "Start of the mentioned time period as YYYY-MM-DD, or null if no time period is mentioned.")
    var startDate: String?
    @Guide(description: "End of the mentioned time period as YYYY-MM-DD, or null.")
    var endDate: String?
}

/// Splits a query like "beach pics from last december" into free text
/// ("beach pics") and a day-key range. Uses the on-device Foundation Models
/// LLM with guided generation when Apple Intelligence is available, else a
/// regex fallback (years, month names, yesterday/today).
///
/// Only queries containing a date-ish hint pay the LLM latency; everything
/// else takes the fast path untouched. Results are cached per query string.
public actor QueryParser {
    private var cache: [String: ParsedQuery] = [:]
    private var fmSession: LanguageModelSession?

    public init() {}

    private static let dateHint = try! NSRegularExpression(
        pattern: "\\b((19|20)\\d{2}|jan(uary)?|feb(ruary)?|mar(ch)?|apr(il)?|may|jun(e)?|jul(y)?|aug(ust)?|sep(t|tember)?|oct(ober)?|nov(ember)?|dec(ember)?|yesterday|today|last|this|past|ago|week(end)?|month|year|summer|winter|spring|autumn|monsoon|diwali|christmas|holi)\\b",
        options: [.caseInsensitive]
    )

    public func parse(_ raw: String, now: Date = Date()) async -> ParsedQuery {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ParsedQuery(freeText: "") }

        let range = NSRange(trimmed.startIndex..., in: trimmed)
        guard Self.dateHint.firstMatch(in: trimmed, options: [], range: range) != nil else {
            return ParsedQuery(freeText: trimmed)
        }
        if let cached = cache[trimmed] { return cached }

        var parsed = await foundationModelsParse(trimmed, now: now)
            ?? Self.fallbackParse(trimmed, now: now)
        if parsed.freeText.isEmpty, parsed.dayRange == nil {
            parsed = ParsedQuery(freeText: trimmed)
        }
        if cache.count > 256 { cache.removeAll(keepingCapacity: true) }
        cache[trimmed] = parsed
        return parsed
    }

    // MARK: Foundation Models path

    private func foundationModelsParse(_ query: String, now: Date) async -> ParsedQuery? {
        guard case .available = SystemLanguageModel.default.availability else { return nil }
        if fmSession == nil {
            fmSession = LanguageModelSession(instructions: """
                You split photo-search queries into a visual description (freeText) and an \
                optional date range. Dates use YYYY-MM-DD. Interpret relative references \
                ("last december", "two years ago", "this summer") against today's date given \
                by the user. A bare year means that whole year; a month means that whole month. \
                freeText must never contain years, month names, dates, or relative time words — \
                those belong only in startDate/endDate. If the query mentions no time period at \
                all, startDate and endDate are null and freeText is the query unchanged.
                """)
        }
        guard let session = fmSession else { return nil }
        do {
            let response = try await session.respond(
                to: "Today is \(DayKey.make(from: now)). Query: \"\(query)\"",
                generating: DateExtraction.self
            )
            let start = response.content.startDate.flatMap(Self.validDayKey)
            let end = response.content.endDate.flatMap(Self.validDayKey)
            var range: DayRange?
            if let start, let end {
                range = start <= end ? DayRange(start: start, end: end) : DayRange(start: end, end: start)
            } else if let start {
                range = DayRange(start: start, end: start)
            }
            let freeText = response.content.freeText.trimmingCharacters(in: .whitespacesAndNewlines)
            return ParsedQuery(freeText: freeText, dayRange: range)
        } catch {
            return nil
        }
    }

    static func validDayKey(_ string: String) -> String? {
        let parts = string.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]), (1900...2100).contains(year),
              let month = Int(parts[1]), (1...12).contains(month),
              let day = Int(parts[2]), (1...31).contains(day)
        else { return nil }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    // MARK: Regex fallback (no Apple Intelligence)

    private static let monthsByName: [(String, Int)] = [
        ("january", 1), ("february", 2), ("march", 3), ("april", 4), ("may", 5), ("june", 6),
        ("july", 7), ("august", 8), ("september", 9), ("october", 10), ("november", 11), ("december", 12),
        ("jan", 1), ("feb", 2), ("mar", 3), ("apr", 4), ("jun", 6),
        ("jul", 7), ("aug", 8), ("sept", 9), ("sep", 9), ("oct", 10), ("nov", 11), ("dec", 12),
    ]

    static func fallbackParse(_ query: String, now: Date) -> ParsedQuery {
        var working = " \(query.lowercased()) "
        let calendar = Calendar.current

        var year: Int?
        if let match = try? NSRegularExpression(pattern: "\\b(19|20)\\d{2}\\b")
            .firstMatch(in: working, range: NSRange(working.startIndex..., in: working)),
           let range = Range(match.range, in: working) {
            year = Int(working[range])
            working.removeSubrange(range)
        }

        var month: Int?
        for (name, number) in monthsByName {
            if let range = working.range(of: "\\b\(name)\\b", options: .regularExpression) {
                month = number
                working.removeSubrange(range)
                break
            }
        }

        var dayRange: DayRange?
        let nowComponents = calendar.dateComponents([.year, .month], from: now)
        if working.contains(" yesterday ") {
            if let date = calendar.date(byAdding: .day, value: -1, to: now) {
                let key = DayKey.make(from: date)
                dayRange = DayRange(start: key, end: key)
            }
            working = working.replacingOccurrences(of: " yesterday ", with: " ")
        } else if working.contains(" today ") {
            let key = DayKey.make(from: now)
            dayRange = DayRange(start: key, end: key)
            working = working.replacingOccurrences(of: " today ", with: " ")
        } else if let month {
            // Month without a year = its most recent occurrence.
            var targetYear = year ?? nowComponents.year ?? 2000
            if year == nil, let currentMonth = nowComponents.month, month > currentMonth {
                targetYear -= 1
            }
            dayRange = monthRange(year: targetYear, month: month, calendar: calendar)
        } else if let year {
            dayRange = DayRange(
                start: String(format: "%04d-01-01", year),
                end: String(format: "%04d-12-31", year)
            )
        }

        // Sweep date-connector filler so "photos from in" doesn't pollute CLIP.
        for filler in ["last", "this", "past", "from", " in ", " on ", " of ", " during "] {
            working = working.replacingOccurrences(of: filler, with: " ")
        }
        let freeText = working
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return ParsedQuery(freeText: freeText, dayRange: dayRange)
    }

    static func monthRange(year: Int, month: Int, calendar: Calendar) -> DayRange? {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = 1
        guard let start = calendar.date(from: components),
              let dayCount = calendar.range(of: .day, in: .month, for: start)?.count
        else { return nil }
        return DayRange(
            start: String(format: "%04d-%02d-01", year, month),
            end: String(format: "%04d-%02d-%02d", year, month, dayCount)
        )
    }
}
