#!/bin/bash
# Tests of agent-sign-update below a temp folder (AGENT_SIGN_UPDATE_ROOT), with throwaway signing keys
# and stubs for systemctl, systemd-run, and go. It needs no root and no network, and it never
# reaches a real relay. The units run for real in update_systemd_test.sh.
#   update_test.sh [name of one test]
# The stub scripts and the test functions, which run by name, confuse these checks:
# shellcheck disable=SC2016,SC2317,SC2329
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
deploy=$(cd "$here/.." && pwd)
[ "$(uname)" = Linux ] || { echo "SKIP: the updater is for Linux"; exit 0; }
for t in git ssh-keygen tar; do command -v $t >/dev/null || { echo "SKIP: no $t"; exit 0; }; done
[ -x /usr/bin/ssh-keygen ] || { echo "SKIP: no /usr/bin/ssh-keygen"; exit 0; }
date -d @0 >/dev/null 2>&1 || { echo "SKIP: the updater needs GNU date"; exit 0; }
unset SSH_AUTH_SOCK
umask 022

top=$(mktemp -d)
trap 'chmod -R u+w "$top" 2>/dev/null; rm -rf "$top"' EXIT
export HOME=$top/home GIT_CONFIG_GLOBAL=$top/home/.gitconfig GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$top/stubs"
git config --global user.name Test
git config --global user.email test@example.com
git config --global init.defaultBranch main
git config --global gpg.format ssh
for k in good second stranger; do ssh-keygen -q -t ed25519 -N '' -C "$k" -f "$top/$k"; done
signer() { echo "owner namespaces=\"git\" $(cut -d' ' -f1,2 "$top/$1.pub") $1"; }

# --- The stubs. $T is the folder of the test. $T/sd holds the state of the relay unit.
cat > "$top/stubs/systemctl" <<'STUB'
#!/bin/bash
echo "$*" >> "$T/systemctl.log"
sd=$T/sd
val() { cat "$sd/$1" 2>/dev/null || true; }
unit=${!#}
case "$1" in
  is-enabled)
    case $unit in
      agent-sign) [ -e "$sd/enabled" ] ;;
      *) if [ -e "$sd/timer" ]; then echo enabled; else echo disabled; exit 1; fi ;;
    esac ;;
  is-active) [ "$unit" = agent-sign ] && [ "$(val ActiveState)" = active ] ;;
  show)
    case "$*" in
      *agent-sign-update.service) cat "$T/ctl/updater-state" 2>/dev/null || echo inactive ;;
      *ExecMainStatus*)
        printf 'ExecMainStatus=%s\nActiveState=%s\n' "$(val code)" "$(val ActiveState)"
        printf 'ActiveExitTimestampMonotonic=%s\nExecMainExitTimestampMonotonic=%s\n' "$(val left)" "$(val ended)" ;;
      *ActiveState*) val ActiveState ;;
      *MainPID*) val pid ;;
      *NRestarts*) val restarts ;;
    esac ;;
  reset-failed) rm -f "$sd/limit" ;;
  restart)
    [ ! -e "$sd/limit" ] || { echo "Start request repeated too quickly." >&2; exit 1; }
    echo $(($(val pid) + 1)) > "$sd/pid"
    "$T/root/usr/local/bin/agent-sign" serve
    case $? in
      0) echo active > "$sd/ActiveState" ;;
      9) echo inactive > "$sd/ActiveState"; echo 10 > "$sd/ended"; echo 20 > "$sd/left"; echo 0 > "$sd/code" ;;
      *) echo activating > "$sd/ActiveState" ;;
    esac ;;
  enable) case "$*" in *agent-sign-update.timer*) touch "$sd/timer" ;; esac ;;
  disable) rm -f "$sd/timer" ;;
  # The kill of all processes of the unit, and then its ExecStopPost=.
  stop)
    if [ "$unit" = agent-sign-update.service ] && [ -s "$T/ctl/updater-pid" ]; then
      kill -9 -- "-$(cat "$T/ctl/updater-pid")"
      rm -f "$T/ctl/updater-pid" "$T/ctl/updater-state"
      SERVICE_RESULT=signal "$T/root/usr/local/sbin/agent-sign-update" finish > "$T/finish.log" 2>&1
    fi ;;
  daemon-reload) [ ! -e "$T/ctl/reload-fails" ] ;;
esac
STUB
cat > "$top/stubs/systemd-run" <<'STUB'
#!/bin/bash
while [ "$1" != -- ]; do
  case $1 in StateDirectory=*) mkdir -p "$T/root/var/lib/${1#*=}" ;; esac
  shift
done
shift
touch "$T/sandbox-ran"
exec "$@"
STUB
# The stub toolchain. "go build" writes shell scripts. relay/broken in the source: no build.
# In the source, relay/crash: a relay that does not stay up. relay/ends: one that ends with exit
# code 0. relay/mute: one that runs, but does not answer. relay/sandbox: one that knows apns.sandbox.
cat > "$top/stubs/go" <<'STUB'
#!/bin/bash
echo "$* GOPROXY=${GOPROXY:-} GOENV=${GOENV:-} GOTOOLCHAIN=${GOTOOLCHAIN:-} HOME=$HOME" >> "$T/go.log"
case "$1 ${2:-}" in
  "version ") echo "go version $(cat "$T/ctl/goversion" 2>/dev/null || echo go1.26.12) linux/amd64" ;;
  "mod download") [ ! -e "$T/ctl/offline" ] || { echo "dial tcp: i/o timeout" >&2; exit 1; } ;;
  "build "*)
    [ ! -e broken ] || { echo "syntax error" >&2; exit 1; }
    while [ $# -gt 0 ]; do
      case $1 in -ldflags) v=${2##*main.version=}; v=${v/ -X main.commit=/+}; shift ;; -o) out=$2; shift ;; esac
      shift
    done
    code=0; [ ! -e crash ] || code=1; [ ! -e ends ] || code=9
    fake-relay "$v" "$code" "$(ls mute 2>/dev/null)" "$(ls sandbox 2>/dev/null)" > "$out/agent-sign"
    echo "git ${v#*+}" > "$out/agent-sign-git"
    chmod 755 "$out"/* ;;
esac
STUB
cat > "$top/stubs/fake-relay" <<'STUB'
#!/bin/bash
cat <<RELAY
#!/bin/bash
case \$1 in
  version) echo "agent-sign $1" ;;
  serve)
    [ ! -e "\$T/ctl/bad-config" ] || exit 1
    [ -n "${4:-}" ] || ! grep -qs '"sandbox"' "\$T/root/etc/agent-sign/config.json" || exit 1
    exit $2 ;;
  status)
    [ -z "${3:-}" ] && [ ! -e "\$T/ctl/mute" ] && [ "\$(cat "\$T/sd/ActiveState")" = active ] || { echo "cannot reach the daemon" >&2; exit 1; }
    cat "\$T/ctl/status" ;;
esac
RELAY
STUB
printf '#!/bin/bash\n' > "$top/stubs/journalctl"
# A slow disk: a request arrives while the updater writes to it.
cat > "$top/stubs/sync" <<'STUB'
#!/bin/bash
# Which relay is installed when the marker of an install goes to the disk.
case "$*" in */installing*) "$T/root/usr/local/bin/agent-sign" version >> "$T/marker-synced" ;; esac
[ ! -e "$T/ctl/request-in-sync" ] || echo "pending 1" > "$T/ctl/status"
STUB
# The owner stops the relay while the updater waits.
cat > "$top/stubs/sleep" <<'STUB'
#!/bin/bash
[ ! -e "$T/ctl/stop-in-sleep" ] || stop-relay
# The process of the relay changes in the check: by a restart of the owner, or by one of systemd after a crash.
if [ -s "$T/ctl/new-pids" ]; then
  echo $(($(cat "$T/sd/pid") + 1)) > "$T/sd/pid"
  [ "$(head -n 1 "$T/ctl/new-pids")" = owner ] || echo $(($(cat "$T/sd/restarts") + 1)) > "$T/sd/restarts"
  sed -i 1d "$T/ctl/new-pids"
