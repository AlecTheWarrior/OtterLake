#!/bin/bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

: "${LINODE_IP:?LINODE_IP is required}"
: "${RECOVERY_SECRET:=${RECOVERY_SECRET:-CHANGE_ME_64_HEX_RECOVERY_SECRET}}"

: "${BOOTSTRAP_PORT:=8443}"
: "${WG_CLIENT_IP:=10.201.0.2}"
: "${SERVER_WG_IP:=10.201.0.1}"

: "${GAMES_NETWORK_NAME:=games-net}"
: "${GAMES_BRIDGE_NAME:=gamesbr0}"
: "${GAMES_SUBNET:=10.10.0.0/24}"
: "${GAMES_GATEWAY_IP:=10.10.0.1}"

: "${ENABLE_LOCAL_OUTPUT_DNAT:=true}"
: "${BOOTSTRAP_INITIAL_DELAY_SECONDS:=5}"
: "${BOOTSTRAP_MAX_DELAY_SECONDS:=60}"
: "${BOOTSTRAP_BACKOFF_MULTIPLIER:=2}"

: "${REMOTE_HEALTH_CHECK_SECONDS:=300}"
: "${REMOTE_RECOVERY_CHECK_SECONDS:=300}"
: "${EVENT_RECONCILE:=true}"
: "${RECONCILE_SECONDS:=0}"

: "${CONTROL_ROTATION_CHECK_SECONDS:=3600}"
: "${ROTATE_CONTROL_SECRET_WHEN_DUE:=true}"
: "${ROTATE_RECOVERY_SECRET_AFTER_RECOVERY:=true}"
: "${RECOVERY_REPAIR_MODE:=safe}"

: "${TRACKER_ENABLED:=true}"
: "${PUBLIC_TRACKER_LOG_MODE:=full}"
: "${LAN_TRACKER_ENABLED:=true}"
: "${LAN_TRACKER_LOG_MODE:=masked}"
: "${TRACKER_LOG_INDENT:=  }"
: "${TRACKER_EVENT_LISTEN_IP:=${WG_CLIENT_IP}}"
: "${TRACKER_EVENT_LISTEN_PORT:=8543}"
: "${TRACKER_MAX_BODY_BYTES:=262144}"
: "${TRACKER_MAX_BATCH_EVENTS:=100}"
: "${TRACKER_TIME_WINDOW_SECONDS:=60}"
: "${TRACKER_NONCE_TTL_SECONDS:=300}"
: "${TRACKER_LOG_MAX_MB:=25}"
: "${TRACKER_LOG_KEEP_FILES:=10}"
: "${LAN_SUBNET_CIDR:=10.0.0.0/24}"
: "${GAMES_SUBNET_CIDR:=10.10.0.0/24}"
: "${REMOTE_FAILURE_THRESHOLD:=3}"
: "${STARTUP_GRACE_SECONDS:=180}"
: "${SECRET_ROTATE_ONLY_WHEN_HEALTHY:=true}"
: "${BACKUP_AFTER_SECRET_ROTATION:=true}"
: "${STARTUP_PREFLIGHT_ENABLED:=true}"
START_TS="$(date +%s)"

WG_DIR="/opt/wireguard"
CONFIG_DIR="${WG_DIR}/config"
STATE_DIR="${WG_DIR}/state"
TMP_DIR="${WG_DIR}/tmp"
LOG_DIR="${WG_DIR}/logs"

CONTROL_SECRET_FILE="${WG_DIR}/control_secret.txt"
PENDING_CONTROL_SECRET_FILE="${WG_DIR}/pending_control_secret.json"
RECOVERY_SECRET_FILE="${WG_DIR}/recovery_secret.txt"
PENDING_RECOVERY_SECRET_FILE="${WG_DIR}/pending_recovery_secret.json"
SECRET_ROTATION_STATE_FILE="${STATE_DIR}/secret_rotation_state.json"
RECOVERY_ROTATION_STATE_FILE="${STATE_DIR}/recovery_rotation_state.json"
HOME_STATUS_FILE="${STATE_DIR}/home-status.json"
TRACKER_IN_DIR="${LOG_DIR}/tracker.in"
TRACKER_OUT_DIR="${LOG_DIR}/tracker.out"
TRACKER_COMBINED_LOG="${LOG_DIR}/tracker.log"
TRACKER_STATE_FILE="${STATE_DIR}/tracker_state.json"
LINODE_PUBLISH_STATE_FILE="${STATE_DIR}/linode-publish-state.json"
DESIRED_MAPPINGS_FILE="${STATE_DIR}/desired-mappings.json"
CLIENT_PRIVATE_KEY_FILE="${WG_DIR}/client_private.key"
CLIENT_PUBLIC_KEY_FILE="${WG_DIR}/client_public.key"

LINODE_BOOTSTRAP_URL="https://${LINODE_IP}:${BOOTSTRAP_PORT}"
LINODE_TUNNEL_CONTROL_URL="https://${SERVER_WG_IP}:${BOOTSTRAP_PORT}"

WG_PORT=""

BLUE='\033[1;34m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
RED='\033[1;31m'
NC='\033[0m'

phase() { echo -e "${BLUE}[+] $1${NC}"; }
pass()  { echo -e "${GREEN}[+] $1${NC}"; }
warn()  { echo -e "${YELLOW}[!] $1${NC}"; }
downmsg() { echo -e "${RED}[!!!] $1${NC}"; }

write_home_status() {
  local state="$1"
  local reason="${2:-}"
  mkdir -p "$STATE_DIR"
  jq -n \
    --arg state "$state" \
    --arg reason "$reason" \
    --arg linode_ip "$LINODE_IP" \
    --arg wg_port "${WG_PORT:-}" \
    --arg client_pub_sha "$(sha256sum "${WG_DIR}/client_public.key" 2>/dev/null | awk '{print $1}')" \
    --argjson mapping_count "$(jq 'length' "${STATE_DIR}/desired-mappings.json" 2>/dev/null || echo 0)" \
    --arg updated_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{"state":$state,"reason":$reason,"linode_ip":$linode_ip,"wg_port":$wg_port,"client_public_key_sha256":$client_pub_sha,"mapping_count":$mapping_count,"updated_at":$updated_at}' \
    > "$HOME_STATUS_FILE"
  chmod 600 "$HOME_STATUS_FILE"
}

ensure_packages() {
  phase "Installing runtime packages when missing"
  need=0
  for cmd in curl jq wg ip iptables ping docker openssl xxd nc conntrack python3 sha256sum; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      need=1
      break
    fi
  done

  if [ "$need" = "1" ]; then
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
      curl jq wireguard-tools iproute2 iptables iputils-ping \
      docker.io ca-certificates openssl xxd netcat-openbsd conntrack \
      python3 python3-minimal coreutils
  fi
  pass "Runtime packages ready"
}

ensure_dirs_and_files() {
  mkdir -p "$CONFIG_DIR" "$STATE_DIR" "$TMP_DIR" "$LOG_DIR" "$TRACKER_IN_DIR" "$TRACKER_OUT_DIR"
chmod 700 "$LOG_DIR" "$TRACKER_IN_DIR" "$TRACKER_OUT_DIR" 2>/dev/null || true

  if [ ! -f "$RECOVERY_SECRET_FILE" ]; then
    umask 077
    printf '%s' "$RECOVERY_SECRET" > "$RECOVERY_SECRET_FILE"
    chmod 600 "$RECOVERY_SECRET_FILE"
  fi

  if [ ! -f "$SECRET_ROTATION_STATE_FILE" ]; then
    echo '{"last_checked":0,"last_rotated":0}' > "$SECRET_ROTATION_STATE_FILE"
    chmod 600 "$SECRET_ROTATION_STATE_FILE"
  fi

  if [ ! -f "$RECOVERY_ROTATION_STATE_FILE" ]; then
    echo '{"last_checked":0,"last_rotated":0}' > "$RECOVERY_ROTATION_STATE_FILE"
    chmod 600 "$RECOVERY_ROTATION_STATE_FILE"
  fi
}

current_secret() {
  local kind="$1"
  case "$kind" in
    control)
      [ -f "$CONTROL_SECRET_FILE" ] && cat "$CONTROL_SECRET_FILE" || true
      ;;
    pending_control)
      jq -r '.new_secret // empty' "$PENDING_CONTROL_SECRET_FILE" 2>/dev/null || true
      ;;
    recovery)
      [ -f "$RECOVERY_SECRET_FILE" ] && cat "$RECOVERY_SECRET_FILE" || printf '%s' "$RECOVERY_SECRET"
      ;;
    pending_recovery)
      jq -r '.new_secret // empty' "$PENDING_RECOVERY_SECRET_FILE" 2>/dev/null || true
      ;;
  esac
}

write_secret() {
  local path="$1"
  local value="$2"
  umask 077
  printf '%s' "$value" > "${path}.tmp"
  chmod 600 "${path}.tmp"
  mv "${path}.tmp" "$path"
}

