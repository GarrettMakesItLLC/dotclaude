#!/usr/bin/env bash
# dotclaude xtrace-guard — PreToolUse hook (matcher: Bash). Refuses a command
# that starts a shell with tracing on while it would read a startup file.
#
# A non-interactive bash sources $BASH_ENV before it runs anything. When that
# file loads credentials, `-x`/`-o xtrace` echoes every assignment and
# `-v`/`-o verbose` echoes every line, so the values land in the transcript,
# where they cannot be taken back (#670).
#
# BLOCKED: `bash`/`sh`/`dash` with -x, -v, -o xtrace, -o verbose or --verbose
# (flag clusters such as -euxo included), and a SHELLOPTS assignment naming
# xtrace or verbose, also inside `-c`, `eval`, `$(…)`, backticks and a heredoc
# fed to a shell.
#
# A login or interactive shell (-l, --login, -i, `exec -l`) reads profile and rc
# files, which tracing echoes the same way. Traced, it is BLOCKED with or without
# BASH_ENV unless it is bash, outside posix mode, with --noprofile --norc.
#
# ALLOWED: the same with BASH_ENV removed first — `env -u BASH_ENV bash -x …`,
# `env -i`, `BASH_ENV= bash -x …`, or an earlier `unset BASH_ENV` in the same
# shell. Also `set -x` inside an already running shell, a script's own `-x`
# (`bash run.sh -x`), and `-x` on any other command or inside quoted text.
#
# Fail-open on input it cannot parse. KNOWN GAPS: a shebang or script that turns
# tracing on itself, a shell named by an arbitrary variable, `export SHELLOPTS`
# after `set -x`, wrappers not listed in WRAPPERS, and the logout file a traced
# login shell reads on `exit`.
set -uo pipefail

command -v python3 >/dev/null 2>&1 || { printf '{"systemMessage":"%s","hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"%s"}}\n' "⚠️  dotclaude xtrace-guard: DISABLED — python3 is not installed, so nothing was checked (bin/doctor.sh lists the prerequisites)." "⚠️  dotclaude xtrace-guard: DISABLED — python3 is not installed, so nothing was checked (bin/doctor.sh lists the prerequisites)."; exit 0; }
input="$(cat)"

INPUT_JSON="$input" python3 - <<'PYEOF'
import json, os, re, sys

SHELLS = {"bash", "sh", "dash", "rbash"}
SHELL_VARS = {"$SHELL", "${SHELL}", "$BASH", "${BASH}"}
KEYWORDS = {"if", "then", "else", "elif", "while", "until", "do", "!", "{", "}", "coproc"}
# wrapper -> (options that take a separate value, positionals before the command)
WRAPPERS = {
    "env": ({"-u", "--unset", "-C", "--chdir", "-S", "--split-string"}, 0),
    "sudo": ({"-u", "-g", "-C", "-D", "-h", "-p", "-U", "--user", "--group"}, 0),
    "timeout": ({"-s", "--signal", "-k", "--kill-after"}, 1),
    "nice": ({"-n", "--adjustment"}, 0),
    "ionice": ({"-c", "-n", "--class", "--classdata"}, 0),
    "stdbuf": ({"-i", "-o", "-e"}, 0),
    "flock": ({"-w", "--timeout", "-E"}, 1),
    "xargs": ({"-I", "-n", "-P", "-d", "-L", "-s", "-a", "-E"}, 0),
    "exec": ({"-a"}, 0),
    "time": (set(), 0),
    "nohup": (set(), 0),
    "setsid": (set(), 0),
    "command": (set(), 0),
    "builtin": (set(), 0),
    "with-check-lock.sh": (set(), 0),
}
ASSIGN = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)\+?=(.*)$", re.S)


