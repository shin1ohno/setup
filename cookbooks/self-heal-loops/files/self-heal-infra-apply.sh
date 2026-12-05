#!/usr/bin/env bash
#
# self-heal-infra-apply.sh — Phase 3B (PVE-API-direct). Autonomous CT memory/cores
# resize. Managed by cookbooks/self-heal-loops. Do not edit by hand.
#
# DESIGN (setup#642, docs/self-heal-phase3-security-review.md): the resolve LLM
# proposes only {ct, target_mb, target_cores}; this deterministic wrapper does the
# resize by calling the PVE API directly with a SCOPED token — no terraform, no
# state, no state split. The hard boundary is the token itself: the PVE
# `svc-resize@pve!selfheal` token has role SelfHealResize (VM.Config.Memory,
# VM.Config.CPU, VM.Audit) on a per-CT ACL for the allowlisted CTs ONLY, so even a
# prompt-injected or buggy wrapper CANNOT create/destroy a CT, touch disk/network,
# or reach a non-allowlisted CT — the token physically can't. On top of that the
# wrapper enforces:
#   - non-admin identity (pve-resize AWS profile; refuses if it looks admin /
#     is unusable — fail-closed when unprovisioned).                     [2a]
#   - allowlist ∩ [min,max] ceiling+FLOOR + INCREASE-ONLY (never shrink). [1a]
#   - per-CT daily budget (cooldown vs host RAM oversubscription).        [3d]
#   - re-reads the CT config after the PUT and confirms it reflects the request.
# After a successful resize it updates contracts/devices.json (memory/cores) and
# commits, so the next human `terraform apply` sees no drift.
#
# That file also carries the role assignment from role split phase 3 on
# (home-monitor decides which machine holds which role), so the wrapper is
# confined to its own edit [C7] and never uses the shared clone's working
# tree, index or HEAD, where interactive sessions keep feature branches and
# unpushed commits. Before any PVE call it fetches origin main, takes the
# base from origin/main:contracts/devices.json, applies the jq edit to that
# base and refuses unless the result, compared with the base (jq -S, minus
# .devices[<ct>].lxc.memory and .cores), changes nothing else and carries
# the requested values. After the resize it writes the edit as a commit
# whose only parent is that base and which changes only that path (a
# temporary index: read-tree, update-index --cacheinfo, write-tree,
# commit-tree), and pushes that commit to refs/heads/main as a
# compare-and-swap: the push succeeds only while remote main still is that
# base. When it is refused (main moved, or the push failed), the wrapper
# fetches again, rebuilds and re-checks the edit on the new base and pushes
# again, up to PUBLISH_TRIES times; if the resize is still unrecorded it
# exits 6, which self-heal-resolve treats as needs-human.
#
# The increase-only rule also holds against the live CT: before the PUT the
# wrapper reads the CT's config with the scoped token and refuses a request
# below the live memory or cores (exit 5). When the live CT already has the
# requested size (a resize whose record failed earlier), it skips the PUT and
# only records it. Runs are serialised by a lock in STATE_DIR.
#
# Time bound: every step that can block has its own limit, so a run ends
# within WORST_CASE seconds (computed below and checked at start): the lock
# wait (LOCK_WAIT 120), the first fetch (GIT_TIMEOUT 40), sts and the token
# read (AWS_TIMEOUT 30 each), the live GET, the PUT and the re-GET (curl
# --max-time 20 each) with sleep 2, the first push (40) and up to
# PUBLISH_TRIES-1 = 2 retries of fetch + push (80 each):
#   120 + 40 + 2*30 + 3*20 + 2 + 40 + 2*80 = 482 s.
# self-heal-resolve calls the wrapper under `timeout 570` inside a Bash call
# of 600000 ms, the most Claude Code allows without BASH_MAX_TIMEOUT_MS, so
# the wrapper finishes, or `timeout` kills it with 124, before the Bash call
# would be moved to the background with no exit code.
#
# Usage:
#   self-heal-infra-apply.sh [--dry-run] <ct> <target_mb> <target_cores>
#   self-heal-infra-apply.sh --show-live <ct|ct_id>
#   self-heal-infra-apply.sh --self-test
# --show-live is the read-only reconcile read: the scoped GET of the CT's
# config, printed as "live <ct_id> memory=<mb> cores=<cores>". It takes no
# lock, fetches nothing, validates nothing and writes nothing; a CT key is
# resolved to its ct_id from the clone's existing origin/main.
# Exit: 0 resized and recorded / would resize / live size shown
#       | 2 refuse (off-list / not least-priv / usage / base unreadable /
#       another run holds the lock / time bound over budget)
#       | 3 abort (API/verify failed) | 4 refuse (budget)
#       | 5 refuse (decrease/floor, against devices.json or the live CT)
#       | 6 resized but not recorded in home-monitor main (needs a human)

set -uo pipefail

HM_DIR="${SELF_HEAL_HM_DIR:-${HOME}/ManagedProjects/home-monitor}"
DEVICES="${SELF_HEAL_DEVICES_JSON:-${HM_DIR}/contracts/devices.json}"
ALLOWLIST="${SELF_HEAL_INFRA_ALLOWLIST:-/usr/local/share/self-heal/infra-resize-allowlist.json}"
STATE_DIR="${SELF_HEAL_INFRA_STATE_DIR:-${HOME}/.claude/self-heal-infra}"
AWS_PROFILE_RESIZE="${SELF_HEAL_INFRA_AWS_PROFILE:-pve-resize}"
RESIZE_TOKEN_SSM="${SELF_HEAL_RESIZE_TOKEN_SSM:-/pve/resize-token}"
AWS_REGION_RESIZE="${SELF_HEAL_INFRA_AWS_REGION:-ap-northeast-1}"
PVE_NODE="${SELF_HEAL_PVE_NODE:-pro}"
# TLS: verify the PVE API cert against the pinned PVE root CA (the cert's SAN
# includes the LAN IP, so --cacert verifies by IP with no --resolve). Fail-closed
# if the CA is absent, UNLESS SELF_HEAL_ALLOW_INSECURE_PVE=1 is explicitly set
# (bootstrap-only opt-in; production runs must have the CA and verify).
PVE_CA="${SELF_HEAL_PVE_CA:-/etc/self-heal/pve-ca.pem}"
PUBLISH_TRIES="${SELF_HEAL_INFRA_PUBLISH_TRIES:-3}"
LOCK_WAIT="${SELF_HEAL_INFRA_LOCK_WAIT:-120}"
GIT_TIMEOUT="${SELF_HEAL_INFRA_GIT_TIMEOUT:-40}"
AWS_TIMEOUT="${SELF_HEAL_INFRA_AWS_TIMEOUT:-30}"
# Worst-case run time (see "Time bound" above) and the most it may be:
# self-heal-resolve's `timeout 570` minus a margin for jq and local git.
WORST_CASE=$(( LOCK_WAIT + GIT_TIMEOUT + 2 * AWS_TIMEOUT + 3 * 20 + 2 + GIT_TIMEOUT + (PUBLISH_TRIES - 1) * 2 * GIT_TIMEOUT ))
WORST_CASE_MAX=540
# The one path the wrapper may commit, relative to HM_DIR.
DEVICES_REL="contracts/devices.json"

log() { echo "[$(date -u +%FT%TZ)] $*"; }
refuse() { echo "refuse: $*" >&2; exit "${2:-2}"; }

