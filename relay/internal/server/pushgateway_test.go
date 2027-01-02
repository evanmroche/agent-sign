package server

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/apns"
	"github.com/evanmroche/agent-sign/relay/internal/pushwire"
)

const pushHost = "push.example.com"

func withGateway(c *Config) { c.PushGateway = "https://" + pushHost }

// fakeGateway stands in for the push service. It opens each ticket and checks each signature, then
// gives the scripted answers. The last one repeats.
type fakeGateway struct {
	t    *testing.T
	hs   *httptest.Server
	key  *ecdh.PrivateKey
	call chan struct{} // one entry for each call

	mu      sync.Mutex
	answers []func(w http.ResponseWriter, body []byte)
	blobs   [][]byte
	nonces  map[string]bool
	expires int64
}

func says(status int, body string) func(http.ResponseWriter, []byte) {
	return func(w http.ResponseWriter, _ []byte) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		io.WriteString(w, body)
	}
}

func refuses(status int, code string) func(http.ResponseWriter, []byte) {
	return says(status, `{"ok":false,"error":"`+code+`"}`)
}

// newFakeGateway starts the service, and points the relay of h at it.
func newFakeGateway(h *harness) *fakeGateway {
	key, err := ecdh.X25519().NewPrivateKey(bytes.Repeat([]byte{7}, 32))
	if err != nil {
		h.t.Fatal(err)
	}
	g := &fakeGateway{t: h.t, key: key, call: make(chan struct{}, 99), nonces: map[string]bool{},
		answers: []func(http.ResponseWriter, []byte){says(200, `{"ok":true}`)}}
	g.hs = httptest.NewUnstartedServer(g)
	g.hs.Config.ErrorLog = log.New(io.Discard, "", 0)
	g.hs.StartTLS()
	h.t.Cleanup(g.hs.Close)
	g.use(h)
	return g
}

// use sends the calls for push.example.com to the fake. The rest of the client stays as it is.
func (g *fakeGateway) use(h *harness) {
	fake, real := g.hs.Client().Transport.(*http.Transport), h.s.gateway.http.Transport.(*http.Transport)
	real.TLSClientConfig, real.DialContext = fake.TLSClientConfig, fake.DialContext
	h.s.gateway.backoff = [...]time.Duration{time.Millisecond, time.Millisecond}
}

func (g *fakeGateway) script(answers ...func(http.ResponseWriter, []byte)) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.answers, g.blobs = answers, nil
}

// tries returns the blob of each call since the last script.
func (g *fakeGateway) tries() [][]byte {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.blobs
}

func (g *fakeGateway) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	g.mu.Lock()
	var c pushwire.PushCall
	if r.Method != "POST" || r.URL.String() != "/v1/push" || r.Host != pushHost || len(body) > pushwire.MaxBody || pushwire.StrictJSON(body, &c) != nil {
		g.t.Errorf("bad call: %s %s%s %s", r.Method, r.Host, r.URL, body)
	}
	ticket, err := pushwire.OpenTicket(map[byte]*ecdh.PrivateKey{1: g.key}, pushHost, c.Ticket)
	if err != nil {
		g.t.Errorf("ticket: %v", err)
	} else if at, nonce, ok := pushwire.CheckCall(r.Header, ticket.Key, pushHost, body); !ok || time.Since(at).Abs() > time.Minute || g.nonces[nonce] {
		g.t.Errorf("signature %v at %v, or a nonce that came before", ok, at)
	} else {
		g.nonces[nonce] = true
	}
	g.blobs = append(g.blobs, c.Blob)
	g.expires = c.Expires
	answer := g.answers[0]
	if len(g.answers) > 1 {
		g.answers = g.answers[1:]
	}
	g.mu.Unlock()
	g.call <- struct{}{}
	answer(w, body)
}

const secretToken = "feedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedface"

