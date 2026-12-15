#!/usr/bin/env bash
# =============================================================================
# kaia-cn-v3-telegrafupdate.sh
# Run on a Mainnet CN node — migrates telegraf.d/{kaia,klaytn}.conf to the v3
# format (fixed nodetype/network global tags, new metrics InfluxDB target),
# tunes telegraf.conf's [agent] collection intervals, adds a kaia_node_info
# metric carrying this node's address, and installs Fluent Bit
# as the node's log shipper (the package's stock fluent-bit.service, whose
# /etc/fluent-bit/fluent-bit.conf only @INCLUDEs /etc/fluent-bit/kaia-logs.conf).
#
# Usage:
#   curl -sSL https://raw.githubusercontent.com/kaiachain/telegraf_update/main/kaia-cn-v3-telegrafupdate.sh | sudo bash
#
# The node reports metrics and logs as host "<name>-cn", derived from the
# existing telegraf hostname: lower case, characters other than a-z, 0-9 and
# "-" turned into "-", anything after the last "-cn" dropped, and "-cn"
# appended when missing. The script prints the result; when it differs from
# the metrics host the rollout page lists for this GC, either pick it in the
# page's host picker or set the host explicitly:
#   curl -sSL .../kaia-cn-v3-telegrafupdate.sh | sudo bash -s -- --host binance-cn
#   (or `| sudo METRICS_HOST=binance-cn bash`; set before `sudo`, sudo drops it)
# --host is required when the hostname cannot be read as a plain "..." value
# (no kaia.conf/klaytn.conf, an empty value, or a variable such as
# ${HOSTNAME}); the script then stops before changing anything.
# =============================================================================

set -euo pipefail

CONF_DIR="/etc/telegraf/telegraf.d"
TELEGRAF_CONF="/etc/telegraf/telegraf.conf"
NODETYPE="cn"
NETWORK="mainnet"
INFLUX_URL="${INFLUX_URL:-http://metrics.node.kaia.io:45560}"
INFLUX_DB="${INFLUX_DB:-kaia-network-monitoring}"
DEFAULT_EXE="kcn"
DEFAULT_PROM_URLS='[ "http://localhost:61001/metrics" ]'
# Explicit metrics host (--host or METRICS_HOST); empty = derive it.
METRICS_HOST="${METRICS_HOST:-}"
# The host this run writes to telegraf and Fluent Bit; set by resolve_target_host.
TARGET_HOST=""
# Every telegraf file this run changed, as "target<TAB>backup", so a config
# that fails the final telegraf --test can be put back as a whole.
TELEGRAF_BACKUPS=()
FLUENTBIT_INSTALL_URL="${FLUENTBIT_INSTALL_URL:-https://raw.githubusercontent.com/fluent/fluent-bit/master/install.sh}"
FLUENTBIT_BIN="/opt/fluent-bit/bin/fluent-bit"
FLUENTBIT_CONF_DIR="/etc/fluent-bit"
# The package's own fluent-bit.service always reads fluent-bit.conf
# (hardcoded -c in its unit). Its stock demo content is replaced by a single
# @INCLUDE of kaia-logs.conf, which holds the actual log shipping config.
FLUENTBIT_MAIN_CONF="${FLUENTBIT_CONF_DIR}/fluent-bit.conf"
LOG_CONF="${FLUENTBIT_CONF_DIR}/kaia-logs.conf"
FLUENTBIT_SERVICE="fluent-bit"
FLUENTBIT_STORAGE_DIR="/var/lib/fluent-bit"
# Marker written into both files, so a re-run can tell our config from the
# stock demo config.
LOG_CONF_MARKER="managed by kaia-cn-v3-telegrafupdate.sh"
# Older revisions of this script shipped logs with a dedicated
# kaia-log-shipper.service (its own unit and preflight script, reading the
# same kaia-logs.conf). A node that still has it is migrated to
# fluent-bit.service: the legacy unit is stopped BEFORE fluent-bit.service
# starts (both running would ship every line twice), and its unit and
# preflight script are removed. kaia-logs.conf stays where it is.
LEGACY_LOG_SHIPPER_SERVICE="kaia-log-shipper"
LEGACY_LOG_SHIPPER_UNIT="/etc/systemd/system/kaia-log-shipper.service"
LEGACY_PREFLIGHT_SCRIPT="/usr/local/bin/kaia-log-shipper-preflight.sh"
# vlogs-external LoadBalancer (kaia-grafana namespace, kaia-cluster-prod) —
# same VictoriaLogs ingest endpoint the kairos fleet's kaia-log-shipper units
# already point at. Port 45560 is shared with the metrics endpoint above by
# deliberate choice (both external Services' own upstream components still
# listen internally on their old default ports, 8429/9428 — only the
# external-facing port was unified), not a coincidence to preserve.
LOG_INGEST_HOST="${LOG_INGEST_HOST:-logs.node.kaia.io}"
LOG_INGEST_PORT="${LOG_INGEST_PORT:-45560}"
# First line of the kaia_node_info block appended to kaia.conf/klaytn.conf.
NODE_INFO_MARKER="# kaia node identity -- managed by kaia-cn-v3-telegrafupdate.sh"

info() { printf '\033[0;32m[INFO]\033[0m  %s\n' "$*"; }
warn() { printf '\033[0;33m[WARN]\033[0m  %s\n' "$*"; }
die()  { printf '\033[0;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

CHANGED=0

# ── The v3 kaia.conf/klaytn.conf content, parameterized by the hostname/exe
# this node already uses. Shared by the real-write path and the preview path
# below so both always render identically. ──────────────────────────────────
render_conf() {
    local hostname="$1" exe="$2" prom_urls="${3:-$DEFAULT_PROM_URLS}"
    cat << EOF
[global_tags]
# Change "cn" to "pn" for PN installation
nodetype = "${NODETYPE}"
network = "${NETWORK}"
[agent]
# The CN/PN name (e.g. \`klaytn-cn\`, \`klaytn-pn-01\`)
hostname = "${hostname}"

[[inputs.procstat]]
  exe = "${exe}"

[inputs.prometheus]
urls = ${prom_urls}

[[outputs.influxdb]]
  urls = ["${INFLUX_URL}"]
  database = "${INFLUX_DB}"

  namedrop = ["kaia_log"]
  skip_database_creation = true
EOF
}

# ── The canonical CN name: lower case, and anything after the last "-cn"
# dropped (e.g. "ABC-CN01" -> "abc-cn", "abc-cn-1" -> "abc-cn"). A name with
# no "-cn" is only lower-cased. ──────────────────────────────────────────────
normalize_hostname() {
    local h="${1,,}"
    case "$h" in
        *-cn*) h="${h%-cn*}-cn" ;;
    esac
    echo "$h"
}

