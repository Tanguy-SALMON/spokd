#!/bin/bash
# Hub snapshot of Candlesourcd's database for a spoke copy (PLAN-CANDLES.md § 2 step 2, 3.2, 3.3; task T2).
# Reads the live database read-only (VACUUM INTO) and writes only under the root:
#   <root>/snap/<id>/{manifest.json, config.toml, bin/candlesourcd, data/candlesourcd.db, data/us_sessions.json}
#   <root>/latest   the id of the newest published snapshot
# The last 2 snapshots are kept. id = first 16 hex of the copy's sha256.
#
# usage: candles_snapshot.sh [--dry-run] [--root DIR]
#   --dry-run  only print the gate; writes nothing
# env: CANDLES_HUB_URL (http://127.0.0.1:8120), CANDLES_SRC (the Candlesourcd folder), CANDLES_DB, CANDLES_ROOT,
#      CANDLES_SETTLE_S (3600), CANDLES_TRIM (1: empty the tables studies do not read, D-2), CANDLES_SPOKE_PORT (18124)
# exit: 0 published (dry run: gate passes), 3 gate refused (the previous snapshot stays), 1 error, 2 usage
set -euo pipefail
export PATH=/usr/bin:/bin
umask 077

HUB=${CANDLES_HUB_URL:-http://127.0.0.1:8120}
SRC=${CANDLES_SRC:-/Users/admin/CompilePlayGround/Candlesourcd}
DB=${CANDLES_DB:-$SRC/data/candlesourcd.db}
ROOT=${CANDLES_ROOT:-$HOME/.spokd/candles-hub}
SETTLE_S=${CANDLES_SETTLE_S:-3600}
TRIM=${CANDLES_TRIM:-1}
PORT=${CANDLES_SPOKE_PORT:-18124}
SQLITE=/usr/bin/sqlite3
MAX_SLEEP_AGE_S=7200 # the hub must not have slept in the last 2 h (a catch-up may still be filling holes)
KEEP=2
DRY=0

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') candles_snapshot: $*"; }
die() { log "error: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
	case $1 in
	--dry-run) DRY=1 ;;
	--root) [ $# -ge 2 ] || { echo "--root needs a folder" >&2; exit 2; }; ROOT=$2; shift ;;
	*) echo "usage: candles_snapshot.sh [--dry-run] [--root DIR]" >&2; exit 2 ;;
	esac
	shift
done
case $SETTLE_S$PORT in *[!0-9]*) die "CANDLES_SETTLE_S and CANDLES_SPOKE_PORT must be numbers" ;; esac

