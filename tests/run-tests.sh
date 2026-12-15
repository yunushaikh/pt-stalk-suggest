#!/usr/bin/env bash
# Test suite for pt-stalk-suggest.
#   tests/run-tests.sh            run everything
#   tests/run-tests.sh --update   rewrite tests/expected/* from the current output
set -uo pipefail
export LC_ALL=C
export COLUMNS=100   # fixed report width so golden output does not depend on the terminal
here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
update=0; [[ ${1:-} == --update ]] && update=1
pass=0 fail=0
ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [[ -n ${2:-} ]] && printf '%s\n' "$2" | sed 's/^/        /'; }
eq()  { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1" "expected: $3"$'\n'"got:      $2"; fi; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

source "$root/lib/common.sh"
source "$root/lib/collect.sh"

echo "helpers"
eq "calc guarded division by zero" "$(calc '0 > 0 ? 0 / 0 : 0' 2>&1)" "0"
eq "calc decimals" "$(calc '10 / 4')" "2.5"
eq "calc big integer" "$(calc_int '15491214828032 + 1')" "15491214828033"
eq "human_bytes G" "$(human_bytes 80530636800)" "75G"
eq "human_bytes M.1" "$(human_bytes 1572864)" "1.5M"
eq "round_up" "$(round_up 8990 500)" "9000"
eq "pow2_up" "$(pow2_up 89029632)" "134217728"
eq "to_bytes" "$(to_bytes 4G)" "4294967296"
eq "human_dur minutes keep a decimal" "$(human_dur 162)" "2.7 min"
eq "human_dur hours" "$(human_dur 18000)" "5.0 h"
eq "human_dur days" "$(human_dur 400000)" "4.6 days"

echo "incident parsers"
source "$root/lib/sections/sessions.sh"
source "$root/lib/sections/locks.sh"
eq "epoch() without mktime (mawk)" "$(awk "$AWK_EPOCH"' BEGIN { print epoch("2026-10-23 14:40:31") - epoch("2026-10-22 23:59:59") }')" "52832"
eq "epoch() across a leap day" "$(awk "$AWK_EPOCH"' BEGIN { print epoch("2028-03-01 00:00:00") - epoch("2028-02-28 00:00:00") }')" "172800"
eq "statement shape" "$(printf '%s\n' "update t set s='x', n=42 where id IN (1,2,3) and k='a''b' and v2=7" | awk "$AWK_FINGERPRINT"' { print fingerprint($0) }')" "update t set s=?, n=? where id IN (?+) and k=? and v2=?"
printf 'TS 1 2026-10-24 09:05:35\n*************************** 1. row ***************************\n           Id: 7\n         User: app\n         Host: 10.0.0.5:51234\n           db: shop\n      Command: Query\n         Time: 19\n        State: Searching rows for update\n         Info: update orders\n                set status=1\n                where ref=5\n' >"$tmp/pl"
eq "processlist row, multi-line SQL joined" "$(parse_processlist "$tmp/pl" | cut -f1-9 | tr '\t' '|')" "1|7|app|10.0.0.5|shop|Query|19|Searching rows for update|update orders set status=1 where ref=5"
printf '      Time_ms: 19250\n    Rows_sent: 0\nRows_examined: 1200\n' >>"$tmp/pl"
eq "processlist row, sample time and Percona columns" "$(parse_processlist "$tmp/pl" | cut -f10-15 | tr '\t' '|')" "1|2026-10-24 09:05:35|19250|1200|0|$tmp/pl"

echo "mysqladmin parser"
# Three complete samples, one second apart, and a fourth cut short (as when
# pt-stalk stops mysqladmin mid-output): the fourth must be ignored.
{
    for i in 1 2 3; do
        printf '+------+------+\n| Variable_name | Value |\n+------+------+\n'
        printf '| Opened_tables | %d |\n| Threads_running | %d |\n| Uptime | %d |\n| Ssl_cipher | AES |\n+------+------+\n' \
            $((100 + i * i * 10)) $((i == 2 ? 9 : 3)) $((1000 + i))
    done
    printf '+------+------+\n| Variable_name | Value |\n+------+------+\n| Opened_tables | 999 |\n'
} >"$tmp/x-mysqladmin"
MEXT_OUT=$tmp/x.mext metrics_from_mysqladmin "$tmp/x-mysqladmin" >"$tmp/x.tsv"
eq "meta: 3 samples, 2 s, uptime 1003" "$(awk -F'\t' '$1 == "#meta"' "$tmp/x.tsv")" $'#meta\t3\t2\t1003'
# Opened_tables 110, 140, 190: win (190-110)/2 = 40/s, peak 50/s, life 190/1003
eq "counter first/last/win/peak" "$(awk -F'\t' '$1 == "Opened_tables" { print $2, $3, $8 + 0, $9 + 0 }' "$tmp/x.tsv")" "110 190 40 50"
eq "gauge min/max/avg" "$(awk -F'\t' '$1 == "Threads_running" { print $4, $5, $6 + 0 }' "$tmp/x.tsv")" "3 9 5"
eq "non-numeric variable skipped" "$(grep -c '^Ssl_cipher' "$tmp/x.tsv")" "0"
eq "pt-mext style row" "$(grep '^Opened_tables' "$tmp/x.mext" | tr '\t' ' ')" "Opened_tables 110 30 50"

echo "fixtures (golden summaries)"
mkdir -p "$here/expected"
for fx in "$here"/fixtures/*.tar.gz; do
    name=$(basename "$fx" .tar.gz)
    tar -C "$tmp" -xzf "$fx"
    out=$("$root/pt-stalk-suggest" --color never --all "$tmp/$name" 2>&1)
    # The summary table plus the status line of every detail block
    # The I/O, sessions and locks sections, the summary table, the status line
    # of every detail block, findings and caveats
    got=$(printf '%s\n' "$out" | sed -n '/^Disk and I\/O/,/^Details/p;/^  \[[A-Z]*\] /p;/^\(Other findings\|Caveats\)/,$p')
    if ((update)); then
        printf '%s\n' "$got" >"$here/expected/$name.txt"; ok "$name (updated)"
    elif diff -u "$here/expected/$name.txt" <(printf '%s\n' "$got") >"$tmp/diff"; then
        ok "$name"
    else
        bad "$name" "$(head -40 "$tmp/diff")"
    fi
done

echo "query cache lock waits (5.7)"
# The ps57-stalk capture has a 97% hit rate: REVIEW. Add processlist samples
# showing sessions waiting on the query cache mutex: it must become CHANGE High.
qc_line() { "$root/pt-stalk-suggest" --color never "$1" 2>&1 | grep -E '^  query_cache_type / _size '; }
eq "high hit rate, no waits: REVIEW" "$(qc_line "$tmp/ps57-stalk" | awk '{print $(NF-1)}')" "REVIEW"
cp -r "$tmp/ps57-stalk" "$tmp/ps57-qcwait"
p=$(ls "$tmp/ps57-qcwait" | sed -n 's/-mysqladmin$//p' | tail -1)
printf 'TS 1 2026-10-17 06:43:30\n*** 1. row ***\n  State: Waiting for query cache lock\nTS 2 2026-10-17 06:43:31\n*** 1. row ***\n  State: Sending data\n' >"$tmp/ps57-qcwait/$p-processlist"
eq "lock waits seen: CHANGE High" "$(qc_line "$tmp/ps57-qcwait" | awk '{print $(NF-1), $NF}')" "CHANGE High"

echo "directories with several servers or captures"
# Captures of two servers in one directory: only the newest capture's server
# is analysed, the other is listed as skipped.
mkdir -p "$tmp/mixed"; cp "$tmp"/ps80-idle/* "$tmp"/ps84-idle/* "$tmp/mixed/"
mixed=$("$root/pt-stalk-suggest" --color never "$tmp/mixed" 2>&1)
eq "mixed servers: one capture used" "$(printf '%s\n' "$mixed" | awk '/Captures used/ {print $3}')" "1:"
eq "mixed servers: version of the newest" "$(printf '%s\n' "$mixed" | awk '/^  Version/ {print $4}')" "8.4.11-11"
eq "mixed servers: caveat names the skipped one" "$(printf '%s\n' "$mixed" | grep -c 'different MySQL server')" "1"
mkdir -p "$tmp/same"; cp "$tmp"/ps84-idle/* "$tmp"/ps84-stalk/* "$tmp/same/"
eq "same server: idle + triggered pair combined" "$("$root/pt-stalk-suggest" --color never "$tmp/same" | awk '/Captures used/ {print $3}')" "3:"
one=$(ls "$tmp/ps84-stalk" | sed -n 's/-mysqladmin$//p' | head -1)
eq "--prefix picks one capture" "$("$root/pt-stalk-suggest" --color never -p "$one" "$tmp/ps84-stalk" | awk '/Captures used/ {print $3, $4}')" "1: $one"
mkdir -p "$tmp/empty"
eq "empty directory: clear error" "$("$root/pt-stalk-suggest" "$tmp/empty" 2>&1 | head -1)" "ERROR: no pt-stalk captures (*-mysqladmin) found under $tmp/empty"

echo "buffer pool outcomes"
# Derived inputs: scale a counter in every sample of a fixture copy.
scale_status() {   # dir variable factor
    local f
    for f in "$1"/*-mysqladmin; do
        awk -F'|' -v var="$2" -v k="$3" 'BEGIN { OFS = "|" } $2 ~ ("^ " var " ") { $3 = sprintf(" %-20d", int(($3 + 0) * k)) } 1' "$f" >"$f.new" && mv "$f.new" "$f"
    done
}
bp_line() { "$root/pt-stalk-suggest" --color never "$@" 2>&1 | awk '/^  innodb_buffer_pool_size / { $1 = ""; sub(/^ /, ""); print }'; }
cp -r "$tmp/ps80-stalk" "$tmp/bp-hot"; scale_status "$tmp/bp-hot" Innodb_buffer_pool_read_requests 0.1
eq "miss > 1% with headroom: increase" "$(bp_line "$tmp/bp-hot")" "64M increase to 128M CHANGE Low"
eq "miss > 1% without headroom: add RAM, then grow" "$(bp_line --os-reserve 65.9G "$tmp/bp-hot")" "64M add ~1G RAM, then 128M CHANGE Low"
eq "no memory left at all: add RAM" "$(bp_line --os-reserve 90G "$tmp/bp-hot")" "64M add RAM CHANGE High"
cp -r "$tmp/ps84-idle" "$tmp/bp-big"; scale_status "$tmp/bp-big" Innodb_buffer_pool_pages_data 0.3; scale_status "$tmp/bp-big" Innodb_buffer_pool_pages_free 600
eq "warm, mostly empty, no misses: can reduce" "$(bp_line "$tmp/bp-big")" "256M can reduce to 128M REVIEW Low"
eq "healthy: keep" "$(bp_line "$tmp/ps84-stalk")" "256M keep OK High"

echo "lock scenario (ps84-locks: scan UPDATEs without an index, an open transaction, ALTER behind it, a deadlock)"
locks=$("$root/pt-stalk-suggest" --color never "$tmp/ps84-locks" 2>&1)
has() { if printf '%s\n' "$locks" | grep -qE "$2"; then ok "$1"; else bad "$1" "no line matching: $2"; fi; }
has "transactions counted once per sample" '^  Transactions +up to 40 open at once; up to 38 waiting'
has "server clock (UTC) converted to host time (IST)" '^ +31s  trx 2606 '
has "big locker found" 'trx 2606 \(thread 18\): 304\.1k rows locked, 0 modified'
has "top blocker from pt-stalk lock-waits" 'thread 18 from .* blocks up to 38 transactions'
has "metadata lock wait: ALTER behind open transaction" 'Metadata \(table-level\) lock waits.*: 2 session'
has "metadata lock: SELECT queued behind the ALTER" 'waits +thread 60 .*select \* from jobs'
has "processlist metadata-lock state" 'Waiting for table metadata lock'
has "deadlock time placed relative to the capture" 'Latest deadlock +2026-10-24 03:35:30 \(5 s before the first capture\) on `lab`.`acct`'
has "waits on PRIMARY explained" 'Waits on index PRIMARY'

echo "old InnoDB statistics (made-up counters on the ps84-idle fixture)"
set_var() {   # dir name value
    local f
    for f in "$1"/*-variables; do
        awk -F'\t' -v n="$2" -v v="$3" 'BEGIN { OFS = "\t" } $1 == n { $2 = v } 1' "$f" >"$f.new" && mv "$f.new" "$f"
    done
}
set_status() {   # dir variable awk-expression-of-k (k = sample number in the file)
    local f
    for f in "$1"/*-mysqladmin; do
        awk -F'|' -v var="$2" 'BEGIN { OFS = "|" } /Variable_name/ { k++ } $2 ~ ("^ " var " ") { $3 = sprintf(" %-20d", '"$3"') } 1' "$f" >"$f.new" && mv "$f.new" "$f"
    done
}
set_util() {   # dir device awk-expression-of-k (k = iostat block number)
    local f
    for f in "$1"/*-iostat; do
        awk -v dev="$2" '/^Device/ { k++ } $1 == dev { $NF = sprintf("%.2f", '"$3"') } 1' "$f" >"$f.new" && mv "$f.new" "$f"
    done
}
add_loop() {   # dir: one connection running the same SELECT with a new value every second
    local m
    for m in "$1"/*-meminfo; do
        awk '/^TS / { i++; print; printf "*************************** 1. row ***************************\n           Id: 77\n         User: app\n         Host: 10.0.0.9:5000\n           db: shop\n      Command: Query\n         Time: 0\n        State: executing\n         Info: select * from orders where ref = %d and active = 1\n", 1000 + i }' "$m" >"${m%-meminfo}-processlist"
    done
}
stale() {   # dir: a scan-heavy loop after a dump restore, ANALYZE at the 5th sample
    cp -r "$tmp/ps84-idle" "$1"
    set_status "$1" Handler_read_rnd_next '900000000 + 60000 * k'
    set_status "$1" Innodb_rows_read '800000000 + 58000 * k'
    set_status "$1" Handler_read_key '700000000 + 100 * k'
    set_status "$1" Handler_read_next '600000000 + 50 * k'
    set_status "$1" Com_lock_tables 400
    set_status "$1" Com_drop_table 400
    set_status "$1" Com_alter_table 810
    set_status "$1" Com_analyze '(k < 5 ? 2 : 3)'
    add_loop "$1"
}
stale "$tmp/st-off"; set_var "$tmp/st-off" innodb_stats_auto_recalc OFF
st=$("$root/pt-stalk-suggest" --color never "$tmp/st-off" 2>&1)
# a pattern may span a wrapped line: also try the text with lines joined
shas() {
    if printf '%s\n' "$st" | grep -qE "$2" || printf '%s\n' "$st" | sed 's/^ *//' | tr '\n' ' ' | tr -s ' ' | grep -qE "${2#^}"; then ok "$1"
    else bad "$1" "no line matching: $2"; fi
}
shas "OFF with scans and a loop: likely cause at the top" '^Likely cause  \(confidence Medium\)$'
if [[ $(printf '%s\n' "$st" | grep -nE '^(Likely cause|Memory budget)' | cut -d: -f2 | tr '\n' ' ') == "Likely cause  (confidence Medium) Memory budget " ]]; then ok "likely cause comes before the other sections"; else bad "likely cause comes before the other sections"; fi
shas "setting suggested ON, High" '^  innodb_stats_auto_recalc +OFF +ON +CHANGE +High'
shas "scan share" 'Handler_read_rnd_next 60\.0k rows/s, 99\.8% of row reads'
shas "loop: thread, table, samples" 'thread 77 \(app@10\.0\.0\.9\) ran the same statement on shop\.orders with different values in 30 of 30 snapshots'
shas "dump restore pattern" 'Looks like a mysqldump restore since startup: Com_lock_tables 400, Com_drop_table 400, Com_alter_table 810'
shas "ANALYZE during the capture" 'ANALYZE TABLE ran during the capture, between 06:46:56 and 06:46:57 host time \(Com_analyze 2 -> 3\)'
shas "fix names the table" 'ANALYZE NO_WRITE_TO_BINLOG TABLE shop\.orders;'
shas "8.4 uses SET PERSIST" 'SET PERSIST innodb_stats_auto_recalc = ON;'
shas "never stated as certain" '^  Not certain: pt-stalk records no EXPLAIN'

