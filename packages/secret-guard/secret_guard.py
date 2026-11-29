#!/usr/bin/env python3
"""Claude Code PreToolUse hook: deny Bash commands that could print a secret.

Reads the hook's JSON on stdin. If the command reads a secret (sops -d,
bws secret get/list, secretspec get/export, a decrypted secrets file,
/proc/<pid>/environ, kubectl secret output, ...) and the value can reach the
command's output, answers permissionDecision "deny" with a reason. Otherwise
prints nothing and exits 0, which lets the command run.

It only sees the command text: a script that reads a secret and prints it, or
anything behind eval, gets past it. It guards against mistakes, it is not a
security boundary. Parse errors fail open.

    secret-guard [--config FILE]   # hook mode: JSON on stdin
    secret-guard --check 'CMD'     # prints allow/deny and the reason
"""

from __future__ import annotations

import json
import re
import shlex
import sys
from dataclasses import dataclass, field

# --- rules ---------------------------------------------------------------

# Paths whose contents are secrets.
SECRET_PATHS = [
    r"sops-nix/secrets",
    r"/run/secrets",
    r"/proc/[^/\s]+/environ",
    r"\.config/bws/state",
]

# Programs that only look at metadata, never contents.
METADATA_PROGRAMS = {
    "ls", "stat", "test", "[", "[[", "find", "du", "file", "rm", "chmod",
    "chown", "mkdir", "touch", "readlink", "realpath", "dirname", "basename",
    "eza", "exa", "tree",
}

# Programs whose output is derived from their input without revealing it.
NEUTRALIZERS = {
    "sha256sum", "sha1sum", "sha224sum", "sha384sum", "sha512sum", "md5sum",
    "b2sum", "cksum", "sum", "wc",
}

# Programs that pass (part of) their input through to their output.
ECHOERS = {
    "cat", "tee", "head", "tail", "less", "more", "od", "xxd", "hexdump",
    "base64", "base32", "strings", "tr", "sed", "awk", "gawk", "cut", "sort",
    "uniq", "column", "fold", "rev", "nl", "bat", "paste", "fmt", "expand",
    "iconv", "envsubst", "openssl", "yq", "dasel",
}

INTERPRETERS = {"python", "python3", "node", "perl", "ruby", "php", "bun", "deno"}

# Field names that hold a secret's value (Bitwarden `value`, Kubernetes `data`).
_FIELDS = r"(value|data|stringData|token|password|passwd|secret|apikey|api_key|credentials?)"
# A jq filter that selects such a field.
JQ_VALUE = re.compile(r"\." + _FIELDS + r"\b|\[\s*\"" + _FIELDS + r"\"\s*\]", re.I)
# A jq filter that prints whole objects (., .[], .[0], .[]?).
JQ_IDENTITY = re.compile(r"^\s*\.(\[\d*\]\??)*\s*$")
# Inline interpreter code that reads such a field or the environment.
CODE_VALUE = re.compile(
    r"\[\s*['\"]" + _FIELDS + r"['\"]\s*\]|\.get\(\s*['\"]" + _FIELDS + r"['\"]"
    r"|\." + _FIELDS + r"\b|environ|getenv|process\.env|\$ENV",
    re.I,
)
# A jq filter ending in one of these only reveals shape, not content.
JQ_SAFE_TAIL = re.compile(r"\|\s*(keys|keys_unsorted|length|type|has\([^)]*\))\s*$")

SENSITIVE_VAR = re.compile(
    r"(TOKEN|PASSWORD|PASSWD|SECRET|API_?KEY|APIKEY|PRIVATE_?KEY|ACCESS_?KEY|CREDENTIAL)",
    re.I,
)

KEYWORDS = {
    "if", "then", "else", "elif", "fi", "do", "done", "while", "until", "for",
    "in", "case", "esac", "!", "time", "{", "}", "(", ")", "coproc", "function",
}
DECLARERS = {"export", "local", "declare", "readonly", "typeset"}
WRAPPERS = {"sudo", "env", "nice", "nohup", "timeout", "command", "builtin", "exec", "xargs"}

ASSIGN = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)\+?=(.*)$", re.S)
VAR_REF = re.compile(r"\$(?:\{(?!#)([A-Za-z_][A-Za-z0-9_]*)|([A-Za-z_][A-Za-z0-9_]*))")
PLACEHOLDER = re.compile(r"\x00S(\d+)\x00")
REDIRECTS = {">", ">>", "&>", "&>>", ">&", "<", "<<<", ">|", "<>"}


