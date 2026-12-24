#!/bin/bash
PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/home/linuxbrew/.linuxbrew/bin
unset DEVELOPER_DIR  # a project's settings env block can set PATH and DEVELOPER_DIR, so this hook sets its own
# PreToolUse(Bash|Read|Grep): refuse commands that could print a credential to stdout.
#
# Written after a probe of the form `echo "${VAR:-UNSET}"` printed two live
# credentials into a session transcript. That probe is safe only when the
# variable is unset, i.e. only when the test passes: a verification whose
# failure mode is disclosure. This hook removes the class, not that instance.
#
# It is NAME-SHAPE based, so it needs no list of secrets and never reads a
# value. A literal mention of a secret name is fine (grep, docs, .env.example
# references); what is blocked is EXPANDING one, or dumping a store wholesale.
#
# THREAT MODEL: this is a guardrail against ACCIDENTAL disclosure, not a sandbox
# against a determined evader. It matches on the surface form of the command, so
# any construction that hides the dangerous token from a text match defeats it BY
# CONSTRUCTION: string concatenation (PS=ps; "$PS" -E), variable indirection, a
# filename literal split across quotes ("/bin/c""at" .env), base64/eval, or a
# child script the hook never sees. Those are out of scope on purpose; chasing
# them would be an arms race a regex cannot win, and the party doing them already
# has the value. The job here is to stop the honest mistake, the probe that
# discloses on the passing path, not to contain an adversary at the keyboard.
#
# Exit 0 = allow. Exit 2 = block, stderr goes back to the model.

set -uo pipefail

# shellcheck disable=SC2016  # the literal $v is advice text shown to the user, not an expansion
deny() { printf 'BLOCKED by block-secret-echo.sh: %s\n\nUse a form that cannot expand the value:\n  printenv "$v" >/dev/null && echo SET || echo UNSET\n  op read <ref> | shasum -a 256 | cut -c1-12\n' "$1" >&2; exit 2; }

payload=$(cat)

# Name shapes that denote a credential. Defined here, above the parse pass, so
# the one definition is passed into python (rule 2b, print-by-name) as argv[1]
# and reused by the bash rules 1 and 2 below. One source, two consumers.
SECRET_RE='[A-Za-z_]*(_PAT|_TOKEN|TOKEN_[A-Z_]*|_KEY|_KEY_[A-Z_]*|_SECRET|PASSWORD|_PASS|WEBHOOK|API_TOKEN|ACCESS_TOKEN|access_key|CREDENTIAL)[A-Za-z0-9_]*'