// ticket does what the phone does after the owner said yes.
func (g *fakeGateway) ticket(pushKey string) string {
	g.t.Helper()
	pk, err := base64.StdEncoding.DecodeString(pushKey)
	if err != nil || len(pk) != ed25519.PublicKeySize {
		g.t.Fatalf("push key %q", pushKey)
	}
	rev := sha256.Sum256([]byte("secret"))
	raw, err := pushwire.SealTicket(1, g.key.PublicKey(), pushHost, pushwire.Ticket{Token: secretToken, Key: pk,
		ID: strings.Repeat("A", 22), Exp: time.Now().Add(pushwire.TicketLife).Unix(), Revoke: rev[:]})
	if err != nil {
		g.t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(raw)
}

func ticketJSON(ticket string, ends int64) string {
	return fmt.Sprintf(`{"apns_token":"","apns_env":"production","ticket":%q,"ticket_ends":%d,"notify_key":%q}`, ticket, ends, notifyB64)
}

type pushAnswer struct {
	Mode, Host, State, Error, Topic string
	PushKey                         string `json:"push_key"`
	Ends                            int64
}

func (h *harness) pushAs(d *signer) (p pushAnswer, raw string) {
	h.t.Helper()
	st, b := h.doAs(d, "GET", "/v1/status", nil)
	var r struct{ Push json.RawMessage }
	if st != 200 || json.Unmarshal(b, &r) != nil || json.Unmarshal(r.Push, &p) != nil {
		h.t.Fatalf("status %d %s", st, b)
	}
	return p, string(r.Push)
}

// gatewayPhone is a relay with a push service, and one phone that gave it a ticket.
func gatewayPhone(t *testing.T) (*harness, *signer, *fakeGateway, int64) {
	t.Helper()
	h := newHarness(t, withGateway)
	g := newFakeGateway(h)
	phone := newSigner(t, "iphone", "login")
	phone.token, phone.env = "", "production"
	h.mustPair(phone)
	p, _ := h.pushAs(phone)
	ends := time.Now().Add(pushwire.TicketLife).Unix()
	h.postToken(phone, 200, ticketJSON(g.ticket(p.PushKey), ends))
	return h, phone, g, ends
}

func (g *fakeGateway) waitCall() {
	g.t.Helper()
	select {
	case <-g.call:
	case <-time.After(5 * time.Second):
		g.t.Fatal("no call to the push service")
	}
}

// push makes one request, waits until its push is over, and denies it.
func (g *fakeGateway) push(h *harness, d *signer) Request {
	h.t.Helper()
	at := func() (p pushState) {
		h.s.mu.Lock()
		defer h.s.mu.Unlock()
		if x := h.s.pushes[d.name]; x != nil {
			p = *x
		}
		return p
	}
	before := at()
	ch := asyncSign(h.client(), d.pub("login"), []byte("data"))
	r := h.waitPendingAs(d)
	eventually(h.t, "the result of the push", func() bool { return at() != before })
	h.answerAs(d, r.ID, false, "")
	waitResult(h.t, ch)
	return r
}

func TestGatewayConfig(t *testing.T) {
	check := func(v string) error {
		c := Config{Name: "vm", URL: "https://s.example.com", Listen: "x", PushGateway: v}
		return c.Check()
	}
	for _, ok := range []string{"", "https://push.example.com", "https://push-1.example.com", "https://localhost"} {
		if err := check(ok); err != nil {
			t.Errorf("%q: %v", ok, err)
		}
	}
	for _, bad := range []string{"http://push.example.com", "push.example.com", "https://", "https://push.example.com/", "https://push.example.com/v1",
		"https://push.example.com:443", "https://push.example.com?", "https://push.example.com?x=1", "https://push.example.com#", "https://me:hunter2@push.example.com",
		"https://Push.example.com", "HTTPS://push.example.com", "https://push.example.com.", "https://.example.com", "https://a..b", "https://-a.com",
		"https://[::1]", "https://push.example.com\n", " https://push.example.com", "https://" + strings.Repeat("a.", 130) + "com"} {
		err := check(bad)
		if err == nil || !strings.HasPrefix(err.Error(), "push_gateway: ") || strings.Contains(err.Error(), "hunter2") {
			t.Errorf("%q: %v", bad, err)
		}
	}
	both := Config{Name: "vm", URL: "https://s.example.com", Listen: "x"}
	withAPNs(&both)
	withGateway(&both)
	if err := both.Check(); err == nil || !strings.Contains(err.Error(), "use only one") {
		t.Errorf("apns and push_gateway: %v", err)
	}
}

func TestGatewayStatus(t *testing.T) {
	h := newHarness(t, withGateway)
	g := newFakeGateway(h)
	phone, other := newSigner(t, "iphone", "login"), newSigner(t, "other", "git")
	// An older app sends its token in the pairing. The relay keeps the pairing, and not the token.
	phone.token, phone.env = secretToken, "production"
	_, b := h.pairSigner(phone)
	h.mustPair(other)
	p, raw := h.pushAs(phone)
	want := func(state string, ends int64, err string) string {
		return fmt.Sprintf(`{"mode":"gateway","host":"push.example.com","push_key":%q,"state":%q,"ends":%d,"error":%q}`, p.PushKey, state, ends, err)
	}
	if raw != want("no_address", 0, "") || !strings.Contains(string(b), `"push":`+raw) {
		t.Fatalf("status %s, pair answer %s", raw, b)
	}
	if o, _ := h.pushAs(other); o.PushKey == p.PushKey {
		t.Fatal("two phones have one push key")
	}
	if f, _ := os.ReadFile(h.s.pairingPath()); strings.Contains(string(f), secretToken) {
		t.Fatal("the relay keeps a push address")
	}
	ends := time.Now().Add(pushwire.TicketLife).Unix()
	h.postToken(phone, 200, ticketJSON(g.ticket(p.PushKey), ends))
	if _, raw = h.pushAs(phone); raw != want("ok", ends, "") {
		t.Fatalf("with a ticket: %s", raw)
	}
	if ds := h.s.Devices(); !ds[0].Push || ds[1].Push {
		t.Fatalf("devices %+v", ds)
	}
	// The push key and the ticket stay after a restart.
	h2 := newHarnessDir(t, withGateway, h.s.stateDir)
	if _, raw = h2.pushAs(phone); raw != want("ok", ends, "") {
		t.Fatalf("after a restart: %s", raw)
	}
	// The owner wants none.
	h2.postToken(phone, 200, `{"apns_token":"","apns_env":"production"}`)
	if _, raw = h2.pushAs(phone); raw != want("no_address", 0, "") || len(h2.s.Problems()) != 0 {
		t.Fatalf("no banners: %s %q", raw, h2.s.Problems())
	}
	// A new pairing gets a new key.
	h2.mustPair(phone)
	if n, _ := h2.pushAs(phone); n.PushKey == p.PushKey {
		t.Fatal("the push key outlived the pairing")
	}
}

func TestTokenFitsTheMode(t *testing.T) {
	ends := time.Now().Add(time.Hour).Unix()
	good := base64.StdEncoding.EncodeToString(make([]byte, pushwire.TicketSize))
	none := `{"apns_token":"","apns_env":"production"}`
	both := strings.Replace(ticketJSON(good, ends), `"apns_token":""`, `"apns_token":"beef"`, 1)
	for name, mod := range map[string]func(*Config){"direct": withAPNs, "gateway": withGateway, "off": nil} {
		h := newHarness(t, mod)
		phone := newSigner(t, "iphone", "login")
		phone.token = ""
		h.mustPair(phone)
		status := map[string][3]int{ // the choice: direct, gateway, off
			oldBody: {200, 409, 200}, sealedBody: {200, 409, 409}, none: {200, 200, 200},
			ticketJSON(good, ends): {409, 200, 409}, both: {409, 409, 409},
			// Bad in every mode.
			ticketJSON(good, 0):                   {400, 400, 400},
			ticketJSON(good, time.Now().Unix()-1): {400, 400, 400},
			strings.Replace(ticketJSON(good, ends), "production", "development", 1): {400, 400, 400},
			ticketJSON(good[4:], ends):                                {400, 400, 400},
			ticketJSON("*"+good[1:], ends):                            {400, 400, 400},
			strings.Replace(ticketJSON(good, ends), notifyB64, "", 1): {400, 400, 400},
		}
		for body, want := range status {
			h.postToken(phone, 200, none)
			w := want[map[string]int{"direct": 0, "gateway": 1, "off": 2}[name]]
			h.postToken(phone, w, body)
			d := h.s.devices[0]
			if w != 200 && (d.APNsToken != "" || d.Ticket != nil) || name == "gateway" && d.APNsToken != "" || name != "gateway" && d.Ticket != nil {
				t.Errorf("%s: %s left %+v", name, body, d)
			}
		}
	}
}

func TestGatewayPush(t *testing.T) {
	h, phone, g, _ := gatewayPhone(t)
	r := g.push(h, phone)
	// Shutdown waits for all pushes, so a clear push would be here now.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	h.s.Shutdown(ctx)
	blobs := g.tries()
	if len(blobs) != 1 || g.expires != r.Expires {
		t.Fatalf("%d calls, expires %d", len(blobs), g.expires)
	}
	if m := openBlob(t, blobs[0]); m != (pushwire.Message{V: 1, Op: "new", RID: r.ID, RK: h.s.rk, Exp: r.Expires}) {
		t.Fatalf("blob %+v", m)
	}
}

func TestGatewayAnswers(t *testing.T) {
	t.Parallel()
	ok := says(200, `{"ok":true}`)
	broken := func(w http.ResponseWriter, _ []byte) { panic(http.ErrAbortHandler) }
	redirect := func(w http.ResponseWriter, _ []byte) {
		w.Header().Set("Location", "https://push.example.com/v1/push")
		w.WriteHeader(http.StatusPermanentRedirect)
	}
	// echo puts the whole call into the answer, with the ticket.
	echo := func(w http.ResponseWriter, body []byte) {
		b, _ := json.Marshal(map[string]any{"ok": false, "error": string(body)})
		says(418, string(b))(w, nil)
	}
	for name, c := range map[string]struct {
		answers []func(http.ResponseWriter, []byte)
		tries   int
		state   string
		reason  string
		silent  bool
	}{
		"ok":                    {tries: 1, state: "ok", answers: []func(http.ResponseWriter, []byte){ok}},
		"bad request":           {tries: 1, state: "failing", reason: "status 400: it does not understand", answers: []func(http.ResponseWriter, []byte){refuses(400, "bad_request")}},
		"bad auth":              {tries: 1, state: "failing", reason: "status 401: it refused the signature", answers: []func(http.ResponseWriter, []byte){refuses(401, "bad_auth")}},
		"clock":                 {tries: 1, state: "failing", reason: "The push service has 2026-12-16 20:00Z, and the relay has 20", answers: []func(http.ResponseWriter, []byte){says(401, `{"ok":false,"error":"clock","time":1797451200}`)}},
		"clock, no time":        {tries: 1, state: "failing", reason: "the clock of this relay is wrong", answers: []func(http.ResponseWriter, []byte){refuses(401, "clock")}},
		"revoked":               {tries: 1, state: "no_address", reason: "the phone ended its ticket", answers: []func(http.ResponseWriter, []byte){refuses(403, "revoked")}},
		"403, another reason":   {tries: 1, state: "failing", reason: "status 403", answers: []func(http.ResponseWriter, []byte){refuses(403, "x")}},
		"410, another reason":   {tries: 1, state: "failing", reason: "status 410", answers: []func(http.ResponseWriter, []byte){refuses(410, "revoked")}},
		"403, but ok":           {tries: 1, state: "failing", reason: "status 403", answers: []func(http.ResponseWriter, []byte){says(403, `{"ok":true,"error":"revoked"}`)}},
		"410, but ok":           {tries: 1, state: "failing", reason: "status 410", answers: []func(http.ResponseWriter, []byte){says(410, `{"ok":true,"error":"token_dead"}`)}},
		"token dead":            {tries: 1, state: "no_address", reason: "Apple does not take", answers: []func(http.ResponseWriter, []byte){refuses(410, "token_dead")}},
		"ticket ended":          {tries: 1, state: "no_address", reason: "the ticket has ended", answers: []func(http.ResponseWriter, []byte){refuses(410, "ticket_ended")}},
		"unknown key":           {tries: 1, state: "no_address", reason: "an old key", answers: []func(http.ResponseWriter, []byte){refuses(410, "unknown_key")}},
		"slow down":             {tries: 1, state: "failing", reason: "status 429: too many", answers: []func(http.ResponseWriter, []byte){refuses(429, "slow_down"), ok}},
		"apple, then ok":        {tries: 2, state: "ok", answers: []func(http.ResponseWriter, []byte){refuses(502, "apple"), ok}},
		"off, twice, then ok":   {tries: 3, state: "ok", answers: []func(http.ResponseWriter, []byte){refuses(503, "off"), refuses(503, "off"), ok}},
		"off":                   {tries: 3, state: "failing", reason: "status 503: it sends no pushes", answers: []func(http.ResponseWriter, []byte){refuses(503, "off")}},
		"dead after a retry":    {tries: 2, state: "no_address", reason: "status 410", answers: []func(http.ResponseWriter, []byte){refuses(502, "apple"), refuses(410, "token_dead")}},
		"broken, then ok":       {tries: 2, state: "ok", answers: []func(http.ResponseWriter, []byte){broken, ok}},
		"broken":                {tries: 3, state: "failing", reason: "the connection broke", silent: true, answers: []func(http.ResponseWriter, []byte){broken}},
		"redirect":              {tries: 1, state: "failing", reason: "status 308", silent: true, answers: []func(http.ResponseWriter, []byte){redirect}},
		"403 of a proxy":        {tries: 1, state: "failing", reason: "status 403, but not from", silent: true, answers: []func(http.ResponseWriter, []byte){says(403, "<html>")}},
		"200 of another server": {tries: 1, state: "failing", reason: "status 200, but not from", silent: true, answers: []func(http.ResponseWriter, []byte){says(200, `{"hello":1}`)}},
		"200, not ok":           {tries: 1, state: "failing", reason: "status 200", answers: []func(http.ResponseWriter, []byte){refuses(200, "x")}},
		"echo":                  {tries: 1, state: "failing", reason: "status 418", answers: []func(http.ResponseWriter, []byte){echo}},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			h, phone, g, ends := gatewayPhone(t)
			g.script(c.answers...)
			secrets := h.s.devices[0]
			g.push(h, phone)
			blobs := g.tries()
			if len(blobs) != c.tries {
				t.Fatalf("%d tries, want %d", len(blobs), c.tries)
			}
			for _, b := range blobs {
				// The service makes the collapse ID from the blob, so equal blobs are one banner.
				if !bytes.Equal(b, blobs[0]) {
					t.Fatal("a retry has another blob, so it makes a second banner")
				}
			}
			p, raw := h.pushAs(phone)
			if p.State != c.state || !strings.Contains(p.Error, c.reason) || (c.reason == "") != (p.Error == "") {
				t.Fatalf("status %s", raw)
			}
			dropped := c.state == "no_address"
			if d := h.s.devices[0]; (d.Ticket == nil) != dropped || (p.Ends == 0) != dropped || !dropped && p.Ends != ends || d.PushSeed == nil {
				t.Fatalf("the ticket is dropped: %v, ends %d", d.Ticket == nil, p.Ends)
			}
			health := strings.Join(h.s.Problems(), "\n")
			if (health == "") != (c.reason == "") || !strings.Contains(health, c.reason) || strings.Contains(health, "the push service does not answer since 20") != c.silent {
				t.Fatalf("health %q", health)
			}
			// Push is off only without a ticket. A failed push needs no new pairing.
			if off := strings.Contains(health, `push to device "iphone" is off since`); off != dropped || strings.Contains(health, "apns") ||
				strings.Contains(health, `the last push to device "iphone" failed at`) != (c.state == "failing") {
				t.Fatalf("health %q", health)
			}
			devices, _ := json.Marshal(h.s.Devices())
			out := h.logs.String() + health + raw + string(devices)
			for what, secret := range map[string][]byte{"ticket": secrets.Ticket, "notify key": secrets.notifyKey, "seed": secrets.PushSeed} {
				if s := base64.StdEncoding.EncodeToString(secret); strings.Contains(out, s[:40]) {
					t.Errorf("the %s is in:\n%s", what, out)
				}
			}
			if dropped {
				// A restart keeps the reason, and a new ticket ends it.
				h = newHarnessDir(t, withGateway, h.s.stateDir)
				g.use(h)
				if got := strings.Join(h.s.Problems(), "\n"); got != health {
					t.Fatalf("health after a restart: %q", got)
				}
				h.postToken(phone, 200, ticketJSON(g.ticket(p.PushKey), ends))
			}
			g.script(ok)
			g.push(h, phone)
			if p, raw := h.pushAs(phone); p.State != "ok" || p.Error != "" || len(h.s.Problems()) != 0 {
				t.Fatalf("after a good push: %s %q", raw, h.s.Problems())
			}
		})
	}
}

