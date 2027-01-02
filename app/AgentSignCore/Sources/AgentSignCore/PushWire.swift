import CryptoKit
import Foundation
import Security

/// What a push says about a request (design: "Push"). Apple sees a fixed text and a sealed part,
/// `b`, that only this phone can open. A relay that has no notification key yet sends the old
/// form, with `rid` and `rk` in the open.
///
/// Nothing here is proof: the card comes only from the signed answer of the pinned relay.
public enum PushWire {
    public enum Opened: Equatable {
        case request(Relay, rid: String, exp: Int?)
        /// The request ended, so its banner can go.
        case ended(Relay, rid: String)
        /// The push was read, and it is not from a paired relay.
        case unknown
        /// The keychain or the relays cannot be read, as before the first unlock after a start.
        case unreadable
        /// There is no request in the push.
        case empty
    }

    /// The one way to read a push: for the service, the content extension, and the app.
    public static func open(_ info: [AnyHashable: Any]) -> Opened {
        var keys: [String: [Data]] = [:]
        if info["b"] != nil {
            do { keys = try NotifyKeys.all() } catch { return .unreadable }
        }
        let f = fields(info, keys: keys)
        if f == nil && info["b"] == nil { return .empty }
        guard let relays = Store.readRelays() else { return .unreadable }
        if let f, let relay = relays.first(where: { $0.rk == f.rk }) {
            return f.end ? .ended(relay, rid: f.rid) : .request(relay, rid: f.rid, exp: f.exp)
        }
        // A key that a relay has, but that is not here now, is a read error too.
        if f == nil, relays.contains(where: { keys[$0.rk] == nil && Store.pushSent($0.rk)?.key != nil }) { return .unreadable }
        return .unknown
    }

    /// The payload for the banner of an opened push, in the old form. The card, the tap, and
    /// `Banners` then need no key, also after the owner forgot the relay.
    public static func banner(_ info: [AnyHashable: Any], relay: Relay, rid: String, exp: Int?) -> [AnyHashable: Any] {
        var out = info
        out["b"] = nil
        out["rid"] = rid
        out["rk"] = relay.rk
        out["exp"] = exp
        return out
    }

    /// The owner wants the banners of this relay, and its ticket ends in less than 14 days. Only the app makes a new one,
    /// so the owner must open it.
    public static func ticketEndsSoon(_ rk: String, now: Date = Date()) -> Bool {
        // The relay may not know yet that they are off.
        guard Store.banners(rk, by: .gateway) == true else { return false }
        return Store.pushSent(rk)?.ticket.map { TimeInterval($0.ends) - now.timeIntervalSince1970 < 14 * 86400 } ?? false
    }

    /// True when a request with this end is over, also when the clock of the relay is slow. Before that, only the
    /// relay knows, and its signed answer decides.
    static func isOver(_ exp: Int, now: Date) -> Bool { TimeInterval(exp) + TimeLeft.clockLimit <= now.timeIntervalSince1970 }

    struct Fields: Equatable {
        var rid, rk: String
        var exp: Int?
        var end = false
    }

    /// `keys`: the notification keys of each relay, by rk. When there is a sealed part, only that
    /// part counts. A relay can speak only for itself.
    static func fields(_ info: [AnyHashable: Any], keys: [String: [Data]]) -> Fields? {
        if let b = info["b"] {
            guard let text = b as? String, let blob = Data(base64Encoded: text) else { return nil }
            for (rk, list) in keys {
                for k in list {
                    if let f = unseal(blob, key: k), f.rk == rk { return f }
                }
            }
            return nil
        }
        guard let rk = info["rk"] as? String else { return nil }
        let exp = info["exp"] as? Int
        if let rid = info["rid"] as? String { return Fields(rid: rid, rk: rk, exp: exp) }
        return (info["clear"] as? String).map { Fields(rid: $0, rk: rk, exp: exp, end: true) }
    }

    /// AES-256-GCM: nonce (12), then the text that spaces fill to 128 bytes, then the tag (16).
    static func unseal(_ blob: Data, key: Data) -> Fields? {
        struct Text: Decodable { var v: Int; var op, rid, rk: String; var exp: Int }
        guard blob.count == 12 + 128 + 16, let box = try? AES.GCM.SealedBox(combined: blob),
              let d = try? AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: Data("agent-sign-push-blob-v1".utf8)),
              let t = try? JSONDecoder().decode(Text.self, from: d),
              t.v == 1, ["new", "end"].contains(t.op) else { return nil }
        return Fields(rid: t.rid, rk: t.rk, exp: t.exp, end: t.op == "end")
    }
}

