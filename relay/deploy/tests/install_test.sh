#!/bin/bash
# Tests of install.sh below a temp folder (AGENT_SIGN_INSTALL_ROOT), with stubs for the programs that
# change the system. It needs no root and no network.
# The stub scripts and the test functions, which run by name, confuse these checks:
# shellcheck disable=SC2016,SC2317,SC2329
set -euo pipefail
deploy=$(cd "$(dirname "$0")/.." && pwd)
# macOS 15 has sha256sum too, but no GNU stat and sed.
[ "$(uname)" = Linux ] || { echo "SKIP: install.sh is for Linux"; exit 0; }
umask 022
top=$(mktemp -d)
trap 'rm -rf "$top"' EXIT
mkdir "$top/stubs"
cat > "$top/stubs/systemctl" <<'STUB'
#!/bin/bash
echo "$*" >> "$T/log"
unit=${!#}
case "$1" in
  --version) echo "systemd $(cat "$T/systemd" 2>/dev/null || echo 257) (test)"; echo "+PAM" ;;
  is-active) [ "$(cat "$T/active")" = active ] ;;
  is-enabled) [ -e "$T/timer" ] ;;
  show) case "$*" in *MainPID*) cat "$T/pid" ;; *) echo inactive ;; esac ;;
  enable) [ ! -e "$T/enable-fails" ] || { echo "unit is masked" >&2; exit 1; } ;;
  reset-failed) rm -f "$T/limit" ;;
  restart)
    [ ! -e "$T/limit" ] || exit 1
    echo x >> "$T/pid"
    if "$T/root/usr/local/bin/agent-sign" serve; then echo active; else echo activating; fi > "$T/active" ;;
esac
STUB
for s in getent useradd groupadd usermod userdel groupdel; do
  printf '#!/bin/bash\necho "%s $*" >> "$T/log"\n' $s > "$top/stubs/$s"