# ONE python3 invocation, not three. This runs on every Bash, Read and Grep call
# and used to parse the same payload three separate times: measured 98 ms mean
# over 20 runs, almost all of it interpreter startup. Newline separation rather
# than tab, because a tab delimiter read with `read -r a b` splits on IFS
# whitespace instead, which put the whole command into the path variable and
# made every heredoc mentioning a profile self-block.
#
# file_path (Read/Write/Edit) and path (Grep). The Grep tool defaults to printing
# matching CONTENT, so it has the same hole as bash `grep PAT profile`.
#
# THE PARSED/END SENTINELS EXIST TO MAKE FAILURE DISTINGUISHABLE FROM EMPTINESS.
# A tool call can legitimately carry none of these fields, in which case all
# three lines are empty and command substitution strips them, leaving exactly
# what a total parse failure leaves. Without a marker those two cases are the
# same string, and the script would treat "python3 did not run" as "nothing to
# check".
# -I ignores the PYTHON* variables and the user site folder; -S also keeps out
# site-packages, which the user's own pip writes, so a .pth file there cannot
# run inside this guard.
# shellcheck disable=SC2016  # single quotes are required: the python program must not be shell-expanded
fields=$(printf '%s' "$payload" | python3 -I -S -c 'import json,sys,re
SECRET_RE = sys.argv[1] if len(sys.argv) > 1 else "(?!)"   # passed from bash; (?!) never matches
def flat(s): return (s or "").replace("\n", " ").replace("\r", " ")
try:
    ti = json.load(sys.stdin).get("tool_input", {}) or {}
except Exception:
    # Not JSON at all. Emit NO marker, so the shell below fails closed: a
    # payload that cannot be read is not the same as one carrying no fields,
    # and only the latter is safe to wave through.
    sys.exit(1)
# Rule 6 (ps environment dump) is DECIDED HERE, in the parse pass, over the RAW
# command. Correct detection needs all of: newlines treated as statement
# separators (a multi-line block is not one statement); ps recognised as a
# command word inside sh -c "..." wrappers and after assignment/sudo/path
# prefixes and subshells; a substitution counted as consumption only when it
# captures the ps INTO A VARIABLE (x=$(ps -E)), not when it is printed or passed
# as an argument (echo $(ps -E)); command position required for BOTH branches and
# path-aware, so /bin/ps counts while `cat docs/ps` and `find -name ps -e` do not;
# only a STDOUT redirect to /dev/null consumes, never a 2> stderr discard beside a
# real-file write; and tee treated as a leak even downstream of a count. Not a grep.
# (No literal single quote below: this whole program is a single-quoted -c arg.)
PSL = set("acdefghjlmnopqrstuvwx")
PREFIX = set(["sudo", "command", "nohup", "time", "exec", "env", "xargs", "timeout", "nice", "stdbuf", "doas"])
KEYWORD = set(["do", "then", "else", "in", "if", "while", "until", "elif"])
OPEN = set(";&|(){}\n") | set([chr(96), chr(39), chr(34)])   # operators, backtick, quotes
def subst_spans(st):
    spans = []; i = 0
    while True:
        j = st.find("$(", i)
        if j < 0: break
        d = 1; k = j + 2
        while k < len(st) and d:
            d += (st[k] == "(") - (st[k] == ")"); k += 1
        spans.append((j, k)); i = max(k, j + 2)
    for mm in re.finditer(chr(96) + "[^" + chr(96) + "]*" + chr(96), st):
        spans.append((mm.start(), mm.end()))
    return spans
def at_cmd_pos(before, strict=False):
    b = before.rstrip()
    if not b: return True
    if b[-1] in OPEN: return True
    parts = b.split()
    if strict:
        # STRICT walk, for rules 2b/3/4. The verb is at command position only when
        # every token before it is an assignment, a prefix/keyword word, a flag (or
        # a value-flag and its separate argument), or a duration/number: i.e. the
        # verb is the FIRST real command token. A single real word before it (the
        # `ls` in `sudo ls ./env`) means the verb is an argument, not a command, so
        # it must NOT count. The loose any()-clause below is wrong for these verbs,
        # since `env`/`cat`/`set` need no accompanying flag the way `ps` does, so a
        # prefix word appearing anywhere earlier would drag `sudo ls ./env` into a
        # block.
        #
        # VALUE_OPT_BY is a MAINTAINED TABLE, not a derivation, and it is keyed BY
        # PREFIX because shell option grammar is per-command. The same short flag
        # takes an argument under one prefix and none under another: -s runs a
        # shell for sudo (no argument) but names a signal for timeout (-s KILL);
        # -E preserves the environment for sudo but is the EOF string for xargs;
        # -k invalidates the sudo timestamp but is a duration for timeout. A flat
        # by-flag table gets exactly these wrong: it either eats the real command
        # after sudo -E (over-block) or leaves timeout -s KILL to fail open. So the
        # walk tracks the active prefix and consults only the value options of that
        # prefix. Extend the table per prefix when a new option shows up; do not
        # try to infer it from surface text.
        #
        # THE FLOOR OF THIS APPROACH is a flag with OPTIONAL arity within one
        # command, whose argument depends on the token that follows rather than on
        # the flag: `sudo -h` is help bare but a host with a value, `xargs -i` /
        # `xargs -e` take an optional replstr / eof string. No (prefix, flag) table
        # can decide those, so they are listed as value-taking on purpose: that
        # over-blocks the bare form (`sudo -h ls ./env`, the SAFE direction) but is
        # what keeps the value form from failing open (`sudo -h host env` still
        # blocks). Kept and written down rather than chased. A flag that takes NO
        # argument, by contrast (sudo `-i`/`-H`, time `-a`), must NOT be here, or it
        # eats the real command with no upside.
        DURATION = r"^\d*\.?\d+[smhd]?$"                      # 5, 0.5, 5s, 30m (timeout/nice)
        VALUE_OPT_BY = {
            "sudo": set(["-u","-g","-U","-p","-h","-r","-t","-C","-D","-R","-a",
                         "--user","--group","--host","--prompt","--chdir","--role",
                         "--type","--other-user","--close-from"]),
            "doas": set(["-u","-C","-a"]),
            "env": set(["-u","-S","-C","-P","--unset","--split-string","--chdir"]),
            "xargs": set(["-I","-i","-d","-E","-e","-a","-s","-L","-n","-P",
                          "--replace","--delimiter","--eof","--arg-file",
                          "--max-args","--max-procs","--max-lines","--process-slot-var"]),
            "timeout": set(["-s","-k","--signal","--kill-after"]),
            "nice": set(["-n","--adjustment"]),
            "stdbuf": set(["-i","-o","-e","--input","--output","--error"]),
            "time": set(["-o","-f","--output","--format"]),  # NOT -a: append is a no-arg flag
            "exec": set(["-a"]),
            "command": set(), "nohup": set(),
        }
        cur = None                                           # the active PREFIX whose options are in scope
        i = 0
        while i < len(parts):
            t = parts[i].lstrip("(){}")                      # a subshell/group opener before the run
            if not t: i += 1; continue
            if t in PREFIX: cur = t; i += 1; continue        # sudo, timeout, env, ...: now in scope
            if t in KEYWORD: i += 1; continue                # do, then, ...: carry no options
            if re.match(r"^[A-Za-z_]\w*=\S*$", t): i += 1; continue  # an assignment (FOO=bar)
            if t.startswith("-"):
                if t in VALUE_OPT_BY.get(cur, ()): i += 2    # a value-flag OF THIS prefix + its argument
                else: i += 1                                 # a no-argument flag (or attached value)
                continue
            if re.match(DURATION, t): i += 1; continue       # a duration / bare number
            return False                                     # a real command precedes the verb
        return True
    # a prefix/keyword ANYWHERE in the run, not just the last token: `timeout 5 ps`
    # and `sudo -u root ps` carry their own args, which a last-token test walks past.
    # This is deliberately loose and correct ONLY for rule 6, where a match also
    # requires an env-showing flag; ps as a bare path component is rare, and this
    # is what makes `sudo -u root ps -E` block. Rules 2b/3/4 pass strict=True.
    if any(t in PREFIX or t in KEYWORD for t in parts): return True
    last = parts[-1] if parts else ""
    if last.endswith("/"):                       # a path prefix (/bin/ps): strip it and re-test,
        return at_cmd_pos(b[:len(b) - len(last)]) # so /bin/ps is a command but cat docs/ps is not
    return re.match(r"^[A-Za-z_]\w*=\S*$", last) is not None
def stmt_block(st):
    spans = subst_spans(st)
    for m in re.finditer(r"(?<![A-Za-z0-9_])ps(?![A-Za-z0-9_])", st):
        if not at_cmd_pos(st[:m.start()]): continue            # BOTH branches need command position
        args = re.split(r"[|<>]", st[m.end():], 1)[0]          # ps own args, before a pipe/redirect
        env = re.search(r"(?:^|\s)-[A-Za-z]*[eE][A-Za-z]*(?:\s|$|\)|[\x27\x22\x60])", args) is not None
        if not env:
            bm = re.match(r"\s+([a-z]+)(?:\s|$|\)|[\x27\x22\x60])", args)
            env = bool(bm and "e" in bm.group(1) and set(bm.group(1)) <= PSL)
        if not env: continue
        span = None
        for (a, b) in spans:
            if a <= m.start() < b: span = (a, b); break
        if span is not None:
            if re.match(r"^\s*(?:export\s+|local\s+|declare\s+|readonly\s+|typeset\s+)?[A-Za-z_]\w*=\s*$", st[:span[0]]):
                continue                                                 # substitution IS the assignment RHS -> stored
            return True                                                 # captured but printed/arg -> leak
        if re.search(r"(?:^|\s)(?:1?>|&>)\s*/dev/null", st): continue    # STDOUT to /dev/null, not 2>
        tee = re.search(r"\btee\b", st)                                  # tee writes to disk mid-pipeline
        if not tee and re.search(r"\|\s*(?:[^|]*\s)?(?:shasum|sha256sum|md5|wc)\b", st): continue
        if not tee and re.search(r"\|\s*(?:[^|]*\s)?grep\b[^|]*\s-[A-Za-z]*c\b", st): continue
        return True
    return False
ps_verdict = "OK"
for st in re.split(r";|&&|\|\||&(?!>)|\n", ti.get("command") or ""):  # RAW cmd; newline splits; & but not &>
    if stmt_block(st):
        ps_verdict = "BLOCK"; break
# Rule 7 (a credential returned by an API) is decided HERE, per statement, for the
# SAME reason rule 6 is, and the first version made exactly the mistake that the
# rule 6 comment already warns about: it grepped the WHOLE LINE, so any sink token
# anywhere satisfied it. Measured on the shipped hook, all four printed the
# credential and all four were allowed:
#     shasum -a 256 /tmp/other && gh api .../hooks/1 -q .config.url
#     echo start > /tmp/run.log && <same call>
#     <same call> ; shasum -a 256 /tmp/other
#     <same call>   # later: shasum -a 256 x
# The same whole-line read defeated the names-a-field hardening from the other
# side. A grep -q earlier in the line was taken as the selector: with a dotted
# needle it allowed the identity form, and with a plain needle it REFUSED a
# legitimate .id call. A guard that narrows working input is a regression, so that
# direction matters as much as the fail-open.
#
# Splitting is on STATEMENT separators only, never on a bare pipe: a pipeline is
# one statement, because a gh call piped to a digest consumes its own output and
# must stay allowed. Comments are stripped first, quote-aware, so a trailing
# hash comment cannot donate a sink while an inline sed using hash delimiters
# keeps them.
# (No literal single quote anywhere below: this whole program is a single-quoted
# -c argument, and one apostrophe ends it. That is exactly how this rule broke
# the hook once already.)
#
# ⚠️ AND THE STATEMENT IS STILL TOO COARSE: the sink must belong to the OWN
# pipeline element of the gh call. Judging it per statement left the same bug one level down,
# measured and fail-open both times:
#     echo hi > /tmp/log | <gh call>      the redirect is echo s, not the gh call s
#     shasum -a 256 /tmp/o | <gh call>    the digest is UPSTREAM, it consumes nothing
# So the statement is split again on the pipe, the element holding the gh call is
# located, and consumption means a redirect IN THAT ELEMENT or a digest in any
# element AFTER it. That keeps the genuine downstream form working:
#     <gh call> | cat | shasum -a 256     digest downstream, still allowed
# Direction is the whole point: a digest before the call cannot consume its output.
# The lookbehind excludes BOTH a preceding pipe (pipe-ampersand is one pipe) and a
# preceding redirect operator (>& is fd duplication, not a background ampersand).
# Without the second, >&2 split the pipeline and the target came back empty, so the
# call blocked for the wrong reason and the parse was wrong wherever it mattered.
GH_STMT  = re.compile(r";|&&|\|\||(?<![|>])&(?!>)|\n")
# The REDIRECT VOCABULARY, and it is deliberately a set rather than one spelling.
# Accepted: > , 1> , >> , >| (noclobber override) and &> (both fds), plus
# > f 2>&1 . Refused: a bare 2> , which leaves stdout printing. &> was refused for
# three rounds while rule 5 in this same file accepted ps -E &>/dev/null : one
# operator, two verdicts in one hook, and the refused one sends MORE to the file,
# not less. The suite now pins every spelling, since this rule turns on exactly
# this vocabulary.
# ⚠️ A REDIRECT IS NOT A SINK UNLESS ITS TARGET IS A FILE, and scanning raw text
# for the operator said otherwise five ways, all measured as ALLOW:
#     > /dev/stdout   > /dev/stderr   > /dev/tty   > >(cat)
# and a > sitting inside a QUOTED jq selector, which is not a redirect at all.
# The first four re-print the credential; the fifth never redirected anything. So
# the operator is found OUTSIDE quotes and the decoded target is judged: a
# /dev/std*, /dev/tty or /dev/fd/* destination and a process substitution are
# refused, a real path is accepted, and a quoted target such as > "out file" still
# works because the scan sees the quotes rather than stripping them.
GH_PRINTY = re.compile(r"^/dev/(std(out|err)|tty|fd/)")
def gh_stdout_target(el):
    q = None; i = 0; n = len(el); last = None
    while i < n:
        c = el[i]
        if q:
            if c == q: q = None
            i += 1; continue
        if c in "\x27\x22": q = c; i += 1; continue
        if c == ">":
            before = el[i-1] if i else " "
            if before.isdigit() and before != "1":     # 2> and friends: stderr only
                i += 1; continue
            j = i + 1
            while j < n and el[j] in ">|": j += 1      # >> and the noclobber form
            while j < n and el[j].isspace(): j += 1
            k = j
            while k < n and not el[k].isspace(): k += 1
            # LAST one wins: bash applies redirects left to right, so
            # > /tmp/f > /dev/stdout ends up printing. Keep scanning.
            last = el[j:k]; i = k; continue
        i += 1
    return last
# ⚠️ A DIGEST MUST BE THE COMMAND, NOT A WORD IN ITS ARGUMENTS. Scanning raw text
# accepted a digest NAME that never ran: grep shasum and xargs echo shasum both
# read as consumption while the credential printed. And tee does not consume at
# all: it writes a copy and passes the stream on, so tee to a terminal prints even
# with a digest further down. Rule 6 in this file already treats tee as a leak for
# the same reason; rule 7 now agrees with it.
GH_DIGEST_CMDS = set(["shasum", "sha256sum", "sha1sum", "md5", "md5sum", "cksum"])
def gh_is_digest(el):
    # ⚠️ OPTIONS CAN MAKE A DIGEST REPRODUCE ITS INPUT, so the command name is not
    # enough. Measured on macOS: md5 -p prints stdin BEFORE the checksum, so the
    # credential is in the transcript and the digest consumed nothing. Only the
    # algorithm selector is accepted; any other option refuses, which keeps the
    # common forms (bare, and -a with a number) working and fails closed on
    # anything unanticipated.
    toks = el.strip().split()
    if not toks: return False
    c = toks[0].split("/")[-1]
    args = toks[1:]
    if c == "wc":
        return bool(args) and all(t.startswith("-") for t in args) \
               and any(t in ("-c", "-m", "-l") for t in args)
    if c not in GH_DIGEST_CMDS: return False
    i = 0
    while i < len(args):
        a = args[i]
        if a == "-a" and i + 1 < len(args) and args[i+1].isdigit(): i += 2; continue
        if re.match(r"^-a[0-9]+$", a): i += 1; continue
        return False
    return True
def gh_is_tee(el):
    toks = el.strip().split()
    return bool(toks) and toks[0].split("/")[-1] == "tee"
GH_HOOKS = re.compile(r"(?:repos|repositories)/[^ \x22\x27]*/hooks|orgs/[^ \x22\x27]*/hooks")
GH_CFG   = re.compile(r"\.config(?:\.(?:url|secret))?(?:[^A-Za-z0-9_.]|$)")
GH_SEL   = re.compile(r"(?:-q|--jq)(?:[\s=]+)(\x27[^\x27]*\x27|\x22[^\x22]*\x22|[^\s]+)")
GH_FIELD = re.compile(r"\.[A-Za-z_]")
# ⚠️ A FIELD BEING PRESENT IS NOT THE SAME AS THE SELECTOR EMITTING ONLY FIELDS,
# and the first version tested the former. Every one of these carries a field, so
# GH_FIELD passed them, and every one emits the whole object anyway:
#     .id, .              the trailing identity term
#     map(del(.id))       everything EXCEPT one key, so the credential survives
#     .. | .url? // empty recursive descent
#     {id: .id, value: .} object reconstruction around an identity term
# A blacklist cannot close this: the reconstruction form carries a field and no
# banned word. So the test is an ALLOW-LIST GRAMMAR, full-matched: a safe selector
# is built only from field accesses, array iteration or index, string
# interpolation of those, commas and pipes. A bare dot, a double dot, a brace, a
# parenthesis that is not an interpolation, and any bare identifier (map, del,
# to_entries, keys) all fail to match and are refused. Unanticipated jq syntax
# therefore fails CLOSED, which is the direction this rule has to err.
GH_SAFE = re.compile(r"^(?:\s|[,|]|\x22|\\\(|\)|\.\[\]|\.\[[0-9]+\]|\.[A-Za-z_][A-Za-z0-9_]*)+$")
def gh_sel_safe(raw):
    s = raw.strip()
    # Exactly ONE matching outer quote pair, never a character class: stripping the
    # set would also take the inner closing quote off an interpolated selector and
    # silently change what is being judged.
    if len(s) >= 2 and s[0] == s[-1] and s[0] in "\x27\x22":
        s = s[1:-1]
    if not GH_FIELD.search(s): return False     # names no field at all
    return bool(GH_SAFE.match(s))               # and emits nothing but fields
GH_CALL  = re.compile(r"\bgh\b[^|]*\bapi\b")
def pipe_split(st):
    # QUOTE-AWARE, and it has to be: a jq selector routinely carries a pipe INSIDE
    # quotes, as in -q .[] pipe .status_code . A naive split cut that selector in
    # half, so the field test saw an unterminated fragment, found no field, and
    # refused the exact call used to read delivery status codes. Over-blocking a
    # working command is the failure mode this whole rule keeps being corrected for.
    out = []; cur = []; q = None; i = 0
    while i < len(st):
        ch = st[i]
        if q:
            cur.append(ch)
            if ch == q: q = None
            i += 1; continue
        if ch in "\x27\x22":
            q = ch; cur.append(ch); i += 1; continue
        if ch == "|":
            if cur and cur[-1] == ">":                  # >| is the noclobber override,
                cur.append(ch); i += 1; continue        # a REDIRECT, not a pipe
            j = i + 1
            if j < len(st) and st[j] == "&": j += 1     # pipe-ampersand is one pipe
            out.append("".join(cur)); cur = []; i = j; continue
        cur.append(ch); i += 1
    out.append("".join(cur))
    return out
def strip_comment(st):
    q = None
    for i, ch in enumerate(st):
        if q:
            if ch == q: q = None
            continue
        if ch in "\x27\x22": q = ch; continue
        if ch == "#" and (i == 0 or st[i-1].isspace()): return st[:i]
    return st
# ⚠️ RULE 7c IS DECIDED HERE TOO, AND IT HAS TO BE QUOTE-AWARE. The bash version
# asked whether the value STARTS with a dollar or a backtick and called that an
# expansion. Inside SINGLE quotes none of those expand, so a literal credential
# written as single-quoted text read as an expansion and was allowed. Measured on
# three forms, all ALLOW: a dollar-prefixed literal, a brace literal, and a
# backticked literal, each inside single quotes. The quote state at the value
# position now decides: inside single quotes nothing expands, so it is a literal.
GH_LIT = re.compile(r"config\[(?:url|secret)\]=")
def gh_literal_write(c):
    for m in GH_LIT.finditer(c):
        pos = m.end(); q = None; esc = False
        for ch in c[:pos]:
            if esc: esc = False; continue
            if ch == chr(92) and q != chr(39): esc = True; continue
            if q:
                if ch == q: q = None
            elif ch in "\x27\x22": q = ch
        if q == chr(39): return True              # single-quoted: cannot expand
        v = c[pos:pos+3]
        # ⚠️ NOT EVERY DOLLAR IS AN EXPANSION. Bash treats $SINGLEQUOTE...SINGLEQUOTE
        # as ANSI-C quoting and $DOUBLEQUOTE...DOUBLEQUOTE as locale translation:
        # both are LITERAL text. Exempting every dollar-prefixed value let a literal
        # credential through in ANSI-C form. Only a real expansion is exempt.
        w = v[1:] if v[:1] == chr(34) else v
        if w[:1] == chr(96): continue                                  # backtick
        if w[:1] == "$":
            nx = w[1:2]
            if nx in ("(", "{") or nx.isalpha() or nx == "_": continue  # $( ${ $NAME
        return True
    return False
gh_literal = "YES" if gh_literal_write(ti.get("command") or "") else "NO"
gh_verdict = "OK"
for st in GH_STMT.split(ti.get("command") or ""):
    st = strip_comment(st)
    if not GH_CALL.search(st): continue
    els = pipe_split(st)
    gi = None
    for k in range(len(els)):
        if GH_CALL.search(els[k]): gi = k; break
    if gi is None: continue
    # Consumed only by a redirect in the gh element, or a digest DOWNSTREAM of it.
    _t = gh_stdout_target(els[gi])
    # A process substitution target may present as >(cmd) or, after the operator
    # scan, with its own leading >. Reject both: it is a pipe to a command, and
    # the command can print.
    # A target starting with & is a DESCRIPTOR, not a file: >&2 sends the
    # credential to stderr, which prints. The one exception is >&- , which
    # closes stdout so nothing is written at all.
    _fd = bool(_t) and _t[:1] == "&" and _t != "&-"   # _t is None when there is no redirect
    if _t and not GH_PRINTY.match(_t) and not _fd and _t[:1] not in ("(", ">"): continue
    _dig = False
    for e in els[gi+1:]:
        if gh_is_tee(e): break          # tee passes the stream on, it does not consume
        if gh_is_digest(e): _dig = True; break
    if _dig: continue
    tail = "|".join(els[gi:])                # the gh element and everything after
    if GH_CFG.search(tail):                  # a downstream jq selecting it counts too
        gh_verdict = "CONFIG"; break
    if GH_HOOKS.search(els[gi]):             # the path is in the gh element
        m = GH_SEL.search(els[gi])           # and so is its selector
        if not gh_sel_safe(m.group(1) if m else ""):
            gh_verdict = "HOOKS"; break
# Rules 2b, 3 and 4 also turn on "command position", and used to re-derive it in
# three separate grep regexes that each got it subtly wrong: a mid-path component
# counted as the verb (so /usr/local/opt/node/.env, `ls ./env`, `cd /a/b/env`,
# `chmod +x /a/bin/set` all blocked), while a bare word after `sudo` could not be
# told from one after `ls`. They now share the SAME at_cmd_pos predicate as rule 6.
# A verb counts as a command only when at_cmd_pos holds for the text before it; an
# optional path prefix ([^space;&|<>]*/) inside the match lets /usr/bin/env count
# while keeping ./env, a mid-path component, and a plain argument out.
READER_ALT = "cat|bat|less|more|head|tail|open|pbcopy|strings|xxd|od|grep|egrep|fgrep|rg|ag|awk|sed|perl|python3?|ruby|node|deno|php|source"
# A .env / .env.<suffix> file whose VALUE form should be blocked, excluding the
# reference forms .env.example / .sample / .template. Matches at a filename
# boundary (so cat<.env and a mid-path .env still count) and reaches SUFFIXED
# files (.env.local, .env.production, .env.bak): the old bare-.env pattern matched
# only `.env` and let `cat .env.local` through, though the Read/Grep path rule
# already caught the same names.
def names_real_envfile(st):
    for m in re.finditer(r"(?:^|[^A-Za-z0-9_.~-])(\.env(?:\.[A-Za-z0-9_-]+)?)(?=$|[^A-Za-z0-9_-])", st):
        parts = m.group(1).split(".")            # .env -> ["", "env"]; .env.local -> ["", "env", "local"]
        if len(parts) >= 3 and parts[2] in ("example", "sample", "template"): continue
        return True
    return False
def verb_at_cmd(st, alt, flags=0):
    for m in re.finditer(r"(?<![A-Za-z0-9_./-])(?:[^\s;&|<>]*/)?(" + alt + r")(?![A-Za-z0-9_])", st, flags):
        if at_cmd_pos(st[:m.start()], strict=True): yield m   # 2b/3/4 need the strict walk
def env_dump(st):        # bare env / printenv / set, or export -p, at command position
    for m in verb_at_cmd(st, "env|printenv|set"):
        if re.match(r"\s*($|[;&|])", st[m.end():]): return True
    for m in verb_at_cmd(st, "export"):
        if re.match(r"\s+-p\s*($|[;&|])", st[m.end():]): return True
    return False
def env_file(st):        # names a real .env AND reads it (reader at command position, or the . builtin)
    if not names_real_envfile(st): return False
    if re.match(r"\s*\.\s", st): return True
    for m in verb_at_cmd(st, READER_ALT): return True
    return False
def print_name(st):      # printenv NAME / declare -p NAME / ..., NAME secret-shaped, not redirected away
    for m in verb_at_cmd(st, "printenv|declare|typeset|export", re.I):
        rest = st[m.end():]
        if m.group(1).lower() == "printenv":
            hit = re.match(r"\s+(?:" + SECRET_RE + r")", rest, re.I)
        else:
            hit = re.match(r"\s+-p\s+(?:" + SECRET_RE + r")", rest, re.I)
        if hit and not re.search(r">\s*/dev/null|>[^&]", st): return True
    return False
# PROFILE detection lives here, over the RAW command, because flat() collapses
# newlines to spaces before the bash rules see $cmd. In bash a newline-separated
# `git check-ignore -q .env` + `cat ~/.zshrc` became ONE segment that starts with
# check-ignore, so the exemption swallowed the trailing profile read (measured
# fail-open). Splitting the raw command on newlines too keeps the statements apart.
PROFILE_RE_PY = r"\.zshrc[a-z.]*|\.bash_profile|\.bashrc|\.zshenv|\.zprofile"
def seg_check_ignore(st):    # the statement IS a bare check-ignore: no subst/redir/chain, git ... check-ignore first
    if re.search(r"[$<>]", st) or chr(96) in st: return False
    return re.match(r"^\s*git(\s+-\S+)*\s+check-ignore(\s|$)", st) is not None
envdump_v = envfile_v = printname_v = profile_v = "OK"
for st in re.split(r"[;|&\n]", ti.get("command") or ""):  # finest split, newlines included
    if env_dump(st): envdump_v = "BLOCK"
    if env_file(st): envfile_v = "BLOCK"
    if print_name(st): printname_v = "BLOCK"
    if re.search(PROFILE_RE_PY, st) and not seg_check_ignore(st): profile_v = "BLOCK"
cmd_s = flat(ti.get("command"))
print("PARSED")
print(cmd_s)
print(flat(ti.get("file_path") or ti.get("path")))
print(flat(ti.get("output_mode")))
print(ps_verdict)
print(envdump_v)
print(envfile_v)
print(printname_v)
print(profile_v)
print(gh_verdict)
print(gh_literal)
print("END")' "$SECRET_RE" 2>/dev/null)

# FAIL CLOSED. Measured before this existed: with the shell utilities present and
# only python3 absent from PATH, `echo "${GITHUB_TOKEN:-UNSET}"` was ALLOWED and
# nothing was written to stderr. That is the exact probe this hook was written
# for, passing silently.
#
# The rule this follows: an error path that lets the hook pass when its
# underlying tool is missing or fails is worse than no hook, because it reports
# success. So this denies instead, which blocks every matched tool call until
# python3 is back. That is the intended cost: a control that cannot read its
# input must not report success. The message names the cause so it is one line to
# diagnose: fail closed, but DIAGNOSABLE.
case $fields in
  PARSED*END) : ;;
  *) deny 'cannot parse the tool payload, so nothing can be checked: python3 is missing or failed. Failing closed on purpose' ;;
