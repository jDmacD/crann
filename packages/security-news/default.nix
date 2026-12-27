# Matches security news (a Miniflux category, CISA's KEV list and GitHub
# repository advisories) against the running container images and configured
# products; see news.ts. Run by crann.security-news.
#
#   security-news /path/to/config.json
#
# No runtime dependencies beyond bun (kubectl's path is in the config), so no
# bun.nix. The tests in news.test.ts run at build time.
{
  lib,
  bun,
  makeWrapper,
  stdenvNoCC,
}:
stdenvNoCC.mkDerivation {
  pname = "security-news";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./main.ts
      ./news.ts
      ./github.ts
      ./versions.ts
      ./news.test.ts
      ./github.test.ts
      ./versions.test.ts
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
    mkdir -p $out/lib/security-news
    cp main.ts news.ts github.ts versions.ts $out/lib/security-news/
    makeWrapper ${lib.getExe bun} $out/bin/security-news \
      --add-flags "run $out/lib/security-news/main.ts"
    runHook postInstall
  '';

  meta = {
    description = "Match security news against what is running";
    mainProgram = "security-news";
    platforms = lib.platforms.unix;
  };
}
