#!/bin/sh
# Read-only PF counters for Node Exporter. Run as root on pfSense once a minute.
# Serialize scheduled runs with FreeBSD lockf (see README.md).
set -eu
PATH=/sbin:/bin:/usr/sbin:/usr/bin
export PATH
LC_ALL=C
export LC_ALL
umask 077

# Overrides support offline tests; production defaults are below.
PFCTL=${PFCTL:-/sbin/pfctl}
TEXTFILE_DIR=${TEXTFILE_DIR:-/var/tmp/node_exporter}
if [ ! -d "$TEXTFILE_DIR" ]; then
    echo "Textfile directory does not exist: $TEXTFILE_DIR" >&2
    exit 1
fi
work=$(mktemp -d "$TEXTFILE_DIR/.pf-collector.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM

publish_status() {
    {
        echo '# HELP node_pf_collection_success Whether the last PF collection attempt succeeded.'
        echo '# TYPE node_pf_collection_success gauge'
        printf 'node_pf_collection_success %s\n' "$1"
    } > "$work/status"
    chmod 644 "$work/status"
    mv -f "$work/status" "$TEXTFILE_DIR/pf_firewall_status.prom"
}

# No rules are loaded, counters cleared, or firewall settings changed.
if ! "$PFCTL" -vvsI > "$work/raw"; then
    publish_status 0
    echo 'pfctl failed; previous counter file retained.' >&2
    exit 1
fi

# Parse the observed pfSense 26.07.2 output. Require all eight packet/byte
# entries for every configured interface; reject truncated or changed formats.
if ! awk '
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
' "$work/raw" > "$work/metrics"; then
    publish_status 0
    echo 'Unexpected/incomplete pfctl output; previous counter file retained.' >&2
    exit 1
fi

{
    echo '# HELP node_pf_collection_last_success_unixtime_seconds Unix time of last successful PF collection.'
    echo '# TYPE node_pf_collection_last_success_unixtime_seconds gauge'
    printf 'node_pf_collection_last_success_unixtime_seconds %s\n' "$(date +%s)"
} >> "$work/metrics"
chmod 644 "$work/metrics"
mv -f "$work/metrics" "$TEXTFILE_DIR/pf_firewall.prom"
publish_status 1
