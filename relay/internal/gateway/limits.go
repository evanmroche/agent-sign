package gateway

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"maps"
	"net/netip"
	"slices"
	"sync"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/pushwire"
)

// The limits (design: "The push service").
const (
	shortTime = pushwire.ShortTime
	day       = pushwire.Day

	ticketShort, ticketDay = pushwire.TicketShort, pushwire.TicketDay
	phoneShort, phoneDay   = 40, 400

	// The reserve: what a ticket gets when the other tickets of its phone used up the limits of the phone. Only a ticket
	// that had a good push in the last knownLife has one. Otherwise two tickets could silence each other relay. The
	// privacy policy says that the service keeps nothing for longer than about 24 hours.
	reserveShort, reserveDay = 5, 50
	knownLife                = day

	// For each IPv4 address and each IPv6 /64. An IPv6 /48 gets networkShare times as much.
	addressCalls = 600 // an hour
	addressFails = 60  // an hour
	addressOpen  = 5   // at one time
	// addressUnsent is the most pushes in shortTime that Apple did not take for a reason of its own. They use up no
	// other limit, so this one keeps a stranger from sending them without end.
	addressUnsent = 60
	// addressClocks is how many calls with a wrong clock are no failure, in an hour.
	addressClocks = 20
	networkShare  = 10
	// clockCallers is how many addresses with a wrong clock in an hour, and no good push between, make an alarm: then
	// the clock of the service is probably the wrong one. An IPv6 /48 counts as one address.
	clockCallers = 3

	// allOpen is the most open calls of all callers. hard_limit in fly.toml must be higher.
	allOpen = 200

	// After deadTokens dead push addresses in an hour, a caller that sent one of them waits. After
	// deadMost, each new caller waits too.
	deadTokens = 2000
	deadMost   = 5000

	// nonceLife starts at the time that the call names. It is longer than a call can stay good.
	nonceLife = pushwire.MaxSkew + time.Minute
	// fullWait is what a caller waits when a table has no room.
	fullWait = time.Minute
)

// The most entries of each table. A push that passes adds one entry to each table of pushes.
// The daily cap can pass twice in 24 hours, so it alone never fills them.
const (
	maxNetworks = 100000
	maxHosts    = 50000
	// maxNetworkHosts is the most /64s of one /48 with limits of their own. So one /48 cannot fill the table.
	maxNetworkHosts = 250
	maxPushes       = 2 * maxCap
	// maxKnown is the most tickets of one phone with a reserve, and maxKnownTotal of all phones.
	maxKnown      = 8
	maxKnownTotal = 2 * maxCap
)

// window counts in a fixed time that starts with the first use.
type window struct {
	start time.Time
	n     int
}

// wait returns 0 when there is room for one more, or the time until there is.
func (w *window) wait(now time.Time, most int, per time.Duration) time.Duration {
	if w.over(now, per) {
		*w = window{start: now}
	}
	if w.n < most {
		return 0
	}
	return per - now.Sub(w.start)
}

func (w *window) over(now time.Time, per time.Duration) bool {
	age := now.Sub(w.start)
	return age < 0 || age >= per
}

// giveBack takes one use back, if the window that began at start still counts.
func (w *window) giveBack(start time.Time) {
	if w.start.Equal(start) && w.n > 0 {
		w.n--
	}
}

// key stands for an address, a ticket, a phone, or a nonce. It is a keyed hash, so the memory holds
// none of them in the clear.
type key [16]byte

type address struct {
	calls, fails, dead, unsent, clocks window

	open int
	// For a /48: its entries in hosts. For a /64: the /48 that counts it.
	hosts   int
	network key
	// good is when Apple last took a push from here.
	good time.Time
}

type pushes struct{ short, day window }

// knownTicket is a ticket that had a good push.
type knownTicket struct {
	ticket key
	good   time.Time // the last one
	used   pushes    // of its reserve
}

type limits struct {
	secret []byte
	cap    int

	mu       sync.Mutex
	networks map[key]address // IPv4 addresses and IPv6 /48s
	hosts    map[key]address // IPv6 /64s
	open     int
	tickets  map[key]pushes
	phones   map[key]pushes
	nonces   map[key]time.Time // until when to keep each one
	total    window
	dead     window

	// The callers with a wrong clock since the last good push, at most clockCallers, and the last time of each one.
	clockOff map[key]time.Time

	known      map[key][]knownTicket // for each phone
	knownTotal int
}

