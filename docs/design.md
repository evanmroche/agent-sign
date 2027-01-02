# Agent Sign: system design and protocol

This file is the contract between the relay (`relay/`, Go), the iPhone app, and Agent Sign Desk
(`app/`, Swift). It describes protocol 1. Change it first, then the code on both sides. To install
and run Agent Sign, read [operations.md](operations.md).

## Overview

```
agent on a server (ssh, git, an unlock helper)
   |  SSH_AUTH_SOCK=/run/agent-sign/agent.sock          (ssh-agent protocol)
   v
agent-sign relay on the VM  ----- APNs push: sealed request ID ----->  iPhone
   ^                                                                    |
   |  HTTPS through a reverse proxy (private network)                   |
   +---- GET /v1/requests/{id}, POST /v1/requests/{id}/answer <---------+
```

1. A client (`ssh`, `ssh-keygen -Y sign`) asks the relay's agent socket for a signature.
2. The relay stores a request and sends an APNs push. It holds the request ID, sealed for the phone.
3. The notification service extension opens the push, fetches the request, and checks the relay's
   signature on it. It then runs the checks and writes the banner text.
4. The owner presses and holds the banner. The content extension fetches the request again,
   runs the checks again, and shows the card (see "The card").
5. **Approve** signs with the Face ID key in the content extension and posts the signature.
   **Deny** posts a denial. The relay returns the signature (or a failure) to the client.

Findings from the prototype that fixed this shape:

- A Secure Enclave key with `.biometryCurrentSet` signs in the content extension, with Face ID,
  phone unlocked or locked. On the lock screen iOS asks for an unlock before the card shows.
- The same key fails from any background process (`-1004 User interaction required`). So the
  app never signs in the background, and the notification has **no actions**.
- Live Activity buttons run in the background. They are not used.

## Keys

The app makes four P-256 keys in the Secure Enclave. They cannot be exported, backed up, or
synced. They live in the keychain group `<TEAM>.<bundle id>`, so the app and both extensions use
them. The owner can add more signing keys (see "Adding and deleting keys").

| Name (tag) | Access control | Accessible | Use |
|------------|----------------|------------|-----|
| `<bundle id>.login` | `.privateKeyUsage` + `.biometryCurrentSet` | passcode set, this device | SSH logins only |
| `<bundle id>.git` | `.privateKeyUsage` + `.biometryCurrentSet` | passcode set, this device | `sshsig` with namespace `git` only |
| `<bundle id>.ssh-ca` | `.privateKeyUsage` + `.biometryCurrentSet` | passcode set, this device | SSH user certificates only |
| `<bundle id>.transport` | `.privateKeyUsage` | after first unlock, this device | Signs the phone's API calls. No Face ID. |

`AGENT_SIGN_KEY_PREFIX` can replace `<bundle id>` in the tags. The SSH public keys are
`ecdsa-sha2-nistp256`. Their comments are `iphone-agent-sign-login`, `iphone-agent-sign-git`, and
`iphone-agent-sign-ca`. A key with a label has the comment `iphone-agent-sign-<key name>`.

A change of the Face ID enrolment makes the three signing keys unusable. iOS deletes them when
the owner removes the passcode. The app keeps the state of the enrolment for each key, and warns when it
changed. A state that it cannot read is not a change. A new major version of the system can give another state
for the same faces, so the app then starts the record again. It keeps the mark of a key that refused to
sign. It never replaces or deletes a key by itself. The
owner taps **Replace all keys**, then installs the new public keys everywhere.
The transport key stays, so the relays still know the phone and get the new public keys.

The app also makes one **notification key** for each relay: 32 random bytes that seal the relay's
pushes to this phone (see "Push"). It is in the same keychain group, readable after the first unlock,
on this device only.

To replace a key, the app first makes the new key. It deletes the old key only when that worked. When the
new key fails, the old key stays, and the app names the keys that it did not replace.

## Encodings

- `b64`: standard base64 with padding.
- `b64url`: base64url with no padding.
- SSH wire types (`string`, `uint32`, `mpint`, `bool`, `byte`) follow RFC 4251.
- A **public key blob** is the SSH wire form of a public key (the base64 part of an
  `authorized_keys` line, decoded).
- A **signature blob** is the SSH wire form of a signature: `string algorithm`,
  `string signature`. For `ecdsa-sha2-nistp256` the inner string is `mpint r`, `mpint s`.
- All JSON is UTF-8. Times are Unix seconds (integers).

## Relay identity and pairing

Each relay has an Ed25519 key, made on first start, in `/var/lib/agent-sign/relay.key`. Its ID is
`rk` = the first 8 bytes of `SHA-256(public key)`, as lowercase hex (16 characters).
A relay with paired devices and no `relay.key` does not start. A new key would be a new identity,
and every device pins the old one.

The relay has a name. The app accepts only 1 to 32 of `a-z`, `0-9`, and `-`. The base URL must be
`https`, with no user, query, or fragment. The relay also refuses to make a link for a URL with a
path, because the phone signs the path. With another name or URL the relay runs, but it logs a
warning, `agent-sign health` reports it, and `agent-sign pair` refuses.

The name goes into every certificate, so a renamed relay refuses certificates from the devices
that paired under the old name. Each device must pair again. Logins and git signatures still work.

`agent-sign pair` prints a pairing link and a QR code of it:

```
agentsign://pair?v=1&name=<relay name>&url=<base URL>&key=<b64url Ed25519 public key>&code=<b64url 16 random bytes>[&local=<local URL>]
```

`local` is for the desk only (see "Offline fallback").

- The code is valid for 10 minutes and for one use. A new `agent-sign pair` replaces it.
- The iOS Camera app opens the link in Agent Sign. The app has a scanner of its own, which takes only a
  pairing link and keeps no picture. It also accepts a pasted link.
- An app that is built with its own `AGENT_SIGN_URL_SCHEME` accepts links with that scheme and with
  `agentsign`.
- The app shows the relay name and the address, and asks the owner to confirm. The page of the relay shows
  `rk`.
- The app and the desk refuse a relay whose name another paired relay has with another `rk`. The
  owner must remove the old one first.

`POST /v1/pair` carries no phone signature. The code authenticates it. Body:

```json
{
  "code": "<b64url>",
  "device": "iPhone",
  "apns_token": "",
  "apns_env": "development",
  "transport_key": "<b64 X9.63 uncompressed P-256 point, 65 bytes>",
  "keys": {
    "login": "ecdsa-sha2-nistp256 AAAA... iphone-agent-sign-login",
    "git": "ecdsa-sha2-nistp256 AAAA... iphone-agent-sign-git",
    "ssh-ca": "ecdsa-sha2-nistp256 AAAA... iphone-agent-sign-ca"
  }
}
```

- `device` is the name that the owner chose for this device, 1 to 64 characters. The app fills in the last
  one. A new name reaches a relay when the owner pairs it again.
- `keys` maps a key name to its `authorized_keys` line. Names are 1 to 32 characters of
  `a-z`, `0-9`, and `-`. The relay accepts any names, from 1 to 16 keys, and does not give them a
  meaning: the phone decides what each key may sign (see "Adding a method").
- A comment has at most 64 characters of `A-Z`, `a-z`, `0-9`, `.`, `_`, `@`, and `-`. The comment
  `iphone-agent-sign-<name>` is only for the key with that name, and `iphone-agent-sign-ca` is only for
  `ssh-ca`. The relay answers `400` to any other comment. People and scripts find a key by its comment.
- `apns_token` is empty from the app and the desk. The app sends its address later with
  `POST /v1/token`, after the owner turned on banners for this relay.
- `apns_env` is `production` for a build from TestFlight or the App Store, and `development` for a
  build from Xcode (Debug and Release). The desk sends `development`.
- A relay holds up to 4 devices. "Several signer devices" says when a pairing replaces a device,
  and when it gets `409`.
- The response is signed like every relay response:

  ```json
  {"relay": "<name>", "rk": "<rk>", "body_sha256": "<hex>", "protocol": 1, "push": {"mode": "direct", ...}}
  ```

  `push` is the object in "The status of a relay".
- The device compares `rk` with the key in the link.
- `body_sha256` is the SHA-256 of the body that the relay took. The device compares it with the body
  that it sent, because a proxy could put its own keys in an unsigned call. When it is missing or
  different, the device keeps no pairing. The owner then runs `sudo agent-sign unpair`, which removes
  every device, and pairs each one again. After any other pairing error, look at
  `sudo agent-sign devices`.
- A device keeps a pairing with a relay that has a higher `protocol`, and tells the owner to update
  the app.
- `agent-sign unpair` removes every device and ends an open pairing code. The agent then lists no keys.
  `agent-sign unpair <device>` removes one device, and an open code stays valid.

## Relay responses

Every JSON response for a path in the API table carries the header:

```
Agent-Sign-Signature: <b64 Ed25519 signature>
```

over the bytes `agent-sign-relay-v1\n` + request path + `\n` + response body. The path is the
URL path the phone asked for, with no query (for example `/v1/requests/AbC`). The app drops a
response whose signature does not verify with the pinned relay key.

Errors are JSON too: `{"error": "<text>"}` with a 4xx or 5xx status, and they are signed.

- The signature does not cover the HTTP status. So a success needs a 2xx status, a body with the
  form of a success, and no `error` in it.
- Clients ignore a field that they do not know, and accept state texts that they do not know.
- Any other path gets a `404` `{"error":"not found"}` with no signature. This includes a request
  ID that is not 22 base64url characters. So the relay never signs text that a caller chose.
- The app follows no redirect. An answer may have at most 4 MiB, or 32 MiB for `GET /v1/requests`.

## Phone authentication

Every call except `POST /v1/pair` carries four headers:

```
Agent-Sign-Time:    <Unix seconds>
Agent-Sign-Nonce:   <b64url 16 random bytes>
Agent-Sign-Version: <version of the app>
Agent-Sign-Auth:    <b64 DER ECDSA P-256 SHA-256 signature by the transport key>
```

The signed bytes are:

```
agent-sign-phone-v1\n<rk>\n<METHOD>\n<path>\n<time>\n<nonce>\n<version>\n<hex SHA-256 of the body>
```

- `rk` binds the call to one relay.
- The version is `<release>+<commit, 40 lowercase hex>`, or `<release>+dev` for a build with no known
  commit. It has at most 80 characters of `A-Z`, `a-z`, `0-9`, `.`, `+`, and `-`. The relay shows it
  and never decides by it.
- The body is empty for `GET` and `DELETE`, so its hash is the SHA-256 of zero bytes.

The relay accepts a time within 120 seconds of its clock. It refuses a nonce that it saw in the
last 10 minutes. It keeps the nonces in memory, and the nonces of applied `/v1/keys` and
`/v1/token` calls also in `pairing.json`, so they count after a restart too.

A call that was held back on the way must not undo a newer one. So the relay refuses a `/v1/keys` or
`/v1/token` call that is older than the last one of the same path that it applied. It also refuses a `/v1/keys`
or `DELETE /v1/device` call that is older than the pairing. The answer is a `409`: `the relay has a newer change of
this device. If the clock of this device was wrong, try again in 4 minutes`. Calls of the same second pass.

On a failure, also for a missing or bad header, the relay answers `401`
`{"error":"unauthorized","protocol":1}`. A device that meets a higher `protocol` there shows
`<relay> is newer than this app`. When a paired device signed the call but the clocks differ too
much, the answer names the cause and the relay's time:

```json
{"error": "unauthorized: the clocks of this device and the relay differ by more than 2 minutes", "time": 1797465600}
```

## API

All paths are under the relay's base URL (`https://signer.example.com`).

| Method and path | Body | Response |
|-----------------|------|----------|
| `POST /v1/pair` | pairing body above | `{"relay","rk","body_sha256","protocol","push"}` |
| `POST /v1/token` | `{"apns_token","apns_env","notify_key"?,"app"?}`, see "The push address" | `{"ok": true}` |
| `POST /v1/keys` | `{"keys": {"<name>": "<authorized_keys line>", ...}}` | `{"ok": true, "keys": ["<name>", ...]}`, sorted |
| `POST /v1/presence` | `{"active": true\|false, "keys": ["<name>", ...]}` | `{"ok": true}` |
| `DELETE /v1/device` | none | `{"ok": true}` |
| `GET /v1/status` | none | see "The status of a relay" |
| `POST /v1/update` | none | the same object, see "Updates" |
| `GET /v1/requests` | none | `{"requests": [Request, ...]}`, pending ones only, oldest first |
| `GET /v1/requests/{id}` | none | `Request`, in any state, kept 10 minutes after it ends |
| `POST /v1/requests/{id}/answer` | `{"approve": true, "signature": "<b64 signature blob>"}` or `{"approve": false}` | `Request` with its new state |