fi
exec /bin/sleep "$@"
STUB
cat > "$top/stubs/stop-relay" <<'STUB'
#!/bin/bash
echo inactive > "$T/sd/ActiveState"; echo 30 > "$T/sd/left"; echo 40 > "$T/sd/ended"; echo 0 > "$T/sd/code"
STUB
# With ctl/mv-kills, the move to that target kills the whole install. With ctl/mv-fails it fails.
cat > "$top/stubs/mv" <<'STUB'
#!/bin/bash
[ "${!#}" != "$(cat "$T/ctl/mv-kills" 2>/dev/null)" ] || kill -9 0
[ "${!#}" != "$(cat "$T/ctl/mv-fails" 2>/dev/null)" ] || exit 1
exec /bin/mv "$@"
STUB
chmod 755 "$top/stubs"/*
export PATH=$top/stubs:$PATH
export AGENT_SIGN_UPDATE_PATH=$PATH
export AGENT_SIGN_UPDATE_IDLE_WAIT=0 AGENT_SIGN_UPDATE_ANSWER_WAIT=0 AGENT_SIGN_UPDATE_SETTLE=0

# --- Helpers
fail() { echo "FAIL: $test_name: $*" >&2; sed 's/^/    | /' "$T/out" >&2 || true; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3: got '$1', want '$2'"; }
has() { grep -qF -- "$1" "$T/out" || fail "the output has no '$1'"; }

# commit <key or none> <message>: commits the work tree and pushes it. Prints the ID.
commit() {
  git -C "$T/work" add -A
  if [ "$1" = none ]; then
    git -C "$T/work" commit -q --cleanup=verbatim --allow-empty -m "$2"
  else
    git -C "$T/work" -c user.signingkey="$top/$1" commit -q -S --cleanup=verbatim --allow-empty -m "$2"
  fi
  git -C "$T/work" push -q -f "$T/repo.git" HEAD:main
  git -C "$T/work" rev-parse HEAD
}

upd() { "$R/usr/local/sbin/agent-sign-update" "$@"; }

# check: the steps of agent-sign-update.service, in the order of the unit. Sets rc.
check() {
  rc=0
  {
    upd recover && upd fetch && upd build && ${BEFORE_INSTALL:-true} && upd install
  } > "$T/out" 2>&1 || rc=$?
  SERVICE_RESULT=$([ $rc = 0 ] && echo success || echo exit-code) upd finish >> "$T/out" 2>&1
}
installed() { "$R/usr/local/bin/agent-sign" version | sed 's/^agent-sign //;s/.*+//'; }
active() { cat "$T/sd/ActiveState"; }
status() { upd status > "$T/out" 2>&1; }
json() { cat "$R/run/agent-sign-update/status.json"; }
# state <mode> <state> <target> <text in the error>: checks status.json.
state() {
  local j; j=$(json)
  case $j in
    '{"mode":"'"$1"'","state":"'"$2"'","target":"'"$3"'","error":"'*"$4"*'","checked":'*'}') ;;
    *) fail "status.json: got $j, want $*" ;;
  esac
  eq "$(stat -c %a "$R/run/agent-sign-update/status.json")" 644 "mode of status.json"
}

# setup: a repo with a signed commit A, its relay installed and running, and updates enabled.
setup() {
  T=$top/$1 R=$top/$1/root
  export T AGENT_SIGN_UPDATE_ROOT=$R
  mkdir -p "$T/sd" "$T/ctl" "$R/usr/local/bin" "$R/usr/local/sbin" "$R/etc/systemd/system" "$R/var/lib/agent-sign-update"
  : > "$T/out"
  echo "pending 0" > "$T/ctl/status"
  git init -q --bare "$T/repo.git"
  git init -q "$T/work"
  mkdir -p "$T/work/relay"
  cp -R "$deploy" "$T/work/relay/deploy"
  { signer good; signer second; } > "$T/work/allowed_signers"
  A=$(commit good "The first commit")
  local d=$T/work/relay/deploy
  cp "$d/agent-sign-update" "$R/usr/local/sbin/"
  cp "$d/agent-sign-git-setup" "$R/usr/local/bin/"
  cp "$d"/agent-sign.service "$d"/agent-sign-update.{service,timer} "$R/etc/systemd/system/"
  fake-relay "$A" 0 > "$R/usr/local/bin/agent-sign"
  echo "git $A" > "$R/usr/local/bin/agent-sign-git"
  chmod 755 "$R/usr/local/bin/"*
  touch "$T/sd/enabled"; echo active > "$T/sd/ActiveState"; echo 100 > "$T/sd/pid"
  upd enable "$A" --repo "$T/repo.git" > "$T/out" 2>&1 || fail "enable"
}

# --- Tests
test_unit_runs_the_steps() {
  eq "$(sed -n 's/^\(ExecSt[A-Za-z]*=+\{0,1\}\).*agent-sign-update /\1/p' "$deploy/agent-sign-update.service" | tr '\n' ' ')" \
    "ExecStartPre=+recover ExecStartPre=+fetch ExecStart=build ExecStartPost=+install ExecStopPost=+finish " "the unit"
  # systemd 257 and later allow no program in the state folder without this line.
  grep -qx 'ExecPaths=-/var/lib/private/agent-sign-update -/var/lib/agent-sign-update' "$deploy/agent-sign-update.service" || fail "the build cannot start Go"
}

test_enable() {
  has "Automatic updates are on"
  has " good"
  [ -e "$T/sandbox-ran" ] || fail "enable read the remote outside the sandbox"
  eq "$(cat "$R/etc/agent-sign/update/commit")" "$A" "commit"
  grep -q "^enable --now agent-sign-update.timer agent-sign-update-request.path" "$T/systemctl.log" || fail "the units are off"
  grep -q "^enable .*agent-sign-update-recover.service" "$T/systemctl.log" || fail "the unit for the boot is off"
  cmp "$T/work/allowed_signers" "$R/etc/agent-sign/update/allowed_signers"
  local u; u=$(commit none "Not signed")
  if upd enable "$u" --repo "$T/repo.git" > "$T/out" 2>&1; then fail "enable took an unsigned commit"; fi
  if upd enable "${A%?????}00000" --repo "$T/repo.git" > "$T/out" 2>&1; then fail "enable took an unknown commit"; fi
  eq "$(cat "$R/etc/agent-sign/update/commit")" "$A" "commit after a refused enable"
  echo go1.20.3 > "$T/ctl/goversion"
  if upd enable "$A" --repo "$T/repo.git" > "$T/out" 2>&1; then fail "enable took Go 1.20"; fi
  has "too old"
  if AGENT_SIGN_UPDATE_PATH=/nonexistent upd enable "$A" --repo "$T/repo.git" > "$T/out" 2>&1; then
    fail "enable did not look for go in the PATH of the unit"
  fi
}

# The desk shows "enable <commit>", with no source.
test_enable_keeps_the_source() {
  local s=$R/etc/agent-sign/update/source
  git -C "$T/repo.git" branch stable "$A"
  upd enable "$A" --branch stable > "$T/out" 2>&1 || fail "enable --branch"
  has "Source: stable of $T/repo.git"
  upd enable "$A" > "$T/out" 2>&1 || fail "enable with the commit only"
  has "Source: stable of $T/repo.git"
  upd disable > "$T/out" 2>&1
  upd enable "$A" > "$T/out" 2>&1 || fail "enable after disable"
  eq "$(tr '\n' ' ' < "$s")" "repo=$T/repo.git branch=stable " source
  upd enable "$A" --branch main > "$T/out" 2>&1 || fail "enable --branch main"
  eq "$(tr '\n' ' ' < "$s")" "repo=$T/repo.git branch=main " source
  # The first time: the public repo. The stub of git keeps the test off the network.
  rm "$s"
  mkdir "$T/stubs"
  printf '#!/bin/bash\nexit 1\n' > "$T/stubs/git"; chmod 755 "$T/stubs/git"
  if PATH=$T/stubs:$PATH upd enable "$A" > "$T/out" 2>&1; then fail "enable with no git"; fi
  has "fetch main from https://github.com/"
}

# Git 3.0 makes new repos with SHA-256 and reftable, and does not use a bare repo that it finds by itself. Each new
# default alone must not stop the updater.
test_defaults_of_git_3() {
  local n d
  for d in GIT_DEFAULT_HASH=sha256 GIT_DEFAULT_REF_FORMAT=reftable \
    "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=explicit"; do
    n=$(commit good "Agent Sign release: ${d%%=*}")
    # shellcheck disable=SC2163,SC2086 # a list of names with values
    (export $d; upd enable "$A" --repo "$T/repo.git" > "$T/out" 2>&1) || fail "enable with $d"
    # shellcheck disable=SC2163,SC2086
    rc=$(export $d; check; echo $rc)
    eq "$rc" 0 "rc with $d"; eq "$(installed)" "$n" "installed with $d"
  done
}

# The server of the repo sends much text. Only the end of it goes to the log, and the result stays right.
test_much_text_of_the_remote() {
  local n real; real=$(command -v git); n=$(commit good "Agent Sign release: two")
  mkdir "$T/bin"
  cat > "$T/bin/git" <<STUB
#!/bin/bash
case "\$*" in *" fetch "*) head -c 5000000 /dev/zero | tr '\\0' x >&2; echo >&2 ;; esac
[ ! -e "$T/no-fetch" ] || case "\$*" in *" fetch "*) exit 1 ;; esac
exec "$real" "\$@"
STUB
  chmod 755 "$T/bin/git"
  touch "$T/no-fetch"; PATH=$T/bin:$PATH check; eq $rc 1 "rc of a failed fetch"
  [ "$(wc -c < "$T/out")" -lt 100000 ] || fail "the log has $(wc -c < "$T/out") bytes"
  status; has "failed: cannot fetch main"
  rm "$T/no-fetch"; PATH=$T/bin:$PATH check; eq $rc 0 rc; eq "$(installed)" "$n" installed
}

# A dynamic user has no name without libnss-systemd. The message must not blame the key.
test_no_name_for_the_user_of_the_check() {
  mkdir "$T/stubs"
  printf '#!/bin/bash\n[ "$1" != -un ] || exit 1\nexec /usr/bin/id "$@"\n' > "$T/stubs/id"; chmod 755 "$T/stubs/id"
  local p=$T/stubs:$PATH
  if PATH=$p AGENT_SIGN_UPDATE_PATH=$p upd enable "$A" > "$T/out" 2>&1; then fail "enable with no user name"; fi
  has "Install libnss-systemd first"
  if grep -q "no key in" "$T/out"; then fail "it blames the key"; fi
}

# All users can read the source, so it must not hold a password.
test_enable_refuses_a_secret() {
  local u before
  before=$(cat "$R/etc/agent-sign/update/source")
  rm "$T/sandbox-ran"
  for u in https://me:s3cret@example.invalid/x.git https://s3cret@example.invalid/x.git ssh://me:s3cret@example.invalid/x.git; do
    if upd enable "$A" --repo "$u" > "$T/out" 2>&1; then fail "enable took $u"; fi
    has "holds a password or a token"
    ! grep -q s3cret "$T/out" || fail "the output has the secret"
  done
  [ ! -e "$T/sandbox-ran" ] || fail "a refused URL reached the sandbox"
  eq "$(cat "$R/etc/agent-sign/update/source")" "$before" source
  # These hold no secret. The stub of git fails, so nothing is fetched.
  mkdir "$T/stubs"
  printf '#!/bin/bash\nexit 1\n' > "$T/stubs/git"; chmod 755 "$T/stubs/git"
  for u in ssh://git@example.invalid/x.git git@example.invalid:x.git https://example.invalid/a@b:c.git; do
    if PATH=$T/stubs:$PATH upd enable "$A" --repo "$u" > "$T/out" 2>&1; then fail "the stub of git"; fi
    has "fetch main from $u"
  done
}

test_up_to_date() {
  check; eq $rc 0 rc; has "up to date at $A"
  status; has "ok: up to date"; has "Installed commit: $A"
}

test_release() {
  { signer good; signer second; echo "# a new line"; } > "$T/work/allowed_signers"
  local n; n=$(commit good "Agent Sign release: two")
  # A newer relay prints more lines after "pending 0".
  printf 'pending 0\npush off for iPhone\n' > "$T/ctl/status"
  check; eq $rc 0 rc
  eq "$(installed)" "$n" installed
  eq "$(cat "$R/usr/local/bin/agent-sign-git")" "git $n" agent-sign-git
  eq "$(cat "$R/etc/agent-sign/update/commit")" "$n" commit
  cmp "$T/work/allowed_signers" "$R/etc/agent-sign/update/allowed_signers" || fail "the pinned keys"
  [ ! -e "$R/etc/agent-sign/update/installing" ] || fail "the installing marker stays"
  # Go gets its settings from the script only, and compiles without the network.
  grep -q '^mod download GOPROXY=https://proxy.golang.org,direct GOENV=off GOTOOLCHAIN=auto' "$T/go.log" || fail "go mod download: $(cat "$T/go.log")"
  grep -q '^build .*GOPROXY=off GOENV=off' "$T/go.log" || fail "go build used the network"
  grep -q "HOME=$R/var/lib/agent-sign-update/work/home" "$T/go.log" || fail "go did not get a fresh home"
  eq "$(ls -A "$R/var/lib/agent-sign-update")" "" "files left by the build"
  [ ! -e "$R/usr/local/lib/agent-sign/source" ] || fail "the source stays"
  status; has "ok: installed $n"
  check; eq $rc 0 rc; has "up to date at $n"
}

test_not_a_release() {
  local m n
  for m in "Fix a typo" "Agent Sign release:" "Agent Sign release:   " "Agent Sign release:x" "agent sign release: x" " Agent Sign release: x" \
    $'Fix a typo\n\nAgent Sign release: x' $'Fix a typo\nAgent Sign release: x' "Revert \"Agent Sign release: x\""; do
    n=$(commit good "$m")
    check; eq $rc 0 "rc for '$m'"
    has "it is not a release"
    eq "$(installed)" "$A" "installed for '$m'"
  done
  status; has "ok: no update: the newest commit $n is signed, but it is not a release"
  if grep -q "Skipped\|failed" "$T/out"; then fail "a commit that is not a release left a failure"; fi
  n=$(commit good "Agent Sign release: now"); check; eq "$(installed)" "$n" installed
}

test_refuses_bad_signatures() {
  local n
  n=$(commit none "Agent Sign release: not signed")
  check; eq $rc 1 "rc, unsigned"; has "refuse $n: no key"; eq "$(installed)" "$A" installed
  status; has "failed: refuse $n"
  signer stranger > "$T/work/allowed_signers"
  n=$(commit stranger "Agent Sign release: own keys")
  check; eq $rc 1 "rc, untrusted key"; has "refuse $n: no key"; eq "$(installed)" "$A" installed
}

test_refuses_other_history() {
  git -C "$T/work" checkout -q --orphan other
  local n; n=$(commit good "Agent Sign release: other history")
  check; eq $rc 1 rc
  has "is not in main"
  eq "$(installed)" "$A" installed
  # The branch went back to a commit before the installed one. That is a refused check too.
  git -C "$T/work" checkout -q main
  n=$(commit good "Agent Sign release: two"); check; eq "$(installed)" "$n" installed
  git -C "$T/work" reset -q --hard "$A"
  git -C "$T/work" push -q -f "$T/repo.git" HEAD:main
  check; eq $rc 1 "rc after a reset of main"
  has "refuse $A: the installed commit $n is not in main"
  eq "$(installed)" "$n" "installed after a reset of main"
  status; has "failed: refuse $A"
}

test_revoked_key() {
  local r n
  signer good > "$T/work/allowed_signers"
  r=$(commit good "Revoke the second key")
  { signer good; signer second; } > "$T/work/allowed_signers"
  n=$(commit second "Agent Sign release: signed by the revoked key")
  check; eq $rc 1 rc; has "refuse $n: $r revoked the key"; eq "$(installed)" "$A" installed
  n=$(commit good "Agent Sign release: signed by the good key")
  check; eq $rc 0 rc; eq "$(installed)" "$n" installed
}

# A commit that no trusted key signed revokes nothing, also when a later commit puts the file back.
test_unsigned_change_of_the_keys() {
  local u n
  signer stranger > "$T/work/allowed_signers"; u=$(commit none "Remove the keys")
  { signer good; signer second; } > "$T/work/allowed_signers"; commit none "Put them back" > /dev/null
  git -C "$T/work" rm -q --cached allowed_signers; git -C "$T/work" commit -q -m "No file"
  n=$(commit good "Agent Sign release: two")
  check; eq $rc 0 rc; has "ignore the allowed_signers of $u"; eq "$(installed)" "$n" installed
}

# A trusted commit vouches for the change in an unsigned commit before it. The desk has the same
# cases in UpdaterTests.swift: testARevokedKeyInstallsNothing and testAnUntrustedCommitRevokesNothing.
test_unsigned_revocation_then_a_release() {
  local r n
  signer good > "$T/work/allowed_signers"
  commit none "Revoke the second key" > /dev/null
  r=$(commit good "Agent Sign release: without the second key")
  n=$(commit second "Agent Sign release: signed by the revoked key")
  check; eq $rc 1 rc; has "refuse $n: $r revoked the key"; eq "$(installed)" "$A" installed
  { signer good; signer second; } > "$T/work/allowed_signers"
  n=$(commit second "Agent Sign release: puts the key back")
  check; eq $rc 1 "rc, the key is back"; has "refuse $n: $r revoked the key"; eq "$(installed)" "$A" installed
  n=$(commit good "Agent Sign release: signed by the good key")
  check; eq $rc 0 rc; eq "$(installed)" "$n" installed
}

# Nobody vouched for the unsigned commit before the release of the good key.
test_unsigned_revocation_then_the_good_key() {
  local n
  signer good > "$T/work/allowed_signers"
  commit none "Revoke the second key" > /dev/null
  n=$(commit good "Agent Sign release: without the second key")
  check; eq $rc 0 rc; eq "$(installed)" "$n" installed
  cmp "$T/work/allowed_signers" "$R/etc/agent-sign/update/allowed_signers" || fail "the pinned keys"
}

# Somebody who can only push must not stop the updates, also with many commits.
test_attacker_revokes_the_good_key() {
  local n k
  signer second > "$T/work/allowed_signers"; commit none "Revoke the good key" > /dev/null
  signer stranger > "$T/work/allowed_signers"; commit stranger "Only my key" > /dev/null
  { signer good; signer second; } > "$T/work/allowed_signers"
  for k in none stranger; do commit $k "More" > /dev/null; done
  n=$(commit good "Agent Sign release: signed by the good key")
  check; eq $rc 0 rc; has "ignore the allowed_signers of"; eq "$(installed)" "$n" installed
}

# git stops with an error at a signature of no known kind. Such a commit counts as one with no signature.
# broken <first line of the signature>: puts such a commit on main.
broken() {
  local who="Test <test@example.com> 1700000000 +0000" c
  c=$(printf 'tree %s\nparent %s\nauthor %s\ncommitter %s\ngpgsig %s\n\nMore\n' "$(git -C "$T/work" rev-parse "HEAD^{tree}")" \
    "$(git -C "$T/work" rev-parse HEAD)" "$who" "$who" "$1" | git -C "$T/work" hash-object -t commit -w --stdin --literally)
  git -C "$T/work" reset -q --hard "$c"
}
test_broken_signature_stops_nothing() {
  local n
  signer second > "$T/work/allowed_signers"; commit none "Revoke the good key" > /dev/null
  broken garbage; broken ""
  { signer good; signer second; } > "$T/work/allowed_signers"
  n=$(commit good "Agent Sign release: after a broken signature")
  check; eq $rc 0 rc; eq "$(installed)" "$n" installed
}
test_broken_signature_hides_no_revocation() {
  local r n
  broken garbage
  signer good > "$T/work/allowed_signers"; r=$(commit good "Revoke the second key")
  broken garbage
  { signer good; signer second; } > "$T/work/allowed_signers"
  n=$(commit second "Agent Sign release: signed by the revoked key")
  check; eq $rc 1 rc; has "refuse $n: $r revoked the key"; eq "$(installed)" "$A" installed
}

# broken_git <commit> <code> <true|false>: git ends with this code at the check of the signature of the commit, and
# with true also at each check after it. Sets r and n: a revocation, and a release of the revoked key.
broken_git() {
  local real
  real=$(command -v git)
  mkdir "$T/bin"
  cat > "$T/bin/git" <<STUB
#!/bin/sh
case "\$*" in
  *"verify-commit $1") touch "$T/broken"; exit $2 ;;
  *verify-commit*) if $3 && [ -e "$T/broken" ]; then exit $2; fi ;;
esac
exec $real "\$@"
STUB
  chmod 755 "$T/bin/git"
}
revoke_and_release() {
  # The text of the message is no signature.
  signer good > "$T/work/allowed_signers"; r=$(commit good "Revoke the second key

gpgsig x")
  { signer good; signer second; } > "$T/work/allowed_signers"
  n=$(commit second "Agent Sign release: signed by the revoked key")
}
# Any other error of git is no answer: the commit can be a revocation.
test_git_error_is_no_answer() {
  local r n
  revoke_and_release
  broken_git "$r" 128 false
  PATH=$T/bin:$PATH check
  eq $rc 1 rc; has "cannot check the signature of $r"; eq "$(installed)" "$A" installed
}
# git also says "refused" when ssh-keygen does not work, for example with a full disk.
test_ssh_keygen_that_breaks_hides_no_revocation() {
  local r n
  revoke_and_release
  broken_git "$r" 1 true
  PATH=$T/bin:$PATH check
  eq $rc 1 rc; has "cannot check the signature of $r"; eq "$(installed)" "$A" installed
}
# The same for one commit only: ssh-keygen works again for the signature of the release.
test_ssh_keygen_that_breaks_once_hides_no_revocation() {
  local r n
  revoke_and_release
  broken_git "$r" 1 false
  PATH=$T/bin:$PATH check
  eq $rc 1 rc; has "cannot check the signature of $r"; eq "$(installed)" "$A" installed
}

# What git and ssh-keygen (OpenSSH 8.9 to 10.6) print, with exit code 1. "answered" decides if this is an answer.
test_answers_of_ssh_keygen() {
  local good='Good "git" signature with ED25519 key SHA256:x' no='No principal matched.' bad='Could not verify signature.'
  local cr=$'\r' nl=$'\n' t
  eval "$(sed -n '/^answered() {/,/^}/p' "$deploy/agent-sign-update")"
  for t in "$good$nl$no" "$good$nl/x/signers:1: invalid key$cr$nl$no" \
    "$bad${nl}Signature verification failed: incorrect signature$cr" \
    "$bad${nl}Signature verification failed: error in libcrypto$cr" \
    "$bad$nl$no${nl}Signature verification failed: incorrect signature$cr" \
    "$bad${nl}Couldn't parse signature: missing footer$cr${nl}sig_find_principals: sshsig_armor: invalid format$cr$nl$no" \
    "$bad${nl}sig_find_principals: sshsig_get_pubkey: unknown or unsupported key type$cr$nl$no" \
    "$bad${nl}/x/signers:1: key is not permitted for use in signature namespace \"git\"$cr" \
    "$bad${nl}Couldn't read signature file: invalid format$cr$nl$no" \
    "$bad${nl}Couldn't verify signature: unsupported RSA signature algorithm x: memory allocation failed$cr" \
    "$bad${nl}sshsig_check_hashalg: unsupported hash algorithm \"x: memory allocation failed\"$cr"; do
    answered "$t" || fail "no answer: $t"
  done
  for t in "" "$good" "error: could not create temporary file: No space left on device" \
    "error: ssh-keygen died of signal 11$nl$good" "error: ssh-keygen died of signal 9$nl$bad" \
    "$good${nl}Unable to open allowed keys file \"/x\": Too many open files$cr${nl}sig_find_principals: sshsig_find_principal: Too many open files$cr$nl$no" \
    "$good${nl}Unable to read allowed keys file \"/x\": Input/output error$cr$nl$no" \
    "$good${nl}Couldn't read signature file: No such file or directory$cr$nl$no" \
    "$good${nl}sig_find_principals: sshsig_get_pubkey: memory allocation failed$cr$nl$no" \
    "$bad${nl}Signature verification failed: memory allocation failed$cr" \
    "$bad${nl}sshsig_wrap_verify: sshbuf_new failed$cr" "$bad${nl}sshsig_dearmor: sshbuf_new() failed$cr" \
    "$bad${nl}hash_file: read: Input/output error$cr" \
    "$bad${nl}sshsig_verify_fd: hash_file: unexpected internal error$cr" \
    "/usr/bin/ssh-keygen: error while loading shared libraries: libcrypto.so.3: failed to map segment"; do
    if answered "$t"; then fail "an answer: $t"; fi
  done
}

# Real broken signatures of the good key and of a stranger. None of them stops the updates.
test_broken_ssh_signature_stops_nothing() {
  local n k sig
  signer second > "$T/work/allowed_signers"; commit none "Revoke the good key" > /dev/null
  for k in good stranger; do
    # Of other data, for another namespace, cut, with no end, and with no base64.
    for sig in "$(echo x | ssh-keygen -q -Y sign -n git -f "$top/$k" 2>/dev/null)" \
      "$(echo x | ssh-keygen -q -Y sign -n file -f "$top/$k" 2>/dev/null)"; do
      broken "${sig//$'\n'/$'\n' }"
    done
    broken "$(sed '4d;s/^\([^-]\)/ \1/;s/^\(-----END\)/ \1/' <<< "$sig")"
    broken "$(sed '$d;s/^\([^-]\)/ \1/' <<< "$sig")"
  done
  broken "-----BEGIN SSH SIGNATURE-----"
  broken $'-----BEGIN SSH SIGNATURE-----\n !!!!\n -----END SSH SIGNATURE-----'
  { signer good; signer second; } > "$T/work/allowed_signers"
  n=$(commit good "Agent Sign release: after broken signatures")
  check; eq $rc 0 rc; eq "$(installed)" "$n" installed
}

# A merge with --no-ff: the signed merge vouches for the unsigned commit of the branch.
test_revoked_in_a_merge() {
  local r n
  git -C "$T/work" checkout -q -b topic
  signer good > "$T/work/allowed_signers"; commit none "Revoke the second key" > /dev/null
  git -C "$T/work" checkout -q main
  git -C "$T/work" -c user.signingkey="$top/good" merge -q --no-ff -S -m "Merge the branch" topic
  r=$(git -C "$T/work" rev-parse HEAD)
  { signer good; signer second; } > "$T/work/allowed_signers"
  n=$(commit second "Agent Sign release: signed by the revoked key")
  check; eq $rc 1 rc; has "refuse $n: $r revoked the key"; eq "$(installed)" "$A" installed
  n=$(commit good "Agent Sign release: signed by the good key")
  check; eq $rc 0 rc; eq "$(installed)" "$n" installed
}

# A signed commit with no file, or with a link in its place, holds no key.
test_signed_commit_without_the_file() {
  local r n
  rm "$T/work/allowed_signers"; ln -s relay "$T/work/allowed_signers"
  r=$(commit good "A link")
  rm "$T/work/allowed_signers"; { signer good; signer second; } > "$T/work/allowed_signers"
  n=$(commit second "Agent Sign release: two")
  check; eq $rc 1 rc; has "refuse $n: $r revoked the key"; eq "$(installed)" "$A" installed
}

# A key that a signed commit adds can revoke another key.
test_revoked_by_an_added_key() {
  local r n
  { signer good; signer second; signer stranger; } > "$T/work/allowed_signers"
  commit good "Add a key" > /dev/null
  { signer good; signer stranger; } > "$T/work/allowed_signers"
  r=$(commit stranger "Revoke the second key")
  { signer good; signer second; } > "$T/work/allowed_signers"
  n=$(commit second "Agent Sign release: signed by the revoked key")
  check; eq $rc 1 rc; has "refuse $n: $r revoked the key"; eq "$(installed)" "$A" installed
}

test_key_retires_itself() {
  signer second > "$T/work/allowed_signers"
  local n; n=$(commit good "Agent Sign release: the last one of this key")
  check; eq $rc 0 rc; eq "$(installed)" "$n" installed
  n=$(commit good "Agent Sign release: too late"); check; eq $rc 1 rc
  n=$(commit second "Agent Sign release: the next key"); check; eq "$(installed)" "$n" installed
}

test_link_in_the_source() {
  ln -s /etc/hostname "$T/work/relay/link"
  commit good "Agent Sign release: with a link" > /dev/null
  check; eq $rc 1 rc; has "not a regular file"; eq "$(installed)" "$A" installed
}

test_missing_file_in_the_source() {
  rm "$T/work/relay/deploy/agent-sign-update.timer"
  commit good "Agent Sign release: no timer" > /dev/null
  check; eq $rc 1 rc; has "has no relay/deploy/agent-sign-update.timer"; eq "$(installed)" "$A" installed
}

test_no_network_for_the_modules() {
  local n; n=$(commit good "Agent Sign release: two")
  touch "$T/ctl/offline"
  for _ in 1 2 3 4; do check; eq $rc 1 rc; done
  status; has "failed: could not get the Go toolchain or the modules for $n"
  rm "$T/ctl/offline"
  check; eq $rc 0 rc; eq "$(installed)" "$n" installed
}

test_no_network_for_git() {
  mv "$T/repo.git" "$T/away"
  check; eq $rc 1 rc
  status; has "failed: cannot read main"
  mv "$T/away" "$T/repo.git"
  # What a broken run left does not matter: every clone is new.
  mkdir -p "$R/var/lib/agent-sign-update-check/src.git" "$R/var/lib/agent-sign-update/src.git"
  touch "$R/var/lib/agent-sign-update-check/src.git/config.lock"
  local n; n=$(commit good "Agent Sign release: two")
  check; eq $rc 0 rc; eq "$(installed)" "$n" installed
}

test_failed_build() {
  local n t f=$R/etc/agent-sign/update/build-failed
  touch "$T/work/relay/broken"
  n=$(commit good "Agent Sign release: broken")
  for _ in 1 2 3; do check; eq $rc 1 rc; has "the build of $n failed"; done
  check; eq $rc 0 "rc, 4th check"; has "skip $n for now"
  status; has "Build failed: $n, 3 tries"; eq "$(installed)" "$A" installed
  # One day later it tries again. `now` and `enable` try at once.
  read -r _ _ t < "$f"
  echo "$n 3 $((t - 90000))" > "$f"
  check; eq $rc 1 "rc, one day later"
  check; eq $rc 0 "rc, after the daily try"
  upd now > "$T/out"
  [ ! -e "$f" ] || fail "now kept build-failed"
  rm "$T/work/relay/broken"
  n=$(commit good "Agent Sign release: repaired"); check; eq "$(installed)" "$n" installed
}

# The files of a failed or killed build can fill the disk, so they go at the end of the run, or before the next fetch.
test_files_of_a_failed_build() {
  local n s=$R/var/lib/agent-sign-update how
  touch "$T/work/relay/broken"
  n=$(commit good "Agent Sign release: broken")
  check; eq $rc 1 rc; has "the build of $n failed"
  eq "$(ls -A "$s")" "" "files left by a failed build"
  # The build user can put links in its folder. The files behind them stay.
  mkdir "$T/keep"; echo keep > "$T/keep/file"
  for how in finish recover; do
    mkdir -p "$s/work/go"
    ln -s "$T/keep" "$s/work/go/link"; ln -s "$T/keep" "$s/stage.tmp"; ln -s "$T/keep" "$s/stage"
    SERVICE_RESULT=signal upd $how > "$T/out" 2>&1 || fail "$how"
    eq "$(ls -A "$s")" "" "files left by $how"
    eq "$(cat "$T/keep/file")" keep "$how: the file behind the links"
  done
}

test_rollback_of_a_bad_relay() {
  local n
  echo "# new" >> "$T/work/relay/deploy/agent-sign.service"
  touch "$T/work/relay/crash"
  n=$(commit good "Agent Sign release: crashes")
  check; eq $rc 1 rc; has "did not stay up"
  eq "$(installed)" "$A" installed; eq "$(active)" active relay
  cmp "$deploy/agent-sign.service" "$R/etc/systemd/system/agent-sign.service" || fail "the unit did not roll back"
  eq "$(cat "$R/etc/agent-sign/update/commit")" "$A" commit
  status; has "Skipped (failed): $n"
  check; eq $rc 0 "rc, next check"; has "skip $n"
  rm "$T/work/relay/crash"
  n=$(commit good "Agent Sign release: repaired")
  check; eq $rc 0 rc; eq "$(installed)" "$n" installed
  [ ! -e "$R/etc/agent-sign/update/failed-commits" ] || fail "failed-commits stays"
}

# Kills the install step after the swap, in the check of the new relay.
interrupt_install() {
  { upd recover && upd fetch && upd build; } > "$T/out" 2>&1
  AGENT_SIGN_UPDATE_SETTLE=60 AGENT_SIGN_UPDATE_ANSWER_WAIT=60 setsid "$R/usr/local/sbin/agent-sign-update" install &
  local p=$! i=0
  until [ "$(installed)" = "$1" ] && grep -q '^restart' "$T/systemctl.log"; do
    i=$((i + 1)); [ $i -lt 100 ] || fail "the install did not start"
    sleep 0.1
  done
  kill -9 -- "-$p"
  wait $p 2>/dev/null || true
}

test_interrupted_install() {
  local n mode
  touch "$T/work/relay/crash"
  n=$(commit good "Agent Sign release: crashes")
  for mode in finish power-loss; do
    : > "$T/systemctl.log"
    interrupt_install "$n" > "$T/out" 2>&1
    eq "$(installed)" "$n" "$mode: installed after the kill"
    status; has "WARNING: an install runs now, or it was interrupted"
    if [ $mode = finish ]; then
      SERVICE_RESULT=signal upd finish > "$T/out" 2>&1
      eq "$(installed)" "$A" "$mode: installed"; eq "$(active)" active "$mode: relay"
      status; has "failed: the install of $n was interrupted"
      [ ! -e "$R/etc/agent-sign/update/failed-commits" ] || fail "an interruption marked the commit"
    fi
  done
  # After a power loss the next check rolls back, tries the commit, and rolls back again.
  check; eq $rc 1 rc
  has "the install of $n was interrupted"
  eq "$(installed)" "$A" installed; eq "$(active)" active relay
}

test_start_limit() {
  local n; n=$(commit good "Agent Sign release: two")
  # The relay crashed until systemd refused the next start.
  echo failed > "$T/sd/ActiveState"; touch "$T/sd/limit"
  check; eq $rc 0 rc; eq "$(installed)" "$n" installed; eq "$(active)" active relay
}

test_daemon_reload_fails() {
  local n; n=$(commit good "Agent Sign release: two")
  touch "$T/ctl/reload-fails"
  check; eq $rc 1 rc; eq "$(installed)" "$A" installed
  [ ! -e "$R/etc/agent-sign/update/installing" ] || fail "the installing marker stays"
  # The relay runs all the time from its old files.
  if grep -q ^restart "$T/systemctl.log"; then fail "it restarted the relay"; fi
  status; has "daemon-reload failed"; has "Install failed: $n, 1 tries"
  rm "$T/ctl/reload-fails"
  check; eq $rc 0 rc; eq "$(installed)" "$n" "installed when systemd works again"
}

test_stopped_relay_stays_stopped() {
  local n
  stop-relay
  n=$(commit good "Agent Sign release: two")
  check; eq $rc 0 rc; has "you stopped it"
  eq "$(installed)" "$n" installed; eq "$(active)" inactive relay
}

test_relay_down_before() {
  local n
  touch "$T/ctl/bad-config"; echo activating > "$T/sd/ActiveState"
  n=$(commit good "Agent Sign release: two")
  for _ in 1 2 3; do check; eq $rc 1 rc; has "It was down before too"; done
  [ ! -e "$R/etc/agent-sign/update/failed-commits" ] || fail "the commit is marked as failed"
  check; eq $rc 0 "rc, 4th check"; has "skip $n for now"
  status; has "Install failed: $n, 3 tries"
  rm "$T/ctl/bad-config"
  upd now > /dev/null
  check; eq $rc 0 rc; eq "$(installed)" "$n" installed
}

test_busy_relay() {
  local n; n=$(commit good "Agent Sign release: two")
  printf 'pending 2\nmore\n' > "$T/ctl/status"
  check; eq $rc 0 rc; has "the relay is busy (pending 2)"; eq "$(installed)" "$A" installed
  status; has "$n waits"
  echo "pending 0" > "$T/ctl/status"
  check; eq "$(installed)" "$n" installed
}

# An update never fails a pending request. After a day, "status" and the devices say so.
test_relay_busy_for_a_day() {
  local n t f=$R/etc/agent-sign/update/waits-since
  commit good "Agent Sign release: two" > /dev/null
  echo "pending 1" > "$T/ctl/status"
  t=$(($(date +%s) - 100000)); echo $t > "$R/etc/agent-sign/update/last-good"
  check; eq $rc 0 rc; eq "$(installed)" "$A" installed; [ -s "$f" ] || fail "no time of the wait"
  status; has "WARNING: no check was successful since"
  # A newer release does not start a new wait.
  n=$(commit good "Agent Sign release: three")
  echo $t > "$f"; : > "$T/systemctl.log"
  check; eq $rc 0 rc; eq "$(installed)" "$A" "installed with a pending request"
  if grep -q ^restart "$T/systemctl.log"; then fail "it restarted the relay with a pending request"; fi
  state on waiting "$n" "(pending 1) at each check for more than a day"
  state on waiting "$n" "Or stop the relay"
  echo "pending 0" > "$T/ctl/status"
  check; eq $rc 0 rc; eq "$(installed)" "$n" "installed after the last request"
  [ ! -e "$f" ] || fail "the time of the wait stays"
  status; if grep -q WARNING "$T/out"; then fail "a warning after an install"; fi
}

# The build user can leave what it wants. Root takes only the two binaries from it.
test_forged_stage() {
  local n s=$R/var/lib/agent-sign-update/stage
  n=$(commit good "Agent Sign release: two")
  forge() { mkdir -p "$s/deploy"; echo evil | tee "$s/deploy/agent-sign-update" "$s/allowed_signers" > "$s/commit"; }
  BEFORE_INSTALL=forge check; eq $rc 0 rc
  cmp "$deploy/agent-sign-update" "$R/usr/local/sbin/agent-sign-update" || fail "root installed a script of the build user"
  cmp "$T/work/allowed_signers" "$R/etc/agent-sign/update/allowed_signers" || fail "root pinned keys of the build user"
  eq "$(cat "$R/etc/agent-sign/update/commit")" "$n" commit
  commit good "Agent Sign release: three" > /dev/null
  forge() { ln -sf /etc/hostname "$s/agent-sign-git"; }
  BEFORE_INSTALL=forge check; eq $rc 1 rc; has "not a regular file"; eq "$(installed)" "$n" installed
  # With no checked source, a stage alone installs nothing.
  mkdir -p "$s"; cp "$R/usr/local/bin/agent-sign" "$s/"
  upd install; eq "$(installed)" "$n" installed
}

test_rollback_command() {
  local n
  if upd rollback > "$T/out" 2>&1; then fail "rollback with no backup"; fi
  signer good > "$T/work/allowed_signers"
  n=$(commit good "Agent Sign release: two"); check; eq "$(installed)" "$n" installed
  upd rollback > "$T/out" 2>&1 || fail rollback
  eq "$(installed)" "$A" installed; eq "$(active)" active relay
  # The keys of the newer commit stay pinned: a revoked key stays revoked.
  cmp "$T/work/allowed_signers" "$R/etc/agent-sign/update/allowed_signers" || fail "the pinned keys went back"
  if upd rollback > "$T/out" 2>&1; then fail "a second rollback"; fi
  check; eq $rc 0 rc; has "skip $n"; eq "$(installed)" "$A" installed
  [ ! -e "$R/usr/local/lib/agent-sign/backup" ] || fail "the copy for the roll back stays"
  n=$(commit good "Agent Sign release: three"); check; eq "$(installed)" "$n" installed
}

test_owner_restarts_the_relay_in_the_check() {
  local n
  echo 0 > "$T/sd/restarts"
  echo owner > "$T/ctl/new-pids"
  n=$(commit good "Agent Sign release: two"); check; eq $rc 0 rc; eq "$(installed)" "$n" installed
  # A crash still counts, also after a restart of the owner.
  printf 'owner\ncrash\n' > "$T/ctl/new-pids"
  commit good "Agent Sign release: three" > /dev/null; check; eq $rc 1 "rc after a crash"; eq "$(installed)" "$n" "installed after a crash"
  # A systemd that does not count: each new process is a crash, as before.
  rm "$T/sd/restarts"; echo owner > "$T/ctl/new-pids"
  commit good "Agent Sign release: four" > /dev/null; check; eq $rc 1 "rc with no count"; eq "$(installed)" "$n" "installed with no count"
}

# A power loss in the swap must find the marker on the disk.
test_marker_is_on_the_disk_before_a_swap() {
  local n; n=$(commit good "Agent Sign release: two"); check; eq "$(installed)" "$n" installed
  grep -q "$A" "$T/marker-synced" || fail "the install did not sync the marker before the swap"
  rm "$T/marker-synced"
  upd rollback > "$T/out" 2>&1 || fail rollback
  grep -qs "$n" "$T/marker-synced" || fail "the rollback did not sync the marker before the swap"
}

test_status_warns_about_old_checks() {
  echo $(($(date +%s) - 100000)) > "$R/etc/agent-sign/update/last-good"
  status; has "WARNING: no check was successful since"
  check; status
  if grep -q WARNING "$T/out"; then fail "a warning after a good check"; fi
}

# manual <version>: replaces the relay by hand.
manual() { fake-relay "$1" 0 > "$T/manual"; chmod 755 "$T/manual"; mv "$T/manual" "$R/usr/local/bin/agent-sign"; }

# A mirror that is behind must not undo an install by hand.
test_no_release_below_the_installed_one() {
  local n v
  n=$(commit good "Agent Sign release: 1.9.0 old mirror")
  for v in 1.10 1.9.1 2 2.0.0; do
    manual "$v+$(printf '%040d' 7)"
    check; eq $rc 1 "rc with $v installed"; eq "$(installed)" "$(printf '%040d' 7)" "installed with $v"
    has "refuse $n: its version 1.9.0 is lower than the installed version $v"
  done
  status; has "failed: refuse $n"; state on failed "$n" "is lower than"
  # The same version, a lower one, and one that is no number.
  for v in 1.9.0 1.9 1.8.9 dev; do
    manual "$v+$(printf '%040d' 7)"
    check; eq $rc 0 "rc with $v installed"; eq "$(installed)" "$n" "installed over $v"
  done
}

test_manual_relay_is_kept_after_failures() {
  touch "$T/work/relay/crash"
  local v
  # A version of build.sh, and a full commit ID.
  for v in manual-E "$(printf '%040d' 7)"; do
    commit good "Agent Sign release: crashes" > /dev/null
    check; eq $rc 1 rc
    manual "$v"
    commit good "Agent Sign release: crashes too" > /dev/null
    check; eq $rc 1 rc; has "Rolled back"
    eq "$(installed)" "$v" installed
  done
}

# After "enable" with the older commit again, the backup of that commit is not the last good relay.
test_enable_an_older_commit_again() {
  local n; n=$(commit good "Agent Sign release: two"); check; eq "$(installed)" "$n" installed
  upd enable "$A" --repo "$T/repo.git" > "$T/out" 2>&1 || fail enable
  touch "$T/work/relay/crash"; commit good "Agent Sign release: crashes" > /dev/null
  check; eq $rc 1 rc; eq "$(installed)" "$n" installed
}

test_rollback_command_after_a_failed_release() {
  local n c
  n=$(commit good "Agent Sign release: two"); check; eq "$(installed)" "$n" installed
  touch "$T/work/relay/crash"
  c=$(commit good "Agent Sign release: crashes"); check; eq $rc 1 rc; eq "$(installed)" "$n" installed
  upd rollback > "$T/out" 2>&1 || fail rollback
  eq "$(installed)" "$A" installed; eq "$(active)" active relay
  status; has "Skipped (failed): $c $n"
  # The failed release and the release before it both stay skipped.
  check; eq $rc 0 rc; has "skip $c"; eq "$(installed)" "$A" installed
  git -C "$T/repo.git" update-ref refs/heads/main "$n"
  check; eq $rc 0 rc; has "skip $n"; eq "$(installed)" "$A" installed
}

test_request_during_the_slow_work() {
  local n; n=$(commit good "Agent Sign release: two")
  touch "$T/ctl/request-in-sync"
  check; eq $rc 0 rc; has "the relay is busy (pending 1)"
  eq "$(installed)" "$A" installed
  if grep -q ^restart "$T/systemctl.log"; then fail "it restarted the relay with a pending request"; fi
  eq "$(find "$R/usr" "$R/etc" -name '*new*' -o -name backup)" "" "files left by the install"
  rm "$T/ctl/request-in-sync"; echo "pending 0" > "$T/ctl/status"
  check; eq "$(installed)" "$n" installed
}

test_killed_in_the_swap() {
  local n
  echo "# new" >> "$T/work/relay/deploy/agent-sign.service"
  n=$(commit good "Agent Sign release: two")
  { upd recover && upd fetch && upd build; } > "$T/out" 2>&1
  echo "$R/usr/local/bin/agent-sign-git" > "$T/ctl/mv-kills"
  setsid "$R/usr/local/sbin/agent-sign-update" install > "$T/out" 2>&1 &
  wait $! 2>/dev/null || true
  rm "$T/ctl/mv-kills"
  eq "$(installed)" "$n" "the first file"; eq "$(cat "$R/usr/local/bin/agent-sign-git")" "git $A" "the second file"
  [ -s "$R/etc/agent-sign/update/installing" ] || fail "no marker before the first swap"
  upd recover > "$T/out" 2>&1 || fail recover
  eq "$(installed)" "$A" installed; eq "$(cat "$R/usr/local/bin/agent-sign-git")" "git $A" agent-sign-git
  cmp "$deploy/agent-sign.service" "$R/etc/systemd/system/agent-sign.service" || fail "the unit"
  eq "$(find "$R/usr" "$R/etc" -name '*new*' -o -name backup -o -name installing)" "" "files left"
  check; eq $rc 0 rc; eq "$(installed)" "$n" installed
}

# A release that retires its own key, and a kill after the install pinned the new keys.
test_killed_after_the_new_keys() {
  local n
  signer second > "$T/work/allowed_signers"
  n=$(commit good "Agent Sign release: the last one of this key")
  { upd recover && upd fetch && upd build; } > "$T/out" 2>&1
  echo "$R/etc/agent-sign/update/commit" > "$T/ctl/mv-kills"
  setsid "$R/usr/local/sbin/agent-sign-update" install > "$T/out" 2>&1 &
  wait $! 2>/dev/null || true
  rm "$T/ctl/mv-kills"
  cmp -s "$T/work/allowed_signers" "$R/etc/agent-sign/update/allowed_signers" || fail "the kill came too early"
  SERVICE_RESULT=signal upd finish > "$T/out" 2>&1
  eq "$(installed)" "$A" installed; eq "$(cat "$R/etc/agent-sign/update/commit")" "$A" commit
  check; eq $rc 0 rc; eq "$(installed)" "$n" "installed by the next check"
}

# After a power loss, the boot puts back the files, and then systemd starts the relay.
test_boot_after_a_power_loss() {
  local n
  touch "$T/work/relay/crash"; n=$(commit good "Agent Sign release: crashes")
  interrupt_install "$n" > "$T/out" 2>&1
  : > "$T/systemctl.log"
  upd boot > "$T/out" 2>&1 || fail boot
  eq "$(installed)" "$A" installed
  if grep -q ^restart "$T/systemctl.log"; then fail "it started the relay"; fi
  [ ! -e "$R/etc/agent-sign/update/installing" ] || fail "the marker stays"
  status; has "failed: the install of $n was interrupted"
  upd boot || fail "boot with nothing to do"
}

# The state for the paired devices, in each step and after each result.
test_state_for_the_devices() {
  local n m
  state on idle "" ""
  n=$(commit good "Agent Sign release: 1.4.0 and more text")
  upd recover; upd fetch > "$T/out" 2>&1; state on building "$n" ""
  upd build > "$T/out" 2>&1; echo "pending 1" > "$T/ctl/status"
  upd install > "$T/out" 2>&1; state on waiting "$n" ""
  SERVICE_RESULT=success upd finish; state on waiting "$n" "the relay was busy"
  echo "pending 0" > "$T/ctl/status"
  check; eq "$("$R/usr/local/bin/agent-sign" version)" "agent-sign 1.4.0+$n" version
  state on idle "" ""
  eq "$(json | sed 's/.*"checked"://;s/}//')" "$(cut -d' ' -f1 "$R/etc/agent-sign/update/last-check")" checked
  m=$(commit good "Fix a typo"); check; state on not_release "$m" ""
  touch "$T/work/relay/crash"; n=$(commit good "Agent Sign release: crashes")
  check; state on failed "$n" "did not stay up. Rolled back."
  # The next check skips it. The reason stays, also after a boot, which empties /run.
  check; has "skip $n"; state on failed "$n" "did not stay up. Rolled back."
  rm -r "$R/run/agent-sign-update"; upd boot > "$T/out" 2>&1; state on failed "$n" "did not stay up"
  eq "$(ls -A "$R/run/agent-sign-update")" status.json "files in the folder"
  upd disable > "$T/out"; state off failed "$n" "did not stay up"
}
test_state_while_it_installs() {
  touch "$T/work/relay/crash"
  local n; n=$(commit good "Agent Sign release: crashes")
  interrupt_install "$n" > "$T/out" 2>&1
  state on installing "$n" ""
  SERVICE_RESULT=signal upd finish > "$T/out" 2>&1
  state on failed "$n" "was interrupted"
  check; upd rollback > "$T/out" 2>&1 || true
}
test_state_after_a_rollback() {
  local n; n=$(commit good "Agent Sign release: two"); check
  upd rollback > "$T/out" 2>&1 || fail rollback
  state on failed "$n" "the owner of the server rolled it back"
  check; state on failed "$n" "the owner of the server rolled it back"
}
# The error goes to other machines: no path, no URL, no password, and always valid JSON.
test_state_has_no_private_text() {
  sed -i "s|^repo=.*|repo=https://user:secret@example.invalid/x.git|" "$R/etc/agent-sign/update/source"
  printf '%s\n' '5 failed cannot fetch main from https://user:secret@example.invalid/x.git: "/root/.key" \n ssh://a:secret@h bad' \
    > "$R/etc/agent-sign/update/last-check"
  upd boot > "$T/out" 2>&1
  state on failed "" "cannot fetch main from the source"
  case $(json) in *secret* | *root* | *\\*) fail "private text: $(json)" ;; esac
  sed -i "s|^repo=.*|repo=me@host:source|" "$R/etc/agent-sign/update/source"
  echo "5 failed cannot fetch main from me@host:source" > "$R/etc/agent-sign/update/last-check"
  upd boot > "$T/out" 2>&1
  eq "$(json)" '{"mode":"on","state":"failed","target":"","error":"cannot fetch main from the source","checked":5}' json
}

# A paired device asked for a check. The unit removed the request before this step.
test_request() {
  local u=$R/etc/agent-sign/update t
  export AGENT_SIGN_UPDATE_REQUEST_GAP=1
  echo "$A 3 $(date +%s)" | tee "$u/build-failed" > "$u/install-failed"; echo "$A" > "$u/failed-commits"
  t=$(date +%s%N); upd request > "$T/out" 2>&1 || fail request
  [ $(($(date +%s%N) - t)) -ge 1000000000 ] || fail "it did not hold back the next start"
  grep -qx "start --no-block agent-sign-update.service" "$T/systemctl.log" || fail "no check"
  [ -e "$u/build-failed" ] && [ -e "$u/install-failed" ] || fail "a device cleared the tries of a failed release"
  [ -e "$u/failed-commits" ] || fail "a device made a bad release count as good"
  upd now > "$T/out" 2>&1 || fail now
  [ ! -e "$u/build-failed" ] && [ ! -e "$u/install-failed" ] || fail "the owner did not clear the tries"
  : > "$T/systemctl.log"; rm "$T/sd/timer"
  upd request > "$T/out" 2>&1 || fail "request with updates off"
  has "updates are off"
  if grep -q ^start "$T/systemctl.log"; then fail "a device started an update that is off"; fi
}
# A check that runs can have read the branch before the request. So the request gives a new check.
test_request_during_a_check() {
  local p
  export AGENT_SIGN_UPDATE_REQUEST_GAP=0 AGENT_SIGN_UPDATE_REQUEST_POLL=0.1
  : > "$T/systemctl.log"; echo activating > "$T/ctl/updater-state"
  upd request > "$T/out" 2>&1 & p=$!
  sleep 1
  if grep -q ^start "$T/systemctl.log"; then fail "the start joins the check that runs"; fi
  rm "$T/ctl/updater-state"; wait $p || fail request
  grep -qx "start --no-block agent-sign-update.service" "$T/systemctl.log" || fail "no new check"
  # The owner turns the updates off during the wait.
  : > "$T/systemctl.log"; echo active > "$T/ctl/updater-state"
  upd request > "$T/out" 2>&1 & p=$!
  sleep 0.5; rm "$T/sd/timer" "$T/ctl/updater-state"; wait $p || fail request
  has "updates are off"
  if grep -q ^start "$T/systemctl.log"; then fail "it started an update that is off"; fi
}
# Root must not touch what the relay's user can put in its folder.
test_request_units() {
  local s=$deploy/agent-sign-update-request.service
  grep -qx "User=agent-sign" "$s" || fail "the request is not removed as the relay's user"
  eq "$(grep -c "/run/agent-sign/" "$s")" 1 "lines with the folder"
  grep -qx "ExecStartPre=-/bin/rm -rf -- /run/agent-sign/update-request" "$s" || fail "the removal"
  if grep -q '^[^#]*/update-request' "$deploy/agent-sign-update"; then fail "the root script names the request"; fi
}

