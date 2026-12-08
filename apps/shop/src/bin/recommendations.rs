//! A recommendations service with fixed capacity, like a model server with
//! `CAPACITY` inference slots. Each request holds a slot for `LATENCY_MS`.
//! Requests beyond capacity wait in an unbounded queue, which is what most
//! servers do by default.
//!
//! This semaphore is the service's *capacity*, not a bulkhead. The bulkhead in
//! scenario 2 sits in front of it, in the mesh.
//!
//! - `GET /`              a list of product ids, after waiting for a slot
//! - `POST /latency?ms=N` changes the time each request takes

use axum::{
    Json, Router,
    extract::{Query, State},
    routing::{get, post},
};
use serde::Deserialize;
use serde_json::{Value, json};
use shop::env;
use std::{
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};
use tokio::sync::Semaphore;

struct AppState {
    slots: Semaphore,
    latency_ms: AtomicU64,
}

type Shared = Arc<AppState>;

async fn recommend(State(s): State<Shared>) -> Json<Value> {
    let queued = metrics::gauge!("recommendations_queued");
    queued.increment(1);
    let _slot = s.slots.acquire().await.unwrap();
    queued.decrement(1);

    let busy = metrics::gauge!("recommendations_busy_slots");
    busy.increment(1);
    tokio::time::sleep(Duration::from_millis(s.latency_ms.load(Ordering::Relaxed))).await;
    busy.decrement(1);

    let ids: Vec<i32> = (0..4).map(|_| rand::random_range(1..=1000)).collect();
    Json(json!({ "product_ids": ids }))
}

#[derive(Deserialize)]
struct Latency {
    ms: u64,
}

async fn set_latency(State(s): State<Shared>, Query(q): Query<Latency>) -> String {
    s.latency_ms.store(q.ms, Ordering::Relaxed);
    println!("latency set to {} ms", q.ms);
    format!("latency {} ms\n", q.ms)
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let prometheus = shop::metrics()?;
    let capacity: usize = env("CAPACITY", 4);
    let latency_ms: u64 = env("LATENCY_MS", 100);
    println!("capacity {capacity} slots, {latency_ms} ms per request");
    metrics::gauge!("recommendations_capacity").set(capacity as f64);

    let state = Arc::new(AppState {
        slots: Semaphore::new(capacity),
        latency_ms: AtomicU64::new(latency_ms),
    });
    let app = Router::new()
        .route("/", get(recommend))
        .route("/latency", post(set_latency))
        .with_state(state);

    shop::serve(app, prometheus).await
}