class Parser:
    """Just enough shell grammar to know which words are in command position.

    Events: ("cmd", words, stdin_texts, substitutions), ("open",), ("close",).
    Quoted text stays inside its word; `$(…)` and backticks are parsed as
    scripts of their own; a heredoc body is data attached to its command."""

    def __init__(self, text):
        self.s, self.i = text, 0

    def script(self, closer=None):
        events, words, stdin, subs, heredocs = [], [], [], [], []
        word = None
        redirect = None  # what the next word is the operand of
        depth = 0  # subshells open inside this script

        def end_word():
            nonlocal word, redirect
            if word is None:
                return
            if redirect == "<<<":
                stdin.append(word)
            elif redirect in ("<<", "<<-"):
                heredocs.append((word, redirect == "<<-", stdin))
            elif redirect is None:
                words.append(word)
            word, redirect = None, None

        def end_cmd():
            nonlocal words, stdin, subs
            end_word()
            if words or subs or stdin or any(h[2] is stdin for h in heredocs):
                events.append(("cmd", words, stdin, subs))
                words, stdin, subs = [], [], []

        def add(text):
            nonlocal word
            word = (word or "") + text

        s = self.s
        while self.i < len(s):
            c = s[self.i]
            if closer == "`" and c == "`":
                break
            if closer == ")" and c == ")" and not depth:
                break
            if s.startswith("$'", self.i):
                m = re.compile(r"\$'((?:\\.|[^'\\])*)'", re.S).match(s, self.i)
                if not m:
                    raise ValueError("unterminated quote")
                add(m.group(1))
                self.i = m.end()
            elif c == "\\":
                if s[self.i + 1 : self.i + 2] != "\n":
                    add(s[self.i + 1 : self.i + 2])
                self.i += 2
            elif c == "'":
                j = s.find("'", self.i + 1)
                if j < 0:
                    raise ValueError("unterminated quote")
                add(s[self.i + 1 : j])
                self.i = j + 1
            elif c == '"':
                self.i += 1
                add("")
                while self.i < len(s) and s[self.i] != '"':
                    d = s[self.i]
                    if d == "\\" and s[self.i + 1 : self.i + 2] in ('"', "\\", "$", "`", "\n"):
                        if s[self.i + 1] != "\n":
                            add(s[self.i + 1])
                        self.i += 2
                    elif d == "`" or s.startswith("$(", self.i):
                        add(self.substitution(subs))
                    else:
                        add(d)
                        self.i += 1
                self.i += 1
            elif c == "`" or s.startswith("$(", self.i):
                add(self.substitution(subs))
            elif c == "#" and word is None:
                j = s.find("\n", self.i)
                self.i = len(s) if j < 0 else j
            elif c in " \t":
                end_word()
                self.i += 1
            elif c == "\n":
                end_cmd()
                self.i += 1
                for delim, dash, sink in heredocs:
                    body = []
                    while self.i < len(s):
                        j = s.find("\n", self.i)
                        j = len(s) if j < 0 else j
                        line = s[self.i : j]
                        self.i = j + 1
                        if (line.lstrip("\t") if dash else line) == delim:
                            break
                        body.append(line)
                    sink.append("\n".join(body))
                heredocs.clear()
            elif c in "<>" or s.startswith("&>", self.i):
                if word is not None and word.isdigit():
                    word = None
                end_word()
                m = re.compile(r"<<<|<<-|<<|&>>|&>|>>|>&|<&|<>|>\||>|<").match(s, self.i)
                redirect = m.group(0)
                self.i = m.end()
            elif c in ";&|":
                end_cmd()
                self.i += 1
            elif c == "(":
                end_cmd()
                redirect = None  # `<(…)` is a process substitution, not a target
                events.append(("open",))
                depth += 1
                self.i += 1
            elif c == ")":
                end_cmd()
                events.append(("close",))
                depth -= 1
                self.i += 1
            else:
                add(c)
                self.i += 1
        end_cmd()
        return events

    def substitution(self, subs):
        closer = "`" if self.s[self.i] == "`" else ")"
        self.i += 1 if closer == "`" else 2
        subs.append(self.script(closer))
        self.i += 1
        return "$_"


def run_text(text, state, depth):
    if depth > 8:
        return None
    return run(Parser(text).script(), dict(state), depth + 1)


def run(events, state, depth=0):
    """state["bash_env"] is True while a new shell would still source it."""
    stack = []
    for ev in events:
        if ev[0] == "open":
            stack.append(dict(state))
        elif ev[0] == "close":
            if stack:
                state.clear()
                state.update(stack.pop())
        else:
            _, words, stdin, subs = ev
            for sub in subs:
                hit = run(sub, dict(state), depth + 1)
                if hit:
                    return hit
            hit = command(words, stdin, state, depth)
            if hit:
                return hit
    return None


def assign(name, value, local):
    if name == "BASH_ENV":
        local["bash_env"] = value not in ("", "/dev/null")
    if name == "SHELLOPTS" and re.search(r"\b(xtrace|verbose)\b", value):
        local["shellopts"] = "SHELLOPTS=" + value


def keep(state, local):
    for key in ("bash_env", "shellopts"):
        if key in local:
            state[key] = local[key]