- `DELETE /v1/device` removes the device that signs the call, like `agent-sign unpair <device>`. Its
  pending requests fail with `unpaired`. An open pairing code stays valid. The iPhone calls it from
  **Remove**, and the desk from **Remove** and `forget`. When the relay does not answer, the device
  removes the relay on its own side, and shows the `agent-sign unpair` command to run there. It shows the command also
  after the answer `unauthorized`. A relay gives that answer to a device that it does not know, but also to a call that
  lost its signature on the way.
- `POST /v1/keys` must return the names that the device sent. The device treats any other list as
  an error.
- Before the relay returns an approval to the client, it verifies the signature blob over `data`
  with `public_key`. It checks a certificate too (see "Method `ssh-ca`"). A bad one gets `400`, and
  the request stays pending.
- A time in the past counts: at or after `expires`, an answer gets `409`, also when the machine
  slept until then.

### The push address

After a pairing, the app asks once if this relay may send banners. The question says who gets the push
address. A relay with the push service has a question of its own: see "On the phone's side". Until the owner says
yes, the relay gets an empty token. A relay that had the address before the
app asked this question keeps it. iOS asks for its own permission only after a yes.

The app sends `POST /v1/token` after the answer, and again when a value changed. With banners on, it also
sends it again when the relay reports `no_address`.

| Field | What |
|-------|------|
| `apns_token` | The hex token from iOS. Empty: this phone wants no banners from this relay. |
| `apns_env` | `development` or `production` |
| `notify_key` | The notification key, b64 of 32 bytes. Without it, the relay forgets the key and sends open pushes. |
| `app` | `{"channel","build","ends"}`, for display and planning only. Without it, the relay keeps the last report. |

- `channel` is `xcode`, `testflight`, or `appstore`. `build` matches `^[1-9][0-9]{0,8}(\.[0-9]{1,4})?$`.
  `ends` is the Unix time when iOS stops the app, or 0. The app leaves it out when it does not know it.
- A bad `notify_key` gets `400`. The relay leaves out a bad `app` and logs it.
- `409` answers a token with a `notify_key` when the config has no `apns` block.
- The app gives a token only to a relay with banners on, with `push.mode` `direct`, and with the app's own
  bundle ID as `topic`. An older relay with no `push` in its status gets it too. Any other relay gets an empty
  token. While iOS has given the app no token, the
  app sends nothing to a relay with banners on.
- At most 16 relays get a notification key.
- The app asks Apple for its channel only while it is on the screen and a relay is paired. So a relay
  can get the address first, and `app` in a second call.

### The status of a relay

Any paired device can ask. The answer is for display and planning only.

```json
{
  "version": "1.4.0", "commit": "<40 hex, or dev>", "os": "linux", "started": 1797465600, "protocol": 1,
  "update": {"mode": "on", "state": "idle", "target": "", "error": "", "checked": 1797465600},
  "pending": 0,
  "devices": [
    {"device": "iPhone", "version": "1.4.0+<commit>", "seen": 1797465600,
     "channel": "testflight", "build": "1234.0", "ends": 1805241600}
  ],
  "push": {"mode": "direct", "topic": "com.example.agentsign", "state": "ok", "error": ""}
}
```

- `pending` counts the open requests of all devices.
- `seen` is the last call of the device. When it is before `started`, it comes from `pairing.json`, and
  the device can have called later than that. 0 means no call yet.
- `channel`, `build`, and `ends` are there only after an `app` report.
- `update.mode` is `on`, `off`, or `local` (the desk on the same Mac installs this relay).
- `update.state` is `idle`, `checking`, `building`, `waiting`, `installing`, `failed`, or `not_release`.
  `target` is the commit that it is about. `error` is one line of at most 200 characters.
- When the relay cannot use the state of its updater, `mode` is `off` and `error` is `the relay cannot
  read the state of the updater`. That does not mean that updates are off.
- `push` is for the device that asks. Without an `apns` block it is
  `{"mode":"off","state":"off","error":""}`.

| `push.state` | When |
|--------------|------|
| `ok` | The relay has the address and the notification key |
| `no_address` | No token, no notification key, or Apple said that the token is dead |
| `failing` | The last push failed, or the APNs key for this phone's environment did not load |

### Errors

| Status | When |
|--------|------|
| `400` | A bad body, a body where none belongs, a bad key set, a bad signature, or a bad certificate |
| `401` | `bad pairing code` (wrong, used, or over 10 minutes old), or a call that "Phone authentication" refuses |
| `403` | The source address is not in `allow_from` |
| `404` | No such request for this device, or a path that does not exist |
| `405` | A method that the path does not have |
| `409` | See below |
| `408` | A body that does not arrive in time |
| `413` | A body over 64 KiB |
| `500` | The relay could not save `pairing.json`. For `DELETE /v1/device`, the device is blocked all the same. For `POST /v1/update`, see "Updates". |

The `409` cases:

| Call | Text or body | What to do |
|------|--------------|------------|
| `POST /v1/pair` | `device name <x> is taken by another device. Unpair it first, or pair under another name.` | Unpair the old device, or use another name |
| `POST /v1/pair`, `POST /v1/keys` | `key name <x> is held by another device`, `key <x> is held by another device` | Delete the key on one device, or use another label |
| `POST /v1/pair` | `the relay holds 4 devices already` | Unpair one |
| `POST /v1/keys`, `POST /v1/token`, `DELETE /v1/device` | `the relay has a newer change of this device. If the clock of this device was wrong, try again in 4 minutes` | See "Phone authentication" |
| `POST /v1/token` | `this relay sends no banners: its config has no apns block` | Set up push, or use the relay without it |
| `POST /v1/update` | `automatic updates are off on this server. Turn them on there: sudo agent-sign-update enable <commit>` | Run that on the server |
| `POST /v1/update` | `Agent Sign Desk on this Mac updates this relay` | Update it from that desk |
| `answer` | The `Request` in its current state | Nothing. The request has ended. |

A pairing code stays usable after a `409`, and nothing changes.

## The Request object

```json
{
  "id": "<b64url 16 bytes>",
  "relay": "build-vm",
  "rk": "<rk>",
  "state": "pending",
  "created": 1797465600,
  "expires": 1797465660,
  "key": "login",
  "device": "iPhone",
  "public_key": "<b64 public key blob>",
  "data": "<b64 the exact bytes the client asked the agent to sign>",
  "flags": 0,
  "caller": {
    "uid": 1001,
    "user": "ops",
    "pid": 4123,
    "exe": "/usr/bin/ssh",
    "cmdline": "ssh -o BatchMode=yes root@server true",
    "cwd": "/home/ops/project",
    "chain": ["ssh", "unlock", "bash", "agent"]
  },
  "binds": [
    {
      "host_key": "<b64 public key blob>",
      "session_id": "<b64>",
      "signature": "<b64 signature blob>",
      "forwarding": false
    }
  ],
  "payload": null,
  "result": null,
  "remote": "https://github.com/acme/widgets.git",
  "others": ["mac-desk"],
  "objects": "<b64 git objects>"
}
```

- `state`: `pending`, `approved`, `denied`, `expired`, or `failed`.
- `expires`: `created` plus `timeout_seconds`, rounded up.
- `key`: the name of the paired key that `public_key` matches.
- `device`: the paired device that holds the key.
- `caller` comes from `SO_PEERCRED` and `/proc`. The relay reads it one time, when the client connects to the
  agent socket. All requests of that connection have the same `caller`. `chain` is the
  `comm` names of the process and up to 8 parents. The card shows `user` in its first line, and the rest
  as reported details. See "The checks (the app)".
- `binds`: every `session-bind@openssh.com` the client sent on this agent connection, in order.
  Empty for a git signature.
- `payload`: for an `sshsig` request (the data starts with `SSHSIG`), the b64 payload that the
  git wrapper sent and whose SHA-512 matches the hash inside `data`. Otherwise `null`. The relay
  does this for any key name.
- `result`: `null`, or a short text when the state is `denied`, `expired`, or `failed`. Examples:
  `denied on iPhone`, `no answer in time`, `client went away`, `relay stopped`, `unpaired`,
  `pairing changed`, `key removed`, `approved on mac-desk`.
- `remote`: the URL of the repo's remote that the git wrapper sent with the payload, without a
  user, password, query, or fragment. Left out when there is none. The card shows it as
  a reported detail.