# --- pure: validate a requested resize (allowlist + current + increase-only) ---
# echoes "ok" or "refuse:<reason>"; rc 0/nonzero
validate_resize() {
  local ct="$1" mb="$2" cores="$3" entry cur_mb cur_cores min_mb max_mb min_c max_c budget used today
  case "${mb}" in ''|*[!0-9]*) echo "refuse:target_mb not numeric"; return 2 ;; esac
  case "${cores}" in ''|*[!0-9]*) echo "refuse:target_cores not numeric"; return 2 ;; esac
  [ -f "${ALLOWLIST}" ] || { echo "refuse:allowlist missing"; return 2; }
  entry=$(jq -c --arg c "${ct}" '.resizable[]? | select(.ct==$c)' "${ALLOWLIST}" 2>/dev/null | head -1)
  [ -n "${entry}" ] || { echo "refuse:${ct} not in infra-resize-allowlist"; return 2; }

  min_mb=$(jq -r '.min_memory_mb' <<<"${entry}"); max_mb=$(jq -r '.max_memory_mb' <<<"${entry}")
  min_c=$(jq -r '.min_cores' <<<"${entry}");      max_c=$(jq -r '.max_cores' <<<"${entry}")
  budget=$(jq -r '.per_ct_daily_budget // 1' <<<"${entry}")

  { [ "${mb}" -ge "${min_mb}" ] && [ "${mb}" -le "${max_mb}" ]; } || { echo "refuse:target_mb ${mb} outside [${min_mb},${max_mb}]"; return 5; }
  { [ "${cores}" -ge "${min_c}" ] && [ "${cores}" -le "${max_c}" ]; } || { echo "refuse:target_cores ${cores} outside [${min_c},${max_c}]"; return 5; }

  [ -f "${DEVICES}" ] || { echo "refuse:devices.json missing"; return 2; }
  cur_mb=$(jq -r --arg c "${ct}" '.devices[$c].lxc.memory' "${DEVICES}" 2>/dev/null)
  cur_cores=$(jq -r --arg c "${ct}" '.devices[$c].lxc.cores' "${DEVICES}" 2>/dev/null)
  case "${cur_mb}${cur_cores}" in *null*|'') echo "refuse:${ct} not found in devices.json"; return 2 ;; esac
  { [ "${mb}" -ge "${cur_mb}" ] && [ "${cores}" -ge "${cur_cores}" ]; } || { echo "refuse:decrease not allowed (cur ${cur_mb}MB/${cur_cores}c -> ${mb}MB/${cores}c)"; return 5; }
  { [ "${mb}" -gt "${cur_mb}" ] || [ "${cores}" -gt "${cur_cores}" ]; } || { echo "refuse:no-op (already ${cur_mb}MB/${cur_cores}c)"; return 5; }

  today=$(date -u +%Y-%m-%d)
  used=0
  [ -f "${STATE_DIR}/${ct}.applies" ] && used=$(grep -c "^${today} " "${STATE_DIR}/${ct}.applies" 2>/dev/null || echo 0)
  [ "${used}" -lt "${budget}" ] || { echo "refuse:daily budget ${budget} reached for ${ct} (${used} today)"; return 4; }

  echo "ok"; return 0
}

# --- devices.json confinement [C7] -----------------------------------------
# check_devices_edit <ct> <mb> <cores> <base file text> <candidate file>
# echoes "ok" or "refuse:<reason>": the candidate equals the base file except
# .devices[<ct>].lxc.memory and .cores, which carry the requested values.
check_devices_edit() {
  local ct="$1" mb="$2" cores="$3" head="$4" cand="$5" strip a b got
  strip='del(.devices[$c].lxc.memory, .devices[$c].lxc.cores)'
  a=$(jq -S --arg c "${ct}" "${strip}" <<<"${head}" 2>/dev/null) || { echo "refuse:base ${DEVICES_REL} does not parse"; return 2; }
  b=$(jq -S --arg c "${ct}" "${strip}" "${cand}" 2>/dev/null) || { echo "refuse:edited ${DEVICES_REL} does not parse"; return 2; }
  if [ -z "${a}" ] || [ "${a}" != "${b}" ]; then
    echo "refuse:the edit changes ${DEVICES_REL} outside .devices[${ct}].lxc.memory/cores"; return 2
  fi
  got=$(jq -c --arg c "${ct}" '[.devices[$c].lxc.memory, .devices[$c].lxc.cores]' "${cand}" 2>/dev/null)
  [ "${got}" = "[${mb},${cores}]" ] || { echo "refuse:the edit sets ${got}, wanted [${mb},${cores}]"; return 2; }
  echo "ok"; return 0
}

# prepare_devices_edit <ct> <mb> <cores> <workdir>: fetches origin main and
# writes <workdir>/base.sha (the origin/main commit), <workdir>/base.json (its
# contracts/devices.json) and <workdir>/edit.json (the checked edit). Echoes
# "ok" or "refuse:<reason>". Runs before any PVE call, so a refusal resizes
# nothing; nothing in HM_DIR changes but its remote-tracking ref.
prepare_devices_edit() {
  local ct="$1" mb="$2" cores="$3" work="$4" base v rc
  timeout "${GIT_TIMEOUT}" git -C "${HM_DIR}" fetch -q origin main 2>/dev/null || { echo "refuse:git fetch origin main failed in ${HM_DIR}"; return 2; }
  base=$(git -C "${HM_DIR}" rev-parse --verify -q "refs/remotes/origin/main^{commit}") || { echo "refuse:no origin/main in ${HM_DIR}"; return 2; }
  git -C "${HM_DIR}" show "${base}:${DEVICES_REL}" > "${work}/base.json" 2>/dev/null || { echo "refuse:cannot read origin/main:${DEVICES_REL}"; return 2; }
  jq --arg c "${ct}" --argjson mb "${mb}" --argjson cores "${cores}" \
    '.devices[$c].lxc.memory = $mb | .devices[$c].lxc.cores = $cores' "${work}/base.json" > "${work}/edit.json" 2>/dev/null \
    || { echo "refuse:jq edit of ${DEVICES_REL} failed"; return 2; }
  v=$(check_devices_edit "${ct}" "${mb}" "${cores}" "$(cat "${work}/base.json")" "${work}/edit.json"); rc=$?
  [ "${v}" = "ok" ] && echo "${base}" > "${work}/base.sha"
  echo "${v}"; return "${rc}"
}

