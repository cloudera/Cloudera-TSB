#!/usr/bin/env bash
# For every Running container in the current kubectl context, record the three
# CVE-2026-114938 checks:
#   java -version
#   grep -o avx512vbmi /proc/cpuinfo | head -1
#   jcmd <pid> VM.flags -all | grep -E 'UseAVX|UseBASE64Intrinsics'
# Containers where `java` is missing, or where that exec fails, are omitted.
# The CPU and jcmd checks run only after `java -version` succeeds. java writes
# the version to stderr; both streams are captured.
# Each record names the env var that are to be changed to carry -XX:-UseBASE64Intrinsics, and the current value of that var. Spark driver and executor pods name the Spark
# configuration keys instead of a container env var.

set -euo pipefail

TIMEOUT=15
JOBS=8
OUTPUT=""
NAMESPACE=""

# The fourth field is the pod's "component" label, when set. Airflow task pods
# use that label (worker) and a container named base.
POD_TEMPLATE='{{range .items}}{{$ns := .metadata.namespace}}{{$pod := .metadata.name}}{{$component := ""}}{{range $k, $v := .metadata.labels}}{{if eq $k "component"}}{{$component = $v}}{{end}}{{end}}{{range .status.containerStatuses}}{{if .state.running}}{{$ns}} {{$pod}} {{.name}} {{$component}}{{"\n"}}{{end}}{{end}}{{end}}'

usage() {
  cat <<'EOF'
Usage: java-scan.sh [-n namespace] [-o file] [-t seconds] [-j jobs]

In every Running container, run `java -version`. Where that succeeds, also run:
  grep -o avx512vbmi /proc/cpuinfo | head -1
  jcmd <pid> VM.flags -all | grep -E 'UseAVX|UseBASE64Intrinsics'
PIDs are java processes in that container. A failed follow-up check is recorded
as unknown and does not drop the java -version record.
Each record includes jvm_option_env, the variable to append
-XX:-UseBASE64Intrinsics to, and jvm_option_env_value, its current value.

  -n namespace   Limit the scan to one namespace. Default: all namespaces.
  -o file        Output file. Default: ./java-versions-<context>-<utc>.txt
  -t seconds     Per-exec timeout. java -version and the follow-up checks each
                 get this timeout. Default: 15.
  -j jobs        Parallel containers. Default: 8.
  -h             Show this help.
EOF
}

die() {
  printf 'error: %s\n' "$1" >&2
  exit 1
}

require_positive_int() {
  local name=$1 value=$2
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || die "$name must be a positive integer, got '$value'"
}

while getopts ':n:o:t:j:h' opt; do
  case "$opt" in
    n) NAMESPACE=$OPTARG ;;
    o) OUTPUT=$OPTARG ;;
    t) TIMEOUT=$OPTARG ;;
    j) JOBS=$OPTARG ;;
    h) usage; exit 0 ;;
    :) die "option -$OPTARG requires a value" ;;
    *) usage >&2; exit 1 ;;
  esac
