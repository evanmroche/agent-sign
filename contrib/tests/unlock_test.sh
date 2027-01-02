#!/bin/bash
# Tests agent-sign-unlock, agent-sign-lock, and the host stanza against a real sshd, with the server's
# cap beside them. A stand-in for `agent-sign cert` plays the phone.
# shellcheck disable=SC1091,SC2154  # lib.sh, and the names that it sets
. "$(dirname "$0")/lib.sh"

copy "$contrib/vm/agent-sign-unlock"
copy "$contrib/vm/agent-sign-lock"
sed -i "s|^AGENT_SIGN=.*|AGENT_SIGN=$T/stub/agent-sign|" "$T/bin/agent-sign-unlock"
# No user timer of this machine may start.
stub systemd-run <<J
#!/bin/sh
echo "\$*" >>"$T/timers"
J
printf '#!/bin/sh\nexit 0\n' | stub systemctl
# The phone. DUR is the picked time, WAIT the delay, AFTER text at the end of the key ID.
stub agent-sign <<J
#!/bin/bash
echo asked >>"$T/asked"
while [ \$# -gt 0 ]; do case "\$1" in -key) echo "\$2" >"$T/key" ;; -in) in=\$2 ;; -out) out=\$2 ;; esac; shift; done
sleep "\${WAIT:-0}"
[ -z "\${DENY:-}" ] || { echo "agent-sign: certificate refused or timed out" >&2; exit 1; }
until=\$((\$(date +%s) + \${DUR:-900}))
ssh-keygen -q -s "$T/ca" -I "agent-sign build-vm req=r\$\$ until=\$until\${AFTER:-}" -n agent-sign-build-vm \
  -V "-60s:+\${DUR:-900}s" -O clear -O permit-pty "\$in"
[ "\$out" = "\${in%.pub}-cert.pub" ]
J

start_sshd
sed -e 's/HostName .*/HostName 127.0.0.1/' -e "s/  User .*/  User $me/" -e "s/  Port .*/  Port $port/" \
  -e "s|/run/user/|$T/run/|" -e "s|GlobalKnownHostsFile .*|GlobalKnownHostsFile $T/known_hosts|" \
  "$contrib/vm/50-agent-sign.conf" >"$T/ssh_config"
# The socket only has to exist: the stand-in does not use it.
ssh-agent -a "$T/agent.sock" >"$T/agent.env"
trap 'SSH_AGENT_PID=$(sed -n "s/^SSH_AGENT_PID=\([0-9]*\).*/\1/p" "$T/agent.env") ssh-agent -k >/dev/null 2>&1; cleanup' EXIT
export AGENT_SIGN_SSH_CONFIG=$T/ssh_config AGENT_SIGN_SOCK=$T/agent.sock AGENT_SIGN_UNLOCK_CONF=$T/none
# The unlock makes its key in here, not in the shared /tmp, so that more than one copy of this test can run at a time.
export XDG_RUNTIME_DIR=$T/keys
mkdir -m 0700 "$XDG_RUNTIME_DIR"
keys() { find "$XDG_RUNTIME_DIR" -mindepth 1 | wc -l; }
uid=$(id -u)
unlock() { "$T/bin/agent-sign-unlock" 2>&1; }
lock() { "$T/bin/agent-sign-lock" 2>&1; }
asked() { [ ! -e "$T/asked" ] || grep -c asked "$T/asked"; rm -f "$T/asked"; }
masters() { pgrep -f "ssh.*$T/ssh_config|ssh: $T/run" | wc -l; }
# log_lines writes a line a moment after the login.
logins() { sleep 1; grep -c ': Accepted ' "$T/sshd.log"; }
on_server() { ssh -F "$T/ssh_config" server "$@" 2>&1 </dev/null; }

echo "== the host stanza"
opts=$(ssh -F "$T/ssh_config" -T -G server)
eq "no default key files" "$(grep '^identityfile ' <<<"$opts")" "identityfile none"
has "no prompt" "$opts" "^batchmode yes"
has "no password login" "$opts" "^passwordauthentication no"
has "no keyboard login" "$opts" "^kbdinteractiveauthentication no"

echo "== no folder for the control socket"
out=$(unlock); rc=$?
eq "exit status" "$rc" 1
has "names the fix" "$out" "loginctl enable-linger $me"
eq "the phone was not asked" "$(asked)" ""
mkdir -m 0700 "$T/run/$uid"

echo "== a denial"
out=$(DENY=1 unlock); rc=$?
eq "exit status" "$rc" 1
eq "no connection" "$(logins)" 0
has "with no master, ssh fails without a prompt" "$(on_server true)" "Permission denied"
asked >/dev/null

echo "== the CA key that it asks for"
for k in iphone-agent-sign-ca yubikey-yk-ca; do ssh-keygen -q -t ecdsa -N '' -C "$k" -f "$T/$k"; done
# asks_for NAME KEY WANT: WANT is the key that it asks for when the relay lists the keys KEY.
asks_for() {
  local name=$1 want=$2 k; shift 2
  SSH_AUTH_SOCK=$T/agent.sock ssh-add -q -D 2>/dev/null
  for k; do SSH_AUTH_SOCK=$T/agent.sock ssh-add -q "$T/$k" 2>/dev/null; done
  out=$(DENY=1 unlock); eq "$name" "$(cat "$T/key")" "$want"
}
asks_for "only the phone" ssh-ca iphone-agent-sign-ca
asks_for "only the YubiKey" yk-ca yubikey-yk-ca
asks_for "both: the phone, as before" ssh-ca iphone-agent-sign-ca yubikey-yk-ca
hasnt "both: no note" "$out" "Note: the relay lists"
AGENT_SIGN_CA_KEY=yk-ca,ssh-ca asks_for "a list of the owner" yk-ca,ssh-ca iphone-agent-sign-ca
asks_for "none" ssh-ca
has "none: says so" "$out" "lists no SSH access key"
AGENT_SIGN_UNLOCK_CONF=$contrib/vm/unlock.conf.example asks_for "the example config" yk-ca yubikey-yk-ca
asked >/dev/null

echo "== a key ID with more text after the end time"
out=$(AFTER=" more" unlock); rc=$?
eq "exit status" "$rc" 1
has "says why" "$out" "the certificate has no usable end time"
eq "no connection" "$(logins)" 0
eq "no master" "$(masters)" 0
eq "the key is gone" "$(keys)" 0
asked >/dev/null

echo "== the terminal closes during the approval"
# The hangup goes to each process of the terminal.
WAIT=30 setsid "$T/bin/agent-sign-unlock" >/dev/null 2>&1 & a=$!
for _ in {1..50}; do [ -e "$T/asked" ] && break; sleep 0.1; done
eq "the key is there" "$(find "$XDG_RUNTIME_DIR" -name key | wc -l)" 1
kill -HUP -- "-$(pgrep -f "$T/bin/agent-sign-unlock" | head -n 1)"
wait $a
eq "the key is gone" "$(keys)" 0
eq "no connection" "$(logins)" 0
asked >/dev/null

echo "== two unlocks at once"
DUR=28800 WAIT=2 unlock >"$T/one" & a=$!
sleep 0.5
DUR=900 unlock >"$T/two" & b=$!
wait $a; rc1=$?; wait $b; rc2=$?
eq "both succeed" "$rc1 $rc2" "0 0"
has "the first opens the window" "$(cat "$T/one")" "^Unlocked until"
has "the second says so" "$(cat "$T/two")" "^Already unlocked"
eq "the phone was asked once" "$(asked)" 1
eq "one connection" "$(logins)" 1
if flock -n "$T/run/$uid"/*.lock true; then ok "the master does not hold the lock"; else bad "the lock is still held"; fi
eq "the key is gone" "$(keys)" 0
eq "ssh server works" "$(on_server echo hi)" hi
out=$(lock); rc=$?
eq "lock: exit status" "$rc" 0
has "lock closes the connection, and names the host" "$out" "^Closed the shared connection to server\\."
has "lock says that the certificate stays valid" "$out" "The certificate stays valid until its end time"
sleep 0.5
eq "no ssh is left" "$(masters)" 0
out=$(lock); rc=$?
eq "a second lock: exit status" "$rc" 0
has "a second lock says that nothing is open, and names the host" "$out" "^No shared connection to server is open\\."

echo "== what the lock does not do"
# Whoever asked for the certificate with a key of its own still has both after the lock.
ssh-keygen -q -t ed25519 -N '' -C '' -f "$T/kept"; cert "$T/kept" 900 reqKept
ssh -F "$T/ssh_config" -o ControlMaster=yes -o ControlPersist=60 -i "$T/kept" -fN server 2>/dev/null
lock >/dev/null
sleep 0.5
has "the usual way is closed" "$(on_server true)" "Permission denied"
eq "a kept certificate still logs in, as the lock says" \
  "$(ssh -F "$T/ssh_config" -S none -i "$T/kept" server echo in 2>/dev/null </dev/null)" in

echo "== a lock that cannot close the connection"
ctl=$(ssh -F "$T/ssh_config" -G server | sed -n 's/^controlpath //p')
printf 'ProxyCommand none\nNoSuchOption yes\n' | cat "$T/ssh_config" - >"$T/bad_config"
# fails_to_lock NAME: the lock must fail, name the host, and say why. It keeps the timer, which tries again.
fails_to_lock() {
  rm -f "$T/stopped"
  out=$(lock); rc=$?
  eq "$1: exit status" "$rc" 1
  has "$1: names the host" "$out" "^agent-sign-lock: could not close the shared connection to server"
  hasnt "$1: does not say that nothing is open" "$out" "^(Closed|No shared)"
  if [ -e "$T/stopped" ]; then bad "$1: the timer is gone"; else ok "$1: the timer stays"; fi
}
printf '#!/bin/sh\necho "$*" >>"%s"\n' "$T/stopped" | stub systemctl
AGENT_SIGN_SSH_CONFIG=$T/bad_config fails_to_lock "a broken ssh config"
AGENT_SIGN_SSH_CONFIG=$T/no-such-config fails_to_lock "no ssh config"
grep -v ControlPath "$T/ssh_config" >"$T/no_path"
AGENT_SIGN_SSH_CONFIG=$T/no_path fails_to_lock "no ControlPath"
if [ "$(id -u)" != 0 ]; then
  chmod 0000 "$T/run/$uid"
  fails_to_lock "no right to the folder of the socket"
  chmod 0700 "$T/run/$uid"
fi
# Other lines of ssh, or a config that wants none, change nothing when nothing is open.
{ printf 'LogLevel QUIET\n'; cat "$T/ssh_config"; } >"$T/quiet"
{ printf 'GSSAPIAuthentication yes\nRSAAuthentication yes\n'; cat "$T/ssh_config"; } >"$T/warns"
for f in quiet warns; do
  out=$(AGENT_SIGN_SSH_CONFIG=$T/$f lock); rc=$?
  eq "nothing open, config $f: exit status" "$rc" 0
  has "nothing open, config $f" "$out" "^No shared connection to server is open"
done
# ssh leaves its socket behind after a kill. Nothing listens there, so nothing is open.
perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Local => $ARGV[0], Listen => 1) or die' "$ctl"
out=$(lock); rc=$?
eq "a socket that is left over: exit status" "$rc" 0
has "a socket that is left over: nothing is open" "$out" "^No shared connection to server is open"
has "it stops the timer" "$(cat "$T/stopped")" "stop agent-sign-autolock-server.timer"
rm -f "$ctl"
printf '#!/bin/sh\nexit 0\n' | stub systemctl

echo "== the socket of a master that was killed"
socket() { find "$T/run/$uid" -type s | wc -l; }
kill_master() { unlock >/dev/null; pkill -KILL -f "ssh.*$T/ssh_config|ssh: $T/run"; sleep 0.5; asked >/dev/null; eq "unlock: the old socket is there" "$(masters) $(socket)" "0 1"; }
kill_master; before=$(logins)
out=$(unlock); rc=$?
eq "unlock: exit status" "$rc" 0
has "unlock: opens a window" "$out" "^Unlocked until"
eq "unlock: the phone was asked once" "$(asked)" 1
eq "unlock: one connection" "$(($(logins) - before))" 1
eq "unlock: ssh server works" "$(on_server echo hi)" hi
has "unlock: lock closes it" "$(lock)" "^Closed"
sleep 0.5
eq "unlock: no ssh and no socket is left" "$(masters) $(socket)" "0 0"

echo "== a live master keeps its socket"
unlock >/dev/null; asked >/dev/null
has "a second unlock" "$(unlock)" "^Already unlocked"
eq "the socket is there" "$(socket)" 1
# A master that does not answer in time. ssh -O check fails then, but not because nobody listens.
printf '#!/bin/bash\n[[ " $* " != *" -O "* ]] || { echo "mux_client_hello_exchange: read timed out" >&2; echo "ssh: connect to host server port 22: Connection refused" >&2; exit 255; }\nexec /usr/bin/ssh "$@"\n' | stub ssh
out=$(unlock); rc=$?
eq "no answer: exit status" "$rc" 1
has "no answer: says so" "$out" "does not answer: .*timed out|Connection refused"
lock >/dev/null
eq "no answer: the socket is there" "$(socket)" 1
eq "the phone was not asked" "$(asked)" ""
rm "$T/stub/ssh"
eq "ssh server still works" "$(on_server echo hi)" hi
lock >/dev/null

echo "== something else opens a master during the approval"
before=$(logins)
rm -f "$T/timers"
ssh-keygen -q -t ed25519 -N '' -C '' -f "$T/other"; cert "$T/other" 60 reqOther
WAIT=3 unlock >"$T/one" & a=$!
for _ in {1..50}; do [ -e "$T/asked" ] && break; sleep 0.1; done
ssh -F "$T/ssh_config" -o ControlMaster=yes -o ControlPersist=60 -i "$T/other" -fN server 2>/dev/null
wait $a; rc=$?
eq "exit status" "$rc" 0
has "says so" "$(cat "$T/one")" "^Something else opened a connection"
eq "the phone was asked" "$(asked)" 1
eq "no second login" "$(($(logins) - before))" 1
if [ -e "$T/timers" ]; then bad "a lock timer started for the other window"; else ok "no lock timer"; fi
has "lock closes the master" "$(lock)" "^Closed"

echo "== one master, many sessions, and the server's cap"
copy "$contrib/host/agent-sign-session-cap"
printf '#!/bin/sh\ncat "%s"\n' "$T/sshd.log" | stub journalctl
echo "$CA_FP" >"$T/ca.fp"
printf '%s\n' SRC=127.0.0.1 RELAY_NAME=build-vm "CA_FP_FILE=$T/ca.fp" "USER=$me" "PORT=$port" >"$T/cap.conf"
before=$(logins)
rm -f "$T/timers"
out=$(DUR=900 unlock); rc=$?
eq "exit status" "$rc" 0
has "says how long" "$out" "^Unlocked until"
has "the timer ends with the certificate" "$(cat "$T/timers")" "--on-active=(900|89[0-9])s"
for i in 1 2 3; do eq "session $i" "$(on_server echo "s$i")" "s$i"; done
(on_server 'sleep 2; echo long' >"$T/long") & c=$!
eq "a session beside another" "$(on_server echo beside)" beside
capout=$("$T/bin/agent-sign-session-cap" -c "$T/cap.conf" 2>&1)
has "the cap keeps the connection" "$capout" "^keep: .* until "
hasnt "the cap ends nothing" "$capout" "^ending"
wait $c
eq "the long session finished" "$(cat "$T/long")" long
eq "all over one connection" "$(($(logins) - before))" 1
lock >/dev/null
finish
