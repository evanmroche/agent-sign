#!/bin/bash
# Checks allowed_signers, the file that decides which keys may sign an update: each line has a key
# that ssh-keygen can read, and a key in the file signed a commit in the history of HEAD.
#   .github/scripts/allowed-signers.sh          the checks above, and that the updaters can read each commit
#   .github/scripts/allowed-signers.sh --tip    HEAD itself must have such a signature too, because
#                                               the updaters refuse a newest commit without one. When
#                                               HEAD is a release, its subject must have a version. And
#                                               origin/main must be on the line of first parents of HEAD
#   .github/scripts/allowed-signers.sh --land   the same as --tip, and a key that origin/main already has must
#                                               have signed HEAD. The required job "signed" uses this
#   .github/scripts/allowed-signers.sh --since-release
#                                               no checks: shows what the next release installs. Run it
#                                               before you make the release commit, and take the script from
#                                               a commit that you trust: a new commit can change it
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

# since_release: the updaters check only the newest commit. So the signature of a release stands for
# all commits since the last release, and this lists them.
since_release() {
  local marker="Agent Sign release: " base="" first="" c n=0 line
  export LC_ALL=C GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_NO_REPLACE_OBJECTS=1
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  # Other people wrote this text, and it can hold escape codes for the terminal.
  clean() { tr -c '[:print:]\n' '?'; }
  show() { git log --no-show-signature --date=short "$@" | clean; }
  # signed <commit> <allowed_signers>: the same rule as "verify" in agent-sign-update.
  signed() {
    git -c gpg.format=ssh -c "gpg.ssh.allowedSignersFile=$2" -c gpg.minTrustLevel=fully \
      -c gpg.ssh.program=/usr/bin/ssh-keygen -c gpg.program=/bin/false \
      -c gpg.openpgp.program=/bin/false -c gpg.x509.program=/bin/false verify-commit "$1" >/dev/null 2>&1
  }
  # signers <commit>: its allowed_signers. Only a plain file counts, as in agent-sign-update.
  signers() {
    local blob
    blob=$(git ls-tree "$1" -- allowed_signers | sed -n 's/^100644 blob \([0-9a-f]*\).*/\1/p')
    [ -z "$blob" ] || git cat-file blob "$blob"
  }
  # The same rule as "is_release" in agent-sign-update.
  is_release() {
    line=$(git cat-file commit "$1" | awk 'body && !n++ { print } /^$/ { body = 1 }')
    [[ "$line" == "$marker"*[![:space:]]* ]]
  }
  # Everybody can make a commit with this subject and a key of their own in it. So a release counts only
  # when a key of the release before it signed it too, and a merged branch cannot have one: --first-parent.
  git rev-list --first-parent --reverse --fixed-strings --grep="$marker" HEAD >"$tmp/list"
  while read -r c; do
    is_release "$c" || continue
    signers "$c" >"$tmp/own"
    signed "$c" "$tmp/own" || continue
    if [ -n "$base" ] && ! signed "$c" "$tmp/base"; then
      echo "WARNING: this does not count as a release, because no key of the release before it signed it:"
      show -1 --format='  %h  %an  %ad  %s' "$c"
      continue
    fi
    if [ -n "$base" ]; then first=""; else first=1; fi
    base=$c
    mv "$tmp/own" "$tmp/base"
  done <"$tmp/list"

  if [ -n "$base" ]; then
    echo "The last release:"
    show -1 --format='  %h  %an  %ad  %s' "$base"
    [ -z "$first" ] || echo "  It is the first release, so no earlier key vouches for it. Make sure that it is yours."
    # A key that was deleted since then can be a stolen one.
    signers HEAD >"$tmp/head"
    if ! signed "$base" "$tmp/head"; then
      echo "  WARNING: no key that is in allowed_signers now signed this release. If the key was stolen, a thief can have"
      echo "  made it, and this list leaves out what is below it. Compare it with \"Installed commit\" in"
      echo "  \"sudo agent-sign-update status\". When it is not the same, read: git log --stat <installed commit>..HEAD"
    fi
    echo
    echo "Commits since then with no signature by a key that is in allowed_signers then and now:"
    git rev-list --topo-order "$base..HEAD" >"$tmp/list"
    while read -r c; do
      if signed "$c" "$tmp/base" && signed "$c" "$tmp/head"; then continue; fi
      n=$((n + 1))
      show -1 --format='  %h  %an  %ad  %s' "$c"
    done <"$tmp/list"
    [ "$n" -gt 0 ] || echo "  none"
  else
    base=$(git hash-object -t tree /dev/null)
    echo "There is no earlier release. Nothing checked these commits:"
    show --topo-order --format='  %h  %an  %ad  %s' HEAD
  fi
  echo
  echo "All changes since then:"
  git diff --stat=200,150 --no-color --no-renames --no-ext-diff "$base" HEAD | clean
  if [ "$(git ls-tree "$base" -- allowed_signers)" != "$(git ls-tree HEAD -- allowed_signers)" ]; then
    echo
    echo "WARNING: allowed_signers CHANGED. After the release, these keys decide who can sign the next one:"
    git diff --text --unified=0 --no-color --no-renames --no-ext-diff --no-textconv "$base" HEAD -- allowed_signers |
      awk '/^@@/ { body = 1; next } body { print "  " $0 }' | clean
  fi
  echo
  echo "The release installs all of this, as root on each relay. Read each change that you do not know."
}
if [ "${1:-}" = --since-release ]; then
  since_release
  exit 0