# publish_devices_edit <ct> <mb> <cores> <workdir>: commits <workdir>/edit.json
# as contracts/devices.json on top of <workdir>/base.sha alone, refuses unless
# that commit changes only that path, and pushes it to refs/heads/main
# only while remote main is still that base (compare-and-swap with
# --force-with-lease=<ref>:<base>; the commit's parent is the base, so the
# update is a fast-forward of exactly that commit). Echoes the commit when
# it builds one; rc 0 pushed or already recorded, 1 not.
publish_devices_edit() {
  local ct="$1" mb="$2" cores="$3" work="$4" base mode blob tree commit changed
  base=$(cat "${work}/base.sha" 2>/dev/null) || return 1
  # Already recorded on this base (an earlier run's record landed): nothing to do.
  cmp -s "${work}/base.json" "${work}/edit.json" && { echo "${base}"; return 0; }
  mode=$(git -C "${HM_DIR}" ls-tree "${base}" -- "${DEVICES_REL}" | cut -d' ' -f1)
  [ -n "${mode}" ] || mode=100644
  blob=$(git -C "${HM_DIR}" hash-object -w "${work}/edit.json") || return 1
  GIT_INDEX_FILE="${work}/index" git -C "${HM_DIR}" read-tree "${base}" || return 1
  GIT_INDEX_FILE="${work}/index" git -C "${HM_DIR}" update-index --cacheinfo "${mode},${blob},${DEVICES_REL}" || return 1
  tree=$(GIT_INDEX_FILE="${work}/index" git -C "${HM_DIR}" write-tree) || return 1
  commit=$(git -C "${HM_DIR}" commit-tree "${tree}" -p "${base}" \
    -m "self-heal: resize ${ct} -> ${mb}MB/${cores}c (autonomous, PVE-API + devices.json sync)") || return 1
  changed=$(git -C "${HM_DIR}" diff-tree --no-commit-id --name-only -r "${base}" "${commit}")
  [ "${changed}" = "${DEVICES_REL}" ] || { log "WARN: built commit ${commit} changes '${changed}', not only ${DEVICES_REL}; not pushing"; return 1; }
  echo "${commit}"
  timeout "${GIT_TIMEOUT}" git -C "${HM_DIR}" push -q --force-with-lease="refs/heads/main:${base}" origin "${commit}:refs/heads/main" >/dev/null 2>&1
}

# record_resize <ct> <mb> <cores> <workdir>: publish_devices_edit, and on a
# refusal fetch again, re-prepare (and so re-check) on the new base and
# retry, PUBLISH_TRIES times in all. When the fresh base already records
# exactly the request (an earlier push landed although git reported a
# failure, or someone recorded the same size), it is done. Otherwise a retry
# compares the CT's lxc {ct_id, memory, cores} on the fresh base with the
# first base: when someone changed them meanwhile, the wrapper does not
# overwrite that change and gives up (rc 1). Echoes the commit that records
# the size; rc 0 recorded, 1 not.
record_resize() {
  local ct="$1" mb="$2" cores="$3" work="$4" try=1 dir="$4" v was now
  while :; do
    if publish_devices_edit "${ct}" "${mb}" "${cores}" "${dir}"; then return 0; fi
    [ "${try}" -lt "${PUBLISH_TRIES}" ] || return 1
    try=$((try + 1))
    log "devices.json: push refused or failed; re-preparing on a fresh origin/main (try ${try}/${PUBLISH_TRIES})" >&2
    dir="${work}/try${try}"; mkdir -p "${dir}"
    v=$(prepare_devices_edit "${ct}" "${mb}" "${cores}" "${dir}") || { log "devices.json: re-prepare refused: ${v#refuse:}" >&2; return 1; }
    if cmp -s "${dir}/base.json" "${dir}/edit.json"; then
      log "devices.json: origin/main already records ${ct} ${mb}MB/${cores}c" >&2
      cat "${dir}/base.sha"; return 0
    fi
    was=$(jq -c --arg c "${ct}" '.devices[$c].lxc | {ct_id, memory, cores}' "${work}/base.json" 2>/dev/null)
    now=$(jq -c --arg c "${ct}" '.devices[$c].lxc | {ct_id, memory, cores}' "${dir}/base.json" 2>/dev/null)
    if [ -z "${was}" ] || [ "${was}" != "${now}" ]; then
      log "devices.json: ${ct}'s lxc changed on main since the first fetch (${was} -> ${now}); not overwriting it" >&2
      return 1
    fi
  done
}

# --- least-privilege identity assertion (fail-closed) ----------------------
assert_least_privilege() {
  local arn
  arn=$(timeout "${AWS_TIMEOUT}" aws sts get-caller-identity --profile "${AWS_PROFILE_RESIZE}" --query Arn --output text 2>/dev/null)
  [ -n "${arn}" ] && [ "${arn}" != "None" ] || refuse "AWS profile '${AWS_PROFILE_RESIZE}' unusable (unprovisioned?) — fail-closed" 2
  case "${arn}" in
    *:user/sh1admin|*:root|*[Aa]dmin*) refuse "identity ${arn} looks admin — refusing (resize path must be least-priv ${AWS_PROFILE_RESIZE})" 2 ;;
  esac
  log "identity ${arn} (least-priv OK)"
}

# --- PVE API helpers (scoped token; header via a mode-600 curl config so the
#     token never lands in argv/ps) -----------------------------------------
_pve_endpoint() {
  local ip
  ip=$(jq -r '.devices["pve-host"].ip // .devices["pve-host"].lxc.ip // empty' "${DEVICES}" 2>/dev/null)
  echo "https://${ip:-192.168.1.10}:8006"
}
# _pve_curl <token> <method> <path> [data]  -> response body on stdout
_pve_curl() {
  local tok="$1" method="$2" path="$3" data="${4:-}" cfg rc
  local -a tls
  if [ -f "${PVE_CA}" ]; then
    tls=(--cacert "${PVE_CA}")            # verify against the pinned PVE root CA
  elif [ "${SELF_HEAL_ALLOW_INSECURE_PVE:-0}" = "1" ]; then
    tls=(-k)                              # explicit bootstrap opt-in ONLY
  else
    echo "refuse: PVE CA ${PVE_CA} absent and SELF_HEAL_ALLOW_INSECURE_PVE!=1 — fail-closed on TLS" >&2
    return 7
  fi
  cfg=$(mktemp); chmod 600 "${cfg}"
  printf 'header = "Authorization: PVEAPIToken=%s"\n' "${tok}" > "${cfg}"
  if [ -n "${data}" ]; then
    curl -s --max-time 20 "${tls[@]}" -K "${cfg}" -X "${method}" --data "${data}" "$(_pve_endpoint)${path}"; rc=$?
  else
    curl -s --max-time 20 "${tls[@]}" -K "${cfg}" -X "${method}" "$(_pve_endpoint)${path}"; rc=$?
  fi
  rm -f "${cfg}"
  return "${rc}"
}

# _resize_token: the scoped PVE token from SSM (never printed).
_resize_token() {
  timeout "${AWS_TIMEOUT}" aws ssm get-parameter --name "${RESIZE_TOKEN_SSM}" --with-decryption \
    --profile "${AWS_PROFILE_RESIZE}" --region "${AWS_REGION_RESIZE}" \
    --query 'Parameter.Value' --output text 2>/dev/null
}

# --- read-only reconcile read ----------------------------------------------
# show_live <ct|ct_id>: prints the live memory and cores of the CT with the
# scoped token. No lock, no fetch, no validation, no write.
show_live() {
  local ct="$1" ct_id tok resp live_mb live_cores v
  case "${ct}" in
    ''|*[!0-9]*)
      ct_id=$(git -C "${HM_DIR}" show "refs/remotes/origin/main:${DEVICES_REL}" 2>/dev/null \
                | jq -r --arg c "${ct}" '.devices[$c].lxc.ct_id // empty' 2>/dev/null) ;;
    *) ct_id="${ct}" ;;
  esac
  case "${ct_id}" in ''|*[!0-9]*) refuse "no numeric ct_id for ${ct} in the clone's origin/main:${DEVICES_REL}" 2 ;; esac
  assert_least_privilege >&2
  tok=$(_resize_token)
  [ -n "${tok}" ] && [ "${tok}" != "None" ] || refuse "could not fetch ${RESIZE_TOKEN_SSM} via ${AWS_PROFILE_RESIZE} — fail-closed" 2
  resp=$(_pve_curl "${tok}" GET "/api2/json/nodes/${PVE_NODE}/lxc/${ct_id}/config"); unset tok
  live_mb=$(jq -r '.data.memory // empty' <<<"${resp}" 2>/dev/null)
  live_cores=$(jq -r '.data.cores // empty' <<<"${resp}" 2>/dev/null)
  for v in "${live_mb}" "${live_cores}"; do
    case "${v}" in ''|*[!0-9]*) refuse "cannot read CT ${ct_id} memory and cores via scoped token; got '${live_mb}'/'${live_cores}'" 3 ;; esac
  done
  echo "live ${ct_id} memory=${live_mb} cores=${live_cores}"
  exit 0
}

