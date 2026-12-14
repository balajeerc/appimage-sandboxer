import ipaddress, json, sys
dns = ipaddress.ip_address(sys.argv[1])
allow_if = set(sys.argv[2:])                      # NETWORK=selected: NETWORK_ALLOW
data = json.load(sys.stdin)                       # {"addr": ip -j address, "route"/"route6": ip -j route}
nets = [ipaddress.ip_network(n) for n in (
    "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
    "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24", "192.168.0.0/16", "198.18.0.0/15",
    "198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4",
    "::/127", "::ffff:0:0/96", "64:ff9b::/96", "64:ff9b:1::/48", "100::/64", "2001:db8::/32",
    "fc00::/7", "fe80::/10", "fec0::/10", "ff00::/8")]
allowed = []
for iface in data["addr"]:                         # the networks this computer is in
    if iface.get("ifname") == "lo":
        continue
    for a in iface.get("addr_info", []):
        try:
            n = ipaddress.ip_network((a["local"], a["prefixlen"]), strict=False)
        except (KeyError, ValueError, TypeError):
            continue
        nets.append(n)
        if iface.get("ifname") in allow_if:
            allowed.append(n)
for r in data.get("route", []) + data.get("route6", []):   # what is reached through an allowed interface
    if r.get("dev") not in allow_if or r.get("type", "unicast") not in ("unicast", "local"):
        continue
    try:
        allowed.append(ipaddress.ip_network(r["dst"], strict=False))
    except (KeyError, ValueError):
        pass
never = [ipaddress.ip_network(n) for n in ("0.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16", "224.0.0.0/3",
                                           "::/127", "fe80::/10", "ff00::/8")]
allowed = [n for n in allowed if not any(n.overlaps(x) for x in never)]   # (and "default" never parses)
def elements(version, which=None):
    pool = nets if which is None else which
    return ", ".join(str(n) for n in ipaddress.collapse_addresses(n for n in pool if n.version == version))
def accept(version):
    mine = [n for n in allowed if n.version == version]
    if not mine:
        return ""
    return ("ip" if version == 4 else "ip6") + " daddr { " + elements(version, mine) + " } accept"
fam = "ip" if dns.version == 4 else "ip6"
print(f"""table inet appimage_sandbox {{
  chain out {{
    type filter hook output priority filter; policy accept;
    oifname "lo" accept
    {fam} daddr {dns} udp dport 53 accept
    {fam} daddr {dns} tcp dport 53 accept
    icmpv6 type {{ nd-neighbor-solicit, nd-neighbor-advert, nd-router-solicit }} accept
    {accept(4)}
    {accept(6)}
    ip daddr {{ {elements(4)} }} reject with icmpx type admin-prohibited
    ip6 daddr {{ {elements(6)} }} reject with icmpx type admin-prohibited
  }}
}}""")
