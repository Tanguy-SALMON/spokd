# Plan: Spokd as a CPU load balancer

Asked on 2026-12-24. Build after PLAN-CANDLES.md tasks T1-T8 are committed (same files).

## What each Mac reports (in `alive`, every second)

| Field | Source (no sudo) |
|---|---|
| load, cores | already sent (`load`); cores from `hello` |
| mem_free_mb | already sent |
| mem_total_mb | `sysctl hw.memsize` |
| pressure | `sysctl kern.memorystatus_vm_pressure_level` (1 normal, 2 warn, 4 critical) |
| thermal | `notifyutil -g com.apple.system.thermalpressurelevel` (0 nominal, 1 moderate, 2 heavy, 3+ critical); read every 5 s |
| fan | false when the Model Name of `system_profiler SPHardwareDataType` holds "Air"; read once at start |

A CPU temperature in degrees needs root (`powermetrics`) or a private Apple API: not used. The thermal level is what
macOS itself uses to slow the CPU down. The hub reports the same fields for itself.

## Who gets the next job

1. `spokd.json`: `"priority": ["Tanguys-Macbook", "m1", "hub"]` (this test: M2, then M1, then M5). A Mac not listed
   comes after the listed ones; `hub` stays last unless listed.
2. A waiting job goes to the first Mac in that order that has a free place AND may take one.
3. A Mac may not take a new job when:
   - thermal >= 1 and it has no fan, or thermal >= 2 and it has a fan;
   - or memory pressure is critical (4), or the job does not fit: free memory, less what the running jobs have yet to
     grow to, is under the peak this job needed last time (see "Memory per job");
   - or it already runs a job and got one less than 5 s ago (the memory of the new job is not visible yet).
4. A Mac that runs nothing may always take one job unless its pressure is critical or thermal >= 3, so a run never stalls.
5. Running jobs are never stopped or moved by these rules; they only hold back new ones.

`places` stays the upper limit per Mac. `spokd status` shows per Mac: load, free memory, thermal, fan, and why it is
held back.

## Memory per job

A fixed free-memory floor is wrong on 8 GB: jobs need from about 150 MB to 2.6 GB (`analog-knn-crypto`). The spoke
measures the peak memory of each job (the whole process group, once a second) and sends it with the result; the hub keeps
it next to the usual time of the job and sends it with the next offer. A job never measured counts as 1 GB.

## Nothing left after a job

- When a job ends (done, failed or taken back) its whole process group is ended, and the spoke checks nothing of it lives.
- When a run ends, the program of "serve" is restarted, so its loaded candles leave memory.
- macOS frees the memory of an ended process itself. File cache stays: macOS gives it back when asked, and emptying it
  (`purge`) needs root.

## freemem after every job (asked 2026-12-24)

- `spokd.json`: `"cleanup": "zsh -c 'source ~/.zsh/freemem.zsh; freemem --calc'"`, sent to the spokes. Never run on the hub.
- A spoke runs it after each job ends, in the background, one at a time (a job ending while it runs does not queue a second).
- It has no password, so it does the user steps only; the admin steps (system services, Spotlight) stay as last set.
- It quits the apps open on that Mac, also while someone is using it. A Mac without the file runs nothing and says so once.

## Checks

Unit tests of the choice (priority order, each hold reason, the stall rule, a spoke of an older version that sends no
new field), `tools/test.sh`, then a live run with a kind of many short jobs: the M2 fills first, then the M1, then the hub.

## Order of deploy

Hub and spokes together (new fields are optional, so an old spoke still works): hub restart when no run is going, M1 by
scp, M2 by release and the one-line install.