/// Another relay needs its notification key first.
struct TooManyRelays: Error, CustomStringConvertible {
    var description: String { "This iPhone takes banners from at most \(NotifyKeys.limit) relays." }
}

/// The notification keys: for each relay, 32 random bytes that seal its pushes to this phone. They
/// are in the shared keychain group, readable after the first unlock. The app writes them, and the
/// extensions only read.
///
/// A relay can have a new key and the one before it at the same time, for pushes under way.
enum NotifyKeys {
    /// A push is tried with the keys of at most this many relays. A relay past that gets no key,
    /// and sends the old form.
    static let limit = 16

    private static let items = PushItems(name: "push")

    /// The keys of each relay, by rk, the newest first. Throws when the keychain cannot be read.
    static func all() throws -> [String: [Data]] {
        var out: [String: [Data]] = [:]
        for rk in try items.accounts() {
            // Nil: the app deleted it in the meantime.
            guard let d = try items.data(rk) else { continue }
            out[rk] = stride(from: 0, to: d.count, by: 32).map { Data(d.dropFirst($0).prefix(32)) }
        }
        return out
    }

    /// The newest key of a relay. Makes the first one. Nil past the limit.
    static func current(_ rk: String) throws -> Data? {
        let all = try all()
        if let k = all[rk]?.first { return k }
        guard all.count < limit else { return nil }
        let k = random()
        try write([k], rk)
        return k
    }

    /// Makes a new key and keeps the one before it.
    static func renew(_ rk: String) throws {
        if let old = try all()[rk]?.first { try write([random(), old], rk) }
    }

    static func dropOld(_ rk: String) throws {
        if let k = try all()[rk], k.count > 1 { try write([k[0]], rk) }
    }

    /// Deletes the keys of every other relay.
    static func keepOnly(_ rks: [String]) throws { try items.keepOnly(rks) }

    /// Names a key without telling it.
    static func id(_ key: Data) -> String { Data(SHA256.hash(data: key).prefix(8)).hex }

    private static func random() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

    private static func write(_ keys: [Data], _ rk: String) throws { try items.write(keys.reduce(Data(), +), rk) }
}

/// Secrets for the pushes, one for each relay, by rk. The shared keychain group holds them, readable after
/// the first unlock, on this device only.
struct PushItems {
    /// The end of the service name of the items.
    let name: String

