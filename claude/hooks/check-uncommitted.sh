#!/bin/bash
# Stop hook: warn when Claude finishes with uncommitted changes in the working tree.
# Warn-only: never blocks the stop. Silent when clean, when cwd is not a git
# repo, or when the repo root cannot be resolved (e.g. corrupted repo, perms). When
# the root resolves and the changes cannot be read, it says so.
# In a repo with submodules it says they are not checked, never plain silence.
#
# ONCE PER REPO PER SESSION. Stop fires after every reply, so the same line would
# otherwise follow each one while work is under way. A marker file records that
# what this session was told about this repo; finding the repo clean removes it, so the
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
# a partial clone's fetch, the config of a nested repository), and this hook runs
# outside the sandbox, where a sandboxed command that planted one would get the
# user's full access. So status runs from a git folder made here. It uses the
# repository's index and objects, its exclude and attributes files, which name no
# program, and the settings in SETTINGS, which only shape the answer. Turning the
# others off by name is not enough: a filter can have any name, and `.git/commondir`
# can point at another config.
#
# What that costs: files changed inside a submodule are not looked at, and the
# message says so; `ignore = all` in .gitmodules is not honored; and a file rewritten
# with the same content shows as modified when only the repository's own config
# defines its filter.
SETTINGS='^(core\.(autocrlf|eol|filemode|ignorecase|symlinks|precomposeunicode|trustctime|checkstat|excludesfile)|status\.(showuntrackedfiles|renames))$'

