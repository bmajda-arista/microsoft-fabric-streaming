CURRENT_DIR := $(shell pwd)
AVD_PLAYBOOK := $(HOME)/avd-versions/6.5.0/.venv/bin/ansible-playbook

.PHONY: help
help: ## Display help message
	@grep -E '^[0-9a-zA-Z_-]+\.*[0-9a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-30s\033[0m %s\n", $$1, $$2}'

.PHONY: build
build: build-dial-in build-dial-out build-on-box ## Build configs for all variants

.PHONY: build-dial-in
build-dial-in: ## Build AVD configs for dial-in
	cd $(CURRENT_DIR)/dial-in && $(AVD_PLAYBOOK) build.yml

.PHONY: build-dial-out
build-dial-out: ## Build AVD configs for dial-out
	cd $(CURRENT_DIR)/dial-out && $(AVD_PLAYBOOK) build.yml

.PHONY: start-dial-in
start-dial-in: ## Deploy dial-in lab
	sudo containerlab deploy --debug --topo $(CURRENT_DIR)/dial-in/clab/topology.clab.yml --max-workers 10 --timeout 5m --reconfigure

.PHONY: stop-dial-in
stop-dial-in: ## Destroy dial-in lab
	sudo containerlab destroy --debug --topo $(CURRENT_DIR)/dial-in/clab/topology.clab.yml --cleanup

.PHONY: start-dial-out
start-dial-out: ## Deploy dial-out lab
	sudo containerlab deploy --debug --topo $(CURRENT_DIR)/dial-out/clab/topology.clab.yml --max-workers 10 --timeout 5m --reconfigure

.PHONY: stop-dial-out
stop-dial-out: ## Destroy dial-out lab
	sudo containerlab destroy --debug --topo $(CURRENT_DIR)/dial-out/clab/topology.clab.yml --cleanup

.PHONY: build-on-box
build-on-box: ## Build AVD configs for on-box
	cd $(CURRENT_DIR)/on-box && $(AVD_PLAYBOOK) build.yml

.PHONY: start-on-box
start-on-box: ## Deploy on-box lab (cEOS with OTel Collector daemon)
	sudo containerlab deploy --debug --topo $(CURRENT_DIR)/on-box/clab/topology.clab.yml --max-workers 10 --timeout 5m --reconfigure

.PHONY: stop-on-box
stop-on-box: ## Destroy on-box lab
	sudo containerlab destroy --debug --topo $(CURRENT_DIR)/on-box/clab/topology.clab.yml --cleanup
