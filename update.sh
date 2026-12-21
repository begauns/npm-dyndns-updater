#!/usr/bin/env bash
set -u -o pipefail

# NPM API updater: keeps the allow-list of an Nginx Proxy Manager access list
# in sync with the current IPv4 address of a DynDNS host.

missing=0
for var in DDNS_HOST ACCESS_LIST_NAME NPM_API_URL NPM_IDENTITY NPM_SECRET; do
  if [[ -z "${!var:-}" ]]; then
    printf 'Fehler: Pflichtvariable %s ist nicht gesetzt\n' "$var" >&2
    missing=1
  fi
done
if (( missing != 0 )); then
  exit 1
fi

INTERVAL="${CHECK_INTERVAL_SECONDS:-300}"
if [[ ! "$INTERVAL" =~ ^[1-9][0-9]*$ ]]; then
  printf 'Fehler: CHECK_INTERVAL_SECONDS muss eine positive Ganzzahl sein\n' >&2
  exit 1
fi

RECONCILE_INTERVAL="${RECONCILE_INTERVAL_SECONDS:-3600}"
if [[ ! "$RECONCILE_INTERVAL" =~ ^[0-9]+$ ]]; then
  printf 'Fehler: RECONCILE_INTERVAL_SECONDS muss eine nicht-negative Ganzzahl sein\n' >&2
  exit 1
fi

FORCE_SYNC_ONCE="${FORCE_SYNC_ONCE:-1}"
if [[ "$FORCE_SYNC_ONCE" != "0" && "$FORCE_SYNC_ONCE" != "1" ]]; then
  printf 'Fehler: FORCE_SYNC_ONCE muss 0 oder 1 sein\n' >&2
  exit 1
fi

for cmd in curl jq getent; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    printf 'Fehler: benötigtes Kommando nicht gefunden: %s\n' "$cmd" >&2
    exit 1
  fi
done

API_BASE="${NPM_API_URL%/}"
CACHED_IP=""
LAST_SYNC_AT=0
FORCE_SYNC_PENDING="$FORCE_SYNC_ONCE"
STOP=0
SLEEP_PID=""
ACTIVE_CURL_PID=""
HTTP_STATUS=""
AUTH_TOKEN=""
ACL_ID=""

umask 077
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/npm-dyndns-updater.XXXXXX")" || {
  printf 'Fehler: temporäres Verzeichnis konnte nicht erstellt werden\n' >&2
  exit 1
}
API_BODY="$TMP_DIR/api-response.json"
API_STATUS_FILE="$TMP_DIR/api-status"

log() {
  printf '[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&2
}

kill_pid() {
  local pid="$1"
  if [[ -n "$pid" ]]; then
    kill "$pid" 2>/dev/null || true
  fi
}

cleanup() {
  kill_pid "$SLEEP_PID"
  kill_pid "$ACTIVE_CURL_PID"
  rm -rf -- "$TMP_DIR"
}

on_signal() {
  STOP=1
  kill_pid "$SLEEP_PID"
  kill_pid "$ACTIVE_CURL_PID"
}

trap cleanup EXIT
trap on_signal TERM INT

stop_check() {
  if (( STOP != 0 )); then
    log "Abbruch durch Signal/STOP"
    return 1
  fi
  return 0
}

# Perform one HTTP request. Response body is stored in $API_BODY, status in
# $HTTP_STATUS. Only method, endpoint label and status are logged; never tokens,
# credentials or response bodies. The request runs in the background while
# waiting so SIGTERM/INT can cancel an active curl promptly.
http_request() {
  local method="$1"
  local url="$2"
  local label="$3"
  local body_file="${4:-}"
  local token="${5:-}"

  stop_check || return 1

  local -a curl_args=(
    -sS
    --connect-timeout 5
    --max-time 10
    -X "$method"
    -H "Accept: application/json"
    -o "$API_BODY"
    -w '%{http_code}'
  )

  local header_file=""
  if [[ -n "$token" ]]; then
    if [[ ! "$token" =~ ^[A-Za-z0-9._~+/=-]+$ ]]; then
      log "API-Fehler ($label): ungültiges Tokenformat"
      return 1
    fi
    header_file="$TMP_DIR/curl-auth.conf"
    printf 'header = "Authorization: Bearer %s"\n' "$token" > "$header_file"
    chmod 600 -- "$header_file"
    curl_args+=(-K "$header_file")
  fi
  if [[ -n "$body_file" ]]; then
    curl_args+=(-H "Content-Type: application/json" --data-binary "@$body_file")
  fi

  : > "$API_STATUS_FILE"
  curl "${curl_args[@]}" "$url" > "$API_STATUS_FILE" &
  ACTIVE_CURL_PID=$!
  if (( STOP != 0 )); then
    kill_pid "$ACTIVE_CURL_PID"
  fi

  local rc=0
  wait "$ACTIVE_CURL_PID"
  rc=$?

  if (( STOP != 0 )); then
    wait "$ACTIVE_CURL_PID" 2>/dev/null || true
    ACTIVE_CURL_PID=""
    if [[ -n "$header_file" ]]; then
      rm -f -- "$header_file"
    fi
    log "Abbruch ($label): Signal empfangen"
    return 1
  fi

  ACTIVE_CURL_PID=""
  if [[ -n "$header_file" ]]; then
    rm -f -- "$header_file"
  fi

  if (( rc != 0 )); then
    HTTP_STATUS="000"
    log "API-Fehler ($label): curl Exit-Code $rc"
    return 1
  fi

  HTTP_STATUS=""
  IFS= read -r HTTP_STATUS < "$API_STATUS_FILE" || true
  if [[ ! "$HTTP_STATUS" =~ ^2[0-9][0-9]$ ]]; then
    log "API-Fehler ($label): HTTP-Status $HTTP_STATUS"
    return 1
  fi
}