test_failed_swap() {
  local n; n=$(commit good "Agent Sign release: two")
  echo "$R/usr/local/bin/agent-sign-git" > "$T/ctl/mv-fails"
  check; eq $rc 1 rc
  # The roll back cannot move the file either. The marker stays, and a later check tries again.
  has "could not put back the files"
  [ -s "$R/etc/agent-sign/update/installing" ] || fail "no marker after a failed roll back"
  rm "$T/ctl/mv-fails"
  check; eq $rc 0 rc; has "the install of $n was interrupted"; eq "$(installed)" "$n" installed
}

# The install ended, but the marker is still there.
test_marker_of_a_complete_install() {
  local n; n=$(commit good "Agent Sign release: two"); check
  echo "$n 1" > "$R/etc/agent-sign/update/installing"
  : > "$T/systemctl.log"
  check; eq $rc 0 rc; has "up to date at $n"; eq "$(installed)" "$n" installed
  [ ! -e "$R/etc/agent-sign/update/installing" ] || fail "the marker stays"
  if grep -q interrupted "$T/out" || grep -q ^restart "$T/systemctl.log"; then fail "it rolled back a good install"; fi
}

test_relay_that_does_not_answer() {
  local n
  touch "$T/work/relay/mute"
  n=$(commit good "Agent Sign release: does not answer")
  check; eq $rc 1 rc; has "did not stay up. Rolled back. $n is skipped"
  eq "$(installed)" "$A" installed
  # The old relay does not answer after the roll back either.
  touch "$T/ctl/mute"
  commit good "Agent Sign release: does not answer" > /dev/null
  check; eq $rc 1 rc
  has "ERROR: the relay does not answer after the roll back"
  has "The roll back had a problem too."
}

