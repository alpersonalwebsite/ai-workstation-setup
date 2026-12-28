#!/bin/bash
# Stop hook: warn when Claude finishes with uncommitted changes in the working tree.
# Warn-only: never blocks the stop. Silent when clean, when cwd is not a git
# repo, or when the repo root cannot be resolved (e.g. corrupted repo, perms).
#
# ONCE PER REPO PER SESSION. Stop fires after every reply, so the same line would
# otherwise follow each one while work is under way. A marker file records that
# this session was told about this repo; finding the repo clean removes it, so the
# next uncommitted work is reported again (a commit and new edits within one reply
# leave no clean stop, so they are not). With no usable session id, or nowhere to
# write the marker, it warns every time rather than never.

INPUT=$(cat)
CWD=$(echo "$INPUT" | jq -r '.cwd // empty')
SESSION=$(echo "$INPUT" | jq -r '.session_id // empty')

[[ -z "$CWD" ]] && exit 0

# Skip if not a git repo
git -C "$CWD" rev-parse --git-dir &>/dev/null || exit 0

# Resolve to the repo root so the warning names the repository, not the
# session's subdirectory (e.g. ".../foo/src" still reports as "foo").
REPO_ROOT=$(git -C "$CWD" rev-parse --show-toplevel 2>/dev/null) || exit 0
REPO_NAME=$(basename "$REPO_ROOT")

STATUS=$(git -C "$REPO_ROOT" status --porcelain 2>/dev/null) || exit 0

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/claude-check-uncommitted"
MARKER=
if [[ "$SESSION" =~ ^[A-Za-z0-9_-]+$ ]]; then
  MARKER="$STATE_DIR/$SESSION.$(printf '%s' "$REPO_ROOT" | cksum | tr ' ' '-')"
fi

if [[ -z "$STATUS" ]]; then
  [[ -n "$MARKER" ]] && rm -f "$MARKER"
  exit 0
fi
# Trusted only in a folder it can write to: elsewhere a clean stop could not have
# removed the marker, and a stale one would hide every later warning.
if [[ -n "$MARKER" && -f "$MARKER" && -w "$STATE_DIR" ]]; then
  touch "$MARKER" 2>/dev/null  # still in use, so the cleanup below spares it
  exit 0
fi

TOTAL=$(echo "$STATUS" | wc -l | tr -d ' ')
UNTRACKED=$(echo "$STATUS" | grep -cE '^\?\?' || true)
TRACKED=$((TOTAL - UNTRACKED))

PARTS=()
[[ $TRACKED -gt 0 ]] && PARTS+=("$TRACKED modified")
[[ $UNTRACKED -gt 0 ]] && PARTS+=("$UNTRACKED untracked")

JOINED=$(printf "%s, " "${PARTS[@]}")
JOINED=${JOINED%, }

# systemMessage only, shown to the user. additionalContext from a Stop hook makes
# Claude carry on instead of stopping, and stderr with exit 0 may go unseen
# (code.claude.com/docs/en/hooks, read 2026-12-27).
jq -nc --arg m "UNCOMMITTED CHANGES in $REPO_NAME: $JOINED" '{systemMessage:$m}' || exit 0

# Only once the message is out, so one that failed is tried again at the next stop.
if [[ -n "$MARKER" ]] && mkdir -p "$STATE_DIR" 2>/dev/null; then
  : 2>/dev/null > "$MARKER"
  # Sessions end without telling this hook, so old markers are cleared here.
  find "$STATE_DIR" -type f -mtime +7 -delete 2>/dev/null
fi
exit 0
