#!/usr/bin/env bash
# =============================================================================
# run-test.sh - run the Quarkus load test on Kind with custom parameters
# =============================================================================
# Uses the Kind cluster "quarkus3-jvm-perf" (creating it if it doesn't exist),
# pulls the images onto it, deploys (or reuses) PostgreSQL + Quarkus from
# deployment.yaml, starts a fresh Hyperfoil Job - with the built-in benchmark
# or your own benchmark file - streams the Hyperfoil console output live, and
# saves it together with Hyperfoil's HTML report and raw run data under the
# output directory.
#
#   ./run-test.sh [--duration 20s] [--connections 20] [--output ./results]
#                 [--benchmark FILE] [-P NAME=VALUE ...]
#
# KIND_CLUSTER overrides the Kind cluster name (default: quarkus3-jvm-perf).
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANIFEST="${SCRIPT_DIR}/deployment.yaml"
NAMESPACE="spring-quarkus-perf-comparison"
JOB="hyperfoil-load"
CLUSTER="${KIND_CLUSTER:-quarkus3-jvm-perf}"
CONTEXT="kind-${CLUSTER}"                          # context name kind creates
PROVIDER="${KIND_EXPERIMENTAL_PROVIDER:-docker}"   # container runtime under kind

# In-cluster target, passed to every benchmark as PROTOCOL/HOST/PORT.
TARGET_HOST="quarkus3-jvm"
TARGET_PORT="8080"

# Empty DURATION/CONNECTIONS/BENCHMARK = use the benchmark's own defaults /
# the built-in benchmark.
DURATION=""
CONNECTIONS=""
BENCHMARK=""
OUTPUT_DIR="./results"
RUN_DIR=""
EXTRA_PARAMS=()        # NAME=VALUE pairs given with -P
declare -A PARAMS=()   # final Hyperfoil template parameters for this run

# Print usage help.
usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

  -d, --duration DURATION   Measured load duration, e.g. 30s, 5m (sets LOAD_DURATION)
  -c, --connections N       Concurrent users, one HTTP connection each (sets CONNECTIONS)
  -b, --benchmark FILE      Hyperfoil benchmark file to run instead of the built-in one
  -P NAME=VALUE             Any other benchmark parameter; repeatable,
                            e.g. -P WARMUP_DURATION=30s -P THREADS=2
  -o, --output DIR          Directory for run results: console log, HTML report,
                            run data (default: ${OUTPUT_DIR})
  -h, --help                Show this help

Without --duration / --connections the benchmark's own defaults apply
(built-in benchmark: 20s, 20 connections).

The Kind cluster is created if it doesn't exist yet.

Environment:
  KIND_CLUSTER              Kind cluster name (default: quarkus3-jvm-perf)
EOF
}

# Run kubectl against the Kind cluster, inside the benchmark namespace.
kube() {
    kubectl --context "$CONTEXT" -n "$NAMESPACE" "$@"
}

# Read command-line flags into the settings above.
parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            -d|--duration)    DURATION="${2:?--duration needs a value}"; shift 2 ;;
            -c|--connections) CONNECTIONS="${2:?--connections needs a value}"; shift 2 ;;
            -b|--benchmark)   BENCHMARK="${2:?--benchmark needs a file}"; shift 2 ;;
            -o|--output)      OUTPUT_DIR="${2:?--output needs a value}"; shift 2 ;;
            -P)               EXTRA_PARAMS+=("${2:?-P needs NAME=VALUE}"); shift 2 ;;
            -P*)              EXTRA_PARAMS+=("${1#-P}"); shift ;;   # -PNAME=VALUE form
            -h|--help)        usage; exit 0 ;;
            *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
        esac
    done
}

# Succeed if $1 is a Hyperfoil duration this script understands (e.g. 30s, 2m).
is_duration() {
    [[ "$1" =~ ^[0-9]+(ms|s|m|h)$ ]]
}

# Print a Hyperfoil duration doubled, keeping its unit (30s -> 60s, 2m -> 4m).
double_duration() {
    [[ "$1" =~ ^([0-9]+)(ms|s|m|h)$ ]]
    echo "$(( BASH_REMATCH[1] * 2 ))${BASH_REMATCH[2]}"
}

