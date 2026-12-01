# yanvpn

A personal VPN: one always-on server in your house, an iOS phone and a Linux,
Windows or macOS laptop as clients. The server can run Ubuntu or Windows.
Built for a network that filters DNS, firewalls outbound traffic, **and blocks
WireGuard**.

## Why WireGuard alone isn't enough

WireGuard is trivial to fingerprint. Every handshake initiation begins with the
byte `0x01` followed by three zero bytes, and the packet is always exactly 148
bytes long. One DPI rule catches that on any port, which is why moving
WireGuard to 443 doesn't help — the giveaway is the *content*, not the port.

So yanvpn installs three transports and falls back between them:

| Transport | Wire | How it hides | Cost |
| --- | --- | --- | --- |
| **WireGuard** | UDP 51820 | Nothing. Fastest. | Blocked wherever DPI looks; LAN-only unless you forward its port. |
| **AmneziaWG** | UDP 443 | WireGuard fork: the four fixed header bytes become random per-deployment values, and junk packets pad the handshake so the size signature dies too. Same crypto, same speed. | Still UDP. Dies if all UDP is dropped. |
| **VLESS + REALITY** | TCP 443 | Proxies the real TLS handshake to a genuine public site, so a middlebox sees that site's **real certificate** with a valid chain. Active probes get handed the real site. | TCP: lower throughput, head-of-line blocking on lossy links. |

`yanvpn up` tries them fastest-first and remembers what worked.
`yanvpn doctor` probes all of them and tells you what the network actually blocks.

**DNS filtering** is solved separately and by construction. Linux-server clients
resolve through tunnel-only `dnsmasq`; Windows-server clients send public DNS
queries through the full tunnel. Either way, the local resolver never sees a
query.

## Setup

Choose the setup for the operating system on the home server. The original
Linux instructions follow below; for a Windows-only setup, use this native path.

### Native Windows server and Windows laptop (no WSL)

Run all commands below in **PowerShell as Administrator**. Windows refuses to run
scripts by default, so each block starts by allowing them for that window only:
`-Scope Process` changes nothing that outlives it, which is also why a new
window needs the line again. On the Windows home server:

```powershell
cd C:\path\to\yanvpn
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
.\server\windows\preflight.ps1
.\server\windows\install.ps1 -Endpoint YOUR.PUBLIC.IP.OR.HOSTNAME
& "$env:ProgramData\yanvpn\vpnctl.ps1" add phone
& "$env:ProgramData\yanvpn\vpnctl.ps1" add laptop
```

The installer uses only native Windows components: the official WireGuard and
AmneziaWG Windows services, Windows NAT/firewall rules, and the Windows sing-box
binary under Task Scheduler. It does not install or use WSL. On Windows Home,
where the WinNAT provider is absent, it uses built-in Internet Connection
Sharing for AmneziaWG and disables plain WireGuard; AmneziaWG remains the fast
transport and HTTPS remains the automatic fallback.

If another Caddy-hosted HTTPS site already owns TCP 443, the installer detects
it and adds a private VLESS-over-WebSocket route behind that site instead of
displacing it. The existing site keeps its normal HTTPS behaviour and the VPN
shares its valid certificate and port.

In the router, reserve the server's LAN address and forward **UDP 443**, **TCP
443**, and optionally **UDP 51820** to it. UDP 443 is AmneziaWG, TCP 443 is
REALITY, and UDP 51820 is plain WireGuard.

Copy `%ProgramData%\yanvpn\clients\laptop` from the server to this laptop, then
on the laptop:

```powershell
cd C:\path\to\yanvpn
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
.\client\windows\install.ps1 C:\path\to\copied\laptop
yanvpn up
yanvpn status
```

`yanvpn up` tries each transport enabled by the server, fastest first, and
remembers that the VPN is wanted. A two-minute scheduled health check reconnects through the fallback
ladder after two failed checks. `yanvpn down` records that the disconnect was
intentional.

