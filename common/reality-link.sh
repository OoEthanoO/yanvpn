#!/usr/bin/env bash
# Read and validate a yanvpn REALITY profile.
#
# Sourced by client/linux/install.sh and client/macos/install.sh, so both hold a
# pasted link to exactly the same rules. Written for bash 3.2, the bash macOS
# still ships.
#
# Sets R_UUID R_HOST R_PORT R_SNI R_PBK R_SID (and checks R_SBVER when set);
# on failure, REALITY_ERR says what was wrong.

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
