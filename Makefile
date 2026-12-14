.PHONY: init validate fmt plan apply build replace-primary

# Non-secret variables live in config/. Secrets (e.g. the kubeadm bootstrap
# token) are supplied through the environment as TF_VAR_* variables.

init:
	terraform -chdir=infra init
	cd template && packer init template.pkr.hcl

validate:
	terraform -chdir=infra validate
	cd template && packer validate -var-file=../config/packer.pkrvars.hcl template.pkr.hcl

fmt:
	terraform -chdir=infra fmt -recursive
	packer fmt template/template.pkr.hcl

plan:
	terraform -chdir=infra plan -var-file=../config/terraform.tfvars

apply:
	terraform -chdir=infra apply -var-file=../config/terraform.tfvars

build:
	cd template && packer build -var-file=../config/packer.pkrvars.hcl template.pkr.hcl

replace-primary:
	terraform -chdir=infra apply -var-file=../config/terraform.tfvars \
		-replace='module.control_plane_primary.proxmox_virtual_environment_vm.this'
