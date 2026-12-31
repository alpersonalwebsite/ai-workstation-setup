#!/bin/bash -p
PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/home/linuxbrew/.linuxbrew/bin
unset DEVELOPER_DIR  # a project's settings env block can set PATH and DEVELOPER_DIR, so this hook sets its own
# Inherited, these would point every git call here at the repository they name.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY
# A config the session names can have git append its trace, with text of that config's
# choosing, to any file the user can write (trace2.*Target). 0 turns that off, whatever a
# config says. The older traces go only where these variables say.
export GIT_TRACE2=0 GIT_TRACE2_PERF=0 GIT_TRACE2_EVENT=0
unset GIT_TRACE GIT_TRACE_CURL GIT_TRACE_FSMONITOR GIT_TRACE_PACKET GIT_TRACE_PACKFILE \
  GIT_TRACE_PACK_ACCESS GIT_TRACE_PERFORMANCE GIT_TRACE_REFS GIT_TRACE_SETUP GIT_TRACE_SHALLOW
# Stop hook: warn when Claude finishes with uncommitted changes in the working tree.
# Warn-only: never blocks the stop. Silent when clean, when cwd is not a git
# repo, or when the repo root cannot be resolved (e.g. corrupted repo, perms), unless git
# refuses it as another user's and the session gives git settings, which might have allowed
# it. When the root resolves and the changes cannot be read, it says so.
# In a repo with submodules or files that go through a filter, a clean result says what it
# does not cover, once per session.
#
# ONCE PER REPO PER SESSION. Stop fires after every reply, so the same line would
# otherwise follow each one while work is under way. A marker file per kind of message
# records what this session was told about this repo; a stop that finds something else
# removes those for changes and for a failed check, so the next is reported again (a
# commit and new edits within one reply leave no clean stop, so they are not). With no
# usable session id, or nowhere to write the marker, it warns every time rather than never.
#
# -p on the first line: run by its path, bash then ignores BASH_ENV and functions the
# environment exports, such as one named git. The settings entry names bash itself, so there
# its `env -i` drops them.

INPUT=$(cat)
CWD=$(echo "$INPUT" | jq -r '.cwd // empty')
SESSION=$(echo "$INPUT" | jq -r '.session_id // empty')

[[ -z "$CWD" ]] && exit 0

# Skip if not a git repo. One git refuses because another user owns it can be one the session
# allows, with a safe.directory that does not reach this hook (see below), so then it says
# why. Some releases from 2.35.2 to 2.37.0 word that error the second way (by git's source,
# not run).
UNREAD=''
# What failed, from the errors on stdin: a warning before it is not the reason.
first_error() {
  LC_ALL=C awk '!/^(warning|hint): / { print; found = 1; exit } !first { first = $0 } END { if (!found) print first }'
}
if ! REASON=$(LC_ALL=C git -C "$CWD" rev-parse --git-dir 2>&1 >/dev/null); then
  [[ "${SESSION_GIT_CONFIG_COUNT-}" =~ [^0] ]] || exit 0
  [[ "$REASON" == *"dubious ownership"* || "$REASON" == *"is owned by someone else"* ]] || exit 0
  REASON=$(first_error <<<"$REASON")
  UNREAD="settings this session passes to git were not read, and without them: ${REASON:0:200}"
  REPO_ROOT=$CWD
else
  # Resolve to the repo root so the warning names the repository, not the
  # session's subdirectory (e.g. ".../foo/src" still reports as "foo").
  REPO_ROOT=$(git -C "$CWD" rev-parse --show-toplevel 2>/dev/null) || exit 0
fi
REPO_NAME=$(basename "$REPO_ROOT")

