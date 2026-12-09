append_flag() {
  local ns=$1 workload=$2 container=$3 var=$4
  local cur err
  err=$(mktemp)
  if ! cur=$(kubectl -n "$ns" exec "$workload" -c "$container" -- \
      sh -c 'val=$(printenv "$1" 2>/dev/null); rc=$?; if [ "$rc" -eq 0 ]; then printf "%s\n" "$val"; elif [ "$rc" -ne 1 ]; then exit "$rc"; fi' \
      sh "$var" 2>"$err"); then
    printf 'error: could not read %s on %s\n' "$var" "$workload" >&2
    cat "$err" >&2
    rm -f "$err"
    return 1
  fi
  rm -f "$err"
  case " $cur " in
    *" -XX:-UseBASE64Intrinsics "*) printf '%s already set on %s\n' "$var" "$workload" ;;
    *) kubectl -n "$ns" set env "$workload" -c "$container" \
         "$var=${cur:+$cur }-XX:-UseBASE64Intrinsics" ;;
  esac
}
