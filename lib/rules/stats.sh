# shellcheck shell=bash
# InnoDB persistent statistics: innodb_stats_auto_recalc, and the signs that
# queries scan whole tables because the statistics are old.
#
#   detect_table_scans   SCAN_*      most row reads are table scans, on InnoDB tables
#   detect_query_loop    LOOP_*      one connection runs the same statement shape again and again
#   detect_dump_restore  DUMP_*      counters look like a mysqldump restore since startup
#   detect_analyze_run   AN_*        ANALYZE TABLE ran during the capture: rates before/after
#   rule_stats_auto_recalc           the parameter itself (Summary / Details)
#   render_likely_cause              "Likely cause" at the top of the report when the
#                                    setting is OFF and scans or a loop are seen
#
# Source (Percona Server 5.7.44-48 / 8.0.46-37 / 8.4.11-11), see docs/FORMULAS.md:
#   row_update_statistics_if_needed()  row/row0mysql.cc  5.7:1847  8.0:1589  8.4:1592
#     persistent stats: recalc queued when rows changed > n_rows / 10 AND auto recalc on
#     transient stats:  recalculated when rows changed > 16 + n_rows / 16
#   dict_stats_auto_recalc_is_enabled() include/dict0stats.ic  5.7:149  8.0/8.4:133
#     a table's STATS_AUTO_RECALC option overrides the global setting
#   default ON  handler/ha_innodb.cc  5.7:22018  8.0:23224  8.4:23396

# pt-stalk's own collection queries, measured on idle lab servers
PTSTALK_FULL_JOIN_57=10      # Select_full_join/s
PTSTALK_FULL_JOIN_80=4
SCAN_MIN_ROWS=10000          # Handler_read_rnd_next/s (pt-stalk alone: 1.2k-1.7k/s)
SCAN_MIN_SHARE=90            # % of rnd_next + read_key + read_next
SCAN_HEAVY_ROWS=100000       # Handler_read_rnd_next/s that is heavy whatever the share

