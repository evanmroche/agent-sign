#!/bin/sh
# Tests agent-sign-git-setup with a real git and a real ssh-agent in the place of the relay.
# Everything is in a temporary HOME. SH names the shell that runs the script (default sh).
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
for t in git ssh-agent ssh-add ssh-keygen; do
  command -v "$t" >/dev/null 2>&1 || { echo "SKIP: no $t here"; exit 0; }
done
T=$(mktemp -d /tmp/agent-sign.XXXXXX)   # a short path: a socket path has a limit
trap 'kill "${SSH_AGENT_PID:-}" 2>/dev/null; rm -rf "$T"' EXIT
export HOME="$T/home" GIT_CONFIG_NOSYSTEM=1
unset GIT_CONFIG_GLOBAL XDG_CONFIG_HOME SSH_AUTH_SOCK SSH_AGENT_PID GIT_CONFIG_COUNT
mkdir -p "$HOME"
printf '#!/bin/sh\nexit 0\n' >"$T/agent-sign-git"; chmod 0755 "$T/agent-sign-git"
eval "$(ssh-agent -a "$T/agent.sock")" >/dev/null
unset SSH_AUTH_SOCK
export AGENT_SIGN_SOCK="$T/agent.sock" AGENT_SIGN_GIT="$T/agent-sign-git"
ssh-keygen -q -t ecdsa -N '' -C iphone-agent-sign-git -f "$T/git"
ssh-keygen -q -t ecdsa -N '' -C yubikey-yk-git -f "$T/yk"
ssh-keygen -q -t ecdsa -N '' -C mac-se-mac-git -f "$T/mac"
agent() { SSH_AUTH_SOCK=$AGENT_SIGN_SOCK ssh-add -q "$@" 2>/dev/null; }

fails=0
eq() { if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1"; printf 'got:\n%s\nwant:\n%s\n' "$2" "$3" | sed 's/^/    /'; fails=$((fails + 1)); fi; }
has() { case "$2" in *"$3"*) echo "ok: $1" ;; *) echo "FAIL: $1"; printf '%s\n' "$2" | sed 's/^/    /'; fails=$((fails + 1)) ;; esac; }
hasnt() { case "$2" in *"$3"*) echo "FAIL: $1"; printf '%s\n' "$2" | sed 's/^/    /'; fails=$((fails + 1)) ;; *) echo "ok: $1" ;; esac; }
setup() { "${SH:-sh}" "$here/agent-sign-git-setup" "$@" 2>&1; }
config() { [ ! -e "$HOME/.gitconfig" ] || git config --global --list | LC_ALL=C sort; }
fresh() { rm -rf "$HOME"; mkdir -p "$HOME"; }
gpg_user() {
  git config --global gpg.format openpgp
  git config --global user.signingkey 0xDEADBEEF
  git config --global gpg.ssh.program '/opt/op ssh/sign'
}

echo "== arguments"
gpg_user; before=$(config)
for a in --help -h; do has "$a prints the usage" "$(setup $a)" "agent-sign-git-setup --undo"; done
for a in --udno env ""; do setup "$a" >/dev/null; eq "'$a': exit status" "$?" 2; done
setup --undo --env >/dev/null; eq "two arguments: exit status" "$?" 2
eq "none of them changes the config" "$(config)" "$before"

echo "== clear errors"
out=$(setup); eq "no key: exit status" "$?" 1
has "no key" "$out" "Pair a device"
out=$(AGENT_SIGN_SOCK=$T/none setup)
has "no socket" "$out" "No relay socket"
if [ "$(id -u)" != 0 ]; then
  chmod 0 "$T/agent.sock"; out=$(setup); chmod 0600 "$T/agent.sock"
  has "no access to the socket" "$out" "No access"
  mkdir "$T/closed"; chmod 0 "$T/closed"; out=$(AGENT_SIGN_SOCK=$T/closed/agent.sock setup); chmod 0700 "$T/closed"
  has "no access to its folder" "$out" "No access"
