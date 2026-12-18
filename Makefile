.PHONY: init validate fmt plan apply destroy build replace-primary kubeconfig

# Run every recipe in one bash process with .env loaded and exported.
SHELL := /bin/bash
.ONESHELL:
.SHELLFLAGS := -eu -o pipefail -c

ENV_FILE := $(CURDIR)/.env
ifeq (,$(wildcard $(ENV_FILE)))
$(error .env not found at $(ENV_FILE) — copy .env.template to .env)
endif

LOAD_ENV := set -a; source "$(ENV_FILE)"; set +a

# Non-secret variables live in config/. Secrets (e.g. the kubeadm bootstrap
# token) are supplied through the environment as TF_VAR_* variables.

init:
	$(LOAD_ENV)
	terraform -chdir=infra init
	cd template && packer init template.pkr.hcl

validate:
	$(LOAD_ENV)
	terraform -chdir=infra validate
	cd template && packer validate -var-file=../config/packer.pkrvars.hcl template.pkr.hcl

fmt:
	$(LOAD_ENV)
	terraform -chdir=infra fmt -recursive
	packer fmt template/template.pkr.hcl

plan:
	$(LOAD_ENV)
	terraform -chdir=infra plan -var-file=../config/terraform.tfvars

apply:
	$(LOAD_ENV)
	terraform -chdir=infra apply -var-file=../config/terraform.tfvars

destroy:
	$(LOAD_ENV)
	terraform -chdir=infra destroy -var-file=../config/terraform.tfvars

build:
	$(LOAD_ENV)
	cd template && packer build -timestamp-ui -var-file=../config/packer.pkrvars.hcl template.pkr.hcl

replace-primary:
	$(LOAD_ENV)
	terraform -chdir=infra apply -var-file=../config/terraform.tfvars -replace='module.control_plane_primary.proxmox_virtual_environment_vm.this'

kubeconfig:
	$(LOAD_ENV)
	./scripts/get-kubeconfig.sh $(VMID)