# A relay from before apns.sandbox does not start with that field.
test_rollback_with_a_newer_config() {
  local n bad config=$R/etc/agent-sign/config.json
  restart() { systemctl reset-failed agent-sign; systemctl restart agent-sign; }
  touch "$T/work/relay/sandbox" "$T/work/relay/crash"
  bad=$(commit good "Agent Sign release: knows the field, and crashes")
  # Too early: the installed relay does not know the field yet.
  echo '{"apns":{"sandbox":{}}}' > "$config"
  check; eq $rc 1 rc; has "ERROR: the relay does not answer after the roll back. Look at: journalctl -u agent-sign"
  eq "$(installed)" "$A" installed; eq "$(active)" activating relay
  state on failed "$bad" "did not stay up. The roll back had a problem too."
  status; has "The roll back had a problem too."; has "Skipped (failed): $bad"
  [ ! -e "$R/etc/agent-sign/update/installing" ] || fail "the marker stays"
  echo '{"apns":{}}' > "$config"; restart; eq "$(active)" active "relay without the field"

  # In the right order the field is no problem for the automatic roll back.
  rm "$T/work/relay/crash"
  n=$(commit good "Agent Sign release: knows the field")
  check; eq $rc 0 rc; eq "$(installed)" "$n" installed
  echo '{"apns":{"sandbox":{}}}' > "$config"; restart; eq "$(active)" active "relay with the field"
  touch "$T/work/relay/crash"
  commit good "Agent Sign release: crashes" > /dev/null
  check; eq $rc 1 rc; has "did not stay up. Rolled back."
  eq "$(installed)" "$n" "installed after the roll back"; eq "$(active)" active "relay after the roll back"

  # The command goes back to the relay that does not know the field.
  if upd rollback > "$T/out" 2>&1; then fail "a rollback to a relay that does not start"; fi
  has "ERROR: the relay does not answer after the roll back"; eq "$(installed)" "$A" "installed after rollback"
  echo '{"apns":{}}' > "$config"; restart; eq "$(active)" active "relay after rollback"
}