done
shift $((OPTIND - 1))
[[ $# -eq 0 ]] || die "unexpected argument: $1"

command -v kubectl >/dev/null 2>&1 || die "kubectl is not installed"
command -v timeout >/dev/null 2>&1 || die "timeout is not installed"
require_positive_int "timeout" "$TIMEOUT"
require_positive_int "jobs" "$JOBS"

if [[ -n "$NAMESPACE" ]]; then
  [[ "$NAMESPACE" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || die "invalid namespace '$NAMESPACE'"
fi

CONTEXT=$(kubectl config current-context) || die "kubectl has no current context"
if [[ -z "$OUTPUT" ]]; then
  safe_context=$(printf '%s' "$CONTEXT" | tr -c 'A-Za-z0-9._-' '-')
  OUTPUT="java-versions-${safe_context}-$(date -u +%Y%m%dT%H%M%SZ).txt"
fi
output_dir=$(dirname -- "$OUTPUT")
[[ -d "$output_dir" ]] || die "output directory does not exist: $output_dir"

RESULTS_DIR=$(mktemp -d)
trap 'rm -rf "$RESULTS_DIR"' EXIT

list_running_containers() {
  if [[ -n "$NAMESPACE" ]]; then
    kubectl get pods -n "$NAMESPACE" --field-selector=status.phase=Running -o go-template="$POD_TEMPLATE"
  else
    kubectl get pods -A --field-selector=status.phase=Running -o go-template="$POD_TEMPLATE"
  fi
}

# POSIX shell, executed inside the container. `$` is for that shell.
CHECKS_SCRIPT=$(cat <<'EOF'
echo '--- jvm option env ---'
if [ -n "$1" ]; then
  val=$(printenv "$1" 2>/dev/null || true)
  if [ -n "$val" ]; then
    printf '%s\n' "$val"
  else
    echo '(unset)'
  fi
else
  echo '(none)'
fi
echo '--- avx512vbmi ---'
if ! command -v grep >/dev/null 2>&1 || ! command -v head >/dev/null 2>&1; then
  echo '(command not found)'
elif [ ! -r /proc/cpuinfo ]; then
  echo '(cpuinfo unreadable)'
else
  cpu=$(grep -o avx512vbmi /proc/cpuinfo | head -1 || true)
  if [ -n "$cpu" ]; then
    printf '%s\n' "$cpu"
  else
    echo '(empty)'
  fi
fi
echo '--- jcmd VM.flags ---'
if ! command -v jcmd >/dev/null 2>&1; then
  echo '(jcmd not found)'
  exit 0
fi
pids=""
for cmdline in /proc/[0-9]*/cmdline; do
  [ -r "$cmdline" ] || continue
  pid=${cmdline#/proc/}
  pid=${pid%/cmdline}
  raw=$(tr '\0' ' ' < "$cmdline" 2>/dev/null || true)
  exe=${raw%% *}
  base=${exe##*/}
  if [ "$base" = "java" ]; then
    pids="$pids $pid"
  fi
done
if [ -z "$pids" ]; then
  echo '(no application java process)'
  exit 0
fi
for pid in $pids; do
  echo "--- pid $pid ---"
  flags=$(jcmd "$pid" VM.flags -all 2>&1 | grep -E 'UseAVX|UseBASE64Intrinsics' || true)
  if [ -n "$flags" ]; then
    printf '%s\n' "$flags"
  else
    echo '(no matching flags)'
  fi
done
exit 0
EOF
)

# Variable that must carry -XX:-UseBASE64Intrinsics for this pod.
# A Spark driver or executor returns the two Spark configuration keys.
jvm_option_env() {
  local pod=$1 container=$2 component=$3
  case "$container" in
    dex-base-sdx-discovery|*sdx-discovery*|*sdx-sidecar*) printf '%s\n' JDK_JAVA_OPTIONS; return ;;
    spark-history-server) printf '%s\n' JDK_JAVA_OPTIONS; return ;;
    livy) printf '%s\n' LIVY_SERVER_JAVA_OPTS; return ;;
    pipelines|dex-pipelines) printf '%s\n' JDK_JAVA_OPTIONS; return ;;
    airflow-connections|airflowapi|webserver|scheduler|airflow-webserver)
      printf '%s\n' JAVA_TOOL_OPTIONS
      return
      ;;
    tgtgen) printf '%s\n' JDK_JAVA_OPTIONS; return ;;
    dbus-wxm-client) printf '%s\n' JVM_OPTS; return ;;
    configtemplate) printf '%s\n' JDK_JAVA_OPTIONS; return ;;
    safari) printf '%s\n' SAFARI_JAVA_OPTS; return ;;
    rss|dex-rss) printf '%s\n' RSS_JAVA_OPTS; return ;;
    knox) printf '%s\n' KNOX_GATEWAY_MEM_OPTS; return ;;
    spark-kubernetes-driver|spark-kubernetes-executor|spark-container)
      printf '%s\n' 'spark.driver.defaultJavaOptions spark.executor.defaultJavaOptions'
      return
      ;;
    base)
      if [[ "$component" == worker || "$pod" == *airflow* ]]; then
        printf '%s\n' JAVA_TOOL_OPTIONS
        return
      fi
      ;;
  esac
  case "$pod" in
    # Spark names executor pods <app>-exec-<id>, not <app>-executor.
    *driver*|*executor*|*-exec-*)
      printf '%s\n' 'spark.driver.defaultJavaOptions spark.executor.defaultJavaOptions'
      return
      ;;
    *knox*) printf '%s\n' KNOX_GATEWAY_MEM_OPTS; return ;;
    *-shs|*-shs-*) printf '%s\n' JDK_JAVA_OPTIONS; return ;;
    *-pipelines|*-pipelines-*) printf '%s\n' JDK_JAVA_OPTIONS; return ;;
    *airflow*) printf '%s\n' JAVA_TOOL_OPTIONS; return ;;
    *safari*) printf '%s\n' SAFARI_JAVA_OPTS; return ;;
    *dbus-wxm*) printf '%s\n' JVM_OPTS; return ;;
    *tgtgen*) printf '%s\n' JDK_JAVA_OPTIONS; return ;;
    *coredns*) printf '%s\n' JDK_JAVA_OPTIONS; return ;;
    *-rss|*-rss-*) printf '%s\n' RSS_JAVA_OPTS; return ;;
    *-livy|*-livy-*) printf '%s\n' LIVY_SERVER_JAVA_OPTS; return ;;
  esac
  if [[ "$component" == worker ]]; then
    printf '%s\n' JAVA_TOOL_OPTIONS
    return
  fi
  printf '%s\n' unknown
}

