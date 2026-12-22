#!/usr/bin/env bash
# live-smoke.sh — exercise wolt-cli commands against the live upstream.
# Detects Wolt-side contract drift before users do.
#
# Invoked daily by .github/workflows/live-smoke.yml. Also runnable
# locally: just run it, it'll use whatever ~/.wolt/.wolt-config.json
# you're already logged into.
#
# In CI, set:
#   WOLT_SMOKE_CONFIG_JSON  contents of ~/.wolt/.wolt-config.json
# When set, the script writes it to ~/.wolt/.wolt-config.json verbatim,
# overwriting any existing local login. Seed it with:
#     gh secret set WOLT_SMOKE_CONFIG_JSON < ~/.wolt/.wolt-config.json
# That carries the full set of session cookies Wolt requires
# (telemetryDeviceId, activeLocation, etc.) — synthesising only
# __wtoken/__wrtoken returns 401 "session expired".
# Skip the env-var path when running locally to keep your real session intact.
#
# The read-only surface (status/account/feed/venue/cart-show) always runs
# and never mutates. The cart round-trip (add → checkout preview → remove)
# is opt-in via WOLT_SMOKE_CART=1 — CI sets it; local runs leave it unset
# so the script never touches your real cart. Even when enabled it only
# previews checkout (no order is ever placed) and a trap removes only the
# quantity added by this run. Never add login/logout or real order placement
# here.

set -euo pipefail

readonly WOLT_BIN="${WOLT_BIN:-./bin/wolt}"
# Defaults preserve the repository's existing CI fixture. Every
# market-specific value is configurable so forks and local runs can exercise
# the same contracts in another supported Wolt market.
readonly SMOKE_LAT="${WOLT_SMOKE_LAT:-60.1699}"
readonly SMOKE_LON="${WOLT_SMOKE_LON:-24.9384}"
readonly SMOKE_VENUE="${WOLT_SMOKE_VENUE:-}"
readonly SMOKE_DIR="${SMOKE_DIR:-${TMPDIR:-/tmp}/wolt-smoke}"

# Cart round-trip (add → checkout preview → remove). Opt-in: only runs
# when WOLT_SMOKE_CART=1 (CI sets it) so local runs stay read-only and
# never touch your real cart. By default, the script discovers an open venue
# and a currently orderable item without required options. An explicit venue
# override remains available for controlled CI fixtures.
readonly RUN_CART_SMOKE="${WOLT_SMOKE_CART:-0}"
readonly CART_VENUE="${WOLT_SMOKE_CART_VENUE:-}"
# Grocery venue used for the sell-by-weight leg. Empty falls back to the cart
# venue and then to discovery; only grocery assortments carry weighted items.
readonly WEIGHTED_VENUE="${WOLT_SMOKE_WEIGHTED_VENUE:-}"
# Units added for the weighted leg. Must stay above 1 so removing one unit is a
# genuine partial removal rather than dropping the whole line.
readonly WEIGHTED_STEPS=2
# Units added for the option-groups leg. Must stay above 1 so removing one unit
# rebuilds the remaining line, which needs the option value prices Wolt leaves
# out of basket responses.
readonly OPTIONS_COUNT=2
# Upper bound on item-endpoint probes while looking for an option-groups fixture.
readonly OPTIONS_MAX_PROBES=12

# wolt-mcp powers the MCP checkout-preview smoke — the code path PR #23 fixed
# (the MCP handler used to POST a flat body Wolt rejected for a missing
# purchase_plan). Built on demand if the workflow didn't pre-build it, so local
# runs work the same. Only exercised inside the opt-in cart round-trip below.
# Exported so the smoke client (and the wolt-mcp it spawns) inherit it; readonly
# so nothing mutates it — but that's why we must NOT re-assign it as a
# command-prefix env below (assigning to a readonly var aborts the script).
export WOLT_MCP_BIN="${WOLT_MCP_BIN:-./bin/wolt-mcp}"
readonly WOLT_MCP_BIN

# Wolt throttles shared CI runner IPs now and then. A rate-limited step is
# retried with a doubling delay (capped at 60s) until the retry budget shared
# by the whole run is spent; after that it fails like any other step.
retry_delay_initial="${WOLT_SMOKE_RETRY_DELAY:-15}"
retry_budget="${WOLT_SMOKE_RETRY_BUDGET:-240}"

mkdir -p "${SMOKE_DIR}"

pass=0
fail=0
skipped=0
declare -a failures=()

