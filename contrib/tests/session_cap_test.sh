#!/bin/bash
# Tests agent-sign-session-cap against a real sshd and real SSH connections. journalctl is a
# stand-in that serves sshd's own log with time stamps, and honours --since and the matches.
# SLOW=1 also holds a login back for two minutes, as a client can when LoginGraceTime allows it.
# shellcheck disable=SC1091,SC2154  # lib.sh, and the names that it and connect() set
. "$(dirname "$0")/lib.sh"

copy "$contrib/host/agent-sign-session-cap"
# The file age makes each connection older: the process that starts "now" starts later.
sed -i "s|^now_ticks=\$(proc_start self)|now_ticks=\$((\$(proc_start self) + hz * \$(cat '$T/age' 2>/dev/null \|\| echo 0)))|" "$T/bin/agent-sign-session-cap"
eq "the test can set the age" "$(grep -c "^now_ticks=.*$T/age" "$T/bin/agent-sign-session-cap")" 1
# The file shift moves the time stamps of the log, no-log empties it, and old.log has lines that come
# before it. The file fields has the values of _UID, _COMM, _SYSTEMD_UNIT, and _SYSTEMD_SLICE for each line.
fields() { echo "$*" >"$T/fields"; }
fields 0 sshd ssh.service system.slice
stub journalctl <<J
#!/bin/bash
[ ! -e "$T/journal-fails" ] || { echo "journalctl: stand-in failure" >&2; exit 1; }
[ ! -e "$T/no-log" ] || exit 0
read -r uid comm unit slice <"$T/fields"
declare -A field=([_UID]=\$uid [_COMM]=\$comm [_SYSTEMD_UNIT]=\$unit [_SYSTEMD_SLICE]=\$slice) group=()
since=0; upto=99999999999; unix=0; found=0
# In a group, each field must have one of its values. A + starts another group.
end_group() { [ "\${#group[@]}" = 0 ] || [[ " \${group[*]} " = *" no "* ]] || found=1; group=(); }
while [ \$# -gt 0 ]; do
  case "\$1" in
    --since) since=\${2#@}; shift ;; --until) upto=\${2#@}; shift ;;
    -o) [ "\$2" != short-unix ] || unix=1; shift ;;
    +) end_group ;;
    _UID=*|_COMM=*|_SYSTEMD_UNIT=*|_SYSTEMD_SLICE=*)
      k=\${1%%=*}
      if [ "\${field[\$k]}" = "\${1#*=}" ]; then group[\$k]=yes; else group[\$k]=\${group[\$k]:-no}; fi ;;
    *) echo "journalctl: the stand-in does not know \$1" >&2; exit 1 ;;
  esac
  shift
done
end_group
[ "\$found" = 1 ] || exit 0
shift=\$(cat "$T/shift" 2>/dev/null || echo 0)
while IFS= read -r l; do
  t=\${l%% *}; t=\$((\${t%.*} + shift))
  [ "\$t" -ge "\$since" ] && [ "\$t" -le "\$upto" ] || continue
  if [ "\$unix" = 1 ]; then printf '%s.000000 %s\n' "\$t" "\${l#* }"; else printf '%s\n' "\${l#*: }"; fi
done < <(cat "$T/old.log" 2>/dev/null; cat "$T/sshd.log")
J
# ps as an older one is in a container: each process looks new.
printf '#!/bin/sh\necho 0\n' | stub ps
stub ss <<J
#!/bin/bash
[ ! -e "$T/ss-fails" ] || exit 1
real=/usr/bin/ss; [ -x "\$real" ] || real=/usr/sbin/ss
if [ -e "$T/no-pids" ]; then "\$real" "\$@" | sed 's/ users:.*//'; exit; fi
if [ -e "$T/mapped" ]; then "\$real" "\$@" | sed 's/127\.0\.0\.1:/[::ffff:127.0.0.1]:/g'; else "\$real" "\$@"; fi
J
stub curl <<J
#!/bin/bash
[ ! -e "$T/curl-slow" ] || sleep 3
printf '%s\n' "\$*" >>"$T/ntfy.log"
cat >>"$T/ntfy.in"
J