# ── A host the ingest side accepts as a mainnet CN: lower case letters,
# digits and "-", ending in "-cn", at most 63 characters. Anything else is
# either labelled network="unknown" (so the rollout page cannot see the
# node) or, with "_" or ".", dropped by the ingest relabeling altogether. ──
valid_cn_host() {
    [[ "$1" =~ ^[a-z0-9][a-z0-9-]{0,59}-cn$ ]]
}

# ── The derived host for a telegraf hostname: normalize_hostname, then any
# character the ingest side does not accept turned into "-" (so "abc_cn01"
# and "abc.cn01" become "abc-cn"), and "-cn" appended when missing. Prints
# nothing when no name is left. ──────────────────────────────────────────
canonical_host() {
    local h
    h="$(normalize_hostname "$1")"
    h="${h//[^a-z0-9-]/-}"
    case "$h" in
        *-cn*) h="${h%-cn*}-cn" ;;
    esac
    h="${h%-cn}"
    while [[ "$h" == -* ]]; do h="${h#-}"; done
    h="${h:0:60}"
    while [[ "$h" == *- ]]; do h="${h%-}"; done
    if [ -n "$h" ]; then echo "${h}-cn"; fi
}

# ── A fresh backup path for a file. Unique even within one second, so a
# second change to the same file never overwrites the backup of the first. ─
new_backup_path() {
    mktemp "${1}.bak.$(date +%Y%m%d%H%M%S).XXXXXX"
}

# ── Record a telegraf file this run changed, for restore_telegraf_backups. ─
record_telegraf_backup() {
    TELEGRAF_BACKUPS+=("$1"$'\t'"$2")
}