test_stopped_during_the_check() {
  local n; n=$(commit good "Agent Sign release: two")
  touch "$T/ctl/stop-in-sleep"
  check; eq $rc 0 rc; has "you stopped the relay"
  eq "$(active)" inactive relay; eq "$(installed)" "$A" installed
  status; if grep -q "Skipped\|Install failed" "$T/out"; then fail "it blames the commit"; fi
  rm "$T/ctl/stop-in-sleep"
  check; eq "$(installed)" "$n" installed; eq "$(active)" inactive relay
}

test_stopped_after_an_interruption() {
  local n how
  touch "$T/work/relay/crash"; n=$(commit good "Agent Sign release: crashes")
  for how in stopped disabled; do
    : > "$T/systemctl.log"
    interrupt_install "$n" > "$T/out" 2>&1
    if [ $how = stopped ]; then stop-relay; else rm "$T/sd/enabled"; fi
    : > "$T/systemctl.log"
    upd recover > "$T/out" 2>&1 || fail recover
    eq "$(installed)" "$A" "$how: installed"
    if grep -q ^restart "$T/systemctl.log"; then fail "it started a relay that is $how"; fi
    echo active > "$T/sd/ActiveState"
  done
}

# A process that ends with exit code 0 looks like a stopped unit. It is a bad release.
test_relay_that_ends() {
  touch "$T/work/relay/ends"
  local n; n=$(commit good "Agent Sign release: ends")
  check; eq $rc 1 rc; has "$n is skipped"
  eq "$(installed)" "$A" installed; eq "$(active)" active relay
}

