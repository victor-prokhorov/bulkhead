# Local Kubernetes-in-Docker. Costs $0, needs only Docker.

terraform {
  required_version = ">= 1.6"
  required_providers {
    kind = {
      source  = "tehcyx/kind"
      version = "~> 0.13"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.0"
    }
  }
}

variable "cluster_name" {
  type    = string
  default = "bulkhead"
}

variable "node_image" {
  type    = string
  default = "kindest/node:v1.35.8"
}

variable "istio_chart_dir" {
  description = "Local directory with the Istio chart .tgz files, for hosts that can't reach the official repo. Null = official repo."
  type        = string
  default     = null
}

variable "ram_disk" {
  description = <<-EOT
    For hosts whose Docker storage is on a slow disk (e.g. a spinning HDD).
    Puts the node's containerd image store on tmpfs (/dev/shm) and turns off
    etcd fsync. Without this, kubeadm times out on HDDs. Uses ~2 GB RAM, and the
    cluster does not survive a host reboot (just destroy + apply again).
  EOT
  type        = bool
  default     = false
}

locals {
  # One node: the demo is about compartments inside one cluster, not about nodes.
  # Each pod's CPU limit is enforced by its own cgroup, whatever node it runs on.
  roles   = ["control-plane"]
  shm_dir = "/dev/shm/kind-${var.cluster_name}"
}

# Creates the tmpfs dirs before the cluster, and removes them on destroy. containerd
# writes them as root, so cleanup runs inside a container (the node image is already local).
resource "terraform_data" "ram_disk" {
  count = var.ram_disk ? 1 : 0
  input = { dir = local.shm_dir, image = var.node_image }

  provisioner "local-exec" {
    command = "mkdir -p ${self.input.dir}"
  }

  provisioner "local-exec" {
    when    = destroy
    command = "docker run --rm --entrypoint rm -v /dev/shm:/shm ${self.input.image} -rf /shm/${basename(self.input.dir)}"
  }
}

resource "kind_cluster" "this" {
  name            = var.cluster_name
  node_image      = var.node_image
  wait_for_ready  = true
  kubeconfig_path = abspath("${path.root}/kubeconfig")

  kind_config {
    kind        = "Cluster"
    api_version = "kind.x-k8s.io/v1alpha4"

    dynamic "node" {
      for_each = local.roles
      content {
        role = node.value

        dynamic "extra_mounts" {
          for_each = var.ram_disk ? [1] : []
          content {
            host_path      = "${local.shm_dir}/${node.value}-${node.key}"
            container_path = "/var/lib/containerd"
          }
        }

        kubeadm_config_patches = var.ram_disk && node.value == "control-plane" ? [<<-EOT
          kind: ClusterConfiguration
          etcd:
            local:
              extraArgs:
                unsafe-no-fsync: "true"
        EOT
        ] : []
      }
    }
  }

  depends_on = [terraform_data.ram_disk]
}

# Build apps/shop (both binaries: api, recommendations) and load it into the node
# (no registry). The tag is a hash of the source, so changing the code rolls out a new image.
locals {
  shop_src   = "${path.root}/../../apps/shop"
  shop_hash  = sha1(join("", [for f in sort(setunion(fileset(local.shop_src, "{Cargo.toml,Cargo.lock,Dockerfile}"), fileset(local.shop_src, "src/**"))) : filesha1("${local.shop_src}/${f}")]))
  shop_image = "shop:${substr(local.shop_hash, 0, 12)}"
}

resource "terraform_data" "shop_image" {
  triggers_replace = [local.shop_image, kind_cluster.this.id]

  provisioner "local-exec" {
    command = <<-EOT
      set -e
      docker build -q -t ${local.shop_image} ${local.shop_src}
      for node in $(docker ps --filter label=io.x-k8s.kind.cluster=${var.cluster_name} --format '{{.Names}}'); do
        docker save ${local.shop_image} | docker exec -i "$node" ctr -n k8s.io images import -
      done
    EOT
  }
}

provider "helm" {
  kubernetes = {
    host                   = kind_cluster.this.endpoint
    client_certificate     = kind_cluster.this.client_certificate
    client_key             = kind_cluster.this.client_key
    cluster_ca_certificate = kind_cluster.this.cluster_ca_certificate
  }
}

module "platform" {
  source          = "../../modules/platform"
  shop_image      = local.shop_image
  istio_chart_dir = var.istio_chart_dir
  depends_on = [kind_cluster.this, terraform_data.shop_image]
}

output "kubeconfig" {
  value = "export KUBECONFIG=${kind_cluster.this.kubeconfig_path}"
}

output "try_it" {
  value = module.platform.try_it
}