def command(words, stdin, state, depth):
    words = list(words)
    local = dict(state)
    while words:
        m = ASSIGN.match(words[0])
        if m:
            assign(m.group(1), m.group(2), local)
        elif words[0] not in KEYWORDS:
            break
        words.pop(0)
    if not words:
        # Assignments alone change the running shell's own variables.
        keep(state, local)
        return blocked(local)

    while words:
        name = words[0].split("/")[-1]
        if name == "find":
            for k, w in enumerate(words):
                if w in ("-exec", "-execdir", "-ok", "-okdir"):
                    hit = command(words[k + 1 :], [], local, depth)
                    if hit:
                        return hit
            return blocked(local)
        if name not in WRAPPERS:
            break
        takes_value, positionals = WRAPPERS[name]
        words.pop(0)
        split = None
        while words:
            w = words[0]
            m = ASSIGN.match(w)
            if name == "env" and (w in ("-", "-i", "--ignore-environment") or re.match(r"^-[0v]*i", w)):
                local["bash_env"] = False
                words.pop(0)
            elif name == "env" and w in ("-uBASH_ENV", "--unset=BASH_ENV"):
                local["bash_env"] = False
                words.pop(0)
            elif w == "--":
                words.pop(0)
                break
            elif w.startswith("-") and w != "-":
                words.pop(0)
                if name == "exec" and w not in takes_value and "l" in w:
                    local["login"] = True
                if w in takes_value and words:
                    value = words.pop(0)
                    if name == "env" and w in ("-u", "--unset") and value == "BASH_ENV":
                        local["bash_env"] = False
                    if name == "env" and w in ("-S", "--split-string"):
                        split = value
            elif m and name in ("env", "sudo"):
                assign(m.group(1), m.group(2), local)
                words.pop(0)
            else:
                break
        if split is not None:
            return run_text(" ".join([split] + words), local, depth)
        del words[:positionals]
        while words and ASSIGN.match(words[0]):
            m = ASSIGN.match(words.pop(0))
            assign(m.group(1), m.group(2), local)

    if not words:
        return blocked(local)
    name, args = words[0].split("/")[-1], words[1:]

    if name == "unset" and "BASH_ENV" in args:
        state["bash_env"] = False
    elif name in ("export", "declare", "typeset"):
        for a in args:
            m = ASSIGN.match(a)
            if m:
                assign(m.group(1), m.group(2), local)
        keep(state, local)
    elif name == "eval":
        return blocked(local) or run_text(" ".join(args), local, depth)
    elif name in SHELLS or words[0] in SHELL_VARS:
        return shell(words, stdin, local, depth)
    return blocked(local)


def shell(words, stdin, local, depth):
    args, k = words[1:], 0
    traced, runs_string = None, False
    login, interactive = local.pop("login", False), False
    noprofile = norc = posix = False
    while k < len(args):
        a = args[k]
        if a in ("--", "-"):
            k += 1
            break
        if a.startswith("--"):
            if a == "--verbose":
                traced = a
            login = login or a == "--login"
            noprofile = noprofile or a == "--noprofile"
            norc = norc or a == "--norc"
            posix = posix or a == "--posix"
            k += 2 if a in ("--rcfile", "--init-file") else 1
            continue
        if len(a) < 2 or a[0] not in "-+":
            break
        on, letters = a[0] == "-", a[1:]
        if on and ("x" in letters or "v" in letters):
            traced = a
        if on:
            runs_string = runs_string or "c" in letters
            login = login or "l" in letters
            interactive = interactive or "i" in letters
        k += 1
        for letter in letters:
            if letter in "oO" and k < len(args):
                if on and letter == "o" and args[k] in ("xtrace", "verbose"):
                    traced = "-o " + args[k]
                posix = posix or (on and letter == "o" and args[k] == "posix")
                k += 1
    # Only bash outside posix mode has switches that skip every startup file.
    bashlike = words[0] in SHELL_VARS or words[0].split("/")[-1] in ("bash", "rbash")
    skips = bashlike and not posix and noprofile and norc
    reads_startup = (login or interactive) and not skips
    how = traced or local.get("shellopts")
    if how and reads_startup:
        kind = "login" if login else "interactive"
        return ("`%s %s` as a %s shell" % (words[0], how, kind), True)
    if traced and local["bash_env"]:
        return ("`%s %s`" % (words[0], traced), False)
    if reads_startup:
        local["bash_env"] = True  # a startup file may set it again
    hit = blocked(local)
    if hit:
        return hit
    operands = args[k:]
    if runs_string:
        return run_text(operands[0], local, depth) if operands else None
    if not operands:
        for text in stdin:
            hit = run_text(text, local, depth)
            if hit:
                return hit
    return None


def blocked(local):
    if local.get("shellopts") and local["bash_env"]:
        return ("`%s`" % local["shellopts"], False)
    return None


try:
    obj = json.loads(os.environ["INPUT_JSON"])
    if obj.get("tool_name") != "Bash":
        sys.exit(0)
    cmd = (obj.get("tool_input") or {}).get("command") or ""
    hit = run(Parser(cmd).script(), {"bash_env": True})
except Exception:
    sys.exit(0)

if not hit:
    sys.exit(0)
what, startup = hit
if startup:
    why = (
        f"{what} is traced and reads profile or rc files.\n"
        "Tracing prints what they load, credentials included, into the transcript.\n"
        "Fix: skip the startup files (long options go first) —\n"
        "    env -u BASH_ENV bash --noprofile --norc -lx script.sh"
    )
else:
    why = (
        f"{what} starts a traced shell while BASH_ENV is set.\n"
        "The new shell sources $BASH_ENV first, and tracing prints what it loads, credentials\n"
        "included, into the transcript.\n"
        "Fix: remove BASH_ENV for the traced shell —\n"
        "    env -u BASH_ENV bash -x script.sh"
    )
print("⛔ dotclaude xtrace-guard: " + why, file=sys.stderr)
sys.exit(2)
PYEOF
