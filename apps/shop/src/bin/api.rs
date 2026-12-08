//! The shop API. One image, deployed twice by the chart:
//! - `api`: one Deployment serving every route (the monolith)
//! - `api-checkout` + `api-reports`: the same image, split by path at the gateway
//!
//! Routes:
//! - `GET /checkout`         critical: one fast read + one insert, on the `checkout` pool
//! - `GET /report`           slow SQL (`pg_sleep` stands in for a heavy aggregate), on the `reports` pool
//! - `GET /export`           CPU-heavy (hashing), no DB
//! - `GET /recommendations`  calls the `recommendations` service
//!
//! `DB_POOLS` picks the app-layer bulkhead:
//! - `shared`: one pool; `checkout` and `reports` are two names for the same pool
//! - `split`:  one pool per workload; a full `reports` pool fails fast with 503

use axum::{
    Json, Router,
    extract::State,
    http::StatusCode,
    response::{IntoResponse, Response},
    routing::get,
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use shop::env;
use sqlx::{
    PgPool, Postgres,
    pool::{PoolConnection, PoolOptions},
};
use std::{
    sync::Arc,
    time::{Duration, Instant},
};

/// A named connection pool. With `DB_POOLS=shared` both workloads hold a clone of
/// the same `Db`; with `split` each has its own.
#[derive(Clone)]
struct Db {
    name: &'static str,
    pool: PgPool,
}

impl Db {
    async fn connect(
        name: &'static str,
        url: &str,
        size: u32,
        timeout_ms: u64,
    ) -> anyhow::Result<Self> {
        let pool = PoolOptions::<Postgres>::new()
            .max_connections(size)
            // How long a request waits for a free connection before giving up.
            // Shared pool: long (the usual default is 30 s), so requests queue.
            // Reports compartment: short, so overflow is rejected at once (fail fast).
            .acquire_timeout(Duration::from_millis(timeout_ms))
            .connect(url)
            .await?;
        println!("pool {name}: {size} connections, acquire timeout {timeout_ms} ms");
        Ok(Self { name, pool })
    }

    /// Take a connection, or 503 if none frees up within the acquire timeout.
    async fn acquire(&self) -> Result<PoolConnection<Postgres>, ApiError> {
        let waiting = metrics::gauge!("db_pool_waiting", "pool" => self.name);
        waiting.increment(1);
        let start = Instant::now();
        let res = self.pool.acquire().await;
        waiting.decrement(1);
        metrics::histogram!("db_pool_acquire_seconds", "pool" => self.name)
            .record(start.elapsed().as_secs_f64());
        res.map_err(|e| match e {
            sqlx::Error::PoolTimedOut => {
                metrics::counter!("db_pool_timeouts_total", "pool" => self.name).increment(1);
                ApiError::PoolFull(self.name)
            }
            e => ApiError::Db(e),
        })
    }
}

struct AppState {
    checkout: Db,
    reports: Db,
    http: reqwest::Client,
    recommendations_url: String,
    report_seconds: f64,
    export_rounds: u32,
}

type Shared = Arc<AppState>;

enum ApiError {
    PoolFull(&'static str),
    Db(sqlx::Error),
    Upstream(String),
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let (code, msg) = match self {
            ApiError::PoolFull(pool) => (
                StatusCode::SERVICE_UNAVAILABLE,
                format!("no free connection in pool {pool:?}"),
            ),
            ApiError::Db(e) => (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()),
            ApiError::Upstream(e) => (StatusCode::SERVICE_UNAVAILABLE, e),
        };
        (code, Json(json!({ "error": msg }))).into_response()
    }
}

/// The critical path: read a product, record an order. Two fast queries.
async fn checkout_handler(State(s): State<Shared>) -> Result<Json<Value>, ApiError> {
    let mut conn = s.checkout.acquire().await?;
    let product_id: i32 = rand::random_range(1..=1000);
    let (name, price): (String, i32) =
        sqlx::query_as("SELECT name, price_cents FROM products WHERE id = $1")
            .bind(product_id)
            .fetch_one(&mut *conn)
            .await
            .map_err(ApiError::Db)?;
    let (order_id,): (i64,) =
        sqlx::query_as("INSERT INTO orders (product_id, total_cents) VALUES ($1, $2) RETURNING id")
            .bind(product_id)
            .bind(price)
            .fetch_one(&mut *conn)
            .await
            .map_err(ApiError::Db)?;
    Ok(Json(
        json!({ "order_id": order_id, "product": name, "total_cents": price }),
    ))
}

/// A slow analytics query. It holds its connection for `REPORT_SECONDS`.
async fn report_handler(State(s): State<Shared>) -> Result<Json<Value>, ApiError> {
    let mut conn = s.reports.acquire().await?;
    let (orders, revenue): (i64, i64) = sqlx::query_as(
        "SELECT count(*), coalesce(sum(total_cents), 0)::int8 FROM orders, pg_sleep($1)",
    )
    .bind(s.report_seconds)
    .fetch_one(&mut *conn)
    .await
    .map_err(ApiError::Db)?;
    Ok(Json(json!({ "orders": orders, "revenue_cents": revenue })))
}

/// CPU-heavy work, e.g. building and checksumming an export file.
/// Runs on the blocking pool as it should, yet it still eats the pod's CPU quota.
async fn export(State(s): State<Shared>) -> Json<Value> {
    let rounds = s.export_rounds;
    let digest = tokio::task::spawn_blocking(move || {
        let mut h = [0u8; 32];
        for _ in 0..rounds {
            h = Sha256::digest(h).into();
        }
        h
    })
    .await
    .unwrap();
    Json(
        json!({ "rounds": rounds, "checksum": format!("{:02x}{:02x}{:02x}{:02x}", digest[0], digest[1], digest[2], digest[3]) }),
    )
}

/// Calls the recommendations service. A real page would render without the widget
/// on failure; here the failure is passed on as 503 so the load tool can count it.
async fn recommendations(State(s): State<Shared>) -> Result<Json<Value>, ApiError> {
    let res = s
        .http
        .get(&s.recommendations_url)
        .send()
        .await
        .map_err(|e| outcome("error", e.to_string()))?;
    let status = res.status();
    if !status.is_success() {
        let body = res.text().await.unwrap_or_default();
        // Envoy answers an over-limit request itself with 503; its response flag
        // (UO = upstream overflow) shows up in the waypoint's istio_requests_total.
        return Err(outcome(
            "rejected",
            format!("recommendations: {status}: {}", body.trim()),
        ));
    }
    metrics::counter!("recommendations_calls_total", "outcome" => "ok").increment(1);
    res.json()
        .await
        .map(Json)
        .map_err(|e| outcome("error", e.to_string()))
}

fn outcome(kind: &'static str, msg: String) -> ApiError {
    metrics::counter!("recommendations_calls_total", "outcome" => kind).increment(1);
    ApiError::Upstream(msg)
}

/// Publishes each pool's size and idle count once a second.
fn watch_pools(pools: Vec<Db>) {
    tokio::spawn(async move {
        loop {
            for db in &pools {
                let size = db.pool.size() as f64;
                let idle = db.pool.num_idle() as f64;
                metrics::gauge!("db_pool_connections", "pool" => db.name, "state" => "in_use")
                    .set(size - idle);
                metrics::gauge!("db_pool_connections", "pool" => db.name, "state" => "idle")
                    .set(idle);
                metrics::gauge!("db_pool_max", "pool" => db.name)
                    .set(db.pool.options().get_max_connections() as f64);
            }
            tokio::time::sleep(Duration::from_secs(1)).await;
        }
    });
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let prometheus = shop::metrics()?;
    let url = std::env::var("DATABASE_URL")?;
    let mode: String = env("DB_POOLS", "shared".to_string());

    let (checkout, reports) = match mode.as_str() {
        "shared" => {
            let db = Db::connect(
                "shared",
                &url,
                env("POOL_SIZE", 10),
                env("POOL_TIMEOUT_MS", 5000),
            )
            .await?;
            (db.clone(), db)
        }
        "split" => (
            Db::connect(
                "checkout",
                &url,
                env("CHECKOUT_POOL_SIZE", 6),
                env("CHECKOUT_POOL_TIMEOUT_MS", 5000),
            )
            .await?,
            Db::connect(
                "reports",
                &url,
                env("REPORTS_POOL_SIZE", 4),
                env("REPORTS_POOL_TIMEOUT_MS", 50),
            )
            .await?,
        ),
        other => anyhow::bail!("DB_POOLS must be shared or split, got {other:?}"),
    };
    watch_pools(if mode == "shared" {
        vec![checkout.clone()]
    } else {
        vec![checkout.clone(), reports.clone()]
    });

    let state = Arc::new(AppState {
        checkout,
        reports,
        // Per-call timeout: even without a bulkhead nobody should wait forever.
        http: reqwest::Client::builder()
            .timeout(Duration::from_secs(10))
            .build()?,
        recommendations_url: env("RECOMMENDATIONS_URL", "http://recommendations/".to_string()),
        report_seconds: env("REPORT_SECONDS", 2.0),
        export_rounds: env("EXPORT_ROUNDS", 4_000_000),
    });

    let app = Router::new()
        .route("/checkout", get(checkout_handler))
        .route("/report", get(report_handler))
        .route("/export", get(export))
        .route("/recommendations", get(recommendations))
        .with_state(state);

    shop::serve(app, prometheus).await
}
