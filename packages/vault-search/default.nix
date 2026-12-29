# Read-only hybrid search (BM25 plus Ollama embeddings) of a claude-obsidian
# vault: a stdio MCP server and its indexer. Wired up by
# crann.vault-sync.search; see vault_search.py.
#
# Python standard library only. The tests run at build time against the
# plugin's real scripts, with Ollama faked.
{
  lib,
  makeWrapper,
  openssl,
  python311,
  stdenvNoCC,
  claudeObsidianSrc,
}:
stdenvNoCC.mkDerivation {
  pname = "vault-search";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./vault_search.py
      ./test_vault_search.py
    ];
  };

  nativeBuildInputs = [
    makeWrapper
    python311
  ];

  dontBuild = true;

  installPhase = ''
    runHook preInstall
    install -Dm644 vault_search.py $out/share/vault-search/vault_search.py
    makeWrapper ${lib.getExe python311} $out/bin/vault-search \
      --add-flags "-I -B -X utf8 $out/share/vault-search/vault_search.py"
    runHook postInstall
  '';

  doInstallCheck = true;
  # For the TLS tests' throwaway certificate.
  nativeInstallCheckInputs = [ openssl ];
  installCheckPhase = ''
    runHook preInstallCheck
    CLAUDE_OBSIDIAN_SRC=${claudeObsidianSrc} HOME=$TMPDIR python3 -B -m unittest -v test_vault_search
    $out/bin/vault-search --help >/dev/null
    runHook postInstallCheck
  '';

  meta = {
    description = "Read-only hybrid search of a claude-obsidian vault over MCP";
    license = lib.licenses.mit;
    mainProgram = "vault-search";
    platforms = lib.platforms.unix;
  };
}
