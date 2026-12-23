# Farm: use every Mac on the network

Status, 2026-12-23: this is the plan. The first version, a zsh script (`Backtestd/backend/tools/farm.sh`), works today with the M1.
The `farm` program described here is not built yet.

## 1. What Farm does

Farm makes several Macs work as one. You start a calculation on your main Mac, and Farm spreads it over every Mac you have added.

It covers the two moments when you wait today:

- **Long recalculations** (all the studies, the growth snapshots, the weekly pick). Farm puts the jobs in one list. Each Mac takes
  the next job as soon as it has a free place, until the list is empty.
- **Loading a page.** When a page needs a calculation and the main Mac is busy, another Mac calculates it. The page shows the same
  result. You have nothing to click.

### Add a Mac

1. On the new Mac, turn on System Settings > General > Sharing > Remote Login.
2. On the main Mac, run `farm add <name>`.

`farm add` asks for the new Mac's password once, to install the ssh key. It then copies the programs and files, checks that the Mac can
calculate, and chooses how many jobs it runs at once. `farm find` lists the Macs on the network that have Remote Login on.

The new Mac needs an Apple chip. It needs no V, no git and no copy of the source.

### Use it

| Command | What it does |
|---|---|
| `farm run studies` | recalculates the studies that are out of date |
| `farm run growth` | recalculates the growth snapshots |
| `farm run pick` | recalculates "This week's set" |
| `farm run all` | the three above, in that order |
| `farm status` | shows what each Mac is doing now, what is left, and what failed and why |
| `farm stop` | stops everything; the next `farm run` continues with what was left |

What `farm status` will look like (example, not real output):

```
studies   61 done   4 failed   30 left
main   6 jobs   scalper-v3 23 s, volume-spike 11 s, boll-reject 9 s, ...
m1     8 jobs   opening-fade 4 s, regime-side 12 s, ...
failed
  regime-exits   main   no 1Min candles for SQQQ
```

### What happens when something goes wrong

- **A job fails:** it is listed with its exact error, and Farm goes on with the next one.
- **A Mac disappears** (sleep, network, unplugged): its jobs go back in the list and the other Macs take them.
- **Every other Mac is off:** everything runs on the main Mac, as before.

### When a Mac is idle

A Mac is idle when the list is empty, or when Farm does not know how to share that kind of job. Today only the studies are shared. The
growth snapshots and the weekly pick still run on one Mac, which is why the M1 often has nothing to do. Steps 3 and 4 of the plan fix this.

## 2. What we measured

From the runs of 2026-12-23:

| Fact | Value |
|---|---|
| Full run with `farm.sh`, main Mac and M1 | 105 studies in about 4 minutes |
| Finished by each Mac | main 49, M1 43; 13 failed on missing data |
| Time per study on either Mac | about 18 s, of which about 7 s is the calculation |
| M1 load during that run | about 3 of 8 cores, with 4 jobs at once |
| Weekly pick, one request at a time | 40 minutes |
| Growth snapshot, one crypto symbol | about 54 minutes |

Two conclusions:

1. The M1 was under-used because more than half of each job is overhead: a new ssh connection for each step, the copy back, and the
   wait for the shared `best.json` file. Farm keeps one connection open per Mac and does the copy and the shared file outside the
   job's place.
2. The biggest waits left are the weekly pick and the growth snapshots, because they are not shared at all.

## 3. How it works

```
main Mac                                         other Macs (m1, ...)
--------                                         --------------------
farm run  -> list of jobs -> one lane per place -- ssh --> the same program, same files
Candlesourcd :8120  <---------- tunnel --------------------- candles
results/  <-------------------- copy back ------------------ results
Backtestd API :8102 -- when busy, tunnel --> Backtestd API of the other Mac
```

- **One program, `farm`, on the main Mac only.** It is written in V. The other Macs run nothing of Farm: only ssh, plus the app's own
  programs that Farm copies there.
- **One list.** A free place takes the next job. No Mac is given a share in advance, so a fast Mac simply does more.
- **Longest first.** Farm remembers how long each job took and starts the long ones first, so the run does not end on one long job.
- **One open connection per Mac** (ssh ControlMaster), shared by all its jobs.
- **Same program everywhere.** The binary is built once on the main Mac and copied when its sha256 differs. Mixing versions is not possible.
- **Results replace local files only when the job ended well.** They are copied to a temporary folder first, then moved.
- **Shared files have one writer.** `survivors/best.json` is updated on the main Mac, one study at a time.
- **Candles still come from Candlesourcd on the main Mac**, through the tunnel. The main Mac must stay on.
- **Places per Mac:** one per core to start, limited by memory. The number can be fixed in the config.

