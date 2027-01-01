# company-isolation-blocks

This repository holds the shared building blocks that isolate a runner or Claude from the computer it runs on. There are two blocks:

- **The machine** (`machine/`): one container on the Docker of a computer that holds a Docker without root rights. What runs inside it cannot reach the computer, also as root and also in a container with full rights.
- **The network rule** (`network-rule/`): it closes the network around a machine. The internet stays open, and the caller names the few addresses of the computer and its network that stay open as well.

## What the computer needs

- Linux with control groups of version 2.
- A Docker that may start a container with full rights (`--privileged`).
- The device `/dev/net/tun`.
- The public image `docker:29.10.2-dind-rootless`, which the machine pulls by its digest.

## Start and end a machine

```sh
machine/machine.sh start NAME [OPTION]...
machine/machine.sh end NAME
machine/machine.sh list
```

`start` prints the name when the Docker inside is ready. `end` stops everything inside and removes the machine. `list` shows every machine on this Docker, also one that a broken start or run left behind.

The Docker inside a machine is reached with:

```sh
docker exec -e DOCKER_HOST=unix:///run/user/1000/docker.sock NAME docker ...
```

| Option | What it does |
| --- | --- |
| `--data FOLDER` | The data of the Docker inside lies in `FOLDER` of the computer, so that the next machine finds it. |
| `--disk FILE` | The data of the Docker inside lies in the file system inside `FILE`. The file must hold a file system, such as one made by `mkfs.ext4`. |
| `--hand FROM:TO[:ro]` | Hands the folder `FROM` of the computer into the machine at `TO`, read-only with `:ro`. |
| `--hide TO` | Hides the folder `TO` inside the machine behind an empty one. |
| `--open PROTOCOL:PORT@ADDRESS` | Leaves one address and port of the computer or its network open, such as `tcp:3128@10.1.0.4`. |
| `--close ADDRESS[/PREFIX]` | Closes one more address or network, such as an address of the computer that the rule cannot learn by itself. |
| `--cache REGISTRY=ADDRESS` | The Docker inside gets the images of `REGISTRY` through the image cache at `ADDRESS`, such as `docker.io=http://10.1.0.4:5000`. Name the cache as an opening too. |
| `--range COUNT` | Gives the machine `COUNT` more user numbers, so that a machine can run inside it. |
| `--cgroup PATH` | For a machine inside another machine: its control group, below the part that the outer machine names in `/run/machine-cgroup-parent`. |

A hide or a read-only folder holds only when it is given here, at the start of the machine.

An opening must not lie in `100.64.0.0/10`, because the networks inside the machine use that range. The start stops with a reason when it does.

## A Docker inside a container of the machine

A container of the machine can run a Docker of its own, such as a dev container for Claude. It needs only a shell at `/bin/sh`. Start it in the Docker of the machine with full rights, the control groups of the machine, and the programs of the machine image, read-only:

```sh
docker run -d --privileged --cgroupns=host \
  --mount type=volume,src=NAME-data,dst=/var/lib/docker --tmpfs /run/machine:exec \
  -v /usr/local/bin:/opt/machine/bin:ro -v /lib:/opt/machine/lib:ro \
  -v /usr/lib:/opt/machine/usr/lib:ro -v /usr/sbin:/opt/machine/usr/sbin:ro \
  -v /opt/company-isolation/docker-for-a-container:/opt/machine/shim:ro \
  IMAGE sleep infinity
```

Then start its Docker inside it, as its root:

```sh
PATH=/opt/machine/bin:/opt/machine/shim dockerd \
  --pidfile /run/machine/docker.pid --exec-root /run/machine/docker \
  --cgroup-parent=PARENT --bip 100.96.1.1/24 --default-address-pool base=100.96.16.0/20,size=24
```

`PARENT` is the content of `/run/machine-cgroup-parent` in the machine. The networks of this Docker must lie in `100.64.0.0/10` too, outside the ranges of the machine itself (`100.64.0.0/16`), so that they hide no opening.

## The network rule on its own

The rule also runs without a machine, as root of the network namespace that it closes:

```sh
network-rule/rule.sh [--open PROTOCOL:PORT@ADDRESS]... [--close ADDRESS[/PREFIX]]...
```

## More

- [How the blocks work](docs/how-it-works.md)
- [The places that rely on a fixed version](docs/fixed-versions.md)

## Tests

The tests use [Bats](https://github.com/bats-core/bats-core) and need a Linux computer whose Docker may start containers with full rights, and `sudo`. The workflow `tests` runs them on runners of GitHub on every push.

```sh
bats tests
```
