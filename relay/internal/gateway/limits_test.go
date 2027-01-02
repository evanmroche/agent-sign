package gateway

import (
	"fmt"
	"net/http"
	"net/netip"
	"strings"
	"testing"
	"time"
	"unsafe"

	"github.com/evanmroche/agent-sign/relay/internal/pushwire"
)

func (r *relay) pushes(t *testing.T, e *env, n int, status int) {
	t.Helper()
	text := map[int]string{200: "", 429: "slow_down", 410: "token_dead"}[status]
	for range n {
		want(t, "push", r.call(t, e, nil), status, text)
	}
}

// renew gives the relay a ticket that is good for the time of a long test.
func (r *relay) renew(e *env) { r.ticket.Exp = e.clock.now().Add(pushwire.TicketLife).Unix() }

func TestTicketLimits(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	r := newRelay(e, token(1))
	for range ticketDay / ticketShort {
		r.pushes(t, e, ticketShort, 200)
		r.pushes(t, e, 1, 429)
		e.clock.add(shortTime)
	}
	w := r.call(t, e, nil)
	want(t, "day", w, 429, "slow_down")
	if left := day - 10*shortTime; w.Header().Get("Retry-After") != fmt.Sprint(int(left.Seconds())) {
		t.Errorf("Retry-After %s", w.Header().Get("Retry-After"))
	}
	// Another relay of the same phone has a ticket of its own.
	newRelay(e, token(1)).pushes(t, e, 1, 200)
	// A renewed ticket has the same ID, so it does not start again.
	r.renew(e)
	r.pushes(t, e, 1, 429)
	e.clock.add(day)
	e.tick()
	r.pushes(t, e, 1, 200)
}

func TestPhoneLimits(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	for i := range phoneDay / phoneShort {
		a, b, c := newRelay(e, token(1)), newRelay(e, token(1)), newRelay(e, token(1))
		addr := fmt.Sprintf("192.0.2.%d:1", i)
		a.addr, b.addr, c.addr = addr, addr, addr
		a.pushes(t, e, ticketShort, 200)
		b.pushes(t, e, ticketShort, 200)
		c.pushes(t, e, 1, 429)
		e.clock.add(shortTime)
	}
	r := newRelay(e, token(1))
	r.pushes(t, e, 1, 429)
	newRelay(e, token(2)).pushes(t, e, 1, 200)
	e.clock.add(day)
	r.pushes(t, e, 1, 200)
}

func TestAddressLimits(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	bad := func(addr string, status int) {
		t.Helper()
		r := newRelay(e, token(1))
		r.addr = addr
		w := do(e, r.request([]byte("{}"), testHost, e.clock.now()))
		want(t, addr, w, status, map[int]string{400: "bad_request", 429: "slow_down"}[status])
	}
	for range addressFails {
		bad("192.0.2.9:1", 400)
	}
	bad("[::ffff:192.0.2.9]:1", 429)
	bad("192.0.2.10:1", 400)
	e.clock.add(time.Hour)
	bad("192.0.2.9:1", 400)

	// Refused by a limit is not a failure, so only the number of calls stops these.
	r := newRelay(e, token(1))
	r.addr = "192.0.2.20:1"
	r.pushes(t, e, ticketShort, 200)
	r.pushes(t, e, addressCalls-ticketShort, 429)
	other := newRelay(e, token(2))
	other.addr = r.addr
	other.pushes(t, e, 1, 429)
	e.clock.add(time.Hour)
	other.pushes(t, e, 1, 200)
}

func TestDailyCap(t *testing.T) {
	t.Parallel()
	e := newEnv(t, func(c *Config) { c.DailyCap = 3 })
	for i := range 3 {
		newRelay(e, token(i)).pushes(t, e, 1, 200)
	}
	newRelay(e, token(4)).pushes(t, e, 2, 429)
	if n := strings.Count(e.logs.String(), "alarm: the daily cap is reached"); n != 1 {
		t.Errorf("%d alarms", n)
	}
	e.clock.add(day)
	newRelay(e, token(4)).pushes(t, e, 1, 200)
}