- `others`: the other devices that got the same request at the same time (see "Signing with
  whichever device answers first"). Left out when there is none. The card shows them as a reported detail.
- `objects`: the git objects that the git wrapper sent with the payload, at most 512 KiB before the b64.
  Left out when there are none. The relay does not read them, and a push never has them. They are a
  claim until the device has checked their hashes. See "The files that a commit changes".

## The checks (the app)

The app keeps two kinds of text apart. What the device checked or set itself stands on the card. What a
program on the relay can change stands apart from it, under `Reported details`: the programs that led to the
request, the command, the folder, the repo's remote, the host in the command, and the names of other
devices. This is so in the history and the help too. A reported detail can raise the risk level. It never lowers the level, and it never removes a
warning.

The first line of the card says who asks: `From <user> on <relay>`. It never scrolls away. The details have it as the row
**From**, with `Signed with the key of <relay>`. It is a checked fact, for two reasons. The device verified the signature of the relay over the
answer. And the relay reads the user from the kernel (`SO_PEERCRED`), so the program that asks cannot change
it. A relay that someone took over can still send another user. The user stands there only as a plain name:
`A-Z`, `a-z`, `0-9`, `.`, `_`, and `-`, at most 32 characters, with a `$` at the end or not. With any other
name, the line has the relay alone, and the name is a reported detail.

The row **Agent** names the coding agent that asked. The app looks for one that it knows, anywhere in `chain`,
which can have up to 32 names, and shows its usual name, for example `Claude Code`. Without a known agent, the
row is **Program**, with the first program that is not a shell, `git`, `ssh`, a helper of Agent Sign, or a part
of the system such as `sshd`, `sudo` or `tmux`. With none of these there is no row. The folder of the request
stands under the name, but not when the row **Repo** says it already. The details have the row **Steps** with
every program, the first one first. A program can choose its own name, so all of this is a reported detail.

For a login, the row **Command** has the command that runs on the server. The app reads it from the command line
of `ssh`. The relay sends that line with spaces between the arguments, so the app shows a command only when
there is one way to read the line:

- The first word is `ssh`, and the app knows every option before the command.
- No option changes what runs or opens something else. A tunnel, a shared connection (`-M`, `-S`), another config file
  (`-F`), a proxy command, a local or remote command, `-N`, `-s`, `-W`, `-O`, `-Q`, and `-G` do.
- An `-o` has the form `name=value`. The app knows the name, and the value cannot hold a space.
- The user in the command line, if there is one, is the user in the signed login.
- The name of the trusted host does not come later in the line than the host.
- The relay did not cut the line at its limit.

In all other cases the row has the whole line, as the relay sent it. When it has the command only, the details
have the whole line as **ssh line**. A login with no command has no row. The row raises no level by itself. A line break in it shows as `↵`, because the shell reads
it as the end of a command.

A warning names what else the line opens: `-L`, `-R`, `-D`, `-M`, and their `-o` names. A program can write any
command line, so a missing warning proves nothing.

A name from a commit header, a relay, or a request stands in a sentence of the app only when it is plain: letters,
digits, `.`, `_`, and `-`, at most 64 characters. For any other name the sentence has neutral words, for example
`another device`.

The same code (`AgentSignCore`) runs the checks in the service extension (banner text), the content
extension (card), the app (its request list), and the desk.

Common checks, for every request:

1. The relay response signature verifies with the pinned key of the relay that `rk` names.
2. The request ID is 16 bytes as base64url (22 characters). It goes into the certificate key ID.
3. The key name has a check, and `public_key` equals the device's own key with that name. Anything
   else: **Refused: Unknown key**.
4. `state` is `pending`. Otherwise the card shows how the request ended, and offers no Approve. "The end of
   a request" says what the device does when `expires` has passed.

- The checks give the card the whole text. The card can fold a long text, with a link that shows all of
  it. It leaves out no line and no character.
- A hidden character shows as U+FFFD. The name of another device is cut to 64 characters, with a "…".
- A fingerprint and a relay's `rk` always show in full.
- This file names the technical reason of a refusal. The card says it in short plain words, and its details
  have the technical reason.

**SSH login** (`login`, `login-<label>`, `mac-login`, and the YubiKey keys):

1. `data` parses as a user-auth request: `string session_id`, `byte 50`, `string user`,
   `string service`, `string method`, `bool true`, `string algorithm`,
   `string public key blob`. The method is `publickey`, or
   `publickey-hostbound-v00@openssh.com` (OpenSSH 8.9 and later), which adds
   `string server host key`. That host key must equal the last bind's `host_key`. Anything
   else: **Refused: Not a login request**.
2. The public key blob in `data` equals `public_key`, and the algorithm is
   `ecdsa-sha2-nistp256`.
3. The user name has at most 128 characters and no hidden ones.
4. `binds` is not empty. The last bind's `session_id` equals the `session_id` in `data`.
5. The last bind's signature verifies over its `session_id` with its `host_key`. The app
   supports `ssh-ed25519`, `ecdsa-sha2-nistp256`, `ecdsa-sha2-nistp384`,
   `ecdsa-sha2-nistp521`, `rsa-sha2-256`, and `rsa-sha2-512`. An RSA key must have 2048 to 16384
   bits. Its numbers must be in the shortest form, as OpenSSH writes them. Else one key has more than one
   fingerprint. The numbers in a signature can be longer.
6. The host is named from the app's pinned host keys (SHA-256 fingerprint to a name).
7. On the Mac, `known_hosts` does not mark the host key as revoked. See "Unknown hosts on the desk".

**Host certificates:** a server can send a certificate for its host key. The app takes the plain
key from it, verifies the bind with that key, and pins the fingerprint of that key. For a hostbound
login, the host key in `data` must equal the whole certificate. The app does not check who signed
the certificate, its names, or its dates. The details say so in a **Certificate** row.

The card says `Log in to <host>`, and `as <user>` under it. The host always comes before the user, because
the client chooses the user name. For a host with no pin, it says `Log in to an unknown host`. The
title has the name of a host only when its key is trusted. The row **Host** shows when something about it is not usual,
and always in the details. The details also show the fingerprint, the **User**, and the **Service**.

These warn:

| Warning | When |
|---------|------|
| **Unknown host key** (red, switch) | The host key is not pinned. The fingerprint shows. |
| `Not the key you trust for <name>` (red, switch) | The name in the ssh command is pinned with another key. It replaces the warning before it. Both fingerprints show. |
| **Through a forwarded agent** (red, switch) | A bind has `forwarding: true` |
| **This login does not name the host key** | The login uses plain `publickey`. For a trusted host, the text is stronger when an earlier login to this key did name it. For another host, the switch of the host key stands for both. |
| **Unusual user name** | The name has other characters than `A-Z`, `a-z`, `0-9`, `.`, `_`, and `-`, or over 32 characters. A `$` at the end is fine. The name then never stands in the title. |
| **Extra text after the user name** | The user name has a `:`. Most servers ignore the rest. |
| **Unusual SSH service** | The service is not `ssh-connection` |
| **This login opens more than a command** | The ssh command line asks for a tunnel, a proxy, or a shared connection. The text says which. |
| **Agent Sign cannot read** the file | The host key is not pinned, and a `known_hosts` file of the Mac is there and cannot be read |

A login with plain `publickey` does not name the host key in the signed data. This is normal for OpenSSH
before 8.9, GitLab.com, and Bitbucket. Only the bind then ties the login to the host, and a program on
the relay's machine can make a bind with a host key of its own. So the login can be for another server that takes the
same login key. For a trusted host, somebody must have taken over that host. For an unknown host or a different key,
nothing more is needed, and a right fingerprint does not help. So each such login has the warning, with no switch
of its own. When no login with this pin ever named the key, the details also
have a **Host check** row. For such a login the row **Host** never says that the key
matches. It says `You trust this key, but this login does not name it`.

"Trusting a host key" says how the owner names a host.

**Git signature** (`git`, `git-<label>`, `mac-git`, and the YubiKey keys):

1. `data` parses as an `sshsig` signed-data blob: the 6 bytes `SSHSIG`, `string namespace`,
   `string reserved`, `string hash_algorithm`, `string hash`. Anything else:
   **Refused: Not a signature request**.
2. `namespace` is `git`, `reserved` is empty, and `hash_algorithm` is `sha512`.
3. `payload` is present, and its SHA-512 equals `hash`. A mismatch:
   **Refused: Payload does not match**, with no Approve.
4. The payload parses as a git object: header lines, a blank line, then the message. The order of
   the headers is strict:
   - Commit: `tree`, any number of `parent`, `author`, `committer`, then extra headers.
   - Tag: `object`, `type`, `tag`, then an optional `tagger`, and nothing else.
     A name of only spaces is refused.
   - Each one is UTF-8. Another encoding: **Refused: Commit text is not UTF-8**, or **Tag text**.
5. The payload has no characters that do not show or that change the text around them: control and
   format characters, Unicode line separators, Hangul fillers, the variation selectors U+FE00
   to U+FE0D, and characters that fonts draw as nothing, such as U+FFFC. Emoji that are joined with a zero-width joiner are refused too. Tabs and newlines
   are fine. A U+FE0E or U+FE0F with no emoji before it is not refused, but it gets a warning row.

The card says `Sign this commit` or `Sign this tag`. The subject or the tag name follows in quotes, so it
cannot pass as a text of Agent Sign. The rows stand under `What you sign`.

- **Commit:** the **Message**, the **Changes**, and the **Author**. **Parent** shows for a first commit and for a
  merge. The details show the parents, the tree and the committer in full, and the **Signed hash**: the SHA-512
  that the key signs.
- **Changes** has the number of files and the first 5 paths, each with what happened to it, for example `Added`
  or `Now executable`. Without a checked list it says `Not shown`, or `Not shown: too many changes`. **Show all**
  opens the rest. A path up to 200 characters is always whole. A longer one
  loses its middle, but never its first folder or its name, and the details
  show it in full.
- **Tag:** the **Message**, the full object ID in **Points to**, and **Tagger**.
- The message folds after 6 lines. With details on, or after **Show all**, all of it shows.
- A subject over 120 characters shows its first 120 characters and a warning. Approve stays off until the
  owner opened the whole subject.
- A name of an author, a tagger or another committer over 200 characters does the same.
- More than 4 accents on one letter, or more than 2 on one side of it, would print over other lines. The rest
  shows as U+FFFD, and a warning counts them with the hidden characters.
- **Red, with a switch:** a commit whose subject starts with `Agent Sign release: `. The updaters can
  install it, with every change since the last release. The text of the warning says so.
- **Red, with a switch:** `Through a forwarded agent`, when a bind has `forwarding: true`, as for a login. The card of
  SSH access has it too. An ssh client before OpenSSH 8.9 sends no bind, so then nothing shows.
- **Warnings:** each extra header, a committer that differs from the author, and a tag on something that is
  not a commit. Also a blank first line, stray emoji marks, a remote that cannot be shown, and a file list that
  does not match the commit.
- After the relay confirms an approval of this device, the card shows the first 10 characters of the ID of the
  signed commit or tag. The history has the whole ID.

The card does not show the dates or the contents of the files.

The **Repo** row is a reported detail. It shows `remote` as host and path, for example
`github.com/acme/widgets`. Without a usable `remote`, it shows the caller's `cwd`. With a remote, the `cwd`
is in a **Folder** row that only the details show.

### The files that a commit changes

A commit holds the hash of its tree and of its parents, so the hash that the owner signs also covers the
names of the files, their modes, and the hashes of their contents. With the git objects on the way from the
commit to each changed file, the device finds the changed files itself.

`objects` holds these objects one after the other, each in git's own form: the type (`commit` or `tree`), a
space, the length in decimal digits, a zero byte, and the content. The hash of these bytes is the ID of the
object. It holds:

- the commit object of the first parent, if the commit has a parent
- of the tree of that parent and of the tree of the commit: each tree object on the way to a change. Two
  folders with the same ID are equal, so nothing under them is sent. For an added or a deleted folder, every
  tree object under it is sent.

Each object is there once. In place of the objects, the 8 bytes `too many` say that the commit is over a
limit. That text is a claim, and it can only take the list away.

The device (`CommitProof`) does these steps:

1. It reads `tree` and `parent` from the payload. The payload has passed the checks above, so its SHA-512 is
   the one in `data`.
2. It computes the hash of each object: SHA-1 when the IDs in the payload have 40 characters, SHA-256 when
   they have 64. It finds an object only by this hash.
3. It takes the first parent, reads its `tree`, and compares the two trees from the top down. A commit with
   no parent compares with an empty tree.
4. It reads each tree strictly: known modes only, the order of git, no name twice, and nothing left over. A
   name is not empty, `.`, or `..`, and has no `/`.

| Result | When |
|--------|------|
| A list | Every object on the way was there. Each file has its path, and its kind (file, executable, link, submodule) before and after. |
| No list | The wrapper sent no objects, the payload is a tag, or the commit is over a limit. The limits are 512 KiB of objects, 2000 changed entries (a changed folder counts too), 100,000 entries read, and a path of 4096 bytes. |
| The list does not match | An object is missing, broken, there twice, or not needed. |

- The device never shows a part of a list.
- The result does not refuse the request. The signature covers the payload, and the check of the payload does
  not need the objects.
- A renamed file is one deleted and one added file. The list is the one of
  `git diff --name-status --no-renames <first parent> <commit>`.
- A path is a text that the agent chose. Its bytes can be anything but a zero byte. The app cleans it before
  it shows it.
- For a merge, the list compares with the first parent only. It does not say what the other parents bring.
- The list says which files changed, not what changed in them. The contents are not sent.

**What SHA-1 means here.** Most repos use SHA-1. No one is known to have found a second object for the ID of an
object that someone else made. But since 2017 it is possible, at a high cost, to make two objects with one
ID. An agent that pays for this can show the device one tree and give git another tree with the same ID. Git
finds the known forms of this attack. The device does not look for them. So in a SHA-1 repo the list is as
strong as the commit ID itself, and not stronger. The signature is over the SHA-512 of the payload, but the
payload names the tree by its SHA-1. A SHA-256 repo does not have this gap.

**The ID of the signed commit** (`GitObjectID`). git puts the signature into the object, so the ID exists only
after the signature. The device computes it from the payload, its public key, and its signature. It armors
the signature as `ssh-keygen` does, with 70 characters on a line. For a commit it adds the header `gpgsig`, or
`gpgsig-sha256` in a SHA-256 repo, after the last header. For a tag it adds the armor at the end. In a repo
with `extensions.compatObjectFormat`, git adds a second signature, so the ID is another one.

### Signing

The app signs `data` with `ecdsaSignatureMessageX962SHA256` (the Secure Enclave
hashes it with SHA-256), converts the DER signature to `mpint r`, `mpint s`, and posts the
signature blob.

## The card

The iPhone card, the desk card, the banners, and the lists take the risk level and the texts from the
same code in `AgentSignCore`. No view decides them.

### Risk levels and switches

| Level | When | Approve |
|-------|------|---------|
| Refused | A check failed | Not there |
| High | An unknown host key, a different key, a forwarded agent, a release commit, or 8 hours of SSH access | Off until each switch is on |
| Notice with a switch | 4 hours of SSH access | Off until the switch is on |
| Notice | Any other warning | On |
| Routine | The rest | On |

- Each danger has its own switch, beside its own text. A card with three dangers has three switches.
- All switches are off on each new card. Nothing remembers a switch or a time.
- A warning shows in full, with details on and off, and at every text size. When a card is too tall for
  the screen, one fixed line names the warning. Approve then stays off until the end of the last warning
  was on the screen.
- The device warns when the owner denied a request like this one in the last 10 minutes. It counts the
  requests of each relay from the fourth in 5 minutes. It keeps both only on the device.

### When the buttons work

- Approve works 1 second after the buttons are on the screen and the content is final. The second starts
  again when the content changes, the owner picks another time, another request takes the place, or the
  app or the card comes back to the front. A switch does not start it again.
- On the iPhone, Deny works at once. When the buttons come where no button was, for example after a canceled Face
  ID, they take no tap for 0.5 seconds, because a finger can be on its way to a row. The desk has more rules, see "The desk card".
- One card is open at a time. A new request never replaces it. On the iPhone, the oldest one comes next.
- While a card is open, a later answer of the relay may change only `state` and `result`. When any other
  field of the Request changes, the card refuses: **Refused: The relay changed this request**.
- The owner can deny a refused request on the iPhone too. The client then does not wait for the timeout.

### The end of a request

Only the signed answer of the relay says how a request ended. The clock of the device never does.

- **Time left.** The iPhone counts to `expires`. It corrects its clock with the `Date` header that came
  with the last signed answer, and never shows more than `expires` minus `created`. The relay does not
  sign that header, and the time decides if **Approve** works. So the correction counts for at most 120 seconds,
  the same limit that the relay has for a call. When the relay still says "pending" after the end, the buttons
  can come back, but never later than 120 seconds after `expires` by the clock of the iPhone. "The desk signer"
  says how the Mac counts.
- **Face ID and the signature.** The iPhone first asks for the face, and then signs with the same `LAContext`. So it
  can close the window of Face ID. iOS does not close a window that the key itself opened. While Face ID is open, the
  iPhone still asks the relay each 3 seconds. When another device answers, Face ID closes.
- **The time is over.** The buttons go, and the device closes an open Face ID or Touch ID prompt. The card
  says `The time is over`, not "expired", and asks the relay for 35 seconds. When the relay says that the
  request is still open, the buttons come back after a new wait of 1 second. With no answer, the card says
  that the relay did not say how the request ended.
- **Approved.** The card says it only after the relay answers with the state `approved`.
- **Denied and Expired.** They mean that nothing was signed. The card says them only when the relay says `denied` or
  `expired`, and this device sent no signature for this request, also not in an earlier try.
- **A denial that did not arrive.** The card says so, and offers Deny again.
- **Signed, but not confirmed.** The device sent the signature, and the relay did not confirm it. With no reply,
  the card asks the relay again. When the relay refuses the signature, the card says so, and the owner can try
  again or deny.
- **A signature that left stays in memory** for the whole life of the request, also after a refusal, a Deny, or a new
  card on the iPhone. The relay has the signature then, and it can lie. So every end is "Signed, but not confirmed",
  except an approval here or on another device. The history says the same.
- **A signature that left has a history line.** The line never counts on the line of another request. With SSH access,
  it shows the longest time that left. The iPhone keeps the signature for the exact content of the request, so a relay
  cannot use the ID again to hide it. Two signatures for the same content can have one line. When the card stops before
  it writes the line, the next card for the request writes it. With no next card, there is no line, but the list of
  open access has the certificate. The Mac keeps the signature only while the desk runs.
- **A certificate that left** stands in the list of open access from that moment until its end time, whatever the
  relay answers. When two certificates left for one request, the later end counts.
- **Another device answered.** The card names that device.
- Each approval has its own prompt. A signature that arrives after the end of the request, or after a
  cancel, is thrown away and never sent.

### Trusting a host key

- For an unknown host, the card has the link **Trust this key…**. It opens the app on the iPhone, and a
  sheet on the Mac. There is no trust in the notification.
- The owner types the name of the host. The name from the ssh command is a reported detail. It stands
  under the field and never fills it in. The Mac fills in a name only from its own `known_hosts`.
- Compare the fingerprint with the server before you trust the key. The sheet has a field that compares it.
- The app warns when the name looks like another trusted name, and when it adds a second key to a name.
  One server can have several host keys.
- For a different key, the card has no link. The owner adds the key on the page of the host.
- Trust never approves. The checks run again, and the wait of 1 second starts again.
- Approve also works for an unknown host, with the switch on.
- Each pin keeps its name, its date, the relay that asked, and whether a login ever named the host key. A
  pin from an older version has only the name, and still loads.

### The history

- Each device keeps the last 500 lines. A line says what was asked, by whom, and how it ended.
- A relay can make requests that end with no answer of the owner. Such ends count on one line, when the relay and the
  end are the same and less than a minute lies between them and the first one.
- `Approved` with no other device means that this device sent the signature, and the relay took it. When the relay
  says that this device approved, but it sent no signature, the line says `The relay says approved, not signed here`.
- When the history is full, the oldest lines go first. Lines with a signature of the device go last.

### The demo

The app has a demo for a person with no relay. It shows sample requests with the real checks. It uses no
key of the device, and it signs, sends, and stores nothing.

- Each demo screen and each demo card has the band `DEMO`. The button is **Try Approve**. No demo ends as
  approved.
- The code that runs the card decides that it is a demo. No text of a request can start or end one.
- The sample banner is a local notification with the category `DEMO_REQUEST`. A push cannot open the demo.
- A real request ends the demo.

### The age question

Some places want each app of a store to ask for the age range of a person. California starts on 2027-01-01.

- Only the build for the App Store asks (`AgentSignAsksAge`). Builds from Xcode do not have the right.
- iOS 26.4 says if a law wants the question from this person. iOS 26.2 and 26.3 say if such a law can apply. With no
  law, the app does not ask. On an older iOS, no question is possible.
- The app asks one time for each build. After an error, it asks again at its next start.
- The app is the same for every age. So it drops the answer at once. It keeps only the number of the build that
  asked, and it sends nothing.
- The question opens only on the home screen or the setup, never over a request, a sheet, or the demo. A card that comes while iOS asks opens after it.

### A significant change

Version 1.1 adds the push service. iOS can say that a person needs a notice or the consent of a parent before such a
change. iOS 26.4 is the first one that says it.

- Only the build for the App Store with a push service has this step. On an older iOS, nothing changes.
- The step holds back only the tickets for the push service. Approvals, the history, and banners from a relay with its own
  Apple key never wait for it.
- The app reads the needs at each start. Until iOS answers, the app makes, renews, and sends no ticket. The relays keep
  the ticket that they have, so banners that are on stay on.
- **iOS wants nothing.** The app shows nothing.
- **iOS wants a notice for an adult.** The notice of Apple opens one time, over the home screen.
- **iOS wants the consent of a parent.** The app forgets each yes to the push service, and takes the tickets off the
  relays. The question about the service says that a parent or guardian must agree first. The owner sends the question
  with the window of Apple. When iOS says that no parent can be asked, the age range must say that this is an adult.
- **The answer of a parent.** The newest one wins, and only for the same text. The app listens from each start, because iOS
  can start it in the background for the answer. Before the needs, only the newest answer counts, and a yes
  opens nothing by itself. When an adult can be here, the age range comes before a yes counts. The answers change nothing
  for a person who is an adult, or who needs no parent. After a yes, the app asks the owner about
  the service again. After a no, the tickets go, and the owner can ask again.
- **iOS wants both.** Only the age range says which one. The app asks for it when the owner wants banners, when a relay
  has a yes to the service, or one time after a new yes of a parent. It drops the range at once. With no clear answer, the person counts as a minor. When this iPhone
  did the check for an adult before, the gate waits in place of that, and the relays keep their tickets. An adult always
  gets the notice, also when a parent agreed on this iPhone before.
- **An error, or no answer in 10 seconds.** The app reads the needs again after about one minute. A notice that failed
  comes again at the next start, or when the owner wants banners.
- A window of iOS keeps the screen until its call returns. A request that the owner opens gets the screen before that, when
  the app sees no window. After that, no other window of iOS opens for this step. After 60 seconds with no window
  that the app sees, the app takes the screen back.
- The app keeps only which of three steps this iPhone did for the change: the notice, the yes of a parent, or the check
  for an adult. No step stands for another one, because another person can use the iPhone later. The app does not log or
  send this. The next version does not ask again for the same change.

## The agent protocol (the relay)

The relay serves the ssh-agent protocol on `/run/agent-sign/agent.sock`, mode `0660`, group
`agent-sign`. On macOS it is `~/.local/state/agent-sign/run/agent.sock`, mode `0600`. The relay keeps
state per connection.

| Message | Answer |
|---------|--------|
| `REQUEST_IDENTITIES` | Every paired key, with the comment from its line. "Requests" in "Several signer devices" has the order. A stored comment that breaks the rule in "Relay identity and pairing" shows as `key-<name>`. None if not paired. |
| `SIGN_REQUEST` for a paired key | Waits for the device (`timeout_seconds`), then the signature or `FAILURE` |
| `SIGN_REQUEST` for another key | `FAILURE` |
| extension `session-bind@openssh.com` | The relay verifies the bind signature, stores the bind on the connection, `SUCCESS`. A bad bind: `FAILURE`. |
| extension `payload@agent-sign.evanmroche.com` | Contents: `string payload`, at most 1 MiB, then an optional `string remote`, then an optional `string objects`. Stored for the caller's uid by its SHA-512, for 120 seconds. `SUCCESS`. |
| extension `cert@agent-sign.evanmroche.com` | One certificate from one key. See "Method `ssh-ca`". |
| extensions `sign-any@` and `cert-any@agent-sign.evanmroche.com` | See "Signing with whichever device answers first" |
| anything else (add, remove, lock, other extensions) | `FAILURE` |

- After any refused `session-bind`, the connection gets no signature and no certificate, and later
  binds on it get `FAILURE`. The phone would otherwise see an incomplete list of binds.
- The relay drops a remote that is over 512 bytes, that has control or format characters, or that
  has the form `<helper>::<address>`. It keeps the payload. An empty remote means that there is none.
- The relay drops `objects` over 512 KiB and keeps the payload. It never reads into them. They belong to one
  payload hash of one uid, like the remote.
- A client that closes its connection, or its write side, ends its request: state `failed`, result
  `client went away`. The request still counts against the rate limit.
- A request ends by the wall clock at `expires`, also after the machine slept. Payloads and
  presence reports age in the same way.
- When the relay stops, pending requests fail with `relay stopped`, the clients get their answers,
  and the devices get their clear pushes. A stop takes about 4 seconds at most.
- The relay never signs anything for a client. It only passes the device's signature on.
- The journal gets one line per request: id, key, device, caller user, uid, pid, `exe`, the result,
  and the time to answer. Never `data` or `payload`. A failed result has its reason, for example
  `result=failed(client went away)`.

The caller's `exe` and `cwd` need ptrace access to the caller's process. The systemd unit gives the
relay no capabilities, so these fields are empty for a caller that runs as another user. `cmdline`
and `chain` still have values.

### Limits

| What | Limit |
|------|-------|
| Requests in total | `rate.max` in `rate.window_seconds` (20 in 10 minutes by default, 120 in the macOS config) |
| Requests per uid | Half of `rate.max`, at least 1. Refused requests do not count. |
| Pending requests | 1 per agent connection, `max_pending` per uid (3 by default, 11 at most), 14 in total |
| Agent connections | `max_pending` + 5 per uid, at least 8. 32 in total. |
| An idle agent connection | Closed after 10 minutes. The wait for a device does not count. |
| A client that does not read its reply | Closed after 10 seconds |
| Binds per connection | 16, and 64 KiB for all of them. One host key or one signature: 16 KiB. The session ID: 128 bytes. |
| Data to sign | 64 KiB |
| Key to certify | 16 KiB |
| Payloads | 16 per uid. The oldest goes first. |
| Git objects | 512 KiB with one payload. Only the newest 4 payloads of a uid keep theirs. |
| Candidate names in one list | 8 |
| HTTP connections | 256 per source address, 4096 in total. When they are full, the oldest one with no good call goes. 32 for sources that `allow_from` refuses, and then a new one is closed |
| An HTTP connection with no good call yet | 5 seconds for the header, and 5 for the body (`408`). It closes after the answer |
| Pushes through the push service | One uid causes at most 10 in 10 minutes and 150 a day, for each device. Its other requests get no push |
| Journal lines for refusals and connections | 10 per uid in 10 seconds, then one line with the number left out |
| Journal lines for refused HTTP calls | One a minute for each reason |

In a flood from one source address, a slow call from the same address can lose its place before the relay has read it. At
6000 new connections a second, that can happen after about 40 ms, and sooner when the flood is faster or when other
connections keep their places. The relay does nothing with a lost call, so the device can send it again. Behind a reverse
proxy, all callers have the address of the proxy, so a flood through the proxy can hit the calls of each device. A flood
from many addresses that `allow_from` accepts can fill the 4096 places in total. Then a slow call from any of these
addresses can lose its place.

All users together have at most 14 pending requests, also with the default setting. A device takes at most 32 MiB for
`GET /v1/requests`, and 14 of the largest requests fit in that. `max_pending` is at most 11, so 3 always stay for the
other users. The desk works on at most 16 requests of one relay at once.

The first refusal by the total limit in a window sends one ntfy message. So does the first refusal
of each uid by its own limit.

## The git wrapper

`/usr/local/bin/agent-sign-git` is `gpg.ssh.program`. For `-Y sign`, it does these steps:

1. It reads the one file to sign and sends it to `$SSH_AUTH_SOCK` with the
   `payload@agent-sign.evanmroche.com` extension. If that fails, it exits 1 and signs nothing.
2. With `$AGENT_SIGN_PREFER` or git's `agent-sign.prefer` set, it sends `sign-any`. It checks the
   signature against the returned key, and writes the armored `FILE.sig` as `ssh-keygen` does.
3. With no preference, it runs `/usr/bin/ssh-keygen` with the same arguments. It does so too when the
   relay answers `FAILURE` to `sign-any`, because then no device was asked.

When a device was asked and nobody approved (`EXTENSION_FAILURE`), it exits 1. So the owner is not
asked a second time.

`-Y sign` takes `-n <namespace>`, one file, and the options `-f`, `-O`, `-U`, `-q`, and `-v`. The
file must not be the key file. With stdin, several files, no `-n`, or another option, the wrapper
exits 1 and sends nothing. Every other mode of `ssh-keygen` goes straight to `ssh-keygen`.

With the payload, the wrapper sends the repo's remote: `origin`, or the only remote. It reads the
URL with `git config`, which runs no hooks. It removes the user, password, query, and fragment
first, so an HTTPS token never leaves the VM. It sends no remote for a remote-helper URL
(`<helper>::<address>`) or for a URL with no host, except `file://`. It cannot find the credentials
in them.

For a commit, the wrapper also sends the git objects of "The files that a commit changes". It reads them with
one `git cat-file --batch` in the environment that git gave it, so worktrees and alternates work:

- It never fetches. It sets `GIT_NO_LAZY_FETCH=1`, and `GIT_ALLOW_PROTOCOL=none` for a git before 2.45 that does
  not know the first one. In a partial clone without the trees, it sends no objects.
- It sets `GIT_NO_REPLACE_OBJECTS=1`, because a replaced object does not have the hash of its ID.
- It has 2 seconds for all of it. After any error it sends the payload with no objects, so they never stop a
  signature.

A relay that refuses the remote or the objects gets the payload alone.

## Push

The relay sends to `api.push.apple.com` (production) or `api.sandbox.push.apple.com`
(development), as `apns_env` says, over HTTP/2 with a token from the `.p8` key (ES256 JWT). It
renews the token every 50 minutes of wall-clock time, so time asleep counts. One key serves both
environments, unless the config has `apns.sandbox` for `development`.

```
apns-topic: <bundle id>
apns-push-type: alert
apns-priority: 10
apns-expiration: <request expires>
apns-collapse-id: <the first 32 characters of b64url(SHA-256(blob))>
```

```json
{
  "aps": {
    "alert": {"title": "Agent Sign", "body": "A request is waiting. Open Agent Sign."},
    "sound": "default",
    "mutable-content": 1,
    "interruption-level": "time-sensitive",
    "category": "SIGN_REQUEST",
    "thread-id": "agent-sign"
  },
  "b": "<b64 blob>"
}
```

Without an APNs key, the relay still works: the request waits in the app's list.

### The blob

Apple sees only the fixed text and the blob. The blob is AES-256-GCM with the notification key:
`nonce (12) || ciphertext || tag (16)`, with the additional data `agent-sign-push-blob-v1`. The text
is JSON that spaces fill to 128 bytes, so each blob has 156 bytes:

```json
{"v": 1, "op": "new", "rid": "<request id>", "rk": "<rk>", "exp": 1797465660}
```

`op` is `new`, or `end` for a clear push. `exp` is when the request expires. The Go and Swift tests
share the vectors in `relay/internal/pushwire/testdata/blob.json`.

**The open form** is for a phone that has given the relay no notification key. This is so before the
owner opens a new install of the app. The alert says `New request from <relay>`. The push has `rid`, `rk`,
and `exp` in place of `b`, and the collapse ID is the request ID. Apple then sees these values.

### On the phone

- One function (`PushWire.open`) reads each push. When `b` is there, only `b` counts. A blob counts
  only when its `rk` belongs to the key that opened it.
- The service extension writes `rid`, `rk`, and `exp` into the banner in place of `b`. So the card, a
  tap, and the cleanup need no key.
- Nothing in a push is proof. The card comes only from the signed answer of the pinned relay.

| Push | Banner |
|------|--------|
| No key opens it | `Not from a paired relay`, with no sound and no card |
| An open push from a relay that is not paired | `Not from a paired relay`, with no sound. The card can sign nothing. |
| `exp` in a sealed push is more than 120 seconds in the past | `This request has ended.` Before that, the phone asks the relay, because the two clocks can differ |
| No request in it | `The push names no request. Open Agent Sign to see what waits.`, with no sound |
| The keychain or the relay list cannot be read | The fixed text. This is so after a restart, until the first unlock. |

A new pairing makes a new notification key. The phone keeps the key before it until 24 hours after
the relay took the new one, for pushes that are on their way.

### Tries and errors

- Each push gets up to 3 tries of 5 seconds each. The relay tries again after a network error or a
  5xx answer. It tries once more after a `429`, and obeys `Retry-After` when it fits. All tries make
  one banner.
- When APNs refuses the JWT as expired or invalid, the relay makes a new one and tries again.
- A `410`, or a `400` with `BadDeviceToken` or `DeviceTokenNotForTopic`, means that the device
  token is dead. The relay drops it and reports `no_address`. The app then sends its address again, at
  most once in 10 minutes.
- An ntfy message goes out when push to a device fails 3 times in a row, or when Apple refuses its
  token. `agent-sign health` and `agent-sign devices` show the last error.

### Clearing banners

- When a request ends for any reason, each device that got an alert for it gets a background push:
  `apns-push-type: background`, priority 5, kept for 10 minutes. Its body is
  `{"aps":{"content-available":1},"b":"<blob with op end>"}`. The open form has
  `"clear":"<rid>","rk":"<rk>"` in place of `b`, and the collapse ID `<rid>-clear`.
- The alert push stops when the request ends. The clear push goes out after the alert push is over. A
  device that got no alert gets no clear push.
- The app removes the delivered banner of that request. iOS may delay or drop background pushes. So
  the app (when it comes to the front) and the service extension (on each new push) also remove
  every banner whose `exp` passed more than 120 seconds ago.

### The push service

Only the publisher of the app has the APNs key, so a relay of another person cannot push by itself. The
push service (`agent-sign-gateway`) passes on its banners. It is optional: a relay with an `apns` block
sends direct, and a build of the app with no push service never offers it.

```
pairing:  relay -> phone:    the host of the service, and a push key for this phone
          phone -> relay:    after a yes: a ticket and a notification key
request:  relay -> service:  ticket, blob, and expiry, signed with the push key
          service -> Apple:  the push address from the ticket, the fixed text, and the blob
```

**Ticket.** `key ID (1 byte) || HPKE enc (32) || ciphertext`, always 561 bytes. HPKE base mode with
DHKEM(X25519, HKDF-SHA256), HKDF-SHA256, and ChaCha20-Poly1305, no additional data. The info is
`agent-sign-push-ticket-v1\n<host>`. Spaces fill the text to 512 bytes:

```json
{"v":1,"tok":"<push address, 64 to 200 lower-case hex>","pk":"<push key, b64>","id":"<b64url of 16 bytes>",
 "exp":1805241600,"rev":"<b64 of SHA-256 of a 32-byte secret>"}
```

- The phone makes a ticket for 90 days. It makes a new one after 30 days, and when the push address, the
  push key, or the key of the service changes. The service refuses an `exp` more than 91 days ahead.
- `id` and the secret stay the same in each new ticket for one relay, so one revoke ends all of them.
  After a revoke, the phone makes new ones.
- The relay cannot read a ticket. It checks only the length.
- The push key is an Ed25519 key, one for each paired phone. `pairing.json` holds its seed.

**Push.** `POST https://<host>/v1/push`, at most 2048 bytes:
`{"ticket":"<b64>","blob":"<b64 of 156 bytes>","expires":<Unix>}`. The headers are `Agent-Sign-Time`,
`Agent-Sign-Nonce` (b64url of 16 bytes), and `Agent-Sign-Auth`: the b64 signature by the push key over

```
agent-sign-push-v1\n<host>\nPOST\n/v1/push\n<time>\n<nonce>\n<hex SHA-256 of the body>
```

**Revoke.** `POST /v1/revoke`, from the phone: `{"ticket":"<b64>","secret":"<b64 of 32 bytes>"}`. The
service then refuses every ticket with this `id`. `GET /healthz` answers `ok`.

The first version of the service has no revoke: it answers `404`, and never `revoked`. So a relay with a ticket
can send banners with the fixed text until the ticket ends, at most 91 days.

An answer is `{"ok":true}` or `{"ok":false,"error":"<error>"}`:

| Status | `error` | The relay |
|--------|---------|-----------|
| 200 | | The push went to Apple |
| 400 | `bad_request` | `failing` |
| 401 | `bad_auth`, or `clock` with `time` | `failing`. Health names the clock |
| 403 | `revoked` | Drops the ticket: `no_address` |
| 410 | `token_dead`, `ticket_ended`, or `unknown_key`: no key of the service opens the ticket | Drops the ticket: `no_address`. The app sends a new one |
| 429 | `slow_down`, with `Retry-After` | `failing`. No other try for this request |
| 502, 503 | `apple`, `off` | Up to 3 tries while the request lives |

The checks go in this order: limits of the address, open calls, size, JSON, ticket, end, revoked, signature, time
(120 seconds), `expires`, nonce, limits of the ticket and the phone, then Apple. The service sets each visible word,
the topic, the priority, and the collapse ID, and cuts `expires` to 75 seconds from now. It sends only
alerts, and only to production. So the relay sends it no `end` blob, and an answered banner stays until
the app or the extension runs again.

| Limit | Value |
|-------|-------|
| Pushes for each ticket `id` | 20 in 10 minutes, 200 a day |
| Pushes for each phone | 40 in 10 minutes, 400 a day |
| The reserve of a ticket | 5 in 10 minutes and 50 a day above the limits of the phone. Only for a ticket with a good push in the last 24 hours, and at most 8 for each phone |
| Calls from each IPv4 address or IPv6 /64 | 600 an hour, 60 failures an hour, 5 open at one time |
| Calls from each IPv6 /48 | 10 times as much. At most 250 of its /64s have limits of their own, and the others share those of the /48 |
| Calls with a wrong clock | 20 an hour for each address are no failure. Each other one is |
| Pushes that get `apple`, for each address | 60 in 10 minutes |
| Open calls, all callers | 200 |
| Time to read a body | 2 seconds |
| Revokes, in a later version | 10 an hour for each address, 5 a day for each phone |
| Dead push addresses, all callers | 2000 an hour. After that, a caller that sent one waits (a /48: 10) |
| The same, second step | 5000 an hour. After that, each caller with no good push in 24 hours waits too |
| All pushes | A daily cap from the config |

The service keeps no push address. In memory it holds nonces for 5 minutes, and counters under a keyed
hash for about 24 hours. The hash key is new at each start. It writes no file: its config and its keys come
from the environment. Its log has alarms and totals for each day. It never has an address, a token, a
ticket, a blob, or a line for one push. `relay/deploy/gateway/README.md` says how to run it.

- The service gives Apple 4 seconds. The relay should wait at least 5 seconds for an answer.
- A call with an `Origin` header comes from a web page. It gets `bad_request`, and counts for no limit.
- A copy of a call gets `bad_auth`. A caller over a limit, or over the daily cap, gets `slow_down`. With too many
  open calls it gets `off`, so the relay tries again.
- Each open call reserves one failure and one dead push address. The service gives them back when the call is
  not at fault.
- A dead push address does not use up the daily cap, and no limit of the ticket and the phone. The same holds for each
  push that gets `apple`.
- The service makes one try at Apple, because the relay tries again. Only a refused Apple token gets a second one.
- `DeviceTokenNotForTopic` from Apple gives `apple`, and counts as a failure and as a dead push address. It is
  not `token_dead`: with a wrong topic in the config, every relay would drop its ticket.
- The service has one process, because its limits live in memory.

**The relay's side.** `"push_gateway": "https://push.example.com"` in the config turns it on. It has no
path, query, user, or port, and it cannot be there together with `apns`. The relay follows no redirect.
In the status, `push` is then

```json
{"mode": "gateway", "host": "push.example.com", "push_key": "<b64>", "state": "no_address", "ends": 0, "error": ""}
```

`ends` is when the ticket ends. The phone answers with `POST /v1/token`:

| Choice | Body |
|--------|------|
| Banners through the service | `{"apns_token":"","apns_env":"production","ticket":"<b64>","ticket_ends":1805241600,"notify_key":"<b64>"}` |
| None | `{"apns_token":"","apns_env":"production"}` |

- A relay with a push service answers `409` to a token, and a relay with none answers `409` to a ticket.
- The relay drops a ticket whose `ticket_ends` is over. Health warns from 14 days before that.
- The app offers the service only when the build has one, its host is the same as `host`, and the build
  uses the production push environment. Any other relay cannot send banners to it.
- `ticket_ends` is a claim of the phone, for display. Only the ticket counts at the service.

**On the phone's side.** The build settings `AGENT_SIGN_PUSH_GATEWAY` (the host) and `AGENT_SIGN_PUSH_GATEWAY_KEY`
(`<key ID>:<b64 X25519 key>`) turn it on. Without them, the app never offers the service.

- The choice for the service and the choice for direct banners are apart. A yes to one is no yes to the other. So a
  relay cannot get a yes to the service and then ask for the push address. A no turns both off.
- The question about the service says what the service sees. **Not now** is the main button. A closed question counts
  as **Not now**.
- The app asks about the service once, also for a relay that was paired before it had the service. This question comes
  while the app is open, no request waits, and nothing is open over the home screen: no sheet, no notice, and no page.
- In a build with the service, a `direct` relay and a relay with no `push` in its status get a warning first. The owner
  must turn on a switch before **Turn on banners** works. The bundle ID is public, so any relay can say `direct`. A relay
  that has a yes from before keeps it, also when it tries the push service in between. An address that version 1.0 sent
  counts as such a yes.
- The app never sends the push address to a relay in the mode `gateway`.
- A new ticket goes out after 30 days, and when the push address, the push key, or the key of the service changes. It
  also goes out when the relay reports `no_address`, at most once in 10 minutes. **Send now** does not wait.
- The app must run for that. A person who answers only on the notification card gets no new ticket. So in the last 14
  days of a ticket, the service extension adds `Open Agent Sign once to keep banners on.` to each banner for which it
  asks that relay. A request that ended before that gets no such text. Banners that the owner turned off get none too.
  The extension makes no ticket itself.
- The keychain holds the `id` and the secret of the tickets for each relay. Removing the relay deletes them.
- Turning banners off sends the empty choice, and the relay then deletes the ticket. The service does not hear of it.

## The relay's files

`relay/README.md` lists the paths and modes on Linux and macOS, and every field of `config.json`.

`pairing.json` holds `{"devices": [...]}`, one entry per device:

| Field | What |
|-------|------|
| `device`, `apns_token`, `apns_env`, `transport_key`, `keys` | As in the pairing body |
| `paired` | When the device paired, Unix time |
| `relay` | The relay's name at that time |
| `version`, `seen` | The last version that the device sent, and when it first sent that one. The time of the last call is only in memory. |
| `calls` | The nonces, times, and paths of the last applied `/v1/keys` and `/v1/token` calls, 64 at most. A file from an older relay has no `path` |
| `push_off` | Why and when the relay dropped the push token or the ticket |
| `notify_key` | The notification key, a secret |
| `ticket`, `ticket_ends` | The ticket for the push service, a secret, and when it ends, Unix time |
| `push_seed` | The seed of the push key for this device, 32 bytes, b64, a secret |
| `no_banners` | The device sent an empty token and no ticket |
| `app` | The last `app` report |

The fields from `relay` on are optional. A file without them loads, and so does the format with one
device in place of the list. A relay ignores the fields that it does not know, and drops them when it
writes the file.

The relay writes the file in one rename. When it cannot save the removal of a device, it blocks the
device at once and tries to save again each minute.

`state.lock` in the state folder and `run.lock` in the runtime folder keep a second
`agent-sign serve` away. Do not delete them while the relay runs.

### The control socket

`agent-sign pair`, `unpair`, `devices`, `status`, and `health` talk to the running daemon on
`control.sock`, as root or as the relay's own user. The client sends one line, and the daemon
answers with one JSON line:

| Line | Answer |
|------|--------|
| `pair` | `{"ok":true,"link":"agentsign://pair?...","rk":"<rk>"}` |
| `unpair`, `unpair <device>` | `{"ok":true}` |
| `devices` | `{"ok":true,"devices":[{"device","transport_fp","keys","push","paired","version","seen","seen_saved","push_ok","push_at","push_error"}]}` |
| `status` | `{"ok":true,"pending":0,"version":"<release>+<commit>","update":{...}}`, with `update` as in "The status of a relay" |
| `health` | `{"ok":true,"problems":["<text>", ...]}` |
| any error | `{"ok":false,"error":"<text>"}` |

The three `push_` fields are there only after a push. `seen_saved` is there, and true, when `seen` comes
from `pairing.json`. The updaters and install scripts read the first line of `agent-sign status`, so it
must stay `pending N`.

## Updates

A release is a signed commit. [operations.md](operations.md#what-gets-installed) has the rules.
Every part checks a release again before it builds or installs it. The desk sends no code, URL,
branch, or commit to a relay.

### The updater of a Linux relay

- `POST /v1/update` asks for a check now. The relay has no right to install anything. It writes
  `/run/agent-sign/update-request`, and a systemd path unit starts the updater.
- The relay starts the updater at most once in 10 minutes. A call within that time gets `200` with the
  present state, and starts nothing. `agent-sign-update-request.service` holds the same limit as root.
- A request that comes during a check starts one more check after it.
- A device cannot turn updates on, name a release, or clear the tries of a failed release.
- `500` `the relay cannot read the state of the updater. Run on the server: sudo agent-sign-update now`,
  or `the relay could not start the updater`.

| File | Written by | Read by |
|------|------------|---------|
| `/run/agent-sign/update-request` | The relay. The unit removes it as the user `agent-sign`. | Nobody. Its presence is the message. Root never opens it, because the relay's user controls the folder. |
| `/run/agent-sign-update/status.json` | The updater, as root, in one rename | The relay. It is the `update` object. No file means that updates are off. |

The rules for the keys, all in `/etc/agent-sign/update`:

- `key-changes` holds the installed commit, and then each signed commit after it that dropped or changed a line of
  the trusted keys. A check saves it, also when the check fails. A later branch must contain these commits, or the updater
  refuses it. An install and `enable` remove the file. Commits that no trusted key signed never stop an update. Neither
  does a commit of another repo that has no common history with the installed commit, or a commit on an older branch that
  did not change the file. The updater compares it with each commit where that branch last met the installed history. It
  must have the same file as one of them, and each key of all of them. So when a branch and `main` added the same key
  apart, a removal of that key on the branch does not count. `main` still names the key then.
- A key of the installed commit that is not in the pinned `allowed_signers` was deleted by hand. An install leaves it out.
- The updater compares the pinned file with the one that the check used, before the swap and before it pins the
  new keys. A change stops the install, or rolls it back.
- git ends with 1 for a wrong signature, and also when `ssh-keygen` cannot work. So the updater reads the text too. A
  failure of the tool ends the check.
- `disable` also stops an update that runs, and rolls it back.

The updater puts no URL and no path in `error`. The relay reports a state that it does not know as
`checking`. `agent-sign.service` keeps `/run/agent-sign` over a restart, so a request is not lost in an
update.

### The order of the desk

The desk keeps every part on the newest release that it has verified: the Linux relays together, then
the relay on its own Mac, then itself, then the iPhone app.

- A part is up to date when it runs the release or a newer commit. It is also up to date when nothing
  that it is built from changed since its commit.
- A part that fails or is away does not stop the others. When no relay gives a signed answer, the desk
  and the iPhone wait. A signed error is an answer.
- A Linux relay is done when it reports the release and answers for 60 seconds. It has 45 minutes.
- An open request, an open card, or a key change goes first. After 45 minutes the other parts go on.
- The versions that other parts report decide only what to show and what to ask. They never skip a
  check and never start a step back.
- `rollout.json` holds the state, so an update goes on after a restart, a sleep, or a crash. Each step
  can run twice without harm. A file without the optional fields loads.
- The iPhone app is built only from the verified source. For TestFlight, the desk saves the build
  number and the hash before the upload. It sends nothing when it cannot save them, or when a newer
  release came during Touch ID.
- The desk's client for App Store Connect can only read, and only `/v1/apps/{id}`, `/v1/builds`, and
  `/v1/buildUploads/{id}`.

### The prepared version of the desk

The desk can build its own next version before the owner clicks. The click then only replaces the app and
restarts.

- **Checks.** `Check for updates automatically` is on at first. When it is off, the desk contacts the
  source only after a click, builds nothing before a click, and `Install updates automatically` is off too.
  `Install updates automatically` alone does not stop the build in advance. That build and its self-check run code of the
  release. The switch says so.
- **When.** After a good check that offers a release for the desk. This Mac must be on power, or have more
  than 30% battery. No start while the desk works on a request, and none while a key change runs. The
  build has background priority. A build that failed starts again after the waits of a failed check.
- **How.** The same steps as an install, up to the replacement: the release is checked again, a clean
  extract is built, and the new app passes the self-check. There is no other way to a prepared version.
- **Where.** In a folder next to the installed app, as each build. `staged.json` in the desk's folder
  names it, with the commit and the SHA-256 of the whole bundle: each path, its type, its mode, and its
  content or link target. The desk writes this file last. A folder that no file names is deleted at start.
- **One.** There is at most one prepared version. A newer release replaces it. A version that crashed
  before is never prepared.
- **Before the replacement,** the desk checks the release against the pinned keys again. It compares the
  commit and the hash, and it checks the code signature. When the hash or the signature is wrong, it
  deletes the folder and builds again. It compares the hash one more time when it holds the gate, directly
  before the swap.
- **Limit.** The folder and `staged.json` belong to the user, as the installed app does. A program that
  runs as the user can change all of them. The hash finds damage and a change to the bundle alone.
- Relays build on their own machine, so the desk cannot prepare them.

`Update ready` shows only when the last check was good, a part is behind, the desk's own version is
prepared or current, and the update does not start by itself.

### The keys that sign updates on the Mac

A trusted commit is signed by a key in the pinned file, or in the `allowed_signers` of a trusted commit before it.

- **A branch that was rewritten.** At each fetch, the desk looks at the old and the new tip of the branch. It saves each
  trusted commit that drops or changes a line of the trusted keys, as a ref below `refs/agent-sign/key-changes/`, 50 at
  most. It refuses a branch that does not contain them all, whoever signed its tip. `./install.sh --mac --repin` clears
  them. A commit that no trusted key signed is never saved, and stops nothing.
- **A key that the installed version removed.** When the installed commit does not name the key of a newer release, but an
  earlier commit did, the desk refuses that release.
- **A key that the owner deleted by hand.** `allowed_signers.release` is the whole file of the last release that was
  pinned. A key there that is not in the pinned file was deleted by the owner. No new pin brings it back, until a
  release drops it and a later one adds it again.
- **An error of the tool.** git ends with 1 for a wrong signature, and also when `ssh-keygen` cannot work. So the desk
  reads the text too. A text that is no known answer ends the check.
- **`install.sh`** pins the keys of HEAD only when HEAD is not older than the installed commit, and not older than the
  release that the pinned file comes from. `allowed_signers.commit` names that release.

## Adding a method

A method is one kind of thing the phone signs: an SSH login, a git signature, and later
perhaps a file signature or a login with its own key. Each one is a key name plus a check.

- **The relay knows no methods.** It lists the paired keys, passes the key name, attaches an
  `sshsig` payload when there is one, and returns the signature. A new method needs no relay
  change, unless it needs new input the way git needs its payload.
- **The app holds one check per method** (`RequestCheck` in `AgentSignCore`). A check names the
  key it uses, refuses data it does not understand, and builds the card. The registry
  `Checks.all` lists them. A key with no check refuses everything.
- **To add a method:** add a key to `PhoneKey`, write its `RequestCheck`, add it to
  `Checks.all`, and add tests with good and tampered data. Then pair each relay again, so the
  relay learns the new key.
- **A new SSH server is not a new method.** Add the login key line to the server's
  `authorized_keys`. On the first login the card warns about an unknown host key. The owner compares the
  fingerprint and types a name for the host (see "Trusting a host key").

## Method `ssh-ca`: SSH access for a chosen time

A `login` approval authorizes one SSH login. An
`ssh-ca` approval authorizes SSH logins for a time the owner picks on the card (15 minutes,
1 hour, 4 hours, or 8 hours). The phone signs an OpenSSH user certificate
once, with Face ID, and **the server enforces the end time**. The VM cannot extend it. A session with root rights on
the server can give itself lasting access, as after any root login.

Why a certificate: iOS keeps a Face ID approval for at most 5 minutes, and only inside one
process, so the phone cannot pre-approve later signatures. sshd checks a certificate's
validity at each login (`PROTOCOL.certkeys`, `sshkey_cert_check_authority`).

### The key

The `ssh-ca` key (see "Keys") signs certificates only. The relay lists it like every paired key.

### The request

The client sends the agent extension `cert@agent-sign.evanmroche.com`. Contents: `string key name`
(`ssh-ca`), `string public key blob` (the key to certify). The relay checks that the key name is
paired and that the blob parses. It then makes a Request with `key` = the key name and `data` = the
public key blob (b64). It waits as for a sign request. On approval the agent answers `SUCCESS`
followed by `string certificate blob`. On anything else it answers `FAILURE`.

The `answer` body carries the certificate blob in `signature`. The relay accepts it only when all
of these are true:

- It is a user certificate for the key in `data`. The paired key with that name signed it, and the
  signature verifies.
- It names one principal: `agent-sign-<relay name>`.
- Its key ID is `agent-sign <relay name> req=<this request> until=<valid before>`, with nothing
  after it.
- It is valid now. It started at most 10 minutes ago.
- It ends at most 8 hours 5 minutes from now.
- Its only extension is `permit-pty`, and it has no critical options.

Otherwise `answer` gets `400`, and the request stays pending. The text is `bad certificate`, or one
of these:

- `bad certificate: the clock of this device is ahead of the relay's clock`
- `bad certificate: the relay was renamed from <old> to <new>. Pair this device again`

### What the phone builds

The relay sends only the public key. The phone fills every other field itself
(`PROTOCOL.certkeys`):

| Field | Value |
|-------|-------|
| type | `<key type>-cert-v01@openssh.com` for `ssh-ed25519` or `ecdsa-sha2-nistp256` keys. Others are refused. |
| nonce | 32 random bytes |
| serial | 8 random bytes |
| certificate type | 1 (user) |
| key ID | `agent-sign <relay name> req=<request id> until=<valid_before>` |
| principals | one: `agent-sign-<relay name>`, from the phone's pinned pairing |
| valid after | now minus 150 seconds, for a clock that runs a little ahead |
| valid before | now plus the chosen time |
| critical options | none (the host's `cert-authority` line carries `from=`) |
| extensions | `permit-pty` |
| signature key | the `ssh-ca` public key blob |

The phone signs the bytes up to and including the signature key with the `ssh-ca` key
(ECDSA P-256, SHA-256), and appends `string signature blob`.

The card says `Let <relay> log in to your servers for <time>`, and shows the times as buttons. The shortest
time is always picked first. Under the times, it says until when new logins work and on which servers. 4 and
8 hours each need a switch, because no signer device can stop the access later. The details also show the
fingerprint of the certified key (**For key**) and the principal (**Access name**). When the relay reports
another name than the one in the pairing, the app refuses before it asks for Face ID.

The end time holds for new logins only. So the card says `New logins until about <time>`, and that open
sessions can stay longer. It never says that the access ends by itself. When this does not fit on the screen,
Approve waits until the owner scrolled to it. The same holds for each other card: in large text on a small iPhone, Approve
waits until the end of the act was on the screen. That end names the commit or the host.

The fingerprint is for an audit later. A relay machine that an attacker controls can also print any
fingerprint there, so a comparison on that machine proves nothing.

### The host

- One `authorized_keys` line for the target user on the server:
  `cert-authority,principals="agent-sign-build-vm",from="<relay machine IP>",no-agent-forwarding,no-port-forwarding,no-X11-forwarding <ssh-ca key> iphone-agent-sign-ca`.
- A session can add its own key to `~/.ssh/authorized_keys` and log in later with no approval. A file of root prevents this
  for a normal user (`contrib/host/60-agent-sign.conf`).
- sshd checks the time only at login, so an open connection outlives `valid_before`. The server's
  session cap (`contrib/host/agent-sign-session-cap`) ends each connection at its certificate's
  `until=` time. It reads that time from sshd's `Accepted publickey` log line for the connection's
  process and client port. It finds the line by fields that only journald writes. It trusts
  the time only when the line's CA fingerprint is a pinned CA key (`ssh-ca`, `yk-ca`). Connections without such a line keep the 4h05m cap (`MAX_AGE`). A certificate of a pinned
  CA with a key ID that the cap cannot read gets 15 minutes. No connection outlives 8h05m.
- The cap ends the SSH connection. A command that runs without a terminal can go on after that.

### The client

`agent-sign cert -key <name> -in <key.pub> -out <cert.pub>` asks the relay over `$SSH_AUTH_SOCK` and
writes the certificate. It waits 75 seconds, and `sign-any` in the git wrapper waits 90. That is why
`timeout_seconds` must be from 10 to 70. With a comma list (`-key yk-ca,ssh-ca`) it sends
`cert-any@agent-sign.evanmroche.com`: every device that holds a candidate gets the request, and the
first approval wins. The unlock helper (`contrib/vm/agent-sign-unlock`) makes an ephemeral Ed25519 key in the user's runtime
directory and gets a certificate for it. It opens the master with it, then deletes the private key.
The master's timer ends at `valid_before`. The helper opens one master for each host at a time. A
second call waits for the first.

Git signing does not use certificates. `git` verifies with the commit's own timestamp, which
the signer controls, so a certificate window would not limit when a signature was made.

## Several signer devices

A relay can pair more than one signer device: the iPhone, and the owner's Mac with its
YubiKey (`agent-sign-desk`). Each device holds its own named keys. A request goes only to the
device that holds the requested key.

### Pairing

- `POST /v1/pair` adds a device. A device replaces an old entry only when it has the same transport
  key or a key blob in common.
- The same device name alone does not replace. The answer is `409`, because two devices can have
  the same default name. iOS calls every iPhone `iPhone`. This also happens with a new phone, or with
  a phone that made its transport key and all its signing keys again. The owner then types another
  name, or runs `agent-sign unpair <device>` first. The same link works in both cases, because a `409` and that
  command leave the code open. It still works once, and only for its 10 minutes.
- Key names and key blobs must be unique across devices. A pairing that reuses one of another
  device gets `409`. So does a fifth device.

### Requests

- `REQUEST_IDENTITIES` lists every key of every device, in three groups. First come the login keys that a fresh
  active presence report lists, then the other login keys, then all other keys. Each group is sorted by name.
  With no such report, the first group is empty. See "Picking the signer by presence".
  - The login keys are `login`, `mac-login`, their forms with a label, `yk-login`, and `yk-git`. The other keys
    cannot sign a login, so they come last.
  - A server allows only a few keys for each connection (`MaxAuthTries`, 6 by default). The active login keys
    move the other login keys back. With `mac-login`, `yk-git`, and `yk-login` in front, `login` is fourth. A
    server that accepts only `login` and has a lower limit then refuses the login. More login keys with a label
    can do the same at the default limit. docs/operations.md says how to give a host one certain key.
  - `ssh` offers the keys in this order. So a login asks the Mac first while the owner is at it.
  - A login goes to one device only. Just after the owner leaves the Mac, it can wait there for
    `timeout_seconds` before `ssh` tries the next key. Each key of the Mac that the server accepts can wait
    that long, and the server can end the login first (`LoginGraceTime`). Lock the Mac to avoid that.
  - Anyone who can list the keys can see from the order if the Mac is in use. This includes root on a host
    that gets the agent through `ssh -A`.
- A sign or certificate request belongs to the device that holds its key. The push goes to that
  device only.
- The phone authentication headers name no device: the relay finds the device by the transport
  key that verifies the signature. `GET /v1/requests` returns only that device's pending
  requests. `GET /v1/requests/{id}` and `answer` on another device's request answer `404`.

### The desk signer (`agent-sign-desk`, macOS)

- A Swift program in `app/` (target `agent-sign-desk`, built on `AgentSignCore`). It runs as a
  LaunchAgent in the owner's session.
- Its transport key is a CryptoKit `SecureEnclave.P256` key on the Mac, stored as its
  `dataRepresentation` in `~/.config/agent-sign/desk/`. It needs no Touch ID: like the phone's
  transport key, it only signs API calls.
- Only a missing key file gives a new transport key. A file that cannot be read stops the desk, because every pairing
  needs this key. Before a pairing, the desk makes one test signature. A folder from another Mac fails there, and the desk
  names the folder.
- It signs with two kinds of keys, and pairs whichever are present:
  - **YubiKey**, through the macOS ssh-agent: `yk-git` is PIV 9c, `yk-login` is PIV 9a, and
    `yk-ca` (an SSH certificate authority, like the phone's `ssh-ca`) is PIV 9d. Each signature
    needs a touch.
  - **The Mac's own Secure Enclave**: `mac-git` and `mac-login`, P-256 keys made by the desk
    with `.privateKeyUsage` and `.biometryCurrentSet` (Touch ID, current enrolment), and
    `WhenUnlockedThisDeviceOnly`. When Touch ID cannot be used, the desk makes no key. Only with
    `--allow-password`, or the owner's own click in the window, it makes a key with `.userPresence`, which the login password can use for the
    whole life of the key. Each key is kept as its encrypted `dataRepresentation`, which only this
    Mac's Secure Enclave can load. It cannot be made or used while the screen is locked.
- **`yk-git` and `yk-login` can each sign both kinds.** The check depends on the data, not on the
  name: data that starts with `SSHSIG` gets the git check, and all other data gets the login check.
  The reason is that one PIV key often does both, for example the 9c key as a GitHub login. So a
  YubiKey key can be asked to log in wherever it is authorized. The card shows which kind it is.
  `mac-git` and `mac-login` sign their own kind only.
- It starts a poll of each paired relay every 2 seconds (the Mac has no push). A relay that is slow
  does not hold up the others.
- For each new request it runs the same checks as the phone, then shows a card. One card shows at a time.
  The relays take turns: the relay whose last card is the oldest goes first, with its request that expires first. Refused
  requests go last. An open card does not stop the polls, the presence reports, or the denials.
- A panel goes on only for the same relay, the same request ID, and the same content. Any other request gets a new
  panel, with each switch off.
- A card stays up for `expires` minus `created` from the first sight on the Mac, and 5 minutes at
  most. The clocks of the Mac and the relay may differ by up to 120 seconds. The desk shows no card for a request that
  ended longer ago than that. After that, "The end of a request" applies.
- **Deny** and Esc post a denial. A card with no answer posts nothing, and the relay expires the request.
- A refused request shows its reason and one button, **Deny**. The desk does not answer for the owner.
  A relay gets at most one such card a minute. The desk denies the other refused requests of that minute
  at once, with no card. The log has them all, and the history counts them.
- When the YubiKey is out, the card says **Plug in the YubiKey** and has only **Deny**. It goes on when the
  YubiKey is there. After 2 failed PIN tries the card also has only **Deny**.
- **Approve** signs once. When the signature fails, the card comes back, says why, and needs a new
  **Approve**. After **Approve**, the card shrinks around its middle to a small panel. The panel names the request
  until its end. After **Cancel**, the card grows back to its old place.
- For `yk-ca` the desk builds the certificate as the phone does (table above), for the time picked
  on the card. The ssh-agent signs its bytes with the 9d key.

## Picking the signer by presence

The desk tells each relay whether the owner is at the Mac. The relay uses this to choose which devices
it asks, and when each one gets its push. See "Signing with whichever device answers first". It also lists
the login keys of the active device first. See "Requests" in "Several signer devices".

### Presence

- The desk reports presence to each paired relay with `POST /v1/presence`, body
  `{"active": true|false, "keys": ["yk-git", ...]}`, signed like every phone call. It sends it
  when the value changes, and at least every 10 seconds.
- `active` is true when the owner's login session is on the screen and unlocked, with keyboard or
  mouse input in the last 120 seconds. `keys` lists the device's keys that can sign right now:
  - The YubiKey keys while the YubiKey is in the ssh-agent or plugged in. After 2 failed PIN tries,
    a YubiKey that is not in the agent does not count.
  - The Mac's keys while the session is on the screen and unlocked.
- The relay ignores a name that is not a key of that device, and the rest of the report counts. It
  answers `400` only for a malformed report, a name that comes twice, or more than 16 names.
- The relay keeps the last report per device, with its own receive time. A report older than 20
  seconds counts as inactive. A new pairing, an unpair, and a new key drop the report. A push token
  update keeps it. The phone never reports.

## Signing with whichever device answers first

A git signature can go to every device at once, and the first answer decides. Any of the keys may
sign, because the sshsig blob does not name the key. So every candidate must be a signing key on
GitHub, and in `allowed_signers` wherever signatures are verified. `agent-sign-git-setup` sets
`agent-sign.prefer` to those of `yk-git,mac-git,git` that the relay lists, when it lists more than one. So
every paired device gets the request, and a desk whose YubiKey is out signs with `mac-git`. "The git
wrapper" says what the client does.

### The request

- Agent extension `sign-any@agent-sign.evanmroche.com`. Contents: `string` candidate key names in
  order, comma-separated (`yk-git,git`), `string data`, `uint32 flags`. `data` must be an sshsig
  blob (it starts with `SSHSIG` and uses sha512). Login data is refused: a login must use the key
  the server trusts.
- The relay asks every device that holds a candidate, at most one key per device (the first
  candidate it holds). It skips a device whose fresh presence report does not list that key, so a
  desk whose YubiKey is out is not asked.
- Each device gets its own Request, with `others` naming the other devices asked. Each one shows
  the request and checks it as usual.
- The first approval wins. The other requests end as `failed` with the result
  `approved on <device>`. A denial on any device ends them all, as `denied on <device>`. With no
  answer in time, all expire.
- The reply is `SUCCESS`, `string key name`, `string public key blob`, `string signature blob`.
  A request that was made and not approved answers `SSH_AGENT_EXTENSION_FAILURE` (28). A request
  that could not be made (bad contents, no candidate, a limit) answers `FAILURE`.
- One sign-any counts once against the rate limits and the pending limits.
- `cert-any@agent-sign.evanmroche.com` does the same for a certificate. Contents: `string` candidate
  key names (`yk-ca,ssh-ca`), `string public key blob`. The reply is `SUCCESS`, `string key name`,
  `string certificate blob`. The failures are the same as for `sign-any`.

### When each device gets its push

- When the owner is at one of the devices asked (a fresh active presence report that lists its key),
  the other devices wait. They get their push after 15 seconds, and only if the request is still
  open. So the phone stays quiet while the owner approves at the Mac, and buzzes if the owner walks
  away. With no active device, every push goes at once.

### The desk

- While a card or a Touch ID prompt is up, the desk checks the request every 2 seconds. When it ends
  on another device, the card and the prompt close, and the desk answers nothing.
- A card that waited for its turn first asks the relay, for 1 second at most, if the request is
  still pending.
- A request with `others` that the YubiKey cannot sign is left alone, not denied, so it does not
  end the request on the phone. Without `others`, the card shows and says **Plug in the YubiKey**.
- The card names the other devices asked, under the reported details.

### Unknown hosts on the desk

- For a login to a host key with no pin, the desk looks the key up in the Mac's own
  `~/.ssh/known_hosts` and `/etc/ssh/ssh_known_hosts`. It shows the names in the row **This Mac**. It reads
  plain entries only, not hashed ones. When the login starts on this Mac, ssh checked the host key
  against the same files. A login that starts on another machine used the files of that machine.
- A host key that is marked `@revoked` in those files is refused, also when it is pinned. ssh refuses it too.
  Bytes that are no UTF-8 cost no line. When a file is there and cannot be read, the card of an unknown host says so.
- The sheet **Trust this host key** has a name field. When known_hosts has a name for the key, the field has
  it, but never a name that another pinned key has. The host in the ssh command line is a reported detail
  and never fills the field. Trust saves the pin in `pins.json` and checks the request again.

### The desk card

- The card shows without taking the keyboard, so text for another app cannot answer it. It gets the
  keyboard after a click on the card outside its buttons and controls, or from **Show request** in the menu.
- The buttons, Return, Esc, and the PIN field work after 1 second on the screen and 0.5 seconds with no key
  press and no mouse press. The desk reads only how long ago the last input was, not which key it was.
- Return approves only when the card has the keyboard, is ready, and has no switch. Esc denies. A key that
  repeats does not count.
- While the card has the keyboard, the button that Return presses has a small Return sign, and Deny has `esc`.
  On a card with a switch, no button has the Return sign.
- When the card gets the keyboard, the focus is on **Deny**, or on the PIN field when the card has one. In
  the PIN field, Return unlocks.
- A click on a switch or a time acts at once and approves nothing.
- The setting for a shortcut is off at first. Control-Option-Command-S then does the same as **Show
  request**. It never answers a request.
- The key still needs a YubiKey touch, Touch ID, or the login password afterwards.
- For a Touch ID key, the small panel shows the fingerprint of macOS (`LAAuthenticationView`), so macOS opens no
  window of its own. The desk asks for the finger, and signs once with the same `LAContext`. The Secure Enclave
  still checks the finger. A key with the login password, or a card with no panel, keeps the window of macOS.
- macOS reads the finger only while the panel has the keyboard. The panel takes it for that time and then gives
  it back. Esc and **Cancel** end the try. When another app takes the keyboard, the panel says **Click here first**.
- The reason that the desk gives to macOS never holds a commit subject.

## Loading the YubiKey from the desk

- The desk counts the YubiKey keys as available while a Yubico USB device (vendor `0x1050`) is
  plugged in. The ssh-agent does not have to hold them. After 2 failed PIN tries it does not.
- A request for a YubiKey key that is not in the agent shows the card with a PIN field. So does a
  YubiKey that refuses to sign in less than 5 seconds: it did not wait for a touch, so it can have
  forgotten its PIN. After a longer wait the panel says that no touch came. The button loads the YubiKey (`ssh-add -e`, then
  `ssh-add -s <PKCS#11 library>`, the steps of [yk-load](https://github.com/evanmroche/yk-load)).
- The card with the PIN field shows every warning in full, and has no switch and no **Approve**. After the PIN, the
  usual card comes back, with its switches and **Approve**. Only a git signature or a login with no warning is signed
  at once: then the button is **Unlock and approve**, else **Unlock**. The YubiKey then wants a touch.
- The PIN goes to `ssh-add`'s askpass helper through a pipe: the desk writes it to `ssh-add`'s
  stdin, and `ssh-add` starts `agent-sign-desk` as `SSH_ASKPASS` (`SSH_ASKPASS_REQUIRE=force`), which
  inherits that stdin and prints the line. The PIN is never in arguments, the environment, a
  file, or the log.
- Before each PIN, the desk asks the YubiKey how many tries are left (`ykman piv info`, which costs no try). It never uses
  the last one. So wrong PINs in the window, in a command, and in other programs count together. Without `ykman`, only
  the count of the desk applies.
- At most 2 failed PIN tries in a row, over all requests and the window, because a YubiKey locks its
  PIN after 3 wrong ones. After that the desk takes no PIN until the owner loads the YubiKey by hand
  (`yk-load`, or `ssh-add -s <library>`). A restart of the desk also clears the count.
- A PIN must have 6 to 8 characters. The desk does not send any other text to the YubiKey.
- The library is `/usr/local/lib/libykcs11.dylib` (the macOS ssh-agent refuses one under
  `/opt/homebrew`), or `$AGENT_SIGN_PKCS11`.

## Adding and deleting keys

The owner can add and delete single keys on the iPhone and on the desk. The device does not pair
again.

### The relay

- `POST /v1/keys` replaces the whole key set of the device that signs the call. The body is
  `{"keys": {"<name>": "<authorized_keys line>", ...}}`. The device sends every key it has, not
  only the change.
- The rules of pairing apply: 1 to 16 keys, names that match `[a-z0-9-]{1,32}`, P-256 keys only,
  and no key twice. A bad body answers `400`.
- A key name or key blob that another device holds answers `409`. Nothing changes. The desk then
  sends the set again without that key, so its other changes still reach the relay.
- On success the relay saves `pairing.json` and answers `{"ok": true, "keys": [...]}` with the
  sorted names. `REQUEST_IDENTITIES` shows the new set at once.
- A pending request of the device fails with `key removed` when its key is gone, or when its name
  now has another public key. Requests for kept keys stay pending.
- The device keeps its presence report. The relay drops the names that are gone from it. When the
  new set adds a key, the relay drops the whole report, and the device sends a new one.

### Key names

The name of a key tells its kind. The checks find the kind from the name.

- iPhone: `login`, `login-<label>`, `git`, `git-<label>`, `ssh-ca`, `ssh-ca-<label>`.
- Mac Secure Enclave on the desk: `mac-login`, `mac-login-<label>`, `mac-git`, `mac-git-<label>`.
- YubiKey on the desk: only `yk-login` (PIV 9a), `yk-git` (9c), and `yk-ca` (9d).
- `transport` is never a signing key.

### On the device

- Create: the owner picks the kind and an optional label. A name that exists already is refused.
- One sheet says what a delete does: a Secure Enclave key, or a key deleted from the YubiKey, is gone
  for good, and servers that trust it stop accepting it. The owner types the key name in it. **Delete**
  stays off until the typed name matches.
- The iPhone also asks for Face ID or the passcode before it deletes or replaces a key.
- The transport key cannot be deleted. The last signing key cannot be deleted while a relay is
  paired: unpair instead.
- After each change the device sends its keys to every paired relay. A relay that fails is marked
  stale. The iPhone tries it again on the next refresh, and the desk every 30 seconds. When another
  device holds a key name, the desk tries only every 5 minutes, because the owner must solve that.
- The desk can remove a YubiKey key from Agent Sign and leave it on the YubiKey. It deletes the key
  from the YubiKey only when the setting **Allow deleting keys from the YubiKey** is on. The
  setting is off by default, and turns off again after a YubiKey delete that worked. A YubiKey delete also
  asks for the PIN.

## Offline fallback

A desk that pairs with a relay on the same Mac must still sign when the Mac has no internet.
The ts.net URL can fail then: Tailscale loses its peer list when it restarts offline. Some
macOS builds of Tailscale also drop calls from the Mac to its own `tailscale serve` port.

### The relay

- `local_url` in the config is the relay's loopback address, such as `http://127.0.0.1:7443`.
  It is optional. The macOS install script writes it. A relay on a Linux VM does not set it.
- The relay accepts only `http://127.0.0.1:<port>` or `http://[::1]:<port>`, with no path.
  The host and port must be the address in `listen`. Another address could belong to another
  program, which would then get the desk's calls and its one-time pairing code.
- `agent-sign pair` adds `&local=<local_url>` to the pairing link.

### The desk

- The desk keeps the address as `localURL` in `relays.json`. It keeps it only when a call
  through it gets an answer that the relay key signed.
- Pairing sends the one-time code over the ts.net URL. When that URL cannot be reached, the
  desk first asks the local URL for a random request ID, without the code. It sends the code there
  only when the relay key signed the answer (a `401` or a `404`) for that path.
- A new pairing link without `local=` keeps the address that the desk had for that relay.
- The iPhone ignores `local=`. An invalid `local=` does not stop the iPhone from pairing.
- `agent-sign-desk local <relay> <url|off>` sets or clears the address for an existing pairing.
- Each call goes to the ts.net URL first. The answer must start within 8 seconds, or 15 when there
  is no local URL. A call may take 25 seconds in total on one URL.
- On a network error the desk sends the same call again to the local URL, with a new time and nonce.
- A call that breaks on a closed connection goes once more to the same URL. A pairing call does not.
- Only a network error starts the fallback. A signed answer, an error included, is the
  relay's real answer. An answer without a valid signature stays an error.
- After the ts.net URL fails, the desk tries the local URL first for 30 seconds. Each new
  failure doubles that time, up to 5 minutes. A ts.net answer resets it.
- An answer can reach the relay and lose its reply. The retry then gets a `409`.
  When the request is in the state that the answer asked for, the desk counts it as done.
- A relay that no route reaches is skipped for 5 seconds, doubled up to 15 seconds. So a
  remote relay that is down does not hold up the poll of the local one. Only a network error
  starts the skip.
- The `Address` detail of the relay adds `Reached on this Mac, without the internet` when the last
  answer came through the local URL.

### Security

- The relay signs every response, and the desk signs every request. The request signature names the
  relay (`rk`), and neither signature covers the host name. So the local URL is as authenticated as
  the ts.net URL.
- Tailscale Serve already forwards to the same port over plain HTTP. Any process on the Mac
  can reach that port today.
- Another program can take the port when the relay is down. It cannot make a new signed answer. It
  can deny service, and it can send again an answer that the relay signed earlier for the same path.
- That program also gets calls that the desk signed. It can only send them on to the same relay,
  unchanged, once, and within 2 minutes.
- The iPhone never stores the local URL. `PairingLink.relay` leaves it out, and only the desk
  turns on the fallback.
