import XCTest
@testable import ClawBar

final class ClaudeCodeUsageTests: XCTestCase {
    func testOneResponseSuppliesUsageAndResetInventory() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-30T12:00:00Z"))
        let body = """
            {"five_hour":{"utilization":47,"resets_at":"2026-11-30T13:00:00Z"},
             "seven_day":{"utilization":81,"resets_at":"2026-12-05T12:00:00.125Z"},
             "cedar_ember":{"eligible":true,"grants":[
               {"resets_left":2,"starts_at":"2026-11-29T00:00:00Z","ends_at":"2026-12-11T00:00:00Z","paused":false},
               {"resets_left":1,"starts_at":"2026-11-29T00:00:00Z","ends_at":null,"paused":true},
               {"resets_left":1,"starts_at":"2026-12-01T00:00:00Z","ends_at":null,"paused":false}
             ]}}
            """
        let reading = try ClaudeCodeUsageClient.decode(Data(body.utf8), now: date)
        XCTAssertEqual(reading.snapshot.session?.percent, 47)
        XCTAssertEqual(reading.snapshot.session?.resetsAt, date.addingTimeInterval(3600))
        XCTAssertEqual(reading.snapshot.weekly?.percent, 81)
        let available = try XCTUnwrap(reading.resetOffers).filter { $0.isAvailable(at: date) }
        XCTAssertEqual(available.reduce(0) { $0 + $1.remaining }, 2)
        let expiry = ISO8601DateFormatter().date(from: "2026-12-11T00:00:00Z")
        XCTAssertEqual(available.first?.expiresAt, expiry)
    }

    func testUnavailableInventoryIsDistinctFromNoOffers() throws {
        let windows = #""five_hour":null,"seven_day":null"#
        func decode(_ inventory: String) throws -> ClaudeCodeUsageClient.Reading {
            try ClaudeCodeUsageClient.decode(Data("{\(windows),\"cedar_ember\":\(inventory)}".utf8))
        }
        XCTAssertNil(try decode(#"{"eligible":false,"ineligible_reason":"unavailable","grants":[]}"#).resetOffers)
        XCTAssertEqual(try decode(#"{"eligible":false}"#).resetOffers?.count, 0)
        XCTAssertEqual(try decode(#"{"eligible":true,"grants":[]}"#).resetOffers?.count, 0)
        XCTAssertThrowsError(try ClaudeCodeUsageClient.decode(Data("{}".utf8)))
    }

    func testResetGrantsAcceptNullAndOmittedDates() throws {
        let clock = ISO8601DateFormatter()
        let now = try XCTUnwrap(clock.date(from: "2026-11-30T12:00:00Z"))
        let expiry = "2026-12-11T00:00:00Z"
        func decode(_ grants: String) throws -> [LimitResetOffer]? {
            let response = """
                {"five_hour":null,"seven_day":null,"cedar_ember":{"eligible":true,"grants":[\(grants)]}}
                """
            return try ClaudeCodeUsageClient.decode(Data(response.utf8), now: now).resetOffers
        }
        let offers = try XCTUnwrap(decode("""
            {"resets_left":1,"paused":false},
            {"resets_left":2,"starts_at":null,"ends_at":null,"paused":false},
            {"resets_left":3,"ends_at":"\(expiry)","paused":false}
            """))
        XCTAssertEqual(offers.count, 3)
        XCTAssertTrue(offers.allSatisfy { $0.isAvailable(at: now) })
        XCTAssertTrue(offers.allSatisfy { $0.startsAt == nil })
        XCTAssertNil(offers.first?.expiresAt)
        XCTAssertEqual(offers.last?.expiresAt, clock.date(from: expiry))
        XCTAssertNil(try decode(#"{"resets_left":1,"starts_at":"invalid","paused":false}"#))
        XCTAssertNil(try decode(#"{"resets_left":1,"starts_at":"2026-12-11T00:00:00Z","ends_at":"2026-12-10T00:00:00Z","paused":false}"#))
    }

    @MainActor func testUsageOnlyResponseKeepsPreviousOffersUntilConfirmedEmpty() async throws {
        typealias Client = ClaudeCodeUsageClient
        let fixture = try Fixture()
        defer { fixture.remove() }
        let checkedAt = Date()
        let credential = Client.CredentialIdentity(service: "claude-sign-in", accessToken: "fixture")
        let signedIn = Self.reading(at: checkedAt, credential: credential)
        var response = signedIn
        let model = AppModel(channel: .release, defaults: fixture.defaults, historyDirectory: fixture.directory,
                             signInToClaude: {}, fetchUsage: { _ in response }, removeLegacyStatusLine: {})
        let connected = await signInAndRefresh(model)
        XCTAssertTrue(connected)

        let reset = ISO8601DateFormatter().string(from: checkedAt.addingTimeInterval(86_400))
        let windows = """
            "five_hour":null,"seven_day":{"utilization":47,"resets_at":"\(reset)"}
            """
        let unavailableInventories = [
            "",
            #","cedar_ember":{"eligible":true,"grants":"unavailable"}"#,
            #","cedar_ember":{"eligible":false,"ineligible_reason":"unavailable","grants":[]}"#,
        ]
        for (index, inventory) in unavailableInventories.enumerated() {
            let now = checkedAt.addingTimeInterval(60 * Double(index + 1))
            response = try Client.decode(Data("{\(windows)\(inventory)}".utf8), now: now, credential: credential)
            await model.refresh()
            XCTAssertEqual(model.state, .ok)
            XCTAssertEqual(model.snapshot?.weekly?.percent, 47)
            XCTAssertEqual(model.snapshot?.fetchedAt, now)
            XCTAssertEqual(model.resetOffers?.first?.remaining, 1)
            XCTAssertEqual(model.staleResetOffersCheckedAt, checkedAt)
        }

        for inventory in [#"{"eligible":true,"grants":[]}"#, #"{"eligible":false,"grants":null}"#] {
            response = signedIn
            await model.refresh()
            XCTAssertEqual(model.resetOffers?.first?.remaining, 1)
            let confirmedEmpty = "{\(windows),\"cedar_ember\":\(inventory)}"
            response = try Client.decode(Data(confirmedEmpty.utf8), now: checkedAt.addingTimeInterval(240),
                                         credential: credential)
            await model.refresh()
            XCTAssertEqual(model.resetOffers?.isEmpty, true)
            XCTAssertNil(model.staleResetOffersCheckedAt)
        }

        response = signedIn
        await model.refresh()
        XCTAssertEqual(model.resetOffers?.first?.remaining, 1)
        let replacement = Client.CredentialIdentity(service: "claude-sign-in", accessToken: "replacement")
        response = try Client.decode(Data("{\(windows)}".utf8), now: checkedAt.addingTimeInterval(300),
                                     credential: replacement)
        await model.refresh()
        XCTAssertNil(model.resetOffers)
        XCTAssertNil(model.staleResetOffersCheckedAt)
    }

    func testResetOffersSurviveUsageWindowRollover() throws {
        let clock = ISO8601DateFormatter()
        let now = try XCTUnwrap(clock.date(from: "2026-12-01T00:00:00Z"))
        let response = """
            {"five_hour":null,"seven_day":{"utilization":12,"resets_at":"2026-11-30T23:59:59Z"},
             "cedar_ember":{"eligible":true,"grants":[
               {"resets_left":1,"starts_at":"2026-11-29T00:00:00Z","ends_at":"2026-12-11T00:00:00Z","paused":false}
             ]}}
            """
        let reading = try ClaudeCodeUsageClient.decode(Data(response.utf8), now: now)
        XCTAssertNil(reading.snapshot.session)
        XCTAssertNil(reading.snapshot.weekly)
        XCTAssertTrue(reading.unavailableUsage.isEmpty, "Explicitly inactive and ended windows must not use cached values.")
        XCTAssertEqual(reading.resetOffers?.first?.remaining, 1)
        XCTAssertEqual(reading.resetOffers?.first?.expiresAt, clock.date(from: "2026-12-11T00:00:00Z"))
    }

    @MainActor func testResetOnlyResponseRetainsSameCredentialsUsageUntilWindowEnds() async throws {
        typealias Client = ClaudeCodeUsageClient
        let fixture = try Fixture()
        defer { fixture.remove() }
        let checkedAt = Date()
        let reset = checkedAt.addingTimeInterval(3_600)
        let credential = Client.CredentialIdentity(service: "claude-sign-in", accessToken: "fixture")
        let signedIn = Self.reading(at: checkedAt, reset: reset, utilization: 0.47, credential: credential)
        var response = signedIn
        var now = checkedAt
        let model = AppModel(channel: .release, defaults: fixture.defaults, historyDirectory: fixture.directory,
                             signInToClaude: {}, fetchUsage: { _ in response }, clock: { now })
        _ = await signInAndRefresh(model)

        let dates = ISO8601DateFormatter()
        let body = """
            {"five_hour":null,"seven_day":{"utilization":"unavailable"},"cedar_ember":{"eligible":true,"grants":[
              {"resets_left":2,"starts_at":"\(dates.string(from: checkedAt))","ends_at":"\(dates.string(from: reset))","paused":false}
            ]}}
            """
        for delay in [60.0, 120] {
            now = checkedAt.addingTimeInterval(delay)
            response = try Client.decode(Data(body.utf8), now: now, credential: credential)
            XCTAssertEqual(response.unavailableUsage, [.weekly])
            await model.refresh()
            XCTAssertEqual(model.snapshot?.weekly?.percent, 47)
            XCTAssertEqual(model.staleUsageCheckedAt(.weekly), checkedAt)
            XCTAssertNil(model.weeklyProjection)
            XCTAssertEqual(model.resetOffers?.first?.remaining, 2)
            XCTAssertNil(model.staleResetOffersCheckedAt)
        }

        now = reset
        XCTAssertNil(model.snapshot?.weekly)
        XCTAssertFalse(model.hasCachedUsage)
        XCTAssertNil(model.staleUsageCheckedAt(.weekly))
    }

    @MainActor func testPartialResponseClearsOnlyTheConfirmedInactiveWindow() async throws {
        typealias Client = ClaudeCodeUsageClient
        let fixture = try Fixture()
        defer { fixture.remove() }
        let now = Date()
        let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(3_600))
        let credential = Client.CredentialIdentity(service: "claude-sign-in", accessToken: "fixture")
        let baseline = """
            {"five_hour":{"utilization":25,"resets_at":"\(reset)"},
             "seven_day":{"utilization":47,"resets_at":"\(reset)"}}
            """
        let initial = try Client.decode(Data(baseline.utf8), now: now, credential: credential)
        var response = initial
        let model = AppModel(channel: .release, defaults: fixture.defaults, historyDirectory: fixture.directory,
                             signInToClaude: {}, fetchUsage: { _ in response }, clock: { now })
        let connected = await signInAndRefresh(model)
        XCTAssertTrue(connected)

        let cases: [(cleared: UsageMeter, retained: UsageMeter, body: String)] = [
            (.session, .weekly, #"{"five_hour":null}"#),
            (.session, .weekly, #"{"five_hour":{"utilization":0,"resets_at":null}}"#),
            (.session, .weekly, #"{"five_hour":null,"seven_day":{"utilization":"unavailable"}}"#),
            (.weekly, .session, #"{"seven_day":null}"#),
        ]
        for (cleared, retained, body) in cases {
            response = initial
            await model.refresh()
            XCTAssertNotNil(model.snapshot?[keyPath: cleared.keyPath])
            response = try Client.decode(Data(body.utf8), now: now.addingTimeInterval(60), credential: credential)
            await model.refresh()
            XCTAssertEqual(model.state, .ok)
            XCTAssertNil(model.snapshot?[keyPath: cleared.keyPath])
            XCTAssertNil(model.staleUsageCheckedAt(cleared))
            XCTAssertEqual(model.snapshot?.sessionNotStarted, cleared == .session)
            XCTAssertEqual(model.snapshot?[keyPath: retained.keyPath], initial.snapshot[keyPath: retained.keyPath])
            XCTAssertEqual(model.staleUsageCheckedAt(retained), now)
        }
    }

    func testMigrationRemovesOnlyThePreviousClawBarStatusLine() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = LegacyClaudeCodeStatusLine(settings: root.appending(path: "settings.json"),
                                                directory: root.appending(path: "data"),
                                                executable: root.appending(path: "ClawBar Dev"))
        let previous = LegacyClaudeCodeStatusLine(settings: legacy.settings, directory: legacy.directory,
            executable: root.appending(path: "Victor's old folder/ClawBar Dev.app/Contents/MacOS/ClawBar"))
        func write(statusLine: String) throws {
            let settings: [String: Any] = ["theme": "dark", "statusLine": ["type": "command", "command": statusLine]]
            try JSONSerialization.data(withJSONObject: settings).write(to: legacy.settings)
        }
        for custom in ["custom status command", previous.command + " && echo custom", "exec " + previous.command] {
            try write(statusLine: custom)
            let original = try Data(contentsOf: legacy.settings)
            try legacy.removeIfInstalled()
            XCTAssertEqual(try Data(contentsOf: legacy.settings), original)
        }

        for owned in [legacy.command, previous.command] {
            try write(statusLine: owned)
            try legacy.removeIfInstalled()
            let remaining = try JSONSerialization.jsonObject(with: Data(contentsOf: legacy.settings)) as? [String: String]
            XCTAssertEqual(remaining, ["theme": "dark"])
        }
    }

    @MainActor func testUpgradeReconnectsSilentlyAndRetriesLegacyCleanup() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.defaults.set(true, forKey: "showsLimitResetOffers")
        fixture.defaults.set(true, forKey: "devRemovedLegacyStatusLine")
        fixture.defaults.set("weekly", forKey: "barMode")
        var interactions: [Bool] = []
        var cleanupAttempts = 0
        func launch() -> AppModel {
            AppModel(channel: .development, defaults: fixture.defaults, historyDirectory: fixture.directory,
                     signInToClaude: {}, fetchUsage: { interactive in
                interactions.append(interactive)
                return Self.reading(at: Date())
            }, removeLegacyStatusLine: {
                cleanupAttempts += 1
                if cleanupAttempts == 1 { throw CocoaError(.fileWriteNoPermission) }
            })
        }

        let upgrade = launch()
        XCTAssertTrue(upgrade.needsUsageSetup)
        await upgrade.refresh()
        XCTAssertTrue(interactions.isEmpty)
        let connected = await signInAndRefresh(upgrade)
        XCTAssertTrue(connected)
        XCTAssertFalse(upgrade.needsUsageSetup)
        XCTAssertEqual(cleanupAttempts, 1)

        let restart = launch()
        XCTAssertFalse(restart.needsUsageSetup)
        await restart.refresh()
        XCTAssertEqual(restart.resetOffers?.first?.remaining, 1)
        XCTAssertEqual(cleanupAttempts, 2)
        await launch().refresh()
        XCTAssertEqual(cleanupAttempts, 2)
        XCTAssertEqual(interactions, [true, false, false])
        XCTAssertEqual(fixture.defaults.string(forKey: "barMode"), "weekly")
    }

    @MainActor func testUpgradeFromBorrowedCredentialRequiresSignInAndRemembersIt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.defaults.set("weekly", forKey: "barMode")
        fixture.defaults.set(37, forKey: "popoverHotKeyCode")
        // What the build that borrowed Claude Code's Keychain item left behind. That
        // approval says nothing about ClawBar's own sign-in, so it must not count.
        fixture.defaults.set(true, forKey: "usesClaudeCodeCredential")
        fixture.defaults.set("Claude Code-credentials", forKey: "usesClaudeCodeCredential.service")
        let now = Date()
        let expiry = now.addingTimeInterval(86_400)
        var allowAccess = false
        var ownSignIn = ClaudeSession.SavedSignIn.missing
        var reads: [Bool] = []
        func launch() -> AppModel {
            AppModel(channel: .release, defaults: fixture.defaults, historyDirectory: fixture.directory,
                     savedSignIn: { ownSignIn },
                     signInToClaude: {
                guard allowAccess else { throw FetchError(kind: .auth, message: "The sign-in was declined.") }
                ownSignIn = .active
            }, fetchUsage: { interactive in
                reads.append(interactive)
                return Self.reading(at: now, reset: expiry)
            }, removeLegacyStatusLine: { XCTFail("Dev-only hook cleanup ran in release") })
        }

        let upgraded = launch()
        let recovered = try await upgraded.restoreSavedSignIn()
        XCTAssertFalse(recovered)
        XCTAssertTrue(upgraded.needsUsageSetup)
        XCTAssertTrue(fixture.defaults.bool(forKey: "usesClaudeCodeCredential"))
        XCTAssertEqual(fixture.defaults.string(forKey: "usesClaudeCodeCredential.service"), "Claude Code-credentials")
        await upgraded.refresh()
        XCTAssertTrue(reads.isEmpty)
        let denied = await upgraded.signIn()
        XCTAssertFalse(denied)
        XCTAssertTrue(upgraded.needsUsageSetup)
        XCTAssertFalse(fixture.defaults.bool(forKey: "signedInWithClaude"))
        XCTAssertTrue(reads.isEmpty)

        allowAccess = true
        let connected = await signInAndRefresh(upgraded)
        XCTAssertTrue(connected)
        XCTAssertEqual(upgraded.resetOffers?.first?.remaining, 1)
        XCTAssertEqual(upgraded.resetOffers?.first?.expiresAt, expiry)
        let restarted = launch()
        try await restarted.restoreSavedSignIn()
        XCTAssertFalse(restarted.needsUsageSetup)
        await restarted.refresh()
        XCTAssertEqual(restarted.resetOffers?.first?.expiresAt, expiry)
        XCTAssertEqual(reads, [true, false])
        XCTAssertTrue(fixture.defaults.bool(forKey: "usesClaudeCodeCredential"))
        XCTAssertEqual(fixture.defaults.string(forKey: "usesClaudeCodeCredential.service"), "Claude Code-credentials")
        XCTAssertEqual(fixture.defaults.string(forKey: "barMode"), "weekly")
        XCTAssertEqual(fixture.defaults.integer(forKey: "popoverHotKeyCode"), 37)
    }

    @MainActor func testSavedSignInCheckCanRetryAfterAKeychainError() async throws {
        for wasSignedIn in [false, true] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            fixture.defaults.set(wasSignedIn, forKey: "signedInWithClaude")
            var keychainAvailable = false
            let model = AppModel(channel: .release, defaults: fixture.defaults, historyDirectory: fixture.directory,
                                 savedSignIn: {
                if !keychainAvailable { throw CocoaError(.fileReadNoPermission) }
                return .active
            }, signInToClaude: { XCTFail("Checking Keychain must not open the browser") })

            do {
                try await model.restoreSavedSignIn()
                XCTFail("The Keychain read should fail")
            } catch is CocoaError {
            }
            XCTAssertEqual(model.isSignedIn, wasSignedIn)
            XCTAssertEqual(fixture.defaults.bool(forKey: "signedInWithClaude"), wasSignedIn)
            XCTAssertNotNil(model.connectionMessage)

            keychainAvailable = true
            let restored = try await model.restoreSavedSignIn()
            XCTAssertEqual(restored, !wasSignedIn)
            XCTAssertFalse(model.needsUsageSetup)
            XCTAssertNil(model.connectionMessage)
        }
    }

    @MainActor func testRateLimitForAReplacementCredentialDiscardsPreviousOffers() async throws {
        typealias Client = ClaudeCodeUsageClient
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = Client.CredentialIdentity(service: "claude-sign-in", accessToken: "original")
        let replacement = Client.CredentialIdentity(service: "claude-sign-in", accessToken: "replacement")
        var now = Date()
        var failureCredential: Client.CredentialIdentity?
        let model = AppModel(channel: .release, defaults: fixture.defaults, historyDirectory: fixture.directory,
                             signInToClaude: {}, fetchUsage: { _ in
            if let failureCredential {
                return try Client.decode(Data(), statusCode: 429, retryAfter: "600", now: now,
                                         credential: failureCredential)
            }
            return Self.reading(at: now, credential: original)
        }, clock: { now })
        _ = await signInAndRefresh(model)
        failureCredential = original
        await model.refresh()
        XCTAssertEqual(model.resetOffers?.first?.remaining, 1)

        now = try XCTUnwrap(model.retryAt)
        failureCredential = replacement
        await model.refresh()
        XCTAssertNil(model.snapshot)
        XCTAssertNil(model.resetOffers)
        XCTAssertEqual(model.serverRetryAt, now.addingTimeInterval(600))
        for status in [429, 503, 200] {
            XCTAssertThrowsError(try Client.decode(Data(), statusCode: status, now: now, credential: replacement)) {
                XCTAssertEqual(($0 as? FetchError)?.credential, replacement)
            }
        }
    }

    @MainActor func testExpiryKeepsOnlyTheSameCredentialsLastReadingAndRecoversSilently() async throws {
        typealias Client = ClaudeCodeUsageClient
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = Client.CredentialIdentity(service: "claude-sign-in", accessToken: "first-fixture")
        let renewed = Client.CredentialIdentity(service: "claude-sign-in", accessToken: "renewed-fixture")
        let checkedAt = Date()
        var clock = checkedAt
        var current = first
        var expired = false
        var requests: [Bool] = []
        let model = AppModel(channel: .release, defaults: fixture.defaults, historyDirectory: fixture.directory,
                             signInToClaude: {}, fetchUsage: { interactive in
            requests.append(interactive)
            if expired { throw FetchError(kind: .expired, message: "Sign-in expired", credential: current) }
            return Self.reading(at: clock, credential: current)
        }, clock: { clock })

        _ = await signInAndRefresh(model)
        expired = true
        await model.refresh()
        XCTAssertEqual(model.state, .needsAuth)
        XCTAssertEqual(model.resetOffers?.first?.remaining, 1)
        XCTAssertEqual(model.staleResetOffersCheckedAt, checkedAt)

        clock = try XCTUnwrap(model.retryAt)
        current = renewed
        await model.refresh()
        XCTAssertNil(model.resetOffers, "An expired replacement credential cannot reuse the old offer inventory.")

        clock = try XCTUnwrap(model.retryAt)
        expired = false
        await model.refresh()
        XCTAssertEqual(model.state, .ok)
        XCTAssertEqual(model.resetOffers?.first?.remaining, 1)
        XCTAssertNil(model.staleResetOffersCheckedAt)
        XCTAssertEqual(requests, [true, false, false, false])
    }

    @MainActor func testManualRecoveryBypassesOnlyLocalSignInBackoff() async throws {
        typealias Client = ClaudeCodeUsageClient
        let fixture = try Fixture()
        defer { fixture.remove() }
        let credential = Client.CredentialIdentity(service: "claude-sign-in", accessToken: "fixture")
        var now = Date()
        var expired = false
        var serverDeadline: Date?
        var requests: [Bool] = []
        let model = AppModel(channel: .release, defaults: fixture.defaults, historyDirectory: fixture.directory,
                             signInToClaude: {}, fetchUsage: { interactive in
            requests.append(interactive)
            if expired {
                throw FetchError(kind: .expired, message: "Sign-in expired", retryAt: serverDeadline, credential: credential)
            }
            return Self.reading(at: now, credential: credential)
        }, clock: { now })
        _ = await signInAndRefresh(model)
        expired = true
        await model.refresh()
        XCTAssertGreaterThan(try XCTUnwrap(model.retryAt), now)
        XCTAssertNil(model.manualRefreshAt)
        expired = false
        await model.refresh(onDemand: true)
        XCTAssertEqual(model.state, .ok)

        expired = true
        serverDeadline = now.addingTimeInterval(15)
        await model.refresh()
        XCTAssertEqual(model.manualRefreshAt, serverDeadline)
        expired = false
        await model.refresh(onDemand: true)
        XCTAssertEqual(requests, [true, false, false, false])
        now = try XCTUnwrap(serverDeadline)
        XCTAssertGreaterThan(try XCTUnwrap(model.retryAt), now)
        await model.refresh(onDemand: true)
        XCTAssertEqual(model.state, .ok)
        XCTAssertEqual(requests, [true, false, false, false, false])
    }

    func testUsageCreditsCanAppearWithoutInventingAResetDate() throws {
        let payload = #"{"five_hour":null,"seven_day":null,"extra_usage":{"is_enabled":true,"utilization":23.5}}"#
        let reading = try ClaudeCodeUsageClient.decode(Data(payload.utf8))
        let credits = try XCTUnwrap(reading.snapshot.credits)
        XCTAssertEqual(credits.utilization, 0.235, accuracy: 0.001)
        XCTAssertNil(credits.resetsAt)
    }

    @MainActor func testTransientFailuresKeepLastKnownResetOffers() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let now = Date()
        var clock = now
        var error: Error?
        let model = AppModel(defaults: fixture.defaults, historyDirectory: fixture.directory,
                             signInToClaude: {}, fetchUsage: { _ in
            if let error { throw error }
            return Self.reading(at: now)
        }, removeLegacyStatusLine: {}, clock: { clock })
        _ = await signInAndRefresh(model)
        XCTAssertNil(model.staleResetOffersCheckedAt)

        for failure in [FetchError(kind: .limited, message: "429"), FetchError(kind: .other, message: "503"),
                        URLError(.timedOut)] as [Error] {
            error = failure
            await model.refresh()
            XCTAssertEqual(model.snapshot?.fetchedAt, now)
            XCTAssertEqual(model.resetOffers?.first?.remaining, 1)
            XCTAssertEqual(model.staleResetOffersCheckedAt, now)
            if let retryAt = model.retryAt { clock = retryAt }
        }

        error = nil
        await model.refresh()
        XCTAssertNil(model.staleResetOffersCheckedAt)
        error = FetchError(kind: .auth, message: "Expired")
        await model.refresh()
        XCTAssertNil(model.resetOffers)
    }

    @MainActor func testConnectHonorsServerDeadlineButCanBypassLocalBackoff() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var now = Date()
        let deadline = now.addingTimeInterval(20)
        var attempts = 0
        let model = AppModel(defaults: fixture.defaults, historyDirectory: fixture.directory, signInToClaude: {
            attempts += 1
            if attempts == 1 {
                throw FetchError(kind: .limited, message: "429", retryAt: deadline)
            }
            if attempts == 2 { throw FetchError(kind: .auth, message: "The sign-in was declined.") }
        }, fetchUsage: { _ in
            return Self.reading(at: now)
        }, removeLegacyStatusLine: {}, clock: { now })

        let limited = await model.signIn()
        XCTAssertFalse(limited)
        XCTAssertEqual(model.serverRetryAt, deadline)
        let blocked = await model.signIn()
        XCTAssertFalse(blocked)
        XCTAssertEqual(attempts, 1)

        now = deadline
        let denied = await model.signIn()
        XCTAssertFalse(denied)
        XCTAssertEqual(attempts, 2)
        XCTAssertGreaterThan(try XCTUnwrap(model.retryAt), now)
        let recovered = await model.signIn()
        XCTAssertTrue(recovered)
        XCTAssertEqual(attempts, 3)
        XCTAssertNil(model.serverRetryAt)
    }

    @MainActor func testFirstUsageFailureKeepsTheSignInAndRetriesWithoutTheBrowser() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var now = Date()
        let deadline = now.addingTimeInterval(90)
        var approvals = 0
        var checks: [Bool] = []
        func launch() -> AppModel {
            AppModel(channel: .release, defaults: fixture.defaults, historyDirectory: fixture.directory,
                     signInToClaude: { approvals += 1 }, fetchUsage: { recheckCLIVersion in
                checks.append(recheckCLIVersion)
                if checks.count == 1 {
                    throw FetchError(kind: .limited, message: "429", retryAt: deadline)
                }
                return Self.reading(at: now)
            }, clock: { now })
        }

        let model = launch()
        let connected = await model.signIn()
        XCTAssertTrue(connected)
        XCTAssertFalse(model.needsUsageSetup)
        XCTAssertFalse(model.isSigningIn)
        XCTAssertEqual(model.state, .loading)
        XCTAssertTrue(checks.isEmpty, "Setup can close before the first usage check starts.")
        XCTAssertTrue(model.canPoll)
        XCTAssertTrue(fixture.defaults.bool(forKey: "signedInWithClaude"))
        await model.refresh(recheckCLIVersion: true)
        XCTAssertEqual(model.state, .failed("429"))
        XCTAssertEqual(model.retryAt, deadline)
        await model.refresh()
        XCTAssertEqual(checks, [true])

        now = deadline
        await model.refresh()
        XCTAssertEqual(model.state, .ok)
        XCTAssertEqual(model.resetOffers?.first?.remaining, 1)

        let restarted = launch()
        XCTAssertFalse(restarted.needsUsageSetup)
        await restarted.refresh()
        XCTAssertEqual(restarted.state, .ok)
        XCTAssertEqual(approvals, 1)
        XCTAssertEqual(checks, [true, false, false])
    }

    @MainActor func testSignOutOnlyClearsTheConnectionAfterKeychainDeletionSucceeds() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let response = Self.reading(at: Date())
        var deletionAttempts = 0
        var notificationClears = 0
        let notifier = Notifier(defaults: fixture.defaults, removeDeliveredNotifications: { notificationClears += 1 })
        let model = AppModel(channel: .release, defaults: fixture.defaults, historyDirectory: fixture.directory,
                             signInToClaude: {}, fetchUsage: { _ in response }, signOutOfClaude: {
            deletionAttempts += 1
            if deletionAttempts == 1 { throw CocoaError(.fileWriteNoPermission) }
        }, notifier: notifier)
        let connected = await signInAndRefresh(model)
        XCTAssertTrue(connected)

        await model.disconnect()
        XCTAssertTrue(model.isSignedIn)
        XCTAssertTrue(fixture.defaults.bool(forKey: "signedInWithClaude"))
        XCTAssertEqual(model.snapshot, response.snapshot)
        XCTAssertFalse(model.isSigningOut)
        XCTAssertNotNil(model.signOutMessage)
        XCTAssertEqual(notificationClears, 0)

        await model.disconnect()
        XCTAssertEqual(deletionAttempts, 2)
        XCTAssertFalse(model.isSignedIn)
        XCTAssertTrue(model.needsUsageSetup)
        XCTAssertFalse(fixture.defaults.bool(forKey: "signedInWithClaude"))
        XCTAssertFalse(model.canPoll)
        XCTAssertNil(model.snapshot)
        XCTAssertNil(model.signOutMessage)
        XCTAssertEqual(notificationClears, 1)
    }

    @MainActor func testClosingSetupDoesNotSaveALateApproval() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (attempts, started) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        var shouldSuspend = true
        let model = AppModel(channel: .release, defaults: fixture.defaults, historyDirectory: fixture.directory,
                             signInToClaude: {
            if shouldSuspend { await withCheckedContinuation { started.yield($0) } }
            try Task.checkCancellation()
        }, fetchUsage: { _ in
            Self.reading(at: Date())
        }, removeLegacyStatusLine: {})
        let connection = Task {
            let connected = await model.signIn()
            started.finish()
            return connected
        }
        var iterator = attempts.makeAsyncIterator()
        let pending = await iterator.next()
        let reply = try XCTUnwrap(pending)
        connection.cancel()
        reply.resume()
        let connected = await connection.value

        XCTAssertFalse(connected)
        XCTAssertTrue(model.needsUsageSetup)
        XCTAssertFalse(model.isRefreshing)
        XCTAssertNil(model.snapshot)
        XCTAssertFalse(fixture.defaults.bool(forKey: "signedInWithClaude"))

        shouldSuspend = false
        let reconnected = await model.signIn()
        XCTAssertTrue(reconnected)
    }

    @MainActor func testWakeRefreshSurvivesCancelledReconnect() async throws {
        typealias Client = ClaudeCodeUsageClient
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.defaults.set(true, forKey: "signedInWithClaude")
        let credential = Client.CredentialIdentity(service: "claude-sign-in", accessToken: "fixture")
        let response = Self.reading(at: Date(), credential: credential)
        let (attempts, started) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let silentRead = expectation(description: "The queued wake performs a silent read")
        var interactions: [Bool] = []
        let model = AppModel(channel: .release, defaults: fixture.defaults, historyDirectory: fixture.directory,
                             signInToClaude: {
            await withCheckedContinuation { started.yield($0) }
            try Task.checkCancellation()
        }, fetchUsage: { interactive in
            interactions.append(interactive)
            silentRead.fulfill()
            return response
        })
        let connection = Task {
            let connected = await model.signIn()
            started.finish()
            return connected
        }
        var iterator = attempts.makeAsyncIterator()
        let pending = await iterator.next()
        let reply = try XCTUnwrap(pending)
        XCTAssertTrue(model.isSigningIn)
        XCTAssertFalse(model.isRefreshing)
        await model.refresh(queueIfBusy: true)
        connection.cancel()
        reply.resume()
        let connected = await connection.value
        XCTAssertFalse(connected)
        await fulfillment(of: [silentRead], timeout: 2)
        XCTAssertEqual(interactions, [false])
        XCTAssertEqual(model.snapshot, response.snapshot)
    }

    @MainActor func testQueuedRefreshKeepsTheExplicitVersionRecheck() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.defaults.set(true, forKey: "signedInWithClaude")
        let (requests, started) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        var rechecks: [Bool] = []
        let model = AppModel(channel: .release, defaults: fixture.defaults, historyDirectory: fixture.directory,
                             fetchUsage: { recheck in
            rechecks.append(recheck)
            if rechecks.count == 1 { await withCheckedContinuation { started.yield($0) } }
            return Self.reading(at: Date())
        })
        let poll = Task {
            defer { started.finish() }
            await model.refresh()
        }
        var iterator = requests.makeAsyncIterator()
        let pending = await iterator.next()
        let finish = try XCTUnwrap(pending)
        await model.refresh(queueIfBusy: true, recheckCLIVersion: true)
        await model.refresh(queueIfBusy: true)
        finish.resume()
        await poll.value

        XCTAssertEqual(rechecks, [false, true])
    }

    @MainActor func testThresholdAlertRetriesAfterAuthorizationAndLatchesOnAcceptance() async throws {
        typealias Client = ClaudeCodeUsageClient
        let fixture = try Fixture()
        defer { fixture.remove() }
        let credential = Client.CredentialIdentity(service: "claude-sign-in", accessToken: "fixture")
        let snapshot = Self.reading(at: Date(), utilization: 0.81).snapshot
        var authorized = false
        var attempts: [String] = []
        let notifier = Notifier(defaults: fixture.defaults, thresholdAlertsEnabled: { true }, submitNotification: { request, _ in
            attempts.append(request.content.title)
            return authorized
        })

        XCTAssertEqual(notifier.evaluate(snapshot, credential: credential), ["weekly/80"])
        XCTAssertEqual(notifier.evaluate(snapshot, credential: credential), [], "Coalesce an in-flight alert.")
        let rejectedIDs = await notifier.waitForThresholdDelivery()
        XCTAssertTrue(rejectedIDs.isEmpty)
        XCTAssertEqual(attempts, ["Weekly limit at 81%"])

        authorized = true
        await notifier.retryThresholdAlertsAfterAuthorization()
        let acceptedIDs = await notifier.waitForThresholdDelivery()
        XCTAssertEqual(acceptedIDs.count, 1)
        XCTAssertEqual(attempts, ["Weekly limit at 81%", "Weekly limit at 81%"])

        XCTAssertEqual(notifier.evaluate(snapshot, credential: credential), [], "An accepted alert is latched.")
        await notifier.retryThresholdAlertsAfterAuthorization()
        await notifier.waitForThresholdDelivery()
        XCTAssertEqual(attempts.count, 2)
    }

    @MainActor func testDisablingThresholdAlertsDiscardsPendingAttemptsWithoutLatching() async throws {
        typealias Client = ClaudeCodeUsageClient
        let credential = Client.CredentialIdentity(service: "claude-sign-in", accessToken: "fixture")
        let snapshot = Self.reading(at: Date(), utilization: 0.81).snapshot
        let (deliveries, started) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        var enabled = true
        var pauseBeforeSubmission = true
        var submissions = 0
        let notifier = Notifier(thresholdAlertsEnabled: { enabled }, submitNotification: { _, shouldSubmit in
            if pauseBeforeSubmission {
                await withCheckedContinuation { started.yield($0) }
            }
            guard shouldSubmit() else { return false }
            submissions += 1
            return true
        })

        XCTAssertEqual(notifier.evaluate(snapshot, credential: credential), ["weekly/80"])
        enabled = false
        let disabledWhileQueued = await notifier.waitForThresholdDelivery()
        XCTAssertTrue(disabledWhileQueued.isEmpty)

        enabled = true
        XCTAssertEqual(notifier.evaluate(snapshot, credential: credential), ["weekly/80"])
        var iterator = deliveries.makeAsyncIterator()
        let pending = await iterator.next()
        let resume = try XCTUnwrap(pending)
        enabled = false
        resume.resume()
        let disabledDuringSubmission = await notifier.waitForThresholdDelivery()
        XCTAssertTrue(disabledDuringSubmission.isEmpty)
        XCTAssertEqual(submissions, 0)

        enabled = true
        pauseBeforeSubmission = false
        XCTAssertEqual(notifier.evaluate(snapshot, credential: credential), ["weekly/80"])
        let accepted = await notifier.waitForThresholdDelivery()
        XCTAssertEqual(accepted.count, 1)
        XCTAssertEqual(submissions, 1)
        XCTAssertEqual(notifier.evaluate(snapshot, credential: credential), [])
    }

    @MainActor func testUsageDropWhileAlertsAreOffRearmsTheThreshold() {
        let credential = ClaudeCodeUsageClient.CredentialIdentity(service: "fixture", accessToken: "fixture")
        let now = Date()
        let aboveThreshold = Self.reading(at: now, utilization: 0.81).snapshot
        let belowLatch = Self.reading(at: now, utilization: 0.74).snapshot
        var enabled = true
        let notifier = Notifier(thresholdAlertsEnabled: { enabled })

        XCTAssertEqual(notifier.evaluate(aboveThreshold, credential: credential, deliver: false), ["weekly/80"])
        enabled = false
        XCTAssertEqual(notifier.evaluate(aboveThreshold, credential: credential, deliver: false), [])
        enabled = true
        XCTAssertEqual(notifier.evaluate(aboveThreshold, credential: credential, deliver: false), [])

        enabled = false
        XCTAssertEqual(notifier.evaluate(belowLatch, credential: credential, deliver: false), [])
        enabled = true
        XCTAssertEqual(notifier.evaluate(aboveThreshold, credential: credential, deliver: false), ["weekly/80"])
    }

    @MainActor func testPopoverAcknowledgesPendingThresholdWithoutReposting() async throws {
        typealias Client = ClaudeCodeUsageClient
        let credential = Client.CredentialIdentity(service: "claude-sign-in", accessToken: "fixture")
        let now = Date()
        let warned = Self.reading(at: now, utilization: 0.81).snapshot
        let critical = Self.reading(at: now, utilization: 0.96).snapshot
        let belowCritical = Self.reading(at: now, utilization: 0.89).snapshot
        let (deliveries, started) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let pendingCancelled = expectation(description: "The pending warning was cancelled before delivery")
        var shouldPause = false
        var submittedTitles: [String] = []
        let notifier = Notifier(thresholdAlertsEnabled: { true }, submitNotification: { request, shouldSubmit in
            if shouldPause {
                await withCheckedContinuation { started.yield($0) }
                XCTAssertFalse(shouldSubmit())
                pendingCancelled.fulfill()
                return false
            }
            guard shouldSubmit() else { return false }
            submittedTitles.append(request.content.title)
            return true
        })

        XCTAssertEqual(notifier.evaluate(warned, credential: credential), ["weekly/80"])
        let accepted = await notifier.waitForThresholdDelivery()
        XCTAssertEqual(accepted.count, 1)
        shouldPause = true
        XCTAssertEqual(notifier.evaluate(critical, credential: credential), ["weekly/95"])
        var iterator = deliveries.makeAsyncIterator()
        let pending = await iterator.next()
        let resume = try XCTUnwrap(pending)
        notifier.acknowledgeAlerts(in: critical, weeklyProjection: nil)
        resume.resume()
        await fulfillment(of: [pendingCancelled], timeout: 2)
        XCTAssertEqual(submittedTitles, ["Weekly limit at 81%"])
        XCTAssertEqual(notifier.evaluate(critical, credential: credential), [])

        shouldPause = false
        XCTAssertEqual(notifier.evaluate(belowCritical, credential: credential), [])
        XCTAssertEqual(notifier.evaluate(critical, credential: credential), ["weekly/95"])
        let nextCrossing = await notifier.waitForThresholdDelivery()
        XCTAssertEqual(nextCrossing.count, 1)
        XCTAssertEqual(submittedTitles, ["Weekly limit at 81%", "Weekly limit at 96%"])
    }

    @MainActor func testPopoverBelowPendingThresholdCancelsWithoutAcknowledgingIt() async throws {
        let credential = ClaudeCodeUsageClient.CredentialIdentity(service: "fixture", accessToken: "fixture")
        let now = Date()
        let belowThreshold = Self.reading(at: now, utilization: 0.92).snapshot
        let aboveThreshold = Self.reading(at: now, utilization: 0.96).snapshot
        let (deliveries, started) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        defer { started.finish() }
        let cancelled = expectation(description: "The stale 95% warning was cancelled")
        var pause = false
        let notifier = Notifier(thresholdAlertsEnabled: { true }, submitNotification: { _, shouldSubmit in
            if pause {
                await withCheckedContinuation { started.yield($0) }
                let allowed = shouldSubmit()
                XCTAssertFalse(allowed)
                cancelled.fulfill()
                return allowed
            }
            return shouldSubmit()
        })

        XCTAssertEqual(notifier.evaluate(belowThreshold, credential: credential), ["weekly/80"])
        await notifier.waitForThresholdDelivery()
        pause = true
        XCTAssertEqual(notifier.evaluate(aboveThreshold, credential: credential), ["weekly/95"])
        var iterator = deliveries.makeAsyncIterator()
        let pending = await iterator.next()
        let resume = try XCTUnwrap(pending)
        XCTAssertEqual(notifier.evaluate(belowThreshold, credential: credential), [])
        notifier.acknowledgeAlerts(in: belowThreshold, weeklyProjection: nil)
        resume.resume()
        await fulfillment(of: [cancelled], timeout: 2)

        pause = false
        XCTAssertEqual(notifier.evaluate(aboveThreshold, credential: credential), ["weekly/95"])
        let accepted = await notifier.waitForThresholdDelivery()
        XCTAssertEqual(accepted.count, 1)
    }

    @MainActor func testPendingThresholdCannotSubmitAfterItsWindowEnds() async throws {
        let credential = ClaudeCodeUsageClient.CredentialIdentity(service: "fixture", accessToken: "fixture")
        var now = Date()
        let reset = now.addingTimeInterval(60)
        let snapshot = Self.reading(at: now, reset: reset, utilization: 0.81).snapshot
        let (deliveries, started) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        defer { started.finish() }
        var pause = true
        let notifier = Notifier(thresholdAlertsEnabled: { true }, clock: { now }, submitNotification: { _, shouldSubmit in
            if pause {
                await withCheckedContinuation { started.yield($0) }
            }
            return shouldSubmit()
        })

        XCTAssertEqual(notifier.evaluate(snapshot, credential: credential), ["weekly/80"])
        var iterator = deliveries.makeAsyncIterator()
        let pending = await iterator.next()
        let resume = try XCTUnwrap(pending)
        now = reset
        resume.resume()
        let expired = await notifier.waitForThresholdDelivery()
        XCTAssertTrue(expired.isEmpty)

        pause = false
        let newWindow = Self.reading(at: now, utilization: 0.81).snapshot
        XCTAssertEqual(notifier.evaluate(newWindow, credential: credential), ["weekly/80"])
        let accepted = await notifier.waitForThresholdDelivery()
        XCTAssertEqual(accepted.count, 1)
    }

    @MainActor func testPopoverAcknowledgesPendingForecastForTheDisplayedWindow() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let preferences = Preferences.shared
        let forecastAlertsWereEnabled = preferences.weeklyForecastAlerts
        defer { preferences.weeklyForecastAlerts = forecastAlertsWereEnabled }
        preferences.weeklyForecastAlerts = true
        let notifier = Notifier(defaults: fixture.defaults)
        notifier.useForecastAccount("fixture")
        let now = Date()
        let snapshot = Self.reading(at: now, utilization: 0.70).snapshot
        let forecast = Projection(ratePerDay: 45, projectedPercent: 115, daysRemaining: 1,
                                  outlook: .willRunOut, limitReachedAt: now.addingTimeInterval(57_600))
        let unrelated = Self.reading(at: now, reset: now.addingTimeInterval(3_600), utilization: 0.70).snapshot
        let key = "lastWeeklyForecastAlert.fixture"

        notifier.evaluateWeeklyForecast(forecast, snapshot: snapshot)
        notifier.acknowledgeAlerts(in: unrelated, weeklyProjection: forecast)
        XCTAssertNil(fixture.defaults.object(forKey: key))
        notifier.acknowledgeAlerts(in: snapshot, weeklyProjection: forecast)
        XCTAssertEqual(fixture.defaults.object(forKey: key) as? Date, snapshot.weekly?.resetsAt)
    }

    @MainActor func testLatestForecastCancelsAnObsoleteWarning() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let preferences = Preferences.shared
        let previouslyEnabled = preferences.weeklyForecastAlerts
        defer { preferences.weeklyForecastAlerts = previouslyEnabled }
        preferences.weeklyForecastAlerts = true
        let now = Date()
        let snapshot = Self.reading(at: now, utilization: 0.70).snapshot
        let high = Projection(ratePerDay: 45, projectedPercent: 115, daysRemaining: 1,
                              outlook: .willRunOut, limitReachedAt: nil)
        let low = Projection(ratePerDay: 10, projectedPercent: 80, daysRemaining: 1,
                             outlook: .onTrack, limitReachedAt: nil)
        let next = Projection(ratePerDay: 37, projectedPercent: 107, daysRemaining: 1,
                              outlook: .willRunOut, limitReachedAt: nil)
        let (deliveries, started) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        defer { started.finish() }
        let cancelled = expectation(description: "The obsolete forecast cannot submit")
        let accepted = expectation(description: "The next eligible forecast can submit")
        var submittedTitles: [String] = []
        let notifier = Notifier(defaults: fixture.defaults, submitNotification: { request, shouldSubmit in
            if request.content.title.hasSuffix("115%") {
                await withCheckedContinuation { started.yield($0) }
                let allowed = shouldSubmit()
                XCTAssertFalse(allowed)
                cancelled.fulfill()
                return allowed
            }
            guard shouldSubmit() else { return false }
            submittedTitles.append(request.content.title)
            accepted.fulfill()
            return true
        })
        notifier.useForecastAccount("fixture")

        notifier.evaluateWeeklyForecast(high, snapshot: snapshot)
        var iterator = deliveries.makeAsyncIterator()
        let pending = await iterator.next()
        let resume = try XCTUnwrap(pending)
        notifier.evaluateWeeklyForecast(low, snapshot: snapshot)
        resume.resume()
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertNil(fixture.defaults.object(forKey: "lastWeeklyForecastAlert.fixture"))

        notifier.evaluateWeeklyForecast(next, snapshot: snapshot)
        await fulfillment(of: [accepted], timeout: 2)
        XCTAssertEqual(submittedTitles, ["Weekly usage forecast: 107%"])
    }

    @MainActor func testUsageThresholdsWorkDuringAProfileOutageAndKeepTheirLatches() throws {
        typealias Client = ClaudeCodeUsageClient
        let fixture = try Fixture()
        defer { fixture.remove() }
        let notifier = Notifier(defaults: fixture.defaults)
        let credential = Client.CredentialIdentity(service: "claude-sign-in", accessToken: "fixture")
        let renewed = Client.CredentialIdentity(service: "claude-sign-in", accessToken: "renewed")
        let replacement = Client.CredentialIdentity(service: "claude-sign-in", accessToken: "replacement")
        let account = Client.Account(account: .init(uuid: UUID()), organization: .init(uuid: UUID()))
        let time = Date()
        let under = Self.reading(at: time, utilization: 0.79).snapshot
        let warned = Self.reading(at: time, utilization: 0.81).snapshot
        let critical = Self.reading(at: time, utilization: 0.96).snapshot

        XCTAssertEqual(notifier.evaluate(under, credential: credential, deliver: false), [])
        XCTAssertEqual(notifier.evaluate(warned, credential: credential, deliver: false), ["weekly/80"])
        notifier.useForecastAccount(account.storageKey)
        XCTAssertEqual(notifier.evaluate(warned, credential: credential, account: account, deliver: false), [])
        notifier.useForecastAccount(nil)
        XCTAssertEqual(notifier.evaluate(critical, credential: credential, deliver: false), ["weekly/95"])
        notifier.useForecastAccount(account.storageKey)
        XCTAssertEqual(notifier.evaluate(critical, credential: renewed, account: account, deliver: false), [])
        notifier.useForecastAccount(nil)
        XCTAssertEqual(notifier.evaluate(critical, credential: replacement, deliver: false), ["weekly/80", "weekly/95"])
        XCTAssertEqual(notifier.evaluate(critical, credential: replacement, deliver: false), [])
    }

    @MainActor func testForecastUsesOnlyHistoryForTheVerifiedAccount() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let account = ClaudeCodeUsageClient.Account(account: .init(uuid: UUID()), organization: .init(uuid: UUID()))
        let otherAccount = ClaudeCodeUsageClient.Account(account: account.account, organization: .init(uuid: UUID()))
        let current = Date()
        let priorReset = current.addingTimeInterval(-4 * 3_600)
        let reset = priorReset.addingTimeInterval(7 * 86_400)
        let unowned = ProjectionHistory(directory: fixture.directory)
        let owned = ProjectionHistory(directory: fixture.directory, accountKey: account.storageKey)
        for (offset, utilization) in [(52.0, 0.15), (40, 0.25), (28, 0.35), (16, 0.45), (4, 0.55)] {
            let sample = Self.reading(at: priorReset.addingTimeInterval(-offset * 3_600),
                                      reset: priorReset, utilization: utilization).snapshot
            unowned.record(sample)
            owned.record(sample)
        }

        var activeAccount: ClaudeCodeUsageClient.Account? = account
        let model = AppModel(defaults: fixture.defaults, historyDirectory: fixture.directory,
                             signInToClaude: {}, fetchUsage: { _ in Self.reading(at: current, reset: reset, account: activeAccount) },
                             removeLegacyStatusLine: {})
        _ = await signInAndRefresh(model)
        XCTAssertEqual(model.weeklyProjection?.usesPriorWeek, true)
        activeAccount = otherAccount
        await model.refresh()
        XCTAssertNil(model.weeklyProjection)
        activeAccount = nil
        await model.refresh()
        XCTAssertNil(model.weeklyProjection)
        activeAccount = account
        await model.refresh()
        XCTAssertEqual(model.weeklyProjection?.usesPriorWeek, true)
    }

    func testCLIProbeCanRecoverWithoutRestarting() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let executableVersion = fixture.directory.appending(path: "version")
        let versions = ClaudeCodeUsageClient.CLIVersions { try? String(contentsOf: executableVersion, encoding: .utf8) }
        let missing = await versions.resolve(recheck: true)
        XCTAssertNil(missing)
        try Data("2.1.326".utf8).write(to: executableVersion)
        let installed = await versions.resolve(recheck: true)
        XCTAssertEqual(installed, "2.1.326")
        try Data("2.1.327".utf8).write(to: executableVersion)
        let cached = await versions.resolve(recheck: false)
        XCTAssertEqual(cached, "2.1.326")
        let upgraded = await versions.resolve(recheck: true)
        XCTAssertEqual(upgraded, "2.1.327")
    }

    func testCLIProbeTimesOutAndAcceptsANewAttempt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let cli = fixture.directory.appending(path: "claude")
        func write(_ script: String) throws {
            try Data(("#!/bin/sh\n" + script).utf8).write(to: cli)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        }

        try write("echo '2.1.326 (Claude Code)'\nexec /bin/sleep 15\n")
        let timedOut = await ClaudeCodeUsageClient.probeCLIVersion(at: cli.path, timeout: 0.25)
        XCTAssertNil(timedOut)

        try write("echo '2.1.327 (Claude Code)'\n")
        let version = await ClaudeCodeUsageClient.probeCLIVersion(at: cli.path, timeout: 3)
        XCTAssertEqual(version, "2.1.327")
    }

    @MainActor private func signInAndRefresh(_ model: AppModel) async -> Bool {
        let connected = await model.signIn()
        if connected { await model.refresh(recheckCLIVersion: true) }
        return connected
    }

    private static func reading(at now: Date, reset: Date? = nil, utilization: Double = 0.04,
                                account: ClaudeCodeUsageClient.Account? = nil,
                                credential: ClaudeCodeUsageClient.CredentialIdentity? = nil) -> ClaudeCodeUsageClient.Reading {
        let weekly = UsageWindow(utilization: utilization, resetsAt: reset ?? now.addingTimeInterval(86_400), status: "allowed")
        let snapshot = Snapshot(session: nil, weekly: weekly, fetchedAt: now)
        return .init(snapshot: snapshot, resetOffers: [.init(remaining: 1, startsAt: now, expiresAt: reset)],
                     account: account, credential: credential)
    }

    private struct Fixture {
        let name = UUID().uuidString
        let directory: URL
        let defaults: UserDefaults

        init() throws {
            directory = FileManager.default.temporaryDirectory.appending(path: name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        }

        func remove() {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