# First table a statement reads or changes, as schema.table (db = session db)
AWK_FIRST_TABLE='
    function first_table(sql, db,   q, m) {
        q = " " tolower(sql); sql = " " sql
        while (match(q, /[^a-z0-9_$](update|into|from|join) +`?[a-z0-9_$]+`?(\.`?[a-z0-9_$]+`?)?/)) {
            m = substr(sql, RSTART + 1, RLENGTH - 1); sub(/^[A-Za-z]+ +/, "", m)
            if (tolower(m) !~ /^(select|set|dual|lateral)$/) {
                gsub(/`/, "", m)
                if (m !~ /\./ && db != "" && db != "NULL") m = db "." m
                return m
            }
            q = substr(q, RSTART + RLENGTH); sql = substr(sql, RSTART + RLENGTH)
        }
        return ""
    }'

stats_auto_recalc_off() { [[ ${VARS[innodb_stats_auto_recalc]:-ON} == OFF && ${VARS[innodb_stats_persistent]:-ON} == ON ]]; }

# ---------------------------------------------------------------------------
detect_table_scans() {
    SCAN_FIRES=0 SCAN_RND=0 SCAN_SHARE=0 SCAN_SHARE_TXT=0% SCAN_INNODB=0 SCAN_ROWS_READ=0
    has_stat Handler_read_rnd_next || return 0
    local rnd key nxt rr
    rnd=$(sn Handler_read_rnd_next win); key=$(sn Handler_read_key win); nxt=$(sn Handler_read_next win)
    rr=$(sn Innodb_rows_read win)
    SCAN_RND=$rnd SCAN_ROWS_READ=$rr
    SCAN_SHARE=$(calc "$rnd + $key + $nxt > 0 ? 100 * $rnd / ($rnd + $key + $nxt) : 0")
    # Handler_read_rnd_next also counts internal temporary tables and
    # performance_schema tables (pt-stalk's own data_locks dump); InnoDB's own
    # row counter tells whether the scanned rows are in InnoDB tables.
    SCAN_SHARE_TXT=$(awk -v x="$SCAN_SHARE" 'BEGIN { printf "%.1f%%", x }')
    is "$rr >= 0.5 * $rnd" && SCAN_INNODB=1
    # mostly scans, or simply a lot of scanning (the earlier volume rule)
    is "$SCAN_INNODB && (($rnd >= $SCAN_MIN_ROWS && $SCAN_SHARE > $SCAN_MIN_SHARE) || $rnd >= $SCAN_HEAVY_ROWS)" && SCAN_FIRES=1
    return 0
}

scan_evidence() {
    printf 'Table scans: Handler_read_rnd_next %s rows/s, %s of row reads (rnd_next + read_key + read_next); Innodb_rows_read %s/s, so the scanned rows are in InnoDB tables' \
        "$(human_num "$SCAN_RND")" "$SCAN_SHARE_TXT" "$(human_num "$SCAN_ROWS_READ")"
}

# ---------------------------------------------------------------------------
# One connection running one statement shape in more than half of the
# processlist snapshots, as separate runs (different values or a new start).
detect_query_loop() {
    LOOP_FOUND=0
    processlist_tsv || return 0
    local row
    row=$(awk -F'\t' "$ACTIVE_FILTER$AWK_FINGERPRINT$AWK_FIRST_TABLE"'
        { if ($1 + 0 > total) total = $1 + 0 }
        active() {
            f = fingerprint($9); k = $2 SUBSEP f; start = $10 - $7
            if (!((k, $1) in seen)) { seen[k, $1] = 1; n[k]++ }
            d = start - ls[k]; if (d < 0) d = -d
            if (!(k in runs)) { runs[k] = 1; first[k] = $11; who[k] = $3 "@" $4; tbl[k] = first_table($9, $5) }
            else if ($9 != lq[k] || d > 2) runs[k]++
            lq[k] = $9; ls[k] = start; last[k] = $11; lastts[k] = $10
        }
        END {
            for (k in n) if (n[k] * 2 > total && runs[k] >= 3 && (best == "" || n[k] > n[best] || (n[k] == n[best] && k < best))) best = k
            if (best == "") exit
            split(best, p, SUBSEP)
            printf "%s\t%s\t%d\t%d\t%d\t%s\t%s\t%s\t%s\t%s\n", p[1], who[best], n[best], total, runs[best], first[best], last[best], (tbl[best] == "" ? "-" : tbl[best]), lastts[best], p[2]
        }' "$WORK/processlist.tsv")
    [[ -n $row ]] || return 0
    IFS=$'\t' read -r LOOP_THREAD LOOP_WHO LOOP_SAMPLES LOOP_TOTAL LOOP_RUNS LOOP_FIRST LOOP_LAST LOOP_TABLE LOOP_LASTTS LOOP_SHAPE <<<"$row"
    [[ $LOOP_TABLE == - ]] && LOOP_TABLE=""
    LOOP_FOUND=1
    LOOP_SPR=$(calc "$LOOP_SAMPLES / $LOOP_RUNS")

    # its transaction, from INNODB_TRX
    LOOP_TRX_AGE="" LOOP_TRX_START=""
    if innodb_trx_tsv; then
        local r
        r=$(awk -F'\t' -v id="$LOOP_THREAD" -v off="$CLOCK_OFF" "$AWK_EPOCH"'
            $7 == id && $5 ~ /^[0-9]{4}-/ { a = epoch($2) - epoch($5) - off; if (a > m) { m = a; s = epoch($5) + off } }
            END { if (m > 0) printf "%d\t%d\n", m, s }' "$WORK/innodb_trx.tsv")
        if [[ -n $r ]]; then
            local s; IFS=$'\t' read -r LOOP_TRX_AGE s <<<"$r"
            LOOP_TRX_START=$(date -u -d "@$s" +%H:%M:%S 2>/dev/null)
        fi
    fi
}

loop_run_time() {
    if is "$LOOP_SPR < 1.5"; then echo "about 1 s or less per run: a different run in almost every snapshot"
    else echo "about $(calc_int "$LOOP_SPR") s per run"; fi
}

loop_evidence() {
    local e="One connection in a loop: thread $LOOP_THREAD ($LOOP_WHO) ran the same statement${LOOP_TABLE:+ on $LOOP_TABLE} with different values in $LOOP_SAMPLES of $LOOP_TOTAL snapshots, $LOOP_RUNS separate runs, $(loop_run_time)"
    [[ -n $LOOP_TRX_AGE ]] && ((LOOP_TRX_AGE >= 10)) && e+="; its transaction was open $(human_dur "$LOOP_TRX_AGE") (since $LOOP_TRX_START host time)"
    printf '%s' "$e"
}

# Slow log blind spot: runs this short never reach long_query_time
slow_log_note() {
    has_stat Slow_queries || return 0
    local lqt=${VARS[long_query_time]:-} sq
    sq=$(calc_int "$(sd Slow_queries)")
    [[ ${VARS[slow_query_log]:-OFF} == ON && -n $lqt ]] || return 0
    ((sq == 0)) || return 0
    printf 'Slow_queries +0 during the capture with long_query_time = %s: runs shorter than that never reach the slow log, so it does not show this loop (performance_schema statement digests do).' "$(calc "$lqt")"
}

# ---------------------------------------------------------------------------
# mysqldump writes, per table: DROP TABLE, CREATE TABLE, LOCK TABLES, and
# ALTER TABLE ... DISABLE KEYS / ENABLE KEYS. LOCK TABLES is not replicated,
# so on a replica the pattern points to a restore on this server.
detect_dump_restore() {
    DUMP_LIKE=0
    local lk dr al
    lk=$(sn Com_lock_tables last); dr=$(sn Com_drop_table last); al=$(sn Com_alter_table last)
    DUMP_LOCK=$lk DUMP_DROP=$dr DUMP_ALTER=$al
    is "$lk >= 20 && $dr > 0 && ($lk - $dr <= 0.1 * $dr + 2) && ($dr - $lk <= 0.1 * $dr + 2) && $al >= 1.6 * $dr && $al <= 2.4 * $dr" && DUMP_LIKE=1
    return 0
}

dump_evidence() {
    printf 'Looks like a mysqldump restore since startup: Com_lock_tables %s, Com_drop_table %s, Com_alter_table %s (mysqldump writes one DROP, one LOCK TABLES and two ALTER ... KEYS per table). Other dump tools leave a different pattern.' \
        "$(calc_int "$DUMP_LOCK")" "$(calc_int "$DUMP_DROP")" "$(calc_int "$DUMP_ALTER")"
}

# ---------------------------------------------------------------------------
# ANALYZE TABLE during the capture: when, and rates before vs after.
detect_analyze_run() {
    AN_FOUND=0
    local -a files=()
    local p
    for p in "${CAPTURES[@]}"; do [[ -r $p-mysqladmin ]] && files+=("$p-mysqladmin"); done
    ((${#files[@]})) || return 0
    # host clock: epoch and local time of a capture's first sample
    local -a starts=()
    for p in "${CAPTURES[@]}"; do [[ -r $p-mysqladmin ]] && starts+=("$(capture_epoch "$p")"); done
    local off f
    for f in "${CAPTURES[0]}"-{processlist,meminfo,vmstat}; do
        [[ -r $f ]] || continue
        off=$(awk "$AWK_EPOCH"'/^TS [0-9]/ { printf "%d\n", epoch($3 " " $4) - int($2); exit }' "$f")
        [[ -n $off ]] && break
    done
    AN_HOST_OFF=${off:-0}
    local r
    r=$(awk -v starts="${starts[*]}" '
        function trim(x) { gsub(/^ +| +$/, "", x); return x }
        function rate(arr, i, j) { return (up[j] > up[i]) ? (arr[j] - arr[i]) / (up[j] - up[i]) : 0 }
        BEGIN { split(starts, st, " ") }
        FNR == 1 { fi++ }
        /Variable_name/ { g++; file[g] = fi; next }
        /^\|/ && g {
            split($0, a, "|"); nm = trim(a[2]); vl = trim(a[3])
            if (nm == "Uptime") up[g] = vl + 0
            else if (nm == "Com_analyze") an[g] = vl + 0
            else if (nm == "Handler_read_rnd_next") rnd[g] = vl + 0
            else if (nm == "Innodb_rows_read") rr[g] = vl + 0
            else if (nm == "Bytes_sent") bs[g] = vl + 0
            else if (nm == "Questions") qs[g] = vl + 0
        }
        END {
            # complete samples only (a table cut short has no Uptime), in order
            for (i = 1; i <= g; i++) if ((i in up) && (i in an)) {
                n++; s[n] = i
                if (!(file[i] in u1)) u1[file[i]] = up[i]
                t[i] = st[file[i]] + up[i] - u1[file[i]]
            }
            for (j = 2; j <= n; j++) if (an[s[j]] > an[s[j - 1]]) { at = j; break }
            if (!at) exit
            b1 = s[1]; b2 = s[at - 1]; a1 = s[at]; a2 = s[n]
            printf "%d\t%d\t%d\t%d\t%d\t%d\t%d", t[b2], t[a1], an[b2], an[a1], an[a2] - an[b1], at - 1, n - at + 1
            printf "\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\n", rate(rnd, b1, b2), rate(rnd, a1, a2), rate(rr, b1, b2), rate(rr, a1, a2), rate(bs, b1, b2), rate(bs, a1, a2), rate(qs, b1, b2), rate(qs, a1, a2)
        }' "${files[@]}")
    [[ -n $r ]] || return 0
    IFS=$'\t' read -r AN_PREV_EPOCH AN_EPOCH AN_FROM AN_TO AN_COUNT AN_NB AN_NA AN_RND_B AN_RND_A AN_RR_B AN_RR_A AN_BS_B AN_BS_A AN_Q_B AN_Q_A <<<"$r"
    AN_FOUND=1
    AN_TIME=$(date -u -d "@$((AN_EPOCH + AN_HOST_OFF))" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
    AN_PREV=$(date -u -d "@$((AN_PREV_EPOCH + AN_HOST_OFF))" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)

    # statement shapes that became much rarer / more frequent after it
    AN_FEWER="" AN_MORE=""
    if processlist_tsv; then
        local both
        both=$(awk -F'\t' -v t="$AN_EPOCH" "$ACTIVE_FILTER$AWK_FINGERPRINT$AWK_FIRST_TABLE"'
            $10 < t && !($1 in sb) { sb[$1] = 1; nb++ }
            $10 >= t && !($1 in sa) { sa[$1] = 1; na++ }
            active() {
                f = fingerprint($9); if (!(f in tb)) { tb[f] = first_table($9, $5); if (tb[f] == "") tb[f] = substr(f, 1, 50) "..." }
                if (!((f, $1) in seen)) { seen[f, $1] = 1; if ($10 < t) b[f]++; else a[f]++ }
            }
            END {
                if (!nb || !na) exit
                for (f in tb) {
                    pb = b[f] / nb; pa = a[f] / na
                    if (b[f] >= 3 && pb >= 0.5 && pa <= pb / 2) printf "F\t%.3f\t%s in %d of %d snapshots before, %d of %d after\n", pb - pa, tb[f], b[f], nb, a[f], na
                    if (a[f] >= 3 && pa >= 0.25 && pa >= 2 * pb) printf "M\t%.3f\t%s in %d of %d snapshots before, %d of %d after\n", pa - pb, tb[f], b[f], nb, a[f], na
                }
            }' "$WORK/processlist.tsv" | sort -t$'\t' -k1,1 -k2,2nr)
        AN_FEWER=$(awk -F'\t' '$1 == "F" && n < 2 { printf "%s%s", (n++ ? "; " : ""), $3 }' <<<"$both")
        AN_MORE=$(awk -F'\t' '$1 == "M" && n < 2 { printf "%s%s", (n++ ? "; " : ""), $3 }' <<<"$both")
    fi
}

analyze_text() {
    local e="ANALYZE TABLE ran during the capture, between ${AN_PREV#* } and ${AN_TIME#* } host time (Com_analyze $AN_FROM -> $AN_TO"
    ((AN_COUNT > 1)) && e+=", $AN_COUNT in the whole capture"
    e+="). Before ($AN_NB samples) -> after ($AN_NA samples): table-scan rows $(human_num "$AN_RND_B")/s -> $(human_num "$AN_RND_A")/s, Innodb_rows_read $(human_num "$AN_RR_B")/s -> $(human_num "$AN_RR_A")/s, bytes sent $(human_bytes "$AN_BS_B")/s -> $(human_bytes "$AN_BS_A")/s, Questions $(human_num "$AN_Q_B")/s -> $(human_num "$AN_Q_A")/s."
    [[ -n $AN_FEWER ]] && e+=" Much rarer after: $AN_FEWER."
    [[ -n $AN_MORE ]] && e+=" More frequent after: $AN_MORE."
    e+=" Other work may have started or stopped at the same moment, so this is a comparison, not proof."
    printf '%s' "$e"
}

# ---------------------------------------------------------------------------
rule_stats_auto_recalc() {
    RULE_GROUP=innodb
    detect_table_scans
    detect_query_loop
    detect_dump_restore
    detect_analyze_run

    local cur=${VARS[innodb_stats_auto_recalc]:-} pers=${VARS[innodb_stats_persistent]:-ON}
    [[ -n $cur ]] || return 0
    ev "innodb_stats_auto_recalc = $cur$(dflt_note innodb_stats_auto_recalc), innodb_stats_persistent = $pers"
    if [[ $pers != ON ]]; then
        ev "With innodb_stats_persistent = OFF, statistics are transient: recalculated after more than 16 + rows/16 row changes, and when a table is opened; innodb_stats_auto_recalc does not apply"
        suggest innodb_stats_auto_recalc INFO High "$cur" "keep" "" "Persistent statistics are off, so this setting has no effect; tables with STATS_PERSISTENT=1 still use it."
        return 0
    fi
    if [[ $cur == ON ]]; then
        ev "InnoDB queues a recalculation when more than 10% of a table's rows changed since the last one (at most every 10 s per table)"
        suggest innodb_stats_auto_recalc OK High "$cur" "keep" "" "Statistics follow the data automatically, unless a table has STATS_AUTO_RECALC=0."
        return 0
    fi
    ev "OFF: InnoDB never refreshes persistent statistics on its own; they change only with ANALYZE TABLE"
    ((SCAN_FIRES)) && ev "$(scan_evidence)"
    ((LOOP_FOUND)) && ev "$(loop_evidence)"
    ((DUMP_LIKE)) && ev "$(dump_evidence)"
    local how
    if ver_ge 8.0.0; then how="SET PERSIST innodb_stats_auto_recalc = ON"
    else how="SET GLOBAL innodb_stats_auto_recalc = ON, and innodb_stats_auto_recalc = ON under [mysqld] in my.cnf"; fi
    suggest innodb_stats_auto_recalc CHANGE High "OFF" "ON" \
        "recalc when rows changed > 10% of the table (row_update_statistics_if_needed)" \
        "$how. ON does not repair statistics that are already wrong: InnoDB recalculates only after more than 10% of a table's rows change, so a table that is mostly read (or was loaded while it was OFF) keeps its old values. Run ANALYZE TABLE once on the tables, and check SHOW CREATE TABLE for STATS_AUTO_RECALC=0, which overrides the global setting."
}

# ---------------------------------------------------------------------------
render_likely_cause() {
    stats_auto_recalc_off || return 0
    ((SCAN_FIRES || LOOP_FOUND)) || return 0
    local tbl=${LOOP_TABLE:-} db sch t
    if [[ -n $tbl ]]; then sch=${tbl%%.*}; t=${tbl#*.}; else sch="<schema>"; t="<table>"; tbl="<schema>.<table>"; fi
    section "Likely cause  (confidence Medium)"
    printf '  '; wrap 2 "Queries read whole tables, and InnoDB statistics are not refreshed automatically (innodb_stats_auto_recalc = OFF). With old statistics (a table restored or loaded while it was OFF can show 0 rows) the optimizer can choose a full scan even when a good index exists."
    item() { printf '    - '; wrap 6 "$1"; }
    echo
    printf '  %sEvidence%s\n' "$C_B" "$C_0"
    item "innodb_stats_auto_recalc = OFF$(dflt_note innodb_stats_auto_recalc); innodb_stats_persistent = ON"
    ((SCAN_FIRES)) && item "$(scan_evidence)"
    ((LOOP_FOUND)) && item "$(loop_evidence)"
    ((LOOP_FOUND && SCAN_FIRES)) && item "About $(human_num "$(calc "$SCAN_RND * ($LOOP_SPR < 1.5 ? 1 : $LOOP_SPR)")") rows read by scan per run, if the scans are this statement's (rows/s x seconds per run)"
    local sl; sl=$(slow_log_note); [[ -n $sl && $LOOP_FOUND == 1 ]] && item "$sl"
    ((DUMP_LIKE)) && item "$(dump_evidence)"
    ((AN_FOUND)) && item "$(analyze_text)"
    echo
    printf '  %sCheck%s\n' "$C_B" "$C_0"
    item "EXPLAIN the statement$( ((LOOP_FOUND)) && echo " (Sessions and queries shows it)"): type=ALL with an index listed in possible_keys points to old statistics; no usable index in possible_keys means an index is missing."
    item "SELECT * FROM mysql.innodb_table_stats WHERE database_name = '$sch' AND table_name = '$t'; n_rows far below the real row count (or 0) and an old last_update confirm it. Do this before ANALYZE, which overwrites them."
    item "SHOW CREATE TABLE $tbl: STATS_AUTO_RECALC=0 in the definition keeps it off for that table even when the global setting is ON."
    echo
    printf '  %sFix now%s\n' "$C_B" "$C_0"
    local ro=""
    [[ ${VARS[super_read_only]:-OFF} == ON ]] && ro=" This server has super_read_only = ON now."
    item "ANALYZE NO_WRITE_TO_BINLOG TABLE $tbl; (without NO_WRITE_TO_BINLOG, or LOCAL, it is written to the binary log and runs on the replicas too). It is refused with error 1290 while super_read_only = ON.$ro"
    echo
    printf '  %sFix once%s\n' "$C_B" "$C_0"
    if ver_ge 8.0.0; then item "SET PERSIST innodb_stats_auto_recalc = ON;"
    else item "SET GLOBAL innodb_stats_auto_recalc = ON; and add innodb_stats_auto_recalc = ON under [mysqld] in my.cnf (5.7 has no SET PERSIST)."; fi
    item "Then ANALYZE the other tables of $sch once: turning it ON does not repair statistics that are already wrong, because InnoDB recalculates only after more than 10% of a table's rows change. Add ANALYZE to the restore procedure."
    echo
    printf '  '; wrap 2 "${C_D}Not certain: pt-stalk records no EXPLAIN, table definitions or statistics tables, and a missing index looks the same in these counters.${C_0}"
}