done
printf '#!/bin/bash\n[ "${1:-}" != nobody-here ]\n' > "$top/stubs/id"
printf '#!/bin/bash\necho "ss $*" >> "$T/log"\ncat "$T/ss" 2>/dev/null || true\n' > "$top/stubs/ss"
chmod 755 "$top/stubs"/*
export PATH=$top/stubs:$PATH
export AGENT_SIGN_INSTALL_ANSWER_WAIT=0 AGENT_SIGN_INSTALL_SETTLE=0

fail() { echo "FAIL: $test_name: $*" >&2; sed 's/^/    | /' "$T/out" >&2 || true; exit 1; }
has() { grep -qF -- "$1" "$T/out" || fail "the output has no '$1'"; }
# bundle <version> <0 when the relay runs>: a bundle with a stub relay in $T/<version>.
bundle() {
  local d=$T/$1 f
  mkdir "$d"
  for f in install.sh agent-sign.service agent-sign-apns.conf agent-sign-git-setup agent-sign-update agent-sign-update.service agent-sign-update.timer agent-sign-update-recover.service \
    agent-sign-update-request.service agent-sign-update-request.path; do
    cp "$deploy/$f" "$d/"
  done
  echo "# $1" >> "$d/agent-sign.service"
  cat > "$d/agent-sign" <<RELAY
#!/bin/bash
case \$1 in
  version) echo "agent-sign $1" ;;
  serve) exit $2 ;;
  status) [ "\$(cat "\$T/active")" = active ] && cat "\$T/pending" ;;
esac
RELAY
  echo "git $1" > "$d/agent-sign-git"
  chmod 755 "$d/agent-sign" "$d/agent-sign-git"
  sums "$d"
}
sums() { (cd "$1" && rm -f SHA256SUMS && sha256sum -- * > "$T/sums" && mv "$T/sums" SHA256SUMS); }
run() { "$T/$1/install.sh" vm https://x.example 10.0.0.2 agent > "$T/out" 2>&1; }
version() { "$R/usr/local/bin/agent-sign" version | cut -d' ' -f2; }
setup() {
  T=$top/$1 R=$top/$1/root
  export T AGENT_SIGN_INSTALL_ROOT=$R
  mkdir -p "$R"
  echo inactive > "$T/active"
  printf 'pending 0\nmore text\n' > "$T/pending"
  : > "$T/out"
  bundle v1 0
  run v1 || fail "the first install"
}

test_first_install() {
  local f
  [ "$(version)" = v1 ] || fail version
  for f in usr/local/bin/agent-sign-git usr/local/bin/agent-sign-git-setup usr/local/sbin/agent-sign-update \
    etc/systemd/system/agent-sign.service etc/systemd/system/agent-sign-update.service etc/systemd/system/agent-sign-update.timer \
    etc/systemd/system/agent-sign-update-{recover,request}.service etc/systemd/system/agent-sign-update-request.path; do
    [ -e "$R/$f" ] || fail "no $f"
  done
  grep -q '"timeout_seconds": 60' "$R/etc/agent-sign/config.json" || fail config
  [ "$(stat -c %a "$R/etc/agent-sign/config.json")" = 600 ] || fail "other users can read the config"
  # sudo does not find them without the path on RHEL.
  has "run 'sudo $R/usr/local/bin/agent-sign pair'"
  has "sudo $R/usr/local/sbin/agent-sign-update enable <commit>"
  if grep -Eq "^enable .*(timer|path)" "$T/log"; then fail "it turned the updates on"; fi
  grep -q "^enable .*agent-sign-update-recover.service" "$T/log" || fail "it did not enable the unit for the boot"
}
# Another program on the port, for example the relay of an older version.
test_port_in_use() {
  local at
  on() { echo "LISTEN 0 4096 $1 0.0.0.0:* users:((\"$2\",pid=$3,fd=7))" > "$T/ss"; }
  bundle v2 0; echo 4711 > "$T/pid"
  # The relay itself holds it.
  on "*:7443" agent-sign 4711
  run v2 || fail "a second run over our own relay"
  grep -qx "ss -Hltnp sport = :7443" "$T/log" || fail "it did not look at the port"
  # ss cannot name the process. Our relay runs, so it is the one. With no relay, it is another program.
  echo "LISTEN 0 4096 *:7443 *:*" > "$T/ss"
  run v2 || fail "a second run with no name of the process"
  echo inactive > "$T/active"
  if run v2; then fail "it took the port of an unknown program"; fi
  has "an unknown program (pid unknown)"
  echo active > "$T/active"
  "$T/v1/install.sh" --uninstall --purge > "$T/out" 2>&1
  : > "$T/log"
  on "0.0.0.0:7443" old-relay 4712
  if run v1; then fail "it took a port that is in use"; fi
  has "old-relay (pid 4712), which listens on 0.0.0.0:7443"; has "Nothing changed"
  [ ! -e "$R/etc/agent-sign" ] && [ ! -e "$R/usr/local/bin/agent-sign" ] || fail "it changed files"
  if grep -Eq "^(groupadd|useradd|usermod|enable|restart|disable)" "$T/log"; then fail "it changed the system: $(cat "$T/log")"; fi
  # The address and the port of the config count.
  mkdir -p "$R/etc/agent-sign"; printf '{\n "listen" : "127.0.0.1:7555"\n}\n' > "$R/etc/agent-sign/config.json"
  for at in "127.0.0.1:7555" "*:7555" "0.0.0.0:7555"; do
    on "$at" other 4712
    if run v1; then fail "it took $at"; fi
  done
  on "100.64.0.1:7555" other 4712; run v1 || fail "another address is free"
  grep -qx "ss -Hltnp sport = :7555" "$T/log" || fail "it did not look at the port of the config"
}
# A wrong argument of the first run must not stay in the config.
test_first_run_with_wrong_arguments() {
  local c=$R/etc/agent-sign/config.json
  bad() {
    if "$T/v1/install.sh" "$@" > "$T/out" 2>&1; then fail "it took: $*"; fi
    [ ! -e "$c" ] || fail "it wrote the config for: $*"
    has "$text"
  }
  rm "$c"
  text="the relay name must be"
  for a in "Build VM" Build_VM "" 'a"b' "$(printf '%033d' 1)" $'vm\nvm'; do bad "$a" https://x.example 10.0.0.2 agent; done
  text="the phone URL must be"
  for a in x.example http://x.example https:// https://x.example/a https://u@x.example "https://x.example?a" https://x.example:port; do
    bad vm "$a" 10.0.0.2 agent
  done
  text="the allowed source must be"
  for a in host 10.0.0 10.0.0.256 10.0.0.0/8 ""; do bad vm https://x.example "$a" agent; done
  "$T/v1/install.sh" vm 'https://[fd00::1]:8443/' fd00::2 agent > "$T/out" 2>&1 || fail "it refused good values"
  # A kept config names the arguments that have no effect.
  "$T/v1/install.sh" other 'https://[fd00::1]:8443/' fd00::3 agent > "$T/out" 2>&1 || fail "the second run"
  has '"name":"other"'; has '"fd00::3"'; has "no effect"
  if grep -q '"url":' "$T/out"; then fail "it names an argument that is in the config"; fi
}
# A full disk while it writes the first config. The next run must not keep a part of it.
test_first_run_with_a_full_disk() {
  local c=$R/etc/agent-sign/config.json
  rm "$c"; mkdir "$T/stubs"
  printf '#!/bin/bash\n[ $# != 0 ] || { echo "cat: write error: No space left on device" >&2; exit 1; }\nexec /bin/cat "$@"\n' > "$T/stubs/cat"
  chmod 755 "$T/stubs/cat"
  if PATH=$T/stubs:$PATH run v1; then fail "it went on with no config"; fi
  has "No space left on device"
  [ -z "$(ls "$R/etc/agent-sign")" ] || fail "a part of the config stays: $(ls "$R/etc/agent-sign")"
  run v1 || fail "the next run"
  grep -q '"name": "vm"' "$c" || fail "the next run has no config"
}
test_first_run_with_a_bad_relay() {
  "$T/v1/install.sh" --uninstall --purge > "$T/out" 2>&1 || fail purge
  bundle v2 1
  # The second run finds the files of the first one.
  for _ in 1 2; do
    : > "$T/log"
    if run v2; then fail "a relay that does not answer passed"; fi
    [ ! -e "$R/etc/agent-sign/config.json" ] || fail "the config of the failed run stays"
    [ "$(tail -n 1 "$T/log")" = "disable --now agent-sign" ] || fail "the relay starts again and again"
  done
  "$T/v1/install.sh" vm https://y.example 10.0.0.2 agent > "$T/out" 2>&1 || fail "the next run"
  grep -q https://y.example "$R/etc/agent-sign/config.json" || fail "the next run has an old config"
}
test_upgrade_and_rollback() {
  echo mine > "$R/etc/agent-sign/config.json"
  bundle v2 0; run v2 || fail "the upgrade"
  [ "$(version)" = v2 ] || fail version
  [ "$(cat "$R/etc/agent-sign/config.json")" = mine ] || fail "it changed the config"
  touch "$T/timer"
  "$T/v2/install.sh" --rollback > "$T/out" 2>&1 || fail rollback
  [ "$(version)" = v1 ] || fail "version after the rollback"
  grep -q '^# v1' "$R/etc/systemd/system/agent-sign.service" || fail "the unit after the rollback"
  has "agent-sign-update disable"
  sed -i 's/^  serve) .*/  serve) exit 1 ;;/' "$R/usr/local/lib/agent-sign/previous-manual/"*_agent-sign
  if "$T/v2/install.sh" --rollback > "$T/out" 2>&1; then fail "an earlier relay that crashes passed"; fi
}
# The README asks for the same command again after apns.p8. A failed upgrade changes nothing either.
test_same_build_again_keeps_the_way_back() {
  bundle v2 0; bundle v3 1; run v2 || fail "the upgrade"
  echo key > "$R/etc/agent-sign/apns.p8"
  run v2 || fail "the same build again"
  if run v3; then fail "a relay that does not answer passed"; fi
  [ "$(version)" = v2 ] || fail "version after a failed upgrade"
  # A kill between the two renames.
  mv "$R/usr/local/lib/agent-sign/previous-manual" "$R/usr/local/lib/agent-sign/previous-manual.older"
  run v2 || fail "the same build after a kill"
  # A kill right after them: the copy of v2 is there, and no list of its files.
  local p=$R/usr/local/lib/agent-sign/previous-manual
  mv "$p" "$p.older"; cp -R "$p.older" "$p"
  cp "$R/usr/local/bin/agent-sign" "$p/$(echo "$R/usr/local/bin/agent-sign" | tr / _)"
  run v2 || fail "the same build after a later kill"
  # A kill at the end of the run, when it removes the copy of v2.
  mkdir "$T/stubs"
  printf '#!/bin/bash\n/bin/rm "$@"\nif [ "${!#}" = "%s" ] && [ -e "%s.older" ]; then kill -9 $PPID; fi\n' "$p" "$p" > "$T/stubs/rm"; chmod 755 "$T/stubs/rm"
  if PATH=$T/stubs:$PATH run v2; then fail "the kill did not come"; fi
  if [ -e "$p" ] || [ ! -e "$p.older" ]; then fail "the kill came at another moment"; fi
  if run v3; then fail "a relay that does not answer passed after a kill"; fi
  [ "$(version)" = v2 ] || fail "version after a kill and a failed upgrade: $(version)"
  run v2 || fail "the same build after a kill and a failed upgrade"
  [ "$(cd "$R/usr/local/lib/agent-sign" && echo *)" = previous-manual ] || fail "files stay: $(ls "$R/usr/local/lib/agent-sign")"
  "$T/v2/install.sh" --rollback > "$T/out" 2>&1 || fail rollback
  [ "$(version)" = v1 ] || fail "it went back to $(version)"
}
test_bad_relay_goes_back() {
  bundle v2 1
  if run v2; then fail "a relay that does not answer passed"; fi
  has "The earlier relay runs again."
  [ "$(version)" = v1 ] && [ "$(cat "$T/active")" = active ] || fail "no roll back"
  # The backup is still v1 when the run stops before the roll back.
  cp "$T/v2/agent-sign" "$R/usr/local/bin/agent-sign"; cp "$T/v2/SHA256SUMS" "$R/usr/local/lib/agent-sign/previous-manual.keep"
  if run v2; then fail "a relay that does not answer passed"; fi
  [ "$(version)" = v1 ] || fail "the interrupted run lost the backup"
}
# An interrupted run, then an update from the updater: the update is the last good relay.
test_update_after_an_interrupted_run() {
  bundle v2 0; bundle v3 1; bundle v9 0
  "$T/v2/install.sh" vm https://x.example 10.0.0.2 agent > "$T/out" 2>&1 || fail install
  cp "$T/v2/SHA256SUMS" "$R/usr/local/lib/agent-sign/previous-manual.keep"
  cp "$T/v9/agent-sign" "$R/usr/local/bin/agent-sign"
  if run v3; then fail "a relay that does not answer passed"; fi
  [ "$(version)" = v9 ] || fail "it went back to $(version)"
}
# After a manual install, the updater must not go back to its own older files.
test_forgets_the_files_of_the_updater() {
  local how u=$R/etc/agent-sign/update l=$R/usr/local/lib/agent-sign
  mkdir -p "$u"
  bundle v2 0; bundle v3 1
  for how in install rollback fail; do
    mkdir -p "$l/backup" "$l/previous"; echo "x 1" > "$u/installing"
    case $how in
      install) run v2 || fail install ;;
      rollback) "$T/v2/install.sh" --rollback > "$T/out" 2>&1 || fail rollback ;;
      fail)
        if run v3; then fail "a relay that does not answer passed"; fi
        [ -e "$u/installing" ] && [ -d "$l/backup" ] || fail "a failed install removed the marker"
        continue ;;
    esac
    [ ! -e "$u/installing" ] && [ ! -e "$l/backup" ] && [ ! -e "$l/previous" ] || fail "$how: files of the updater stay"
  done
}
test_start_limit() {
  bundle v2 0; touch "$T/limit"
  run v2 || fail "the start limit stopped the upgrade"
}
test_enable_error_shows() {
  bundle v2 0; touch "$T/enable-fails"
  if run v2; then fail "enable failed, and install.sh passed"; fi
  has "unit is masked"
}
test_busy_relay() {
  bundle v2 0; echo "pending 1" > "$T/pending"
  if AGENT_SIGN_INSTALL_IDLE_WAIT=1 run v2; then fail "it did not wait"; fi
  has "Nothing changed"; [ "$(version)" = v1 ] || fail version
  AGENT_SIGN_INSTALL_IDLE_WAIT=0 run v2 || fail "it waited"
}
test_checksums() {
  bundle v2 0; echo "# x" >> "$T/v2/agent-sign-update"
  if run v2; then fail "a changed file passed"; fi
  sums "$T/v2"; sed -i '/agent-sign-update$/d' "$T/v2/SHA256SUMS"
  if run v2; then fail "a file that SHA256SUMS does not list passed"; fi
  has "does not list agent-sign-update"
  rm "$T/v2/SHA256SUMS"
  if run v2; then fail "no SHA256SUMS passed"; fi
  has "Run build.sh"; [ "$(version)" = v1 ] || fail version
}
test_other_processor() {
  local m b
  mkdir "$T/stubs"
  printf '#!/bin/bash\necho "$M"\n' > "$T/stubs/uname"; chmod 755 "$T/stubs/uname"
  bundle v2 0
  for m in aarch64 x86_64; do
    for b in 3e b7; do
      # The start of a real program. The rest does not matter here.
      { printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000'; printf '%b' "\\x$b"; } > "$T/v2/agent-sign"; sums "$T/v2"
      case $m,$b in
        aarch64,3e | x86_64,b7)
          if M=$m PATH=$T/stubs:$PATH run v2; then fail "$m took $b"; fi
          has "Nothing changed. Build it with: GOARCH="; [ "$(version)" = v1 ] || fail "$m, $b: it changed files" ;;
        *) M=$m PATH=$T/stubs:$PATH run v2 || true
          if grep -q "this build is for" "$T/out"; then fail "$m refused $b"; fi ;;
      esac
    done
  done
}
test_no_updater_in_the_bundle() {
  bundle v2 0; rm "$T"/v2/agent-sign-update*; sums "$T/v2"
  run v2 || fail install
  has "This folder has no updater"
}
test_apns() {
  echo key > "$R/etc/agent-sign/apns.p8"; chmod 644 "$R/etc/agent-sign/apns.p8"
  bundle v2 0; run v2 || fail install
  [ "$(stat -c %a "$R/etc/agent-sign/apns.p8")" = 600 ] || fail "the mode of the key"
  [ -e "$R/etc/systemd/system/agent-sign.service.d/apns.conf" ] || fail "no drop-in"
  if grep -q warning "$T/out"; then fail "a warning with a new systemd"; fi
  echo 245 > "$T/systemd"; run v2 || fail "install with an old systemd"
  has "this server has systemd 245"
}
test_uninstall() {
  mkdir -p "$R/var/lib/agent-sign" "$R/var/lib/private/agent-sign-update" "$R/etc/agent-sign/update" "$R/run/agent-sign-update"
  "$T/v1/install.sh" --uninstall > "$T/out" 2>&1 || fail uninstall
  [ -z "$(find "$R/usr" "$R/etc/systemd" "$R/var/lib/private" ! -type d)" ] || fail "files stay"
  [ ! -e "$R/etc/agent-sign/update" ] && [ ! -e "$R/usr/local/lib/agent-sign" ] && [ ! -e "$R/run/agent-sign-update" ] ||
    fail "updater files stay"
  [ -e "$R/etc/agent-sign/config.json" ] && [ -d "$R/var/lib/agent-sign" ] || fail "it deleted the config or the state"
  grep -q "disable --now agent-sign.service" "$T/log" || fail "the relay runs"
  grep -q "disable --now agent-sign-update-request.path" "$T/log" || fail "the path unit stays on"
  if grep -q userdel "$T/log"; then fail "it deleted the user"; fi
  "$T/v1/install.sh" --uninstall --purge > "$T/out" 2>&1 || fail purge
  [ ! -e "$R/etc/agent-sign" ] && [ ! -e "$R/var/lib/agent-sign" ] || fail "purge kept files"
  run v1 || fail "install after the uninstall"
  # Settings of other tools in the same folder stay.
  touch "$R/etc/agent-sign/unlock.conf" "$R/etc/agent-sign/ca.fp" "$R/etc/agent-sign/apns.p8" "$R/etc/agent-sign/apns-sandbox.p8"
  mkdir -p "$R/etc/systemd/system/agent-sign.service.d"
  touch "$R/etc/systemd/system/agent-sign.service.d/apns-sandbox.conf"
  "$T/v1/install.sh" --uninstall > "$T/out" 2>&1 || fail "the second uninstall"
  [ -e "$R/etc/agent-sign/apns-sandbox.p8" ] && [ -e "$R/etc/systemd/system/agent-sign.service.d/apns-sandbox.conf" ] ||
    fail "an uninstall deleted the sandbox key"
  "$T/v1/install.sh" --uninstall --purge > "$T/out" 2>&1 || fail "the second purge"
  [ "$(cd "$R/etc/agent-sign" && echo *)" = "ca.fp unlock.conf" ] || fail "purge: $(ls "$R/etc/agent-sign")"
  has "/etc/agent-sign/unlock.conf"
  [ ! -e "$R/etc/systemd/system/agent-sign.service.d" ] || fail "the drop-in for the sandbox key stays"
}
test_usage() {
  local a
  for a in --help "--uninstall --all" "--rollback x" "a b"; do
    # shellcheck disable=SC2086
    if "$T/v1/install.sh" $a > "$T/out" 2>&1; then fail "it took '$a'"; fi
    has "install.sh <relay name>"
  done
}

for test_name in $(declare -F | awk '{print $3}' | grep '^test_'); do
  (setup "$test_name"; "$test_name")
  echo "ok: $test_name"
done
echo PASS
