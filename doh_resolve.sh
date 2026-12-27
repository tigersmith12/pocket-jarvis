#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Resolve a hostname to an IPv4 address using DNS-over-HTTPS.
#
# Why this exists: the tunnel's hostname is always brand new, and a brand
# new hostname can take a while to appear in a phone's local resolver
# cache. The bridge must still be reachable during that window, so when
# the normal resolver comes up empty we ask a public DNS-over-HTTPS
# endpoint instead.
#
# Prints the address on stdout, or nothing if it cannot be resolved.
#
#   . doh_resolve.sh          # source it
#   ip="$(doh_resolve host.example.com)"
# ---------------------------------------------------------------------------

doh_resolve() {
  local host="$1" raw ip

  raw="$(curl -s --max-time 12 -H 'accept: application/dns-json' \
         "https://cloudflare-dns.com/dns-query?name=${host}&type=A" 2>/dev/null)"

  ip="$(printf '%s' "$raw" | grep -oE '"data":"[0-9]{1,3}(\.[0-9]{1,3}){3}"' \
         | head -1 | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}')"

  if [ -z "$ip" ]; then
    ip="$(printf '%s' "$raw" | grep -oE '"data":"[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}"' \
           | head -1 | cut -d'"' -f4)"
  fi

  printf '%s' "$ip"
}

# Print curl --resolve arguments for a URL when the local resolver cannot
# answer for its host. Prints nothing when the ordinary lookup is fine.
#
#   curl -fsS $(doh_resolve_args "$url") "$url"
#
# The check is for an IPv4 address on purpose. "getent hosts" succeeds
# when a host has only an IPv6 record, but curl then tries IPv6 first
# and stalls on networks without a working IPv6 route. Asking for
# "ahostsv4" means the DoH fallback kicks in whenever IPv4 is what is
# actually needed.
doh_resolve_args() {
  local url="$1" host ip

  host="$(printf '%s' "$url" | sed -e 's|^https://||' -e 's|^http://||' -e 's|/.*$||')"
  [ -z "$host" ] && return 0

  if getent ahostsv4 "$host" >/dev/null 2>&1; then
    return 0
  fi

  ip="$(doh_resolve "$host")"
  [ -z "$ip" ] && return 0

  printf -- '--resolve'
  printf ' %s:443:%s' "$host" "$ip"
}

# Fetch a URL, falling back to DNS-over-HTTPS when the local resolver
# cannot answer for the host. Prints the response body.
#
#   doh_get <url>
doh_get() {
  local url="$1" host ip out

  out="$(curl -fsS --max-time 20 "$url" 2>/dev/null)"
  if [ -n "$out" ]; then
    printf '%s' "$out"
    return 0
  fi

  host="$(printf '%s' "$url" | sed -e 's|^https://||' -e 's|^http://||' -e 's|/.*$||')"
  ip="$(doh_resolve "$host")"
  [ -z "$ip" ] && return 1

  curl -fsS --max-time 20 --resolve "${host}:443:${ip}" "$url" 2>/dev/null
}