# Reject values Hyperfoil would not accept, before touching the cluster.
validate_args() {
    if [ -n "$DURATION" ] && ! is_duration "$DURATION"; then
        echo "Invalid --duration '$DURATION' (use e.g. 30s, 5m)" >&2; exit 1
    fi
    if [ -n "$CONNECTIONS" ] && ! [[ "$CONNECTIONS" =~ ^[1-9][0-9]*$ ]]; then
        echo "Invalid --connections '$CONNECTIONS' (positive integer)" >&2; exit 1
    fi
    if [ -n "$BENCHMARK" ] && [ ! -r "$BENCHMARK" ]; then
        echo "Benchmark file not found: $BENCHMARK" >&2; exit 1
    fi
    local p
    for p in "${EXTRA_PARAMS[@]}"; do
        if ! [[ "$p" =~ ^[A-Za-z_][A-Za-z0-9_]*=.*$ ]]; then
            echo "Invalid -P '$p' (use NAME=VALUE)" >&2; exit 1
        fi
    done
}

# Fail early with a clear message if a required tool is missing.
require_tools() {
    local tool missing=0
    for tool in kind kubectl "$PROVIDER"; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            echo "Required tool not found: $tool" >&2
            missing=1
        fi
    done
    if [ "$missing" -ne 0 ]; then
        echo "Install the missing tools (see README.md) and try again." >&2
        exit 1
    fi
}

# Switch kubectl's current context back to $1 (if there was one). kind switches
# it to the cluster it creates or exports; this script doesn't need that since
# it always passes --context, and other kubectl sessions shouldn't be redirected.
restore_context() {
    if [ -n "$1" ] && [ "$1" != "$CONTEXT" ]; then
        kubectl config use-context "$1" >/dev/null
        echo "Kept your current kubectl context '$1' (this script uses --context ${CONTEXT})."
    fi
}

# Make sure the Kind cluster exists and is reachable: create it if missing, and
# restore its kubeconfig entry if the cluster exists but this kubeconfig
# doesn't know it (e.g. a different user or a reset ~/.kube/config).
ensure_cluster() {
    local prev
    prev=$(kubectl config current-context 2>/dev/null || true)
    if ! kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
        echo "Kind cluster '${CLUSTER}' not found - creating it (takes about a minute)..."
        kind create cluster --name "$CLUSTER" --wait 2m
        restore_context "$prev"
    elif ! kubectl config get-contexts -o name | grep -qx "$CONTEXT"; then
        echo "Kind cluster '${CLUSTER}' exists but has no kubeconfig entry - restoring it..."
        kind export kubeconfig --name "$CLUSTER" >/dev/null 2>&1
        restore_context "$prev"
    else
        echo "Using existing Kind cluster '${CLUSTER}'."
    fi

    if ! kubectl --context "$CONTEXT" get --raw=/readyz --request-timeout=10s >/dev/null 2>&1; then
        echo "Kind cluster '${CLUSTER}' is not reachable. If its node is stopped, start it with:" >&2
        echo "  ${PROVIDER} start ${CLUSTER}-control-plane" >&2
        exit 1
    fi
}

# Pull every image used in deployment.yaml onto each Kind node, skipping images
# already there, so pods don't wait on downloads (and the Job's 5-minute wait
# for Quarkus doesn't run out) on a fresh cluster.
pull_images() {
    local images node image
    images=$(grep -oE 'image: *[^ ]+' "$MANIFEST" | awk '{print $2}' | sort -u)
    for node in $(kind get nodes --name "$CLUSTER"); do
        for image in $images; do
            if ! "$PROVIDER" exec "$node" crictl inspecti "$image" >/dev/null 2>&1; then
                echo "Pulling ${image} onto ${node}..."
                "$PROVIDER" exec "$node" crictl pull "$image" >/dev/null
            fi
        done
    done
}

# Set MAX (e.g. LOAD_MAX_DURATION) to twice the DUR parameter, unless MAX was
# given. maxDuration is a hard cap that cuts a phase off, so it needs headroom.
derive_max_duration() {
    local dur="$1" max="$2"
    if [ -n "${PARAMS[$dur]:-}" ] && [ -z "${PARAMS[$max]:-}" ] && is_duration "${PARAMS[$dur]}"; then
        PARAMS[$max]=$(double_duration "${PARAMS[$dur]}")
    fi
}

