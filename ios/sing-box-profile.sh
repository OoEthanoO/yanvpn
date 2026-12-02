#!/usr/bin/env bash
# Writes a profile for sing-box MT, the sing-box app on iPhone and iPad, from a
# client's REALITY link.
#
#   ./ios/sing-box-profile.sh phone/                          # -> phone/sing-box-ios.json
#   ./ios/sing-box-profile.sh --ssid Home --ssid Home-5G phone/
#   ./ios/sing-box-profile.sh --home-lan 192.168.1.0/24 phone/ out.json
#
# The other REALITY apps on iOS take the bare link and tunnel everything,
# everywhere. That is wrong at home: the server is in the house, so from inside
# it is reached by going out to the public address and back in through the
# router, and a Nokia gateway's Wi-Fi went down under a tunnel left running
# that way. This profile tunnels nothing at home. It knows it is there by the
# phone's Wi-Fi address being on the home LAN (home-lan.txt in the client
# directory, or --home-lan), by the Wi-Fi's name (--ssid, once per network), or
# both; either one matching is enough.
#
# The file holds the client's UUID, so only its owner can read it. Send it to
# the phone directly, by AirDrop or a cable: never through a chat, an email or
# a web service.
#
# Needs jq. Written for /bin/bash 3.2, the bash a stock Mac runs.

set -euo pipefail

BOLD=$'\e[1m'; RED=$'\e[31m'; GRN=$'\e[32m'; YEL=$'\e[33m'; DIM=$'\e[2m'; RST=$'\e[0m'
say()  { printf '%s==>%s %s\n' "$BOLD" "$RST" "$*"; }
ok()   { printf '  %s✓%s %s\n' "$GRN" "$RST" "$*"; }
warn() { printf '  %s!%s %s\n' "$YEL" "$RST" "$*"; }
info() { printf '  %s·%s %s\n' "$DIM" "$RST" "$*"; }
die()  { printf '%s✗ %s%s\n' "$RED" "$*" "$RST" >&2; exit 1; }

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../common/reality-link.sh
source "$SCRIPT_DIR/../common/reality-link.sh"