# First line after the jvm-option marker in the follow-up command output.
jvm_option_env_value() {
  local checks=$1 line section=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$section" == value ]]; then
      printf '%s\n' "$line"
      return 0
    fi
    if [[ "$line" == "--- jvm option env ---" ]]; then
      section=value
    fi
  done <<< "$checks"
  printf '%s\n' unknown
}

print_jvm_option_env() {
  local env_var=$1 value=$2
  printf 'jvm_option_env: %s\n' "$env_var"
  if [[ "$env_var" =~ ^[A-Z][A-Z0-9_]*$ ]]; then
    printf 'jvm_option_env_value: %s\n' "$value"
  fi
}

# Read the follow-up command output and print the CPU and JVM-flag conditions.
# java_version is the first line of `java -version` and is not scored.
summarize_conditions() {
  local version=$1 checks=$2
  local line section="" cpu="unknown" version_line
  local pid="" intrinsics="" useavx=""
  local pid_count=0 yes_count=0 no_count=0 unknown_count=0
  local pid_report="" decoder rollup

  version_line=${version%%$'\n'*}
  [[ -n "$version_line" ]] || version_line="unknown"

  flush_pid() {
    [[ -n "$pid" ]] || return 0
    # UseBASE64Intrinsics=false closes the accelerated decoder on its own.
    if [[ "$intrinsics" == false ]]; then
      decoder=no
      no_count=$((no_count + 1))
    elif [[ -z "$intrinsics" || -z "$useavx" ]]; then
      decoder=unknown
      unknown_count=$((unknown_count + 1))
    elif [[ "$intrinsics" == true && "$useavx" -gt 2 ]]; then
      decoder=yes
      yes_count=$((yes_count + 1))
    else
      decoder=no
      no_count=$((no_count + 1))
    fi
    pid_count=$((pid_count + 1))
    pid_report+="pid ${pid}: UseBASE64Intrinsics=${intrinsics:-unknown} UseAVX=${useavx:-unknown} accelerated_decoder=${decoder}"$'\n'
    pid=""
    intrinsics=""
    useavx=""
  }

  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
      "--- avx512vbmi ---")
        flush_pid
        section=cpu
        continue
        ;;
      "--- jcmd VM.flags ---")
        flush_pid
        section=jcmd
        continue
        ;;
      "--- pid "*)
        flush_pid
        pid=${line#--- pid }
        pid=${pid% ---}
        section=pid
        continue
        ;;
    esac
    case "$section" in
      cpu)
        case "$line" in
          avx512vbmi) cpu=present ;;
          "(empty)") cpu=absent ;;
          *) cpu=unknown ;;
        esac
        section=done-cpu
        ;;
      pid)
        if [[ "$line" =~ UseBASE64Intrinsics[[:space:]]*=[[:space:]]*(true|false) ]]; then
          intrinsics=${BASH_REMATCH[1]}
        fi
        if [[ "$line" =~ (^|[^[:alnum:]_])UseAVX[[:space:]]*=[[:space:]]*([0-9]+) ]]; then
          useavx=${BASH_REMATCH[2]}
        fi
        ;;
    esac
  done <<< "$checks"
  flush_pid

  if (( yes_count > 0 )); then
    rollup=yes
  elif (( unknown_count > 0 || pid_count == 0 )); then
    rollup=unknown
  else
    rollup=no
  fi

  printf '%s\n' '--- conditions ---'
  printf 'java_version: %s\n' "$version_line"
  printf 'avx512vbmi: %s\n' "$cpu"
  if [[ -n "$pid_report" ]]; then
    printf '%s' "$pid_report"
  fi
  printf 'accelerated_decoder: %s\n' "$rollup"
}

