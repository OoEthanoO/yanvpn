#!/usr/bin/env bash
# yanvpn macOS client installer. REALITY only: this project builds no
# WireGuard or AmneziaWG client for macOS.
#
#   sudo ./install.sh                # paste the vless:// link when asked
#   sudo ./install.sh mac/           # or take it from a client directory
#   sudo ./install.sh reality.url    # or from the link file alone
#   sudo ./install.sh --home-lan 192.168.1.0/24 mac/   # naming the home LAN
#
# The link is what 'vpnctl show <client> reality' prints on either server. A
# client directory also carries the server's sing-box version, so both ends run
# the same build; given only the link, this installs the latest release. It
# carries the server's LAN too (home-lan.txt), which the Mac then reaches
# through the tunnel while it's away from home; --home-lan names it otherwise.
# On that LAN itself the Mac tunnels nothing: the server is only reachable from
# inside the house by a round trip through the router, which a router may not
# survive (see with_home_lan).
#
# Written for /bin/bash 3.2, the bash a stock Mac runs under sudo.

set -euo pipefail

BOLD=$'\e[1m'; RED=$'\e[31m'; GRN=$'\e[32m'; YEL=$'\e[33m'; DIM=$'\e[2m'; RST=$'\e[0m'
say()  { printf '%s==>%s %s\n' "$BOLD" "$RST" "$*"; }
ok()   { printf '  %s✓%s %s\n' "$GRN" "$RST" "$*"; }
warn() { printf '  %s!%s %s\n' "$YEL" "$RST" "$*"; }
info() { printf '  %s·%s %s\n' "$DIM" "$RST" "$*"; }
die()  { printf '%s✗ %s%s\n' "$RED" "$*" "$RST" >&2; exit 1; }

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../common/reality-link.sh
source "$SCRIPT_DIR/../../common/reality-link.sh"

SB=/usr/local/bin/sing-box
CONF_DIR=/usr/local/etc/yanvpn
SB_CONF=$CONF_DIR/sing-box.json
LABEL=com.yanvpn.sing-box
PLIST=$CONF_DIR/$LABEL.plist
LOG=/var/log/yanvpn.log