[ "${SLOW:-0}" = 0 ] || export GRACE=140
start_sshd
echo "$CA_FP" >"$T/ca.fp"
cat >"$T/cap.conf" <<CFG
SRC=127.0.0.1
RELAY_NAME=build-vm
CA_FP_FILE=$T/ca.fp
USER=$me
PORT=$port
NTFY_URL=http://127.0.0.1:1/t
CFG
cap() { "$T/bin/agent-sign-session-cap" -c "${CONF:-$T/cap.conf}" "$@" 2>&1; }

# connect NAME KEY opens a connection that stays busy. Its pid goes to pid_NAME, and its client
# port to port_NAME.
connect() {
  local name=$1 key=$2 before
  before=$(grep -c ': Accepted ' "$T/sshd.log")
  ssh -F none -p "$port" -o UserKnownHostsFile="$T/known_hosts" -o IdentityAgent=none -o IdentitiesOnly=yes \
    -o BatchMode=yes -i "$key" "$me@127.0.0.1" 'exec sleep 300' >"$T/ssh.$name" 2>&1 &
  printf -v "pid_$name" %s $!
  for _ in {1..50}; do [ "$(grep -c ': Accepted ' "$T/sshd.log")" -gt "$before" ] && break; sleep 0.1; done
  printf -v "port_$name" %s "$(grep ': Accepted ' "$T/sshd.log" | tail -n 1 | sed 's/.* port \([0-9]*\) ssh2.*/\1/')"
}
alive() { sleep 0.3; kill -0 "$1" 2>/dev/null; }
closed() { if alive "$2"; then bad "$1"; else ok "$1"; fi; }
open() { if alive "$2"; then ok "$1"; else bad "$1"; fi; }
drop() { kill "$@" 2>/dev/null; wait "$@" 2>/dev/null; sleep 0.5; }
newkey() { ssh-keygen -q -t ed25519 -N '' -C '' -f "$T/$1"; }
for k in window many busy; do newkey $k; done

echo "== a certificate window"
cert "$T/window" 20 reqWindow
connect w "$T/window"
until_w=$(grep -o 'req=reqWindow until=[0-9]*' "$T/sshd.log" | tail -n 1 | sed 's/.*=//')
out=$(cap)
has "kept inside its window" "$out" "^keep: 127\.0\.0\.1:$port_w .* until [0-9:]+$"
# The end time of a certificate counts for each account, not only for USER. An older config has USER.
sed 's/^USER=.*/USER=someone-else/' "$T/cap.conf" >"$T/cap7.conf"
grep -v '^USER=' "$T/cap.conf" >"$T/cap8.conf"
for c in cap7 cap8; do
  has "$c: another account keeps its window" "$(CONF=$T/$c.conf cap --dry-run)" "^keep: 127\.0\.0\.1:$port_w .* until [0-9:]+$"
done
# An earlier login from the same client port, in the lines that the cap reads. Its window is over.
now=$(date +%s)
grep ': Accepted ' "$T/sshd.log" | tail -n 1 |
  sed -e "s/^[0-9]*/$((now - 60))/" -e 's/req=[^ ]*/req=reqEarlier/' -e "s/until=[0-9]*/until=$((now - 30))/" >"$T/old.log"
has "the earlier line is a login from this port" "$(cat "$T/old.log")" "^$((now - 60))\..* port $port_w ssh2: .*req=reqEarlier until=$((now - 30)) "
has "an earlier login from the same port does not count" "$(cap --dry-run)" "^keep: 127\.0\.0\.1:$port_w .* until $(date -d "@$until_w" +%H:%M)$"
# A line for the same port from a process that is not the sshd of this connection.
grep ': Accepted ' "$T/sshd.log" | tail -n 1 |
  sed -e 's/sshd\[[0-9]*\]/sshd[999999999]/' -e "s/until=[0-9]*/until=$((now - 30))/" >"$T/old.log"
