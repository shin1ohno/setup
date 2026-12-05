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
# commit-tree), and pushes that commit to refs/heads/main. The push is a
# fast-forward or nothing: if main moved since the fetch, it is refused and
# logged as drift, never overwritten.
#
# Usage:
#   self-heal-infra-apply.sh [--dry-run] <ct> <target_mb> <target_cores>
#   self-heal-infra-apply.sh --self-test
# Exit: 0 resized/would-resize | 2 refuse (off-list / not least-priv / usage)
#       | 3 abort (API/verify failed) | 4 refuse (budget) | 5 refuse (decrease/floor)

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
  timeout 60 git -C "${HM_DIR}" fetch -q origin main 2>/dev/null || { echo "refuse:git fetch origin main failed in ${HM_DIR}"; return 2; }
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
# (fast-forward only). Echoes the commit; rc 0 pushed, 1 not.
publish_devices_edit() {
  local ct="$1" mb="$2" cores="$3" work="$4" base mode blob tree commit changed
  base=$(cat "${work}/base.sha" 2>/dev/null) || return 1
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
  timeout 60 git -C "${HM_DIR}" push -q origin "${commit}:refs/heads/main" >/dev/null 2>&1
}

# --- least-privilege identity assertion (fail-closed) ----------------------
assert_least_privilege() {
  local arn
  arn=$(aws sts get-caller-identity --profile "${AWS_PROFILE_RESIZE}" --query Arn --output text 2>/dev/null)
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

# --- main resize flow (PVE-API-direct) -------------------------------------
do_resize() {
  local dry="$1" ct="$2" mb="$3" cores="$4" v rc ct_id tok resp new_mb new_cores work commit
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

  tok=$(aws ssm get-parameter --name "${RESIZE_TOKEN_SSM}" --with-decryption \
          --profile "${AWS_PROFILE_RESIZE}" --region "${AWS_REGION_RESIZE}" \
          --query 'Parameter.Value' --output text 2>/dev/null)
  [ -n "${tok}" ] && [ "${tok}" != "None" ] || refuse "could not fetch ${RESIZE_TOKEN_SSM} via ${AWS_PROFILE_RESIZE} — fail-closed" 2

  if [ "${dry}" = 1 ]; then
    # confirm the token can READ the target (VM.Audit) — proves reachability +
    # that the CT is within the token's per-CT ACL — without mutating anything.
    resp=$(_pve_curl "${tok}" GET "/api2/json/nodes/${PVE_NODE}/lxc/${ct_id}/config")
    unset tok
    new_mb=$(jq -r '.data.memory // empty' <<<"${resp}" 2>/dev/null)
    [ -n "${new_mb}" ] || refuse "dry-run: cannot read CT ${ct_id} config via scoped token (ACL? reachability?)" 3
    log "dry-run: ${ct}(${ct_id}) readable=${new_mb}MB, would PUT ${mb}MB/${cores}c"
    exit 0
  fi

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

  # drift consistency: publish the edit prepared (and checked) before the PUT
  # as one commit on the fetched origin/main, so a later human `terraform
  # apply` does not revert the resize. A refused push (main moved) is drift.
  if commit=$(publish_devices_edit "${ct}" "${mb}" "${cores}" "${work}"); then
    log "devices.json: pushed ${commit} to home-monitor main"
  else
    log "WARN: devices.json commit ${commit:-<none>} not pushed (main moved or push failed; live resize applied; drift until reconciled)"
  fi

  mkdir -p "${STATE_DIR}"; echo "$(date -u +%Y-%m-%d) $(date -u +%FT%TZ) ${mb}MB/${cores}c" >> "${STATE_DIR}/${ct}.applies"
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
    exit "${sub_fail}"
  ) || fail=1
  rm -rf "${tmp}"
  if [ "${fail}" = 0 ]; then echo "self-test: PASS"; return 0; fi
  echo "self-test: FAIL"; return 1
}

case "${1:-}" in
  --self-test) self_test ;;
  --dry-run)   shift; [ $# -eq 3 ] || refuse "usage: --dry-run <ct> <target_mb> <target_cores>"; do_resize 1 "$1" "$2" "$3" ;;
  '' )         refuse "usage: self-heal-infra-apply.sh [--dry-run] <ct> <target_mb> <target_cores> | --self-test" ;;
  * )          [ $# -eq 3 ] || refuse "usage: self-heal-infra-apply.sh <ct> <target_mb> <target_cores>"; do_resize 0 "$1" "$2" "$3" ;;
esac