    private var base: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "\(PhoneKey.keyPrefix).\(name)",
         kSecAttrAccessGroup as String: Keys.keychainGroup]
    }

    private func item(_ rk: String) -> [String: Any] { base.merging([kSecAttrAccount as String: rk]) { $1 } }

    /// Nil when there is no such item.
    private func read<T>(_ q: [String: Any], as type: T.Type) throws -> T? {
        var found: CFTypeRef?
        let status = Keys.copyMatching(q as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let value = found as? T else { throw KeyError("Cannot read the keychain (\(status)).") }
        return value
    }

    /// Apple does not allow the data of all passwords in one query. So list them, then read each.
    func accounts() throws -> [String] {
        var q = base
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        q[kSecReturnAttributes as String] = true
        return try (read(q, as: [[String: Any]].self) ?? []).compactMap { $0[kSecAttrAccount as String] as? String }
    }

    func data(_ rk: String) throws -> Data? {
        var q = item(rk)
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        q[kSecReturnData as String] = true
        return try read(q, as: Data.self)
    }

    /// Deletes the item of every other relay.
    func keepOnly(_ rks: [String]) throws {
        for rk in try accounts() where !rks.contains(rk) { _ = Keys.deleteItem(item(rk) as CFDictionary) }
    }

    func write(_ value: Data, _ rk: String) throws {
        var status = Keys.updateItem(item(rk) as CFDictionary, [kSecValueData as String: value] as CFDictionary)
        if status == errSecItemNotFound {
            var q = item(rk)
            q[kSecValueData as String] = value
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = Keys.addItem(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeyError("Cannot write the keychain (\(status)).") }
    }
}

/// What the app last told a relay about its banners.
public struct PushSent: Codable, Equatable {
    /// The push address, only for a relay that sends direct. Empty in every other case.
    var token, env: String
    /// `NotifyKeys.id` of the notification key. Nil: the relay does not take one.
    var key: String?
    var app: AppBuild?
    var at: Date
    /// The ticket for the push service, for a relay that sends through it.
    var ticket: TicketSent?
}

extension RelayClient {
    /// Brings the push address, the notification key, and the build of the app on this relay up to
    /// date. `push`: what the relay said just now. `topic`: the bundle ID of the app. `force`: the
    /// owner asked for it, so a dropped address goes again at once. Do not run two at the same time.
    ///
    /// Only a relay whose banners the owner turned on gets the address. A relay with a push service gets a
    /// ticket in its place, and never the address. `gate`: only an open one lets a ticket out.
    public func syncPush(_ push: RelayStatus.Push?, app: AppBuild?, topic: String, gateway: PushGateway? = nil, gate: SignificantChange.Gate = .open, force: Bool = false, now: Date = Date()) async throws {
        let rk = relay.rk, mark = Store.pushMark(rk), last = Store.pushSent(rk)
        // The owner may have forgotten the relay in the meantime.
        guard Store.relay(rk: rk) != nil else { return }
        var want = PushSent(token: "", env: Store.apnsEnv, at: now)
        var key: Data?, seal: (token: String, pushKey: Data, gateway: PushGateway)?
        let offer = BannerOffer.of(push, topic: topic, gateway: gateway, env: want.env)
        let isYes = offer != .notPossible && Store.banners(rk, by: offer.path) == true
        // The relay keeps what it has until iOS answers.
        if isYes, offer == .gateway, gate == .wait { return }
        if isYes, offer != .gateway || gate == .open {
            // iOS gives the address later. Until then the one on the relay may still be good, and an
            // empty one would say that the owner wants no banners.
            guard let t = Store.apnsToken else { return }
            if offer == .gateway {
                guard let gateway, let pushKey = push?.pushKey else { return }
                seal = (t, pushKey, gateway)
                want.ticket = TicketSent(token: t, pushKey: pushKey, gateway: gateway, made: now)
            } else {
                want.token = t
            }
        }
        let wantsBanners = !want.token.isEmpty || want.ticket != nil
        // An older relay ignores both, and still answers ok. It gets them when it can take them.
        if push != nil {
            want.app = app
            if wantsBanners { key = try NotifyKeys.current(rk) }
            // The relay takes no ticket without the key.
            if seal != nil, key == nil { throw TooManyRelays() }
            want.key = key.map(NotifyKeys.id)
        }
        if let last {
            var same = want
            same.at = last.at
            let age = now.timeIntervalSince(last.at)
            if !force, let old = last.ticket, let new = want.ticket, old.isGood(for: new) { same.ticket = old }
            let dropped = push?.state == "no_address" && wantsBanners && (force || !(0..<600).contains(age))
            if same == last && !dropped {
                if want.key != nil && age >= 24 * 3600 { try NotifyKeys.dropOld(rk) }
                return
            }
        }
        var ticket: (sealed: Data, ends: Int)?
        if let seal, let ends = want.ticket?.ends {
            ticket = (try PushTicket(token: seal.token, pushKey: seal.pushKey, owner: .current(rk), ends: ends).sealed(to: seal.gateway), ends)
        }
        try await sendToken(want.token, env: want.env, notifyKey: key, ticket: ticket, app: want.app)
        Store.setPushSent(want, rk, mark: mark)
    }

    /// After a pairing: the relay knows no push address and no notification key of this phone. A
    /// key that it had before gets a successor, and the owner is asked about banners again.
    /// Also after the owner forgot the relay: then its keys go.
    public static func forgetPush(_ rk: String) {
        if Store.pushSent(rk)?.key != nil { try? NotifyKeys.renew(rk) }
        Store.setPushSent(nil, rk)
        for path in BannerPath.allCases { Store.setBanners(nil, rk, by: path) }
        try? TicketOwner.keepOnly(Store.relays.map(\.rk))
        try? NotifyKeys.keepOnly(Store.relays.map(\.rk))
    }
}
