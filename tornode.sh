#!/usr/bin/env bash
#
# tornode.sh — manage SSH-over-Tor "nodes" (Tor Hidden Services mapped to the
#              local SSHD), connect to them, and measure their performance.
#
# A "TOR Node" here is a Tor v3 Onion (Hidden) Service whose virtual port is
# forwarded to the local sshd, so this machine's shell becomes reachable over
# Tor at a self-authenticating <56chars>.onion address — no public port, no
# inbound firewall hole.
#
# Subcommands:
#   deploy    Create/enable an onion service that exposes local SSHD over Tor
#   connect   Open a shell to a node (this or another host) over the Tor tunnel
#   services  List ALL Tor hidden services configured on this machine
#   nodes     List the SSHD tunnels created by this tool and their status
#   perf      Measure connection performance to a node over Tor
#   remove    Tear down a node created by this tool
#
# Requires: tor, openssh-server (sshd). Optional: torsocks (preferred for
# connect/perf), netcat-openbsd (fallback).
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration (override via environment)
# ---------------------------------------------------------------------------
# NOTE: must live under /var/lib/tor — the Debian/Kali tor@default.service runs
# with a systemd sandbox (ProtectSystem=strict, ReadWritePaths=/var/lib/tor),
# so HiddenServiceDir anywhere else is read-only to Tor and key generation fails.
STATE_DIR="${TORNODE_STATE_DIR:-/var/lib/tor/tornode}"
SERVICES_DIR="$STATE_DIR/services"
TORRC_D="${TORNODE_TORRC_D:-/etc/tor/torrc.d}"
MANAGED_CONF="$TORRC_D/tornode.conf"
MAIN_TORRC="${TORNODE_TORRC:-/etc/tor/torrc}"
SOCKS_ADDR="${TORNODE_SOCKS:-127.0.0.1:9050}"

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
  C_BLU=$'\033[34m'; C_DIM=$'\033[2m'; C_BLD=$'\033[1m'; C_RST=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_DIM=""; C_BLD=""; C_RST=""
fi

log()  { printf '%s\n' "$*" >&2; }
info() { printf '%s[*]%s %s\n' "$C_BLU" "$C_RST" "$*" >&2; }
ok()   { printf '%s[+]%s %s\n' "$C_GRN" "$C_RST" "$*" >&2; }
warn() { printf '%s[!]%s %s\n' "$C_YEL" "$C_RST" "$*" >&2; }
die()  { printf '%s[x]%s %s\n' "$C_RED" "$C_RST" "$*" >&2; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

# Run privileged commands via sudo only when we are not already root.
SUDO=""
if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  if have sudo; then SUDO="sudo"; else SUDO=""; fi
fi
priv() {
  if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    "$@"
  elif [[ -n "$SUDO" ]]; then
    sudo "$@"
  else
    die "This action needs root and 'sudo' was not found. Re-run as root."
  fi
}

# The unprivileged user Tor runs as (owner required for HiddenServiceDir).
detect_tor_user() {
  local u
  for u in debian-tor tor _tor; do
    if id "$u" >/dev/null 2>&1; then printf '%s' "$u"; return 0; fi
  done
  printf 'debian-tor'   # sensible default on Debian/Kali
}

# True if a tor daemon appears to be running.
tor_running() {
  systemctl is-active --quiet tor 2>/dev/null && return 0
  systemctl is-active --quiet tor@default 2>/dev/null && return 0
  pgrep -x tor >/dev/null 2>&1
}

restart_tor() {
  info "Restarting Tor to apply configuration ..."
  if have systemctl; then
    priv systemctl restart tor@default 2>/dev/null \
      || priv systemctl restart tor 2>/dev/null \
      || priv service tor restart
  else
    priv service tor restart
  fi
}

# ---------------------------------------------------------------------------
# Config parsing
# ---------------------------------------------------------------------------
# All config files Tor actually reads (main torrc + our managed drop-in dir).
_config_files() {
  [[ -f "$MAIN_TORRC" ]] && printf '%s\n' "$MAIN_TORRC"
  if [[ -d "$TORRC_D" ]]; then
    find "$TORRC_D" -maxdepth 1 -type f -name '*.conf' 2>/dev/null | sort
  fi
}

# Emit "dir<TAB>onion<TAB>port,port,..." for every HiddenServiceDir found.
# Reading torrc / hostname files needs root, so this runs under priv().
parse_all_hidden_services() {
  local files; files=$(_config_files) || true
  [[ -z "$files" ]] && return 0
  # shellcheck disable=SC2016
  priv bash -s -- "$@" <<'PARSE' "$files"
    files="$1"
    curdir=""; ports=""
    flush() {
      [[ -z "$curdir" ]] && return
      local onion="(not published)"
      [[ -r "$curdir/hostname" ]] && onion=$(tr -d '\r\n' < "$curdir/hostname")
      printf '%s\t%s\t%s\n' "$curdir" "$onion" "${ports#,}"
    }
    while IFS= read -r f; do
      [[ -f "$f" ]] || continue
      while IFS= read -r line; do
        line="${line%%#*}"                       # strip comments
        line="${line#"${line%%[![:space:]]*}"}"  # ltrim
        [[ -z "$line" ]] && continue
        case "$line" in
          HiddenServiceDir*|hiddenservicedir*)
            flush
            curdir=$(awk '{print $2}' <<<"$line"); ports=""
            ;;
          HiddenServicePort*|hiddenserviceport*)
            p=$(awk '{print $2" -> "$3}' <<<"$line")
            ports="$ports, $p"
            ;;
        esac
      done < "$f"
    done <<<"$files"
    flush
