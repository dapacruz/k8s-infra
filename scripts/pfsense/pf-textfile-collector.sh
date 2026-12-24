#!/bin/sh
# Read-only PF, mbuf and dpinger gateway metrics for Node Exporter.
# Run as root on pfSense once a minute; serialize with FreeBSD lockf (see README.md).
set -eu
PATH=/sbin:/bin:/usr/sbin:/usr/bin
export PATH
LC_ALL=C
export LC_ALL
umask 077

# Overrides support offline tests; production defaults are below.
PFCTL=${PFCTL:-/sbin/pfctl}
NETSTAT=${NETSTAT:-/usr/bin/netstat}
NC=${NC:-/usr/bin/nc}
DPINGER_DIR=${DPINGER_DIR:-/var/run}
TEXTFILE_DIR=${TEXTFILE_DIR:-/var/tmp/node_exporter}
if [ ! -d "$TEXTFILE_DIR" ]; then
    echo "Textfile directory does not exist: $TEXTFILE_DIR" >&2
    exit 1
fi
work=$(mktemp -d "$TEXTFILE_DIR/.pf-collector.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM

publish() {
    chmod 644 "$work/$1"
    mv -f "$work/$1" "$TEXTFILE_DIR/$2"
}

publish_status() {
    {
        echo '# HELP node_pf_collection_success Whether the last PF collection attempt succeeded.'
        echo '# TYPE node_pf_collection_success gauge'
        printf 'node_pf_collection_success %s\n' "$1"
    } > "$work/status"
    publish status pf_firewall_status.prom
}

fail() {
    publish_status 0
    echo "$1; previous counter file retained." >&2
    exit 1
}

# --- Gateways (dpinger) -------------------------------------------------------
# Independent of PF so a pfctl failure does not blind gateway monitoring. Each
# dpinger status socket returns one line, "<gwname> <rtt_usec> <stddev_usec>
# <loss_pct>", then closes. The file is rewritten every run (gauges only).
: > "$work/gw_rows"
found=0
for sock in "$DPINGER_DIR"/dpinger_*.sock; do
    [ -e "$sock" ] || continue
    # dpinger_<gwname>~<srcip or md5>~<monitor>.sock
    base=${sock##*/}
    base=${base#dpinger_}
    base=${base%.sock}
    gw=${base%%\~*}
    rest=${base#*\~}
    monitor=${rest#*\~}
    case $gw in ''|*[!A-Za-z0-9_.-]*) echo "Skipping unexpected socket name: $sock" >&2; continue ;; esac
    case $monitor in ''|*[!0-9A-Fa-f:.]*) echo "Skipping unexpected socket name: $sock" >&2; continue ;; esac
    [ "$rest" != "$base" ] && [ "$monitor" != "$rest" ] || { echo "Skipping unexpected socket name: $sock" >&2; continue; }
    found=$((found + 1))
    reply=$("$NC" -U -w 3 "$sock" < /dev/null 2> /dev/null | head -n 1) || reply=
    printf '%s %s %s\n' "$gw" "$monitor" "$reply" >> "$work/gw_rows"
done

awk -v found="$found" -v now="$(date +%s)" '
function num(v) { return v ~ /^[0-9]+$/ }
{
    labels[NR] = "gateway=\"" $1 "\",monitor=\"" $2 "\""
    # Reply must name the same gateway. dpinger answers "<gw> 0 0 0" right after
    # start; pfSense treats that as not ready, and so do we.
    ok = (NF == 6 && $3 == $1 && num($4) && num($5) && num($6) && $6 <= 100 && ($5 != 0 || $6 != 0))
    ready[NR] = ok
    if (ok) { rtt[NR] = $4; sd[NR] = $5; loss[NR] = $6 }
    else printf "dpinger socket for %s gave no usable reply\n", $1 > "/dev/stderr"
}
END {
    print "# HELP node_pf_gateway_monitors_found dpinger status sockets found."
    print "# TYPE node_pf_gateway_monitors_found gauge"
    print "node_pf_gateway_monitors_found " found
    print "# HELP node_pf_gateway_collection_unixtime_seconds Unix time the gateway file was written."
    print "# TYPE node_pf_gateway_collection_unixtime_seconds gauge"
    print "node_pf_gateway_collection_unixtime_seconds " now
    print "# HELP node_pf_gateway_monitor_ready Whether the gateway dpinger socket returned a usable sample."
    print "# TYPE node_pf_gateway_monitor_ready gauge"
    for (i = 1; i <= NR; i++) printf "node_pf_gateway_monitor_ready{%s} %d\n", labels[i], ready[i]
    print "# HELP node_pf_gateway_rtt_seconds dpinger average round-trip time."
    print "# TYPE node_pf_gateway_rtt_seconds gauge"
    for (i = 1; i <= NR; i++) if (ready[i]) printf "node_pf_gateway_rtt_seconds{%s} %.6f\n", labels[i], rtt[i] / 1000000
    print "# HELP node_pf_gateway_rtt_stddev_seconds dpinger round-trip time standard deviation."
    print "# TYPE node_pf_gateway_rtt_stddev_seconds gauge"
    for (i = 1; i <= NR; i++) if (ready[i]) printf "node_pf_gateway_rtt_stddev_seconds{%s} %.6f\n", labels[i], sd[i] / 1000000
    print "# HELP node_pf_gateway_loss_ratio dpinger average packet loss (0-1)."
    print "# TYPE node_pf_gateway_loss_ratio gauge"
    for (i = 1; i <= NR; i++) if (ready[i]) printf "node_pf_gateway_loss_ratio{%s} %.2f\n", labels[i], loss[i] / 100
}
' "$work/gw_rows" > "$work/gateways"
publish gateways pf_gateways.prom

# --- PF and mbuf counters -----------------------------------------------------
# No rules are loaded, counters cleared, or firewall settings changed. All
# sources must parse or the previous counter file is retained (never zeros).
"$PFCTL" -vvsI > "$work/interfaces" || fail 'pfctl -vvsI failed'
"$PFCTL" -si > "$work/info" || fail 'pfctl -si failed'
"$PFCTL" -sm > "$work/limits" || fail 'pfctl -sm failed'
"$NETSTAT" -m > "$work/mbufs" || fail 'netstat -m failed'

# Blocked counters, from the observed pfSense 26.07.2 output. Require all eight
# packet/byte entries for every configured interface; reject changed formats.
awk '
BEGIN {
    wanted["igc2"] = 1
    wanted["igc2.1000"] = 1
    wanted["igc3"] = 1
}
/^[^ \t]/ {
    iface = $1
    next
}
iface in wanted && $1 ~ /^(In|Out)[46]\// {
    if (NF != 7 || $2 != "[" || $3 != "Packets:" || $5 != "Bytes:" || $7 != "]") {
        bad = 1
        next
    }
    if ($1 !~ /^(In|Out)[46]\/(Pass|Block):$/ || $4 !~ /^[0-9]+$/ || $6 !~ /^[0-9]+$/) {
        bad = 1
        next
    }
    key = iface SUBSEP $1
    if (seen[key]++) bad = 1
    count[iface]++
    packets[key] = $4
    bytes[key] = $6
}
END {
    for (i in wanted) if (count[i] != 8) bad = 1
    if (bad) exit 1
    print "# HELP node_pf_blocked_packets_total PF blocked packets by interface, direction and IP family."
    print "# TYPE node_pf_blocked_packets_total counter"
    print "# HELP node_pf_blocked_bytes_total PF blocked bytes by interface, direction and IP family."
    print "# TYPE node_pf_blocked_bytes_total counter"
    for (i in wanted) {
        for (d = 1; d <= 2; d++) {
            direction = (d == 1 ? "In" : "Out")
            label = (d == 1 ? "in" : "out")
            for (v = 4; v <= 6; v += 2) {
                key = i SUBSEP direction v "/Block:"
                labels = "device=\"" i "\",direction=\"" label "\",ip_version=\"" v "\""
                printf "node_pf_blocked_packets_total{%s} %s\n", labels, packets[key]
                printf "node_pf_blocked_bytes_total{%s} %s\n", labels, bytes[key]
            }
        }
    }
}
' "$work/interfaces" > "$work/metrics" || fail 'Unexpected pfctl -vvsI output'

# State table and Counters sections of pfctl -si. Rows are "  <name> <total>
# [<rate>/s]"; the rate column is ignored (Prometheus derives rates).
awk '
BEGIN {
    split("match bad-offset fragment short normalize memory bad-timestamp congestion ip-option proto-cksum state-mismatch state-insert state-limit src-limit synproxy", req, " ")
}
/^[^ \t]/ {
    section = ($0 ~ /^State Table/) ? "state" : ($0 ~ /^Counters/) ? "counters" : ""
    next
}
section != "" && NF >= 2 {
    last = ($NF ~ /\/s$/) ? NF - 1 : NF
    name = $1
    for (f = 2; f < last; f++) name = name " " $f
    if ($last !~ /^[0-9]+$/ || name !~ /^[a-z0-9 -]+$/) { bad = 1; next }
    if (seen[section, name]++) { bad = 1; next }
    if (section == "state") state[name] = $last
    else { counter[name] = $last; order[++n] = name }
}
END {
    if (!("current entries" in state) || !("inserts" in state) || !("removals" in state) || !("searches" in state)) bad = 1
    for (i in req) if (!(req[i] in counter)) bad = 1
    if (bad) exit 1
    print "# HELP node_pf_state_entries Current PF state table entries."
    print "# TYPE node_pf_state_entries gauge"
    print "node_pf_state_entries " state["current entries"]
    split("searches inserts removals", s, " ")
    for (i = 1; i <= 3; i++) {
        print "# HELP node_pf_state_" s[i] "_total PF state table " s[i] "."
        print "# TYPE node_pf_state_" s[i] "_total counter"
        print "node_pf_state_" s[i] "_total " state[s[i]]
    }
    print "# HELP node_pf_counters_total PF packet counters by reason (pfctl -si Counters)."
    print "# TYPE node_pf_counters_total counter"
    for (i = 1; i <= n; i++) printf "node_pf_counters_total{counter=\"%s\"} %s\n", order[i], counter[order[i]]
}
' "$work/info" >> "$work/metrics" || fail 'Unexpected pfctl -si output'

# Hard limits from pfctl -sm: "<name> hard limit <value>".
awk '
NF == 0 { next }
NF != 4 || $2 != "hard" || $3 != "limit" || $4 !~ /^[0-9]+$/ || $1 !~ /^[a-z-]+$/ || seen[$1]++ { bad = 1; next }
{ name[++n] = $1; value[n] = $4 }
END {
    if (bad || !seen["states"]) exit 1
    print "# HELP node_pf_limit PF hard limits (pfctl -sm)."
    print "# TYPE node_pf_limit gauge"
    for (i = 1; i <= n; i++) printf "node_pf_limit{limit=\"%s\"} %s\n", name[i], value[i]
}
' "$work/limits" >> "$work/metrics" || fail 'Unexpected pfctl -sm output'

# netstat -m: mbuf clusters (current/cache/total/max) and denied requests.
awk '
/ mbuf clusters in use \(current\/cache\/total\/max\)/ {
    if (split($1, c, "/") != 4) bad = 1
    clusters++
}
/ requests for mbufs denied \(mbufs\/clusters\/mbuf\+clusters\)/ {
    if (split($1, d, "/") != 3) bad = 1
    denied++
}
END {
    if (bad || clusters != 1 || denied != 1) exit 1
    for (i = 1; i <= 4; i++) if (c[i] !~ /^[0-9]+$/) exit 1
    for (i = 1; i <= 3; i++) if (d[i] !~ /^[0-9]+$/) exit 1
    print "# HELP node_mbuf_clusters mbuf clusters by state (netstat -m)."
    print "# TYPE node_mbuf_clusters gauge"
    printf "node_mbuf_clusters{state=\"current\"} %s\n", c[1]
    printf "node_mbuf_clusters{state=\"cache\"} %s\n", c[2]
    printf "node_mbuf_clusters{state=\"total\"} %s\n", c[3]
    print "# HELP node_mbuf_clusters_max mbuf cluster limit (kern.ipc.nmbclusters)."
    print "# TYPE node_mbuf_clusters_max gauge"
    print "node_mbuf_clusters_max " c[4]
    print "# HELP node_mbuf_requests_denied_total Denied mbuf allocation requests (netstat -m)."
    print "# TYPE node_mbuf_requests_denied_total counter"
    printf "node_mbuf_requests_denied_total{type=\"mbufs\"} %s\n", d[1]
    printf "node_mbuf_requests_denied_total{type=\"clusters\"} %s\n", d[2]
    printf "node_mbuf_requests_denied_total{type=\"mbuf_clusters\"} %s\n", d[3]
}
' "$work/mbufs" >> "$work/metrics" || fail 'Unexpected netstat -m output'

{
    echo '# HELP node_pf_collection_last_success_unixtime_seconds Unix time of last successful PF collection.'
    echo '# TYPE node_pf_collection_last_success_unixtime_seconds gauge'
    printf 'node_pf_collection_last_success_unixtime_seconds %s\n' "$(date +%s)"
} >> "$work/metrics"
publish metrics pf_firewall.prom
publish_status 1