// The address comes from the configured header, and from no other.
func TestClientAddress(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		name, config string
		header       http.Header
		want         string
	}{
		{"socket", "", http.Header{"Fly-Client-Ip": {"198.51.100.1"}, "X-Forwarded-For": {"198.51.100.2"}}, "192.0.2.1"},
		{"header", "Fly-Client-Ip", http.Header{"Fly-Client-Ip": {"198.51.100.1"}, "X-Forwarded-For": {"198.51.100.2"}}, "198.51.100.1"},
		{"missing", "Fly-Client-Ip", http.Header{"X-Forwarded-For": {"198.51.100.2"}}, ""},
		{"two", "Fly-Client-Ip", http.Header{"Fly-Client-Ip": {"198.51.100.1", "198.51.100.2"}}, ""},
		{"list", "Fly-Client-Ip", http.Header{"Fly-Client-Ip": {"198.51.100.1, 198.51.100.2"}}, ""},
	} {
		e := newEnv(t, func(cfg *Config) { cfg.ClientHeader = c.config })
		got, ok := e.client(&http.Request{RemoteAddr: "192.0.2.1:9", Header: c.header})
		if ok != (c.want != "") || ok && got.String() != c.want {
			t.Errorf("%s: %v %v", c.name, got, ok)
		}
		if !ok {
			r := newRelay(e, token(1))
			req := r.request(r.body(t, e, nil), testHost, e.clock.now())
			for k, v := range c.header {
				req.Header[k] = v
			}
			want(t, c.name, do(e, req), 400, "bad_request")
		}
	}
}

// Many addresses, tickets, and phones cannot make the memory grow without end.
func TestTablesAreBounded(t *testing.T) {
	t.Parallel()
	now := time.Unix(1797465600, 0)
	l := newLimits(maxCap)
	name := func(i int) (k key) { copy(k[:], fmt.Sprintf("%016d", i)); return k }
	// call makes one whole call, and says if the limits let it begin.
	call := func(addr netip.Addr) bool {
		c, _ := l.begin(addr, now)
		if c != nil {
			l.end(c, false, false, now)
		}
		return c != nil
	}
	v4 := func(i int) netip.Addr { return netip.AddrFrom4([4]byte{10, byte(i >> 16), byte(i >> 8), byte(i)}) }
	v6 := func(network, host int) netip.Addr {
		return netip.AddrFrom16([16]byte{0x20, 1, 0xd, 0xb8, byte(network >> 8), byte(network), byte(host >> 8), byte(host)})
	}
	// When the table of the /64s is full, the limits of the /48 still count.
	for i := range maxHosts + 10 {
		if !call(v6(i/maxNetworkHosts, i%maxNetworkHosts)) {
			t.Fatalf("network %d waits", i)
		}
	}
	if len(l.hosts) != maxHosts || len(l.networks) != maxHosts/maxNetworkHosts+1 {
		t.Errorf("%d hosts, %d networks", len(l.hosts), len(l.networks))
	}
	for i := range maxNetworks + 10 {
		call(v4(i))
	}
	if len(l.networks) != maxNetworks {
		t.Errorf("%d networks", len(l.networks))
	}
	if call(v4(maxNetworks+20)) || !call(v4(1)) {
		t.Error("a new address must wait, and a known one must not")
	}
	if l.open != 0 {
		t.Errorf("%d calls stay open", l.open)
	}
	from, _ := l.begin(v4(1), now)
	// The worst case: two caps in 24 hours.
	start := now
	for i := range 2*maxCap + 10 {
		if i == maxCap {
			now = now.Add(day - time.Second)
			l.total = window{}
		}
		if p, _ := l.take(from, name(i), name(i), name(i), now, now); p != nil {
			l.pushed(from, p, goodPush, now)
		}
	}
	if len(l.nonces) != maxPushes || len(l.tickets) != maxPushes || len(l.phones) != maxPushes {
		t.Error(len(l.nonces), len(l.tickets), len(l.phones))
	}
	// Refused calls add nothing.
	for i := range 1000 {
		if p, v := l.take(from, name(-1-i), name(-1-i), name(-1-i), now, now); p != nil || v.wait == 0 {
			t.Fatal("it passes")
		}
	}
	if len(l.nonces) != maxPushes || len(l.tickets) != maxPushes {
		t.Error("a refused call takes memory")
	}
	l.end(from, false, false, now)
	l.sweep(start.Add(day))
	if len(l.tickets) != maxCap || len(l.networks) != 1 || len(l.hosts) != 0 {
		t.Errorf("%d tickets, %d networks, %d hosts", len(l.tickets), len(l.networks), len(l.hosts))
	}
	l.sweep(start.Add(2 * day))
	if len(l.nonces)+len(l.tickets)+len(l.phones)+len(l.networks) != 0 {
		t.Error("entries stay")
	}
}

