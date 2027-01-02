import Foundation
import XCTest
@testable import AgentSignCore

/// Two requests in one notification: the second one waits for the first.
@MainActor
final class NotificationCardsTests: XCTestCase {
    private var worlds: [String: RequestControllerTests.World] = [:]
    private var made: [String: RequestController] = [:]
    private var removed: [String] = []
    private var closes = 0
    private var now = Date(timeIntervalSince1970: 1_000)
    private let relay = CoreTests().relay

    private lazy var cards = NotificationCards(make: { [unowned self] i in
        let w = RequestControllerTests.World()
        w.trustHost()
        w.reply = .success(w.login())
        worlds[i.rid] = w
        let c = w.controller()
        made[i.rid] = c
        return c
    }, removeBanner: { [unowned self] in removed.append($0) }, close: { [unowned self] in closes += 1 }, now: { [unowned self] in now })

    override func tearDown() async throws { worlds.values.forEach { $0.stopped = true } }

    private func add(_ rid: String, exp: Int? = nil) { cards.add(.init(notification: "n-\(rid)", relay: relay, rid: rid, exp: exp)) }

    /// The owner denies, and the card closes after its result.
    private func deny(_ rid: String) async throws {
        let w = try XCTUnwrap(worlds[rid]), c = try XCTUnwrap(made[rid])
        c.appeared()
        await w.pass(1.4)
        w.answerReply = .success(w.ended("denied"))
        c.perform(.deny)
        await w.pass(1)
        XCTAssertEqual(c.phase, .denied)
        await w.pass(4)
    }

    func testANewRequestWaitsForTheOpenOne() async throws {
        add("a")
        await worlds["a"]?.pass(1.4)
        add("b")
        XCTAssertTrue(cards.current === made["a"], "the second push took the place of the first")
        XCTAssertNil(made["b"])
        XCTAssertEqual(made["a"]?.card.footer.right, "1 more waiting")
        add("c")
        XCTAssertEqual(made["a"]?.waiting, 2)

        try await deny("a")
        XCTAssertTrue(cards.current === made["b"])
        XCTAssertEqual(made["b"]?.waiting, 1)
        XCTAssertEqual(removed, ["n-a"])
        XCTAssertEqual(closes, 0, "a request still waits")

        // Something late of the first card does not close the second one.
        made["a"]?.onFinished?()
        XCTAssertTrue(cards.current === made["b"])
        XCTAssertEqual(removed, ["n-a"])

        try await deny("b")
        try await deny("c")
        XCTAssertEqual(removed, ["n-a", "n-b", "n-c"])
        XCTAssertEqual(closes, 1)
    }

    func testTheSamePushTwiceIsOneRequest() {
        add("a")
        add("a")
        add("b")
        add("b")
        XCTAssertEqual(made["a"]?.waiting, 1)
    }

    func testARequestThatEndedInTheQueueDoesNotShow() async throws {
        add("a", exp: 1_050)
        add("b", exp: 1_010)
        XCTAssertEqual(made["a"]?.waiting, 1)
        // The clock of the relay can be slow by up to 120 seconds.
        now += 129
        add("c", exp: 1_010)
        XCTAssertEqual(made["a"]?.waiting, 2)
        now += 1
        add("d", exp: 1_005)
        XCTAssertEqual(made["a"]?.waiting, 0)
        try await deny("a")
        XCTAssertNil(made["b"])
        XCTAssertEqual(closes, 1)
        // The notification can still be open for a moment.
        add("e")
        XCTAssertTrue(cards.current === made["e"])
    }

    private func banner(_ rid: String, exp: Int? = nil) -> NotificationCards.Item { .init(notification: "n-\(rid)", relay: relay, rid: rid, exp: exp) }

    /// iOS 26 gives a new push only to the list of the banners, not to the open card.
    func testTheCardFindsTheRequestsOfTheOtherBanners() async throws {
        cards.sync([banner("early")])
        XCTAssertNil(cards.current, "a card opens only for the banner that the owner holds")
        add("a")
        cards.sync([banner("early"), banner("a"), banner("old", exp: 880)])
        XCTAssertTrue(cards.current === made["a"])
        XCTAssertEqual(made["a"]?.waiting, 1)
        // Just over by the clock of this device. The clock of the relay can be slow.
        cards.sync([banner("early"), banner("a"), banner("old", exp: 880), banner("slow", exp: 881)])
        XCTAssertEqual(made["a"]?.waiting, 2)
        cards.sync([banner("early"), banner("a")])
        cards.sync([banner("early"), banner("a"), banner("late")])
        XCTAssertEqual(made["a"]?.waiting, 2)
        // Another device answered it, so its banner is gone.
        cards.sync([banner("a"), banner("late")])
        XCTAssertEqual(made["a"]?.waiting, 1)

        try await deny("a")
        XCTAssertTrue(cards.current === made["late"])
        // The banner of the first request goes away a moment later.
        cards.sync([banner("a"), banner("late")])
        XCTAssertEqual(made["late"]?.waiting, 0, "an answered request came back")
        try await deny("late")
        XCTAssertEqual(closes, 1)
        cards.sync([banner("late")])
        XCTAssertEqual(removed, ["n-a", "n-late"])
        XCTAssertTrue(cards.current === made["late"])
    }

    /// A push that iOS gives to the open card can come before its banner is in the list.
    func testARequestWithNoBannerYetStays() {
        add("a")
        add("b")
        cards.sync([banner("a")])
        XCTAssertEqual(made["a"]?.waiting, 1)
    }
}
