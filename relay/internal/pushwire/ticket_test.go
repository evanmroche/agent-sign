package pushwire

import (
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/hpke"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"
)

var update = flag.Bool("update", false, "write testdata/ticket.json again")

// ticketVectors is testdata/ticket.json. The Swift tests read the same file: they make the text of
// "want" and open "sealed" with "private".
type ticketVectors struct {
	Host    string `json:"host"`
	KeyID   byte   `json:"key_id"`
	Private []byte `json:"private"`
	Public  []byte `json:"public"`
	Now     int64  `json:"now"`
	Secret  []byte `json:"secret"`
	Want    Ticket `json:"want"`
	Sealed  []byte `json:"sealed"`
}

func testTicket(now time.Time) Ticket {
	sum := sha256.Sum256(make([]byte, 32))
	pub := ed25519.NewKeyFromSeed(make([]byte, 32)).Public().(ed25519.PublicKey)
	return Ticket{V: 1, Token: strings.Repeat("0a", 32), Key: pub, ID: base64.RawURLEncoding.EncodeToString(make([]byte, 16)),
		Exp: now.Add(TicketLife).Unix(), Revoke: sum[:]}
}

func testKeys(t *testing.T) (*ecdh.PrivateKey, map[byte]*ecdh.PrivateKey) {
	t.Helper()
	k, err := ecdh.X25519().NewPrivateKey([]byte(strings.Repeat("k", 32)))
	if err != nil {
		t.Fatal(err)
	}
	return k, map[byte]*ecdh.PrivateKey{7: k}
}

