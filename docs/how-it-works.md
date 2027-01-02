# How the blocks work

This file explains how the machine and the network rule keep what runs inside away from the computer, and why they are built this way. The README says how they are used.

## The levels

Three levels meet in a machine:

1. **The computer** with its Docker. It starts the machine container with full rights.
2. **The machine container.** It holds a Docker that runs as the ordinary user `rootless` (user number 1000) inside a user namespace made by `rootlesskit`. Root inside this Docker is user 1000 outside it, so it has no rights over the computer.
3. **The containers of that Docker.** They may have full rights, because these rights count only inside the user namespace. One of them can hold a Docker of its own, such as Claude's dev container.

The machine container needs the full rights in two ways. The start program uses them to prepare the machine. After that, the container keeps writable control groups and system folders, and its Docker needs those to start containers with full rights inside. The user itself holds none of the rights: it runs without any capability of the machine container.

## The calls to the kernel that are refused

Full rights switch off the filter that Docker puts on the calls to the kernel. So the machine container gets a filter of its own, `machine/system-calls.json`. Every program inside inherits it, at every depth, and nobody can take it off. It lets everything pass except these calls:

- **A socket to the hypervisor** (`AF_VSOCK`). On a computer that is a virtual machine, such as the one of Docker Desktop, it leads to the computer below. The network rule cannot see it, because such a socket does not pass through the tables of the firewall. The kernel reads only the lower half of the number that names the kind of socket, so the filter compares only that half too.
- **`io_uring_setup` and `socketcall`**, because both can make a socket in a way that this filter cannot look into. Programs that know `io_uring` usually work without it. `socketcall` exists only for 32-bit programs on Intel processors. Most of them open every connection with it, so they have no network inside.
- **The keys of a user** (`add_key`, `keyctl`, `request_key`). The user inside has user number 1000, and the kernel keeps one set of keys for each user number of the computer.

Docker refuses the keys, `io_uring` and the sockets to the hypervisor in every ordinary container too.

## The start program

`machine/start.sh` is the first program of the machine container. It starts as real root of the container. It works in folders that belong to the user after the first start, so it refuses to start the same container a second time. It does, in this order:

1. It puts the network rule in force. If that fails, the machine does not start.
2. It moves `rootlesskit` to `/usr/bin/rootlesskit`. Ubuntu 24.04 and newer let an ordinary user make a user namespace only through a program at that path, with a rule that Ubuntu ships. The public image has the program at another path.
3. It takes the setuid and setgid bits from every program of the image, so that no program gives root rights back after the drop. `newuidmap` and `newgidmap`, which write the maps of a user namespace, keep their rights, because the image gives them as file capabilities.
4. It prepares the data folder. Only the top of the folder is handed to the user; what lies in it stays as it is.
5. With `--range` it gives the user another count of user numbers in place of the 65536 of the image, so that a machine can run inside it.
6. It hands a part of the control group of the machine to the user: `inside/wall` for its own Docker and `inside/claude` for a Docker inside one of its containers. The path of the second is written to `/run/machine-cgroup-parent`.
7. It writes the settings of the Docker of the user: the ranges of its networks, and the settings files of the image caches.
8. It becomes the user, with an environment built anew, and starts the Docker through the start script of the image.

## Why the network rule sits in the machine container

The Docker inside the machine reaches the network through `slirp4netns`, a program that runs as user 1000 in the network namespace of the machine container and opens every connection there as an ordinary connection of its own. So a rule in that namespace sees every connection that leaves the machine, from every depth.

Root of that namespace is real root of the machine container. After the drop, nothing inside the machine has that root: the user has no rights over the namespace, and a container with full rights inside is root only of its own user namespace. So nobody inside can change the rule, also not root in a container with full rights.

## What the rule closes and opens

The rule writes only the table `filter` of the namespace, for IPv4 and for IPv6 alike. Nothing can connect in, and nothing is forwarded. For connections out, it checks in this order:

1. The loopback device and answers to allowed connections are open.
2. The openings that the caller names are open.
3. The name servers of `/etc/resolv.conf` are open on port 53.
4. The addresses that the caller closes, the gateway and the directly connected networks of the namespace, and fixed lists of special ranges are closed. The IPv4 list holds the local and private ranges and one service address of Microsoft Azure (`168.63.129.16`). The IPv6 list holds the special ranges inside `2000::/3`.
5. Everything else of IPv4 is open. Of IPv6, only `2000::/3`, the global addresses, is open.

A closed address is answered at once with "administratively prohibited", so a program does not wait for a timeout.

The rule runs inside the machine container, so it cannot learn the addresses of the computer by itself. So `machine.sh` first runs `machine/networks-of-the-computer.sh` in the network of the computer, through its Docker, and passes what it prints to the rule: each address with its network, and each network of its main route table that the computer reaches on one link without a gateway. A network that it reaches over two links is left out. The computer is here the place whose network the Docker uses; a Docker in a container shows the networks of that container. The program leaves out the networks on a device from point to point, because a VPN leads parts of the whole internet through such a device. Private addresses behind a VPN are closed by the fixed lists. What the computer does not know about itself, such as the public address of a router in front of it, the caller names with `--close`. The rule does not change while the machine runs, so it does not know an address that the computer gets later.

## Why the networks inside use 100.64.0.0/10

Inside the machine, `slirp4netns` and the Docker of the machine have networks of their own. If such a network used the range of an opening, a connection to the opening would stay inside and never reach the computer. So the start program moves these networks into `100.64.0.0/10`, which the rule closes anyway, and it refuses an opening in that range. The machine itself uses `100.64.0.0/16`. A Docker inside one of its containers should use another part of the range. Every machine uses the same range, so a machine inside another machine cannot open an address in the networks of the outer one. A connection through a folder works there.

## A connection through a folder

A program on the computer that listens on a socket file can be reached from inside without any opening: the folder that holds the socket is handed into the machine with `--hand` and from there into the container that needs it.

## A Docker inside a container

`machine/docker-for-a-container/start.sh` starts a Docker in a container of the machine. It brings everything from the image of the machine, so it works in any container with a shell and the basic commands, and is always the same version.

- **The programs.** They are handed in read-only. The Docker looks for other programs only among them, because a program of the container with the same name could be another version or need another library. The firewall programs need the system library of the image, so a small program starts them with it. `git` and `ps` are the exception: the ones of the container are used, because Docker calls them only for a build from a git address and for `docker top`.
- **The control groups.** The container sees only its own part (`--cgroupns=private`). A part can hand its limits on only while it holds no process itself. So the start program moves all processes into a part `init` first, as Docker's own start script for a Docker in a container does. With the view of the machine in place of its own, a Docker that the container itself brings could not start, because it would look for a place where it has no rights.
- **The certificates.** Those of the image count beside those of the container. So the Docker reaches a registry also from a container without any, and a certificate that the container adds counts too.

A machine can run in such a Docker as on a computer, because that Docker gives each container a control group of its own.

## A machine inside a machine

A machine can also be started directly by the Docker of another machine. This Docker has no root rights and puts its containers into its own control group, where its own programs run. So a machine that runs in it cannot hand down control groups from its own place. It is started with the control groups of the outer machine in view (`--cgroup`, which also makes `machine.sh` start it with `--cgroupns=host`) and takes a folder below the part that the outer machine hands to its inside.

Its data can lie in a folder of the outer machine, given with `--data`. The folder must lie in the storage of the outer machine, such as in a volume of its Docker, and not in the own file system of a container, because Docker cannot put its layers there.

## The end

`machine.sh end` removes the machine container. Everything inside ends with it, because it all runs in its namespaces.