# The Linux client's "modern" shape, with one change: the tun takes an IPv6
# address purely so that IPv6 is routed into it and refused, rather than
# leaking past an IPv4 tunnel on a dual-stack network.
#
# The tun's IPv6 address sits in the Teredo prefix (2001:0::/32) on purpose
# (2026-11-27). The home server has no IPv6, so IPv6 is routed in only to be
# refused. Chrome decides whether IPv6 exists by the source address it would
# use: link-local and Teredo count as "no IPv6", anything else (the old
# fdfe:... address included) as "yes". With "yes" it sent QUIC for claude.ai
# to the AAAA address, got nothing back and failed the page with
# ERR_QUIC_PROTOCOL_ERROR instead of trying IPv4.
#
# The remote resolver is TCP, as on Linux. Unlike Linux, UDP goes through the
# tunnel too (changed 2026-11-27): the outbound used to be TCP-only with a rule
# rejecting QUIC (UDP 443), meant to make browsers fall back to TCP at once.
# On macOS the rejection never reached the browser: the packets just vanished,
# and Chrome does not fall back for a site whose DNS HTTPS record advertises
# h3 (claude.ai does), so it failed with ERR_QUIC_PROTOCOL_ERROR and the
# Claude in Chrome extension could not sign in or connect. sing-box carries
# UDP over VLESS to a sing-box server fine, so QUIC now simply works.
#
# Also unchanged, deliberately: sing-box finds the server through the system
# resolver ("local"). It sends those queries itself, bound to the physical
# interface, so once 'yanvpn up' has pointed every service at 1.1.1.1 they go
# straight there rather than into its own tunnel. DNS-over-HTTPS looked sturdier
# and is exactly what a DNS-filtering network blocks: a school network that
# answered plain DNS to anyone reset every connection to 1.1.1.1:443,
# cloudflare-dns.com and dns.google, so the server could never be found.
#
# Tailscale (added 2026-11-25) runs beside the tunnel. Its own addresses stay
# out of the tun altogether (route_exclude_address), so traffic to other
# devices on the tailnet keeps using Tailscale's interface. Tailscale's own
# packets, WireGuard over UDP among them, go straight out by process: Vision
# cannot carry UDP, so tunnelled they would only fall back to Tailscale's
# slower relays, and it already encrypts everything itself.
emit_conf() {
  jq -n --arg host "$R_HOST" --argjson port "$R_PORT" --arg uuid "$R_UUID" \
        --arg sni "$R_SNI" --arg pbk "$R_PBK" --arg sid "$R_SID" \
        --argjson tailnet '["100.64.0.0/10","fd7a:115c:a1e0::/48"]' \
        --argjson tsprocs '["IPNExtension","Tailscale","tailscaled"]' '
  {
    log: { level: "warn", timestamp: true },
    dns: {
      servers: [
        { tag: "remote", type: "tcp", server: "1.1.1.1", detour: "proxy" },
        { tag: "local", type: "local" }
      ],
      final: "remote", strategy: "ipv4_only"
    },
    inbounds: [{
      type: "tun", tag: "tun-in",
      address: ["172.19.0.1/30", "2001:0:dcba:9876::1/126"],
      auto_route: true, strict_route: true, stack: "system",
      route_exclude_address: $tailnet
    }],
    outbounds: [{
      type: "vless", tag: "proxy",
      server: $host, server_port: $port, uuid: $uuid,
      flow: "xtls-rprx-vision",
      tls: {
        enabled: true, server_name: $sni,
        utls: { enabled: true, fingerprint: "chrome" },
        reality: { enabled: true, public_key: $pbk, short_id: $sid }
      }
    }, { type: "direct", tag: "direct" }],
    route: {
      rules: [
        { action: "sniff" },
        { process_name: $tsprocs, outbound: "direct" },
        { protocol: "dns", action: "hijack-dns" },
        { ip_is_private: true, outbound: "direct" },
        { ip_version: 6, action: "reject" }
      ],
      final: "proxy", auto_detect_interface: true,
      default_domain_resolver: "local"
    }
  }' | with_home_lan
}

# 'sing-box check' validates schema only; things like "detour to an empty
# direct outbound" are raised when the service graph is assembled at start.
# Run the config for real, with tun swapped for a throwaway socks listener so
# the routing table is never touched.
smoke_test() {
  local t out pid i first
  t=$(mktemp); out=$(mktemp)
  jq '.inbounds=[{"type":"socks","tag":"smoke","listen":"127.0.0.1","listen_port":11081}]' \
    "$1" >"$t" 2>/dev/null || { rm -f "$t" "$out"; return 1; }
  # Bounded by hand: macOS before 26 ships no timeout(1).
  "$SB" run -c "$t" >"$out" 2>&1 & pid=$!
  for ((i = 0; i < 10; i++)); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.5
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  first=$(head -2 "$out")
  rm -f "$t" "$out"
  [[ -z $first ]] && return 0
  printf '%s' "$first"; return 1
}

# The interesting part of a sing-box error, without its log prefix.
sb_error() { sed -E 's/^[^]]*\][[:space:]]*//' | head -1 | cut -c1-160; }

[[ $(uname -s) == Darwin ]] || die "This is the macOS client; on Linux use client/linux/install.sh."
[[ $EUID -eq 0 ]] || die "Run as root:  sudo $0 $*"
USAGE="Usage: sudo $0 [--home-lan <prefix>] [<client-directory> | <reality.url>]"
SRC=""; LAN=""
while (( $# )); do
  case $1 in
    --reality-only) ;;    # the only mode there is; accepted to match Linux
    --home-lan)     (( $# > 1 )) || die "$USAGE"; LAN=$2; shift ;;
    -h|--help)      printf '%s\n' "$USAGE"; exit 0 ;;
    # sudo logs its full command line, so a link given here is already on disk.
    vless://*)      die "Don't pass the link as an argument: sudo logs it. Run with no arguments and paste it when asked." ;;
    -*)             die "Unknown option: $1"$'\n'"$USAGE" ;;
    *)              [[ -z $SRC ]] || die "$USAGE"; SRC=${1%/} ;;
  esac
  shift