func newLimits(dailyCap int) *limits {
	secret := make([]byte, 32)
	rand.Read(secret)
	return &limits{secret: secret, cap: dailyCap, networks: map[key]address{}, hosts: map[key]address{},
		tickets: map[key]pushes{}, phones: map[key]pushes{}, nonces: map[key]time.Time{}, known: map[key][]knownTicket{}, clockOff: map[key]time.Time{}}
}

func (l *limits) key(kind, value string) (k key) {
	m := hmac.New(sha256.New, l.secret)
	m.Write([]byte(kind + "\n" + value))
	copy(k[:], m.Sum(nil))
	return k
}

// place is one entry that counts a caller. share multiplies its limits.
type place struct {
	table map[key]address
	key   key
	share int
	// The windows that hold what this call has reserved.
	fails, dead time.Time
}

// caller is one open call. begin makes it, and end must follow.
type caller struct{ places []place }

// places returns the entries of an address. An IPv6 address counts for its /64 and, with higher
// limits, for its /48: one customer often has a whole /48, but a /48 can also hold many customers.
func (l *limits) places(a netip.Addr) []place {
	a = a.Unmap().WithZone("")
	if a.Is4() {
		return []place{{table: l.networks, key: l.key("address", a.String()), share: 1}}
	}
	network, _ := a.Prefix(48)
	host, _ := a.Prefix(64)
	return []place{{table: l.networks, key: l.key("address", network.String()), share: networkShare},
		{table: l.hosts, key: l.key("address", host.String()), share: 1}}
}

// verdict is what a limit says. The zero value lets the call pass.
type verdict struct {
	replay bool
	wait   time.Duration
	capped bool // the daily cap is the cause of wait
	busy   bool // too many calls are open: another try can pass soon
	full   bool // busy, because of the calls of all callers
}

// begin counts a call from an address and opens it. It also reserves a failure, so that calls at one
// time cannot pass the limit together. The caller is nil when the call must not go on.
func (l *limits) begin(addr netip.Addr, now time.Time) (*caller, verdict) {
	c := &caller{}
	all := l.places(addr)
	l.mu.Lock()
	defer l.mu.Unlock()
	var v verdict
	var entries []address
	for _, p := range all {
		a, known := p.table[p.key]
		if !known && p.share == 1 && len(all) > 1 {
			if len(l.hosts) >= maxHosts || entries[0].hosts >= maxNetworkHosts {
				continue // the limits of the /48 still count
			}
			entries[0].hosts++
			a.network = all[0].key
		}
		if !known && len(p.table) >= maxNetworks {
			return nil, verdict{wait: fullWait}
		}
		v.wait = max(v.wait, a.calls.wait(now, addressCalls*p.share, time.Hour))
		if w := a.fails.wait(now, addressFails*p.share, time.Hour); w > 0 {
			if a.fails.n-a.open < addressFails*p.share {
				v.busy = true // the open calls hold the last places, and can give them back
			} else {
				v.wait = max(v.wait, w)
			}
		}
		v.busy = v.busy || a.open >= addressOpen*p.share
		a.calls.n++
		a.fails.n++
		a.open++
		p.fails = a.fails.start
		c.places, entries = append(c.places, p), append(entries, a)
	}
	if v.wait == 0 && !v.busy && l.open >= allOpen {
		v.busy, v.full = true, true
	}
	if v.wait > 0 || v.busy {
		return nil, v
	}
	for i, p := range c.places {
		p.table[p.key] = entries[i]
	}
	l.open++
	return c, verdict{}
}

// change updates each entry of c. The lock must be held.
func (c *caller) change(f func(*place, *address)) {
	for i := range c.places {
		p := &c.places[i]
		if a, ok := p.table[p.key]; ok {
			f(p, &a)
			p.table[p.key] = a
		}
	}
}

// end closes a call. The reserved failure stays only when the call was at fault. A wrong clock is a fault
// only after some calls: an honest relay must hear about its clock.
func (l *limits) end(c *caller, fault, clock bool, now time.Time) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.open--
	c.change(func(p *place, a *address) {
		a.open--
		if clock && a.clocks.wait(now, addressClocks*p.share, time.Hour) > 0 {
			return
		}
		if clock {
			a.clocks.n++
		}
		if !fault {
			a.fails.giveBack(p.fails)
		}
	})
}