# ── Put back every telegraf file this run changed, newest change first. ────
restore_telegraf_backups() {
    local i entry
    for (( i=${#TELEGRAF_BACKUPS[@]}-1; i>=0; i-- )); do
        entry="${TELEGRAF_BACKUPS[$i]}"
        cp -p "${entry#*$'\t'}" "${entry%%$'\t'*}"
        warn "Restored ${entry%%$'\t'*} from ${entry#*$'\t'}"
    done
}

# ── One line per [inputs.prometheus] / [[inputs.prometheus]] section of a
# conf file: its `urls` value as written (one line, "[ ... ]"), or "-" when
# the section has none on one line. Only those sections are read:
# [[outputs.influxdb]] has a urls too. ─────────────────────────────────────
prom_sections_urls() {
    awk '
        function flush() { if (in_prom) print (v == "" ? "-" : v) }
        /^[ \t\r]*\[/ {
            flush()
            sec = $0; sub(/#.*/, "", sec); gsub(/[ \t\r\[\]]/, "", sec); in_prom = (sec == "inputs.prometheus"); v = ""; next
        }
        in_prom && v == "" && /^[ \t\r]*urls[ \t\r]*=/ {
            v = $0; sub(/^[ \t\r]*urls[ \t\r]*=[ \t\r]*/, "", v); sub(/[ \t\r]*(#.*)?$/, "", v)
            if (v !~ /^\[.*\]$/) v = "-"
        }
        END { flush() }
    ' "$1"
}

# ── The `urls` of the prometheus input that scrapes kcn, from a conf file.
# One section: its urls. Several (e.g. a node_exporter one too): the one
# naming kcn's default metrics port 61001, else the one whose endpoint serves
# klaytn_* metrics right now. Empty when none qualifies; the caller then uses
# the default and says so. ─────────────────────────────────────────────────
kcn_prom_urls() {
    local all v u body
    all="$(prom_sections_urls "$1")"
    [ -n "$all" ] || return 0
    if [ "$(printf '%s\n' "$all" | wc -l)" -eq 1 ]; then
        [ "$all" = "-" ] || echo "$all"
        return 0
    fi
    v="$(printf '%s\n' "$all" | grep -m1 ':61001[/"]' || true)"
    if [ -n "$v" ]; then echo "$v"; return 0; fi
    command -v curl > /dev/null 2>&1 || return 0
    while IFS= read -r v; do
        [ "$v" != "-" ] || continue
        for u in $(grep -oE 'https?://[^"]+' <<< "$v" || true); do
            body="$(curl -s --max-time 3 "$u" 2>/dev/null || true)"
            if grep -q '^klaytn_' <<< "$body"; then echo "$v"; return 0; fi
        done
    done <<< "$all"
}

# ── Find the existing per-node conf under telegraf.d/, if any. Returns 0
# either way: under set -e, `x="$(find_target_conf)"` with no conf would
# otherwise end the script without a message. ───────────────────────────────
find_target_conf() {
    local f
    for f in "${CONF_DIR}/kaia.conf" "${CONF_DIR}/klaytn.conf"; do
        [ -f "$f" ] && { echo "$f"; return 0; }
    done
    return 0
}

# ── The hostname under [agent] in a conf file, when written as a plain
# "..." or '...' value (a trailing # comment is fine). Empty otherwise. ────
conf_hostname() {
    sed -n -e 's/^[[:space:]]*hostname[[:space:]]*=[[:space:]]*"\([^"]*\)"[[:space:]]*\(#.*\)\{0,1\}$/\1/p' \
           -e "s/^[[:space:]]*hostname[[:space:]]*=[[:space:]]*'\\([^']*\\)'[[:space:]]*\\(#.*\\)\\{0,1\\}\$/\\1/p" "$1" | head -n1
}

# ── Migrate kaia.conf/klaytn.conf to the v3 format. Writes TARGET_HOST as the
# hostname and keeps this node's exe and kcn prometheus urls; the surrounding
# structure and the InfluxDB output target change. Skips (not an error) when
# already migrated, or when the existing file doesn't look like the expected
# v2 shape (no hostname line). When no conf file
# exists at all, nothing is written — the content that WOULD be created is
# printed so an operator can create it (or re-run after a conf exists). ────
migrate_node_conf() {
    local target
    target="$(find_target_conf)"

    if [ -z "$target" ]; then
        warn "No kaia.conf or klaytn.conf found under ${CONF_DIR}/ — not creating one."
        warn "Preview of what would be written to ${CONF_DIR}/kaia.conf for this host:"
        echo "----------------------------------------"
        render_conf "${TARGET_HOST}" "${DEFAULT_EXE}"
        echo "----------------------------------------"
        return
    fi

    info "Found existing conf: ${target}"

    # Checks the VALUE, not just whether a network line exists. A prior run
    # (or an older template) can leave network set to something other than
    # "mainnet" -- a placeholder like "unknown", or a copy-pasted value from
    # another fleet -- and the old presence-only check treated that as
    # already migrated, never correcting it. Confirmed live: creder-itcen-cn
    # shipped with network="unknown" for this exact reason.
    local network_val
    network_val=$(sed -n 's/^[[:space:]]*network[[:space:]]*=[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' "$target" | head -n1)

    if [ "$network_val" = "$NETWORK" ]; then
        info "${target} already has network = \"${NETWORK}\" — already migrated, skip."
        return
    fi
    if [ -n "$network_val" ]; then
        warn "${target} has network = \"${network_val}\", not \"${NETWORK}\" — re-migrating to fix it."
    fi

    local exe_val
    exe_val=$(sed -n 's/^[[:space:]]*exe[[:space:]]*=[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' "$target" | head -n1)

    # The hostname written is TARGET_HOST, so only the line's presence matters
    # here, not its value.
    if ! grep -q '^[[:space:]]*hostname[[:space:]]*=' "$target"; then
        warn "${target} has no hostname = ... under [agent] — doesn't look like the expected v2 shape, skip (no changes made)."
        return
    fi
    if [ -z "$exe_val" ]; then
        warn "${target} has no exe = \"...\" under [[inputs.procstat]] — defaulting to \"${DEFAULT_EXE}\"."
        exe_val="${DEFAULT_EXE}"
    fi

    # Keep the node's own prometheus endpoint: kcn's metrics port can differ
    # from the default, and without it the klaytn_* metrics stop.
    local prom_urls
    prom_urls="$(kcn_prom_urls "$target")"
    if [ -z "$prom_urls" ]; then
        warn "${target}: no kcn prometheus urls found (none on one line, or several [inputs.prometheus] sections and none on port 61001 or serving klaytn_* now) — using ${DEFAULT_PROM_URLS}."
        prom_urls="$DEFAULT_PROM_URLS"
    fi
    local n_prom
    n_prom="$(prom_sections_urls "$target" | wc -l | tr -d ' ')"
    if [ "$n_prom" -gt 1 ]; then
        warn "${target} has ${n_prom} [inputs.prometheus] sections; the migrated conf keeps only the kcn one (urls = ${prom_urls}). Move any other exporter to its own file under ${CONF_DIR}/ if it is still needed."
    fi

    local backup
    backup="$(new_backup_path "$target")"
    cp -p "$target" "$backup"
    record_telegraf_backup "$target" "$backup"
    # cp (not mv) so $target keeps its original mode/owner/SELinux context.
    render_conf "$TARGET_HOST" "$exe_val" "$prom_urls" > "${target}.tmp"
    cp "${target}.tmp" "$target"
    rm -f "${target}.tmp"

    info "Migrated ${target} (hostname=${TARGET_HOST}, exe=${exe_val}, prometheus urls=${prom_urls}, backup: ${backup})"
    CHANGED=1
}

# ── Rewrite the hostname in kaia.conf/klaytn.conf to its canonical form
# (normalize_hostname). Runs after migrate_node_conf, so it also fixes nodes
# that were migrated earlier. Only the hostname line changes. ───────────────
normalize_node_conf_hostname() {
    local target hostname_val new_val
    target="$(find_target_conf)"
    [ -n "$target" ] || return 0
    grep -q '^[[:space:]]*hostname[[:space:]]*=' "$target" || return 0
    hostname_val="$(conf_hostname "$target")"
    new_val="$TARGET_HOST"
    if [ "$new_val" = "$hostname_val" ]; then
        info "hostname \"${hostname_val}\" is already canonical"
        return
    fi

    local backup
    backup="$(new_backup_path "$target")"
    cp -p "$target" "$backup"
    record_telegraf_backup "$target" "$backup"
    # The first hostname line, the one conf_hostname reads: its "..." value
    # replaced, or everything after "=" when it has none. Also replaces an
    # empty value or a variable such as "${HOSTNAME}" (only with --host, as
    # resolve_target_host refuses to derive a host from those).
    awk -v new="$new_val" '
        !done && /^[ \t\r]*hostname[ \t\r]*=/ {
            if (!sub(/"[^"]*"/, "\"" new "\"")) sub(/=.*/, "= \"" new "\"")
            done = 1
        }
        { print }
    ' "$backup" > "${target}.tmp"
    cp "${target}.tmp" "$target"
    rm -f "${target}.tmp"
    if [ "$(conf_hostname "$target")" != "$new_val" ]; then
        restore_telegraf_backups
        die "Could not rewrite the hostname line in ${target}; telegraf files restored, nothing reloaded. Contact the Kaia team."
    fi

    info "Renamed hostname in ${target}: \"${hostname_val}\" -> ${new_val} (backup: ${backup})"
    CHANGED=1
}

# ── kcnd.conf of this node: the one kcnd's systemd unit / init script names,
# else the usual locations. Empty (and status 0, see find_target_conf) when
# none exists. ─────────────────────────────────────────────────────────────
find_kcnd_conf() {
    local f unit
    unit=$(systemctl cat kcnd 2>/dev/null || true)
    for f in $(printf '%s\n' "$unit" | grep -oE '/[^[:space:]"'\'']*kcnd\.conf' || true) \
             $(grep -ohE '/[^[:space:]"'\'']*kcnd\.conf' /etc/init.d/kcnd /usr/bin/kcnd 2>/dev/null || true) \
             /etc/kcnd/conf/kcnd.conf /var/kcnd/conf/kcnd.conf /kaia/kcnd/conf/kcnd.conf; do
        [ -f "$f" ] && { echo "$f"; return 0; }
    done
    return 0
}

# ── One KEY=value from kcnd.conf (optional "export", quotes and a trailing
# comment removed). ─────────────────────────────────────────────────────────
kcnd_conf_value() {
    local conf="$1" key="$2"
    sed -n "s/^[[:space:]]*\(export[[:space:]]\{1,\}\)\{0,1\}${key}=//p" "$conf" 2>/dev/null \
        | tail -n1 | sed 's/[[:space:]]#.*$//; s/^["'\'']//; s/["'\''][[:space:]]*$//; s/[[:space:]]*$//'
}

# ── This node's address (its node key's address, as in the council list),
# read once over the local IPC socket with `kcn attach`. No RPC port is used
# and the node key itself is never read. Empty when it cannot be read. ─────
NODE_ADDRESS=""
detect_node_address() {
    local kcn ipc pid datadir conf out
    local candidates=()
    kcn="$(command -v kcn 2>/dev/null || true)"
    if [ -z "$kcn" ]; then
        warn "kcn not found on PATH"
        return
    fi

    # IPC socket candidates. The data directory differs per node (e.g.
    # /var/kcnd/data, /kaia/kcnd/data); kcnd.conf's DATA_DIR says where it is:
    #   1. every *.ipc under DATA_DIR of kcnd.conf;
    #   2. fallbacks: the unix sockets kcn is listening on (ss -xlp), the kcn
    #      process's --ipcpath / --datadir, the usual install paths.
    local kcnd_conf
    kcnd_conf="$(find_kcnd_conf)"
    if [ -n "$kcnd_conf" ]; then
        datadir="$(kcnd_conf_value "$kcnd_conf" DATA_DIR)"
        if [ -n "$datadir" ]; then
            info "kcnd.conf: ${kcnd_conf} (DATA_DIR=${datadir})"
            for ipc in "${datadir%/}"/*.ipc; do
                [ -S "$ipc" ] && candidates+=("$ipc")
            done
        else
            warn "${kcnd_conf} has no DATA_DIR"
        fi
    else
        warn "kcnd.conf not found"
    fi
    if command -v ss > /dev/null 2>&1; then
        while IFS= read -r ipc; do
            [ -n "$ipc" ] && candidates+=("$ipc")
        done < <(ss -xlpn 2>/dev/null | awk '/"kcn"/ { for (i = 1; i <= NF; i++) if ($i ~ /\.ipc$/) print $i }' | sort -u)
    fi
    for pid in $(pgrep -x kcn 2>/dev/null || true) \
               $(systemctl show kcnd --property=MainPID --value 2>/dev/null || true); do
        [ "$pid" != "0" ] && [ -f "/proc/$pid/cmdline" ] || continue
        ipc=$(tr '\0' '\n' < "/proc/$pid/cmdline" | awk '/^--ipcpath$/{getline; print; exit}' || true)
        [ -n "$ipc" ] && candidates+=("$ipc")
        datadir=$(tr '\0' '\n' < "/proc/$pid/cmdline" | awk '/^--datadir$/{getline; print; exit}' || true)
        [ -n "$datadir" ] && candidates+=("${datadir%/}/kaia.ipc" "${datadir%/}/klay.ipc")
    done
    candidates+=(/var/kcnd/data/kaia.ipc /var/kcnd/data/klay.ipc)

    for ipc in "${candidates[@]}"; do
        [ -S "$ipc" ] || continue
        # kaia.* on Kaia nodes, klay.* on older Klaytn ones.
        out=$(timeout 20 "$kcn" attach --exec 'kaia.nodeAddress' "$ipc" 2>/dev/null || true)
        printf '%s' "$out" | grep -qE '0x[0-9a-fA-F]{40}' \
            || out=$(timeout 20 "$kcn" attach --exec 'klay.nodeAddress' "$ipc" 2>/dev/null || true)
        NODE_ADDRESS=$(printf '%s' "$out" | grep -oE '0x[0-9a-fA-F]{40}' | head -n1 | tr 'A-F' 'a-f' || true)
        if [ -n "$NODE_ADDRESS" ]; then
            info "Node address ${NODE_ADDRESS} (via ${ipc})"
            return
        fi
    done
    warn "Could not read the node address over IPC (tried: ${candidates[*]})"
}

# ── The kaia_node_info block: one series per node, value 1, tagged with the
# node address (host/nodetype/network come from the conf's own tags). It maps
# this host to its GC on the monitoring side. ──────────────────────────────
render_node_info_block() {
    local address="$1"
    printf '%s\n' \
        "$NODE_INFO_MARKER" \
        '[[inputs.exec]]' \
        "  commands = [\"echo kaia_node_info,address=${address} value=1i\"]" \
        '  data_format = "influx"' \
        '  interval = "60s"'
}

# ── Append the kaia_node_info block to kaia.conf/klaytn.conf, or replace it
# when the address changed. Runs after migrate_node_conf, so nodes migrated
# earlier get it too. The result is checked with `telegraf --test`; on a
# failure the previous file is put back. Skips (metrics and logs untouched)
# when the address cannot be read. ─────────────────────────────────────────
ensure_node_info_block() {
    local target backup
    target="$(find_target_conf)"
    [ -n "$target" ] || return 0

    detect_node_address
    if [ -z "$NODE_ADDRESS" ]; then
        warn "Skip kaia_node_info (metrics and logs are unaffected)."
        return
    fi
    if grep -qF "kaia_node_info,address=${NODE_ADDRESS} " "$target"; then
        info "kaia_node_info already set for ${NODE_ADDRESS} — skip."
        return
    fi

    backup="$(new_backup_path "$target")"
    cp -p "$target" "$backup"
    # Drop an old block (the marker line and the 4 lines after it) and the
    # trailing blank lines, then append, so re-runs do not pile up blank lines.
    awk -v m="$NODE_INFO_MARKER" '
        $0 == m { skip = 5 } skip > 0 { skip--; next }
        /^[ \t\r]*$/ { blank = blank $0 "\n"; next }
        { printf "%s", blank; blank = ""; print }
    ' "$backup" > "${target}.tmp"
    { echo; render_node_info_block "$NODE_ADDRESS"; } >> "${target}.tmp"
    cp "${target}.tmp" "$target"
    rm -f "${target}.tmp"

    if ! timeout 60 telegraf --config "$TELEGRAF_CONF" --config-directory "$CONF_DIR" --test --input-filter exec 2>/dev/null \
        | grep -qF "kaia_node_info,"; then
        warn "telegraf --test did not emit kaia_node_info — restoring ${target} from ${backup}."
        cp -p "$backup" "$target"
        return
    fi
    record_telegraf_backup "$target" "$backup"
    info "Set kaia_node_info address=${NODE_ADDRESS} in ${target} (backup: ${backup})"
    CHANGED=1
}

# ── Set interval/round_interval/flush_interval under [agent] in
# telegraf.conf, only touching lines that actually differ from the desired
# value (uncommenting if needed). Idempotent: a diff against the patched
# output decides whether anything actually changed. ────────────────────────
patch_agent_intervals() {
    if [ ! -f "$TELEGRAF_CONF" ]; then
        warn "${TELEGRAF_CONF} not found — skip agent interval patch."
        return
    fi

    local tmp
    tmp=$(mktemp)
    awk '
        /^[ \t\r]*\[agent\][ \t\r]*$/ { in_agent=1; print; next }
        in_agent && /^[ \t\r]*\[/ { in_agent=0 }
        in_agent && /^[ \t\r]*#?[ \t\r]*interval[ \t\r]*=/ && $0 !~ /round_interval|flush_interval/ {
            match($0, /^[ \t\r]*/); indent = substr($0, RSTART, RLENGTH)
            print indent "interval = \"10s\""
            next
        }
        in_agent && /^[ \t\r]*#?[ \t\r]*round_interval[ \t\r]*=/ {
            match($0, /^[ \t\r]*/); indent = substr($0, RSTART, RLENGTH)
            print indent "round_interval = true"
            next
        }
        in_agent && /^[ \t\r]*#?[ \t\r]*flush_interval[ \t\r]*=/ {
            match($0, /^[ \t\r]*/); indent = substr($0, RSTART, RLENGTH)
            print indent "flush_interval = \"10s\""
            next
        }
        { print }
    ' "$TELEGRAF_CONF" > "$tmp"

    if diff -q "$TELEGRAF_CONF" "$tmp" > /dev/null 2>&1; then
        info "${TELEGRAF_CONF}: interval/round_interval/flush_interval already correct — skip."
        rm -f "$tmp"
        return
    fi

    local backup
    backup="$(new_backup_path "$TELEGRAF_CONF")"
    cp -p "$TELEGRAF_CONF" "$backup"
    record_telegraf_backup "$TELEGRAF_CONF" "$backup"
    cp "$tmp" "$TELEGRAF_CONF"
    rm -f "$tmp"
    info "Patched ${TELEGRAF_CONF}: interval=\"10s\", round_interval=true, flush_interval=\"10s\" under [agent] (backup: ${backup})"
    CHANGED=1
}

# ── Install Fluent Bit via its official installer, which auto-detects
# Ubuntu/Debian (apt) vs RHEL/CentOS/Rocky/Alma (yum/dnf) and sets up the
# right repo itself — no distro-specific branching needed here. On a fresh
# install the package's fluent-bit.service is stopped right away, because
# until install_log_shipper below writes the real config it would run the
# stock demo /etc/fluent-bit/fluent-bit.conf. ─────────────────────────────
install_fluent_bit() {
    # The package installs under /opt/fluent-bit/bin, which is usually not on
    # PATH — check the binary itself, or every re-run would reinstall.
    if [ -x "$FLUENTBIT_BIN" ] || command -v fluent-bit > /dev/null 2>&1; then
        info "Fluent Bit already installed — skip install."
        return
    fi

    info "Installing Fluent Bit via the official installer (${FLUENTBIT_INSTALL_URL})..."
    if curl -fsSL "$FLUENTBIT_INSTALL_URL" | sh; then
        info "Fluent Bit installed."
    else
        warn "Fluent Bit install script failed — check manually."
        return
    fi

    if command -v systemctl > /dev/null 2>&1; then
        systemctl disable --now "$FLUENTBIT_SERVICE" > /dev/null 2>&1 || true
    fi
}

# ── Find this node's kcnd log file, the same 3-tier detection the older
# kaia-log-telegraf-setup-mainnet.sh used: live process cmdline first, then
# the daemon's own conf, then common log paths. Sets LOG_FILE directly (not
# via echo/$(...), which would run this in a subshell and drop it). ────────
LOG_FILE=""
detect_kaia_log_file() {
    local pid
    pid=$(systemctl show kcnd --property=MainPID --value 2>/dev/null || echo "")
    if [ -n "$pid" ] && [ "$pid" != "0" ] && [ -f "/proc/$pid/cmdline" ]; then
        local lf
        lf=$(tr '\0' '\n' < "/proc/$pid/cmdline" \
            | awk '/^--log\.file$/{getline; print; exit}' || true)
        if [ -n "$lf" ] && [[ "$lf" != --* ]]; then
            LOG_FILE="$lf"; return
        fi
    fi
    for conf in /etc/kcnd/conf/kcnd.conf /var/kcnd/conf/kcnd.conf; do
        [ -f "$conf" ] || continue
        local log_dir
        log_dir=$(grep -E '^LOG_DIR=' "$conf" 2>/dev/null | cut -d= -f2 | tr -d '" ' || true)
        if [ -n "$log_dir" ]; then
            LOG_FILE="${log_dir%/}/kcnd.out"; return
        fi
    done
    for path in /var/kcnd/logs/kcnd.out /home/kcnd/logs/kcnd.out /opt/kcnd/logs/kcnd.out; do
        if [ -f "$path" ]; then
            LOG_FILE="$path"; return
        fi
    done
}

# ── The kaia-logs.conf content, parameterized the same way render_conf is —
# one render function shared by nothing else here since there's no preview
# path (log shipping needs a real log file to point at, unlike the metrics
# conf which can always be previewed). ──────────────────────────────────────
render_log_conf() {
    local log_file="$1" instance="$2"
    cat << EOF
# /etc/fluent-bit/kaia-logs.conf — ${LOG_CONF_MARKER}.
# @INCLUDEd by /etc/fluent-bit/fluent-bit.conf, which the package's stock
# fluent-bit.service reads. Manual edits are overwritten the next time this
# script runs.
#
# Ships this node's kcnd log to VictoriaLogs via Fluent Bit rather than
# telegraf: telegraf's own InfluxDB output would exit entirely if a second,
# log-shipping output (e.g. Elasticsearch) failed its connection handshake,
# which would silently stop this node's METRICS too. A separate process
# can't do that — whatever happens to log shipping, telegraf and the chain
# process are untouched.

[SERVICE]
    Flush                     5
    Log_Level                 info
    # Node-side spill buffer. Only holds data while the upstream is
    # unreachable, and empties itself once delivery resumes. A queue, not a
    # log store.
    storage.path              /var/lib/fluent-bit/chunks
    # Write chunks through to disk rather than relying on the page cache —
    # the setting that makes a hard kill survivable.
    storage.sync              normal
    storage.checksum          on
    storage.max_chunks_up     128

[INPUT]
    Name                      tail
    Path                      ${log_file}
    # Read position, so an agent restart neither re-ships nor skips. Must
    # live on persistent storage, not /tmp.
    DB                        /var/lib/fluent-bit/tail.db
    DB.sync                   normal
    storage.type              filesystem
    # Start at the end of the file on first install — shipping the node's
    # entire existing log history on day one would be hours of backlog for
    # no benefit.
    Read_from_Head            false
    # A Kaia log line is ~211 bytes; anything past 32k is not a log line.
    Skip_Long_Lines           on
    Buffer_Chunk_Size         32k
    Buffer_Max_Size           64k
    Tag                       kaia

[FILTER]
    Name                      record_modifier
    Match                     kaia
    # These three become the VictoriaLogs stream, which is what the store
    # partitions and compresses by. Identity only — nothing with open
    # cardinality, and deliberately not the file path (which drifts across
    # the fleet) so each node is its own stream regardless of path shape.
    Record                    instance ${instance}
    Record                    nodetype ${NODETYPE}
    Record                    network  ${NETWORK}

[OUTPUT]
    Name                      http
    Match                     kaia
    host                      ${LOG_INGEST_HOST}
    port                      ${LOG_INGEST_PORT}
    # No TLS — a deliberate carry-over, same as the metrics path beside it
    # (metrics.node.kaia.io:45560): plain HTTP reachable only from an IP
    # allowlist. Node logs are block numbers/hashes/peer counts, not
    # secrets, but raising this whole ingest surface to TLS is tracked as a
    # separate, not-yet-done item.
    uri                       /insert/jsonline?_msg_field=log&_time_field=date&_stream_fields=instance,nodetype,network
    format                    json_lines
    json_date_format          iso8601
    json_date_key             date
    compress                  gzip
    # Retry forever — the filesystem buffer above holds the backlog, and
    # giving up would turn a cluster restart into permanent loss.
    Retry_Limit               false
    # Cap what this node may hold in the local spill buffer.
    storage.total_limit_size  1G
EOF
}

# ── /etc/fluent-bit/fluent-bit.conf: nothing but an @INCLUDE of kaia-logs.conf.
# Any stock demo [INPUT]/[OUTPUT] left in this file would run alongside the
# real config, so the whole file is replaced. ──────────────────────────────
render_main_conf() {
    cat << EOF
# /etc/fluent-bit/fluent-bit.conf — ${LOG_CONF_MARKER}.
# Read by the package's stock fluent-bit.service (hardcoded -c in its unit).
# The log shipping config lives in kaia-logs.conf; keep this file to the one
# @INCLUDE line below.
@INCLUDE ${LOG_CONF}
EOF
}

# ── Read one "Key value" line from the existing kaia-logs.conf (e.g. the
# tailed Path, or "Record instance <name>"), so a migrated node keeps the
# exact same log file and log stream identity it already ships under. ─────
legacy_conf_value() {
    local pattern="$1"
    [ -f "$LOG_CONF" ] || return 0
    sed -n "s/^[[:space:]]*${pattern}[[:space:]]\{1,\}//p" "$LOG_CONF" \
        | head -n1 | sed 's/[[:space:]]*$//'
}

has_legacy_log_shipper() {
    systemctl is-active "$LEGACY_LOG_SHIPPER_SERVICE" > /dev/null 2>&1 \
        || [ -f "$LEGACY_LOG_SHIPPER_UNIT" ]
}

# ── Stop and remove the legacy kaia-log-shipper.service. Called only after
# the new fluent-bit.conf passed --dry-run, right before fluent-bit.service
# starts, so the gap without log shipping is a few seconds and the two never
# run at the same time. kaia-logs.conf and the tail offset DB
# (/var/lib/fluent-bit/tail.db) are shared, so fluent-bit.service resumes
# where the legacy unit stopped. ────────────────────────────────────────────
remove_legacy_log_shipper() {
    systemctl disable --now "$LEGACY_LOG_SHIPPER_SERVICE" > /dev/null 2>&1 || true
    rm -f "$LEGACY_LOG_SHIPPER_UNIT" "$LEGACY_PREFLIGHT_SCRIPT"
    systemctl daemon-reload
    systemctl reset-failed "$LEGACY_LOG_SHIPPER_SERVICE" > /dev/null 2>&1 || true
    info "Removed legacy ${LEGACY_LOG_SHIPPER_SERVICE}.service (unit and preflight script)"
}

# ── Point the package's stock fluent-bit.service at this node's kcnd log:
# write kaia-logs.conf and a fluent-bit.conf that only @INCLUDEs it (previous
# files backed up), validate with --dry-run, migrate away from the legacy
# kaia-log-shipper.service if present, then enable and restart
# fluent-bit.service. Skips when fluent-bit.service is already running this
# script's config and no legacy unit is left, so a good existing install is
# never touched. ────────────────────────────────────────────────────────────
install_log_shipper() {
    if [ ! -x "$FLUENTBIT_BIN" ]; then
        warn "${FLUENTBIT_BIN} not found — Fluent Bit install must have failed, skip log shipper setup."
        return
    fi

    local legacy=0
    has_legacy_log_shipper && legacy=1

    # Already set up, unless its instance is not the canonical name yet.
    local current_instance
    current_instance="$(legacy_conf_value 'Record[[:space:]]\{1,\}instance')"
    if [ "$legacy" -eq 0 ] \
        && systemctl is-active "$FLUENTBIT_SERVICE" > /dev/null 2>&1 \
        && grep -qF "$LOG_CONF_MARKER" "$FLUENTBIT_MAIN_CONF" 2> /dev/null \
        && [ "$current_instance" = "$TARGET_HOST" ]; then
        info "${FLUENTBIT_SERVICE} already active with this script's config — skip log shipper setup."
        return
    fi

    detect_kaia_log_file
    if [ -z "$LOG_FILE" ]; then
        LOG_FILE="$(legacy_conf_value Path)"
    fi
    if [ -z "$LOG_FILE" ]; then
        warn "Could not auto-detect kcnd's --log.file path — skip log shipper setup (metrics are unaffected)."
        return
    fi
    if [ ! -f "$LOG_FILE" ]; then
        warn "Detected log file does not exist yet: ${LOG_FILE} — skip log shipper setup for now."
        return
    fi

    # The same host the metrics side reports as (TARGET_HOST), so a node is
    # one identity across metrics and logs.
    local instance ts main_backup="" log_backup=""
    instance="$TARGET_HOST"

    ts="$(date +%Y%m%d%H%M%S)"
    mkdir -p "$FLUENTBIT_CONF_DIR" "$FLUENTBIT_STORAGE_DIR"
    if [ -f "$FLUENTBIT_MAIN_CONF" ]; then
        main_backup="${FLUENTBIT_MAIN_CONF}.bak.${ts}"
        cp -p "$FLUENTBIT_MAIN_CONF" "$main_backup"
    fi
    if [ -f "$LOG_CONF" ]; then
        log_backup="${LOG_CONF}.bak.${ts}"
        cp -p "$LOG_CONF" "$log_backup"
    fi

    render_log_conf "$LOG_FILE" "$instance" > "$LOG_CONF"
    render_main_conf > "$FLUENTBIT_MAIN_CONF"
    chmod 644 "$LOG_CONF" "$FLUENTBIT_MAIN_CONF"

    # Fluent Bit's own parser on the file the service actually loads, so a
    # malformed config (or a broken @INCLUDE) is caught here instead of in a
    # restart loop. On failure the previous files are put back and the legacy
    # unit (if any) is left running untouched.
    if ! "$FLUENTBIT_BIN" --dry-run -c "$FLUENTBIT_MAIN_CONF" > /dev/null 2>&1; then
        warn "${FLUENTBIT_MAIN_CONF} failed fluent-bit --dry-run — restoring the previous files, skip log shipper setup."
        if [ -n "$main_backup" ]; then cp -p "$main_backup" "$FLUENTBIT_MAIN_CONF"; else rm -f "$FLUENTBIT_MAIN_CONF"; fi
        if [ -n "$log_backup" ]; then cp -p "$log_backup" "$LOG_CONF"; else rm -f "$LOG_CONF"; fi
        return
    fi

    info "Log shipper configured (conf=${LOG_CONF} via ${FLUENTBIT_MAIN_CONF}, log_file=${LOG_FILE}, instance=${instance}, destination=${LOG_INGEST_HOST}:${LOG_INGEST_PORT})"

    if [ "$legacy" -eq 1 ]; then
        remove_legacy_log_shipper
    fi

    if systemctl enable "$FLUENTBIT_SERVICE" > /dev/null 2>&1 \
        && systemctl restart "$FLUENTBIT_SERVICE"; then
        info "${FLUENTBIT_SERVICE} enabled and (re)started"
    else
        warn "${FLUENTBIT_SERVICE} failed to start — check: systemctl status ${FLUENTBIT_SERVICE}"
        return
    fi

    # A wrong Path does not fail: tail just waits for a file that never
    # appears, and the service looks healthy while shipping nothing. in_tail
    # logs inotify_fs_add() (info level) once it is really watching the file.
    sleep 5
    if journalctl -u "$FLUENTBIT_SERVICE" --since "-1min" --no-pager 2> /dev/null \
        | grep -qF "name=${LOG_FILE}"; then
        info "${FLUENTBIT_SERVICE} is tailing ${LOG_FILE}"
    else
        warn "${FLUENTBIT_SERVICE} is running but no 'inotify_fs_add() ... name=${LOG_FILE}' line yet — check: journalctl -u ${FLUENTBIT_SERVICE}"
    fi
}

# ── The EnvironmentFile(s) of telegraf.service, one per line, as systemd
# reports them ("EnvironmentFiles=/etc/default/telegraf (ignore_errors=yes)").
# None when the unit has none. Without systemctl, the packages' defaults
# (/etc/default/telegraf on deb, /etc/sysconfig/telegraf on rpm). ──────────
telegraf_env_files() {
    if command -v systemctl > /dev/null 2>&1; then
        systemctl show -p EnvironmentFiles telegraf 2>/dev/null \
            | sed -n 's/^EnvironmentFiles=//p' | grep -oE '^/[^[:space:]]+' || true
    else
        printf '%s\n' /etc/default/telegraf /etc/sysconfig/telegraf
    fi
}

# ── The KEY=VALUE lines of an EnvironmentFile, one per line. Read, never
# executed; surrounding single or double quotes are removed. ───────────────
env_file_vars() {
    local line key val
    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
        key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
        val="${val%"${val##*[![:space:]]}"}"
        if [[ "$val" =~ ^\"(.*)\"$ ]] || [[ "$val" =~ ^\'(.*)\'$ ]]; then
            val="${BASH_REMATCH[1]}"
        fi
        printf '%s=%s\n' "$key" "$val"
    done < "$1"
}

# ── telegraf --test on the whole config, in the environment the reload will
# use. `systemctl reload` sends SIGHUP and telegraf re-reads its config with
# the environment it already has, so while telegraf runs that is its own
# (/proc/<MainPID>/environ); when it is stopped, its EnvironmentFile(s)
# (a `systemctl start` reads those). Nothing else from this shell is passed
# (env -i). Writes telegraf's metric output (stdout) to $1, prints its log
# (stderr), and returns its exit status: 124, or 137 after the KILL that
# follows 10 s later, when it did not finish within 120 s (telegraf catches
# SIGTERM even in --test). ───────────────────────────────────────────────
telegraf_config_test() {
    local out_file="$1" pid="" kv f timeout_bin telegraf_bin
    local -a envv=("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
    timeout_bin="$(command -v timeout)"; telegraf_bin="$(command -v telegraf)"
    if command -v systemctl > /dev/null 2>&1; then
        pid="$(systemctl show -p MainPID telegraf 2>/dev/null | sed -n 's/^MainPID=//p')"
    fi
    if [ -n "$pid" ] && [ "$pid" != 0 ] && [ -r "/proc/${pid}/environ" ]; then
        while IFS= read -r -d '' kv; do
            # NOTIFY_SOCKET: the test is not the service; it must not notify systemd.
            if [[ "$kv" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] && [[ "$kv" != NOTIFY_SOCKET=* ]]; then envv+=("$kv"); fi
        done < "/proc/${pid}/environ"
    else
        while IFS= read -r f; do
            [ -n "$f" ] && [ -r "$f" ] || continue
            while IFS= read -r kv; do
                if [ -n "$kv" ]; then envv+=("$kv"); fi
            done <<< "$(env_file_vars "$f")"
        done <<< "$(telegraf_env_files)"
    fi
    env -i "${envv[@]}" "$timeout_bin" -k 10 120 "$telegraf_bin" \
        --config "$TELEGRAF_CONF" --config-directory "$CONF_DIR" --test 2>&1 > "$out_file"
}

# ── Decide the host this node reports as, before anything is changed: the
# explicit --host / METRICS_HOST (used as given, so it must already be a
# valid "<name>-cn"), else canonical_host of the existing telegraf hostname.
# Without --host the hostname must be a plain "..." value in kaia.conf or
# klaytn.conf. Nothing else is guessed: `uname -n`, or a variable such as
# "${HOSTNAME}" taken literally, would give a host the metrics side does not
# report under, or the same host on several nodes. ──────────────────────────
resolve_target_host() {
    local source orig="" target
    target="$(find_target_conf)"
    if [ -n "$target" ] && ! grep -q '^[[:space:]]*hostname[[:space:]]*=' "$target"; then
        die "${target} has no hostname line under [agent], so it is not the kaia.conf/klaytn.conf shape this script migrates (metrics and logs would report under different hosts). Nothing was changed. Contact the Kaia team."
    fi
    if [ -n "$METRICS_HOST" ]; then
        TARGET_HOST="$METRICS_HOST"; source="--host / METRICS_HOST"
    else
        local rerun="Nothing was changed. Re-run with the metrics host the rollout page lists for this GC: ... | sudo bash -s -- --host <name>-cn"
        [ -n "$target" ] || die "No kaia.conf or klaytn.conf under ${CONF_DIR}/, so this node's host cannot be read. ${rerun}"
        orig="$(conf_hostname "$target")"
        if [ -z "$orig" ] || [[ "$orig" == *'$'* ]]; then
            die "The hostname in ${target} is empty, a variable or not a plain \"...\" value, so this node's host cannot be read from it. ${rerun}"
        fi
        TARGET_HOST="$(canonical_host "$orig")"; source="the telegraf hostname \"${orig}\""
    fi
    if ! valid_cn_host "$TARGET_HOST"; then
        die "Host \"${TARGET_HOST}\" (from ${source}) is not of the form <name>-cn (lower case, digits, \"-\", ending in -cn). Nothing was changed. Re-run with: ... | sudo bash -s -- --host <name>-cn"
    fi
    info "This node reports as host=${TARGET_HOST} (from ${source})."
    if [ -n "$orig" ] && [ "$TARGET_HOST" != "$(normalize_hostname "$orig")" ]; then
        warn "\"${orig}\" had no -cn, or characters the ingest side drops, so it was changed to ${TARGET_HOST}."
        warn "If the rollout page lists another metrics host for this GC, pick ${TARGET_HOST} in the page's host picker, or re-run with --host <that host>."
    fi
}

main() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --host) [ $# -ge 2 ] || die "--host needs a value"; METRICS_HOST="$2"; shift 2 ;;
            --host=*) METRICS_HOST="${1#--host=}"; shift ;;
            *) die "Unknown argument: $1 (supported: --host <name>-cn)" ;;
        esac
    done

    echo "============================================================"
    echo "  Kaia CN Telegraf v3 Update [MAINNET]"
    echo "  Target DB: ${INFLUX_URL}/${INFLUX_DB}"
    echo "============================================================"
    echo

    (( EUID == 0 )) || die "Must be run as root: sudo $0"
    command -v telegraf > /dev/null 2>&1 || die "telegraf not found"
    resolve_target_host

    migrate_node_conf
    normalize_node_conf_hostname
    ensure_node_info_block
    patch_agent_intervals

    if [ "$CHANGED" -eq 1 ]; then
        # The whole telegraf config, as the service will load it, before any
        # reload: a config telegraf cannot parse would stop it on reload and
        # take this node's metrics out. On failure every telegraf file this
        # run changed is put back and telegraf is left running as it was.
        # Three failures come after the config loaded and every plugin
        # initialised, so they are not config problems: warn and reload.
        #  - "input plugins recorded N errors": an input failed to gather (e.g.
        #    kcn down mid-upgrade: prometheus refused, procstat lookup_error).
        #  - "starting input ...: ... address already in use": a service input
        #    (socket_listener, statsd ...) cannot bind while the running
        #    telegraf holds its port. Fatal in --test on older telegraf. Any
        #    other start error is treated as a config error.
        #  - exit 124/137 (did not finish within 120 s, an input hung) after at
        #    least one metric was printed: the config loaded and every plugin
        #    initialised. Without any metric it is not confirmed.
        # Anything else is a config error.
        local test_out test_rc=0 test_metrics
        test_metrics="$(mktemp)"
        test_out="$(telegraf_config_test "$test_metrics")" || test_rc=$?
        if [ "$test_rc" -eq 124 ] || [ "$test_rc" -eq 137 ]; then
            if grep -q '^> ' "$test_metrics"; then test_rc=hung; else test_rc=hung_empty; fi
        fi
        rm -f "$test_metrics"
        if [ "$test_rc" = 0 ]; then
            info "telegraf --test passed on the new config"
        elif [ "$test_rc" = hung ]; then
            warn "telegraf --test printed metrics but did not finish within 120 s (an input hung) — reloading."
        elif [ "$test_rc" = hung_empty ]; then
            warn "telegraf --test did not finish within 120 s and printed no metrics, so the new config is not confirmed."
            restore_telegraf_backups
            die "Telegraf config restored; telegraf was not reloaded (Fluent Bit not touched). Check which input hangs (telegraf --test --input-filter <name>) and re-run."
        elif grep -qE 'input plugins recorded [0-9]+ errors' <<< "$test_out"; then
            warn "telegraf --test loaded the new config, but some inputs failed to gather right now (e.g. kcn not running):"
            printf '%s\n' "$test_out" | grep -E '^[0-9TZ:.-]* E! ' | tail -n 5 >&2 || true
        elif grep -qiE 'starting input.*address already in use' <<< "$test_out"; then
            warn "telegraf --test loaded the new config, but a service input could not bind next to the running telegraf (its port is in use):"
            printf '%s\n' "$test_out" | grep -iE 'starting input' | tail -n 5 >&2 || true
        else
            warn "telegraf --test failed on the new config:"
            printf '%s\n' "$test_out" | tail -n 20 >&2
            restore_telegraf_backups
            die "Telegraf config restored; telegraf was not reloaded (Fluent Bit not touched). Fix the error above and re-run."
        fi
        if systemctl is-active telegraf > /dev/null 2>&1; then
            systemctl reload telegraf \
                && info "telegraf reloaded" \
                || { warn "reload failed, trying restart..."; systemctl restart telegraf && info "telegraf restarted"; }
        else
            warn "telegraf is not running — start it manually: systemctl start telegraf"
        fi
    else
        info "No telegraf config changes made — skip reload."
    fi
    # Logs after metrics: a run stopped by the telegraf check above leaves
    # Fluent Bit untouched.
    install_fluent_bit
    install_log_shipper

    info "Done."
}

main "$@"
