#!/usr/bin/env bash
# The LaunchAgents: the route watcher, the webhook receiver and the update
# schedule write, load and unload their plists here. Each command keeps its own
# plist path, label, environment and messages.

# What a demand scaler's tick reads: the online wait of its wake from zero, and
# its own tuning. A tick is the same tick whether the route
# watcher's loop or a webhook delivery starts it, so both agents bake this one
# list: launchd does not inherit a shell's environment, and a variable baked
# into one agent only would give the two different policies.
# shellcheck disable=SC2034  # read by cmd-routewatch.sh and cmd-webhook.sh
TICK_ENV_VARS="HOMEFIELD_WATCH_WAKE_WAIT HOMEFIELD_WATCH_WAKE_ROUNDS HOMEFIELD_WATCH_WAKE_BACKOFF HOMEFIELD_SCALE_INTERVAL HOMEFIELD_SCALE_TICK_BUDGET HOMEFIELD_SCALE_WAIT HOMEFIELD_SCALE_IDLE HOMEFIELD_SCALE_MAX HOMEFIELD_SCALE_ZERO"

xml_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

# plist_env <plist> <key>: the value the plist bakes for an environment
# key, or nothing when it does not. A refresh (upgrade --auto-route calls
# webhook_agent_install again) must not drop a setting the setup baked and
# this shell does not carry: a lost tunnel name or state dir would
# silently point the receiver somewhere else. A plist edited with `defaults
# write` is binary: it is converted first, and one that cannot be is a failure,
# so that a caller about to rewrite the file does not take it for "not set".
plist_env() {
  local magic="" xml
  [ -f "$1" ] || return 0
  IFS= read -r -n 6 magic <"$1" || true
  if [ "$magic" = bplist ]; then
    xml="$(plutil -convert xml1 -o - "$1" 2>/dev/null)" || {
      hf_print --stderr "homefield: could not read the settings saved in $1; it was left as it is (delete it to start from the defaults)"
      return 1
    }
  else
    xml="$(cat "$1")" || return 1
  fi
  printf '%s\n' "$xml" | sed -n "/<key>$2<\/key>/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}" |
    sed -e 's/&lt;/</g' -e 's/&gt;/>/g' -e 's/&amp;/\&/g'
}

# agent_env_add <key> <value>: add one entry to AGENT_ENV_XML, the environment
# launch_agent_write bakes after PATH; an empty value adds nothing.
# agent_env_reset starts a new agent's.
AGENT_ENV_XML=""
agent_env_reset() { AGENT_ENV_XML=""; }
agent_env_add() {
  [ -n "$2" ] || return 0
  AGENT_ENV_XML="${AGENT_ENV_XML}    <key>$1</key>"$'\n'"    <string>$(xml_escape "$2")</string>"$'\n'
}

# agent_env_from_shell <name...>: agent_env_add for each variable, as this shell
# has it.
agent_env_from_shell() {
  local name
  for name in "$@"; do agent_env_add "$name" "${!name:-}"; done
}

# agent_env_from_shell_or_plist <plist> <name...>: agent_env_add for each
# variable, as this shell has it or, when the shell does not set it, as the
# installed plist bakes it. Set but empty counts as set: it adds nothing, which
# is how a baked setting goes back to its default. Each kept value is logged, or
# a tuning from an old install would keep applying unseen. Fails when the plist
# cannot be read.
agent_env_from_shell_or_plist() {
  local plist="$1" name value
  shift
  for name in "$@"; do
    if [ -n "${!name+x}" ]; then
      value="${!name}"
    else
      value="$(plist_env "$plist" "$name")" || return 1
      [ -z "$value" ] || log "kept ${name}=${value} from the installed agent (run again with ${name}= to go back to the default)"
    fi
    agent_env_add "$name" "$value"
  done
}