get_token() {
  AUTH_TOKEN=""
  stop_check || return 1

  local payload_file="$TMP_DIR/token-request.json"
  if ! jq -n '{identity: env.NPM_IDENTITY, secret: env.NPM_SECRET}' > "$payload_file"; then
    log "Fehler: Token-Anfrage konnte nicht erstellt werden"
    rm -f -- "$payload_file"
    return 1
  fi
  chmod 600 -- "$payload_file"

  stop_check || {
    rm -f -- "$payload_file"
    return 1
  }
  if ! http_request POST "$API_BASE/tokens" "POST /tokens" "$payload_file"; then
    rm -f -- "$payload_file"
    return 1
  fi
  rm -f -- "$payload_file"

  stop_check || return 1

  local token
  token=$(jq -r 'if type == "object" and (.token | type) == "string" then .token else empty end' \
    "$API_BODY" 2>/dev/null) || token=""
  if [[ -z "$token" ]]; then
    log "API-Fehler (POST /tokens): Antwort enthält kein gültiges Token"
    return 1
  fi
  AUTH_TOKEN="$token"
}

find_access_list_id() {
  ACL_ID=""
  stop_check || return 1

  local token="$1"
  if ! http_request GET "$API_BASE/nginx/access-lists" "GET /nginx/access-lists" "" "$token"; then
    return 1
  fi
  stop_check || return 1

  local match_count
  match_count=$(jq --arg name "$ACCESS_LIST_NAME" \
    'if type == "array" then ([.[] | select(.name == $name)] | length) else error("not an array") end' \
    "$API_BODY" 2>/dev/null) || {
    log "API-Fehler (GET /nginx/access-lists): unerwartete Antwort"
    return 1
  }
  if [[ ! "$match_count" =~ ^[0-9]+$ ]]; then
    log "API-Fehler (GET /nginx/access-lists): Trefferzahl nicht lesbar"
    return 1
  fi
  if (( match_count == 0 )); then
    log "Keine Access-List mit Name '$ACCESS_LIST_NAME' gefunden"
    return 1
  fi
  if (( match_count > 1 )); then
    log "$match_count Access-List-Einträge mit Name '$ACCESS_LIST_NAME' gefunden; Name ist nicht eindeutig"
    return 1
  fi

  local acl_id
  acl_id=$(jq -r --arg name "$ACCESS_LIST_NAME" \
    '.[] | select(.name == $name) | .id // empty' "$API_BODY" 2>/dev/null) || acl_id=""
  if [[ ! "$acl_id" =~ ^[0-9]+$ ]]; then
    log "API-Fehler: Access-List '$ACCESS_LIST_NAME' hat keine gültige ID"
    return 1
  fi
  stop_check || return 1
  ACL_ID="$acl_id"
}

