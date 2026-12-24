{
  description = "Agent Garrett desktop for Linux";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/1a679097240bd2402722c2ee3340320ee9b770c5";

  outputs = { nixpkgs, ... }:
    let
      platforms = {
        x86_64-linux = {
          cpu = "x86_64";
          sha256 = "8b318bb796a4f8664887dac59bc458edf86ae6acceeadd918e0e78e39a3de84e";
        };
        aarch64-linux = {
          cpu = "arm64";
          sha256 = "3e643106375918b4a9f1f69d1e78f268ab297d13695572e78f77f2854485ddac";
        };
      };
    in {
      packages = builtins.mapAttrs (system: source:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          payload = pkgs.stdenvNoCC.mkDerivation rec {
            pname = "agent-garrett";
            version = "1.1.68";
            src = pkgs.fetchurl {
              url = "https://github.com/gary23w/agent-garrett/releases/download/v${version}/agent-garrett-${version}-linux-${source.cpu}.tar.gz";
              inherit (source) sha256;
            };
            # Keep the Zig executable byte-for-byte intact. Rewriting its dynamic
            # interpreter with patchelf breaks startup on both architectures.
            dontFixup = true;
            installPhase = ''
              mkdir -p $out
              cp -r bin lib share $out/
            '';
          };
          package = pkgs.buildFHSEnv {
            pname = "agent-garrett";
            version = payload.version;
            runScript = "${payload}/bin/agent-garrett";
            targetPkgs = p: with p; [
              coreutils xdg-utils stdenv.cc.cc.lib libGL libx11 libxcursor libxrandr
              libxi libxinerama libxext libxfixes libxrender libxkbcommon libxxf86vm
            ];
            extraInstallCommands = ''
              ln -s ${payload}/share "$out/share"
            '';
            meta = {
              description = "Desktop AI assistant for local tasks and hosted chat";
              homepage = "https://agent.garrettstimpson.ca/";
              license = pkgs.lib.licenses.mit;
              mainProgram = "agent-garrett";
              platforms = builtins.attrNames platforms;
            };
          };
        in {
          default = package;
          agent-garrett = package;
        }
      ) platforms;
    };
}
