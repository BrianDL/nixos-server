{ lib }:
let
  inherit (lib) optionalString;
in
rec {
  serviceDir = name: "/home/user/${name}";

  # mounts :: [ "/data" | { path = "/etc/data"; readOnly = true; } ]
  mountPath = m: if builtins.isString m then m else m.path;
  mountReadOnly = m: if builtins.isString m then false else (m.readOnly or false);

  # Podman -v flags: /home/user/<svc>/P:P[:ro]
  # Exact path mirror rule: container path P -> /home/user/<svc>P
  toVolumes =
    name: mounts:
    map (
      m:
      let
        p = mountPath m;
      in
      "${serviceDir name}${p}:${p}${optionalString (mountReadOnly m) ":ro"}"
    ) mounts;

  # tmpfiles entries: create host directories with the exact path mirror.
  toTmpfiles =
    name: user: group: mounts:
    map (
      m:
      let
        p = mountPath m;
      in
      "d ${serviceDir name}${p} 0750 ${user} ${group} -"
    ) mounts;
}
