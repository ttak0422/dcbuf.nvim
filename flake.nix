{
  description = "dcbuf.nvim: Discord in a Neovim buffer";
  inputs.nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
      eachSystem = nixpkgs.lib.genAttrs systems;
      forSystem = system: nixpkgs.legacyPackages.${system};
    in
    {
      packages = eachSystem (
        system:
        let
          pkgs = forSystem system;
          fs = pkgs.lib.fileset;
          goda = pkgs.vimUtils.buildVimPlugin {
            pname = "goda.vim";
            version = "0.12.0";
            src = builtins.fetchTarball {
              url = "https://api.github.com/repos/Shougo/goda.vim/tarball/dbaf180e128608146ab0e4176860b5f7ed15a90e";
              sha256 = "sha256-O/DGGOWdCVQSFoZ2KH0WYALdYpQ3AUvuwv+UoRkx4Zw=";
            };
          };
          cli = pkgs.buildGoModule {
            pname = "dcbuf";
            version = "0.1.0";
            src = fs.toSource {
              root = ./.;
              fileset = fs.unions [
                ./cmd
                ./core
                ./go.mod
                ./go.sum
              ];
            };
            vendorHash = "sha256-b0faxpuhwvoGvIE2xIYlxao1lQkzOXFPbb93cyfzmjs=";
            subPackages = [ "cmd/dcbuf" ];
            checkPhase = ''
              runHook preCheck
              go test ./...
              go vet ./...
              runHook postCheck
            '';
            env.CGO_ENABLED = "0";
            meta.mainProgram = "dcbuf";
          };
          plugin = pkgs.vimUtils.buildVimPlugin {
            pname = "dcbuf.nvim";
            dependencies = [ goda ];
            version = "0.1.0";
            src = fs.toSource {
              root = ./.;
              fileset = fs.unions [
                ./autoload
                ./lua
                ./plugin
                ./LICENSE
              ];
            };
            postPatch = ''
              substituteInPlace autoload/dcbuf.vim \
                --replace-fail "return 'dcbuf'" "return '${cli}/bin/dcbuf'"
            '';
          };
        in
        {
          default = plugin;
          dcbuf = plugin;
          dcbuf-cli = cli;
        }
      );
      checks = eachSystem (
        system:
        let
          pkgs = forSystem system;
        in
        {
          inherit (self.packages.${system}) dcbuf-cli;
          neovim = pkgs.runCommand "dcbuf-neovim-tests" { nativeBuildInputs = [ pkgs.neovim ]; } ''
            export HOME="$TMPDIR/home"
            mkdir -p "$HOME"
            cd ${self}
            nvim --headless -u NONE -n -i NONE -l tests/headless.lua
            touch "$out"
          '';
          lint =
            pkgs.runCommand "dcbuf-lint"
              {
                nativeBuildInputs = [
                  pkgs.go
                  pkgs.nixfmt
                  pkgs.stylua
                ];
              }
              ''
                cd ${self}
                test -z "$(gofmt -l cmd core)"
                nixfmt --check flake.nix
                stylua --check lua plugin tests
                touch "$out"
              '';
        }
      );
    };
}
