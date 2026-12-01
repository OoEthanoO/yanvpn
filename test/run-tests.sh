#!/usr/bin/env bash
# yanvpn test suite.
#
#   ./test/run-tests.sh
#
# Runs unprivileged and offline. Every path that generates configuration is
# exercised against a throwaway tree, because the bugs that actually cost time
# on this project were all in generation and all invisible to `bash -n`:
# a multi-word value written unquoted, a `read` that returns 1 at EOF under
# `set -e`, peers built from the wrong transport's keys, iptables rules stranded
# by regenerating before tearing down, and a sing-box config that validated but
# would not start.
#
# Tests needing sing-box are skipped when it is absent rather than failing.

set -uo pipefail

REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
BOLD=$'\e[1m'; RED=$'\e[31m'; GRN=$'\e[32m'; YEL=$'\e[33m'; DIM=$'\e[2m'; RST=$'\e[0m'

PASS=0; FAIL=0; SKIP=0
# Namespaced on purpose: lib.sh defines ok/warn/info/die, and sourcing it inside
# a fixture would otherwise replace the harness's reporters -- passes would
# still print but stop being counted, quietly hiding how little ran.
group()  { printf '\n%s%s%s\n' "$BOLD" "$1" "$RST"; }
t_pass() { PASS=$((PASS+1)); printf '  %s✓%s %s\n' "$GRN" "$RST" "$1"; }
t_fail() { FAIL=$((FAIL+1)); printf '  %s✗%s %s\n' "$RED" "$RST" "$1"
           [[ -n ${2:-} ]] && printf '      %s\n' "$2"; }
t_skip() { SKIP=$((SKIP+1)); printf '  %s–%s %s %s(skipped: %s)%s\n' "$YEL" "$RST" "$1" "$DIM" "$2" "$RST"; }

eq()       { [[ $2 == "$3" ]] && t_pass "$1" || t_fail "$1" "expected '$3', got '$2'"; }
contains() { [[ $2 == *"$3"* ]] && t_pass "$1" || t_fail "$1" "missing '$3'"; }
absent()   { [[ $2 != *"$3"* ]] && t_pass "$1" || t_fail "$1" "should not contain '$3'"; }
succeeds() { if "${@:2}" >/dev/null 2>&1; then t_pass "$1"; else t_fail "$1" "command failed: ${*:2}"; fi; }
fails()    { if "${@:2}" >/dev/null 2>&1; then t_fail "$1" "should have failed: ${*:2}"; else t_pass "$1"; fi; }
# Run a command in a subshell. Anything under test that calls die() would
# otherwise exit(1) the harness itself, ending the run mid-group -- which reads
# as "the suite passed everything before this" rather than "the suite stopped".
sub() { ( "$@" ); }

# A throwaway /etc tree with one server and two clients.
make_fixture() {
  local T=$1
  rm -rf "$T"; mkdir -p "$T/etc/yanvpn/clients" "$T/wg" "$T/awg" "$T/sb"
  export YANVPN_DIR="$T/etc/yanvpn" WG_DIR="$T/wg" AWG_DIR="$T/awg" SB_DIR="$T/sb"
  # lib.sh derives CONFIG/SERVER_ENV/CLIENTS at source time, so it has to be
  # re-sourced once the fixture's paths are in the environment.
  # shellcheck source=/dev/null
  source "$REPO/server/lib.sh"
  touch "$YANVPN_DIR/config"
  # Build config only through set_cfg/set_env, exactly as the installers do, so
  # the suite covers how values are written and not just how they are read.
  set_cfg WG_IF wg0;   set_cfg WG_PORT 51820; set_cfg WG_NET4 10.66.66
  set_cfg WAN_IF eth0; set_cfg ENDPOINT vpn.example.org; set_cfg CLIENT_MTU 1380
  set_cfg WG_ALT_PORTS "443 53"
  set_env WG_PRIV SRV_WG_PRIV; set_env WG_PUB SRV_WG_PUB
  local n h
  for n in alpha beta; do
    h=$([[ $n == alpha ]] && echo 2 || echo 3)
    mkdir -p "$YANVPN_DIR/clients/$n"
    cat >"$YANVPN_DIR/clients/$n/meta" <<EOF
CL_NAME=$n
CL_HOST=$h
CL_WG_PRIV=${n}_WGPRIV
CL_WG_PUB=${n}_WGPUB
CL_WG_PSK=${n}_WGPSK
CL_AWG_PRIV=${n}_AWGPRIV
CL_AWG_PUB=${n}_AWGPUB
CL_AWG_PSK=${n}_AWGPSK
CL_UUID=$([[ $n == alpha ]] && echo "$T_UUID_ALPHA" || echo "$T_UUID_BETA")
EOF
  done
}

enable_amnezia() {
  set_cfg AWG_IF awg0; set_cfg AWG_PORT 51821; set_cfg AWG_NET4 10.66.67
  set_cfg AWG_ALT_PORTS "443 53"; set_cfg WG_ALT_PORTS ""
  set_env AWG_PRIV SRV_AWG_PRIV; set_env AWG_PUB SRV_AWG_PUB
  local kv
  for kv in AWG_JC=9 AWG_JMIN=50 AWG_JMAX=1000 AWG_S1=124 AWG_S2=113 \
            AWG_H1=1732916892 AWG_H2=1105905578 AWG_H3=1605792636 AWG_H4=1629572532; do
    set_env "${kv%%=*}" "${kv#*=}"
  done
}

enable_reality() {
  set_env REALITY_PRIV "$T_PRIV"; set_env REALITY_PUB "$T_PUB"
  set_env REALITY_SID abcdef0123456789
  set_cfg REALITY_SNI www.example.com; set_cfg REALITY_PORT 443
}