fi
eq "the config is as before" "$(config)" "$before"

echo "== setup and undo"
agent "$T/git"
setup --undo >/dev/null; eq "undo with no setup changes nothing" "$(config)" "$before"
setup >/dev/null; eq "setup: exit status" "$?" 0
eq "the program" "$(git config --global gpg.ssh.program)" "$T/agent-sign-git"
agent "$T/yk"
setup >/dev/null
eq "a second setup" "$(git config --global agent-sign.prefer)" yk-git,git
eq "undo" "$(setup --undo)" removed
eq "the old settings are back" "$(config)" "$before"
fresh
setup >/dev/null; setup --undo >/dev/null
eq "no settings before, none after" "$(config)" ""

echo "== git signs with the key of the agent"
printf '#!/bin/sh\nexec ssh-keygen "$@"\n' >"$T/sign"; chmod 0755 "$T/sign"
# signed NAME: a commit with the settings of now has a signature of the key.
signed() {
  rm -rf "$T/repo"; git init -q "$T/repo"
  out=$(cd "$T/repo" && git -c user.name=t -c user.email=t@example.com commit -q --allow-empty -S -m x 2>&1)
  eq "$1: exit status" "$? $out" "0 "
  echo "t $(cat "$T/git.pub")" >"$T/signers"
  has "$1: the signature" "$(git -C "$T/repo" -c gpg.ssh.program=ssh-keygen -c gpg.ssh.allowedSignersFile="$T/signers" verify-commit HEAD 2>&1)" 'Good "git" signature for t'
}
# The subshell counts its own failures.
# shellcheck disable=SC2030,SC2031
(
  fails=0; AGENT_SIGN_GIT=$T/sign; export AGENT_SIGN_GIT
  setup >/dev/null; export SSH_AUTH_SOCK="$AGENT_SIGN_SOCK"
  signed "$(git --version)"
  # As an older version left it. The second run repairs it, and the undo leaves nothing.
  git config --global user.signingkey "key::$(cat "$T/git.pub")"
  setup >/dev/null; signed "a second run over an older setup"
  setup --undo >/dev/null; eq "undo" "$(config)" ""
  setup --env >"$T/env"
  # shellcheck disable=SC1091
  . "$T/env"
  signed "--env"
  [ "$fails" = 0 ]
) || fails=$((fails + 1))
fresh

echo "== each set of paired devices"
state=$HOME/.local/state/agent-sign
only() { SSH_AUTH_SOCK=$AGENT_SIGN_SOCK ssh-add -q -D 2>/dev/null; for k; do agent "$T/$k"; done; }
# devices NAME KEY PREFER [KEY...]: what the setup and --env take when the relay lists these keys.
devices() {
  name=$1 want=$2 prefer=$3; shift 3
  fresh; gpg_user; before=$(config); only "$@"
  setup >/dev/null; eq "$name: exit status" "$?" 0
  eq "$name: the key" "$(cat "$(git config --global user.signingkey)")" "$(cat "$T/$want.pub")"
  eq "$name: the list" "$(git config --global agent-sign.prefer)" "$prefer"
  # shellcheck disable=SC2016  # the inner shell expands it
  eq "$name: --env" "$(setup --env >"$T/env"; HOME=$T sh -c '. "$1"; cat "$(git config user.signingkey)"; git config agent-sign.prefer' sh "$T/env")" "$(cat "$T/$want.pub")${prefer:+
$prefer}"
  # The list is ours in a second run, also after a change of the program.
  git config --global gpg.ssh.program /opt/new; setup >/dev/null; setup >/dev/null
  setup --undo >/dev/null; git config --global gpg.ssh.program '/opt/op ssh/sign'
  eq "$name: undo" "$(config)" "$before"
}
devices "only the phone" git "" git
devices "only the Mac" mac "" mac
devices "only the YubiKey" yk "" yk
devices "the Mac and its YubiKey" mac yk-git,mac-git yk mac
devices "the phone and the Mac" git mac-git,git git mac
devices "the phone and the YubiKey" git yk-git,git git yk
devices "all three" git yk-git,mac-git,git git yk mac
fresh; only; out=$(setup); eq "none: exit status" "$?" 1
has "none: the reason" "$out" "lists no git key"
eq "none: no change" "$(config)$(ls "$state" 2>/dev/null)" ""
# The phone goes, and the Mac stays: the second run takes the key of the Mac.
only git mac; setup >/dev/null; only mac; setup >/dev/null
eq "the phone is gone: the key" "$(cat "$(git config --global user.signingkey)")" "$(cat "$T/mac.pub")"
eq "the phone is gone: no list" "$(git config --global agent-sign.prefer)" ""
only git yk; fresh

