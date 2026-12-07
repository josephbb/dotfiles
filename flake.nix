{
  description = "Joseph's macOS and Ubuntu dotfiles";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

    nix-darwin.url = "github:nix-darwin/nix-darwin/master";
    nix-darwin.inputs.nixpkgs.follows = "nixpkgs";

    home-manager.url = "github:nix-community/home-manager";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";

    agenix.url = "github:ryantm/agenix";
    agenix.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    {
      self,
      nixpkgs,
      nix-darwin,
      home-manager,
      agenix,
      ...
    }:
    let
      system = "aarch64-darwin";
      username = "jbakcoleman";

      # One directory under hosts/<name>/ → darwinConfigurations.<name>
      mkDarwin =
        hostName:
        let
          hostPath = ./hosts + "/${hostName}";
          features = builtins.fromTOML (builtins.readFile (hostPath + "/features.toml"));
        in
        nix-darwin.lib.darwinSystem {
          inherit system;
          specialArgs = { inherit username features; };
          modules = [
            hostPath
            home-manager.darwinModules.home-manager
            {
              home-manager.useGlobalPkgs = true;
              home-manager.useUserPackages = true;
              home-manager.sharedModules = [ agenix.homeManagerModules.default ];
              # Back up preexisting dotfiles instead of failing the switch.
              home-manager.backupFileExtension = "backup";
              home-manager.extraSpecialArgs = {
                inherit username features agenix;
              };
              home-manager.users.${username} = import ./home;
            }
          ];
        };
    in
    {
      darwinConfigurations = {
        macbook = mkDarwin "macbook";
        JoesMacbookAir = mkDarwin "JoesMacbookAir";
      };

      homeConfigurations.ubuntu-server = home-manager.lib.homeManagerConfiguration {
        pkgs = nixpkgs.legacyPackages.x86_64-linux;
        extraSpecialArgs = { inherit agenix; };
        modules = [
          agenix.homeManagerModules.default
          ./hosts/ubuntu-server/home.nix
        ];
      };

      # Project starters: nix flake new -t ~/dotfiles#<name> ~/Projects/...
      templates = {
        scratch = {
          path = ./templates/scratch;
          description = "Light reproducible Python sandbox (blog / quick analysis)";
        };
        bayes = {
          path = ./templates/bayes;
          description = "Python + uv + PyMC / ArviZ Bayesian analysis";
        };
        openalex = {
          path = ./templates/openalex;
          description = "OpenAlex harvest → Parquet datasets under ~/Datasets";
        };
        r = {
          path = ./templates/r;
          description = "R + renv + Quarto stub";
        };
        latex = {
          path = ./templates/latex;
          description = "Academic job cycle (CV sync, statements, per-uni letters + status)";
        };
        default = self.templates.scratch;
      };

      # Convenience: nix fmt
      formatter.${system} = nixpkgs.legacyPackages.${system}.nixfmt;
    };
}