# Work out the Hyperfoil template parameters for this run. A benchmark uses the
# parameters it declares and ignores the rest, so the same set drives the
# built-in benchmark and files like fixed-load-hf.yml. -P values win.
build_params() {
    PARAMS[PROTOCOL]="http"
    PARAMS[HOST]="$TARGET_HOST"
    PARAMS[PORT]="$TARGET_PORT"
    if [ -n "$CONNECTIONS" ]; then PARAMS[CONNECTIONS]="$CONNECTIONS"; fi
    if [ -n "$DURATION" ]; then PARAMS[LOAD_DURATION]="$DURATION"; fi

    local p
    for p in "${EXTRA_PARAMS[@]}"; do
        PARAMS["${p%%=*}"]="${p#*=}"
    done

    derive_max_duration LOAD_DURATION LOAD_MAX_DURATION
    derive_max_duration WARMUP_DURATION WARMUP_MAX_DURATION
}

# Print the Hyperfoil parameters as sorted NAME=VALUE lines.
print_params() {
    local name
    for name in "${!PARAMS[@]}"; do
        printf '%s=%q\n' "$name" "${PARAMS[$name]}"
    done | sort
}

# Create a timestamped run directory and record the benchmark and parameters.
prepare_output() {
    RUN_DIR="${OUTPUT_DIR}/$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$RUN_DIR"
    {
        printf 'BENCHMARK=%q\n' "${BENCHMARK:-built-in}"
        printf 'CONTEXT=%q\n' "$CONTEXT"
        printf 'NAMESPACE=%q\n' "$NAMESPACE"
        print_params
    } > "${RUN_DIR}/params.env"
}

# Store the run parameters in the hyperfoil-params ConfigMap. The Job loads it
# as HF_PARAM_* env vars, which its command turns into Hyperfoil -P parameters.
# The namespace has to exist before the ConfigMap can be created in it.
set_load_params() {
    kubectl --context "$CONTEXT" create namespace "$NAMESPACE" --dry-run=client -o yaml \
        | kubectl --context "$CONTEXT" apply -f - >/dev/null
    local args=() name
    for name in "${!PARAMS[@]}"; do
        args+=("--from-literal=HF_PARAM_${name}=${PARAMS[$name]}")
    done
    kube create configmap hyperfoil-params "${args[@]}" --dry-run=client -o yaml \
        | kube apply -f - >/dev/null
}

# Upload the --benchmark file as the hyperfoil-custom-benchmark ConfigMap, which
# the Job runs instead of the built-in benchmark. Without --benchmark, delete it
# so the built-in benchmark runs.
set_benchmark() {
    if [ -n "$BENCHMARK" ]; then
        kube create configmap hyperfoil-custom-benchmark \
            --from-file=benchmark.hf.yaml="$BENCHMARK" --dry-run=client -o yaml \
            | kube apply -f - >/dev/null
    else
        kube delete configmap hyperfoil-custom-benchmark --ignore-not-found >/dev/null
    fi
}

# Start a fresh load Job. A finished Job can't be re-run, so delete the old one
# (waiting for its pod to go) and re-apply the manifest. PostgreSQL and Quarkus
# are left running when unchanged, so repeated runs hit an already warm JVM.
start_job() {
    kube delete job "$JOB" --ignore-not-found --cascade=foreground --wait=true >/dev/null
    kubectl --context "$CONTEXT" apply -f "$MANIFEST"
}

# Print the name of the load Job's pod.
job_pod() {
    kube get pod -l job-name="$JOB" -o jsonpath='{.items[0].metadata.name}'
}

# Print "succeeded" or "failed" once the load Job has finished, else nothing.
job_state() {
    local status
    status=$(kube get job "$JOB" -o jsonpath='{.status.succeeded}/{.status.failed}' 2>/dev/null || true)
    case "$status" in
        [1-9]*/*) echo succeeded ;;
        */[1-9]*) echo failed ;;
    esac
}