done

if [[ -z $SRC ]]; then
  # Hidden, because it is a credential and terminals get shared and recorded.
  [[ -t 0 ]] && printf 'Paste the REALITY link from the server (input is hidden): ' >&2
  link=""; IFS= read -rs link || true
  [[ -t 0 ]] && echo >&2
  parse_reality_url "$link" || die "That is not a usable REALITY link: ${REALITY_ERR}."
  unset link
elif [[ -f $SRC ]]; then
  parse_reality_url "$(head -n1 "$SRC")" || die "$SRC: ${REALITY_ERR}."
elif [[ -d $SRC ]]; then
  if [[ -r $SRC/reality.env ]]; then
    # shellcheck source=/dev/null
    source "$SRC/reality.env"
    reality_ok || die "$SRC/reality.env: ${REALITY_ERR}."
  elif [[ -r $SRC/reality.url ]]; then
    # A Windows server writes no reality.env: just the link, and its sing-box
    # version alongside so both ends can still run the same build.
    parse_reality_url "$(head -n1 "$SRC/reality.url")" || die "$SRC/reality.url: ${REALITY_ERR}."
    [[ -r $SRC/sing-box-version.txt ]] && R_SBVER=$(tr -d '[:space:]' <"$SRC/sing-box-version.txt")
    reality_ok || die "$SRC/sing-box-version.txt: ${REALITY_ERR}."
  else
    die "$SRC has no REALITY profile (reality.env or reality.url)."
  fi
else
  die "$SRC not found. Pass the client directory copied from the server, or its reality.url."
fi
# The home LAN: named on the command line, or by the server in the directory.
if [[ -z $LAN && -d $SRC && -r $SRC/home-lan.txt ]]; then
  LAN=$(head -n1 "$SRC/home-lan.txt" | tr -d '[:space:]')
fi
[[ -z $LAN ]] || lan_ok "$LAN" || die "The home LAN must be a private IPv4 prefix like 192.168.1.0/24, not '$LAN'."
R_LAN=$LAN

say "Installing yanvpn client (REALITY only)"
# macOS 15 and later ship /usr/bin/jq; everything else here is in the base system.
command -v jq >/dev/null || die "jq not found. macOS 15 and later include it; on older releases: brew install jq."
install -d -m 755 /usr/local/bin

# ------------------------------------------------------------------ sing-box
case $(uname -m) in
  arm64)  ARCH=arm64 ;;
  x86_64) ARCH=amd64 ;;
  *)      die "Unsupported architecture for sing-box: $(uname -m)" ;;
