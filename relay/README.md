# agent-sign relay

The relay serves the ssh-agent protocol on `/run/agent-sign/agent.sock` and sends each signing
request to the paired device that holds the key. A relay pairs up to 4 devices: the iPhone, and
Agent Sign Desk on a Mac. The relay never signs a login, a certificate, or a commit itself.

This file says how to build, install, configure, and update the relay. The contract with the
devices is [../docs/design.md](../docs/design.md). Backup, lost devices, monitoring, and
troubleshooting are in [../docs/operations.md](../docs/operations.md).

## Commands

| Command | What it does |
|---------|--------------|
| `agent-sign serve` | The daemon (systemd unit in `deploy/agent-sign.service`, LaunchAgent in `deploy/macos/`) |
| `agent-sign pair` | Prints a one-time `agentsign://pair` link and the relay's `rk`. It also shows a code to scan. On a terminal, it waits until the device is paired. The link works once, for 10 minutes. |
| `agent-sign setup` | Installs and pairs on Linux, and connects the agents. [One command](../docs/operations.md#install-with-one-command) starts it. |
| `agent-sign connect` | Connects the agents of the user who runs it. [agents.md](../docs/agents.md) says what it writes. |
| `agent-sign unpair [device]` | Removes one device, or every device with no argument. Its pending requests fail. |
| `agent-sign devices` | Lists the paired devices: key names, push, pairing time, version, last call, transport key fingerprint, and the last push error. After a restart, the last call shows `<time> or later` until the device calls again. |
| `agent-sign status` | Prints 3 lines: `pending N` (the requests that wait for a device), the version, and the state of the updates |
| `agent-sign health` | Prints `ok` and exits 0. With a known problem, it prints one line for each problem and exits 1. |
| `agent-sign cert -key <name> -in <key.pub> -out <key-cert.pub> [-sock <path>]` | Asks a device for an OpenSSH user certificate for `key.pub` |
| `agent-sign version` | Prints `agent-sign <release>+<commit>` |
| `agent-sign-git` | git's `gpg.ssh.program`. Sends the commit to the relay, then gets the signature. |

On Linux, run `pair`, `unpair`, `devices`, `status`, and `health` with `sudo`. Only root and the
user `agent-sign` can use the control socket.

`agent-sign serve` takes `-config`, `-state`, `-run`, `-agent-mode` (`0600` or `0660`), and `-update-state`,
the file with the state of the updater. An empty `-update-state` means that the desk on the same Mac
installs this relay. That is the default on macOS.

`agent-sign cert` uses `$SSH_AUTH_SOCK` unless `-sock` is given. It waits at most 75 seconds and
writes the certificate with mode `0600`. It needs no root and reads no config. On a denial or a
timeout it prints `agent-sign: certificate refused or timed out` and exits 1. `-key` also takes a comma
list, such as `yk-ca,ssh-ca`. Every device that holds one of the keys then gets the request, and the
first approval wins. The command prints `agent-sign: signed by <name>`.

## Build

Each release also has this build as a [download](../docs/operations.md#install-from-a-download).

Any computer with git and Go can build the relay, also the server itself. You need Go 1.26.12. An older Go,
from 1.21, downloads that version by itself. On Debian 13, Ubuntu 24.04, or newer,
`sudo apt install git golang-go` is enough. The Go of an older system is too old. There, install Go from
[go.dev/dl](https://go.dev/dl/).

From the root of the source, `relay/deploy/build.sh` makes the folder
`relay/dist/agent-sign-<release>-<commit>-linux-amd64/`. For an ARM server, use
`GOARCH=arm64 relay/deploy/build.sh`.

`build.sh` refuses a tree with changes, unless `AGENT_SIGN_ALLOW_DIRTY=1`. The release is the
version in the subject of the newest release commit, or `dev`. `AGENT_SIGN_RELEASE` and
`AGENT_SIGN_COMMIT` set the two by hand. `GOOS=darwin` makes a folder for a Mac. The Linux bundle holds the
binaries, the units, the updater, `install.sh`, `VERSION`, and `SHA256SUMS`.

## Install on a Linux server

Most people need only [one command](../docs/operations.md#install-with-one-command). These are the steps by hand.

The server needs systemd. The clients use `git`, `ssh-add`, and `ssh-keygen`. On Debian 13, Ubuntu 24.04, or newer:

```sh
sudo apt install git golang-go openssh-client curl libnss-systemd
```

`golang-go` is necessary only to build on this machine.

On an older system, leave out `golang-go`, and install Go from [go.dev/dl](https://go.dev/dl/).

Find these four values before you start:

- **Name:** 1 to 32 of `a-z`, `0-9`, and `-`. The name goes into every certificate. After a change
  of the name, each device must pair again.
- **URL:** `https`, with no path. The relay itself speaks plain HTTP on port 7443, so a reverse
  proxy must add TLS. The proxy must pass the path unchanged and must not redirect. The iPhone must trust
  its certificate.
- **Proxy IP:** the address from which the proxy calls the relay. The relay refuses every other address. It
  is `127.0.0.1` when the proxy runs on the same server.
- **User:** the account that the agent runs as. It must exist.

With no proxy yet, these two run on the same server. Take one of them:

- **Tailscale:** `sudo tailscale serve --bg --https=443 http://127.0.0.1:7443`. The URL is then
  `https://<server>.<tailnet>.ts.net`. When HTTPS certificates are off in your tailnet, the command shows a page. Turn
  them on there.
- **Caddy,** for a name of your own that points to the server. Put this into `/etc/caddy/Caddyfile`:

  ```
  signer.example.com {
      reverse_proxy 127.0.0.1:7443
  }
  ```

Then install:

1. With a [download](../docs/operations.md#install-from-a-download), unpack it on the server, and open a shell in its
   folder. With your own build, copy the bundle to the server, for example with
   `scp -r relay/dist/agent-sign-*-linux-amd64 build-vm:`.
   Keep only one build in `relay/dist`. Open a shell in the copied folder.
2. Install. The script checks `SHA256SUMS` first:

   ```sh
   sudo ./install.sh build-vm https://signer.example.com 10.0.0.2 agent
   ```

   On RHEL, AlmaLinux, and Rocky Linux, `sudo` does not look in `/usr/local`. Use the full paths in each command:
   `sudo /usr/local/bin/agent-sign` and `sudo /usr/local/sbin/agent-sign-update`.
3. Check it: `sudo agent-sign health` prints `ok`. Then check the way through the proxy:
   `curl -s https://signer.example.com/v1/requests` must answer `{"error":"unauthorized","protocol":1}`.
4. Turn on push. See "Push" below. You can also do this later.
5. Pair: run `sudo agent-sign pair`. On the iPhone, scan the code or open the link. On the Mac, paste the link.
6. Log in again as the agent user, or restart the service that runs the agent. `install.sh` added
   the user to the group `agent-sign`, and a new group counts only after a new login.
7. As the agent user, point the clients at the relay:

   ```sh
   echo 'export SSH_AUTH_SOCK=/run/agent-sign/agent.sock' >> ~/.profile
   . ~/.profile
   agent-sign-git-setup
   ```

`install.sh` never writes over `config.json` or the relay's state. The same command updates an
installed relay. Before it changes anything, it waits up to 120 seconds for pending requests. When
the new relay does not answer, it puts the old files back.

| Command | What it does |
|---------|--------------|
| `sudo ./install.sh --rollback` | Puts back the files from before the last `install.sh` run that changed them |
| `sudo ./install.sh --uninstall` | Removes the relay and the updater. Keeps the config, `relay.key`, and the pairing. |
| `sudo ./install.sh --uninstall --purge` | Deletes those too, and the user `agent-sign`. Keeps the files of other tools in `/etc/agent-sign`. |

`AGENT_SIGN_INSTALL_IDLE_WAIT=0` skips the wait for pending requests.

### The git setup

`agent-sign-git-setup` sets `gpg.format`, `gpg.ssh.program`, and `user.signingkey` in the user's global
git config. git still signs only when you ask it to (`git commit -S`). One
paired device is enough. It takes the key of the iPhone (`iphone-agent-sign-git` in `ssh-add -L`), then of the
Mac (`mac-se-mac-git`), then of the YubiKey (`yubikey-yk-git`). When the relay lists more than one of them, it
also sets `agent-sign.prefer`, for example to `yk-git,mac-git,git`. Then every device gets the request, and the
first approval wins. So GitHub needs each of these keys as a signing key.

The setup needs git 2.34 or later. `user.signingkey` names a file with the public key,
`~/.local/state/agent-sign/git-setup.pub`. An older setup has the key itself there, and git 2.34 cannot sign
with that. Run the setup again to correct it. With `--env`, make the file with the shell lines again.

When a file that your global git config includes sets one of these settings to another value, that value can win.
The setup then names the setting and the file, and exits 1. Remove the setting there, and run the setup again.
The setup sees an `includeIf` for one folder only when you run it in that folder.

- `--undo` puts back the settings from before the setup. They are in
  `~/.local/state/agent-sign/git-setup.saved`.
- `--env` prints shell lines that set the same for one process tree only.
- Run the setup again after a key change, and after you pair or unpair a device.

## Push

Without push the relay works, but a request waits in the app until you open it. There are two ways to turn
it on. A relay uses only one of them, and never changes from one to the other by itself.

- **Your own APNs key**, for an app that you built yourself. Follow the steps below.
- **The push service of the app's publisher**, for the app from the App Store. Banners need version 1.1 of the app or
  later. With version 1.0, keep the app open. See "Push through the push service".

For your own key, the server needs systemd 247 or later. An older one, as on Ubuntu 20.04 and RHEL 8, does not load the key.

1. In your Apple Developer account, make an APNs key (Certificates, Identifiers & Profiles, Keys).
   Apple lets you download the `.p8` file once. The key must cover the environment of your app:
   production for TestFlight and the App Store, the sandbox for a build from Xcode (Debug or Release).
   When one key cannot cover both and you need both, see "A second key for the sandbox".
2. Put it on the server, then run the install command again. The script adds a systemd drop-in that
   hands the key to the relay as a credential:

   ```sh
   sudo install -o root -g root -m 0600 AuthKey_ABC123DEFG.p8 /etc/agent-sign/apns.p8
   sudo ./install.sh build-vm https://signer.example.com 10.0.0.2 agent
   ```

   With automatic updates on, an old folder puts its older release back. Then run
   `sudo agent-sign-update now`.

3. Add the `apns` block to `/etc/agent-sign/config.json`, with your own values. The topic is the app's
   bundle ID:

   ```json
   "apns": {"key_file": "/run/credentials/agent-sign.service/apns.p8", "key_id": "ABC123DEFG", "team_id": "ABCDE12345", "topic": "com.example.agentsign"},
   ```

4. Restart and check:

   ```sh
   sudo systemctl restart agent-sign && sleep 2
   sudo agent-sign health
   sudo journalctl -u agent-sign -n 5 | grep apns
   ```

   When the last command prints no line, push is on.

5. Make a request with the app closed. The phone must show a notification.

`agent-sign health` does not report a config with no `apns` block and no `push_gateway`, because push is
optional. The journal then has `apns: off, no apns block in the config`. An unknown field or a syntax error in the
config stops the relay, and the journal names it.

The relay must reach `api.push.apple.com` (TestFlight and the App Store) or
`api.sandbox.push.apple.com` (builds from Xcode) on port 443.

### A second key for the sandbox

The main key serves both environments, unless the config has `apns.sandbox`. Then the sandbox key serves
the builds from Xcode, and the main key serves TestFlight and the App Store. On Linux:

1. Put the key on the server:

   ```sh
   sudo install -o root -g root -m 0600 AuthKey_DEF456GHIJ.p8 /etc/agent-sign/apns-sandbox.p8
   ```

2. Make `/etc/systemd/system/agent-sign.service.d/apns-sandbox.conf`. Use this name, because
   `--uninstall --purge` removes it:

   ```ini
   [Service]
   LoadCredential=apns-sandbox.p8:/etc/agent-sign/apns-sandbox.p8
   ```

3. In the `apns` block of the config, add:

   ```json
   "sandbox": {"key_file": "/run/credentials/agent-sign.service/apns-sandbox.p8", "key_id": "DEF456GHIJ"}
   ```

4. Run `sudo systemctl daemon-reload && sudo systemctl restart agent-sign`, then `sudo agent-sign health`.

When you remove the key file, remove the drop-in too. Else the relay does not start.

### Push through the push service

Only the publisher of the app can send pushes to it. So the relay gives each banner to the publisher's push
service, and the service gives it to Apple. You need no Apple account and no key. The app must come from
the App Store or TestFlight, and must be built with the same push service. The app from the App Store has it from
version 1.1. With version 1.0, keep the app open.

1. Update the relay first. Check with `sudo agent-sign status` that the new version runs.
2. Add this line to the config. Remove the `apns` block if there is one. The host is for the app from the App Store. For another
   build of the app, use the host that its publisher names:

   ```json
   "push_gateway": "https://agent-sign-push.evanmroche.com",
   ```

3. Restart and check:

   ```sh
   sudo systemctl restart agent-sign && sleep 2
   sudo agent-sign health
   sudo journalctl -u agent-sign -n 5 | grep push
   ```

   The journal has `push: through the push service https://agent-sign-push.evanmroche.com`.

4. Open the app and turn on banners for this relay. Until then, `health` can say `no banners for "<device>"`.
5. Make a request with the app closed. The phone must show a notification.

**Before a rollback, remove `push_gateway` and restart the relay.** An older relay refuses a config field
that it does not know, and does not start. The pairing stays. When an older relay writes `pairing.json`, it
removes the push key and the ticket. After the next update, add the line again and open the app once.

The phone gives the relay a sealed ticket in place of its push address. When you add `push_gateway`, the relay
removes the push addresses that it has. A ticket ends after 90 days, and the app renews it when you open it.
`health` warns 14 days before the end.

What the push service can see:

| It sees | It does not see |
|---------|-----------------|
| The IP address of the relay, and the time of each push | The relay's name, URL, and ID |
| The push address of the phone, from the ticket | The device's name |
| A push key, which is different for each paired phone | The request: its ID, command, user, server, and data |
| When the request expires | Your answer |

The request ID and the relay ID are in the push, but sealed with a key that only the phone and the relay have.
The service cannot sign or approve anything. It can hold back a banner or repeat an old one. The
card in the app always comes from your relay.

A banner stays on the phone after you answer on another device, until the app or its extension runs again.

The relay must reach the push service on port 443. It follows no redirect. `agent-sign health` finds these problems:

| Line | What to do |
|------|------------|
| `banners for "<device>" end at <time>` | Open the app on the device. |
| `the push service does not answer since <time>` | Check the host in `push_gateway`, the DNS, and the firewall. |
| `... the clock of this relay is wrong` | Set the clock, for example with `sudo timedatectl set-ntp true`. |
| `push to device "<device>" is off since <time>` | Open the app on the device. |

## The config

`/etc/agent-sign/config.json` on Linux, `~/.config/agent-sign/config.json` on macOS. Restart the relay
after a change.

| Field | Default | What |
|-------|---------|------|
| `name` | required | The relay's name |
| `url` | required | The https URL that the devices use |
| `listen` | required | The address and port of the HTTP listener |
| `allow_from` | any | The source IP addresses that the listener accepts. Behind a proxy, this is the proxy's address. |
| `local_url` | none | macOS only. The loopback address in `listen`, for the desk on the same Mac. |
| `apns` | none | `key_file`, `key_id`, `team_id`, and `topic`. All must be set. |
| `apns.sandbox` | none | `key_file` and `key_id` of a key for builds from Xcode. Both must be set. |
| `push_gateway` | none | The push service of the app's publisher: `https://` and a host name in small letters, with no port or path. Not together with `apns`. |
| `ntfy_url` | none | An ntfy topic for alerts. Treat the URL as a password. Only the relay and root can read this file, and the relay never logs the URL. |
| `timeout_seconds` | 60 | How long a request waits for an answer. It must be from 10 to 70, because the clients stop after 75 seconds. With another value the relay does not start. |
| `rate.max`, `rate.window_seconds` | 20, 600 | The most requests in a window. One user gets half. |
| `max_pending` | 3 | How many requests of one user can be open at once. It must be from 1 to 11. With another value the relay does not start. |

Raise `max_pending` when a tool opens many logins at once, for example Ansible. The relay refuses the logins over
the limit, so do not let the tool open more than that at once.

- Each request still needs its own approval within `timeout_seconds`.
- The rate limit still counts. One user gets half of `rate.max`, so with the default of 20 only 10 requests pass
  in 10 minutes. Raise `rate.max` too when you need more.
- With a push service, one user causes at most 10 banners in 10 minutes, also with a higher `rate.max`. The further
  requests wait in the app, with no banner.
- The number of agent connections for one user follows `max_pending`.
- All users together have at most 14 open requests, also with the default setting.
- Before a rollback, remove `max_pending` and restart the relay. An older relay does not start with it.

A name or URL that the app refuses does not stop the relay. The relay logs a warning,
`agent-sign health` reports it, and `agent-sign pair` refuses to make a link.

The relay sends an ntfy message in these cases: too many requests in total or from one user, 3
failed pushes in a row to one device, or a push token or
ticket that ended.

## Automatic updates (Linux)

The relay can update itself from signed releases on `main`. This is off by default. `install.sh`
installs the updater, but does not turn it on.

You need git, `systemd-run`, and OpenSSH on the server, and a repo that anybody can read. You also
need Go in `/usr/local/go`, or in another folder of the default `PATH`, that all users can read. Go
1.26.12 is best. An older Go, from 1.21, must be able to download that version. A Go that is only in
`/snap/bin` does not work.

1. On your Mac, get the commit that you trust: `git rev-parse origin/main`.
2. On the server: `sudo agent-sign-update enable <commit>`. It prints the keys that may sign updates.
   Make sure that they are yours. A key in the `allowed_signers` of the commit must have signed it.
3. Check now: `sudo agent-sign-update now`.

| Command | What it does |
|---------|--------------|
| `agent-sign-update enable <commit> [--repo <url>] [--branch <name>]` | Turns updates on, and pins the `allowed_signers` of that commit |
| `agent-sign-update disable` | Turns updates off. The relay stays as it is. In version 1.1.0 and earlier, an update that runs goes on. See "Revoke at once" in [A key that signs Agent Sign releases](../docs/operations.md#a-key-that-signs-agent-sign-releases). |
| `agent-sign-update now` | Checks now and shows the log. It also clears the limits on tries after a failed build or install. |
| `agent-sign-update status` | Shows the source, the installed commit, the last check, skipped commits, and warnings |
| `agent-sign-update rollback` | Goes back to the relay before the last good update, and skips that update |

The first `enable` uses `main` of the public repo. After that, `enable` keeps the present source, unless
you give `--repo` or `--branch`. It prints the source that it uses.

All users of the server can read the source, and that includes the agents. So `enable` refuses a URL
with a password or a token. Use a repo that needs no secret.

The timer checks 15 minutes after boot, and then every 6 hours.

[../docs/operations.md](../docs/operations.md#what-gets-installed) says which commits it installs.

A paired device can ask for a check, for example with `agent-sign-desk update now`. `enable` turns this on
together with the timer. The updater starts at most once in 10 minutes this way. A device cannot clear
the tries of a failed release. Only `agent-sign-update now` on the server does that.

### The steps of a check

1. Roll back an install that a power loss interrupted.
2. Fetch and check the branch in a sandbox with its own user. Root keeps a copy of the checked
   source.
3. Build the relay from that copy, as a second user with no rights.
4. Write the new files next to the old ones, then wait until no request is pending, for 30 minutes
   at most. Then the next check tries again. An update never fails a request.
5. Swap the files and restart the relay. It must answer within 30 seconds and then keep running for
   10 seconds. If not, the old files go back.
6. Pin the `allowed_signers` of the new commit.

The updater never changes `config.json` or the relay's state. When you stopped or disabled the
relay, an update swaps the files and does not start it.

### After a failure

| Failure | What happens next |
|---------|-------------------|
| The fetch, or the download of Go or a module | The next check tries again. The fetch also fails when one file of the repo on the disk would be over 1 GiB. |
| The release has a lower version than the installed relay | No update until the branch has a newer release. To go back, install the older version by hand. |
| The build | 3 tries, then one each day |
| The install, when systemd failed or the relay was down before | 3 tries, then one each day |
| The new relay did not stay up, and the old one worked | The commit is skipped until a newer release |

At the end of each check, also after a failure, the updater removes the source and the files of the build. So a build that
fills the disk does not stop the next check.

`sudo agent-sign-update status` shows the state, and `sudo journalctl -u agent-sign-update` has one
`update:` line for each step. After 24 hours with no good check, `status` prints a warning.

To add or revoke a signing key, see "Replace a key" in
[../docs/operations.md](../docs/operations.md). Proxy variables in a drop-in of
`agent-sign-update.service` also reach the sandbox. `AGENT_SIGN_UPDATE_GOPROXY` there sets another Go
module proxy.

## macOS

On the Mac the relay runs as you, in a LaunchAgent (`agent-sign.relay`). Agents run as you too, so it
needs no extra user or group. The relay reads the caller's uid and pid from the kernel
(`LOCAL_PEERCRED`, `LOCAL_PEERPID`). It reads exe, cmdline, cwd, and the parent chain with `sysctl`
and `proc_info`. For a process of another user those fields stay empty.

The relay listens on `127.0.0.1:7443` only. Tailscale Serve gives the devices an https name:

```sh
tailscale serve --bg --https=8443 http://127.0.0.1:7443
```

The relay URL is then `https://<mac>.<tailnet>.ts.net:8443`. Do not serve it under a path on port
443. The devices sign the full path, so a path prefix breaks the relay's check of each call.

Install it with no sudo, from the root of the source. You need Go 1.26.12 or later on the Mac (`brew install go`).
The first command only prints the steps:

```sh
relay/deploy/macos/install.sh --dry-run https://my-mac.example-tailnet.ts.net:8443
relay/deploy/macos/install.sh https://my-mac.example-tailnet.ts.net:8443
```

- `AGENT_SIGN_NAME` sets the relay's name (default `mac`), and `AGENT_SIGN_PORT` its port.
- `--from DIR` installs a folder that `GOOS=darwin relay/deploy/build.sh DIR` made, or the folder of a
  [download](../docs/operations.md#install-from-a-download). The script checks its
  `SHA256SUMS`.
- `--update --from DIR` replaces the installed relay, and asks nothing. The desk uses it. The exit codes
  are in the head of the script.
- The script waits for the relay. When the relay does not start, the script exits 1. On an update it
  first puts back the files of the last install, from `~/.local/state/agent-sign/previous`.
- It adds an `apns` block with `SET-ME` values only when it makes the config and
  `~/.config/agent-sign/apns.p8` is there. For a config that exists, add the block yourself, with
  `key_file` set to that path.

After a change of the config, restart the relay:
`launchctl kickstart -k gui/$(id -u)/agent-sign.relay`.

`local_url` (`http://127.0.0.1:7443`, the address in `listen`) lets the desk on the same Mac sign
when the ts.net URL fails, for example with no internet. New pairing links carry it. For a desk that
paired before you set it, run `agent-sign-desk local <relay name> http://127.0.0.1:7443`. See "Offline
fallback" in the design.

### Agents only, or everything

There are two ways to use the relay on a Mac:

- **Agents only.** Your own ssh and git stay as they are. Make the file once, then source it before
  you start an agent:

  ```sh
  agent-sign-git-setup --env > ~/.config/agent-sign/agent.env.new && mv ~/.config/agent-sign/agent.env.new ~/.config/agent-sign/agent.env
  . ~/.config/agent-sign/agent.env
  ```

- **Everything.** `agent-sign-mac on` routes every ssh login and git signature on the Mac, yours
  included, through the relay. Each one then needs an Approve on the desk or the phone.

`agent-sign-mac on` sets `launchctl setenv SSH_AUTH_SOCK` to the relay, now and at each login (the
LaunchAgent `agent-sign.route`). It also sets git's `gpg.ssh.program` and `agent-sign.prefer`. Shells and
apps pick it up when they start, so open a new shell and restart apps that run agents. Your shell
must not set `SSH_AUTH_SOCK` to a fixed path.

- git uses the route only when `gpg.format` is `ssh`. `on` does not change `gpg.format`. When it is
  something else, `on` and `status` say so.
- `agent-sign-mac off` puts back what `on` changed. `agent-sign-mac status` shows what is in effect.
- `agent-sign-mac` and `agent-sign-git-setup` work together in any order.
- To load a YubiKey into the macOS ssh-agent while the route is on, use
  [yk-load](https://github.com/evanmroche/yk-load), or
  `SSH_AUTH_SOCK=$(agent-sign-mac real-sock) ssh-add -s <PKCS#11 library>`. The desk always uses the
  macOS ssh-agent, never the relay.

### Limits on the Mac

- The route shows you each request and lets you refuse it. A program that runs as you can still use
  the macOS ssh-agent directly.
- Any process that runs as you can use the socket, read `relay.key`, and change the binaries. You can install the
  binaries root-owned in `/usr/local/bin` (`AGENT_SIGN_BIN=/usr/local/bin`, with sudo for that step). This protects only
  the binaries, not the key files of the desk.
- A program that runs as you can use the desk's key files with a Touch ID prompt of its own. You then see no card, and
  the text of the prompt is its own. It can also change the names of your trusted hosts, and call your relays as
  this Mac. Use Touch ID only when a card of Agent Sign is on the screen. For requests of agents that run as you on this
  Mac, approve on the iPhone. Such a program cannot reach the keys of the phone.
- An outbound firewall (Little Snitch, LuLu) must let `agent-sign` reach the two APNs hosts on port 443.
- When the Mac sleeps or loses its tailnet link, the phone cannot fetch a request. The request fails
  after `timeout_seconds`. Run the command again.

## Files

| Linux | macOS | Mode | What |
|-------|-------|------|------|
| `/usr/local/bin/agent-sign`, `agent-sign-git`, `agent-sign-git-setup` | `~/.local/bin/`, plus `agent-sign-mac` | `0755` | The programs |
| `/etc/agent-sign/config.json` | `~/.config/agent-sign/config.json` | `0600` | The config. On Linux, the user `agent-sign` owns it. Each start of the relay sets this. |
| `/etc/agent-sign/apns.p8`, `apns-sandbox.p8` | `~/.config/agent-sign/apns.p8` | `0600` | The APNs keys, optional. Root owns them on Linux. |
| `/var/lib/agent-sign/relay.key` | `~/.local/state/agent-sign/relay.key` | `0600` | The relay's identity, a secret. The first start makes it. |
| `/var/lib/agent-sign/pairing.json` | `~/.local/state/agent-sign/pairing.json` | `0600` | The paired devices |
| `/run/agent-sign/agent.sock` | `~/.local/state/agent-sign/run/agent.sock` | `0660`, `0600` on macOS | The agent socket |
| `/run/agent-sign/control.sock` | `~/.local/state/agent-sign/run/control.sock` | `0600` | The control socket |
| `state.lock`, `run.lock` in those folders | the same | `0600` | They keep a second relay away. Do not delete them while the relay runs. |
| the journal of `agent-sign` | `~/Library/Logs/agent-sign.log` | | The log |
| | `~/.config/agent-sign/agent.env` | `0644` | What an agent sources to use the relay |

Linux only:

| Path | What |
|------|------|
| `/etc/systemd/system/agent-sign.service`, `agent-sign.service.d/apns.conf` | The unit, and the drop-in for the APNs key |
| `/usr/local/sbin/agent-sign-update`, `/etc/systemd/system/agent-sign-update.{service,timer}` | The updater |
| `/etc/systemd/system/agent-sign-update-request.{path,service}` | They start the updater when a paired device asks |
| `/etc/systemd/system/agent-sign-update-recover.service` | At boot and after a failed update: rolls back an install that a power loss or a kill interrupted, and writes the state |
| `/run/agent-sign/update-request` | The request of a paired device |
| `/run/agent-sign-update/status.json` | The state of the updater, for the relay |
| `/etc/agent-sign/update/` | The updater's source, installed commit, pinned `allowed_signers`, and the results of its checks |
| `/usr/local/lib/agent-sign/previous/` | The relay before the last good automatic update |
| `/usr/local/lib/agent-sign/previous-manual/` | The files before the last `install.sh` run that changed them |

For time-limited SSH access with certificates, see [../contrib/](../contrib/README.md): an unlock
helper for this machine and a session cap for the SSH server.
