#!/bin/bash
# Runs the real updater, units, install.sh, and relay under systemd in throwaway containers.
# It needs Docker, Go, and the network for the image, so it runs only when you name the Docker command:
#   AGENT_SIGN_TEST_DOCKER=docker relay/deploy/tests/update_systemd_test.sh
#   AGENT_SIGN_TEST_DOCKER="sudo docker" AGENT_SIGN_TEST_IMAGE=debian:bookworm ...
#   ... update_systemd_test.sh killed requests     only these scenarios
# The containers are privileged, because systemd needs its own cgroups. They have throwaway keys only.
# The first container tests install.sh. An image of it is the start of each scenario: a function below with a
# container and a repo of its own. The scenarios run at the same time, because they mostly wait. The log of a
# scenario comes in one piece at its end.
set -euo pipefail
[ -n "${AGENT_SIGN_TEST_DOCKER:-}" ] || { echo "SKIP: set AGENT_SIGN_TEST_DOCKER to run the container test"; exit 0; }
read -ra docker <<< "$AGENT_SIGN_TEST_DOCKER"
image=${AGENT_SIGN_TEST_IMAGE:-debian:trixie}
deploy=$(cd "$(dirname "$0")/.." && pwd)
top=$(cd "$deploy/../.." && pwd)
run=agent-sign-updater-test-$$
unset SSH_AUTH_SOCK
umask 022
tmp=$(mktemp -d)
running=()
cleanup() {
  trap - EXIT
  # A stopped run still shows the logs of the scenarios that did not end.
  for s in ${running[@]+"${running[@]}"}; do echo "=== $s: stopped"; cat "$tmp/log/$s"; done
  # shellcheck disable=SC2046 # a list of process IDs
  kill $(jobs -p) 2>/dev/null || true
  left=$("${docker[@]}" ps -aq --filter "label=$run")
  # shellcheck disable=SC2086 # a list of container IDs
  [ -z "$left" ] || "${docker[@]}" rm -f $left >/dev/null 2>&1 || true
  "${docker[@]}" rmi "$run" "$run:installed" >/dev/null 2>&1 || true
  # The files in a Go module cache are read-only.
  chmod -R u+w "$tmp" 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 1' INT TERM
fail() {
  echo "FAIL: $*" >&2
  in_c 'journalctl --no-pager -o cat -n 80 -u agent-sign-update -u agent-sign; agent-sign-update status' >&2 || true
  exit 1
}
# $tmp is /t in each container. use <scenario>: sets the container $name, the folder $dir, which is $here in the
# container, and the work tree $w.
use() { name=$run-$1 dir=$tmp/$1 here=/t/$1 w=$tmp/$1/work; }
in_c() { "${docker[@]}" exec "$name" bash -c "$1"; }
eq() { [ "$1" = "$2" ] || fail "$3: got '$1', want '$2'"; }

# --- A repo with throwaway keys.
export HOME=$tmp GIT_CONFIG_GLOBAL=$tmp/gitconfig GIT_CONFIG_NOSYSTEM=1
goroot=$(cd "$top/relay" && go env GOROOT)
modcache=$(cd "$top/relay" && go env GOMODCACHE)
export GOMODCACHE=$modcache
# An empty build cache. The first build fills it, and most scenarios use a copy.
export GOCACHE=$tmp/gocache
mkdir "$tmp/log"

# These two run during the first Go build.
cat > "$tmp/Dockerfile" <<DOCKER
FROM $image
RUN apt-get update -qq && apt-get install -y -qq systemd systemd-sysv dbus git openssh-client ca-certificates procps iproute2 >/dev/null
RUN useradd -m agent
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
DOCKER
"${docker[@]}" build -q -t "$run" - < "$tmp/Dockerfile" >/dev/null &
image_build=$!
# A copy, because the updater's users must be able to read it. Not in $tmp/go: with this HOME, Go keeps its modules
# there, and the first build downloads them at the same time.
cp -R "$goroot" "$tmp/goroot" &
go_copy=$!

git config --global user.name Test
git config --global user.email test@example.com
git config --global gpg.format ssh
git config --global user.signingkey "$tmp/key"
git config --global init.defaultBranch main
ssh-keygen -q -t ed25519 -N '' -f "$tmp/key"
use releases
mkdir "$dir"
git init -q --bare "$dir/repo.git"
git init -q "$w"
mkdir "$w/relay"
(cd "$top/relay" && cp -R cmd internal deploy go.mod go.sum "$w/relay/")
echo "owner namespaces=\"git\" $(cut -d' ' -f1,2 "$tmp/key.pub") test" > "$w/allowed_signers"
main=relay/cmd/agent-sign/main.go
commit() {
  git -C "$w" add -A
  git -C "$w" commit -q -S --allow-empty -m "$1"
  git -C "$w" push -q -f "$dir/repo.git" HEAD:main
  git -C "$w" rev-parse HEAD
}
# The next commits have a relay that ends at once with this exit code, or the good relay again.
exits_with() { sed -i 's/^\tcase "serve":$/&\n\t\tos.Exit('"$1"')/' "$w/$main"; }
is_good() { cp "$top/$main" "$w/$main"; }
A=$(commit "The first commit")
AGENT_SIGN_GO=local "$w/relay/deploy/build.sh" "$tmp/bundle" >/dev/null
# The updater gets the modules from the module cache of this machine, not from the network.
(cd "$w/relay" && go mod download)
mkdir -p "$tmp/modproxy/golang.org"
cp -R "$modcache/cache/download/golang.org/x" "$tmp/modproxy/golang.org/"
cp -R "$modcache/cache/download/rsc.io" "$tmp/modproxy/"
chmod -R a+rX "$tmp/modproxy"
wait "$go_copy"
chmod -R a+rX "$tmp/goroot" "$tmp/gocache"
chmod 755 "$tmp"
cat > "$tmp/proxy.conf" <<'CONF'
[Service]
Environment=GOPROXY=file:///t/modproxy AGENT_SIGN_UPDATE_GOPROXY=file:///t/modproxy
CONF
# The updater starts each build with an empty Go cache, which costs 20 s of CPU time. The scenario "releases" does
# that for real. In the others, this "go" first puts the cache of the build above in the empty folder.
mkdir "$tmp/warm"
cat > "$tmp/warm/go" <<'GO'
#!/bin/sh
[ -d "$GOCACHE" ] || cp -R /t/gocache "$GOCACHE"
exec /usr/local/go/bin/go "$@"
GO
chmod 755 "$tmp/warm/go"
cat > "$tmp/warm.conf" <<'CONF'
[Service]
Environment=PATH=/t/warm:/usr/local/go/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
CONF
cat > "$tmp/short.conf" <<'CONF'
[Service]
Environment=AGENT_SIGN_UPDATE_ANSWER_WAIT=10 AGENT_SIGN_UPDATE_SETTLE=4
CONF

# --- The containers
# new_container <image>: starts the container of this scenario.
new_container() {
  "${docker[@]}" run -d --name "$name" --label "$run" --privileged --cgroupns=private --tmpfs /run --tmpfs /tmp \
    -v "$tmp:/t:ro" -v "$tmp/goroot:/usr/local/go:ro" "$1" >/dev/null
}
boot() {
  local up=
  for _ in $(seq 300); do
    case $(in_c 'systemctl is-system-running' 2>/dev/null || true) in running | degraded) up=1; break ;; esac
    sleep 0.2
  done
  # Each container needs about 7 inotify instances of root.
  [ -n "$up" ] || fail "systemd did not start. Is fs.inotify.max_user_instances of this machine too low? $("${docker[@]}" logs "$name" 2>&1 | tail -n 3)"
  # As on a real host. Without it the relay does not see its credentials in the container.
  in_c 'mount --make-rshared /'
  in_c "git daemon --base-path=$here --export-all --detach --reuseaddr --listen=127.0.0.1 $here/repo.git" ||
    fail "git daemon"
}
installed() { in_c 'agent-sign version' | sed 's/.*+//'; }
answers() { in_c 'agent-sign status' | head -n 1; }
json_has() { grep -qF -- "$1" <<< "$(in_c 'cat /run/agent-sign-update/status.json')" || fail "status.json has no '$1'"; }
status_has() { grep -qF -- "$1" <<< "$(in_c 'agent-sign-update status')" || fail "the status has no '$1'"; }
config=/etc/agent-sign/config.json
private_config() { eq "$(in_c "stat -c '%U:%G %a' $config")" "agent-sign:agent-sign 600" "$1"; }
# drop_in <file in $tmp> <unit>: adds a drop-in to a unit.
drop_in() { in_c "install -D -m 644 /t/$1 /etc/systemd/system/$2.d/$1 && systemctl daemon-reload"; }
# The updater waits 30 s for an answer of a new relay, and then 10 s more. The scenarios "crash", "stopped", "restarted",
# and "killed" use these real times. The others can call this.
short_waits() { drop_in short.conf agent-sign-update.service; }

