{
  description = "Agent Garrett desktop for Linux";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/1a679097240bd2402722c2ee3340320ee9b770c5";

  outputs = { nixpkgs, ... }:
    let
      platforms = {
        x86_64-linux = {
          cpu = "x86_64";
          sha256 = "689d5aee8687f349fc59fbdbfe5400fe3a8c683f30f7ce9cb135a44d32a46e29";
        };
        aarch64-linux = {
          cpu = "arm64";
          sha256 = "783ad04b4ad473e43f7db7f2a71ff56df25e1ee7cc8ee5cb9fb7c702d959537b";
        };
      };
    in {
      packages = builtins.mapAttrs (system: source:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          payload = pkgs.stdenvNoCC.mkDerivation rec {
            pname = "agent-garrett";
            version = "1.1.72";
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
