"""Allow/deny table for secret-guard. Run: python3 test_secret_guard.py"""

import sys

from secret_guard import check

TOKEN = "~/.config/sops-nix/secrets/bws/claude"
SOPS = "sops -d --extract '[\"bws\"][\"claude\"]' ~/blueprint/nix/secrets/claude.yaml"

DENY = [
    # The 2026-11-28 leak: stdout redirected *and* piped (zsh MULTIOS), then echoed.
    f'T=$({SOPS} 2>&1 >/dev/null | head -2); echo "err: $T"',
    # Plain printing.
    SOPS,
    f"cat {TOKEN}",
    f"tail -c1 {TOKEN} | od -An -c",
    f"head -c 10 {TOKEN}",
    "bws secret get 1602e13d-6e97-422a-8407-b510014b0181",
    "bws secret get abc -o json | jq -r .value",
    "bws secret get abc -o json | jq .",
    "bws secret get abc -o json | python3 -c 'import json,sys;print(json.load(sys.stdin)[\"value\"])'",
    "bws secret list -o json",
    "secretspec get ARGOCD_OIDC_CLIENT_SECRET -p jtec",
    "kubectl get secret -n chaptarr chaptarr-api -o yaml",
    "kubectl get secret x -o jsonpath='{.data.apikey}' | base64 -d",
    "kubectl exec -n chaptarr chaptarr-0 -- env",
    "tr '\\0' '\\n' < /proc/123/environ",
    "tr '\\0' '\\n' < /proc/123/environ | grep TOKEN",
    # Captured into a variable, then shown.
    f'PW="$(cat {TOKEN})"; echo "$PW"',
    f'PW=$({SOPS}); printf "%s\\n" "$PW"',
    f'echo "$({SOPS})"',
    f'X=$(cat {TOKEN}); cat <<< "$X"',
    f'export X=$(cat {TOKEN}); env',
    f'X=$(cat {TOKEN}); set -x; curl -H "a: $X" https://example.com',
    # Sensitive variable names.
    "echo $BWS_ACCESS_TOKEN",
    "printenv BWS_ACCESS_TOKEN",
    'echo "token is ${MA_TOKEN}"',
    # Redirected and piped in one stage, without the substitution.
    f"{SOPS} >/dev/null | cat",
    # The last character of the token file (printed by accident on 2026-11-29).
    f'echo "file has trailing newline: $(tail -c1 {TOKEN} | od -An -c)"',
    # The whole decrypted file through grep.
    "sops -d ~/blueprint/nix/secrets/claude.yaml | grep -o '^[a-z_]*:'",
    # Newline-separated script.
    f"cd /tmp\nPW=$({SOPS})\necho $PW",
]

ALLOW = [
    # Not secret-related at all.
    "kubectl get pods -A",
    "git log --oneline -3",
    "echo hello",
    "ls -la ~/.config/sops-nix/secrets/bws/",
    "ls -la ~/.config/bws/state",
    "kubectl get secret -n chaptarr",
    "kubectl describe secret x",
    # Exit code / discard.
    f"{SOPS} >/dev/null 2>&1; echo $?",
    f'BWS_ACCESS_TOKEN="$(cat {TOKEN})" bws secret list -o json >/dev/null 2>&1; echo "exit $?"',
    # Length only.
    f'PW=$({SOPS}); [ ${{#PW}} -eq 32 ] || echo "bad length"',
    # Hashes.
    f"tr -d '\\n' < {TOKEN} | sha256sum | cut -d' ' -f1",
    f"a=$(sha256sum < {TOKEN} | cut -d' ' -f1); b=$({SOPS} 2>/dev/null | sha256sum | cut -d' ' -f1); "
    '[ "$a" = "$b" ] && echo match || echo differ',
    "h=$(tr '\\0' '\\n' < /proc/1/environ | sed -n 's/^BWS_ACCESS_TOKEN=//p' | head -1 | tr -d '\\n' | sha256sum | cut -d' ' -f1)",
    "has=$(tr '\\0' '\\n' < /proc/1/environ | grep -c '^BWS_ACCESS_TOKEN=')",
    # Straight into the consuming command.
    f'export BWS_ACCESS_TOKEN="$({SOPS} 2>/dev/null)"\n'
    "MSG=\"$(bws secret get id --output json | jq -r .value)\"\n"
    "BODY=$(jq -cn --arg m \"$MSG\" '{files:{msg:{preview:$m}}}')\n"
    "unset MSG BWS_ACCESS_TOKEN\n"
    "curl -sk -o /dev/null -w 'HTTP %{http_code}\\n' --data-binary @- https://phone:53317/x <<<\"$BODY\"",
    "PW=$(bws secret get id -o json 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)[\"value\"])')\n"
    "python3 -c 'import json,sys;print(json.dumps({\"p\":sys.argv[1]}))' \"$PW\" | "
    "curl -s -o /dev/null -w 'init %{http_code}\\n' -H 'Content-Type: application/json' --data-binary @- https://abs/init",
    "secretspec run --reason 'abs init' -- python3 init.py",
    "bws run -- ./deploy.sh",
    # Value-blind listings.
    "bws secret list --output json | jq -r '.[].key'",
    "bws secret get id --output json | jq '.value | fromjson | keys'",
    "bws secret list -o json 2>/dev/null | python3 -c 'import json,sys;print(\"secrets visible:\",len(json.load(sys.stdin)))'",
    # In-pod expansion inside single quotes is the pod's business.
    "kubectl exec -n chaptarr chaptarr-0 -c chaptarr -- sh -c 'wget -q -O- --header=\"X-Api-Key: $CHAPTARR__AUTH__APIKEY\" http://localhost:8789/api/v1/notification'",
    # A here-doc body is data, not commands.
    "cat > script.sh <<'EOF'\nsops -d secrets.yaml\necho $PASSWORD\nEOF\nchmod +x script.sh",
    # A for-loop's word list is not a command.
    'for d in ~/.config/bws ~/.config/bws/state; do [ -d "$d" ] && ls -la "$d"; done',
    # Comment mentioning a source.
    "# do not run sops -d here\nls",
]


def main() -> int:
    failures = 0
    for cmd in DENY:
        if check(cmd) is None:
            print(f"FAIL (allowed, expected deny): {cmd!r}")
            failures += 1
    for cmd in ALLOW:
        reason = check(cmd)
        if reason is not None:
            print(f"FAIL (denied, expected allow): {cmd!r}\n    {reason[:160]}")
            failures += 1
    total = len(DENY) + len(ALLOW)
    print(f"{total - failures}/{total} passed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
