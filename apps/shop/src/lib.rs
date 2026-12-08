//! Shared by both binaries: Prometheus metrics, request timing, serving.

use axum::{
    Router,
    extract::{MatchedPath, Request},
    middleware::{self, Next},
    response::Response,
    routing::get,
};
use metrics_exporter_prometheus::{Matcher, PrometheusBuilder, PrometheusHandle};
use std::time::Instant;

/// Latency buckets in seconds. Fine-grained from 1 ms to 10 s, so that
/// `histogram_quantile` in Grafana gives usable p50 / p95 / p99.
const BUCKETS: &[f64] = &[
    0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.15, 0.2, 0.3, 0.5, 0.75, 1.0, 1.5, 2.0,
    3.0, 5.0, 7.5, 10.0,
];

/// Every request: one sample in `http_server_request_duration_seconds{route, status}`.
async fn record(req: Request, next: Next) -> Response {
    let route = req
        .extensions()
        .get::<MatchedPath>()
        .map(|p| p.as_str().to_owned())
        .unwrap_or_else(|| "unmatched".into());
    let start = Instant::now();
    let res = next.run(req).await;
    metrics::histogram!(
        "http_server_request_duration_seconds",
        "route" => route,
        "status" => res.status().as_u16().to_string(),
    )
    .record(start.elapsed().as_secs_f64());
    res
}

/// Installs the Prometheus recorder. Call it first: metrics recorded before
/// it are dropped.
pub fn metrics() -> anyhow::Result<PrometheusHandle> {
    Ok(PrometheusBuilder::new()
        .set_buckets_for_metric(Matcher::Suffix("_seconds".into()), BUCKETS)?
        .install_recorder()?)
}

/// Wraps `app` with request timing and adds `GET /metrics` and `GET /healthz`,
/// then serves it on `0.0.0.0:8080` until SIGTERM.
pub async fn serve(app: Router, prometheus: PrometheusHandle) -> anyhow::Result<()> {
    let app = app
        .route_layer(middleware::from_fn(record))
        .route("/metrics", get(move || async move { prometheus.render() }))
        .route("/healthz", get(|| async { "ok\n" }));

    let listener = tokio::net::TcpListener::bind("0.0.0.0:8080").await?;
    println!("listening on :8080");
    axum::serve(listener, app)
        .with_graceful_shutdown(async {
            use tokio::signal::unix::{SignalKind, signal};
            signal(SignalKind::terminate()).unwrap().recv().await;
        })
        .await?;
    Ok(())
}

/// Reads an env var, falling back to `default`.
pub fn env<T: std::str::FromStr>(key: &str, default: T) -> T {
    std::env::var(key)
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(default)
}
