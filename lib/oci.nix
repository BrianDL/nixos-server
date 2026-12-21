{ pkgs }:
{
  # Build an OCI/docker image tarball from nixpkgs using dockerTools.
  # The result is a docker-archive tarball that the service module loads with
  # `podman load -i` (services.server.<name>.imageFile).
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

  # Streaming variant: executable that writes the image tar to stdout, loaded
  # with `<imageStream> | podman load` (services.server.<name>.imageStream).
  # Avoids storing a tarball in the Nix store; only layers are stored.
  mkOciImageStream =
    {
      name,
      tag ? "latest",
      config ? { },
      contents ? [ ],
      maxLayers ? 50,
      extraCommands ? "",
    }:
    pkgs.dockerTools.streamLayeredImage {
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
