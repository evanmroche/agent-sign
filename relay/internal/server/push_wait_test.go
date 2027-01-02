package server

import (
	"strings"
	"testing"
	"time"
)

// A push that waits for the owner at the desk goes to the address that the phone has at the end of the wait.
func TestDelayedPushUsesTheAddressOfNow(t *testing.T) {
	t.Parallel()
	for name, c := range map[string]struct {
		token string // what the phone sends during the wait
		want  string // the address that gets the alert and the clear push, or "" for no push
	}{
		"new address": {token: "beef", want: "beef"},
		"banners off": {token: ""},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			h, phone, desk := pairTwo(t)
			h.s.escalateAfter = 2 * time.Second // Long, for a busy machine.
			fp := &fakePusher{ch: make(chan string, 16)}
			h.s.Push = fp
			if st, _ := h.presenceAs(desk, `{"active":true,"keys":["yk-git"]}`); st != 200 {
				t.Fatal("report")
			}
			ch := h.asyncSignAny("yk-git,git", sshsigData([]byte("wait")))
			rp := h.waitPendingAs(phone)
			h.postToken(phone, 200, `{"apns_token":"`+c.token+`","apns_env":"development"}`)

			got := phonePush(fp, rp.ID, h.s.escalateAfter+time.Second)
			if c.want == "" && got != "" || c.want != "" && !strings.HasPrefix(got, "development "+c.want+" ") {
				t.Errorf("alert %q, want the address %q", got, c.want)
			}
			h.answerAs(phone, rp.ID, false, "")
			waitReply(t, ch)
			if c.want == "" {
				return
			}
			if got := phonePush(fp, rp.ID, 2*time.Second); !strings.HasPrefix(got, "clear development "+c.want+" ") {
				t.Errorf("clear push %q, want the address %q", got, c.want)
			}
		})
	}
}

// With a short timeout, the phone still gets its push in time for an answer.
func TestDelayedPushWithAShortTimeout(t *testing.T) {
	t.Parallel()
	h, phone, desk := pairTwo(t)
	h.s.Timeout = 6 * time.Second // Shorter than escalateAfter, and long for a busy machine.
	fp := &fakePusher{ch: make(chan string, 16)}
	h.s.Push = fp
	if st, _ := h.presenceAs(desk, `{"active":true,"keys":["yk-git"]}`); st != 200 {
		t.Fatal("report")
	}
	start := time.Now()
	ch := h.asyncSignAny("yk-git,git", sshsigData([]byte("short")))
	rp := h.waitPendingAs(phone)
	got := phonePush(fp, rp.ID, 5*time.Second)
	if got == "" {
		t.Fatal("no push before the request ends")
	}
	if d := time.Since(start); d < 2*time.Second {
		t.Errorf("the push came after %s, with the owner at the desk", d)
	}
	h.answerAs(phone, rp.ID, false, "")
	waitReply(t, ch)
}

// phonePush returns the next push for request id, or "" when none comes within wait.
func phonePush(fp *fakePusher, id string, wait time.Duration) string {
	end := time.After(wait)
	for {
		select {
		case got := <-fp.ch:
			if strings.Contains(got, id) {
				return got
			}
		case <-end:
			return ""
		}
	}
}
