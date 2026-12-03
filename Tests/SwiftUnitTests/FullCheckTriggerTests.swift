import XCTest
import Foundation
import FileProvider
import CloudreveAuthKit
import CloudreveDomainKit
import CloudreveEventCoordinator
import CloudreveStoreBridge

/// A full check lists every folder on the server, so it runs only when nothing cheaper can be
/// trusted. Cloudreve keeps a disconnected client's events for its client ID (14 days by
/// default) and replays them on `resumed`, so time away is not a reason to check. What it loses
/// is any flush, replayed or live, past its 16-event per-client channel, and changes written to
/// a connection that broke; those record a gap that one check closes once updates settle.
final class FullCheckTriggerTests: EnglishLocalizationTestCase {
    private var cleanup: [URL] = []

    override func setUp() {
        super.setUp()
        FullCheckWireURLProtocol.rootInfoRequests = LockedCounter()
    }

    override func tearDown() {
        FullCheckWireURLProtocol.responder = nil
        for url in cleanup {
            for suffix in ["", "-wal", "-shm", "-journal"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        cleanup.removeAll()
        super.tearDown()
    }

    // MARK: - Policy

    func testSubscriptionDecision() {
        XCTAssertEqual(FullCheckPolicy.afterSubscription(resumed: false, hasCompletedCheck: true, initialCheckAttemptedThisSession: true, hasOpenGap: false), .checkNow(reason: "subscribed", recordsGap: true), "the server kept nothing for this client")
        XCTAssertEqual(FullCheckPolicy.afterSubscription(resumed: true, hasCompletedCheck: true, initialCheckAttemptedThisSession: false, hasOpenGap: false), .trustReplay, "however long the app was away, the server replays what it stored")
        XCTAssertEqual(FullCheckPolicy.afterSubscription(resumed: true, hasCompletedCheck: false, initialCheckAttemptedThisSession: false, hasOpenGap: true), .checkNow(reason: "initial", recordsGap: false), "a new domain needs its first check")
        XCTAssertEqual(FullCheckPolicy.afterSubscription(resumed: true, hasCompletedCheck: false, initialCheckAttemptedThisSession: true, hasOpenGap: false), .trustReplay, "a failed first check is not retried on every reconnect")
        XCTAssertEqual(FullCheckPolicy.afterSubscription(resumed: true, hasCompletedCheck: true, initialCheckAttemptedThisSession: true, hasOpenGap: true), .checkWhenQuiet, "an open gap is checked once the replay has landed")
    }

    /// `eventhub.bufSize` is 16 and `subscriber.flushLocked` sends without blocking: a cut flush
    /// has delivered the 16 that filled the channel, so fewer means nothing was dropped.
    func testBatchAsLargeAsTheServerChannelMayBeCutOff() {
        XCTAssertEqual(FullCheckPolicy.serverEventBuffer, 16)
        XCTAssertEqual(FullCheckPolicy.truncatedBurstThreshold, 16)
        XCTAssertFalse(FullCheckPolicy.burstMayBeTruncated(events: 15))
        XCTAssertTrue(FullCheckPolicy.burstMayBeTruncated(events: 16))
        XCTAssertTrue(FullCheckPolicy.burstMayBeTruncated(events: 40))
    }

    func testGapCheckCooldown() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(FullCheckPolicy.gapCheckCooldown, 600)
        XCTAssertTrue(FullCheckPolicy.isGapCheckCooldownOver(lastAttempt: nil, now: now))
        XCTAssertFalse(FullCheckPolicy.isGapCheckCooldownOver(lastAttempt: now.addingTimeInterval(-FullCheckPolicy.gapCheckCooldown + 1), now: now))
        XCTAssertTrue(FullCheckPolicy.isGapCheckCooldownOver(lastAttempt: now.addingTimeInterval(-FullCheckPolicy.gapCheckCooldown), now: now))
    }

    func testFallbackIsDueByLastAttemptWhetherOrNotItSucceeded() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let week = FullCheckInterval.weekly.seconds
        XCTAssertTrue(FullCheckPolicy.isFallbackDue(lastAttempt: nil, interval: week, now: now))
        XCTAssertFalse(FullCheckPolicy.isFallbackDue(lastAttempt: now.addingTimeInterval(-week + 60), interval: week, now: now))
        XCTAssertTrue(FullCheckPolicy.isFallbackDue(lastAttempt: now.addingTimeInterval(-week), interval: week, now: now))
    }

    func testReplayLargerThanTheDomainCallsForAFullCheck() {
        XCTAssertFalse(FullCheckPolicy.replayCalledForFullCheck(replayedEvents: 100, itemCount: 100))
        XCTAssertTrue(FullCheckPolicy.replayCalledForFullCheck(replayedEvents: 101, itemCount: 100))
    }