# Names in a config are bytes. In a locale where one is not valid text, git's own search
# (`--get-regexp`) passes it over and sed stops at it (measured with git 2.39.5 and macOS's
# sed), so the reading is done in the C locale and only the message is written in the
# session's.
SESSION_LC_ALL=${LC_ALL-} SESSION_HAS_LC_ALL=${LC_ALL+1}
export LC_ALL=C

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
# message says so; and no filter is run, so a file can show as modified that is not, or the
# other way round, which the message says too. Not even the user's own: git starts it in the
# repository's folder, where a command such as `python3 -m name` loads a file the repository
# holds (measured: a planted one ran).
#
# The git that does this gets an environment of its own as well, since a project's
# settings can set this session's. And it reads no config but its own, which gets what the
# session's git has: the settings below. Settings the session gives git in
# GIT_CONFIG_COUNT stop at the settings entry, which passes on only how many there are, as
# SESSION_GIT_CONFIG_COUNT, so that the message can say they were not read.
# HOME is still the session's; settings entries that start hooks by ~ follow it as well.
SETTINGS='^(core\.(autocrlf|eol|filemode|ignorecase|symlinks|precomposeunicode|trustctime|checkstat|excludesfile|attributesfile|sparsecheckout|usereplacerefs)|sparse\.expectfilesoutsideofpatterns|status\.(showuntrackedfiles|renames|renamelimit)|diff\.(renames|renamelimit))$'

FILTERS_SET='^filter\..*\.(clean|process|required)$'

