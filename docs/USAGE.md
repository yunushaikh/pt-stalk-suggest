# Usage

```
pt-stalk-suggest [options] PT_STALK_DIR
```

`PT_STALK_DIR` is the directory pt-stalk wrote to (`--dest`, default
`/var/lib/pt-stalk`) or any directory above it: every `*-mysqladmin` file
found under it is a capture. Captures from before the latest MySQL restart
are skipped, because status counters reset on restart.

| Option | Meaning |
|---|---|
| `-p, --prefix TS` | use only the capture with this prefix, e.g. `2026_10_13_12_39_26` |
| `-a, --all` | also show the evidence for parameters that are OK |
| `-r, --os-reserve SIZE` | memory to keep for the OS (default 10% of RAM, 1G..8G), e.g. `4G` |
| `-l, --long-query SECS` | how long a statement or transaction must run to be listed in the report (default 10) |
| `--processlist` | processlist mode: list the long statements only (see below) |
| `--time SECS` | threshold for `--processlist` (default 10); the same setting as `-l` |
| `--query-chars N` | in processlist mode, cut SQL text after N characters (default 1000, `0` = all) |
| `--color WHEN` | `auto` (default), `always`, `never` |
| `--keep-work DIR` | keep intermediate files, including a pt-mext style table per capture |
| `-v, --verbose` | progress on stderr |
| `-V, --version` | print the version |

The report width follows the terminal; set `COLUMNS=100` for a fixed width,
e.g. when saving the report to a file:

```bash
COLUMNS=100 pt-stalk-suggest --color never /path/to/dir > report.txt
```

## What the capture should contain

The tool reads these pt-stalk files when present; only `mysqladmin` and
`variables` are required:

| File | Used for |
|---|---|
| `mysqladmin` | status counters, per second |
| `variables` | current configuration and version |
| `meminfo`, `vmstat` | RAM, swap use and swap activity |
| `mpstat`, `iostat`, `df` | CPUs, CPU use, data disk activity |
| `ps` | mysqld RSS and other processes' memory |
| `innodbstatus1`, `innodbstatus2` | checkpoint age, history list, what lock waiters wait for, latest deadlock, latch waits |
| `sysctl`, `log_error` | vm.swappiness, startup limit changes |
| `processlist` | Sessions and queries: states, long-running statements, repeated statements, tables, clients |
| `transactions` | Transactions and locks: open transactions, rows locked vs modified, lock waits (INNODB_TRX) |
| `ps-locks-transactions` | metadata (table-level) locks held and waited for |
| `lock-waits` | who blocks whom, when pt-stalk managed to collect it |

Files some collection scripts add next to the pt-stalk output are used when
present: `lsblk-all` (maps an LVM datadir such as `/dev/mapper/vg-lv` to the
`dm-N` device iostat reports) and `pt-summary.out` (its time is compared with
the capture, because its vmstat covers different seconds).

`--long-query SECS` (default 10) sets how long a statement or transaction must
run to be listed.

## Processlist mode

```bash
pt-stalk-suggest --processlist --time 30 /path/to/dir
```

Lists every statement that ran for `--time` seconds or longer, from the
`*-processlist` samples only (the other files are not needed). `--time=30`
and `--time = 30` work too; `-p` limits it to one capture.

- **One entry per thread and exact SQL text.** If a thread ran the same text
  more than once, the entry says how many times and shows the longest run.
  Two sightings are the same run when their start time (sample time minus
  `Time`) is within 2 seconds, so a statement that spans two captures is one
  entry.
- **Time** is the longest `Time` seen. pt-stalk takes one snapshot per
  second, so the real run time can be up to 1 s longer, and longer still when
  the entry says it was still running when the capture ended.
- Shown with each entry: user, client host, database, command and state at
  the longest time, when it was first and last seen (host time), and on
  Percona Server the rows examined so far.
- **By statement shape** groups the entries with literals replaced by `?`,
  so 100 sessions running the same UPDATE with different values show as one
  line.
- Sleeping sessions, system threads and pt-stalk's own queries are left out.
  Files without `TS` lines (such as the single snapshot pt-mysql-summary keeps
  in `samples/mysql-processlist`) are skipped and named under Source.

A capture taken with `--no-stalk --run-time 30` during normal load, plus one
taken during the problem, gives the most useful comparison.

## Reading the report

See the README sections "Reading the output" and "Limits", and
[FORMULAS.md](FORMULAS.md) for how every suggestion is calculated.
