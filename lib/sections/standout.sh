# shellcheck shell=bash
# "What stands out": every detector's result in one ranked list at the top of
# the report, plus what was checked and found normal. Thresholds are relative
# (per CPU, share of samples, share of capacity) and sit above pt-stalk's own
# load, so they fit any server, not one incident.
#
# Each entry: impact (3 high, 2 medium, 1 low), headline, evidence, section.

declare -ga SO_ENTRIES=() SO_FINE=()

so_add()  { SO_ENTRIES+=("$1"$'\x1f'"$2"$'\x1f'"$3"$'\x1f'"$4"); }
so_fine() { SO_FINE+=("$1"); }

collect_standouts() {
    SO_ENTRIES=() SO_FINE=()
    disk_assess
    local x y n cpus busy
    cpus=$(num "$(h cpus)"); busy=$(num "$(h cpu_busy_avg)")

    # ---- old statistics (detailed under Likely cause)
    if stats_auto_recalc_off && ((SCAN_FIRES || LOOP_FOUND)); then
        so_add 3 "Queries scan whole tables while statistics are never refreshed (innodb_stats_auto_recalc = OFF)" \
            "$( ((SCAN_FIRES)) && scan_evidence)$( ((SCAN_FIRES && LOOP_FOUND)) && echo ". ")$( ((LOOP_FOUND)) && loop_evidence)" "Likely cause"
    else
        ((SCAN_FIRES)) && so_add 2 "Full table scans read $(human_num "$SCAN_RND") rows/s" "$(scan_evidence). A missing index or old statistics; EXPLAIN shows which" "Other findings"
        ((LOOP_FOUND)) && so_add 2 "One connection runs the same statement in a loop" "$(loop_evidence)" "Sessions and queries"
    fi
    if ((!SCAN_FIRES)); then
        if ((SCAN_INNODB)) || is "$SCAN_RND < $SCAN_MIN_ROWS"; then so_fine "no table-scan storm (Handler_read_rnd_next $(human_num "$SCAN_RND")/s)"
        else so_fine "the $(human_num "$SCAN_RND") rows/s read by scans are not in InnoDB tables (Innodb_rows_read $(human_num "$SCAN_ROWS_READ")/s: temporary or performance_schema tables)"; fi
    fi

    # ---- row locks
    if has_stat Innodb_row_lock_waits; then
        x=$(sd Innodb_row_lock_waits); y=$(sn Innodb_row_lock_current_waits max)
        if is "$x > 0 || $y > 0"; then
            local avg=0; is "$x > 0" && avg=$(calc "$(sd Innodb_row_lock_time) / $x / 1000")
            n=1
            is "$y >= 10 || $avg >= 1" && n=3
            is "$n < 3 && ($y >= 3 || $x / $(max2 "$(h window_secs)" 1) >= 1)" && n=2
            local fin="none finished during the capture"
            is "$x > 0" && fin="$(human_num "$x") finished, $(human_dur "$avg") each on average"
            so_add "$n" "Transactions wait for row locks" "up to $y waiting at once; $fin (Innodb_row_lock_*)" "Transactions and locks"
        else
            so_fine "no row lock waits"
        fi
    fi

    # ---- statements locking far more rows than they change (INNODB_TRX)
    if innodb_trx_tsv; then
        local big
        big=$(awk -F'\t' '$8 + 0 >= 10000 && $8 + 0 >= 100 * ($9 + 1) && $8 + 0 > m { m = $8 + 0; t = $7; md = $9 + 0 }
            END { if (m) printf "%d\t%s\t%d\n", m, t, md }' "$WORK/innodb_trx.tsv")
        if [[ -n $big ]]; then
            local bl bt bm; IFS=$'\t' read -r bl bt bm <<<"$big"
            n=2; is "$(sn Innodb_row_lock_current_waits max) > 0" && n=3
            so_add "$n" "A statement locks far more rows than it changes" "thread $bt: $(human_num "$bl") rows locked, $bm modified (INNODB_TRX). A scan in a locking statement locks every row it reads; usually a missing index on its WHERE columns" "Transactions and locks"
        fi
    fi

    # ---- table-level (metadata) locks, from the processlist
    if processlist_tsv; then
        local mdl
        mdl=$(awk -F'\t' '$8 ~ /^Waiting for (table metadata lock|table level lock|global read lock|commit lock|table flush)$/ {
                c[$1]++; if (c[$1] > m) m = c[$1]; if ($7 + 0 > t) t = $7 + 0; s = $8 }
            END { if (m) printf "%d\t%d\t%s\n", m, t, s }' "$WORK/processlist.tsv")
        if [[ -n $mdl ]]; then
            local mm mt ms; IFS=$'\t' read -r mm mt ms <<<"$mdl"
            n=2; ((mm >= 5 || mt >= 10)) && n=3
            so_add "$n" "Sessions wait for a table-level lock" "up to $mm sessions at once in \"$ms\", the longest for $mt s" "Sessions and queries"
        else
            so_fine "no metadata lock waits"
        fi
    fi

    # ---- CPU
    if ((cpus > 0)); then
        local rq=${RUNQ_AVG:-}
        if is "$busy >= 90" || { [[ -n $rq ]] && is "$rq >= 2 * $cpus"; }; then
            so_add 3 "CPUs are saturated" "$busy% busy on $cpus CPUs$([[ -n $rq ]] && echo ", run queue avg $rq ($(calc "$rq / $cpus" | cut -c1-4) per CPU)")" "Server, Disk and I/O"
        elif is "$busy >= 75"; then
            so_add 2 "CPUs are busy" "$busy% busy on $cpus CPUs" "Server"
        else
            so_fine "CPU $busy% busy"
        fi
    fi

    # ---- disk
    case ${DISK_LEVEL:-none} in
        pressure) n=2; is "${DISK_RAWAIT:-0} >= 10 && ${DISK_R_AVG:-0} >= 10" && n=3
                  so_add "$n" "The data disk is under pressure" "$DISK_EVIDENCE" "Disk and I/O" ;;
        busy|ok)  so_fine "disk not the bottleneck (%util avg ${DISK_UTIL_AVG:-?}%)" ;;
    esac

    # ---- memory
    if ((${MEM_SWAPPING:-0})); then
        x=$(num "$(h swap_in_avg)")
        n=1; is "$x >= 1024" && n=2
        so_add "$n" "The host is swapping" "swap-in avg $x KiB/s, swap-out avg $(h swap_out_avg) KiB/s" "Other findings"
    else
        so_fine "no swapping"
    fi

    # ---- pile-up of running threads
    if ((cpus > 0)) && has_stat Threads_running; then
        x=$(sn Threads_running max); y=$(sn Threads_running avg)
        if is "$y > 2 * $cpus"; then so_add 3 "Running threads pile up" "Threads_running avg $(human_num "$y"), max $x on $cpus CPUs" "Sessions and queries"
        elif is "$x > 4 * $cpus"; then so_add 2 "Running threads pile up at times" "Threads_running max $x on $cpus CPUs" "Sessions and queries"
        fi
    fi

    # ---- redo / flushing
    if [[ -n ${CKPT_FILL:-} ]]; then
        if is "$CKPT_FILL >= $FLUSH_SYNC"; then so_add 3 "Writes stall on redo log space (sync flushing)" "checkpoint age reached $(pct "$CKPT_FILL" 1) of the maximum" "Details: redo log"
        elif is "$CKPT_FILL >= $FLUSH_AGGRESSIVE"; then so_add 2 "Redo log near its flushing limit" "checkpoint age reached $(pct "$CKPT_FILL" 1) of the maximum" "Details: redo log"
        else so_fine "redo log far from its flushing limits ($(pct "$CKPT_FILL" 1))"; fi
    fi

    # ---- InnoDB internals
    x=$(num "$(ib history_list)")
    is "$x > 1000000" && so_add 2 "Purge is behind" "history list length $(human_num "$x")" "Other findings"
    x=$(num "$(ib semaphore_waits)")
    is "$x > 10" && so_add 2 "Threads wait for InnoDB latches" "up to $x semaphore waits in one status sample" "Transactions and locks"
    x=$(num "$(h qc_lock_waits)")
    ((x > 0)) && so_add 3 "Sessions wait for the query cache lock" "$x session-snapshots in \"Waiting for query cache lock\"" "Details: query cache"
    return 0
}