# --- main resize flow (PVE-API-direct) -------------------------------------
do_resize() {
  local dry="$1" ct="$2" mb="$3" cores="$4" v rc ct_id tok resp new_mb new_cores work commit live_mb live_cores
  [ "${WORST_CASE}" -le "${WORST_CASE_MAX}" ] || refuse "worst-case run time ${WORST_CASE}s exceeds ${WORST_CASE_MAX}s (LOCK_WAIT/GIT_TIMEOUT/AWS_TIMEOUT/PUBLISH_TRIES)" 2
  mkdir -p "${STATE_DIR}" || refuse "cannot create ${STATE_DIR}" 2
  # One resize at a time: two overlapping runs would prepare on the same
  # origin/main and the second record would be refused.
  exec 8>>"${STATE_DIR}/infra-apply.lock" || refuse "cannot open ${STATE_DIR}/infra-apply.lock" 2
  flock -w "${LOCK_WAIT}" 8 || refuse "another self-heal-infra-apply run holds ${STATE_DIR}/infra-apply.lock" 2
  work=$(mktemp -d) || refuse "mktemp failed" 2
  # shellcheck disable=SC2064  # expand now: work is local to this function
  trap "rm -rf '${work}'" EXIT
  v=$(prepare_devices_edit "${ct}" "${mb}" "${cores}" "${work}"); rc=$?
  [ "${v}" = "ok" ] || refuse "${v#refuse:}" "${rc}"
  # Validate and resolve the CT against origin/main's file, the base the
  # commit will have, not the shared clone's working copy.
  DEVICES="${work}/base.json"
  v=$(validate_resize "${ct}" "${mb}" "${cores}"); rc=$?
  [ "${v}" = "ok" ] || refuse "${v#refuse:}" "${rc}"

  assert_least_privilege

  ct_id=$(jq -r --arg c "${ct}" '.devices[$c].lxc.ct_id' "${DEVICES}" 2>/dev/null)
  case "${ct_id}" in ''|*[!0-9]*) refuse "no numeric ct_id for ${ct} in devices.json" 2 ;; esac

  tok=$(_resize_token)
  [ -n "${tok}" ] && [ "${tok}" != "None" ] || refuse "could not fetch ${RESIZE_TOKEN_SSM} via ${AWS_PROFILE_RESIZE} — fail-closed" 2

  # The live CT is the floor (VM.Audit read with the scoped token): devices.json
  # on main can lag behind it after a resize whose record failed.
  resp=$(_pve_curl "${tok}" GET "/api2/json/nodes/${PVE_NODE}/lxc/${ct_id}/config")
  live_mb=$(jq -r '.data.memory // empty' <<<"${resp}" 2>/dev/null)
  live_cores=$(jq -r '.data.cores // empty' <<<"${resp}" 2>/dev/null)
  for v in "${live_mb}" "${live_cores}"; do
    case "${v}" in ''|*[!0-9]*) unset tok; refuse "cannot read CT ${ct_id} memory and cores via scoped token (ACL? reachability?); got '${live_mb}'/'${live_cores}'" 3 ;; esac
  done
  if [ "${mb}" -lt "${live_mb}" ] || [ "${cores}" -lt "${live_cores}" ]; then
    unset tok; refuse "decrease against the live CT not allowed (live ${live_mb}MB/${live_cores}c -> ${mb}MB/${cores}c)" 5
  fi

  if [ "${dry}" = 1 ]; then
    unset tok
    log "dry-run: ${ct}(${ct_id}) live=${live_mb}MB/${live_cores}c, would PUT ${mb}MB/${cores}c and record it"
    exit 0
  fi

  if [ "${mb}" = "${live_mb}" ] && [ "${cores}" = "${live_cores}" ]; then
    # Already this size live (an earlier run resized but did not record):
    # no PUT, only the record below.
    unset tok
    new_mb="${live_mb}" new_cores="${live_cores}"
    log "CT ${ct_id} already ${live_mb}MB/${live_cores}c live; recording only"
  else
    # PUT the new memory/cores (VM.Config.Memory / VM.Config.CPU).
    _pve_curl "${tok}" PUT "/api2/json/nodes/${PVE_NODE}/lxc/${ct_id}/config" "memory=${mb}&cores=${cores}" >/dev/null
    sleep 2
    resp=$(_pve_curl "${tok}" GET "/api2/json/nodes/${PVE_NODE}/lxc/${ct_id}/config")
    unset tok
    new_mb=$(jq -r '.data.memory // empty' <<<"${resp}")
    new_cores=$(jq -r '.data.cores // empty' <<<"${resp}")
    if [ "${new_mb}" != "${mb}" ] || [ "${new_cores}" != "${cores}" ]; then
      refuse "post-PUT verify failed: CT ${ct_id} reports ${new_mb}MB/${new_cores}c, wanted ${mb}MB/${cores}c" 3
    fi
    mkdir -p "${STATE_DIR}"; echo "$(date -u +%Y-%m-%d) $(date -u +%FT%TZ) ${mb}MB/${cores}c" >> "${STATE_DIR}/${ct}.applies"
  fi

  # drift consistency: record the size in home-monitor main, so a later
  # human `terraform apply` does not revert the resize.
  if commit=$(record_resize "${ct}" "${mb}" "${cores}" "${work}"); then
    log "devices.json: ${ct} ${mb}MB/${cores}c recorded in home-monitor main (${commit})"
  else
    log "ERROR: ${ct}(${ct_id}) is ${new_mb}MB/${new_cores}c live but home-monitor main does not record it (see the lines above); reconcile contracts/devices.json by hand"
    exit 6
  fi
  log "resized ${ct}(${ct_id}) -> ${new_mb}MB/${new_cores}c (verified)"
  exit 0
}