test_manual_install_after_an_interruption() {
  local n
  touch "$T/work/relay/crash"; n=$(commit good "Agent Sign release: crashes")
  interrupt_install "$n" > "$T/out" 2>&1
  manual manual-E; echo active > "$T/sd/ActiveState"
  upd enable "$A" --repo "$T/repo.git" > "$T/out" 2>&1 || fail enable
  has "keep manual-E"; eq "$(installed)" manual-E installed
  check; eq $rc 1 rc; eq "$(installed)" manual-E "installed after a bad release"
  # With no manual install, "enable" rolls back.
  : > "$T/systemctl.log"
  n=$(commit good "Agent Sign release: crashes too")
  interrupt_install "$n" > "$T/out" 2>&1
  echo activating > "$T/ctl/updater-state"
  if upd enable "$A" --repo "$T/repo.git" > "$T/out" 2>&1; then fail "enable in an update"; fi
  has "an update runs now"; rm "$T/ctl/updater-state"
  upd enable "$A" --repo "$T/repo.git" > "$T/out" 2>&1 || fail enable
  eq "$(installed)" manual-E "installed after enable"
  [ ! -e "$R/etc/agent-sign/update/installing" ] || fail "the marker stays"
}

# --- The owner edits the pinned file, or turns the updates off, while an update runs.
pins() { echo "$R/etc/agent-sign/update/allowed_signers"; }
drop_line() { sed -i '/ second$/d' "$(pins)"; }
test_deleted_line_stops_an_update_that_runs() {
  local n; n=$(commit second "Agent Sign release: two")
  BEFORE_INSTALL=drop_line check
  eq $rc 1 rc; has "you changed"; eq "$(installed)" "$A" installed
  cmp <(signer good) "$(pins)" || fail "the edit is gone"
  if grep -q ^restart "$T/systemctl.log"; then fail "it restarted the relay"; fi
  check; eq $rc 1 rc; has "refuse $n: no key"
  n=$(commit good "Agent Sign release: three"); check; eq $rc 0 rc; eq "$(installed)" "$n" installed
}
# in_sleep <command>: the updater runs it at its first sleep, which is after the swap.
in_sleep() {
  mkdir "$T/bin"
  printf '#!/bin/bash\n[ -e "$T/slept" ] || { touch "$T/slept"; %s; }\nexec /bin/sleep 0\n' "$1" > "$T/bin/sleep"
  chmod 755 "$T/bin/sleep"
}
test_deleted_line_after_the_swap() {
  commit second "Agent Sign release: two" > /dev/null
  in_sleep "sed -i '/ second\$/d' '$(pins)'"
  PATH=$T/bin:$PATH check
  [ -e "$T/slept" ] || fail "no edit"
  eq $rc 1 rc; has "you changed"; has "Rolled back"; eq "$(installed)" "$A" installed; eq "$(active)" active relay
  cmp <(signer good) "$(pins)" || fail "the edit is gone"
  [ ! -e "$R/etc/agent-sign/update/installing" ] || fail "the marker stays"
}
test_rollback_keeps_the_edit() {
  touch "$T/work/relay/mute"; commit second "Agent Sign release: does not answer" > /dev/null
  in_sleep "sed -i '/ second\$/d' '$(pins)'"
  AGENT_SIGN_UPDATE_ANSWER_WAIT=1 PATH=$T/bin:$PATH check
  eq $rc 1 rc; has "did not stay up"; eq "$(installed)" "$A" installed
  cmp <(signer good) "$(pins)" || fail "the edit is gone"
}
# An edit after a kill that came between the new keys and the end of the install.
test_recovery_keeps_the_edit() {
  local n; echo "# new" >> "$T/work/allowed_signers"; n=$(commit second "Agent Sign release: two")
  { upd recover && upd fetch && upd build; } > "$T/out" 2>&1
  echo "$R/etc/agent-sign/update/commit" > "$T/ctl/mv-kills"
  setsid "$R/usr/local/sbin/agent-sign-update" install > "$T/out" 2>&1 & wait $! 2>/dev/null || true
  rm "$T/ctl/mv-kills"; cmp "$T/work/allowed_signers" "$(pins)" || fail "the kill came too early"
  drop_line; cp "$(pins)" "$T/edited"
  SERVICE_RESULT=signal upd finish > "$T/out" 2>&1
  eq "$(installed)" "$A" installed; eq "$(cat "$R/etc/agent-sign/update/commit")" "$A" commit
  cmp "$T/edited" "$(pins)" || fail "the edit is gone"
  check; eq $rc 1 rc; has "refuse $n: no key"
}
# start_install: runs the install as the process group that the stub of "systemctl stop" kills.
start_install() {
  { upd recover && upd fetch && upd build; } > "$T/out" 2>&1
  : > "$T/systemctl.log"
  setsid "$R/usr/local/sbin/agent-sign-update" install > "$T/install.log" 2>&1 & echo $! > "$T/ctl/updater-pid"
  echo activating > "$T/ctl/updater-state"
}
until_true() { local i=0; until "$@"; do i=$((i + 1)); [ $i -lt 100 ] || fail "no: $*"; sleep 0.1; done; }
test_disable_stops_an_update_that_waits() {
  local n; n=$(commit second "Agent Sign release: two")
  echo "pending 1" > "$T/ctl/status"
  AGENT_SIGN_UPDATE_IDLE_WAIT=60 start_install
  until_true grep -q '"state":"waiting"' "$R/run/agent-sign-update/status.json"
  upd disable > "$T/out" 2>&1 || fail disable
  has "Automatic updates are off"; has "$A"
  grep -qx "stop agent-sign-update-request.service" "$T/systemctl.log" || fail "a request can still start an update"
  [ ! -e "$T/ctl/updater-pid" ] || fail "the update still runs"
  eq "$(installed)" "$A" installed; state off failed "" "stopped before its end"
}
test_disable_rolls_back_an_update_that_installs() {
  local n; n=$(commit second "Agent Sign release: two")
  AGENT_SIGN_UPDATE_SETTLE=60 start_install
  until_true grep -q ^restart "$T/systemctl.log"
  eq "$(installed)" "$n" "installed before disable"
  upd disable > "$T/out" 2>&1 || fail disable
  eq "$(installed)" "$A" installed; eq "$(active)" active relay
  eq "$(cat "$R/etc/agent-sign/update/commit")" "$A" commit
}
test_disable_with_an_update_that_does_not_stop() {
  echo activating > "$T/ctl/updater-state"
  if upd disable > "$T/out" 2>&1; then fail "disable"; fi
  has "an update still runs"
}

