import Foundation

/// The requests of an open notification, one card at a time and the oldest first. A new push must not
/// take the place of the request that the owner reads. iOS 26 does not give it to the open card, so the
/// card also looks at the banners: see `sync`.
@MainActor
public final class NotificationCards: ObservableObject {
    public struct Item {
        /// The ID of the notification.
        public var notification: String
        public var relay: Relay
        public var rid: String
        public var exp: Int?
        /// What the service extension fetched, as JSON. It can hold 1 MiB, so only the card that opens reads it.
        /// The controller checks its signature again.
        public var cached: Data?

        public init(notification: String, relay: Relay, rid: String, exp: Int? = nil, cached: Data? = nil) {
            self.notification = notification
            self.relay = relay
            self.rid = rid
            self.exp = exp
            self.cached = cached
        }

        fileprivate var key: [String] { [relay.rk, rid] }
        fileprivate func isSame(_ o: Item) -> Bool { key == o.key }
    }

    /// The card on the screen. It stays after the last request, until the notification is gone.
    @Published public private(set) var current: RequestController?
    private var item: Item?
    private var queue: [Item] = []
    /// The requests with a banner at the last look.
    private var listed: Set<[String]> = []
    /// The requests whose card is done. Their banners go away a moment later.
    private var done: Set<[String]> = []
    private let make: (Item) -> RequestController
    private let removeBanner: (String) -> Void
    private let close: () -> Void
    private let now: () -> Date

    /// `removeBanner` gets the ID of a notification whose request is done. `close`: no request waits.
    public init(make: @escaping (Item) -> RequestController, removeBanner: @escaping (String) -> Void, close: @escaping () -> Void,
                now: @escaping () -> Date = { Date() }) {
        self.make = make
        self.removeBanner = removeBanner
        self.close = close
        self.now = now
    }

    public func add(_ new: Item) {
        // iOS gives the same notification again when its text changed.
        guard !done.contains(new.key), !([item].compactMap { $0 } + queue).contains(where: new.isSame) else { return }
        guard item != nil else { return show(new) }
        queue.append(new)
        count()
        guard let exp = new.exp else { return }
        // A request that ends in the queue waits no more.
        let left = max(0, TimeInterval(exp) + TimeLeft.clockLimit - now().timeIntervalSince1970)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(min(left, 3600)))
            self?.count()
        }
    }

    /// `banners`: every request that has a banner now, the oldest first. One that lost its banner was
    /// answered on another device, or it ended, so it waits no more.
    public func sync(_ banners: [Item]) {
        guard current != nil else { return }
        queue.removeAll { i in listed.contains(i.key) && !banners.contains(where: i.isSame) }
        listed = Set(banners.map(\.key))
        let time = now()
        for i in banners where i.exp.map({ !PushWire.isOver($0, now: time) }) ?? true { add(i) }
        count()
    }

    private func show(_ i: Item) {
        let c = make(i)
        item = i
        c.onFinished = { [weak self, weak c] in
            if let c { self?.finished(c) }
        }
        current = c
        count()
        c.start()
    }

    /// A card that is done closes only itself.
    private func finished(_ c: RequestController) {
        guard c === current, let old = item else { return }
        item = nil
        done.insert(old.key)
        removeBanner(old.notification)
        dropEnded()
        if queue.isEmpty { close() } else { show(queue.removeFirst()) }
    }

    private func dropEnded() {
        queue.removeAll { $0.exp.map { PushWire.isOver($0, now: now()) } ?? false }
    }

    private func count() {
        dropEnded()
        if let current, current.waiting != queue.count { current.waiting = queue.count }
    }
}