has "the other line names another process" "$(cat "$T/old.log")" "^[0-9.]+ host sshd\[999999999\]: Accepted .* port $port_w ssh2: .* until=$((now - 30)) "
has "a line of another process does not count" "$(cap --dry-run)" "^keep: 127\.0\.0\.1:$port_w .* until $(date -d "@$until_w" +%H:%M)$"
rm "$T/old.log"
# sshd with "FingerprintHash md5". The cap cannot compare the CA, and says so.
cp "$T/sshd.log" "$T/sha256.log"
sed -i '/: Accepted /s/SHA256:[A-Za-z0-9+/]*/MD5:0a:1b:2c/g' "$T/sshd.log"
out=$(cap --dry-run); rc=$?
eq "MD5 fingerprints: exit status" "$rc" 1
has "MD5 fingerprints: says what to set" "$out" "^keep: 127\.0\.0\.1:$port_w .*FingerprintHash sha256"
cat "$T/sha256.log" >"$T/sshd.log"
# journald can file the line under the login session, not under the unit of sshd.
for comm in sshd sshd-session; do
  fields 0 $comm session-7.scope user-1000.slice
  has "a line of $comm in a login session counts" "$(cap --dry-run)" "^keep: 127\.0\.0\.1:$port_w .* until "
done
fields 1000 sshd session-7.scope user-1000.slice
has "a line of a normal user does not count" "$(cap --dry-run)" "^keep: 127\.0\.0\.1:$port_w .*not logged in yet"
fields 0 logger session-7.scope user-1000.slice
has "a line of another program does not count" "$(cap --dry-run)" "^keep: 127\.0\.0\.1:$port_w .*not logged in yet"
fields 0 sshd ssh.service system.slice
while [ "$(date +%s)" -le "$until_w" ]; do sleep 0.5; done
out=$(cap --dry-run)
has "--dry-run names it" "$out" "^DRY RUN would end: 127\.0\.0\.1:$port_w "
open "--dry-run ends nothing" "$pid_w"
has "another account ends after its window" "$(CONF=$T/cap7.conf cap --dry-run)" "would end: 127\.0\.0\.1:$port_w .*certificate window ended"
touch "$T/mapped"
has "a dual-stack listener's peer address counts" "$(cap --dry-run)" "would end: 127\.0\.0\.1:$port_w .*certificate window ended"
rm "$T/mapped"
echo 125 >"$T/shift"
has "a login accepted 125 s after the start keeps its window" "$(cap --dry-run)" "would end: .*certificate window ended"
rm "$T/shift"
out=$(cap); rc=$?
has "ended after its window" "$out" "^ending: 127\.0\.0\.1:$port_w .*certificate window ended"
eq "exit status" "$rc" 0
closed "the connection is gone" "$pid_w"
has "one ntfy message" "$(cat "$T/ntfy.log")" "Ended 1 SSH connection"
eq "the URL is no argument of curl" "$(grep -c 127.0.0.1:1/t "$T/ntfy.log")" 0
eq "curl reads the URL from its input" "$(cat "$T/ntfy.in")" 'url = "http://127.0.0.1:1/t"'

echo "== the age comes from the start of the process"
newkey aged; cert "$T/aged" 600 reqAged
sed 's/^RELAY_NAME=.*/RELAY_NAME=/' "$T/cap.conf" >"$T/cap6.conf"
echo MAX_AGE=8 >>"$T/cap6.conf"
connect a "$T/aged"
has "kept at first" "$(CONF=$T/cap6.conf cap)" "^keep: 127\.0\.0\.1:$port_a "
sleep 9
has "ended after MAX_AGE" "$(CONF=$T/cap6.conf cap)" "^ending: 127\.0\.0\.1:$port_a .*cap 0h00m"
closed "it is gone" "$pid_a"

echo "== a wrong number in the config"
newkey numbers; cert "$T/numbers" 2 reqNumbers
connect n "$T/numbers"
{ cat "$T/cap.conf"; printf '%s\n' 'MAX_AGE=3600 # one hour' HARD_MAX=8h LOGIN_MAX=; } >"$T/cap10.conf"
sleep 3
out=$(CONF=$T/cap10.conf cap); rc=$?
eq "exit status" "$rc" 1
has "names MAX_AGE, and the value that counts" "$out" "MAX_AGE must be a number of seconds, not '3600 # one hour'. The cap uses 14700"
has "names HARD_MAX" "$out" "HARD_MAX must be a number of seconds, not '8h'. The cap uses 29100"
hasnt "an empty value is the default" "$out" "LOGIN_MAX must"
has "still ends the connection" "$out" "^ending: 127\.0\.0\.1:$port_n .*certificate window ended"
closed "it is gone" "$pid_n"

