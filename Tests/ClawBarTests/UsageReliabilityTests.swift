import AppKit
import XCTest
@testable import ClawBar

final class UsageReliabilityTests: XCTestCase {
    func testLastCheckedDistinguishesTheSameWeekdayTwoWeeksApart() throws {
        let calendar = Calendar.current
        let today = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 13)))
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))
        let twoWeeksEarlier = try XCTUnwrap(calendar.date(byAdding: .day, value: -14, to: yesterday))
        let olderLabel = resetDescription(twoWeeksEarlier, relativeTo: today)
        XCTAssertNotEqual(resetDescription(yesterday, relativeTo: today), olderLabel)
        XCTAssertTrue(olderLabel.contains(clockTime(twoWeeksEarlier)))
    }

    func testBuildChannelsFailClosed() {
        XCTAssertEqual(BuildChannel(plistValue: nil), .development)
        XCTAssertEqual(BuildChannel(plistValue: "unknown"), .development)
        XCTAssertEqual(BuildChannel(plistValue: "development"), .development)
        XCTAssertEqual(BuildChannel(plistValue: "release"), .release)
    }
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func response(session: String = "29", weekly: String = "47",
                          sessionReset: Date? = nil, weeklyReset: Date? = nil) -> Data {
        let formatter = ISO8601DateFormatter()
        let s = formatter.string(from: sessionReset ?? now.addingTimeInterval(3600))
        let w = formatter.string(from: weeklyReset ?? now.addingTimeInterval(86400))
        let body = """
            {"five_hour":{"utilization":\(session),"resets_at":"\(s)"},
             "seven_day":{"utilization":\(weekly),"resets_at":"\(w)"}}
            """
        return Data(body.utf8)
    }

    func testValidReadingAndRounding() throws {
        let snapshot = try ClaudeCodeUsageClient.decode(response(), now: now).snapshot
        XCTAssertEqual(snapshot.session?.percent, 29)
        XCTAssertEqual(snapshot.weekly?.percent, 47)
        XCTAssertNil(snapshot.credits)
    }

    @MainActor func testMenuBarKeepsWindowSymbolsAndShowsOneDevelopmentBadge() throws {
        let snapshot = try ClaudeCodeUsageClient.decode(response(session: "82", weekly: "96"), now: now).snapshot
        let badge = try XCTUnwrap(SymbolCache.image("wrench.fill", health: .normal))
        let clock = try XCTUnwrap(SymbolCache.image("clock", health: .warning))
        let calendar = try XCTUnwrap(SymbolCache.image("calendar", health: .critical))

        func check(_ reading: Snapshot, mode: BarMode, readings expected: [String], icons: [NSImage],
                   file: StaticString = #filePath, line: UInt = #line) {
            let segments = barSegments(reading, mode: mode, format: .percent, now: now)
            XCTAssertEqual(segments.map(\.text), expected, file: file, line: line)
            for channel in [BuildChannel.development, .release] {
                let title = attributedBar(segments, suffix: "", channel: channel)
                var images: [ObjectIdentifier] = []
                title.enumerateAttribute(.attachment, in: NSRange(location: 0, length: title.length)) { value, _, _ in
                    if let image = (value as? NSTextAttachment)?.image {
                        images.append(ObjectIdentifier(image))
                    }
                }
                let expectedImages = (channel == .development ? [badge] : []) + icons
                XCTAssertEqual(images, expectedImages.map(ObjectIdentifier.init), file: file, line: line)
            }
        }

        check(snapshot, mode: .session, readings: ["82%"], icons: [clock])
        check(snapshot, mode: .weekly, readings: ["96%"], icons: [calendar])
        check(snapshot, mode: .both, readings: ["82%", "96%"], icons: [clock, calendar])
        var weeklyOnly = snapshot
        weeklyOnly.session = nil
        check(weeklyOnly, mode: .session, readings: ["96%"], icons: [calendar])
        check(weeklyOnly, mode: .both, readings: ["96%"], icons: [calendar])
    }

    func testUnstartedSessionShowsZeroAlongsideFreshWeek() throws {
        let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(6 * 86_400))
        for inactive in ["null", #"{"utilization":0,"resets_at":null}"#] {
            let body = #"{"five_hour":\#(inactive),"seven_day":{"utilization":1,"resets_at":"\#(reset)"}}"#
            let reading = try ClaudeCodeUsageClient.decode(Data(body.utf8), now: now)
            let snapshot = reading.snapshot
            XCTAssertNil(snapshot.session)
            XCTAssertEqual(snapshot.sessionUtilization, 0, inactive)
            XCTAssertEqual(snapshot.weekly?.percent, 1)
            XCTAssertTrue(reading.unavailableUsage.isEmpty, inactive)

            let both = barSegments(snapshot, mode: .both, format: .percentTime, now: now)
            XCTAssertEqual(both.map(\.text), ["0%", "1%"])
            let session = barSegments(snapshot, mode: .session, format: .percentTime, now: now)
            XCTAssertEqual(session.map(\.text), ["0%"])
            let timeOnly = barSegments(snapshot, mode: .session, format: .time, now: now)
            XCTAssertEqual(timeOnly.map(\.text), ["Not started"])
        }

        let started = try ClaudeCodeUsageClient.decode(response(session: "0", weekly: "1"), now: now).snapshot
        XCTAssertFalse(started.sessionNotStarted)
        XCTAssertEqual(barSegments(started, mode: .session, format: .percentTime, now: now).map(\.text), ["0% · 1h 0m"])
    }

    func testPartialReadingsAndMalformedWindows() throws {
        let weeklyOnly = try ClaudeCodeUsageClient.decode(response(session: "null"), now: now).snapshot
        XCTAssertNil(weeklyOnly.session)
        XCTAssertNil(weeklyOnly.sessionUtilization)
        XCTAssertEqual(weeklyOnly.weekly?.percent, 47)
        for mode in BarMode.allCases {
            let segments = barSegments(weeklyOnly, mode: mode, format: .percent, now: now)
            XCTAssertEqual(segments.map(\.text), ["47%"])
        }
        XCTAssertThrowsError(try ClaudeCodeUsageClient.decode(response(session: "null", weekly: "null"), now: now))
        for value in ["-0.5", "1e300", "101", #""unknown""#] {
            let partial = try ClaudeCodeUsageClient.decode(response(session: value), now: now).snapshot
            XCTAssertNil(partial.session, value)
            XCTAssertNil(partial.sessionUtilization, value)
            XCTAssertNotNil(partial.weekly)
        }
        let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(86_400))
        for invalid in [#"{"utilization":1,"resets_at":null}"#,
                        #"{"utilization":0}"#,
                        #"{"utilization":0,"resets_at":"unknown"}"#] {
            let body = #"{"five_hour":\#(invalid),"seven_day":{"utilization":1,"resets_at":"\#(reset)"}}"#
            let partial = try ClaudeCodeUsageClient.decode(Data(body.utf8), now: now)
            XCTAssertNil(partial.snapshot.sessionUtilization, invalid)
            XCTAssertEqual(partial.unavailableUsage, [.session], invalid)
        }
        let ended = try ClaudeCodeUsageClient.decode(response(weeklyReset: now), now: now).snapshot
        XCTAssertNil(ended.weekly)
        XCTAssertNotNil(ended.session)
    }

    func testRateLimitedResponsePreservesServerDeadline() {
        XCTAssertThrowsError(try ClaudeCodeUsageClient.decode(response(), statusCode: 429, retryAfter: "600", now: now)) {
            let error = $0 as? FetchError
            XCTAssertEqual(error?.kind, .limited)
            XCTAssertEqual(error?.retryAt, self.now.addingTimeInterval(600))
        }
    }

    @MainActor func testPollKeepsEarlierDeadlineUnlessServerBackoffChanges() {
        let scheduler = PollScheduler {}
        defer { scheduler.suspend() }
        let start = DispatchTime.now()
        var idle = 0.0
        scheduler.idleFor = { idle }
        scheduler.reschedule(now: start, wallTime: now)
        XCTAssertEqual(scheduler.scheduledDeadline, start + .seconds(60))
        idle = 10 * 60
        scheduler.reschedule(now: start + .seconds(10), wallTime: now.addingTimeInterval(10))
        XCTAssertEqual(scheduler.scheduledDeadline, start + .seconds(60))
        scheduler.retryAt = { self.now.addingTimeInterval(600) }
        scheduler.reschedule(now: start + .seconds(10), wallTime: now.addingTimeInterval(10))
        XCTAssertEqual(scheduler.scheduledDeadline, start + .seconds(600))
        scheduler.canPoll = { false }
        scheduler.reschedule(now: start, wallTime: now)
        XCTAssertNil(scheduler.scheduledDeadline)
    }

    @MainActor func testWeeklyRolloverAndForecastAlert() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = ProjectionHistory(directory: directory)
        let nextReset = now.addingTimeInterval(7 * 86400)

        @discardableResult func record(_ hours: Double, _ used: Double, reset: Date) -> Snapshot {
            let window = UsageWindow(utilization: used, resetsAt: reset, status: "allowed")
            let snapshot = Snapshot(session: nil, weekly: window, fetchedAt: now.addingTimeInterval(hours * 3600))
            history.record(snapshot)
            return snapshot
        }
        func forecast(_ reading: Snapshot) -> Projection? {
            reading.weekly.flatMap { history.projection(for: $0, now: reading.fetchedAt) }
        }
        record(-30, 0.23, reset: now)
        record(-18, 0.33, reset: now)
        record(-6, 0.43, reset: now)
        let rollover = record(1, 0.03, reset: nextReset)
        let early = try XCTUnwrap(forecast(rollover))
        XCTAssertTrue(early.usesPriorWeek)
        XCTAssertEqual(early.projectedPercent, 142) // Starts at the new week's 3%.
        XCTAssertTrue(try XCTUnwrap(early.range).contains(early.projectedPercent))
        XCTAssertFalse(Notifier.shouldNotifyForecast(early, window: rollover.weekly,
                                                     observedAt: rollover.fetchedAt, lastAlert: nil))

        let matureReading = record(25, 0.25, reset: nextReset)
        let mature = try XCTUnwrap(forecast(matureReading))
        XCTAssertFalse(mature.usesPriorWeek)
        XCTAssertTrue(Notifier.shouldNotifyForecast(mature, window: matureReading.weekly,
                                                    observedAt: matureReading.fetchedAt, lastAlert: nil))
        XCTAssertFalse(Notifier.shouldNotifyForecast(mature, window: matureReading.weekly,
                                                     observedAt: matureReading.fetchedAt, lastAlert: nextReset))
        let replenished = record(26, 0.01, reset: nextReset)
        XCTAssertNil(forecast(replenished))

        history.clear()
        record(-60, 0.10, reset: now)
        record(-36, 0.50, reset: now)
        XCTAssertNil(forecast(record(1, 0.01, reset: nextReset)))
    }

    func testRetryDateFormatsAndAuthFailure() {
        let date = ClaudeCodeUsageClient.retryDate("Wed, 15 Jan 2031 12:00:00 GMT", now: now)
        XCTAssertNotNil(date)
        XCTAssertNil(ClaudeCodeUsageClient.retryDate("nan", now: now))
        XCTAssertNil(ClaudeCodeUsageClient.retryDate("-5", now: now))
        for (code, expected) in [(401, FetchError.Kind.expired), (403, .auth)] {
            XCTAssertThrowsError(try ClaudeCodeUsageClient.decode(response(), statusCode: code, now: now)) { error in
                XCTAssertEqual((error as? FetchError)?.kind, expected)
            }
        }
    }

    @MainActor func testProjectionDoesNotDriftAndExpires() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = ProjectionHistory(directory: directory)
        let reset = now.addingTimeInterval(7 * 86400)
        func reading(_ time: Date, _ usage: Double) -> Snapshot {
            Snapshot(session: nil, weekly: UsageWindow(utilization: usage, resetsAt: reset, status: "allowed"),
                     fetchedAt: time)
        }
        history.record(reading(now, 0))
        let observedAt = now.addingTimeInterval(86400)
        let latest = reading(observedAt, 0.4)
        history.record(latest)
        let weekly = try XCTUnwrap(latest.weekly)
        XCTAssertEqual(history.projection(for: weekly, now: observedAt)?.projectedPercent, 280)
        XCTAssertEqual(history.projection(for: weekly, now: observedAt.addingTimeInterval(120))?.projectedPercent, 280)
        XCTAssertNil(history.projection(for: weekly, now: observedAt.addingTimeInterval(301)))
        XCTAssertNil(history.projection(for: weekly, now: reset))
        // Unchanged readings still update freshness, even when no disk write is needed.
        history.record(reading(observedAt.addingTimeInterval(240), 0.4))
        XCTAssertNotNil(history.projection(for: weekly, now: observedAt.addingTimeInterval(400)))
        history.clear()
        XCTAssertNil(history.projection(for: weekly, now: observedAt.addingTimeInterval(400)))
    }
}