# --- install.sh
wait "$image_build"
new_container "$run"
# The daemon reads a repo of another user.
"${docker[@]}" exec "$name" git config --system --add safe.directory '*'
boot

# Another program on the port of the relay, as the relay of an older version. Nothing may change.
in_c 'systemd-run --quiet --unit=older-relay systemd-socket-activate -l 7443 /bin/true; sleep 1'
if out=$(in_c '/t/bundle/install.sh vm https://x.example 10.0.0.2 agent 2>&1'); then fail "install.sh took a port that is in use"; fi
grep -qF "unit older-relay.service), which listens on" <<< "$out" || fail "it does not name the unit: $out"
in_c '[ ! -e /etc/agent-sign ] && ! id agent-sign 2>/dev/null' || fail "it changed the system"
in_c 'systemctl stop older-relay'
echo "ok: a port that is in use"

in_c '/t/bundle/install.sh vm https://x.example 10.0.0.2 agent' >/dev/null || fail "install.sh"
eq "$(answers)" "pending 0" "the first relay"
in_c '/t/bundle/install.sh vm https://x.example 10.0.0.2 agent' >/dev/null || fail "a second run of install.sh"
private_config "the config of a new install"
if in_c "runuser -u agent -- cat $config" >/dev/null 2>&1; then fail "the agent reads the config"; fi
# As an older install.sh left it.
in_c "chown root:root $config && chmod 0644 $config"
drop_in proxy.conf agent-sign-update.service
in_c 'ls /usr/local/sbin/agent-sign-update /etc/systemd/system/agent-sign-update.timer' >/dev/null || fail "install.sh left out the updater"
echo "ok: install.sh from a real bundle ($("${docker[@]}" exec "$name" systemctl --version | head -n 1))"