scan_one() {
  local ns=$1 pod=$2 container=$3 component=$4
  local version rc checks checks_rc key env_var env_arg env_value
  env_var=$(jvm_option_env "$pod" "$container" "$component")
  env_arg=""
  if [[ "$env_var" =~ ^[A-Z][A-Z0-9_]*$ ]]; then
    env_arg=$env_var
  fi
  set +e
  version=$(timeout "$TIMEOUT" kubectl exec -n "$ns" "$pod" -c "$container" -- java -version 2>&1)
  rc=$?
  set -e
  if [[ "$rc" -ne 0 ]]; then
    printf 'skip %s/%s (%s) rc=%s\n' "$ns" "$pod" "$container" "$rc" >&2
    return 0
  fi
  set +e
  checks=$(timeout "$TIMEOUT" kubectl exec -n "$ns" "$pod" -c "$container" -- sh -c "$CHECKS_SCRIPT" sh "$env_arg" 2>&1)
  checks_rc=$?
  set -e
  if [[ "$checks_rc" -eq 0 && -n "$env_arg" ]]; then
    env_value=$(jvm_option_env_value "$checks")
  else
    env_value=unknown
  fi
  key=$(printf '%s__%s__%s' "$ns" "$pod" "$container" | tr -c 'A-Za-z0-9._-' '_')
  {
    printf '== %s/%s (%s) ==\n' "$ns" "$pod" "$container"
    printf '%s\n' '--- java -version ---'
    printf '%s\n' "$version"
    if [[ "$checks_rc" -eq 0 ]]; then
      printf '%s\n' "$checks"
      summarize_conditions "$version" "$checks"
    else
      printf '%s\n' "--- checks failed rc=${checks_rc} ---"
      printf '%s\n' "$checks"
      printf '%s\n' '--- conditions ---'
      printf 'java_version: %s\n' "${version%%$'\n'*}"
      printf 'avx512vbmi: unknown\n'
      printf 'accelerated_decoder: unknown\n'
    fi
    print_jvm_option_env "$env_var" "$env_value"
  } > "${RESULTS_DIR}/${key}.txt"
  printf 'java %s/%s (%s) checks=%s env=%s\n' "$ns" "$pod" "$container" "$checks_rc" "$env_var" >&2
  return 0
}

mapfile -t targets < <(list_running_containers)
printf 'context %s, running containers %s\n' "$CONTEXT" "${#targets[@]}" >&2

if ((${#targets[@]} > 0)); then
  for target in "${targets[@]}"; do
    [[ -n "$target" ]] || continue
    # namespace, pod, and container names cannot contain spaces.
    read -r ns pod container component <<<"$target"
    [[ -n "${container:-}" ]] || die "bad target line: $target"
    while (( $(jobs -pr | wc -l) >= JOBS )); do
      wait -n || true
    done
    scan_one "$ns" "$pod" "$container" "${component:-}" &
  done
fi
wait || true

body=$(mktemp)
hit_count=0
while IFS= read -r hit; do
  [[ -n "$hit" ]] || continue
  cat "$hit" >> "$body"
  printf '\n' >> "$body"
  hit_count=$((hit_count + 1))
done < <(find "$RESULTS_DIR" -type f | LC_ALL=C sort)

{
  printf '# context: %s\n' "$CONTEXT"
  printf '# scanned_at: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '# running_containers: %s\n' "${#targets[@]}"
  printf '# containers_with_java: %s\n' "$hit_count"
  printf '%s\n' '# checks: java -version; grep -o avx512vbmi /proc/cpuinfo | head -1; jcmd <pid> VM.flags -all'
  printf '%s\n' '# avx512vbmi present means the grep printed avx512vbmi. absent means it printed nothing.'
  printf '%s\n' '# accelerated_decoder yes means UseBASE64Intrinsics=true and UseAVX greater than 2.'
  printf '%s\n' '# no means UseBASE64Intrinsics=false, or both flags were read and that pair is not met. false is enough on its own.'
  printf '%s\n' '# unknown means the check did not run, UseBASE64Intrinsics was not read, or it is true and UseAVX was not read. java_version is not scored.'
  printf '%s\n' '# jvm_option_env is the variable to append -XX:-UseBASE64Intrinsics to. Append it to jvm_option_env_value.'
  printf '%s\n' '# A Spark driver or executor names spark.driver.defaultJavaOptions and spark.executor.defaultJavaOptions instead.'
  if [[ -n "$NAMESPACE" ]]; then
    printf '# namespace: %s\n' "$NAMESPACE"
  fi
  printf '\n'
  cat "$body"
} > "$OUTPUT"
rm -f "$body"

printf 'wrote %s (%s containers with java)\n' "$OUTPUT" "$hit_count" >&2