sync_access_list() {
  local new_ip="$1"

  stop_check || return 1

  get_token || {
    log "Token konnte nicht geholt werden"
    return 1
  }
  local token="$AUTH_TOKEN"
  stop_check || return 1

  find_access_list_id "$token" || return 1
  local acl_id="$ACL_ID"
  stop_check || return 1

  local get_label="GET /nginx/access-lists/$acl_id"
  if ! http_request GET "$API_BASE/nginx/access-lists/$acl_id?expand=clients,items" \
      "$get_label" "" "$token"; then
    return 1
  fi
  stop_check || return 1

  if ! jq -e '(.clients | type) == "array"' "$API_BODY" >/dev/null 2>&1; then
    log "API-Fehler ($get_label): '.clients' fehlt oder ist kein Array"
    return 1
  fi

  local allow_count unique_allows first_allow
  allow_count=$(jq '[.clients[] | select(.directive == "allow")] | length' \
    "$API_BODY" 2>/dev/null) || {
    log "API-Fehler ($get_label): clients nicht lesbar"
    return 1
  }
  unique_allows=$(jq '[.clients[] | select(.directive == "allow") | .address] | unique | length' \
    "$API_BODY" 2>/dev/null) || {
    log "API-Fehler ($get_label): clients nicht lesbar"
    return 1
  }
  first_allow=$(jq -r '[.clients[] | select(.directive == "allow") | .address][0] // empty' \
    "$API_BODY" 2>/dev/null) || first_allow=""

  if (( allow_count > 0 && unique_allows == 1 && FORCE_SYNC_PENDING == 0 )) && [[ "$first_allow" == "$new_ip" ]]; then
    stop_check || return 1
    CACHED_IP="$new_ip"
    LAST_SYNC_AT=$SECONDS
    log "Access-List '$ACCESS_LIST_NAME' (ID $acl_id) bereits aktuell: $new_ip"
    return 0
  fi

  if (( FORCE_SYNC_PENDING == 1 )); then
    log "Erzwinge initialen Sync der Access-List '$ACCESS_LIST_NAME' (ID $acl_id) für $new_ip"
  fi

  if (( allow_count > 0 )); then
    log "Aktualisiere Access-List '$ACCESS_LIST_NAME' (ID $acl_id): $first_allow -> $new_ip"
  else
    log "Ergänze allow-Eintrag in Access-List '$ACCESS_LIST_NAME' (ID $acl_id): $new_ip"
  fi

  local payload_file="$TMP_DIR/clients-request.json"
  if ! jq --arg ip "$new_ip" '
      def dedupe:
        reduce .[] as $c ([];
          if any(.[]; (.address == $c.address) and (.directive == $c.directive)) then .
          else . + [$c] end);
      .clients as $clients
      | ($clients | map({
          address: (if .directive == "allow" then $ip else .address end),
          directive: .directive
        })) as $mapped
      | {
          clients: (
            (if ([$clients[] | select(.directive == "allow")] | length) == 0
             then ($mapped + [{address: $ip, directive: "allow"}])
             else $mapped
             end)
            | dedupe
          )
        }
    ' "$API_BODY" > "$payload_file" 2>/dev/null; then
    log "Fehler: clients-Payload konnte nicht erstellt werden"
    rm -f -- "$payload_file"
    return 1
  fi

  stop_check || {
    rm -f -- "$payload_file"
    return 1
  }
  if ! http_request PUT "$API_BASE/nginx/access-lists/$acl_id" \
      "PUT /nginx/access-lists/$acl_id" "$payload_file" "$token"; then
    rm -f -- "$payload_file"
    return 1
  fi
  rm -f -- "$payload_file"
  stop_check || return 1

  if ! http_request GET "$API_BASE/nginx/access-lists/$acl_id?expand=clients,items" \
      "GET /nginx/access-lists/$acl_id (Verifikation)" "" "$token"; then
    return 1
  fi
  stop_check || return 1
  if ! jq -e --arg ip "$new_ip" '
      if (.clients | type) == "array" then
        any(.clients[]; (.directive == "allow") and (.address == $ip))
      else false end
    ' "$API_BODY" >/dev/null 2>&1; then
    log "Verifikation fehlgeschlagen: $new_ip ist nicht als allow in Access-List '$ACCESS_LIST_NAME' (ID $acl_id)"
    return 1
  fi
  stop_check || return 1

  CACHED_IP="$new_ip"
  LAST_SYNC_AT=$SECONDS
  FORCE_SYNC_PENDING=0
  log "Access-List '$ACCESS_LIST_NAME' (ID $acl_id) auf $new_ip aktualisiert und verifiziert"
}

resolve_ipv4() {
  local host="$1"
  local ip rest octet
  local -a octets

  while read -r ip rest; do
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      IFS=. read -r -a octets <<< "$ip"
      local valid=1
      for octet in "${octets[@]}"; do
        if (( 10#$octet > 255 )); then
          valid=0
          break
        fi
      done
      if (( valid == 1 )); then
        printf '%s' "$ip"
        return 0
      fi
    fi
  done < <(getent ahosts "$host" 2>/dev/null || true)
  return 0
}

wait_interval() {
  if (( STOP != 0 )); then
    return 0
  fi
  sleep "$INTERVAL" &
  SLEEP_PID=$!
  if (( STOP != 0 )); then
    kill_pid "$SLEEP_PID"
  fi
  wait "$SLEEP_PID" 2>/dev/null || true
  SLEEP_PID=""
}

while (( STOP == 0 )); do
  NEW_IP=$(resolve_ipv4 "$DDNS_HOST")

  if [[ -z "$NEW_IP" ]]; then
    log "Konnte IPv4 für '$DDNS_HOST' nicht auflösen"
  elif [[ -n "$CACHED_IP" && "$CACHED_IP" == "$NEW_IP" ]]; then
    if (( RECONCILE_INTERVAL > 0 && SECONDS - LAST_SYNC_AT >= RECONCILE_INTERVAL )); then
      log "Periodische Reconciliation für $NEW_IP (Intervall ${RECONCILE_INTERVAL}s)"
      if ! sync_access_list "$NEW_IP"; then
        CACHED_IP=""
        if (( STOP != 0 )); then
          break
        fi
        log "Reconciliation für $NEW_IP fehlgeschlagen; Cache zurückgesetzt"
      fi
    fi
  else
    if ! sync_access_list "$NEW_IP"; then
      CACHED_IP=""
      if (( STOP != 0 )); then
        break
      fi
      log "Synchronisierung für $NEW_IP fehlgeschlagen; Cache zurückgesetzt"
    fi
  fi

  if (( STOP != 0 )); then
    break
  fi
  wait_interval
done