For the iPhone, open the three `*-qr.png` files in
`%ProgramData%\yanvpn\clients\phone` on the server and scan each with the app
listed in [ios/README.md](ios/README.md). QR codes are rendered locally; their
private keys are never sent to a web service.

For a changing home IP, create a DuckDNS name and then run:

```powershell
cd C:\path\to\yanvpn
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
.\server\windows\install-ddns.ps1 -Subdomain YOURNAME -Token YOUR_DUCKDNS_TOKEN
& "$env:ProgramData\yanvpn\vpnctl.ps1" qr phone
```

Reinstall the laptop profile and rescan the phone profiles after changing the
endpoint. The DuckDNS token and all VPN private keys are ACL-restricted under
`%ProgramData%\yanvpn`.

For an existing A record hosted by Vercel, use
`server/windows/install-vercel-ddns.ps1` on the home server. It accepts a
team-scoped token through standard input, encrypts it with Windows DPAPI, and
restricts its directory to SYSTEM and Administrators. In an Administrator
PowerShell terminal, provide your domain, subdomain, team slug, and the token's
actual expiry date:

```powershell
$dnsToken = Read-Host 'Vercel token' -AsSecureString
[Net.NetworkCredential]::new('', $dnsToken).Password |
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\server\windows\install-vercel-ddns.ps1 -Domain example.com -Subdomain vpn -TeamSlug your-team -TokenExpires 2027-09-15 -TokenFromStdin
$dnsToken = $null
```

The `yanvpn-vercel-ddns` SYSTEM task checks every five minutes and after boot.
It requires two public-IP services to agree and updates only the value of the
existing, pinned A record. It does not create or delete DNS records. Client
profiles continue using the same hostname. Renew the token before expiry by
running the installer again with its replacement. Check the task's last result
and `%ProgramData%\yanvpn\ddns\vercel-ddns-status.json` for update status.

### Linux server

### 1. Check you're reachable — on the server

Copy this repo to the server machine, then **on the server**:

```bash
cd ~/yanvpn && ./server/preflight.sh
```

Run it on the server itself, not the laptop — the LAN address it reports is the
one your router needs to forward to, and it differs per machine.

If you already ran it from another machine in the same house, the CGNAT verdict
carries over — that's a property of the house, not the machine — but you still
need this machine's LAN address, which is what the router forwards to.

### 2. Forward ports on your router

To the **server's** LAN address from step 1, and give that machine a **static
DHCP lease** so it never moves:

| Protocol | Port | For |
| --- | --- | --- |
| **TCP/UDP** | **443** | REALITY (TCP) and AmneziaWG (UDP) |

One rule, one port, two protocols — that is the whole external footprint. If
your router's form separates TCP and UDP, make it two rules; both are needed.

You can also forward UDP 51820 (plain WireGuard) and UDP 53 (a fallback for
captive portals), but neither is required, and an open port 53 attracts
DNS-amplification scanners permanently. Start with 443 only and add the others
only if `yanvpn doctor` shows you need them.

### 3. Install, on the server

If the server is a laptop, prepare it first — closing the lid otherwise
suspends the machine and takes every tunnel with it:

```bash
sudo ./server/macbook-prep.sh
```

Then:

```bash
sudo ./server/install.sh
sudo ./server/install-amnezia.sh
sudo ./server/install-reality.sh
```

Order matters — the first writes the config and registry the other two extend.

`install-amnezia.sh` mints a random obfuscation profile (header magic values,
junk packet counts) unique to your install, so no two yanvpn deployments look
alike to a classifier. It also hands UDP 443/53 over from WireGuard to
AmneziaWG, since on any network where those ports mattered, the obfuscated
transport is the one with a chance.

`install-reality.sh` picks a mask site by standing up a throwaway REALITY
server/client pair on loopback per candidate and requiring real traffic through
it. TLS 1.3 + HTTP/2 support is necessary but not sufficient — `www.microsoft.com`
passes that check and still cannot serve as a handshake target, which costs an
afternoon to discover because a rejected client is transparently handed the real
site's genuine certificate. It then pins the client to the same sing-box build so
both ends agree on the config schema.

