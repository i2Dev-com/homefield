#!/usr/bin/env bash
# GitHub: accounts, scopes, tokens, runners, runner groups.

# gh is expected at >= 2.81: `gh auth status --json hosts` (gh_active_account,
# preflight's gh row) landed in 2.81.0 (cli/cli#11544, released 2025-10-01);
# `gh api --jq` is far older. preflight gates on gh_at_least so an old gh
# fails with a fix-up command instead of the account check misreading an
# authenticated user as logged out.
# GH_MIN_MAJOR/GH_MIN_MINOR are read by cmd-preflight.sh's gh row; the
# disable matches the file's existing pattern for cross-file reads.
# shellcheck disable=SC2034
GH_MIN_MAJOR=2
# shellcheck disable=SC2034
GH_MIN_MINOR=81

# github_host [url]: the GitHub host the command works on: the URL's host
# when <url> names one (a registration URL may be a GitHub Enterprise Server
# or a GHE.com data-residency host, not just github.com), else
# HOMEFIELD_GITHUB_HOST, else github.com. Every gh call takes it as
# --hostname (or, for gh's --repo commands, as the [HOST/]OWNER/REPO prefix,
# host_repo), so the host follows the registration instead of gh's ambient
# GH_HOST. The URL wins over the environment: it is what the runner is
# registered at. A HOMEFIELD_GITHUB_HOST that is not a hostname stops here,
# before it reaches a URL or a gh argv.
github_host() {
  local url="${1:-}"
  if [[ "$url" =~ ^https://([A-Za-z0-9_.-]+)/ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
    return 0
  fi
  if [ -n "${HOMEFIELD_GITHUB_HOST:-}" ]; then
    host_hostname_ok "$HOMEFIELD_GITHUB_HOST" ||
      die "HOMEFIELD_GITHUB_HOST must be a hostname (letters, digits, '.', '-', '_'), got: $HOMEFIELD_GITHUB_HOST"
    printf '%s' "$HOMEFIELD_GITHUB_HOST"
    return 0
  fi
  printf '%s' "github.com"
}

# api_base <host>: the REST API base gh maps a GitHub host to: api.github.com
# for github.com, api.<host> for a *.ghe.com data-residency subdomain, and
# <host>/api/v3 for GitHub Enterprise Server. The curl fallback in owner_type
# uses it, so an owner lookup works without gh on every host kind.
api_base() {
  case "$1" in
    github.com) printf '%s' "https://api.github.com" ;;
    *.ghe.com) printf '%s' "https://api.${1}" ;;
    *) printf '%s' "https://${1}/api/v3" ;;
  esac
}

# host_repo <host> <owner/repo>: the --repo argument gh's variable and run
# commands take: gh's [HOST/]OWNER/REPO form, always with the host, so they
# reach the same host the gh api calls do and an ambient GH_HOST cannot
# redirect them.
host_repo() {
  printf '%s/%s' "$1" "$2"
}

# url_path <url>: the path after the host: the owner (an owner URL) or
# owner/repo (a repository URL), on any GitHub host. The scheme, host and
# trailing slash come off; a URL with no path comes back unchanged.
url_path() {
  local url="${1%/}"
  printf '%s' "${url#https://*/}"
}

# hosted_runners <host>: whether GitHub's hosted runners exist on <host>:
# github.com has them, and so do the *.ghe.com data-residency subdomains
# (Linux and Windows; macOS is the only kind GitHub does not serve there), but
# a GitHub Enterprise Server has none — it has only the runners its own VMs
# register. The hosted fallback's labels (ubuntu-latest and the like) are
# Linux ones, so a GHE.com host can fall back to them.
hosted_runners() {
  [ "$1" = github.com ] || [[ "$1" == *.ghe.com ]]
}

# gh_major_minor: GH_MAJOR/GH_MIN[OR] from `gh --version`'s first line
# ("gh version 2.32.1"); empty when unreadable, like lima_major_minor.
gh_major_minor() {
  # Pure parameter expansion, no external commands: a stub PATH (tests,
  # the install-time preflight) may hold none of head/sed/awk.
  local line
  GH_MAJOR=""
  GH_MINOR=""
  line="$(gh --version 2>/dev/null </dev/null)" || return 0
  line="${line%%$'\n'*}"  # first line only
  line="${line#*version }"
  case "$line" in
    [0-9]*.[0-9]*)
      # shellcheck disable=SC2034  # read by gh_at_least and preflight's message
      GH_MAJOR="${line%%.*}"
      # shellcheck disable=SC2034
      GH_MINOR="${line#*.}"
      GH_MINOR="${GH_MINOR%%.*}"
      ;;
  esac
}

# gh_at_least MAJOR MINOR: is the installed gh at least that release?
# The same parse as lima_at_least; an unreadable version answers no.
gh_at_least() {
  gh_major_minor
  [ -n "$GH_MAJOR" ] || return 1
  if [ "$GH_MAJOR" -gt "$1" ]; then return 0; fi
  [ "$GH_MAJOR" -eq "$1" ] && [ "$GH_MINOR" -ge "$2" ]
}