sha256_hex() {
  printf '%s' "$1" | openssl dgst -sha256 -binary | xxd -p -c 256
}

hmac_hex() {
  local method="$1"
  local path="$2"
  local body="$3"
  local ts="$4"
  local nonce="$5"
  local client_pub="$6"
  local secret="$7"
  local body_sha
  body_sha="$(sha256_hex "$body")"
  printf '%s\n%s\n%s\n%s\n%s\n%s' "$method" "$path" "$body_sha" "$ts" "$nonce" "$client_pub" | \
    openssl dgst -sha256 -hmac "$secret" -binary | xxd -p -c 256
}

api_request_with_secret() {
  local method="$1"
  local base_url="$2"
  local path="$3"
  local body="$4"
  local outfile="$5"
  local secret="$6"

  local ts nonce sig client_pub
  ts="$(date +%s)"
  nonce="$(openssl rand -hex 16)"
  client_pub="$(cat "${WG_DIR}/client_public.key" 2>/dev/null || true)"
  sig="$(hmac_hex "$method" "$path" "$body" "$ts" "$nonce" "$client_pub" "$secret")"

  if [ "$method" = "GET" ]; then
    curl -kfsS \
      -X GET "${base_url}${path}" \
      -H "X-WG-Timestamp: ${ts}" \
      -H "X-WG-Nonce: ${nonce}" \
      -H "X-WG-Client-Pubkey: ${client_pub}" \
      -H "X-WG-Signature: ${sig}" \
      -o "$outfile"
  else
    curl -kfsS \
      -X "$method" "${base_url}${path}" \
      -H "Content-Type: application/json" \
      -H "X-WG-Timestamp: ${ts}" \
      -H "X-WG-Nonce: ${nonce}" \
      -H "X-WG-Client-Pubkey: ${client_pub}" \
      -H "X-WG-Signature: ${sig}" \
      --data "$body" \
      -o "$outfile"
  fi
}

api_request_kind() {
  local kind="$1"
  local method="$2"
  local base_url="$3"
  local path="$4"
  local body="$5"
  local outfile="$6"
  local secret
  secret="$(current_secret "$kind")"
  [ -n "$secret" ] || return 1
  api_request_with_secret "$method" "$base_url" "$path" "$body" "$outfile" "$secret"
}

promote_pending_control() {
  local pending
  pending="$(current_secret pending_control)"
  [ -n "$pending" ] || return 1
  write_secret "$CONTROL_SECRET_FILE" "$pending"
  rm -f "$PENDING_CONTROL_SECRET_FILE"
  backup_sensitive_state "control-rotation"
  pass "secret: promoted pending control secret"
}

promote_pending_recovery() {
  local pending
  pending="$(current_secret pending_recovery)"
  [ -n "$pending" ] || return 1
  write_secret "$RECOVERY_SECRET_FILE" "$pending"
  rm -f "$PENDING_RECOVERY_SECRET_FILE"
  backup_sensitive_state "recovery-rotation"
  pass "secret: promoted pending recovery secret"
}

ensure_client_keypair() {
  if [ ! -f "${WG_DIR}/client_private.key" ]; then
    umask 077
    wg genkey | tee "${WG_DIR}/client_private.key" | wg pubkey > "${WG_DIR}/client_public.key"
    chmod 600 "${WG_DIR}/client_private.key" "${WG_DIR}/client_public.key"
    pass "startup: generated client keypair"
  else
    pass "startup: using existing client keypair"
  fi
}

cleanup_runtime_state() {
  phase "cleanup: removing prior runtime state"

  iptables -t nat -D PREROUTING -i wg0 -j WG_GAME_DNAT 2>/dev/null || true
  iptables -t nat -D POSTROUTING -o "$GAMES_BRIDGE_NAME" -j WG_GAME_SNAT 2>/dev/null || true
  iptables -D DOCKER-USER -j WG_GAME_ALLOW 2>/dev/null || true
  iptables -t nat -D OUTPUT -p tcp -d "$WG_CLIENT_IP" -j WG_GAME_DNAT 2>/dev/null || true
  iptables -t nat -D OUTPUT -p udp -d "$WG_CLIENT_IP" -j WG_GAME_DNAT 2>/dev/null || true

  iptables -t nat -F WG_GAME_DNAT 2>/dev/null || true
  iptables -t nat -F WG_GAME_SNAT 2>/dev/null || true
  iptables -F WG_GAME_ALLOW 2>/dev/null || true

  iptables -t nat -X WG_GAME_DNAT 2>/dev/null || true
  iptables -t nat -X WG_GAME_SNAT 2>/dev/null || true
  iptables -X WG_GAME_ALLOW 2>/dev/null || true

  wg-quick down "${CONFIG_DIR}/wg0.conf" 2>/dev/null || true
  wg-quick down wg0 2>/dev/null || true
  ip link del wg0 2>/dev/null || true

  pass "cleanup: prior runtime state removed"
}

graceful_cleanup() {
  local reason="${STOP_REASON:-EXIT}"
  phase "stop: graceful cleanup starting reason=$reason"
  cleanup_runtime_state
  pass "stop: graceful cleanup complete"
  exit 0
}

ensure_network() {
  phase "stage: ensuring docker network exists"
  docker info >/dev/null 2>&1 || {
    warn "docker daemon unavailable"
    return 1
  }

  if docker network inspect "$GAMES_NETWORK_NAME" >/dev/null 2>&1; then
    local subnet gateway bridge
    subnet="$(docker network inspect "$GAMES_NETWORK_NAME" | jq -r '.[0].IPAM.Config[0].Subnet // empty')"
    gateway="$(docker network inspect "$GAMES_NETWORK_NAME" | jq -r '.[0].IPAM.Config[0].Gateway // empty')"
    bridge="$(docker network inspect "$GAMES_NETWORK_NAME" | jq -r '.[0].Options["com.docker.network.bridge.name"] // empty')"
    if [ "$subnet" != "$GAMES_SUBNET" ] || [ "$gateway" != "$GAMES_GATEWAY_IP" ] || [ "$bridge" != "$GAMES_BRIDGE_NAME" ]; then
      warn "existing docker network differs from expected values"
      warn "expected subnet=$GAMES_SUBNET gateway=$GAMES_GATEWAY_IP bridge=$GAMES_BRIDGE_NAME"
      warn "actual subnet=$subnet gateway=$gateway bridge=$bridge"
    fi
    pass "stage: existing docker network found"
  else
    docker network create \
      --driver bridge \
      --subnet "$GAMES_SUBNET" \
      --gateway "$GAMES_GATEWAY_IP" \
      -o "com.docker.network.bridge.name=${GAMES_BRIDGE_NAME}" \
      "$GAMES_NETWORK_NAME" >/dev/null
    pass "stage: docker network created"
  fi
}

ensure_chains() {
  iptables -t nat -N WG_GAME_DNAT 2>/dev/null || true
  iptables -t nat -N WG_GAME_SNAT 2>/dev/null || true
  iptables -N WG_GAME_ALLOW 2>/dev/null || true

  iptables -t nat -C PREROUTING -i wg0 -j WG_GAME_DNAT 2>/dev/null || \
    iptables -t nat -I PREROUTING 1 -i wg0 -j WG_GAME_DNAT

  iptables -t nat -C POSTROUTING -o "$GAMES_BRIDGE_NAME" -j WG_GAME_SNAT 2>/dev/null || \
    iptables -t nat -I POSTROUTING 1 -o "$GAMES_BRIDGE_NAME" -j WG_GAME_SNAT

  iptables -C DOCKER-USER -j WG_GAME_ALLOW 2>/dev/null || \
    iptables -I DOCKER-USER 1 -j WG_GAME_ALLOW

  if [ "$ENABLE_LOCAL_OUTPUT_DNAT" = "true" ]; then
    iptables -t nat -C OUTPUT -p tcp -d "$WG_CLIENT_IP" -j WG_GAME_DNAT 2>/dev/null || \
      iptables -t nat -I OUTPUT 1 -p tcp -d "$WG_CLIENT_IP" -j WG_GAME_DNAT
    iptables -t nat -C OUTPUT -p udp -d "$WG_CLIENT_IP" -j WG_GAME_DNAT 2>/dev/null || \
      iptables -t nat -I OUTPUT 1 -p udp -d "$WG_CLIENT_IP" -j WG_GAME_DNAT
  fi
}

