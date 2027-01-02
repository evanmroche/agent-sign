# Changelog

The newest changes are at the top. A release is a signed commit on `main` with the subject
`Agent Sign release: <version>`. `agent-sign version` prints the version and the commit. Only the newest
release gets fixes.

## Next release
- **The upload to the App Store runs on GitHub.** After a release, the workflow `app-store` waits for the yes of the owner.
  Then it builds, signs, and uploads the iPhone app. When the owner turns it on, it also submits the app to App Review,
  and the version goes live after the approval of Apple.
- **The session cap reads the time that you picked for each account.** Before, a certificate login to an account other than
  `USER` ended after `MAX_AGE`. Install the cap again: see "The session cap and the unlock helper" in
  [docs/operations.md](docs/operations.md#the-session-cap-and-the-unlock-helper). Your config can stay as it is. `MAX_AGE`
  no longer limits these logins. To keep a lower limit for every connection, set `HARD_MAX`.
  When the cap cannot read the end time in the certificate, often because of a wrong `RELAY_NAME`, such a login now ends
  after 15 minutes.
- **The updater of a Linux relay works with Git 3.0.** Its new defaults stopped each check. Update each relay before its
  server gets Git 3.0.
- **The updater never installs a lower version.** It refuses a release whose version number is lower than the installed one. It
  also stops a fetch that writes a file over 1 GiB.
- **A restart of the relay by hand does not stop an update.** Before, the updater then went back, and skipped the release.
- **The Linux `install.sh` keeps the way back.** A second run of the same version no longer replaces the files for
  `--rollback`.
- **The Mac relay installer checks the URL of the phone.** It names each value that has no effect. After a first install that
  fails, it turns the relay off. An update keeps the port and the folder of the installed relay. When a move to another folder
  fails, the old relay runs on.
- **`build.sh` deletes no other files.** It empties only a folder that holds nothing but an older bundle.
- **The session cap says more.** It warns about a bad `LOGIN_FP_FILE` and about MD5 fingerprints. A wrong number in its config no
  longer stops it. Install the cap and `agent-sign-unlock` again by hand.
- **The setup of SSH access names a limit.** A session can add its own key to `~/.ssh/authorized_keys`, and log in after the
  time ends. The app and the guides say so now. [contrib/README.md](contrib/README.md#on-the-server) has a safer file.

## 1.2.0, 2027-01-01

This release fixes the findings of a security review. Update every part. The update from 1.1.0 still runs the updater of
1.1.0, so the new rules for updates count from the update after this one.

### The apps

- **Fewer words on every screen.** Both apps show a state only when something needs you. "Connected", "Up to date", and the
  green marks on healthy rows are gone.
  - **The card:** its first line says who asks. A commit has one box. The button is **Approve**.
  - **A login to a trusted host:** the title has the name of the host, and only when you trust its key. The row **Host** is in
    the details. It shows by itself when something about the host is not usual.
  - **The setup:** one checklist, with one command and one main button for each step.
  - **Agent Sign Desk:** the sidebar has a number only for updates. **Quit** is in the settings only when the menu bar icon
    is off. The switch for the sound is only in the settings.
  - **One blue** for buttons, links, and switches.
- **Trust a host key on the Mac.** The window **Trust this host key** stays in front of its card. A click on the card no
  longer covers it.
- **Names with a longer number.** The app no longer warns that `node12` looks like `node1`. The Mac can fill in such
  a name.

### Requests

- **Unusual ssh lines.** The apps read unusual ssh command lines more reliably.
- **A forwarded agent.** A git signature or SSH access through a forwarded agent has the same red warning and switch as a
  login.
- **A login that does not name the host key.** The card warns about more of these logins.
- **Stricter checks.** The apps refuse more characters that do not show in a commit or a tag, and an RSA host key in an
  unusual form.
- **Old requests.** The iPhone and the Mac no longer show a request that ended long ago as open.
- **Many requests.** One relay with many requests no longer keeps the cards of the others away on the Mac, or makes the
  iPhone app slow.
- **Remove a relay.** When a relay does not confirm that it removed this device, the app shows the command to run on
  the server. After a pairing that another computer answered, it shows how to look for a strange device.

### The relay

- **A place for your devices.** The relay keeps one when other programs open many connections to it.
- **Late calls.** The relay refuses a change of the keys or the banners, and a removal, that arrives after a newer one.
- **Banners with a push service.** One user of a server causes at most 10 banners in 10 minutes and 150 a day on
  each phone. Further requests wait in the app, with no banner. The push service keeps a few banners for each relay that
  you use, when other relays used up the limit of your phone.
- **Long command lines.** On Linux, the relay reads only the part of a command line that it keeps.
- **The same pairing link works after an unpair.** When a device name is taken, unpair the old device and use the
  same link again.
- **More open requests at once.** Set `max_pending` in the relay's config, from 1 to 11, for a tool that opens many
  logins at once. The default stays 3. Remove the setting before a rollback. The default rate limit still allows one
  user only 10 requests in 10 minutes, so raise `rate.max` too when you need more.
  - All users together now have at most 14 open requests. This total is new. It also counts with the default setting.
  - With a push service, one user still causes at most 10 banners in 10 minutes. The further requests wait in the app.

### Updates

- **Keys that you removed.** A signing key that a release removed stays removed, also when the branch is rewritten, or when
  you go back to an earlier version on the Mac. A key that you delete from a pinned file stays deleted.
- **Stop at once.** `sudo agent-sign-update disable` also stops an update that runs, and rolls it back. When you delete a key
  from the pinned file of a relay, an update that runs does not install.
- **Before the click.** With **Check for updates automatically** off, the Mac app builds nothing before your click. The switch
  for the installs says what runs before the click.
- **A check that cannot work.** When `ssh-keygen` fails, the check ends with an error.
- **A full disk.** A build that fills the disk of the server no longer blocks the next checks for updates.

### Install and connect

- **One command installs the relay.** It finds the address, shows the code, waits for your phone, and connects your
  agents. [docs/operations.md](docs/operations.md#install-with-one-command) has its options.
- **`agent-sign connect`** connects Claude Code, Codex, and other agents of a user. You choose which ones.
  `--status` shows their state, and `--undo` takes the changes back.
- **Git finds the relay on Linux without `SSH_AUTH_SOCK`.** When it is set, git uses it as before.
- **`agent-sign pair` needs no `qrencode`.** On a terminal, it also waits and says when the device is paired.

### Helpers and guides

- **A guide for Claude Code and Codex.** [docs/agents.md](docs/agents.md) has the settings of each agent and of its sandbox.
- **A first install with no build.** The README starts with the iPhone app from the App Store and one command for the
  server.
- **`agent-sign-lock`** names the host, and says that the certificate stays valid until its end time. It exits 1 when it
  cannot close the connection. Install the helper again: see "The session cap and the unlock helper" in
  [docs/operations.md](docs/operations.md#the-session-cap-and-the-unlock-helper).
- **Better steps for an emergency.** [docs/operations.md](docs/operations.md#lost-phone-mac-or-yubikey) says how to stop an
  update that runs, how to revoke a key at once, and how to end a window for certain.
- **For the operator of a push service:** run it in a Docker network of its own. The guide has the commands and a check.
- **The git setup names a file that overrides it.** When an included git config file sets another key, format, or
  program, `agent-sign-git-setup` names the file and exits 1.
- **The session cap finds each login and its age.** Some sessions got a wrong time limit, also in some containers.
  Install the cap again. It now needs `getconf`.
- **An unlock works after a killed connection.** `agent-sign-unlock` removes the control socket that is left.
  Install the helper again.
- **Logins with OpenSSH 10.7.** [docs/operations.md](docs/operations.md#requests) has the ssh setting for logins to a
  server with an ML-DSA host key.

## 1.1.0, 2026-12-31
- **Banners without an Apple key.** A relay with no Apple key can send banners through the push service of the app's
  publisher. The app must be built with the same service.
  - **On the relay:** update it, then add `push_gateway` to its config. For the app from the App Store, the value is
    `https://agent-sign-push.evanmroche.com`. Remove the setting before a rollback.
  - **In the app:** it asks first, and says what the push service sees. Open the app at least once in 90 days to keep the
    banners on. A banner tells you when it is time.
- **A step before the push service.** Where iOS wants it, the App Store build shows a notice of Apple, or asks a parent or
  guardian, before you can turn on the push service. Nothing else in the app waits for this.
- **Turn off banners at any time.** The page of a relay has **Turn off…** also when the relay does not have the push
  address.

- **Logins at the Mac.** While you use the Mac, the relay lists its login keys first. So `ssh` asks the Mac before the
  iPhone when the server accepts both. Away from the Mac, `ssh` asks the iPhone first, as before.
  - Keys that cannot sign a login, such as `git` and `ssh-ca`, now come last. So they do not use up the number of keys
    that a server allows.
  - If a login now fails with `Too many authentication failures`, give that host one certain key.
    [docs/operations.md](docs/operations.md#where-each-key-is-trusted) says how.
  - `LOGIN_FP_FILE` of the session cap holds one key. A login with another login key, for example from the Mac, gets
    `MAX_AGE`. That is longer by default.
- **New look of the icon.** The mark has more space around it. On iOS 26 and macOS 26 the icon has layers, with its own
  dark, clear, and tinted looks. The tile in both apps has the same mark.

## 1.0.1, 2026-12-30

- The iPhone key that can sign a release is new. The YubiKey is the same. The new key counts after this release.
- **The age question.** The App Store build asks iOS for the age range where a law wants it, and drops the answer. For
  TestFlight with your own profiles, turn on **Declared Age Range** for the app ID, and make the profile again.
- **Privacy and help.** The [privacy policy](docs/privacy.md) and the [support page](docs/support.md) of the iPhone app
  are new.
- **What a relay gets.** The privacy policy now says that each paired relay gets the build of the app and how you
  installed it. It said before that only a relay with banners gets them. The app did not change.
- **App Store without a key.** `app/build.sh archive` and `upload-xcode` use the account in Xcode. You make no
  certificate and no profile. `archive` now needs a privacy page and a support page in `build.env`.

### The card

- **Large text.** **Approve** waits until the whole request was on the screen.
- **Wrong face or finger.** The card says `Face ID did not recognize you`, not a text of the system.
- **YubiKey on the Mac.** A card now comes in about 6 seconds while your own `git push` waits for a touch. Before, it could
  take 15 seconds.

### Updates

- **Broken signatures.** A commit with a signature that git cannot read no longer stops the updates of a relay or of the
  Mac app. It counts as a commit with no signature.
- **A check that stops working.** A relay or the Mac app can lose the means to check signatures during an update, for
  example with a full disk. It then stops the update and says `cannot check signatures any more`.

### Downloads

- **Files for each release.** GitHub Releases has the relay, the Mac app, and the helpers of `contrib/`. The guide says
  how to [check a download](docs/operations.md#check-a-download). The updaters still build from the source that the
  owner signed, and never use these files.

## 1.0.0, 2026-12-28

**The first release with a version number.** Install every part new, and pair each device. This release
does not work with parts from the commit `eb6cf25` or earlier. Stop and remove an older relay first, because it uses
the same port: [Remove an older relay](docs/operations.md#remove-an-older-relay). Then follow
[First install](docs/operations.md#first-install). This list compares it with that commit.

### Know this first

- After the install, open the iPhone app once. Banners work only after that.
- The Mac app now offers 15 minutes, 1 hour, 4 hours, and 8 hours for SSH access, as the iPhone does. The choice
  of 2 minutes is gone. Remove `ONCE_MAX` from `session-cap.conf` and `unlock.conf`. It has no effect now.
- A build of the relay needs Go 1.26.12. An older Go, from 1.21, can download it.
- `timeout_seconds` in the config of the relay must be from 10 to 70.

### The approval card

- **One card on both devices.** The iPhone and the Mac show the same card, with the same words.
- **Checked or reported.** The card keeps apart what your device checked and what the server only reports. The
  row **From** shows the account and the relay that ask.
- **Changed files.** For a commit, the card lists the files that change. Your device checks that list against the
  data that it signs.
- **Commit ID.** After you approve a commit, the card and the history show its ID.
- **The command.** For an SSH login, the card shows the command that will run on the server.
- **The agent.** The card names the coding agent that asks, for example Claude Code.
- **Switches for a danger.** An unknown host, a changed host key, a forwarded agent, a release commit, and SSH
  access for 4 or 8 hours each have a switch. **Approve** works only after you turned it on.
- **More warnings.** The card warns about hidden characters, a long subject, extra fields in a commit, an unusual
  user name, and a login that does not name its host. It also says when you denied a request like this one before.
- **Clear endings.** The card says how a request ended, also when another device answered it or when the relay did
  not confirm it.
- **Show details** adds fingerprints and full hashes to a card. A setting does it for every card.

### The iPhone app

- **A setup in four steps:** make the keys, connect your server, choose banners, and connect your agent. You can
  skip each step and open the setup again.
- **Install the keys** shows how to put each key on your servers and on GitHub.
- **Banners are your choice,** for each relay. Apple sees only a fixed text, not the name of the relay.
- **A demo** shows sample requests with no server. It signs nothing.
- **The first screen** says if all is well, and gives the one next step when it is not.
- **Remove** takes a relay off the iPhone, and also removes the iPhone from the relay.
- **Trusted hosts** has a page to rename and remove them.
- **Did not expect this?** shows what to do after a request that you do not know.
- The app is for the iPhone only.

### The Mac app

- **A new window** with the pages Overview, History, Relays, Keys, Trusted hosts, and Updates. The settings have
  a window of their own.
- **A setup in four steps.** It makes or adds a key only when you click.
- **A shorter menu.** It shows only what needs you. The icon shows a waiting request, a problem, or an update that
  is ready.
- **You decide each time.** A card with no answer no longer denies the request. When the YubiKey is out, the card
  asks you to plug it in, and then goes on.
- A Mac key needs Touch ID, unless you choose the login password for it.
- The desk stops after 2 failed PIN tries in a row, so the YubiKey does not lock. It never uses the last try.
- **Touch ID in the card.** The panel shows it, so no window of macOS covers the request.
- The desk refuses a host key that your `known_hosts` marks as revoked.
- One slow relay no longer holds up the others.

### Updates

- **One update for every part.** The Mac app updates the relays, itself, and the iPhone app, in that order. The page
  Updates shows the version of each part.
- **Ready in advance.** The Mac app builds its next version before you ask. One click then installs it.
- **Two switches** in the settings: check for updates by itself (on), and install updates by itself (off).
- **TestFlight.** The Mac can send the iPhone app to TestFlight, so you need no cable. Each upload asks for Touch
  ID. You can turn that off.
- An update waits for open requests and never fails one.
- When a new version does not start, the old one comes back.
- An update must be a release that you signed with a trusted key.

### SSH access for a chosen time

- The session cap finds more kinds of connections, and it reports a problem in place of a silent fallback.
- `agent-sign-unlock` checks its folder before it asks you, and runs one at a time for each host.
- `contrib/host/60-agent-sign.conf` has sshd settings for a normal user in place of `root`.

### The relay

- `agent-sign health` finds problems. `agent-sign status` and `agent-sign devices` show versions, the last push error,
  and the state of the updates.
- `install.sh --rollback` goes back to the files from before the last install. `--uninstall` removes the relay, and
  `--purge` also deletes its data. `agent-sign-update rollback` goes back after an automatic update.
- The install scripts check that the new relay answers. When it does not, they put the old files back.
- `agent-sign-git-setup --undo` puts back the old git settings.
- `agent-sign-git-setup` works with an iPhone, a Mac, a YubiKey, or any of them together. With more than one, each device
  gets the request. Then GitHub needs the signing key of each device that you use.
- The relay tries a failed push again. `apns.sandbox` in the config takes a second APNs key for builds from Xcode.
- A request ends when the program that asked goes away.
- The relay sends an ntfy message when push fails 3 times in a row, or when one user makes too many requests.
- Host certificates work for SSH logins.
- The relay does not start when `relay.key` is missing but devices are paired, or when a second relay uses the same
  folder.

### Security

- Each call of a device counts for one relay only.
- A device finds out when something changes the keys during a pairing.
- The apps accept only answers that the paired relay signed, and follow no redirect.
- The relay refuses an answer that comes after the end of the request, also after the machine slept.
- A connection that sent a wrong proof of its server gets no signature.
- The updater of the relay fetches, builds, and installs with separate users.
- The git helper sends no address of a repo in which it cannot find and remove the credentials.

- `agent-sign pair` and the scripts give no secret to another program where the users of the server can read it. Only
  the relay can read its config.
- A relay that lies cannot write an approval into the history, or take one out. When a signature left your device
  and the relay does not confirm it, the card, the history, and the help say so.
- The card warns about each login to a trusted host that does not name its host key.
- `.github/scripts/allowed-signers.sh --since-release` lists what a release installs, before you sign it.

### Fixed

- Face ID closes when the time is over or when another device answers.
- The open notification on the iPhone shows a second request.
- The automatic updates of the relay work on Debian 13. They need the package `libnss-systemd`.
- git 2.34 (Ubuntu 22.04) can sign after `agent-sign-git-setup`.
- `agent-sign-mac off` puts back the `SSH_AUTH_SOCK` from before `on`.
- The iPhone keeps the old key when it cannot make the new one.
- The apps and the relay say so when their clocks differ too much.