// An answer to the request ends the tries, and says nothing about the push service.
func TestGatewayStopsWithTheRequest(t *testing.T) {
	h, phone, g, _ := gatewayPhone(t)
	h.s.gateway.backoff = [...]time.Duration{time.Hour, time.Hour}
	g.script(refuses(503, "off"))
	ch := asyncSign(h.client(), phone.pub("login"), []byte("data"))
	r := h.waitPendingAs(phone)
	g.waitCall()
	h.answerAs(phone, r.ID, false, "")
	waitResult(t, ch)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	h.s.Shutdown(ctx)
	if ctx.Err() != nil || len(g.tries()) != 1 || len(h.s.Problems()) != 0 {
		t.Fatalf("%v, %d tries, problems %q", ctx.Err(), len(g.tries()), h.s.Problems())
	}
}

func TestGatewayTicketEnd(t *testing.T) {
	h, phone, g, ends := gatewayPhone(t)
	notes := make(chan string, 4)
	h.s.Notify = func(m string) { notes <- m }
	end := time.Unix(ends, 0)
	at := func(left time.Duration) string {
		h.s.Now = func() time.Time { return end.Add(-left) }
		h.s.Sweep()
		return strings.Join(h.s.Problems(), "\n")
	}
	if p := at(ticketWarning + time.Second); p != "" {
		t.Fatalf("15 days before: %q", p)
	}
	if p := at(ticketWarning); !strings.HasPrefix(p, `banners for "iphone" end at `+minuteUTC(end)) || strings.Contains(p, "\n") {
		t.Fatalf("14 days before: %q", p)
	}
	at(time.Second)
	if h.s.devices[0].Ticket == nil {
		t.Fatal("dropped too early")
	}
	if at(0); h.s.devices[0].Ticket == nil {
		t.Fatal("dropped with no wait")
	}
	if p := at(-ticketOverWait); !strings.Contains(p, "the ticket has ended") || strings.Contains(p, "\n") || h.s.devices[0].Ticket != nil {
		t.Fatalf("at the end: %q", p)
	}
	select {
	case <-notes:
	case <-time.After(2 * time.Second):
		t.Fatal("no alert")
	}
	if ds, err := loadDevices(h.s.pairingPath()); err != nil || ds[0].Ticket != nil || ds[0].PushOff == nil {
		t.Fatalf("the file: %v", err)
	}
	h.s.Now = time.Now
	ch := asyncSign(h.client(), phone.pub("login"), []byte("data"))
	h.answerAs(phone, h.waitPendingAs(phone).ID, false, "")
	waitResult(t, ch)
	if len(g.tries()) != 0 {
		t.Fatal("a push with no ticket")
	}
}

