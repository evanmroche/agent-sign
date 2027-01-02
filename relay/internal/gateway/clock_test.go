package gateway

import (
	"strings"
	"testing"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/pushwire"
)

// The clock of the service is wrong: each relay hears that the clocks differ, and the publisher gets an alarm.
func TestClockAlarm(t *testing.T) {
	t.Parallel()
	const alarm = "alarm: many callers have another time"
	// wrong sends a call from addr, as if the clock of the service was off.
	wrong := func(t *testing.T, e *env, addr string) {
		t.Helper()
		r := newRelay(e, token(1))
		r.addr = addr
		want(t, addr, do(e, r.request(r.body(t, e, nil), testHost, e.clock.now().Add(-time.Hour))), 401, "clock")
	}
	for name, c := range map[string]struct {
		do     func(t *testing.T, e *env)
		alarms int
	}{
		"many callers, one alarm an hour": {alarms: 1, do: func(t *testing.T, e *env) {
			for _, a := range []string{"192.0.2.1:1", "192.0.2.2:1", "[2001:db8::1]:1", "192.0.2.4:1"} {
				wrong(t, e, a)
			}
		}},
		"one caller": {do: func(t *testing.T, e *env) {
			for range 2 * clockCallers {
				wrong(t, e, "192.0.2.1:1")
			}
		}},
		"one IPv6 network": {do: func(t *testing.T, e *env) {
			for _, a := range []string{"1", "2", "3", "4"} {
				wrong(t, e, "[2001:db8:0:"+a+"::1]:1")
			}
		}},
		"a good push between": {do: func(t *testing.T, e *env) {
			wrong(t, e, "192.0.2.1:1")
			wrong(t, e, "192.0.2.2:1")
			want(t, "good", newRelay(e, token(2)).call(t, e, nil), 200, "")
			wrong(t, e, "192.0.2.3:1")
			wrong(t, e, "192.0.2.4:1")
		}},
		"within an hour that starts late": {alarms: 1, do: func(t *testing.T, e *env) {
			wrong(t, e, "192.0.2.1:1")
			e.clock.add(59 * time.Minute)
			wrong(t, e, "192.0.2.2:1")
			e.clock.add(2 * time.Minute)
			wrong(t, e, "192.0.2.3:1")
			wrong(t, e, "192.0.2.4:1")
		}},
		"more callers than the alarm needs, over a long time": {alarms: 2, do: func(t *testing.T, e *env) {
			for _, c := range []struct {
				addr  string
				after time.Duration
			}{{"1", 0}, {"2", 0}, {"3", 0}, {"4", 59 * time.Minute}, {"5", 2 * time.Minute}, {"6", time.Minute}} {
				e.clock.add(c.after)
				wrong(t, e, "192.0.2."+c.addr+":1")
			}
		}},
		"more than an hour": {do: func(t *testing.T, e *env) {
			wrong(t, e, "192.0.2.1:1")
			wrong(t, e, "192.0.2.2:1")
			e.clock.add(time.Hour)
			wrong(t, e, "192.0.2.3:1")
		}},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			e := newEnv(t)
			c.do(t, e)
			if n := strings.Count(e.logs.String(), alarm); n != c.alarms {
				t.Errorf("%d alarms, want %d: %q", n, c.alarms, e.logs)
			}
			if strings.Contains(e.logs.String(), "192.0.2") || strings.Contains(e.logs.String(), "2001:db8") {
				t.Errorf("an address in the log: %q", e.logs)
			}
		})
	}
}

// The clock of the service is far off. A fresh ticket then looks ended, or too new. The relay must hear of the clock,
// because it drops its ticket after ticket_ended.
func TestWrongClockDoesNotEndATicket(t *testing.T) {
	t.Parallel()
	for _, off := range []time.Duration{10 * time.Minute, 89 * day, 91 * day, 3650 * day, -2 * day, -3650 * day} {
		e := newEnv(t)
		r := newRelay(e, token(1))
		real := e.clock.now()
		body := r.body(t, e, nil)
		e.clock.add(off)
		want(t, off.String(), do(e, r.request(body, testHost, real)), 401, "clock")
		e.clock.add(-off)
		want(t, off.String()+", repaired", do(e, r.request(body, testHost, real)), 200, "")
	}
}

// The service promises to keep nothing of an address for longer than about a day, also when no other call comes.
func TestSweepForgetsAWrongClock(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	r := newRelay(e, token(1))
	want(t, "wrong clock", do(e, r.request(r.body(t, e, nil), testHost, e.clock.now().Add(-time.Hour))), 401, "clock")
	if len(e.limits.clockOff) != 1 {
		t.Fatal("the call does not count")
	}
	e.clock.add(time.Hour)
	e.tick()
	if len(e.limits.clockOff) != 0 {
		t.Error("the address stays")
	}
}

// A stranger with no key of the ticket learns nothing about its end.
func TestEndedTicketNeedsASignature(t *testing.T) {
	t.Parallel()
	e := newEnv(t)
	r := newRelay(e, token(1))
	r.ticket.Exp = e.clock.now().Unix()
	req := r.request(r.body(t, e, nil), testHost, e.clock.now())
	req.Header.Del(pushwire.HeaderAuth)
	want(t, "no signature", do(e, req), 401, "bad_auth")
}
