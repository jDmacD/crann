# Relays Grafana alert webhooks and other events (Home Assistant, patrol
# timers, escalations) into sessions on an OpenCode server through its HTTP
# API. Run by crann.agents.opencode.relay; see relay.ts for the endpoints.
#
#   opencode-relay /path/to/config.json
#
# No runtime dependencies beyond bun, so no bun.nix. The tests in
# relay.test.ts run at build time.
{
  lib,
  bun,
  makeWrapper,
  stdenvNoCC,
}:
stdenvNoCC.mkDerivation {
  pname = "opencode-relay";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./main.ts
      ./relay.ts
      ./relay.test.ts
    ];
  };

  nativeBuildInputs = [
    bun
    makeWrapper
  ];

  dontBuild = true;

  doCheck = true;
  checkPhase = ''
    runHook preCheck
    HOME=$TMPDIR bun test
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/lib/opencode-relay
    cp main.ts relay.ts $out/lib/opencode-relay/
    makeWrapper ${lib.getExe bun} $out/bin/opencode-relay \
      --add-flags "run $out/lib/opencode-relay/main.ts"
    runHook postInstall
  '';

  meta = {
    description = "Relay Grafana alerts and other events into OpenCode sessions";
    mainProgram = "opencode-relay";
    platforms = lib.platforms.unix;
  };
}