in_c "agent-sign-update enable $A --repo git://127.0.0.1/repo.git" >/dev/null || fail "enable"

# The desk shows this command, with no source.
in_c "agent-sign-update enable $A" >/dev/null || fail "enable again, with no --repo"
status_has "Source: main of git://127.0.0.1/repo.git"
echo "ok: enable"
"${docker[@]}" commit "$name" "$run:installed" >/dev/null

# --- The scenarios
# In the container of install.sh, with an empty Go cache and the real times.
releases() {
  commit "Not a release" >/dev/null
  in_c 'agent-sign-update now' >/dev/null || fail "a commit that is not a release made the service fail"
  eq "$(installed)" "$A" installed
  status_has "it is not a release"
  json_has '"mode":"on","state":"not_release"'
  echo "ok: not a release"

  C=$(commit "Agent Sign release: 1.4.0")
  in_c 'agent-sign-update now' >/dev/null || fail "a good release"
  eq "$(installed)" "$C" installed; eq "$(answers)" "pending 0" relay
  status_has "ok: installed $C"
  private_config "the config of an older install after an update"
  eq "$(in_c 'agent-sign version')" "agent-sign 1.4.0+$C" version
  eq "$(in_c 'runuser -u agent-sign -- cat /run/agent-sign-update/status.json' | sed 's/,"checked.*//')" '{"mode":"on","state":"idle","target":"","error":""' "the state for the relay"
  # shellcheck disable=SC2016 # the shell in the container expands it
  in_c '[ -z "$(find /var/lib/private/agent-sign-update -mindepth 1)" ] && [ ! -e /var/lib/private/agent-sign-update-check ]' || fail "files stay"
  echo "ok: good release"
}

crash() {
  exits_with 1
  D=$(commit "Agent Sign release: crashes")
  if in_c 'agent-sign-update now' >/dev/null; then fail "a relay that crashes passed"; fi
  eq "$(installed)" "$A" installed; eq "$(answers)" "pending 0" relay
  status_has "Skipped (failed): $D"
  echo "ok: roll back"
}