@dataclass
class Config:
    secret_paths: list[str] = field(default_factory=lambda: list(SECRET_PATHS))
    source_patterns: list[str] = field(default_factory=list)
    neutralizers: set[str] = field(default_factory=lambda: set(NEUTRALIZERS))


class Deny(Exception):
    pass


# --- lexing --------------------------------------------------------------


def strip_heredocs(cmd: str) -> str:
    """Drop here-document bodies; their text is data for another program."""
    lines = cmd.split("\n")
    out: list[str] = []
    pending: list[tuple[str, bool]] = []
    for line in lines:
        if pending:
            term, dash = pending[0]
            if (line.lstrip("\t") if dash else line) == term:
                pending.pop(0)
            continue
        out.append(line)
        for m in re.finditer(r"<<(-?)\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2", line):
            pending.append((m.group(3), m.group(1) == "-"))
    return "\n".join(out)


def extract_substitutions(cmd: str, subs: list[str]) -> str:
    """Replace $(...), `...` and <(...) with placeholders; newlines become ';'."""
    out: list[str] = []
    i, n = 0, len(cmd)
    quote = None
    while i < n:
        c = cmd[i]
        if c == "\\" and quote != "'" and i + 1 < n:
            if cmd[i + 1] == "\n":
                i += 2
                continue
            out.append(cmd[i : i + 2])
            i += 2
            continue
        if quote == "'":
            out.append(c)
            if c == "'":
                quote = None
            i += 1
            continue
        if c in "'\"" and quote is None:
            quote = c
        elif c == '"' and quote == '"':
            quote = None
        if quote is None and c == "#" and (i == 0 or cmd[i - 1] in " \t\n;|&("):
            j = cmd.find("\n", i)
            i = n if j < 0 else j
            continue
        if (c == "$" or (c in "<>" and quote is None)) and cmd[i + 1 : i + 2] == "(" and cmd[i + 2 : i + 3] != "(":
            depth, j, q = 1, i + 2, None
            while j < n and depth:
                d = cmd[j]
                if d == "\\" and q != "'":
                    j += 2
                    continue
                if q:
                    if d == q:
                        q = None
                elif d in "'\"":
                    q = d
                elif d == "(":
                    depth += 1
                elif d == ")":
                    depth -= 1
                j += 1
            subs.append(cmd[i + 2 : j - 1])
            out.append(f"\x00S{len(subs) - 1}\x00")
            i = j
            continue
        if c == "`" and quote != "'":
            j = cmd.find("`", i + 1)
            if j < 0:
                raise ValueError("unbalanced backtick")
            subs.append(cmd[i + 1 : j])
            out.append(f"\x00S{len(subs) - 1}\x00")
            i = j + 1
            continue
        if c == "\n" and quote is None:
            out.append(" ; ")
            i += 1
            continue
        out.append(c)
        i += 1
    return "".join(out)


def tokenize(text: str) -> list[str]:
    lex = shlex.shlex(text, posix=True, punctuation_chars=";&|<>()")
    lex.whitespace_split = True
    lex.commenters = ""
    return list(lex)


# --- analysis ------------------------------------------------------------


@dataclass
class Stage:
    words: list[str]
    redirects: list[tuple[str, str, str]]  # (fd, op, target)
    assigns: list[tuple[str, str]]
    program: str
    args: list[str]


def split_statements(tokens: list[str]) -> list[list[list[str]]]:
    statements: list[list[list[str]]] = []
    stages: list[list[str]] = []
    cur: list[str] = []
    for t in tokens:
        if t in {";", "&&", "||", "&", ";;", "(", ")"}:
            stages.append(cur)
            statements.append(stages)
            stages, cur = [], []
        elif t in {"|", "|&"}:
            if t == "|&":
                cur += ["2", ">&", "1"]
            stages.append(cur)
            cur = []
        else:
            cur.append(t)
    stages.append(cur)
    statements.append(stages)
    return [[s for s in st if s] for st in statements if any(st)]


