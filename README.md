# kube-vip BGP lab

A small local lab for seeing how [kube-vip](https://kube-vip.io/) gives Kubernetes `LoadBalancer`
Services an external IP and announces it to a router using BGP. Everything runs in Docker containers.

## How it works

```
                           docker network "kind"

     +-------------------+
     |    frr (router)   |   AS 65000
     +---------+---------+
               |  BGP: "10.0.100.1 is reachable through me"
     +---------+----------------+----------------------+
     |                          |                      |
+----+----------------+  +------+--------+   +---------+-----+
|    control-plane    |  |    worker     |   |    worker2    |   AS 65001
|    kube-vip         |  |    kube-vip   |   |    kube-vip   |
|                     |  |   podinfo pod |   |   podinfo pod |
+---------------------+  +---------------+   +---------------+
```

1. You create a `LoadBalancer` Service.
2. **kube-vip-cloud-provider** picks a free address (a virtual IP, or VIP) from the pool.
3. **kube-vip**, running on every node, announces that address to the router over BGP.
4. **FRR** now has three equal routes to the VIP, one per node (this is called ECMP).
5. Traffic arrives at one of the nodes, and Kubernetes forwards it to a podinfo pod, which may be on
   a different node.

FRR ([FRRouting](https://frrouting.org/)) is open-source routing software. Here it plays the part of
the physical router you would have in a real network.

The lab covers Service VIPs only. It does not set up a VIP for the Kubernetes API server.

## Prerequisites

### Host

- Linux with **cgroup v2** (the Kubernetes 1.37 kubelet refuses cgroup v1 by default)
- Roughly 4 GB of free RAM, and 5 GB of free disk space for Docker images (estimates)
- Internet access to `docker.io`, `quay.io`, `ghcr.io` and `raw.githubusercontent.com`

Tested on Ubuntu 26.04 (kernel 7.0, x86_64). Rootless Docker and Podman have not been tested.

### CLI tools

| Tool | Used for | Tested version |
|---|---|---|
| [Docker Engine](https://docs.docker.com/engine/install/) | Runs the cluster nodes and the router | 29.10.1 |
| [Docker Compose plugin](https://docs.docker.com/compose/install/linux/) | Runs the router (`docker compose`) | 5.8.1 |
| [kind](https://kind.sigs.k8s.io/docs/user/quick-start/#installation) | Creates the cluster | 0.33.0 |
| [kubectl](https://kubernetes.io/docs/tasks/tools/install-kubectl-linux/) | Deploys to the cluster | 1.37.3 |
| GNU Make | Runs the lab commands | 4.4.1 |

The `Makefile` also uses `sed`, `seq` and `wc`, which most distributions already include. The
optional `make route` also needs `ip` and `sudo`.

Your user must be able to run Docker without `sudo`:

```bash
sudo usermod -aG docker "$USER"   # then log out and back in
```

Members of the `docker` group effectively have root access to the machine.

### Kernel settings (sysctl)

Each kind node uses inotify instances. The common default limit of 128 can be too low, especially
with more than one cluster, and cluster creation then fails with `too many open files`. Raise it
permanently:

```bash
echo 'fs.inotify.max_user_instances = 512' | sudo tee /etc/sysctl.d/99-kind-inotify.conf
sudo sysctl -p /etc/sysctl.d/99-kind-inotify.conf
```

### Check your host

```bash
docker info >/dev/null && echo "docker: ok"
docker compose version
kind version
kubectl version --client
make --version | head -1
stat -fc %T /sys/fs/cgroup              # expect: cgroup2fs
sysctl fs.inotify.max_user_instances    # expect: 512 or more
```

### Component versions

These are set in the repository and downloaded by `make up`: Kubernetes 1.37.0, kube-vip 1.3.2,
kube-vip-cloud-provider 0.0.13 and FRR 10.7.1.

## Quick start

```bash
make up      # create the cluster, start the router, deploy everything
make test    # check the BGP routes and reach podinfo through the router
make route   # reach the VIPs from your machine (uses sudo)
make status  # show nodes, the Service and BGP state
make down    # delete the route, the router and the cluster
```

The cluster is called `kube-vip-lab`, and `make up` switches your current `kubectl` context to
`kind-kube-vip-lab`. To use another name, add `CLUSTER=<name>` to each `make` command.

No machine-specific addresses are stored in the repository. Docker chooses the network subnet and
the router's IP, so `make up` reads them and writes the final config files to `build/`. Run
`make up` again if those addresses change, for example after a reboot.

## Look around

```bash
kubectl get svc podinfo                                             # EXTERNAL-IP from the pool
docker compose -p kube-vip-lab exec frr vtysh -c 'show bgp summary' # three established neighbors
docker compose -p kube-vip-lab exec frr vtysh -c 'show ip bgp'      # three next hops for the VIP
docker compose -p kube-vip-lab exec frr wget -qO- http://10.0.100.1/
```

## Reach the VIP from your machine

The VIP works from the router container, but your machine has no route to it until you add one:

```bash
make route                 # sudo ip route replace 10.0.100.0/28 via <router IP>
curl http://10.0.100.1/
make unroute               # remove the route again
```

Requests go from your machine to FRR, which forwards them to one of the nodes. Replies go straight
from the node to your machine, because both are on the `kind` network.

The route is not permanent and is lost on reboot. After a reboot, or if the router's IP changes,
run `make up && make route`; the router does not restart by itself. `make down` removes the route,
and asks for your `sudo` password if needed. If that fails, the lab is still deleted, and you can
run `make unroute` afterwards.

> **Warning:** `make route` replaces any existing route for `10.0.100.0/28`, and `make unroute` and
> `make down` delete it, whoever created it. Check `ip route show 10.0.100.0/28` first if a VPN or
> your network might use this range. Labs with different `CLUSTER` names share this route, so
> running `make down` for one also cuts host access to the others.

## Try a failover

In one terminal, send a request every second:

```bash
while true; do docker exec kube-vip-lab-frr-1 wget -q -T 2 -O /dev/null http://10.0.100.1/ && echo "$(date +%T) ok" || echo "$(date +%T) FAIL"; sleep 1; done
```

In another, stop a worker, watch its route disappear, then bring it back:

```bash
docker stop kube-vip-lab-worker
docker compose -p kube-vip-lab exec frr vtysh -c 'show ip bgp'
docker start kube-vip-lab-worker
```

What to expect:

- The route is removed when the BGP session ends, which can take up to about 30 seconds.
- Some requests may fail until Kubernetes also notices that the node is down.
- You might see no failures at all. All requests come from the same address, so they probably use the
  same next hop, which may not be the node you stopped.

## Files

| File | Purpose |
|---|---|
| `Makefile` | Creates, tests and removes the lab |
| `kind-cluster.yaml` | Cluster layout: one control-plane node and two workers |
| `router/compose.yaml` | Runs the FRR router |
| `router/frr.conf.tmpl` | BGP settings of the router |
| `router/daemons`, `router/vtysh.conf` | Which FRR services to start, and shell settings |
| `manifests/kube-vip-bgp.yaml.tmpl` | kube-vip permissions and DaemonSet |
| `manifests/vip-address-pool.yaml` | Range of addresses given to Services |
| `manifests/podinfo-demo.yaml` | podinfo Deployment and `LoadBalancer` Service |

The VIP range `10.0.100.1-10.0.100.14` is the one fixed address setting. If it clashes with a
network you use, first run `make unroute` if you added the route. Then change the range in
`manifests/vip-address-pool.yaml` and change `VIP_CIDR` in the `Makefile` to match.

## Troubleshooting

| Problem | Check |
|---|---|
| `too many open files` during `make up` | The inotify limit under Prerequisites |
| No BGP neighbors | Run `make up` again to regenerate the addresses |
| Service stays `<pending>` | The provider pod is running and `manifests/vip-address-pool.yaml` is applied |
| VIP not reachable from your machine | Run `make up && make route`, then check `ip route show 10.0.100.0/28` |

Useful logs:

```bash
docker compose -p kube-vip-lab logs frr
kubectl -n kube-system logs -l app.kubernetes.io/name=kube-vip-ds
kubectl -n kube-system logs deploy/kube-vip-cloud-provider
```
