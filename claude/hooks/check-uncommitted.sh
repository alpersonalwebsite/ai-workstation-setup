#!/bin/bash
# Stop hook: warn when Claude finishes with uncommitted changes in the working tree.
# Warn-only: never blocks the stop. Silent when clean, when cwd is not a git
# repo, or when the repo root cannot be resolved (e.g. corrupted repo, perms). When
# the root resolves and the changes cannot be read, it says so.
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

# `git status` starts programs the repository names (core.fsmonitor, a clean filter,
# the config of a nested repository), and this hook runs outside the sandbox, where a
# sandboxed command that planted one would get the user's full access. So status runs
# from a git folder made here: it reads the repository's index, objects and exclude
# file, and never its config or attributes file. Turning settings off by name is not
# enough, since a filter can have any name and `.git/commondir` can point at another
# config. The user's own global config still applies.
WORKDIR=
# shellcheck disable=SC2317,SC2329 # called by the trap below
cleanup() {
  [[ -n "$WORKDIR" && "$WORKDIR" == /*/* && -d "$WORKDIR" ]] || return 0
  rm -rf "$WORKDIR"
}
trap cleanup EXIT

repo_path() { git -C "$REPO_ROOT" rev-parse --path-format=absolute "$@" 2>/dev/null; }

read_status() {
  local index objects exclude format head shared
  index=$(repo_path --git-path index) && objects=$(repo_path --git-path objects) \
    && exclude=$(repo_path --git-path info/exclude) \
    && format=$(repo_path --show-object-format) || return 1
  git init -q --template= --object-format="$format" "$WORKDIR" >/dev/null 2>&1 || return 1
  if head=$(repo_path --verify -q HEAD); then
    printf '%s\n' "$head" > "$WORKDIR/.git/HEAD" || return 1
  fi
  if [[ -f "$exclude" ]]; then
    mkdir -p "$WORKDIR/.git/info" && cp "$exclude" "$WORKDIR/.git/info/exclude" 2>/dev/null || return 1
  fi
  # A split index keeps most entries in a second file, looked up in the git folder.
  for shared in "${index%/*}"/sharedindex.*; do
    [[ ! -f "$shared" ]] || cp "$shared" "$WORKDIR/.git/" 2>/dev/null || return 1
  done
  # ignore-submodules=dirty: a submodule at another commit is reported, but git does
  # not run status inside it, which would read that repository's config.
  GIT_OPTIONAL_LOCKS=0 GIT_DIR="$WORKDIR/.git" GIT_WORK_TREE="$REPO_ROOT" GIT_INDEX_FILE="$index" \
    GIT_OBJECT_DIRECTORY="$objects" git -C "$REPO_ROOT" status --porcelain --ignore-submodules=dirty 2>/dev/null
}

PROBLEM=
if ! WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/check-uncommitted.XXXXXX" 2>/dev/null); then
  PROBLEM="no temporary folder"
elif ! STATUS=$(read_status); then
  PROBLEM="git status failed"
fi

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/claude-check-uncommitted"
MARKER=
if [[ "$SESSION" =~ ^[A-Za-z0-9_-]+$ ]]; then
  MARKER="$STATE_DIR/$SESSION.$(printf '%s' "$REPO_ROOT" | cksum | tr ' ' '-')"
fi

if [[ -z "$PROBLEM" && -z "$STATUS" ]]; then
  [[ -n "$MARKER" ]] && rm -f "$MARKER"
  exit 0
fi
# Trusted only in a folder it can write to: elsewhere a clean stop could not have
# removed the marker, and a stale one would hide every later warning.
if [[ -n "$MARKER" && -f "$MARKER" && -w "$STATE_DIR" ]]; then
  touch "$MARKER" 2>/dev/null  # still in use, so the cleanup below spares it
  exit 0
fi

if [[ -n "$PROBLEM" ]]; then
  MESSAGE="uncommitted-changes check NOT PERFORMED in $REPO_NAME ($PROBLEM)"
else
  TOTAL=$(echo "$STATUS" | wc -l | tr -d ' ')
  UNTRACKED=$(echo "$STATUS" | grep -cE '^\?\?' || true)
  TRACKED=$((TOTAL - UNTRACKED))

  PARTS=()
  [[ $TRACKED -gt 0 ]] && PARTS+=("$TRACKED modified")
  [[ $UNTRACKED -gt 0 ]] && PARTS+=("$UNTRACKED untracked")

  JOINED=$(printf "%s, " "${PARTS[@]}")
  JOINED=${JOINED%, }
  MESSAGE="UNCOMMITTED CHANGES in $REPO_NAME: $JOINED"
fi

# systemMessage only, shown to the user. additionalContext from a Stop hook makes
# Claude carry on instead of stopping, and stderr with exit 0 may go unseen
# (code.claude.com/docs/en/hooks, read 2026-12-27).
jq -nc --arg m "$MESSAGE" '{systemMessage:$m}' || exit 0

# Only once the message is out, so one that failed is tried again at the next stop.
if [[ -n "$MARKER" ]] && mkdir -p "$STATE_DIR" 2>/dev/null; then
  : 2>/dev/null > "$MARKER"
  # Sessions end without telling this hook, so old markers are cleared here.
  find "$STATE_DIR" -type f -mtime +7 -delete 2>/dev/null
fi
exit 0
