# Claude Code PreToolUse hook that denies Bash commands which could print a
# secret (sops -d, bws secret get/list, secretspec get, decrypted secret files,
# /proc/<pid>/environ, kubectl secret output) into the transcript. Wired up by
# crann.ai-utils.secretGuard; see secret_guard.py for the rules.
#
#   secret-guard --check 'T=$(sops -d f.yaml 2>&1 >/dev/null | head -2); echo "$T"'
#
# The allow/deny table in test_secret_guard.py runs at build time.
{
  lib,
  python3,
  stdenvNoCC,
}:
stdenvNoCC.mkDerivation {
  pname = "secret-guard";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./secret_guard.py
      ./test_secret_guard.py
    ];
  };

  nativeBuildInputs = [ python3 ];
  buildInputs = [ python3 ];

  dontBuild = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 secret_guard.py $out/bin/secret-guard
    patchShebangs $out/bin/secret-guard
    runHook postInstall
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    python3 test_secret_guard.py
    echo '{"tool_name":"Bash","tool_input":{"command":"cat /run/secrets/x"}}' \
      | $out/bin/secret-guard | grep -q '"permissionDecision": "deny"'
    echo '{"tool_name":"Bash","tool_input":{"command":"ls"}}' \
      | $out/bin/secret-guard | (! grep -q .)
    runHook postInstallCheck
  '';

  meta = {
    description = "Claude Code hook that blocks Bash commands which could print a secret";
    license = lib.licenses.mit;
    mainProgram = "secret-guard";
    platforms = lib.platforms.all;
  };
}