# gh_active_account [host]: "login|scopes" of the active login on <host>
# (github_host's host: HOMEFIELD_GITHUB_HOST, github.com by default), "|"
# when there is none. The one place that asks, for preflight_collect's gh
# check and setup's offer to log in (offer_gh_login), so the two cannot
# disagree. Callers with a registration URL pass its host, so a --url to a
# GitHub Enterprise Server checks that host's login and not github's. gh's
# own status comes through: with --json it
# exits 0 when nobody is logged in, so a non-zero status means the question
# could not be answered (a gh too old for --json, a broken install), which is
# not the same as "not logged in". GitHub reports the scopes comma-space
# separated ("repo, workflow"); the spaces are stripped here, so a caller's
# `,scope,` match works whichever order the scopes come back in. The host is
# interpolated into the jq filter, which is safe: only a validated hostname
# reaches it.
gh_active_account() {
  local host="${1:-}"
  [ -n "$host" ] || host="$(github_host "")"
  gh auth status --hostname "$host" --json hosts \
    --jq '.hosts["'"$host"'"] // [] | map(select(.active)) | (.[0] // {}) | "\(.login // "")|\(.scopes // "" | gsub(" "; ""))"' 2>/dev/null </dev/null
}

# runner_on_github <url> <id>: 0 if GitHub lists a runner with the id at <url>,
# 1 if it lists the scope's runners and that id is not among them, 2 if it
# could not be asked (no gh, no admin access, no network), 3 if the call was
# killed after GH_TIMEOUT seconds (a black-holed network stalls the connect
# for ~75 s on macOS, and status owes its other lines no such wait, #103).
# GitHub removes a
# runner that has not connected for more than 14 days, and the VM's .runner
# stays (#76). Matched by id: another Mac can register the name again. Never
# prompts, status calls it. On 0 it also leaves what GitHub says about that
# runner in RUNNER_GH_STATUS (online/offline) and RUNNER_GH_BUSY (true/false),
# which diagnose reports; status ignores them. (The list does not say which
# runner group a runner is in; group_of_runner asks the groups.)
RUNNER_GH_STATUS=""
RUNNER_GH_BUSY=""

runner_on_github() {
  local scope ids id st busy rc=0 host
  RUNNER_GH_STATUS=""
  RUNNER_GH_BUSY=""
  [ -n "$2" ] && command -v gh >/dev/null || return 2
  scope="$(api_scope "$1" 2>/dev/null)" || return 2
  host="$(github_host "$1")"
  # The killed-by-signal case is told from a plain failure by the exit code
  # (128 + TERM): the timer below is the only thing that kills this gh. The
  # timer's own kill can race gh finishing a heartbeat earlier; both answers
  # mean "not checked", and only the status wording differs.
  local tmp pid timer
  tmp="$(mktemp)" || return 2
  gh api --hostname "$host" --paginate "${scope}/actions/runners?per_page=100" --jq '.runners[] | [.id, .status, .busy] | @tsv' </dev/null >"$tmp" 2>/dev/null &
  pid=$!
  # >/dev/null on the timer matters: sleep inherits stdout, and a caller
  # that runs status inside $(...) would wait for the whole timeout before
  # substitution closes.
  ( sleep "$GH_TIMEOUT"; kill -TERM "$pid" 2>/dev/null ) </dev/null >/dev/null 2>&1 & timer=$!
  wait "$pid" || rc=$?
  kill "$timer" 2>/dev/null || true
  wait "$timer" 2>/dev/null || true
  ids="$(cat "$tmp")"
  rm -f "$tmp"
  [ "$rc" -le 128 ] || return 3
  [ "$rc" = 0 ] || return 2
  while IFS=$'\t' read -r id st busy; do
    if [ "$id" = "$2" ]; then
      # shellcheck disable=SC2034  # read by cmd-status.sh and others
      RUNNER_GH_STATUS="$st"
      # shellcheck disable=SC2034  # read by cmd-diagnose.sh
      RUNNER_GH_BUSY="$busy"
      return 0
    fi
  done <<<"$ids"
  return 1
}

