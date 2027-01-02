package server

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/pushwire"
)

// ticketOverWait is how long the clock must say that a ticket is over before the relay removes it.
const ticketOverWait = 10 * time.Minute

// ticketWarning is how long before the end of a ticket agent-sign health starts to warn.
const ticketWarning = 14 * 24 * time.Hour

const (
	gatewayTries = 3
	// gatewayTimeout ends one try.
	gatewayTimeout = 5 * time.Second
	gatewayAnswer  = 4 << 10 // the most bytes of an answer that the relay reads
)

// errTicketDead means that the push service will not take this ticket again.
var errTicketDead = errors.New("the push service does not take the ticket any more")

// gatewayHost returns the host in a push_gateway value. The error does not repeat the value, which
// could hold a password.
func gatewayHost(s string) (string, error) {
	host, ok := strings.CutPrefix(s, "https://")
	if !ok || !pushwire.IsHost(host) {
		return "", errors.New("push_gateway: must be https:// and a host name in small letters, with no user, port, path, or query")
	}
	return host, nil
}

// gateway sends banners through the push service of the app's publisher (design: "The push service").
type gateway struct {
	host    string
	http    *http.Client
	now     func() time.Time
	backoff [gatewayTries - 1]time.Duration // the waits between the tries

	mu     sync.Mutex
	silent time.Time // since when the service gives no answer, or zero
}

func newGateway(host string, now func() time.Time) *gateway {
	return &gateway{
		host: host,
		now:  now,
		http: &http.Client{
			// Each push gets a new connection. An idle one can die without a word when the network changes.
			Transport: &http.Transport{DisableKeepAlives: true, TLSHandshakeTimeout: gatewayTimeout, MaxResponseHeaderBytes: 16 << 10},
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		},
		backoff: [...]time.Duration{500 * time.Millisecond, 2 * time.Second},
	}
}

// gatewayError is a push that the service did not take. Its text never repeats what the service
// sent, because an answer could hold the ticket.
type gatewayError struct {
	text  string
	dead  bool // the ticket is of no use any more
	again bool // another try can help
	cut   bool // the request ended first, so the service had no chance to answer
}

func (e *gatewayError) Error() string        { return "push service: " + e.text }
func (e *gatewayError) Is(target error) bool { return e.dead && target == errTicketDead }

// send passes one sealed push on. It tries again while ctx lives. All tries carry the same blob,
// from which the service makes the collapse ID, so they make one banner.
func (g *gateway) send(ctx context.Context, seed, ticket, blob []byte, expires int64) error {
	body, err := json.Marshal(pushwire.PushCall{Ticket: ticket, Blob: blob, Expires: expires})
	if err != nil {
		return err
	}
	key := ed25519.NewKeyFromSeed(seed)
	last := &gatewayError{text: "no answer before the request expired"}
	for try := 0; ; try++ {
		if ctx.Err() != nil {
			return last
		}
		err := g.try(ctx, key, body)
		if err == nil {
			return nil
		}
		if err.cut {
			// What the try before said is the reason.
			return last
		}
		last = err
		if !err.again || try >= len(g.backoff) {
			return err
		}
		select {
		case <-ctx.Done():
			return err
		case <-time.After(g.backoff[try]):
		}
	}
}