# --- A key that the owner deleted from the pinned file by hand
test_deleted_key_stays_out() {
  local n i
  drop_line
  # The second release tests that the key stays out for good.
  for i in 1 2; do
    n=$(commit good "Agent Sign release: usual $i"); check
    eq $rc 0 rc; eq "$(installed)" "$n" installed; has "leave out"; has " second"
    cmp <(signer good) "$(pins)" || fail "the key is back"
  done
  n=$(commit second "Agent Sign release: of the deleted key"); check; eq $rc 1 rc; has "refuse $n: no key"
  # It has no say about the other keys either.
  signer second > "$T/work/allowed_signers"; commit second "Only my key" > /dev/null
  { signer good; signer second; } > "$T/work/allowed_signers"
  n=$(commit good "Agent Sign release: signed by the good key"); check; eq $rc 0 rc; eq "$(installed)" "$n" installed
  # "enable" starts again with the file of the commit.
  upd enable "$n" > "$T/out" 2>&1 || fail enable
  cmp "$T/work/allowed_signers" "$(pins)" || fail "enable kept the old list"
}
test_commented_line_is_a_deleted_key() {
  sed -i 's/^\(.* second\)$/# \1/' "$(pins)"
  commit good "Agent Sign release: usual" > /dev/null; check; eq $rc 0 rc; has "leave out"
  cmp <(signer good) "$(pins)" || fail "the key is back"
}
# The owner can trust the key again: a release without it, and then one with it. A new key counts at once.
test_deleted_key_can_come_back() {
  drop_line
  { signer good; signer stranger; } > "$T/work/allowed_signers"; commit good "Agent Sign release: another key" > /dev/null
  check; eq $rc 0 rc; cmp "$T/work/allowed_signers" "$(pins)" || fail "the added key"
  { signer good; signer second; signer stranger; } > "$T/work/allowed_signers"; commit stranger "Agent Sign release: back" > /dev/null
  check; eq $rc 0 rc; cmp "$T/work/allowed_signers" "$(pins)" || fail "the key that came back"
}
test_release_with_only_deleted_keys() {
  local n
  drop_line; signer second > "$T/work/allowed_signers"
  n=$(commit good "Agent Sign release: only the second key"); check
  eq $rc 1 rc; has "agent-sign-update enable"; eq "$(installed)" "$A" installed; cmp <(signer good) "$(pins)"
}

# --- A branch that somebody rewrote after a check
# rewind <commit>: the work tree goes back. The next commit replaces the branch.
rewind() { git -C "$T/work" reset -q --hard "$1"; }
both() { { signer good; signer second; } > "$T/work/allowed_signers"; }
test_rewritten_branch_hides_no_revocation() {
  local r n u old f=$R/etc/agent-sign/update/key-changes
  # An older release, which the good key signed before the removal.
  old=$(commit good "Agent Sign release: older")
  signer good > "$T/work/allowed_signers"; r=$(commit good "Revoke the second key")
  # The check of an unsigned commit fails, and still finds the removal below it.
  u=$(commit none "Not signed"); check; eq $rc 1 rc; has "refuse $u: no key"
  eq "$(tr '\n' ' ' < "$f")" "$A $r " "the saved commits"
  rewind "$A"; n=$(commit second "Agent Sign release: without the removal")
  for _ in 1 2; do
    check; eq $rc 1 rc; has "refuse $n: main of $T/repo.git does not contain $r any more"; has "agent-sign-update enable"
    eq "$(installed)" "$A" installed
  done
  # The older release would pin the removed key again.
  git -C "$T/repo.git" update-ref refs/heads/main "$old"
  check; eq $rc 1 rc; has "refuse $old"; eq "$(installed)" "$A" installed
  # The true branch works again, and so does "enable".
  git -C "$T/work" reset -q --hard "$r"; n=$(commit good "Agent Sign release: the true branch")
  check; eq $rc 0 rc; eq "$(installed)" "$n" installed; [ ! -e "$f" ] || fail "the saved commits stay"
}
test_enable_after_a_rewritten_branch() {
  local n
  signer good > "$T/work/allowed_signers"; commit good "Revoke the second key" > /dev/null; check; eq $rc 0 rc
  rewind "$A"; signer good > "$T/work/allowed_signers"; n=$(commit good "Agent Sign release: a new history")
  check; eq $rc 1 rc
  upd enable "$n" > "$T/out" 2>&1 || fail enable
  check; eq $rc 0 rc; eq "$(installed)" "$n" installed
}
test_revocation_by_an_added_key_in_a_rewritten_branch() {
  local a r n
  { signer good; signer second; signer stranger; } > "$T/work/allowed_signers"; a=$(commit good "Agent Sign release: adds a key")
  both; r=$(commit good "Remove the added key"); check; eq $rc 0 rc
  # The added key was never pinned here. The older release would pin it.
  git -C "$T/repo.git" update-ref refs/heads/main "$a"
  check; eq $rc 1 rc; has "refuse $a"; has "$r"; eq "$(installed)" "$A" installed
}
test_key_removed_again_in_a_rewritten_branch() {
  local b r n
  signer good > "$T/work/allowed_signers"; commit good "Revoke the second key" > /dev/null
  both; b=$(commit good "Put it back")
  signer good > "$T/work/allowed_signers"; r=$(commit good "Revoke it again"); check; eq $rc 0 rc
  rewind "$b"; n=$(commit good "Agent Sign release: without the last commit")
  check; eq $rc 1 rc; has "$r any more"; eq "$(installed)" "$A" installed
}
# Commits that no trusted key signed, and rewrites that lose no change of the keys, stop nothing.
test_rewritten_branch_stops_no_update() {
  local n k
  signer second > "$T/work/allowed_signers"
  for k in none stranger; do commit $k "Revoke the good key" > /dev/null; check; eq $rc 1 "rc, $k"; done
  [ ! -e "$R/etc/agent-sign/update/key-changes" ] || fail "it saved a commit of a stranger"
  rewind "$A"; commit good "A fix" > /dev/null; check; eq $rc 0 rc
  rewind "$A"; n=$(commit good "Agent Sign release: the fix again"); check; eq $rc 0 rc; eq "$(installed)" "$n" installed
}
# The sandbox can leave what it wants. Root takes only a list of commit IDs after the installed one.
test_forged_key_changes() {
  local u=$R/etc/agent-sign/update t
  eval "$(sed -n '/^save_key_changes() {/,/^}/p' "$deploy/agent-sign-update")"
  # shellcheck disable=SC2034 # save_key_changes uses them
  save() { (etc=$u checks=$T/c base=$A; host() { "$@"; }; write() { printf '%s\n' "$2" > "$1"; }; save_key_changes) > "$T/out" 2>&1; }
  mkdir "$T/c"
  save || fail "no file"
  for t in "x" "$A"$'\n'"../x" "${A%?????}00000" "$A"$'\n'"$A x" "$A"$'\n\n'"$A"; do
    printf '%s\n' "$t" > "$T/c/key-changes"
    if save; then fail "it took '$t'"; fi
    [ ! -e "$u/key-changes" ] || fail "it saved '$t'"
  done
  ln -sf /etc/hostname "$T/c/key-changes"; save || fail "a link"; [ ! -e "$u/key-changes" ] || fail "it followed a link"
  rm "$T/c/key-changes"; printf '%s\n' "$A" "$A" > "$T/c/key-changes"; save || fail "a good list"
  cmp "$T/c/key-changes" "$u/key-changes"
}
# A list from before another base, as after an update by an older updater, does not count.
test_key_changes_of_another_base() {
  local n
  printf '%s\n' "$(printf '%040d' 1)" "$(printf '%040d' 2)" > "$R/etc/agent-sign/update/key-changes"
  n=$(commit good "Agent Sign release: two"); check; eq $rc 0 rc; eq "$(installed)" "$n" installed
}