fi

keys=0 n=0
while IFS= read -r line || [ -n "$line" ]; do
  n=$((n + 1))
  case "$line" in ''|\#*) continue ;; esac
  # ssh-keygen -l reads the key from "type blob". The options can hold spaces inside quotes.
  key=$(sed -nE 's/.*[[:space:]]((ssh|ecdsa|sk-ssh|sk-ecdsa)-[^[:space:]]+[[:space:]]+AAAA[^[:space:]]*).*/\1/p' <<<"$line")
  if [ -z "$key" ] || ! ssh-keygen -lf - <<<"$key"; then
    echo "allowed_signers line $n: no key that ssh-keygen can read" >&2
    exit 1
  fi
  keys=$((keys + 1))
done <allowed_signers
[ "$keys" -gt 0 ] || { echo "allowed_signers has no keys" >&2; exit 1; }

# The updaters read each commit on main. Some damaged commits stop them, so none may get there.
readable() {
  local tmp c rc bad=0
  # The updaters use no git config of the owner. One can turn off the strict checks.
  local -x GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_NO_REPLACE_OBJECTS=1
  [ "$(git rev-parse --is-shallow-repository)" = false ] ||
    { echo "this clone does not have the whole history. Run: git fetch --unshallow" >&2; return 1; }
  tmp=$(mktemp -d)
  # shellcheck disable=SC2064 # the folder of now
  trap "rm -rf '$tmp'" EXIT
  # The same strict fetch as "clone" in agent-sign-update. Git 3.0 makes new repos with SHA-256, and does not use a bare
  # repo that it finds by itself. Older versions ignore a setting that they do not know.
  bare() { git -C "$tmp/git" -c safe.bareRepository=all "$@"; }
  GIT_DEFAULT_HASH=sha1 git init -q --bare "$tmp/git"
  bare -c transfer.fsckObjects=true fetch -q --no-tags "file://$PWD" "+HEAD:refs/heads/main" ||
    { echo "git cannot copy the history of HEAD with strict checks, and a relay cannot either. The lines above say why." \
      "When they name an object, do not merge this. Make its commit again, for example with a squash" >&2; return 1; }
  bare rev-list refs/heads/main >"$tmp/commits" && [ -s "$tmp/commits" ] ||
    { echo "cannot list the commits of HEAD" >&2; return 1; }
  while read -r c; do
    rc=0
    bare -c gpg.format=ssh -c "gpg.ssh.allowedSignersFile=$PWD/allowed_signers" -c gpg.program=false \
      -c gpg.openpgp.program=false -c gpg.x509.program=false verify-commit "$c" >/dev/null 2>"$tmp/why" || rc=$?
    [ "$rc" -gt 1 ] || continue
    echo "do not merge this: git cannot check the signature of $c. Make the commit again, for example with a squash: $(LC_ALL=C tr -c '[:print:]\n' '?' <"$tmp/why" | head -n 1)" >&2
    bad=1
  done <"$tmp/commits"
  [ "$bad" = 0 ]
}
readable || exit 1