echo "== a certificate of the pinned CA with another key ID"
newkey odd
ssh-keygen -q -s "$T/ca" -I "agent-sign other-vm req=reqOdd until=$(($(date +%s) + 600))" -n agent-sign-build-vm -V -60s:+600s "$T/odd.pub"
connect f "$T/odd"
has "kept at first, and says why it is short" "$(cap)" "^keep: 127\.0\.0\.1:$port_f .*cannot read the end time.*0h15m.*RELAY_NAME"
has "the same for another account" "$(CONF=$T/cap7.conf cap)" "^keep: 127\.0\.0\.1:$port_f .*cannot read the end time.*0h15m.*RELAY_NAME"
echo 901 >"$T/age"
has "ended after 15 minutes, not at MAX_AGE" "$(cap --dry-run)" "would end: 127\.0\.0\.1:$port_f .*no readable end time"
sed "s|^CA_FP_FILE=.*|CA_FP_FILE=$T/other.fp|" "$T/cap.conf" >"$T/cap5.conf"
ssh-keygen -lf "$T/hostkey.pub" | awk '{print $2}' >"$T/other.fp"
has "another CA keeps MAX_AGE" "$(CONF=$T/cap5.conf cap --dry-run)" "^keep: 127\.0\.0\.1:$port_f "
rm "$T/age"
drop "$pid_f"
newkey more
cert "$T/more" 28800 reqMore more
connect g "$T/more"
has "text after the end time: the end time does not count" "$(cap)" "^keep: 127\.0\.0\.1:$port_g .*cannot read the end time.*0h15m"
echo 890 >"$T/age"
has "text after the end time: kept for 15 minutes" "$(cap --dry-run)" "^keep: 127\.0\.0\.1:$port_g "
echo 901 >"$T/age"
has "text after the end time: ended after that" "$(cap --dry-run)" "would end: 127\.0\.0\.1:$port_g .*no readable end time"
rm "$T/age"
drop "$pid_g"

echo "== many expired connections, and a slow ntfy server"
cert "$T/many" 6 reqMany
for i in 1 2 3 4 5 6 7 8; do connect "m$i" "$T/many"; done
sleep 6
: >"$T/ntfy.log"; touch "$T/curl-slow"
t0=$SECONDS
out=$(cap)
took=$((SECONDS - t0))
rm "$T/curl-slow"
eq "all end in one run" "$(grep -c '^ending: ' <<<"$out")" 8
if [ "$took" -lt 12 ]; then ok "in $took s"; else bad "took $took s"; fi
eq "with one message" "$(grep -c 'Ended 8 SSH' "$T/ntfy.log")" 1
closed "the last one is gone" "$pid_m8"

echo "== missing data is not silent"
cert "$T/busy" 600 reqBusy
connect x "$T/busy"
touch "$T/ss-fails"; out=$(cap); rc=$?; rm "$T/ss-fails"
eq "ss fails: exit status" "$rc" 1
has "ss fails: says so" "$out" "ss failed"
touch "$T/no-pids"; out=$(cap); rc=$?; rm "$T/no-pids"
eq "ss shows no process: exit status" "$rc" 1
has "ss shows no process: says so" "$out" "no process for the connection from 127\.0\.0\.1:$port_x,"
touch "$T/journal-fails"
out=$(cap); rc=$?
eq "journalctl fails: exit status" "$rc" 1
has "journalctl fails: says so" "$out" "journalctl failed"
echo 14701 >"$T/age"
has "journalctl fails: MAX_AGE still applies" "$(cap --dry-run)" "would end: .*cap 4h05m"
rm "$T/journal-fails" "$T/age"
sed "s|^CA_FP_FILE=.*|CA_FP_FILE=$T/none|" "$T/cap.conf" >"$T/cap3.conf"
out=$(CONF=$T/cap3.conf cap); rc=$?
eq "no CA fingerprint: exit status" "$rc" 1
has "no CA fingerprint: says so" "$out" "has no CA fingerprint"
# The file of the per-login key: none, the whole line of ssh-keygen -lf, one with a comment, and a good one.
{ cat "$T/cap.conf"; echo "LOGIN_FP_FILE=$T/login.fp"; } >"$T/cap9.conf"
for f in missing whole comment; do
  [ "$f" = missing ] || ssh-keygen -lf "$T/hostkey.pub" >"$T/login.fp"
  [ "$f" != comment ] || ssh-keygen -lf "$T/hostkey.pub" | awk '{print $2 " agent key"}' >"$T/login.fp"
  out=$(CONF=$T/cap9.conf cap); rc=$?
  eq "per-login key, file $f: exit status" "$rc" 1
  has "per-login key, file $f: says so" "$out" "LOGIN_FP_FILE is set, but the first line of $T/login.fp is not one fingerprint"
