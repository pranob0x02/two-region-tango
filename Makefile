SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

REPO_ROOT := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
ENV_FILE := $(REPO_ROOT)/.env
ENV_EXAMPLE := $(REPO_ROOT)/.env.example
COMPOSE_FILE := $(REPO_ROOT)/bootstrap/global/docker-compose.yml
K3D_CONFIG_DIR := $(REPO_ROOT)/bootstrap/k3d
GARAGE_TMPL := $(REPO_ROOT)/bootstrap/global/garage.toml.tmpl
GARAGE_TOML := $(REPO_ROOT)/bootstrap/global/garage.toml

NETWORK := tango-net
CLUSTERS := region-a region-b
INGRESS_PORTS := 18080 18081
REQUIRED_TOOLS := docker k3d kubectl openssl curl
K9S_FLAGS ?= --all-namespaces

.PHONY: help check-tools versions init up down status smoke hosts k9s-a k9s-b

help: ## Show available targets
	@awk 'BEGIN {FS = ":.*## "; printf "\nUsage:\n  make <target>\n\nTargets:\n"} /^[a-zA-Z0-9_-]+:.*## / {printf "  %-12s %s\n", $$1, $$2}' $(MAKEFILE_LIST)
	@echo

check-tools: ## Verify required host tools are installed
	@for t in $(REQUIRED_TOOLS); do \
		command -v $$t >/dev/null 2>&1 || { echo "ERROR: missing required tool '$$t'"; exit 1; }; \
	done
	@docker compose version >/dev/null 2>&1 || { echo "ERROR: docker compose v2 plugin is required"; exit 1; }
	@echo "host tools ok: $(REQUIRED_TOOLS) + docker compose"

versions: ## Print host tool versions (paste output into README "tested with")
	@docker --version 2>/dev/null || true
	@docker compose version 2>/dev/null || true
	@k3d version 2>/dev/null || true
	@kubectl version --client 2>/dev/null || true
	@helm version --short 2>/dev/null || true
	@k6 version 2>/dev/null || true
	@openssl version 2>/dev/null || true

init: ## Create .env if missing, generate secrets, render bootstrap/global/garage.toml
	@if [ ! -f $(ENV_FILE) ]; then cp $(ENV_EXAMPLE) $(ENV_FILE); echo "created .env from .env.example"; fi
	@set -euo pipefail; \
	ENV_FILE='$(ENV_FILE)'; \
	get_env() { grep -E "^$$1=" "$$ENV_FILE" | tail -n1 | cut -d= -f2- || true; }; \
	set_env() { \
		if grep -qE "^$$1=" "$$ENV_FILE"; then \
			sed -i "s|^$$1=.*|$$1=$$2|" "$$ENV_FILE"; \
		else \
			printf '%s=%s\n' "$$1" "$$2" >> "$$ENV_FILE"; \
		fi; \
	}; \
	for key in GARAGE_RPC_SECRET GARAGE_ADMIN_TOKEN UMAMI_APP_SECRET; do \
		val="$$(get_env "$$key")"; \
		if [ -z "$$val" ] || [ "$$val" = "change-me" ]; then \
			set_env "$$key" "$$(openssl rand -hex 32)"; \
			echo "generated $$key"; \
		fi; \
	done; \
	sed -e "s|__GARAGE_RPC_SECRET__|$$(get_env GARAGE_RPC_SECRET)|g" \
	    -e "s|__GARAGE_ADMIN_TOKEN__|$$(get_env GARAGE_ADMIN_TOKEN)|g" \
	    '$(GARAGE_TMPL)' > '$(GARAGE_TOML)'; \
	echo "rendered bootstrap/global/garage.toml"