# redact — strip anything resembling a user identifier from a stream so
# stderr can be safely printed to the public Actions log. We err on the
# side of redacting too much; debugging always has the local file with
# the unredacted body available outside the Actions log.
redact() {
  sed -E \
    -e 's/eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/<JWT>/g' \
    -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/<EMAIL>/g' \
    -e 's/[a-f0-9]{24}/<OID>/g' \
    -e 's/(__wtoken|__wrtoken|wtoken|wrtoken|wrefresh_token|access_token|refresh_token)=[^"&;[:space:]]+/\1=<REDACTED>/gI' \
    -e 's/Bearer [A-Za-z0-9._-]+/Bearer <REDACTED>/gI' \
    -e 's/-?[0-9]{1,3}\.[0-9]{3,}, ?-?[0-9]{1,3}\.[0-9]{3,}/<LATLON>/g'
}

is_success_envelope() {
  jq -e '
    type == "object"
    and has("data")
    and ((.error // null) == null)
  ' "$1" >/dev/null 2>&1
}

is_menu_envelope() {
  jq -e '
    type == "object"
    and has("data")
    and ((.error // null) == null)
    and ((.data.venue_id // null) | type == "string")
    and (.data.venue_id | test("^[0-9A-Fa-f]{24}$"))
    and ((.data.items // null) | type == "array")
  ' "$1" >/dev/null 2>&1
}

is_cart_envelope() {
  local file="$1" expected_venue="$2"
  jq -e --arg expected_venue "${expected_venue}" '
    type == "object"
    and ((.error // null) == null)
    and ((.data // null) | type == "object")
    and ((.data.venue_id // null) | type == "string")
    and ((.data.venue_id | ascii_downcase) == ($expected_venue | ascii_downcase))
    and ((.data.lines // null) | type == "array")
    and all(
      .data.lines[]?;
      ((.item_id // null) | type == "string")
      and (.item_id | test("^\\S+$"))
    )
  ' "${file}" >/dev/null 2>&1
}

is_cart_add_envelope() {
  local file="$1" expected_item="$2" expected_venue="$3"
  jq -e \
    --arg expected_item "${expected_item}" \
    --arg expected_venue "${expected_venue}" '
    type == "object"
    and ((.error // null) == null)
    and ((.data // null) | type == "object")
    and .data.mutation == "add"
    and ((.data.line_id // null) | type == "string")
    and (.data.line_id | test("^\\S+$"))
    and ((.data.venue_id // null) | type == "string")
    and (.data.venue_id | test("^[0-9A-Fa-f]{24}$"))
    and ((.data.line_id | ascii_downcase) == ($expected_item | ascii_downcase))
    and ((.data.venue_id | ascii_downcase) == ($expected_venue | ascii_downcase))
  ' "${file}" >/dev/null 2>&1
}

is_cart_remove_envelope() {
  local file="$1" expected_item="$2" expected_venue="$3"
  jq -e \
    --arg expected_item "${expected_item}" \
    --arg expected_venue "${expected_venue}" '
    type == "object"
    and ((.error // null) == null)
    and ((.data // null) | type == "object")
    and (
      .data.mutation == "remove"
      or .data.mutation == "clear"
    )
    and ((.data.line_id // null) | type == "string")
    and ((.data.venue_id // null) | type == "string")
    and ((.data.line_id | ascii_downcase) == ($expected_item | ascii_downcase))
    and ((.data.venue_id | ascii_downcase) == ($expected_venue | ascii_downcase))
    and ((.data.removed_count // null) | type == "number")
    and .data.removed_count == 1
  ' "${file}" >/dev/null 2>&1
}

# load_venue_menu "<venue>" [menu flags...]
# Loads a normal menu when the root assortment is complete. For partial
# catalogs, selects a category exposed by the venue-categories contract and
# retries against that authoritative category endpoint. This keeps live smoke
# independent of venue type and assortment shape. Output remains the selected
# menu envelope so callers can apply their usual validation and redaction.
load_venue_menu() {
  local venue="$1"
  shift

  local probe_out="${SMOKE_DIR}/venue_menu_probe.json"
  local probe_err="${SMOKE_DIR}/venue_menu_probe.err"
  local probe_rc
  if "${WOLT_BIN}" venue menu "${venue}" "$@" \
    >"${probe_out}" 2>"${probe_err}"; then
    cat "${probe_out}"
    cat "${probe_err}" >&2
    return 0
  else
    probe_rc=$?
  fi

  if ! jq -e '
      .error.code == "WOLT_INVALID_ARGUMENT"
      and ((.error.message // "") | test("assortment is partial"; "i"))
    ' "${probe_out}" >/dev/null 2>&1; then
    cat "${probe_out}"
    cat "${probe_err}" >&2
    return "${probe_rc}"
  fi

  local categories_out categories_err
  categories_out="${SMOKE_DIR}/venue_menu_categories.json"
  categories_err="${SMOKE_DIR}/venue_menu_categories.err"
  if ! "${WOLT_BIN}" venue categories "${venue}" --format json \
    >"${categories_out}" 2>"${categories_err}"; then
    cat "${probe_out}"
    cat "${probe_err}" "${categories_err}" >&2
    return "${probe_rc}"
  fi

  local -a categories=()
  local category
  while IFS= read -r category; do
    category="${category%$'\r'}"
    if [ -n "${category}" ]; then
      categories+=("${category}")
    fi
  done < <(
    jq -r '
      [
        .data.categories[]?
        | select(((.slug // "") | type) == "string")
        | select(.slug | length > 0)
      ]
      | sort_by([
          (if ((.item_refs_count // 0) > 0) then 0
           elif (.leaf // false) == true then 1
           else 2 end),
          (-1 * (.item_refs_count // 0)),
          (-1 * (.level // 0)),
          .slug
        ])
      | .[:5][]
      | .slug
    ' "${categories_out}" 2>/dev/null
  )

  local category_out="${SMOKE_DIR}/venue_menu_category.json"
  local category_err="${SMOKE_DIR}/venue_menu_category.err"
  local empty_out="${SMOKE_DIR}/venue_menu_empty_category.json"
  local empty_err="${SMOKE_DIR}/venue_menu_empty_category.err"
  : >"${category_out}"
  : >"${category_err}"
  : >"${empty_out}"
  : >"${empty_err}"
  for category in "${categories[@]}"; do
    if ! "${WOLT_BIN}" venue menu "${venue}" --category "${category}" "$@" \
      >"${category_out}" 2>"${category_err}"; then
      continue
    fi
    if ! is_menu_envelope "${category_out}"; then
      continue
    fi
    if jq -e '
        ((.data.items // null) | type == "array")
        and (.data.items | length > 0)
      ' "${category_out}" >/dev/null 2>&1; then
      cat "${category_out}"
      cat "${category_err}" >&2
      return 0
    fi
    if [ ! -s "${empty_out}" ]; then
      cp "${category_out}" "${empty_out}"
      cp "${category_err}" "${empty_err}"
    fi
  done
  if [ -s "${empty_out}" ]; then
    cat "${empty_out}"
    cat "${empty_err}" >&2
    return 0
  fi

  cat "${probe_out}"
  cat "${probe_err}" "${categories_err}" "${category_err}" >&2
  return "${probe_rc}"
}

# run_validated "label" validator cmd args...
# Captures stdout JSON to ${SMOKE_DIR}/<label>.json. Stderr to
# ${SMOKE_DIR}/<label>.err and delegates result classification to validator.
# Retries WOLT_RATE_LIMITED, so use it only for commands that do not mutate.
run_validated() {
  local label="$1" validator="$2"
  shift 2
  local slug="${label// /_}"
  local out="${SMOKE_DIR}/${slug}.json"
  local err="${SMOKE_DIR}/${slug}.err"
  local rc
  local delay="${retry_delay_initial}"
  printf "[%s] %-22s ... " "$(date -u +%H:%M:%S)" "${label}"
  while true; do
    if "$@" --format json >"${out}" 2>"${err}"; then
      rc=0
    else
      rc=$?
    fi
    if [ "${rc}" -eq 0 ] || ! is_rate_limited "${out}" || [ "${retry_budget}" -lt "${delay}" ]; then
      break
    fi
    printf "rate-limited, retry in %ss ... " "${delay}"
    sleep "${delay}"
    retry_budget=$((retry_budget - delay))
    delay=$((delay * 2))
    if [ "${delay}" -gt 60 ]; then
      delay=60
    fi
  done
  if "${validator}" "${out}" "${rc}"; then
    printf "ok (%s bytes)\n" "$(wc -c <"${out}" | tr -d ' ')"
    pass=$((pass + 1))
    return
  fi
  if [ "${rc}" -eq 0 ]; then
    printf "FAIL (invalid success envelope)\n"
  else
    printf "FAIL (exit %d)\n" "${rc}"
  fi
  {
    jq -r '
      .error // empty
      | "code:    \(.code // "-")\nmessage: \(.message // "-")"
    ' "${out}" 2>/dev/null
    head -10 "${err}" 2>/dev/null
  } | redact | sed 's/^/    | /' | head -20 || true
  fail=$((fail + 1))
  failures+=("${label}")
}

is_rate_limited() {
  jq -e '.error.code == "WOLT_RATE_LIMITED"' "$1" >/dev/null 2>&1
}

is_success_result() {
  local out="$1" rc="$2"
  [ "${rc}" -eq 0 ] && is_success_envelope "${out}"
}

is_checkout_preview_result() {
  local out="$1" rc="$2"
  if [ "${rc}" -eq 0 ]; then
    is_success_envelope "${out}"
    return
  fi
  jq -e '
    (.error.code == "WOLT_DELIVERY_MODE_UNAVAILABLE"
      or .error.code == "WOLT_CART_ITEMS_UNAVAILABLE")
    and ((.error.message // null) | type == "string")
    and (.error.message | length > 0)
  ' "${out}" >/dev/null 2>&1
}

# run "label" cmd args...
run() {
  local label="$1"
  shift
  run_validated "${label}" is_success_result "$@"
}

# ensure_wolt_mcp "<label>" "<errfile>" — build wolt-mcp on demand when the
# workflow didn't already drop it in ./bin. Returns non-zero after reporting the
# failure itself, so callers just bail out.
ensure_wolt_mcp() {
  local label="$1"
  local err="$2"
  if [ -x "${WOLT_MCP_BIN}" ]; then
    return 0
  fi
  if go build -o "${WOLT_MCP_BIN}" ./cmd/wolt-mcp >"${err}" 2>&1; then
    return 0
  fi
  printf "[%s] %-22s ... FAIL (could not build wolt-mcp)\n" "$(date -u +%H:%M:%S)" "${label}"
  redact <"${err}" | sed 's/^/    | /' | head -10 || true
  fail=$((fail + 1)); failures+=("${label}")
  return 1
}

# run_mcp_venue_smoke "<venue>" — exercise the MCP read-only venue tools
# (wolt_venue_detail and wolt_venue_hours) against the same dynamically
# discovered venue as the CLI. It is read-only and therefore belongs in the
# always-on surface rather than the opt-in cart round-trip.
run_mcp_venue_smoke() {
  local venue="$1"
  local label="mcp venue tools"
  local out="${SMOKE_DIR}/mcp_venue.txt"
  local err="${SMOKE_DIR}/mcp_venue.err"

  ensure_wolt_mcp "${label}" "${err}" || return

  printf "[%s] %-22s ... " "$(date -u +%H:%M:%S)" "${label}"
  if WOLT_SMOKE_LAT="${SMOKE_LAT}" WOLT_SMOKE_LON="${SMOKE_LON}" \
     go run ./scripts/mcp-venue-smoke "${venue}" >"${out}" 2>"${err}"; then
    printf "ok\n"
    pass=$((pass + 1))
  else
    printf "FAIL\n"
    redact <"${err}" | sed 's/^/    | /' | head -20 || true
    fail=$((fail + 1)); failures+=("${label}")
  fi
}

skip_step() {
  local label="$1" reason="$2"
  printf "[%s] %-22s ... skipped (%s)\n" "$(date -u +%H:%M:%S)" "${label}" "${reason}"
  skipped=$((skipped + 1))
}

# run_mcp_checkout_preview "<venue>" — exercise the MCP wolt_checkout_preview
# tool end to end by spawning wolt-mcp over stdio. This is the MCP counterpart
# to the CLI "checkout preview" step and guards the exact regression PR #23
# fixed (the MCP handler now builds the shared purchase_plan payload). It needs
# a basket already on the account, so it only runs inside the cart round-trip.
# Preview-only — no order is ever placed. The structured preview lands in a
# local file (byte count only in the public log); stderr is redacted on failure.
run_mcp_checkout_preview() {
  local venue="$1"
  local label="mcp checkout preview"
  local out="${SMOKE_DIR}/mcp_checkout_preview.json"
  local err="${SMOKE_DIR}/mcp_checkout_preview.err"

  ensure_wolt_mcp "${label}" "${err}" || return

  printf "[%s] %-22s ... " "$(date -u +%H:%M:%S)" "${label}"
  # WOLT_MCP_BIN is already exported above; only the per-call coords go here.
  if WOLT_SMOKE_LAT="${SMOKE_LAT}" WOLT_SMOKE_LON="${SMOKE_LON}" \
     go run ./scripts/mcp-checkout-smoke "${venue}" >"${out}" 2>"${err}"; then
    printf "ok (%s bytes)\n" "$(wc -c <"${out}" | tr -d ' ')"
    pass=$((pass + 1))
  else
    printf "FAIL\n"
    redact <"${err}" | sed 's/^/    | /' | head -20 || true
    fail=$((fail + 1)); failures+=("${label}")
  fi
}

# discover_cart_fixture prints "<venue-id><TAB><item-id>" for the first open
# discovery venue whose current menu has an orderable, priced item without
# required option groups and which is not already in that venue's basket.
# An explicit WOLT_SMOKE_CART_VENUE limits discovery to that venue. Menu/stock
# absence is a missing live prerequisite, not a product failure.
discover_cart_fixture() {
  local -a candidates=()
  local venue resolved_venue_id item candidate_item code
  local hard_fixture_failures=0
  : >"${SMOKE_DIR}/cart_fixture_failures.err"
  if [ -n "${CART_VENUE}" ]; then
    candidates+=("${CART_VENUE}")
  else
    while IFS= read -r venue; do
      if [ -n "${venue}" ]; then
        candidates+=("${venue}")
      fi
    done < <(
      jq -r '.data.items[]? | .slug // empty' "${SMOKE_DIR}/venues_open.json" 2>/dev/null \
        | head -10
    )
  fi

  for venue in "${candidates[@]}"; do
    if ! load_venue_menu "${venue}" --include-options --format json \
      >"${SMOKE_DIR}/cart_fixture_menu.json" \
      2>"${SMOKE_DIR}/cart_fixture_menu.err"; then
      code="$(
        jq -r '.error.code // empty' \
          "${SMOKE_DIR}/cart_fixture_menu.json" 2>/dev/null || true
      )"
      case "${code}" in
        WOLT_NOT_FOUND|WOLT_VENUE_UNRESOLVED)
          # Discovery and menu loading are separate live calls. A venue can
          # disappear between them without indicating a product regression.
          ;;
        *)
          hard_fixture_failures=$((hard_fixture_failures + 1))
          {
            printf 'venue %s (%s)\n' "${venue}" "${code:-no structured error code}"
            jq -r '
              .error // empty
              | "code:    \(.code // "-")\nmessage: \(.message // "-")"
            ' "${SMOKE_DIR}/cart_fixture_menu.json" 2>/dev/null
            head -10 "${SMOKE_DIR}/cart_fixture_menu.err" 2>/dev/null
          } >>"${SMOKE_DIR}/cart_fixture_failures.err"
          ;;
      esac
      continue
    fi
    if ! is_menu_envelope "${SMOKE_DIR}/cart_fixture_menu.json"; then
      hard_fixture_failures=$((hard_fixture_failures + 1))
      {
        printf 'venue %s (invalid success envelope)\n' "${venue}"
        head -10 "${SMOKE_DIR}/cart_fixture_menu.err" 2>/dev/null
      } >>"${SMOKE_DIR}/cart_fixture_failures.err"
      continue
    fi
    if ! resolved_venue_id="$(
      jq -r '.data.venue_id' "${SMOKE_DIR}/cart_fixture_menu.json" 2>/dev/null
    )" || [ -z "${resolved_venue_id}" ]; then
      hard_fixture_failures=$((hard_fixture_failures + 1))
      printf 'venue %s identity could not be extracted safely\n' "${venue}" \
        >>"${SMOKE_DIR}/cart_fixture_failures.err"
      continue
    fi

    # The cleanup trap is armed before mutation so it also covers a successful
    # POST followed by a malformed response or local write failure. Select an
    # item absent from the basket first, making that pre-armed removal harmless
    # when the add itself did not mutate anything.
    if ! "${WOLT_BIN}" cart --venue-id "${resolved_venue_id}" --format json \
      >"${SMOKE_DIR}/cart_fixture_cart.json" \
      2>"${SMOKE_DIR}/cart_fixture_cart.err"; then
      hard_fixture_failures=$((hard_fixture_failures + 1))
      {
        printf 'cart for venue %s could not be inspected safely\n' "${venue}"
        jq -r '
          .error // empty
          | "code:    \(.code // "-")\nmessage: \(.message // "-")"
        ' "${SMOKE_DIR}/cart_fixture_cart.json" 2>/dev/null
        head -10 "${SMOKE_DIR}/cart_fixture_cart.err" 2>/dev/null
      } >>"${SMOKE_DIR}/cart_fixture_failures.err"
      continue
    fi
    if ! is_cart_envelope \
      "${SMOKE_DIR}/cart_fixture_cart.json" "${resolved_venue_id}"; then
      hard_fixture_failures=$((hard_fixture_failures + 1))
      {
        printf 'cart for venue %s returned an invalid success envelope\n' "${venue}"
        head -10 "${SMOKE_DIR}/cart_fixture_cart.err" 2>/dev/null
      } >>"${SMOKE_DIR}/cart_fixture_failures.err"
      continue
    fi
    if ! jq -r '.data.lines[]?.item_id' \
      "${SMOKE_DIR}/cart_fixture_cart.json" \
      >"${SMOKE_DIR}/cart_fixture_existing_items.txt" 2>/dev/null; then
      hard_fixture_failures=$((hard_fixture_failures + 1))
      printf 'cart for venue %s could not be indexed safely\n' "${venue}" \
        >>"${SMOKE_DIR}/cart_fixture_failures.err"
      continue
    fi

    if ! jq -r '
        .data.items[]?
        | select(
            ((.item_id // .id // "") | test("^\\S+$"))
            and .is_available == true
            and ((.base_price.amount // .price.amount // 0) > 0)
            and (((.option_group_ids // []) | length) == 0)
          )
        | (.item_id // .id)
      ' "${SMOKE_DIR}/cart_fixture_menu.json" \
      >"${SMOKE_DIR}/cart_fixture_candidates.txt" 2>/dev/null; then
      hard_fixture_failures=$((hard_fixture_failures + 1))
      printf 'menu for venue %s could not be indexed safely\n' "${venue}" \
        >>"${SMOKE_DIR}/cart_fixture_failures.err"
      continue
    fi
    item=""
    while IFS= read -r candidate_item; do
      if [ -n "${candidate_item}" ] &&
         ! grep -Fxiq -- "${candidate_item}" \
           "${SMOKE_DIR}/cart_fixture_existing_items.txt"; then
        item="${candidate_item}"
        break
      fi
    done <"${SMOKE_DIR}/cart_fixture_candidates.txt"
    if [ -n "${item}" ]; then
      if [ "${hard_fixture_failures}" -gt 0 ]; then
        return 2
      fi
      printf '%s\t%s\n' "${resolved_venue_id}" "${item}"
      return 0
    fi
  done
  if [ "${hard_fixture_failures}" -gt 0 ]; then
    return 2
  fi
  return 1
}

# cart_add_discovered "<venue-id>" "<item-id>" [count] [label] [cart add flags...]
# adds a preflighted live item using the canonical identities verified above. If the item disappears
# between preflight and mutation, classify that race as a skipped prerequisite.
cart_add_discovered() {
  local venue_id="$1" item_id="$2" count="${3:-1}" label="${4:-cart add}"
  local -a extra_args=("${@:5}")
  local slug="${label// /_}"
  local out="${SMOKE_DIR}/${slug}.json"
  local err="${SMOKE_DIR}/${slug}.err"
  printf "[%s] %-22s ... " "$(date -u +%H:%M:%S)" "${label}"
  if "${WOLT_BIN}" cart add "${venue_id}" "${item_id}" --count "${count}" \
    ${extra_args[@]+"${extra_args[@]}"} --format json \
    >"${out}" 2>"${err}"; then
    if ! is_cart_add_envelope "${out}" "${item_id}" "${venue_id}"; then
      printf "FAIL (invalid cart-add envelope)\n"
      redact <"${err}" | sed 's/^/    | /' | head -10 || true
      fail=$((fail + 1))
      failures+=("${label}")
      return 1
    fi
    local name price
    name="$(jq -r '.data.item_name // "item"' "${out}" 2>/dev/null || echo item)"
    price="$(jq -r '.data.item_price // 0' "${out}" 2>/dev/null || echo 0)"
    printf "ok (%s, %s c)\n" "${name}" "${price}"
    pass=$((pass + 1))
    return 0
  fi
  local code
  code="$(jq -r '.error.code // ""' "${out}" 2>/dev/null || true)"
  case "${code}" in
    WOLT_ITEM_UNAVAILABLE|WOLT_ITEM_NOT_FOUND|WOLT_NOT_FOUND)
      printf "skipped (item changed after preflight)\n"
      skipped=$((skipped + 1))
      return 2
      ;;
  esac
  printf "FAIL\n"
  {
    jq -r '.error // empty | "code:    \(.code // "-")\nmessage: \(.message // "-")"' "${out}" 2>/dev/null
    head -10 "${err}" 2>/dev/null
  } | redact | sed 's/^/    | /' | head -20 || true
  fail=$((fail + 1))
  failures+=("${label}")
  return 1
}

cart_remove_added() {
  local venue_id="$1" item_id="$2"
  local label="cart remove"
  local out="${SMOKE_DIR}/cart_remove.json"
  local err="${SMOKE_DIR}/cart_remove.err"
  printf "[%s] %-22s ... " "$(date -u +%H:%M:%S)" "${label}"
  if "${WOLT_BIN}" cart remove "${item_id}" \
    --count 1 \
    --venue-id "${venue_id}" \
    --format json >"${out}" 2>"${err}"; then
    if is_cart_remove_envelope "${out}" "${item_id}" "${venue_id}"; then
      printf "ok (removed 1)\n"
      pass=$((pass + 1))
      return 0
    fi
    printf "FAIL (invalid cart-remove envelope)\n"
  else
    local rc=$?
    printf "FAIL (exit %d)\n" "${rc}"
  fi
  {
    jq -r '.error // empty | "code:    \(.code // "-")\nmessage: \(.message // "-")"' "${out}" 2>/dev/null
    head -10 "${err}" 2>/dev/null
  } | redact | sed 's/^/    | /' | head -20 || true
  fail=$((fail + 1))
  failures+=("${label}")
  return 1
}

# discover_weighted_fixture prints "<venue-id><TAB><item-id><TAB><expected-price>"
# for the first orderable sell-by-weight item found in the candidate venues.
# Only grocery venues carry these, so an empty result is a missing live
# prerequisite rather than a product failure. The expected price is what Wolt
# itself charges for the selected weight of WEIGHTED_STEPS steps:
# price_per_kg * grams_per_step * steps / 1000, rounded half up.
discover_weighted_fixture() {
  local -a candidates=()
  local venue resolved_venue_id fixture
  if [ -n "${WEIGHTED_VENUE}" ]; then
    candidates+=("${WEIGHTED_VENUE}")
  elif [ -n "${CART_VENUE}" ]; then
    candidates+=("${CART_VENUE}")
  else
    while IFS= read -r venue; do
      if [ -n "${venue}" ]; then
        candidates+=("${venue}")
      fi
    done < <(
      jq -r '.data.items[]? | .slug // empty' "${SMOKE_DIR}/venues_open.json" 2>/dev/null \
        | head -10
    )
  fi

  local -a category_slugs=()
  local category
  for venue in "${candidates[@]}"; do
    # Grocery assortments are partial, so the menu must be read per category.
    # Scan several rather than stopping at the first non-empty one: weighted
    # items live in produce, which is rarely the first category.
    category_slugs=("")
    if "${WOLT_BIN}" venue categories "${venue}" --format json \
      >"${SMOKE_DIR}/weighted_categories.json" 2>/dev/null; then
      while IFS= read -r category; do
        category="${category%$'\r'}"
        if [ -n "${category}" ]; then
          category_slugs+=("${category}")
        fi
      done < <(
        jq -r '
          [ .data.categories[]?
            | select(((.slug // "") | type) == "string")
            | select(.slug | length > 0)
          ]
          | sort_by([(-1 * (.item_refs_count // 0)), .slug])
          | .[:12][]
          | .slug
        ' "${SMOKE_DIR}/weighted_categories.json" 2>/dev/null
      )
    fi

    resolved_venue_id=""
    for category in "${category_slugs[@]}"; do
      if [ -z "${category}" ]; then
        "${WOLT_BIN}" venue menu "${venue}" --format json \
          >"${SMOKE_DIR}/weighted_menu.json" 2>/dev/null || continue
      else
        "${WOLT_BIN}" venue menu "${venue}" --category "${category}" --format json \
          >"${SMOKE_DIR}/weighted_menu.json" 2>/dev/null || continue
      fi
      if ! is_menu_envelope "${SMOKE_DIR}/weighted_menu.json"; then
        continue
      fi
      if [ -z "${resolved_venue_id}" ]; then
        resolved_venue_id="$(
          jq -r '.data.venue_id // empty' "${SMOKE_DIR}/weighted_menu.json" 2>/dev/null || true
        )"
        if [ -z "${resolved_venue_id}" ]; then
          break
        fi
        # Skip anything already in this venue's basket so cleanup never touches
        # a line the user put there.
        if ! "${WOLT_BIN}" cart --venue-id "${resolved_venue_id}" --format json \
          >"${SMOKE_DIR}/weighted_basket.json" 2>/dev/null; then
          : >"${SMOKE_DIR}/weighted_basket.json"
        fi
      fi
      fixture="$(
        jq -r --slurpfile basket "${SMOKE_DIR}/weighted_basket.json" \
          --argjson steps "${WEIGHTED_STEPS}" '
          ($basket[0].data.lines // [] | map(.item_id)) as $present
          | [ .data.items[]?
              | select(.sell_by_weight_config != null)
              | select(.is_available == true and (.is_sold_out // false) == false)
              | select((.purchasable_balance // 0) > $steps)
              | select(.item_id as $candidate | ($present | index($candidate)) == null)
              | {
                  id: .item_id,
                  kg: (.sell_by_weight_config.price_per_kg // 0),
                  g:  (.sell_by_weight_config.grams_per_step // 0)
                }
              | select(.kg > 0 and .g > 0)
            ][0]
          | select(. != null)
          | "\(.id)\t\((.kg * .g * $steps + 500) / 1000 | floor)"
        ' "${SMOKE_DIR}/weighted_menu.json" 2>/dev/null || true
      )"
      if [ -n "${fixture}" ]; then
        printf '%s\t%s\n' "${resolved_venue_id}" "${fixture}"
        return 0
      fi
    done
  done
  return 1
}

# assert_weighted_line "<venue-id>" "<item-id>" "<expected-price>" — the basket
# line for a sell-by-weight item must carry the selected-weight price, not the
# price per kilogram.
assert_weighted_line() {
  local venue_id="$1" item_id="$2" expected="$3"
  local label="weighted cart price"
  local out="${SMOKE_DIR}/weighted_cart.json"
  local actual
  printf "[%s] %-22s ... " "$(date -u +%H:%M:%S)" "${label}"
  if ! "${WOLT_BIN}" cart --venue-id "${venue_id}" --format json \
    >"${out}" 2>"${SMOKE_DIR}/weighted_cart.err"; then
    printf "FAIL (cart read failed)\n"
    fail=$((fail + 1))
    failures+=("${label}")
    return 1
  fi
  actual="$(
    jq -r --arg id "${item_id}" '
      [.data.lines[]? | select(.item_id == $id) | .price.amount][0] // "missing"
    ' "${out}" 2>/dev/null || echo missing
  )"
  if [ "${actual}" = "${expected}" ]; then
    printf "ok (%s c for the selected weight)\n" "${actual}"
    pass=$((pass + 1))
    return 0
  fi
  printf "FAIL (line price %s, want %s)\n" "${actual}" "${expected}"
  fail=$((fail + 1))
  failures+=("${label}")
  return 1
}

# assert_weighted_partial_removal_refused "<venue-id>" "<item-id>" — a weighted
# line cannot be partially removed: decrementing the count would leave the
# whole-line price on the remainder and overcharge. The CLI must refuse.
assert_weighted_partial_removal_refused() {
  local venue_id="$1" item_id="$2"
  local label="weighted partial rm"
  local out="${SMOKE_DIR}/weighted_partial_remove.json"
  printf "[%s] %-22s ... " "$(date -u +%H:%M:%S)" "${label}"
  if "${WOLT_BIN}" cart remove "${item_id}" --count 1 --venue-id "${venue_id}" \
    --format json >"${out}" 2>"${SMOKE_DIR}/weighted_partial_remove.err"; then
    printf "FAIL (partial removal of a weighted line succeeded)\n"
    fail=$((fail + 1))
    failures+=("${label}")
    return 1
  fi
  if jq -e '.error.code == "WOLT_INVALID_BASKET"' "${out}" >/dev/null 2>&1; then
    printf "ok (refused)\n"
    pass=$((pass + 1))
    return 0
  fi
  printf "FAIL (unexpected error shape)\n"
  jq -r '.error // empty | "code:    \(.code // "-")\nmessage: \(.message // "-")"' \
    "${out}" 2>/dev/null | redact | sed 's/^/    | /' | head -10 || true
  fail=$((fail + 1))
  failures+=("${label}")
  return 1
}

# discover_options_fixture prints
# "<venue-id><TAB><item-id><TAB><library-group-id><TAB><value-id><TAB><value-price>"
# for the first orderable dish whose menu entry lists exactly one option group,
# with no required selection and a paid value. The menu lists that group by its
# shared library id, the id a user copies from `venue menu --include-options`;
# the dish itself names the group by a separate item-level id, which is the
# only one the Wolt app recognises in a basket. An empty result is a missing
# live prerequisite rather than a product failure.
discover_options_fixture() {
  local -a candidates=()
  local venue resolved_venue_id item library_group fixture
  local probes=0
  if [ -n "${CART_VENUE}" ]; then
    candidates+=("${CART_VENUE}")
  else
    while IFS= read -r venue; do
      if [ -n "${venue}" ]; then
        candidates+=("${venue}")
      fi
    done < <(
      jq -r '.data.items[]? | .slug // empty' "${SMOKE_DIR}/venues_open.json" 2>/dev/null \
        | head -10
    )
  fi

  for venue in "${candidates[@]}"; do
    load_venue_menu "${venue}" --include-options --format json \
      >"${SMOKE_DIR}/options_menu.json" 2>/dev/null || continue
    if ! is_menu_envelope "${SMOKE_DIR}/options_menu.json"; then
      continue
    fi
    resolved_venue_id="$(
      jq -r '.data.venue_id // empty' "${SMOKE_DIR}/options_menu.json" 2>/dev/null || true
    )"
    if [ -z "${resolved_venue_id}" ]; then
      continue
    fi
    # Skip anything already in this venue's basket so cleanup never touches a
    # line the user put there.
    if ! "${WOLT_BIN}" cart --venue-id "${resolved_venue_id}" --format json \
      >"${SMOKE_DIR}/options_basket.json" 2>/dev/null; then
      continue
    fi
    while IFS=$'\t' read -r item library_group; do
      library_group="${library_group%$'\r'}"
      if [ -z "${item}" ] || [ -z "${library_group}" ]; then
        continue
      fi
      if [ "${probes}" -ge "${OPTIONS_MAX_PROBES}" ]; then
        return 1
      fi
      probes=$((probes + 1))
      "${WOLT_BIN}" venue item "${venue}" "${item}" --format json \
        >"${SMOKE_DIR}/options_item.json" 2>/dev/null || continue
      fixture="$(
        jq -r '
          (.data.option_groups // [])
          | select(length > 0)
          | select(all(.[]; (.required // false) == false and (.min // 0) == 0))
          | [ .[].values[]?
              | select(((.value_id // "") | test("^[0-9A-Fa-f]{24}$")))
              | select(((.price // 0) | type) == "number" and .price > 0)
            ][0]
          | select(. != null)
          | "\(.value_id)\t\(.price)"
        ' "${SMOKE_DIR}/options_item.json" 2>/dev/null || true
      )"
      if [ -n "${fixture}" ]; then
        printf '%s\t%s\t%s\t%s\n' "${resolved_venue_id}" "${item}" "${library_group}" "${fixture}"
        return 0
      fi
    done < <(
      jq -r --slurpfile basket "${SMOKE_DIR}/options_basket.json" '
        ($basket[0].data.lines // [] | map(.item_id | ascii_downcase)) as $present
        | .data.items[]?
        | select(.is_available == true and (.is_sold_out // false) == false)
        | select(((.base_price.amount // .price.amount // 0) > 0))
        | select(((.option_group_ids // []) | length) == 1)
        | select(((.item_id // "") | test("^[0-9A-Fa-f]{24}$")))
        | select(((.option_group_ids[0] // "") | test("^[0-9A-Fa-f]{24}$")))
        | select((.item_id | ascii_downcase) as $candidate | ($present | index($candidate)) == null)
        | "\(.item_id)\t\(.option_group_ids[0])"
      ' "${SMOKE_DIR}/options_menu.json" 2>/dev/null
    )
  done
  return 1
}

# assert_options_line "<venue-id>" "<item-id>" "<library-group-id>"
#   "<value-id>" "<expected-price>" "<expected-count>" "<label>" — the basket
# line keeps the selected value under the dish's item-level group id (any
# 24-hex id other than the library id the CLI was given) and is priced as the
# base price plus the paid value.
assert_options_line() {
  local venue_id="$1" item_id="$2" library_group="$3" value_id="$4"
  local expected_price="$5" expected_count="$6" label="$7"
  local out="${SMOKE_DIR}/${label// /_}.json"
  local verdict
  printf "[%s] %-22s ... " "$(date -u +%H:%M:%S)" "${label}"
  if ! "${WOLT_BIN}" cart --venue-id "${venue_id}" --format json \
    >"${out}" 2>"${SMOKE_DIR}/${label// /_}.err"; then
    printf "FAIL (cart read failed)\n"
    fail=$((fail + 1))
    failures+=("${label}")
    return 1
  fi
  verdict="$(
    jq -r \
      --arg id "${item_id}" \
      --arg library "${library_group}" \
      --arg value "${value_id}" \
      --argjson price "${expected_price}" \
      --argjson count "${expected_count}" '
      [ .data.lines[]? | select((.item_id | ascii_downcase) == ($id | ascii_downcase)) ][0]
      | if . == null then "line missing"
        elif .count != $count then "count \(.count), want \($count)"
        elif .price.amount != $price then "line price \(.price.amount), want \($price)"
        elif ((.options // []) | length) != 1 then "\((.options // []) | length) option groups, want 1"
        elif (.options[0].id | ascii_downcase) == ($library | ascii_downcase) then "group stored under the library id, want the item-level id"
        elif ((.options[0].id // "") | test("^[0-9A-Fa-f]{24}$") | not) then "group id is not an object id"
        elif ([.options[0].values[]? | .id | ascii_downcase] != [$value | ascii_downcase]) then "selected value changed"
        else "ok"
        end
    ' "${out}" 2>/dev/null || echo "cart could not be parsed"
  )"
  if [ "${verdict}" = "ok" ]; then
    printf "ok (%s x %s c, item-level group)\n" "${expected_count}" "${expected_price}"
    pass=$((pass + 1))
    return 0
  fi
  printf "FAIL (%s)\n" "$(printf '%s' "${verdict}" | redact)"
  fail=$((fail + 1))
  failures+=("${label}")
  return 1
}

# assert_line_pricing "<venue-id>" "<item-id>" "<expected-count>" "<label>" —
# a basket line's price is its whole-line total, as the Wolt app stores it
# (issue #59). The line total must be count x the unit price, and the basket
# total Wolt itself reports must equal the CLI subtotal. The cart output is
# kept at ${SMOKE_DIR}/<label>.json for assert_checkout_item_subtotal.
assert_line_pricing() {
  local venue_id="$1" item_id="$2" expected_count="$3" label="$4"
  local out="${SMOKE_DIR}/${label// /_}.json"
  local verdict
  printf "[%s] %-22s ... " "$(date -u +%H:%M:%S)" "${label}"
  if ! "${WOLT_BIN}" cart --venue-id "${venue_id}" --format json \
    >"${out}" 2>"${SMOKE_DIR}/${label// /_}.err"; then
    printf "FAIL (cart read failed)\n"
    fail=$((fail + 1))
    failures+=("${label}")
    return 1
  fi
  verdict="$(
    jq -r --arg id "${item_id}" --argjson count "${expected_count}" '
      . as $root
      | [ .data.lines[]? | select((.item_id | ascii_downcase) == ($id | ascii_downcase)) ][0]
      | if . == null then "line missing"
        elif .count != $count then "count \(.count), want \($count)"
        elif .line_total.amount != (.price.amount * $count) then
          "line total \(.line_total.amount), want \($count) x \(.price.amount)"
        elif $root.data.total.amount != $root.data.subtotal.amount then
          "Wolt basket total \($root.data.total.amount) != CLI subtotal \($root.data.subtotal.amount)"
        else "ok"
        end
    ' "${out}" 2>/dev/null || echo "cart could not be parsed"
  )"
  if [ "${verdict}" = "ok" ]; then
    printf "ok (%s units, Wolt total matches)\n" "${expected_count}"
    pass=$((pass + 1))
    return 0
  fi
  printf "FAIL (%s)\n" "$(printf '%s' "${verdict}" | redact)"
  fail=$((fail + 1))
  failures+=("${label}")
  return 1
}

# assert_checkout_item_subtotal "<checkout-json>" "<cart-json>" "<label>" —
# the "Item subtotal" Wolt computes from the purchase plan must equal the
# basket subtotal. A count-based line counted twice (issue #59) breaks it.
# Skipped when the preview itself returned an accepted typed error.
assert_checkout_item_subtotal() {
  local checkout="$1" cart="$2" label="$3"
  local subtotal expected
  if ! jq -e '(.error // null) == null' "${checkout}" >/dev/null 2>&1; then
    skip_step "${label}" "checkout preview returned no rows"
    return 0
  fi
  printf "[%s] %-22s ... " "$(date -u +%H:%M:%S)" "${label}"
  subtotal="$(jq -r '
    [ .data.checkout_rows[]? | select(.label == "Item subtotal")
      | (.original_amount.amount // .amount.amount) ][0] // empty
  ' "${checkout}" 2>/dev/null || true)"
  expected="$(jq -r '.data.subtotal.amount // empty' "${cart}" 2>/dev/null || true)"
  if [ -n "${subtotal}" ] && [ "${subtotal}" = "${expected}" ]; then
    printf "ok (%s c)\n" "${subtotal}"
    pass=$((pass + 1))
    return 0
  fi
  printf "FAIL (item subtotal %s, want basket subtotal %s)\n" "${subtotal:-missing}" "${expected:-missing}"
  fail=$((fail + 1))
  failures+=("${label}")
  return 1
}

# seed_config_from_env — when CI hands us the full config blob, write
# it to ~/.wolt/.wolt-config.json with owner-only perms. Roundtrip
# through jq so we (a) validate it's well-formed JSON before disk
# touch, (b) overwrite the local location with the configured smoke
# coordinates for stable results.
seed_config_from_env() {
  if [ -z "${WOLT_SMOKE_CONFIG_JSON:-}" ]; then
    return 0
  fi
  mkdir -p "${HOME}/.wolt"
  umask 077
  printf '%s' "${WOLT_SMOKE_CONFIG_JSON}" \
    | jq --argjson lat "${SMOKE_LAT}" --argjson lon "${SMOKE_LON}" \
        '.account.location = {lat: $lat, lon: $lon}' \
    >"${HOME}/.wolt/.wolt-config.json"
  chmod 600 "${HOME}/.wolt/.wolt-config.json"
}

seed_config_from_env
unset WOLT_SMOKE_CONFIG_JSON

# Pre-flight: print a redacted HTTP trace of the first authenticated
# call so the public log shows the actual status code Wolt returned
# (instead of the smoke just printing "FAIL"). Verbose lines look like
# "[http] -> GET <url>" / "[http] <- GET <url> status=N duration=Yms" —
# the redactor scrubs any token/ID/email that sneaks in.
echo "-- pre-flight diagnostic --"
"${WOLT_BIN}" status --format json --verbose >/dev/null 2>"${SMOKE_DIR}/preflight.stderr" || true
grep -E '^\[(http|verbose)\]' "${SMOKE_DIR}/preflight.stderr" 2>/dev/null \
  | redact \
  | sed 's/^/    /' \
  | head -10 || true
echo "-- end pre-flight --"

# ---- read-only smoke surface --------------------------------------

# status doubles as the auth-refresh exerciser — if Wolt's refresh
# contract drifted, this is where it shows up first.
run "status"            "${WOLT_BIN}" status
run "account"           "${WOLT_BIN}" account
run "account orders"    "${WOLT_BIN}" account orders --limit 3
run "account payments"  "${WOLT_BIN}" account payments
run "account addresses" "${WOLT_BIN}" account addresses
run "account favorites" "${WOLT_BIN}" account favorites --limit 5

# Chase one order detail — this is the endpoint whose 429 behavior we
# rely on in stats. Skipped when the account has no orders.
if order_id="$(jq -r '.data.orders[0].purchase_id // .data.orders[0]._id // ""' "${SMOKE_DIR}/account_orders.json" 2>/dev/null)" && [ -n "${order_id}" ]; then
  run "account order"   "${WOLT_BIN}" account order "${order_id}"
else
  skip_step "account order" "no orders to drill into"
fi

run "feed summary"  "${WOLT_BIN}" feed --summary
run "top 5"         "${WOLT_BIN}" top 5
run "venues list"   "${WOLT_BIN}" venues --limit 10
run "venues open"   "${WOLT_BIN}" venues --open-now --limit 10

resolved_smoke_venue="${SMOKE_VENUE}"
if [ -z "${resolved_smoke_venue}" ]; then
  resolved_smoke_venue="$(
    jq -r 'first(.data.items[]? | (.slug // .venue_id // empty)) // empty' \
      "${SMOKE_DIR}/venues_list.json" 2>/dev/null
  )"
fi
if [ -n "${resolved_smoke_venue}" ]; then
  run "venue static" "${WOLT_BIN}" venue "${resolved_smoke_venue}"
  run "venue hours"  "${WOLT_BIN}" venue hours "${resolved_smoke_venue}"
  run "venue menu" load_venue_menu "${resolved_smoke_venue}"
  run_mcp_venue_smoke "${resolved_smoke_venue}"
else
  skip_step "venue static" "no venue was returned for the configured location"
  skip_step "venue hours" "no venue was returned for the configured location"
  skip_step "venue menu" "no venue was returned for the configured location"
  skip_step "mcp venue tools" "no venue was returned for the configured location"
fi
run "cart"          "${WOLT_BIN}" cart
run "cart count"    "${WOLT_BIN}" cart count

# ---- cart round-trip (opt-in; mutating) ---------------------------
# Add two units of one currently orderable item, check the whole-line price
# against Wolt's own basket total and the checkout preview, then remove one
# unit and finally the rest. The fixture item was absent before the add, so
# the cleanup removes every unit of it and never touches other lines.
# Checkout is preview-only; no order is ever placed.
if [ "${RUN_CART_SMOKE}" = "1" ]; then
  echo ""
  echo "-- cart round-trip (mutating) --"

  added_item_id=""
  added_venue_id=""
  cleanup_added_item() {
    if [ -n "${added_item_id}" ] && [ -n "${added_venue_id}" ]; then
      "${WOLT_BIN}" cart remove "${added_item_id}" \
        --all \
        --venue-id "${added_venue_id}" \
        --format json >/dev/null 2>&1 || true
    fi
  }
  trap cleanup_added_item EXIT

  fixture=""
  if fixture="$(discover_cart_fixture)"; then
    IFS=$'\t' read -r fixture_venue_id fixture_item_id <<<"${fixture}"
    # The fixture item was verified absent, so pre-arming exact cleanup is safe
    # even when the add mutates upstream and then exits or renders incorrectly.
    added_item_id="${fixture_item_id}"
    added_venue_id="${fixture_venue_id}"
    if cart_add_discovered "${fixture_venue_id}" "${fixture_item_id}" 2 "cart add x2"; then
      assert_line_pricing "${added_venue_id}" "${added_item_id}" 2 "cart line x2" || true
      run_validated \
        "checkout preview" \
        is_checkout_preview_result \
        "${WOLT_BIN}" checkout --venue-id "${added_venue_id}"
      assert_checkout_item_subtotal \
        "${SMOKE_DIR}/checkout_preview.json" \
        "${SMOKE_DIR}/cart_line_x2.json" \
        "checkout subtotal x2" || true
      # Same basket, via the MCP tool — covers the handler the CLI path doesn't.
      run_mcp_checkout_preview "${added_venue_id}"
      if cart_remove_added "${added_venue_id}" "${added_item_id}"; then
        assert_line_pricing "${added_venue_id}" "${added_item_id}" 1 "cart line x1" || true
      fi
      cleanup_added_item
      added_item_id=""
      added_venue_id=""
    fi
    # ---- sell-by-weight leg ----------------------------------------
    # Weighted items are priced by the selected weight, not per unit. This
    # guards the whole chain: the basket line price, the checkout preview
    # (which needs a catalog weight lookup to avoid multiplying the whole-line
    # price by the unit count), and the refusal to partially remove the line.
    weighted_item_id=""
    weighted_venue_id=""
    cleanup_weighted_item() {
      if [ -n "${weighted_item_id}" ] && [ -n "${weighted_venue_id}" ]; then
        # --all, never --count: a weighted line refuses partial removal.
        "${WOLT_BIN}" cart remove "${weighted_item_id}" \
          --all \
          --venue-id "${weighted_venue_id}" \
          --format json >/dev/null 2>&1 || true
      fi
      cleanup_added_item
    }
    trap cleanup_weighted_item EXIT

    weighted_fixture=""
    if weighted_fixture="$(discover_weighted_fixture)"; then
      IFS=$'\t' read -r weighted_fixture_venue_id weighted_fixture_item_id weighted_expected_price \
        <<<"${weighted_fixture}"
      weighted_item_id="${weighted_fixture_item_id}"
      weighted_venue_id="${weighted_fixture_venue_id}"
      if cart_add_discovered \
        "${weighted_fixture_venue_id}" \
        "${weighted_fixture_item_id}" \
        "${WEIGHTED_STEPS}" \
        "weighted cart add"; then
        assert_weighted_line \
          "${weighted_fixture_venue_id}" \
          "${weighted_fixture_item_id}" \
          "${weighted_expected_price}"
        run_validated \
          "weighted checkout" \
          is_checkout_preview_result \
          "${WOLT_BIN}" checkout --venue-id "${weighted_fixture_venue_id}"
        assert_weighted_partial_removal_refused \
          "${weighted_fixture_venue_id}" \
          "${weighted_fixture_item_id}"
      fi
      if "${WOLT_BIN}" cart remove "${weighted_fixture_item_id}" --all \
        --venue-id "${weighted_fixture_venue_id}" --format json >/dev/null 2>&1; then
        weighted_item_id=""
        weighted_venue_id=""
      fi
    else
      skip_step "weighted cart price" "no orderable sell-by-weight item was available"
      skip_step "weighted checkout" "no orderable sell-by-weight item was available"
      skip_step "weighted partial rm" "no orderable sell-by-weight item was available"
    fi

    # ---- option-groups leg -----------------------------------------
    # Restaurant dishes name their option groups by an item-level id and share
    # the values through a library group. Basket responses list the selected
    # values without prices. This guards the whole chain: the line keeps the
    # item-level group id (the only id the Wolt app shows as selected), its
    # price includes the paid value, checkout preview prices the value from the
    # catalog, and a partial removal can rebuild the remaining line.
    options_item_id=""
    options_venue_id=""
    cleanup_options_item() {
      if [ -n "${options_item_id}" ] && [ -n "${options_venue_id}" ]; then
        "${WOLT_BIN}" cart remove "${options_item_id}" \
          --all \
          --venue-id "${options_venue_id}" \
          --format json >/dev/null 2>&1 || true
      fi
      cleanup_weighted_item
    }
    trap cleanup_options_item EXIT

    options_fixture=""
    if options_fixture="$(discover_options_fixture)"; then
      IFS=$'\t' read -r options_fixture_venue_id options_fixture_item_id \
        options_library_group options_value_id options_value_price <<<"${options_fixture}"
      options_item_id="${options_fixture_item_id}"
      options_venue_id="${options_fixture_venue_id}"
      if cart_add_discovered \
        "${options_fixture_venue_id}" \
        "${options_fixture_item_id}" \
        "${OPTIONS_COUNT}" \
        "options cart add" \
        --option "${options_library_group}=${options_value_id}"; then
        options_base_price="$(
          jq -r '.data.item_price // 0' "${SMOKE_DIR}/options_cart_add.json" 2>/dev/null || echo 0
        )"
        options_line_price=$((options_base_price + options_value_price))
        assert_options_line \
          "${options_fixture_venue_id}" "${options_fixture_item_id}" \
          "${options_library_group}" "${options_value_id}" \
          "${options_line_price}" "${OPTIONS_COUNT}" "options cart line" || true
        run_validated \
          "options checkout" \
          is_checkout_preview_result \
          "${WOLT_BIN}" checkout --venue-id "${options_fixture_venue_id}"
        printf "[%s] %-22s ... " "$(date -u +%H:%M:%S)" "options partial rm"
        if "${WOLT_BIN}" cart remove "${options_fixture_item_id}" --count 1 \
          --venue-id "${options_fixture_venue_id}" --format json \
          >"${SMOKE_DIR}/options_partial_remove.json" \
          2>"${SMOKE_DIR}/options_partial_remove.err"; then
          printf "ok (removed 1)\n"
          pass=$((pass + 1))
          assert_options_line \
            "${options_fixture_venue_id}" "${options_fixture_item_id}" \
            "${options_library_group}" "${options_value_id}" \
            "${options_line_price}" "$((OPTIONS_COUNT - 1))" "options line after rm" || true
        else
          printf "FAIL\n"
          jq -r '.error // empty | "code:    \(.code // "-")\nmessage: \(.message // "-")"' \
            "${SMOKE_DIR}/options_partial_remove.json" 2>/dev/null | redact | sed 's/^/    | /' | head -10 || true
          fail=$((fail + 1))
          failures+=("options partial rm")
        fi
      fi
      if "${WOLT_BIN}" cart remove "${options_fixture_item_id}" --all \
        --venue-id "${options_fixture_venue_id}" --format json >/dev/null 2>&1; then
        options_item_id=""
        options_venue_id=""
      fi
    else
      skip_step "options cart line" "no orderable dish with one optional option group and a paid value was available"
      skip_step "options checkout" "no orderable dish with one optional option group and a paid value was available"
      skip_step "options partial rm" "no orderable dish with one optional option group and a paid value was available"
    fi
  else
    fixture_status=$?
    if [ "${fixture_status}" -eq 1 ]; then
      skip_step "cart round-trip" "no currently orderable option-free item was available"
    else
      printf "[%s] %-22s ... FAIL (one or more fixture checks failed unexpectedly)\n" \
        "$(date -u +%H:%M:%S)" "cart fixture"
      redact <"${SMOKE_DIR}/cart_fixture_failures.err" | sed 's/^/    | /' | head -20 || true
      fail=$((fail + 1))
      failures+=("cart fixture")
    fi
  fi
fi

# ---- summary -------------------------------------------------------

echo ""
echo "== summary =="
echo "passed: ${pass}"
echo "failed: ${fail}"
echo "skipped: ${skipped}"
if [ "${fail}" -gt 0 ]; then
  printf "failed steps: %s\n" "$(IFS=', '; echo "${failures[*]}")"
  exit 1
fi
