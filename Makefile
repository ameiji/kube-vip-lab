CLUSTER ?= kube-vip-lab
KUBECTL := kubectl --context kind-$(CLUSTER)
COMPOSE := docker compose -p $(CLUSTER) -f router/compose.yaml
CLOUD_PROVIDER := https://raw.githubusercontent.com/kube-vip/kube-vip-cloud-provider/v0.0.13/manifest/kube-vip-cloud-controller.yaml
VIP = $$($(KUBECTL) get svc podinfo -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
FRR_IP = $$(docker inspect "$$($(COMPOSE) ps -q frr)" --format '{{.NetworkSettings.Networks.kind.IPAddress}}')
# Covers the address range in manifests/vip-address-pool.yaml.
VIP_CIDR := 10.0.100.0/28

.DEFAULT_GOAL := help
.PHONY: help up cluster router deploy test route unroute status down

help:
	@echo "make up      create the cluster, start the router, deploy everything"
	@echo "make test    check BGP routes and reach podinfo through the router"
	@echo "make route   route the VIP range through the router (uses sudo)"
	@echo "make unroute remove that route (uses sudo)"
	@echo "make status  show nodes, Service and BGP state"
	@echo "make down    delete the route, the router and the cluster"

up: deploy

cluster:
	@if [ -z "$$(kind get clusters 2>/dev/null | sed -n '/^$(CLUSTER)$$/p')" ]; then \
	  kind create cluster --name $(CLUSTER) --config kind-cluster.yaml; \
	fi
	kind export kubeconfig --name $(CLUSTER)

# The "kind" network subnet differs between machines, so frr.conf is generated.
router: cluster
	mkdir -p build
	subnet=$$(docker network inspect kind --format '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' | sed -n '/\./{p;q;}') && \
	  test -n "$$subnet" && sed "s|__KIND_SUBNET__|$$subnet|" router/frr.conf.tmpl > build/frr.conf
	chmod 644 build/frr.conf router/daemons router/vtysh.conf
	$(COMPOSE) up -d --force-recreate

# Docker assigns the router IP, so the kube-vip manifest is generated too.
deploy: router
	ip=$(FRR_IP) && \
	  test -n "$$ip" && sed "s|__FRR_IP__|$$ip|" manifests/kube-vip-bgp.yaml.tmpl > build/kube-vip-bgp.yaml
	$(KUBECTL) apply -f build/kube-vip-bgp.yaml
	$(KUBECTL) -n kube-system rollout status ds/kube-vip-ds --timeout=300s
	$(KUBECTL) apply -f $(CLOUD_PROVIDER) -f manifests/vip-address-pool.yaml
	$(KUBECTL) -n kube-system rollout status deploy/kube-vip-cloud-provider --timeout=300s
	$(KUBECTL) apply -f manifests/podinfo-demo.yaml
	$(KUBECTL) rollout status deploy/podinfo --timeout=300s

# Passes when the VIP has one next hop per node and podinfo answers.
test:
	@$(KUBECTL) wait svc/podinfo --for=jsonpath='{.status.loadBalancer.ingress[0].ip}' --timeout=60s >/dev/null
	@vip=$(VIP); nodes=$$($(KUBECTL) get nodes -o name | wc -l); \
	for i in $$(seq 30); do \
	  hops=$$($(COMPOSE) exec -T frr ip route show "$$vip" | sed -n '/nexthop via/p' | wc -l); \
	  [ "$$hops" -eq "$$nodes" ] && break; sleep 2; \
	done; \
	echo "VIP $$vip: $$hops next hops, $$nodes nodes"; \
	[ "$$hops" -eq "$$nodes" ] || exit 1; \
	$(COMPOSE) exec -T frr wget -q -T 5 -O /dev/null "http://$$vip/" && echo "OK: podinfo reachable through the router"

# Not part of "up", because changing the host routing table needs sudo.
route:
	ip=$(FRR_IP) && \
	  test -n "$$ip" && sudo ip route replace $(VIP_CIDR) via "$$ip"

unroute:
	@if [ -n "$$(ip route show $(VIP_CIDR))" ]; then sudo ip route del $(VIP_CIDR); fi

status:
	$(KUBECTL) get nodes
	$(KUBECTL) get svc podinfo
	$(COMPOSE) exec -T frr vtysh -c 'show bgp summary' -c 'show ip bgp'

# The route is removed last and may fail, so that sudo cannot block the teardown.
down:
	$(COMPOSE) down
	kind delete cluster --name $(CLUSTER)
	-@$(MAKE) --no-print-directory unroute
