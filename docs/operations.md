# Operate Agent Sign

This guide is for the person who runs Agent Sign. It says how to install it, update it, keep it
healthy, and recover after a loss. The examples use these names. Replace them with yours.

| Name | Example |
|------|---------|
| Relay name | `build-vm` |
| Relay URL | `https://signer.example.com` |
| Reverse proxy, as the relay sees it | `10.0.0.2` |
| Relay machine, as the SSH server sees it | `10.0.0.30` |
| User that the agent runs as | `agent` |
| Devices | `iPhone`, `mac-desk` |

Contents:

- [Install with one command](#install-with-one-command)
- [First install](#first-install)
- [Update](#update)
- [The iPhone app through TestFlight](#the-iphone-app-through-testflight)
- [Go back to an earlier release](#go-back-to-an-earlier-release)
- [Backup and restore](#backup-and-restore)
- [A second way in](#a-second-way-in)
- [Where each key is trusted](#where-each-key-is-trusted)
- [Lost phone, Mac, or YubiKey](#lost-phone-mac-or-yubikey)
- [Replace a key](#replace-a-key)
- [Remove access](#remove-access)
- [Monitoring and logs](#monitoring-and-logs)
- [Troubleshooting](#troubleshooting)
- [Uninstall](#uninstall)

## Install with one command

The server needs systemd, `git`, and the OpenSSH client. On the Linux server:

```sh
curl -fsSL https://github.com/evanmroche/agent-sign/releases/latest/download/get.sh | sudo sh
```

It does these steps, and tells you about each one:

1. It finds a name for the relay, your user, and the https address. With Tailscale, it runs `tailscale serve` on a free
   port. It never replaces a service that you already serve.
2. It shows these values and asks before it installs.
3. It installs the relay, and checks that the https address works from the server.
4. It shows a code, and waits until your device is paired.
5. It shows the agents that it finds. Press Enter to connect all of them, or type `choose` to pick.
   [agents.md](agents.md) says what it writes.
6. It asks for a test commit. Approve it on your device.

**Give your agent a user of its own.** Run the command from your own account, with `--user agent`. The code on the
screen can pair any device for 10 minutes. An agent that runs as you can read your screen in `tmux`, and can replace
`sudo` in your shell. After the pairing, compare the name on the screen with the name of your device.

You can run it again at any time. It keeps the config, the pairing, and your own settings. It asks before it changes
something. To go on after a stop, you can also use `sudo agent-sign setup`.

It does not turn on banners. Until you do, keep the app open while your agent works. To get them, add one line to the config,
as in [Push through the push service](../relay/README.md#push-through-the-push-service).
It does not turn on automatic updates. `sudo agent-sign-update status` shows their state, and
[Automatic updates](../relay/README.md#automatic-updates-linux) has the steps.

Options come after `sh -s --`. For example, with your own https proxy:

```sh
curl -fsSL https://github.com/evanmroche/agent-sign/releases/latest/download/get.sh | sudo sh -s -- --url https://signer.example.com --user agent
```

| Option | What it does |
|--------|--------------|
| `--url <address>` | Uses this https address, and not Tailscale. Your proxy must send it to port 7443 of the server. |
| `--proxy-ip <address>` | The address from which your proxy calls the relay. Without it: `127.0.0.1`. |
| `--name <name>` | The name of the relay. Without it: the name of the server. |
| `--user <user>` | The user that runs your agent. Without it: the user that ran `sudo`. |
| `--yes` | Asks no question about the install. It does not open a sandbox, and does not replace your signing key. |
| `--agents <list>` | Connects only these agents, for example `claude,codex`. Without it, setup asks. With `--yes`: all. |
| `--no-pair`, `--no-connect` | Leaves out that step |

### Check the script first

The command runs a script as root. You trust GitHub, the GitHub account of this project, and its release workflow. The
script holds the hash of each download, and stops when a file differs. That does not help when somebody replaces the
script itself. To check the script before it runs:

```sh
curl -fsSLO https://github.com/evanmroche/agent-sign/releases/latest/download/get.sh
gh attestation verify get.sh --repo evanmroche/agent-sign \
  --signer-workflow evanmroche/agent-sign/.github/workflows/release.yml --source-ref refs/heads/main
less get.sh
sudo sh get.sh
```

The second command proves that the workflow `release` of this repo made the script. `gh` needs a sign-in to GitHub.

## First install

This is the long way, with each step by hand. Use it for a relay that you build yourself, or when
[one command](#install-with-one-command) does not fit your server.

You need these before you start:

- An iPhone with Face ID and iOS 17 or later, for the [app from the App Store](https://apps.apple.com/app/id6853362989).
  It is free.
- The files of the relay. [Download them](#install-from-a-download), or build them from source. With the download and
  the App Store, you build nothing, and you need no Mac.
- Only to build the apps from source: a Mac with a checkout,
  `git clone https://github.com/evanmroche/agent-sign.git`.
- A Linux server with systemd, where the agent runs, and a user for the agent. For a relay on a Mac, see
  "macOS" in [relay/README.md](../relay/README.md#macos).
- An https name for the relay that your devices can reach. Use a private network such as Tailscale.
- The IP address from which the reverse proxy calls the relay. It is `127.0.0.1` when the proxy runs on the
  same server.

Does a relay of an older version run on the server? Do "Remove an older relay" first. It is after these steps.

Do the parts in this order. Steps 1 to 7 bring you to the first approved request.

1. **Tools.** On the server, install git, the OpenSSH client, and curl: `sudo apt install git openssh-client curl`.
   - **To build the relay, and for automatic updates,** the server also needs Go. The automatic updates need
     `libnss-systemd` too. On Debian 13, Ubuntu 24.04, or newer: `sudo apt install golang-go libnss-systemd`. On an
     older system, leave out `golang-go`, and install Go from [go.dev/dl](https://go.dev/dl/).
   - **To build the apps,** install Xcode 26 or later, and XcodeGen 2.45.1 or later, on the Mac.
2. **iPhone app.** Install [Agent Sign from the App Store](https://apps.apple.com/app/id6853362989). Open the app. Its
   setup has four steps: **Make your keys**, **Connect your server**, **Choose banners**, and
   **Connect your agent**. Make the keys now.

   To build the app yourself in place of this, you need an Apple Developer account. Copy `app/build.env.example` to
   `~/.config/agent-sign/build.env`, put in your values, and run `./install.sh --phone`.
3. **Mac app, optional.** It needs macOS 14 or later. Install the [download](#agent-sign-desk), or run `./install.sh --mac` in the checkout. The
   window opens with its setup: **Make or add keys**, **Connect your server**, **Try it**, and
   **Connect your agent**. Make the keys now.
4. **Relay.** Give the server an https address, and run `install.sh`. With Tailscale on the server and on your
   devices, `tailscale serve` prints the address. When HTTPS certificates are off in your tailnet, the command shows a
   page. Turn them on there.

   **With a download,** do [Check a download](#check-a-download) and [The relay](#the-relay). Then go on with step 5.

   **From source,** build the relay on the server. For an ARM server, use `GOARCH=arm64 relay/deploy/build.sh`, also
   when you build on that server:

   ```sh
   git clone https://github.com/evanmroche/agent-sign.git
   cd agent-sign
   relay/deploy/build.sh
   sudo tailscale serve --bg --https=443 http://127.0.0.1:7443
   cd relay/dist/agent-sign-*
   sudo ./install.sh build-vm https://signer.example.com 127.0.0.1 agent
   sudo agent-sign health
   ```

   The last command prints `ok`. When it says `command not found`, as on RHEL, AlmaLinux, and Rocky Linux, `sudo` does
   not look in `/usr/local`. Use `sudo /usr/local/bin/agent-sign` and `sudo /usr/local/sbin/agent-sign-update`.

   Keep only one build in `relay/dist`. Else the `cd` line fails. Delete the older folder first.

   The four values are the name of the relay, its https address, the IP address of the proxy, and the user of
   the agent. To build on another computer, or to use Caddy, see
   [relay/README.md](../relay/README.md#install-on-a-linux-server).

5. **Check the path to the relay.** From another machine on the private network:

   ```sh
   curl -s https://signer.example.com/v1/requests
   ```

   `{"error":"unauthorized","protocol":1}` is the right answer. "Troubleshooting" explains the others.
6. **Pair.** Run `sudo agent-sign pair` on the server, once for each device. On the iPhone, scan the code or
   open the link. On the Mac, click **Pair a relay…** and paste the link. Compare the name and the address,
   then choose **Pair**. After that, the page of the relay shows its **Relay ID**. It must be the `rk` that
   `pair` printed.
7. **Connect the agent.** On the server, become the user of the agent with a new login. `install.sh` added this user
   to the group `agent-sign`, and a new group counts only after a new login. In place of the other lines below,
   `agent-sign connect` does all of this, and connects your agents too:

   ```sh
   sudo -iu agent
   echo 'export SSH_AUTH_SOCK=/run/agent-sign/agent.sock' >> ~/.profile
   . ~/.profile
   agent-sign-git-setup
   cd "$(mktemp -d)" && git init -q && git -c user.name=Test -c user.email=test@example.com commit --allow-empty -S -m "Test"
   ```

   The last line makes a signed commit in a new folder, so the first request comes to your devices. Without banners,
   keep the app open. The request waits for 60 seconds. Then restart the agent.

   `bash` does not read `~/.profile` when `~/.bash_profile` or `~/.bash_login` exists, and `zsh` reads
   `~/.zprofile`. Put the `export` line there in that case. For an agent that runs as a service, put
   `Environment=SSH_AUTH_SOCK=/run/agent-sign/agent.sock` into its unit. `ssh-add -l` lists the paired keys when all
   is well.
8. **Push.** Banners need version 1.1 of the app or later. With version 1.0, keep the app open, and go on with step 9.
   For the app from the App Store, use the
   [push service](../relay/README.md#push-through-the-push-service). For an app that you built, use
   [your own APNs key](../relay/README.md#push). Then turn on banners for this relay: in the setup, or later with
   **Turn on…** on the page of the relay.
9. **Install the public keys.** Until then, servers and GitHub do not accept what you approve. On the iPhone,
   **Install the keys** has the steps for each key. On the Mac, open a key on the page **Keys** and click
   **Copy public key**. "Where each key is trusted" lists all places.
10. **SSH access for a chosen time, optional.** Install the unlock helper and the session cap
    ([contrib/README.md](../contrib/README.md)).
11. **Second way in.** Make sure that you can reach every server without Agent Sign. See
    "A second way in".
12. **Backup and monitoring.** Set up both. See the sections below.

### Install from a download

Each release on [GitHub](https://github.com/evanmroche/agent-sign/releases) has these files. With them, you build
nothing for a first install. The updaters never use them: they build from the source that the owner signed. The iPhone
app is not one of the files. Get it from the [App Store](https://apps.apple.com/app/id6853362989).

| File | What |
|------|------|
| `agent-sign-<version>-linux-amd64.tar.gz`, `-linux-arm64` | The relay for a Linux server |
| `agent-sign-<version>-darwin-arm64.tar.gz`, `-darwin-amd64` | The relay for a Mac with Apple silicon, or with Intel |
| `agent-sign-desk-<version>-macos-arm64.zip`, `-macos-x86_64` | Agent Sign Desk for the same two kinds of Mac |
| `agent-sign-contrib-<version>.tar.gz` | The unlock helper and the session cap |
| `get.sh` | The script of [the one command](#install-with-one-command) for a Linux server |
| `SHA256SUMS` | The hash of each file |

#### Check a download

The examples use version 1.1.0 and a server with an Intel or AMD processor. Put the newest version in its place, and
use `arm64` for an ARM server. `gh` needs a sign-in to GitHub (`gh auth login`). On a Mac, use
`shasum -a 256` in place of `sha256sum`:

```sh
gh release download v1.1.0 --repo evanmroche/agent-sign --pattern '*-linux-amd64.tar.gz' --pattern SHA256SUMS
gh attestation verify agent-sign-1.1.0-linux-amd64.tar.gz --repo evanmroche/agent-sign \
  --signer-workflow evanmroche/agent-sign/.github/workflows/release.yml --source-ref refs/heads/main
sha256sum --ignore-missing -c SHA256SUMS
```

The second command proves that the workflow `release` on `main` of this repo built the file. `SHA256SUMS` alone finds
only a damaged download, because it comes from the same place. Neither one checks the signature of the owner. The
workflow checked it before the build. The updaters check it themselves.

Without `gh`, you can get the same files with `curl`. Then you check only the hash:

```sh
curl -fLO https://github.com/evanmroche/agent-sign/releases/download/v1.1.0/agent-sign-1.1.0-linux-amd64.tar.gz
curl -fLO https://github.com/evanmroche/agent-sign/releases/download/v1.1.0/SHA256SUMS
sha256sum --ignore-missing -c SHA256SUMS
```

You can also build a `.tar.gz` again on Linux. Run this in a clone, on `main`. The hash must be the same:

```sh
git worktree add --detach /tmp/release v1.1.0
.github/scripts/release-build.sh relay-linux-amd64 /tmp/release 1.1.0 /tmp/again
sha256sum /tmp/again/*
```

#### The relay

Unpack the file, and run `install.sh` in its folder. On Linux, use the values of step 4 above. With Tailscale, the
https address is `https://<machine>.<tailnet>.ts.net`, and the IP address of the proxy is `127.0.0.1`:

```sh
tar -xzf agent-sign-1.1.0-linux-amd64.tar.gz
cd agent-sign-1.1.0-linux-amd64
sudo tailscale serve --bg --https=443 http://127.0.0.1:7443
sudo ./install.sh build-vm https://signer.example.com 127.0.0.1 agent
sudo agent-sign health
```

The last command prints `ok`.

On a Mac, name the folder, or the script looks for the source: `./install.sh --from . <phone URL>`. The automatic
updates of a Linux relay need git and Go on the server, also after an install from a download.

#### Agent Sign Desk

```sh
mkdir -p ~/Applications
ditto -x -k agent-sign-desk-1.1.0-macos-arm64.zip ~/Applications
open ~/Applications/"Agent Sign Desk.app"
```

- **The app has no Developer ID, and Apple did not notarize it.** After a download with a browser, macOS blocks it.
  To open it, use **Open Anyway** in the system settings, under **Privacy & Security**. Check the download first.
  `gh release download` does not set the mark that makes macOS block the app.
- **It makes keys, pairs, and approves,** like an app from source. It does not update itself, start at login, or
  add the command `agent-sign-desk`.
- **For these,** run `./install.sh --mac` in a clone later. It replaces the app in `~/Applications`, and keeps the
  keys and the pairings.

### Remove an older relay

A relay from before the first release with a version number has other names for its files and its unit. It cannot
update to this version, and both use port 7443. So `install.sh` stops and changes nothing while the old relay
runs. Before you begin, make sure that you have a second way in.

1. As each user that ran its git setup, run that old script again with `--undo`. Take the old `SSH_AUTH_SOCK` line out of
   `~/.profile`.
2. Find the old relay and its unit. The first command shows the program and its pid. The first line of the second one
   shows the unit. The third one shows the timer of its updater, if it has one:

   ```sh
   sudo ss -ltnp 'sport = :7443'
   systemctl status <pid>
   systemctl list-timers --all
   ```

3. Stop both, and keep them off after a restart: `sudo systemctl disable --now <unit> <timer>`.
4. Do "First install". Pair each device again.
5. With SSH certificates: install the unlock helper and the session cap again from
   [contrib/README.md](../contrib/README.md). Replace the old `cert-authority` line on each server, because the name in
   `principals=` is different now. Disable the timer of the old session cap.
6. When the new relay works, delete the old unit files, programs, config, and state. The old state holds the key of the
   old relay. Remove the old relay and the old public keys in every place in "Where each key is trusted".

On a Mac, first turn off its route for ssh and git with its own script (`off`), and undo its git setup. Then
`lsof -nP -iTCP:7443 -sTCP:LISTEN` finds the old relay, and `launchctl list` shows its
LaunchAgent. Stop it with `launchctl bootout gui/$(id -u)/<label>`, and delete its file in `~/Library/LaunchAgents`.

## Update

The relays go first, then the desk, then the iPhone. A new relay works with the apps of the release
before it. Read [CHANGELOG.md](../CHANGELOG.md) before each update.

### Everything, from the desk

Agent Sign Desk keeps each relay, itself, and an iPhone app that you build on the same release:

| Command | What it does |
|---|---|
| `agent-sign-desk update` | Shows one line for the system, and one row for each part |
| `agent-sign-desk update now` | Looks for a release, and updates every part |
| `agent-sign-desk update retry <part>` | Tries one part again: the name of a relay, `desk`, or `iphone` |

- The desk must run. When it does not, it takes the request at its next start.
- Two switches are in the settings of the desk, under **General**, **Updates**. With **Check for updates
  automatically**, the desk looks for a release each 6 hours. It is on by default. When it is off, only
  **Check now** and `update now` contact the source.
- With **Install updates automatically**, the desk updates every part by itself. It is off by default.
- When it is off, the desk builds its own next version in advance. The menu bar icon then shows a small sign,
  and the menu has **Install update** with the version. A click replaces the app at once and updates the other
  parts. The relays build on their own machine, so they take some minutes.
- The page **Updates** in the window shows the same state. **Update everything** there does the same as
  `update now`, and **Try again** in a row does the same as `update retry <part>`.
- An open request, an open card, or a key change goes first.

What each part needs once:

| Part | What it needs |
|------|---------------|
| Linux relay | Automatic updates on: `sudo agent-sign-update enable <commit>` on that server ([relay/README.md](../relay/README.md#automatic-updates-linux)). The desk shows the command. |
| Relay on this Mac | Go, the LaunchAgent, and a local URL: `agent-sign-desk local <relay> http://127.0.0.1:7443` |
| Desk | An install with `./install.sh --mac` |
| iPhone, from the App Store | Nothing. The App Store updates the app, and the desk does not. The row of the iPhone can ask for Xcode or for build settings. You do not need them. |
| iPhone, from Xcode | Xcode, XcodeGen, an Apple Development identity, and `AGENT_SIGN_DEVICE` in `build.env`. The iPhone must be connected and unlocked. |
| iPhone, from TestFlight | See "The iPhone app through TestFlight" |

How it goes on after a problem:

| What you see | What happens next |
|--------------|-------------------|
| A part is away, or a step failed | The desk tries again after 5 minutes, then twice as long each time, up to 6 hours |
| A relay did not keep the release, or refused it | The desk does not ask again for that release. Read the reason, then run `enable` with the commit on that server. |
| The relay on this Mac went back | It stays on the old release until you use `update retry`, or until a newer release |
| `Asked to check for the update` after a retry | A relay starts its updater at most once in 10 minutes. The row can stay for up to 11 minutes. |
| `Checking for a newer release` | The relay runs a commit that the desk does not know yet |
| `has a development build` | The desk does not replace a build that you made by hand. `update retry` replaces it. |
| `cannot read the state of its updater` | Run `sudo agent-sign-update now` on that server. The check writes the state again. |
| `The battery is at N%` | The desk builds no iPhone app on battery below 30% |

The iPhone app from Xcode stops when its provisioning profile ends. The desk builds it again 14 days
before that. For a profile of a free account, it does so after half of its life. The built app waits in
`~/.config/agent-sign/desk/iphone` until the iPhone is there.

### By hand

| Part | How |
|------|-----|
| Linux relay | Build the bundle from the release commit, or [download it](#install-from-a-download). Copy it, and run the same `install.sh` command as before. It keeps the config, the relay's key, and the pairing. |
| Linux relay with automatic updates on | `sudo agent-sign-update now` |
| Mac relay | `git pull --ff-only && ./install.sh --relay` in the clone |
| Desk | `git pull --ff-only && ./install.sh --mac` in the clone |
| iPhone app, from the App Store | Tap **Update** on its [page in the App Store](https://apps.apple.com/app/id6853362989). Then open the app once. |
| iPhone app, from source | `git pull --ff-only && ./install.sh --phone` in the clone |

The app from the App Store and an app that you build are two different apps, because their bundle IDs differ. One does
not update the other, and each has its own keys. To change from one to the other, pair the new app as a new device, and
install its public keys. Both use the same device name at first, so unpair the old app before you pair the new one.

Check each relay (with no `sudo` on a Mac):

| Command | What it must show |
|---|---|
| `agent-sign version` | The new release and commit |
| `sudo agent-sign health` | `ok` |
| `sudo agent-sign devices` | The same devices and keys as before |

Then make a request. With banners on, lock the phone first: the notification must come. **Approve** must work.

### What gets installed

The updaters build from source, and never use the files on GitHub Releases. They look only at the newest commit of
the branch. All of these must be true:

- Its subject starts with `Agent Sign release: ` and has text after it.
- It follows the installed commit. When the branch was rewritten, the check fails.
- A key in the pinned `allowed_signers` signed it with SSH. The updaters never use the file of the
  clone for this.
- No later commit removed that key. So a revoked key cannot sign a release.
  A merged branch that started before you added the key, and that changed `allowed_signers` itself, also counts as such
  a removal. Then sign the release with an older key.

A signed newest commit with another subject is `not a release`. That is no error. It hides an older
release below it, so keep the release as the newest commit until every part has it. An unsigned newest
commit is a failed check.

So a release installs every change since the last release, as root on each relay. The commits below it can
have no signature. They can come from other people. Before you sign a release, list
them with `allowed-signers.sh --since-release`. Take the script from a commit that you trust, as step 4 of
"Make a release" in [CONTRIBUTING.md](../CONTRIBUTING.md#make-a-release) says. It lists each commit that has no
signature by a key that is in `allowed_signers` at the last release and also now. It also lists the changed files,
and each change of `allowed_signers`.

After an install, the `allowed_signers` of the release becomes the pinned file. So the keys change only
through a release that a trusted key signed, or by your hand (see "Replace a key").

Whoever controls the remote can hold updates back, and can offer any newer release that you signed.
Protect `main` against force pushes. [CONTRIBUTING.md](../CONTRIBUTING.md#make-a-release) has the steps
to make a release.

### The session cap and the unlock helper

No updater touches these scripts. Install them again after a release that changes `contrib/`.

1. On each SSH server, from the `contrib` folder of the release:

   ```sh
   sudo install -m 0755 host/agent-sign-session-cap /usr/local/sbin/
   sudo install -m 0644 host/agent-sign-session-cap.service host/agent-sign-session-cap.timer /etc/systemd/system/
   sudo systemctl daemon-reload
   sudo agent-sign-session-cap --dry-run
   ```

   The last command must exit with 0 and print no warning.
2. On the relay machine, install `vm/agent-sign-unlock`, `vm/agent-sign-lock`, and
   `vm/50-agent-sign.conf` again. Keep your own `HostName`, `User`, and `Port` in the stanza.
3. Test: `agent-sign-unlock`, then `ssh server true`, then `agent-sign-lock`.

## The iPhone app through TestFlight

This is for an app that you build with your own Apple Developer account. For the app from the App Store, you need none
of it. The desk can send the app to TestFlight in place of an install with a cable. The upload is always yours:
it needs your key, and Touch ID for each upload. Only **Send without asking** in the settings turns Touch ID off,
see [Know this](#know-this). No command submits the app to the App Store.

### Set it up

1. On the Mac, install Xcode 26 or later. Make an Apple Distribution certificate, three App Store
   provisioning profiles (the app, `.service`, and `.content`), and an app record in App Store Connect. The app ID
   needs the capability **Declared Age Range**.
2. Put the three profiles, the app's number, `AGENT_SIGN_PRIVACY_URL`, and `AGENT_SIGN_SUPPORT_URL` in
   `~/.config/agent-sign/build.env`. The keys are in
   [app/README.md](../app/README.md#build-and-install-on-the-mac).
3. Make an API key in App Store Connect and download the `.p8` file. In the settings of the desk, open
   **iPhone app**, choose **TestFlight**, and click **Add…** beside **Upload key**. Or run at a terminal.
   The first command asks for the issuer ID:

   ```sh
   agent-sign-desk phone key AuthKey_ABC123DEFG.p8
   agent-sign-desk phone channel testflight
   ```

   The desk seals the key with the Mac's Secure Enclave. Then delete the `.p8` file.
4. Check that the relay can use Apple's production push. See "Push" in
   [relay/README.md](../relay/README.md#push).

### Send a release

1. Run `agent-sign-desk update now`. The desk builds and checks the app, and keeps it. This sends
   nothing. The clone needs its whole history, because the number of commits is the build number.
2. When the iPhone row says that the build is ready, click **Send to TestFlight…** and confirm with
   Touch ID. `agent-sign-desk phone upload` does the same. The desk must run.
3. When the row says that the build is in TestFlight, open TestFlight on the iPhone and tap **Update**.
4. Open Agent Sign once. Each relay then gets the new push address and the notification key. The first
   time, no banner comes before that.

**The first time, install over the app from Xcode. Never delete that app.** Its pairings and trusted hosts
go with it, and its keys can go too.

`agent-sign-desk phone` shows the channel, the key, and the state. `phone channel xcode` goes back to the
install with a cable.

### Know this

- A TestFlight build works for 90 days. The desk builds the same release again with a new number 14 days
  before the end. You then send it as above.
- After an upload, iOS picks the time of the install, also while a request is open.
- **Send without asking** in the settings sends each release with no click. A program that runs as you on
  the Mac could then also use the key. Only the window can turn it on, after Touch ID. A new key turns it off.
- The desk can ask Apple about a build for 20 minutes after the upload. After that, the row says
  `Sent to Apple`. Open TestFlight to see the build.
- **A lost or old upload key:** run `agent-sign-desk phone key --remove`, and revoke the key in App Store
  Connect. Then add a new one.
- The setting is in `~/.config/agent-sign/desk/phone-delivery.json`. When the desk cannot read the file, no
  iPhone step starts. Correct it, or delete it to go back to Xcode.
- The desk warns 30 days before the certificate or a profile ends. Renew it, and install it on the Mac.
- After `Apple did not finish its check in 24 hours`, `update retry iphone` asks Apple once more. Then the
  desk builds the release again with the next number.

## Go back to an earlier release

| Part | How |
|------|-----|
| Linux relay, after `install.sh` | `sudo ./install.sh --rollback` in the bundle folder |
| Linux relay, after an automatic update | `sudo agent-sign-update rollback`. It skips that release and waits for a newer one. |
| Mac relay | Check out the earlier commit and run `./install.sh --relay` |
| Desk | Check out the earlier commit and run `./install.sh --mac`. After an update that the desk installed itself, it goes back alone when the new app crashes 3 times at its start. The pinned keys stay as they are. |
| iPhone app | Check out the earlier commit and run `./install.sh --phone`. In TestFlight, install the earlier build. Then open the app once. The App Store has only its newest version. |

- With automatic updates on, the next check can install the newest release again after a manual
  rollback. Run `sudo agent-sign-update disable` first.
- Automatic updates never install a version that is lower than the installed one. The check then fails, and names both
  versions. So a mirror that is behind cannot undo an install by hand.
- On the Mac, a way back to 1.1.0 or earlier runs the old script, which pins the old keys. After it, delete the line of each
  key that a later release removed from `~/.config/agent-sign/desk/allowed_signers`. Delete the file `allowed_signers.release`
  there too. Else a newer version takes the keys that it added for keys that you deleted.
- `agent-sign-update rollback` can go back only when the last update was an automatic one. After
  `install.sh`, use `install.sh --rollback`.
- A relay stops with `unknown field` when its config has a field that is newer than the relay. So add a
  new field only after the new relay runs well, and take it out before you go back.
- When an update fails for that reason, the updater's own rollback fails too. `agent-sign-update status`
  then says `The roll back had a problem too.` Remove the field. Then run
  `sudo systemctl reset-failed agent-sign && sudo systemctl restart agent-sign`.

## Backup and restore

### What to back up

| What | Linux | macOS |
|------|-------|-------|
| The relay's identity and devices | `/var/lib/agent-sign/relay.key` and `pairing.json`, always together | the same files in `~/.local/state/agent-sign/` |
| The config | `/etc/agent-sign/` | `~/.config/agent-sign/config.json` |
| The APNs key | `/etc/agent-sign/apns.p8`, and `apns-sandbox.p8` if you have it | `~/.config/agent-sign/apns.p8` |

**The backup is a secret.** Whoever has `relay.key` can act as your relay. Whoever has `apns.p8` can
send notifications to your app. `pairing.json` holds the keys that seal the notifications. None of them
can sign a login or a commit.

You cannot back up the signing keys. They exist only in the iPhone, the Mac, or the YubiKey. That is
why you need a second device or a second way in.

Make the backup while the relay runs, on Linux:

```sh
sudo sh -c 'umask 077; tar -C / -czf /root/agent-sign-backup.tgz --exclude=etc/agent-sign/update etc/agent-sign var/lib/agent-sign'
```

On a Mac:

```sh
(umask 077; tar -C ~ -czf ~/agent-sign-backup.tgz .config/agent-sign/config.json .local/state/agent-sign/relay.key .local/state/agent-sign/pairing.json)
```

Add `.config/agent-sign/apns.p8` on a Mac with push. Move the file to an encrypted place and delete the
copy on the machine. Make a new backup after you pair or unpair a device, and after a key change.

### Restore on a Linux server

1. Stop the old relay, if it still runs. Two relays with one identity confuse the devices.
2. Unpack the backup on the new server, then install the relay. `install.sh` keeps the config, and
   systemd gives the files to the right user:

   ```sh
   sudo tar -C / -xzpf agent-sign-backup.tgz
   sudo ./install.sh build-vm https://signer.example.com 10.0.0.2 agent
   ```

3. Point the relay's https name at the new server.
4. Check it: `sudo agent-sign health`, then `sudo agent-sign devices`.
   When you have `/etc/agent-sign/apns-sandbox.p8`, first do steps 2 and 4 of "A second key for the sandbox" in
   [relay/README.md](../relay/README.md#a-second-key-for-the-sandbox). The backup does not have that file of the unit.
5. **Compare the list with the devices that you have now.** A device that you unpaired after the
   backup is back. Unpair it again.
6. On each device, send the keys again, because a key change after the backup is lost. On the
   iPhone: open the relay, then **Send keys again**. On the desk: `agent-sign-desk key sync`.
7. Turn automatic updates on again, if you use them.

### Restore on a Mac

Unpack the backup in your home folder, run `./install.sh --relay`, and do steps 3 to 6 above.

### relay.key is lost and there is no backup

The relay does not start, and the journal says that `relay.key` is missing. A new key is a new
identity, so each device must pair again:

```sh
sudo systemctl stop agent-sign
sudo rm /var/lib/agent-sign/pairing.json
sudo systemctl start agent-sign
```

On each device, remove the old relay first. On the iPhone, open the relay and tap **Remove** with its name.
On the Mac, open it on the page **Relays** and click **Remove…**. Then run `sudo agent-sign pair` and open
the link. The signing keys stay the same, so you change nothing on servers or GitHub.

## A second way in

Agent Sign can fail: a broken phone, a dead relay, no internet. Do not let it be the only way to your
servers.

- Keep one more login for each server that does not use Agent Sign. Examples are a second hardware key,
  or the console of your hosting provider.
- Do not store that key on a machine where agents run.
- Pair a second device (the iPhone and a Mac), and install the public keys of both.
- For git, keep at least two signing keys in `allowed_signers`. Then one lost key does not block
  your releases.
- Test the second way in after each change, and at least twice a year.

## Where each key is trusted

A pairing gives the relay a device's public keys. It gives no access by itself. Access comes from
the places in this table, so these are the places to change when a key is lost or new.

| Key | Places |
|-----|--------|
| `login`, `login-<label>`, `mac-login`, `yk-login` | `authorized_keys` on each server, or `/etc/ssh/agent-sign_authorized_keys`. GitHub, "Authentication keys". `LOGIN_FP_FILE` of the session cap. |
| `git`, `git-<label>`, `mac-git`, `yk-git` | GitHub, "Signing keys". The `allowed_signers` file of each repo that has one. `user.signingkey` in git configs (`agent-sign-git-setup` writes it). |
| `ssh-ca`, `ssh-ca-<label>`, `yk-ca` | The `cert-authority` line in `authorized_keys`, or in `/etc/ssh/agent-sign_authorized_keys`. The fingerprint in `/etc/agent-sign/ca.fp`. |
| Any `yk-` key | Look in all of these places. One YubiKey key can sign both logins and commits. |

A server can have such a line in more than one file. This command shows the files with a `cert-authority` line. To find
a login key, put a part of its public key in the place of `cert-authority`:

```sh
sudo sh -c 'grep -rns cert-authority /root/.ssh /home/*/.ssh /etc/ssh'
```

`ssh` offers the keys of the relay in order. The first key that the server accepts and a device approves logs in. On
GitHub, that key also picks the account. When a host must get one certain key, put its public key from `ssh-add -L` in a
file. Then name that file in `~/.ssh/config`:

```
Host github.com
  IdentitiesOnly yes
  IdentityFile ~/.ssh/github-work.pub
```

Do the same when a login fails with `Too many authentication failures`. While you use the Mac, its login keys come first.
A server that accepts only an iPhone key can then reach its limit before `ssh` offers that key. If the
server accepts keys of both devices, add one `IdentityFile` line for each key.

For this repo, the updaters hold a pinned copy of `allowed_signers`. It is in
`/etc/agent-sign/update/allowed_signers` on a Linux relay, and in
`~/.config/agent-sign/desk/allowed_signers` on the Mac.

## Lost phone, Mac, or YubiKey

Do the steps in this order. The first steps stop the most.

1. **Take away its trust.** Remove its keys from every place in the table above. Do this first: a YubiKey and a key of
   a Mac can sign without a relay, so an unpair does not stop a thief who has them.
2. **Unpair the device on each relay.** Its requests fail at once, and the relay refuses its calls:

   ```sh
   sudo agent-sign devices
   sudo agent-sign unpair "iPhone"
   ```

   When the command says that it could not save, free disk space and run it again.
3. **End open sessions.** Removing the keys stops new logins at once. It does not end an open connection. On each
   server, list the sessions and end them:

   ```sh
   sudo ss -tnp state established '( sport = :22 )'
   sudo kill <pid>
   ```

   Leave out your own session. `kill` ends the connection, but commands of the session can go on. To end everything of a user
   that is not root and not you, run `sudo pkill -KILL -u <user>`. For root, look at `ps -ef`, or restart the server.

   Look at each address, not only at the one of the relay machine. A thief can log in from another place.

   A certificate that a relay gave out ends after about 8 hours at most. Whoever has a YubiKey with `yk-ca` and its PIN
   can make one with any end time. Only the removal of the `cert-authority` line stops such a certificate.
4. **Look for signs of use.** Read the journal of the relay for requests that you did not make. A YubiKey or a Mac key
   that signed without a relay is not in it, so also read the log of sshd on each server.
5. **When one of its keys signs Agent Sign releases,** do "Revoke at once" in
   [A key that signs Agent Sign releases](#a-key-that-signs-agent-sign-releases) too.

Then do the part for the device. After that, on each machine with git, run `agent-sign-git-setup` again. It takes
the git keys of the devices that are left, and one device is enough. On a Mac, also make `agent.env` again, if you
use it. For SSH access, make sure that `CA_KEY` in `/etc/agent-sign/unlock.conf` does not name a lost key.

**iPhone.** Mark it as lost in Apple's Find My, and erase it. The signing keys need your face for
each use, and they do not leave the phone. A new iPhone has new keys, also after a restore from a
backup:

1. Install the app and create the keys.
2. Make sure that you unpaired the old phone. When both have the same name, the relay else answers
   `device name iPhone is taken by another device`.
3. Pair each relay, and install the new public keys.

**Mac.** Unpair `mac-desk` and remove the `mac-` keys. When a relay ran on that Mac, its `relay.key`
is lost too. Remove that relay on every device. When a YubiKey was in the Mac, do its part below too.

When you built or sent the iPhone app on that Mac, a thief can replace the app on your phone. Revoke the upload key in
App Store Connect. Revoke the certificates of that Mac in your Apple Developer account. Change the password of
the Apple Account that its Xcode used.

Copies of `~/.config/agent-sign/desk` do not work on
another Mac, because its keys load only in the Secure Enclave of the old one. Migration Assistant and a
restore from a backup make such a copy. So on the new Mac, in this order:

1. Stop the desk, and move the copy away:

   ```sh
   launchctl bootout "gui/$(id -u)/agent-sign.desk" 2>/dev/null
   [ ! -e ~/.config/agent-sign/desk ] || mv ~/.config/agent-sign/desk ~/.config/agent-sign/desk.old-mac
   ```

2. Run `./install.sh --mac` in the clone. Do this after step 1, because it writes files into the new folder.
3. Pair the new Mac as a new device, and install the new public keys.
4. Name your trusted hosts again.

**YubiKey.** Remove the `yk-` keys from every place. Then remove them from the desk:

```sh
agent-sign-desk key remove yk-git --confirm yk-git
```

Do the same for `yk-login` and `yk-ca`. The desk does not remove its last key while a relay is
paired. In that case, make a Mac key first (`agent-sign-desk key new git`).

**The relay machine, when somebody else had root on it.** That person had `relay.key` and could read
each request. They could not sign without your approval. But they could take what you approved: an open connection, or
a certificate for a key of their own. A stop of the relay does not end these. So do this in order:

1. Turn the old machine off, or take it off the network.
2. On each server, delete the `cert-authority` line. Then end every session from that machine, as in step 3 above. Put the
   line back after 8 hours and 5 minutes. No certificate from before is valid then. To use it sooner, give the new relay
   another name, and put that name in `principals=`.
3. Remove what your approvals gave: check `authorized_keys`, cron, and units on the servers that agents used.
4. Build a new machine, and do not restore `relay.key`. Remove the relay on each device, and pair again. Make a new
   APNs key too.

## Replace a key

Replace a key when it is lost, after a change of your Face ID enrolment, or when you change devices.

### With both keys valid for a time

This is the safe way, and it needs no gap. A label makes a second key of the same kind.

1. Make the new key. On the iPhone: **New key…**, then the kind and a label, for example `2027`. The
   key is `git-2027`. On the desk: **New Mac key…**, or `agent-sign-desk key new git 2027`.
2. Add its public key to every place in "Where each key is trusted".
3. Use it. For git, set `user.signingkey`, because `agent-sign-git-setup` takes no key with a label.
   For a key of the Mac, the comment is `mac-se-mac-git-2027`:

   ```sh
   comment=iphone-agent-sign-git-2027
   key=~/.local/state/agent-sign/git-2027.pub
   SSH_AUTH_SOCK=/run/agent-sign/agent.sock ssh-add -L | grep " $comment\$" > "$key" &&
     git config --global user.signingkey "$key"
   ```

   When it changes nothing, the relay does not have the key: `ssh-add -L` shows the names.

   When `git config agent-sign.prefer` prints a list, it wins over `user.signingkey`. Then put the new name in the
   place of the old one, for example `git config --global agent-sign.prefer yk-git,mac-git,git-2027`. The name of the new
   key of the Mac is `mac-git-2027`.

   For certificates, set `CA_KEY=ssh-ca-2027` in `/etc/agent-sign/unlock.conf`.
4. Test it.
5. Remove the old key from every place, then delete it on the device.

### All keys of the iPhone at once

A new Face ID enrolment makes the signing keys unusable. **Replace all keys…** in the settings makes new keys with
the same names, and then destroys the old ones. The relays get the new public keys at once. Servers and
GitHub do not.

1. Open the settings, tap **Replace all keys…**, and type `replace`.
2. Install the new public keys in every place. Until then, the phone cannot log in anywhere. **Install the
   keys** on the first screen has the steps.
3. On each machine with git, run `agent-sign-git-setup` again. On a Mac, also make `agent.env` again,
   if you use it.

### A key that signs Agent Sign releases

The updaters trust a new key only after a release that an old key signed.

**Add a key:** add its line to `allowed_signers`, and make a release that an old key signs. After
the update, the new key counts. Keep the old key in the file until every relay and desk has that
release.

**Revoke a key:** delete its line, and make a release that a key that stays signs. Do not use
`valid-before`, because the signer chooses the commit date.

**Revoke at once,** when somebody else can have the key. Do this on each Linux relay:

1. Turn the updates off, and stop an update that runs. In version 1.1.0 and earlier, `disable` alone does not stop it:

   ```sh
   sudo agent-sign-update disable
   sudo systemctl stop agent-sign-update-request.service agent-sign-update.service
   ```

2. Delete each line of the key from `/etc/agent-sign/update/allowed_signers`. Another edit of the line lasts only until the next
   release.
3. Find out if a release of somebody else ran. A release that was rolled back also ran as root:

   ```sh
   sudo agent-sign-update status
   sudo journalctl -u agent-sign-update.service | grep 'update: install'
   ```

   Look at each commit in `Installed commit`, `Last check`, and `Skipped`, and in the journal. Did you not sign one of
   them? Then somebody else had root there. Such a release can also change what these commands say, so when in doubt, treat
   the machine as taken over. Do "The relay machine, when somebody else had root on it" in
   [Lost phone, Mac, or YubiKey](#lost-phone-mac-or-yubikey).

On the Mac:

1. In the settings of the desk, turn off **Check for updates automatically**. This turns off the installs too.
   **Install updates automatically** alone is not enough: the desk builds and starts a new release before you click.
2. Delete the line of the key from `~/.config/agent-sign/desk/allowed_signers`. No new build and no install of its
   releases starts after that.
3. Quit the desk and restart the Mac, also when you see no update. The desk can build a release in the background, and a
   script of an update can go on after you quit the desk.
4. Find out if a release of somebody else ran. The desk writes a line with the commit before it runs anything of a release:

   ```sh
   grep 'update: extracted' ~/Library/Logs/agent-sign-desk.log
   ```

   Did you not sign one of these commits? Then code of somebody else ran as you on this Mac. Such code can also change the
   log, and the desk cuts a long one. So when in doubt, treat the Mac as taken over.

Then make the change last. Delete the line from `allowed_signers` in the repo too, and make a release that a key that stays
signs. In version 1.1.0 and earlier, a release that still has the line makes each part trust the key again. A later version
keeps a key out that you deleted by hand.

An updater remembers a signed change that removed a key. When you then rewrite `main` without that change, it refuses the
branch. On a relay, run `sudo agent-sign-update enable <commit>` with a commit that you trust. On the Mac, check out such a
commit and run `./install.sh --mac --repin`.

After that release, turn the updates on again with `sudo agent-sign-update enable <commit>`. Use the commit of that
release. `enable` trusts each key in the `allowed_signers` of its commit, so never use an older one.

**All old keys are gone:** pin again by hand, for a commit that you trust and that the new key
signed:

- On each Linux relay, run `sudo agent-sign-update enable <commit>`.
- On the Mac, check out that commit, and run `./install.sh --mac --repin`.

### The APNs key

Make a new key in your Apple account, put it in place of `apns.p8`, change `key_id` in the config,
and restart the relay. When push works, revoke the old key. A new key can cover the sandbox or
production only: see "Push" in [relay/README.md](../relay/README.md#push).

### The relay's name

Avoid a rename. The name is in the certificate principal and in the key ID. After a rename, change
`principals=` in each `cert-authority` line and `RELAY_NAME` in `session-cap.conf`. Then pair each
device again. `agent-sign health` lists the devices that still have the old name.

## Remove access

| To stop | Do this |
|---------|---------|
| One window now | On the server, do the next row. Put the line back after the end time of the certificate. `agent-sign-lock` on the relay machine is not enough: it closes the shared connection of one host, and does not cancel the certificate. |
| All certificate logins to a server | Delete the `cert-authority` line there, then end the open sessions: step 3 of [Lost phone, Mac, or YubiKey](#lost-phone-mac-or-yubikey) |
| One device | `sudo agent-sign unpair <device>`, then remove its keys |
| Every device on a relay | `sudo agent-sign unpair` |
| One user of the relay's machine | `sudo gpasswd -d <user> agent-sign`, then `sudo loginctl disable-linger <user>` and `sudo pkill -KILL -u <user>`. A session or a program that still runs keeps the group. Then look for files that keep it too, see below. |
| Everything from one relay | `sudo systemctl disable --now agent-sign` stops new requests. Open sessions and certificates stay, so also do the row "All certificate logins to a server". |
| Updates | `sudo agent-sign-update disable`, then `sudo systemctl stop agent-sign-update-request.service agent-sign-update.service`. In the settings of the desk, turn off **Check for updates automatically**. |

A user of the group can make a program that keeps the group after you remove the user. This command finds such
programs on one file system. Run it for `/`, and for each other file system that the user can write to, such as
`/home`. Delete what it finds:

```sh
sudo find / -xdev -type f -group agent-sign -perm -2000
```

An unpair on the relay does not remove the relay from the device. **Remove** on the page of the relay does
both, on the iPhone and on the Mac. `agent-sign-desk forget <relay>` does the same. When the relay does not
answer, the device shows the command to run there.

**After a window with root rights,** a session can have given itself lasting access. No time limit
takes that away. Check `authorized_keys`, cron, and systemd units on the server. Use a target user
with no root rights where you can.

**After a window with a normal account,** check `authorized_keys` and `authorized_keys2` in its `~/.ssh`. A session can have
added its own key. This is not necessary when sshd reads the keys of this account only from a file of root, see
[contrib/README.md](../contrib/README.md#on-the-server).

## Monitoring and logs

### Health

`agent-sign health` prints `ok` and exits 0, or prints one line for each problem and exits 1. It finds
these problems:

- The relay does not run.
- An APNs key does not load: `push is off`, `push is off for builds from Xcode`, or `push is off for
  builds from TestFlight and the App Store`.
- The last push to a device failed, or Apple refused its token.
- `no banners for "<device>": the app has not sent its address`. Open the app, and turn on banners for this relay.
  This line comes only for an app from TestFlight or the App Store. For an app from Xcode, `health` prints `ok`
  also with banners off.
- `banners for "<device>" end at <time>`. The relay sends banners through the push service, and its ticket ends in
  14 days or less. Open the app on the device. It then sends a new ticket. The banners say it too.
- `the push service does not answer since <time>`. Check the host in `push_gateway`, the DNS, and the firewall.
- `push to device "<device>" is off since <time>`. Open the app on the device.
- `"<device>" runs a build from Xcode, and this relay has no sandbox key`.
- `pairing.json` does not hold the last change.
- The relay was renamed after a device paired.
- A config value that the app refuses.

It does not see the proxy, the https certificate, or your private network. Test those with the
`curl` command in "First install". A restart clears the push results, except for a token that Apple
refused.

`push_gateway` in the config sends the banners through the push service of the app's publisher.
[relay/README.md](../relay/README.md#push-through-the-push-service) has the steps.

- Update the relay before you add the line. Remove the line before a rollback: an older relay does not start with it.
- When you add the line, the relay deletes the push addresses that it has. The app then asks each owner once, the next
  time it is open.

This example checks the relay each hour and sends an ntfy message. Put your own topic in the script.
Only root can read the script, and `curl` gets the URL on its input, because the URL can be a secret:

```sh
sudo install -m 0700 /dev/null /usr/local/sbin/agent-sign-health-alert
sudo tee /usr/local/sbin/agent-sign-health-alert >/dev/null <<'SCRIPT'
#!/bin/sh
/usr/local/bin/agent-sign health && exit 0
curl -sf -m 10 -d "Agent Sign on $(hostname): run agent-sign health" -K - >/dev/null <<'URL'
url = "https://ntfy.example.com/my-topic"
URL
exit 1
SCRIPT
sudo tee /etc/systemd/system/agent-sign-health.service >/dev/null <<'UNIT'
[Unit]
Description=Check the Agent Sign relay

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/agent-sign-health-alert
UNIT
sudo tee /etc/systemd/system/agent-sign-health.timer >/dev/null <<'UNIT'
[Unit]
Description=Check the Agent Sign relay each hour

[Timer]
OnBootSec=5min
OnUnitActiveSec=1h

[Install]
WantedBy=timers.target
UNIT
sudo systemctl daemon-reload
sudo systemctl enable --now agent-sign-health.timer
```

Set `ntfy_url` in the relay's config too. The relay then sends a message at once for too many
requests and for push that fails. Set `NTFY_URL` in `session-cap.conf` for the server side. With
an older install, run `sudo chmod 0600 /etc/agent-sign/session-cap.conf` first: other users could read it.

### Look at these each month

1. `sudo agent-sign-update status` on each relay: a warning, a skipped commit, or an old last check.
2. `sudo agent-sign devices`: only devices that you know.
3. `agent-sign-desk update` on the Mac: every part is up to date, and the iPhone app does not stop soon.
   An app from Xcode lasts one year with a paid account. A TestFlight build lasts 90 days.
4. The clocks. The relay refuses a device whose clock differs by more than 2 minutes. Run
   `timedatectl` on the server.
5. The backup: it is newer than your last pairing.

### Logs

| Part | Where |
|------|-------|
| Relay, Linux | `sudo journalctl -u agent-sign` |
| Relay updates, Linux | `sudo journalctl -u agent-sign-update` |
| Relay, Mac | `~/Library/Logs/agent-sign.log` |
| Desk | `~/Library/Logs/agent-sign-desk.log`. Update lines start with `update:`. |
| Session cap | `sudo journalctl -u agent-sign-session-cap` |
| iPhone | **History** in the app |
| Mac | The page **History** in the window |

The relay writes one line for each request, and never the data:

```
request id=<id> key=login device="iPhone" user=agent uid=1001 pid=4123 exe="" result=approved ms=6120
```

Other lines to know:

| Line | Meaning |
|------|---------|
| `result=refused(<reason>)` | The relay made no request, and no device was asked |
| `result=failed(client went away)` | The program that asked stopped before the answer |
| `approved, but the client did not get the reply` | You approved, but the program had gone |
| `http refused: <reason> from=...` | A call was refused. At most one line a minute for each reason. |
| `answer refused: id=...` | A device sent a signature or certificate that the relay does not accept |
| `push id=...` | A push failed, with the reason |
| `agent: left out N more lines for uid=U` | One user caused too many lines |

On a Mac, the install scripts cut a log over 5 MB to its last 1 MB. The relay and the desk do the same at
each start. Nothing cuts a log while its program runs.

## Troubleshooting

Start with `sudo agent-sign health` and `sudo journalctl -u agent-sign -n 50`.

### The relay

| Symptom | Cause and fix |
|---------|---------------|
| `cannot reach the daemon: ... permission denied` | Run the command with `sudo` |
| `cannot reach the daemon: ... no such file or directory` | The relay does not run. The journal says why. After a fix: `sudo systemctl reset-failed agent-sign && sudo systemctl restart agent-sign`. |
| `timeout_seconds is N. It must be from 10 to 70` | Change it in the config, then restart |
| `unknown field` | A typo in `config.json` |
| `relay.key is missing, but ... has paired devices` | See "Backup and restore" |
| `another agent-sign is running: it holds ...` | A second relay uses the same folder. Stop one of them. |
| `belongs to the user with uid N. Run serve as that user` | You ran `serve` by hand as another user. Use the unit: `sudo systemctl restart agent-sign`. |
| `status=243/CREDENTIALS` in the journal | `/etc/agent-sign/apns.p8` is missing, but the drop-in asks for it. Put the key back, or delete `/etc/systemd/system/agent-sign.service.d/apns.conf` and run `systemctl daemon-reload`. |
| `agent-sign pair` says `the app would refuse the link` | Fix the name or the URL in the config |

### The path to the relay

`curl -s https://signer.example.com/v1/requests` from the private network:

| Answer | Meaning |
|--------|---------|
| `{"error":"unauthorized","protocol":1}` | All is well |
| `{"error":"source address not allowed"}` | `allow_from` does not have the proxy's address. The journal shows the address in `from=`. |
| `{"error":"not found"}` | The proxy changes the path |
| A redirect, a web page, or `502` | The proxy does not reach the relay, or it adds its own page |
| A TLS error or no answer | The https name, the certificate, or the private network |

### Pairing

| The app says | Cause and fix |
|--------------|---------------|
| `This link was used already, or is older than 10 minutes` | A newer link also replaces the one before it. Run `sudo agent-sign pair` again. |
| `already has a device named ...` | An older device has that name. Run `sudo agent-sign unpair <name>`, then use the same link. You can also type another name for the new device. In a terminal on the Mac: `--device mac-2`. |
| `Another device on ... already has this key` | Two devices have a key with one name. Delete it on one of them, or use a label. |
| `has 4 devices already` | Unpair one |
| `The pairing was not confirmed` | Something between the device and the relay changed the keys. Run `sudo agent-sign unpair`, which removes every device. Find the cause, then pair each device again. |
| `runs a newer Agent Sign` | Update the app on this device |
| `You already paired another relay named ...` | Remove the old relay on the device first |
| `Another computer answered` | Something between the device and the relay changed the answer, for example a login page or a redirect |

### No notification, or no card

| Symptom | Cause and fix |
|---------|---------------|
| `apns: off, no apns block in the config` | Do the "Push" steps in `relay/README.md` |
| `BadDeviceToken` in health or the journal | The token is not for that environment, or `topic` is not the app's bundle ID. Check `topic`, then open the app. |
| `BadEnvironmentKeyIdInToken`, `BadEnvironmentKeyInToken`, `has no sandbox key` | The APNs key covers the other environment. A build from Xcode needs the sandbox. TestFlight and the App Store need production. See "Push" in `relay/README.md`. |
| `push to device ... is off since ...` | Open the app. When the line stays, pair the device again. On a relay with an `apns` block, check that block first. |
| `Cannot reach <relay>`, and the relay is on your Wi-Fi | On the iPhone: Settings, Agent Sign, Local Network |
| The banner says only `A request is waiting. Open Agent Sign.` | The iPhone was not unlocked since its restart. Unlock it once. |
| Push times out | A firewall blocks the APNs hosts on port 443. With `push_gateway`, it is the host of the push service. |
| **Banners: Not possible** on the page of the relay | The relay has no way to reach this copy of the app. For an app from the App Store, banners need version 1.1 of the app or later, and a relay of version 1.1.0 or later. Then set [`push_gateway`](../relay/README.md#push-through-the-push-service) to the host that the app was built with. With version 1.0, keep the app open. |
| `health` is `ok`, but the phone is quiet | Check that banners are on for this relay. Then check **Notifications** in the settings of the app, which show **Time Sensitive** when it is off, and Focus on the iPhone. When you are at the Mac, the phone waits 15 seconds on purpose. With a push service, one user of the server causes at most 10 banners in 10 minutes and 150 a day. The log of the relay then has `no push id=`. |
| The request is in the app, but no banner came | Push is off or late. Approve it in the app. |
| No card on the Mac | Look at the page **Relays** in the desk window. The relay must have no warning. A card shows only for a key that the desk holds. |

### Requests

| Symptom | Cause and fix |
|---------|---------------|
| `The clock of this device or of ... is wrong` | They differ by more than 2 minutes. Set the clock of the device and of the relay to automatic |
| `no longer knows this device` | It was unpaired, or the relay has another pairing now. Pair again. |
| `result=refused(rate limit for uid)` | One user made more than half of `rate.max` requests in the window. Look for an agent in a loop. Wait, or raise `rate.max`. |
| `result=refused(too many pending for uid)` | One user has `max_pending` open requests (3 by default). Answer them, let the tool open fewer logins at once, or [raise `max_pending`](../relay/README.md#the-config). |
| `result=refused(too many pending)` | All users together have 14 open requests. No setting changes this total. Answer some of them, or wait until they end. |
| `result=refused(no candidate key can sign now)` | No paired device can sign now: the YubiKey is out, or the Mac is locked |
| `This key no longer works` | Your Face ID enrolment changed. See "Replace a key". |
| `Agent Sign may not use Face ID` | iOS does not let the app use Face ID. In the Settings app of the iPhone, open **Agent Sign** and turn on **Face ID**. |
| `Permission denied` and no card, and `ssh -V` on the relay's machine says OpenSSH 10.7 or later | The host key is of a new type, `ssh-mldsa...`, that the relay cannot check yet. Add `HostKeyAlgorithms -ssh-mldsa*` for that host to the ssh config on the relay's machine. ssh then uses another host key of the server. |
| `Unknown host key` | The app does not know this server. Compare the fingerprint with those on the server: `for k in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf $k; done`. |
| `Not the key you trust for <name>` | The server has a new or a second host key, or another server uses the name. Compare before you trust it. |
| `Through a forwarded agent` | The request came over `ssh -A`. If you did not ask from another machine, deny, and stop the forwarding. |
| `This login does not name the host key` | Normal for OpenSSH before 8.9, GitLab.com, and Bitbucket. For any other server, deny. |
| `has a new name` | Remove the relay on the device and pair it again, or put the old name back |
| `The clocks differ` | As for the clocks above |
| **Approve** stays gray | Read the warning to its end, and turn on its switch. For a long subject, open **Show all** first. |
| `Changes` says `Not shown` | The commit has too many changes, or the relay's machine runs an older `agent-sign-git`. The signature is still checked. |

### Git

| Symptom | Cause and fix |
|---------|---------------|
| `No access to the relay socket` | The user is not in the group `agent-sign`, or did not log in again. Restart the service that runs the agent. |
| `No relay socket at ...` | The relay does not run on this machine |
| `lists no git key` | Pair a device that has a git key: the iPhone, or the Mac. On the Mac, make a key on the page **Keys** first. |
| `has another value in <file>, and that value wins` | Your global git config includes that file. Remove the setting there. Then run `agent-sign-git-setup` again. |
| `not approved (denied, expired, or failed)` | Nobody approved it in time, or somebody denied it. Run the command again. |
| Commits are signed, but not through Agent Sign | `gpg.format` is not `ssh`, or `SSH_AUTH_SOCK` points at another agent. On a Mac: `agent-sign-mac status`. |
| `Refused: the message has hidden control characters` | The message has characters that do not show, or joined emoji. Remove them. |

### Unlock and the session cap

| Symptom | Cause and fix |
|---------|---------------|
| `cannot make the control socket in /run/user/...` | Run `sudo loginctl enable-linger agent` once |
| `no flock` | Install the package `util-linux` |
| `ssh server` fails at once | There is no open window. Run `agent-sign-unlock`. |
| `Permission denied (publickey)` after an approval | The `cert-authority` line is wrong: the key, `principals=`, or `from=`. Or the server's clock is wrong. |
| A session ends after 15 minutes, but you picked a longer time | The cap cannot read the end time in the certificate. Set `RELAY_NAME` in `session-cap.conf` to the relay's name. |
| `no Accepted line found` in the cap's output | Check `SSHD_UNIT`, sshd's `LogLevel` (`INFO` or higher), and the journal. Only `MAX_AGE` applies until then. |
| `ca.fp has no CA fingerprint` | Pin the fingerprint again. See `contrib/README.md`. |

### Updates

| Symptom | Cause and fix |
|---------|---------------|
| `it is not a release` | The newest commit has no release subject. This is normal between releases. |
| `no key in the pinned allowed_signers signed it` | The newest commit has no signature that counts. Often somebody used a merge button on GitHub. Make a new release commit on top. |
| `revoked the key that signed it` | Sign the release with a key that is still in `allowed_signers` |
| `the installed commit ... is not in main` | The branch was rewritten. Repair it, or run `enable` with a commit of the branch. |
| `Build failed`, `could not get the Go toolchain` | Install Go 1.26.12 in `/usr/local/go`, or let the server reach the Go proxy. Then run `agent-sign-update now`. |
| `Skipped (failed)` | The new relay did not stay up. Read the journal, and wait for a newer release. |
| `the relay was busy ... at each check for more than a day` | Requests came at each check, and an update never fails a request. Find out who sends them: `sudo journalctl -u agent-sign`. |
| `cannot read the state of the updater` | Run `sudo agent-sign-update now` |
| Desk: `did not start, so ... is back` | The desk went back by itself. Wait for the next release, or click **Try … again** in the row. `agent-sign-desk update retry desk` does the same. |
| Desk: `Could not check for updates`, and the log has `git fetch failed` with `Permission denied` | Use an https remote for the clone. The updater does not ask Agent Sign for a login. |

### The YubiKey on the desk

| Symptom | Cause and fix |
|---------|---------------|
| `Two PIN tries failed` | Load the YubiKey yourself with the right PIN: `yk-load`, or `ssh-add -s /usr/local/lib/libykcs11.dylib`. The desk then takes PINs again. |
| `Unlock the YubiKey` | Enter the PIN on the card, or click **Load…** on the page **Keys** |
| `Plug in the YubiKey` | The key of this request is on the YubiKey |
| `Touch ID cannot be used now` | Open the lid. Or make a key that the login password can use: **Use the login password** in the window, or `--allow-password`. |

## Uninstall

**First, take away the trust.** Remove the keys from every place in "Where each key is trusted".
Make sure that your second way in works.

**Linux relay.** As each user whose agents you connected, run `agent-sign connect --undo`. Do it first, because the
uninstall removes the program. After a setup by hand, run `agent-sign-git-setup --undo`, and take the `SSH_AUTH_SOCK`
line out of `~/.profile`, or out of the unit of the agent. Else ssh asks a relay that is gone.

Then go to the folder of the download. The one command leaves no folder, so
[download and unpack](#install-from-a-download) the version that `agent-sign version` prints. In it:

- `sudo ./install.sh --uninstall` keeps the config, `relay.key`, and the pairing.
- `sudo ./install.sh --uninstall --purge` deletes them too, and the user `agent-sign`.

Tailscale still sends its port to 127.0.0.1:7443, and any program could answer there. Look with `tailscale serve status`. For
the port 443, close it with `sudo tailscale serve --https=443 off`.

`--purge` cannot be undone. It keeps `unlock.conf`, `session-cap.conf`, and `ca.fp`, and it lists
them. It also removes the sandbox key and its drop-in. The line `userdel: group agent-sign not removed because it has other members` is harmless. The
script then removes the group. Also remove the units of the health example, if you made them.

**The unlock helper**, on the relay machine:

```sh
sudo rm -f /usr/local/bin/agent-sign-unlock /usr/local/bin/agent-sign-lock /etc/ssh/ssh_config.d/50-agent-sign.conf /etc/ssh/agent-sign_known_hosts /etc/agent-sign/unlock.conf
```

**The session cap**, on the SSH server. Remove the `cert-authority` line first:

```sh
sudo systemctl disable --now agent-sign-session-cap.timer
sudo rm -f /usr/local/sbin/agent-sign-session-cap /etc/systemd/system/agent-sign-session-cap.service /etc/systemd/system/agent-sign-session-cap.timer /etc/agent-sign/session-cap.conf /etc/agent-sign/ca.fp
sudo systemctl daemon-reload
```

When you made a normal user with `60-agent-sign.conf`, also remove
`/etc/ssh/sshd_config.d/60-agent-sign.conf` and `/etc/ssh/agent-sign_authorized_keys`. Run `sshd -t`, then
reload sshd.

**Mac relay.** Keep this order. Else `SSH_AUTH_SOCK` and git still point at a relay that is gone:

```sh
~/.local/bin/agent-sign-mac off
~/.local/bin/agent-sign-git-setup --undo
launchctl bootout gui/$(id -u)/agent-sign.relay && rm ~/Library/LaunchAgents/agent-sign.relay.plist
rm -f ~/.local/bin/agent-sign ~/.local/bin/agent-sign-git ~/.local/bin/agent-sign-git-setup ~/.local/bin/agent-sign-mac
```

The config stays in `~/.config/agent-sign`, and `relay.key` and `pairing.json` in
`~/.local/state/agent-sign`. Delete them when you do not need them. `~/.config/agent-sign` also holds the
state of the desk.

**Desk.** Remove each relay, then the app:

```sh
agent-sign-desk forget <relay>
app/desk/install.sh --remove
```

The desk's keys stay in `~/.config/agent-sign/desk`. Delete that folder to destroy the Mac's keys. With an
upload key, first run `agent-sign-desk phone key --remove`, and revoke the key in App Store Connect.

**iPhone.** In the settings, tap **Remove this iPhone from all relays…**. Then delete each key on its page, and
delete the app. Keep this order: iOS can keep the keys of a deleted app in the keychain, and the app does not
delete its last signing key while a relay is paired.