esac
VER=${R_SBVER:-}
if [[ -z $VER ]]; then
  VER=$(curl -fsSL https://api.github.com/repos/SagerNet/sing-box/releases/latest \
          | jq -r '.tag_name' | sed 's/^v//') || VER=""
  [[ $VER =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] || die "Could not look up the latest sing-box release."
fi
# Replaced when it differs, not only when it is missing: the point of the pin
# is that both ends agree on the config schema.
have=""
if [[ -x $SB ]]; then have=$("$SB" version 2>/dev/null | awk 'NR==1{print $3}') || have=""; fi
if [[ $have != "$VER" ]]; then
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
  curl -fsSL -o "$tmp/sb.tgz" \
    "https://github.com/SagerNet/sing-box/releases/download/v${VER}/sing-box-${VER}-darwin-${ARCH}.tar.gz" \
    || die "Could not download sing-box ${VER}."
  tar -xzf "$tmp/sb.tgz" -C "$tmp"
  install -m 755 "$tmp"/sing-box-*/sing-box "$SB"
fi
ok "sing-box       $("$SB" version | awk 'NR==1{print $3}')"

# -------------------------------------------------------------------- config
install -d -m 755 "$CONF_DIR"
# At home nothing is tunnelled (see with_home_lan). That takes knowing the home
# LAN, and a rule only sing-box 1.13 and later has.
R_ATHOME=""
if [[ -n $R_LAN ]] && sb_at_least "$VER" 1 13; then R_ATHOME=1; fi
# It holds the client's UUID, so it is never readable by anyone else, not even
# between being written and being validated.
(umask 077; emit_conf >"$SB_CONF.new") || die "Could not write $SB_CONF."
if ! err=$("$SB" check -c "$SB_CONF.new" 2>&1); then
  rm -f "$SB_CONF.new"
  die "sing-box ${VER} rejected the config: $(sb_error <<<"$err")"
fi
if ! err=$(smoke_test "$SB_CONF.new"); then
  rm -f "$SB_CONF.new"
  die "sing-box ${VER} would not start the config: $(sb_error <<<"$err")"
fi
mv "$SB_CONF.new" "$SB_CONF"
ok "REALITY        $SB_CONF (TCP ${R_PORT} to ${R_HOST})"
if [[ -n $R_LAN ]]; then ok "home LAN       $R_LAN, through the tunnel while away from home"
else info "home LAN       none named, so it's out of reach while away (--home-lan)"; fi
if [[ -n $R_ATHOME ]]; then ok "at home        on $R_LAN nothing is tunnelled: traffic goes straight out"
elif [[ -n $R_LAN ]]; then warn "at home        sing-box ${VER} can't tell it's there: 'sudo yanvpn down' before you use that Wi-Fi"
else warn "at home        no home LAN named, so take the tunnel down there: 'sudo yanvpn down'"; fi

# Started on demand by 'yanvpn up', not at boot -- it takes over the routes.
# Kept out of /Library/LaunchDaemons for exactly that reason: launchd loads
# everything there at boot, and this loads only when bootstrapped.
cat >"$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${SB}</string>
    <string>run</string>
    <string>-c</string>
    <string>${SB_CONF}</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <!-- Restart after a crash, as Restart=on-failure does on Linux. -->
  <key>KeepAlive</key>
  <dict>
    <key>SuccessfulExit</key>
    <false/>
  </dict>
  <key>ThrottleInterval</key>
  <integer>3</integer>
  <!-- launchd's default of 256 open files is far too few for a VPN. -->
  <key>SoftResourceLimits</key>
  <dict>
    <key>NumberOfFiles</key>
    <integer>10240</integer>
  </dict>
  <key>StandardOutPath</key>
  <string>${LOG}</string>
  <key>StandardErrorPath</key>
  <string>${LOG}</string>
</dict>
</plist>
EOF
# launchd refuses a system job whose file anyone but root could change.
chown root:wheel "$PLIST"; chmod 644 "$PLIST"
plutil -lint "$PLIST" >/dev/null || die "$PLIST is not a valid property list."
ok "launchd job    $LABEL (loaded only by 'yanvpn up')"

# ------------------------------------------------------------------------ CLI
install -m 755 "$SCRIPT_DIR/yanvpn" /usr/local/bin/yanvpn
install -d -m 700 /var/db/yanvpn
# Its errors name the sites being visited, so only root reads it. launchd
# appends to an existing file and keeps its mode.
: >>"$LOG"; chmod 600 "$LOG"
ok "CLI            /usr/local/bin/yanvpn"

if launchctl print "system/$LABEL" >/dev/null 2>&1; then
  warn "Still connected with the previous config: 'sudo yanvpn down', then 'sudo yanvpn up', to use this one."
fi

cat <<EOF

${BOLD}Done.${RST}

    sudo yanvpn up        connect over REALITY (TCP ${R_PORT})
    sudo yanvpn status    check
    sudo yanvpn down      disconnect

While connected, every network service's DNS points into the tunnel;
'yanvpn down' puts back whatever was there before.

EOF