// try makes one call.
func (g *gateway) try(ctx context.Context, key ed25519.PrivateKey, body []byte) *gatewayError {
	tctx, cancel := context.WithTimeout(ctx, gatewayTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(tctx, http.MethodPost, "https://"+g.host+pushwire.PushPath, bytes.NewReader(body))
	if err != nil {
		return &gatewayError{text: "bad host name"}
	}
	req.Header.Set("Content-Type", "application/json")
	pushwire.SignCall(req.Header, key, g.host, g.now(), body)
	resp, err := g.http.Do(req)
	var b []byte
	if err == nil {
		defer resp.Body.Close()
		b, err = io.ReadAll(io.LimitReader(resp.Body, gatewayAnswer))
	}
	if err != nil {
		// When the request has ended, the error says nothing about the service.
		cut := ctx.Err() != nil
		if !cut {
			g.answered(false)
		}
		return &gatewayError{text: networkReason(err), again: true, cut: cut}
	}
	var a struct {
		OK    *bool  `json:"ok"`
		Error string `json:"error"`
		Time  int64  `json:"time"`
	}
	if json.Unmarshal(b, &a) != nil || a.OK == nil {
		// A proxy in front of the service, or another server. It decides nothing about the ticket.
		g.answered(false)
		return &gatewayError{text: fmt.Sprintf("status %d, but not from the push service", resp.StatusCode), again: resp.StatusCode >= 500}
	}
	g.answered(true)
	if resp.StatusCode == http.StatusOK && *a.OK {
		return nil
	}
	e := &gatewayError{text: fmt.Sprintf("status %d", resp.StatusCode)}
	if why := g.reason(a.Error, a.Time); why != "" {
		e.text += ": " + why
	}
	switch resp.StatusCode {
	case http.StatusForbidden:
		e.dead = !*a.OK && a.Error == pushwire.ErrorRevoked
	case http.StatusGone:
		e.dead = !*a.OK && (a.Error == pushwire.ErrorTokenDead || a.Error == pushwire.ErrorTicketEnded || a.Error == pushwire.ErrorUnknownKey)
	case http.StatusBadGateway, http.StatusServiceUnavailable:
		e.again = true
	}
	return e
}

// reason explains an error of the push service, or returns "" for one that it does not know.
func (g *gateway) reason(code string, serviceTime int64) string {
	switch code {
	case pushwire.ErrorBadRequest:
		return "it does not understand this relay. Update the relay"
	case pushwire.ErrorBadAuth:
		return "it refused the signature of this relay"
	case pushwire.ErrorClock:
		if serviceTime <= 0 {
			return "the clock of this relay is wrong"
		}
		return fmt.Sprintf("the clock of this relay is wrong. The push service has %s, and the relay has %s",
			minuteUTC(time.Unix(serviceTime, 0)), minuteUTC(g.now()))
	case pushwire.ErrorRevoked:
		return "the phone ended its ticket"
	case pushwire.ErrorTokenDead:
		return "Apple does not take the push address any more"
	case pushwire.ErrorTicketEnded:
		return "the ticket has ended"
	case pushwire.ErrorUnknownKey:
		return "the ticket is for an old key of the push service"
	case pushwire.ErrorSlowDown:
		return "too many pushes"
	case pushwire.ErrorApple:
		return "Apple did not take the push"
	case pushwire.ErrorOff:
		return "it sends no pushes now"
	}
	return ""
}

func (g *gateway) answered(ok bool) {
	g.mu.Lock()
	defer g.mu.Unlock()
	if ok {
		g.silent = time.Time{}
	} else if g.silent.IsZero() {
		g.silent = g.now()
	}
}

// problem is the line for agent-sign health, or "".
func (g *gateway) problem() string {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.silent.IsZero() {
		return ""
	}
	return "the push service does not answer since " + minuteUTC(g.silent)
}

// networkReason describes an error with no answer. The text of any other error can repeat bytes
// that the server sent.
func networkReason(err error) string {
	var ue *url.Error
	if errors.As(err, &ue) {
		err = ue.Err
	}
	var op *net.OpError
	var cert *tls.CertificateVerificationError
	switch {
	case errors.Is(err, context.DeadlineExceeded):
		return "no answer in time"
	case errors.As(err, &cert):
		return certReason(cert.Err)
	case errors.As(err, &op):
		return err.Error()
	}
	return "the connection broke"
}

// certReason names the fault of a certificate. Anybody on the way can send one, and the names in it can hold
// a line break, so its own text must not get into the log.
func certReason(err error) string {
	var host x509.HostnameError
	var bad x509.CertificateInvalidError
	switch {
	case errors.As(err, &host):
		return "its certificate is for another host name"
	case errors.As(err, &bad) && bad.Reason == x509.Expired:
		return "its certificate has expired or is not valid yet. Check the clock of this relay"
	}
	return "this relay does not trust its certificate"
}

func minuteUTC(t time.Time) string { return t.UTC().Format("2006-01-02 15:04Z") }

// parseTicket checks the form of a ticket. The relay cannot read one.
func parseTicket(s string) ([]byte, error) {
	if s == "" {
		return nil, nil
	}
	b, err := base64.StdEncoding.Strict().DecodeString(s)
	if err != nil || len(b) != pushwire.TicketSize {
		return nil, fmt.Errorf("ticket is not b64 of %d bytes", pushwire.TicketSize)
	}
	return b, nil
}

func newPushSeed() []byte {
	seed := make([]byte, ed25519.SeedSize)
	rand.Read(seed)
	return seed
}

// pushKey is the public half of the device's push key. The phone puts it into its ticket.
func (p *Device) pushKey() string {
	return base64.StdEncoding.EncodeToString(ed25519.NewKeyFromSeed(p.PushSeed).Public().(ed25519.PublicKey))
}

// hasAddress reports whether the relay can send banners to d in its mode.
func (s *Server) hasAddress(d *Device) bool {
	if s.gateway != nil {
		return d.Ticket != nil && d.notifyKey != nil
	}
	return d.APNsToken != ""
}

// useGateway gives each stored device a push key, and removes the push addresses of a relay that
// sent direct before. It reports whether it changed one.
func (s *Server) useGateway(ds []*Device) bool {
	changed := false
	for _, d := range ds {
		if d.PushSeed == nil {
			d.PushSeed, changed = newPushSeed(), true
		}
		if d.APNsToken != "" {
			d.APNsToken, changed = "", true
			s.Log.Printf("push: removed the push address of device=%q, because the config has push_gateway", d.Device)
		}
	}
	return changed
}

// dropEndedTicketsLocked removes each ticket that is over for ticketOverWait. The wall clock can be wrong for a moment,
// for example at boot, and only the owner can bring a ticket back. The wait uses the monotonic clock. When the push
// service itself says that a ticket is over, notePush removes it at once.
func (s *Server) dropEndedTicketsLocked(now time.Time) {
	if s.gateway == nil {
		return
	}
	before := s.ticketOver
	s.ticketOver = map[string]time.Time{}
	for _, d := range s.devices {
		if d.Ticket == nil || d.TicketEnds > now.Unix() {
			continue
		}
		since, ok := before[string(d.tkRaw)]
		if !ok {
			since = now
		}
		if now.Sub(since) < ticketOverWait {
			s.ticketOver[string(d.tkRaw)] = since
			continue
		}
		const reason = "the ticket has ended"
		s.pushes[d.Device] = &pushState{at: now, reason: reason}
		s.dropAddressLocked(d, now, reason)
		s.Log.Printf("push off for device=%q: %s", d.Device, reason)
		s.alertPushLocked()
	}
}

// pushUser is one uid that causes pushes to one device.
type pushUser struct {
	uid uint32
	tk  string // the transport key of the device
}

// The share of one uid. Often a server has one agent user, so a day leaves only a quarter to the others.
const (
	userShort = pushwire.TicketShort / 2
	userDay   = pushwire.TicketDay * 3 / 4
)

// pushSlack covers the way to the service: a push can arrive later than the relay counted it.
const pushSlack = time.Minute

// sharePushLocked counts one push that uid causes to the device with the transport key tk. All users of this relay
// share the ticket of the device, so one uid gets at most userShort and userDay of it. It returns false when that is used up.
// The service counts in windows that the relay does not know, so this counts back from now.
func (s *Server) sharePushLocked(uid uint32, tk []byte, now time.Time) bool {
	u := pushUser{uid, string(tk)}
	short, day := 0, 0
	for _, t := range s.pushLog[u] {
		if withinPush(t, now, pushwire.ShortTime) {
			short++
		}
		if withinPush(t, now, pushwire.Day) {
			day++
		}
	}
	if short >= userShort || day >= userDay {
		return false
	}
	s.pushLog[u] = append(s.pushLog[u], now)
	return true
}

// withinPush uses the wall clock, as inRateWindow does.
func withinPush(t, now time.Time, per time.Duration) bool {
	return now.Round(0).Sub(t.Round(0)).Abs() < per+pushSlack
}

func (s *Server) prunePushLogLocked(now time.Time) {
	for u, log := range s.pushLog {
		log = slices.DeleteFunc(log, func(t time.Time) bool { return !withinPush(t, now, pushwire.Day) })
		if s.pushLog[u] = log; len(log) == 0 {
			delete(s.pushLog, u)
		}
	}
}

// pushThrough sends the alert push of one request through the push service. The service sends no
// clear push, so the banner stays until the app or its extension runs again.
func (s *Server) pushThrough(ctx context.Context, p pushTo, expires int64) {
	// The ticket can be newer than the request, and the device can be gone.
	s.mu.Lock()
	d := s.currentDeviceLocked(p.tk)
	if d == nil || !s.hasAddress(d) {
		s.mu.Unlock()
		return
	}
	mine := s.sharePushLocked(p.uid, p.tk, s.Now())
	s.mu.Unlock()
	if !mine {
		s.Log.Printf("no push id=%s device=%q: uid %d used its share of the pushes that the push service takes", p.id, p.device, p.uid)
		return
	}
	p.env, p.ticket, p.notifyKey = d.APNsEnv, d.Ticket, d.notifyKey
	n, err := s.notification(p, pushwire.OpNew, expires)
	if err != nil {
		s.Log.Printf("push id=%s device=%q: %v", p.id, p.device, err)
		return
	}
	err = s.gateway.send(ctx, d.PushSeed, p.ticket, n.Blob, expires)
	// An answer to the request stops the push. That says nothing about the service.
	if err != nil && ctx.Err() != nil && !errors.Is(err, errTicketDead) && !errors.Is(context.Cause(ctx), errPushExpired) {
		return
	}
	if err != nil {
		s.Log.Printf("push id=%s device=%q: %v", p.id, p.device, err)
	}
	s.notePush(p, err)
}