func TestTicketVectors(t *testing.T) {
	const file = "testdata/ticket.json"
	k, keys := testKeys(t)
	if *update {
		now := time.Unix(1797465600, 0)
		v := ticketVectors{Host: "push.example.com", KeyID: 7, Private: k.Bytes(), Public: k.PublicKey().Bytes(), Now: now.Unix(),
			Secret: make([]byte, 32), Want: testTicket(now)}
		var err error
		if v.Sealed, err = SealTicket(7, k.PublicKey(), v.Host, v.Want); err != nil {
			t.Fatal(err)
		}
		b, _ := json.MarshalIndent(v, "", "  ")
		if err := os.WriteFile(file, append(b, '\n'), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	b, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	var v ticketVectors
	if err := json.Unmarshal(b, &v); err != nil {
		t.Fatal(err)
	}
	got, err := OpenTicket(keys, v.Host, v.Sealed)
	if err != nil {
		t.Fatal(err)
	}
	if err := got.CheckEnd(time.Unix(v.Now, 0)); err != nil {
		t.Fatal(err)
	}
	if got.Token != v.Want.Token || got.ID != v.Want.ID || got.Exp != v.Want.Exp || string(got.Key) != string(v.Want.Key) {
		t.Fatalf("%+v", got)
	}
	if !got.Ends(v.Secret) || got.Ends([]byte("x")) || got.Ends(nil) {
		t.Fatal("the revoke secret")
	}
}

func TestOpenTicketRefuses(t *testing.T) {
	now := time.Unix(1797465600, 0)
	k, keys := testKeys(t)
	seal := func(change func(*Ticket)) []byte {
		x := testTicket(now)
		change(&x)
		raw, err := SealTicket(7, k.PublicKey(), "push.example.com", x)
		if err != nil {
			t.Fatal(err)
		}
		return raw
	}
	good := seal(func(*Ticket) {})
	flip := func(i int) []byte { b := append([]byte(nil), good...); b[i] ^= 1; return b }
	text := func(s string) []byte {
		pk, _ := hpke.NewDHKEMPublicKey(k.PublicKey())
		b, err := hpke.Seal(pk, hpke.HKDFSHA256(), hpke.ChaCha20Poly1305(), []byte(ticketInfo+"push.example.com"), []byte(s+strings.Repeat(" ", 512-len(s))))
		if err != nil {
			t.Fatal(err)
		}
		return append([]byte{7}, b...)
	}
	plain, _ := json.Marshal(testTicket(now))
	for name, c := range map[string]struct {
		raw  []byte
		want error
	}{
		"empty":          {nil, ErrTicket},
		"short":          {good[:len(good)-1], ErrTicket},
		"long":           {append(append([]byte(nil), good...), 0), ErrTicket},
		"other key ID":   {flip(0), ErrUnknownKey},
		"changed enc":    {flip(5), ErrUnknownKey},
		"changed text":   {flip(100), ErrUnknownKey},
		"ended":          {seal(func(x *Ticket) { x.Exp = now.Unix() }), ErrTicketEnded},
		"in 10 years":    {seal(func(x *Ticket) { x.Exp = now.AddDate(10, 0, 0).Unix() }), ErrTicket},
		"token slash":    {seal(func(x *Ticket) { x.Token = strings.Repeat("0a", 31) + "/a" }), ErrTicket},
		"token dots":     {seal(func(x *Ticket) { x.Token = strings.Repeat("0a", 31) + ".." }), ErrTicket},
		"token question": {seal(func(x *Ticket) { x.Token = strings.Repeat("0a", 31) + "?a" }), ErrTicket},
		"token line":     {seal(func(x *Ticket) { x.Token += "\n" }), ErrTicket},
		"token capitals": {seal(func(x *Ticket) { x.Token = strings.ToUpper(x.Token) }), ErrTicket},
		"token short":    {seal(func(x *Ticket) { x.Token = x.Token[:62] }), ErrTicket},
		"key":            {seal(func(x *Ticket) { x.Key = x.Key[:31] }), ErrTicket},
		"id":             {seal(func(x *Ticket) { x.ID = x.ID[:20] }), ErrTicket},
		"id line":        {seal(func(x *Ticket) { x.ID = x.ID[:9] + "\r\n" + x.ID[9:] }), ErrTicket},
		"revoke":         {seal(func(x *Ticket) { x.Revoke = nil }), ErrTicket},
		"version":        {text(strings.Replace(string(plain), `"v":1`, `"v":2`, 1)), ErrTicket},
		"unknown field":  {text(strings.Replace(string(plain), `"v":1`, `"v":1,"x":1`, 1)), ErrTicket},
		"two objects":    {text(string(plain) + "{}"), ErrTicket},
		"text, not JSON": {text("hello"), ErrTicket},
	} {
		x, err := OpenTicket(keys, "push.example.com", c.raw)
		if err == nil {
			err = x.CheckEnd(now)
		}
		if !errors.Is(err, c.want) {
			t.Errorf("%s: %v, want %v", name, err, c.want)
		}
	}
	if _, err := OpenTicket(keys, "other.example.com", good); !errors.Is(err, ErrUnknownKey) {
		t.Errorf("another host: %v", err)
	}
	if _, err := OpenTicket(keys, "push.example.com", good); err != nil {
		t.Error(err)
	}
}

func TestCall(t *testing.T) {
	key := ed25519.NewKeyFromSeed(make([]byte, 32))
	pub := key.Public().(ed25519.PublicKey)
	now, body := time.Unix(1797465600, 0), []byte(`{"a":1}`)
	fresh := func() http.Header { h := http.Header{}; SignCall(h, key, "push.example.com", now, body); return h }
	h := fresh()
	at, nonce, ok := CheckCall(h, pub, "push.example.com", body)
	if !ok || !at.Equal(now) || nonce == "" {
		t.Fatal(at, nonce, ok)
	}
	if _, other, _ := CheckCall(fresh(), pub, "push.example.com", body); other == nonce {
		t.Error("two calls have one nonce")
	}
	for name, bad := range map[string]func(http.Header) (string, []byte){
		"host": func(http.Header) (string, []byte) { return "other.example.com", body },
		"body": func(http.Header) (string, []byte) { return "push.example.com", []byte(`{"a":2}`) },
		"time": func(h http.Header) (string, []byte) { h.Set(HeaderTime, "1797465601"); return "push.example.com", body },
		"plus": func(h http.Header) (string, []byte) {
			h.Set(HeaderTime, "+1797465600")
			return "push.example.com", body
		},
		"nonce": func(h http.Header) (string, []byte) {
			h.Set(HeaderNonce, strings.Repeat("A", 22))
			return "push.example.com", body
		},
		"no auth":     func(h http.Header) (string, []byte) { h.Del(HeaderAuth); return "push.example.com", body },
		"two headers": func(h http.Header) (string, []byte) { h.Add(HeaderTime, "1"); return "push.example.com", body },
	} {
		h := fresh()
		host, b := bad(h)
		if _, _, ok := CheckCall(h, pub, host, b); ok {
			t.Errorf("%s: the call passes", name)
		}
	}
}

// A nonce with a line break is another text for the same bytes.
func TestNonceHasOneText(t *testing.T) {
	key := ed25519.NewKeyFromSeed(make([]byte, 32))
	for nonce, want := range map[string]bool{strings.Repeat("A", 22): true, strings.Repeat("A", 22) + "\n": false, "\r\n" + strings.Repeat("A", 22): false} {
		h := http.Header{}
		signCall(h, key, "push.example.com", "1797465600", nonce, nil)
		if _, _, ok := CheckCall(h, key.Public().(ed25519.PublicKey), "push.example.com", nil); ok != want {
			t.Errorf("%q: %v", nonce, ok)
		}
	}
}

func FuzzOpenTicket(f *testing.F) {
	k, err := ecdh.X25519().NewPrivateKey([]byte(strings.Repeat("k", 32)))
	if err != nil {
		f.Fatal(err)
	}
	now := time.Unix(1797465600, 0)
	raw, _ := SealTicket(7, k.PublicKey(), "h", testTicket(now))
	f.Add(raw, []byte(`{"v":1}`))
	f.Fuzz(func(t *testing.T, raw, text []byte) {
		if x, err := OpenTicket(map[byte]*ecdh.PrivateKey{7: k}, "h", raw); err == nil && !tokenRE.MatchString(x.Token) {
			t.Fatal(x.Token)
		}
		var x Ticket
		if StrictJSON(text, &x) == nil && x.check() == nil && !tokenRE.MatchString(x.Token) {
			t.Fatal(x.Token)
		}
	})
}
