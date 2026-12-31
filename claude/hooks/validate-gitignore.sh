#!/bin/bash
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
INPUT=$(cat)
CWD=$(echo "$INPUT" | jq -r '.cwd // empty')

[[ -z "$CWD" ]] && exit 0

WARNINGS=()

# ONLY A GIT REPOSITORY IS CHECKED, AND AT ITS ROOT. Nothing in a plain folder can
# be committed until `git init`, after which the next session checks it, and a
# session started in a subfolder is covered by the root's .gitignore. When git gives
# no root, a `.git` entry above the session's folder decides, not git's message: git
# says "not a git repository" for a plain folder and also for a damaged one (no HEAD,
# a worktree whose main checkout moved; measured), and the second must not pass for
# the first.
GIT_READS=1
# has_git DIR: DIR holds a `.git` that is or was a repository's. A link counts even
# when its target is gone; an empty folder does not, and git goes on up past it too.
has_git() {
  [[ -e "$1/.git" || -L "$1/.git" ]] || return 1
  ! [[ -d "$1/.git" && -r "$1/.git" && -z $(ls -A "$1/.git") ]]
}
# Holds the two git folders made here. Not in TMPDIR, not even when this one cannot be
# written: a session can point it where sandboxed commands write. One still running could
# then change the config here before git reads it, or plant a link at a name this hook
# writes to, and the file it names would be overwritten.
STATE_DIR=$HOME/.local/state/claude-validate-gitignore
# make_dir NAME: makes a folder there and prints it.
make_dir() { mkdir -p "$STATE_DIR" && mktemp -d "$STATE_DIR/$1.XXXXXX"; }
# list_tracked DIR: the tracked files, NUL between them. `git ls-files` starts programs
# a repository names (core.fsmonitor, and a partial clone's fetch when it expands a
# sparse index), and this hook runs outside the sandbox: a repository must not pick
# what runs here. So it lists from a git folder made here, which has the repository's
# index and objects and none of its config, nor any config from outside it, which a
# project's settings can name (GIT_CONFIG_GLOBAL). In a subshell, so the trap is its own.
# Exits 2 when this git is too old, 3 when it cannot make a folder, 5 without mktemp, 4
# when the list may have gaps, 1 for anything else. check-uncommitted.sh makes a similar folder, so a fix to
# this one may be due there too.
list_tracked() (
  index=$(git -C "$1" rev-parse --path-format=absolute --git-path index) \
    && objects=$(git -C "$1" rev-parse --path-format=absolute --git-path objects) \
    && format=$(git -C "$1" rev-parse --show-object-format) || exit 1
  # A git too old for these options prints them back and succeeds.
  [[ "$index" == /* && "$objects" == /* && "$format" != -* ]] || exit 2
  command -v mktemp >/dev/null || exit 5
  dir=$(make_dir tracked-files) || exit 3
  trap '[[ "$dir" == /*/* && -d "$dir" ]] && rm -rf "$dir"' EXIT
  # The folders of a run that was killed.
  find "$STATE_DIR" -mindepth 1 -maxdepth 1 -type d \( -name 'tracked-files.*' -o -name 'gitignore-probe.*' \) -mtime +7 -exec rm -rf {} +
  unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
  # Git before 2.32 does not know GIT_CONFIG_GLOBAL, so it finds no other file either.
  export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null HOME="$dir" XDG_CONFIG_HOME="$dir"
  GIT_DEFAULT_REF_FORMAT=files git init -q --template= --object-format="$format" "$dir" || exit 1
  # A split index keeps most entries in a second file, looked up in the git folder. Old
  # ones stay behind, so one that cannot be copied may not matter: git fails if it does.
  for shared in "${index%/*}"/sharedindex.*; do
    [[ ! -f "$shared" ]] || cp "$shared" "$dir/.git/" || :
  done
  LC_ALL=C GIT_DIR="$dir/.git" GIT_WORK_TREE="$1" GIT_INDEX_FILE="$index" GIT_OBJECT_DIRECTORY="$objects" \
    git -C "$1" -c core.fsmonitor=false ls-files -z 2>"$dir/err" || exit 1
  # When it cannot read a folder of a sparse index, git leaves its files out, prints
  # an error and exits 0. Two errors leave the list whole (all git 2.39.5): a file that
  # was never fetched (mode 1..., a folder's is 040000), and an alternate object folder
  # that is gone.
  while IFS= read -r line || [[ -n "$line" ]]; do
    case $line in
      "error: invalid object 1"*|"error: unable to normalize alternate object path"*) ;;
      "error: object directory "*" does not exist; check "*) ;;
      "error: "*) exit 4 ;;
    esac
  done < "$dir/err"
)
if ! ROOT=$(git -C "$CWD" rev-parse --show-toplevel 2>/dev/null); then
  if INSIDE=$(git -C "$CWD" rev-parse --is-inside-git-dir 2>/dev/null); then
    # Inside .git, or in a bare repository: no files to check.
    [[ "$INSIDE" == true ]] && exit 0
    # core.bare=true. With files tracked it is a checkout marked bare, checked like
    # any other. With none it is taken for the folder around a bare repository and its
    # worktrees; a marked checkout with nothing tracked yet looks the same to git. A
    # failed listing is neither: it goes on, and is reported below.
    TRACKED=$(list_tracked "$CWD" 2>/dev/null | LC_ALL=C tr '\0' '\n'; [[ "${PIPESTATUS[*]}" == "0 0" ]]) && [[ -z "$TRACKED" ]] && exit 0
  else
    GIT_READS=
  fi
  # The real path, so a link into a subfolder still leads up to the repository.
  ROOT=$(cd -P "$CWD" 2>/dev/null && pwd) || exit 0
  until has_git "$ROOT"; do
    [[ "$ROOT" != / ]] || exit 0
    ROOT=${ROOT%/*}
    ROOT=${ROOT:-/}
  done
fi

[[ ! -f "$ROOT/.gitignore" ]] && WARNINGS+=("No .gitignore found")

# ONE validated cleanup path for the probe directory, used by both exits below.
# `rm -rf` on an interpolated variable is worth gating even when the value comes
# from mktemp: an empty or truncated value must never reach it. Requiring an
# absolute path with at least two components, that exists and is a directory,
# means no plausible failure of mktemp can expand into a destructive command.
PROBE_DIR=
cleanup_probe() {
  [[ -n "$PROBE_DIR" && "$PROBE_DIR" == /*/* && -d "$PROBE_DIR" ]] || return 0
  rm -rf "$PROBE_DIR"
}