    func testIntervalPreferenceDefaultsToWeeklyAndOffersDayWeekMonth() throws {
        XCTAssertEqual(FullCheckInterval.allCases.map(\.rawValue), [1, 7, 30])
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "nimbussync-full-check-\(UUID().uuidString)"))
        XCTAssertEqual(FullCheckInterval.stored(in: defaults), .weekly)
        defaults.set(30, forKey: FullCheckInterval.preferenceKey)
        XCTAssertEqual(FullCheckInterval.stored(in: defaults), .monthly)
        defaults.set(3, forKey: FullCheckInterval.preferenceKey)
        XCTAssertEqual(FullCheckInterval.stored(in: defaults), .weekly, "an unknown value falls back to the default")
    }

    // MARK: - Event stream

    func testStreamEventsNeverStartAFullCheckThemselves() async {
        let delegate = RecordingSupervisorDelegate()
        let coordinator = EventCoordinator(delegate: delegate)
        let end = await coordinator.run(stream: ScriptedStream(events: [
            SSEEvent(event: "resumed", data: "", id: nil),
            SSEEvent(event: "keep-alive", data: "", id: nil),
            SSEEvent(event: "mystery", data: "{}", id: nil),
            SSEEvent(event: "event", data: "not json", id: nil),
        ]))
        XCTAssertEqual(end, .ended)
        let record = await delegate.record
        XCTAssertEqual(record.subscriptions, [true])
        XCTAssertEqual(record.keepAlives, 1)
        XCTAssertEqual(record.ignored, 2, "unknown and malformed events are skipped")
        XCTAssertEqual(record.reconciles, [], "neither odd events nor the stream ending start a check")
    }

    func testNewSubscriptionIsReportedAndReconnectRequestEndsTheStream() async {
        let delegate = RecordingSupervisorDelegate()
        let end = await EventCoordinator(delegate: delegate).run(stream: ScriptedStream(events: [
            SSEEvent(event: "subscribed", data: "", id: nil),
            SSEEvent(event: "reconnect-required", data: "", id: nil),
            SSEEvent(event: "resumed", data: "", id: nil),
        ]))
        XCTAssertEqual(end, .reconnectRequested)
        let record = await delegate.record
        XCTAssertEqual(record.subscriptions, [false], "events after reconnect-required are not read")
        XCTAssertEqual(record.reconciles, [])
    }

    func testSupervisorReconnectsAfterAShortPauseWhenAskedAndNeverChecksOnConnect() async throws {
        let delegate = RecordingSupervisorDelegate()
        let factory = ScriptedStreamFactory(scripts: [
            [SSEEvent(event: "resumed", data: "", id: nil), SSEEvent(event: "reconnect-required", data: "", id: nil)],
            [SSEEvent(event: "resumed", data: "", id: nil)],
        ])
        let supervisor = EventSupervisor(factory: factory, delegate: delegate, timing: .init(cleanReconnectDelay: 0.05, refreshInterval: 0))
        let task = Task { await supervisor.run() }
        for _ in 0..<200 where await factory.openCount < 2 { try await Task.sleep(for: .milliseconds(10)) }
        await supervisor.stop()
        task.cancel()
        _ = await task.value

        let opens = await factory.openCount
        XCTAssertGreaterThanOrEqual(opens, 2)
        let record = await delegate.record
        XCTAssertEqual(record.reconciles, [], "connecting is not a reason to check")
        XCTAssertEqual(record.ends.first, .reconnectRequested)
        XCTAssertEqual(Array(record.states.prefix(4)), [.connecting, .subscribed, .connecting, .subscribed], "a requested reconnect skips the degraded state and the backoff")
    }

    /// A connection Cloudreve wrongly marked offline gets keep-alives but no changes; reopening it
    /// every few minutes replays what the server stored meanwhile. The UI must not see this.
    func testSupervisorRefreshesAQuietConnectionWithoutReportingAReconnect() async throws {
        let delegate = RecordingSupervisorDelegate()
        let factory = TimedStreamFactory { _ in TimedStream(script: [(0, SSEEvent(event: "resumed", data: "", id: nil))]) }
        let supervisor = EventSupervisor(factory: factory, delegate: delegate, timing: .init(cleanReconnectDelay: 0.02, refreshInterval: 0.1, refreshQuietPeriod: 0, refreshPollInterval: 0.02))
        let task = Task { await supervisor.run() }
        for _ in 0..<300 where await factory.openCount < 3 { try await Task.sleep(for: .milliseconds(10)) }
        await supervisor.stop()
        task.cancel()
        _ = await task.value

        let opens = await factory.openCount
        XCTAssertGreaterThanOrEqual(opens, 3)
        let record = await delegate.record
        XCTAssertEqual(record.states.filter { $0 == .connecting }.count, 1, "a refresh keeps the connection state")
        XCTAssertFalse(record.states.contains(.degraded))
        XCTAssertEqual(Array(record.ends.prefix(2)), [.refreshed, .refreshed])
        XCTAssertEqual(record.degraded, 0, "neither a refresh nor stopping is a connection problem")
    }

    func testSupervisorRefreshWaitsForTheStreamToGoQuiet() async throws {
        let delegate = RecordingSupervisorDelegate()
        let change = SSEEvent(event: "event", data: #"{"type":"create","file_id":"a1","from":"/x.txt","to":""}"#, id: nil)
        let factory = TimedStreamFactory { index in
            TimedStream(script: [(0, SSEEvent(event: "resumed", data: "", id: nil))] + (index == 0 ? Array(repeating: (0.05, change), count: 8) : []))
        }
        let supervisor = EventSupervisor(factory: factory, delegate: delegate, timing: .init(cleanReconnectDelay: 0.02, refreshInterval: 0.05, refreshQuietPeriod: 0.3, refreshPollInterval: 0.02))
        let task = Task { await supervisor.run() }
        try await Task.sleep(for: .milliseconds(300))
        let opensWhileBusy = await factory.openCount
        XCTAssertEqual(opensWhileBusy, 1, "no refresh while changes keep arriving")
        for _ in 0..<300 where await factory.openCount < 2 { try await Task.sleep(for: .milliseconds(10)) }
        await supervisor.stop()
        task.cancel()
        _ = await task.value
        let opens = await factory.openCount
        XCTAssertGreaterThanOrEqual(opens, 2, "the refresh follows once the stream is quiet")
    }

    func testBrokenConnectionIsReportedAsFailedAndStoppingIsNot() async throws {
        let delegate = RecordingSupervisorDelegate()
        let factory = TimedStreamFactory { index in
            TimedStream(script: [(0, SSEEvent(event: "resumed", data: "", id: nil))], failure: index == 0 ? URLError(.networkConnectionLost) : nil)
        }
        let supervisor = EventSupervisor(factory: factory, delegate: delegate, timing: .init(cleanReconnectDelay: 0.02, refreshInterval: 0))
        let task = Task { await supervisor.run() }
        for _ in 0..<300 where await factory.openCount < 2 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        let before = await delegate.record
        XCTAssertEqual(before.ends, [.failed])
        XCTAssertTrue(before.states.contains(.degraded))
        await supervisor.stop()
        task.cancel()
        _ = await task.value
        let after = await delegate.record
        XCTAssertEqual(after.ends, [.failed], "stopping reports no stream end")
        XCTAssertEqual(after.degraded, before.degraded, "stopping is no connection problem")
    }

    func testCoordinatorEndsQuietlyWhenItsOwnerClosesTheStream() async throws {
        let delegate = RecordingSupervisorDelegate()
        let coordinator = EventCoordinator(delegate: delegate)
        let stream = TimedStream(script: [(0, SSEEvent(event: "resumed", data: "", id: nil))])
        let task = Task { await coordinator.run(stream: stream) }
        for _ in 0..<200 where await delegate.record.subscriptions.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        await coordinator.expectEnd()
        await stream.cancel()
        let end = await task.value
        XCTAssertEqual(end, .stopped)
        let degraded = await delegate.record.degraded
        XCTAssertEqual(degraded, 0)
    }

    /// The reason the owner gave when closing the stream is what `run` reports, and only for an
    /// end that had not happened yet: a connection that broke first stays broken.
    func testCoordinatorReportsARefreshOnlyForAStreamItClosed() async throws {
        let delegate = RecordingSupervisorDelegate()
        let coordinator = EventCoordinator(delegate: delegate)
        let stream = TimedStream(script: [(0, SSEEvent(event: "resumed", data: "", id: nil))])
        let task = Task { await coordinator.run(stream: stream) }
        for _ in 0..<200 where await delegate.record.subscriptions.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        await coordinator.expectEnd(.refreshed)
        await stream.cancel()
        let refreshed = await task.value
        XCTAssertEqual(refreshed, .refreshed)

        let broken = EventCoordinator(delegate: delegate)
        let failed = await broken.run(stream: TimedStream(script: [(0, SSEEvent(event: "resumed", data: "", id: nil))], failure: URLError(.networkConnectionLost)))
        await broken.expectEnd(.refreshed)
        XCTAssertEqual(failed, .failed, "a refresh that comes due after the break does not hide it")
        let degraded = await delegate.record.degraded
        XCTAssertEqual(degraded, 1)
    }

    // MARK: - Runtime

    /// The app was closed for two days. The replay is trusted: what Cloudreve loses is checked
    /// by batch size, not by time away.
    func testResumeTrustsTheReplayHoweverLongTheAppWasAway() async throws {
        let (store, descriptor) = try makeDomain()
        try store.updateSyncState(reconcileAt: Date().addingTimeInterval(-3 * 86_400), reconcileStatus: "completed")
        try store.setDomainStatus(identifier: descriptor.identifier, status: .appNotRunning)
        let runtime = try XCTUnwrap(DomainEventRuntime(descriptor: descriptor, store: store, vault: MemoryCredentialVault()))

        await runtime.subscriptionConfirmed(resumed: true)

        let checking = await runtime.isRunningFullCheck()
        XCTAssertFalse(checking)
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .healthy)
        XCTAssertNil(try store.lastFullCheckAttemptAt(), "no check was started")
        XCTAssertNil(try store.pendingFullCheck())
    }

    /// The case the user hit: a two-day replay arrived as one flush, the server delivered 16 and
    /// dropped the backup uploaded minutes before launch.
    func testAFullBatchRecordsAGapAndOneCheckFollowsOnceUpdatesSettle() async throws {
        let (store, descriptor) = try makeDomain()
        try store.updateSyncState(reconcileAt: Date().addingTimeInterval(-3_600), reconcileStatus: "completed")
        try insertItems(store)
        let (runtime, _) = try makeWiredRuntime(store: store, descriptor: descriptor, quietPeriod: 0.3)
        FullCheckWireURLProtocol.responder = Self.emptyRootResponder
        await runtime.setConnectionState(.subscribed)
        await runtime.subscriptionConfirmed(resumed: true)

        let start = Date()
        await sendBatch(runtime, count: FullCheckPolicy.truncatedBurstThreshold - 1, at: start)
        XCTAssertNil(try store.pendingFullCheck(), "a batch smaller than the server channel is complete")
        await runtime.handle(hint: Self.hint(at: start.addingTimeInterval(0.5)))
        XCTAssertEqual(try store.pendingFullCheck()?.reason, "batch_truncated")
        let checkingAtOnce = await runtime.isRunningFullCheck()
        XCTAssertFalse(checkingAtOnce, "the check waits until updates settle")

        try await waitForRootRequests(1)
        try await waitUntilIdle(runtime)
        XCTAssertNil(try store.pendingFullCheck(), "the check closed the gap")
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .healthy)
    }

    /// The server sends live changes through the same channel, so a live bulk upload loses
    /// changes the same way.
    func testALiveBatchPastTheServerChannelAlsoRecordsAGap() async throws {
        let (store, descriptor) = try makeDomain()
        try store.updateSyncState(reconcileAt: Date().addingTimeInterval(-3_600), reconcileStatus: "completed")
        try insertItems(store)
        let runtime = try XCTUnwrap(DomainEventRuntime(descriptor: descriptor, store: store, vault: MemoryCredentialVault()))
        await runtime.subscriptionConfirmed(resumed: true)
        await runtime.keepAliveReceived()

        await sendBatch(runtime, count: FullCheckPolicy.truncatedBurstThreshold, at: Date())
        XCTAssertEqual(try store.pendingFullCheck()?.reason, "batch_truncated")
    }

    /// Batches are told apart by when they came off the wire: the server waits 5 quiet seconds
    /// before each flush, however long this client takes to process the previous one.
    func testSeparateBatchesDoNotAddUp() async throws {
        let (store, descriptor) = try makeDomain()
        try store.updateSyncState(reconcileAt: Date().addingTimeInterval(-3_600), reconcileStatus: "completed")
        try insertItems(store)
        let runtime = try XCTUnwrap(DomainEventRuntime(descriptor: descriptor, store: store, vault: MemoryCredentialVault()))
        await runtime.subscriptionConfirmed(resumed: true)

        let start = Date()
        let batchSize = FullCheckPolicy.truncatedBurstThreshold - 1
        for batch in 0..<3 { await sendBatch(runtime, count: batchSize, at: start.addingTimeInterval(5 + Double(batch) * 6)) }
        XCTAssertNil(try store.pendingFullCheck(), "\(3 * batchSize) changes in three batches are not one cut-off batch")
    }

    func testBatchCountStartsOverWithEachConnection() async throws {
        let (store, descriptor) = try makeDomain()
        try store.updateSyncState(reconcileAt: Date().addingTimeInterval(-3_600), reconcileStatus: "completed")
        try insertItems(store)
        let runtime = try XCTUnwrap(DomainEventRuntime(descriptor: descriptor, store: store, vault: MemoryCredentialVault()))
        await runtime.subscriptionConfirmed(resumed: true)
        let start = Date()
        await sendBatch(runtime, count: 10, at: start)
        await runtime.streamEnded(.reconnectRequested)
        await runtime.subscriptionConfirmed(resumed: true)
        await sendBatch(runtime, count: 10, at: start.addingTimeInterval(0.05))
        XCTAssertNil(try store.pendingFullCheck(), "changes from an earlier connection do not carry over")
    }

    func testReplayLongerThanTheDomainRecordsAGap() async throws {
        for keepAliveFirst in [false, true] {
            let (store, descriptor) = try makeDomain()
            try store.updateSyncState(reconcileAt: Date().addingTimeInterval(-3_600), reconcileStatus: "completed")
            try insertItems(store, count: 3)
            let runtime = try XCTUnwrap(DomainEventRuntime(descriptor: descriptor, store: store, vault: MemoryCredentialVault()))
            await runtime.subscriptionConfirmed(resumed: true)
            if keepAliveFirst { await runtime.keepAliveReceived() }
            let start = Date()
            for index in 0..<4 { await runtime.handle(hint: Self.hint(at: start.addingTimeInterval(Double(index) * 2))) }
            XCTAssertEqual(try store.pendingFullCheck()?.reason, keepAliveFirst ? nil : "replay_exceeds_items", keepAliveFirst ? "the replay ends with the first keep-alive" : "four replayed changes for three items")
        }
    }

    func testGapCheckWaitsWhileChangesKeepArriving() async throws {
        let (store, descriptor) = try makeDomain()
        try store.updateSyncState(reconcileAt: Date().addingTimeInterval(-3_600), reconcileStatus: "completed")
        try insertItems(store)
        let (runtime, _) = try makeWiredRuntime(store: store, descriptor: descriptor, quietPeriod: 0.3)
        FullCheckWireURLProtocol.responder = Self.emptyRootResponder
        await runtime.setConnectionState(.subscribed)
        await runtime.subscriptionConfirmed(resumed: true)
        await sendBatch(runtime, count: FullCheckPolicy.truncatedBurstThreshold, at: Date())
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(120))
            await runtime.handle(hint: Self.hint(at: Date()))
        }
        XCTAssertEqual(FullCheckWireURLProtocol.rootInfoRequests.value(), 0, "a bulk upload still coming in is not checked yet")
        try await waitForRootRequests(1)
        try await waitUntilIdle(runtime)
        XCTAssertNil(try store.pendingFullCheck())
    }

    /// Cloudreve keeps writing to a connection it has not yet noticed is dead; those changes are
    /// never replayed. Only a confirmed connection that broke had any in flight.
    func testOnlyABrokenConfirmedConnectionRecordsAGap() async throws {
        let (store, descriptor) = try makeDomain()
        try store.updateSyncState(reconcileAt: Date().addingTimeInterval(-3_600), reconcileStatus: "completed")
        let runtime = try XCTUnwrap(DomainEventRuntime(descriptor: descriptor, store: store, vault: MemoryCredentialVault()))
        await runtime.setConnectionState(.subscribed)
        await runtime.streamEnded(.failed)
        XCTAssertNil(try store.pendingFullCheck(), "a connection the server never confirmed carried no changes")
        for end: EventStreamEnd in [.ended, .refreshed, .reconnectRequested, .stopped, .authenticationExpired] {
            await runtime.subscriptionConfirmed(resumed: true)
            await runtime.streamEnded(end)
            XCTAssertNil(try store.pendingFullCheck(), "\(end) is no broken connection")
        }
        await runtime.subscriptionConfirmed(resumed: true)
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .healthy, "trusted resumes before the break left the domain current")
        await runtime.streamEnded(.failed)
        XCTAssertEqual(try store.pendingFullCheck()?.reason, "connection_lost")
        await runtime.subscriptionConfirmed(resumed: true)
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .reconciling, "the gap check that follows the replay is shown at once")
    }

    func testGapChecksAfterTheFirstWaitForTheCooldownAndARestartRetriesAtOnce() async throws {
        let (store, descriptor) = try makeDomain()
        try store.updateSyncState(reconcileAt: Date().addingTimeInterval(-86_400), reconcileStatus: "completed")
        let (runtime1, _) = try makeWiredRuntime(store: store, descriptor: descriptor)
        FullCheckWireURLProtocol.responder = { _ in (500, Data()) }
        await runtime1.setConnectionState(.subscribed)
        await runtime1.subscriptionConfirmed(resumed: true)
        await runtime1.streamEnded(.failed)
        await runtime1.subscriptionConfirmed(resumed: true)
        try await waitForRootRequests(1)
        try await waitUntilIdle(runtime1)
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .eventDegraded)
        XCTAssertEqual(try store.pendingFullCheck()?.reason, "connection_lost", "a failed check leaves the gap open")

        // A flaky connection breaks again moments later: the next check waits for the cooldown.
        let requestsAfterFirst = FullCheckWireURLProtocol.rootInfoRequests.value()
        await runtime1.streamEnded(.failed)
        await runtime1.subscriptionConfirmed(resumed: true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(FullCheckWireURLProtocol.rootInfoRequests.value(), requestsAfterFirst, "a second gap check within the cooldown waits")
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .eventDegraded, "an open gap is not promoted to healthy")
        let earlyRetry = await runtime1.startFallbackCheckIfDue(interval: FullCheckInterval.weekly.seconds, now: Date().addingTimeInterval(60))
        XCTAssertFalse(earlyRetry)
        FullCheckWireURLProtocol.responder = Self.emptyRootResponder
        let dueRetry = await runtime1.startFallbackCheckIfDue(interval: FullCheckInterval.weekly.seconds, now: Date().addingTimeInterval(FullCheckPolicy.gapCheckCooldown + 60))
        XCTAssertTrue(dueRetry)
        try await waitUntilIdle(runtime1)
        XCTAssertNil(try store.pendingFullCheck(), "completing the check closes the gap")
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .healthy)

        // After an app restart the open gap is checked at once, although the last check was recent.
        try store.recordPendingFullCheck(reason: "connection_lost")
        try store.setDomainStatus(identifier: descriptor.identifier, status: .appNotRunning)
        let requestsBeforeRestart = FullCheckWireURLProtocol.rootInfoRequests.value()
        let (runtime2, _) = try makeWiredRuntime(store: store, descriptor: descriptor)
        await runtime2.setConnectionState(.subscribed)
        await runtime2.subscriptionConfirmed(resumed: true)
        try await waitForRootRequests(requestsBeforeRestart + 1)
        try await waitUntilIdle(runtime2)
        XCTAssertNil(try store.pendingFullCheck(), "a fresh session closes the gap")
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .healthy)
    }

    /// A check resumed from a saved position never runs deletion detection, so it must not
    /// count as closing the gap; a fresh check follows at once and closes it.
    func testResumedCheckDoesNotCloseTheGapAndAFreshCheckFollows() async throws {
        let (store, descriptor) = try makeDomain()
        try store.updateSyncState(reconcileAt: Date().addingTimeInterval(-3 * 86_400), reconcileStatus: "completed")
        try store.recordPendingFullCheck(reason: "connection_lost")
        let (runtime, _) = try makeWiredRuntime(store: store, descriptor: descriptor)
        let failFolder = LockedCounter()
        let rootListings = LockedCounter()
        FullCheckWireURLProtocol.responder = { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let uri = components?.queryItems?.first { $0.name == "uri" }?.value ?? ""
            if components?.path == "/api/v4/file/info" { return Self.emptyRootResponder(request) }
            if uri.hasSuffix("/a") {
                if failFolder.value() == 0 { failFolder.increment(); return (200, Data("not json".utf8)) }
                return Self.emptyRootResponder(request)
            }
            guard !uri.hasPrefix("cloudreve://trash") else { return Self.emptyRootResponder(request) }
            rootListings.increment()
            let folder: [String: Any] = ["type": 1, "id": "a", "name": "a", "path": "cloudreve://my/a", "size": 0, "capability": "rwd", "created_at": "2026-11-08T11:35:32Z", "updated_at": "2026-11-08T11:35:32Z"]
            return (200, try! JSONSerialization.data(withJSONObject: ["code": 0, "data": ["files": [folder], "pagination": ["page": 1, "page_size": 500, "total_items": 1]]]))
        }

        await runtime.setConnectionState(.subscribed)
        await runtime.subscriptionConfirmed(resumed: true)
        try await waitForRootRequests(1)
        try await waitUntilIdle(runtime)
        XCTAssertEqual(try store.pendingFullCheck()?.reason, "connection_lost", "the failed check kept the gap")
        XCTAssertNotNil(try store.activeReconcileRuns().first?.cursor, "the failed check saved where it stopped")
        XCTAssertEqual(rootListings.value(), 1)

        let retried = await runtime.startFallbackCheckIfDue(interval: FullCheckInterval.weekly.seconds, now: Date().addingTimeInterval(FullCheckPolicy.gapCheckCooldown + 60))
        XCTAssertTrue(retried)
        try await waitUntilIdle(runtime)

        XCTAssertEqual(rootListings.value(), 2, "the resumed check skipped the root; only the fresh follow-up listed it again")
        XCTAssertNil(try store.pendingFullCheck(), "the fresh follow-up closed the gap")
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .healthy)
    }

    /// A gap that opens while a check runs queues one follow-up: the running check may have
    /// listed the server before the gap. A failed check does not run it at once.
    func testGapDuringARunningCheckQueuesOneFollowUpUnlessTheCheckFails() async throws {
        for failing in [false, true] {
            FullCheckWireURLProtocol.rootInfoRequests = LockedCounter()
            let (store, descriptor) = try makeDomain()
            try store.updateSyncState(reconcileAt: Date().addingTimeInterval(-3_600), reconcileStatus: "completed")
            let (runtime, _) = try makeWiredRuntime(store: store, descriptor: descriptor)
            let firstRequestEntered = DispatchSemaphore(value: 0)
            let releaseFirstRequest = DispatchSemaphore(value: 0)
            let rootInfoCalls = LockedCounter()
            FullCheckWireURLProtocol.responder = { request in
                if request.url?.path == "/api/v4/file/info", rootInfoCalls.increment() == 1 {
                    firstRequestEntered.signal()
                    _ = releaseFirstRequest.wait(timeout: .now() + 5)
                }
                return failing ? (500, Data()) : Self.emptyRootResponder(request)
            }

            await runtime.setConnectionState(.subscribed)
            await runtime.subscriptionConfirmed(resumed: true)
            let started = await runtime.startManualCheck()
            XCTAssertTrue(started)
            XCTAssertEqual(firstRequestEntered.wait(timeout: .now() + 5), .success)
            await runtime.streamEnded(.failed)
            await runtime.subscriptionConfirmed(resumed: true)
            // The settled gap check finds the running one and queues behind it.
            try await Task.sleep(for: .milliseconds(300))
            releaseFirstRequest.signal()
            try await waitUntilIdle(runtime)

            if failing {
                XCTAssertEqual(rootInfoCalls.value(), 1, "the queued follow-up does not run right after a failure")
                XCTAssertEqual(try store.pendingFullCheck()?.reason, "connection_lost", "the gap waits for the cooldown retry")
                XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .eventDegraded)
            } else {
                XCTAssertEqual(rootInfoCalls.value(), 2, "the gap queued a follow-up instead of being dropped")
                XCTAssertNil(try store.pendingFullCheck(), "the follow-up closed the gap")
                XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .healthy)
            }
        }
    }

    /// The server sends its replay about 5 seconds after `resumed`. A gap check that started at
    /// once listed the server before the replay landed, and a cut-off replay then called for a
    /// second check.
    func testGapCheckAfterResumeWaitsForTheReplayAndRunsOnce() async throws {
        let (store, descriptor) = try makeDomain()
        try store.updateSyncState(reconcileAt: Date().addingTimeInterval(-3_600), reconcileStatus: "completed")
        try store.recordPendingFullCheck(reason: "connection_lost")
        try insertItems(store)
        let (runtime, _) = try makeWiredRuntime(store: store, descriptor: descriptor, quietPeriod: 0.3)
        FullCheckWireURLProtocol.responder = Self.emptyRootResponder
        await runtime.setConnectionState(.subscribed)
        await runtime.subscriptionConfirmed(resumed: true)

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(FullCheckWireURLProtocol.rootInfoRequests.value(), 0, "the check waits for the replay after the reply")
        await sendBatch(runtime, count: FullCheckPolicy.truncatedBurstThreshold, at: Date())
        XCTAssertEqual(try store.pendingFullCheck()?.reason, "batch_truncated")

        try await waitForRootRequests(1)
        try await waitUntilIdle(runtime)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(FullCheckWireURLProtocol.rootInfoRequests.value(), 1, "one check covers the earlier gap and the cut-off replay")
        XCTAssertNil(try store.pendingFullCheck())
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .healthy)
    }

    /// A new Domain has no items, so counting its replay against the item count recorded a gap
    /// on the first replayed change and queued a second check behind the first.
    func testFirstCheckDoesNotCountTheReplay() async throws {
        let (store, descriptor) = try makeDomain()
        let runtime = try XCTUnwrap(DomainEventRuntime(descriptor: descriptor, store: store, vault: MemoryCredentialVault()))
        await runtime.subscriptionConfirmed(resumed: true)
        try await waitUntilIdle(runtime)
        let start = Date()
        for index in 0..<3 { await runtime.handle(hint: Self.hint(at: start.addingTimeInterval(Double(index) * 2))) }
        XCTAssertNil(try store.pendingFullCheck(), "the first check covers its replay")
    }

    /// A follow-up queued for a gap that the running check then closed has nothing to do.
    func testQueuedFollowUpIsDroppedWhenTheRunningCheckClosedTheGap() async throws {
        let (store, descriptor) = try makeDomain()
        try store.updateSyncState(reconcileAt: Date().addingTimeInterval(-3_600), reconcileStatus: "completed")
        try store.recordPendingFullCheck(reason: "connection_lost")
        let (runtime, _) = try makeWiredRuntime(store: store, descriptor: descriptor)
        let firstRequestEntered = DispatchSemaphore(value: 0)
        let releaseFirstRequest = DispatchSemaphore(value: 0)
        let rootInfoCalls = LockedCounter()
        FullCheckWireURLProtocol.responder = { request in
            if request.url?.path == "/api/v4/file/info", rootInfoCalls.increment() == 1 {
                firstRequestEntered.signal()
                _ = releaseFirstRequest.wait(timeout: .now() + 5)
            }
            return Self.emptyRootResponder(request)
        }

        await runtime.setConnectionState(.subscribed)
        await runtime.subscriptionConfirmed(resumed: true)
        XCTAssertEqual(firstRequestEntered.wait(timeout: .now() + 5), .success, "the gap check started")
        // A requested reconnect while it runs finds the same gap open and queues behind it.
        await runtime.streamEnded(.reconnectRequested)
        await runtime.subscriptionConfirmed(resumed: true)
        try await Task.sleep(for: .milliseconds(300))
        releaseFirstRequest.signal()
        try await waitUntilIdle(runtime)

        XCTAssertEqual(rootInfoCalls.value(), 1, "the closed gap needs no second check")
        XCTAssertNil(try store.pendingFullCheck())
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .healthy, "the status settles although a follow-up had been queued")
    }

    /// At launch the gap check waits for the replay; the Domain shows it is being checked rather
    /// than "paused", and the minute tick does not take that for an abandoned check.
    func testWaitingGapCheckShowsCheckingAndRestoresTheStatusIfItDoesNotStart() async throws {
        for gapClosesMeanwhile in [false, true] {
            FullCheckWireURLProtocol.rootInfoRequests = LockedCounter()
            let (store, descriptor) = try makeDomain()
            try store.updateSyncState(reconcileAt: Date().addingTimeInterval(-3_600), reconcileStatus: "completed")
            try store.recordPendingFullCheck(reason: "connection_lost")
            try store.setDomainStatus(identifier: descriptor.identifier, status: .appNotRunning)
            let (runtime, _) = try makeWiredRuntime(store: store, descriptor: descriptor, quietPeriod: 0.3)
            FullCheckWireURLProtocol.responder = Self.emptyRootResponder
            await runtime.setConnectionState(.subscribed)
            await runtime.subscriptionConfirmed(resumed: true)

            XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .reconciling)
            let recovered = await runtime.recoverAbandonedCheck(now: Date())
            XCTAssertFalse(recovered, "a waiting gap check is not an abandoned one")
            XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .reconciling)

            if gapClosesMeanwhile {
                try store.clearPendingFullCheck()
                try await Task.sleep(for: .milliseconds(500))
                XCTAssertEqual(FullCheckWireURLProtocol.rootInfoRequests.value(), 0)
                XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .healthy, "the status put up for the wait is taken back")
            } else {
                try await waitForRootRequests(1)
                try await waitUntilIdle(runtime)
                XCTAssertNil(try store.pendingFullCheck())
                XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .healthy)
            }
        }
    }

    func testResumeLeavesProblemsThatNeedTheUserVisible() async throws {
        let (store, descriptor) = try makeDomain()
        try store.updateSyncState(reconcileAt: Date(), reconcileStatus: "completed")
        try store.setDomainStatus(identifier: descriptor.identifier, status: .rootUnavailable)
        let runtime = try XCTUnwrap(DomainEventRuntime(descriptor: descriptor, store: store, vault: MemoryCredentialVault()))
        await runtime.subscriptionConfirmed(resumed: true)
        let checking = await runtime.isRunningFullCheck()
        XCTAssertFalse(checking, "a resume must not start a check over a user-facing root error")
        XCTAssertEqual(try store.syncState().reconcileStatus, "completed")
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .rootUnavailable)
    }

    func testFullCheckPreservesRootUnavailableStatus() async throws {
        let (store, descriptor) = try makeDomain()
        try store.updateSyncState(reconcileAt: Date().addingTimeInterval(-86_400), reconcileStatus: "completed")
        try store.recordPendingFullCheck(reason: "connection_lost")
        let (runtime, _) = try makeWiredRuntime(store: store, descriptor: descriptor)
        FullCheckWireURLProtocol.responder = { _ in (404, Data()) }

        await runtime.setConnectionState(.subscribed)
        await runtime.subscriptionConfirmed(resumed: true)
        try await waitForRootRequests(1)
        try await waitUntilIdle(runtime)

        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .rootUnavailable, "a missing root must stay rootUnavailable instead of turning into eventDegraded")
        let retried = await runtime.startFallbackCheckIfDue(interval: FullCheckInterval.weekly.seconds, now: Date().addingTimeInterval(FullCheckPolicy.gapCheckCooldown + 60))
        XCTAssertFalse(retried, "automatic gap retries do not flicker a missing-root domain")
    }

    /// A renamed or moved server folder replaces the Domain's runtime. The old one's stop and
    /// stream errors used to land after the new connection was live, leaving the Domain on
    /// "Live updates unavailable" although live updates worked.
    func testRetiredRuntimeDoesNotOverwriteTheReplacementsStatus() async throws {
        let (store, descriptor) = try makeDomain()
        try store.updateSyncState(reconcileAt: Date(), reconcileStatus: "completed")
        try store.setDomainStatus(identifier: descriptor.identifier, status: .healthy)
        let runtime = try XCTUnwrap(DomainEventRuntime(descriptor: descriptor, store: store, vault: MemoryCredentialVault()))
        await runtime.setConnectionState(.subscribed)

        await runtime.retire()
        await runtime.setConnectionState(.stopped)
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .healthy, "a retired runtime's stop is not the app quitting")
        await runtime.setConnectionState(.degraded)
        await runtime.markEventDegraded()
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .healthy, "the replacement owns the connection status")
        let state = await runtime.currentConnectionState()
        XCTAssertEqual(state, .degraded, "the runtime still records its own connection")

        await runtime.setConnectionState(.authExpired)
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .authExpired, "an expired sign-in still needs the user")
    }

    /// A check still running on a retired runtime that fails must not mark the Domain
    /// "checking" or "live updates unavailable" over the replacement's status.
    func testRetiredRuntimesFailedCheckLeavesTheReplacementsStatus() async throws {
        for retire in [false, true] {
            let (store, descriptor) = try makeDomain()
            let (registry, _) = try makeDomain()
            try registry.setDomainStatus(identifier: descriptor.identifier, status: .healthy)
            let runtime = try XCTUnwrap(DomainEventRuntime(descriptor: descriptor, store: store, registry: registry, vault: MemoryCredentialVault()))
            // Without its per-domain row the check fails before reaching the server.
            try store.removeDomainRecord(identifier: descriptor.identifier)
            if retire { await runtime.retire() }

            await runtime.reconcile(reason: "test")

            let status = try registry.domain(identifier: descriptor.identifier)?.status
            XCTAssertEqual(status, retire ? .healthy : .eventDegraded, retire ? "the replacement owns the Domain's status" : "a live runtime reports its failed check")
        }
    }

    func testRetiredCheckMayOnlySettleAStatusWaitingOnIt() {
        let replaceable = DomainEventRuntime.statusesRetiredCheckMayReplace
        XCTAssertTrue(replaceable.contains(.reconciling))
        for status: DomainStatus in [.offline, .eventDegraded, .authExpired, .rootUnavailable, .scopeConflict, .conflict, .permanentError] {
            XCTAssertFalse(replaceable.contains(status), "\(status) belongs to the replacement runtime or the user")
        }
        XCTAssertTrue(replaceable.isDisjoint(with: DomainStatus.lifecycleHold))
    }

    func testFallbackWaitsForTheConnectionAndTheInterval() async throws {
        let (store, descriptor) = try makeDomain()
        let runID = UUID()
        try store.startReconcile(runID: runID, scope: descriptor.currentRootURI, generation: 1, phase: "prepared", cursor: nil)
        try store.updateReconcile(runID: runID, phase: "failed", cursor: nil, state: "failed")
        let runtime = try XCTUnwrap(DomainEventRuntime(descriptor: descriptor, store: store, vault: MemoryCredentialVault()))

        var started = await runtime.startFallbackCheckIfDue(interval: 0)
        XCTAssertFalse(started, "no fallback check without a live connection")
        await runtime.setConnectionState(.subscribed)
        started = await runtime.startFallbackCheckIfDue(interval: FullCheckInterval.daily.seconds)
        XCTAssertFalse(started, "a failed check still counts as the last attempt")
    }

    // MARK: - Abandoned checks

    /// A check whose process was killed (an Xcode relaunch, a crash) never records its end. Its
    /// run stayed "active" with frozen numbers and the Domain stayed "checking" indefinitely.
    func testAbandonedCheckIsFailedAndTheDomainStopsChecking() async throws {
        let (store, descriptor) = try makeDomain()
        try store.updateSyncState(reconcileAt: Date().addingTimeInterval(-86_400), reconcileStatus: "completed")
        let runID = UUID()
        try store.startReconcile(runID: runID, scope: descriptor.currentRootURI, generation: 1, phase: "prepared", cursor: nil)
        try store.updateReconcile(runID: runID, phase: "scanning_normal", cursor: "page:4", state: "active", progress: (scanned: 1_500, expected: 6_000))
        try store.setDomainStatus(identifier: descriptor.identifier, status: .reconciling)
        let runtime = try XCTUnwrap(DomainEventRuntime(descriptor: descriptor, store: store, vault: MemoryCredentialVault()))

        var recovered = await runtime.recoverAbandonedCheck(now: Date())
        XCTAssertFalse(recovered, "a check that reported moments ago may still be running elsewhere")
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .reconciling)

        let later = Date().addingTimeInterval(DomainCheckProgress.staleAfter + 60)
        recovered = await runtime.recoverAbandonedCheck(now: later)
        XCTAssertTrue(recovered)
        XCTAssertNil(try store.activeCheckProgress(), "the frozen progress is gone")
        XCTAssertEqual(try store.activeReconcileRuns().first?.state, "failed")
        XCTAssertEqual(try store.activeReconcileRuns().first?.cursor, "page:4", "the next check resumes where it stopped")
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .healthy)
    }

    func testAbandonedFirstCheckDoesNotClaimTheDomainIsCurrent() async throws {
        let (store, descriptor) = try makeDomain()
        let runID = UUID()
        try store.startReconcile(runID: runID, scope: descriptor.currentRootURI, generation: 1, phase: "prepared", cursor: nil)
        try store.setDomainStatus(identifier: descriptor.identifier, status: .reconciling)
        let runtime = try XCTUnwrap(DomainEventRuntime(descriptor: descriptor, store: store, vault: MemoryCredentialVault()))
        await runtime.recoverAbandonedCheck(now: Date().addingTimeInterval(DomainCheckProgress.staleAfter + 60))
        XCTAssertEqual(try store.domain(identifier: descriptor.identifier)?.status, .eventDegraded)
    }

    func testResumedAttemptStartsCountingFromZero() throws {
        let (store, descriptor) = try makeDomain()
        let runID = UUID()
        try store.startReconcile(runID: runID, scope: descriptor.currentRootURI, generation: 1, phase: "prepared", cursor: nil)
        try store.updateReconcile(runID: runID, phase: "scanning_normal", cursor: "page:4", state: "failed", progress: (scanned: 1_500, expected: 6_000))
        try store.markReconcileAttempt(runID: runID)
        let progress = try XCTUnwrap(store.activeCheckProgress())
        XCTAssertEqual(progress.scannedItems, 0, "the previous attempt's count must not carry over")
        XCTAssertEqual(progress.expectedItems, 6_000)
    }

    // MARK: - Store

    func testStoreTracksAttemptsAndItemCount() throws {
        let (store, descriptor) = try makeDomain()
        XCTAssertNil(try store.lastFullCheckAttemptAt())
        XCTAssertEqual(try store.remoteItemCount(), 0)

        XCTAssertNil(try store.pendingFullCheck())
        let firstToken = try store.recordPendingFullCheck(reason: "connection_lost")
        let recorded = try XCTUnwrap(store.pendingFullCheck())
        XCTAssertEqual(recorded.token, firstToken)
        XCTAssertEqual(recorded.reason, "connection_lost")
        let secondToken = try store.recordPendingFullCheck(reason: "batch_truncated")
        try store.clearPendingFullCheck(matchingToken: firstToken)
        XCTAssertEqual(try store.pendingFullCheck()?.token, secondToken, "clearing an older token keeps a newer gap marker")
        try store.clearPendingFullCheck(matchingToken: secondToken)
        XCTAssertNil(try store.pendingFullCheck())

        let runID = UUID()
        try store.startReconcile(runID: runID, scope: descriptor.currentRootURI, generation: 1, phase: "prepared", cursor: nil)
        try store.updateReconcile(runID: runID, phase: "failed", cursor: "page:3", state: "failed")
        let firstAttempt = try XCTUnwrap(store.lastFullCheckAttemptAt())
        XCTAssertEqual(firstAttempt.timeIntervalSinceNow, 0, accuracy: 5)
        try store.markReconcileAttempt(runID: runID)
        XCTAssertEqual(try store.activeReconcileRuns().first?.state, "active")
        XCTAssertEqual(try store.activeReconcileRuns().first?.cursor, "page:3", "a resumed attempt keeps its cursor")

        func item(_ remoteID: String) -> RemoteItem {
            RemoteItem(remoteID: remoteID, parentIdentifier: NSFileProviderItemIdentifier.rootContainer.rawValue, name: "\(remoteID).txt", uri: "cloudreve://my/\(remoteID).txt", kind: .file, contentType: "public.data", size: 1, version: ItemVersion(content: Data(remoteID.utf8), metadata: Data(remoteID.utf8)))
        }
        let gone = item("r-gone")
        try store.insertItems([item("r-a"), item("r-b"), gone])
        var tombstone = gone
        tombstone.tombstone = true
        try store.insertItem(tombstone)
        XCTAssertEqual(try store.remoteItemCount(), 2, "deleted items do not count")
    }

    // MARK: - Fixture

    private func makeDomain() throws -> (SQLiteStateStore, DomainDescriptor) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nimbussync-full-check-\(UUID().uuidString).sqlite3")
        cleanup.append(url)
        let store = try SQLiteStateStore(url: url)
        let scope = try RemoteScope(origin: "https://example.com", accountID: "account", rootURI: "cloudreve://my/")
        let descriptor = DomainDescriptor(identifier: "crd-44444444-4444-4444-8444-444444444444", displayName: "Full check", scope: scope, rootRemoteID: "root", accountID: "account", secretReference: "credential-ref", capabilitySnapshot: .cloudreveV4(serverVersion: nil))
        try store.registerDomain(descriptor)
        return (store, descriptor)
    }

    private func makeWiredRuntime(store: SQLiteStateStore, descriptor: DomainDescriptor, quietPeriod: TimeInterval = 0.05) throws -> (DomainEventRuntime, MemoryCredentialVault) {
        let vault = MemoryCredentialVault()
        try vault.write(Credential(accessToken: "test-access", refreshToken: "test-refresh", accessExpiry: Date().addingTimeInterval(3_600)), reference: descriptor.secretReference)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FullCheckWireURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let refresh = CredentialRefreshService(vault: vault, lockURL: nil, session: session)
        let runtime = try XCTUnwrap(DomainEventRuntime(
            descriptor: descriptor,
            store: store,
            vault: vault,
            session: session,
            credentialRefresh: refresh,
            workingSetSignaller: NoopWorkingSetSignaller(),
            gapCheckQuietPeriod: quietPeriod
        ))
        return (runtime, vault)
    }

    private func waitUntilIdle(_ runtime: DomainEventRuntime) async throws {
        for _ in 0..<500 {
            if await !runtime.isRunningFullCheck() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("full check did not finish in time")
    }

    private func waitForRootRequests(_ count: Int) async throws {
        for _ in 0..<300 {
            if FullCheckWireURLProtocol.rootInfoRequests.value() >= count { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("no full check started")
    }

    private func insertItems(_ store: SQLiteStateStore, count: Int = 100) throws {
        try store.insertItems((0..<count).map { index in
            RemoteItem(remoteID: "r-\(index)", parentIdentifier: NSFileProviderItemIdentifier.rootContainer.rawValue, name: "\(index).txt", uri: "cloudreve://my/\(index).txt", kind: .file, contentType: "public.data", size: 1, version: ItemVersion(content: Data("\(index)".utf8), metadata: Data("\(index)".utf8)))
        })
    }

    /// Naming the Domain root keeps a change off the network: the scope guard rejects it.
    private static func hint(at receivedAt: Date) -> RemoteEventHint {
        RemoteEventHint(kind: .file, remoteID: "root", fromURI: "/", receivedAt: receivedAt)
    }

    /// One server flush: changes a millisecond apart on the wire.
    private func sendBatch(_ runtime: DomainEventRuntime, count: Int, at start: Date) async {
        for index in 0..<count { await runtime.handle(hint: Self.hint(at: start.addingTimeInterval(Double(index) * 0.001))) }
    }

    private static let emptyRootResponder: @Sendable (URLRequest) -> (Int, Data) = { request in
        if request.url?.path == "/api/v4/file/info" {
            let data = try! JSONSerialization.data(withJSONObject: ["code": 0, "data": ["type": 1, "id": "root", "name": "", "path": "cloudreve://my"]])
            return (200, data)
        }
        let data = try! JSONSerialization.data(withJSONObject: ["code": 0, "data": ["files": [], "pagination": ["page": 1, "page_size": 500, "total_items": 0]]])
        return (200, data)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    @discardableResult
    func increment() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
    func value() -> Int { lock.lock(); defer { lock.unlock() }; return count }
}

private struct NoopWorkingSetSignaller: WorkingSetSignaller {
    func signalWorkingSet() async throws {}
}

private final class FullCheckWireURLProtocol: URLProtocol {
    nonisolated(unsafe) static var responder: (@Sendable (URLRequest) -> (Int, Data))?
    /// Every full check starts by fetching the Domain root.
    nonisolated(unsafe) static var rootInfoRequests = LockedCounter()

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "example.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if request.url?.path == "/api/v4/file/info" { Self.rootInfoRequests.increment() }
        guard let url = request.url, let (status, body) = Self.responder?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private struct DelegateRecord: Sendable {
    var subscriptions: [Bool] = []
    var keepAlives = 0
    var ignored = 0
    var reconciles: [String] = []
    var states: [ConnectionState] = []
    var ends: [EventStreamEnd] = []
    var degraded = 0
}

private actor RecordingSupervisorDelegate: EventSupervisorDelegate {
    private(set) var record = DelegateRecord()
    func handle(hint: RemoteEventHint) async {}
    func markEventDegraded() async { record.degraded += 1 }
    func streamEnded(_ end: EventStreamEnd) async { record.ends.append(end) }
    func reconcile(reason: String) async { record.reconciles.append(reason) }
    func setConnectionState(_ state: ConnectionState) async { record.states.append(state) }
    func subscriptionConfirmed(resumed: Bool) async { record.subscriptions.append(resumed) }
    func keepAliveReceived() async { record.keepAlives += 1 }
    func ignoredUnrecognizedEvent() async { record.ignored += 1 }
}

private actor ScriptedStream: EventStream {
    private var events: [SSEEvent]
    init(events: [SSEEvent]) { self.events = events }
    func next() async throws -> SSEEvent? { events.isEmpty ? nil : events.removeFirst() }
}

/// Delivers its script, each event after its delay, then either fails or stays open until
/// cancelled, like a live connection.
private actor TimedStream: EventStream {
    private var script: [(TimeInterval, SSEEvent)]
    private let failure: Error?
    private var cancelled = false
    private var waiter: CheckedContinuation<SSEEvent?, Error>?

    init(script: [(TimeInterval, SSEEvent)], failure: Error? = nil) {
        self.script = script
        self.failure = failure
    }

    func next() async throws -> SSEEvent? {
        if cancelled { return nil }
        if !script.isEmpty {
            let (delay, event) = script.removeFirst()
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            if cancelled { return nil }
            var stamped = event
            stamped.receivedAt = Date()
            return stamped
        }
        if let failure { throw failure }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func cancel() async {
        cancelled = true
        waiter?.resume(returning: nil)
        waiter = nil
    }
}

private actor TimedStreamFactory: EventStreamFactory {
    private let make: @Sendable (Int) -> TimedStream
    private(set) var openCount = 0
    init(make: @escaping @Sendable (Int) -> TimedStream) { self.make = make }
    func open() async throws -> EventStream {
        defer { openCount += 1 }
        return make(openCount)
    }
}

private actor ScriptedStreamFactory: EventStreamFactory {
    private var scripts: [[SSEEvent]]
    private(set) var openCount = 0
    init(scripts: [[SSEEvent]]) { self.scripts = scripts }
    func open() async throws -> EventStream {
        openCount += 1
        return ScriptedStream(events: scripts.isEmpty ? [] : scripts.removeFirst())
    }
}

/// What Cloudreve actually sends (gin's `c.SSEvent`), fed byte by byte as the stream reads it.
final class SSEByteFeederTests: XCTestCase {
    func testEventsAreDispatchedAtTheEmptyLineThatEndsThem() throws {
        let wire = "event:resumed\ndata:null\n\nevent:event\ndata:{\"type\":\"create\",\"file_id\":\"a1\",\"from\":\"/x.txt\",\"to\":\"\"}\n\nevent:keep-alive\ndata:null\n\n"
        var feeder = SSEByteFeeder()
        var events: [SSEEvent] = []
        for byte in Array(wire.utf8) { events += try feeder.append(byte) }
        XCTAssertEqual(events.map(\.event), ["resumed", "event", "keep-alive"], "each event arrives as soon as its empty line does, not when the stream ends")
        XCTAssertTrue(events[1].data.contains("\"file_id\":\"a1\""))
        XCTAssertEqual(try feeder.finish(), [])
    }

    func testCarriageReturnLineEndingsAlsoEndEvents() throws {
        var feeder = SSEByteFeeder()
        var events: [SSEEvent] = []
        for byte in Array("event:subscribed\r\ndata:null\r\n\r\n".utf8) { events += try feeder.append(byte) }
        XCTAssertEqual(events.map(\.event), ["subscribed"])
    }

    func testAnEndlessLineIsRejected() {
        var feeder = SSEByteFeeder(maximumLineBytes: 64)
        XCTAssertThrowsError(try (0..<100).forEach { _ in _ = try feeder.append(UInt8(ascii: "x")) })
    }
}
