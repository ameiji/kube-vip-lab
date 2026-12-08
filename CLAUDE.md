# kube-vip BGP lab

Local lab for testing kube-vip in BGP mode with `LoadBalancer` Services on kind.
It does not cover a control-plane VIP, and does not use Cilium. See `README.md` for details.

## Topology

- kind cluster `kube-vip-lab` (context `kind-kube-vip-lab`): 1 control-plane + 2 workers, kindnet
- FRR router container on the `kind` Docker network (AS 65000)
- kube-vip v1.3.2 DaemonSet on all nodes (AS 65001), no per-service election (ECMP on FRR)
- kube-vip-cloud-provider v0.0.13 assigns VIPs from `10.0.100.1-10.0.100.14`
- podinfo demo: 2 replicas behind a `LoadBalancer` Service

## Startup

```bash
make up      # idempotent: cluster, kubectl context, router, kube-vip, provider, demo
make test    # one next hop per node, and podinfo reachable from the router
make status  # nodes, Service and BGP state
make route   # host route to the VIPs through FRR (sudo, not part of `make up`)
make unroute # remove that route (sudo)
make down    # removes the route (sudo, if present), router and cluster
```

## Rules for changes

- Never hardcode Docker network addresses. `make` fills `__KIND_SUBNET__` in `router/frr.conf.tmpl`
  and `__FRR_IP__` in `manifests/kube-vip-bgp.yaml.tmpl`, writing the results to `build/` (git-ignored).
- Edit the templates, not the files in `build/`, then run `make up && make test`.
- VIPs are reachable from the host only after `make route`. After a reboot, or if the router's IP
  changes, run `make up && make route`.
- Before changing the VIP range in `manifests/vip-address-pool.yaml`, run `make unroute`. Then change
  `VIP_CIDR` in the `Makefile` and the range in this file and `README.md` to match.
