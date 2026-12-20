#!/bin/sh
# Pushes the commits the scheduled Cowork runs make on main (Tube Brief daily, Journal sync weekly).
#
# Runs on the Mac via launchd (scripts/io.shlok.tube-brief-push.plist) so it uses your own
# GitHub credentials. Safe to run as often as you like, by hand or on a schedule:
#
#   sh scripts/tube-brief-push.sh            # run once, then: tail ~/Library/Logs/tube-brief-push.log
#
# What it does, in order:
#   1. Clears the debris the sandboxed runs leave in .git. The sandbox can write files but
#      cannot delete them, so every commit it makes strands HEAD.lock, index.lock,
#      objects/maintenance.lock and objects/*/tmp_obj_* files, plus the stale-* copies earlier
#      runs moved aside. Any of those makes later git commands fail with "File exists".
#   2. Commits data a sandboxed run wrote but could not commit (only the data folders, and only
#      once they have been untouched for 10 minutes, so a half-written run is never committed).
#   3. Fetches, fast-forwards or rebases onto origin/main, and pushes, with retries.
#   4. If the push fails it says why in the log AND raises a macOS notification, so a broken
#      credential cannot go unnoticed for weeks again.
#
# Nothing here ever force-pushes, rewrites history, or touches a branch other than main.

set -u

# launchd starts with an almost empty environment: no Homebrew on PATH, so `gh` and the
# git credential helpers it installs are invisible. Fix that first.
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export HOME="${HOME:-$(cd ~ && pwd)}"
# Never sit waiting for a password on a TTY that does not exist. Fail, log, notify.
export GIT_TERMINAL_PROMPT=0

REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO" || exit 1

LOG="$HOME/Library/Logs/tube-brief-push.log"
mkdir -p "$(dirname "$LOG")"
exec >>"$LOG" 2>&1
echo "--- $(date '+%Y-%m-%d %H:%M:%S') start ($REPO)"

notify() {
  # $1 title, $2 body. Best effort: osascript is only there on macOS.
  command -v osascript >/dev/null 2>&1 || return 0
  osascript -e "display notification \"$2\" with title \"$1\"" >/dev/null 2>&1 || true
}

fail() {
  echo "FAILED: $1"
  notify "Tube Brief push failed" "$1 (see ~/Library/Logs/tube-brief-push.log)"
  exit 1
}

# ---------------------------------------------------------------------------
# 1. Clean up after the sandbox.
# ---------------------------------------------------------------------------
# A lock that is only seconds old may belong to a live git operation (your editor, a
# terminal, a sandboxed run mid-commit). Leave those alone and try again next time.
# Anything older than 2 minutes is stranded: real git operations here take well under that.
fresh=$(find .git -maxdepth 4 -type f -name '*.lock' -mmin -2 2>/dev/null)
if [ -n "$fresh" ]; then
  echo "skip: a git operation looks to be in progress ($(printf '%s' "$fresh" | tr '\n' ' ')); will try again next time"
  exit 0
fi

cleaned=0
count() { cleaned=$((cleaned + $(printf '%s\n' "$@" | grep -c .))); }

# Stranded lock files anywhere git puts them (HEAD.lock, index.lock, config.lock,
# packed-refs.lock, refs/heads/main.lock, objects/maintenance.lock, ...).
locks=$(find .git -maxdepth 4 -type f -name '*.lock' -mmin +2 2>/dev/null)
[ -n "$locks" ] && { count $locks; printf '%s\n' $locks | xargs rm -f; }

# Temporary loose objects left behind when the object already existed.
tmps=$(find .git/objects -type f -name 'tmp_obj_*' 2>/dev/null)
[ -n "$tmps" ] && { count $tmps; printf '%s\n' $tmps | xargs rm -f; }

# Copies earlier runs moved aside because they could not delete them
# (.git/stale-*, .git/*.lock.stale*, .git/objects/*.stale*).
stale=$(find .git -maxdepth 1 \( -name 'stale-*' -o -name '*.lock.stale*' \) 2>/dev/null)
[ -n "$stale" ] && { count $stale; printf '%s\n' $stale | xargs rm -rf; }
ostale=$(find .git/objects -maxdepth 1 -name '*.stale*' 2>/dev/null)
[ -n "$ostale" ] && { count $ostale; printf '%s\n' $ostale | xargs rm -rf; }

[ "$cleaned" -gt 0 ] && echo "cleaned $cleaned stranded lock/temp files from .git"