// A wall clock that is ahead for a moment does not end a good ticket.
func TestGatewayTicketAndAWrongClock(t *testing.T) {
	h, _, _, _ := gatewayPhone(t)
	for _, now := range []time.Time{
		afterSleep(t, 400*24*time.Hour),
		afterSleep(t, 400*24*time.Hour).Add(ticketOverWait - time.Minute),
		time.Now().Add(ticketOverWait),                                    // right again
		afterSleep(t, 400*24*time.Hour).Add(ticketOverWait + time.Minute), // a new wait starts
	} {
		h.s.Now = func() time.Time { return now }
		h.s.Sweep()
		if h.s.devices[0].Ticket == nil {
			t.Fatalf("the ticket went at %v", now)
		}
	}
	if ds, err := loadDevices(h.s.pairingPath()); err != nil || ds[0].Ticket == nil {
		t.Fatalf("the file: %v", err)
	}
}

// A removed phone leaves nothing in the file. A push that waits for its turn is not sent.
func TestGatewayRemove(t *testing.T) {
	h, phone, g, _ := gatewayPhone(t)
	other := newSigner(t, "other", "git")
	h.mustPair(other)
	d := h.s.devices[0]
	if err := h.s.UnpairDevice("iphone"); err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(h.s.pairingPath())
	for _, secret := range [][]byte{d.Ticket, d.PushSeed, d.notifyKey} {
		if strings.Contains(string(b), base64.StdEncoding.EncodeToString(secret)) {
			t.Fatal("the file keeps a secret of the removed phone")
		}
	}
	h.s.pushThrough(context.Background(), pushTo{device: "iphone", tk: d.tkRaw, id: "x"}, time.Now().Unix()+60)
	if len(g.tries()) != 0 {
		t.Fatal("a push for a removed phone")
	}
	if st, _ := h.doAs(phone, "GET", "/v1/status", nil); st != 401 {
		t.Fatalf("the removed phone: %d", st)
	}
}