esac

rest=${fields#PARSED$'\n'}
cmd=${rest%%$'\n'*}
rest=${rest#*$'\n'}
path=${rest%%$'\n'*}
rest=${rest#*$'\n'}
gmode=${rest%%$'\n'*}
rest=${rest#*$'\n'}
ps_verdict=${rest%%$'\n'*}
rest=${rest#*$'\n'}
envdump_verdict=${rest%%$'\n'*}
rest=${rest#*$'\n'}
envfile_verdict=${rest%%$'\n'*}
rest=${rest#*$'\n'}
printname_verdict=${rest%%$'\n'*}
rest=${rest#*$'\n'}
profile_verdict=${rest%%$'\n'*}
rest=${rest#*$'\n'}
gh_verdict=${rest%%$'\n'*}
rest=${rest#*$'\n'}
gh_literal=${rest%%$'\n'*}

# Reading a profile or env file wholesale displays every value in it. Applies
# to Read/NotebookEdit style tools, which carry file_path rather than command.
if [ -n "${path:-}" ] && printf '%s' "$path" \
     | grep -qE '(\.zshrc[a-z.]*|\.bash_profile|\.bashrc|\.zshenv|\.zprofile|/\.env$|/\.env\.[a-z]*$)'; then
  case "$path" in
    *.env.example|*.env.sample|*.env.template) : ;;   # reference files, no values
    *)
      # files_with_matches / count emit no file content, so they stay allowed.
      case "$gmode" in
        files_with_matches|count) : ;;
        *) deny "reads $path in a mode that would display its values" ;;
      esac
      ;;
  esac
fi

[ -z "${cmd:-}" ] && exit 0

# SECRET_RE is defined above the parse pass so python (rule 2b) and bash (rules
# 1 and 2) share the one definition.

# 1. Name-indirection, in BOTH shells. This is the exact flag that leaked; no
#    legitimate use in this workflow outweighs the risk, so it is blocked
#    outright. bash spells it ${!v} and zsh spells it ${(P)v}; both expand a
#    variable chosen at RUNTIME, so no name-shape rule below can see what they
#    resolve to. The bash form was missed originally even though this script's
#    own shebang is bash: measured, `v=GITHUB_TOKEN; echo "${!v}"` was allowed.
if printf '%s' "$cmd" | grep -qE '\$\{\(P\)|\$\{!'; then
  deny 'name-indirection expands a variable chosen at runtime'
fi

# 2. Expanding a secret-shaped variable: $FOO_TOKEN, ${FOO_TOKEN, ${FOO_TOKEN:-...}
#    CASE-INSENSITIVE, because a shell local is as likely to be $gh_token as
#    $GH_TOKEN and both expand the same value. Measured before this changed:
#    `echo $gh_token` and `echo $api_key` were both allowed.
#    The cost is that expanding an innocent $primary_key is now refused. That
#    is the intended trade: the deny message names a safe form, so a false
#    positive costs one visible retry, while a false negative is a credential
#    in a transcript.
if printf '%s' "$cmd" | grep -qEi '\$\{?'"$SECRET_RE"; then
  deny 'the command expands a secret-shaped variable'
fi

# 2b. Printing a secret BY NAME, without expanding it. These slip between rule
#     2, which needs a `$`, and rule 4, which needs the command to end right
#     after the verb. Measured as allowed before this rule existed: `printenv
#     GITHUB_TOKEN`, `declare -p GITHUB_TOKEN`, `export -p GITHUB_TOKEN`.
#     Note the irony that made it easy to miss: `printenv "$v" >/dev/null` is
#     the SAFE form this script recommends in its own deny message, so the tool
#     was already in the vocabulary as a remedy rather than a hazard. It is a
#     hazard exactly when it carries a bare secret-shaped name unredirected.
# DECIDED in the parse pass (print_name), so the verb is recognised at command
# position by the same at_cmd_pos as rule 6: /usr/bin/printenv TOKEN is caught,
# a mid-path `printenv` component is not. Redirected-away forms stay allowed.
[ "${printname_verdict:-}" = "BLOCK" ] && deny 'prints a secret-shaped variable by name'

# 3. ANY command that reads a shell profile or .env is blocked unless it can
#    only emit counts, filenames or a status. A plain `grep PAT profile` prints
#    the whole matching line, values included, so listing "dumping" commands
#    (cat/head/...) was not enough: the search tools are the bigger hazard.
# Shell profiles and .env files are OFF LIMITS outright, not merely filtered.
# An earlier version allowed -c/-l/-q and a names-only helper; that escape is
# withdrawn. There is rarely a routine reason to open these files, and a blanket
# deny is the only form with no parsing edge to get wrong. Relax deliberately if
# a real need appears.
# Two classes, deliberately different. A SHELL PROFILE is never something a
# session needs to open, so it is a blanket deny. A repo env file under a
# secrets-manager reference pattern (e.g. 1Password's op:// references) holds
# references rather than values, so this rule denies only commands that could
# DISPLAY the contents; cp, mv and chmod reveal nothing and pass THIS hook.
#
# THE ORIGINAL REASON FOR THAT SPLIT NO LONGER HOLDS, and the comment used to
# claim it did: that blanket-denying this class blocked the setup step itself, the
# setup step being `cp .env.example .env`. Measured against a settings file
# carrying Edit(//**/.env*): `cp .env.example .env` is REFUSED, and so are
# `printf 'A=1\n' > .env2` and `git show HEAD:.env.example > .env3`. The deny rule
# closes the write side whatever this hook decides, so allowing cp here does not
# keep the setup step working. The split is retained because a hook that refuses
# cp would be wrong on its own terms (cp discloses nothing), not because it
# preserves a workflow it cannot preserve. Create the file outside Claude.

# The env-file reader detection (which command names count, the "not a filename
# character" delimiter class, the `.env` shape, and the `.` source builtin) now
# lives in the parse pass (env_file), so a reader is recognised at command
# position by the same at_cmd_pos as rule 6. The regexes that used to live here
# each re-derived command position and got it wrong on paths; see env_file above.
# The measured defects they fixed are preserved in the parse-pass comments and in
# the suites: `cat<.env` (delimiter class), `cp .env.example .env` / `chmod 600
# .env` / `mv .env .env.bak` (the `.` builtin vs a `.env` argument), and now the
# path forms /bin/cat .env (fail-open) and /usr/local/opt/node/.env (over-block).

# Env files: decided in the parse pass (env_file), which splits per statement and
# denies one that names a .env AND could display it. No check-ignore exemption is
# needed: `git` is not a reader, so a check-ignore statement never reaches this.
# THE REMEDY MUST SURVIVE THE DENY LIST, which the earlier wording did not.
# "copy or inspect the committed .env.example" is dead advice next to a
# permissions.deny carrying Read(//**/.env*): measured in a real session, the Read
# tool, `cat`, `sed` and even `cp` are all refused on .env.example, so both halves
# of that sentence fail. `git show` reads the blob rather than the path and passes
# both this hook and the deny rule, so it is the one route that still works.
[ "${envfile_verdict:-}" = "BLOCK" ] && deny 'that command could display the contents of an env file; read the committed reference with: git show HEAD:.env.example'

# Profiles: decided in the parse pass (profile_v). A statement naming a shell
# profile is denied unless it IS a bare `git check-ignore` (the check the secrets
# pattern prescribes, which tests a path against ignore rules and never opens the
# file). This moved out of bash because flat() collapses newlines to spaces before
# $cmd is seen here, so a newline-separated `git check-ignore ...` + `cat ~/.zshrc`
# became one segment the exemption swallowed, hiding the profile read (measured
# fail-open). The raw-command split in python keeps the statements apart, and the
# exemption still refuses any statement carrying a substitution, redirection or
# chaining, since those can hide a reader beside the check-ignore.
[ "${profile_verdict:-}" = "BLOCK" ] && deny 'shell profiles are off limits; work in the repo and use .env.example references instead'

# 4. Whole-environment dumps (bare env / printenv / set, or export -p). DECIDED
#    in the parse pass (env_dump), so a path form /usr/bin/env is caught while
#    `ls ./env`, `cd /a/b/env` and `chmod +x /a/bin/set` are not: the verb only
#    counts at command position, by the same at_cmd_pos as rule 6. `op` in rule 5
#    handles paths via its own \b boundary and is unchanged.
[ "${envdump_verdict:-}" = "BLOCK" ] && deny 'dumps the entire environment'

# 5. op output must be consumed, never printed. Allow it only when piped to a
#    digest/length, redirected, or captured in a variable.
if printf '%s' "$cmd" | grep -qE '\bop (read|item get)\b'; then
  if ! printf '%s' "$cmd" | grep -qE '(shasum|sha256sum|md5|wc -c|wc -m|>[^&]|\$\(|`|--format[= ]json[^|]*\|)'; then
    deny 'op read/item get output is not piped to a digest or redirected'
  fi
fi

# 6. ps can print a process's environment; on macOS -E, -e, any dash bundle
#    containing e (-ef), and the BSD bare bundles (e, eww, axe, auxe) all do
#    (measured on 15.6.1). The verdict is computed in the python parse pass
#    above, PER STATEMENT and seeing through sh -c "..." wrappers and
#    command-position prefixes, and is BLOCK unless the output is consumed (piped
#    to a count/digest, redirected to /dev/null, or captured). Doing it there
#    rather than with grep is deliberate: the per-segment grep this replaced let
#    the incident shape (assignment-prefixed sh -c) and compound commands through,
#    and judged consumption against the whole line rather than the ps pipeline.
[ "${ps_verdict:-}" = "BLOCK" ] && \
  deny 'ps with an environment flag can print process environments; pipe to a count/digest, redirect to /dev/null, or use pgrep / ps -A -o pid,command'

# 7. A credential that arrives as command OUTPUT rather than from a local store.
#    Rules 1-6 all read the command TEXT; this covers the case where the command
#    is entirely innocent and the secret comes back in the response. A config API
#    that returns a webhook URL is the common instance: the credential is often in
#    the URL PATH, so anything that prints it discloses it.
#
#    Same "must be consumed" contract as rule 5, with a STRICTER sink list, and
#    the difference is the point. Capture is NOT a sink: assigning the value puts
#    it under a variable name rule 2 cannot recognise as secret-shaped, and
#    printing parts of that variable then discloses it a piece at a time. Requiring
#    a file or a digest forces the value out of the shell's variable space. A bare
#    `2>` is not a sink either, since it leaves stdout printing, so the stdout form
#    is matched specifically.
#
#    The rule never reasons about the SHAPE of the value or where a credential sits
#    inside it. Two real disclosures came from redactions that did exactly that and
#    looked like they worked: one stripped only a URL's query string while the token
#    was in its path, and one redacted the field correctly and then printed the
#    URL's host and path separately from a variable holding it.
# 7a and 7b are DECIDED IN THE PARSE PASS ABOVE, per statement, for the same
# reason rule 6 is, and the reasoning lives there beside the code. This is only
# the verdict.
#
# ⚠️ THE FIRST VERSION DECIDED THEM HERE, WITH grep AGAINST THE WHOLE LINE, and
# that was wrong in both directions. Any sink token anywhere on the line satisfied
# the check, so `shasum -a 256 /tmp/other && gh api …/hooks/1 -q .config.url`
# printed the credential and was ALLOWED, as were a preceding redirect, a trailing
# `; shasum …`, and a trailing comment mentioning one. The same whole-line read
# also took a `-q` belonging to an earlier command as the selector, which both
# defeated the names-a-field test and REFUSED a legitimate `-q .id` that followed
# a `grep -q needle`. Four fail-opens and one fail-closed from one scope error.
#
# ⚠️ AND THE SUITE DID NOT CATCH ANY OF IT: all 16 rule 7 cases were single
# command lines, so none exercised the scope the bug turned on. Multi-statement
# cases are now pinned in both directions.
case "${gh_verdict:-OK}" in
  CONFIG)
    # shellcheck disable=SC2016  # the $(...) is advice text shown to the user, not an expansion
    deny 'a gh api call selecting .config would print a credential; redirect it to a file (> file) or pipe it to a digest IN THE SAME STATEMENT. NOT a capture: $(...) is not a sink here' ;;
  HOOKS)
    deny 'a gh api call on a hooks endpoint prints the stored credential unless the selector names a field; use -q with a field (.id, .active), or redirect/digest in the same statement' ;;
esac

# 7c. WRITING a credential as a literal discloses it in the COMMAND TEXT, which is
#     recorded even when nothing is printed. This is the rotation path, so it is the
#     one most likely to be typed by hand. Allow it only from a real expansion.
#     The verdict is computed in the parse pass above, QUOTE-AWARE: asking only
#     whether the value starts with a dollar or a backtick is wrong, because inside
#     single quotes none of those expand, so a single-quoted literal read as an
#     expansion and was allowed.
#     KNOWN COST: this also fires on prose that quotes the pattern, because the hook
#     sees only command text and cannot tell documentation from a command. Author
#     such text with an editor tool rather than a shell heredoc.
[ "${gh_literal:-NO}" = "YES" ] && \
  deny 'a webhook url or secret written as a literal appears in the command text; pass it from a file AND silence the response, since the write echoes the updated object and 7b refuses the call without a redirect'
exit 0