build_desired_mappings() {
  mkdir -p "$STATE_DIR" "$TMP_DIR"
  : > "${TMP_DIR}/mappings.ndjson"

  declare -A TCP_SEEN
  declare -A UDP_SEEN

  if ! docker network inspect "$GAMES_NETWORK_NAME" >/dev/null 2>&1; then
    echo '[]' > "${STATE_DIR}/desired-mappings.json"
    return 0
  fi

  while IFS= read -r CID; do
    [ -n "$CID" ] || continue
    INSPECT="$(docker inspect "$CID" 2>/dev/null || true)"
    [ -n "$INSPECT" ] || continue
    NAME="$(echo "$INSPECT" | jq -r '.[0].Name' | sed 's#^/##')"
    [ "$NAME" = "wireguard" ] && continue

    while IFS=$'\t' read -r CONTAINER_PORT PROTO HOST_PORT; do
      [ -n "${CONTAINER_PORT:-}" ] || continue
      [ -n "${PROTO:-}" ] || continue
      [ -n "${HOST_PORT:-}" ] || continue

      case "$CONTAINER_PORT" in (*[!0-9]*|'') continue ;; esac
      case "$HOST_PORT" in (*[!0-9]*|'') continue ;; esac

      if [ "$PROTO" = "tcp" ]; then
        [ -n "${TCP_SEEN[$HOST_PORT]:-}" ] && continue
        TCP_SEEN[$HOST_PORT]="$NAME"
        printf '{"protocol":"tcp","public_port":%s,"destination_ip":"%s","destination_port":%s}\n' \
          "$HOST_PORT" "$WG_CLIENT_IP" "$HOST_PORT" >> "${TMP_DIR}/mappings.ndjson"
      elif [ "$PROTO" = "udp" ]; then
        [ -n "${UDP_SEEN[$HOST_PORT]:-}" ] && continue
        UDP_SEEN[$HOST_PORT]="$NAME"
        printf '{"protocol":"udp","public_port":%s,"destination_ip":"%s","destination_port":%s}\n' \
          "$HOST_PORT" "$WG_CLIENT_IP" "$HOST_PORT" >> "${TMP_DIR}/mappings.ndjson"
      fi
    done < <(echo "$INSPECT" | jq -r '
      .[0].HostConfig.PortBindings // {}
      | to_entries[]?
      | .key as $container
      | .value[]?
      | select((.HostPort // "") != "")
      | [($container | split("/")[0]), ($container | split("/")[1]), .HostPort]
      | @tsv
    ')
  done < <(docker network inspect "$GAMES_NETWORK_NAME" | jq -r '.[0].Containers | keys[]?')

  if [ -s "${TMP_DIR}/mappings.ndjson" ]; then
    jq -s 'sort_by(.protocol,.public_port,.destination_ip,.destination_port)' "${TMP_DIR}/mappings.ndjson" > "${STATE_DIR}/desired-mappings.json"
  else
    echo '[]' > "${STATE_DIR}/desired-mappings.json"
  fi
}

apply_home_rules_from_desired() {
  iptables -t nat -F WG_GAME_DNAT
  iptables -t nat -F WG_GAME_SNAT
  iptables -F WG_GAME_ALLOW

  if ! docker network inspect "$GAMES_NETWORK_NAME" >/dev/null 2>&1; then
    return 0
  fi

  while IFS= read -r CID; do
    [ -n "$CID" ] || continue
    INSPECT="$(docker inspect "$CID" 2>/dev/null || true)"
    [ -n "$INSPECT" ] || continue
    NAME="$(echo "$INSPECT" | jq -r '.[0].Name' | sed 's#^/##')"
    [ "$NAME" = "wireguard" ] && continue
    C_IP="$(echo "$INSPECT" | jq -r --arg NET "$GAMES_NETWORK_NAME" '.[0].NetworkSettings.Networks[$NET].IPAddress // empty')"
    [ -n "$C_IP" ] || continue

    while IFS=$'\t' read -r CONTAINER_PORT PROTO HOST_PORT; do
      [ -n "${CONTAINER_PORT:-}" ] || continue
      [ -n "${PROTO:-}" ] || continue
      [ -n "${HOST_PORT:-}" ] || continue

      case "$CONTAINER_PORT" in (*[!0-9]*|'') continue ;; esac
      case "$HOST_PORT" in (*[!0-9]*|'') continue ;; esac

      if [ "$PROTO" = "tcp" ]; then
        iptables -t nat -A WG_GAME_DNAT -p tcp --dport "$HOST_PORT" -j DNAT --to-destination "$C_IP:$CONTAINER_PORT"
        iptables -t nat -A WG_GAME_SNAT -p tcp -d "$C_IP" --dport "$CONTAINER_PORT" -j MASQUERADE
        iptables -A WG_GAME_ALLOW -i wg0 -o "$GAMES_BRIDGE_NAME" -p tcp -d "$C_IP" --dport "$CONTAINER_PORT" -j ACCEPT
        iptables -A WG_GAME_ALLOW -i "$GAMES_BRIDGE_NAME" -o wg0 -p tcp -s "$C_IP" --sport "$CONTAINER_PORT" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
      elif [ "$PROTO" = "udp" ]; then
        iptables -t nat -A WG_GAME_DNAT -p udp --dport "$HOST_PORT" -j DNAT --to-destination "$C_IP:$CONTAINER_PORT"
        iptables -t nat -A WG_GAME_SNAT -p udp -d "$C_IP" --dport "$CONTAINER_PORT" -j MASQUERADE
        iptables -A WG_GAME_ALLOW -i wg0 -o "$GAMES_BRIDGE_NAME" -p udp -d "$C_IP" --dport "$CONTAINER_PORT" -j ACCEPT
        iptables -A WG_GAME_ALLOW -i "$GAMES_BRIDGE_NAME" -o wg0 -p udp -s "$C_IP" --sport "$CONTAINER_PORT" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
      fi
    done < <(echo "$INSPECT" | jq -r '
      .[0].HostConfig.PortBindings // {}
      | to_entries[]?
      | .key as $container
      | .value[]?
      | select((.HostPort // "") != "")
      | [($container | split("/")[0]), ($container | split("/")[1]), .HostPort]
      | @tsv
    ')
  done < <(docker network inspect "$GAMES_NETWORK_NAME" | jq -r '.[0].Containers | keys[]?')
}

canonical_json_file() {
  jq -c 'sort_by(.protocol,.public_port,.destination_ip,.destination_port)' "$1"
}

check_clock_skew_from_health() {
  local server_epoch local_epoch skew
  server_epoch="$(jq -r '.server_epoch // empty' "${TMP_DIR}/health.json" 2>/dev/null || true)"
  [ -n "$server_epoch" ] || return 0
  local_epoch="$(date +%s)"
  skew=$((local_epoch - server_epoch))
  if [ "${skew#-}" -gt 45 ]; then
    warn "possible clock skew: local_vs_linode_seconds=$skew"
  fi
}



in_startup_grace() {
  local now
  now="$(date +%s)"
  [ "$((now - START_TS))" -lt "$STARTUP_GRACE_SECONDS" ]
}

quick_tunnel_healthy() {
  ip link show wg0 >/dev/null 2>&1 || return 1
  ping -c 1 -W 2 "$SERVER_WG_IP" >/dev/null 2>&1 || return 1
  curl -kfsS --connect-timeout 5 --max-time 10 "${LINODE_TUNNEL_CONTROL_URL}/health" >/dev/null 2>&1 || return 1
}

backup_sensitive_state() {
  [ "$BACKUP_AFTER_SECRET_ROTATION" = "true" ] || return 0
  local reason="${1:-manual}"
  local ts dest
  ts="$(date -u +%Y%m%d-%H%M%S)"
  dest="${WG_DIR}/backups/${ts}-${reason}"
  mkdir -p "$dest"
  chmod 700 "$dest" 2>/dev/null || true
  for f in \
    "$CONTROL_SECRET_FILE" \
    "$RECOVERY_SECRET_FILE" \
    "$CLIENT_PRIVATE_KEY_FILE" \
    "$CLIENT_PUBLIC_KEY_FILE" \
    "$SECRET_ROTATION_STATE_FILE" \
    "$RECOVERY_ROTATION_STATE_FILE" \
    "$LINODE_PUBLISH_STATE_FILE" \
    "$DESIRED_MAPPINGS_FILE"; do
    [ -f "$f" ] && cp -p "$f" "$dest/" 2>/dev/null || true
  done
  find "${WG_DIR}/backups" -mindepth 1 -maxdepth 1 -type d | sort | head -n -5 | xargs -r rm -rf
  pass "backup: saved sensitive state reason=$reason"
}

tunnel_health_available() {
  ip link show wg0 >/dev/null 2>&1 || return 1
  curl -kfsS --connect-timeout 5 --max-time 10 "${LINODE_TUNNEL_CONTROL_URL}/health" -o "${TMP_DIR}/health.json" 2>/dev/null
}

public_health_available() {
  curl -kfsS --connect-timeout 5 --max-time 10 "${LINODE_BOOTSTRAP_URL}/health" -o "${TMP_DIR}/health.json" 2>/dev/null
}

linode_health_available() {
  if tunnel_health_available; then
    return 0
  fi
  public_health_available
}

wait_for_linode_health() {
  phase "stage: waiting for Linode health endpoint"
  local delay="$BOOTSTRAP_INITIAL_DELAY_SECONDS"
  while true; do
    if linode_health_available; then
      check_clock_skew_from_health
      pass "stage: Linode health endpoint online"
      write_home_status "linode_health_ok"
      return 0
    fi
    downmsg "Linode bootstrap is not reachable yet; retrying"
    write_home_status "linode_health_waiting"
    sleep "$delay"
    local next=$((delay * BOOTSTRAP_BACKOFF_MULTIPLIER))
    if [ "$next" -gt "$BOOTSTRAP_MAX_DELAY_SECONDS" ]; then
      delay="$BOOTSTRAP_MAX_DELAY_SECONDS"
    else
      delay="$next"
    fi
  done
}

write_wg_config_from_ready() {
  local ready_file="$1"
  local server_pub server_wg_ip wg_port
  server_pub="$(jq -r '.server_public_key // empty' "$ready_file")"
  server_wg_ip="$(jq -r '.server_wg_ip // empty' "$ready_file")"
  wg_port="$(jq -r '.wg_port // empty' "$ready_file")"

  [ -n "$server_pub" ] || return 1
  [ "$server_wg_ip" = "$SERVER_WG_IP" ] || return 1
  [ -n "$wg_port" ] || return 1
  WG_PORT="$wg_port"

  cat > "${CONFIG_DIR}/wg0.conf" <<EOF
[Interface]
Address = ${WG_CLIENT_IP}/24
PrivateKey = $(cat "${WG_DIR}/client_private.key")
ListenPort = ${WG_PORT}
Table = off

[Peer]
PublicKey = ${server_pub}
Endpoint = ${LINODE_IP}:${WG_PORT}
AllowedIPs = ${SERVER_WG_IP}/32
PersistentKeepalive = 25
EOF
  chmod 600 "${CONFIG_DIR}/wg0.conf" "${WG_DIR}/client_private.key"
}

bring_up_wg_and_test() {
  wg-quick down "${CONFIG_DIR}/wg0.conf" 2>/dev/null || true
  ip link del wg0 2>/dev/null || true
  wg-quick up "${CONFIG_DIR}/wg0.conf"
  ip addr show wg0 >/dev/null
  if ! ping -c 3 -W 2 "$SERVER_WG_IP" >/tmp/wg-ping.log 2>&1; then
    warn "stage: wg0 is up, but tunnel ping failed"
    wg show || true
    ip route get "$SERVER_WG_IP" || true
    cat /tmp/wg-ping.log || true
    return 1
  fi
}

allow_repair_json() {
  if [ "$RECOVERY_REPAIR_MODE" = "force" ]; then
    printf 'true'
  else
    printf 'false'
  fi
}

configure_with_recovery() {
  phase "recovery: configuring Linode with recovery secret"
  local client_pub body repair
  client_pub="$(cat "${WG_DIR}/client_public.key")"
  repair="$(allow_repair_json)"
  body="$(printf '{"client_public_key":"%s","client_ip":"%s","allow_repair":%s}' "$client_pub" "$WG_CLIENT_IP" "$repair")"

  if api_request_kind recovery POST "$LINODE_BOOTSTRAP_URL" "/configure" "$body" "${TMP_DIR}/configure.json"; then
    :
  elif api_request_kind pending_recovery POST "$LINODE_BOOTSTRAP_URL" "/configure" "$body" "${TMP_DIR}/configure.json"; then
    promote_pending_recovery || true
  else
    return 1
  fi

  if jq -e '.control_secret' "${TMP_DIR}/configure.json" >/dev/null 2>&1; then
    write_secret "$CONTROL_SECRET_FILE" "$(jq -r '.control_secret' "${TMP_DIR}/configure.json")"
  fi
  cp "${TMP_DIR}/configure.json" "${TMP_DIR}/ready.json"
  RECOVERY_USED=1
  pass "recovery: Linode configure succeeded"
}

recover_with_recovery_secret() {
  phase "recovery: running recovery flow"
  local client_pub body repair
  client_pub="$(cat "${WG_DIR}/client_public.key")"
  repair="$(allow_repair_json)"
  body="$(printf '{"client_public_key":"%s","client_ip":"%s","allow_repair":%s}' "$client_pub" "$WG_CLIENT_IP" "$repair")"

  if api_request_kind recovery POST "$LINODE_BOOTSTRAP_URL" "/recover" "$body" "${TMP_DIR}/recover.json"; then
    :
  elif api_request_kind pending_recovery POST "$LINODE_BOOTSTRAP_URL" "/recover" "$body" "${TMP_DIR}/recover.json"; then
    promote_pending_recovery || true
  else
    return 1
  fi

  if jq -e '.control_secret' "${TMP_DIR}/recover.json" >/dev/null 2>&1; then
    write_secret "$CONTROL_SECRET_FILE" "$(jq -r '.control_secret' "${TMP_DIR}/recover.json")"
  fi
  cp "${TMP_DIR}/recover.json" "${TMP_DIR}/ready.json"
  RECOVERY_USED=1
  pass "recovery: recovery flow succeeded"
}

establish_control_state() {
  phase "stage: establishing control state"

  if api_request_kind control GET "$LINODE_BOOTSTRAP_URL" "/ready" "" "${TMP_DIR}/ready.json"; then
    pass "stage: control secret accepted"
    return 0
  fi

  if api_request_kind pending_control GET "$LINODE_BOOTSTRAP_URL" "/ready" "" "${TMP_DIR}/ready.json"; then
    promote_pending_control || true
    pass "stage: pending control secret accepted"
    return 0
  fi

  warn "stage: control secret failed or missing; using recovery secret"

  if api_request_kind recovery GET "$LINODE_BOOTSTRAP_URL" "/ready" "" "${TMP_DIR}/ready.json"; then
    if jq -e '.paired == true' "${TMP_DIR}/ready.json" >/dev/null 2>&1; then
      recover_with_recovery_secret
    else
      configure_with_recovery
    fi
    return 0
  fi

  if api_request_kind pending_recovery GET "$LINODE_BOOTSTRAP_URL" "/ready" "" "${TMP_DIR}/ready.json"; then
    promote_pending_recovery || true
    if jq -e '.paired == true' "${TMP_DIR}/ready.json" >/dev/null 2>&1; then
      recover_with_recovery_secret
    else
      configure_with_recovery
    fi
    return 0
  fi

  return 1
}

publish_desired_mappings() {
  phase "publish: building desired mapping state"
  build_desired_mappings
  apply_home_rules_from_desired
  if jq -e 'type == "array"' "$DESIRED_MAPPINGS_FILE" >/dev/null 2>&1; then
    chmod 600 "$DESIRED_MAPPINGS_FILE" 2>/dev/null || true
    pass "publish: desired mappings file ready"
  else
    warn "publish: desired mappings file invalid; rebuilding"
    build_desired_mappings
    jq -e 'type == "array"' "$DESIRED_MAPPINGS_FILE" >/dev/null 2>&1 || fail "publish: desired mappings file invalid after rebuild"
  fi

  local body
  body="$(printf '{"enable_public_access":true,"mappings":%s}' "$(cat "${STATE_DIR}/desired-mappings.json")")"
  api_request_kind control POST "$LINODE_TUNNEL_CONTROL_URL" "/publish" "$body" "${STATE_DIR}/linode-publish.json"
  api_request_kind control GET "$LINODE_TUNNEL_CONTROL_URL" "/publish-state" "" "${STATE_DIR}/linode-publish-state.json"

  canonical_json_file "${STATE_DIR}/desired-mappings.json" > "${STATE_DIR}/last-desired-canonical.json"
  write_home_status "healthy"
  write_home_log_snapshot || true
  pass "publish: desired mappings applied"
}

push_updates_if_changed() {
  local old new body
  old="$(cat "${STATE_DIR}/last-desired-canonical.json" 2>/dev/null || echo '[]')"
  build_desired_mappings
  jq -e 'type == "array"' "$DESIRED_MAPPINGS_FILE" >/dev/null 2>&1 || fail "publish: desired mappings file invalid during update"
  pass "publish: updated desired mappings file ready"
  new="$(canonical_json_file "${STATE_DIR}/desired-mappings.json")"
  [ "$old" = "$new" ] && return 0

  warn "publish: local desired state changed"
  apply_home_rules_from_desired
  body="$(printf '{"enable_public_access":true,"mappings":%s}' "$(cat "${STATE_DIR}/desired-mappings.json")")"
  api_request_kind control POST "$LINODE_TUNNEL_CONTROL_URL" "/publish" "$body" "${TMP_DIR}/linode-publish-update.json" || return 1
  echo "$new" > "${STATE_DIR}/last-desired-canonical.json"
  write_home_status "healthy" "mappings updated"
  pass "publish: Linode update applied"
}

rotate_control_secret_if_due() {
  if [ "$SECRET_ROTATE_ONLY_WHEN_HEALTHY" = "true" ] && ! quick_tunnel_healthy; then
    warn "secret: rotation skipped; system health is not stable"
    return 0
  fi
  [ "$ROTATE_CONTROL_SECRET_WHEN_DUE" = "true" ] || return 0

  local now last_checked delta due new_secret hash
  now="$(date +%s)"
  last_checked="$(jq -r '.last_checked // 0' "$SECRET_ROTATION_STATE_FILE" 2>/dev/null || echo 0)"
  delta=$((now - last_checked))

  [ "$delta" -lt "$CONTROL_ROTATION_CHECK_SECONDS" ] && return 0

  jq -n --argjson last_checked "$now" --argjson last_rotated "$(jq -r '.last_rotated // 0' "$SECRET_ROTATION_STATE_FILE" 2>/dev/null || echo 0)" \
    '{"last_checked":$last_checked,"last_rotated":$last_rotated}' > "$SECRET_ROTATION_STATE_FILE"

  if ! api_request_kind control GET "$LINODE_TUNNEL_CONTROL_URL" "/publish-state" "" "${TMP_DIR}/rotation-state-check.json" 2>/dev/null; then
    return 0
  fi

  due="$(jq -r '.control_rotation_due // false' "${TMP_DIR}/rotation-state-check.json")"
  [ "$due" = "true" ] || return 0

  warn "secret: control secret rotation due"
  api_request_kind control POST "$LINODE_TUNNEL_CONTROL_URL" "/rotate-control-secret" "{}" "${TMP_DIR}/rotate-control.json" || return 0
  new_secret="$(jq -r '.new_secret // empty' "${TMP_DIR}/rotate-control.json")"
  hash="$(jq -r '.secret_sha256 // empty' "${TMP_DIR}/rotate-control.json")"
  [ -n "$new_secret" ] || return 0

  jq -n --arg new_secret "$new_secret" --arg secret_sha256 "$hash" \
    '{"new_secret":$new_secret,"secret_sha256":$secret_sha256}' > "$PENDING_CONTROL_SECRET_FILE"
  chmod 600 "$PENDING_CONTROL_SECRET_FILE"

  local body
  body="$(printf '{"new_secret_sha256":"%s"}' "$hash")"
  if api_request_kind control POST "$LINODE_TUNNEL_CONTROL_URL" "/rotate-control-secret-confirm" "$body" "${TMP_DIR}/rotate-control-confirm.json"; then
    promote_pending_control
    jq -n --argjson last_checked "$now" --argjson last_rotated "$now" \
      '{"last_checked":$last_checked,"last_rotated":$last_rotated}' > "$SECRET_ROTATION_STATE_FILE"
    pass "secret: control secret rotated"
  fi
}

rotate_recovery_secret_after_recovery() {
  [ "$ROTATE_RECOVERY_SECRET_AFTER_RECOVERY" = "true" ] || return 0
  [ "${RECOVERY_USED:-0}" = "1" ] || return 0

  phase "secret: rotating recovery secret after confirmed recovery"

  local new_secret hash body
  api_request_kind recovery POST "$LINODE_BOOTSTRAP_URL" "/rotate-recovery-secret" "{}" "${TMP_DIR}/rotate-recovery.json" || return 1
  new_secret="$(jq -r '.new_recovery_secret // empty' "${TMP_DIR}/rotate-recovery.json")"
  hash="$(jq -r '.secret_sha256 // empty' "${TMP_DIR}/rotate-recovery.json")"
  [ -n "$new_secret" ] || return 1

  jq -n --arg new_secret "$new_secret" --arg secret_sha256 "$hash" \
    '{"new_secret":$new_secret,"secret_sha256":$secret_sha256}' > "$PENDING_RECOVERY_SECRET_FILE"
  chmod 600 "$PENDING_RECOVERY_SECRET_FILE"

  body="$(printf '{"new_recovery_secret_sha256":"%s"}' "$hash")"
  if api_request_kind recovery POST "$LINODE_BOOTSTRAP_URL" "/rotate-recovery-secret-confirm" "$body" "${TMP_DIR}/rotate-recovery-confirm.json"; then
    promote_pending_recovery
    local now
    now="$(date +%s)"
    jq -n --argjson last_checked "$now" --argjson last_rotated "$now" \
      '{"last_checked":$last_checked,"last_rotated":$last_rotated}' > "$RECOVERY_ROTATION_STATE_FILE"
    pass "secret: recovery secret rotated"
  fi
}


write_tracker_py() {
  cat >/usr/local/bin/tracker.py <<'PYEOF'
#!/usr/bin/env python3
import hashlib
import hmac
import ipaddress
import json
import os
import socket
import subprocess
import threading
import time

TRACKER_ENABLED = os.environ.get("TRACKER_ENABLED", "true").lower() == "true"
LAN_TRACKER_ENABLED = os.environ.get("LAN_TRACKER_ENABLED", "true").lower() == "true"
TRACKER_EVENT_LISTEN_IP = os.environ["TRACKER_EVENT_LISTEN_IP"]
TRACKER_EVENT_LISTEN_PORT = int(os.environ["TRACKER_EVENT_LISTEN_PORT"])
TRACKER_MAX_BODY_BYTES = int(os.environ.get("TRACKER_MAX_BODY_BYTES", "262144"))
TRACKER_MAX_BATCH_EVENTS = int(os.environ.get("TRACKER_MAX_BATCH_EVENTS", "100"))
TRACKER_TIME_WINDOW_SECONDS = int(os.environ.get("TRACKER_TIME_WINDOW_SECONDS", "60"))
TRACKER_NONCE_TTL_SECONDS = int(os.environ.get("TRACKER_NONCE_TTL_SECONDS", "300"))
TRACKER_LOG_INDENT = os.environ.get("TRACKER_LOG_INDENT", "  ")
PUBLIC_TRACKER_LOG_MODE = os.environ.get("PUBLIC_TRACKER_LOG_MODE", "full").lower()
LAN_TRACKER_LOG_MODE = os.environ.get("LAN_TRACKER_LOG_MODE", "masked").lower()
TRACKER_IN_DIR = os.environ["TRACKER_IN_DIR"]
TRACKER_OUT_DIR = os.environ["TRACKER_OUT_DIR"]
TRACKER_COMBINED_LOG = os.environ["TRACKER_COMBINED_LOG"]
TRACKER_STATE_FILE = os.environ["TRACKER_STATE_FILE"]
TRACKER_LOG_MAX_MB = int(os.environ.get("TRACKER_LOG_MAX_MB", "25"))
TRACKER_LOG_KEEP_FILES = int(os.environ.get("TRACKER_LOG_KEEP_FILES", "10"))
CONTROL_SECRET_FILE = os.environ["CONTROL_SECRET_FILE"]
GAMES_NETWORK_NAME = os.environ["GAMES_NETWORK_NAME"]
LAN_SUBNET_CIDR = os.environ.get("LAN_SUBNET_CIDR", "10.0.0.0/24")
GAMES_SUBNET_CIDR = os.environ.get("GAMES_SUBNET_CIDR", "10.10.0.0/24")
SERVER_WG_IP = os.environ.get("SERVER_WG_IP", "10.201.0.1")
WG_CLIENT_IP = os.environ.get("WG_CLIENT_IP", "10.201.0.2")

LAN_SUBNET = ipaddress.ip_network(LAN_SUBNET_CIDR, strict=False)
GAMES_SUBNET = ipaddress.ip_network(GAMES_SUBNET_CIDR, strict=False)

nonce_lock = threading.Lock()
nonces = {}
flow_lock = threading.Lock()
lan_flows = {}

for d in (TRACKER_IN_DIR, TRACKER_OUT_DIR, os.path.dirname(TRACKER_COMBINED_LOG), os.path.dirname(TRACKER_STATE_FILE)):
    os.makedirs(d, exist_ok=True)

def utc_now():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())

def sanitize(value, max_len=80):
    s = str(value).replace("\n", " ").replace("\r", " ").replace("\t", " ")
    return s[:max_len]

def read_control_secret():
    try:
        with open(CONTROL_SECRET_FILE, "r", encoding="utf-8") as f:
            return f.read().strip().encode()
    except Exception:
        return b""

def tracker_secret():
    return hmac.new(read_control_secret(), b"tracker-v1", hashlib.sha256).hexdigest().encode()

def sign_payload(payload):
    msg = json.dumps(payload, separators=(",", ":"), sort_keys=True).encode()
    return hmac.new(tracker_secret(), msg, hashlib.sha256).hexdigest()

def cleanup_nonces():
    cutoff = int(time.time()) - TRACKER_NONCE_TTL_SECONDS
    with nonce_lock:
        for k in [k for k, v in nonces.items() if v < cutoff]:
            nonces.pop(k, None)

def verify_wrapper(obj):
    cleanup_nonces()
    if not isinstance(obj, dict):
        return False
    sig = obj.get("signature", "")
    payload = {k: obj[k] for k in ("ts", "nonce", "batch_id", "events") if k in obj}
    if not all(k in payload for k in ("ts", "nonce", "batch_id", "events")):
        return False
    try:
        ts = int(payload["ts"])
    except Exception:
        return False
    if abs(int(time.time()) - ts) > TRACKER_TIME_WINDOW_SECONDS:
        return False
    if not isinstance(payload["events"], list) or len(payload["events"]) > TRACKER_MAX_BATCH_EVENTS:
        return False
    with nonce_lock:
        if payload["nonce"] in nonces:
            return False
        expected = sign_payload(payload)
        if not hmac.compare_digest(expected, sig):
            return False
        nonces[payload["nonce"]] = int(time.time())
    return True

def mask_ip(ip):
    try:
        addr = ipaddress.ip_address(ip)
        if addr.version == 4:
            parts = ip.split(".")
            return ".".join(parts[:3] + ["x"])
        return str(addr).rsplit(":", 1)[0] + ":x"
    except Exception:
        return "invalid"

def hash_ip(ip):
    digest = hmac.new(tracker_secret(), ip.encode(), hashlib.sha256).hexdigest()[:12]
    return f"ip:{digest}"

def format_source(ip, port, mode):
    ip = sanitize(ip, 64)
    port = int(port)
    if mode == "disabled":
        return None
    if mode == "masked":
        shown = mask_ip(ip)
    elif mode == "hashed":
        shown = hash_ip(ip)
    else:
        shown = ip
    return f"{shown}:{port}"

def rotate_file(path):
    try:
        max_bytes = TRACKER_LOG_MAX_MB * 1024 * 1024
        if not os.path.exists(path) or os.path.getsize(path) < max_bytes:
            return
        for i in range(TRACKER_LOG_KEEP_FILES - 1, 0, -1):
            src = f"{path}.{i}"
            dst = f"{path}.{i+1}"
            if os.path.exists(src):
                os.replace(src, dst)
        os.replace(path, f"{path}.1")
    except Exception:
        pass

def append_line(path, line):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    rotate_file(path)
    with open(path, "a", encoding="utf-8") as f:
        f.write(line + "\n")
    try:
        os.chmod(path, 0o600)
    except Exception:
        pass

def container_map():
    out = {}
    try:
        names = subprocess.check_output(["docker", "ps", "--format", "{{.Names}}"], text=True).splitlines()
        for name in names:
            inspect = subprocess.check_output(["docker", "inspect", name], text=True)
            data = json.loads(inspect)[0]
            nets = data.get("NetworkSettings", {}).get("Networks", {})
            if GAMES_NETWORK_NAME not in nets:
                continue
            exposed = data.get("Config", {}).get("ExposedPorts", {}) or {}
            bindings = data.get("HostConfig", {}).get("PortBindings", {}) or {}
            ports = data.get("NetworkSettings", {}).get("Ports", {}) or {}
            for source in (exposed, bindings, ports):
                for key, val in source.items():
                    try:
                        out[int(key.split("/")[0])] = name
                    except Exception:
                        pass
                    if isinstance(val, list):
                        for binding in val or []:
                            try:
                                out[int(binding.get("HostPort", ""))] = name
                            except Exception:
                                pass
    except Exception:
        pass
    return out

def render_event(event, scope, mode):
    if mode == "disabled":
        return None
    action = event.get("action", "")
    symbol = { "open": "[+]", "close": "[-]", "failed": "[?]" }.get(action, "[?]")
    proto = sanitize(event.get("protocol", "tcp"), 8)
    src = format_source(str(event.get("source_ip", "unknown")), int(event.get("source_port", 0)), mode)
    if src is None:
        return None
    src_field = f"{src:<21}"
    reason = sanitize(event.get("reason", ""), 20)
    port = int(event.get("destination_port") or event.get("public_port") or 0)
    if action == "failed":
        return f"{TRACKER_LOG_INDENT}{symbol} {scope} {src_field} -> {port}/{proto} {reason}".rstrip()
    name = sanitize(event.get("container_name", "unknown"), 48)
    return f"{TRACKER_LOG_INDENT}{symbol} {scope} {src_field} -> {name}:{port}/{proto}"

def log_event(event, scope, mode):
    if mode == "disabled":
        return
    line = render_event(event, scope, mode)
    if not line:
        return
    print(line, flush=True)
    append_line(TRACKER_COMBINED_LOG, line)
    src_ip = sanitize(event.get("source_ip", "unknown"), 80).replace("/", "_")
    base = TRACKER_IN_DIR if scope == "PUB" else TRACKER_OUT_DIR
    append_line(os.path.join(base, f"{src_ip}.log"), line)
    try:
        with open(TRACKER_STATE_FILE, "w", encoding="utf-8") as f:
            json.dump({"last_event_at": utc_now(), "last_scope": scope}, f)
    except Exception:
        pass

def handle_remote_event(event):
    if not isinstance(event, dict):
        return
    proto = str(event.get("protocol", "")).lower()
    if proto not in ("tcp", "udp"):
        return
    action = event.get("action", "")
    if action not in ("open", "close", "failed"):
        return
    try:
        ipaddress.ip_address(str(event.get("source_ip", "")))
        int(event.get("source_port", 0))
        if event.get("destination_port") is not None:
            int(event.get("destination_port"))
    except Exception:
        return
    if action != "failed":
        port = int(event.get("destination_port") or event.get("public_port"))
        event["container_name"] = container_map().get(port, "unknown")
    log_event(event, "PUB", PUBLIC_TRACKER_LOG_MODE)

def remote_event_server():
    if not TRACKER_ENABLED:
        return
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind((TRACKER_EVENT_LISTEN_IP, TRACKER_EVENT_LISTEN_PORT))
        s.listen(32)
        print(f"[+] tracker: receiver started on {TRACKER_EVENT_LISTEN_IP}:{TRACKER_EVENT_LISTEN_PORT}", flush=True)
        while True:
            conn, addr = s.accept()
            with conn:
                if addr[0] != SERVER_WG_IP:
                    continue
                data = b""
                while len(data) <= TRACKER_MAX_BODY_BYTES:
                    chunk = conn.recv(65535)
                    if not chunk:
                        break
                    data += chunk
                if not data or len(data) > TRACKER_MAX_BODY_BYTES:
                    continue
                try:
                    obj = json.loads(data.decode("utf-8"))
                    if not verify_wrapper(obj):
                        continue
                    for event in obj.get("events", []):
                        handle_remote_event(event)
                except Exception:
                    continue

def parse_conntrack_tuples(parts):
    tuples = []
    current = {}
    for token in parts:
        if "=" in token:
            k, v = token.split("=", 1)
            if k == "src" and "src" in current:
                tuples.append(current)
                current = {}
            current[k] = v
    if current:
        tuples.append(current)
    return tuples

def in_subnet(ip, subnet):
    try:
        return ipaddress.ip_address(ip) in subnet
    except Exception:
        return False

def inbound_line_event(src, sport, container_port, proto, action):
    return {
        "action": action,
        "protocol": proto,
        "source_ip": src,
        "source_port": int(sport),
        "destination_port": int(container_port),
        "container_name": container_map().get(int(container_port), "unknown")
    }

def lan_tracker_loop():
    if not LAN_TRACKER_ENABLED:
        return
    print("[+] tracker: LAN watcher started", flush=True)
    p = subprocess.Popen(["conntrack", "-E", "-o", "extended"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1)
    for raw in p.stdout:
        line = raw.strip()
        if not line:
            continue
        try:
            parts = line.split()
            if len(parts) < 4:
                continue
            event = parts[0]
            if event not in ("[NEW]", "[UPDATE]", "[DESTROY]"):
                continue
            proto = parts[3].lower()
            if proto not in ("tcp", "udp"):
                continue
            tuples = parse_conntrack_tuples(parts)
            if not tuples:
                continue
            original = tuples[0]
            reply = tuples[1] if len(tuples) > 1 else {}
            src = original.get("src")
            dst = original.get("dst")
            sport = original.get("sport")
            dport = original.get("dport")
            translated_ip = reply.get("src")
            translated_port = reply.get("sport")
            if not all([src, dst, sport, dport, translated_ip, translated_port]):
                continue
            if not in_subnet(src, LAN_SUBNET):
                continue
            if not in_subnet(translated_ip, GAMES_SUBNET):
                continue
            key = (proto, src, sport, dst, dport)
            if event == "[NEW]":
                with flow_lock:
                    lan_flows[key] = {"opened": False, "src": src, "sport": sport, "container_port": int(translated_port), "proto": proto}
            elif event == "[UPDATE]":
                with flow_lock:
                    flow = lan_flows.get(key)
                    if not flow or flow["opened"]:
                        continue
                    flow["opened"] = True
                    ev = inbound_line_event(flow["src"], flow["sport"], flow["container_port"], flow["proto"], "open")
                log_event(ev, "LAN", LAN_TRACKER_LOG_MODE)
            elif event == "[DESTROY]":
                with flow_lock:
                    flow = lan_flows.pop(key, None)
                if flow and flow["opened"]:
                    ev = inbound_line_event(flow["src"], flow["sport"], flow["container_port"], flow["proto"], "close")
                    log_event(ev, "LAN", LAN_TRACKER_LOG_MODE)
        except Exception:
            continue

if __name__ == "__main__":
    t = threading.Thread(target=remote_event_server, daemon=True)
    t.start()
    lan_tracker_loop()
PYEOF
  chmod +x /usr/local/bin/tracker.py
}

start_tracker() {
  [ "$TRACKER_ENABLED" = "true" ] || [ "$LAN_TRACKER_ENABLED" = "true" ] || return 0
  write_tracker_py
  export TRACKER_ENABLED LAN_TRACKER_ENABLED TRACKER_EVENT_LISTEN_IP TRACKER_EVENT_LISTEN_PORT
  export TRACKER_MAX_BODY_BYTES TRACKER_MAX_BATCH_EVENTS TRACKER_TIME_WINDOW_SECONDS TRACKER_NONCE_TTL_SECONDS
  export TRACKER_LOG_INDENT PUBLIC_TRACKER_LOG_MODE LAN_TRACKER_LOG_MODE TRACKER_IN_DIR TRACKER_OUT_DIR TRACKER_COMBINED_LOG TRACKER_STATE_FILE
  export TRACKER_LOG_MAX_MB TRACKER_LOG_KEEP_FILES CONTROL_SECRET_FILE GAMES_NETWORK_NAME LAN_SUBNET_CIDR GAMES_SUBNET_CIDR SERVER_WG_IP WG_CLIENT_IP
  python3 /usr/local/bin/tracker.py &
  echo "$!" > "${STATE_DIR}/tracker.pid"
  sleep 1
  if kill -0 "$(cat "${STATE_DIR}/tracker.pid")" 2>/dev/null; then
    pass "tracker: started"
  else
    warn "tracker: failed to start"
  fi
}

start_event_reconcile_watcher() {
  [ "$EVENT_RECONCILE" = "true" ] || return 0
  phase "publish: starting local docker event watcher"
  (
    trap - EXIT SIGTERM SIGINT
    docker events --format '{{json .}}' 2>/dev/null | while read -r line; do
      [ -n "$line" ] || continue
      type="$(printf '%s' "$line" | jq -r '.Type // empty')"
      action="$(printf '%s' "$line" | jq -r '.Action // empty')"
      case "$type:$action" in
        container:create|container:start|container:die|container:stop|container:kill|container:oom|container:destroy|container:restart|network:connect|network:disconnect|network:destroy)
          sleep 2
          push_updates_if_changed || true
          ;;
      esac
    done
  ) &
  echo "$!" > "${STATE_DIR}/docker-events.pid"
  pass "publish: local docker event watcher started"
}

start_interval_reconcile_loop() {
  [ "$RECONCILE_SECONDS" != "0" ] || return 0
  phase "publish: starting interval reconcile loop"
  (
    trap - EXIT SIGTERM SIGINT
    while true; do
      sleep "$RECONCILE_SECONDS"
      push_updates_if_changed || true
    done
  ) &
  echo "$!" > "${STATE_DIR}/reconcile-loop.pid"
}



fetch_linode_debug_logs() {
  mkdir -p "${LOG_DIR}/linode"
  local out="${LOG_DIR}/linode/debug-logs.json"
  if api_request_kind control GET "$LINODE_TUNNEL_CONTROL_URL" "/debug-logs" "" "$out" >/dev/null 2>&1; then
    python3 -c 'import json,sys,pathlib; src=pathlib.Path(sys.argv[1]); dst=pathlib.Path(sys.argv[2]); data=json.load(open(src)); [ (dst/name).write_text(json.dumps(data.get(key,{}),separators=(",",":"))) for name,key in [(pathlib.Path("startup-preflight.json"),"startup_preflight"),(pathlib.Path("watchdog-state.json"),"watchdog_state"),(pathlib.Path("publish-state.json"),"publish_state"),(pathlib.Path("applied-publish-state.json"),"applied_publish_state"),(pathlib.Path("home-public-ip.json"),"home_public_ip"),(pathlib.Path("blocked-ips.json"),"blocked_ips")] ]; [ (dst/name).write_text(str(data.get(key,""))) for name,key in [(pathlib.Path("startup-preflight.log"),"startup_preflight_log"),(pathlib.Path("watchdog.log"),"watchdog_log"),(pathlib.Path("tracker-queue-tail.ndjson"),"tracker_queue_tail")] ]' "$out" "${LOG_DIR}/linode" 2>/dev/null || true
    chmod 600 "$out" "${LOG_DIR}/linode/"* 2>/dev/null || true
    pass "logs: fetched Linode debug logs"
    return 0
  fi
  warn "logs: failed to fetch Linode debug logs"
  return 1
}


start_linode_log_sync_watcher() {
  phase "logs: starting Linode debug log sync watcher"
  (
    trap - EXIT SIGTERM SIGINT
    while true; do
      sleep "$REMOTE_HEALTH_CHECK_SECONDS"
      fetch_linode_debug_logs >/dev/null 2>&1 || true
    done
  ) &
  echo "$!" > "${STATE_DIR}/linode-log-sync.pid"
}


write_home_log_snapshot() {
  mkdir -p "${LOG_DIR}/home"
  for f in \
    "$HOME_STATUS_FILE" \
    "$LINODE_PUBLISH_STATE_FILE" \
    "$DESIRED_MAPPINGS_FILE" \
    "$SECRET_ROTATION_STATE_FILE" \
    "$RECOVERY_ROTATION_STATE_FILE"; do
    [ -f "$f" ] && cp -p "$f" "${LOG_DIR}/home/" 2>/dev/null || true
  done
  chmod 600 "${LOG_DIR}/home/"* 2>/dev/null || true
}

run_startup_preflight() {
  [ "$STARTUP_PREFLIGHT_ENABLED" = "true" ] || return 0
  local out="${STATE_DIR}/startup-preflight.json"
  local logf="${LOG_DIR}/startup-preflight.log"
  local pass=0 warn_count=0 fail=0
  local tests_file="${TMP_DIR}/startup-preflight-tests.ndjson"

  : > "$logf"
  : > "$tests_file"
  chmod 600 "$logf" "$tests_file" 2>/dev/null || true

  pf_log() { printf '%s\n' "$*" | tee -a "$logf"; }
  add_test() {
    local status="$1"
    local name="$2"
    local detail="${3:-}"
    case "$status" in
      PASS) pass=$((pass + 1));;
      WARN) warn_count=$((warn_count + 1));;
      FAIL) fail=$((fail + 1));;
    esac
    pf_log "[$status] TEST: $name${detail:+ :: }$detail"
    python3 -c 'import json,sys; print(json.dumps({"status":sys.argv[1],"name":sys.argv[2],"detail":sys.argv[3]},separators=(",",":")))' "$status" "$name" "$detail" >> "$tests_file"
  }
  pf_pass() { add_test PASS "$1" "${2:-}"; }
  pf_warn() { add_test WARN "$1" "${2:-}"; }
  pf_fail() { add_test FAIL "$1" "${2:-}"; }

  pf_log "[!!!] TEST: Home startup preflight beginning"
  write_home_log_snapshot || true
  fetch_linode_debug_logs || true

  ip link show wg0 >/dev/null 2>&1 && pf_pass "wg0 exists" || pf_fail "wg0 exists"
  wg show wg0 >/dev/null 2>&1 && pf_pass "wg show wg0" || pf_fail "wg show wg0"
  ip addr show wg0 2>/dev/null | grep -q "$WG_CLIENT_IP/" && pf_pass "wg0 address" "$WG_CLIENT_IP" || pf_fail "wg0 address" "missing $WG_CLIENT_IP"
  ping -c 3 -W 2 "$SERVER_WG_IP" >/dev/null 2>&1 && pf_pass "can ping Linode WG IP" || pf_fail "can ping Linode WG IP"
  curl -kfsS --connect-timeout 5 --max-time 10 "${LINODE_TUNNEL_CONTROL_URL}/health" -o "${TMP_DIR}/home-preflight-health.json" 2>/dev/null && pf_pass "tunnel health endpoint" || pf_fail "tunnel health endpoint"
  curl -kfsS --connect-timeout 5 --max-time 10 "${LINODE_BOOTSTRAP_URL}/health" -o "${TMP_DIR}/home-preflight-public-health.json" 2>/dev/null && pf_pass "public bootstrap health endpoint" || pf_warn "public bootstrap health endpoint"

  if [ -f "${TMP_DIR}/home-preflight-health.json" ]; then
    python3 -c 'import json,sys; src,dst=sys.argv[1],sys.argv[2]; data=json.load(open(src)); linode=data.get("linode_startup_preflight",{}); open(dst,"w").write(json.dumps(linode,separators=(",",":")))' "${TMP_DIR}/home-preflight-health.json" "$LOG_DIR/linode-startup-preflight.json" 2>/dev/null || true
    chmod 600 "$LOG_DIR/linode-startup-preflight.json" 2>/dev/null || true
    linode_status="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("status","missing"))' "$LOG_DIR/linode-startup-preflight.json" 2>/dev/null || echo missing)"
    if [ "$linode_status" = "green" ]; then
      pf_pass "Linode integrated startup preflight" "green"
    elif [ "$linode_status" = "missing" ] || [ -z "$linode_status" ]; then
      pf_warn "Linode integrated startup preflight" "missing from health payload"
    else
      pf_fail "Linode integrated startup preflight" "status=$linode_status"
    fi
  else
    pf_warn "Linode integrated startup preflight" "unable to fetch tunnel health payload"
  fi

  [ -s "$CONTROL_SECRET_FILE" ] && [ -s "$RECOVERY_SECRET_FILE" ] && pf_pass "secret files present" || pf_fail "secret files present"
  if [ -f "$LINODE_PUBLISH_STATE_FILE" ] && jq -e '(.status == "ok") or (.mappings | type == "array")' "$LINODE_PUBLISH_STATE_FILE" >/dev/null 2>&1; then pf_pass "linode publish state ok"; else pf_fail "linode publish state ok"; fi
  [ -f "$HOME_STATUS_FILE" ] && grep -q '"state": "healthy"' "$HOME_STATUS_FILE" && pf_pass "home status healthy" || pf_fail "home status healthy"
  docker network inspect "$GAMES_NETWORK_NAME" >/dev/null 2>&1 && pf_pass "docker network exists" "$GAMES_NETWORK_NAME" || pf_fail "docker network exists" "$GAMES_NETWORK_NAME"
  ss -lntp 2>/dev/null | grep -q "$WG_CLIENT_IP:$TRACKER_EVENT_LISTEN_PORT" && pf_pass "tracker receiver listening" "$WG_CLIENT_IP:$TRACKER_EVENT_LISTEN_PORT" || pf_warn "tracker receiver listening" "$WG_CLIENT_IP:$TRACKER_EVENT_LISTEN_PORT"

  if [ -f "$DESIRED_MAPPINGS_FILE" ] && jq -e 'type == "array"' "$DESIRED_MAPPINGS_FILE" >/dev/null 2>&1; then
    pf_pass "desired mappings file"
  else
    pf_warn "desired mappings file" "missing or invalid"
  fi

  python3 -c 'import json,sys,time; path=sys.argv[1]; p=int(sys.argv[2]); w=int(sys.argv[3]); f=int(sys.argv[4]); tests=[json.loads(x) for x in open(sys.argv[5]) if x.strip()]; data={"status":"green" if f==0 else "red","pass":p,"warn":w,"fail":f,"tests":tests,"failed_tests":[t for t in tests if t.get("status")=="FAIL"],"warn_tests":[t for t in tests if t.get("status")=="WARN"],"updated_at":int(time.time()),"updated_at_iso":time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}; open(path,"w").write(json.dumps(data,separators=(",",":")))' "$out" "$pass" "$warn_count" "$fail" "$tests_file"
  chmod 600 "$out" 2>/dev/null || true
  pf_log "[!!!] TEST: $pass PASS $warn_count WARN $fail FAIL"

  if [ "$fail" -eq 0 ]; then
    pf_log "[!!!] TEST: GREEN_LIGHT=YES"
    pass "startup preflight GREEN pass=$pass warn=$warn_count fail=$fail"
    return 0
  fi

  pf_log "[!!!] TEST: FAILED TESTS:"
  python3 -c 'import json,sys; data=json.load(open(sys.argv[1])); [print("[!!!] TEST FAIL: %s :: %s" % (t.get("name"), t.get("detail",""))) for t in data.get("failed_tests", [])]' "$out" | tee -a "$logf" || echo "[!!!] TEST FAIL: unable to read failed tests" | tee -a "$logf"
  pf_log "[!!!] TEST: GREEN_LIGHT=NO"
  warn "startup preflight RED pass=$pass warn=$warn_count fail=$fail"
  return 1
}

start_remote_health_watcher() {
  [ "$REMOTE_HEALTH_CHECK_SECONDS" != "0" ] || return 0
  phase "recovery: starting remote health watcher"
  (
    trap - EXIT SIGTERM SIGINT
    last_state="unknown"
    fail_count=0
    while true; do
      if linode_health_available; then
        fail_count=0
        if [ "$last_state" = "down" ]; then
          pass "Linode server is back online"
        elif [ "$last_state" = "unknown" ]; then
          pass "Linode server is online"
        fi
        last_state="up"
      else
        fail_count=$((fail_count + 1))
        if [ "$last_state" = "up" ] || [ "$last_state" = "unknown" ]; then
          downmsg "Linode health check failed count=$fail_count/$REMOTE_FAILURE_THRESHOLD"
        else
          warn "Linode still unavailable count=$fail_count/$REMOTE_FAILURE_THRESHOLD"
        fi
        if [ "$fail_count" -ge "$REMOTE_FAILURE_THRESHOLD" ]; then
          downmsg "Linode server is DOWN"
          last_state="down"
        fi
      fi
      sleep "$REMOTE_HEALTH_CHECK_SECONDS"
    done
  ) &
  echo "$!" > "${STATE_DIR}/health-checker.pid"
}

start_remote_recovery_checker() {
  [ "$REMOTE_RECOVERY_CHECK_SECONDS" != "0" ] || return 0
  phase "recovery: starting remote recovery checker"
  (
    trap - EXIT SIGTERM SIGINT
    fail_count=0
    while true; do
      sleep "$REMOTE_RECOVERY_CHECK_SECONDS"

      rotate_control_secret_if_due || true

      if api_request_kind control GET "$LINODE_TUNNEL_CONTROL_URL" "/publish-state" "" "${TMP_DIR}/periodic-publish-state.json" 2>/dev/null; then
        fail_count=0
        continue
      fi

      fail_count=$((fail_count + 1))
      warn "recovery: control path failed count=$fail_count/$REMOTE_FAILURE_THRESHOLD"

      if in_startup_grace; then
        warn "recovery: startup grace active; not recovering yet"
        continue
      fi

      if [ "$fail_count" -lt "$REMOTE_FAILURE_THRESHOLD" ]; then
        continue
      fi

      warn "recovery: threshold reached; attempting recovery"
      write_home_status "recovering" "control path failed"
      if wait_for_linode_health && recover_with_recovery_secret; then
        write_wg_config_from_ready "${TMP_DIR}/ready.json" || true
        bring_up_wg_and_test || true
        publish_desired_mappings || true
        rotate_recovery_secret_after_recovery || true
        RECOVERY_USED=0
        fail_count=0
      fi
    done
  ) &
  echo "$!" > "${STATE_DIR}/recovery-checker.pid"
}

main() {
  trap 'STOP_REASON=EXIT graceful_cleanup' EXIT
  trap 'STOP_REASON=SIGTERM graceful_cleanup' SIGTERM
  trap 'STOP_REASON=SIGINT graceful_cleanup' SIGINT

  ensure_packages
  ensure_dirs_and_files
  ensure_client_keypair

  phase "startup: preflight cleanup"
  cleanup_runtime_state

  wait_for_linode_health

  RECOVERY_USED=0
  until establish_control_state; do
    warn "startup: unable to establish control or recovery auth; retrying"
    write_home_status "auth_waiting"
    sleep "$BOOTSTRAP_MAX_DELAY_SECONDS"
  done

  write_wg_config_from_ready "${TMP_DIR}/ready.json"

  phase "stage: bringing up wg0"
  until bring_up_wg_and_test; do
    warn "stage: wg0 failed; attempting recovery and retrying"
    write_home_status "wg_recovering"
    recover_with_recovery_secret || true
    write_wg_config_from_ready "${TMP_DIR}/ready.json" || true
    sleep 10
  done
  pass "stage: wg0 tunnel verified"

  ensure_network || true
  ensure_chains
  publish_desired_mappings
  start_tracker
  rotate_recovery_secret_after_recovery || true
  RECOVERY_USED=0

  start_event_reconcile_watcher
  start_interval_reconcile_loop
  start_remote_health_watcher
  start_remote_recovery_checker
  start_linode_log_sync_watcher

  if run_startup_preflight; then
    pass "wireguard orchestrator healthy"
    echo "[!!!] Ready for {${GAMES_NETWORK_NAME}}"
  else
    warn "wireguard orchestrator started but startup preflight is not green"
    echo "[!!!] Not ready yet; see ${STATE_DIR}/startup-preflight.json and ${LOG_DIR}/startup-preflight.log"
  fi

  while true; do
    sleep 3600 &
    wait $!
  done
}

main