// wrongClock notes a call from c with a wrong clock. It reports whether so many callers had one that the clock of the
// service is probably wrong.
func (l *limits) wrongClock(c *caller, now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.forgetClocks(now)
	l.clockOff[c.places[0].key] = now
	if len(l.clockOff) > clockCallers {
		oldest := c.places[0].key
		for k, at := range l.clockOff {
			if at.Before(l.clockOff[oldest]) {
				oldest = k
			}
		}
		delete(l.clockOff, oldest)
	}
	return len(l.clockOff) >= clockCallers
}

// forgetClocks drops the callers whose last call with a wrong clock is an hour old. The lock must be held.
func (l *limits) forgetClocks(now time.Time) {
	maps.DeleteFunc(l.clockOff, func(_ key, at time.Time) bool {
		age := now.Sub(at)
		return age < 0 || age >= time.Hour
	})
}

// push is one push that take has counted. pushed must follow.
type push struct {
	ticket, phone key
	t, p          pushes
	total, dead   time.Time
	reserve       *pushes // set when the push used the reserve of its ticket
}

// deadWait is how long c waits because of the dead push addresses of the last hour. A caller with
// none of its own passes for longer, because after a restart every relay is new. The lock must be held.
func (l *limits) deadWait(c *caller, now time.Time) (v verdict) {
	wait := l.dead.wait(now, deadTokens, time.Hour)
	if wait == 0 {
		return v
	}
	known := false
	c.change(func(p *place, a *address) {
		if own := a.dead.wait(now, p.share, time.Hour); own > 0 {
			if a.dead.n-(a.open-1) < p.share {
				v.busy = true // the other open calls can give it back
			} else {
				v.wait = max(v.wait, min(wait, own))
			}
		}
		known = known || p.share == 1 && !a.good.IsZero() && now.Sub(a.good) < day
	})
	if l.dead.n >= deadMost && !known {
		v.wait = wait
	}
	return v
}

// take looks at the nonce and then at each limit. It keeps the nonce and counts the push only when
// all of them pass. So a refused call takes no memory, and its copy can do no more than the call.
// It also reserves a dead push address, as begin reserves a failure. at is the time that the call names.
func (l *limits) take(c *caller, nonce, ticket, phone key, at, now time.Time) (*push, verdict) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if _, seen := l.nonces[nonce]; seen {
		return nil, verdict{replay: true}
	}
	t, p := l.tickets[ticket], l.phones[phone]
	v := l.deadWait(c, now)
	c.change(func(p *place, a *address) {
		v.wait = max(v.wait, a.unsent.wait(now, addressUnsent*p.share, shortTime))
	})
	v.wait = max(v.wait, t.short.wait(now, ticketShort, shortTime), t.day.wait(now, ticketDay, day))
	var reserve *pushes
	if w := max(p.short.wait(now, phoneShort, shortTime), p.day.wait(now, phoneDay, day)); w > 0 {
		if k := l.knownTicket(phone, ticket); k != nil {
			reserve = &k.used
			w = min(w, max(reserve.short.wait(now, reserveShort, shortTime), reserve.day.wait(now, reserveDay, day)))
		}
		v.wait = max(v.wait, w)
	}
	if len(l.nonces) >= maxPushes || len(l.tickets) >= maxPushes || len(l.phones) >= maxPushes {
		v.wait = max(v.wait, fullWait)
	}
	if v.wait > 0 || v.busy {
		return nil, v
	}
	if w := l.total.wait(now, l.cap, day); w > 0 {
		return nil, verdict{wait: w, capped: true}
	}
	for _, w := range []*window{&t.short, &t.day, &p.short, &p.day, &l.total, &l.dead} {
		w.n++
	}
	c.change(func(p *place, a *address) {
		a.dead.wait(now, p.share, time.Hour)
		a.dead.n++
		p.dead = a.dead.start
	})
	l.tickets[ticket], l.phones[phone] = t, p
	// This time has both clocks: see sweep.
	l.nonces[nonce] = now.Add(at.Sub(now) + nonceLife)
	done := &push{ticket: ticket, phone: phone, t: t, p: p, total: l.total.start, dead: l.dead.start}
	if reserve != nil {
		reserve.short.n++
		reserve.day.n++
		old := *reserve
		done.reserve = &old
	}
	return done, verdict{}
}