### Pages

The Backtestd API does this part itself, because it receives the page's request:

1. The API is busy when 2 calculations are already running, or the load is above 80 % of the cores.
2. It then sends the request to another Mac's API and returns that answer, with the header `X-Backtestd-Machine: m1`.
3. If the other Mac does not answer or fails, the main Mac calculates it.

`farm up` keeps the tunnels and the other Macs' APIs running. `farm run` and `start.sh` call it.

## 4. Configuration

Farm knows nothing about Backtestd. Each app describes its machines and its kinds of job in one file. For Backtestd it is
`Backtestd/farm.json`:

```json
{
  "machines": [
    {"name": "main", "ssh": ""},
    {"name": "m1", "ssh": "m1", "places": 8,
     "env": {"BACKTESTD_ALGOMATIC_SOURCE": "$HOME/legacy-research"}}
  ],
  "tunnel": {"port": 18121, "to": "127.0.0.1:8120"},
  "kinds": {
    "studies": {
      "list": "tools/farm_list.sh studies",
      "run": "bin/backtestd-lbsave leaderboard-save {id} ../{dir}",
      "dir": "tools/leaderboard_save.sh --dir {id}",
      "copy_back": ["{dir}/leaderboard", "{dir}/by-symbol"],
      "after": "bin/backtestd-lbsave survivors-best {id}"
    }
  }
}
```

- `list` prints one job id per line. `run` is the command, the same on every Mac. `copy_back` says which results to bring home. `after`
  runs on the main Mac, one at a time.
- The tunnel uses port 18121, not the 18120 of `m1.sh` and `farm.sh`, so the old and new tools cannot break each other.
- Growth and pick are added as kinds in steps 3 and 4.

## 5. The repository

Farm has its own git repository next to Tradecore: `/Users/admin/CompilePlayGround/Farm`. Backtestd reaches it through a link,
`Backtestd/backend/farm -> ../../Farm`, as it does for Tradecore. Executd can use it later with its own `farm.json`.

```
Farm/
  FARM.md  README.md  v.mod
  src/main.v       the commands
  src/config.v     reads farm.json
  src/queue.v      the list, the order, what is left after a stop
  src/machine.v    ssh, copy of the programs, tunnel, places
  src/run.v        one job: run, copy back, after
  src/status.v     farm status
  src/*_test.v     tests with fake jobs, no other Mac needed
  tools/build.sh  tools/test.sh
```

## 6. Plan

Each step gives something you can use. Every step is checked on the real M1 before the next one starts.

| Step | What you get | How we know it works |
|---|---|---|
| 1. Pages use the M1 | a page is calculated by the M1 when the main Mac is busy | same answer from both Macs for the same page; with the M1 off, the page still loads |
| 2. `farm run studies`, `status`, `stop`, `add` | replaces `farm.sh` | same metric values as a local run on 5 studies, one of them heavy; faster than the 4 minutes of `farm.sh`; a Mac cut off during a run loses no job |
| 3. `farm run pick` | the weekly pick shared by all Macs | same picks as the one-by-one run; well under 40 minutes |
| 4. `farm run growth` | one growth symbol per Mac at a time | the snapshot is copied to the main Mac and equals a local one |
| 5. Clean up | one tool instead of five | `refresh_all.sh` calls `farm run all`; `farm.sh`, `m1_feed.sh` and `m1.sh lb-save` are removed |
| 6. `farm find` | Macs on the network are listed automatically | the M1 shows up without being in `farm.json` |

Work split: step 1 is Backtestd code (`backend/src/serve/offload.v`). Steps 2 and 6 are the Farm repository. Steps 3 to 5 are both. One
worker builds a step, a second one checks it, and the main session builds, restarts and commits.

## 7. Limits and risks

- **The M1 has 8 GB and also runs Executd's engine.** 8 jobs at once can slow it down. Lower `places` if it does.
- **The main Mac is still needed**: it has the candles and the results.
- **Growth on a Mac with little memory** loads every study in one process. One symbol at a time on the M1.
- **Two runs at once:** the 03:00 nightly job writes the same files. `farm run` must refuse to start while it runs, and the reverse.
- **"Out of date" studies that cannot be updated:** Candlesourcd has no 1Min candles for some symbols (AMZN, TQQQ, GLD, MSTR, SQQQ and
  others), so about 105 studies stay on the nightly's list even after a successful run. Each `farm run studies` calculates them again.
- **A study may read a file the other Mac does not have.** It then fails there with its error. `farm.sh` tries it once more on the main
  Mac, and Farm keeps that behaviour.
- **Not measured yet:** the gain from the single open connection, and how many places suit the M1.