# A Wi-Fi name is 1 to 32 bytes, and one that holds a line break is not a name.
ssid_ok() { [[ -n $1 && ${#1} -le 32 && $1 != *$'\n'* && $1 != *$'\r'* ]]; }

# The Mac client's shape (see client/macos/install.sh for why the resolver is
# TCP, why QUIC is refused and why the tun takes an IPv6 address), with what
# differs on iOS:
#
#   - No strict_route and no stack: the app does not implement the first, and
#     picks the second itself.
#   - The home rules match the Wi-Fi interface's address or the Wi-Fi's name,
#     which is what the app can see; the default-interface rule the Mac uses
#     exists only in the command-line builds.
#   - They sit after the DNS hijack, not before it. The Mac's lookups go to a
#     real resolver, so at home they can simply leave; the phone's go to an
#     address inside the tunnel that only sing-box answers. So lookups are
#     always hijacked, and a DNS rule answers them through the network's own
#     resolver at home.
#
# SSIDS is the list of home Wi-Fi names; R_LAN the home LAN. Either may be empty.
emit_ios_conf() {
  local ssids
  ssids=$(printf '%s\n' ${SSIDS[@]+"${SSIDS[@]}"} | jq -R . | jq -cs 'map(select(length > 0))')
  jq -n --arg host "$R_HOST" --argjson port "$R_PORT" --arg uuid "$R_UUID" \
        --arg sni "$R_SNI" --arg pbk "$R_PBK" --arg sid "$R_SID" \
        --arg lan "${R_LAN:-}" --argjson ssids "$ssids" '
  [ (if $lan != "" then { network_interface_address: { wifi: [$lan] } } else empty end),
    (if ($ssids | length) > 0 then { wifi_ssid: $ssids } else empty end) ] as $home
  | {
    log: { level: "warn", timestamp: true },
    dns: ({
      servers: [
        { tag: "remote", type: "tcp", server: "1.1.1.1", detour: "proxy" },
        { tag: "local", type: "local" }
      ]
    } + (if ($home | length) > 0
         then { rules: [$home[] | . + { action: "route", server: "local" }] } else {} end)
      + { final: "remote", strategy: "ipv4_only" }),
    inbounds: [{
      type: "tun", tag: "tun-in",
      # Teredo-prefix IPv6, as on the Mac (client/macos/install.sh): apps then treat
      # the device as IPv4-only instead of trying IPv6 that home cannot carry.
      address: ["172.19.0.1/30", "2001:0:dcba:9876::1/126"],
      auto_route: true
    }],
    outbounds: [{
      type: "vless", tag: "proxy",
      server: $host, server_port: $port, uuid: $uuid,
      # UDP goes through the tunnel too (QUIC works), as on the Mac since 2026-11-27.
      flow: "xtls-rprx-vision",
      tls: {
        enabled: true, server_name: $sni,
        utls: { enabled: true, fingerprint: "chrome" },
        reality: { enabled: true, public_key: $pbk, short_id: $sid }
      }
    }, { type: "direct", tag: "direct" }],
    route: {
      rules: ([ { action: "sniff" },
                { protocol: "dns", action: "hijack-dns" } ]
        + [$home[] | . + { outbound: "direct" }]
        + (if $lan != "" then [{ ip_cidr: [$lan], network: "tcp", outbound: "proxy" }] else [] end)
        + [ { ip_is_private: true, outbound: "direct" },
            { ip_version: 6, action: "reject" } ]),
      final: "proxy", auto_detect_interface: true,
      default_domain_resolver: "local"
    }
  }'
}

USAGE="Usage: $0 [--home-lan <prefix>] [--ssid <wifi-name>]... <client-directory | reality.url> [<output-file>]"
SRC=""; OUT=""; LAN=""; SSIDS=()
while (( $# )); do
  case $1 in
    --home-lan) (( $# > 1 )) || die "$USAGE"; LAN=$2; shift ;;
    --ssid)     (( $# > 1 )) || die "$USAGE"
                ssid_ok "$2" || die "'$2' is not a Wi-Fi name: it must be 1 to 32 characters on one line."
                SSIDS+=("$2"); shift ;;
    -h|--help)  printf '%s\n' "$USAGE"; exit 0 ;;
    # A link given here is already in the shell's history.
    vless://*)  die "Don't pass the link as an argument: it ends up in the shell history. Pass the client directory or its reality.url." ;;
    -*)         die "Unknown option: $1"$'\n'"$USAGE" ;;
    *)          if [[ -z $SRC ]]; then SRC=${1%/}; elif [[ -z $OUT ]]; then OUT=$1; else die "$USAGE"; fi ;;
  esac
  shift
done
[[ -n $SRC ]] || die "$USAGE"
command -v jq >/dev/null || die "jq not found. macOS 15 and later include it; elsewhere, install it first."

if [[ -f $SRC ]]; then
  parse_reality_url "$(head -n1 "$SRC")" || die "$SRC: ${REALITY_ERR}."
  DIR=$(dirname -- "$SRC")
elif [[ -d $SRC ]]; then
  DIR=$SRC
  if [[ -r $SRC/reality.env ]]; then
    # shellcheck source=/dev/null
    source "$SRC/reality.env"
    reality_ok || die "$SRC/reality.env: ${REALITY_ERR}."
  elif [[ -r $SRC/reality.url ]]; then
    parse_reality_url "$(head -n1 "$SRC/reality.url")" || die "$SRC/reality.url: ${REALITY_ERR}."
  else
    die "$SRC has no REALITY profile (reality.env or reality.url)."
  fi
else
  die "$SRC not found. Pass the client directory copied from the server, or its reality.url."
fi
if [[ -z $LAN && -r $DIR/home-lan.txt ]]; then
  LAN=$(head -n1 "$DIR/home-lan.txt" | tr -d '[:space:]')
fi
[[ -z $LAN ]] || lan_ok "$LAN" || die "The home LAN must be a private IPv4 prefix like 192.168.1.0/24, not '$LAN'."
R_LAN=$LAN
[[ -n $OUT ]] || OUT=$DIR/sing-box-ios.json

say "Writing a sing-box MT profile"
# It holds the client's UUID, so it is never readable by anyone else, not even
# between being written and being checked.
(umask 077; emit_ios_conf >"$OUT.new") || { rm -f -- "$OUT.new"; die "Could not write $OUT."; }
jq -e . "$OUT.new" >/dev/null 2>&1 || { rm -f -- "$OUT.new"; die "The profile did not come out as JSON."; }
# The app runs the same sing-box, so a build on this machine can vouch for the
# schema. It cannot vouch for the home rules matching: those only mean
# something on the phone.
if command -v sing-box >/dev/null; then
  if ! err=$(sing-box check -c "$OUT.new" 2>&1); then
    rm -f -- "$OUT.new"
    die "sing-box $(sing-box version | awk 'NR==1{print $3}') rejected the profile: $(sed -E 's/^[^]]*\][[:space:]]*//' <<<"$err" | head -1 | cut -c1-160)"
  fi
  ok "checked        sing-box $(sing-box version | awk 'NR==1{print $3}') accepts it"
else
  info "not checked    no sing-box on this machine to check the schema against"
fi
mv -- "$OUT.new" "$OUT"
ok "profile        $OUT (TCP ${R_PORT} to ${R_HOST})"
if [[ -n $R_LAN ]]; then ok "at home        on Wi-Fi with an address in $R_LAN, nothing is tunnelled"; fi
if (( ${#SSIDS[@]} )); then ok "at home        on Wi-Fi named $(printf "'%s' " "${SSIDS[@]}")nothing is tunnelled"; fi
if [[ -z $R_LAN ]] && (( ! ${#SSIDS[@]} )); then
  warn "at home        nothing tells this profile where home is, so it tunnels there too."
  warn "               Name the LAN (--home-lan) or the Wi-Fi (--ssid), or switch it off at home."
fi

cat <<EOF

${BOLD}Done.${RST} Get it to the phone without a chat or a web service in between:

    1. AirDrop $OUT to the iPhone and save it to Files.
    2. In sing-box MT, add a new local profile and import that file.
    3. Delete the copy in Files, then connect.

Check it once on cellular, with Wi-Fi off: a "what's my IP" page should show
your home address. Then check it at home: see ios/README.md.

EOF