stale "$tmp/st-on"
st=$("$root/pt-stalk-suggest" --color never "$tmp/st-on" 2>&1)
if printf '%s\n' "$st" | grep -q '^Likely cause'; then bad "ON: no likely-cause section"; else ok "ON: no likely-cause section"; fi
shas "ON: kept" '^  innodb_stats_auto_recalc +ON +keep +OK +High'
shas "ON: scans still reported, EXPLAIN first" 'Full table scans: .*EXPLAIN the statements first'
shas "ON: loop still reported" '^  \* One connection in a loop: thread 77'

cp -r "$tmp/ps84-idle" "$tmp/st-quiet"; set_var "$tmp/st-quiet" innodb_stats_auto_recalc OFF
st=$("$root/pt-stalk-suggest" --color never "$tmp/st-quiet" 2>&1)
shas "OFF without scans: still CHANGE High" '^  innodb_stats_auto_recalc +OFF +ON +CHANGE +High'
if printf '%s\n' "$st" | grep -qE '^Likely cause|Full table scans'; then bad "OFF without scans: no likely cause, no scan finding"; else ok "OFF without scans: no likely cause, no scan finding"; fi
shas "OFF: says ON does not repair old statistics" 'ON does not repair statistics that are already'

cp -r "$tmp/ps84-idle" "$tmp/st-pfs"
set_status "$tmp/st-pfs" Handler_read_rnd_next '900000000 + 300000 * k'
st=$("$root/pt-stalk-suggest" --color never "$tmp/st-pfs" 2>&1)
shas "scans outside InnoDB (performance_schema, temp tables) named as such" 'most scanned rows are not in InnoDB tables'