# --- self-test (hermetic: fixtures, a throwaway bare origin and clones) -----
self_test() {
  local fail=0 tmp; tmp=$(mktemp -d)
  _a() { [ "$1" = "$2" ] || { echo "FAIL: $3 (got '$1' want '$2')"; fail=1; }; }
  cat > "${tmp}/allow.json" <<'JSON'
{"resizable":[{"ct":"foo","ct_id":199,"allow_fields":["memory","cores"],"min_memory_mb":1024,"max_memory_mb":4096,"min_cores":1,"max_cores":4,"per_ct_daily_budget":2}]}
JSON
  cat > "${tmp}/devices.json" <<'JSON'
{"devices":{"foo":{"kind":"lxc","lxc":{"ct_id":199,"memory":2048,"cores":2}}}}
JSON
  ALLOWLIST="${tmp}/allow.json" DEVICES="${tmp}/devices.json" STATE_DIR="${tmp}/state"
  _a "$(validate_resize foo 3072 2)" ok                          "increase in-range -> ok"
  _a "$(validate_resize foo 1024 1 | cut -c1-6)" refuse          "decrease -> refuse"
  _a "$(validate_resize foo 8192 2 | cut -c1-6)" refuse          "over ceiling -> refuse"
  _a "$(validate_resize foo 512 2 | cut -c1-6)"  refuse          "below floor -> refuse"
  _a "$(validate_resize bar 3072 2 | cut -c1-6)" refuse          "off-list CT -> refuse"
  _a "$(validate_resize foo 2048 2 | cut -c1-6)" refuse          "no-op -> refuse"
  mkdir -p "${tmp}/state"; today=$(date -u +%Y-%m-%d)
  printf '%s x\n%s y\n' "${today}" "${today}" > "${tmp}/state/foo.applies"
  _a "$(validate_resize foo 3072 2 | cut -c1-6)" refuse          "daily budget exhausted -> refuse"

  # devices.json confinement [C7]: a bare origin and the shared clone, both
  # throwaway. Identity and signing come from GIT_CONFIG_* so the operator's
  # config is never read.
  (
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_COUNT=4 \
      GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=self-test \
      GIT_CONFIG_KEY_1=user.email GIT_CONFIG_VALUE_1=self-test@example.invalid \
      GIT_CONFIG_KEY_2=commit.gpgsign GIT_CONFIG_VALUE_2=false \
      GIT_CONFIG_KEY_3=init.defaultBranch GIT_CONFIG_VALUE_3=main
    sub_fail=0
    _b() { [ "$1" = "$2" ] || { echo "FAIL: $3 (got '$1' want '$2')"; sub_fail=1; }; }
    origin="${tmp}/origin.git" hm="${tmp}/hm" other="${tmp}/other"
    git init -q --bare "${origin}"
    git clone -q "${origin}" "${hm}" 2>/dev/null
    mkdir -p "${hm}/contracts"
    cat > "${hm}/contracts/devices.json" <<'JSON'
{"version":3,"devices":{"foo":{"kind":"lxc","lxc":{"ct_id":199,"memory":2048,"cores":2},"roles":[{"role":"r1"}]},"bar":{"kind":"lxc","lxc":{"ct_id":198,"memory":1024,"cores":1}}}}
JSON
    printf '{"other":1}\n' > "${hm}/contracts/other.json"
    printf 'notes\n' > "${hm}/README"
    git -C "${hm}" add -A && git -C "${hm}" commit -q -m init && git -C "${hm}" push -q origin HEAD:refs/heads/main 2>/dev/null \
      || { echo "FAIL: self-test git repos"; exit 1; }
    git clone -q "${origin}" "${other}" 2>/dev/null
    HM_DIR="${hm}"
    om() { git -C "${origin}" rev-parse refs/heads/main; }
    w() { local d; d=$(mktemp -d "${tmp}/w.XXXX"); echo "${d}"; }

    # (8) the shared clone sits on a feature branch with an unpushed commit
    # that changes devices.json (a role) and adds a file, a staged edit of
    # another path, a staged edit of devices.json and an untracked file. The
    # resize publishes one commit on origin/main that changes only
    # memory/cores of the CT; none of the clone's own changes reach main, and
    # the clone's HEAD, index and working tree are as before.
    git -C "${hm}" checkout -q -b feature/roles
    jq -c '.devices.bar.roles = [{"role":"r9"}]' "${hm}/contracts/devices.json" > "${tmp}/d" && cp "${tmp}/d" "${hm}/contracts/devices.json"
    printf 'resource "x" "y" {}\n' > "${hm}/new.tf"
    git -C "${hm}" add -A && git -C "${hm}" commit -q -m "unreviewed: bar gains r9"
    printf '{"other":2}\n' > "${hm}/contracts/other.json" && git -C "${hm}" add contracts/other.json
    jq -c '.devices.foo.roles = []' "${hm}/contracts/devices.json" > "${tmp}/d" && cp "${tmp}/d" "${hm}/contracts/devices.json" && git -C "${hm}" add contracts/devices.json
    printf 'local edit\n' >> "${hm}/README"
    printf 'scratch\n' > "${hm}/untracked.txt"
    state_before="$(git -C "${hm}" rev-parse HEAD) $(git -C "${hm}" status --porcelain | sort | tr '\n' ' ')"
    base=$(om); wd=$(w)
    _b "$(prepare_devices_edit foo 3072 3 "${wd}")" ok "(8) prepare on origin/main while the clone is on a feature branch"
    commit=$(publish_devices_edit foo 3072 3 "${wd}"); rc=$?
    _b "${rc}" 0 "(8) the commit is pushed"
    _b "$(om)" "${commit}" "(8) origin main is the wrapper's commit"
    _b "$(git -C "${origin}" rev-parse "${commit}^")" "${base}" "(8) its only parent is the fetched origin/main"
    _b "$(git -C "${origin}" rev-list --count "${base}..$(om)")" 1 "(8) exactly one commit reached main"
    _b "$(git -C "${origin}" diff-tree --no-commit-id --name-only -r "${base}" "$(om)" | tr '\n' ' ')" "contracts/devices.json " "(8) main gains a change to contracts/devices.json only"
    _b "$(git -C "${origin}" show "$(om):contracts/devices.json" | jq -c '[.devices.foo.lxc, .devices.foo.roles, .devices.bar.roles]')" \
      '[{"ct_id":199,"memory":3072,"cores":3},[{"role":"r1"}],null]' "(8) main has the new size and none of the clone's role edits"
    _b "$(git -C "${hm}" rev-parse HEAD) $(git -C "${hm}" status --porcelain | sort | tr '\n' ' ')" "${state_before}" "(8) the clone's HEAD, index and working tree are untouched"

    # (9) check_devices_edit refuses an edit outside .devices[ct].lxc.memory
    # and .cores (a role, another CT's size, another field of the same CT)
    # and an edit whose memory/cores differ from the request.
    head=$(git -C "${origin}" show "$(om):contracts/devices.json")
    printf '%s\n' "${head}" > "${tmp}/h"
    jq -c '.devices.foo.lxc.memory = 4096 | .devices.foo.roles = []' "${tmp}/h" > "${tmp}/c1"
    jq -c '.devices.foo.lxc.memory = 4096 | .devices.bar.lxc.memory = 4096' "${tmp}/h" > "${tmp}/c2"
    jq -c '.devices.foo.lxc.memory = 4096 | .devices.foo.lxc.ct_id = 200' "${tmp}/h" > "${tmp}/c4"
    jq -c '.devices.foo.lxc.memory = 3584' "${tmp}/h" > "${tmp}/c5"
    jq -c '.devices.foo.lxc.memory = 4096' "${tmp}/h" > "${tmp}/c3"
    _b "$(check_devices_edit foo 4096 3 "${head}" "${tmp}/c1" | cut -c1-6)" refuse "(9) edit that drops a role -> refuse"
    _b "$(check_devices_edit foo 4096 3 "${head}" "${tmp}/c2" | cut -c1-6)" refuse "(9) edit that resizes another CT -> refuse"
    _b "$(check_devices_edit foo 4096 3 "${head}" "${tmp}/c4" | cut -c1-6)" refuse "(9) edit of the CT's ct_id -> refuse"
    _b "$(check_devices_edit foo 4096 3 "${head}" "${tmp}/c5" | cut -c1-6)" refuse "(9) memory other than requested -> refuse"
    _b "$(check_devices_edit foo 4096 3 "${head}" "${tmp}/c3")" ok "(9) the requested memory-only edit -> ok"

    # (10) main moves between prepare and publish (another clone pushes a
    # role change during the PVE window): the push is refused, main keeps
    # the other change, nothing is reverted.
    wd=$(w)
    _b "$(prepare_devices_edit foo 4096 3 "${wd}")" ok "(10) prepare"
    git -C "${other}" pull -q --ff-only origin main 2>/dev/null
    jq -c '.devices.foo.roles += [{"role":"r2"}]' "${other}/contracts/devices.json" > "${tmp}/d" && cp "${tmp}/d" "${other}/contracts/devices.json"
    git -C "${other}" commit -q -am "roles: foo gains r2" && git -C "${other}" push -q origin HEAD:refs/heads/main 2>/dev/null
    moved=$(om)
    publish_devices_edit foo 4096 3 "${wd}" >/dev/null; rc=$?
    _b "${rc}" 1 "(10) a moved main refuses the push"
    _b "$(om)" "${moved}" "(10) main stays at the other clone's commit"
    _b "$(git -C "${origin}" show "$(om):contracts/devices.json" | jq -c '[.devices.foo.lxc.memory, .devices.foo.roles]')" \
      '[3072,[{"role":"r1"},{"role":"r2"}]]' "(10) the other change is kept"

    # (11) the clone's own HEAD moves between prepare and publish (a commit
    # or a pull in the shared clone): the commit is still built on the
    # prepared base, and the clone's commit does not reach main.
    wd=$(w)
    _b "$(prepare_devices_edit foo 4096 3 "${wd}")" ok "(11) prepare"
    git -C "${hm}" commit -q -m "unreviewed: drop foo's roles"
    base=$(cat "${wd}/base.sha")
    commit=$(publish_devices_edit foo 4096 3 "${wd}"); rc=$?
    _b "${rc}" 0 "(11) pushed"
    _b "$(git -C "${origin}" rev-parse "$(om)^")" "${base}" "(11) parent is the prepared base, not the clone's HEAD"
    _b "$(git -C "${origin}" show "$(om):contracts/devices.json" | jq -c '[.devices.foo.lxc.memory, .devices.foo.roles]')" \
      '[4096,[{"role":"r1"},{"role":"r2"}]]' "(11) main has the resize and keeps foo's roles"

    # (12) do_resize prepares before anything else: with origin unreachable
    # it refuses without calling aws (a stub that records any call).
    mkdir -p "${tmp}/bin"
    printf '#!/bin/sh\necho "$*" >> %s/aws-calls\nexit 1\n' "${tmp}" > "${tmp}/bin/aws"; chmod 755 "${tmp}/bin/aws"
    git -C "${hm}" remote set-url origin "${tmp}/no-such-origin.git"
    out=$(PATH="${tmp}/bin:${PATH}" ALLOWLIST="${tmp}/allow.json" STATE_DIR="${tmp}/state12" do_resize 1 foo 4096 3 2>&1); rc=$?
    _b "${rc}" 2 "(12) do_resize refuses when origin main cannot be fetched"
    _b "$(test -e "${tmp}/aws-calls" && echo called || echo none)" none "(12) no AWS (or PVE) call before the base is prepared"
    _b "$(printf '%s' "${out}" | grep -c 'git fetch origin main failed')" 1 "(12) the refusal is the fetch of the base"
    git -C "${hm}" remote set-url origin "${origin}"

    # (13) compare-and-swap: main rewound (force-pushed back to an ancestor
    # of the prepared base) between prepare and publish -> the push is
    # refused, so the rewound commits are not republished.
    wd=$(w)
    _b "$(prepare_devices_edit foo 4096 4 "${wd}")" ok "(13) prepare"
    rewound=$(git -C "${origin}" rev-parse "$(om)~1")
    git -C "${origin}" update-ref refs/heads/main "${rewound}"
    publish_devices_edit foo 4096 4 "${wd}" >/dev/null; rc=$?
    _b "${rc}" 1 "(13) a rewound main refuses the push"
    _b "$(om)" "${rewound}" "(13) main stays where it was rewound to"

    # (14) do_resize end to end, with stubs for aws (identity, token), curl
    # (the PVE API: GET and PUT of one CT's config, kept in files) and a
    # shared clone whose working copy names another ct_id: the run reads the
    # CT from origin/main, checks the live CT, PUTs, verifies and only then
    # records the size on main.
    o2="${tmp}/case14/origin.git" c2="${tmp}/case14/shared" x2="${tmp}/case14/other" pve="${tmp}/case14/pve" stub="${tmp}/case14/stub"
    git init -q --bare "${o2}"; git clone -q "${o2}" "${c2}" 2>/dev/null; mkdir -p "${c2}/contracts" "${pve}" "${stub}"
    printf '%s\n' '{"version":3,"devices":{"foo":{"kind":"lxc","lxc":{"ct_id":199,"memory":2048,"cores":2},"roles":[{"role":"r1"}]}}}' > "${c2}/contracts/devices.json"
    git -C "${c2}" add -A && git -C "${c2}" commit -q -m init && git -C "${c2}" push -q origin HEAD:refs/heads/main 2>/dev/null
    git clone -q "${o2}" "${x2}" 2>/dev/null
    jq -c '.devices.foo.lxc.ct_id = 777' "${c2}/contracts/devices.json" > "${tmp}/d" && cp "${tmp}/d" "${c2}/contracts/devices.json"
    printf '%s\n' '{"resizable":[{"ct":"foo","ct_id":199,"allow_fields":["memory","cores"],"min_memory_mb":1024,"max_memory_mb":8192,"min_cores":1,"max_cores":8,"per_ct_daily_budget":10}]}' > "${tmp}/allow14.json"
    printf '{"memory":2048,"cores":2}\n' > "${pve}/199.json"
    cat > "${stub}/aws" <<'SH'
#!/bin/sh
case "$1 $2" in
  "sts get-caller-identity") echo "arn:aws:iam::123456789012:user/system/pve-resize" ;;
  "ssm get-parameter") echo "self-test-token" ;;
  *) exit 1 ;;