echo "== undo after a change by hand"
gpg_user; setup >/dev/null
git config --global user.signingkey 0xNEW; git config --global gpg.format openpgp
setup --undo >/dev/null
eq "the new key stays" "$(git config --global user.signingkey)" 0xNEW
eq "the new format stays" "$(git config --global gpg.format)" openpgp
eq "the old program is back" "$(git config --global gpg.ssh.program)" '/opt/op ssh/sign'

echo "== a change by hand, a second setup, and undo"
changed() {   # changed NAME KEY VALUE: only KEY differs from the old settings after the undo
  fresh; gpg_user; git config --global agent-sign.prefer mine
  setup >/dev/null; git config --global "$2" "$3"; setup >/dev/null; setup >/dev/null
  setup --undo >/dev/null; got=$(config)
  fresh; gpg_user; git config --global agent-sign.prefer mine; git config --global "$2" "$3"
  eq "$1" "$got" "$(config)"
}
changed "a new key" user.signingkey 0xB
changed "a new format" gpg.format x509
changed "a new program" gpg.ssh.program /opt/new
fresh; gpg_user
setup >/dev/null; rm "$HOME/.local/state/agent-sign/git-setup.saved"
git config --global user.signingkey 0xB; setup >/dev/null; setup --undo >/dev/null
eq "an older version's setup: our program is not put back" "$(git config --global gpg.ssh.program)" ""
eq "an older version's setup: the new key stays" "$(git config --global user.signingkey)" 0xB

echo "== undo of a setup by an older version, which saved nothing"
fresh
git config --global user.name me
setup >/dev/null; rm -f "$HOME/.local/state/agent-sign/git-setup.saved"
setup >/dev/null; setup --undo >/dev/null
eq "only the Agent Sign settings go" "$(config)" "user.name=me"

echo "== undo with only agent-sign-mac on"
mkdir -p "$HOME/.local/state/agent-sign"; : >"$HOME/.local/state/agent-sign/route.on"
git config --global gpg.ssh.program "$T/agent-sign-git"
setup --undo >/dev/null
eq "the route keeps its program" "$(git config --global gpg.ssh.program)" "$T/agent-sign-git"

echo "== a failure is reported"
fresh
setup >/dev/null
git config --global --add user.signingkey "$(git config --global user.signingkey)"
out=$(setup --undo); eq "exit status" "$?" 1
has "names the setting" "$out" "could not put back user.signingkey"

# refused KEY VALUE: git refuses to set a KEY with two values. The setup changes nothing, so the signing of before still works.
refused() {
  fresh; gpg_user; git config --global agent-sign.prefer mine; git config --global --add "$1" "$2"
  before=$(git config --global --list)
  out=$(setup 2>&1); eq "two values of $1: the setup fails" "$?" 1
  has "two values of $1: names it" "$out" "$1 has more than one value"
  eq "two values of $1: nothing changed" "$(git config --global --list)" "$before"
  eq "two values of $1: the format stays" "$(git config --global gpg.format)" openpgp
  setup --undo >/dev/null 2>&1
  eq "two values of $1: the format after the undo" "$(git config --global gpg.format)" openpgp
  eq "two values of $1: both stay" "$(git config --global --get-all "$1")" "$(printf '%s\n' "$before" | sed -n "s/^$1=//p")"
}
only git yk
refused gpg.format openpgp
refused gpg.ssh.program second
refused agent-sign.prefer second
refused user.signingkey second
only git; fresh