echo "disk verdict"
cp -r "$tmp/ps84-idle" "$tmp/dk-peak"; set_util "$tmp/dk-peak" dm-0 '(k == 10 ? 46.9 : 0.9)'
eq "one busy second is not pressure" "$("$root/pt-stalk-suggest" --color never "$tmp/dk-peak" 2>&1 | grep -c 'Verdict  *The data disk is not the bottleneck: %util avg 2.5 (max 46.9)')" "1"
cp -r "$tmp/ps84-idle" "$tmp/dk-busy"; set_util "$tmp/dk-busy" dm-0 '85'
eq "sustained utilisation is pressure" "$("$root/pt-stalk-suggest" --color never "$tmp/dk-busy" 2>&1 | grep -c 'Verdict  *The data disk is under pressure (%util avg 85.0, at 80% or more in 100% of samples')" "1"
cp -r "$tmp/ps84-idle" "$tmp/dk-mid"; set_util "$tmp/dk-mid" dm-0 '(k % 5 == 0 ? 70 : 5)'
eq "busy at times" "$("$root/pt-stalk-suggest" --color never "$tmp/dk-mid" 2>&1 | grep -c 'Verdict  *The data disk is busy at times (%util max 70.0')" "1"

echo "what stands out (ranked, any capture)"
# the first entry under "What stands out", and whether a phrase is in the section
so_first() { "$root/pt-stalk-suggest" --color never "$1" 2>&1 | sed -n '/^What stands out/,/^[A-Z]/p' | grep -m1 -E '^  (HIGH|MEDIUM|LOW|Nothing)' | sed 's/  (see .*//; s/\(window\.\).*/\1/; s/ *$//'; }
so_has() { "$root/pt-stalk-suggest" --color never "$1" 2>&1 | sed -n '/^What stands out/,/^Memory budget/p' | tr '\n' ' ' | tr -s ' ' | grep -qE "$2"; }
eq "idle 5.7: nothing stands out" "$(so_first "$tmp/ps57-idle")" "  Nothing stands out in this window."
eq "idle 8.4: nothing stands out" "$(so_first "$tmp/ps84-idle")" "  Nothing stands out in this window."
eq "lock scenario: row lock waits first" "$(so_first "$tmp/ps84-locks")" "  HIGH    Transactions wait for row locks"
if so_has "$tmp/ps84-locks" 'HIGH A statement locks far more rows than it changes .* thread 18: 304\.1k rows locked, 0 modified'; then ok "lock scenario: the scanning locker"; else bad "lock scenario: the scanning locker"; fi
if so_has "$tmp/ps84-locks" 'HIGH Sessions wait for a table-level lock'; then ok "lock scenario: metadata lock waits"; else bad "lock scenario: metadata lock waits"; fi
if so_has "$tmp/ps84-locks" 'Checked and normal: the 295\.2k rows/s read by scans are not in InnoDB tables'; then ok "lock scenario: pt-stalk's data_locks scans not blamed"; else bad "lock scenario: pt-stalk's data_locks scans not blamed"; fi
eq "busy 8.4: CPU saturation first" "$(so_first "$tmp/ps84")" "  HIGH    CPUs are saturated"
if so_has "$tmp/ps84" 'MEDIUM The data disk is under pressure'; then ok "busy 8.4: disk pressure listed"; else bad "busy 8.4: disk pressure listed"; fi
eq "old statistics first" "$(so_first "$tmp/st-off")" "  HIGH    Queries scan whole tables while statistics are never refreshed (innodb_stats_auto_recalc = OFF)"
eq "setting ON: scans as an ordinary finding" "$(so_first "$tmp/st-on")" "  MEDIUM  Full table scans read 60.0k rows/s"
eq "one busy disk second does not stand out" "$(so_first "$tmp/dk-peak")" "  Nothing stands out in this window."