# Structurally valid throwaway values. sing-box validates key encoding and UUID
# shape at load, so placeholder strings make its own checks unusable as tests.
# These are generated test keys and belong to no deployment.
T_PRIV="YGXsP6PT8KTbP3DBGInobQvCYPeH4x825gat1at4j0w"
T_PUB="i-zP5EA56KkvFgBjZ6eHbEpXxDDgXnhtmhtHisGT-E4"
T_UUID_ALPHA="11111111-2222-3333-4444-555555555555"
T_UUID_BETA="66666666-7777-8888-9999-000000000000"

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# ---------------------------------------------------------------------- syntax
group "Syntax"
for f in "$REPO"/server/*.sh "$REPO"/server/vpnctl "$REPO"/common/*.sh \
         "$REPO"/client/linux/install.sh "$REPO"/client/linux/yanvpn \
         "$REPO"/client/macos/install.sh "$REPO"/client/macos/yanvpn "$REPO"/test/run-tests.sh; do
  [[ -e $f ]] || continue
  succeeds "parses: ${f#"$REPO"/}" bash -n "$f"
done

# ------------------------------------------------------------------- shellcheck
group "Lint"
if command -v shellcheck >/dev/null; then
  SC_FILES=("$REPO"/server/*.sh "$REPO"/server/vpnctl "$REPO"/common/*.sh
            "$REPO"/client/linux/install.sh "$REPO"/client/linux/yanvpn
            "$REPO"/client/macos/install.sh "$REPO"/client/macos/yanvpn "$REPO"/test/run-tests.sh)
  errs=$(shellcheck -S error -f gcc "${SC_FILES[@]}" 2>/dev/null | grep -c ': error:')
  eq "no shellcheck errors" "$errs" "0"
  # Kept at zero. The few unavoidable cases carry explicit disable directives
  # explaining why, so a new warning is a failure rather than something that
  # blends quietly into a tolerated baseline.
  warns=$(shellcheck -S warning -f gcc "${SC_FILES[@]}" 2>/dev/null | grep -c ': warning:')
  if [[ $warns -le 0 ]]; then t_pass "shellcheck is clean"
  else t_fail "shellcheck is clean" "$warns warning(s); this codebase keeps it at zero"; fi
else
  t_skip "shellcheck" "not installed"
fi

# ------------------------------------------------------------ config round-trip
group "Config values survive a write/read round-trip"
# shellcheck source=/dev/null
source "$REPO/server/lib.sh"
make_fixture "$TMP/a"
if load_config 2>/dev/null; then t_pass "generated config sources cleanly"
else t_fail "generated config sources cleanly" "load_config errored"; fi
# The original bug: WG_ALT_PORTS="443 53" written unquoted made `source` try to
# run `53` as a command.
eq "multi-word value survives quoting" "${WG_ALT_PORTS:-}" "443 53"
eq "scalar value survives"             "${WG_PORT:-}"      "51820"
set_cfg WG_ALT_PORTS ""; load_config
eq "value can be cleared"              "${WG_ALT_PORTS:-}" ""

# ------------------------------------------------------------- host allocation
group "Address allocation"
make_fixture "$TMP/b"; load_config
eq "next free octet after .2 and .3" "$(next_host_octet)" "4"
rm -rf "$YANVPN_DIR/clients/alpha"
eq "frees an octet when a client is removed" "$(next_host_octet)" "2"

# ------------------------------------------------------------ peer generation
group "WireGuard config generation"
make_fixture "$TMP/c"; load_config; regen_wg
WGC=$(cat "$WG_DIR/wg0.conf")
eq       "one [Peer] per client" "$(grep -c '^\[Peer\]' "$WG_DIR/wg0.conf")" "2"
contains "server private key present"  "$WGC" "PrivateKey = SRV_WG_PRIV"
contains "client public key present"   "$WGC" "alpha_WGPUB"
contains "preshared key present"       "$WGC" "alpha_WGPSK"
contains "address from the wg subnet"  "$WGC" "AllowedIPs   = 10.66.66.2/32"
contains "alt-port redirect emitted"   "$WGC" "--dport 443 -j REDIRECT --to-ports 51820"
absent   "no AmneziaWG keys leak in"   "$WGC" "AWGPUB"

group "AmneziaWG config generation"
make_fixture "$TMP/d"; enable_amnezia; load_config; regen_awg; regen_wg
AWGC=$(cat "$AWG_DIR/awg0.conf")
contains "obfuscation profile written" "$AWGC" "Jc  = 9"
contains "header magic written"        "$AWGC" "H1  = 1732916892"
# Peers must use the AmneziaWG keypair, not the WireGuard one. Getting this
# wrong produces a config that looks right and never handshakes.
contains "peers use the awg keys"      "$AWGC" "alpha_AWGPUB"
absent   "peers do not use wg keys"    "$AWGC" "alpha_WGPUB"
contains "address from the awg subnet" "$AWGC" "10.66.67.2/32"
contains "camouflage ports redirect to awg" "$AWGC" "--dport 443 -j REDIRECT --to-ports 51821"
# The handover: once AmneziaWG owns 443/53, plain WireGuard must stop claiming
# them, or stale rules shadow the new ones.
absent   "wireguard released the camouflage ports" "$(cat "$WG_DIR/wg0.conf")" "REDIRECT --to-ports 51820"

# ------------------------------------------------------------ reality server
group "REALITY server config"
if command -v jq >/dev/null; then
  make_fixture "$TMP/e"; enable_amnezia; enable_reality; load_config; regen_reality
  succeeds "emits valid JSON" jq -e . "$SB_DIR/config.json"
  eq "one user per client" "$(jq '.inbounds[0].users|length' "$SB_DIR/config.json")" "2"
  eq "mask site propagated" "$(jq -r '.inbounds[0].tls.server_name' "$SB_DIR/config.json")" "www.example.com"
  eq "handshake target matches SNI" \
     "$(jq -r '.inbounds[0].tls.reality.handshake.server' "$SB_DIR/config.json")" "www.example.com"
  if command -v sing-box >/dev/null; then
    succeeds "sing-box accepts the server config" sing-box check -c "$SB_DIR/config.json"
  else t_skip "sing-box accepts the server config" "sing-box not installed"; fi
else t_skip "REALITY server config" "jq not installed"; fi

# ------------------------------------------------------------ client artifacts
group "Client artifacts"
make_fixture "$TMP/f"; enable_amnezia; enable_reality; load_config
eval "$(sed -n '/^gen_wg_conf()/,/^}/p;/^gen_awg_conf()/,/^}/p;/^gen_reality_url()/,/^}/p;/^gen_reality_env()/,/^}/p' "$REPO/server/vpnctl")"
load_client alpha
CW=$(gen_wg_conf); CA=$(gen_awg_conf); CU=$(gen_reality_url)
contains "client wg.conf uses its own private key" "$CW" "PrivateKey = alpha_WGPRIV"
contains "client wg.conf points at the endpoint"   "$CW" "Endpoint     = vpn.example.org:51820"
contains "client wg.conf blackholes IPv6"          "$CW" "::/0"
contains "client awg.conf carries the profile"     "$CA" "S1  = 124"
contains "client awg.conf uses the camouflage port" "$CA" "vpn.example.org:443"
contains "reality url carries the uuid"  "$CU" "$T_UUID_ALPHA"
contains "reality url carries the pubkey" "$CU" "pbk=$T_PUB"
contains "reality url carries the sni"   "$CU" "sni=www.example.com"
contains "reality url uses vision flow"  "$CU" "flow=xtls-rprx-vision"

# ---------------------------------------------------------- REALITY link parsing
group "REALITY link parsing"
# A REALITY-only client is configured from nothing but this link, so whatever
# a server writes must come back out intact -- and anything else must not get
# as far as the sing-box config or the download URL.
# shellcheck source=../common/reality-link.sh
source "$REPO/common/reality-link.sh"
if parse_reality_url "$CU"; then t_pass "parses the Linux server's own link"
else t_fail "parses the Linux server's own link" "$REALITY_ERR"; fi
eq "uuid survives"   "${R_UUID:-}" "$T_UUID_ALPHA"
eq "host survives"   "${R_HOST:-}" "vpn.example.org"
eq "port survives"   "${R_PORT:-}" "443"
eq "sni survives"    "${R_SNI:-}"  "www.example.com"
eq "pubkey survives" "${R_PBK:-}"  "$T_PUB"
eq "sid survives"    "${R_SID:-}"  "abcdef0123456789"
# The Windows server in Dual mode puts REALITY on 8443.
WL="vless://$T_UUID_BETA@vpn.example.org:8443?type=tcp&security=reality&encryption=none&flow=xtls-rprx-vision&sni=www.apple.com&fp=chrome&pbk=$T_PUB&sid=0123456789abcdef#yanvpn-laptop"
if parse_reality_url "$WL"; then t_pass "parses a Windows server's link"
else t_fail "parses a Windows server's link" "$REALITY_ERR"; fi
eq "keeps the Dual-mode port" "${R_PORT:-}" "8443"
# Windows writes CRLF; without a #fragment to absorb it, the CR lands in sid.
succeeds "tolerates a trailing CRLF" parse_reality_url "${WL%%#*}"$'\r\n'
eq "and keeps it out of the sid" "${R_SID:-}" "0123456789abcdef"
succeeds "parses an IPv6 literal" parse_reality_url \
  "vless://$T_UUID_BETA@[2001:db8::7]:443?security=reality&sni=www.example.com&pbk=$T_PUB&sid=ab"
eq "unwraps the brackets" "${R_HOST:-}" "2001:db8::7"
succeeds "parses a zero-padded port" parse_reality_url \
  "vless://$T_UUID_BETA@vpn.example.org:08443?security=reality&sni=www.example.com&pbk=$T_PUB"
eq "reads it as decimal, not octal" "${R_PORT:-}" "8443"
# A Caddy-fronted Windows server's link is VLESS over WebSocket+TLS, not
# REALITY. Given every REALITY field too, so only the transport can reject it.
fails "refuses a TLS link" parse_reality_url \
  "vless://$T_UUID_BETA@vpn.example.org:443?type=tcp&security=tls&sni=www.example.com&pbk=$T_PUB"
fails "refuses a WebSocket link" parse_reality_url \
  "vless://$T_UUID_BETA@vpn.example.org:443?type=ws&security=reality&sni=www.example.com&pbk=$T_PUB&path=%2Fvpn"
fails "refuses a non-vless link"   parse_reality_url "https://vpn.example.org/"
# bash 3.2 -- the bash on a Mac -- calls an empty array unbound under set -u,
# which would abort the installer on a link with no query instead of refusing it.
eq "refuses a link with no query, without aborting" \
  "$( (parse_reality_url "vless://$T_UUID_BETA@vpn.example.org:443"; echo "$REALITY_ERR") 2>&1)" \
  "security=none type=tcp is not a REALITY link"
fails "refuses shell in the host"  parse_reality_url \
  "vless://$T_UUID_BETA@vpn.example.org\$(id):443?security=reality&sni=www.example.com&pbk=$T_PUB"
fails "refuses a truncated pubkey" parse_reality_url \
  "vless://$T_UUID_BETA@vpn.example.org:443?security=reality&sni=www.example.com&pbk=${T_PUB:0:20}"
fails "refuses an impossible port" parse_reality_url \
  "vless://$T_UUID_BETA@vpn.example.org:70000?security=reality&sni=www.example.com&pbk=$T_PUB"
fails "refuses a malformed uuid"   parse_reality_url \
  "vless://not-a-uuid@vpn.example.org:443?security=reality&sni=www.example.com&pbk=$T_PUB"
# reality.env is sourced rather than parsed, so its values get the same check.
R_UUID=$T_UUID_ALPHA R_HOST=vpn.example.org R_PORT=443 R_SNI=www.example.com R_PBK=$T_PUB R_SID=""
R_SBVER=1.12.4; succeeds "accepts a pinned sing-box version"  reality_ok
R_SBVER="";     succeeds "accepts no pinned version"          reality_ok
# Read by reality_ok, which is sourced above.
# shellcheck disable=SC2034
R_SBVER='1.12.4/../../x'; fails "refuses a version that rewrites the URL" reality_ok
unset R_UUID R_HOST R_PORT R_SNI R_PBK R_SID R_SBVER

# ------------------------------------------------------------- name validation
group "Client name validation"
valid_name() { [[ $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,30}$ ]]; }
for n in phone laptop-work my_pad a A1; do succeeds "accepts '$n'" valid_name "$n"; done
for n in "" "-lead" "a b" "../etc/passwd" 'x;rm -rf /' '$(id)' "a/b" "$(printf 'a%.0s' {1..40})"; do
  fails "rejects '${n:0:18}'" valid_name "$n"
done

# ----------------------------------------------------------- backup / restore
group "Backup and restore"
make_fixture "$TMP/g"; enable_amnezia; enable_reality; load_config
eval "$(sed -n '/^cmd_backup()/,/^}/p' "$REPO/server/vpnctl")"
BK="$TMP/backup.tar.gz"
cmd_backup "$BK" >/dev/null 2>&1
succeeds "backup archive created" test -s "$BK"
contains "archive holds the config"  "$(tar -tzf "$BK")" "yanvpn/config"
contains "archive holds server keys" "$(tar -tzf "$BK")" "yanvpn/server.env"
contains "archive holds client meta" "$(tar -tzf "$BK")" "yanvpn/clients/alpha/meta"
eq "backup is not world-readable" "$(stat -c '%a' "$BK")" "600"
# Wipe and restore, then confirm the regenerated peer carries the original keys.
rm -rf "$YANVPN_DIR"
tar -C "$(dirname "$YANVPN_DIR")" -xzf "$BK"
load_config; regen_wg
contains "restored peer keeps its key" "$(cat "$WG_DIR/wg0.conf")" "alpha_WGPUB"
eq "restored client count" "$(client_names | wc -l)" "2"

# ------------------------------------------------------------- restore itself
group "Restore"
# cmd_backup was covered above, but cmd_restore had never actually been run --
# only its tar mechanics by hand. A disaster-recovery path nobody has executed
# is a hope, not a plan.
make_fixture "$TMP/r"; enable_amnezia; enable_reality; load_config
eval "$(sed -n '/^gen_wg_conf()/,/^}/p;/^gen_awg_conf()/,/^}/p;/^gen_reality_url()/,/^}/p;/^gen_reality_env()/,/^}/p;/^write_client_files()/,/^}/p;/^cmd_regen()/,/^}/p;/^cmd_backup()/,/^}/p;/^cmd_restore()/,/^}/p' "$REPO/server/vpnctl")"
RBK="$TMP/restore.tar.gz"
cmd_backup "$RBK" >/dev/null 2>&1

# Refuses things that are not a yanvpn backup, rather than unpacking them over
# live state.
echo "not a backup" | gzip >"$TMP/bogus.tar.gz"
fails "rejects a non-yanvpn archive" sub cmd_restore "$TMP/bogus.tar.gz"
fails "rejects a missing file"       sub cmd_restore "$TMP/does-not-exist.tar.gz"
fails "rejects no argument"          sub cmd_restore

# A real restore over existing state.
ORIG_UUID=$(grep -oP '(?<=^CL_UUID=).*' "$YANVPN_DIR/clients/alpha/meta")
rm -rf "$YANVPN_DIR/clients/beta"          # simulate divergence from the backup
if sub cmd_restore "$RBK" >/dev/null 2>&1; then t_pass "restore completes"
else t_fail "restore completes"; fi
eq "both clients came back"      "$(client_names | wc -l)" "2"
eq "keys are the originals"      "$(grep -oP '(?<=^CL_UUID=).*' "$YANVPN_DIR/clients/alpha/meta")" "$ORIG_UUID"
contains "peers regenerated from restored keys" "$(cat "$WG_DIR/wg0.conf")" "alpha_WGPUB"
contains "awg peers regenerated too"            "$(cat "$AWG_DIR/awg0.conf")" "alpha_AWGPUB"
# Displaced state is preserved rather than destroyed, so a mistaken restore is
# recoverable.
if compgen -G "${YANVPN_DIR}.replaced-*" >/dev/null; then t_pass "prior state moved aside, not deleted"
else t_fail "prior state moved aside, not deleted"; fi

# ------------------------------------------------------- sing-box client shapes
group "sing-box client config shapes"
if command -v jq >/dev/null; then
  R_UUID=$T_UUID_ALPHA R_HOST=vpn.example.org R_PORT=443 R_SNI=www.example.com \
  R_PBK=$T_PUB R_SID=abcdef0123456789
  export R_UUID R_HOST R_PORT R_SNI R_PBK R_SID
  eval "$(sed -n '/^  emit_conf()/,/^  }$/p' "$REPO/client/linux/install.sh")"
  for v in modern typed-action legacy-action legacy-plain; do
    out=$(emit_conf "$v" 2>/dev/null)
    if jq -e . >/dev/null 2>&1 <<<"$out"; then t_pass "variant '$v' emits valid JSON"
    else t_fail "variant '$v' emits valid JSON"; fi
  done
  # The home LAN has to come before the rule that keeps private addresses
  # local, or that rule takes it first and it never reaches the tunnel.
  for v in modern typed-action legacy-action legacy-plain; do
    eq "variant '$v' sends the home LAN through the proxy" \
       "$(R_LAN=192.168.1.0/24 emit_conf "$v" 2>/dev/null | jq -r '.route.rules | (map(has("ip_cidr")) | index(true)) as $l
          | (map(has("ip_is_private")) | index(true)) as $p
          | if $l == null then "none" else "\($l < $p) \(.[$l].outbound) \(.[$l].network) \(.[$l].ip_cidr | join(","))" end')" "true proxy tcp 192.168.1.0/24"
  done
  eq "no home LAN, no extra rule" "$(emit_conf modern | jq -r '.route.rules | (map(has("ip_cidr")) | index(true)) as $l
          | (map(has("ip_is_private")) | index(true)) as $p
          | if $l == null then "none" else "\($l < $p) \(.[$l].outbound) \(.[$l].network) \(.[$l].ip_cidr | join(","))" end')" "none"
  M=$(emit_conf modern)
  # Vision cannot relay UDP, so a udp resolver behind the proxy fails every
  # lookup. This is the bug that made REALITY appear to hang.
  eq "modern uses a TCP remote resolver" \
     "$(jq -r '.dns.servers[]|select(.tag=="remote")|.type' <<<"$M")" "tcp"
  eq "modern bootstraps with the system resolver" \
     "$(jq -r '.dns.servers[]|select(.tag=="local")|.type' <<<"$M")" "local"
  contains "modern sets a default domain resolver" "$M" "default_domain_resolver"
  # Messages name the port REALITY really dials: a Dual-mode Windows server
  # uses 8443, and "forward TCP 443" would send you to the wrong rule.
  eval "$(sed -n '/^reality_port()/p' "$REPO/client/linux/yanvpn")"
  R_PORT=8443 emit_conf modern >"$TMP/p.json"
  eq "reports the port in the config" "$(SB_CONF="$TMP/p.json" reality_port)" "8443"
  eq "falls back to 443 with no config" "$(SB_CONF="$TMP/none.json" reality_port)" "443"
  if command -v sing-box >/dev/null; then
    echo "$M" >"$TMP/m.json"
    succeeds "sing-box accepts the modern client config" sing-box check -c "$TMP/m.json"
    # `check` validates schema only; the DNS/outbound graph is wired at start.
    jq '.inbounds=[{"type":"socks","tag":"s","listen":"127.0.0.1","listen_port":11099}]' \
      "$TMP/m.json" >"$TMP/ms.json"
    if [[ -z $(timeout 5 sing-box run -c "$TMP/ms.json" 2>&1 | head -2) ]]; then
      t_pass "modern client config actually starts"
    else t_fail "modern client config actually starts" "$(timeout 5 sing-box run -c "$TMP/ms.json" 2>&1 | head -1)"; fi
  else t_skip "sing-box validation" "sing-box not installed"; fi
else t_skip "sing-box client shapes" "jq not installed"; fi

# --------------------------------------------------------- macOS client config
group "macOS client config"
if command -v jq >/dev/null; then
  R_UUID=$T_UUID_ALPHA R_HOST=vpn.example.org R_PORT=8443 R_SNI=www.example.com \
  R_PBK=$T_PUB R_SID=abcdef0123456789
  export R_UUID R_HOST R_PORT R_SNI R_PBK R_SID
  eval "$(sed -n '/^emit_conf()/,/^}/p' "$REPO/client/macos/install.sh")"
  MC=$(emit_conf 2>/dev/null)
  if jq -e . >/dev/null 2>&1 <<<"$MC"; then t_pass "emits valid JSON"
  else t_fail "emits valid JSON"; fi
  eq "dials the port the link names" \
     "$(jq -r '.outbounds[]|select(.tag=="proxy")|.server_port' <<<"$MC")" "8443"
  eq "carries the uuid"   "$(jq -r '.outbounds[]|select(.tag=="proxy")|.uuid' <<<"$MC")" "$T_UUID_ALPHA"
  eq "carries the pubkey" "$(jq -r '.outbounds[]|select(.tag=="proxy")|.tls.reality.public_key' <<<"$MC")" "$T_PUB"
  eq "remote resolver is TCP through the proxy" \
     "$(jq -r '.dns.servers[]|select(.tag=="remote")|"\(.type) \(.detour)"' <<<"$MC")" "tcp proxy"
  # DNS-over-HTTPS to a public resolver is the first thing a DNS-filtering
  # network blocks, so the server is found the way the network itself allows.
  eq "finds the server through the system resolver" \
     "$(jq -r '.route.default_domain_resolver as $s | .dns.servers[]|select(.tag==$s)|.type' <<<"$MC")" "local"
  # sing-box routes IPv6 into a tun only when the tun has an IPv6 address, and
  # without that a dual-stack network carries IPv6 straight past the tunnel.
  eq "tun takes an IPv6 address" \
     "$(jq -r '[.inbounds[0].address[]|select(contains(":"))]|length' <<<"$MC")" "1"
  eq "and IPv6 is refused rather than proxied" \
     "$(jq -r '.route.rules[]|select(.ip_version==6)|.action' <<<"$MC")" "reject"
  MCL=$(R_LAN=192.168.1.0/24 emit_conf 2>/dev/null)
  eq "sends the home LAN through the proxy, ahead of the private-address rule" \
     "$(jq -r '.route.rules | (map(has("ip_cidr")) | index(true)) as $l
          | (map(has("ip_is_private")) | index(true)) as $p
          | if $l == null then "none" else "\($l < $p) \(.[$l].outbound) \(.[$l].network) \(.[$l].ip_cidr | join(","))" end' <<<"$MCL")" "true proxy tcp 192.168.1.0/24"
  eq "no home LAN, no extra rule" "$(jq -r '.route.rules | (map(has("ip_cidr")) | index(true)) as $l
          | (map(has("ip_is_private")) | index(true)) as $p
          | if $l == null then "none" else "\($l < $p) \(.[$l].outbound) \(.[$l].network) \(.[$l].ip_cidr | join(","))" end' <<<"$MC")" "none"
  # At home the server is reachable only by a round trip through the router,
  # and a Nokia gateway's Wi-Fi went down under it, so there nothing is
  # tunnelled: a rule right after sniffing sends everything straight out, DNS
  # included, which means it has to come before the DNS hijack.
  ATHOME='.route.rules | (map(has("default_interface_address")) | index(true)) as $h
          | (map(.action == "sniff") | index(true)) as $s
          | (map(.action == "hijack-dns") | index(true)) as $d
          | if $h == null then "none" else "\($h == $s + 1) \($h < $d) \(.[$h].outbound) \(.[$h].default_interface_address | join(","))" end'
  MCH=$(R_LAN=192.168.1.0/24 R_ATHOME=1 emit_conf 2>/dev/null)
  eq "at home, sends everything straight out, ahead of the DNS hijack" \
     "$(jq -r "$ATHOME" <<<"$MCH")" "true true direct 192.168.1.0/24"
  eq "and still reaches the home LAN through the proxy while away" \
     "$(jq -r '[.route.rules[] | select(has("ip_cidr")) | "\(.outbound) \(.ip_cidr | join(","))"] | join(";")' <<<"$MCH")" "proxy 192.168.1.0/24"
  eq "no at-home rule for a sing-box too old to have it" "$(jq -r "$ATHOME" <<<"$MCL")" "none"
  eq "no at-home rule without a home LAN" "$(R_ATHOME=1 emit_conf 2>/dev/null | jq -r "$ATHOME")" "none"
  # Tailscale beside the tunnel: its addresses never enter the tun, and its own
  # packets (WireGuard is UDP, which Vision cannot carry) go straight out, ahead
  # of the DNS hijack so its lookups leave directly too.
  eq "keeps Tailscale's addresses out of the tun" \
     "$(jq -r '.inbounds[0].route_exclude_address | join(",")' <<<"$MC")" "100.64.0.0/10,fd7a:115c:a1e0::/48"
  TSRULE='.route.rules | (map(has("process_name")) | index(true)) as $t
          | (map(.action == "hijack-dns") | index(true)) as $d
          | if $t == null then "none" else "\($t < $d) \(.[$t].outbound) \(.[$t].process_name | join(","))" end'
  eq "sends Tailscale's own traffic straight out, ahead of the DNS hijack" \
     "$(jq -r "$TSRULE" <<<"$MC")" "true direct IPNExtension,Tailscale,tailscaled"
  eq "and the at-home rule still comes right after sniffing" \
     "$(jq -r "$ATHOME" <<<"$MCH")" "true true direct 192.168.1.0/24"
  if command -v sing-box >/dev/null; then
    echo "$MC" >"$TMP/mac.json"
    succeeds "sing-box accepts the macOS client config" sing-box check -c "$TMP/mac.json"
    jq '.inbounds=[{"type":"socks","tag":"s","listen":"127.0.0.1","listen_port":11098}]' \
      "$TMP/mac.json" >"$TMP/macs.json"
    if [[ -z $(timeout 5 sing-box run -c "$TMP/macs.json" 2>&1 | head -2) ]]; then
      t_pass "macOS client config actually starts"
    else t_fail "macOS client config actually starts" "$(timeout 5 sing-box run -c "$TMP/macs.json" 2>&1 | head -1)"; fi
    echo "$MCL" >"$TMP/macl.json"
    succeeds "sing-box accepts the home-LAN rule" sing-box check -c "$TMP/macl.json"
    jq '.inbounds=[{"type":"socks","tag":"s","listen":"127.0.0.1","listen_port":11097}]' \
      "$TMP/macl.json" >"$TMP/macls.json"
    if [[ -z $(timeout 5 sing-box run -c "$TMP/macls.json" 2>&1 | head -2) ]]; then
      t_pass "and the config with it starts"
    else t_fail "and the config with it starts" "$(timeout 5 sing-box run -c "$TMP/macls.json" 2>&1 | head -1)"; fi
    if sb_at_least "$(sing-box version 2>/dev/null | awk 'NR==1{print $3}')" 1 13; then
      echo "$MCH" >"$TMP/mach.json"
      succeeds "sing-box accepts the at-home rule" sing-box check -c "$TMP/mach.json"
      jq '.inbounds=[{"type":"socks","tag":"s","listen":"127.0.0.1","listen_port":11096}]' \
        "$TMP/mach.json" >"$TMP/machs.json"
      if [[ -z $(timeout 5 sing-box run -c "$TMP/machs.json" 2>&1 | head -2) ]]; then
        t_pass "and the config with it starts too"
      else t_fail "and the config with it starts too" "$(timeout 5 sing-box run -c "$TMP/machs.json" 2>&1 | head -1)"; fi
    else t_skip "sing-box validation of the at-home rule" "needs sing-box 1.13 or later"; fi
  else t_skip "sing-box validation of the macOS config" "sing-box not installed"; fi
else t_skip "macOS client config" "jq not installed"; fi

# ---------------------------------------------------------- iOS sing-box profile
group "iOS sing-box profile"
# The profile for sing-box MT is the only iOS REALITY setup that stays off the
# tunnel at home, where a tunnel left running took the router's Wi-Fi down.
if command -v jq >/dev/null; then
  R_UUID=$T_UUID_ALPHA R_HOST=vpn.example.org R_PORT=8443 R_SNI=www.example.com \
  R_PBK=$T_PUB R_SID=abcdef0123456789
  export R_UUID R_HOST R_PORT R_SNI R_PBK R_SID
  eval "$(sed -n '/^emit_ios_conf()/,/^}/p' "$REPO/ios/sing-box-profile.sh")"
  SSIDS=("Home" "Home 5G")
  IC=$(R_LAN=192.168.1.0/24 emit_ios_conf 2>/dev/null)
  if jq -e . >/dev/null 2>&1 <<<"$IC"; then t_pass "emits valid JSON"
  else t_fail "emits valid JSON"; fi
  eq "dials the port the link names" \
     "$(jq -r '.outbounds[]|select(.tag=="proxy")|.server_port' <<<"$IC")" "8443"
  eq "carries the uuid" "$(jq -r '.outbounds[]|select(.tag=="proxy")|.uuid' <<<"$IC")" "$T_UUID_ALPHA"
  # The phone's lookups go to an address inside the tunnel that only sing-box
  # answers, so they have to be hijacked before the home rules let traffic out.
  eq "the home rules come straight after the DNS hijack" \
     "$(jq -r '.route.rules | (map(.action == "hijack-dns") | index(true)) as $d
          | [.[$d + 1], .[$d + 2]] | map("\(.outbound) \(keys - ["outbound"] | join(","))") | join("; ")' <<<"$IC")" \
     "direct network_interface_address; direct wifi_ssid"
  eq "one matches the Wi-Fi interface's address against the home LAN" \
     "$(jq -c '.route.rules[] | select(has("network_interface_address")) | .network_interface_address' <<<"$IC")" \
     '{"wifi":["192.168.1.0/24"]}'
  eq "the other the Wi-Fi's name, spaces and all" \
     "$(jq -c '.route.rules[] | select(has("wifi_ssid")) | .wifi_ssid' <<<"$IC")" '["Home","Home 5G"]'
  eq "at home, lookups are answered by the network's own resolver" \
     "$(jq -r '[.dns.rules[] | "\(.action) \(.server) \(keys - ["action", "server"] | join(","))"] | join("; ")' <<<"$IC")" \
     "route local network_interface_address; route local wifi_ssid"
  eq "away, by the resolver behind the proxy" "$(jq -r '.dns.final' <<<"$IC")" "remote"
  eq "the home LAN still goes through the proxy while away" \
     "$(jq -r '[.route.rules[] | select(has("ip_cidr")) | "\(.outbound) \(.network) \(.ip_cidr | join(","))"] | join(";")' <<<"$IC")" \
     "proxy tcp 192.168.1.0/24"
  absent "leaves out the rule only command-line builds have" "$IC" "default_interface_address"
  absent "and the tun option the app does not implement"     "$IC" "strict_route"
  SSIDS=(); IN=$(emit_ios_conf 2>/dev/null)
  eq "no home LAN and no Wi-Fi name, no home rules" \
     "$(jq -r '[.route.rules[] | select(has("network_interface_address") or has("wifi_ssid"))] | length' <<<"$IN")" "0"
  eq "and no DNS rules either" "$(jq -r '.dns | has("rules")' <<<"$IN")" "false"
  SSIDS=("Home"); IS=$(emit_ios_conf 2>/dev/null)
  eq "a Wi-Fi name alone is enough to stay off the tunnel" \
     "$(jq -r '[.route.rules[] | select(.outbound == "direct") | keys - ["outbound"] | join(",")] | join(";")' <<<"$IS")" \
     "wifi_ssid;ip_is_private"
  if command -v sing-box >/dev/null && sb_at_least "$(sing-box version 2>/dev/null | awk 'NR==1{print $3}')" 1 13; then
    echo "$IC" >"$TMP/ios.json"
    succeeds "sing-box accepts the profile" sing-box check -c "$TMP/ios.json"
  else t_skip "sing-box validation of the iOS profile" "needs sing-box 1.13 or later"; fi
  # The script around it: where the profile lands, who can read it, and what
  # it refuses.
  mkdir -p "$TMP/phone" "$TMP/nolink"
  printf 'vless://%s@vpn.example.org:8443?security=reality&type=tcp&sni=www.example.com&pbk=%s&sid=abcdef0123456789&flow=xtls-rprx-vision#phone\n' \
    "$T_UUID_ALPHA" "$T_PUB" >"$TMP/phone/reality.url"
  printf '192.168.1.0/24\n' >"$TMP/phone/home-lan.txt"
  succeeds "writes a profile from a client directory" "$REPO/ios/sing-box-profile.sh" --ssid Home "$TMP/phone"
  eq "that only its owner can read" \
     "$(stat -c %a "$TMP/phone/sing-box-ios.json" 2>/dev/null || stat -f %Lp "$TMP/phone/sing-box-ios.json" 2>/dev/null)" "600"
  eq "with the home LAN the directory names" \
     "$(jq -c '[.route.rules[] | select(has("network_interface_address")) | .network_interface_address.wifi[]]' "$TMP/phone/sing-box-ios.json" 2>/dev/null)" \
     '["192.168.1.0/24"]'
  fails "leaves no half-written file behind" test -e "$TMP/phone/sing-box-ios.json.new"
  fails "refuses a link given as an argument"          "$REPO/ios/sing-box-profile.sh" "vless://$T_UUID_ALPHA@vpn.example.org:8443"
  fails "refuses a Wi-Fi name longer than 32 characters" "$REPO/ios/sing-box-profile.sh" --ssid "$(printf 'x%.0s' {1..33})" "$TMP/phone"
  fails "refuses a home LAN that is not private"       "$REPO/ios/sing-box-profile.sh" --home-lan 203.0.113.0/24 "$TMP/phone"
  fails "refuses a directory with no link in it"       "$REPO/ios/sing-box-profile.sh" "$TMP/nolink"
else t_skip "iOS sing-box profile" "jq not installed"; fi

# ------------------------------------------------------------------ home LAN
group "Home LAN"
# Both servers write it to home-lan.txt, and both clients route it into the
# tunnel, so a prefix that isn't a LAN would send real traffic the wrong way.
succeeds "accepts a /24 in 192.168/16"            lan_ok 192.168.1.0/24
succeeds "accepts one in 10/8"                    lan_ok 10.66.60.0/24
succeeds "accepts one in 172.16/12"               lan_ok 172.19.0.0/16
fails    "refuses a public prefix"                lan_ok 203.0.113.0/24
fails    "refuses one wider than its private block" lan_ok 192.168.0.0/15
fails    "refuses a bare address"                 lan_ok 192.168.1.10
fails    "refuses a host route"                   lan_ok 192.168.1.10/32
fails    "refuses an impossible octet"            lan_ok 192.168.300.0/24
fails    "refuses IPv6"                           lan_ok fd00::/64
fails    "refuses shell in the prefix"            lan_ok '192.168.1.0/24;id'
# The rule that keeps a client off the tunnel at home exists from sing-box
# 1.13, and an older build refuses the whole config over it.
succeeds "1.14.0 is at least 1.13"                sb_at_least 1.14.0 1 13
succeeds "so is 1.13.0 itself"                    sb_at_least 1.13.0 1 13
succeeds "and a 1.13 release candidate"           sb_at_least 1.13.0-rc.2 1 13
succeeds "and 2.0.0"                              sb_at_least 2.0.0 1 13
fails    "1.12.9 is not"                          sb_at_least 1.12.9 1 13
fails    "nor is something that isn't a version"  sb_at_least latest 1 13
fails    "nor an empty one"                       sb_at_least "" 1 13
make_fixture "$TMP/h"; enable_amnezia; enable_reality; load_config
eval "$(sed -n '/^gen_wg_conf()/,/^}/p;/^gen_awg_conf()/,/^}/p;/^gen_reality_url()/,/^}/p;/^gen_reality_env()/,/^}/p;/^write_client_files()/,/^}/p' "$REPO/server/vpnctl")"
ip() { printf '192.168.1.0/24 src 192.168.1.23\n'; }
load_client alpha; write_client_files
eq "the Linux server writes its LAN for clients" "$(cat "$CLIENTS/alpha/home-lan.txt" 2>/dev/null)" "192.168.1.0/24"
ip() { printf '203.0.113.0/24 src 203.0.113.5\n'; }
write_client_files
fails "and none when its address is public" test -e "$CLIENTS/alpha/home-lan.txt"
unset -f ip

# ------------------------------------------------------------- macOS DNS pin
group "macOS DNS pin"
# 'yanvpn up' rewrites every network service's DNS, so a wrong restore either
# strands the Mac on a resolver that worked only through a tunnel now gone, or
# quietly throws away a setting the user chose.
NS="$TMP/ns"; mkdir -p "$NS"
ns()     { cat "$NS/${1//\//_}"; }
ns_set() { printf '%s' "$2" >"$NS/${1//\//_}"; }
# networksetup, over one file per service holding its servers or "Empty".
networksetup() {
  case $1 in
    -listallnetworkservices)
      printf 'An asterisk (*) denotes that a network service is disabled.\nWi-Fi\nUSB 10/100 LAN\n*Bluetooth PAN\n' ;;
    -getdnsservers)
      if [[ $(ns "$2") == Empty ]]; then printf "There aren't any DNS Servers set on %s.\n" "$2"
      else ns "$2" | tr ' ' '\n'; fi ;;
    -setdnsservers)
      local svc=$2; shift 2; ns_set "$svc" "$*" ;;
  esac
}
flush_dns() { :; }
# Read by pin_dns, which is eval'd in below.
# shellcheck disable=SC2034
STATE_DIR="$TMP/dnsstate"
DNS_SAVED="$TMP/dnsstate/dns.saved"; DNS_PIN=1.1.1.1
eval "$(sed -n '/^services()/p;/^dns_of()/p;/^recorded()/p;/^pin_dns()/,/^}/p;/^unpin_dns()/,/^}/p' \
          "$REPO/client/macos/yanvpn")"
ns_set Wi-Fi Empty; ns_set "USB 10/100 LAN" "192.168.1.53 192.168.1.54"; ns_set "Bluetooth PAN" Empty
pin_dns
eq "points a service into the tunnel"   "$(ns Wi-Fi)" "$DNS_PIN"
eq "points every enabled service there" "$(ns "USB 10/100 LAN")" "$DNS_PIN"
eq "leaves a disabled service alone"    "$(ns "Bluetooth PAN")" "Empty"
# Pinning again, as after a crash, must not record the pin as the original.
pin_dns
unpin_dns
eq "gives DHCP back where DHCP was"     "$(ns Wi-Fi)" "Empty"
eq "restores servers set by hand"       "$(ns "USB 10/100 LAN")" "192.168.1.53 192.168.1.54"
fails "forgets the saved settings once restored" test -e "$DNS_SAVED"
pin_dns; ns_set Wi-Fi 203.0.113.53; unpin_dns
eq "keeps a change made while connected" "$(ns Wi-Fi)" "203.0.113.53"
ns_set Wi-Fi "$DNS_PIN"; pin_dns; unpin_dns
eq "keeps a pin that was the setting before" "$(ns Wi-Fi)" "$DNS_PIN"
succeeds "restoring with nothing saved is fine" unpin_dns
unset -f networksetup flush_dns ns ns_set

group "macOS tunnel detection"
# sing-box picks its own utunN, so the tunnel is found by its address -- and a
# tun that merely exists is not one the internet is routed into.
ifconfig() {
  printf 'lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> mtu 16384\n\tinet 127.0.0.1 netmask 0xff000000\n'
  printf 'utun3: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1380\n\tinet6 fe80::1%%utun3 prefixlen 64\n'
  printf 'utun4: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 9000\n\tinet 172.19.0.1 --> 172.19.0.1 netmask 0xfffffffc\n'
}
route() { printf '   route to: 1.1.1.1\n  interface: %s\n' "$FAKE_ROUTE_IF"; }
# Read by tun_if, which is eval'd in below.
# shellcheck disable=SC2034
TUN_ADDR=172.19.0.1
eval "$(sed -n '/^tun_if()/,/^}/p;/^tunnel_routed()/,/^}/p' "$REPO/client/macos/yanvpn")"
eq "finds the tun by its address" "$(tun_if)" "utun4"
FAKE_ROUTE_IF=utun4; succeeds "routed once the internet goes into it" tunnel_routed
FAKE_ROUTE_IF=en0;   fails    "not routed while traffic still leaves by Wi-Fi" tunnel_routed

# At home nothing is tunnelled, and 'status' has to say so rather than report
# DNS going through a tunnel that is sitting idle.
eval "$(sed -n '/^home_lan()/,/^}/p;/^in_prefix()/,/^}/p;/^at_home()/,/^}/p' "$REPO/client/macos/yanvpn")"
succeeds "an address inside the prefix"   in_prefix 192.168.18.7 192.168.18.0/24
fails    "one in the next network over"   in_prefix 192.168.19.7 192.168.18.0/24
succeeds "one inside a wider prefix"      in_prefix 10.130.4.9 10.128.0.0/9
fails    "and one just outside it"        in_prefix 10.127.255.255 10.128.0.0/9
printf '{"route":{"rules":[{"action":"sniff"},{"default_interface_address":["192.168.18.0/24"],"outbound":"direct"}]}}' >"$TMP/home.json"
printf '{"route":{"rules":[{"action":"sniff"}]}}' >"$TMP/nohome.json"
ifconfig() {
  printf 'en0: flags=8863<UP,BROADCAST,RUNNING> mtu 1500\n\tinet 192.168.18.7 netmask 0xffffff00 broadcast 192.168.18.255\n'
  printf 'utun4: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 9000\n\tinet 172.19.0.1 --> 172.19.0.1 netmask 0xfffffffc\n'
}
SB_CONF="$TMP/home.json";   eq       "reads the home LAN from the config"                  "$(home_lan)" "192.168.18.0/24"
SB_CONF="$TMP/home.json";   succeeds "at home when the Mac holds an address on that LAN"   at_home
SB_CONF="$TMP/nohome.json"; fails    "never at home for a config without the rule"         at_home
SB_CONF="$TMP/missing.json"; fails   "nor when the config can't be read"                   at_home
ifconfig() { printf 'en0: flags=8863<UP,BROADCAST,RUNNING> mtu 1500\n\tinet 10.130.4.9 netmask 0xfffff000 broadcast 10.130.15.255\n'; }
SB_CONF="$TMP/home.json";   fails    "not at home on another network"                      at_home
unset -f ifconfig route

# ------------------------------------------------------------- client helpers
group "Client port selection"
mkdir -p "$TMP/cl"
printf '[Peer]\nEndpoint     = vpn.example.org:51820\n' >"$TMP/cl/wg.conf"
printf '[Peer]\nEndpoint     = vpn.example.org:443\n'   >"$TMP/cl/awg.conf"
conf_for() { [[ $1 == wg ]] && echo "$TMP/cl/wg.conf" || echo "$TMP/cl/awg.conf"; }
endpoint_port() { awk '/^\s*Endpoint/{split($3,a,":"); print a[2]; exit}' "$(conf_for "$1")"; }
eval "$(sed -n '/^ports_for()/,/^}/p' "$REPO/client/linux/yanvpn")"
eq "wg port derived from its config"  "$(WG_PORTS='' ports_for wg)"  "51820"
eq "awg port derived from its config" "$(AWG_PORTS='' ports_for awg)" "443"
eq "site-local override wins" "$(WG_PORTS='1 2 3' ports_for wg)" "1 2 3"

group "Transport selection"
# A REALITY-only install must not fall back to a WireGuard config left behind
# by an earlier full install.
eval "$(sed -n '/^enabled()/p;/^have_wg()/p' "$REPO/client/linux/yanvpn")"
# Read by have_wg, which is eval'd in above.
# shellcheck disable=SC2034
WG_CONF="$TMP/cl/wg.conf"
unset TRANSPORTS
succeeds "by default every transport is enabled" enabled awg
succeeds "by default a WireGuard config is used"  have_wg
# Read by enabled, which is eval'd in above.
# shellcheck disable=SC2034
TRANSPORTS=reality
succeeds "reality-only keeps REALITY"             enabled reality
fails    "reality-only drops AmneziaWG"           enabled awg
fails    "reality-only ignores a WireGuard config" have_wg
unset TRANSPORTS

# ------------------------------------------------------- transport ordering
group "Transport ordering"
# A corrupted state file must never yield an empty or bogus order: cmd_up would
# then match no case branch and report "nothing got through" without trying.
# Both are read by transport_order, which is eval'd in below.
# shellcheck disable=SC2034
STATE=/nonexistent
# shellcheck disable=SC2034
load_state() { LAST=${FAKE_LAST:-}; }
eval "$(sed -n '/^transport_order()/,/^}/p' "$REPO/client/linux/yanvpn")"
eq "no state falls back to full order"   "$(FAKE_LAST=""        transport_order | tr '\n' ' ')" "wg awg reality "
eq "known transport leads"               "$(FAKE_LAST="awg"     transport_order | tr '\n' ' ')" "awg wg reality "
eq "reality leads when it worked last"   "$(FAKE_LAST="reality" transport_order | tr '\n' ' ')" "reality wg awg "
eq "garbage state falls back safely"     "$(FAKE_LAST="GARBAGE" transport_order | tr '\n' ' ')" "wg awg reality "
eq "multi-word garbage falls back too"   "$(FAKE_LAST="wg awg"  transport_order | tr '\n' ' ')" "wg awg reality "
eq "explicit transport wins"             "$(transport_order awg | tr '\n' ' ')" "awg "
unset -f load_state

# ------------------------------------------------------ endpoint re-resolution
group "Endpoint re-resolution"
# WireGuard resolves an endpoint hostname once. If the server's address rotates
# -- which this deployment saw happen within an hour -- a live tunnel keeps
# sending to the dead one, and it reads as the network blocking you.
eval "$(sed -n '/^needs_reresolve()/,/^}/p' "$REPO/client/linux/yanvpn")"
succeeds "re-points when the address moved"   needs_reresolve vpn.example.org 198.51.100.7 203.0.113.8
fails    "leaves an unchanged address alone"  needs_reresolve vpn.example.org 198.51.100.7 198.51.100.7
fails    "skips a literal IPv4 endpoint"      needs_reresolve 203.0.113.9 203.0.113.9 203.0.113.9
# Acting on a failed lookup would break a tunnel that is currently working.
fails    "does nothing when resolution fails" needs_reresolve vpn.example.org 198.51.100.7 ""
fails    "does nothing with no current peer"  needs_reresolve vpn.example.org "" 203.0.113.8
fails    "skips a literal IP even if it moved" needs_reresolve 203.0.113.9 203.0.113.9 198.51.100.4

# ------------------------------------------------------------- tunnel watchdog
group "Tunnel watchdog"
eval "$(sed -n '/^handshake_is_stale()/,/^}/p;/^should_reconnect()/,/^}/p' "$REPO/client/linux/yanvpn")"
# Read by handshake_is_stale, which is eval'd in above.
# shellcheck disable=SC2034
HANDSHAKE_DEAD_AFTER=300
NOW=1000000
# PersistentKeepalive refreshes a working handshake every couple of minutes,
# so anything older than five is dead rather than merely quiet.
fails    "a fresh handshake is not stale"     handshake_is_stale $((NOW - 30))  "$NOW"
fails    "two minutes old is still fine"      handshake_is_stale $((NOW - 120)) "$NOW"
succeeds "ten minutes old is stale"           handshake_is_stale $((NOW - 600)) "$NOW"
succeeds "never handshook counts as stale"    handshake_is_stale 0 "$NOW"
succeeds "empty handshake counts as stale"    handshake_is_stale "" "$NOW"
# Reconnecting on a single stale reading would tear down tunnels that are
# simply waking up from suspend.
fails    "one strike does not reconnect"      should_reconnect 1
succeeds "two strikes reconnects"             should_reconnect 2
succeeds "more strikes still reconnects"      should_reconnect 5

# Intent is what stops a watchdog resurrecting a tunnel you took down.
group "Connection intent"
ST="$TMP/state"
save_state() { printf 'LAST=%s\nLAST_PORT=%s\nWANTED=%s\n' "$1" "${2:-}" "${3:-yes}" >"$ST"; }
# LAST/LAST_PORT mirror the real load_state; only WANTED is asserted on here.
# shellcheck disable=SC2034,SC1090
load_state() { LAST=; LAST_PORT=; WANTED=; [[ -r $ST ]] && source "$ST"; : "${WANTED:=no}"; }
save_state awg 443
load_state; eq "connecting records intent"  "$WANTED" "yes"
save_state awg 443 no
load_state; eq "disconnecting clears it"    "$WANTED" "no"
rm -f "$ST"; load_state
eq "absent state means not wanted"          "$WANTED" "no"
unset -f save_state load_state

# --------------------------------------------------------------- health checks
group "Health check"
HT="$TMP/health"; mkdir -p "$HT/etc/yanvpn"
printf 'WG_IF="wg0"\nAWG_IF="awg0"\nWG_NET4="10.66.66"\nREALITY_PORT="443"\nENDPOINT=""\n' \
  >"$HT/etc/yanvpn/config"
sed "s#^CONF=/etc/yanvpn/config#CONF=$HT/etc/yanvpn/config#; \
     s#/etc/amnezia/amneziawg/#$HT/none/#; s#/etc/sing-box/config.json#$HT/none.json#; \
     s#/etc/yanvpn/duckdns.env#$HT/none.env#" "$REPO/server/health.sh" >"$HT/h.sh"
HOUT=$(bash "$HT/h.sh" -v -n 2>&1); HRC=$?
eq       "reports unhealthy when nothing is up" "$HRC" "1"
contains "names the missing interface" "$HOUT" "wg0 interface missing"
absent   "dry-run changes nothing"     "$HOUT" "repairing "
contains "dry-run says what it would do" "$HOUT" "would repair"

# ---------------------------------------------------------------------- report
printf '\n%s%d passed, %d failed, %d skipped%s\n' \
  "$BOLD" "$PASS" "$FAIL" "$SKIP" "$RST"
[[ $FAIL -eq 0 ]] || exit 1