# ── Tokens ──────────────────────────────────────────────────────────────────
# api_scope <url>: the REST path of the registration scope. The host is any
# GitHub host (github.com, a GHES host, a GHE.com subdomain); the paths are
# host-relative, so only the owner and repository are kept.
api_scope() {
  local url="${1%/}"
  if [[ "$url" =~ ^https://[A-Za-z0-9_.-]+/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)$ ]]; then
    echo "repos/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
  elif [[ "$url" =~ ^https://[A-Za-z0-9_.-]+/([A-Za-z0-9_.-]+)$ ]]; then
    echo "orgs/${BASH_REMATCH[1]}"
  else
    die "--url must be https://<host>/<org> or https://<host>/<owner>/<repo> (a GitHub host; github.com by default, HOMEFIELD_GITHUB_HOST otherwise), got: $1"
  fi
}

# runners_page <url>: the settings page listing the scope's runners. An
# organization's settings live under /organizations/<org>/.
runners_page() {
  local scope host
  scope="$(api_scope "$1")" || exit 1
  host="$(github_host "$1")"
  case "$scope" in
    orgs/*) echo "https://${host}/organizations/${scope#orgs/}/settings/actions/runners" ;;
    *) echo "https://${host}/${scope#repos/}/settings/actions/runners" ;;
  esac
}

# The runner APIs of an organization need the admin:org scope, which gh's
# default login does not have. offer_scope_refresh asks once per run to add
# it, on a terminal; it succeeds when the caller should retry its gh call.
# Callers in $(...) do not pass the flag back to their parent, which is fine:
# the group step runs in the parent first, and get_token alone in uninstall.
scope_refresh_asked=0

# offer_scope_refresh <host>: the host's login is refreshed, so the fix-up
# message and the refresh itself name it.
offer_scope_refresh() {
  local host="$1"
  [ "$scope_refresh_asked" = 0 ] || return 1
  scope_refresh_asked=1
  [ -t 0 ] && command -v gh >/dev/null || return 1
  if [ -n "${GITHUB_TOKEN:-}${GH_TOKEN:-}" ]; then
    # gh uses that variable instead of its stored login, so adding a scope to
    # the stored login changes nothing for this command.
    hf_print --stderr "homefield: GITHUB_TOKEN or GH_TOKEN is set, and gh uses it instead of its stored login, so"
    hf_print --stderr "homefield: 'gh auth refresh' would not help. Unset it, or use a token with admin:org."
    return 1
  fi
  local answer
  read -rp "gh needs the admin:org scope. Run 'gh auth refresh -h ${host} -s admin:org' now? [Y/n] " answer
  case "$answer" in [Nn]*) return 1 ;; esac
  # gh prints its one-time code on stdout; the caller may be in $(...).
  gh auth refresh -h "$host" -s admin:org >&2
}

# offer_gh_login: setup's first run on a Mac where gh is installed but never
# logged in. Offers `gh auth login` on a terminal so the preflight that follows
# can pass, instead of stopping the user to run it and start over. Every
# outcome falls through to preflight, which reports whatever login state is
# left, with the same fix command; this changes nothing itself. Only setup
# calls it: preflight stays read-only and diagnose never prompts. gh asks its
# own questions (account, protocol); the admin:org scope an organization's
# runner group needs is asked for in the same login when --url names an
# organization (#152), so that is one browser authorization, not two. Without
# a URL, or for a personal account or a repository URL, the login is gh's
# default, and offer_scope_refresh adds the scope later if it turns out to be
# needed.
# Not offered when gh cannot answer (a login would not fix that), or when any
# other check fails: a browser login would only be followed by the stop.
# offer_gh_login [url]
offer_gh_login() {
  command -v gh >/dev/null 2>&1 || return 0
  have_terminal || return 0
  local account answer i url="${1:-}" scopes="" host
  host="$(github_host "$url")"
  # The preflight that follows asks the same host's login: the offer logs
  # into the registration's host, so the check must not ask another one.
  PF_HOST="$host"
  account="$(gh_active_account "$host")" || return 0
  [ -z "${account%%|*}" ] || return 0
  preflight_collect
  for ((i = 0; i < ${#PF_NAME[@]}; i++)); do
    [ "${PF_LEVEL[i]}" != fail ] || [ "${PF_NAME[i]}" = gh ] || return 0
  done
  if [ -n "${GITHUB_TOKEN:-}${GH_TOKEN:-}" ]; then
    # gh uses that variable instead of its stored login, so logging in
    # changes nothing for this command.
    hf_print --stderr "homefield: GITHUB_TOKEN or GH_TOKEN is set, and gh uses it instead of its stored login, so"
    hf_print --stderr "homefield: 'gh auth login' would not help. Unset it, or use a valid token."
    return 0
  fi
  login_wants_org_scope "$url" && scopes="admin:org"
  if [ -n "$scopes" ]; then
    url="${url%/}"
    printf "gh is not logged in. Run 'gh auth login -s admin:org' now? (%s's runner group needs that scope, so you authorize once) [Y/n] " "${url##*/}" >&2
  else
    printf "gh is not logged in. Run 'gh auth login' now? [Y/n] " >&2
  fi
  # End of input (Ctrl-D) is not a yes.
  read -r answer || return 0
  case "$answer" in [Nn]*) return 0 ;; esac
  if [ -n "$scopes" ]; then
    gh auth login -h "$host" -s "$scopes" || hf_print --stderr "homefield: 'gh auth login' did not finish"
  else
    gh auth login -h "$host" || hf_print --stderr "homefield: 'gh auth login' did not finish"
  fi
}

# login_wants_org_scope <url>: whether the inline login should ask for
# admin:org: --url is an organization's owner URL (the registration that
# creates a runner group). --org says so, --personal says no, and otherwise the
# owner is looked up as check_scope_owner does (the host's API when gh is not
# logged in yet). A repository URL registers one repository and needs no
# group; an owner that cannot be looked up keeps gh's default login.
login_wants_org_scope() {
  local url="${1%/}" owner host
  [[ "$url" =~ ^https://[A-Za-z0-9_.-]+/([A-Za-z0-9_.-]+)$ ]] || return 1
  owner="${BASH_REMATCH[1]}"
  case "$ACCOUNT_FORCE" in
    org) return 0 ;;
    personal) return 1 ;;
  esac
  host="$(github_host "$url")"
  [ "$(owner_type "$owner" "$host")" = Organization ]
}

# get_token <registration|remove> <url>: prints the token. From gh when it can,
# else pasted; never echoed.
get_token() {
  local kind="$1" url="$2" scope out token="" host
  scope="$(api_scope "$url")" || exit 1
  host="$(github_host "$url")"
  # On an error gh prints the error body to stdout, so only its exit status
  # says whether this is a token.
  if command -v gh >/dev/null; then
    if out="$(gh api --hostname "$host" -X POST "${scope}/actions/runners/${kind}-token" --jq .token 2>/dev/null)"; then
      token="$out"
    elif [[ "$scope" == orgs/* ]] && offer_scope_refresh "$host" &&
      out="$(gh api --hostname "$host" -X POST "${scope}/actions/runners/${kind}-token" --jq .token 2>/dev/null)"; then
      token="$out"
    fi
  fi
  if [ -z "$token" ]; then
    [ -t 0 ] || die "could not get a ${kind} token with gh, and no terminal to paste one"
    hf_print --stderr "homefield: could not get a ${kind} token with gh (needs org owner + admin:org, or repository admin)."
    hf_print --stderr "homefield: get one from $(runners_page "$url")/new and paste only the token."
    read -rsp "${kind} token: " token
    hf_print --stderr ""
  fi
  [[ "$token" =~ ^[A-Za-z0-9_-]+$ ]] || die "that does not look like a ${kind} token"
  printf '%s' "$token"
}

# Whether the URL's owner is a personal account or an organization decides the
# registration: an organization can have an account-wide runner and runner
# groups, a personal account only repository-scoped runners (GitHub's limit).
# --personal and --org set ACCOUNT_FORCE, which skips the lookup.
ACCOUNT_FORCE=""
# What check_scope_owner decided: "personal", "org", or "" when it could not
# tell (a repository URL whose owner could not be looked up).
ACCOUNT_MODE=""

# host_hostname_ok <host>: whether <host> is a bare hostname a gh --hostname
# or a curl URL can take: it starts and ends with a letter or digit and has
# no '..' — a leading '-' would reach a command line as an option, and '..'
# is not a hostname.
host_hostname_ok() {
  [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9_.-]*[A-Za-z0-9])?$ && "$1" != *..* ]]
}

# owner_type <owner> <host>: prints GitHub's type for the account (User or
# Organization) on <host>, or nothing when it cannot be told.
owner_type() {
  local out type="" host="$2"
  # gh when it works, else the host's API with curl (no python3 needed: a
  # stock Mac only has the stub that offers to install it).
  if command -v gh >/dev/null && out="$(gh api --hostname "$host" "users/${1}" --jq .type 2>/dev/null </dev/null)"; then
    type="$out"
  elif out="$(curl -fsS "$(api_base "$host")/users/${1}" 2>/dev/null </dev/null)"; then
    type="$(printf '%s\n' "$out" | sed -n 's/^ *"type": *"\([A-Za-z]*\)".*/\1/p' | head -1)"
  fi
  printf '%s' "$type"
}

# check_scope_owner <url>: sets ACCOUNT_MODE for an owner or repository URL.
# An owner URL needs an organization: a personal account's is refused when
# there is no terminal to ask for a repository on, and an owner that cannot be
# looked up is refused. A repository URL worked without any lookup before, so
# one that fails is not fatal.
check_scope_owner() {
  local url="${1%/}" owner repo="" type="" host
  ACCOUNT_MODE=""
  host="$(github_host "$url")"
  if [[ "$url" =~ ^https://[A-Za-z0-9_.-]+/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)$ ]]; then
    owner="${BASH_REMATCH[1]}"
    repo="${BASH_REMATCH[2]}"
  elif [[ "$url" =~ ^https://[A-Za-z0-9_.-]+/([A-Za-z0-9_.-]+)$ ]]; then
    owner="${BASH_REMATCH[1]}"
  else
    return 0
  fi
  if [ -n "$ACCOUNT_FORCE" ]; then
    ACCOUNT_MODE="$ACCOUNT_FORCE"
  else
    type="$(owner_type "$owner" "$host")"
    case "$type" in
      Organization) ACCOUNT_MODE=org ;;
      User) ACCOUNT_MODE=personal ;;
      *) [ -n "$repo" ] || die "could not find ${owner} on ${host} (or its API answered) to check that it is an organization; if it is one, pass --org to skip the check (--personal for a personal account)" ;;
    esac
  fi
  if [ "$ACCOUNT_MODE" = personal ] && [ -z "$repo" ] && ! have_terminal; then
    die "${owner} is a personal account, which cannot have account-wide runners; register a repository instead: --url https://${host}/${owner}/<repo>"
  fi
}

# validate_scope <url>: the URL's shape, and what kind of account owns it.
validate_scope() {
  api_scope "$1" >/dev/null
  check_scope_owner "$1"
}

# ask_url: prints the URL typed at the prompt. Needs a terminal; without one
# the URL has to come from --url. The prompt names the host the registration
# would land on (HOMEFIELD_GITHUB_HOST, or github.com).
ask_url() {
  local url host
  [ -t 0 ] || die "install: --url is required for a new registration (no terminal to ask)"
  host="$(github_host "")"
  read -rp "GitHub organization or repository URL (https://${host}/<org> or https://${host}/<owner>/<repo>): " url
  [ -n "$url" ] || die "install: no URL given"
  printf '%s' "$url"
}

# ask_personal_repo <owner url>: prints the URL of the repository, in that
# personal account, that the typed answer names (a name, or a full URL).
# Needs a terminal; check_scope_owner has already refused without one. The
# repository lands on the owner URL's host.
ask_personal_repo() {
  local owner="${1%/}" answer url host
  host="$(github_host "$1")"
  owner="${owner##*/}"
  hf_print --stderr "homefield: ${owner} is a personal account, which cannot have account-wide runners: a runner is registered for one repository."
  read -rp "Repository of ${owner} to register for (name, or full URL): " answer
  [ -n "$answer" ] || die "install: no repository given"
  case "$answer" in
    https://*) url="${answer%/}" ;;
    *) url="https://${host}/${owner}/${answer}" ;;
  esac
  [[ "$url" =~ ^https://[A-Za-z0-9_.-]+/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)$ && "$(lower "${BASH_REMATCH[1]}")" = "$(lower "$owner")" ]] ||
    die "install: not a repository of ${owner}: ${answer}"
  printf '%s' "$url"
}

# announce_account <url> <group>: says which kind of account the registration
# is for and, for a personal one, the two separate limits. The caller's --group
# is passed in so that it can say a personal account ignores it.
announce_account() {
  local slug="${1%/}" group="$2" how="detected" host
  host="$(github_host "$1")"
  slug="${slug#"https://${host}/"}"
  [ -z "$ACCOUNT_FORCE" ] || how="forced by --${ACCOUNT_FORCE}"
  case "$ACCOUNT_MODE" in
    personal)
      log "personal account (${slug%%/*}), ${how}. Two separate limits apply:"
      log "  - GitHub: no account-wide runners and no runner groups, so each repository registers on its own."
      log "  - HomeField: one VM runs one runner (until #14), so each personal repository needs its own --instance."
      log "Registering this runner for the repository ${slug} only."
      [ -z "$group" ] || log "--group ${group} is ignored: a personal account has no runner groups."
      ;;
    org) log "organization (${slug%%/*}), ${how}." ;;
    *) log "could not check whether ${slug%%/*} is a personal account or an organization (neither gh nor ${host}'s API answered); going on without it. --personal or --org skips the check." ;;
  esac
}

# prepare_registration: for cmd_install, whose url, group, name and replace
# it reads and sets (bash functions see their caller's locals). Asks for the
# URL if there is none, validates it, says which kind of account it is (a
# personal one is asked for a repository if the URL is only its owner), sorts
# out the runner group and the name.
prepare_registration() {
  [ -n "$url" ] || url="$(ask_url)" || exit 1
  validate_scope "$url"
  if [ "$ACCOUNT_MODE" = personal ] && [[ "${url%/}" =~ ^https://[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    url="$(ask_personal_repo "$url")" || exit 1
  fi
  announce_account "$url" "$group"
  ensure_group "$url" "${group:-homefield-ci}"
  [ -n "$name" ] || name="$(default_name)" || exit 1
  check_name_free "$url" "$name" "$replace"
}

# ── Runner name ─────────────────────────────────────────────────────────────
# The guest's hostname, lima-<instance>, is the same on every Mac, so a second
# Mac registering under it would take the first one's registration (#52). The
# default is this Mac's local hostname plus the instance instead: unique per
# Mac on a network, and it says which machine a runner is on.
#
# default_name [instance]: prints <local hostname>-<instance>, lower case,
# with anything but letters, digits, '.', '_' and '-' replaced by '-'.
# Without an argument the INSTANCE being installed is used; the scaler
# asks about a VM it has not created yet (the runner name a candidate
# spare would register under, so its free-name check asks GitHub's list
# about the name that will actually be registered).
default_name() {
  local host inst="${1:-$INSTANCE}"
  host="$(scutil --get LocalHostName 2>/dev/null)" || host=""
  [ -n "$host" ] || die "install: could not read this Mac's name (scutil --get LocalHostName); pass --name"
  lower "${host}-${inst}" | tr -c 'a-z0-9._\n-' '-'
}

# check_name_free <url> <name> <replace>: refuses a name that is already
# registered in the scope, before anything is created. Registration would
# refuse it too (provision.sh never passes --replace), but only after the VM
# is built. Names are compared ignoring case. A runners list that cannot be
# read is not a reason to stop, except for --replace, which has to find the
# registration it removes.
#
# --replace removes the old registration (remove_taken_name, after token
# retrieval but before provisioning) rather than using config.sh's --replace,
# which keeps the old registration's runner group and ignores the one asked for
# (actions/runner#4091). Sets REPLACE_ID to the id to remove.
REPLACE_ID=""

check_name_free() {
  local url="$1" name="$2" replace="$3" scope rows n status id taken="" taken_id="" page host
  scope="$(api_scope "$url")" || exit 1
  page="$(runners_page "$url")" || exit 1
  host="$(github_host "$url")"
  if ! command -v gh >/dev/null || ! rows="$(gh api --hostname "$host" --paginate "${scope}/actions/runners?per_page=100" \
    --jq '.runners[] | [.name, .status, (.id | tostring)] | @tsv' 2>/dev/null)"; then
    [ "$replace" != 1 ] || die "--replace needs gh to list the runners at ${url} (org owner + admin:org, or repository admin); remove ${name} at ${page} instead and run this again without --replace"
    log "could not list the runners at ${url} to check that ${name} is free; registration refuses it if it is not"
    return 0
  fi
  while IFS=$'\t' read -r n status id; do
    [ -n "$n" ] || continue
    if [ "$(lower "$n")" = "$(lower "$name")" ]; then
      taken="$status"
      taken_id="$id"
    fi
  done <<<"$rows"
  [ -n "$taken" ] || return 0
  if [ "$replace" = 1 ]; then
    if [ "$taken" = online ]; then
      hf_print --stderr "homefield: warning: ${name} is registered and online at ${url}; --replace removes its registration, and the runner that has it stops working"
    else
      log "${name} is registered (${taken}) at ${url}; --replace removes that registration before registering"
    fi
    REPLACE_ID="$taken_id"
    return 0
  fi
  if [ "$taken" = online ]; then
    die "a runner named ${name} is already registered and online at ${url}, most likely on another machine; pick another name with --name (${page})"
  fi
  die "a runner named ${name} is already registered (${taken}) at ${url}. If it is this Mac's old registration, run this again with --replace; otherwise pick another name with --name, or remove it at ${page}"
}

# remove_taken_name <url> <name>: for --replace, removes the registration
# check_name_free found under the name, so this one registers fresh, in the
# group asked for. This follows token retrieval but precedes provisioning;
# a failure between removal and registration leaves the name unregistered.
remove_taken_name() {
  local url="$1" name="$2" scope host
  [ -n "$REPLACE_ID" ] || return 0
  scope="$(api_scope "$url")" || exit 1
  host="$(github_host "$url")"
  log "removing the registration of ${name} (id ${REPLACE_ID}) at ${url}"
  gh api --hostname "$host" -X DELETE "${scope}/actions/runners/${REPLACE_ID}" >/dev/null ||
    die "could not remove ${name} at ${url}; remove it at $(runners_page "$url") and run this again without --replace"
  REPLACE_ID=""
}

# list_groups_ids <org> <host>: one line per runner group, tab separated: name,
# visibility, allows_public_repositories and id (the id for the calls that
# address a group by it). Tabs, because a name may have spaces.
list_groups_ids() {
  gh api --hostname "$2" --paginate "orgs/${1}/actions/runner-groups?per_page=100" \
    --jq '.runner_groups[] | [.name, .visibility, (.allows_public_repositories | tostring), (.id | tostring)] | @tsv' 2>/dev/null </dev/null
}

# group_repositories <org> <group id> <host>: the full names of the repositories
# a runner group admits, one per line. Meaningful for a group whose visibility
# is "selected"; the others admit repositories by their kind, not by a list.
group_repositories() {
  gh api --hostname "$3" --paginate "orgs/${1}/actions/runner-groups/${2}/repositories?per_page=100" \
    --jq '.repositories[].full_name' </dev/null 2>/dev/null
}

# group_runner_ids <org> <group id> <host>: the ids of the runners in a runner
# group, one per line. GitHub's runner list does not say which group a runner
# is in, so the groups are asked instead.
group_runner_ids() {
  gh api --hostname "$3" --paginate "orgs/${1}/actions/runner-groups/${2}/runners?per_page=100" \
    --jq '.runners[].id' </dev/null 2>/dev/null
}

# find_runner_group <org> <runner id> <host>: the runner-groups row (name,
# visibility, allows_public_repositories, id; tab separated) of the group the
# runner is in, found by asking each group which runners it holds. Status: 0
# found (the row on stdout), 1 in none of the groups, 2 in none of the groups
# that answered (another group's list failed), 3 the groups cannot be listed.
find_runner_group() {
  local rows name vis pub gid ids unasked=0 host="$3"
  rows="$(list_groups_ids "$1" "$host" </dev/null)" || return 3
  while IFS=$'\t' read -r name vis pub gid; do
    [ -n "$gid" ] || continue
    if ids="$(group_runner_ids "$1" "$gid" "$host")"; then
      case $'\n'"$ids"$'\n' in
        *$'\n'"$2"$'\n'*)
          printf '%s\t%s\t%s\t%s\n' "$name" "$vis" "$pub" "$gid"
          return 0
          ;;
      esac
    else
      unasked=1
    fi
  done <<<"$rows"
  [ "$unasked" = 0 ] || return 2
  return 1
}

# ── Runner group ────────────────────────────────────────────────────────────
# The group is what keeps an organization's other repositories off the runner
# (docs/runbook.md, "Runner group"), so install makes sure it exists before
# the runner joins it, instead of leaving that to a manual step.
#
# group_unchecked <group> <why>: the group could not be checked or created.
# Registering anyway would put the runner in a group nobody has looked at, or
# fail at the end, so ask first (default no); without a terminal, stop.
group_unchecked() {
  hf_print --stderr "homefield: could not check or create the runner group ${1}: ${2}"
  hf_print --stderr "homefield: create it by hand (docs/runbook.md, \"Runner group\"): selected repositories, public repositories off."
  [ -t 0 ] || die "stopping: the runner group ${1} is unchecked and there is no terminal to ask (if you created and checked it, pass --group-exists)"
  local answer
  read -rp "Continue without checking the group? [y/N] " answer
  case "$answer" in
    [Yy]*) ;;
    *) die "stopped: create the group ${1}, then run this again" ;;
  esac
}

# group_assumed <group> <why>: with --group-exists, a group gh cannot list is
# taken as there, and the closing message still says it is unchecked. Only for
# a group gh could not look at: a list that worked and lacks it is not
# overridden. Registration fails if the group is missing after all.
# shellcheck disable=SC2034  # GROUP_EXISTS is set by cmd-install's --group-exists
GROUP_EXISTS=0

group_assumed() {
  [ "$GROUP_EXISTS" = 1 ] || return 1
  log "runner group ${1}: not checked (${2}); going on because of --group-exists"
}

# token_hint: without a terminal offer_scope_refresh says nothing, so say here
# that gh may have a login with admin:org behind GITHUB_TOKEN or GH_TOKEN.
token_hint() {
  [ ! -t 0 ] && [ -n "${GITHUB_TOKEN:-}${GH_TOKEN:-}" ] || return 0
  hf_print --stderr "homefield: GITHUB_TOKEN or GH_TOKEN is set, and gh uses it instead of its stored login. If that login has admin:org, run this again with them empty for this one command: GITHUB_TOKEN= GH_TOKEN= homefield install ..."
}

# group_wide <org> <vis> <pub>: why a runner group is wider than it should be
# — "every repository in <org> can use it", "every private repository…", and
# "public repositories can use it", joined with ", and "; "" when it is
# narrow. One definition: ensure_group's warning and diagnose's problem line
# must name the same widths the same way.
group_wide() {
  local why=""
  case "$2" in
    all) why="every repository in $1 can use it" ;;
    private) why="every private repository in $1 can use it" ;;
  esac
  [ "$3" != true ] || why="${why:+${why}, and }public repositories can use it"
  printf '%s' "$why"
}