echo "processlist mode (--processlist --time)"
# Thread 7 runs the same text twice (Time resets); thread 8 runs one long
# UPDATE that spans both captures; thread 9 is too short; the sleeping
# session, pt-stalk's own query and pt-mysql-summary's untimed snapshot are
# left out.
pl_row() {   # id user command time state info [rows_examined]
    printf '*************************** 1. row ***************************\n           Id: %s\n         User: %s\n         Host: 10.0.0.5:4000\n           db: shop\n      Command: %s\n         Time: %s\n        State: %s\n         Info: %s\n' "${@:1:6}"
    [[ -n ${7:-} ]] && printf 'Rows_examined: %s\n' "$7"
    return 0
}
mkdir -p "$tmp/plmode/samples"
{
    for i in 0 1 2 3; do
        printf 'TS %d.01 2026-01-01 00:00:%02d\n' $((1000 + i)) "$i"
        pl_row 7 app Query $((i < 2 ? 11 + i : i - 2)) "User sleep" "select sleep(30)"
        pl_row 8 app Query $((20 + i)) "Searching rows for update" "update t set a=1 where id=5" $((1000 * (i + 1)))
        pl_row 9 app Query 3 updating "update t set a=1 where id=6"
        pl_row 10 app Sleep 100 "" NULL
        pl_row 11 root Query 50 executing "SHOW ENGINE INNODB STATUS"
    done
} >"$tmp/plmode/2026_01_01_00_00_00-processlist"
{ printf 'TS 1010.01 2026-01-01 00:00:10\n'; pl_row 8 app Query 30 "Searching rows for update" "update t set a=1 where id=5" 9000; } >"$tmp/plmode/2026_01_01_00_00_10-processlist"
pl_row 12 app Query 500 executing "select 1" >"$tmp/plmode/samples/mysql-processlist"
pl=$("$root/pt-stalk-suggest" --color never --processlist --time 10 "$tmp/plmode" 2>&1)
phas() { if printf '%s\n' "$pl" | grep -qE "$2"; then ok "$1"; else bad "$1" "no line matching: $2"$'\n'"$pl"; fi; }
phas "two entries" '^Statements \(2\)$'
phas "longest first, one run across both captures" '^ +1\. 30 s  thread 8  app@10\.0\.0\.5  db shop  Query, state: Searching rows for update$'
phas "run spans captures, rows examined at the longest, still running" 'seen 2026-01-01 00:00:00 \.\. 00:00:10 in 5 snapshots; rows examined 9000; still running when'
phas "same thread and text: runs counted, longest kept" '^ +2\. 12 s  thread 7 '
phas "runs counted" 'this thread ran it 2 times, the longest'
phas "untimed snapshot skipped" '^  Skipped +samples/mysql-processlist'
if printf '%s\n' "$pl" | grep -qE 'thread (9|10|11|12) '; then bad "short, sleeping and pt-stalk sessions left out" "$pl"; else ok "short, sleeping and pt-stalk sessions left out"; fi
eq "--time=10 works like --time 10" "$("$root/pt-stalk-suggest" --color never --processlist --time=10 "$tmp/plmode" 2>&1)" "$pl"
eq "--time = 10 works like --time 10" "$("$root/pt-stalk-suggest" --color never --processlist --time = 10 "$tmp/plmode" 2>&1)" "$pl"
phas "SQL text shown when Time_ms is missing (community MySQL)" '^ +update t set a=1 where id=5$'
phas "both captures read" '^  Files +2: '
eq "--prefix picks one capture" "$("$root/pt-stalk-suggest" --color never --processlist --time 10 -p 2026_01_01_00_00_10 "$tmp/plmode" 2>&1 | grep -c '^ *[0-9]*\. ')" "1"
eq "no match prints none" "$("$root/pt-stalk-suggest" --color never --processlist --time 100 "$tmp/plmode" 2>&1 | grep -c 'No statement ran for 100 s')" "1"

