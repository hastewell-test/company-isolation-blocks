# The places that rely on a fixed version

The blocks name one exact version of one part of another maker: the public image `docker:29.10.2-dind-rootless`, by the digest in `machine/machine.sh` and `tests/helpers.bash`. At the places below, the code relies on what this version does, also where its maker did not write it down. No code guards against another behavior. Whoever moves the version checks each place; each place has a test that fails when the new version behaves differently.

This list changes in the same change as the code.

| Place | What the code relies on | Where in the code | Its test |
| --- | --- | --- | --- |
| The path of `rootlesskit` | The image has `rootlesskit` at `/usr/local/bin/rootlesskit` and nothing at `/usr/bin/rootlesskit`, so the start program moves it. | `machine/start.sh`, step 2 | "the image: rootlesskit lies where the start program moves it from" in `tests/machine.bats` |
| The start script of the image | `dockerd-entrypoint.sh`, called with `dockerd` as its first argument, adds no listener on the network, starts `rootlesskit` with `--disable-host-loopback`, takes the network driver from `DOCKERD_ROOTLESS_ROOTLESSKIT_NET`, and adds the words of `DOCKERD_ROOTLESS_ROOTLESSKIT_FLAGS`. | `machine/start.sh`, step 8 | "the image: its start script closes the host loopback, takes the two settings, and listens on no network port" in `tests/machine.bats` |
| The settings of the Docker of the user | The Docker of the image reads `daemon.json` from `~/.config/docker/` of its user. | `machine/start.sh`, step 7 | "the image: its Docker reads the settings file of its user and runs with the embedded containerd" in `tests/machine.bats` |
| The image caches | The Docker of the image, with its containerd image store, reads `hosts.toml` from `~/.config/docker/certs.d/REGISTRY/` of its user. | `machine/start.sh`, step 7 | "the Docker of a machine gets its images through an image cache" in `tests/machine.bats` |
| The embedded containerd | The image holds no program `containerd`, so its Docker runs a containerd that is built into it. Docker calls this mode experimental. | The whole machine | "the image: its Docker reads the settings file of its user and runs with the embedded containerd" in `tests/machine.bats` |
| The firewall programs for a Docker inside | The image holds `xtables-nft-multi` in `/usr/sbin`, its libraries in `/lib` and `/usr/lib`, and the loader of musl at `/lib/ld-musl-ARCHITECTURE.so.1`. | `machine/docker-for-a-container/xtables` | "the image: its firewall programs run in any dev container through the helper" in `tests/machine.bats` |
| The programs of Docker for a Docker inside | The programs in `/usr/local/bin` of the image run in any Linux container, so a Docker inside a container of the machine can use them. | The README, "A Docker inside a container of the machine" | "Claude's own Docker runs in a dev container and a memory limit holds" in `tests/machine.bats` |
