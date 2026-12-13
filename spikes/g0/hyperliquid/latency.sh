#!/usr/bin/env bash
# Latency from this machine to the Hyperliquid testnet info endpoint.
# Series A: 20 requests, a new TCP+TLS connection each (one curl process per request).
# Series B: 20 requests over one keep-alive connection (one curl process, --next per request).
# Prints curl timing per request, then min / median / p90 / max of time_total (ms) for each series.
# Usage: ./latency.sh | tee latency.out.txt
set -u
URL=${URL:-https://api.hyperliquid-testnet.xyz/info}
N=${N:-20}
BODY='{"type":"allMids"}'
FMT='%{http_code} dns=%{time_namelookup} connect=%{time_connect} tls=%{time_appconnect} ttfb=%{time_starttransfer} total=%{time_total} new_conns=%{num_connects} size=%{size_download}\n'

stats() { # reads totals in seconds on stdin
  python3 -I -c '
import sys,statistics
v=sorted(float(x)*1000 for x in sys.stdin.read().split())
n=len(v); p90=v[min(n-1,int(round(0.9*n+0.5))-1)]
print(f"n={n} min={v[0]:.1f}ms median={statistics.median(v):.1f}ms p90={p90:.1f}ms max={v[-1]:.1f}ms")'
}

echo "# $(date -u +%FT%TZ) $URL N=$N host=$(uname -sm)"
echo "## Series A: new connection per request"
A=$(for i in $(seq 1 "$N"); do
  curl -s -o /dev/null -X POST -H 'Content-Type: application/json' -d "$BODY" -w "$FMT" "$URL"
done)
echo "$A"
echo -n "A time_total: "; echo "$A" | sed -n 's/.*total=\([0-9.]*\).*/\1/p' | stats
echo -n "A ttfb:       "; echo "$A" | sed -n 's/.*ttfb=\([0-9.]*\).*/\1/p' | stats

echo "## Series B: one keep-alive connection, $N requests"
ARGS=()
for i in $(seq 1 "$N"); do
  [ "$i" -gt 1 ] && ARGS+=(--next)
  ARGS+=(-s -o /dev/null -X POST -H 'Content-Type: application/json' -d "$BODY" -w "$FMT" "$URL")
done
B=$(curl "${ARGS[@]}")
echo "$B"
echo -n "B time_total: "; echo "$B" | sed -n 's/.*total=\([0-9.]*\).*/\1/p' | stats
echo -n "B ttfb (curl reports it from transfer start): "; echo "$B" | sed -n 's/.*ttfb=\([0-9.]*\).*/\1/p' | stats
echo -n "B time_total excluding request 1 (handshake): "; echo "$B" | sed -n '2,$s/.*total=\([0-9.]*\).*/\1/p' | stats