echo "documentation sample"
# docs/example-output.txt (shown in the README) must be what the tool prints
# for the ps84-locks fixture, so the sample never drifts from real output.
sample=$("$root/pt-stalk-suggest" --color never "$tmp/ps84-locks" 2>&1 | sed "s|$tmp/ps84-locks|/var/lib/pt-stalk|; s/[[:space:]]*$//")
if ((update)); then
    printf '%s\n' "$sample" >"$root/docs/example-output.txt"; ok "docs/example-output.txt (updated)"
elif diff -u "$root/docs/example-output.txt" <(printf '%s\n' "$sample") >"$tmp/diff"; then
    ok "docs/example-output.txt matches the ps84-locks fixture"
else
    bad "docs/example-output.txt is out of date (run tests/run-tests.sh --update)" "$(head -20 "$tmp/diff")"
fi

echo "single-file build"
mkdir -p "$tmp/standalone"
if "$root/tools/build.sh" "$tmp/standalone/pt-stalk-suggest" >/dev/null; then
    for fx in "$here"/fixtures/*.tar.gz; do
        name=$(basename "$fx" .tar.gz)
        # run from a directory with no lib/ next to it
        if diff <(cd "$tmp/standalone" && ./pt-stalk-suggest --color never --all "$tmp/$name" 2>&1) \
                <("$root/pt-stalk-suggest" --color never --all "$tmp/$name" 2>&1) >"$tmp/diff"; then
            ok "standalone output identical: $name"
        else
            bad "standalone output differs: $name" "$(head -20 "$tmp/diff")"
        fi
    done
else
    bad "tools/build.sh failed"
fi

echo "privacy"
# No case numbers or ticket paths anywhere in the repository; optional local
# denylist (customer names, domains) kept OUTSIDE the repository.
deny=${PT_SUGGEST_DENYLIST:-$HOME/.config/pt-stalk-suggest/denylist}
mapfile -t repo_files < <(cd "$root" && git ls-files --cached --others --exclude-standard 2>/dev/null | grep -v '^tests/fixtures/')
hits=$(cd "$root" && grep -nE 'CS0[0-9]{6}|data/ticket' "${repo_files[@]}" 2>/dev/null | grep -v '^tests/run-tests.sh:')
for fx in "$here"/fixtures/*.tar.gz; do
    hits+=$(tar -xzOf "$fx" | grep -cE 'CS0[0-9]{6}' | grep -v '^0$' | sed "s|^|$fx: |")
done
if [[ -r $deny ]]; then
    while IFS= read -r w; do
        [[ -z $w || $w == \#* ]] && continue
        hits+=$(cd "$root" && grep -nliF "$w" "${repo_files[@]}" 2>/dev/null)
        for fx in "$here"/fixtures/*.tar.gz; do tar -xzOf "$fx" | grep -qiF "$w" && hits+=" $fx"; done
    done <"$deny"
fi
if [[ -z $hits ]]; then
    ok "no case numbers / denylisted names in the repo (denylist: $([[ -r $deny ]] && echo used || echo not present))"
else
    bad "identifiers found" "$hits"
fi

echo
echo "passed $pass, failed $fail"
((fail == 0))
