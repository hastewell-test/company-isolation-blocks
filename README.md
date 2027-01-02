# company-isolation-blocks

This repository holds the shared building blocks that isolate a runner or Claude from the computer it runs on. There are two blocks:

- **The machine** (`machine/`): one container on the Docker of a computer that holds a Docker without root rights. What runs inside it cannot reach the computer, also as root and also in a container with full rights.
- **The network rule** (`network-rule/`): it closes the network around a machine. The internet stays open, and the caller names the few addresses of the computer and its network that stay open as well. One thing of the local network is open without being named: questions about names on port 53 of the name server that the computer uses, which is often the router.

## What the computer needs

- Linux with control groups of version 2.
- A Docker that may start a container with full rights (`--privileged`).
- The device `/dev/net/tun`, open for every user.
- A place behind NAT, where the computer has only private addresses, or a public address that stays the same. When a public address of the computer changes, a running machine does not close the new one. End the machine then and start a new one.
- The public image `docker:29.10.2-dind-rootless`, which the machine pulls by its digest.

## Start and end a machine

```sh
machine/machine.sh start NAME [OPTION]...
machine/machine.sh end NAME
machine/machine.sh list
```

`start` prints the name when the Docker inside is ready. `end` stops everything inside and removes the machine. `list` shows every machine on this Docker, also one that a broken start or run left behind. A machine runs only once: when it has stopped, for example because the computer was switched off, end it and start a new one. What must stay is kept with `--data`.

The Docker inside a machine is reached with:

```sh
docker exec -e DOCKER_HOST=unix:///run/user/1000/docker.sock NAME docker ...
```

| Option | What it does |
| --- | --- |
| `--data FOLDER` | The data of the Docker inside lies in `FOLDER` of the computer, so that the next machine finds it. `FOLDER` must lie on a file system of Linux. A folder of Windows, as Docker Desktop shows it, does not work. |
| `--hand FROM:TO[:ro]` | Hands the folder `FROM` of the computer into the machine at `TO`, read-only with `:ro`. |
| `--hide TO` | Hides the folder `TO` inside the machine behind an empty one. |
| `--open PROTOCOL:PORT@ADDRESS` | Leaves one address and port of the computer or its network open, such as `tcp:3128@10.1.0.4`. |
| `--close ADDRESS[/PREFIX]` | Closes one more address or network. At its start, a machine closes every address that the computer has at that moment and every network in its main route table that it reaches on one link without a gateway, except through a VPN. Name here what is not among them, such as the public address of a router in front of the computer, or a public network in another route table or over two links. The computer is the place whose network the Docker uses. With Docker Desktop it is the Linux machine of Docker Desktop, and with a Docker in a container it is that container. So name the addresses of Windows or macOS that are not private too. |
| `--cache REGISTRY=ADDRESS` | The Docker inside gets the images of `REGISTRY` through the image cache at `ADDRESS`, such as `docker.io=http://10.1.0.4:5000`. Name the cache as an opening too. |
| `--range COUNT` | Gives the machine `COUNT` user numbers in place of 65536, so that a machine can run inside it. `COUNT` lies between 65536 and 999999999. |
| `--cgroup PATH` | For a machine inside another machine: its control group, below the part that the outer machine names in `/run/machine-cgroup-parent`. |

The files in the folder of `--data` belong to user 1000 and to other user numbers. So a delete as an ordinary user can remove a part of them and leave a broken rest. Delete the folder as root, or through a container of the Docker that started the machine, here for the folder `/path/to/data`:

```sh
docker run --rm -v /path/to:/parent busybox rm -rf /parent/data
```

The start of a machine can make the Linux of the computer load a kernel module that it already has, for example for network rules. The module is gone after a restart of the computer.

A hide or a read-only folder holds only when it is given here, at the start of the machine.

An opening must not lie in `100.64.0.0/10`, because the networks inside the machine use that range. The start stops with a reason when it does. So a machine inside another machine cannot open an address in the networks of the outer one. Hand it a folder with a socket file instead, as [How the blocks work](docs/how-it-works.md) describes.

A running machine does not learn a new address. When the computer moves to another network or gets a new public address, end the machine and start a new one. Private addresses stay closed in any case.

An opening to a proxy opens everything that the proxy forwards to, also closed addresses, and the rule cannot see that. So the proxy itself must refuse the addresses that have to stay out of reach.

A few calls to the kernel are refused for everything inside, because they lead past the wall: sockets to a hypervisor, the keys that the kernel keeps for a user, and `io_uring`. So most 32-bit programs for Intel processors have no network inside, because they open their connections with the call `socketcall`, which is refused too. [How the blocks work](docs/how-it-works.md) explains why.

## Use the blocks in a workflow

A workflow of GitHub Actions gets the programs of the blocks from this repository at a fixed commit:

```yaml
- uses: OWNER/company-isolation-blocks@COMMIT
  with:
    folder: ${{ runner.temp }}/isolation
```

`COMMIT` is the full commit. The folder then holds `machine/` and `network-rule/`. While this repository is private, the workflow needs no key when its own repository is private and belongs to the same organization, and when this repository allows it: **Settings**, **Actions**, **General**, **Access**, "Accessible from repositories in the organization".

## A Docker inside a container of the machine

A container of the machine can run a Docker of its own, such as a dev container for Claude or the container of a runner. The container needs only a shell at `/bin/sh` and the basic commands that nearly every image has, such as `mkdir`, `ln` and `mount`. The programs of Docker come from the image of the machine. Start the container in the Docker of the machine like this:

```sh
docker run -d --privileged --cgroupns=private \
  --mount type=volume,src=NAME-data,dst=/var/lib/docker --tmpfs /run/machine:exec \
  -v /usr:/opt/machine/usr:ro -v /lib:/opt/machine/lib:ro -v /etc/ssl/certs:/opt/machine/certs:ro \
  -v /opt/company-isolation/docker-for-a-container:/opt/machine/docker-for-a-container:ro \
  IMAGE sleep infinity
```

Then start its Docker as root of the container. The program stays in front of it, so start it in the background:

```sh
docker exec -d CONTAINER /opt/machine/docker-for-a-container/start.sh
```

The Docker listens at `/var/run/docker.sock`. Options of `dockerd` can follow the program. For example, `--group GROUP` lets an ordinary user of the container use the Docker, and `--data-root FOLDER` is needed when the volume lies at another place.

- When the container has no program `docker`, it gets the one of the image of the machine, with the plugins `buildx` and `compose`.
- A build from the address of a git repository works when the container has `git`.
- The networks of this Docker lie in `100.96.0.0/16`.
- A machine can run in this Docker too. Start the outer machine with `--range 465536`, and the inner one without `--cgroup`.

## The network rule on its own

The rule also runs without a machine, as root of the network namespace that it closes:

```sh
network-rule/rule.sh [--open PROTOCOL:PORT@ADDRESS]... [--close ADDRESS[/PREFIX]]...
```

Here the rule cannot learn the addresses of the computer. Name each of them that lies outside the private ranges with `--close`, or its open ports stay reachable.

## More

- [How the blocks work](docs/how-it-works.md)
- [The places that rely on a fixed version](docs/fixed-versions.md)

## Tests

The tests use [Bats](https://github.com/bats-core/bats-core) and need a Linux computer with control groups of version 2, a Docker that may start containers with full rights, `sudo`, `python3` and `getcap`. The workflow `tests` runs them on runners of GitHub on every push, and a person can start it by hand.

```sh
bats tests
```
