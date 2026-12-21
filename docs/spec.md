# nixos server design

- the box will be a nixos hvm on a xen server

- the box will be connected to netbird installed at host level

- we will be running several services

- each service should be a podman container inside a nixos container

- nixos should be headless, no desktop environment installed
- if necessary, build a podman image with the required software using a nix derivation. The machine should be stateless

- The only user should be named user, and all the files including a service.env file for each service should live at /home/user/service_name/
- the mounted paths inside the container of the service should be mapped exactly to the path inside the service folder, ie: /etc/data → /home/user/service_name/etc/data

- the services will be

    - forgejo server (we will start with this only and add the other along the way)

    - wmill worker

    - beeper server

    - t3 server


# creating it
0- create a nixos hvm, I will do this

1- create the config file for a headless deployment with netbird installed

2- update the config to include the forgejo service

3- continue adding the other services one by one