// The file of a relay that sent direct loads, and only a relay with a push service changes it.
func TestGatewayPairingFile(t *testing.T) {
	h, phone, _ := phoneOnly(t)
	h.postToken(phone, 200, sealedBody)
	old, _ := os.ReadFile(h.s.pairingPath())
	for _, field := range []string{"ticket", "push_seed"} {
		if strings.Contains(string(old), field) {
			t.Fatalf("a direct relay writes %s", field)
		}
	}
	for _, mod := range []func(*Config){withAPNs, nil} {
		newHarnessDir(t, mod, h.s.stateDir)
		if b, _ := os.ReadFile(h.s.pairingPath()); !bytes.Equal(b, old) {
			t.Fatalf("a start changed the file:\n%s", b)
		}
	}
	h2 := newHarnessDir(t, withGateway, h.s.stateDir)
	b, _ := os.ReadFile(h.s.pairingPath())
	if strings.Contains(string(b), "beef") || !strings.Contains(string(b), `"push_seed"`) {
		t.Fatalf("with a push service: %s", b)
	}
	if ps := h2.s.Problems(); len(ps) != 1 || !strings.Contains(ps[0], `no banners for "iphone": the app has not sent its address`) {
		t.Fatalf("problems %q", ps)
	}
	// And back. The relay needs the address again, and takes nothing from the push service.
	h3 := newHarnessDir(t, withAPNs, h.s.stateDir)
	p := newNotePusher()
	h3.s.Push = p
	h3.postToken(phone, 200, sealedBody)
	pushOf(h3, phone, p)
	h3.notePush("iphone", apns.ErrUnregistered)
	if h3.s.devices[0].APNsToken != "" {
		t.Fatal("the dead token stays")
	}
	// A bad value stops the start, as for every other field.
	for _, bad := range []string{`"ticket": "AAAA",`, `"push_seed": "AAAA",`, `"push_seed": "*",`} {
		os.WriteFile(h.s.pairingPath(), bytes.Replace(old, []byte(`"device":`), []byte(bad+`"device":`), 1), 0o600)
		if _, err := loadDevices(h.s.pairingPath()); err == nil {
			t.Errorf("%s loads", bad)
		}
	}
	// A file from a later release loads.
	os.WriteFile(h.s.pairingPath(), bytes.Replace(old, []byte(`"device":`), []byte(`"later": {"a": 1}, "device":`), 1), 0o600)
	if _, err := loadDevices(h.s.pairingPath()); err != nil {
		t.Error(err)
	}
}