WORKDIR=
# shellcheck disable=SC2317,SC2329 # called by the trap below
cleanup() {
  [[ -n "$WORKDIR" && "$WORKDIR" == /*/* && -d "$WORKDIR" ]] || return 0
  rm -rf "$WORKDIR"
}
trap cleanup EXIT

repo_path() { git -C "$REPO_ROOT" rev-parse --path-format=absolute "$@"; }
private_git() {
  GIT_OPTIONAL_LOCKS=0 GIT_DIR="$WORKDIR/.git" GIT_WORK_TREE="$REPO_ROOT" GIT_INDEX_FILE="$INDEX" \
    GIT_OBJECT_DIRECTORY="$OBJECTS" git -C "$REPO_ROOT" -c core.fsmonitor=false "$@"
}

prepare() {
  local file from format head setting shared
  INDEX=$(repo_path --git-path index) && OBJECTS=$(repo_path --git-path objects) \
    && format=$(repo_path --show-object-format) || return 1
  # A git too old for these options prints them back and succeeds.
  if [[ "$INDEX" != /* || "$OBJECTS" != /* || "$format" == -* ]]; then
    echo "this git is too old for rev-parse --path-format or --show-object-format" >&2
    return 1
  fi
  GIT_DEFAULT_REF_FORMAT=files git init -q --template= --object-format="$format" "$WORKDIR" || return 1
  if head=$(repo_path --verify -q HEAD); then
    printf '%s\n' "$head" > "$WORKDIR/.git/HEAD" || return 1
  fi
  mkdir -p "$WORKDIR/.git/info" || return 1
  for file in exclude attributes; do
    from=$(repo_path --git-path "info/$file") || return 1
    [[ ! -f "$from" ]] || cp "$from" "$WORKDIR/.git/info/$file" || return 1
  done
  # Read where the repository is, so a global includeIf for its folder still counts.
  # Each entry is the key, a line break and the value; the last of a key wins.
  while IFS= read -r -d '' setting; do
    [[ "$setting" == *$'\n'* ]] || continue
    git config --file "$WORKDIR/.git/config" --replace-all "${setting%%$'\n'*}" "${setting#*$'\n'}" || return 1
  done < <(git -C "$REPO_ROOT" config -z --get-regexp "$SETTINGS")
  # A split index keeps most entries in a second file, looked up in the git folder.
  for shared in "${INDEX%/*}"/sharedindex.*; do
    [[ ! -f "$shared" ]] || cp "$shared" "$WORKDIR/.git/" || return 1
  done
}

PROBLEM='' STATUS='' SUBMODULES=''
if ! WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/check-uncommitted.XXXXXX" 2>/dev/null); then
  PROBLEM="no temporary folder"
elif ! prepare 2>"$WORKDIR/err"; then
  PROBLEM="could not read the repository"
# ignore-submodules=dirty: a submodule at another commit is reported, but git does not
# run status inside it, which would read that repository's config.
elif ! STATUS=$(private_git status --porcelain --ignore-submodules=dirty 2>"$WORKDIR/err"); then
  PROBLEM="git status failed"
elif ! STAGED=$(private_git ls-files -s 2>"$WORKDIR/err"); then
  PROBLEM="git ls-files failed"
elif [[ $'\n'"$STAGED" == *$'\n'"160000 "* ]]; then
  SUBMODULES=1
fi
if [[ -n "$PROBLEM" && -s "$WORKDIR/err" ]]; then
  IFS= read -r REASON < "$WORKDIR/err"
  PROBLEM="$PROBLEM: ${REASON:0:200}"
fi

# What there is to say, and its kind: one kind shown must not silence another.
if [[ -n "$PROBLEM" ]]; then
  KIND=problem
  MESSAGE="uncommitted-changes check NOT PERFORMED in $REPO_NAME ($PROBLEM)"
elif [[ -n "$STATUS" ]]; then
  KIND=changes
  TOTAL=$(echo "$STATUS" | wc -l | tr -d ' ')
  UNTRACKED=$(echo "$STATUS" | grep -cE '^\?\?' || true)
  TRACKED=$((TOTAL - UNTRACKED))

  PARTS=()
  [[ $TRACKED -gt 0 ]] && PARTS+=("$TRACKED modified")
  [[ $UNTRACKED -gt 0 ]] && PARTS+=("$UNTRACKED untracked")

  JOINED=$(printf "%s, " "${PARTS[@]}")
  JOINED=${JOINED%, }
  MESSAGE="UNCOMMITTED CHANGES in $REPO_NAME: $JOINED${SUBMODULES:+ (files inside submodules not checked)}"
elif [[ -n "$SUBMODULES" ]]; then
  KIND=submodules
  MESSAGE="no uncommitted changes in $REPO_NAME outside its submodules, which are not checked"
else
  KIND=
fi

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/claude-check-uncommitted"
MARKER=
if [[ "$SESSION" =~ ^[A-Za-z0-9_-]+$ ]]; then
  MARKER="$STATE_DIR/$SESSION.$(printf '%s' "$REPO_ROOT" | cksum | tr ' ' '-')"
fi

if [[ -z "$KIND" ]]; then
  [[ -n "$MARKER" ]] && rm -f "$MARKER"
  exit 0
fi
# Trusted only in a folder it can write to: elsewhere a clean stop could not have
# removed the marker, and a stale one would hide every later warning.
if [[ -n "$MARKER" && -f "$MARKER" && -w "$STATE_DIR" && "$(cat "$MARKER" 2>/dev/null)" == "$KIND" ]]; then
  touch "$MARKER" 2>/dev/null  # still in use, so the cleanup below spares it
  exit 0
fi

# systemMessage only, shown to the user. additionalContext from a Stop hook makes
# Claude carry on instead of stopping, and stderr with exit 0 may go unseen
# (code.claude.com/docs/en/hooks, read 2026-12-27).
jq -nc --arg m "$MESSAGE" '{systemMessage:$m}' || exit 0

# Only once the message is out, so one that failed is tried again at the next stop.
if [[ -n "$MARKER" ]] && mkdir -p "$STATE_DIR" 2>/dev/null; then
  printf '%s\n' "$KIND" 2>/dev/null > "$MARKER"
  # Sessions end without telling this hook, so old markers are cleared here.
  find "$STATE_DIR" -type f -mtime +7 -delete 2>/dev/null
fi
exit 0
