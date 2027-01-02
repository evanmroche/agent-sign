package pushwire

import (
	"bytes"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/hpke"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"regexp"
	"time"
)

// A ticket lets one relay send banners to one phone through the push service (design: "The push
// service"). The phone seals it to the key of the service, so the relay cannot read the push address.
const (
	ticketInfo  = "agent-sign-push-ticket-v1\n"
	ticketPlain = 512
	// TicketSize is the length of every ticket: key ID, HPKE enc, ciphertext, tag.
	TicketSize = 1 + 32 + ticketPlain + 16
	// TicketLife is how long the phone makes a ticket for.
	TicketLife = 90 * 24 * time.Hour
	// ticketMax also takes the ticket of a phone whose clock is a little wrong.
	ticketMax = 91 * 24 * time.Hour
)

// Errors of OpenTicket and CheckEnd.
var (
	ErrTicket      = errors.New("pushwire: bad ticket")
	ErrTicketEnded = errors.New("pushwire: the ticket has ended")
	ErrUnknownKey  = errors.New("pushwire: no key of this service opens the ticket")
)

// Ticket is the text in a ticket.
type Ticket struct {
	V     int    `json:"v"`
	Token string `json:"tok"` // the push address of the phone, hex
	Key   []byte `json:"pk"`  // the relay's push key, Ed25519
	// ID and Revoke stay the same when the phone renews a ticket, so one revoke ends all of them.
	ID     string `json:"id"` // b64url of 16 bytes
	Exp    int64  `json:"exp"`
	Revoke []byte `json:"rev"` // SHA-256 of the secret that ends the ticket
}

// tokenRE matters: the token goes into the path of the call to Apple.
var tokenRE = regexp.MustCompile(`^[0-9a-f]{64,200}$`)

// hostRE takes a host name in small letters only, because the phone, the relay, and the service sign this exact
// text. The app and its build scripts have the same rule.
var hostRE = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$`)

// IsHost reports whether s can be the host name of a push service.
func IsHost(s string) bool { return len(s) <= 253 && hostRE.MatchString(s) }

// is16Bytes reports whether s is the b64url of 16 bytes. Go skips a line break in b64, so the length counts too:
// one value must have one text.
func is16Bytes(s string) bool {
	b, err := base64.RawURLEncoding.Strict().DecodeString(s)
	return err == nil && len(b) == 16 && len(s) == 22
}

func (t *Ticket) check() error {
	if t.V != 1 || !tokenRE.MatchString(t.Token) || len(t.Key) != ed25519.PublicKeySize || !is16Bytes(t.ID) ||
		len(t.Revoke) != sha256.Size {
		return ErrTicket
	}
	return nil
}

// CheckEnd checks the end of the ticket. Call it only after the time of a signed call showed that the clock of
// the service is right: with a wrong clock, every relay would hear that its ticket has ended, and drop it.
func (t *Ticket) CheckEnd(now time.Time) error {
	if t.Exp > now.Add(ticketMax).Unix() {
		return ErrTicket
	}
	if t.Exp <= now.Unix() {
		return ErrTicketEnded
	}
	return nil
}

// Ends reports whether secret is the one that ends the ticket.
func (t *Ticket) Ends(secret []byte) bool {
	sum := sha256.Sum256(secret)
	return subtle.ConstantTimeCompare(sum[:], t.Revoke) == 1
}

// SealTicket does what the phone does. host is the host name of the service.
func SealTicket(keyID byte, pub *ecdh.PublicKey, host string, t Ticket) ([]byte, error) {
	t.V = 1
	text, err := json.Marshal(t)
	if err != nil {
		return nil, err
	}
	if len(text) > ticketPlain {
		return nil, errors.New("pushwire: the ticket is too long")
	}
	text = append(text, bytes.Repeat([]byte(" "), ticketPlain-len(text))...)
	pk, err := hpke.NewDHKEMPublicKey(pub)
	if err != nil {
		return nil, err
	}
	sealed, err := hpke.Seal(pk, hpke.HKDFSHA256(), hpke.ChaCha20Poly1305(), []byte(ticketInfo+host), text)
	if err != nil {
		return nil, err
	}
	return append([]byte{keyID}, sealed...), nil
}

// OpenTicket opens a ticket, and checks all but its end: see CheckEnd. keys holds the ticket keys of the service,
// by ID. Anybody can make a ticket, because the key that seals it is public: nothing in it is proof.
func OpenTicket(keys map[byte]*ecdh.PrivateKey, host string, raw []byte) (*Ticket, error) {
	if len(raw) != TicketSize {
		return nil, ErrTicket
	}
	k := keys[raw[0]]
	if k == nil {
		return nil, ErrUnknownKey
	}
	pk, err := hpke.NewDHKEMPrivateKey(k)
	if err != nil {
		return nil, err
	}
	text, err := hpke.Open(pk, hpke.HKDFSHA256(), hpke.ChaCha20Poly1305(), []byte(ticketInfo+host), raw[1:])
	if err != nil {
		// The ticket can be for an old key with the same ID. The relay must then get a new ticket.
		return nil, ErrUnknownKey
	}
	var t Ticket
	if StrictJSON(text, &t) != nil {
		return nil, ErrTicket
	}
	return &t, t.check()
}

// StrictJSON reads one JSON object with no unknown field and nothing after it.
func StrictJSON(b []byte, v any) error {
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	if err := dec.Decode(v); err != nil {
		return err
	}
	if _, err := dec.Token(); err != io.EOF {
		return errors.New("text after the JSON object")
	}
	return nil
}
