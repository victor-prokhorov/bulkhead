# Why a bulkhead?

A ship's hull is split into watertight compartments (bulkheads), so one leak
floods one compartment, not the ship. Services need the same, because most
outages don't start with a crash. They start with **one slow thing that keeps
hold of something everybody shares**:

1. **A slow query holds the DB connection pool.** Checkout waits for a connection a report is sitting on.
2. **A slow dependency builds an endless queue.** Every caller waits in it, including the ones that only needed a quick answer.
3. **One heavy endpoint uses the pod's CPU.** The kernel throttles the whole pod, and every route in it slows down.

A slow dependency is often worse than a dead one. A dead one fails fast. A slow one
takes your resources with it.

A **bulkhead** gives each kind of work its own compartment with a fixed size.
When a compartment is full, new work is **rejected at once** (fail fast) instead
of waiting for, and taking, something shared.

This repo shows one bulkhead per layer, all in the same cluster, on a local
[kind](https://kind.sigs.k8s.io) cluster built with Terraform:

| Layer | Shared thing | Bulkhead | Who enforces it |
|---|---|---|---|
| app | DB connection pool | one [sqlx](https://github.com/launchbadge/sqlx) pool per workload | your code |
| mesh | the queue in front of a dependency | Envoy connection-pool limits ([Istio](https://istio.io) `DestinationRule`) | the waypoint proxy |
| Kubernetes | the pod's CPU | one Deployment per workload, routed by path | the kernel (cgroups) |

It runs the **same load test twice** for each: bulkhead off, then on. Latency
percentiles come from [fortio](https://fortio.org) and live in
[Prometheus](https://prometheus.io) + [Grafana](https://grafana.com).

```bash
cd platforms/kind && terraform init && terraform apply && cd ../..
export KUBECONFIG=$PWD/platforms/kind/kubeconfig
kubectl -n monitoring port-forward svc/grafana 3000:80 &   # http://localhost:3000, no login
```

## Architecture

What `terraform apply` builds:

```mermaid
flowchart LR
  tf["terraform apply<br/>platforms/kind"] --> kind["kind cluster<br/>one node"]
  tf --> img["docker build apps/shop<br/>load the image into the node"]
  tf --> mod["modules/platform<br/>Helm releases"]
  mod --> istio["Istio ambient<br/>istiod, istio-cni, ztunnel"]
  mod --> mon["Prometheus + Grafana<br/>one dashboard"]
  mod --> shop["shop-chart<br/>the demo, every bulkhead off"]
```

What runs in the cluster:

```mermaid
flowchart LR
  subgraph load["namespace load (outside the mesh)"]
    fortio["fortio<br/>load generator"]
  end
  subgraph shop["namespace shop (ambient mesh)"]
    gw["shop-istio<br/>ingress Envoy + HTTPRoute"]
    api["api ×2<br/>every route"]
    ac["api-checkout ×2"]
    ar["api-reports ×1"]
    wp["waypoint<br/>Envoy, L7"]
    rec["recommendations<br/>4 slots"]
    pg[("Postgres")]
  end
  subgraph mon["namespace monitoring"]
    prom["Prometheus"] --> graf["Grafana"]
  end
  fortio --> gw
  gw -- "all paths (pods off)" --> api
  gw -. "/checkout (pods on)" .-> ac
  gw -. "/report, /export (pods on)" .-> ar
  api -- "(1) DB pool(s)" --> pg
  ac --> pg
  ar --> pg
  api -- "(2) /recommendations" --> wp --> rec
  prom -. "scrapes pods + cAdvisor" .-> api
```

- **[`apps/shop`](apps/shop)**: one Rust image (Axum + sqlx + reqwest) with two binaries:
  - [`api`](apps/shop/src/bin/api.rs) serves `/checkout` (critical, 2 fast queries), `/report` (2 s query), `/export` (about 0.2 s of CPU) and `/recommendations`.
  - [`recommendations`](apps/shop/src/bin/recommendations.rs) has a fixed capacity: 4 slots, 100 ms per request, so 40 requests/s at most.
- **`api`, `api-checkout` and `api-reports`** are the same image, deployed three
  times by [one template](modules/platform/shop-chart/templates/api.yaml). Each pod has a CPU limit of 0.5 cores.
- **fortio** sends traffic through the ingress gateway like real users would.
  [`demo/scenario.sh`](demo/scenario.sh) runs a **storm** on the route that goes bad (40 s)
  and a steady **probe** on the route that should stay healthy (20 req/s, starting at +10 s),
  then prints percentiles.
- **[`demo/bulkhead.sh`](demo/bulkhead.sh)** `db|deps|pods on|off` puts up or takes down one bulkhead. The three are independent.

## The commands

| # | Storm | Probe | Question it answers |
|---|---|---|---|
| 0 | none | `/checkout` | `demo/scenario.sh calm`: what is normal? |
| 1 | `/report`, 40 users, 2 s SQL each | `/checkout` | `demo/scenario.sh db`: do slow reports block checkout? |
| 2 | `/recommendations`, 100 req/s (2.5× capacity) | `/recommendations`, 4 req/s | `demo/scenario.sh deps`: what does a user of an overloaded dependency wait for? |
| 3 | `/export`, 40 req/s of CPU work | `/checkout` | `demo/scenario.sh cpu`: does a CPU-heavy route slow down the others? |

The baseline, with nothing else going on:

```
$ demo/scenario.sh calm
traffic          reqs  p50     p90     p99     max     status codes
probe /checkout  400   2.1 ms  2.8 ms  3.5 ms  4.5 ms  200x400
```

## 1. App layer: one DB pool per workload

The `api` pods start with **one pool of 10 connections** per pod. A request
waits up to 5 s for a free connection
([`Db::connect`](apps/shop/src/bin/api.rs#L43-L59)). `/report` and `/checkout`
share that pool.

**Without the bulkhead**, 40 report users want 40 connections and the two pods have 20.
Every connection is busy with a 2 s query, and checkout queues behind the reports:

```
$ demo/scenario.sh db
traffic          reqs  p50      p90      p99      max      status codes
storm /report    420   4292 ms  4905 ms  5494 ms  5670 ms  200x420
probe /checkout  40    2006 ms  2098 ms  2119 ms  2121 ms  200x40
```

Checkout went from **2 ms to 2 s**, and only 40 of the 400 planned checkouts
happened in 20 s. Nothing failed, nothing logged an error. The database was fine
too: it was idle, running `pg_sleep`.

**With the bulkhead**, each pod has two pools: `checkout` (6 connections) and
`reports` (4 connections, **50 ms** acquire timeout). A full reports pool
answers 503 straight away ([`acquire`](apps/shop/src/bin/api.rs#L61-L77)):

```
$ demo/bulkhead.sh db on
db pools: split
$ demo/scenario.sh db
traffic          reqs  p50     p90      p99      max      status codes
storm /report    1567  56 ms   2005 ms  2063 ms  2070 ms  200x168 503x1399
probe /checkout  400   1.6 ms  2.3 ms   2.8 ms   2.9 ms   200x400
```

Checkout is back to **p99 2.8 ms**. Reports still run, 8 at a time (4 per pod).
The rest get a 503 in about 50 ms, so the client can retry later or show
"report is busy". It doesn't hang for 5 s.

The whole change is which pool each route gets ([`main`](apps/shop/src/bin/api.rs#L215-L247)):

```rust
let (checkout, reports) = match mode.as_str() {
    "shared" => { let db = Db::connect("shared", &url, 10, 5000).await?; (db.clone(), db) }
    "split"  => (Db::connect("checkout", &url, 6, 5000).await?,
                 Db::connect("reports",  &url, 4,   50).await?),   // full -> 503 in 50 ms
};
```

The same code in Java is two HikariCP pools. In
[Resilience4j](https://resilience4j.readme.io/docs/bulkhead) it's a `Bulkhead`
around the call.

## 2. Mesh layer: Envoy limits in front of a dependency

`recommendations` can serve 4 requests at a time, 100 ms each. Beyond that,
requests wait in its queue, with no limit, as most servers do by default
([`recommend`](apps/shop/src/bin/recommendations.rs#L36-L49)).
The storm sends 2.5× more than it can handle.

**Without the bulkhead**, the queue grows to about 60 requests, and everyone waits in it:

```
$ demo/scenario.sh deps
traffic                 reqs  p50      p90      p99      max      status codes
storm /recommendations  1618  1342 ms  1638 ms  1704 ms  1711 ms  200x1618
probe /recommendations  24    1667 ms  1699 ms  1707 ms  1708 ms  200x24
```

Every response is a 200, which looks healthy on a status-code dashboard. Yet
each one took **1.7 s** for 100 ms of work. Callers with a 1 s timeout would
see 100% errors *and* still add load.

**With the bulkhead**, the waypoint (Envoy) lets at most **8 requests in flight**
to the service (4 served, 4 queued) and answers the rest itself with 503:

```yaml
# demo/bulkheads/destinationrule.yaml
kind: DestinationRule
spec:
  host: recommendations.shop.svc.cluster.local
  trafficPolicy:
    connectionPool:
      http:
        http2MaxRequests: 8   # requests in flight, HTTP/1.1 included despite the name
```

```
$ demo/bulkhead.sh deps on
deps: Envoy limits on
$ demo/scenario.sh deps
traffic                 reqs  p50     p90     p99     max     status codes
storm /recommendations  3968  2.4 ms  196 ms  205 ms  206 ms  200x1572 503x2396
probe /recommendations  80    2.6 ms  193 ms  201 ms  201 ms  200x27 503x53
```

- Successful requests are about the same in number (1572 + 27 in 40 s, so the service still runs at its 40 req/s), but now take **~200 ms instead of 1.7 s**.
- The overflow fails in **2 ms**. A real page would render without the
  recommendations widget ([`recommendations`](apps/shop/src/bin/api.rs#L164-L188)
  passes the 503 on only so fortio can count it).
- In Prometheus the rejections show up as `istio_requests_total{response_code="503", response_flags="UO"}`
  (UO = *upstream overflow*). That's how you tell "Envoy shed it" from "the service failed".
- No code changed. In Envoy's own docs these limits are called *circuit breakers*.
  What they actually build is a bulkhead: a fixed-size compartment for one destination.

Note the cost: the probe user got 53 rejections out of 80. A bulkhead sheds
work **without picking**. If some callers matter more, give them their own
compartment (separate Service or route with its own limits) or a priority.

## 3. Kubernetes layer: one Deployment per workload

`/export` is CPU work. It runs on tokio's
[blocking pool](apps/shop/src/bin/api.rs#L146-L162) as it should, but that
doesn't help: the **pod** has 0.5 cores (`limits.cpu: 500m`). When the pod uses
its quota, the kernel pauses the whole pod until the next 100 ms period (CFS throttling),
and that includes the threads serving checkout.

**Without the bulkhead**, every path goes to `api`:

```
$ demo/scenario.sh cpu
traffic          reqs  p50      p90      p99      max      status codes
storm /export    181   3550 ms  4217 ms  4472 ms  4500 ms  200x181
probe /checkout  400   2.3 ms   69 ms    99 ms    137 ms   200x400
```

The checkout p50 barely moves, but **p99 goes from 3.5 ms to 99 ms**. That's the
throttle: a checkout that lands while the pod is paused waits for the next period.
Grafana shows the `api` pods throttled 100% of the time.

**With the bulkhead**, the same image is deployed twice and the gateway splits by path:

```yaml
# demo/bulkheads/routes-split.yaml
kind: HTTPRoute
spec:
  rules:
    - matches: [{ path: { type: PathPrefix, value: /checkout } }]
      backendRefs: [{ name: api-checkout, port: 80 }]
    - matches: [{ path: { type: PathPrefix, value: /report } }, { path: { type: PathPrefix, value: /export } }]
      backendRefs: [{ name: api-reports, port: 80 }]
```

```
$ demo/bulkhead.sh pods on
pods: split by path
$ demo/scenario.sh cpu
traffic          reqs  p50      p90      p99       max       status codes
storm /export    90    7557 ms  9602 ms  11540 ms  12800 ms  200x90
probe /checkout  400   2.1 ms   2.8 ms   3 ms      4.5 ms    200x400
```

Checkout: **p99 3 ms**, as if nothing were happening. Exports got *slower*
(p50 3.5 s → 7.6 s). They used to borrow CPU from both `api` pods, which was the
problem, and now have one 0.5-core pod. That's the point of a compartment. How
big each compartment is becomes a decision you make (replicas, limits, an HPA on
`api-reports`), not something decided by whoever sends the most traffic.

This is also the strongest bulkhead: separate pods get separate CPU, memory, DB
pools, thread pools and crash domains, all at once. It costs more pods, more
connections and more things to deploy.

## Watching it in Grafana

`kubectl -n monitoring port-forward svc/grafana 3000:80`, then open
http://localhost:3000. The *Bulkhead* dashboard is the home page. The run above, from top to bottom:

![Grafana dashboard during the run above](docs/grafana.png)

- **Top:** `/checkout` latency. The big hill (about 20:23) is scenario 1 without a bulkhead. With the bulkhead and in scenario 3, the lines stay flat at the bottom.
- **Scenario 1:** the shared pool sits at 20/20 in use with 24 requests waiting. After the split, `reports` is full (8) and `checkout` is idle.
- **Scenario 2:** the queue inside `recommendations` reaches 62. With the limit on it stays at 4 or below, and Envoy's `503 UO` rate appears.
- **Scenario 3:** CPU per pod is capped at 0.5 and throttled at 100%. First this happens to the `api` pods, then only to `api-reports`.

Every percentile is `histogram_quantile` over the app's own histogram
(`http_server_request_duration_seconds`, buckets from 1 ms to 10 s, [`lib.rs`](apps/shop/src/lib.rs)).

## Jargon

| Term | Meaning | Here |
|---|---|---|
| **Bulkhead** | A fixed-size compartment for one kind of work, so it can't use resources the others need. | all three layers |
| **Compartment** | One unit of isolation: a pool, a connection limit, a Deployment. | `reports` pool, Envoy limit, `api-reports` |
| **Fail fast** | Reject at once when full, instead of queueing. A quick "no" frees the caller. | 50 ms acquire timeout, Envoy 503 |
| **Load shedding** | Dropping work you can't serve in time, on purpose, to protect the work you can. | the 503s in scenarios 1 and 2 |
| **Blast radius** | How much breaks when one part fails. A bulkhead makes it smaller. | |
| **Queueing** | Work waiting for a shared resource. Latency grows with the queue; nothing logs an error. | shared pool, unlimited queue |
| **CFS throttling** | The kernel pausing a container that used its CPU quota for the current 100 ms period. | `container_cpu_cfs_throttled_periods_total` |
| **UO** | Envoy response flag *upstream overflow*: rejected by a connection pool limit. | `istio_requests_total{response_flags="UO"}` |

## Bulkhead vs. its neighbours

They answer different questions, and production setups usually stack them:

| Pattern | Question | Limits |
|---|---|---|
| **Timeout** | How long do *I* wait for one call? | time per call |
| **Retry** | Should I try again? | (adds load: pair it with a budget) |
| **Circuit breaker** | This dependency is failing, should I stop calling it for a while? | calls, over time, based on errors |
| **Rate limiter** | How many calls per second may *this client* make? | rate |
| **Bulkhead** | How much of *my* capacity may this one kind of work hold at once? | concurrency |

Retries and bulkheads work against each other. A 503 from a full compartment
means "come back later", and a client that retries it right away fills the
compartment again. Retry those with backoff and a budget, or not at all.

## Where you've seen bulkheads already

- **[service-mesh](https://github.com/victor-prokhorov/service-mesh)**: the same
  waypoint that does retries there enforces the connection pool limits here
  (scenario 2). In sidecar mode the limit sits in each caller's sidecar instead,
  so it applies per calling pod, not globally.
- **[workflow-orchestrator](https://github.com/victor-prokhorov/workflow-orchestrator)**:
  a Temporal **task queue** per activity type, each polled by its own workers
  with `max_concurrent_activity_task_executions`, is a bulkhead. Slow LLM calls
  can't take the slots the publish steps need. Using one queue for everything is the
  "shared pool" of scenario 1.
- **Kubernetes** itself: `ResourceQuota` per namespace, `PriorityClass`, a
  separate node pool for critical workloads. These are the same idea at larger
  scale ("cells" when you split whole stacks).

## What a bulkhead doesn't fix

- **The next shared thing.** Here, Postgres. Both pools hit the same database;
  if reports were CPU-heavy *in Postgres*, checkout would still slow down. The
  next compartment is a read replica for reports, or PgBouncer pools per app.
- **Sizing.** Too small a compartment rejects work it could have served, too large
  lets it take resources from the others. Start from measured capacity
  (`recommendations`: 4 slots → 8 in flight) and watch the 503 rate.
- **Which requests get dropped.** Shedding is blind. In scenario 2 the probe user lost
  most of their requests to the storm.

## Summary

| | Without a bulkhead | With a bulkhead | What it took |
|---|---|---|---|
| Slow SQL vs checkout | checkout p99 **2.1 s**, 90% fewer checkouts | checkout p99 **2.8 ms**; reports beyond 8 at a time get 503 in 50 ms | [two pools](apps/shop/src/bin/api.rs#L221-L247) |
| Overloaded dependency | every caller waits **1.7 s** | served in **~200 ms**, overflow 503 in 2 ms | [8 lines of YAML](demo/bulkheads/destinationrule.yaml) |
| CPU-heavy route | checkout p99 **99 ms** (throttled pod) | checkout p99 **3 ms**; exports slower | [an HTTPRoute](demo/bulkheads/routes-split.yaml) + a second Deployment |

## Where things are

| File | What |
|---|---|
| [`apps/shop/src/bin/api.rs`](apps/shop/src/bin/api.rs) | The API: routes, the `Db` pool wrapper, shared vs. split pools |
| [`apps/shop/src/bin/recommendations.rs`](apps/shop/src/bin/recommendations.rs) | A dependency with fixed capacity |
| [`apps/shop/src/lib.rs`](apps/shop/src/lib.rs) | Metrics (latency histogram, buckets), serving |
| [`demo/scenario.sh`](demo/scenario.sh) | fortio storm + probe, prints percentiles |
| [`demo/bulkhead.sh`](demo/bulkhead.sh) | Turns each bulkhead on or off |
| [`demo/bulkheads/`](demo/bulkheads) | The mesh and Kubernetes bulkheads as YAML |
| [`modules/platform/main.tf`](modules/platform/main.tf) | Istio (ambient), Prometheus, Grafana, the shop chart |
| [`modules/platform/shop-chart/`](modules/platform/shop-chart) | Postgres, the three API Deployments, recommendations, gateway, waypoint, fortio |
| [`modules/platform/grafana/bulkhead.json`](modules/platform/grafana/bulkhead.json) | The dashboard |
| [`platforms/kind/main.tf`](platforms/kind/main.tf) | kind cluster, image build and load |

Knobs: [`shop-chart/values.yaml`](modules/platform/shop-chart/values.yaml) (pool sizes and timeouts, query
duration, CPU work, recommendations capacity). `POST /latency?ms=N` on `recommendations` slows it down at runtime.

## Notes from building it

- **fortio fires in sync.** Without `-uniform`, all 64 connections of a
  `-qps 100` run send at the same instant every 640 ms. Each burst got 8 slots
  and 56 rejections, so the service looked like it ran at a third of its capacity.
  Real users don't arrive in sync, so [`scenario.sh`](demo/scenario.sh) uses `-uniform`.
- **`istio-release.storage.googleapis.com` answered 403** from this machine;
  `istio_chart_dir` in [`terraform.tfvars`](platforms/kind/terraform.tfvars) points Terraform
  at local chart `.tgz` files instead. Remove it to use the official repo.
- **Slow disk:** like in service-mesh, `ram_disk = true` keeps the node's images in RAM.
  Grafana also keeps its SQLite database in memory: its startup migrations outlasted the liveness probe on an HDD.

```bash
cd platforms/kind && terraform destroy   # remove everything
```
