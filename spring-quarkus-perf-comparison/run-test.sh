#!/usr/bin/env bash
# =============================================================================
# run-test.sh - run the Quarkus load test on Kind with custom parameters
# =============================================================================
# Uses an existing Kind cluster (quarkus3-jvm-perf if present, otherwise any
# other, e.g. causa-rca) and creates "quarkus3-jvm-perf" only if there is no
# Kind cluster at all. Then pulls the images onto it, deploys (or reuses)
# PostgreSQL + Quarkus from deployment.yaml, starts a fresh Hyperfoil Job -
# with the built-in benchmark or your own benchmark file - streams the
# Hyperfoil console output live, and saves it together with Hyperfoil's HTML
# report and raw run data under the output directory.
#
#   ./run-test.sh [--duration 2400s] [--connections 200] [--output ./results]
#                 [--benchmark FILE] [-P NAME=VALUE ...]
#
# KIND_CLUSTER=<name> picks the Kind cluster explicitly (created if missing).
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANIFEST="${SCRIPT_DIR}/deployment.yaml"
NAMESPACE="spring-quarkus-perf-comparison"
JOB="hyperfoil-load"
KEEP_CM="hyperfoil-keep-results"                   # asks the Job to wait for the copy
DEFAULT_CLUSTER="quarkus3-jvm-perf"                # preferred / created if none exist
PROVIDER="${KIND_EXPERIMENTAL_PROVIDER:-docker}"   # container runtime under kind
CLUSTER=""                                         # chosen by ensure_cluster
CONTEXT=""                                         # kind-<CLUSTER>, set with it
# Seconds the load container may take to start (pod scheduled, image there,
# init container done). Longer than the init container's own 300 s wait for
# Quarkus, which fails the Job with a clearer message first.
LOAD_START_TIMEOUT="${LOAD_START_TIMEOUT:-420}"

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
JOB_CREATED=""         # set once this run has created the load Job
STREAM_PID=""          # background console stream, see stream_console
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
(built-in benchmark: 2400s, 200 connections).

Ctrl-C stops the load too: it deletes the running Job and waits for its pod.

Kind cluster: uses ${DEFAULT_CLUSTER} if it exists, otherwise the first existing
Kind cluster (see 'kind get clusters'); creates ${DEFAULT_CLUSTER} only if
there is no Kind cluster at all.

