{ pkgs }:
{
  # Build an OCI/docker image from nixpkgs using dockerTools.
  # The result is a tarball that the service module loads with `podman load`
  # (see modules/service.nix: services.<name>.imageDrv).
  mkOciImage =
    {
      name,
      tag ? "latest",
      config ? { },
      contents ? [ ],
      maxLayers ? 50,
      extraCommands ? "",
    }:
    pkgs.dockerTools.buildLayeredImage {
      inherit
        name
        tag
        config
        contents
        maxLayers
        extraCommands
        ;
    };
}