# Wait until the Hyperfoil container starts, i.e. until the Job's init container
# has seen Quarkus become ready. Prints pod status whenever it changes, and
# fails if the Job fails before the load starts.
wait_for_load_start() {
    echo "Waiting for PostgreSQL and Quarkus to be ready..."
    local state pods last=""
    while true; do
        pods=$(kube get pods --no-headers 2>/dev/null | awk '{printf "  %-34s %-5s %s\n", $1, $2, $3}')
        [ "$pods" != "$last" ] && { echo "$pods"; echo; last="$pods"; }

        state=$(kube get pod -l job-name="$JOB" \
            -o jsonpath='{.items[0].status.containerStatuses[0].state}' 2>/dev/null || true)
        case "$state" in
            *running*)    request_results; return 0 ;;
            *terminated*) echo "WARNING: Hyperfoil already finished; only the console log is saved" >&2
                          return 0 ;;
        esac

        if [ "$(job_state)" = failed ]; then
            echo "Load Job failed before Hyperfoil started:" >&2
            kube logs "job/$JOB" -c wait-for-quarkus --tail=5 >&2 || true
            return 1
        fi
        sleep 2
    done
}

# Ask the Hyperfoil container to stay up after the run (see the Job's command
# in deployment.yaml), so its report and run data can still be copied out.
request_results() {
    kube exec "$(job_pod)" -c hyperfoil -- touch /tmp/fetch-results \
        || echo "WARNING: could not request the report; only the console log will be saved" >&2
}

# Copy Hyperfoil's HTML report and raw run data out of the still-running
# container, then tell it to exit. Copy failures only warn: the console log is
# saved either way.
fetch_results() {
    local pod
    pod=$(job_pod)
    echo "Copying Hyperfoil report and run data to ${RUN_DIR}/ ..."
    kube cp -c hyperfoil "${pod}:/tmp/results/report.html" "${RUN_DIR}/report.html" >/dev/null 2>&1 \
        || echo "WARNING: could not copy report.html" >&2
    kube cp -c hyperfoil "${pod}:/tmp/hyperfoil/run/0000" "${RUN_DIR}/run-data" >/dev/null 2>&1 \
        || echo "WARNING: could not copy the run data" >&2
    kube exec "$pod" -c hyperfoil -- touch /tmp/results-fetched || true
}

# Stream the Hyperfoil console output live and save a copy to the run directory.
# When the container prints RESULTS_READY, copy the report and run data.
stream_console() {
    echo "=== Hyperfoil console output (benchmark: ${BENCHMARK:-built-in}) ==="
    echo "Parameters: $(print_params | tr '\n' ' ')"
    kube logs -f "job/$JOB" -c hyperfoil | while IFS= read -r line || [ -n "$line" ]; do
        if [ "$line" = "RESULTS_READY" ]; then
            fetch_results
        else
            printf '%s\n' "$line"
            printf '%s\n' "$line" >> "${RUN_DIR}/hyperfoil.log"
        fi
    done
}

# Wait for the Job's final state, then report it and list the saved files.
# Hyperfoil exits 0 even when requests fail, so also warn when its output has
# an "Errors:" section. Exits non-zero if the Job failed.
report_result() {
    local state="" f
    for _ in $(seq 30); do
        state=$(job_state)
        [ -n "$state" ] && break
        sleep 2
    done
    echo
    if [ "$state" = succeeded ] && [ -f "${RUN_DIR}/hyperfoil.log" ] \
        && sed 's/\x1b\[[0-9;]*[A-Za-z]//g' "${RUN_DIR}/hyperfoil.log" | grep -q '^Errors:'; then
        echo "Load test finished, but Hyperfoil reported errors (see 'Errors:' above)."
    else
        echo "Load test ${state:-did not report a result within 60s}."
    fi
    echo "Results in ${RUN_DIR}/:"
    for f in "$RUN_DIR"/*; do echo "  ${f##*/}"; done
    [ "$state" = succeeded ]
}

# Entry point: run each step in order; any failure stops the script.
main() {
    parse_args "$@"
    validate_args
    require_tools
    ensure_cluster
    pull_images
    build_params
    prepare_output
    set_load_params
    set_benchmark
    start_job
    wait_for_load_start
    stream_console
    report_result
}

main "$@"
