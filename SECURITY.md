# Security

## Reporting a problem

Use GitHub's private vulnerability reporting on this repository ("Security", "Report a
vulnerability"). Do not open a public issue for a security problem.

## Supported versions

Only the newest release gets fixes. Update the relays, the desk, and the phone when a new one comes out.
[CHANGELOG.md](CHANGELOG.md) lists the changes, and [docs/operations.md](docs/operations.md#update) has
the steps.

## What Agent Sign protects

- **The private keys.** They are made in the iPhone's Secure Enclave (or the Mac's, or a
  YubiKey) and cannot be exported, backed up, or synced. The phone's signing keys need Face ID
  for every signature and work only with the Face ID enrolment they were made with. iOS deletes them
  when the owner removes the device passcode.
- **What you approve.** The phone shows only what it checked itself. For an SSH login it verifies
  the server's `session-bind` signature and the login request. For a git signature it hashes the
  payload and compares the hash with the one it is asked to sign. Text the server could make up (the
  agent, the command, the folder, the repo's remote) stands apart, under **Reported details**.
- **Who asks.** The first line of the card has the account and the relay. The relay reads the account from the
  kernel, and the device checks the relay's signature. So the program that asks cannot change it.
- **The link between phone and relay.** The phone pins the relay's Ed25519 key at pairing and drops
  any response the relay did not sign. A Secure Enclave transport key signs every phone call: the
  relay's ID, the method, the path, a time, a nonce, the app's version, and a hash of the body. So a
  call works once, at one relay, for about 2 minutes. This needs a right clock: see below.
- **The pairing.** The relay's signed answer names the exact call that it took. So a proxy that swaps
  the keys on the way does not get past the device. The relay can still hold the wrong keys then, until
  you run `agent-sign unpair`.
- **Your notifications.** Apple sees a fixed text, the time, the push address, and the app's bundle ID.
  It does not see the relay's name or the request ID, once the app has given the relay a notification
  key. The app does that when you turn on banners for the relay. Before that, the relay has no push address.
- **Your push address.** A relay with `push_gateway` never gets it. The phone seals it into a ticket that only the
  push service can open. A build with the push service warns before it gives any relay the address itself, and you must
  turn on a switch first. Only the relays of the publisher need the address. Any other relay that has it can make its own
  tickets and send false banners, for as long as the address works. When you do not expect the question, choose
  **Not now**.
- **Time limits.** The SSH server refuses new logins with a certificate after the time that you
  picked. With the session cap from `contrib/`, it also ends open sessions then. This holds only for a
  target user with no root rights, and with its `authorized_keys` in a file of root. See below.
- **Updates.** The relay and the desk install only a release that a key in their own pinned list
  signed. The list changes only through such a release, or by your hand. A paired device can only ask the
  updater for a check. A relay that somebody took over can also hold an update back: it says that a request waits.
  `sudo systemctl stop agent-sign` ends that. The next check then installs the release, and does not start the relay.
  Neither one can name a release, turn updates on, or clear the tries of a failed release. The versions that parts
  report are for display and planning only. So a relay that lies can make the iPhone app look up to date, and hold back
  its update.
- **Signing keys that you removed.** An updater remembers a signed change that removed a key as soon as a check saw it,
  also when somebody rewrites the branch before the install. A machine that never saw the change does not know of it.

## What it does not protect

- **One approval is a real grant.** An approved SSH login runs whatever the client asks for. An
  approved certificate allows new logins until it ends. Approve only what you started or expected.
- **The command of a login is only reported.** The signature covers the login and the host, not the command. The
  card reads the ssh command line and warns about tunnels and shared connections in it. A hostile program can
  show another command line than the one it uses.
- **Root on the server ends the time limit.** A session with root rights, or full sudo, can stop the
  session cap or give itself lasting access. Use a target user with fewer rights where you can.
  After a root window, check `authorized_keys`, cron, and systemd units.
- **A session can add its own key.** This is so when the server reads `~/.ssh/authorized_keys` of the target user. That
  key logs in after the time ends, with no approval. The setup in the apps uses this file, because a user with no root
  rights can change it. `contrib/host/60-agent-sign.conf` uses a file of root. After a window without it, check
  `authorized_keys` and `authorized_keys2` in `~/.ssh`.
- **The session cap has limits.** sshd checks a certificate only at login, so an open session can outlive
  it. The cap runs every minute, so a connection can live until its next run. The cap ends the SSH
  connection. A command that runs without a terminal can go on.
- **A git card shows which files change, not what changes in them.** The device checks the list of files
  against the hash that it signs. For a merge, the list compares with the first parent only. Before you approve a
  commit that changes something sensitive (an access policy, for example), read the diff on a trusted screen.
- **The file list is as strong as the commit ID.** Most repos use SHA-1. Somebody who pays for a collision can
  make two trees with one ID. [docs/design.md](docs/design.md#the-files-that-a-commit-changes) has the details.
- **A release subject is special.** Approve a commit that starts with `Agent Sign release: ` only when
  you mean to release Agent Sign. The card has a switch for it, because your updaters install it. They check
  only that commit. So your signature also installs every commit since the last release, with the unsigned
  commits of other people and any change of `allowed_signers`. The card shows only the files of the release
  commit itself. Before you approve, list the rest with the script of a commit that you
  trust. Step 4 of "Make a release" in [CONTRIBUTING.md](CONTRIBUTING.md) has the command. The
  remote is not trusted: whoever controls it can hold updates back, or offer any newer release that you
  signed.
- **The name of a trusted host is yours.** To trust a host key, you type its name in the app or on the
  Mac. The name in the ssh command is only a claim of the relay's machine. The Mac fills in a name only
  from its own `known_hosts`. Compare the fingerprint first.
- **A host certificate counts as its key only.** Agent Sign checks the key in it. It does not check who
  signed the certificate, its names, or its dates.
- **Some logins do not name the host in the signature.** This is so for servers without
  `publickey-hostbound` (OpenSSH before 8.9, GitLab.com, Bitbucket). Such a login can be for another server that takes
  the same login key. For a trusted host, somebody must have taken over that host. For an unknown host, any program on the
  relay's machine can do it, and a right fingerprint does not rule it out. The card warns about each such login.
- **A forwarded agent.** With `ssh -A`, the server that you log in to can ask for logins, git signatures, and SSH access.
  The card has a red warning with a switch. It needs OpenSSH 8.9 or later on the machine that forwards the agent.
- **The YubiKey keys sign both kinds.** `yk-git` and `yk-login` can each sign a login or a commit.
  The card shows which one it is. Authorize each key only where you want it. The keys of the iPhone
  and the Mac's Secure Enclave sign one kind only.
- **The server is trusted to ask, not to decide.** Root on the relay's machine can ask for
  signatures, read the relay's state and each request, and deny service. It cannot sign without your
  approval.
- **The build on a Linux server.** With automatic updates, a user with no rights builds the relay
  there. Root later runs that program, for example with `sudo agent-sign pair`. So the Go toolchain on
  the server is trusted.
- **The push service sees when you get requests.** It passes on the banners of relays with `push_gateway`. It sees the
  push address of the phone, the network address of the relay, and the time of each push. It can tell which relays send
  to the same phone. It cannot read a request, approve it, sign, or make a card. It can hold back or repeat a banner.
- **A banner is only a hint.** Somebody who takes over the push service can show banners with any text. Only the card in
  the app counts, because it comes from the signed answer of your relay.
- **Banners that you turned off.** The relay then deletes its ticket. The push service does not hear of it, because this
  version has no way to end a ticket there. So a dishonest relay that kept the ticket can still send banners until the
  ticket ends. That is at most 91 days. While the relay is paired, such a banner can name a request, as before. After
  you remove the relay, it says only that no paired relay sent it. The app also deletes the secret that a later version
  needs to end the ticket, so that version cannot end the ticket of a relay that you removed before.
- **Two tickets can use up the banners of your phone.** The limits of the push service count for the phone too. A dishonest
  relay with an old and a new ticket, or two such relays, can use them up. The service then keeps a few pushes for each
  relay that sent you a banner in the last 24 hours, for at most 8 relays. A new relay, or one that was quiet for longer,
  can get none for up to a day. The requests still wait in the app.
- **The proxy in front of the relay can repeat an old answer.** The relay signs the path and the text of each answer, but
  not the call that it answers. So whoever controls the proxy can keep an answer and send it again. Your device can then
  say that a change of the keys or of the banners is done when it is not. To be sure, look on the server:
  `sudo agent-sign devices` lists the devices, and `ssh-add -L` lists the keys. Such a proxy can also show a request
  again for up to 120 seconds after its end, and keep the signature if you approve it. It cannot change what a card shows,
  and it cannot sign.
- **A clock that goes back can let an old call work again.** The relay keeps the nonce of each call for 10 minutes. When its
  clock then goes back to the time of an older call, somebody who recorded that call can send it again. A recorded
  call cannot be changed, so it can only do the same thing again. An old change of the keys or of the banners can also undo a
  newer one then. Keep the time of the server in sync. After such a step of the clock, look at the
  devices with `sudo agent-sign devices`, and at the keys with `ssh-add -L`.
- **Another user of the relay's machine can disturb it.** Each program there can open connections to the relay's port. The
  relay closes those that make no good call. But a program that uses up the network or the processor can still deny
  service. A program can also take the port while the relay restarts. The relay then does not start until that program
  ends. It gets no signature that way.
- **The files on GitHub Releases.** GitHub builds them after a check of the signature on the release. So a download
  trusts GitHub, its build machines, and everybody who can change `main`. An install from source and the updaters do not
  trust the build machines. The one command for a new server runs `get.sh` from there as root. See "Check the script first" in
  [docs/operations.md](docs/operations.md#check-the-script-first). `gh attestation verify` shows that the workflow `release` built a file. The Mac app
  has only an ad hoc signature, and Apple did not notarize it.
- **A user in the relay's group can hold back updates.** An update never fails a pending request. So
  requests without a break stop it. `agent-sign-update status` says so after a day.
- **Your Apple account is a second trust root.** Any app signed by the same team can claim the app's
  keychain group. Whoever can sign and upload as your team can replace the app on your phone, and that
  app decides what a card shows. The phone does not check the signature of the release. Do not let
  untrusted code be signed with the team that builds Agent Sign.
- **The upload key for TestFlight.** The Mac's Secure Enclave seals it, and each upload needs Touch ID.
  **Send without asking** in the settings turns that off: then each release goes to TestFlight with no Touch ID,
  and a program that runs as you can use the key at any time. It is off at first. During an upload the open key is in a private folder for Apple's tool, and a program that runs as you
  can copy it. The checks of `app/build.sh upload` stop an accident, not such a program.
- **A local process on your Mac.** With `agent-sign-mac on`, every ssh login asks first, and so does
  every git signature when `gpg.format` is `ssh`. A program that runs as you can still talk to the
  macOS ssh-agent directly. The route gives you sight and a veto over normal use, not a wall against
  malware.
  Such a program can also use the desk's key files with a Touch ID prompt of its own. You then see no card, and the text
  of the prompt is its own. It can change the names of your trusted hosts, and call your relays as this Mac. Use
  Touch ID only when a card of Agent Sign is on the screen. For requests of agents that run as you on this Mac, approve on
  the iPhone.
- **A Mac key that the login password can use.** You make one with **Use the login password** in the window,
  or with `--allow-password`. Anyone who knows the password can use it, for its whole life. The other Mac
  keys need Touch ID.
- **Post-quantum.** SSH and git signatures use P-256, the only type both OpenSSH and the Secure
  Enclave support today. SSH sessions themselves use OpenSSH's post-quantum key exchange.

## What the owner must do

- Keep a second way in to each server.
- Treat a backup of `relay.key` and `pairing.json` as a secret. Whoever has `pairing.json` can read and
  make the sealed notifications, but cannot approve or sign.
- After a loss, unpair the device and remove its keys from every place that trusts them.
- On GitHub, block force pushes to `main`, and require the CI job `check`. Make releases immutable, and block changes
  of the tags `v*`.

[docs/operations.md](docs/operations.md) has the steps for each.

## Reviews

The design had two independent security reviews before its first release (phone side and server
side). A later review of the whole repo, by AI agents, covered the relay, the apps, the updaters,
and the scripts. The fixes are in the code, and [CHANGELOG.md](CHANGELOG.md) lists the new
behaviour.
