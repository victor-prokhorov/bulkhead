# Everything that runs in the cluster:
#   istio-system  Istio in ambient mode: ztunnel (L4) on the node, waypoints (L7) per namespace
#   monitoring    Prometheus (scrapes every annotated pod + cAdvisor) and Grafana (one dashboard)
#   shop          the demo: Postgres, api (monolith), api-checkout + api-reports, recommendations
#   load          fortio, the load generator

locals {
  # Istio charts: from the official repo, or from local .tgz files (var.istio_chart_dir).
  istio_repo = var.istio_chart_dir == null ? "https://istio-release.storage.googleapis.com/charts" : null
  istio_chart = { for c in ["base", "istiod", "cni", "ztunnel"] :
    c => var.istio_chart_dir == null ? c : "${pathexpand(var.istio_chart_dir)}/${c}-${var.istio_version}.tgz"
  }
}

# --- Istio (ambient) ---------------------------------------------------------

resource "helm_release" "istio_base" {
  name             = "istio-base"
  repository       = local.istio_repo
  chart            = local.istio_chart["base"]
  version          = var.istio_version
  namespace        = "istio-system"
  create_namespace = true
}

# Gateway API CRDs: the ingress Gateway, HTTPRoutes and waypoints are all Gateway API objects.
# Note: Helm installs files in crds/ once and never upgrades them.
resource "helm_release" "gateway_api_crds" {
  name       = "gateway-api-crds"
  chart      = "${path.module}/gateway-api-crds"
  namespace  = "istio-system"
  depends_on = [helm_release.istio_base]
}

resource "helm_release" "istiod" {
  name       = "istiod"
  repository = local.istio_repo
  chart      = local.istio_chart["istiod"]
  version    = var.istio_version
  namespace  = "istio-system"
  wait       = true
  values     = [yamlencode({ profile = "ambient" })]
  depends_on = [helm_release.istio_base, helm_release.gateway_api_crds]
}

resource "helm_release" "istio_cni" {
  name       = "istio-cni"
  repository = local.istio_repo
  chart      = local.istio_chart["cni"]
  version    = var.istio_version
  namespace  = "istio-system"
  wait       = true
  values     = [yamlencode({ profile = "ambient" })]
  depends_on = [helm_release.istiod]
}

resource "helm_release" "ztunnel" {
  name       = "ztunnel"
  repository = local.istio_repo
  chart      = local.istio_chart["ztunnel"]
  version    = var.istio_version
  namespace  = "istio-system"
  wait       = true
  depends_on = [helm_release.istio_cni]
}

# --- Monitoring --------------------------------------------------------------

resource "helm_release" "prometheus" {
  name             = "prometheus"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "prometheus"
  version          = "31.0.2"
  namespace        = "monitoring"
  create_namespace = true
  wait             = true
  values = [yamlencode({
    # Only the server. Its default jobs already scrape what we need:
    #   kubernetes-pods            every pod annotated prometheus.io/scrape (our apps, Istio's Envoys)
    #   kubernetes-nodes-cadvisor  per-container CPU usage and CFS throttling
    alertmanager               = { enabled = false }
    kube-state-metrics         = { enabled = false }
    prometheus-node-exporter   = { enabled = false }
    prometheus-pushgateway     = { enabled = false }
    server = {
      global           = { scrape_interval = "5s", scrape_timeout = "4s", evaluation_interval = "5s" }
      retention        = "1d"
      persistentVolume = { enabled = false }
    }
  })]
}

resource "helm_release" "grafana" {
  name             = "grafana"
  repository       = "https://grafana-community.github.io/helm-charts"
  chart            = "grafana"
  version          = "14.8.0"
  namespace        = "monitoring"
  create_namespace = true
  wait             = true
  values = [yamlencode({
    testFramework = { enabled = false }
    # Nothing to keep (the dashboard is provisioned from a file), and SQLite
    # migrations on a slow disk outlast the liveness probe: keep the data in RAM.
    persistence = { inMemory = { enabled = true } }
    # Local demo: no login, the bulkhead dashboard is the home page.
    "grafana.ini" = {
      "auth.anonymous" = { enabled = true, org_role = "Admin" }
      auth             = { disable_login_form = true }
      dashboards       = { default_home_dashboard_path = "/var/lib/grafana/dashboards/default/bulkhead.json" }
    }
    datasources = {
      "datasources.yaml" = {
        apiVersion = 1
        datasources = [{
          name      = "Prometheus"
          uid       = "prometheus"
          type      = "prometheus"
          url       = "http://prometheus-server.monitoring"
          isDefault = true
          jsonData  = { timeInterval = "5s" }
        }]
      }
    }
    dashboardProviders = {
      "dashboardproviders.yaml" = {
        apiVersion = 1
        providers = [{
          name    = "default"
          folder  = ""
          type    = "file"
          options = { path = "/var/lib/grafana/dashboards/default" }
        }]
      }
    }
    dashboards = {
      default = { bulkhead = { json = file("${path.module}/grafana/bulkhead.json") } }
    }
  })]
  depends_on = [helm_release.prometheus]
}

# --- The demo ----------------------------------------------------------------

resource "helm_release" "shop" {
  name      = "shop"
  chart     = "${path.module}/shop-chart"
  namespace = "default"
  wait      = true
  values    = [yamlencode({ image = var.shop_image })]
  # The chart contains Istio and Gateway API objects, so the mesh must be up first.
  depends_on = [helm_release.ztunnel]
}
