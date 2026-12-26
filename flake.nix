{
  description = "agent: the harness for Hubert's assistant, in Guile";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in {
      devShells = forAll (pkgs: {
        default = pkgs.mkShell {
          # Guile's setup hook puts guile-gnutls and guile-json on
          # GUILE_LOAD_PATH and GUILE_LOAD_COMPILED_PATH.
          nativeBuildInputs = [ pkgs.guile pkgs.pkg-config ];
          buildInputs = [ pkgs.guile pkgs.guile-gnutls pkgs.guile-json ];
        };
      });
    };
}