// outcome is how a push ended at Apple.
type outcome int

const (
	refusedPush outcome = iota // Apple refused it, because of the phone
	goodPush
	deadPush   // Apple does not take the push address
	unsentPush // Apple did not take it for a reason of its own, or gave no answer
)

// pushed ends a push. A dead push address and an unsent push give back their place in the daily cap and in the
// tables, because no phone got a banner. Any other answer than a dead push address gives back the reserved one.
// It returns the number of dead push addresses in this hour.
func (l *limits) pushed(c *caller, p *push, how outcome, now time.Time) int {
	l.mu.Lock()
	defer l.mu.Unlock()
	if how == deadPush || how == unsentPush {
		l.total.giveBack(p.total)
		undo(l.tickets, p.ticket, p.t)
		undo(l.phones, p.phone, p.p)
		if k := l.knownTicket(p.phone, p.ticket); k != nil && p.reserve != nil {
			k.used.short.giveBack(p.reserve.short.start)
			k.used.day.giveBack(p.reserve.day.start)
		}
	}
	if how == goodPush {
		l.know(p.phone, p.ticket, now)
		clear(l.clockOff)
	}
	if how == deadPush {
		return l.dead.n
	}
	l.dead.giveBack(p.dead)
	c.change(func(at *place, a *address) {
		a.dead.giveBack(at.dead)
		if how == goodPush && at.share == 1 {
			a.good = now
		}
		if how == unsentPush {
			a.unsent.wait(now, addressUnsent*at.share, shortTime)
			a.unsent.n++
		}
	})
	return l.dead.n
}

// knownTicket returns the entry of a ticket with a reserve, or nil. The lock must be held.
func (l *limits) knownTicket(phone, ticket key) *knownTicket {
	for i := range l.known[phone] {
		if k := &l.known[phone][i]; k.ticket == ticket {
			return k
		}
	}
	return nil
}

// know gives a ticket a reserve after a good push. It takes no place from another ticket: a stranger who knows the push
// address can make any number of tickets. The lock must be held.
func (l *limits) know(phone, ticket key, now time.Time) {
	if k := l.knownTicket(phone, ticket); k != nil {
		k.good = now
	} else if len(l.known[phone]) < maxKnown && l.knownTotal < maxKnownTotal {
		l.known[phone] = append(l.known[phone], knownTicket{ticket: ticket, good: now})
		l.knownTotal++
	}
}

// undo takes one push back, and forgets the entry when it was the only one.
func undo(m map[key]pushes, k key, old pushes) {
	p, ok := m[k]
	if !ok {
		return
	}
	p.short.giveBack(old.short.start)
	p.day.giveBack(old.day.start)
	if p.day.n == 0 {
		delete(m, k)
	} else {
		m[k] = p
	}
}

// sweep forgets what no longer counts. It runs each minute.
func (l *limits) sweep(now time.Time) {
	l.mu.Lock()
	defer l.mu.Unlock()
	// The /64s first: a /48 stays as long as it counts one of them.
	for _, m := range []map[key]address{l.hosts, l.networks} {
		for k, a := range m {
			if a.open > 0 || a.hosts > 0 || now.Sub(a.good) < day || !a.calls.over(now, time.Hour) || !a.fails.over(now, time.Hour) ||
				!a.dead.over(now, time.Hour) || !a.unsent.over(now, shortTime) || !a.clocks.over(now, time.Hour) {
				continue
			}
			delete(m, k)
			if n, ok := l.networks[a.network]; ok {
				n.hosts--
				l.networks[a.network] = n
			}
		}
	}
	for _, m := range []map[key]pushes{l.tickets, l.phones} {
		for k, p := range m {
			if p.day.over(now, day) {
				delete(m, k)
			}
		}
	}
	for phone, all := range l.known {
		keep := slices.DeleteFunc(all, func(k knownTicket) bool { return now.Sub(k.good) >= knownLife })
		l.knownTotal -= len(all) - len(keep)
		if l.known[phone] = keep; len(keep) == 0 {
			delete(l.known, phone)
		}
	}
	l.forgetClocks(now)
	// Both clocks must agree, as in the relay. The check of the call uses the wall clock, and that one can go back, or be
	// ahead for a moment.
	for k, until := range l.nonces {
		if !now.Before(until) && !now.Round(0).Before(until.Round(0)) {
			delete(l.nonces, k)
		}
	}
}