PARSE
}

# Emit the tornode-managed nodes as "name<TAB>dir<TAB>onionport<TAB>target".
parse_managed_nodes() {
  [[ -f "$MANAGED_CONF" ]] || return 0
  priv awk '
    /^### tornode BEGIN /{ name=$4; dir=""; op=""; tgt=""; next }
    /^HiddenServiceDir/  { dir=$2; next }
    /^HiddenServicePort/ { op=$2; tgt=$3; next }
    /^### tornode END /  { printf "%s\t%s\t%s\t%s\n", name, dir, op, tgt }
  ' "$MANAGED_CONF"
}

node_dir()   { printf '%s/%s' "$SERVICES_DIR" "$1"; }
node_onion() {
  local d; d=$(node_dir "$1")
  if priv test -r "$d/hostname"; then priv cat "$d/hostname" | tr -d '\r\n'; fi
}

# Resolve a node name OR a literal *.onion address to an onion hostname.
resolve_target() {
  local arg="$1"
  if [[ "$arg" == *.onion ]]; then printf '%s' "$arg"; return 0; fi
  local o; o=$(node_onion "$arg" || true)
  [[ -n "$o" ]] || die "Unknown node '$arg' and not a .onion address. Try: $0 nodes"
  printf '%s' "$o"
}

# ---------------------------------------------------------------------------
# Tor transport for connect / perf (prefer torsocks, fall back to netcat SOCKS)
# ---------------------------------------------------------------------------
# Time a single TCP connect to host:port over Tor. Prints latency in ms on
# success (exit 0), nothing on failure (exit 1).
timed_connect() {
  local host="$1" port="$2" timeout="${3:-15}" t0 t1
  t0=$(date +%s%3N)
  if have torsocks; then
    torsocks bash -c "exec 3<>/dev/tcp/$host/$port" >/dev/null 2>&1 || return 1
  elif have nc; then
    nc -X 5 -x "$SOCKS_ADDR" -w "$timeout" -z "$host" "$port" >/dev/null 2>&1 || return 1
  else
    die "Need 'torsocks' or 'nc' (netcat-openbsd) to reach Tor. Install one."
  fi
  t1=$(date +%s%3N)
  printf '%s' "$(( t1 - t0 ))"
}