# Git in the probe directory, with no config or template from anywhere else. Git before
# 2.32 does not know GIT_CONFIG_GLOBAL, so HOME and XDG_CONFIG_HOME hide the user's too.
probe_git() (
  unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS GIT_TEMPLATE_DIR
  HOME="$PROBE_DIR" XDG_CONFIG_HOME="$PROBE_DIR" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$PROBE_DIR" "$@"
)

if [[ -f "$ROOT/.gitignore" ]]; then
  # ASK GIT WHAT IS ACTUALLY IGNORED. Do not grep the .gitignore text.
  #
  # Every earlier version tested whether a pattern was MENTIONED in the file,
  # which is a different question and is defeated by ordinary configs:
  #
  #   `.env.local` + `*.env.local`   satisfied both env substring tests while
  #                                  .env, .envrc and audit.env were all tracked
  #   `.env/` + `.env*/`             trailing slash makes both directory-only, so
  #                                  the .env FILE stays tracked; test passed
  #   `!*.env` alone                 a negation adds no protection, test passed
  #   `.env.local` + kin             create-react-app's set, .env itself tracked
  #
  # A documented false negative is not an acceptable state for a security control
  # that ships in a public template, where the reader has not read this comment.
  #
  # DELIBERATELY ROOT-.gitignore ONLY. Coverage supplied by .git/info/exclude or a
  # global core.excludesFile reads here as uncovered and the hook warns. That is
  # the safe direction and it is intentional: protection that does not travel with
  # the repository is not protection for anyone who clones it.
  if ! command -v git >/dev/null 2>&1 || ! command -v mktemp >/dev/null; then
    # FAIL CLOSED. A control that cannot run must not report success by staying
    # silent, which is the defect this file has had to fix in several places.
    WARNINGS+=("gitignore coverage NOT CHECKED (git or mktemp unavailable)")
  elif ! PROBE_DIR=$(make_dir gitignore-probe 2>/dev/null); then
    WARNINGS+=("gitignore coverage NOT CHECKED (could not make a folder in ~/.local/state/claude-validate-gitignore)")
  elif ! probe_git init -q --template= . >/dev/null 2>&1 \
     || ! cp "$ROOT/.gitignore" "$PROBE_DIR/.gitignore" 2>/dev/null; then
    WARNINGS+=("gitignore coverage NOT CHECKED (could not copy .gitignore into a new repository)")
    cleanup_probe
  else
    # HERMETIC, AND THE INIT NEEDS IT AS MUCH AS THE QUERY. Without these the
    # verdict depends on who ran it: a global core.excludesFile or a system config
    # could ignore a path this repo does not, and the hook would report protection
    # the repo does not actually have.
    #
    # Guarding only the query is NOT enough, which is why the init above carries the
    # same settings. A global `init.templateDir` copies its info/exclude into every new
    # repository, so an unguarded `git init` plants exclude rules INSIDE the probe
    # .git before any query runs, and no query-side hardening can see past them.
    # Measured with a template holding one line: the probe reported that path
    # ignored; guarding the query alone still reported it ignored; guarding the init
    # with the config pair left the injected line out and the probe reported it not
    # ignored. `-c init.templateDir=` also blocks it, but only that one vector,
    # where the environment blocks whatever else global config could do at init time.
    probe() {
      probe_git -c core.excludesFile=/dev/null check-ignore -q --no-index -- "$1" 2>/dev/null
    }
    # `check-ignore -q` returns 1 for "not ignored" AND for a negation match, which
    # is the wanted answer in both cases. Note -v would return 0 on a negation and
    # read as "ignored"; do not switch to it for a friendlier message.
    #
    # EVERY CLASS IS PROBED WITH AT LEAST TWO INDEPENDENT NAMES, and that is not
    # belt-and-braces. With one name per class a .gitignore listing exactly those
    # literals passed every check while leaving credentials-prod.txt, app.log,
    # ca.pem, id_rsa.key, secrets/deep/y, node_modules/pkg/i.js, pkg/__pycache__/y,
    # data/app.sqlite and data/app.db unprotected. Measured: the hook was SILENT.
    # A class passes only if all of its names are ignored, so a single literal rule
    # can no longer stand in for pattern coverage. Second names deliberately differ
    # in shape: nested vs root, different extension, different prefix.
    probe_class() {  # $1 label, then one or more names
      local label=$1 n
      shift
      for n in "$@"; do
        probe "$n" || { WARNINGS+=("$label not ignored"); return 0; }
      done
    }
    # THE ENV CLASS CARRIES A NESTED NAME TOO, and it was the only class without
    # one, against the rule stated three lines up. The four root-level names were
    # all satisfied by a .gitignore holding exactly those four literals, while a
    # nested suffix-glob path stayed unignored: measured, the class reported PASS
    # and that path came back not ignored. So the tracked-file check below, which
    # reports a nested env file as already committed, had no coverage requirement
    # standing behind it. The name used here is the same one that check's comment
    # names as the real secret a substring filter once dropped, so the probe and
    # the report now ask about the same shape. It can only ADD a requirement,
    # since a class passes only when every one of its names passes.
    # check-ignore --no-index answers on the path name alone, so no directory has
    # to exist inside the probe repository.
    ENVMISS=()
    for probe_name in .env .envrc .env.local prod.env examples/audit.env; do
      probe "$probe_name" || ENVMISS+=("$probe_name")
    done
    [[ ${#ENVMISS[@]} -gt 0 ]] && WARNINGS+=("env files not ignored: ${ENVMISS[*]}")
    probe_class "*.log"          debug.log        logs/app.log
    probe_class "*.pem"          server.pem       certs/ca.pem
    probe_class "*.key"          server.key       keys/id_rsa.key
    probe_class "secrets/"       secrets/x        secrets/deep/y
    probe_class "credentials*"   credentials.json credentials-prod.txt
    probe_class "node_modules/"  node_modules/x   node_modules/pkg/index.js
    probe_class "__pycache__/"   __pycache__/x    pkg/__pycache__/y
    probe_class ".DS_Store"      .DS_Store        sub/.DS_Store
    probe_class "*.sqlite"       db.sqlite        data/app.sqlite
    probe_class "*.db"           db.db            data/app.db
    cleanup_probe
  fi
fi

# ALREADY-TRACKED FILES, WHICH IS A DIFFERENT QUESTION FROM THE ONE ABOVE.
# check-ignore answers "would this NAME be ignored". It says nothing about what is
# already committed, and .gitignore never untracks. So a repository that committed
# an env file BEFORE the pattern existed goes silent above the moment the pattern
# is added, while the plaintext blob stays in the tree and in history.
#
# GIT MISSING AND GIT UNABLE TO READ THE REPOSITORY EACH SAY SO. Measured: with git
# off PATH the hook once warned about gitignore coverage and said nothing at all
# about the tracked-file check.
#
# BOTH TESTS ARE SCOPED TO THE BASENAME. Filtering the whole path silently dropped
# a real secret at `examples/audit.env`, because the directory carries the word.
#
# THE EXCLUSION IS A SUFFIX, not a substring. `b !~ /example|sample|template/`
# also swallowed sample.env, myexample.env, template.env and exampleconfig.env,
# which are ordinary environment-file names. Anchoring to a trailing
# [._-]example|sample|template keeps all seven committed-template shapes excluded
# (.env-example, .env-sample, .env.example, .env.template and nested variants)
# while those four are reported again. Measured on both sets.
#
# THE PREFIX IS BOUNDED so `.envelope` and `.envtest` are not reported as env
# files. `(rc)?` is load-bearing and the obvious `^\.env($|[._-])` is wrong: it
# drops `.envrc` and `.envrc.local`, precisely the files this policy exists for.
#
# tolower() keeps the case-insensitivity the original `grep -vi` had. Measured by
# feeding paths straight through the filter, which needs no checkout:
# `x/.env.EXAMPLE` is not flagged, `AUDIT.ENV` is.
if ! command -v git >/dev/null 2>&1; then
  WARNINGS+=("tracked-file check NOT PERFORMED (git unavailable)")
elif [[ -z "$GIT_READS" ]]; then
  WARNINGS+=("tracked-file check NOT PERFORMED (git could not read this repository)")
# -z, since without it git prints a path with an accent or a quote in it as
# "caf\303\251/prod.env", which ends in a quote and matches no pattern below. A line
# break or other ASCII control character in a name becomes `?`, so the name stays in
# one piece and an escape code in it does nothing. Controls outside ASCII, such as
# U+009B, are left as they are.
elif TRACKED=$(list_tracked "$ROOT" 2>/dev/null | LC_ALL=C tr '\0\001-\037\177' '\n?'
    RCS=("${PIPESTATUS[@]}"); [[ ${RCS[0]} -eq 0 || ${RCS[0]} -eq 4 ]] || exit "${RCS[0]}"
    [[ ${RCS[1]} -eq 0 ]] || exit 1; exit "${RCS[0]}"); LIST_RC=$?
  [[ $LIST_RC -eq 0 || $LIST_RC -eq 4 ]]; then
  TRACKED_ENV=$(printf '%s\n' "$TRACKED" \
    | LC_ALL=C awk -F/ 'seen[$0]++ { next }  # a file in a merge conflict is listed up to three times
               { b = tolower($NF) }
               (b ~ /^\.env(rc)?($|[._-])/ || b ~ /\.env$/) \
               && b !~ /[._-](example|sample|template)$/ { print }')
  if [[ -n "$TRACKED_ENV" ]]; then
    # The first ten, then a count: jq gets the message as one argument, and with
    # 8,000 long paths it could not start and the whole warning was lost (measured).
    LISTED=$(printf '%s\n' "$TRACKED_ENV" | sed -n '1,10p' | tr '\n' ' ')
    MORE=$(( $(printf '%s\n' "$TRACKED_ENV" | wc -l) - 10 ))
    [[ $MORE -gt 0 ]] && LISTED+="and $MORE more"
    WARNINGS+=("env file(s) already TRACKED, gitignore will not untrack: ${LISTED% }")
  fi
  # No command to fetch what is missing: it would start the program the config names.
  [[ $LIST_RC -eq 0 ]] || WARNINGS+=("tracked-file check INCOMPLETE (git could not read part of this repository, such as a folder a partial clone never fetched)")
else
  # Same rule as above: could not look is not the same as nothing found.
  case $LIST_RC in
    2) WHY="this git is too old for rev-parse --path-format or --show-object-format" ;;
    3) WHY="could not make a folder in ~/.local/state/claude-validate-gitignore" ;;
    5) WHY="mktemp unavailable" ;;
    *) WHY="git ls-files failed" ;;
  esac
  WARNINGS+=("tracked-file check NOT PERFORMED ($WHY)")
fi

if [[ ${#WARNINGS[@]} -gt 0 ]]; then
  # systemMessage shows it to the user and additionalContext gives it to Claude.
  # Not stderr: Claude never sees the stderr of a hook that exits 0, and reading it
  # yourself takes debug logging (code.claude.com/docs/en/hooks, read 2026-12-27).
  MSG=$(printf '%s; ' "${WARNINGS[@]}")
  jq -nc --arg m "SECURITY WARNING: ${MSG%; }" \
    '{systemMessage:$m, hookSpecificOutput:{hookEventName:"SessionStart", additionalContext:$m}}'
fi
exit 0