### 4. Create clients

```bash
sudo vpnctl add phone
sudo vpnctl add laptop
```

One command produces configs for **every** installed transport and prints a QR
code for each. iOS needs a different app per transport — see
[ios/README.md](ios/README.md).

For the laptop, copy the whole directory:

```bash
ssh you@your-server 'sudo tar -C /etc/yanvpn/clients -czf - laptop' | tar -xzf -
sudo ./client/linux/install.sh laptop/
```

`/etc/yanvpn` is 0700, so a plain `scp` cannot read it and root SSH is usually
disabled. Piping through `sudo tar` on the far side avoids both.

#### REALITY only, on a Linux laptop

To skip WireGuard and AmneziaWG entirely, the laptop needs nothing but the
client's REALITY link. Print it on the server — on a Linux server:

```bash
sudo vpnctl show laptop reality
```

or on a Windows server, in an Administrator PowerShell. Windows' default
execution policy refuses to run the script, so bypass it for this one process:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\yanvpn\vpnctl.ps1" show laptop reality
```

Then on the laptop, pasting the link when asked:

```bash
sudo ./client/linux/install.sh --reality-only
```

The prompt hides what you paste, and the installer refuses the link as an
argument: it is a credential, and sudo logs its command line. A client
directory copied from either server works too (`--reality-only laptop/`).
`yanvpn up` then dials REALITY alone, and its messages name the port it really
uses — 8443, against a Windows server in Dual mode. A pasted link doesn't say
what the home LAN is, so add `--home-lan` to reach it ([below](#reaching-the-home-lan)).

#### REALITY only, on a Mac

A Mac gets REALITY and nothing else. Its installer takes the same link, pasted
when asked, or a directory holding the client's `reality.url`,
`sing-box-version.txt` (which pins the server's sing-box build) and
`home-lan.txt` (the [home LAN](#reaching-the-home-lan)). From a Windows server
those three files are all the Mac needs. Keep them under `.client-secrets/`,
which git ignores:

```bash
mkdir -m 700 -p .client-secrets/mac
for f in reality.url sing-box-version.txt home-lan.txt; do
  scp "you@your-server:C:/ProgramData/yanvpn/clients/mac/$f" .client-secrets/mac/