# ---------------------------------------------------------------------------
# Subcommand: deploy
# ---------------------------------------------------------------------------
cmd_deploy() {
  local name="node-$(hostname -s 2>/dev/null || echo local)"
  local onion_port=22 local_port=22
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -n|--name)       name="$2"; shift 2;;
      --onion-port)    onion_port="$2"; shift 2;;
      -p|--local-port) local_port="$2"; shift 2;;
      -h|--help) echo "Usage: $0 deploy [-n NAME] [--onion-port P] [-p LOCAL_SSH_PORT]"; return 0;;
      *) die "deploy: unknown argument '$1'";;
    esac
  done
  [[ "$name" =~ ^[A-Za-z0-9_.-]+$ ]] || die "Invalid node name '$name' (use [A-Za-z0-9_.-])."

  have tor || die "Tor is not installed. Install it: sudo apt install tor"
  if ! systemctl is-active --quiet ssh 2>/dev/null \
     && ! systemctl is-active --quiet sshd 2>/dev/null \
     && ! pgrep -x sshd >/dev/null 2>&1; then
    warn "sshd does not appear to be running. Install/start it:"
    warn "    sudo apt install openssh-server && sudo systemctl enable --now ssh"
  fi

  local tor_user dir; tor_user=$(detect_tor_user); dir=$(node_dir "$name")

  info "Deploying node '$name' (onion :$onion_port -> 127.0.0.1:$local_port)"

  # 1) HiddenServiceDir must exist, owned by the tor user, mode 0700.
  priv mkdir -p "$dir"
  priv chown "$tor_user:$tor_user" "$dir"
  priv chmod 700 "$dir"

  # 2) Ensure the managed drop-in exists and is included by the main torrc.
  priv mkdir -p "$TORRC_D"
  priv touch "$MANAGED_CONF"
  if ! priv grep -qF "$MANAGED_CONF" "$MAIN_TORRC" 2>/dev/null; then
    info "Adding '%include $MANAGED_CONF' to $MAIN_TORRC"
    printf '\n%%include %s\n' "$MANAGED_CONF" | priv tee -a "$MAIN_TORRC" >/dev/null
  fi

  # 3) Add the service block (idempotent).
  if priv grep -qF "### tornode BEGIN $name" "$MANAGED_CONF" 2>/dev/null; then
    warn "A node named '$name' is already configured; leaving it as is."
  else
    {
      printf '### tornode BEGIN %s\n' "$name"
      printf 'HiddenServiceDir %s\n' "$dir"
      printf 'HiddenServicePort %s 127.0.0.1:%s\n' "$onion_port" "$local_port"
      printf '### tornode END %s\n' "$name"
    } | priv tee -a "$MANAGED_CONF" >/dev/null
  fi

  # 4) Apply and wait for the onion hostname to be generated.
  restart_tor
  info "Waiting for onion address to be published ..."
  local i onion=""
  for i in $(seq 1 30); do
    if priv test -f "$dir/hostname"; then onion=$(node_onion "$name"); break; fi
    sleep 1
  done
  [[ -n "$onion" ]] || die "Onion address was not generated. Check: journalctl -u tor"

  ok "Node '$name' is live."
  printf '\n  %sOnion:%s   %s\n' "$C_BLD" "$C_RST" "$onion"
  printf '  %sConnect:%s %s connect %s --user %s\n\n' \
         "$C_BLD" "$C_RST" "$0" "$name" "$(whoami)"
  printf '  From any Tor-enabled host:\n    torsocks ssh -p %s %s@%s\n\n' \
         "$onion_port" "$(whoami)" "$onion"
}

# ---------------------------------------------------------------------------
# Subcommand: connect
# ---------------------------------------------------------------------------
cmd_connect() {
  local target="" user="$(whoami)" port=22
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -u|--user) user="$2"; shift 2;;
      -p|--port) port="$2"; shift 2;;
      -h|--help) echo "Usage: $0 connect <name|onion> [-u USER] [-p PORT]"; return 0;;
      -*) die "connect: unknown option '$1'";;
      *) target="$1"; shift;;
    esac
  done
  [[ -n "$target" ]] || die "Usage: $0 connect <name|onion> [-u USER] [-p PORT]"
  tor_running || warn "Tor does not appear to be running locally; connection may fail."

  local onion; onion=$(resolve_target "$target")
  info "Connecting to ${user}@${onion}:${port} over Tor ..."

  if have torsocks; then
    exec torsocks ssh -p "$port" "${user}@${onion}"
  elif have nc; then
    exec ssh -o "ProxyCommand=nc -X 5 -x $SOCKS_ADDR %h %p" -p "$port" "${user}@${onion}"
  else
    die "Need 'torsocks' or 'nc' (netcat-openbsd) to tunnel SSH over Tor."
  fi
}

