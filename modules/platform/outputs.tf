output "try_it" {
  description = "Commands to see the bulkheads in action. Full walkthrough: README.md."
  value       = <<-EOT
    # Grafana (no login): http://localhost:3000
    kubectl -n monitoring port-forward svc/grafana 3000:80 &

    # Each scenario: a storm on one route, a steady probe on /checkout; prints percentiles
    demo/scenario.sh db       # slow SQL holds the DB pool
    demo/scenario.sh deps     # slow dependency (recommendations)
    demo/scenario.sh cpu      # CPU-heavy export starves the pod

    # Put up / take down each bulkhead, then run the scenario again
    demo/bulkhead.sh db   on|off   # one DB pool per workload       (app)
    demo/bulkhead.sh deps on|off   # Envoy connection pool limits   (mesh)
    demo/bulkhead.sh pods on|off   # one Deployment per workload    (Kubernetes)
  EOT
}