esac
SH
    cat > "${stub}/curl" <<SH
#!/bin/sh
m=GET d="" u=""
while [ \$# -gt 0 ]; do
  case "\$1" in -X) m="\$2"; shift ;; --data) d="\$2"; shift ;; -K|--cacert|--max-time) shift ;; -*) ;; *) u="\$1" ;; esac
  shift
done
id=\$(echo "\$u" | sed -n 's|.*/lxc/\([0-9]*\)/config\$|\1|p')
f="${pve}/\${id}.json"
[ -f "\$f" ] || { echo '{"data":null}'; exit 0; }
if [ "\$m" = PUT ]; then
  echo "PUT \$id \$d main=\$(git -C ${o2} rev-parse refs/heads/main)" >> "${pve}/log"
  mem=\$(echo "\$d" | sed -n 's/.*memory=\([0-9]*\).*/\1/p'); cor=\$(echo "\$d" | sed -n 's/.*cores=\([0-9]*\).*/\1/p')
  printf '{"memory":%s,"cores":%s}\n' "\$mem" "\$cor" > "\$f"
  [ -n "\${PVE_PUT_HOOK:-}" ] && sh -c "\$PVE_PUT_HOOK"
  echo '{"data":null}'
else
  printf '{"data":%s}\n' "\$(cat "\$f")"