done
sudo ./client/macos/install.sh .client-secrets/mac
```

Then `sudo yanvpn up`, `status` and `down` work as on Linux; macOS has no
`doctor` or watcher yet. The installer refuses to finish unless the server's
sing-box build accepts the config and actually starts it.

sing-box on macOS routes every public address range into its tunnel but leaves
the local network alone, and the resolver DHCP hands out usually lives there,
so lookups would keep going to it. `yanvpn up` therefore points every network
service's DNS at 1.1.1.1, which sing-box catches inside the tunnel, and
`yanvpn down` puts back exactly what each service had. sing-box looks the
server itself up through that same resolver, but sends the query straight out
of the network interface rather than into its own tunnel. It does not use
DNS-over-HTTPS for this: a DNS-filtering network blocks public DoH resolvers
first, and one that answered plain DNS to anyone still reset every DoH
connection, so the server could never be found. If the Mac restarts while
connected, DNS stays on 1.1.1.1 — which still resolves, just outside the
tunnel — until `sudo yanvpn down`.

#### Reaching the home LAN

REALITY keeps private addresses on whatever network you're on: in a café,
192.168.x.x is the café's. The exception is the server's own LAN, which both
servers write to `home-lan.txt` in each client directory. The Mac and Linux
clients send it through the tunnel, so `ssh` to a machine at home works from
anywhere (TCP only: Vision carries nothing else). At home that LAN is directly
connected, and a connected route is more specific than any route sing-box adds,
so traffic there never touches the tunnel. A Windows laptop gets the same rule
in the server's `reality.json`; WireGuard and AmneziaWG carry every address
already.

Given only a link, or a client directory from before `home-lan.txt`, name the
LAN yourself:

```bash
sudo ./client/macos/install.sh --home-lan 192.168.1.0/24 .client-secrets/mac
```

#### At home

Don't leave the tunnel up at home. The server is in the house, so from inside
the only way to it is out to the house's public address and back in through
the router (hairpin NAT), and everything it carries then leaves through the
router a second time. A Nokia gateway did not survive that. Within half a
minute of a connected client coming home, its Wi-Fi went down for the whole
house, came back a minute or two later, and often went down a second time. A
short test through the hairpin is fine; a tunnel left running is not.

The Mac client stays off the tunnel by itself when it knows the home LAN
(`home-lan.txt` or `--home-lan`): while the Mac's own address is on that LAN,
sing-box sends everything straight out, DNS included, and `yanvpn status` says
so. It needs sing-box 1.13 or later, and it takes any other network with the
same numbering for home. Every other client has to be switched off before it
gets home:

- **WireGuard and AmneziaWG on iOS**: On-Demand, with the home network under
  Excluded SSIDs ([ios/README.md](ios/README.md)).
- **A REALITY app on iOS**: sing-box MT stays off by itself with the profile
  `ios/sing-box-profile.sh` writes ([ios/README.md](ios/README.md)). Streisand
  documents no such rule, so switch it off by hand.
- **A Linux or Windows laptop**: `yanvpn down`.

### 5. Pin down a stable address

```bash
sudo ./server/install-ddns.sh
```

Your home IP will change eventually, and when it does the failure looks
identical to a firewall block. Don't skip this.

## Daily use

```bash
sudo yanvpn up        # WireGuard -> AmneziaWG -> REALITY, fastest that works
sudo yanvpn status
sudo yanvpn down
sudo yanvpn doctor    # run this on the network giving you trouble
```

A timer runs `yanvpn watch` every two minutes, covering the two things that go
wrong *after* a successful connect:

**The server's address moves.** WireGuard resolves an endpoint hostname exactly
once, when the peer is configured. A rotated IP leaves a live tunnel sending
where nobody answers — the interface stays up, handshakes fail, and it reads as
the network blocking you rather than as stale DNS. `watch` re-resolves and
re-points the peer. It never acts on a failed lookup, since reacting to a DNS
hiccup would break a tunnel that is currently fine.

**The transport dies.** Failover otherwise runs only at `yanvpn up` time, so a
tunnel that dies mid-session stays dead however long you sit there. `watch`
treats a handshake older than five minutes as dead — long enough to ride out a
suspend, short enough to act before you notice — and reconnects through the
full fallback ladder after two consecutive failures rather than one, so waking
from suspend does not tear down a link that is about to recover.

It keys off intent, not status: `yanvpn down` records that you want to be
offline, so nothing resurrects a tunnel you deliberately took down. REALITY
needs no re-resolution of its own — sing-box resolves per connection attempt.

`doctor` is the useful one. It probes each transport on each port and then
interprets the result: whether they're fingerprinting WireGuard specifically,
dropping all UDP, or the server is simply unreachable.

## Managing clients

```bash
sudo vpnctl list                 # who exists, last handshake per transport
sudo vpnctl add tablet
sudo vpnctl remove tablet        # revokes on all three at once
sudo vpnctl qr phone awg         # reprint one transport's QR
sudo vpnctl show laptop reality  # print the vless:// link
sudo vpnctl status               # which transports are up
sudo vpnctl regen                # rebuild every config from the registry
sudo vpnctl backup               # save keys + registry before you need them
sudo vpnctl restore <file>       # rebuild a dead server from that backup
```

## Updating a running server

Pull, then apply — in that order, and always with git:

```bash
ssh you@server 'cd ~/yanvpn && git pull'
ssh you@server -t 'cd ~/yanvpn && sudo ./server/update.sh -n'   # what would change
ssh you@server -t 'cd ~/yanvpn && sudo ./server/update.sh'      # do it
```

Do **not** rsync a working tree over the server's checkout. Git will keep
reporting the old commit while the files are something else, so `update.sh`
can only tell you which commit it *thinks* it is installing. It warns when it
detects this, but the fix is to not create the situation.

Installs the management tooling and rebuilds every generated config from the
client registry. Deliberately narrow: it does not install packages, mint keys,
or re-run the installers — that is one-time setup, and quietly re-running it is
how a working deployment gets surprised. Clients are unaffected, because their
keys live in `/etc/yanvpn` and all protocol configs are regenerated from them.

## Keeping it healthy

```bash
sudo ./server/install-health.sh
```

Installs a check that runs every 5 minutes and repairs what it finds. It exists
because systemd's "active" does not mean "working" here: `wg-quick` and
`awg-quick` are oneshots with `RemainAfterExit`, so a dead userspace
`amneziawg-go` leaves the unit reporting active while the tunnel is gone. It
verifies the interfaces really exist, that sing-box is really listening, that
tunnel DNS answers a real query, and that the DDNS record still matches your
public IP — re-pushing it if it has drifted.

```bash
sudo yanvpn-health -v      # run by hand
sudo yanvpn-health -n      # check only, change nothing
journalctl -t yanvpn-health --since today
```

## Back up before you need to

```bash
sudo vpnctl backup
```

It defaults to the home directory of whoever ran it, owned by them, so you can
actually copy it off. Naming a path under `/root` produces a file your own user
cannot read — which is how a backup ends up stranded on the disk it exists to
protect.

`/etc/yanvpn` holds the only irreplaceable state: server keys, the obfuscation
profile, and every client's keys. Everything else is regenerated. Copy that file
somewhere off the server — a backup that dies with the disk is not a backup.
Restoring keeps existing clients working, so nobody re-scans a QR code.

`/etc/yanvpn/clients/<name>/meta` is the single source of truth. Every protocol
config is *regenerated* from it rather than edited in place, so adding a
transport later needs only `vpnctl regen` — no re-issuing clients.

## When it won't connect

Run `sudo yanvpn doctor` **on the failing network**, then read its verdict.

Before blaming the firewall, prove the server works: connect from your phone's
cellular hotspot. If that fails too, the problem is at home.

**Testing from inside your own house depends on hairpin NAT** — whether your
router will route a packet addressed to your own public IP back to a machine on
the same LAN. Support varies: some routers do it for TCP only, some for both,
some not at all. The Nokia Beacon this was built against does both, long
enough for a test: a tunnel left running through it brought the Wi-Fi down
([At home](#at-home)).

**Beware how you test this.** Hairpin NAT normally rewrites the *source* address
as well as the destination, usually to the router's own LAN address — otherwise
the server would reply straight to the client, and the client would discard a
reply arriving from an address it never contacted. So a packet capture filtered
on the client's LAN address shows nothing arriving and looks like conclusive
proof that hairpin is broken, while the traffic is in fact arriving from the
router. This exact mistake was made here and believed for two days.

Filter on the destination port and accept any source:

```bash
sudo tcpdump -ni <wan-if> -l 'udp port 443'
```

Better still, skip packet archaeology: bring a tunnel up and check whether it
handshakes. `awg show yanvpn latest-handshakes` is unambiguous where a capture
is easy to misread.

Note also that from inside the house, "my exit IP is my home IP" proves nothing
— that is the answer whether or not the tunnel is up. Check the interface and
the handshake age instead.

If hairpin genuinely doesn't work on your router, dial the server directly:

```bash
sudo yanvpn pin <server-LAN-ip>
```

Then `sudo yanvpn pin <your-public-ip-or-ddns-name>` to switch back before you
leave. The real test is always from cellular.

Common causes, in the order they actually occur:

1. **Public IP changed** — step 5.
2. **Port forward missing.** TCP 443 for REALITY is its own rule.
3. **Endpoint hostname filtered** — `sudo yanvpn pin <your.home.ip>` skips DNS.
4. **Large transfers stall, pings fine** — MTU. Drop `MTU` in the client conf
   from 1380 to 1280.
5. **REALITY fails, others work** — check the server clock. REALITY does a real
   TLS 1.3 handshake and clock skew breaks it in a way that looks like censorship.

### If even REALITY is blocked

You're on a network that permits only authenticated HTTP through a corporate
proxy. Nothing here will help; that needs a proxy-aware transport, and at that
point you should be asking whether you're meant to be bypassing it at all.

### Behind CGNAT

If `preflight.sh` on the server reports CGNAT, your ISP shares one public IP
across customers and nothing can be forwarded to you. Ask your ISP for a public
IPv4 address (often free), use IPv6 if they provide it, or relay through a cheap
VPS.

## Tests

```bash
./test/run-tests.sh
```

Unprivileged and offline. It builds a throwaway `/etc` tree and exercises every
path that generates configuration, because every bug that actually cost time on
this project was in generation and invisible to `bash -n`: a multi-word value
written unquoted, a `read` returning 1 at EOF under `set -e`, peers built from
the wrong transport's keys, and a sing-box config that passed `check` but would
not start. The suite is mutation-tested — reintroducing each of those bugs makes
it fail.

## Layout

```
common/
  amneziawg-setup.sh  acquires AmneziaWG (PPA or source build), used by both ends
  reality-link.sh     parses and validates a REALITY link, for both client installers