// One /48 cannot fill the table of the /64s, also not with a call that has an old time.
func TestOneNetworkCannotFillTheHosts(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	r := newRelay(e, token(1))
	good := newRelay(e, token(2))
	good.addr = "[2001:db8:1:ffff::1]:1"
	good.pushes(t, e, 1, 200)
	old := e.clock.now().Add(-time.Hour)
	body := r.body(t, e, nil)
	got := map[int]int{}
	for i := range 2000 {
		req := r.request(body, testHost, old)
		req.RemoteAddr = fmt.Sprintf("[2001:db8:2:%x::1]:1", i)
		got[do(e, req).Code]++
	}
	// 200 answers name the clock and are no failure. The next 600 are the failures that a /48 may have.
	if got[401] != (addressClocks+addressFails)*networkShare || got[429] != 2000-got[401] {
		t.Errorf("answers: %v", got)
	}
	if n := len(e.limits.hosts); n != maxNetworkHosts+1 {
		t.Errorf("%d hosts", n)
	}
	e.limits.dead = window{start: e.clock.now(), n: deadMost}
	good.pushes(t, e, 1, 200)
	e.limits.dead = window{}

	// The places come back, and the /48 goes last.
	e.clock.add(time.Hour)
	e.tick()
	if len(e.limits.hosts) != 1 || len(e.limits.networks) != 1 {
		t.Errorf("%d hosts, %d networks", len(e.limits.hosts), len(e.limits.networks))
	}
	e.clock.add(day)
	e.tick()
	if len(e.limits.hosts) != 0 || len(e.limits.networks) != 0 {
		t.Errorf("%d hosts, %d networks", len(e.limits.hosts), len(e.limits.networks))
	}
}

// The end of a nonce comes from the time that the call names.
func TestNonceEndsByTheTimeOfTheCall(t *testing.T) {
	t.Parallel()
	l := newLimits(maxCap)
	now := time.Now()
	from, _ := l.begin(netip.MustParseAddr("192.0.2.1"), now)
	at := time.Unix(now.Unix(), 0).Add(pushwire.MaxSkew)
	nonce := l.key("nonce", "a")
	if p, _ := l.take(from, nonce, l.key("t", ""), l.key("p", ""), at, now); p == nil {
		t.Fatal("refused")
	}
	if got, want := l.nonces[nonce], at.Add(nonceLife); !got.Round(0).Equal(want) {
		t.Errorf("kept until %v, want %v", got, want)
	}
	l.sweep(at.Add(pushwire.MaxSkew + time.Second))
	if len(l.nonces) != 1 {
		t.Error("forgotten while the call is good")
	}
	l.sweep(at.Add(nonceLife))
	if len(l.nonces) != 0 {
		t.Error("it stays")
	}
}

// onTheWall is the time with a wall clock that is off by d, and the same monotonic reading. Only the runtime can make such a
// time, so this writes the seconds in the wall word, which starts at bit 30.
func onTheWall(t *testing.T, now time.Time, d time.Duration) time.Time {
	t.Helper()
	n := now
	*(*uint64)(unsafe.Pointer(&n)) += uint64(d/time.Second) << 30
	if n.Sub(now) != 0 || n.Round(0).Sub(now.Round(0)) != d {
		t.Skip("the layout of time.Time changed")
	}
	return n
}

// A used call stays used when the wall clock is wrong for one sweep, or goes back.
func TestNonceAndTheWallClock(t *testing.T) {
	t.Parallel()
	for _, off := range []time.Duration{time.Hour, -time.Hour} {
		l := newLimits(maxCap)
		now := time.Now()
		from, _ := l.begin(netip.MustParseAddr("192.0.2.1"), now)
		nonce := l.key("nonce", "a")
		if p, _ := l.take(from, nonce, l.key("t", ""), l.key("p", ""), time.Unix(now.Unix(), 0), now); p == nil {
			t.Fatal("refused")
		}
		later := time.Duration(0)
		if off < 0 {
			later = 30 * time.Minute // the time of the call comes again after this
		}
		l.sweep(onTheWall(t, now, off).Add(later))
		if len(l.nonces) != 1 {
			t.Errorf("%v: forgotten", off)
		}
	}
}

// A caller waits only until its own dead push address does not count any more.
func TestDeadWaitIsNotTooLong(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	e.apple(says(410, "Unregistered"))
	newRelay(e, token(1)).pushes(t, e, 1, 410)
	e.clock.add(50 * time.Minute)
	e.limits.dead = window{start: e.clock.now(), n: deadTokens}
	w := newRelay(e, token(2)).call(t, e, nil)
	want(t, "wait", w, 429, "slow_down")
	if got := w.Header().Get("Retry-After"); got != "600" {
		t.Errorf("Retry-After %s", got)
	}
}

func TestTotals(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	newRelay(e, token(1)).pushes(t, e, 2, 200)
	e.tick()
	if e.logs.String() != "" {
		t.Errorf("log: %s", e.logs)
	}
	e.clock.add(day)
	e.tick()
	e.tick()
	if e.logs.String() != "totals: ok=2\n" {
		t.Errorf("log: %s", e.logs)
	}
}
