# kubernetes-mcp-server (github.com/containers/kubernetes-mcp-server): an MCP
# server that talks to the Kubernetes API directly, no kubectl. Not in nixpkgs,
# so built from source here. Settings are TOML only (`--config <file>`).
{
  lib,
  buildGoModule,
  fetchFromGitHub,
  versionCheckHook,
}:
let
  version = "0.2.0";
in
buildGoModule {
  pname = "kubernetes-mcp-server";
  inherit version;

  src = fetchFromGitHub {
    owner = "containers";
    repo = "kubernetes-mcp-server";
    tag = "v${version}";
    hash = "sha256-e2foz4Gx2kQIvK3hnn0Fn9kOZBwpHnm6kUR6ycGhOiM=";
  };

  vendorHash = "sha256-Ati8jQsSGcyeLQYItrO8tgAcv7HZoKVglJ/m8vSRK/8=";

  subPackages = [ "cmd/kubernetes-mcp-server" ];

  env.CGO_ENABLED = 0;

  # Upstream's Makefile ldflags, minus the commit hash and build time, which
  # a source tarball doesn't have. Versions are reported as vX.Y.Z.
  ldflags = [
    "-s"
    "-w"
    "-X github.com/containers/kubernetes-mcp-server/pkg/version.Version=v${version}"
  ];

  # Expects the unstamped 0.0.0; versionCheckHook checks the real version.
  checkFlags = [ "-skip=^Example_version$" ];

  nativeInstallCheckInputs = [ versionCheckHook ];
  doInstallCheck = true;

  meta = {
    description = "Model Context Protocol server for Kubernetes and OpenShift";
    homepage = "https://github.com/containers/kubernetes-mcp-server";
    changelog = "https://github.com/containers/kubernetes-mcp-server/releases/tag/v${version}";
    license = lib.licenses.asl20;
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
    mainProgram = "kubernetes-mcp-server";
  };
}