# ---------------------------------------------------------------------------
# Subcommand: services  (ALL hidden services on this machine)
# ---------------------------------------------------------------------------
cmd_services() {
  info "Hidden services configured on this machine:"
  local any=0
  while IFS=$'\t' read -r dir onion ports; do
    any=1
    printf '\n  %s%s%s\n' "$C_BLD" "$onion" "$C_RST"
    printf '    dir:   %s\n' "$dir"
    printf '    ports: %s\n' "${ports:-none}"
  done < <(parse_all_hidden_services)
  [[ "$any" -eq 1 ]] || log "  (none found in $MAIN_TORRC or $TORRC_D)"
  echo
}

# ---------------------------------------------------------------------------
# Subcommand: nodes  (tornode-managed SSHD tunnels + status)
# ---------------------------------------------------------------------------
cmd_nodes() {
  local tor_up="down"; tor_running && tor_up="up"
  printf 'Tor daemon: %s%s%s\n\n' \
    "$([[ $tor_up == up ]] && echo "$C_GRN" || echo "$C_RED")" "$tor_up" "$C_RST"
  printf '%-16s %-14s %-9s %s\n' "NAME" "STATUS" "PORT" "ONION"
  printf '%-16s %-14s %-9s %s\n' "----" "------" "----" "-----"

  local any=0
  while IFS=$'\t' read -r name dir onion_port target; do
    any=1
    local onion status="ok" listen_port="${target##*:}"
    onion=$(node_onion "$name" || true)

    if [[ -z "$onion" ]]; then
      status="no-onion"
    elif ! tor_running; then
      status="tor-down"
    elif ! ss -ltnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${listen_port}\$"; then
      status="sshd?"     # onion published but nothing listening on the target port
    fi

    local color="$C_GRN"
    [[ "$status" != "ok" ]] && color="$C_YEL"
    printf '%-16s %s%-14s%s %-9s %s\n' \
      "$name" "$color" "$status" "$C_RST" "$onion_port" "${onion:-(not published)}"
  done < <(parse_managed_nodes)

  [[ "$any" -eq 1 ]] || printf '%s(no nodes deployed with this tool yet — run: %s deploy)%s\n' \
                          "$C_DIM" "$0" "$C_RST"
}

# ---------------------------------------------------------------------------
# Subcommand: perf
# ---------------------------------------------------------------------------
cmd_perf() {
  local target="" count=5 port=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -c|--count) count="$2"; shift 2;;
      -p|--port)  port="$2"; shift 2;;
      -h|--help)  echo "Usage: $0 perf <name|onion> [-c COUNT] [-p PORT]"; return 0;;
      -*) die "perf: unknown option '$1'";;
      *) target="$1"; shift;;
    esac
  done
  [[ -n "$target" ]] || die "Usage: $0 perf <name|onion> [-c COUNT] [-p PORT]"
  tor_running || die "Tor does not appear to be running locally."

  local onion; onion=$(resolve_target "$target")
  # Default port: the node's configured onion port if known, else 22.
  if [[ -z "$port" ]]; then
    port=$(parse_managed_nodes | awk -F'\t' -v n="$target" '$1==n{print $3}')
    [[ -n "$port" ]] || port=22
  fi

  info "Probing $onion:$port over Tor ($count attempts) ..."
  local i ok_n=0 sum=0 min=999999 max=0 ms
  for i in $(seq 1 "$count"); do
    if ms=$(timed_connect "$onion" "$port"); then
      ok_n=$((ok_n + 1)); sum=$((sum + ms))
      (( ms < min )) && min=$ms
      (( ms > max )) && max=$ms
      printf '  attempt %d: %s%d ms%s\n' "$i" "$C_GRN" "$ms" "$C_RST"
    else
      printf '  attempt %d: %sFAILED%s\n' "$i" "$C_RED" "$C_RST"
    fi
  done

  echo
  if [[ "$ok_n" -eq 0 ]]; then
    die "0/$count connections succeeded — node unreachable over Tor."
  fi
  local avg=$(( sum / ok_n ))
  printf '  %sResults:%s %d/%d ok | min %d ms | avg %d ms | max %d ms\n' \
    "$C_BLD" "$C_RST" "$ok_n" "$count" "$min" "$avg" "$max"

  # Grab the SSH banner as a liveness/RTT sanity check.
  if have torsocks; then
    local banner
    banner=$(torsocks bash -c "exec 3<>/dev/tcp/$onion/$port; head -1 <&3" 2>/dev/null || true)
    [[ -n "$banner" ]] && printf '  %sBanner:%s  %s\n' "$C_BLD" "$C_RST" "$banner"
  fi
  echo
}

