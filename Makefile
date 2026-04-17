.DEFAULT_GOAL := help

SWARM_HOST_IP ?= 172.17.0.1

.PHONY: generate-keys
generate-keys: ## Generate WireGuard keys and render configs (set SWARM_HOST_IP=<ip>)
	@mkdir -p config
	@echo "=== Generating Swarm keys ==="
	@wg genkey | tee config/swarm_private.key | wg pubkey > config/swarm_public.key
	@echo "=== Generating Kubernetes keys ==="
	@wg genkey | tee config/k8s_private.key | wg pubkey > config/k8s_public.key
	@echo ""
	@export SWARM_PRIVATE_KEY=$$(cat config/swarm_private.key) && \
	 export SWARM_PUBLIC_KEY=$$(cat config/swarm_public.key) && \
	 export K8S_PRIVATE_KEY=$$(cat config/k8s_private.key) && \
	 export K8S_PUBLIC_KEY=$$(cat config/k8s_public.key) && \
	 export SWARM_HOST_IP=$(SWARM_HOST_IP) && \
	 envsubst '$$SWARM_PRIVATE_KEY $$K8S_PUBLIC_KEY' < swarm/wg0.conf > config/swarm-wg0.conf && \
	 envsubst '$$K8S_PRIVATE_KEY $$SWARM_PUBLIC_KEY $$SWARM_HOST_IP' < kubernetes/wg0.conf > config/k8s-wg0.conf && \
	 cp kubernetes/kubernetes.yaml config/kubernetes.yaml
	@echo "Generated configs:"
	@echo "  config/swarm-wg0.conf"
	@echo "  config/k8s-wg0.conf"
	@echo "  config/kubernetes.yaml"
	@echo ""
	@echo "SWARM_HOST_IP=$(SWARM_HOST_IP)"

.PHONY: build-container
build-container: ## Build the container images (wireguard + turna)
	docker build -t wireguard:test -f ci/alpine.Dockerfile .
	docker build -t turna:test -f ci/turna.Dockerfile .

.PHONY: deploy-swarm
deploy-swarm: ## Deploy WireGuard to Docker Swarm
	docker stack deploy --detach=true -c swarm/compose.yaml wireguard

.PHONY: remove-swarm
remove-swarm: ## Remove WireGuard from Docker Swarm
	docker stack rm wireguard

.PHONY: push-image-kind
push-image-kind: ## Load the container images into kind cluster
	kind load docker-image wireguard:test --name kup
	kind load docker-image turna:test --name kup

.PHONY: deploy-kubernetes
deploy-kubernetes: ## Deploy WireGuard to Kubernetes
	kubectl create namespace wireguard --dry-run=client -o yaml | kubectl apply -f -
	kubectl create configmap wireguard-config -n wireguard --from-file=wg0.conf=config/k8s-wg0.conf --dry-run=client -o yaml | kubectl apply -f -
	kubectl apply -f config/kubernetes.yaml

.PHONY: remove-kubernetes
remove-kubernetes: ## Remove WireGuard from Kubernetes
	kubectl delete -f config/kubernetes.yaml

.PHONY: deploy-test-swarm
deploy-test-swarm: ## Deploy test apps (postgres, http, terminal) to Swarm
	docker stack deploy --detach=true -c test/swarm/compose.yaml wireguard-test

.PHONY: remove-test-swarm
remove-test-swarm: ## Remove test apps from Swarm
	docker stack rm wireguard-test

.PHONY: deploy-test-kubernetes
deploy-test-kubernetes: ## Deploy test apps (postgres, http, terminal) to Kubernetes
	kubectl apply -f test/kubernetes/kubernetes.yaml

.PHONY: remove-test-kubernetes
remove-test-kubernetes: ## Remove test apps from Kubernetes
	kubectl delete -f test/kubernetes/kubernetes.yaml

.PHONY: terminal-swarm
terminal-swarm: ## Open terminal in Swarm test container
	docker exec -it $$(docker ps -qf "name=wireguard-test_terminal") bash

.PHONY: terminal-kubernetes
terminal-kubernetes: ## Open terminal in Kubernetes test pod
	kubectl exec -it -n wireguard terminal -- bash

.PHONY: remove
remove: ## Remove all deployed resources
	-$(MAKE) --no-print-directory remove-test-swarm
	-$(MAKE) --no-print-directory remove-test-kubernetes
	-$(MAKE) --no-print-directory remove-swarm
	-$(MAKE) --no-print-directory remove-kubernetes
	@echo "All resources removed. Run 'make clean' to delete generated configs and keys."

.PHONY: clean
clean: ## Remove generated configs and keys
	rm -rf config/

.PHONY: help
help: ## Display this help screen
	@grep -h -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-30s\033[0m %s\n", $$1, $$2}'