def parse_stage(tokens: list[str]) -> Stage:
    words: list[str] = []
    redirects: list[tuple[str, str, str]] = []
    i = 0
    while i < len(tokens):
        t = tokens[i]
        if t in REDIRECTS or re.fullmatch(r"[<>&]+", t):
            fd = ""
            if words and re.fullmatch(r"\d", words[-1]):
                fd = words.pop()
            target = tokens[i + 1] if i + 1 < len(tokens) else ""
            redirects.append((fd, t, target))
            i += 2
            continue
        words.append(t)
        i += 1
    assigns: list[tuple[str, str]] = []
    rest = list(words)
    if rest and rest[0] in {"for", "select", "case"}:
        # `for NAME in WORDS`: a word list, not a command (its body is its own statement).
        return Stage(words, redirects, assigns, rest[0], [])
    while rest and (rest[0] in KEYWORDS or ASSIGN.match(rest[0])):
        w = rest.pop(0)
        m = ASSIGN.match(w)
        if m:
            assigns.append((m.group(1), m.group(2)))
    if rest and rest[0] in DECLARERS:
        prog = rest.pop(0)
        for w in rest:
            m = ASSIGN.match(w)
            if m:
                assigns.append((m.group(1), m.group(2)))
        return Stage(words, redirects, assigns, prog, rest)
    while rest and rest[0] in WRAPPERS:
        if rest[0] == "env" and all(x.startswith("-") or ASSIGN.match(x) for x in rest[1:]):
            break  # bare `env` prints the environment
        wrapper = rest.pop(0)
        if wrapper == "env":
            while rest and (rest[0].startswith("-") or ASSIGN.match(rest[0])):
                rest.pop(0)
        else:
            while rest and rest[0].startswith("-"):
                rest.pop(0)
        if wrapper == "timeout" and rest:
            rest.pop(0)
    prog = rest[0].rsplit("/", 1)[-1] if rest else ""
    return Stage(words, redirects, assigns, prog, rest[1:])


class Analyzer:
    def __init__(self, cfg: Config):
        self.cfg = cfg
        self.tainted_vars: set[str] = set()
        self.exported_taint = False
        self.subs: list[str] = []
        self.sub_secret: dict[int, bool] = {}

    # Is this word (or any substitution in it) carrying a secret value?
    def word_secret(self, word: str) -> bool:
        for m in PLACEHOLDER.finditer(word):
            if self.sub_secret.get(int(m.group(1))):
                return True
        for m in VAR_REF.finditer(word):
            name = m.group(1) or m.group(2)
            if name in self.tainted_vars or SENSITIVE_VAR.search(name):
                return True
        return False

    def is_secret_path(self, word: str) -> bool:
        return any(re.search(p, word) for p in self.cfg.secret_paths)

    def program_source(self, st: Stage) -> bool:
        p, a = st.program, st.args
        joined = " ".join(a)
        if p == "sops" and re.search(r"(^|\s)(-d|--decrypt|decrypt)(\s|$)", joined):
            return True
        if p == "bws" and re.match(r"secret\s+(get|list)\b", joined):
            return True
        if p == "secretspec" and a and a[0] in {"get", "export"}:
            return True
        if p == "kubectl":
            if re.search(r"\bget\s+(secret|secrets)\b", joined) and re.search(
                r"(-o|--output)[=\s]*['\"]?(yaml|json|jsonpath|go-template|custom-columns)",
                joined,
            ):
                return True
            if re.search(r"\bexec\b.*\s--\s+(env|printenv)\b", joined):
                return True
        if p in {"printenv"} and a:
            return any(SENSITIVE_VAR.search(x) or x in self.tainted_vars for x in a)
        if p in {"env", "printenv"} and not a and self.exported_taint:
            return True
        full = " ".join([p] + a)
        if any(re.search(pat, full) for pat in self.cfg.source_patterns):
            return True
        return False

    def file_source(self, st: Stage) -> bool:
        if st.program in METADATA_PROGRAMS:
            return False
        for fd, op, target in st.redirects:
            if op == "<" and self.is_secret_path(target):
                return True
        return any(self.is_secret_path(w) for w in st.args)

    def echoes_input(self, st: Stage) -> bool:
        p, a = st.program, st.args
        if p in self.cfg.neutralizers:
            return False
        if p == "grep":
            return not any(re.fullmatch(r"-[a-zA-Z]*[cqlL][a-zA-Z]*|--count|--quiet|--silent|--files-with(out)?-matches", x) for x in a)
        if p == "jq":
            filt = next((x for x in a if not x.startswith("-")), ".")
            if JQ_SAFE_TAIL.search(filt):
                return False
            return bool(JQ_IDENTITY.match(filt) or JQ_VALUE.search(filt))
        if p in INTERPRETERS:
            inline = {"-c", "-e", "-p", "-pe", "-ne"}
            if not any(x in inline for x in a):
                return True  # a script file or stdin program: can't see what it prints
            return bool(CODE_VALUE.search(" ".join(a)))
        return p in ECHOERS

    def stdout_dest(self, st: Stage, last: bool, captured: bool) -> str:
        dest = ("capture" if captured else "out") if last else "pipe"
        for fd, op, target in st.redirects:
            if op in {">", ">>", ">|"} and fd in {"", "1"}:
                dest = "null" if target == "/dev/null" else "file"
            elif op in {"&>", "&>>"}:
                dest = "null" if target == "/dev/null" else "file"
            elif op == ">&" and fd in {"", "1"} and target == "2":
                dest = "out"  # stderr reaches the transcript too
        return dest

    def analyze(self, cmd: str, captured: bool = False) -> bool:
        """Return whether the command's stdout carries a secret (for captures)."""
        text = extract_substitutions(strip_heredocs(cmd), self.subs)
        # Analyse substitutions first (innermost were appended first).
        for idx, sub in enumerate(self.subs):
            if idx in self.sub_secret:
                continue
            self.sub_secret[idx] = False
            inner = Analyzer(self.cfg)
            inner.tainted_vars = self.tainted_vars
            self.sub_secret[idx] = inner.analyze(sub, captured=True)
        tokens = tokenize(text)
        carries = False
        for statement in split_statements(tokens):
            stages = [parse_stage(t) for t in statement]
            tainted = False
            for k, st in enumerate(stages):
                last = k == len(stages) - 1
                if st.program == "set" and any(re.fullmatch(r"-[a-z]*x[a-z]*", a) for a in st.args):
                    if self.tainted_vars or self.exported_taint:
                        raise Deny("`set -x` would trace a secret variable's value")
                # Assignments from secret-carrying words taint the variable.
                for name, value in st.assigns:
                    if self.word_secret(value):
                        self.tainted_vars.add(name)
                        if st.program == "export":
                            self.exported_taint = True
                source = self.program_source(st) or self.file_source(st)
                herestring = any(op == "<<<" and self.word_secret(t) for _, op, t in st.redirects)
                prints_args = st.program in {"echo", "printf", "print"} and any(
                    self.word_secret(a) for a in st.args
                )
                if source or prints_args:
                    tainted = True
                elif tainted or herestring:
                    tainted = self.echoes_input(st) if st.program else tainted
                dest = self.stdout_dest(st, last, captured)
                if tainted and dest in {"null", "file"} and not last:
                    # zsh MULTIOS: a redirected stdout that is also piped goes to both.
                    raise Deny(
                        f"`{st.program}` reads a secret with stdout both redirected and piped; "
                        "under zsh MULTIOS the value still goes down the pipe"
                    )
                if tainted and dest == "out":
                    raise Deny(self.reason(st))
                if tainted and dest in {"null", "file"}:
                    tainted = False
            if tainted:
                carries = True
        return carries

    @staticmethod
    def reason(st: Stage) -> str:
        what = st.program or "this command"
        return f"`{what}` would print a secret value into the transcript"