# --- gate -----------------------------------------------------------------------------------------------------------
# q JSON EXPR: evaluate one SQL expression over a JSON document bound to j; empty on invalid JSON.
q() {
	local doc=${1//\'/\'\'}
	$SQLITE :memory: "SELECT $2 FROM (SELECT '$doc' AS j) WHERE json_valid(j)" 2>/dev/null || true
}
get() { curl -s -f -m 10 "$HUB$1" 2>/dev/null || true; }

health=$(get /v1/health)
iex=$(get /v1/iex/status)
binance=$(get /v1/binance/status)
now=$(date +%s)
refused=0
check() { # name, value, ok(0/1)
	if [ "$3" = 1 ]; then log "gate ok: $1 = $2"; else log "gate REFUSED: $1 = ${2:-<no answer>}"; refused=1; fi
}

v=$(q "$health" "json_extract(j,'\$.status')")
check health.status "$v" "$([ "$v" = ok ] && echo 1 || echo 0)"
v=$(q "$health" "json_extract(j,'\$.integrity.status')")
check health.integrity "$v" "$([ "$v" = ok ] && echo 1 || echo 0)"
# sleep.last_ts must be present: null, or older than MAX_SLEEP_AGE_S
last_sleep=$(q "$health" "CASE json_type(j,'\$.sleep.last_ts') WHEN 'null' THEN 'null' WHEN 'integer' THEN json_extract(j,'\$.sleep.last_ts') ELSE '' END")
ok=0
if [ "$last_sleep" = null ]; then ok=1; elif [ -n "$last_sleep" ] && [ $((now - last_sleep)) -ge $MAX_SLEEP_AGE_S ]; then ok=1; fi
check health.sleep.last_ts "$last_sleep" $ok
for pair in iex binance; do
	doc=${!pair}
	v=$(q "$doc" "COALESCE(json_extract(j,'\$.state'),'') || '/' || CASE json_type(j,'\$.history_ok') WHEN 'true' THEN 'history_ok' ELSE 'history_not_ok' END")
	check "$pair" "$v" "$([ "$v" = subscribed/history_ok ] && echo 1 || echo 0)"
done

if [ $refused = 1 ]; then log "gate refused: the previous snapshot is kept"; exit 3; fi
if [ $DRY = 1 ]; then log "dry run: the gate passes, nothing written"; exit 0; fi

# --- prepare --------------------------------------------------------------------------------------------------------
case $ROOT in /*) ;; *) die "the root must be an absolute path: $ROOT" ;; esac
case "$ROOT$DB" in *\'* | *\?* | *\#*) die "quote, ? or # in a path" ;; esac
[ -f "$DB" ] || die "no database at $DB"
[ -x "$SRC/bin/candlesourcd" ] || die "no binary at $SRC/bin/candlesourcd"
[ -f "$SRC/data/us_sessions.json" ] || die "no calendar at $SRC/data/us_sessions.json"
[ -f "$SRC/config.toml" ] || die "no config.toml in $SRC"
src_real=$(cd "$SRC" && pwd -P)
case "$ROOT/" in "$SRC"/* | "$src_real"/*) die "the root must not be inside $src_real" ;; esac # before anything is made
mkdir -p "$ROOT"
ROOT=$(cd "$ROOT" && pwd -P)
case "$ROOT/" in "$src_real"/*) die "the root must not be inside $src_real" ;; esac

# one run at a time; a lock left by a dead process is removed
if ! mkdir "$ROOT/lock" 2>/dev/null; then
	pid=$(cat "$ROOT/lock/pid" 2>/dev/null || true)
	if [ -z "$pid" ] || kill -0 "$pid" 2>/dev/null; then die "another run holds $ROOT/lock (pid ${pid:-unknown})"; fi
	rm -rf "$ROOT/lock"
	mkdir "$ROOT/lock"
fi
echo $$ >"$ROOT/lock/pid"
tmp="$ROOT/tmp/$$"
trap 'rm -rf "$tmp" "$ROOT/lock"' EXIT
trap 'exit 1' INT TERM HUP
rm -rf "$ROOT/tmp" # leftovers of a killed run; safe under the lock
mkdir -p "$tmp/snap/bin" "$tmp/snap/data"
copy="$tmp/snap/data/candlesourcd.db"

# --- copy, trim, check ----------------------------------------------------------------------------------------------
cut=$(date +%s) # before the read starts: every row in the copy was written by about this time
log "VACUUM INTO from $DB (read-only)"
$SQLITE -bail -cmd '.timeout 60000' "file:$DB?mode=ro" "VACUUM INTO '$copy'" || die "VACUUM INTO failed"
$SQLITE -bail "$copy" 'PRAGMA journal_mode=DELETE' >/dev/null # one file, no -wal next to it

trimmed=false
if [ "$TRIM" = 1 ]; then
	# studies read iex_bars / binance_bars and the registry; a table this copy does not have is skipped
	for t in candles revisions sip_candles sip_state parity_days parity_minutes import_rows import_runs; do
		if [ -n "$($SQLITE "$copy" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='$t'")" ]; then
			$SQLITE -bail "$copy" "DELETE FROM $t" || die "trim of $t failed"
		fi
	done
	$SQLITE -bail "$copy" VACUUM || die "VACUUM of the trimmed copy failed"
	trimmed=true
fi
for check_name in quick_check integrity_check; do
	r=$($SQLITE -bail "$copy" "PRAGMA $check_name") || die "$check_name failed to run"
	[ "$r" = ok ] || die "$check_name of the copy: $r"
done

# --- binary, calendar, config ---------------------------------------------------------------------------------------
cp "$SRC/bin/candlesourcd" "$tmp/snap/bin/candlesourcd"
chmod 700 "$tmp/snap/bin/candlesourcd"
cp "$SRC/data/us_sessions.json" "$tmp/snap/data/us_sessions.json"

# universe TABLE: the symbols and history_days lines of one source table of the hub's config (nothing else is taken)
universe() {
	awk -v table="[$1]" '
		/^\[/ { inside = ($1 == table); arr = 0 }
		inside && /^(symbols|history_days)[ \t]*=/ { print; arr = ($0 ~ /\[/ && $0 !~ /\]/); next }
		inside && arr { print; if ($0 ~ /\]/) arr = 0 }
	' "$SRC/config.toml"
}
{
	cat <<CFG
# Generated by Spokd/tools/candles_snapshot.sh for a spoke copy: serves the stored rows, collects nothing, no secrets.
data_dir = "data"
port = $PORT
extra_ports = []
readers = 8
cache_mb = 32
memory_soft_limit_mb = 128
calendar_file = "data/us_sessions.json"
foreign_databases = []

[tradingview]
enabled = false

[alpaca_sip]
enabled = false

[alpaca_iex]
enabled = false
CFG
	universe alpaca_iex
	printf '\n[binance]\nenabled = false\n'
	universe binance
} >"$tmp/snap/config.toml"

# --- manifest -------------------------------------------------------------------------------------------------------
db_sha=$(shasum -a 256 "$copy" | awk '{print $1}')
db_bytes=$(stat -f %z "$copy")
bin_sha=$(shasum -a 256 "$tmp/snap/bin/candlesourcd" | awk '{print $1}')
id=${db_sha:0:16}
schema=$($SQLITE "$copy" 'SELECT version FROM schema_version')
case $schema in '' | *[!0-9]*) die "no schema_version in the copy" ;; esac
settled=$((cut - SETTLE_S))

# series: every stored 1Min row, latest version per minute (as the reader serves it).
# days: [UTC day, count, sum ts, sum close*1e6] over the minutes that ended by settled_until (the drift check, T13).
$SQLITE -bail "$copy" >"$tmp/snap/manifest.json" <<SQL || die "manifest failed"
PRAGMA temp_store=FILE;
CREATE TEMP TABLE bars AS
SELECT i.symbol AS symbol, x.source AS source, x.ts AS ts, x.close AS close
FROM (
	SELECT 'iex' AS source, series_id, ts, close,
		row_number() OVER (PARTITION BY series_id, ts ORDER BY received_ms DESC, id DESC) AS n FROM iex_bars
	UNION ALL
	SELECT 'binance', series_id, ts, close,
		row_number() OVER (PARTITION BY series_id, ts ORDER BY received_ms DESC, id DESC) FROM binance_bars
) x JOIN series s ON s.id = x.series_id AND s.timeframe = '1Min' JOIN instruments i ON i.id = s.instrument_id
WHERE x.n = 1;
SELECT json_object(
	'id', '$id', 'db_sha256', '$db_sha', 'db_bytes', $db_bytes, 'binary_sha256', '$bin_sha',
	'schema_version', $schema, 'cut', $cut, 'settle_s', $SETTLE_S, 'settled_until', $settled,
	'gate', json_object('health', 'ok', 'integrity', 'ok', 'iex', 'subscribed/history_ok',
		'binance', 'subscribed/history_ok', 'last_sleep_ts', json('$last_sleep')),
	'trimmed', json('$trimmed'),
	'series', (SELECT json_group_object(symbol, json_object('source', source, 'first_ts', f, 'last_ts', l, 'count', c))
		FROM (SELECT symbol, min(source) AS source, min(ts) AS f, max(ts) AS l, count(*) AS c FROM bars
			GROUP BY symbol ORDER BY symbol)),
	'days', (SELECT json_group_object(symbol, json(d)) FROM (
		SELECT symbol, json_group_array(json_array(day, c, st, sc) ORDER BY day) AS d FROM (
			SELECT symbol, date(ts, 'unixepoch') AS day, count(*) AS c, sum(ts) AS st,
				sum(CAST(round(close * 1000000) AS INTEGER)) AS sc
			FROM bars WHERE ts + 60 <= $settled GROUP BY symbol, day)
		GROUP BY symbol ORDER BY symbol))
);
SQL
m=$(<"$tmp/snap/manifest.json")
[ "$(q "$m" "(SELECT count(*) FROM json_each(j,'\$.series')) > 0")" = 1 ] || die "the manifest lists no iex/binance series"

# --- publish (atomic rename), keep the last $KEEP -------------------------------------------------------------------
mkdir -p "$ROOT/snap"
if [ -e "$ROOT/snap/$id" ]; then mv "$ROOT/snap/$id" "$tmp/replaced"; fi
mv "$tmp/snap" "$ROOT/snap/$id"
echo "$id" >"$tmp/latest"
mv -f "$tmp/latest" "$ROOT/latest"

# newest first by the manifest's cut; only folders named like an id are ever removed
for d in "$ROOT"/snap/*/; do
	d=${d%/}
	n=${d##*/}
	[[ $n =~ ^[0-9a-f]{16}$ ]] || continue
	c=$($SQLITE :memory: "SELECT json_extract(CAST(readfile('$d/manifest.json') AS TEXT),'\$.cut')" 2>/dev/null || true)
	echo "${c:-0} $n"
done | sort -rn | awk -v keep=$KEEP -v cur="$id" '$2 != cur && ++others >= keep { print $2 }' |
	while read -r old; do
		rm -rf "$ROOT/snap/$old"
		log "removed old snapshot $old"
	done

log "published $ROOT/snap/$id ($db_bytes bytes, trimmed=$trimmed, settled_until=$settled, took $(($(date +%s) - now)) s)"
