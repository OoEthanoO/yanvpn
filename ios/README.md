# iOS client

Nothing to install from this repo — iOS uses off-the-shelf apps. But each
transport needs a *different* app, because the official WireGuard app speaks
only plain WireGuard.

| Transport | App | Cost | Use it when |
| --- | --- | --- | --- |
| WireGuard | **WireGuard** | free | Home, cellular, any permissive network. Fastest. |
| AmneziaWG | **AmneziaWG** | free | The network blocks WireGuard but allows UDP. |
| VLESS + REALITY | **sing-box MT**, **Streisand**, or **V2Box** | free | Everything else fails, or all UDP is blocked. |

Install at least AmneziaWG and one REALITY app before you go anywhere you
expect trouble — you can't download them from behind the block.

## Setup

On the server, `sudo vpnctl add phone` prints a labelled QR code per transport.
Scan each into its matching app:

- **WireGuard** — tap **+** → *Create from QR code*
- **AmneziaWG** — tap **+** → *Scan QR code* (it reads the same config format
  plus the obfuscation parameters)
- **Streisand / V2Box** — import from QR, or paste the `vless://` link from
  `sudo vpnctl show phone reality`
- **sing-box MT** — takes a whole profile rather than the bare link, which is
  what lets it stay off the tunnel at home:
  [below](#reality-that-stays-off-the-tunnel-at-home)

To reprint one later: `sudo vpnctl qr phone awg`.

Verify each works by visiting a "what's my IP" site — it should show your home IP.

## Turn on On-Demand (WireGuard and AmneziaWG)

Without it you'll forget to connect on exactly the networks where you need it.

Tap the tunnel → **Edit** → **On-Demand**:

- **Wi-Fi** — on
- **Cellular** — off (your carrier isn't filtering you, and it saves battery)
- **Excluded SSIDs** — your home network, and anywhere else you trust

The phone then connects itself on any untrusted Wi-Fi and stays off at home.

## Switch it off at home

Staying off at home is not only tidier. From inside the house the server is
reached by going out to the public address and back in through the router, and
a tunnel left running that way took a Nokia gateway's Wi-Fi down for everyone
([README](../README.md#at-home)). On-Demand with the home network excluded
covers WireGuard and AmneziaWG. Streisand documents no equivalent, so switch
it off by hand before you get home, or use sing-box MT.

## REALITY that stays off the tunnel at home

sing-box MT takes a whole profile, and a profile can say where home is. On a
machine that holds the client's directory (`reality.url` and `home-lan.txt`, as
for the Mac), name your home Wi-Fi networks:

```bash
./ios/sing-box-profile.sh --ssid YourWiFi --ssid YourWiFi-5G phone/
```

That writes `phone/sing-box-ios.json`. With it the phone tunnels nothing while
its Wi-Fi address is on the home LAN or the Wi-Fi has one of those names, and
its lookups go to the network's own resolver there. Away from home it behaves
like the other REALITY apps.

The file holds the client's UUID. AirDrop it to the phone, save it to Files,
import it in sing-box MT as a new local profile, and delete the copy in Files.
Then check both sides once:

- **Away**: Wi-Fi off, connect, and a "what's my IP" page shows your home
  address.
- **At home**: connect on your own Wi-Fi, use the phone for a moment, and on
  the server count the tunnel connections arriving from the house's own public
  address. From inside the house that is the only address they can arrive
  from, and there should be none. On a Windows server:

  ```powershell
  Get-NetTCPConnection -LocalPort 8443 -State Established | Group-Object RemoteAddress
  ```

  If the home address is in that list, the rules did not match. Disconnect
  before the router suffers for it, then check the LAN prefix and the Wi-Fi
  names against what the phone is really on.

## If it won't connect

Each app shows a **last handshake** time. No handshake means packets aren't
reaching your server. Work down the ladder:

1. **WireGuard fails, AmneziaWG works** → expected. That network fingerprints
   WireGuard. Use AmneziaWG there and enable On-Demand for it.

   Note that plain WireGuard also fails everywhere if your router only forwards
   443, which is the recommended minimal setup. In that case its profile works
   at home and nowhere else, by design — consider deleting it from the phone so
   you don't reach for it and assume something is broken.
2. **AmneziaWG also fails** → it can only use a port your router actually
   forwards. With the recommended single TCP/UDP 443 rule there is nothing else
   to try, so this means the network is dropping UDP. If you forwarded extra
   ports, change the `Endpoint` port to one of them.
3. **All UDP dead** → use the REALITY app. It's TCP/443 and looks like an
   ordinary HTTPS connection.
4. **REALITY fails too** → check three things, in order:
   - **The server clock.** `timedatectl` on the server. REALITY does a real
     TLS 1.3 handshake and embeds a timestamp; skew breaks authentication in a
     way indistinguishable from censorship.
   - **TLS interception.** If every site on that network shows an unfamiliar
     certificate authority, the network is MITMing all HTTPS and REALITY cannot
     work there — it expects the mask site's genuine certificate.
   - **DNS.** `dig +short @1.1.1.1 <your-ddns-name>` should match your home IP.

If nothing works anywhere, test from cellular first. A failure there means the
problem is at home — port forwards or a changed IP — not the network you're on.

## Notes

- QR codes and `vless://` links contain your private key or UUID. Don't
  photograph them, don't paste them into chat, and clear your terminal
  scrollback afterward.
- `sudo vpnctl remove phone` revokes the device across all three transports
  immediately — do this if you lose it.
- Running AmneziaWG or a REALITY client costs a little more battery than plain
  WireGuard. Keep plain WireGuard as your home/cellular profile.