server/
  lib.sh              shared state + config generation for all transports
  preflight.sh        reachability + CGNAT detection
  macbook-prep.sh     lid/sleep/Wi-Fi-powersave fixes for a laptop server
  health.sh           what runs every 5 minutes; verifies and self-heals
  install-health.sh   installs health.sh plus its timer
  update.sh           apply this checkout to an already-running server
  install.sh          base: WireGuard, NAT, tunnel DNS
  install-amnezia.sh  AmneziaWG obfuscation
  install-reality.sh  VLESS + REALITY via sing-box
  install-ddns.sh     DuckDNS on a systemd timer
  vpnctl              client management across all transports
  windows/            native Windows server, client registry, NAT, and DDNS
client/linux/
  install.sh          installs whichever transports the server offered, or REALITY alone
  yanvpn              connect / doctor / fallback
client/macos/
  install.sh          REALITY only: sing-box, its config, and an on-demand launchd job
  yanvpn              up / down / status, with DNS sent through the tunnel
client/windows/       native Windows installer and fallback CLI (no WSL)
ios/README.md         which app per transport
ios/sing-box-profile.sh  a sing-box MT profile that tunnels nothing at home
```

### A note on AmneziaWG packaging

The Amnezia PPA lags new Ubuntu releases — on 26.04 "resolute" it publishes
nothing. `common/amneziawg-setup.sh` checks whether the PPA actually has your
codename and builds `amneziawg-tools` + `amneziawg-go` from source when it
doesn't. A source build has no kernel module, so it also installs a userspace
shim and a systemd unit that the packages would otherwise have provided.

## Notes

- Each client gets a separate keypair **and** preshared key per WireGuard-family
  transport, plus its own UUID for REALITY. Nothing is shared between clients.
- Private keys live on the server under `/etc/yanvpn/clients/` (0600) so configs
  can be reissued. Delete a client directory's key files once installed if you'd
  rather not keep them; `vpnctl regen` will then no longer rebuild that client.
- `vpnctl remove` revokes across all three transports and applies immediately.
- The tunnel is IPv4-only, but client configs route `::/0` into it anyway, to
  blackhole IPv6 so a dual-stack network can't leak around the VPN.
- Traffic exits from your home IP and is visible to your home ISP. This is a
  bypass and a private exit, not anonymity.
- Obfuscation hides *what protocol* you're speaking, not *that you're sending
  traffic*. A network operator can still see a steady encrypted flow to one
  address. Check the acceptable-use policy of whatever network you're on.

## License

[MIT](LICENSE). Use it, change it, ship it — just keep the notice.

The software this orchestrates keeps its own licences: WireGuard and
AmneziaWG are GPLv2, sing-box is GPLv3. yanvpn invokes them as separate
programs rather than incorporating their code, so nothing here constrains
what you do with these scripts.