render_standouts() {
    collect_standouts
    section "What stands out"
    local e imp head ev where label i
    if ((${#SO_ENTRIES[@]} == 0)); then
        printf '  '; wrap 2 "Nothing stands out in this window. If users saw a problem, it was not happening while this capture ran: capture again during the problem (a lower trigger threshold, or pt-stalk --no-stalk --run-time 60 started by hand)."
    else
        # highest impact first, then in the order checked
        for imp in 3 2 1; do
            for e in "${SO_ENTRIES[@]}"; do
                IFS=$'\x1f' read -r i head ev where <<<"$e"
                [[ $i == "$imp" ]] || continue
                case $i in 3) label="${C_R}HIGH  ${C_0}" ;; 2) label="${C_Y}MEDIUM${C_0}" ;; *) label="LOW   " ;; esac
                printf '  %s  %s%s%s  %s(see %s)%s\n' "$label" "$C_B" "$head" "$C_0" "$C_D" "$where" "$C_0"
                printf '          '; wrap 10 "$ev"
            done
        done
    fi
    if ((${#SO_FINE[@]})); then
        echo
        printf '  %sChecked and normal:%s ' "$C_D" "$C_0"
        wrap 22 "$(IFS=';'; echo "${SO_FINE[*]}" | sed 's/;/; /g')."
    fi
}
