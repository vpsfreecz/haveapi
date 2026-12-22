{
  description = "Development shells for HaveAPI";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { nixpkgs, ... }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      forAllSystems = nixpkgs.lib.genAttrs systems;
    in
    {
      checks = forAllSystems (system:
        let
          pkgs = import nixpkgs { inherit system; };
          prettier = pkgs.callPackage ./utils/prettier.nix { };
        in
        {
          python-ruff-parity = import ./utils/check-ruff.nix { inherit pkgs; };
          prettier-parity = import ./utils/check-prettier.nix { inherit pkgs prettier; };
        });

      devShells = forAllSystems (system:
        let
          pkgs = import nixpkgs { inherit system; };
          prettier = pkgs.callPackage ./utils/prettier.nix { };

          promptHook = label: ''
            export HAVEAPI_DEV_SHELL="${label}"
            _haveapi_prompt="[${label}]"

            case "''${PS1:-}" in
              *"''${_haveapi_prompt}"*) ;;
              *)
                if [ -n "''${ZSH_VERSION:-}" ]; then
                  PS1="%F{cyan}''${_haveapi_prompt}%f ''${PS1:-}"
                elif [ -n "''${BASH_VERSION:-}" ]; then
                  PS1="\[\033[36m\]''${_haveapi_prompt}\[\033[0m\] ''${PS1:-}"
                else
                  PS1="''${_haveapi_prompt} ''${PS1:-}"
                fi
                export PS1
                ;;
            esac

            unset _haveapi_prompt
          '';

          repoRootHook = ''
            HAVEAPI_REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
            export HAVEAPI_REPO_ROOT
          '';

          rubyShell =
            {
              name,
              label,
              componentDir,
              gemHome,
              ruby ? pkgs.ruby_3_4,
              packages ? [ ],
              pathSuffix ? "bin",
              installBundler ? "gem install bundler",
              bundleInstall ? "bundle install",
              afterInstall ? "",
              isolateGems ? false,
            }:
            pkgs.mkShell {
              inherit name;

              packages = [
                ruby
                pkgs.git
                pkgs.openssl
              ] ++ packages;

              shellHook = ''
                ${promptHook label}
                ${repoRootHook}
                export GEM_HOME="${gemHome}"
                ${pkgs.lib.optionalString isolateGems ''export GEM_PATH="$GEM_HOME:$(ruby -e 'puts Gem.default_dir')"''}
                export BUNDLE_GEMFILE="$HAVEAPI_REPO_ROOT/${componentDir}/Gemfile"
                export PATH="$GEM_HOME/${pathSuffix}:$PATH"
                (cd "$HAVEAPI_REPO_ROOT/${componentDir}" && ${installBundler} && ${bundleInstall})
                ${afterInstall}
              '';
            };
        in
        {
          default = pkgs.mkShell {
            name = "haveapi";

            packages = with pkgs; [
              git
              gnumake
              gh
              go
              nodejs_24
              prettier
              openssh
              php83
              php83Packages.composer
              php83Packages.php-cs-fixer
              ruby_3_4
              python311
              uv
              ruff
              cargo
              rustc
              rustfmt
              clippy
              pkg-config
              openssl
              libffi
            ];

            shellHook = ''
              ${promptHook "haveapi"}
              ${repoRootHook}
              export GEM_HOME="$HAVEAPI_REPO_ROOT/.gems"
              export PATH="$GEM_HOME/bin:$PATH"
              export RUBOCOP_CACHE_ROOT="$HAVEAPI_REPO_ROOT/.rubocop_cache"
              export HAVEAPI_RUFF="${pkgs.ruff}/bin/ruff"
              # Publishing only needs packaged tools and Ruby's standard library.
              # Do not install dependencies while registry credentials are present.
              if [ "''${HAVEAPI_RELEASE_TOOLS_ONLY:-0}" != 1 ]; then
                gem install --no-document bundler

                # prism's native extension reads headers from the local gem home.
                (cd "$HAVEAPI_REPO_ROOT" && NIX_ENFORCE_PURITY=0 bundle install)
              fi
            '';
          };

          server-ruby = rubyShell {
            name = "haveapi";
            label = "haveapi:server-ruby";
            componentDir = "servers/ruby";
            gemHome = "$HAVEAPI_REPO_ROOT/.gems";
            packages = [
              pkgs.nodejs
              pkgs.php83
            ];
          };

          client-ruby = rubyShell {
            name = "haveapi-client";
            label = "haveapi:client-ruby";
            componentDir = "clients/ruby";
            gemHome = "$HAVEAPI_REPO_ROOT/.gems";
          };

          client-js = pkgs.mkShell {
            name = "haveapi-client-js";

            packages = [
              pkgs.nodejs
              prettier
            ];

            shellHook = ''
              ${promptHook "haveapi:client-js"}
              ${repoRootHook}
            '';
          };

          client-python = pkgs.mkShell {
            name = "haveapi-client-python";
            packages = [ pkgs.git pkgs.python311 pkgs.uv pkgs.ruby_3_4 pkgs.ruff ];
            shellHook = ''
              ${promptHook "haveapi:client-python"}
              ${repoRootHook}
              export GEM_HOME="$HAVEAPI_REPO_ROOT/.gems"
              export PATH="$GEM_HOME/bin:$PATH"
              export UV_PYTHON="${pkgs.python311}/bin/python3.11"
              export HAVEAPI_RUFF="${pkgs.ruff}/bin/ruff"
            '';
          };

          client-go = rubyShell {
            name = "haveapi-go-client";
            label = "haveapi:client-go";
            componentDir = "clients/go";
            gemHome = "$HAVEAPI_REPO_ROOT/clients/go/.gems";
            packages = [
              pkgs.go
              pkgs.gotools
            ];
            bundleInstall = "bundler install";
            afterInstall = "export RUBYOPT=-rbundler/setup";
          };

          client-rust = rubyShell {
            name = "haveapi-rust-client";
            label = "haveapi:client-rust";
            componentDir = "clients/rust";
            gemHome = "$HAVEAPI_REPO_ROOT/clients/rust/.gems";
            isolateGems = true;
            packages = with pkgs; [ cargo rustc rustfmt clippy gnumake pkg-config openssl libffi ];
            installBundler = "gem install --no-document bundler";
            afterInstall = ''
              export RUBOCOP_CACHE_ROOT="$HAVEAPI_REPO_ROOT/.rubocop_cache"
            '';
          };

          example-ruby-activerecord-auth = rubyShell {
            name = "haveapi-example-servers-ruby";
            label = "haveapi:example-ruby-activerecord-auth";
            componentDir = "examples/servers/ruby/activerecord_auth";
            gemHome = "$HAVEAPI_REPO_ROOT/.gems";
            packages = [
              pkgs.sqlite
            ];
          };
        });
    };
}
