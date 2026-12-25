# Token accounting from OpenCode's database: Telegraf's exporter
# (crann.telegraf-host.opencodeUsage) and the relay's crew_usage report
# (crann.agents.opencode.relay.usage); see opencode_usage.py.
#
# Python standard library only. The tests run at build time on synthetic
# databases.
{
  lib,
  makeWrapper,
  python3,
  stdenvNoCC,
}:
stdenvNoCC.mkDerivation {
  pname = "opencode-usage";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./opencode_usage.py
      ./prices.json
      ./test_opencode_usage.py
    ];
  };

  nativeBuildInputs = [
    makeWrapper
    python3
  ];

  dontBuild = true;

  # -I: it runs under sudo for Telegraf, so no PYTHON* variables or user
  # site-packages.
  installPhase = ''
    runHook preInstall
    install -Dm644 opencode_usage.py $out/share/opencode-usage/opencode_usage.py
    install -Dm644 prices.json $out/share/opencode-usage/prices.json
    makeWrapper ${lib.getExe python3} $out/bin/opencode-usage \
      --add-flags "-I -B -X utf8 $out/share/opencode-usage/opencode_usage.py"
    runHook postInstall
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    HOME=$TMPDIR python3 -B -m unittest -v test_opencode_usage
    $out/bin/opencode-usage --help >/dev/null
    runHook postInstallCheck
  '';

  meta = {
    description = "Token accounting from OpenCode's database for Telegraf and the bridge";
    mainProgram = "opencode-usage";
    platforms = lib.platforms.unix;
  };
}
