# shellcheck shell=bash
# --processlist mode: every distinct statement that ran for at least
# --time seconds, from the *-processlist samples (SHOW FULL PROCESSLIST once
# per second). Needs only the processlist files, not the rest of the capture.
#
# One entry per server + thread + exact SQL text. A thread that runs the same
# text again is the same entry: its runs are counted and the longest is shown.
# Two sightings belong to the same run when their start time (sample time -
# Time) is within 2 seconds.

PL_QUERY_CHARS=${PL_QUERY_CHARS:-1000}

# Processlist files under DIR (optionally one prefix), in time order. Only
# pt-stalk samples count: they start each snapshot with a "TS <epoch>" line.
# Other files with the same name (pt-mysql-summary keeps one snapshot in
# samples/mysql-processlist) go to PL_SKIPPED.
PL_SKIPPED=()
processlist_files() {
    local dir=$1 only=${2:-} f p
    while IFS= read -r f; do
        p=${f%-processlist}
        [[ -n $only && ${p##*/} != "$only" ]] && continue
        [[ -s $f ]] || continue
        if grep -q -m1 '^TS [0-9]' "$f"; then printf '%s\n' "$f"; else PL_SKIPPED+=("${f#"$dir"/}"); fi
    done < <(find "$dir" -type f -name '*-processlist' 2>/dev/null | sort)
}

# Group the flattened rows into runs, then into entries.
# Output, one line per entry with a longest time >= min, longest first:
#   max_s  id  user  host  db  command  state  runs  samples  first_local
#   last_local  running_at_end(0/1)  time_ms  rows_examined  server  info
processlist_entries() {
    local min=$1 map=$2 tsv=$3
    awk -F'\t' -v min="$min" "$ACTIVE_FILTER"'
        NR == FNR { server[$1] = $2; next }
        { if ($10 + 0 > fileend[$15]) fileend[$15] = $10 + 0 }
        active() {
            k = server[$15] SUBSEP $2 SUBSEP $9
            t = $7 + 0; start = $10 - t
            if (!(k in runs)) { order[++n] = k; first[k] = $11 }
            else {
                d = start - laststart[k]; if (d < 0) d = -d
                if (d > 2) runs[k]++
            }
            if (!(k in runs)) runs[k] = 1
            laststart[k] = start; seen[k]++; last[k] = $11; lastts[k] = $10 + 0; lastfile[k] = $15
            if (!(k in best) || t > best[k] || (t == best[k] && $12 + 0 > tms[k])) {
                best[k] = t; tms[k] = $12; rex[k] = $13
                row[k] = nz($2) "\t" nz($3) "\t" nz($4) "\t" nz($5) "\t" nz($6) "\t" nz($8)
            }
        }
        # bash "read" with a tab IFS merges empty fields, so none may be empty
        function nz(x) { return (x == "") ? "-" : x }
        END {
            for (i = 1; i <= n; i++) {
                k = order[i]; if (best[k] < min) continue
                split(k, p, SUBSEP)
                printf "%d\t%s\t%d\t%d\t%s\t%s\t%d\t%s\t%s\t%s\t%s\n", best[k], row[k], runs[k], seen[k], first[k], last[k],
                    (lastts[k] == fileend[lastfile[k]]), nz(tms[k]), nz(rex[k]), nz(p[1]), p[3]
            }
        }' "$map" "$tsv" | sort -t$'\t' -k1,1nr -k2,2n
}

# "34 s", "754 s (12.6 min)"
pl_secs() { if (($1 >= 120)); then printf '%s s (%s)' "$1" "$(human_dur "$1")"; else printf '%s s' "$1"; fi; }

render_processlist_report() {
    local dir=$1 only=$2 min=$3
    local -a files=()
    local list=$WORK/processlist.files
    processlist_files "$dir" "$only" >"$list"
    mapfile -t files <"$list"
    ((${#files[@]})) || die "no pt-stalk processlist samples (*-processlist with TS lines) found under $dir${only:+ with prefix $only}"

    local tsv=$WORK/processlist.tsv map=$WORK/processlist.servers f nserv
    parse_processlist "${files[@]}" >"$tsv"
    # Server of each file. A capture without a usable variables file joins the
    # server of the others when they all agree.
    for f in "${files[@]}"; do printf '%s\t%s\n' "$f" "$(capture_server_id "${f%-processlist}")"; done |
        awk -F'\t' '{ f[NR] = $1; s[NR] = $2; if ($2 != "unknown" && $2 != ":" && !($2 in k)) { k[$2] = 1; n++; one = $2 } }
            END { for (i = 1; i <= NR; i++) { x = s[i]; if (x == "unknown" || x == ":") x = (n == 1 ? one : "unknown"); print f[i] "\t" x } }' >"$map"
    nserv=$(cut -f2 "$map" | sort -u | wc -l)
    processlist_entries "$min" "$map" "$tsv" >"$WORK/pl-entries.tsv"

    setup_colors
    printf '%s' "$C_B"; rule_line '='
    printf '  Statements running %s s or longer  (pt-stalk-suggest %s)\n' "$min" "$VERSION"
    rule_line '='; printf '%s' "$C_0"

    section "Source"
    kv "Directory" "$dir"
    local names=() snaps from to
    for f in "${files[@]}"; do names+=("${f##*/}"); done
    kv "Files" "${#files[@]}: ${names[*]}"
    IFS=$'\t' read -r snaps from to < <(awk -F'\t' '$1 != s { s = $1; n++; if (f == "") f = $11; l = $11 } END { printf "%d\t%s\t%s\n", n, f, l }' "$tsv")
    kv "Snapshots" "${snaps:-0}, from $from to $to (host time)"
    ((nserv > 1)) && kv "Servers" "$nserv different servers (each entry names its server)"
    ((${#PL_SKIPPED[@]})) && kv "Skipped" "${PL_SKIPPED[*]} (no TS lines: a single snapshot, not pt-stalk samples)"
    printf '  '; wrap 2 "One entry per thread and exact SQL text, at the longest time it was seen running. The real run time can be up to 1 s longer (one snapshot per second), and longer still when it was running when the capture ended. Sleeping, system and pt-stalk sessions are left out."

    local total; total=$(wc -l <"$WORK/pl-entries.tsv")
    section "Statements ($total)"
    if ((total == 0)); then
        echo "  No statement ran for $min s or longer in these snapshots."
        echo
        return 0
    fi

    local i=0 maxs id user host db cmd state runs samples first last atend tms rex server info more extra
    while IFS=$'\t' read -r maxs id user host db cmd state runs samples first last atend tms rex server info; do
        i=$((i + 1))
        printf '  %s%3d. %s%s  thread %s  %s@%s  db %s  %s, state: %s\n' "$C_B" "$i" "$(pl_secs "$maxs")" "$C_0" "$id" "$user" "$host" "$db" "$cmd" "$( [[ $state == - ]] && echo none || echo "$state")"
        extra="seen ${first} .. ${last#* } in $samples snapshot$( ((samples > 1)) && echo s)"
        ((runs > 1)) && extra+="; this thread ran it $runs times, the longest run is shown"
        [[ $rex =~ ^[1-9][0-9]*$ ]] && extra+="; rows examined $(human_num "$rex")"
        ((atend)) && extra+="; ${C_Y}still running when the capture ended${C_0}"
        ((nserv > 1)) && extra+="; server $server"
        printf '       '; wrap 7 "$extra"
        more=""
        if ((PL_QUERY_CHARS > 0 && ${#info} > PL_QUERY_CHARS)); then
            more=" ... (${#info} characters; --query-chars 0 shows all)"; info=${info:0:PL_QUERY_CHARS}
        fi
        printf '       %s' "$C_C"; wrap 7 "$info$more"; printf '%s' "$C_0"
        echo
    done <"$WORK/pl-entries.tsv"

    # ---- the same statement shape from many threads (literals differ)
    section "By statement shape"
    printf '  %s%7s %7s %12s  %s%s\n' "$C_B" entries threads longest "statement (literals replaced by ?)" "$C_0"
    local n th lg fp
    while IFS=$'\t' read -r n th lg fp; do
        printf '  %7s %7s %12s  ' "$n" "$th" "$lg s"
        wrap 32 "${fp:0:300}"
    done < <(awk -F'\t' "$AWK_FINGERPRINT"'
        { f = fingerprint($16); n[f]++; if (!((f, $15, $2) in t)) { t[f, $15, $2] = 1; th[f]++ }; if ($1 + 0 > lg[f]) lg[f] = $1 + 0 }
        END { for (f in n) printf "%d\t%d\t%d\t%s\n", n[f], th[f], lg[f], f }' "$WORK/pl-entries.tsv" | sort -t$'\t' -k1,1nr -k3,3nr | head -15)
    echo
    printf '  %sFiles%s  ' "$C_D" "$C_0"; wrap 9 "<capture>-processlist for ${#files[@]} capture(s)"
    echo
}