// Nothing ends the line about a silent service when no phone has a ticket, so it must not stay.
func TestGatewaySilentWithoutTicket(t *testing.T) {
	h, phone, g, _ := gatewayPhone(t)
	g.script(func(http.ResponseWriter, []byte) { panic(http.ErrAbortHandler) })
	g.push(h, phone)
	if p := strings.Join(h.s.Problems(), "\n"); !strings.Contains(p, "does not answer since") {
		t.Fatalf("problems %q", p)
	}
	h.postToken(phone, 200, `{"apns_token":"","apns_env":"production"}`)
	if p := strings.Join(h.s.Problems(), "\n"); strings.Contains(p, "does not answer since") {
		t.Fatalf("with no banners: %q", p)
	}
	// A new ticket starts with no fault.
	p, _ := h.pushAs(phone)
	h.postToken(phone, 200, ticketJSON(g.ticket(p.PushKey), time.Now().Add(pushwire.TicketLife).Unix()))
	if p := h.s.Problems(); len(p) != 0 {
		t.Fatalf("with a new ticket: %q", p)
	}
}

// The request ends while a try is open.
func TestGatewayEndsDuringTry(t *testing.T) {
	const none, off = "push service: no answer before the request expired", "push service: status 503: it sends no pushes now"
	for name, c := range map[string]struct {
		cause  error
		before bool // the try before got an answer
		want   string
	}{
		"expired":                  {errPushExpired, false, none},
		"expired, after an answer": {errPushExpired, true, off},
		"answered by a phone":      {errPushEnded, false, ""},
	} {
		h, phone, g, _ := gatewayPhone(t)
		ctx, cancel := context.WithCancelCause(context.Background())
		over := make(chan struct{})
		answers := []func(http.ResponseWriter, []byte){func(http.ResponseWriter, []byte) { cancel(c.cause); <-over }}
		if c.before {
			answers = append([]func(http.ResponseWriter, []byte){refuses(503, "off")}, answers...)
		}
		g.script(answers...)
		d := h.s.devices[0]
		h.s.pushThrough(ctx, pushTo{device: phone.name, tk: d.tkRaw, id: "x"}, time.Now().Unix()+60)
		close(over)
		if p, _ := h.pushAs(phone); p.Error != c.want {
			t.Errorf("%s: error %q", name, p.Error)
		}
		if p := strings.Join(h.s.Problems(), "\n"); strings.Contains(p, "does not answer since") {
			t.Errorf("%s: problems %q", name, p)
		}
		if logs := h.logs.String(); strings.Contains(logs, "push service: ") != (c.want != "") {
			t.Errorf("%s: log %q", name, logs)
		}
		// The request is over before the first try.
		if err := h.s.gateway.send(ctx, d.PushSeed, d.Ticket, nil, 0); err == nil || err.Error() != none {
			t.Errorf("%s: %v", name, err)
		}
	}
}