echo "== an included file that wins"
only git yk
# overridden KEY VALUE: the setup names KEY and the file that sets it. The undo works after that.
overridden() {
  fresh; gpg_user; git config --global agent-sign.prefer mine; git config --global include.path "$HOME/git work"
  before=$(config); git config --file "$HOME/git work" "$1" "$2"
  out=$(setup); eq "$1: exit status" "$?" 1
  has "$1: names it and the file" "$out" "$1 has another value in $HOME/git work"
  hasnt "$1: does not report success" "$out" "git signs"
  eq "$1: names only that one" "$(printf '%s\n' "$out" | grep -c "another value")" 1
  setup --env >/dev/null; eq "$1: --env works" "$?" 0
  eq "$1: undo" "$(setup --undo)" removed
  eq "$1: the old settings are back" "$(config)" "$before"
  setup >/dev/null; git config --file "$HOME/git work" --unset "$1"
  setup >/dev/null; eq "$1: a second setup without it" "$?" 0
  setup --undo >/dev/null; eq "$1: undo after that" "$(config)" "$before"
}
overridden user.signingkey 0xWORK
overridden gpg.format openpgp
overridden gpg.ssh.program /opt/work
overridden agent-sign.prefer git
fresh; gpg_user; git config --file "$HOME/git work" user.name me
git config --global include.path "$HOME/git work"
setup >/dev/null; eq "an included file with other settings" "$?" 0
fresh; git config --file "$HOME/git work" user.signingkey 0xWORK
git config --global include.path "$HOME/git work"
setup >/dev/null; eq "an included file before our settings" "$?" 0

echo "== --env"
fresh
# shellcheck disable=SC2016  # the inner shell expands it
eq "sets the relay for one process tree" "$(setup --env >"$T/env"; sh -c '. "$1"; echo "$SSH_AUTH_SOCK $(git config gpg.ssh.program)"' sh "$T/env")" "$T/agent.sock $T/agent-sign-git"
eq "leaves the global config alone" "$(config)" ""

echo "== --env with an apostrophe in each path"
odd="$T/o'bri'en \$HOME"; mkdir -p "$odd/home"
cp "$T/agent-sign-git" "$odd/agent-sign-git"; ln -s "$T/agent.sock" "$odd/agent.sock"
HOME=$odd/home AGENT_SIGN_SOCK=$odd/agent.sock AGENT_SIGN_GIT=$odd/agent-sign-git setup --env >"$T/env"
# shellcheck disable=SC2016  # the inner shell expands it
eq "the shell reads the same paths" "$(sh -c '. "$1"; echo "$SSH_AUTH_SOCK"; git config gpg.ssh.program; git config user.signingkey' sh "$T/env" 2>&1)" "$odd/agent.sock
$odd/agent-sign-git
$odd/home/.local/state/agent-sign/git-env.pub"

echo "== a key comment with shell code"
SSH_AUTH_SOCK=$AGENT_SIGN_SOCK ssh-add -q -D 2>/dev/null
ssh-keygen -q -t ecdsa -N '' -C "x'; touch $T/PWNED; : ' iphone-agent-sign-git" -f "$T/evil"
agent "$T/evil"
out=$(setup --env); eq "only that key: exit status" "$?" 1
has "only that key: the reason" "$out" "Pair a device"
agent "$T/git"
setup --env >"$T/env"
sh -c '. "$1"' sh "$T/env"
eq "nothing in the comment runs" "$([ ! -e "$T/PWNED" ] || echo ran)" ""
eq "the good key is still found" "$(cat "$HOME/.local/state/agent-sign/git-env.pub")" "$(cat "$T/git.pub")"

[ "$fails" = 0 ] || { echo "$fails check(s) failed"; exit 1; }
echo PASS