# wait_for_swap: starts an update and returns while it checks the new relay.
wait_for_swap() {
  in_c 'systemctl start --no-block agent-sign-update'
  for _ in $(seq 600); do
    if in_c '[ -e /etc/agent-sign/update/installing ]'; then sleep 4; return 0; fi
    sleep 0.3
  done
  fail "the update did not start to install"
}

stopped() {
  # The owner stops the relay while the updater checks the new one.
  commit "Agent Sign release: good, but stopped" >/dev/null
  wait_for_swap
  in_c 'systemctl stop agent-sign'
  for _ in $(seq 60); do
    [ "$(in_c 'systemctl show -p ActiveState --value agent-sign-update')" = activating ] || break
    sleep 1
  done
  eq "$(in_c 'systemctl is-active agent-sign' || true)" inactive "the stopped relay"
  eq "$(installed)" "$A" "installed after a stop"
  status_has "you stopped the relay"
  in_c 'systemctl start agent-sign'
  echo "ok: relay stopped in the check"
}

# The owner restarts the relay while the updater checks the new one.
restarted() {
  M=$(commit "Agent Sign release: good, and restarted by the owner")
  wait_for_swap
  in_c 'systemctl restart agent-sign'
  for _ in $(seq 60); do
    [ "$(in_c 'systemctl show -p ActiveState --value agent-sign-update')" = activating ] || break
    sleep 1
  done
  eq "$(installed)" "$M" "installed after a restart"; eq "$(answers)" "pending 0" "relay after a restart"
  status_has "ok: installed $M"
  in_c 'journalctl --no-pager -o cat -u agent-sign-update | grep -q "restarted by hand in the check"' || fail "the restart came too late for this test"
  echo "ok: relay restarted in the check"
}

# "disable" stops an update that runs, in the build and after the swap.
disabled() {
  commit "Agent Sign release: good, but the owner turns the updates off" >/dev/null
  is_off() {
    eq "$(in_c 'systemctl show -p ActiveState --value agent-sign-update')" failed "$1: the update"
    in_c '[ ! -e /etc/agent-sign/update/installing ]' || fail "$1: the marker stays"
    eq "$(installed)" "$A" "$1: installed"; eq "$(answers)" "pending 0" "$1: relay"
    status_has "Installed commit: $A"; json_has '"mode":"off","state":"failed"'
    if in_c 'systemctl is-enabled agent-sign-update.timer' >/dev/null; then fail "$1: the timer is on"; fi
  }
  in_c 'systemctl start --no-block agent-sign-update'
  for _ in $(seq 300); do
    if in_c '[ -e /usr/local/lib/agent-sign/source ]'; then break; fi
    sleep 0.2
  done
  in_c 'agent-sign-update disable' || fail "disable in the build"
  is_off "in the build"
  in_c "agent-sign-update enable $A" >/dev/null || fail "enable after disable"
  wait_for_swap
  if [ "$(installed)" = "$A" ]; then fail "the swap did not start"; fi
  in_c 'agent-sign-update disable' || fail "disable after the swap"
  is_off "after the swap"
  echo "ok: disable stops an update"
}

killed() {
  exits_with 1
  E=$(commit "Agent Sign release: crashes, and the updater is killed")
  # Some kernels kill "finish" too. The second round does that on each kernel. The third round also kills
  # the first try of agent-sign-update-recover.service.
  # shellcheck disable=SC2016 # the shell in the container expands it
  kill_finish='[Service]\nExecStopPost=\nExecStopPost=+/bin/sh -c "kill -KILL $$$$"\n'
  # shellcheck disable=SC2016
  kill_recover='[Service]\nRestartSec=5\nExecStartPre=/bin/sh -c "[ -e /run/killed ] || { touch /run/killed; kill -KILL $$$$; }"\n'
  conf_d=/etc/systemd/system/agent-sign-update
  for round in "killed install" "killed install, and a killed finish" "killed install, finish, and recovery"; do
    in_c 'rm -f /etc/agent-sign/update/last-check'
    wait_for_swap
    in_c 'systemctl kill -s KILL agent-sign-update'
    # "finish" or agent-sign-update-recover.service rolls back, and then the relay starts.
    for _ in $(seq 60); do
      if [ "$(in_c 'systemctl show -p ActiveState --value agent-sign-update')" = failed ] &&
        in_c "grep -qs 'the install of $E was interrupted' /etc/agent-sign/update/last-check" &&
        [ "$(answers)" = "pending 0" ]; then break; fi
      sleep 1
    done
    eq "$(installed)" "$A" "$round: installed"; eq "$(answers)" "pending 0" "$round: relay"
    status_has "the install of $E was interrupted"
    echo "ok: $round"
    case $round in
      "killed install") in_c "printf '$kill_finish' > $conf_d.service.d/kill.conf" ;;
      *finish) in_c "mkdir -p $conf_d-recover.service.d && printf '$kill_recover' > $conf_d-recover.service.d/kill.conf" ;;
      *) in_c "[ -e /run/killed ] && rm $conf_d.service.d/kill.conf $conf_d-recover.service.d/kill.conf" || fail "the recovery was not killed" ;;
    esac
    in_c 'systemctl daemon-reload'
  done
}

