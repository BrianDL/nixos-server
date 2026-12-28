{
  description = "Headless NixOS server (Xen HVM guest) with NetBird and podman services in NixOS containers";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/ac62194c3917d5f474c1a844b6fd6da2db95077d";
  };

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      oci = import ./lib/oci.nix { inherit pkgs; };

      mkHost =
        extraModules:
        nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = { inherit self; };
          modules = [ ./hosts/server/default.nix ] ++ extraModules;
        };
    in
    {
      nixosConfigurations = {
        # Step 1: headless host + NetBird only (no services yet).
        server-base = mkHost [ ];

        # Same as server-base but with a temporary root password ("nixos") for
        # the first install/console fallback. Use this for nixos-install, then
        # switch to `server-base` to remove the password.
        server-base-bootstrap = mkHost [
          ({ ... }: { users.users.root.initialPassword = "nixos"; })
        ];

        # Step 2+: host + Forgejo (and any further service modules).
        server = mkHost [ ./services/forgejo.nix ];
      };

      # `nix build .#server` / `nix build .#server-base` build the full system closure.
      packages.${system} = {
        server = self.nixosConfigurations.server.config.system.build.toplevel;
        server-base = self.nixosConfigurations.server-base.config.system.build.toplevel;

        # Example nix-built OCI image (see lib/oci.nix and README "nix-built images").
        example-oci-image = oci.mkOciImage {
          name = "example";
          tag = "latest";
          contents = [
            pkgs.curl
            pkgs.bash
            pkgs.coreutils
          ];
          config.Entrypoint = [ "/bin/bash" ];
        };
      };

      # Helpers for services.server.<name>.imageFile/imageStream (dockerTools
      # based, no extra flake inputs).
      lib.${system} = {
        mkOciImage = oci.mkOciImage;
        mkOciImageStream = oci.mkOciImageStream;
      };

      formatter.${system} = pkgs.nixfmt-rfc-style;
    };
}