Environment:
  KIND_CLUSTER              Use this Kind cluster instead (created if missing)
  LOAD_START_TIMEOUT        Seconds the load pod may take to start before the
                            run is stopped as failed (default: 420)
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
    if ! [[ "$LOAD_START_TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
        echo "Invalid LOAD_START_TIMEOUT '$LOAD_START_TIMEOUT' (seconds, positive integer)" >&2; exit 1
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

# Choose the Kind cluster (sets CLUSTER and CONTEXT), from the clusters that
# really exist - `kind get clusters`, not kubeconfig entries, which can be
# leftovers of deleted clusters:
#   1. KIND_CLUSTER, if set
#   2. quarkus3-jvm-perf, if it exists (earlier runs and pulled images live there)
#   3. otherwise the first existing Kind cluster, e.g. causa-rca
#   4. no Kind cluster at all: quarkus3-jvm-perf, which ensure_cluster creates
select_cluster() {
    local existing="$1"
    if [ -n "${KIND_CLUSTER:-}" ]; then
        CLUSTER="$KIND_CLUSTER"
    elif grep -qx "$DEFAULT_CLUSTER" <<<"$existing"; then
        CLUSTER="$DEFAULT_CLUSTER"
    elif [ -n "$existing" ]; then
        CLUSTER=$(head -n 1 <<<"$existing")
    else
        CLUSTER="$DEFAULT_CLUSTER"
    fi
    CONTEXT="kind-${CLUSTER}"
}

# Make sure the chosen Kind cluster exists and is reachable: create it only if
# it doesn't exist, and restore its kubeconfig entry if the cluster exists but
# this kubeconfig doesn't know it (e.g. another user or a reset ~/.kube/config).
ensure_cluster() {
    local prev existing others
    prev=$(kubectl config current-context 2>/dev/null || true)
    existing=$(kind get clusters 2>/dev/null || true)
    select_cluster "$existing"

    if ! grep -qx "$CLUSTER" <<<"$existing"; then
        echo "No Kind cluster '${CLUSTER}' found - creating it (takes about a minute)..."
        kind create cluster --name "$CLUSTER" --wait 2m
        restore_context "$prev"
    else
        others=$(grep -vx "$CLUSTER" <<<"$existing" | paste -sd ' ' - || true)
        echo "Using existing Kind cluster '${CLUSTER}'."
        if [ -n "$others" ] && [ -z "${KIND_CLUSTER:-}" ]; then
            echo "  (other Kind clusters: ${others} - choose one with KIND_CLUSTER=<name>)"
        fi
        if ! kubectl config get-contexts -o name | grep -qx "$CONTEXT"; then
            echo "Restoring its missing kubeconfig entry..."
            kind export kubeconfig --name "$CLUSTER" >/dev/null 2>&1
            restore_context "$prev"
        fi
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
        printf 'CLUSTER=%q\n' "$CLUSTER"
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

# Deploy and start a fresh load Job. A finished Job can't be re-run, so delete
# the old one (waiting for its pod to go). Then apply everything except the Job
# and wait until every Deployment has finished rolling out - after a change to
# deployment.yaml the old Quarkus pod keeps serving until the new one is ready,
# and the load must not hit the pod that is about to be replaced. Only then
# ask for the results to be kept and create the Job. Unchanged PostgreSQL /
# Quarkus keep running, so repeated runs hit an already warm JVM.
start_job() {
    local selector="app.kubernetes.io/component=load-generator" deploy
    kube delete job "$JOB" --ignore-not-found --cascade=foreground --wait=true >/dev/null
    kubectl --context "$CONTEXT" apply -f "$MANIFEST" -l "${selector/=/!=}"
    echo "Waiting for PostgreSQL and Quarkus to be ready..."
    for deploy in $(kube get deploy -o name); do
        kube rollout status "$deploy" --timeout=10m
    done
    request_results
    JOB_CREATED=1          # from here on, Ctrl-C deletes the Job (on_signal)
    kubectl --context "$CONTEXT" apply -f "$MANIFEST" -l "$selector"
}

# Ask the Hyperfoil container to stay up after the run until fetch_results has
# copied its report and run data (see the Job's command in deployment.yaml).
# The request is the HF_KEEP_RESULTS env var from the hyperfoil-keep-results
# ConfigMap. Because it exists before the Job, the container has it from its
# start, so even a benchmark that ends in a second waits for the copy.
request_results() {
    kube create configmap "$KEEP_CM" --from-literal=HF_KEEP_RESULTS=1 \
        --dry-run=client -o yaml | kube apply -f - >/dev/null
}

# Delete the request once the Hyperfoil container has started - it read the
# ConfigMap into its environment then. Left in place, it would make a later
# plain `kubectl apply -f deployment.yaml` Job wait for a copy nobody makes.
withdraw_request() {
    kube delete configmap "$KEEP_CM" --ignore-not-found >/dev/null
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

# Print why the load pod hasn't started: its status (e.g. Pending,
# ImagePullBackOff, Init:0/1) and the events of this Job and its pod (e.g.
# FailedScheduling: Insufficient cpu, Failed to pull image, or FailedCreate
# when no pod could be created at all). Events are matched by object UID, so
# those of earlier runs' Jobs and pods with the same names are left out, and
# sorted by creation time - scheduler events have no lastTimestamp.
show_load_pod_diagnostics() {
    local uid
    echo "--- Load pod status:" >&2
    kube get pod -l job-name="$JOB" -o wide >&2 || true
    echo "--- Events of the load Job and its pod:" >&2
    for uid in $(kube get job "$JOB" -o jsonpath='{.metadata.uid}' 2>/dev/null) \
               $(kube get pod -l job-name="$JOB" -o jsonpath='{.items[*].metadata.uid}' 2>/dev/null); do
        kube get events --field-selector "involvedObject.uid=${uid}" \
            --sort-by=.metadata.creationTimestamp >&2 || true
    done
}

# Wait until the Hyperfoil container starts (its init container double-checks
# that Quarkus is ready), then withdraw the keep-results request it has now
# read. Prints pod status whenever it changes. Fails if the Job fails before
# the load starts, or - after showing why - if the container hasn't started
# within LOAD_START_TIMEOUT (pod stuck Pending, image can't be pulled, ...);
# the Job is then deleted so it can't start the load later, unwatched.
wait_for_load_start() {
    echo "Starting the load Job..."
    local state pods last="" deadline=$((SECONDS + LOAD_START_TIMEOUT))
    while true; do
        pods=$(kube get pods --no-headers 2>/dev/null | awk '{printf "  %-34s %-5s %s\n", $1, $2, $3}')
        [ "$pods" != "$last" ] && { echo "$pods"; echo; last="$pods"; }

        state=$(kube get pod -l job-name="$JOB" \
            -o jsonpath='{.items[0].status.containerStatuses[0].state}' 2>/dev/null || true)
        case "$state" in
            *running*)    withdraw_request; return 0 ;;
            # The container waits for the copy, so it only ends this early if
            # it was killed (e.g. OOMKilled) - its files are gone with it.
            *terminated*) withdraw_request
                          echo "WARNING: Hyperfoil container already exited; only the console log is saved" >&2
                          return 0 ;;
        esac

        if [ "$(job_state)" = failed ]; then
            withdraw_request
            echo "Load Job failed before Hyperfoil started:" >&2
            kube logs "job/$JOB" -c wait-for-quarkus --tail=5 >&2 || true
            return 1
        fi

        if [ "$SECONDS" -ge "$deadline" ]; then
            echo "Load container did not start within ${LOAD_START_TIMEOUT}s" \
                 "(set LOAD_START_TIMEOUT to wait longer)." >&2
            show_load_pod_diagnostics
            withdraw_request
            stop_job
            return 1
        fi
        sleep 2
    done
}

# Let the waiting Hyperfoil container exit, so the Job completes. $1 is
# "fetched" to confirm its report and run data were saved, or "not-fetched"
# to give up on them.
release_job() {
    kube exec "$(job_pod)" -c hyperfoil -- touch "/tmp/results-$1"
}

# Print the required results missing from the run directory, space-separated
# (nothing when complete): a non-empty report.html, and run-data with all.json.
# Checks the files themselves - kubectl cp doesn't reliably fail when it
# copied nothing.
missing_results() {
    local missing=()
    [ -s "${RUN_DIR}/report.html" ] || missing+=(report.html)
    [ -f "${RUN_DIR}/run-data/all.json" ] || missing+=(run-data)
    echo "${missing[*]}"
}

# Copy a file or directory ($2) out of the Hyperfoil container in pod $1 to
# $3, which is cleared before each try. Up to 3 tries: kubectl cp can fail on
# a passing API or network error.
copy_from_pod() {
    local pod="$1" src="$2" dest="$3"
    for _ in 1 2 3; do
        rm -rf "$dest"
        kube cp -c hyperfoil "${pod}:${src}" "$dest" >/dev/null 2>&1 && [ -e "$dest" ] && return 0
        sleep 2
    done
    return 1
}

# Copy Hyperfoil's HTML report and raw run data out of the container, which
# waits for this without a time limit. Confirm the copy only once both are
# saved; otherwise warn, and give up on them so the container still exits
# (report_result then fails the run as incomplete). The container would wait
# forever without either answer, so retry telling it a few times.
fetch_results() {
    local pod missing answer=fetched
    pod=$(job_pod)
    echo "Copying Hyperfoil report and run data to ${RUN_DIR}/ ..."
    copy_from_pod "$pod" /tmp/results/report.html "${RUN_DIR}/report.html" || true
    copy_from_pod "$pod" /tmp/hyperfoil/run/0000 "${RUN_DIR}/run-data" || true
    missing=$(missing_results)
    if [ -n "$missing" ]; then
        echo "WARNING: could not save ${missing}; the run will be reported as incomplete" >&2
        answer=not-fetched
    fi
    for _ in 1 2 3 4 5; do
        release_job "$answer" >/dev/null 2>&1 && return 0
        sleep 2
    done
    echo "WARNING: could not tell the load Job to finish; press Ctrl-C to stop waiting" >&2
}

# On any exit, don't leave the load Job waiting for a copy that won't happen:
# withdraw a request its container hasn't read yet, and release the container
# if the Job hasn't finished (after an error; on Ctrl-C on_signal has already
# deleted the Job).
cleanup() {
    [ -n "$CONTEXT" ] || return 0          # stopped before choosing a cluster
    withdraw_request 2>/dev/null || true
    if [ -z "$(job_state)" ]; then
        release_job not-fetched >/dev/null 2>&1 || true
    fi
}

# Delete the load Job and wait until its pod is gone, so no load keeps hitting
# Quarkus after this script stops. The foreground cascade only removes the Job
# once its pod has terminated; the pod check catches a delete that timed out.
stop_job() {
    echo "Stopping the load Job and waiting for its pod to stop..." >&2
    kube delete job "$JOB" --ignore-not-found --cascade=foreground --wait=true \
        --timeout=90s >/dev/null 2>&1 || true
    kube wait --for=delete pod -l job-name="$JOB" --timeout=30s >/dev/null 2>&1 || true
    if [ -n "$(kube get pod -l job-name="$JOB" -o name 2>/dev/null)" ]; then
        echo "WARNING: the load pod is still stopping; check with:" >&2
        echo "  kubectl --context ${CONTEXT} -n ${NAMESPACE} get pods -l job-name=${JOB}" >&2
    else
        echo "Load Job deleted; its pod has stopped." >&2
    fi
}

# Ctrl-C, kill or a closed terminal: stop the load as well, not just this
# script - the Job would otherwise keep running in the cluster. A Job that has
# already finished is kept. Further signals are ignored so the stop can't be
# cut short; its kubectl calls are time-limited. Exits via cleanup (EXIT trap).
on_signal() {
    trap '' INT TERM HUP
    echo >&2
    if [ -n "$STREAM_PID" ]; then kill "$STREAM_PID" 2>/dev/null || true; fi
    if [ -n "$JOB_CREATED" ] && [ -z "$(job_state)" ]; then
        stop_job
    fi
    exit "$1"
}

# Stream the Hyperfoil console output live and save a copy to the run directory.
# When the container prints RESULTS_READY, copy the report and run data.
# The stream runs in the background while the script waits for it: bash runs
# a signal handler only after the foreground command ends, which here would be
# the end of the benchmark, but it interrupts `wait` straight away.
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
    done &
    STREAM_PID=$!
    wait "$STREAM_PID"
    STREAM_PID=""
}

# Succeed if the saved Hyperfoil output has an "Errors:" section (colour codes
# stripped first).
hyperfoil_reported_errors() {
    [ -f "${RUN_DIR}/hyperfoil.log" ] \
        && sed 's/\x1b\[[0-9;]*[A-Za-z]//g' "${RUN_DIR}/hyperfoil.log" | grep -q '^Errors:'
}

# Wait for the Job's final state, then report it and list the saved files.
# Hyperfoil exits 0 - so the Job succeeds - even when requests fail; its output
# then has an "Errors:" section. Returns failure (the script exits non-zero)
# if the Job failed or didn't finish, Hyperfoil reported errors, or the report
# or run data wasn't saved.
report_result() {
    local state="" f rc=0 missing
    for _ in $(seq 30); do
        state=$(job_state)
        [ -n "$state" ] && break
        sleep 2
    done
    missing=$(missing_results)
    echo
    if [ "$state" != succeeded ]; then
        echo "Load test ${state:-did not report a result within 60s}."
        rc=1
    else
        if hyperfoil_reported_errors; then
            echo "Load test FAILED: Hyperfoil reported errors (see 'Errors:' above)."
            rc=1
        fi
        if [ -n "$missing" ]; then
            echo "Load test results INCOMPLETE: ${missing} could not be saved (see warnings above)."
            rc=1
        fi
        if [ "$rc" -eq 0 ]; then
            echo "Load test succeeded."
        fi
    fi
    echo "Results in ${RUN_DIR}/:"
    for f in "$RUN_DIR"/*; do echo "  ${f##*/}"; done
    return "$rc"
}

# Entry point: run each step in order; any failure stops the script.
main() {
    trap cleanup EXIT
    trap 'on_signal 130' INT     # Ctrl-C
    trap 'on_signal 143' TERM    # kill
    trap 'on_signal 129' HUP     # terminal closed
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