# Holds the markers and the git folder. Not in TMPDIR or XDG_STATE_HOME, not even when it
# cannot be written: a session can point those where sandboxed commands write. One still
# running could change the config here before git reads it, and a link planted at a marker's
# name would have this hook empty the file it names.
STATE_DIR="$HOME/.local/state/claude-check-uncommitted"
WORKDIR=
# shellcheck disable=SC2317,SC2329 # called by the trap below
cleanup() {
  [[ -n "$WORKDIR" && "$WORKDIR" == /*/* && -d "$WORKDIR" ]] || return 0
  rm -rf "$WORKDIR"
}
trap cleanup EXIT

repo_path() { git -C "$REPO_ROOT" rev-parse --path-format=absolute "$@"; }
clean_env() {
  /usr/bin/env -i HOME="$HOME" PATH="$PATH" TMPDIR="${TMPDIR:-/tmp}" "$@"
}
private_git() {
  clean_env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_OPTIONAL_LOCKS=0 GIT_DIR="$WORKDIR/.git" GIT_WORK_TREE="$REPO_ROOT" GIT_INDEX_FILE="$INDEX" \
    GIT_OBJECT_DIRECTORY="$OBJECTS" git -C "$REPO_ROOT" -c core.fsmonitor=false "$@"
}

make_workdir() {
  local parent
  mkdir -p "$STATE_DIR" && parent=$(cd -P "$STATE_DIR" && pwd) || return 1
  mktemp -d "$parent/check-uncommitted.XXXXXX"
}

# With that folder inside the repository, as when a home folder is one, it would count as
# a change, so status is told to skip it. Sets SKIP.
skip_own_folder() {
  local above=${WORKDIR%/*} inside='' icase=''
  # Only where the volume ignores letter case: elsewhere another spelling is another folder.
  [[ "$above/CHECK-UNCOMMITTED.${WORKDIR##*.}" -ef "$WORKDIR" ]] && icase=,icase
  while :; do
    # Compared as folders, not names: a volume can ignore letter case.
    if [[ "${above:-/}" -ef "$REPO_ROOT" ]]; then
      # A repository at the markers' folder itself: naming it would leave everything out.
      inside=${inside:-/${WORKDIR##*/}}
      SKIP=(-- ":(top,exclude,literal$icase)${inside#/}")
      return
    fi
    [[ -n "$above" ]] || return 0
    inside="/${above##*/}$inside"
    above=${above%/*}
  done
}

# escaped TEXT: sets ESCAPED to it as it goes between quotes in a git config file.
escaped() {
  local slash=\\ quote='"' break=$'\n'
  ESCAPED=${1//"$slash"/"$slash$slash"}
  ESCAPED=${ESCAPED//"$quote"/"$slash$quote"}
  ESCAPED=${ESCAPED//"$break"/"${slash}n"}
}

# config_lines ENTRY: prints one as `git config -z` gives it, the key, a line break and the
# value, as the lines of a config file. A key written with no value has no line break, and is
# printed without one too: git takes some of those for true and fails on others. Not left to
# git, which would have to be started for each one: a repository can set thousands.
config_lines() {
  local key=${1%%$'\n'*} section name
  section=${key%%.*} name=${key#*.}
  if [[ "$name" == *.* ]]; then escaped "${name%.*}"; section+=" \"$ESCAPED\""; fi
  printf '[%s]\n\t%s' "$section" "${name##*.}"
  if [[ "$1" == *$'\n'* ]]; then escaped "${1#*$'\n'}"; printf ' = "%s"' "$ESCAPED"; fi
  echo
}

# filter_line ENTRY: the filter, which of its settings, and whether that is empty or has no
# value, as one line.
filter_line() {
  local name=${1%%$'\n'*} empty=''
  case $1 in "$name"$'\n') empty=empty ;; "$name") empty=novalue ;; esac
  printf '%q\t%s\t%s\n' "${name%.*}" "${name##*.}" "$empty"
}

# Gives the git folder the session's filters without their commands, and names those in
# MISSING. An empty command is copied: it starts nothing, and git fails on a required filter
# that has only that.
copy_filters() {
  local entry name verdict
  git -C "$REPO_ROOT" config -z --get-regexp "$FILTERS_SET" > "$WORKDIR/filters"
  while IFS= read -r -d '' entry; do filter_line "$entry"; done < "$WORKDIR/filters" > "$WORKDIR/session"
  # What to do with each, in the same order. The last value of a setting is the one git uses,
  # and git never runs a clean command beside a process command, not even an empty one. It
  # fails on a required filter with no command, so one whose command is left out is not. It
  # also fails on a command written with no value, even one set again later, so those stay.
  awk -F '\t' '
    { line[++count] = $0; last[$1 FS $2] = count }
    END {
      for (i = 1; i <= count; i++) {
        split(line[i], part, FS)
        if (part[2] != "required" && part[3] == "novalue") verdict[i] = "copy"
        else if (last[part[1] FS part[2]] != i) verdict[i] = "skip"
        else if (part[2] == "required" || part[3] != "") verdict[i] = "copy"
        else if (part[2] == "clean" && (part[1] FS "process") in last) verdict[i] = "skip"
        else { verdict[i] = "missing"; missing[part[1]] }
      }
      for (i = 1; i <= count; i++) {
        split(line[i], part, FS)
        print ((part[2] == "required" && (part[1] in missing)) ? "skip" : verdict[i])
      }
    }' "$WORKDIR/session" > "$WORKDIR/verdicts" || return 1
  while IFS= read -r -d '' entry && IFS= read -r verdict <&3; do
    name=${entry%%$'\n'*}
    case $verdict in
      copy) config_lines "$entry" ;;
      missing) printf -v MISSING '%s%q\n' "$MISSING" "$name" ;;
    esac
  done < "$WORKDIR/filters" 3< "$WORKDIR/verdicts" >> "$WORKDIR/.git/config"
}

prepare() {
  local config file from format head object ref setting shared
  INDEX=$(repo_path --git-path index) && OBJECTS=$(repo_path --git-path objects) \
    && format=$(repo_path --show-object-format) || return 1
  # A git too old for these options prints them back and succeeds.
  if [[ "$INDEX" != /* || "$OBJECTS" != /* || "$format" == -* ]]; then
    echo "this git is too old for rev-parse --path-format or --show-object-format" >&2
    return 1
  fi
  # The user's own config has no say here, so a mistake in it does not fail the check.
  clean_env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_DEFAULT_REF_FORMAT=files \
    git init -q --template= --object-format="$format" "$WORKDIR" || return 1
  # Git before 2.32 does not know the variable, and would read the user's config, where no
  # value is this folder's name.
  git config --file "$WORKDIR/probe" hook.folder "$WORKDIR" || return 1
  if [[ $(clean_env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$WORKDIR/probe" git config --global hook.folder) != "$WORKDIR" ]]; then
    echo "this git is too old for GIT_CONFIG_GLOBAL" >&2
    return 1
  fi
  # What init found out about the volume this folder is on, which can differ from the
  # repository's settings and git's defaults.
  config=$(grep -viE '^[[:space:]]*(filemode|ignorecase|precomposeunicode|symlinks) = ' "$WORKDIR/.git/config") \
    && printf '%s\n' "$config" > "$WORKDIR/.git/config" || return 1
  if head=$(repo_path --verify -q HEAD); then
    printf '%s\n' "$head" > "$WORKDIR/.git/HEAD" || return 1
  # 1 is no commit yet, which git status too takes a damaged branch file for. More is a failure.
  elif [[ $? -ne 1 ]]; then return 1
  fi
  # Written by hand: update-ref refuses a replacement a partial clone never fetched.
  mkdir -p "$WORKDIR/.git/info" "$WORKDIR/.git/refs/replace" || return 1
  while read -r object ref; do
    [[ "$ref" =~ ^refs/replace/[0-9a-f]+$ ]] || continue
    printf '%s\n' "$object" > "$WORKDIR/.git/$ref" || return 1
  done < <(git -C "$REPO_ROOT" for-each-ref --format='%(objectname) %(refname)' refs/replace 2>/dev/null)
  for file in exclude attributes; do
    from=$(repo_path --git-path "info/$file") || return 1
    [[ ! -f "$from" ]] || cp "$from" "$WORKDIR/.git/info/$file" || return 1
  done
  # Read where the repository is, so a global includeIf for its folder still counts.
  while IFS= read -r -d '' setting; do config_lines "$setting"; done < <(git -C "$REPO_ROOT" config -z --get-regexp "$SETTINGS") >> "$WORKDIR/.git/config"
  # Git reads these two there with no setting naming them.
  if [[ -n "${XDG_CONFIG_HOME:-}" ]]; then
    for setting in excludesFile:ignore attributesFile:attributes; do
      git -C "$REPO_ROOT" config --get "core.${setting%:*}" >/dev/null \
        || git config --file "$WORKDIR/.git/config" "core.${setting%:*}" "$XDG_CONFIG_HOME/git/${setting#*:}" || return 1
    done
  fi
  copy_filters || return 1
  # A split index keeps most entries in a second file, looked up in the git folder. Old
  # ones stay behind, so one that cannot be copied may not matter: git fails if it does.
  for shared in "${INDEX%/*}"/sharedindex.*; do
    [[ ! -f "$shared" ]] || cp "$shared" "$WORKDIR/.git/" 2>/dev/null || :
  done
}

# ignore-submodules=dirty: a submodule at another commit is reported, but git does not
# run status inside it, which would read that repository's config.
private_status() {
  private_git status --porcelain -z --ignore-submodules=dirty "$@" "${SKIP[@]}" >"$WORKDIR/status" 2>"$WORKDIR/err"
}

# Reads .gitmodules where git 2.39.5 does: not at all in a merge conflict, else the file,
# or without one the index's copy, or the last commit's.
modules_config() {
  local modules="$REPO_ROOT/.gitmodules" copy
  if [[ -n $(private_git ls-files -u -- ':(top,literal).gitmodules') ]]; then return 1
  elif [[ -e "$modules" || -L "$modules" ]]; then git config --file "$modules" "$@"
  else
    for copy in :.gitmodules HEAD:.gitmodules; do
      private_git rev-parse --verify -q "$copy" >/dev/null || continue
      private_git config --blob "$copy" "$@"
      return
    done
    return 1
  fi 2>/dev/null
}

# The paths of the submodules in the index, one to a line, quoted since a path can hold a
# line break. Line breaks and NULs change places for grep, which reads lines.
submodules() {
  local entry
  private_git ls-files -s -z >"$WORKDIR/entries" 2>"$WORKDIR/err" || return 1
  tr '\n\0' '\0\n' <"$WORKDIR/entries" | grep -a '^160000 ' | tr '\n\0' '\0\n' \
    | while IFS= read -r -d '' entry; do printf '%q\n' "${entry#*$'\t'}"; done
}

# ignored_submodule PATH: PATH is a submodule whose changes git would not report here
# (`ignore = all`), which the option above overrides. The first of these
# that is set decides, as it does for git 2.39.5: its ignore in the config, its ignore in
# .gitmodules, diff.ignoreSubmodules.
ignored_submodule() {
  local entry ignore='' name='' quoted
  printf -v quoted '%q' "$1"
  # Matched here, not by asking git: this runs for every changed file.
  [[ $'\n'"$SUBMODULES"$'\n' == *$'\n'"$quoted"$'\n'* ]] || return 1
  while IFS= read -r -d '' entry; do
    [[ "${entry#*$'\n'}" != "$1" ]] || name=${entry%%$'\n'*}
  done < <(modules_config -z --get-regexp '^submodule\..*\.path$')
  if [[ -n "$name" ]]; then
    name=${name%.path}
    ignore=$(git -C "$REPO_ROOT" config --get "$name.ignore" || modules_config --get "$name.ignore")
  fi
  [[ -n "$ignore" ]] || ignore=$(git -C "$REPO_ROOT" config --get diff.ignoreSubmodules)
  [[ "$ignore" == all ]]
}

# Sets TRACKED and UNTRACKED from the status file. A submodule's staged move counts, as
# it does for git whatever `ignore` says.
count_changes() {
  local entry
  while IFS= read -r -d '' entry; do
    case $entry in
      '?? '*) UNTRACKED=$((UNTRACKED + 1)); continue ;;
      ' '[MDT]' '*) [[ -n "$SUBMODULES" ]] && ignored_submodule "${entry:3}" && continue ;;
      # The name it had before follows as an entry of its own.
      R*|C*|?R*|?C*) IFS= read -r -d '' entry ;;
    esac
    TRACKED=$((TRACKED + 1))
  done < "$WORKDIR/status"
}

# The commands of the filters that tracked files go through, as MISSING names them. No git call
# per name: a repository can name thousands that are not set up. In a subshell, so the
# option is its own: a failure of either git call must not read as no filter used.
# `set`, `unset` and `unspecified` stay in: git prints them for a file with no filter
# named, and also for one whose filter has that name. A line break in a path becomes a space,
# not a NUL, where some awks (busybox's) end the line.
used_filters() (
  set -o pipefail
  { private_git ls-files -z | private_git check-attr -z --stdin filter; } 2>"$WORKDIR/err" \
    | tr '\n\0' ' \n' | awk 'NR % 3 == 0' | sort -u \
    | while IFS= read -r name; do printf '%q\n' "filter.$name.clean" "filter.$name.process"; done
)
# uses LIST: a tracked file goes through one of the filters in LIST, which ends in a line break.
uses() { [[ -n "$1" && -n "$USED" ]] && grep -qxFf <(printf '%s' "$1") <<<"$USED"; }

PROBLEM='' SUBMODULES='' DOUBTS='' MISSING='' USED='' SKIP=() TRACKED=0 UNTRACKED=0
if ! WORKDIR=$(make_workdir 2>/dev/null); then
  PROBLEM="could not make a folder in ~/.local/state/claude-check-uncommitted"
elif [[ -n "$UNREAD" ]]; then
  PROBLEM=$UNREAD
elif skip_own_folder; ! prepare 2>"$WORKDIR/err"; then
  PROBLEM="could not read the repository"
# Again without renames: in a partial clone, comparing for one can need a file that was
# never fetched. The rename then counts as two changes.
elif ! private_status && ! private_status --no-renames; then
  PROBLEM="git status failed"
elif ! SUBMODULES=$(submodules); then
  PROBLEM="git ls-files failed"
else
  count_changes
  if [[ -n "$MISSING" ]] && ! USED=$(used_filters); then
    PROBLEM="git check-attr failed"
  elif uses "$MISSING"; then
    DOUBTS="git filters were not run"
  fi
  if [[ "${SESSION_GIT_CONFIG_COUNT-}" =~ [^0] ]]; then
    DOUBTS+="${DOUBTS:+ and }settings this session passes to git were not read"
  fi
fi
if [[ -n "$SESSION_HAS_LC_ALL" ]]; then LC_ALL=$SESSION_LC_ALL; else unset LC_ALL; fi
if [[ -n "$PROBLEM" && -n "$WORKDIR" && -s "$WORKDIR/err" ]]; then
  REASON=$(first_error < "$WORKDIR/err")
  PROBLEM="$PROBLEM: ${REASON:0:200}"
fi

# The git folder of a run that was killed.
if [[ -n "$WORKDIR" ]]; then
  find "${WORKDIR%/*}" -mindepth 1 -maxdepth 1 -type d -name 'check-uncommitted.*' -mtime +7 -exec rm -rf {} + 2>/dev/null
fi

# What there is to say, and its kind.
if [[ -n "$PROBLEM" ]]; then
  KIND=problem
  MESSAGE="uncommitted-changes check NOT PERFORMED in $REPO_NAME ($PROBLEM)"
elif [[ $((TRACKED + UNTRACKED)) -gt 0 ]]; then
  KIND=changes
  PARTS=()
  [[ $TRACKED -gt 0 ]] && PARTS+=("$TRACKED modified")
  [[ $UNTRACKED -gt 0 ]] && PARTS+=("$UNTRACKED untracked")

  JOINED=$(printf "%s, " "${PARTS[@]}")
  JOINED=${JOINED%, }
  MESSAGE="UNCOMMITTED CHANGES in $REPO_NAME: $JOINED${SUBMODULES:+ (files inside submodules not checked)}"
  MESSAGE+=${DOUBTS:+" ($DOUBTS, so the count may be off)"}
elif [[ -n "$SUBMODULES$DOUBTS" ]]; then
  KIND=limits
  MESSAGE="no uncommitted changes found in $REPO_NAME${SUBMODULES:+ (files inside submodules not checked)}"
  MESSAGE+=${DOUBTS:+" ($DOUBTS, so one may be missed)"}
else
  KIND=
fi
# The folder's name is in it, and an escape code there must not reach a terminal.
MESSAGE=${MESSAGE//[[:cntrl:]]/?}

MARKER=
if [[ "$SESSION" =~ ^[A-Za-z0-9_-]+$ ]]; then
  MARKER="$STATE_DIR/$SESSION.$(printf '%s' "$REPO_ROOT" | cksum | tr ' ' '-')"
fi

# A failed check leaves open whether the repo was clean, so changes after it are said
# again rather than missed, and so is a failure after a check that worked.
for OTHER in changes problem; do
  [[ -z "$MARKER" || "$KIND" == "$OTHER" ]] || rm -f "$MARKER.$OTHER" 2>/dev/null
done
[[ -n "$KIND" ]] || exit 0
# One marker per kind: one kind shown must not silence another.
MARKER=${MARKER:+$MARKER.$KIND}
# Trusted only in a folder it can write to: elsewhere a clean stop could not have
# removed the marker, and a stale one would hide every later warning.
if [[ -n "$MARKER" && -f "$MARKER" && -w "$STATE_DIR" ]]; then
  touch "$MARKER" 2>/dev/null  # still in use, so the cleanup below spares it
  exit 0
fi

# systemMessage only, shown to the user. additionalContext from a Stop hook makes
# Claude carry on instead of stopping, and stderr with exit 0 may go unseen
# (code.claude.com/docs/en/hooks, read 2026-12-27).
jq -nc --arg m "$MESSAGE" '{systemMessage:$m}' || exit 0

# Only once the message is out, so one that failed is tried again at the next stop.
if [[ -n "$MARKER" ]]; then
  : 2>/dev/null > "$MARKER"
  # Sessions end without telling this hook, so old markers are cleared here.
  find "$STATE_DIR" -type f -mtime +7 -delete 2>/dev/null
fi
exit 0