# Background maintenance is what creates objects/maintenance.lock on every sandboxed commit.
# This repo is tiny; turning auto-gc off here removes that lock at its source.
git config gc.auto 0

# ---------------------------------------------------------------------------
# 2. Sanity checks.
# ---------------------------------------------------------------------------
if ! git rev-parse --git-dir >/dev/null 2>&1; then
  fail "not a git repository"
fi

branch=$(git symbolic-ref --short -q HEAD || echo "")
if [ "$branch" != "main" ]; then
  echo "skip: on '$branch', not main"
  exit 0
fi
if [ -d .git/rebase-merge ] || [ -d .git/rebase-apply ] || [ -f .git/MERGE_HEAD ]; then
  fail "a rebase or merge is in progress in the repo; finish or abort it, then this job will resume"
fi

# ---------------------------------------------------------------------------
# 3. Sweep: commit data a sandboxed run wrote but could not commit.
# ---------------------------------------------------------------------------
sweep() {
  path=$1; msg=$2
  [ -d "$path" ] || return 0
  [ -n "$(git status --porcelain -- "$path")" ] || return 0
  if [ -n "$(find "$path" -type f -mmin -10 | head -n 1)" ]; then
    echo "sweep: $path changed in the last 10 min, leaving it for next time"
    return 0
  fi
  git add -- "$path"
  git -c user.name="Tube Brief" -c user.email="shlok.shah@incident.io" \
    commit -q -m "$msg" -- "$path" && echo "sweep: committed leftover changes in $path"
}
sweep src/data/tube-brief "tube-brief: $(date +%Y-%m-%d) (swept by push job)"
sweep src/data/journal "journal: sync (swept by push job)"

# ---------------------------------------------------------------------------
# 4. Credentials.
# ---------------------------------------------------------------------------
# Prefer the GitHub CLI's token if gh is installed and logged in: it works under launchd,
# where the macOS keychain helper is often not reachable. Otherwise fall back to whatever
# git is already configured with (osxkeychain, a PAT in the keychain, ...).
CRED=""
if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
  CRED="credential.helper=!gh auth git-credential"
  echo "auth: using gh ($(gh auth status 2>&1 | grep -o 'account [^ ]*' | head -n1))"
else
  echo "auth: gh not available or not logged in; using git's configured credential helper ($(git config --get-all credential.helper | tr '\n' ' '))"
fi
# `git -c k=v` with an empty CRED would be an error, so build the argument list carefully.
g() { if [ -n "$CRED" ]; then git -c "$CRED" "$@"; else git "$@"; fi; }

# ---------------------------------------------------------------------------
# 5. Fetch, reconcile, push.
# ---------------------------------------------------------------------------
if ! g fetch --quiet origin main; then
  fail "git fetch failed (offline, or GitHub unreachable)"
fi

ahead=$(git rev-list --count origin/main..main)
behind=$(git rev-list --count main..origin/main)
if [ "$ahead" -eq 0 ]; then
  echo "nothing to push (main == origin/main at $(git rev-parse --short HEAD))"
  exit 0
fi
echo "main is $ahead ahead, $behind behind origin/main"

if [ "$behind" -gt 0 ]; then
  # Something was pushed from elsewhere. Replay our data commits on top; they only touch
  # src/data, so this should never conflict, but if it does, stop and leave the repo tidy.
  if ! git rebase --quiet --autostash origin/main; then
    git rebase --abort >/dev/null 2>&1 || true
    fail "rebase onto origin/main conflicted; resolve by hand"
  fi
fi

attempt=1
while :; do
  if g push --quiet origin main; then
    echo "pushed $(git rev-parse --short HEAD) ($ahead commits) at $(date '+%H:%M:%S')"
    exit 0
  fi
  if [ "$attempt" -ge 3 ]; then
    break
  fi
  attempt=$((attempt + 1))
  echo "push failed, retrying ($attempt/3) in 30s"
  sleep 30
done

# Still here: push failed three times. Make the cause obvious.
echo "diagnostics:"
echo "  remote:  $(git remote get-url origin)"
echo "  gh:      $(command -v gh >/dev/null 2>&1 && gh auth status 2>&1 | head -n 3 | tr '\n' ' ' || echo 'not installed')"
echo "  helper:  $(git config --get-all credential.helper | tr '\n' ' ')"
echo "  fix:     run  git push origin main  once in Terminal from $REPO to refresh credentials,"
echo "           or  gh auth login  (and  gh auth setup-git ) so this job can use the gh token."
fail "push to origin main failed after 3 attempts; $ahead commits are waiting"