power_loss() {
  exits_with 1
  E=$(commit "Agent Sign release: crashes, and the power fails")
  wait_for_swap
  "${docker[@]}" kill "$name" >/dev/null
  "${docker[@]}" start "$name" >/dev/null
  boot
  # The boot put back the relay. No check ran.
  eq "$(installed)" "$A" "installed after a power loss"; eq "$(answers)" "pending 0" "relay after a power loss"
  status_has "the install of $E was interrupted"
  json_has '"state":"failed","target":"'"$E"'"'
  short_waits
  if in_c 'agent-sign-update now' >/dev/null; then fail "a relay that crashes passed"; fi
  eq "$(installed)" "$A" "installed after the next check"; eq "$(answers)" "pending 0" "relay after the next check"
  status_has "Skipped (failed): $E" # the update got as far as the relay that crashes
  echo "ok: power loss in an install"
}

# A repair, an update of a stopped relay, the command "rollback", and a roll back after it.
repair() {
  short_waits
  # A relay in a crash loop, at the start limit of systemd, gets the fix. The limit of this drop-in does not end during the
  # build, so the update must clear it.
  limit=/etc/systemd/system/agent-sign.service.d/limit.conf
  in_c "mkdir -p ${limit%/*} && printf '[Unit]\nStartLimitIntervalSec=1h\nStartLimitBurst=3\n' > $limit && systemctl daemon-reload"
  in_c 'printf "#!/bin/sh\nexit 1\n" > /usr/local/bin/x; chmod 755 /usr/local/bin/x; mv /usr/local/bin/x /usr/local/bin/agent-sign; for _ in 1 2 3 4 5; do systemctl restart agent-sign; done' 2>/dev/null || true
  in_c 'journalctl -u agent-sign -o cat | grep -q "Start request repeated too quickly"' || fail "the relay is not at the start limit"
  F=$(commit "Agent Sign release: repaired")
  in_c 'systemctl start agent-sign-update.service' || fail "the fix for a crash loop"
  eq "$(installed)" "$F" installed; eq "$(answers)" "pending 0" relay
  in_c "rm $limit && systemctl daemon-reload"
  echo "ok: fix for a crash loop"
  in_c 'systemctl stop agent-sign'
  G=$(commit "Agent Sign release: for a stopped relay")
  in_c 'agent-sign-update now' >/dev/null || fail "an update of a stopped relay"
  eq "$(installed)" "$G" installed
  eq "$(in_c 'systemctl is-active agent-sign' || true)" inactive relay
  in_c 'systemctl start agent-sign'
  echo "ok: a stopped relay stays stopped"
  in_c 'agent-sign-update rollback' >/dev/null || fail rollback
  eq "$(installed)" "$F" "installed after rollback"; eq "$(answers)" "pending 0" relay
  in_c 'agent-sign-update now' >/dev/null; eq "$(installed)" "$F" "installed after rollback and a check"
  echo "ok: rollback"
  # A relay that ends with exit code 0 leaves the unit "inactive", as a stopped relay does.
  exits_with 0
  D=$(commit "Agent Sign release: ends")
  if in_c 'agent-sign-update now' >/dev/null; then fail "a relay that ends passed"; fi
  eq "$(installed)" "$F" installed; eq "$(answers)" "pending 0" relay
  status_has "Skipped (failed): $D"
  echo "ok: roll back of a relay that ends"
}