def check(cmd: str, cfg: Config | None = None) -> str | None:
    """Return a deny reason, or None to allow."""
    try:
        Analyzer(cfg or Config()).analyze(cmd)
    except Deny as d:
        return (
            f"Blocked by secret-guard: {d}. Don't capture, pipe, echo or trace a secret. "
            "Check it by exit code (`cmd >/dev/null 2>&1; echo $?`), by length (`${#VAR}`) or "
            "by hash (`| sha256sum`); pass it straight into the consuming command "
            "(`VAR=\"$(cat file)\" cmd`, `secretspec run -- cmd`, `bws run -- cmd`); or use a "
            "value-blind tool (jtec-mcp bws_*). If jDmacD needs to see a value, he can run the "
            "command himself with `!`."
        )
    except (ValueError, IndexError):
        return None  # fail open on input the parser can't follow
    return None


def load_config(path: str | None) -> Config:
    cfg = Config()
    if path:
        with open(path) as f:
            data = json.load(f)
        cfg.secret_paths += data.get("extraSecretPaths", [])
        cfg.source_patterns += data.get("extraSourcePatterns", [])
        cfg.neutralizers |= set(data.get("extraNeutralizers", []))
    return cfg


def main(argv: list[str]) -> int:
    cfg_path = None
    if "--config" in argv:
        cfg_path = argv[argv.index("--config") + 1]
    cfg = load_config(cfg_path)
    if "--check" in argv:
        reason = check(argv[argv.index("--check") + 1], cfg)
        print("deny: " + reason if reason else "allow")
        return 0
    try:
        payload = json.load(sys.stdin)
    except json.JSONDecodeError:
        return 0
    if payload.get("tool_name") != "Bash":
        return 0
    cmd = (payload.get("tool_input") or {}).get("command") or ""
    reason = check(cmd, cfg)
    if reason:
        json.dump(
            {
                "hookSpecificOutput": {
                    "hookEventName": "PreToolUse",
                    "permissionDecision": "deny",
                    "permissionDecisionReason": reason,
                }
            },
            sys.stdout,
        )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
