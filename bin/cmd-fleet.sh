# shellcheck shell=bash
# HomeField CLI: the fleet command (multi-VM status and start/stop sweep). Its
# watch subcommand, the demand scaler, is lib/scaler.sh.

_fleet_json_escape() {
  local s="${1-}"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

fleet_status() {
  local json="${1:-0}"
  local instances=""
  if [ "${EXPLICIT_INSTANCE:-0}" = "1" ]; then
    instances="$INSTANCE"
  else
    if ! instances="$(vm_instances)"; then
      die "could not list HomeField VMs (is Lima installed?)"
    fi
  fi

  if [ -z "$instances" ]; then
    if [ "$json" = "1" ]; then
      printf '{"total":0,"online":0,"idle":0,"busy":0,"offline":0,"vms":[]}\n'
    else
      hf_print "No HomeField VMs found on this Mac."
      fleet_watch_status_line
    fi
    return 0
  fi

  local total=0 online=0 idle=0 busy=0 offline=0
  local json_items=""
  local rows=""
  local inst=""
  local line=""

  while IFS= read -r inst; do
    [ -n "$inst" ] || continue
    INSTANCE="$inst"
    st_collect

    local vm_state="${ST_STATUS:-not created}"
    local runner_name="${ST_NAME:-—}"
    local gh_state="${ST_GH:-—}"
    if [ "$gh_state" = "listed" ]; then
      gh_state="${ST_GH_STATUS:-unknown}"
    fi
    local svc_state="${ST_SVC:-—}"
    local job_state="${ST_JOB:-—}"
    local mode="persistent"
    if [ "$(state_get ephemeral 2>/dev/null || true)" = "1" ]; then
      mode="ephemeral"
    fi

    total=$((total + 1))
    case "$gh_state" in
      online)
        online=$((online + 1))
        case "$job_state" in
          idle|"—")
            idle=$((idle + 1))
            ;;
          running)
            busy=$((busy + 1))
            ;;
        esac
        ;;
      busy)
        online=$((online + 1))
        busy=$((busy + 1))
        ;;
      *)
        offline=$((offline + 1))
        ;;
    esac

    if [ "$json" = "1" ]; then
      local item
      item=$(printf '{"instance":"%s","vm":"%s","runner":"%s","github":"%s","service":"%s","job":"%s","mode":"%s"}' \
        "$(_fleet_json_escape "$inst")" \
        "$(_fleet_json_escape "$vm_state")" \
        "$(_fleet_json_escape "$runner_name")" \
        "$(_fleet_json_escape "$gh_state")" \
        "$(_fleet_json_escape "$svc_state")" \
        "$(_fleet_json_escape "$job_state")" \
        "$(_fleet_json_escape "$mode")")
      if [ -n "$json_items" ]; then
        json_items="${json_items},${item}"
      else
        json_items="$item"
      fi
    else
      printf -v line '%-18s %-10s %-18s %-10s %-10s %-10s %s' \
        "$inst" "$vm_state" "$runner_name" "$gh_state" "$svc_state" "$job_state" "$mode"
      rows="${rows}${line}"$'\n'
    fi
  done <<< "$instances"

  if [ "$json" = "1" ]; then
    printf '{"total":%d,"online":%d,"idle":%d,"busy":%d,"offline":%d,"vms":[%s]}\n' \
      "$total" "$online" "$idle" "$busy" "$offline" "$json_items"
  else
    printf -v line '%-18s %-10s %-18s %-10s %-10s %-10s %s' \
      "INSTANCE" "VM" "RUNNER" "GITHUB" "SERVICE" "JOB" "MODE"
    hf_print "$line"
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      hf_print "$line"
    done <<<"$rows"
    printf -v line 'Fleet: %d total, %d online (%d idle, %d busy), %d offline' \
      "$total" "$online" "$idle" "$busy" "$offline"
    hf_print "$line"
    fleet_watch_status_line
  fi
}

cmd_fleet() {
  local sub="status"
  local json=0
  local -a pass=()

  if [ "$#" -gt 0 ]; then
    case "$1" in
      status | start | stop | watch)
        sub="$1"
        shift
        ;;
      -h | --help)
        usage_for fleet
        return 0
        ;;
      --json)
        sub="status"
        ;;
      -*)
        die "unknown option for fleet: $1"
        ;;
      *)
        die "unknown fleet subcommand: $1 (expected status, start, stop, or watch)"
        ;;
    esac
  fi

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json)
        [ "$sub" = "status" ] || die "--json is only supported with 'fleet status'"
        json=1
        ;;
      --route-local)
        [ "$sub" = "start" ] || die "--route-local is only supported with 'fleet start'"
        pass+=("$1")
        ;;
      --route-hosted)
        [ "$sub" = "stop" ] || die "--route-hosted is only supported with 'fleet stop'"
        pass+=("$1")
        ;;
      --interval)
        [ "$sub" = "watch" ] || die "--interval is only supported with 'fleet watch'"
        pass+=("$1" "${2:?--interval needs a value}")
        shift
        ;;
      --max-ticks)
        [ "$sub" = "watch" ] || die "--max-ticks is only supported with 'fleet watch'"
        pass+=("$1" "${2:?--max-ticks needs a value}")
        shift
        ;;
      -h|--help)
        usage_for fleet
        return 0
        ;;
      *)
        die "unknown option for fleet $sub: $1"
        ;;
    esac
    shift
  done

  case "$sub" in
    status)
      fleet_status "$json"
      ;;
    start)
      vm_dispatch start start_single ${pass[@]+"${pass[@]}"}
      fleet_status 0
      ;;
    stop)
      vm_dispatch stop stop_single ${pass[@]+"${pass[@]}"}
      ;;
    watch)
      cmd_fleet_watch ${pass[@]+"${pass[@]}"}
      ;;
  esac
}
