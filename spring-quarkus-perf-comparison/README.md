# Quarkus load test on Kind

Deploys PostgreSQL and the Quarkus app into the `spring-quarkus-perf-comparison`
namespace of the Kind cluster, waits until Quarkus is ready, then runs Hyperfoil
against `GET /fruits`.

| File | Purpose |
|---|---|
| [deployment.yaml](deployment.yaml) | All Kubernetes resources: namespace, PostgreSQL, Quarkus, Hyperfoil Job |
| [run-test.sh](run-test.sh) | Runs a test with your parameters, shows the Hyperfoil console live, saves results |
| [fixed-load-hf.yml](fixed-load-hf.yml) | Warmup + pause + measured-load benchmark; run it with `--benchmark` |

Images (pulled onto the Kind node on the first run, then reused):

| Role | Image |
|---|---|
| Database | `quay.io/joseph_cho_n/quarkus-postgres:openshift` |
| Quarkus application | `quay.io/joseph_cho_n/spring-quarkus-perf-quarkus3-jvm:v1.0` |
| Load generator | `quay.io/joseph_cho_n/jbang-hyperfoil:latest` |

## Prerequisites

- Docker (running), [kind](https://kind.sigs.k8s.io/docs/user/quick-start/#installation) and `kubectl`
- Internet access to `quay.io` on the first run

You don't need to create a cluster: `run-test.sh` uses an existing Kind
cluster and creates one only if there is none. It also pulls any missing
images onto the cluster before deploying, so the first run on a new cluster
takes a few extra minutes; later runs reuse the cluster and images.

Which cluster it uses (from `kind get clusters`):

| Situation | Cluster used |
|---|---|
| `KIND_CLUSTER=<name>` is set | That one (created if it doesn't exist) |
| `quarkus3-jvm-perf` exists | `quarkus3-jvm-perf` |
| Other Kind clusters exist, e.g. `causa-rca` | The first one listed |
| No Kind cluster at all | A new one, created as `quarkus3-jvm-perf` |

The script prints the cluster it picked (and lists the others) and records it
in each run's `params.env`. To pick a different one:
`KIND_CLUSTER=causa-rca ./run-test.sh`.

Kubeconfig entries alone don't count: an entry such as `kind-causa-rca` left
over from a deleted cluster is ignored. If a cluster exists but your
kubeconfig has no entry for it, the script restores the entry
(`kind export kubeconfig`). If the cluster's node is stopped, it stops and
prints the `docker start ...` command to run.

The script always talks to the chosen cluster (`--context kind-<cluster>`),
whatever your current kubectl context is, and leaves your current context as
it was. The commands below use `kind-<cluster>`; replace `<cluster>` with the
name the script printed, e.g. `kind-quarkus3-jvm-perf`.

## Run a test

```bash
./run-test.sh                                          # built-in benchmark: 2400s, 200 connections
./run-test.sh --duration 2400s --connections 200 --output ./results
```

### Parameters

| Flag | Default | Meaning |
|---|---|---|
| `-d`, `--duration` | benchmark's own (built-in: `2400s`) | Measured load duration: a number plus `ms`, `s`, `m` or `h`, e.g. `90s`, `5m`. Sets `LOAD_DURATION` |
| `-c`, `--connections` | benchmark's own (built-in: `20`) | Concurrent users; each uses its own HTTP connection. Sets `CONNECTIONS` |
| `-b`, `--benchmark` | built-in | Your own Hyperfoil benchmark file, e.g. `fixed-load-hf.yml` |
| `-P NAME=VALUE` | | Any other benchmark parameter; repeatable, e.g. `-P WARMUP_DURATION=30s` |
| `-o`, `--output` | `./results` | Each run is saved in `<output>/<YYYYmmdd-HHMMSS>/`: console log, Hyperfoil HTML report, raw run data |
| `-h`, `--help` | | Show usage |

If the load pod hasn't started within 420 s (e.g. stuck `Pending` for lack of
CPU, or its image can't be pulled), the script shows the pod's status and
latest events, deletes the Job and exits non-zero. Set `LOAD_START_TIMEOUT=<seconds>`
to allow longer.

## Run your own benchmark file (e.g. fixed-load-hf.yml)

```bash
# As designed: 100 connections, 2m warmup, 30s pause, 30s measured load
./run-test.sh --benchmark fixed-load-hf.yml

# Shorter, with your own values
./run-test.sh --benchmark fixed-load-hf.yml --duration 60s --connections 50 \
  -P WARMUP_DURATION=30s -P THREADS=2
```

The script uploads the file for that run only; without `--benchmark` the
built-in benchmark runs again. Parameters are passed as Hyperfoil `-P`
values, and a benchmark uses the ones it declares (`!param NAME default`) and
ignores the rest. The script always adds:

| Parameter | Value | Why |
|---|---|---|
| `PROTOCOL`, `HOST`, `PORT` | `http`, `quarkus3-jvm`, `8080` | Target the Quarkus Service inside the cluster instead of `localhost` |
| `LOAD_MAX_DURATION` | 2 x `--duration` | A phase's `maxDuration` cuts it off, so it needs headroom |
| `WARMUP_MAX_DURATION` | 2 x `WARMUP_DURATION` (if given) | Same reason, for the warmup phase |

Any of these can be overridden with `-P`, e.g. `-P LOAD_MAX_DURATION=5m`. The
parameters used are printed before the console output and saved in
`params.env`.

## What you see

The script deploys everything (or reuses what's running), prints pod status
while PostgreSQL and Quarkus start, then streams the Hyperfoil console output
live while the Job runs:

```
$ ./run-test.sh --duration 15s --connections 10
namespace/spring-quarkus-perf-comparison configured
...
job.batch/hyperfoil-load created
Waiting for PostgreSQL and Quarkus to be ready...
  hyperfoil-load-8wslb               0/1   Init:0/1
  postgresql-64f8cfcb7d-4dstf        1/1   Running
  quarkus3-jvm-7d5ccf88fb-s4mff      1/1   Running

=== Hyperfoil console output (benchmark: built-in) ===
Parameters: CONNECTIONS=10 HOST=quarkus3-jvm LOAD_DURATION=15s LOAD_MAX_DURATION=30s PORT=8080 PROTOCOL=http
SLF4J(W): ...                                  <- harmless logging warnings
Loaded benchmark template quarkus-fruits with these parameters (with defaults):
NAME           DEFAULT  CURRENT (CONTEXT)
LOAD_DURATION  2400s      (not set)
CONNECTIONS    200       (not set)
Uploading...
... done.
Started run 0000
Monitoring run 0000, benchmark quarkus-fruits
Started:    2026/12/11 11:25:05.725
Terminated: 2026/12/11 11:25:20.757
Run statistics persisted in the local filesystem
Total stats from run 0000
PHASE  METRIC     THROUGHPUT     REQUESTS  MEAN     STD_DEV   MAX       p50      p90      p99       p99.9     p99.99    INVALID  TIMEOUTS  ERRORS  BLOCKED
                  2xx            3xx       4xx      5xx       CACHE
----------------------------------------------------------------------------------------------------------------------------------------------------------------
load   getFruits  1225.73 req/s     18424  8.01 ms  18.02 ms  77.59 ms  2.21 ms  6.52 ms  72.35 ms  75.50 ms  77.59 ms        0         0       0     0 ns
                          18424         0        0         0         0
----------------------------------------------------------------------------------------------------------------------------------------------------------------
Report written to /tmp/results/report.html
Copying Hyperfoil report and run data to ./results/20261211-165456/ ...

Load test succeeded.
Results in ./results/20261211-165456/:
  hyperfoil.log
  params.env
  report.html
  run-data
```

How to read it:

- The first table row is throughput, request count and latency; the second row
  counts responses per HTTP status class (2xx, 3xx, 4xx, 5xx).
- The parameter table always shows `(not set)` under `CURRENT (CONTEXT)`, even
  when your values are in effect. The `Parameters:` line above it shows what
  was actually passed; `Started`/`Terminated` are 15 s apart here.
- Between `Started` and `Terminated` Hyperfoil prints nothing, then the full
  table at the end. A long run (e.g. fixed-load-hf.yml's ~3 minutes) is
  silent until it finishes; watch the pods from another terminal if unsure.
- With several phases (fixed-load-hf.yml), the table has one row pair per
  phase, e.g. `warmup` and `loadTest`.
- `Report written to /tmp/results/report.html` is the path inside the pod;
  the script then copies it into your run directory.
- Hyperfoil prints times in UTC; the run directory name uses local time.

Each run directory contains:

- `hyperfoil.log` - the full Hyperfoil console output shown above
- `params.env` - the benchmark and the parameters passed to it
- `report.html` - Hyperfoil's HTML report with charts (self-contained, open it
  in a browser)
- `run-data/` - raw run data: `all.json` (all statistics as JSON) and
  `stats/*.csv`

The script exits non-zero if the load test fails. Hyperfoil itself exits
successfully even when requests fail (e.g. connection errors), so the script
also counts the run as failed - and exits non-zero - when Hyperfoil's output
contains an `Errors:` section. It also exits non-zero, reporting the results
as INCOMPLETE, if `report.html` or `run-data/` couldn't be copied out of the
pod (each copy is tried 3 times).

## Watch from another terminal

```bash
kubectl --context kind-<cluster> -n spring-quarkus-perf-comparison get pods -w
kubectl --context kind-<cluster> -n spring-quarkus-perf-comparison logs -f job/hyperfoil-load
```

## Good to know

- **Warm vs cold JVM:** PostgreSQL and Quarkus keep running between runs, so a
  second run hits an already warmed-up JVM and shows much lower latency. For a
  cold-start run, delete the namespace first (below).
- **Without the script:** `kubectl --context kind-<cluster> apply -f deployment.yaml`
  also runs the test, using the benchmark and parameters of the last
  `run-test.sh` run (or the built-in defaults if it never ran). The console
  output is then only visible with `kubectl logs -f`, and nothing is saved -
  not even the HTML report (see below). To repeat it, delete the Job first: a
  finished Job can't be re-run or changed, and `apply` fails with
  `field is immutable` if its spec changed.
- **How parameters and files reach Hyperfoil:** `run-test.sh` writes the
  parameters to the `hyperfoil-params` ConfigMap; the Job loads it as
  `HF_PARAM_*` env vars, and its command turns those into `-P` parameters for
  the `!param` placeholders. A `--benchmark` file goes into the
  `hyperfoil-custom-benchmark` ConfigMap, which the Job runs instead of the
  built-in benchmark when it exists.
- **How the HTML report is produced:** the Job runs Hyperfoil with
  `--output /tmp/results/report.html` (the image's own entrypoint can't pass
  that option, so the Job replaces it). Files can't be copied out of a finished
  container, so `run-test.sh` creates the `hyperfoil-keep-results` ConfigMap
  just before the Job. The container gets `HF_KEEP_RESULTS=1` from it when it
  starts, so even a run that ends at once is covered, and after the run it
  waits, with no time limit, until the script has copied the report and run
  data. The script deletes that ConfigMap once the container has started, and
  if it stops early on an error it tells the container to exit. With a plain
  `kubectl apply` nobody asks, so the container exits right after the run.
- **Stopping a run:** Ctrl-C (or `kill`, or closing the terminal) stops the
  load, not just the script: it deletes the running Job and waits until its
  pod is gone. The container passes the stop signal on to Hyperfoil, so the
  load ends within seconds. A Job that has already finished is kept.

## Clean up

```bash
# Remove the test resources, keep the cluster (and its pulled images)
kubectl --context kind-<cluster> delete namespace spring-quarkus-perf-comparison

# Or remove the whole Kind cluster - only if it's used just for this test.
# A shared cluster (e.g. causa-rca) would lose everything else running on it.
kind delete cluster --name <cluster>
```