log() { git -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$PWD/allowed_signers" log --format='%G? %h %s' "$@"; }
good=$(log HEAD | sed -n 's/^G //p')
[ -n "$good" ] || { echo "no commit in the history has a signature by a key in allowed_signers" >&2; exit 1; }
echo "newest commit signed by a key in allowed_signers: ${good%%$'\n'*}"
if [ "${1:-}" = --tip ] || [ "${1:-}" = --land ]; then
  # The updaters see no keys in a link or in a file with another mode.
  [[ "$(git ls-tree HEAD -- allowed_signers)" == "100644 blob "* ]] ||
    { echo "allowed_signers must be a plain file with the mode 100644. Run: chmod 644 allowed_signers" >&2; exit 1; }
  # release-verify.sh and --since-release look for earlier releases only on the line of first parents. When
  # main moves to a branch that merged main, its releases leave that line. A commit that main has is fine.
  main=$(git rev-parse --verify -q refs/remotes/origin/main || true)
  line=$(git rev-list --first-parent HEAD)
  if [ -n "$main" ] && ! grep -qxF "$main" <<<"$line" && ! git merge-base --is-ancestor HEAD "$main"; then
    branch=$(git symbolic-ref -q --short HEAD || true)
    case "$branch" in ''|main) branch=$(git rev-parse HEAD) ;; esac
    echo "origin/main is not on the line of first parents of HEAD, so the release checks would miss earlier releases." >&2
    echo "Merge your work into main, not main into your work:" >&2
    echo "  git switch --detach origin/main && git merge --no-ff -S $branch" >&2
    echo "Then wait for the CI of that merge on its release branch, and push it with: git push origin HEAD:main" >&2
    echo "When HEAD is a release commit, leave it out, and make it again on top of that merge." >&2
    exit 1
  fi
  tip=$(log -1 HEAD)
  [ "${tip%% *}" = G ] || { echo "the newest commit has no signature by a key in allowed_signers: ${tip#* }" >&2; exit 1; }
  # HEAD can add a key to allowed_signers and sign itself with it. A new key counts only after another key brought it in.
  if [ "$1" = --land ]; then
    [ -n "$main" ] || { echo "there is no origin/main here" >&2; exit 1; }
    old=$(mktemp)
    git cat-file blob "$main:allowed_signers" >"$old" || { rm -f "$old"; echo "origin/main has no allowed_signers" >&2; exit 1; }
    by=$(git -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$old" log -1 --format='%G?' HEAD)
    rm -f "$old"
    [ "$by" = G ] || { echo "no key in the allowed_signers of origin/main signed the newest commit: ${tip#* }" >&2; exit 1; }
  fi
  # Without a version, every part reports "dev", and app/build.sh archive stops.
  subject=${tip#* }; subject=${subject#* }
  if [[ "$subject" == "Agent Sign release: "* ]] && ! grep -Eqx '[0-9]+(\.[0-9]+){0,2}' <<<"$(awk '{ print $4 }' <<<"$subject")"; then
    echo "the release has no version. Write the subject like this: Agent Sign release: 1.4.0" >&2
    exit 1
  fi
fi