# ---------------------------------------------------------------------------
# Subcommand: remove
# ---------------------------------------------------------------------------
cmd_remove() {
  local name="${1:-}" purge=0
  [[ "$name" == "-h" || "$name" == "--help" ]] && { echo "Usage: $0 remove <name> [--purge]"; return 0; }
  [[ -n "$name" ]] || die "Usage: $0 remove <name> [--purge]"
  [[ "${2:-}" == "--purge" ]] && purge=1

  priv grep -qF "### tornode BEGIN $name" "$MANAGED_CONF" 2>/dev/null \
    || die "No tornode-managed node named '$name'."

  info "Removing node '$name' from $MANAGED_CONF"
  priv sed -i "/^### tornode BEGIN $name\$/,/^### tornode END $name\$/d" "$MANAGED_CONF"

  if [[ "$purge" -eq 1 ]]; then
    warn "Purging key material in $(node_dir "$name") — the .onion address will be lost."
    priv rm -rf -- "$(node_dir "$name")"
  else
    info "Keeping key material in $(node_dir "$name") (re-add later to reuse the same .onion)."
  fi
  restart_tor
  ok "Node '$name' removed."
}

# ---------------------------------------------------------------------------
# Usage / dispatch
# ---------------------------------------------------------------------------
usage() {
  cat >&2 <<EOF
${C_BLD}tornode.sh${C_RST} — SSH-over-Tor node manager

${C_BLD}USAGE${C_RST}
  $0 <command> [options]

${C_BLD}COMMANDS${C_RST}
  deploy   [-n NAME] [--onion-port P] [-p LOCAL_SSH_PORT]
             Expose the local SSHD as a Tor onion service (a "node").
  connect  <name|onion> [-u USER] [-p PORT]
             Open a shell to a node over the Tor tunnel.
  services   List every Tor hidden service configured on this machine.
  nodes      List the SSHD tunnels created by this tool and their status.
  perf     <name|onion> [-c COUNT] [-p PORT]
             Measure connection performance to a node over Tor.
  remove   <name> [--purge]
             Tear down a node created by this tool (--purge deletes its key).
  help       Show this help.

${C_BLD}ENVIRONMENT${C_RST}
  TORNODE_STATE_DIR (default $STATE_DIR)
  TORNODE_TORRC     (default $MAIN_TORRC)
  TORNODE_TORRC_D   (default $TORRC_D)
  TORNODE_SOCKS     (default $SOCKS_ADDR)

${C_BLD}EXAMPLES${C_RST}
  sudo $0 deploy -n node-8
  $0 nodes
  $0 perf node-8 -c 10
  $0 connect node-8 -u kali
EOF
}

main() {
  local cmd="${1:-help}"; shift || true
  case "$cmd" in
    deploy)          cmd_deploy "$@";;
    connect)         cmd_connect "$@";;
    services|list-hs) cmd_services "$@";;
    nodes|list|ls)   cmd_nodes "$@";;
    perf|ping)       cmd_perf "$@";;
    remove|rm)       cmd_remove "$@";;
    help|-h|--help)  usage;;
    *) usage; die "Unknown command '$cmd'";;
  esac
}

main "$@"
