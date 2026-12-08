variable "istio_version" {
  description = "Istio Helm chart version."
  type        = string
  default     = "1.30.9"
}

variable "shop_image" {
  description = "Image of apps/shop (binaries api and recommendations); set by the platform."
  type        = string
}

variable "istio_chart_dir" {
  description = "Directory holding base, istiod, cni and ztunnel <name>-<istio_version>.tgz. Null = the official Helm repo."
  type        = string
  default     = null
}