# What ensure_group found, for the closing message: "personal" (a personal
# account has no groups), "repo" (no groups), "default" (every repository in
# the org), "wide" (warned about), "narrow", "created" or "unchecked".
# shellcheck disable=SC2034  # read by cmd-install.sh's group lines
GROUP_STATE=""
# The id of the group GROUP_STATE "narrow" or "created" is about (empty when
# unknown, or for any other state), for the listing of its repositories.
# shellcheck disable=SC2034  # read by cmd-install.sh and cmd-adopt.sh
GROUP_ID=""

# ensure_group <url> <group>: for an organization URL, finds the group by name
# and warns when it is wider than it should be, or creates it. A repository
# URL has no groups, and Default always exists. GitHub treats group names
# case-insensitively, so they are compared that way. A personal account
# (ACCOUNT_MODE) has no groups at all: nothing is asked of GitHub.
ensure_group() {
  local url="$1" group="${2:-homefield-ci}" scope org groups="" name vis pub found=0 why="" out gid host
  GROUP_ID=""
  scope="$(api_scope "$url")" || exit 1
  host="$(github_host "$url")"
  if [ "$ACCOUNT_MODE" = personal ]; then
    GROUP_STATE=personal
    return 0
  fi
  if [[ "$scope" != orgs/* ]]; then
    GROUP_STATE=repo
    return 0
  fi
  if [ "$(lower "$group")" = default ]; then
    GROUP_STATE=default
    return 0
  fi
  org="${scope#orgs/}"
  GROUP_STATE=unchecked

  if ! command -v gh >/dev/null; then
    group_assumed "$group" "gh is not installed" || group_unchecked "$group" "gh is not installed"
    return 0
  fi
  if ! groups="$(list_groups_ids "$org" "$host")"; then
    if offer_scope_refresh "$host"; then
      groups="$(list_groups_ids "$org" "$host")" || why="gh could not list the organization's runner groups, even after the scope refresh"
    else
      why="gh could not list the organization's runner groups (needs an org owner with the admin:org scope)"
    fi
    if [ -n "$why" ]; then
      group_assumed "$group" "$why" && return 0
      token_hint
      group_unchecked "$group" "$why"
      return 0
    fi
  fi
  # Listing groups needs admin:org, so the scope is there: a later failure
  # (the registration token) has another cause, and a refresh would not help.
  scope_refresh_asked=1

  while IFS=$'\t' read -r name vis pub gid; do
    [ "$(lower "$name")" = "$(lower "$group")" ] || continue
    found=1
    why="$(group_wide "$org" "$vis" "$pub")"
    if [ -n "$why" ]; then
      GROUP_STATE=wide
      hf_print --stderr "homefield: warning: runner group ${name} is wider than it should be: ${why}."
      hf_print --stderr "homefield: narrow it to selected repositories with public ones off (docs/runbook.md, \"Runner group\")."
    else
      GROUP_STATE=narrow
      # Recorded now, before the VM exists, so that a failed install still
      # leaves reset the one fact it needs to undo this (the first "id" in the
      # response is the group's). Without an id, reset finds the group by name.
      # shellcheck disable=SC2034  # read by cmd-install.sh
      GROUP_ID="$gid"
      log "runner group ${name} exists (selected repositories only, no public ones)"
    fi
  done <<<"$groups"
  [ "$found" = 0 ] || return 0

  [ "$GROUP_EXISTS" = 0 ] ||
    hf_print --stderr "homefield: warning: --group-exists, but gh listed the runner groups of ${org} and ${group} is not among them"
  log "creating runner group ${group}: selected repositories, public repositories off"
  if ! out="$(gh api --hostname "$host" -X POST "orgs/${org}/actions/runner-groups" -f name="$group" -f visibility=selected \
    -F allows_public_repositories=false 2>&1)"; then
    # Only wording about the plan counts as a plan problem. A bare 403 or 422
    # can be SAML enforcement, a missing permission or a taken name, and the
    # plan advice (--group Default) would open the runner to every repository.
    case "$(lower "$out")" in
      *saml*)
        group_unchecked "$group" "the organization enforces SAML single sign-on and gh's token is not authorized for it (authorize it for SSO, or gh auth refresh): ${out}"
        ;;
      *plan* | *upgrade* | *"not available"*)
        hf_print --stderr "homefield: gh said: ${out}"
        die "could not create runner group ${group}: custom runner groups need the GitHub Team plan or Enterprise. On the Free plan, pass --group Default (every repository in ${org} can then use the runner, so only do that if you trust them all) or use a repository URL (https://github.com/<owner>/<repo>)"
        ;;
      *)
        group_unchecked "$group" "gh said: ${out} (custom runner groups need the Team plan or Enterprise)"
        ;;
    esac
    return 0
  fi
  # shellcheck disable=SC2034  # read by cmd-install.sh and cmd-adopt.sh
  GROUP_STATE=created
  # Recorded now, before the VM exists, so that a failed install still leaves
  # reset the one fact it needs to undo this (the first "id" in the response is
  # the group's), plus the host the group lives on, so reset finds it there
  # even when the registration never happened and R_URL is empty. Without an
  # id, reset finds the group by its name.
  gid="$(printf '%s' "$out" | grep -o '"id": *[0-9][0-9]*' | head -1 | tr -cd '0-9')" || gid=""
  GROUP_ID="$gid"
  state_set group_created "${org}/${group}/${gid}/${host}" ||
    hf_print --stderr "homefield: warning: could not record that this install created the runner group ${group} (${org}); reset will not delete it, so remove it by hand if you roll back (docs/runbook.md, \"Rolling back a failed install\")"
  log "created runner group ${group}. No repository can use it yet: homefield adopt --repo <owner>/<repo> adds one (docs/adopting.md, step 5)"
}

# ── Run and variable calls shared by adopt and route ───────────────────────
# The host these run on is HOMEFIELD_GITHUB_HOST (github.com by default):
# their callers pass owner/repo slugs, not registration URLs. An optional
# trailing <host> overrides it, for callers that know the registration URL.

# repo_variable_get <owner/repo> <name> [host]: the repository variable's
# value, or "(unset)" — the form both commands print.
repo_variable_get() {
  local host="${3:-}"
  [ -n "$host" ] || host="$(github_host "")"
  gh variable get "$2" --repo "$(host_repo "$host" "$1")" 2>/dev/null || echo "(unset)"
}

# repo_variable_set <owner/repo> <name> <value> [host]: sets it, quiet on
# success.
repo_variable_set() {
  local host="${4:-}"
  [ -n "$host" ] || host="$(github_host "")"
  gh variable set "$2" --repo "$(host_repo "$host" "$1")" --body "$3" >/dev/null
}

# run_rerun <owner/repo> <run-id> [stderr-file]: re-runs it. The empty third
# argument leaves gh's stderr on the terminal (route); a file captures it
# (adopt, which reports the first line itself).
run_rerun() {
  local repo="$1" id="$2" err="${3:-}" host
  host="$(github_host "")"
  if [ -n "$err" ]; then
    gh run rerun "$id" --repo "$(host_repo "$host" "$repo")" >/dev/null 2>"$err" </dev/null
  else
    gh run rerun "$id" --repo "$(host_repo "$host" "$repo")" >/dev/null </dev/null
  fi
}