// Somebody on the way can send any certificate. Its text must not get into the log.
func TestGatewayBadCertificate(t *testing.T) {
	pub, key, _ := ed25519.GenerateKey(rand.Reader)
	now := time.Now()
	for name, c := range map[string]struct {
		names []string
		end   time.Time
		trust bool
		want  string
	}{
		"not trusted":  {[]string{pushHost}, now.Add(time.Hour), false, "this relay does not trust its certificate"},
		"another host": {[]string{"a\nFORGED"}, now.Add(time.Hour), true, "its certificate is for another host name"},
		"expired":      {[]string{pushHost}, now.Add(-time.Hour), true, "its certificate has expired"},
	} {
		tmpl := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "a\nFORGED"}, DNSNames: c.names,
			NotBefore: now.Add(-2 * time.Hour), NotAfter: c.end, IsCA: true, BasicConstraintsValid: true}
		der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, pub, key)
		if err != nil {
			t.Fatal(err)
		}
		cert, err := x509.ParseCertificate(der)
		if err != nil {
			t.Fatal(err)
		}
		hs := httptest.NewUnstartedServer(http.NotFoundHandler())
		hs.Config.ErrorLog = log.New(io.Discard, "", 0)
		hs.TLS = &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}}}
		hs.StartTLS()
		roots := x509.NewCertPool()
		if c.trust {
			roots.AddCert(cert)
		}
		client := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: roots},
			DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
				return new(net.Dialer).DialContext(ctx, network, hs.Listener.Addr().String())
			}}}
		_, err = client.Get("https://" + pushHost)
		if err == nil {
			t.Fatalf("%s: the call passed", name)
		}
		if got := networkReason(err); !strings.HasPrefix(got, c.want) || strings.Contains(got, "FORGED") {
			t.Errorf("%s: %q", name, got)
		}
		hs.Close()
	}
}
