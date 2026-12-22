"""Convert a Claude Code plugin's skills and agents for OpenCode.

usage: convert-plugin.py <plugin source> <prefix> <out>

Writes <out>/commands/<prefix><skill>.md, a slash command for each skill (the
skills themselves are found through ~/.claude/skills), and
<out>/agents/<prefix><agent>.md, each agent with its tool list turned into
permissions. The model is dropped, so agents inherit the session's.
"""

import re
import sys
from pathlib import Path

import yaml

ACTIONS = {
    "Read": "read",
    "Grep": "grep",
    "Glob": "glob",
    "Bash": "shell",
    "Edit": "edit",
    "Write": "edit",
    "WebFetch": "webfetch",
    "WebSearch": "websearch",
    "Skill": "skill",
    "Task": "subagent",
}


def split(path):
    match = re.match(r"---\n(.*?)\n---\n(.*)", path.read_text(encoding="utf-8"), re.S)
    if not match:
        sys.exit(f"{path}: no frontmatter")
    return yaml.safe_load(match[1]), match[2].strip()


def tool_names(value):
    names = value.split(",") if isinstance(value, str) else value or []
    return [name.strip() for name in names]


def rule(action, effect, resource="*"):
    return {"action": action, "resource": resource, "effect": effect}


def permissions(meta):
    denied = [rule(ACTIONS[t], "deny") for t in tool_names(meta.get("disallowedTools"))]
    if "tools" not in meta:
        return denied
    allowed = [ACTIONS[t] for t in tool_names(meta["tools"])]
    rules = [rule("*", "deny"), rule("external_directory", "allow")]
    rules += [rule(action, "allow") for action in allowed]
    if "read" in allowed:  # the wildcard above dropped OpenCode's default
        rules += [rule("read", "ask", "*.env"), rule("read", "ask", "*.env.*")]
    return rules + denied


def write(path, meta, body):
    path.parent.mkdir(parents=True, exist_ok=True)
    front = yaml.safe_dump(meta, sort_keys=False, allow_unicode=True, width=10**6)
    path.write_text(f"---\n{front}---\n\n{body}\n", encoding="utf-8")


def main(source, prefix, out):
    for skill in sorted(source.glob("skills/*/SKILL.md")):
        name = skill.parent.name
        meta, _ = split(skill)
        write(
            out / "commands" / f"{prefix}{name}.md",
            {"description": " ".join(meta["description"].split())},
            f"Load the `{name}` skill and follow it for this request:\n\n$ARGUMENTS",
        )
    for agent in sorted(source.glob("agents/*.md")):
        meta, body = split(agent)
        converted = {
            "description": " ".join(meta["description"].split()),
            "mode": "subagent",
            "permissions": permissions(meta),
        }
        if "maxTurns" in meta:
            converted["steps"] = meta["maxTurns"]
        write(out / "agents" / f"{prefix}{meta['name']}.md", converted, body)


main(Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]))