# launch_agent_write <plist> <label> <log> <schedule> <program> [arg...]: write
# the plist. <schedule> is keep-alive (started at load, restarted when it ends)
# or the seconds between runs. The environment is this shell's PATH — launchd's
# own has neither gh nor limactl — and AGENT_ENV_XML.
launch_agent_write() {
  local plist="$1" label="$2" log="$3" schedule="$4" arg args_xml="" schedule_xml
  shift 4
  for arg in "$@"; do
    args_xml="${args_xml}    <string>$(xml_escape "$arg")</string>"$'\n'
  done
  if [ "$schedule" = keep-alive ]; then
    schedule_xml="  <key>RunAtLoad</key>"$'\n'"  <true/>"$'\n'"  <key>KeepAlive</key>"$'\n'"  <true/>"
  else
    schedule_xml="  <key>StartInterval</key>"$'\n'"  <integer>${schedule}</integer>"
  fi
  cat >"$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${label}</string>
  <key>ProgramArguments</key>
  <array>
${args_xml}  </array>
${schedule_xml}
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>$(xml_escape "$PATH")</string>
${AGENT_ENV_XML}  </dict>
  <key>StandardOutPath</key>
  <string>$(xml_escape "$log")</string>
  <key>StandardErrorPath</key>
  <string>$(xml_escape "$log")</string>
</dict>
</plist>
EOF
}

# launch_agent_write_python <plist> <label> <log> <script>: a keep-alive agent
# running a Python helper through /bin/sh, which re-resolves python3 from the
# baked PATH at every start, so the agent survives python3 moving (a brew
# upgrade).
launch_agent_write_python() {
  launch_agent_write "$1" "$2" "$3" keep-alive /bin/sh -c "exec \"\$(command -v python3)\" \"$4\""
}

# launch_agent_unload <plist>: stop the agent if launchd has it. Never fails:
# one that is not loaded, or a Mac without launchctl, has nothing to stop.
launch_agent_unload() {
  command -v launchctl >/dev/null 2>&1 || return 0
  launchctl unload -w "$1" 2>/dev/null || true
}

# launch_agent_load <plist>: (re)start the agent from its plist. The status is
# launchctl load's.
launch_agent_load() {
  launch_agent_unload "$1"
  launchctl load -w "$1"
}

lima_vm_dir() { printf '%s/%s' "${LIMA_HOME:-$HOME/.lima}" "$1"; }
lima_autostart_job() { printf 'gui/%s/io.lima-vm.autostart.%s' "$(id -u)" "$1"; }
lima_autostart_plist() { printf '%s/Library/LaunchAgents/io.lima-vm.autostart.%s.plist' "$HOME" "$1"; }

# lima_autostart_registered <instance>: whether this VM starts at login: Lima's
# plist is there and is for the VM in this Lima home. Asked while the VM's
# folder exists, or -ef has nothing to compare.
lima_autostart_registered() {
  local plist
  plist="$(lima_autostart_plist "$1")"
  [ -f "$plist" ] && [ "$(plist_env "$plist" WorkingDirectory 2>/dev/null)" -ef "$(lima_vm_dir "$1")" ]
}

# lima_autostart_loaded <instance>: whether launchd has the job Lima runs this VM
# under when it starts at login. The label has no LIMA_HOME in it, so a job that
# runs in another folder is another Lima home's VM of the same name: not this one.
lima_autostart_loaded() {
  local info dir
  command -v launchctl >/dev/null 2>&1 || return 1
  info="$(launchctl print "$(lima_autostart_job "$1")" 2>/dev/null)" || return 1
  dir="$(printf '%s\n' "$info" | sed -n 's/^[[:space:]]*working directory = //p')"
  [ -z "$dir" ] || [ "$dir" -ef "$(lima_vm_dir "$1")" ]
}

# lima_autostart_unload <instance>: unload that job. `limactl autostart disable`
# only disables it for the next login and removes its plist: the job stays
# loaded, and launchd restarts a VM whose host agent is killed (#370). bootout
# can answer before the job is gone, so the job is asked for until launchd no
# longer has it. Returns 0 when there is no such job (any more), 1 when it is
# still loaded after UNLOAD_WAIT seconds.
UNLOAD_WAIT=30
lima_autostart_unload() {
  local waited=0
  lima_autostart_loaded "$1" || return 0
  launchctl bootout "$(lima_autostart_job "$1")" >/dev/null 2>&1 || true
  while lima_autostart_loaded "$1"; do
    [ "$waited" -lt "$UNLOAD_WAIT" ] || return 1
    sleep 1
    waited=$((waited + 1))
  done
}
