#!/usr/bin/env bash
# Read and validate a yanvpn REALITY profile.
#
# Sourced by client/linux/install.sh and client/macos/install.sh, so both hold a
# pasted link to exactly the same rules. Written for bash 3.2, the bash macOS
# still ships.
#
# Sets R_UUID R_HOST R_PORT R_SNI R_PBK R_SID (and checks R_SBVER when set);
# on failure, REALITY_ERR says what was wrong. Also holds the home-LAN helpers
# both clients use (lan_ok, with_home_lan).

# ------------------------------------------------------------ REALITY profile
# Every R_* value lands in the sing-box config or a download URL, so each is
# held to what a yanvpn server actually produces.
REALITY_ERR=""
reality_ok() {
  local hex='[0-9A-Fa-f]'
  REALITY_ERR=""
  if ! [[ ${R_UUID:-} =~ ^$hex{8}(-$hex{4}){3}-$hex{12}$ ]]; then
    REALITY_ERR="the UUID is missing or malformed"
  elif ! [[ ${R_HOST:-} =~ ^[A-Za-z0-9.:-]+$ ]]; then
    REALITY_ERR="the server address is missing or malformed"
  elif ! [[ ${R_PORT:-} =~ ^[0-9]{1,5}$ ]] || (( 10#$R_PORT < 1 || 10#$R_PORT > 65535 )); then
    REALITY_ERR="the port is missing or malformed"
  elif ! [[ ${R_SNI:-} =~ ^[A-Za-z0-9.-]+$ ]]; then
    REALITY_ERR="the mask site (sni) is missing or malformed"
  elif ! [[ ${R_PBK:-} =~ ^[A-Za-z0-9_-]{43}$ ]]; then
    REALITY_ERR="the public key (pbk) is missing or malformed"
  elif ! [[ ${R_SID:-} =~ ^($hex$hex){0,8}$ ]]; then
    REALITY_ERR="the short id (sid) is malformed"
  elif ! [[ ${R_SBVER:-} =~ ^([0-9]+\.[0-9]+\.[0-9]+[A-Za-z0-9.-]*)?$ ]]; then
    REALITY_ERR="the sing-box version is malformed"
  fi
  [[ -z $REALITY_ERR ]] || return 1
  R_PORT=$((10#$R_PORT))
}

# Both servers write the same vless:// link to reality.url and print it for
# 'vpnctl show <client> reality', so it is the one thing every deployment can
# hand this client. Parsed into the R_* values reality.env carries.
parse_reality_url() {
  local url=${1//[$'\r\n\t ']/} rest query kv security="" type=""
  local -a pairs
  R_UUID=""; R_HOST=""; R_PORT=""; R_SNI=""; R_PBK=""; R_SID=""
  REALITY_ERR="not a vless:// link"
  [[ $url == vless://*@* ]] || return 1
  rest=${url#vless://}; rest=${rest%%#*}
  R_UUID=${rest%%@*}; rest=${rest#*@}
  query=""; [[ $rest == *\?* ]] && query=${rest#*\?}
  rest=${rest%%\?*}
  if [[ $rest == \[*\]:* ]]; then            # [IPv6]:port
    R_HOST=${rest%%]*}; R_HOST=${R_HOST#\[}; R_PORT=${rest##*]:}
  else
    R_HOST=${rest%:*}; R_PORT=${rest##*:}
  fi
  IFS='&' read -ra pairs <<<"$query"
  # bash 3.2 under set -u calls an empty array unbound, so a link with no query
  # would abort here instead of being refused below.
  for kv in ${pairs[@]+"${pairs[@]}"}; do
    case $kv in
      security=*) security=${kv#*=} ;;
      type=*)     type=${kv#*=} ;;
      sni=*)      R_SNI=${kv#*=} ;;
      pbk=*)      R_PBK=${kv#*=} ;;
      sid=*)      R_SID=${kv#*=} ;;
    esac
  done
  # A Caddy-fronted Windows server hands out VLESS over WebSocket+TLS under the
  # same scheme. That is not REALITY, and this client cannot dial it.
  if [[ $security != reality || ${type:-tcp} != tcp ]]; then
    REALITY_ERR="security=${security:-none} type=${type:-tcp} is not a REALITY link"
    return 1
  fi
  reality_ok
}

# ------------------------------------------------------------------- home LAN
# The server's own LAN, which both servers write to home-lan.txt in a client
# directory: a private IPv4 prefix like 192.168.1.0/24, no wider than the
# private block it sits in.
lan_ok() {
  local o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])' bits=${1#*/}
  [[ $1 =~ ^$o\.$o\.$o\.$o/([89]|[12][0-9]|30)$ ]] || return 1
  if [[ $1 =~ ^10\. ]]; then return 0
  elif [[ $1 =~ ^172\.(1[6-9]|2[0-9]|3[01])\. ]]; then (( bits >= 12 ))
  elif [[ $1 =~ ^192\.168\. ]]; then (( bits >= 16 ))
  else return 1
  fi
}

# Filters a client config on stdin so the home LAN (R_LAN, when set) goes
# through the tunnel, ahead of the rule that keeps private addresses local.
# Away from home the tunnel is the only way to reach that LAN. At home it is
# directly connected, and a connected route is more specific than anything
# sing-box routes into its tun, so the rule never sees that traffic. TCP only:
# Vision carries nothing else.
#
# With R_ATHOME set as well, a second rule sends everything straight out while
# the client itself is on that LAN, so nothing is tunnelled at home. The server
# is in the same house, and the only way to it from inside is out to the
# house's public address and back in through the router. A Nokia gateway did
# not survive that: within half a minute of a connected client coming home its
# Wi-Fi went down for the whole house, and again once it was back. The rule
# sits right after sniffing and ahead of the DNS hijack, so lookups leave
# directly too. It matches on the default interface's address, which sing-box
# has had since 1.13 (sb_at_least), and any other network numbered like home is
# taken for home.
with_home_lan() {
  if [[ -n ${R_LAN:-} ]]; then
    jq --arg lan "$R_LAN" --arg athome "${R_ATHOME:-}" '
      .route.rules |= [.[] | if .ip_is_private
        then ({ip_cidr: [$lan], network: "tcp", outbound: "proxy"}, .) else . end]
      | if $athome == "" then . else
          .route.rules |= ((map(.action == "sniff") | index(true)) as $s
            | {default_interface_address: [$lan], outbound: "direct"} as $r
            | if $s == null then [$r] + . else .[:$s + 1] + [$r] + .[$s + 1:] end)
        end'
  else
    cat
  fi
}

# Whether a sing-box version, such as 1.14.0 or 1.13.0-rc.2, is at least
# <major>.<minor>:  sb_at_least <version> <major> <minor>
sb_at_least() {
  [[ ${1:-} =~ ^([0-9]+)\.([0-9]+)\. ]] || return 1
  (( 10#${BASH_REMATCH[1]} > $2 || (10#${BASH_REMATCH[1]} == $2 && 10#${BASH_REMATCH[2]} >= $3) ))
}
