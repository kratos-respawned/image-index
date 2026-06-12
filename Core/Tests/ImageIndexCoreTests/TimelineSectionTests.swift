import Testing
import Foundation
@testable import ImageIndexCore

private func stub(_ id: Int64, _ dayKey: String) -> AssetStub {
    AssetStub(
        id: id,
        relPath: "p\(id).jpg",
        dayKey: dayKey,
        takenAt: DayKey.date(from: dayKey) ?? .distantPast,
        width: nil,
        height: nil
    )
}

@Test func dayGroupingSplitsPerDayInOrder() {
    let stubs = [stub(1, "2023-08-15"), stub(2, "2023-08-15"), stub(3, "2023-08-16")]
    let sections = TimelineSectionBuilder.build(stubs: stubs, grouping: .day)
    #expect(sections.map(\.id) == ["d:2023-08-15", "d:2023-08-16"])
    #expect(sections.map(\.items.count) == [2, 1])
}

@Test func dayGroupingTitlesTodayAndYesterday() {
    let now = Date()
    let calendar = Calendar.current
    let todayKey = DayKey.make(from: now)
    let yesterdayKey = DayKey.make(from: calendar.date(byAdding: .day, value: -1, to: now)!)
    let sections = TimelineSectionBuilder.build(
        stubs: [stub(1, yesterdayKey), stub(2, todayKey)],
        grouping: .day, now: now, calendar: calendar
    )
    #expect(sections.map(\.title) == ["Yesterday", "Today"])
}

@Test func monthGroupingUsesYearMonthKeys() {
    let stubs = [stub(1, "2023-08-15"), stub(2, "2023-08-30"), stub(3, "2023-09-01")]
    let sections = TimelineSectionBuilder.build(stubs: stubs, grouping: .month)
    #expect(sections.map(\.id) == ["m:2023-08", "m:2023-09"])
    #expect(sections.map(\.items.count) == [2, 1])
    #expect(sections.allSatisfy { $0.title.contains("2023") })
}

@Test func weekGroupingBundlesAWholeWeek() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.firstWeekday = 2 // Monday
    // 2023-08-14 is a Monday: 14..20 share a week, 21 starts the next.
    let stubs = [stub(1, "2023-08-14"), stub(2, "2023-08-17"), stub(3, "2023-08-20"), stub(4, "2023-08-21")]
    let sections = TimelineSectionBuilder.build(stubs: stubs, grouping: .week, calendar: calendar)
    #expect(sections.count == 2)
    #expect(sections[0].id == "w:2023-08-14")
    #expect(sections[0].items.count == 3)
    #expect(sections[1].id == "w:2023-08-21")
    #expect(!sections[0].title.isEmpty)
}

@Test func unknownDatesGroupWithoutCrashing() {
    let stubs = [stub(1, "0000-00-00"), stub(2, "2023-08-15")]
    for grouping in TimelineGrouping.allCases {
        let sections = TimelineSectionBuilder.build(stubs: stubs, grouping: grouping)
        #expect(sections.reduce(0) { $0 + $1.items.count } == 2)
    }
}