up: check-tools init ## Create shared network, both k3d clusters, and global containers
	@echo "== docker network: $(NETWORK) =="
	@docker network inspect $(NETWORK) >/dev/null 2>&1 || docker network create $(NETWORK)
	@for c in $(CLUSTERS); do \
		if k3d cluster list 2>/dev/null | awk 'NR>1 {print $$1}' | grep -qxE "(k3d-)?$$c"; then \
			echo "== cluster $$c already exists - skipping create =="; \
		else \
			echo "== creating cluster k3d-$$c =="; \
			k3d cluster create --config "$(K3D_CONFIG_DIR)/$$c.yaml"; \
		fi; \
	done
	@for p in $(INGRESS_PORTS); do \
		printf "waiting for region ingress on 127.0.0.1:%s " "$$p"; \
		ok=0; \
		for i in $$(seq 1 60); do \
			code=$$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:$$p/" || true); \
			if [ -n "$$code" ] && [ "$$code" != "000" ]; then ok=1; echo "-> HTTP $$code"; break; fi; \
			printf "."; sleep 2; \
		done; \
		if [ "$$ok" -ne 1 ]; then echo " TIMEOUT (Traefik did not become ready)"; exit 1; fi; \
	done
	@echo "== starting global containers (HAProxy + Garage) =="
	@docker compose --env-file $(ENV_FILE) -f $(COMPOSE_FILE) up -d
	@echo
	@echo "done. next steps:"
	@echo "  1) make hosts   # add umami.tango.local to /etc/hosts (once)"
	@echo "  2) make status  # verify clusters, node zones, and containers"
	@echo "  3) make smoke   # verify cross-cluster DNS/reachability from a pod"
	@echo "  HAProxy stats: http://127.0.0.1:$$(grep -E '^TANGO_HAPROXY_STATS_PORT=' $(ENV_FILE) | cut -d= -f2)"
	@echo "  Backends stay DOWN in stats until Umami is deployed (Module 1) - expected."

down: ## Delete global containers/volumes, both clusters, and the shared network
	@docker compose --env-file $(ENV_FILE) -f $(COMPOSE_FILE) down -v --remove-orphans >/dev/null 2>&1 || true
	@for c in $(CLUSTERS); do \
		if k3d cluster list 2>/dev/null | awk 'NR>1 {print $$1}' | grep -qxE "(k3d-)?$$c"; then \
			k3d cluster delete "$$c"; \
		fi; \
	done
	@docker network rm $(NETWORK) >/dev/null 2>&1 || true
	@echo "clusters, global containers, volumes, and network removed"

status: ## Show clusters, node region/zone labels, global containers, network members
	@echo "== k3d clusters =="
	@k3d cluster list 2>/dev/null || echo "k3d not available or no clusters"
	@for c in $(CLUSTERS); do \
		echo; echo "== k3d-$$c nodes =="; \
		if kubectl config get-contexts -o name 2>/dev/null | grep -qx "k3d-$$c"; then \
			kubectl --context "k3d-$$c" get nodes -L topology.kubernetes.io/region -L topology.kubernetes.io/zone; \
		else \
			echo "context k3d-$$c not found (run: make up)"; \
		fi; \
	done
	@echo; echo "== global containers =="
	@docker ps --filter "name=tango-" --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}' 2>/dev/null || true
	@echo; echo "== members of network $(NETWORK) =="
	@docker network inspect $(NETWORK) --format '{{range .Containers}}{{.Name}} {{end}}' 2>/dev/null || echo "network not found"

smoke: ## From a region-a pod, verify DNS/reachability to Garage S3 and both region ingresses
	@echo "== netcheck from k3d-region-a: tango-garage:3900 and region serverlb:80 =="
	@kubectl --context k3d-region-a run netcheck --rm --attach --restart=Never \
		--image=curlimages/curl:8.11.1 --command -- sh -c 'code=$$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 http://tango-garage:3900/ || true); echo "tango-garage:3900 -> HTTP $$code"; [ -n "$$code" ] && [ "$$code" != "000" ] || exit 1; for r in region-a region-b; do code=$$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 -H "Host: umami.tango.local" http://k3d-$$r-serverlb/ || true); echo "k3d-$$r-serverlb:80 -> HTTP $$code"; [ -n "$$code" ] && [ "$$code" != "000" ] || exit 1; done; echo NETCHECK_OK'

hosts: ## Show or add the /etc/hosts entry for umami.tango.local
	@if grep -q 'umami.tango.local' /etc/hosts; then \
		echo "/etc/hosts already has:"; grep 'umami.tango.local' /etc/hosts; \
	else \
		echo "Add this line to /etc/hosts:"; \
		echo; \
		echo "  127.0.0.1 umami.tango.local"; \
		echo; \
		echo "or run: echo '127.0.0.1 umami.tango.local' | sudo tee -a /etc/hosts"; \
	fi

k9s-a: ## Open k9s against region-a (kubeconfig context k3d-region-a)
	@command -v k9s >/dev/null 2>&1 || { echo "ERROR: k9s not installed"; exit 1; }
	@k9s --context k3d-region-a $(K9S_FLAGS)

k9s-b: ## Open k9s against region-b (kubeconfig context k3d-region-b)
	@command -v k9s >/dev/null 2>&1 || { echo "ERROR: k9s not installed"; exit 1; }
	@k9s --context k3d-region-b $(K9S_FLAGS)