done
ssh-keygen -lf "$T/hostkey.pub" | awk '{print $2}' >"$T/login.fp"
CONF=$T/cap9.conf cap >/dev/null; eq "per-login key, a good file: exit status" "$?" 0
touch "$T/no-log"
export RUNTIME_DIRECTORY=$T/run
: >"$T/ntfy.log"
has "no login line, new connection" "$(cap)" "^keep: .*not logged in yet"
echo 200 >"$T/age"
out=$(cap); rc=$?
eq "no login line: exit status" "$rc" 1
has "no login line: says so" "$out" "^keep: .*no Accepted line found"
cap >/dev/null
eq "no login line: one message for two runs" "$(grep -c 'No Accepted line' "$T/ntfy.log")" 1
rm "$T/no-log" "$T/age"
unset RUNTIME_DIRECTORY
open "nothing ended the good connection" "$pid_x"
drop "$pid_x"

if command -v systemd-socket-activate >/dev/null; then
  echo "== a real dual-stack listener"
  first=$port
  port=$((first + 1))
  sed -e '/^ListenAddress/d' -e "s/^Port .*/Port $port/" "$T/sshd_config" >"$T/sshd2_config"
  # One sshd for each connection. The sshd of Ubuntu 22.04 cannot take over the listener.
  systemd-socket-activate --accept --inetd -l "[::]:$port" "$SSHD" -i -e -f "$T/sshd2_config" 2>&1 |
    log_lines "$port" &
  sleep 1
  echo "[127.0.0.1]:$port $(cat "$T/hostkey.pub")" >>"$T/known_hosts"
  sed "s/^PORT=.*/PORT=$port/" "$T/cap.conf" >"$T/cap4.conf"
  newkey dual; cert "$T/dual" 3 reqDual
  connect z "$T/dual"
  open "the connection is there" "$pid_z"
  has "the listener is dual-stack" "$(PATH=$PATH:/usr/sbin ss -tnH state established "( sport = :$port )")" "::ffff:127\.0\.0\.1\]:$port_z"
  sleep 3
  # Each connection logs in a unit of its own. The slice alone finds the line.
  fields 0 - ssh@1-2.service system-ssh.slice
  has "ends its connections" "$(CONF=$T/cap4.conf cap)" "^ending: 127\.0\.0\.1:$port_z "
  closed "it is gone" "$pid_z"
  fields 0 sshd ssh.service system.slice
  port=$first
fi

if [ "${SLOW:-0}" = 1 ]; then
  echo "== a login held back past 120 s"
  ssh-keygen -q -t ed25519 -N pw -C '' -f "$T/slow"
  cert "$T/slow" 130 reqSlow
  printf '#!/bin/sh\nsleep 121.5\necho pw\n' >"$T/askpass"; chmod 0755 "$T/askpass"
  for i in 1 2 3 4; do
    SSH_ASKPASS=$T/askpass SSH_ASKPASS_REQUIRE=force DISPLAY=x ssh -F none -p "$port" \
      -o UserKnownHostsFile="$T/known_hosts" -o IdentityAgent=none -o IdentitiesOnly=yes -i "$T/slow" \
      "$me@127.0.0.1" 'exec sleep 300' >/dev/null 2>&1 &
  done
  sleep 125
  n=$(grep -c 'req=reqSlow' "$T/sshd.log")
  eq "the late logins are accepted" "$n" 4
  sleep 8
  eq "all of them end" "$(cap | grep -c '^ending: .*certificate window ended')" "$n"
fi
finish