fi
SH
    chmod 755 "${stub}/aws" "${stub}/curl"
    # DEVICES is the production default, the shared clone's working copy.
    r14() { ( export PATH="${stub}:${PATH}" SELF_HEAL_ALLOW_INSECURE_PVE=1 PVE_PUT_HOOK="${2:-}"; HM_DIR="${c2}" DEVICES="${c2}/contracts/devices.json" ALLOWLIST="${tmp}/allow14.json" STATE_DIR="${tmp}/st14" \
             LOCK_WAIT=1 do_resize 0 $1 ) >"${tmp}/r14.log" 2>&1; }
    m2() { git -C "${o2}" show refs/heads/main:contracts/devices.json | jq -c "$1"; }
    puts() { grep -c '^PUT' "${pve}/log" 2>/dev/null || echo 0; }
    base14=$(git -C "${o2}" rev-parse refs/heads/main)
    r14 "foo 3072 3"; rc=$?
    _b "${rc}" 0 "(14a) resize exits 0"
    _b "$(cat "${pve}/199.json")" '{"memory":3072,"cores":3}' "(14a) the live CT is resized (ct_id from origin/main, not the clone's 777)"
    _b "$(head -1 "${pve}/log")" "PUT 199 memory=3072&cores=3 main=${base14}" "(14a) the PUT ran before main recorded anything"
    _b "$(m2 '.devices.foo.lxc')" '{"ct_id":199,"memory":3072,"cores":3}' "(14a) main records the new size after the verified PUT"
    _b "$(jq -c .devices.foo.lxc.ct_id "${c2}/contracts/devices.json")" 777 "(14a) the clone's working copy is untouched"
    printf '{"memory":4096,"cores":3}\n' > "${pve}/199.json"
    r14 "foo 3584 3"; rc=$?
    _b "${rc}" 5 "(14b) below the live memory (main lags behind) -> refuse 5"
    _b "$(puts)" 1 "(14b) no PUT"
    r14 "foo 4096 3"; rc=$?
    _b "${rc}" 0 "(14c) the live CT already has the size -> exit 0"
    _b "$(puts)" 1 "(14c) no PUT, record only"
    _b "$(m2 '[.devices.foo.lxc.memory, .devices.foo.lxc.cores]')" '[4096,3]' "(14c) main now records the live size"
    git -C "${x2}" pull -q --ff-only origin main 2>/dev/null
    r14 "foo 4096 4" "cd ${x2} && jq -c '.devices.foo.roles += [{\"role\":\"r2\"}]' contracts/devices.json > ../d14 && cp ../d14 contracts/devices.json && git commit -q -am r2 && git push -q origin HEAD:refs/heads/main"; rc=$?
    _b "${rc}" 0 "(14d) main moved during the PUT -> the record is retried on the new base"
    _b "$(m2 '[.devices.foo.lxc.cores, .devices.foo.roles]')" '[4,[{"role":"r1"},{"role":"r2"}]]' "(14d) main has the new cores and keeps the concurrent role change"
    git -C "${c2}" remote set-url --push origin "${tmp}/no-such-push.git"
    r14 "foo 5120 4"; rc=$?
    _b "${rc}" 6 "(14e) resized but not recorded after the retries -> exit 6"
    _b "$(cat "${pve}/199.json")" '{"memory":5120,"cores":4}' "(14e) the CT was resized"
    _b "$(grep -c 're-preparing' "${tmp}/r14.log")" 2 "(14e) two retries before giving up"
    git -C "${c2}" remote set-url --push origin "${o2}"
    # (14f) the cores half of the live floor: live cores above the request.
    printf '{"memory":5120,"cores":6}\n' > "${pve}/199.json"
    before=$(git -C "${o2}" rev-parse refs/heads/main)
    r14 "foo 6144 4"; rc=$?
    _b "${rc}" 5 "(14f) fewer cores than live -> refuse 5"
    _b "$(puts)" 3 "(14f) no PUT"
    _b "$(git -C "${o2}" rev-parse refs/heads/main)" "${before}" "(14f) a refused run leaves main unchanged"
    # (14g) a live GET that lacks one key (or fails) refuses with 3, no PUT.
    printf '{"memory":5120}\n' > "${pve}/199.json"
    r14 "foo 6144 6"; rc=$?
    _b "${rc}" 3 "(14g) a live config without cores -> refuse 3"
    _b "$(puts)" 3 "(14g) no PUT"
    rm -f "${pve}/199.json"
    r14 "foo 6144 6"; rc=$?
    _b "${rc}" 3 "(14g) a failed live GET -> refuse 3"
    printf '{"memory":5120,"cores":4}\n' > "${pve}/199.json"
    # (14h) a dry run changes neither the CT nor main.
    ( export PATH="${stub}:${PATH}" SELF_HEAL_ALLOW_INSECURE_PVE=1; HM_DIR="${c2}" DEVICES="${c2}/contracts/devices.json" ALLOWLIST="${tmp}/allow14.json" \
        STATE_DIR="${tmp}/st14" LOCK_WAIT=1 do_resize 1 foo 6144 6 ) >"${tmp}/r14.log" 2>&1; rc=$?
    _b "${rc}" 0 "(14h) dry run exits 0"
    _b "$(puts) $(git -C "${o2}" rev-parse refs/heads/main)" "3 ${before}" "(14h) a dry run makes no PUT and leaves main unchanged"
    # (14i) during the PUT someone changes this CT's size on main: the retry
    # does not overwrite it and the run exits 6.
    git -C "${x2}" pull -q --ff-only origin main 2>/dev/null
    r14 "foo 6144 6" "cd ${x2} && jq -c '.devices.foo.lxc.memory = 7168' contracts/devices.json > ../d14 && cp ../d14 contracts/devices.json && git commit -q -am mem7168 && git push -q origin HEAD:refs/heads/main"; rc=$?
    _b "${rc}" 6 "(14i) the CT's size changed on main during the PUT -> exit 6"
    _b "$(m2 '[.devices.foo.lxc.memory, .devices.foo.lxc.cores]')" '[7168,4]' "(14i) main keeps the concurrent change"
    _b "$(grep -c 'not overwriting' "${tmp}/r14.log")" 1 "(14i) the refusal says why"
    # (14i) the same for a concurrent cores change and a ct_id change.
    git -C "${x2}" pull -q --ff-only origin main 2>/dev/null
    r14 "foo 7168 6" "cd ${x2} && jq -c '.devices.foo.lxc.cores = 8' contracts/devices.json > ../d14 && cp ../d14 contracts/devices.json && git commit -q -am cores8 && git push -q origin HEAD:refs/heads/main"; rc=$?
    _b "${rc} $(m2 '[.devices.foo.lxc.memory, .devices.foo.lxc.cores]')" '6 [7168,8]' "(14i) a concurrent cores change -> exit 6, main keeps it"
    git -C "${x2}" pull -q --ff-only origin main 2>/dev/null
    r14 "foo 8192 8" "cd ${x2} && jq -c '.devices.foo.lxc.ct_id = 200' contracts/devices.json > ../d14 && cp ../d14 contracts/devices.json && git commit -q -am ct200 && git push -q origin HEAD:refs/heads/main"; rc=$?
    _b "${rc} $(m2 '.devices.foo.lxc')" '6 {"ct_id":200,"memory":7168,"cores":8}' "(14i) a concurrent ct_id change -> exit 6, main keeps it"
    # (14j) the lease pins the explicit base: main moved and the shared clone
    # fetched it (so origin/main there is the moved main) -> still refused.
    git -C "${x2}" pull -q --ff-only origin main 2>/dev/null
    wd="${tmp}/case14/wj"; mkdir -p "${wd}"
    _b "$( HM_DIR="${c2}" prepare_devices_edit foo 7168 6 "${wd}")" ok "(14j) prepare"
    jq -c '.devices.foo.roles += [{"role":"r3"}]' "${x2}/contracts/devices.json" > "${tmp}/d" && cp "${tmp}/d" "${x2}/contracts/devices.json"
    git -C "${x2}" commit -q -am r3 && git -C "${x2}" push -q origin HEAD:refs/heads/main 2>/dev/null
    git -C "${c2}" fetch -q origin main
    moved=$(git -C "${o2}" rev-parse refs/heads/main)
    ( HM_DIR="${c2}" publish_devices_edit foo 7168 6 "${wd}" ) >/dev/null; rc=$?
    _b "${rc} $(git -C "${o2}" rev-parse refs/heads/main)" "1 ${moved}" "(14j) the push is refused and main keeps the moved commit"
    # (15) a second run while one holds the lock refuses with 2.
    mkdir -p "${tmp}/st14"
    ( flock 9; sleep 4 ) 9>>"${tmp}/st14/infra-apply.lock" &
    sleep 1
    r14 "foo 8192 8"; rc=$?
    wait
    _b "${rc}" 2 "(15) a concurrent run is refused by the lock"
    _b "$(grep -c 'holds' "${tmp}/r14.log")" 1 "(15) the refusal names the lock"
    # (14k) the push lands but git reports a failure: the retry finds main
    # already recording the request and the run exits 0 (not 6).
    git -C "${x2}" pull -q --ff-only origin main 2>/dev/null
    jq -c '.devices.foo.lxc.ct_id = 199' "${x2}/contracts/devices.json" > "${tmp}/d" && cp "${tmp}/d" "${x2}/contracts/devices.json"
    git -C "${x2}" commit -q -am ct199 && git -C "${x2}" push -q origin HEAD:refs/heads/main 2>/dev/null
    gstub="${tmp}/case14/gitstub"; mkdir -p "${gstub}"
    printf '#!/bin/sh\n%s "$@"; rc=$?\ncase " $* " in *" push "*) exit 1 ;; esac\nexit $rc\n' "$(command -v git)" > "${gstub}/git"
    chmod 755 "${gstub}/git"
    ( export PATH="${gstub}:${stub}:${PATH}" SELF_HEAL_ALLOW_INSECURE_PVE=1; HM_DIR="${c2}" DEVICES="${c2}/contracts/devices.json" ALLOWLIST="${tmp}/allow14.json" \
        STATE_DIR="${tmp}/st14" LOCK_WAIT=1 do_resize 0 foo 8192 8 ) >"${tmp}/r14.log" 2>&1; rc=$?
    _b "${rc} $(m2 '.devices.foo.lxc')" '0 {"ct_id":199,"memory":8192,"cores":8}' "(14k) a push that landed but reported failure -> exit 0, recorded once"
    _b "$(grep -c 'already records' "${tmp}/r14.log")" 1 "(14k) the retry sees the record on main"
    # (16) --show-live: the live size only, with no lock, fetch or write,
    # even while main disagrees and another run holds the lock.
    printf '{"memory":8192,"cores":8}\n' > "${pve}/199.json"
    before=$(git -C "${o2}" rev-parse refs/heads/main)
    jq -c '.devices.foo.lxc.memory = 1024' "${x2}/contracts/devices.json" > "${tmp}/d" && cp "${tmp}/d" "${x2}/contracts/devices.json"
    git -C "${x2}" commit -q -am mem1024 && git -C "${x2}" push -q origin HEAD:refs/heads/main 2>/dev/null
    moved=$(git -C "${o2}" rev-parse refs/heads/main)
    ( flock 9; sleep 4 ) 9>>"${tmp}/st14/infra-apply.lock" &
    sleep 1
    sl() { ( export PATH="${stub}:${PATH}" SELF_HEAL_ALLOW_INSECURE_PVE=1; HM_DIR="${c2}" STATE_DIR="${tmp}/st14" show_live "$1" ) 2>/dev/null; }
    out=$(sl foo); rc=$?
    _b "${rc} ${out}" "0 live 199 memory=8192 cores=8" "(16) --show-live foo prints the live size while the lock is held"
    _b "$(sl 199)" "live 199 memory=8192 cores=8" "(16) --show-live takes a numeric ct_id"
    wait
    _b "$(git -C "${c2}" rev-parse refs/remotes/origin/main) $(git -C "${o2}" rev-parse refs/heads/main)" "${before} ${moved}" "(16) --show-live fetches nothing and writes nothing"
    _b "$(puts)" "$(grep -c '^PUT' "${pve}/log")" "(16) no PUT"
    rm -f "${pve}/199.json"
    sl foo >/dev/null; rc=$?
    _b "${rc}" 3 "(16) a failed live GET -> 3"
    # (17) the default limits fit the time bound; a larger LOCK_WAIT refuses.
    _b "${WORST_CASE}" 482 "(17) the default worst case is 482 s"
    ( LOCK_WAIT=300; WORST_CASE=$(( LOCK_WAIT + GIT_TIMEOUT + 2 * AWS_TIMEOUT + 3 * 20 + 2 + GIT_TIMEOUT + (PUBLISH_TRIES - 1) * 2 * GIT_TIMEOUT )); do_resize 1 foo 8192 8 ) >"${tmp}/r14.log" 2>&1; rc=$?
    _b "${rc} $(grep -c 'exceeds' "${tmp}/r14.log")" "2 1" "(17) a worst case over 540 s refuses with 2"
    # Every blocking network call outside self_test carries the bound the
    # arithmetic assumes (git fetch/push, aws, curl).
    unbounded=$(sed '/^self_test() {/,$d' "${BASH_SOURCE[0]}" | grep -vE '^\s*#' \
      | grep -E 'git -C "\$\{HM_DIR\}" (fetch|push)|\baws (sts|ssm) |\bcurl -s' \
      | grep -vE 'timeout "\$\{GIT_TIMEOUT\}" git -C|timeout "\$\{AWS_TIMEOUT\}" aws|curl -s --max-time 20 ' | wc -l)
    _b "${unbounded}" 0 "(17) every git fetch/push, aws and curl call has its bound"
    exit "${sub_fail}"
  ) || fail=1
  rm -rf "${tmp}"
  if [ "${fail}" = 0 ]; then echo "self-test: PASS"; return 0; fi
  echo "self-test: FAIL"; return 1
}

case "${1:-}" in
  --self-test) self_test ;;
  --dry-run)   shift; [ $# -eq 3 ] || refuse "usage: --dry-run <ct> <target_mb> <target_cores>"; do_resize 1 "$1" "$2" "$3" ;;
  --show-live) shift; [ $# -eq 1 ] || refuse "usage: --show-live <ct|ct_id>"; show_live "$1" ;;
  '' )         refuse "usage: self-heal-infra-apply.sh [--dry-run] <ct> <target_mb> <target_cores> | --show-live <ct|ct_id> | --self-test" ;;
  * )          [ $# -eq 3 ] || refuse "usage: self-heal-infra-apply.sh <ct> <target_mb> <target_cores>"; do_resize 0 "$1" "$2" "$3" ;;
esac