# sshsig <public key file> <hash name> <signature type>: a signature that no key made. \n in a name is a line break.
sshsig() {
  python3 -I - "$1" "$2" "$3" <<'PY'
import base64, struct, sys
def s(b): return struct.pack(">I", len(b)) + b
key = base64.b64decode(open(sys.argv[1]).read().split()[1])
hash_name, kind = (a.replace("\\n", "\n").encode() for a in sys.argv[2:4])
blob = b"SSHSIG" + struct.pack(">I", 1) + s(key) + s(b"git") + s(b"") + s(hash_name) + s(s(kind) + s(bytes(64)))
text = base64.b64encode(blob).decode()
print("-----BEGIN SSH SIGNATURE-----")
for i in range(0, len(text), 70): print(" " + text[i:i + 70])
print(" -----END SSH SIGNATURE-----")
PY
}
# The names in a signature can hold line breaks. Text of a stranger is never an error of the tool.
test_text_in_a_signature_stops_nothing() {
  local n t
  command -v python3 >/dev/null 2>&1 || return 0
  ssh-keygen -q -t rsa -b 2048 -N '' -C rsa -f "$T/rsa"
  { signer good; echo "owner namespaces=\"git\" $(cut -d' ' -f1,2 "$T/rsa.pub") rsa"; } > "$T/work/allowed_signers"
  n=$(commit good "Agent Sign release: add a key"); check; eq "$(installed)" "$n" "the base"
  for t in "$top/good.pub|x\\nerror: a|ssh-ed25519" "$top/good.pub|x\\nhash_file: read: a|ssh-ed25519" "$top/good.pub|x\\na: b failed\\nc|ssh-ed25519" "$T/rsa.pub|sha512|x\\nerror: a\\nb"; do
    echo "# $t" >> "$T/work/allowed_signers"; commit none "change the file" >/dev/null
    IFS='|' read -r key name kind <<< "$t"
    broken "$(sshsig "$key" "$name" "$kind")"
  done
  n=$(commit good "Agent Sign release: on top"); check; eq $rc 0 rc; eq "$(installed)" "$n" installed
}
# old_branch: main has a second key, and $S is a signed commit from before it, on a branch that never changed the keys.
old_branch() {
  signer good > "$T/work/allowed_signers"; X=$(commit good "old main")
  echo f > "$T/work/feature"; S=$(commit good "a feature")
  git -C "$T/work" reset -q --hard "$X"
  { signer good; signer second; } > "$T/work/allowed_signers"; B=$(commit good "add a key")
  upd enable "$B" > "$T/out" 2>&1 || fail enable
  fake-relay "$B" 0 > "$R/usr/local/bin/agent-sign"
}
# A merged branch from before a key was added removes nothing, when it did not change the file.
test_merge_of_an_old_branch_revokes_nothing() {
  local n X S B
  old_branch
  git -C "$T/work" -c user.signingkey="$top/good" merge -q -S --no-ff -m "Merge a feature" "$S"
  n=$(commit second "Agent Sign release: with the feature"); check; eq $rc 0 rc; eq "$(installed)" "$n" installed
}
# Without a key, nobody can make the updater keep such a commit. So a repaired branch works.
test_an_old_commit_is_no_key_change() {
  local n X S B
  old_branch
  git -C "$T/work" merge -q --no-gpg-sign --no-ff -s ours -m "merge" "$S"
  echo "# x" >> "$T/work/allowed_signers"; commit none "change the file" >/dev/null
  check; eq "$(installed)" "$B" "installed before the repair"
  git -C "$T/work" reset -q --hard "$B"; n=$(commit good "Agent Sign release: repaired"); check; eq $rc 0 rc; eq "$(installed)" "$n" installed
}

# merge_with <key or none> <allowed_signers> <parents...>: a merge commit with this file. Prints its ID.
merge_with() {
  local k=$1 f=$2 t x p=(); shift 2
  for x in "$@"; do p+=(-p "$x"); done
  cp "$f" "$T/work/allowed_signers"; git -C "$T/work" add -A; t=$(git -C "$T/work" write-tree)
  if [ "$k" = none ]; then x=$(git -C "$T/work" commit-tree --no-gpg-sign "${p[@]}" -m merge "$t")
  else x=$(git -C "$T/work" commit-tree -S"$top/$k" "${p[@]}" -m merge "$t"); fi
  git -C "$T/work" reset -q --hard "$x"; git -C "$T/work" push -q -f "$T/repo.git" HEAD:main; echo "$x"
}
# side_branch: a branch from before the second key. $X added that key, and $B is a later, installed commit.
side_branch() {
  signer good > "$T/one"; { signer good; signer second; } > "$T/two"
  cp "$T/one" "$T/work/allowed_signers"; O=$(commit good old)
  echo f > "$T/work/feature"; P=$(commit good "a feature")
  git -C "$T/work" reset -q --hard "$O"; cp "$T/two" "$T/work/allowed_signers"; X=$(commit good "add a key")
  cp "$1" "$T/work/allowed_signers"; echo b > "$T/work/b"; B=$(commit good base)
  upd enable "$B" > "$T/out" 2>&1 || fail enable
  fake-relay "$B" 0 > "$R/usr/local/bin/agent-sign"
}
# A signed merge on a side branch removes the key. It counts, also when nobody signed the merge into main.
test_removal_in_a_merge_on_a_side_branch() {
  local O P X B r n
  { signer good; signer second; } > "$T/two"; side_branch "$T/two"
  r=$(merge_with good "$T/one" "$P" "$X"); merge_with none "$T/one" "$B" "$r" >/dev/null
  cp "$T/two" "$T/work/allowed_signers"; n=$(commit second "Agent Sign release: by the removed key")
  check; eq "$(installed)" "$B" installed; [ "$(installed)" != "$n" ] || fail "the removed key"
  # The check saw it, so a rewritten branch does not hide it.
  git -C "$T/work" reset -q --hard "$B"; commit second "Agent Sign release: rewritten" >/dev/null
  check; eq "$(installed)" "$B" "installed after the rewrite"
}
# A branch that took a newer main in, and that never changed the keys itself.
test_long_branch_revokes_nothing() {
  local O P X B l n
  { signer good; signer second; signer stranger; } > "$T/three"; side_branch "$T/three"
  l=$(merge_with good "$T/two" "$P" "$X")
  # Nobody signed the merge. The check fails, and the repaired branch works.
  merge_with none "$T/three" "$B" "$l" >/dev/null; echo "# x" >> "$T/work/allowed_signers"; commit none change >/dev/null
  check; eq "$(installed)" "$B" "installed before the repair"
  git -C "$T/work" reset -q --hard "$B"; n=$(commit good "Agent Sign release: repaired")
  check; eq "$(installed)" "$n" "installed after the repair"
}
# The owner merges such a branch, and signs with the newest key.
test_merge_of_a_long_branch() {
  local O P X B l n
  { signer good; signer second; signer stranger; } > "$T/three"; side_branch "$T/three"
  l=$(merge_with good "$T/two" "$P" "$X"); merge_with good "$T/three" "$B" "$l" >/dev/null
  n=$(commit stranger "Agent Sign release: by the newest key"); check; eq "$(installed)" "$n" installed
}
# other_repo: $U is a signed commit of the owner from another repo, with no common history.
other_repo() {
  git init -q "$T/other"; echo hi > "$T/other/README"; git -C "$T/other" add -A
  git -C "$T/other" -c user.signingkey="$top/good" commit -q -S -m "another repo"
  git -C "$T/work" fetch -q "$T/other" HEAD; U=$(git -C "$T/work" rev-parse FETCH_HEAD)
}
# A commit from another repo says nothing about the keys of this one.
test_commit_of_another_repo_revokes_nothing() {
  local O P X B U k n
  { signer good; signer second; } > "$T/two"; { cat "$T/two"; signer stranger; } > "$T/three"
  side_branch "$T/two"; other_repo
  merge_with none "$T/two" "$B" "$U" >/dev/null; echo "# x" >> "$T/work/allowed_signers"; commit none change >/dev/null
  check; eq "$(installed)" "$B" "installed before the repair"
  git -C "$T/work" reset -q --hard "$B"; n=$(commit good "Agent Sign release: repaired")
  check; eq "$(installed)" "$n" "installed after the repair"
  # The owner adds that repo, and then a key.
  merge_with good "$T/two" "$n" "$U" >/dev/null; cp "$T/three" "$T/work/allowed_signers"; commit good "add a key" >/dev/null
  for k in good second; do n=$(commit $k "Agent Sign release: by $k"); check; eq "$(installed)" "$n" "release by $k"; done
}
# crossed: main took a part of the branch, and the branch then took an older main. $P and $X are both merge bases of $B and
# the branch. $B has three keys, $X two, and $P one.
crossed() {
  { signer good; signer second; signer stranger; } > "$T/three"; side_branch "$T/three"
  git -C "$T/work" reset -q --hard "$X"; git -C "$T/work" merge -q --no-gpg-sign --no-ff -m "a part" "$P"
  cp "$T/three" "$T/work/allowed_signers"; B=$(commit good "the third key")
  upd enable "$B" > "$T/out" 2>&1 || fail enable
  fake-relay "$B" 0 > "$R/usr/local/bin/agent-sign"
}
test_crossed_merges_revoke_nothing() {
  local O P X B l n
  crossed; l=$(merge_with good "$T/two" "$P" "$X")
  eq "$(git -C "$T/work" merge-base --all "$B" "$l" | wc -l | tr -d ' ')" 2 "merge bases"
  merge_with none "$T/three" "$B" "$l" >/dev/null; echo "# x" >> "$T/work/allowed_signers"; commit none change >/dev/null
  check; eq "$(installed)" "$B" "installed before the repair"
  git -C "$T/work" reset -q --hard "$B"; n=$(commit good "Agent Sign release: repaired")
  check; eq "$(installed)" "$n" "installed after the repair"
  merge_with good "$T/three" "$n" "$l" >/dev/null
  n=$(commit stranger "Agent Sign release: by the newest key"); check; eq "$(installed)" "$n" "release by the newest key"
}
# The same shape, but the signed merge drops the second key.
test_removal_in_a_crossed_merge() {
  local O P X B r
  crossed; r=$(merge_with good "$T/one" "$P" "$X"); merge_with none "$T/three" "$B" "$r" >/dev/null
  commit second "Agent Sign release: by the removed key" >/dev/null; check; eq "$(installed)" "$B" installed
  git -C "$T/work" reset -q --hard "$B"; commit second "Agent Sign release: rewritten" >/dev/null
  check; eq "$(installed)" "$B" "installed after the rewrite"
}

# Each test has a folder of its own, so some run at the same time. One that passes leaves a file in $top/passed.
run() { (setup "$test_name"; "$test_name"); echo "ok: $test_name"; touch "$top/passed/$test_name"; }
mkdir "$top/passed"
n=0
for test_name in $(declare -F | awk '{print $3}' | grep '^test_'); do
  [ $# = 0 ] || [ "$1" = "$test_name" ] || continue
  [ "$(jobs -rp | wc -l)" -lt "$(nproc)" ] || wait -n || true
  run &
  n=$((n + 1))
done
wait
[ $n -gt 0 ] || { echo "no test $1" >&2; exit 1; }
passed=$(find "$top/passed" -type f | wc -l)
[ "$passed" = $n ] || { echo "FAIL: $((n - passed)) of $n tests" >&2; exit 1; }
echo "PASS: $n tests"