sandbox_key() {
  short_waits
  # A second APNs key, and a relay from before apns.sandbox: it does not start with that field.
  cred=/run/credentials/agent-sign.service
  # shellcheck disable=SC2016 # the backticks are Go
  sed -i 's/`json:"sandbox"`/`json:"later"`/' "$w/relay/internal/server/config.go"
  ! grep -q '"sandbox"' "$w/relay/internal/server/config.go" || fail "the older relay knows the field"
  J=$(commit "Agent Sign release: does not know the sandbox key")
  in_c 'agent-sign-update now' >/dev/null || fail "the older relay"
  eq "$(installed)" "$J" installed
  for k in apns apns-sandbox; do openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$dir/$k.p8" 2>/dev/null; done
  chmod 644 "$dir"/*.p8
  printf '[Service]\nLoadCredential=apns-sandbox.p8:/etc/agent-sign/apns-sandbox.p8\n' > "$dir/apns-sandbox.conf"
  in_c "install -m 600 $here/apns.p8 $here/apns-sandbox.p8 /etc/agent-sign/
    install -D -m 644 $here/work/relay/deploy/agent-sign-apns.conf /etc/systemd/system/agent-sign.service.d/apns.conf
    install -m 644 $here/apns-sandbox.conf /etc/systemd/system/agent-sign.service.d/ && systemctl daemon-reload"
  in_c "cp $config /root/config"
  sandbox_on() { in_c "sed '1a \"apns\":{\"key_file\":\"$cred/apns.p8\",\"key_id\":\"K\",\"team_id\":\"T\",\"topic\":\"com.example.agentsign\",\"sandbox\":{\"key_file\":\"$cred/apns-sandbox.p8\",\"key_id\":\"S\"}},' /root/config > $config"; }
  sandbox_off() { in_c "cat /root/config > $config; systemctl reset-failed agent-sign; systemctl restart agent-sign; sleep 2"; }

  # Too early: the update fails, and then the older relay does not start either.
  sandbox_on
  git -C "$w" checkout -q "$A" -- relay && exits_with 1
  K=$(commit "Agent Sign release: knows the sandbox key, and crashes")
  if in_c 'agent-sign-update now' >/dev/null; then fail "a relay that crashes passed"; fi
  eq "$(installed)" "$J" installed
  status_has "The roll back had a problem too."; status_has "Skipped (failed): $K"
  grep -qF 'unknown field "sandbox"' <<< "$(in_c 'journalctl --no-pager -o cat -n 20 -u agent-sign')" || fail "the journal does not name the field"
  sandbox_off
  eq "$(answers)" "pending 0" "the older relay without the field"

  # In the right order: the relay reads both root-only keys, and a roll back keeps the field.
  is_good
  L=$(commit "Agent Sign release: knows the sandbox key")
  in_c 'agent-sign-update now' >/dev/null || fail "the relay that knows the field"
  sandbox_on
  in_c 'systemctl restart agent-sign && sleep 2'
  eq "$(answers)" "pending 0" "the relay with the field"
  in_c 'agent-sign health' >/dev/null || fail "a key did not load"
  if in_c "runuser -u agent-sign -- cat /etc/agent-sign/apns-sandbox.p8" >/dev/null 2>&1; then fail "the sandbox key is not root-only"; fi
  exits_with 1
  commit "Agent Sign release: crashes with the sandbox key" >/dev/null
  if in_c 'agent-sign-update now' >/dev/null; then fail "a relay that crashes passed"; fi
  eq "$(installed)" "$L" installed; eq "$(answers)" "pending 0" "relay after the roll back with the field"
  is_good
  sandbox_off
  echo "ok: a config with a sandbox key"
}

# request_gap <seconds>: sets the shortest time between two checks for the next starts of the service.
request_gap() {
  in_c "mkdir -p /etc/systemd/system/agent-sign-update-request.service.d && printf '[Service]\nEnvironment=AGENT_SIGN_UPDATE_REQUEST_GAP=$1\n' > /etc/systemd/system/agent-sign-update-request.service.d/gap.conf && systemctl daemon-reload"
}

# A paired device asks for a check. The relay's user can put anything in its folder.
requests() {
  request_gap 20
  # request <command>: runs it as the relay's user in /run/agent-sign, and waits for the end of the check.
  request() {
    in_c "echo 1 > /etc/agent-sign/update/last-check; cd /run/agent-sign && runuser -u agent-sign -- sh -c '$1'"
    for _ in $(seq 120); do
      # shellcheck disable=SC2016
      if in_c '[ "$(cat /etc/agent-sign/update/last-check)" != 1 ] && ! ls -d /run/agent-sign/update-request' >/dev/null 2>&1; then return 0; fi
      sleep 0.5
    done
    fail "no check after: $1"
  }
  in_c 'echo keep > /root/keep; mkdir -m 777 /srv/keep; echo keep > /srv/keep/keep; chown -R agent-sign /srv/keep'
  request 'echo 5 > update-request'
  in_c 'runuser -u agent-sign -- touch /run/agent-sign/update-request'; sleep 3
  in_c '[ -e /run/agent-sign/update-request ]' || fail "a second request did not wait"
  request_gap 5
  request 'true'
  request 'ln -s /root/keep update-request'
  request 'ln -s /srv/keep update-request'
  request 'mkdir -p update-request/a/b && ln -s /srv/keep update-request/c && mkfifo update-request/d'
  request 'mkfifo update-request'
  eq "$(in_c 'cat /root/keep /srv/keep/keep' | tr '\n' ' ')" "keep keep " "the files behind the links"
  in_c 'systemctl is-active --quiet agent-sign-update-request.path' || fail "the path unit stopped"
  echo "ok: requests of a paired device"
}

# Many requests give one start in each gap.
many_requests() {
  # Longer than this scenario, also on a slow machine. After the gap, the next start is right.
  request_gap 120
  # shellcheck disable=SC2016
  in_c 'for _ in $(seq 100); do runuser -u agent-sign -- touch /run/agent-sign/update-request; sleep 0.05; done; sleep 12'
  eq "$(in_c 'journalctl -u agent-sign-update-request -o cat | grep -c "asked for a check"' || true)" 1 "starts after 100 requests"
  echo "ok: many requests"
}

# A request during a check gives one more check after it. A drop-in makes the first one slow.
request_in_check() {
  short_waits
  request_gap 20
  I=$(commit "Agent Sign release: asked for during a check")
  in_c 'printf "[Service]\nExecStartPre=/bin/sleep 12\n" > /etc/systemd/system/agent-sign-update.service.d/slow.conf && systemctl daemon-reload'
  in_c 'systemctl start --no-block agent-sign-update; sleep 4; runuser -u agent-sign -- touch /run/agent-sign/update-request; rm /etc/systemd/system/agent-sign-update.service.d/slow.conf; systemctl daemon-reload'
  checks() { in_c "journalctl -u agent-sign-update -o cat | grep -c '^update: up to date at $I'" || true; }
  for _ in $(seq 300); do
    if [ "$(checks)" = 1 ] && [ "$(in_c 'systemctl show -p ActiveState --value agent-sign-update')" = inactive ]; then break; fi
    sleep 0.5
  done
  eq "$(installed)" "$I" "installed by the check that ran"
  eq "$(checks)" 1 "checks after the one that ran"
  # An update restarts the relay. A request that waits must stay.
  in_c 'cd /run/agent-sign && runuser -u agent-sign -- touch marker && systemctl restart agent-sign && sleep 1 && ls marker' >/dev/null || fail "a restart removed the request"
  eq "$(answers)" "pending 0" "the relay after a restart"
  echo "ok: a request during a check"
}

# A build that fills the disk of the updater. The next check must get as far as the build again.
full_disk() {
  short_waits
  in_c 'mkdir -p -m 700 /var/lib/private && mount -t tmpfs -o size=24m,mode=700 tmpfs /var/lib/private'
  N=$(commit "Agent Sign release: needs much space")
  for round in 1 2; do
    if in_c 'agent-sign-update now' >/dev/null 2>&1; then fail "round $round: a build with no space passed"; fi
    eq "$(in_c 'journalctl --no-pager -o cat -u agent-sign-update | grep -c "^update: build "' || true)" "$round" "builds after round $round"
    eq "$(in_c 'find /var/lib/private/agent-sign-update -mindepth 1')" "" "files after round $round"
  done
  in_c 'journalctl --no-pager -o cat -u agent-sign-update | grep -q "No space left on device"' || fail "the disk was not full"
  eq "$(installed)" "$A" installed; eq "$(answers)" "pending 0" relay
  echo "ok: a build that fills the disk"
  # A second start during a build joins it, and removes nothing.
  in_c 'mount -o remount,size=2g /var/lib/private && systemctl start --no-block agent-sign-update'
  up=
  for _ in $(seq 300); do if in_c '[ -d /var/lib/private/agent-sign-update/work/go-cache ]'; then up=1; break; fi; sleep 0.1; done
  [ -n "$up" ] || fail "no build"
  in_c 'systemctl start agent-sign-update' || fail "the update with a second start"
  eq "$(installed)" "$N" "installed after a second start"
  eq "$(in_c 'journalctl --no-pager -o cat -u agent-sign-update | grep -c "^update: build "' || true)" 3 "builds after a second start"
  echo "ok: a second start during a build"
  in_c 'umount -l /var/lib/private'
}

# The server of the repo sends a large file. The kernel stops the fetch at the limit.
large_file() {
  short_waits
  printf '[Service]\nEnvironment=AGENT_SIGN_UPDATE_MAX_FILE=2M\n' > "$tmp/limit.conf"
  drop_in limit.conf agent-sign-update.service
  head -c 4000000 /dev/urandom > "$w/large"
  N=$(commit "Agent Sign release: with a large file")
  if in_c 'systemctl start agent-sign-update' 2>/dev/null; then fail "a fetch over the limit passed"; fi
  status_has "cannot fetch main"
  eq "$(installed)" "$A" installed; eq "$(answers)" "pending 0" relay
  in_c 'rm /etc/systemd/system/agent-sign-update.service.d/limit.conf && systemctl daemon-reload'
  in_c 'agent-sign-update now' >/dev/null || fail "the fetch with the real limit"
  eq "$(installed)" "$N" "installed with the real limit"
  echo "ok: a large file in the repo"
}

# At the end of each scenario: whatever happened before, nothing stays.
uninstall() {
  in_c 'agent-sign-update disable' >/dev/null; json_has '"mode":"off"'
  eq "$(in_c 'systemctl is-active agent-sign-update-request.path' || true)" inactive "the path unit when updates are off"
  # install.sh refuses while a check runs, and the last one of a scenario can still run.
  for _ in $(seq 120); do
    case $(in_c 'systemctl show -p ActiveState --value agent-sign-update') in
      active | activating | deactivating) sleep 0.5 ;;
      *) break ;;
    esac
  done
  in_c 'rm -rf /srv/keep /etc/systemd/system/agent-sign-update*.d; /t/bundle/install.sh --uninstall --purge' >/dev/null || fail uninstall
  eq "$(in_c 'find / -xdev -name "*agent-sign*" -not -path "/proc/*" -not -path "/usr/local/go/*" -not -path "/var/log/*" -not -path "/sys/*" -not -path "/tmp/*" -not -path "/run/*" -not -path "/var/tmp/*"')" "" "files after the uninstall"
  if in_c 'id agent-sign' >/dev/null 2>&1; then fail "the user stays"; fi
  echo "ok: uninstall"
}

scenario() {
  SECONDS=0
  use "$1"
  if [ "$1" != releases ]; then
    new_container "$run:installed"
    boot
    drop_in warm.conf agent-sign-update.service
  fi
  "$1"
  uninstall
  "${docker[@]}" rm -f "$name" >/dev/null
  echo "PASS in $SECONDS s"
}
scenarios=${*:-releases crash stopped restarted disabled killed power_loss repair sandbox_key requests many_requests request_in_check full_disk large_file}
for s in $scenarios; do
  [ "$s" = releases ] || { mkdir "$tmp/$s"; cp -R "$tmp/releases/work" "$tmp/releases/repo.git" "$tmp/$s/"; }
done
case " $scenarios " in *" releases "*) ;; *) "${docker[@]}" rm -f "$name" >/dev/null ;; esac
pids=()
for s in $scenarios; do
  (scenario "$s") > "$tmp/log/$s" 2>&1 &
  pids+=($!) running+=("$s")
done
failed=
for pid in "${pids[@]}"; do
  s=${running[0]} rc=0
  wait "$pid" || rc=$?
  echo "=== $s"
  cat "$tmp/log/$s"
  running=("${running[@]:1}")
  [ "$rc" = 0 ] || { echo "=== $s: FAILED"; failed="$failed $s"; }
done
[ -z "$failed" ] || { echo "FAIL:$failed" >&2; exit 1; }
echo PASS
