{
  description = "agent: the harness for Hubert's assistant, in Guile";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      libs = pkgs: [ pkgs.guile-gnutls pkgs.guile-gcrypt pkgs.guile-json ];
      jobTools = pkgs: with pkgs; [ bash coreutils git gnugrep gnumake guile bubblewrap nix ];
    in {
      # `nix run .` (or `nix run . -- --serve`) runs bin/agent with its
      # Guile libraries.
      packages = forAll (pkgs: {
        default = pkgs.stdenvNoCC.mkDerivation {
          pname = "agent";
          version = "0.1";
          src = ./.;
          dontBuild = true;
          installPhase = ''
            mkdir -p $out/share/agent $out/bin
            cp -r agent bin hubert $out/share/agent/
            cat > $out/bin/agent <<EOF
            #!${pkgs.runtimeShell}
            export GUILE_LOAD_PATH="${pkgs.lib.concatMapStringsSep ":" (p: "${p}/share/guile/site/3.0") (libs pkgs)}"
            export GUILE_LOAD_COMPILED_PATH="${pkgs.lib.concatMapStringsSep ":" (p: "${p}/lib/guile/3.0/site-ccache") (libs pkgs)}"
            export AGENT_JOB_PATH="${pkgs.lib.makeBinPath (jobTools pkgs)}"
            export PATH="${pkgs.libsecret}/bin:${pkgs.passage}/bin:${pkgs.git}/bin:${pkgs.sqlite}/bin:${pkgs.bubblewrap}/bin:${pkgs.coreutils}/bin:\$PATH"
            exec ${pkgs.guile}/bin/guile --no-auto-compile -e main -s $out/share/agent/bin/agent "\$@"
            EOF
            chmod +x $out/bin/agent
          '';
          meta.mainProgram = "agent";
        };
      });

      devShells = forAll (pkgs: {
        default = pkgs.mkShell {
          # Guile's setup hook puts guile-gnutls and guile-json on
          # GUILE_LOAD_PATH and GUILE_LOAD_COMPILED_PATH.
          AGENT_JOB_PATH = pkgs.lib.makeBinPath (jobTools pkgs);
          nativeBuildInputs = (jobTools pkgs) ++ [ pkgs.pkg-config pkgs.libsecret pkgs.sqlite ];
          buildInputs = [ pkgs.guile ] ++ libs pkgs;
        };
      });
    };
}
