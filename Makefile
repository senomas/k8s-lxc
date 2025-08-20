# Use bash with strict flags in all recipes
SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c

# Paths / names
SCRIPT   ?= ./k8s-lxc.sh
# node to read IP from
MASTER   ?= cp1
# demo service name
SERVICE  ?= nginx
# seconds to wait for readiness
TIMEOUT  ?= 180
# seconds between checks
SLEEP    ?= 3
# retry curl this many times
CURL_RETRIES ?= 30

# Convenience
KUBECTL  := lxc exec $(MASTER) -- kubectl

.PHONY: help up down destroy verify demo kubeconfig run url wait-demo clean-demo

help:
	@echo "Targets:"
	@echo "  make up         - Create LXD profile, launch nodes, init cluster, join workers"
	@echo "  make verify     - Show nodes and system pods"
	@echo "  make demo       - Deploy and expose nginx (NodePort)"
	@echo "  make wait-demo  - Wait for $(SERVICE) Deployment + Endpoints to be ready"
	@echo "  make url        - Print http://<node-ip>:<nodeport>/ for $(SERVICE)"
	@echo "  make run        - Demo, wait until ready, then curl the NodePort URL"
	@echo "  make kubeconfig - Pull admin kubeconfig to ~/.kube/cp1.conf"
	@echo "  make clean-demo - Delete the demo deployment/service"
	@echo "  make down       - Destroy all containers and the profile"

up:
	$(SCRIPT) up

verify:
	$(SCRIPT) verify

demo:
	$(SCRIPT) demo

kubeconfig:
	$(SCRIPT) kubeconfig

down destroy:
	$(SCRIPT) destroy

# Wait until the Deployment is available and the Service has endpoints
wait-demo:
	@echo ">>> waiting for $(SERVICE) Deployment rollout (timeout $(TIMEOUT)s)"
	$(KUBECTL) rollout status deploy/$(SERVICE) --timeout=$(TIMEOUT)s
	@echo ">>> waiting for $(SERVICE) Service endpoints"
	@start=$$(date +%s); \
	while true; do \
	  eps=$$($(KUBECTL) get endpoints $(SERVICE) -o jsonpath='{.subsets[0].addresses[0].ip}' 2>/dev/null || true); \
	  ready=$$($(KUBECTL) get deploy $(SERVICE) -o jsonpath='{.status.availableReplicas}' 2>/dev/null || echo 0); \
	  if [[ -n "$$eps" && "$$ready" -ge 1 ]]; then \
	    echo ">>> endpoints present: $$eps (available replicas: $$ready)"; \
	    break; \
	  fi; \
	  now=$$(date +%s); \
	  if (( now - start > $(TIMEOUT) )); then \
	    echo "!!! timed out waiting for endpoints / available replicas"; \
	    $(KUBECTL) get deploy $(SERVICE); \
	    $(KUBECTL) get svc $(SERVICE); \
	    $(KUBECTL) get endpoints $(SERVICE) || true; \
	    exit 1; \
	  fi; \
	  echo ">>> waiting... (available=$$ready, eps='$$eps')"; \
	  sleep $(SLEEP); \
	done

# Print the NodePort URL for the service
url:
	@PORT=$$($(KUBECTL) get svc $(SERVICE) -o jsonpath='{.spec.ports[0].nodePort}'); \
	IP=$$($(KUBECTL) get node/$(MASTER) -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}'); \
	if [[ -z "$$IP" ]]; then \
	  IP=$$($(KUBECTL) get node -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}'); \
	fi; \
	echo "http://$$IP:$$PORT/"

# Demo + wait + curl with retries so it doesn't race
run: demo wait-demo
	@PORT=$$($(KUBECTL) get svc $(SERVICE) -o jsonpath='{.spec.ports[0].nodePort}'); \
	IP=$$($(KUBECTL) get node/$(MASTER) -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}'); \
	if [[ -z "$$IP" ]]; then \
	  IP=$$($(KUBECTL) get node -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' | awk '{print $$1}'); \
	fi; \
	URL="http://$$IP:$$PORT/"; \
	echo "Open: $$URL"; \
	n=0; \
	until curl -fsS "$$URL" | head -n 20; do \
	  n=$$((n+1)); \
	  if (( n >= $(CURL_RETRIES) )); then \
	    echo "!!! curl failed after $(CURL_RETRIES) attempts"; \
	    exit 1; \
	  fi; \
	  echo "retry $$n ..."; \
	  sleep 1; \
	done

# Clean just the demo workload
clean-demo:
	-@$(KUBECTL) delete svc $(SERVICE) --ignore-not-found
	-@$(KUBECTL) delete deploy $(SERVICE) --ignore-not-found

