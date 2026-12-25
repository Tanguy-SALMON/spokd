# Spokd: one hub, many spokes

Status, 2026-12-23: this is the plan; the program is being built. Until it passes its tests, `Backtestd/backend/tools/farm.sh` does the work.

## 1. What Spokd does

Spokd makes several Macs work as one. Your main Mac is the **hub**: it has the candles, the results and the list of work. Every other Mac
is a **spoke**: it lends its processor. You work on the hub as usual, and the calculations go to whichever Mac has room.

It covers the two moments when you wait:

- **Long recalculations** (all the studies, the weekly pick, the growth snapshots) are shared between all the Macs.
- **Loading a page** while the main Mac is busy: a spoke calculates it. There is nothing to click.

### Add a Mac

On the new Mac, once, as its normal user (not with `sudo`):

1. Copy the `spokd` program to it, for example with AirDrop.
2. On the hub, run `spokd code` (the hub must be running): it prints a 6-digit code. In the Terminal of the new Mac, run
   `./spokd install`. If the Mac has no key yet, it asks for that code and gets the key from the hub with it. The code works for one
   Mac, for 10 wrong tries in all, and until the hub stops (no time limit); a new `spokd code` replaces it. No command prints the key. Then `sudo` asks for the Mac's password; `spokd` itself never reads or keeps it.
   Nothing else to give: the new Mac finds the hub by itself, by its beacon, or else by trying port 8140 on every address of its local
   network (the /24 of each private address: 192.168.1.1 to .254, for example); the hub is the one that answers the code. A code is
   spent only on a real hub that has a code open. Options: `--name <name>` for another name than the Mac's; `--hub <address>` only for
   a hub outside this /24 or on another port.

What it does: it puts the program at `~/.spokd/bin/spokd` and installs the LaunchDaemon `/Library/LaunchDaemons/com.spokd.spoke.plist`,
which runs `spokd spoke` as you, at every start of the Mac, and again whenever it stops. Its log is `~/.spokd/logs/spoke.log`.
Running `spokd install` again replaces the installed one (a new program, other options).
To remove it: `sudo launchctl bootout system/com.spokd.spoke`, then `sudo rm /Library/LaunchDaemons/com.spokd.spoke.plist`.

That is all. The Mac finds the hub by itself, receives the programs it needs, and starts working. It does so again after every restart.
It needs an Apple chip. It needs no V, no git, no source code and no ssh.

### The hub as a service

On the main Mac, once, as its normal user (no `sudo`), in the folder of the app (for Backtestd: `Backtestd/`):

```
spokd install hub [--config path]        # path: ./spokd.json when not given
```

What it does: it checks that the configuration loads and keeps its absolute path, creates the key if there is none (never printed),
puts the program at `~/.spokd/bin/spokd` and installs the LaunchAgent `~/Library/LaunchAgents/com.spokd.hub.plist`, loaded with
`launchctl bootstrap gui/<uid>`. It runs `spokd hub --config <absolute path>` in the folder of the configuration, as you, from your
login on, and again whenever it stops. It runs only while you are logged in (a LaunchAgent, not a LaunchDaemon). Its log is
`~/.spokd/logs/hub.log` (the job logs of the hub's own places stay in `~/.spokd/logs/hub/`). Its environment is `HOME` and the `PATH` of
the terminal that ran the install: the jobs and the `build` step call `v`, `zsh` and `nice`, and launchd gives almost no `PATH`.
Install again after the `PATH` changes. The commands (`spokd status`, `run`, `stop`, `code`) work with it as with a hub in a terminal.

- A hub started by hand (`spokd hub` in a terminal) is refused: stop it first (Ctrl-C), then install. Running the install again while the
  service runs replaces it (a new program, another configuration): it stops the hub, whose unfinished jobs go back on the list.
- One Mac has one of the two installs: `spokd install` (spoke) is refused where the hub service is installed, because the hub already
  works as a spoke, and `spokd install hub` is refused where the spoke service is installed.
- macOS Local Network privacy applies to it: the hub sends a broadcast and accepts connections from the spokes. macOS may ask once
  whether spokd may find devices on the local network: allow it, or the spokes cannot reach the hub (System Settings, Privacy &
  Security, Local Network). Spokd does not work around it.
- macOS also lists the agent as a background item (a notification when it is added; System Settings, General, Login Items): turned
  off there, launchd does not start it.
- To remove it: `launchctl bootout gui/$(id -u)/com.spokd.hub`, then `rm ~/Library/LaunchAgents/com.spokd.hub.plist`.

### Use it, on the hub

| Command | What it does |
|---|---|
| `spokd status` | live, every second: what each Mac is doing, the progress, what is left, what failed and why |
| `spokd run studies` | recalculates the studies that are out of date |
| `spokd run pick` | recalculates "This week's set" |
| `spokd run growth` | recalculates the growth snapshots |
| `spokd run all` | the three above, in that order |
| `spokd run --first <kind> id ...` | those jobs go before every waiting job without the flag, also ones added earlier (longest first among them; a job held behind a running one too); the flag is kept in the saved list. Backtestd's growth parts use it (`backend/src/serve/growth_spokd.v`); a program or hub that refuses it: the page computes them itself |
| `spokd stop` | stops the work; the next `spokd run` continues with what was left |

What `spokd status` will look like (example, not real output):

```
studies   61 done   4 failed   30 left
hub    6 jobs   load 7.9/10   idle 0.0 s
       free 5120 MB   thermal 0   fan
       scalper-v3     23 s   ~92 %   writing by-symbol
       volume-spike   11 s   ~40 %   loading SPY
m1     8 jobs   load 7.4/8    idle 0.1 s
       free 840 MB   thermal 0   fan   held: job given 2.1 s ago
       opening-fade    4 s   ~55 %   loading IWM
m2     away since 14:02 (asleep or off)
failed
  regime-exits   hub   no 1Min candles for SQQQ
```

### When something goes wrong

- **A job fails:** it is listed with its exact error, and the work goes on.
- **A spoke disappears:** its jobs go back on the list and the other Macs take them. When it returns, it takes work again.
- **No spoke is there:** the hub does everything, as before.

## 2. The pattern

An event emitter between machines, the idea of [cote](https://github.com/dashersw/cote). Nothing else is taken from it: no port of its
code, none of its options.

| Event | Sent by | Meaning |
|---|---|---|
| `hub` | hub, to the whole network | "I am here": the spokes connect |
| `ready` | spoke | "I have room": one per free place |
| `job` | hub | the work to do |
| `done` / `failed` | spoke | the results, or the exact error |
| `alive` | both, every second | still here, with the progress of every job; after 10 s of silence the jobs go back on the list |
| `stop` | hub | stop the work |

A spoke asks for work (`ready`) instead of receiving a share in advance. Our jobs last from 2 seconds to an hour, so this is what keeps
every Mac busy: a faster Mac simply asks more often.

### Always connected

Hub and spoke keep one connection open all the time, also when there is no work. Every second the spoke sends `alive`: for each job, the
time spent, the usual time, and the last line the program printed; and the load and free memory of the Mac. `spokd status` stays open
and shows it live, refreshed every second. A percentage is time spent against usual time, so it is an estimate, marked `~`.

### No dead time between two jobs

- Each spoke holds the next jobs in advance, one per place, with their files already there. When a job ends, the next one starts at once.
- Results travel to the hub while the next job is already running.
- When the list is empty, a job held in advance goes to any Mac that has room, so none waits behind a long job.
- `spokd status` shows how long each Mac's places were idle, so a gap can be seen. Goal: under 0.1 s between two jobs.

## 3. How it works

```
          hub (main Mac)                                    spoke (M1, M2, ...)
          --------------                                    -------------------
          "I am the hub" ------ broadcast, every 2 s -----> hears it
          list of work   <----- one connection per place -- "I have room"
                         ------ job + missing files ------>  runs the program
          results        <----- result files --------------  done, asks for the next
          Candlesourcd   <----- candle requests ------------ the program, on 127.0.0.1
          Backtestd API  ------ page request -------------->  Backtestd API of the spoke
```

- **One program, `spokd`**, in V, with no library to install. `spokd hub` runs on the main Mac, `spokd spoke` on the others. The hub also works.
- **The spoke connects to the hub**, never the reverse, so a spoke opens no port on the network.
- **Places:** a spoke opens one connection per job it can run at once: one per core to start with, set by `places` in the config. `"hub": 0` gives the hub no places (README, "A hub that takes no jobs").
- **Longest first:** the hub remembers how long each job took and hands out the long ones first, so a run does not end on one long job.
  Jobs added with `spokd run --first` go before all the others (event `run_first`, same body as `run`; a hub that does not know it
  answers "unknown command").
- **Files by content:** each program or input file has a sha256. The hub sends only what the spoke lacks. All Macs always run the same version.
- **Results:** received in a temporary folder, checked, then moved into place. A job that fails changes nothing on the hub.
- **Shared files have one writer:** `survivors/best.json` is updated on the hub, one study at a time, after the place is already free.
- **Candles come from the hub, or from a copy on a listed spoke.** The program asks `127.0.0.1:18122` on its own Mac. On most Macs the
  spoke passes the request to the hub's Candlesourcd, byte for byte. A spoke named in `candles_copy.macs` may answer a settled range from
  its own read-only copy instead (below, "Candles on a spoke"); everything else still goes to the hub.
- **Pages:** the hub listens on `127.0.0.1:18103` (`pages_port`) and passes each request to the spoke with the fewest requests in progress.
  Backtestd sends its pages there when it is busy (`backend/src/serve/offload.v`, `BACKTESTD_PEERS` in `start.sh`), and calculates
  itself if no spoke answers. The API on the spoke is the one program the configuration names in `serve` (section 5): the hub builds
  it and sends its files like the files of a job; each spoke (not the hub's own places) keeps it running while it is connected, in its
  folder, with its log in `~/.spokd/logs/<name>/serve.log`. It starts it again 5 s after it ends, at once (stopped first) when its files
  change, and stops it, with all its children, when the connection ends or the spoke stops. It uses no place. While another program already answers at `pages_to` (an old API, a tunnel) it does not start it, and looks again every 5 s. A spoke takes page
  requests only once its program answers at `pages_to`; before that, without `serve`, or when no spoke is there, the hub closes the
  request at once and Backtestd calculates the page itself.

### Candles on a spoke

A spoke listed in the optional `candles_copy` of `spokd.json` (`macs`; today only m2 is planned) gets a copy of the hub's candles and
answers settled ranges by itself. The design and every check are in [PLAN-CANDLES.md](PLAN-CANDLES.md); the rest of the Macs are not changed.

- **Snapshot on the hub.** Once a day at `candles_copy.at` (default 05:15, after the US close), or when none exists, the hub runs
  `candles_copy.build` (`tools/candles_snapshot.sh`). It checks that the hub's Candlesourcd is healthy and not catching up, takes a
  consistent read-only copy of its database (`VACUUM INTO`), checks it, writes `manifest.json` (snapshot id, `settled_until` = the
  snapshot time minus `candles_copy.settle_s`, which the hub passes to the build as `CANDLES_SETTLE_S`; every iex/binance 1Min series with its first and last minute) and publishes it under
  `candles_copy.root` (`snap/<id>/`, the newest id in `latest`). No `.env`, key or admin token is copied.
- **Delivery (`copy` link, `src/copy.v`).** The hub sends the snapshot only to the spokes in `macs`; files travel by sha256 like a job's
  files, into `~/.spokd/candles/incoming/<id>/`, all or nothing. The spoke checks the shas and the schema, clones the files into
  `~/.spokd/candles/run/<id>/` and starts that Candlesourcd on 127.0.0.1 (port `candles_copy.port`, 18124 by default; another free port
  while an older copy still answers) with only `HOME`, `PATH`, `CANDLESOURCD_OFFLINE=1`, `CANDLESOURCD_SIP=0` and
  `CANDLESOURCD_SERVE_STORED=1` in its environment: it collects nothing and has no secret. It becomes the active copy only after its
  health and a probe of one series pass; then the previous copy is stopped and deleted. Ended: started again after 5 s. Hub lost: the copy
  keeps answering settled ranges. Its log is `~/.spokd/logs/<name>/candles.log`.
- **Router (`src/candles.v`).** On a listed spoke, each request on 18122 is read up to the end of its head, then answered locally only when
  all of these hold: an active copy in mode `local`; `GET /v1/candles` with only `symbol`, `timeframe`, `from`, `to`, `limit`, `_`, no
  body, head under 16 KB; `timeframe=1Min`, decimal `from <= to`, `limit` 1 to 20000; `to + 60 <= settled_until`; and the local answer
  is 200 within 10 s and under `max_body_mb`, with source iex or binance equal to the manifest's, state ready, `complete_until` covering
  `to + 60` and not past the snapshot's last minute, and `from` not before the series' first minute. A local answer carries
  `X-Spokd-Candles: local <id>` and `Connection: close`. Anything else (`/v1/series`, `source=`, a live edge, a 409, a timeout) goes to
  the hub with the bytes already read, and the hub's answer reaches the program unchanged. Local and hub rows are never mixed in one answer.
- **Shadow first.** In mode `shadow` (the default) the hub answers every request; for each one the rule accepts, the copy is asked after
  the program is served and its candles, source and truncated flag are compared. Every request gives one line in
  `~/.spokd/logs/<name>/candles-router.log`: `local`, `hub <check>`, `shadow same`, `shadow diff <what>` or `shadow skip <check>`.
  Mode `local` is for after a shadow night with no `diff` (PLAN-CANDLES.md T10-T12).

### Security

A spoke runs programs that the hub sends, so it must be sure who the hub is.

- The key is created on the hub at installation. A new Mac gets it once by pairing with a 6-digit code (`spokd code` on the hub,
  `spokd join [--hub address] <code>` or `spokd install` on the new Mac): both sides exchange random numbers, the new Mac proves the code
  (PBKDF2-SHA256, 100000 rounds, salted with both random numbers), and the hub sends the key masked with a value derived from the code,
  signed, so a false hub is noticed. A code works for one Mac, for 10 wrong tries in all (counted by the hub, whatever the address), and
  until the hub stops. Without an open code, a pairing connection is closed at once. No command prints the key.
- **Limit of the 6 digits:** a code is one of a million. Someone who records your local network during a pairing can try them all
  on his own computer and so work out the key (about 40 hours of one core, far less with many), and then join your hub and send work
  to your spokes. Pair on a network you trust. If you think a pairing was recorded, make a new key: remove `~/.spokd/key` on every Mac,
  restart the hub, and pair each spoke again.
- At each connection, both sides prove that they know it (HMAC-SHA256 on random numbers). Every message is then signed.
- Messages are signed, not encrypted: someone on your network could read candles and results, but not change them or send work.
- A spoke gives access to two addresses only: the hub's Candlesourcd, and its own Backtestd API. A spoke in `candles_copy.macs` also
  runs its candle copy, on 127.0.0.1 only; the snapshot holds candles and the series list, never a `.env`, key or token.

## 4. Keeping the spokes available

| Situation | What Spokd does |
|---|---|
| Mac on the power adapter, screen off | the spoke keeps it awake: it runs `caffeinate -s -w <its pid>`, which ends with the spoke, even killed |
| Mac on battery | `caffeinate -s` does nothing on battery, so macOS may let it sleep as usual. The spoke does not look at the battery: it takes jobs as on the adapter |
| Spoke crashes or is killed | launchd starts it again (LaunchDaemon with KeepAlive; launchd waits about 10 s between two starts) |
| Hub crashes or is killed (installed with `spokd install hub`) | launchd starts it again (LaunchAgent with KeepAlive); it goes on with the list it saves every second. It starts at the login of its user, not before |
| Network lost, Mac wakes up | the spoke reconnects by itself within a few seconds |
| Mac restarts | the spoke starts with the system (RunAtLoad). **With FileVault on, someone must first type the password** |
| Lid closed without an external screen | macOS puts the Mac to sleep. Keep it open, or turn sleep off with `sudo pmset -a disablesleep 1` |

A spoke (`spokd spoke --name`, `spokd install --name`) cannot take a name that would mix its job logs with the hub's or a log file: `hub`, `spoke.log`, `hub.log`, or an empty name.
The M1 is always plugged in and already set not to sleep on the power adapter. FileVault is on, so it needs its password after a restart.

## 5. Configuration

Spokd knows nothing about Backtestd. Each app describes its work in one file. For Backtestd it is `Backtestd/spokd.json`. A kind of
work says how to list the jobs, the command to run, the files it needs, the results to bring back, and what to do on the hub afterwards.
One optional entry, `serve` (`build`, `needs`, `run`, with the same meaning as in a kind), is the program every spoke keeps running for
the pages. For Backtestd it is `backend/bin/backtestd-lbsave` (the clang build of `spokd_list.sh build`, the same program as the
studies) with the Tradecore plugins of `backend/bin/strategies`, run in `backend/` with `BACKTESTD_PORT=8102`,
`CANDLESOURCD_URL=http://127.0.0.1:18122` (the candle relay of the spoke), `BACKTESTD_PLUGINS=bin/strategies`,
`BACKTESTD_CACHE_DIR=data/cache` and an empty `BACKTESTD_PEERS` (a spoke never passes a page on). It reads no other file to answer a
replay. Measured on this Mac (2026-12-24, clang build, footprint): 152 MB idle, 264 MB with one study loaded, 335 MB with three; a
first load without its disk cache reached 424 MB. Each study a page asks for stays loaded (Backtestd never unloads one), so on the 8 GB
M1 the API grows with the number of different studies offloaded to it.

Two more optional entries (PLAN-BALANCE.md):

- `priority`, a list of Mac names: who gets a waiting job first. A job goes to the first Mac in this order that has a free place and
  may take one; a Mac may not while it is too hot (thermal level 1 without a fan, 2 with one), its memory pressure is critical, the
  job's memory (its peak of the last run, measured by the spoke; 1 GB when never measured) does not fit in what is free less what the
  running jobs have yet to grow to, or it got a job less than 5 s ago while it runs others, or (while it runs a job) its 1-minute load
  is above its cores (both as it reports them; cores unknown: not checked). A job held behind a running one replaces it, so the load
  does not hold it; taking it back for a free place of a Mac over its cores would add work, so it is not taken back.
  A Mac that runs nothing may always take one
  (unless its memory pressure or thermal level is critical), so a run never stalls. A Mac not listed comes after the listed ones; `hub` stays last unless listed. `places`
  stays the upper limit. Each Mac sends its load, free and total memory, pressure, thermal level and fan in `alive`; `spokd status`
  shows, under each Mac, its free memory, thermal level, fan, the pressure when not normal, and why it is held back.
- `cleanup`, one command: sent to the spokes in `config`, never run on the hub. A spoke runs it after each job ends, in the background
  and one at a time (a job that ends while it runs asks for nothing more), in its home folder, output to
  `~/.spokd/logs/<name>/cleanup.log`, stopped with its whole process group after 2 minutes. A failure is said once in the spoke's log.
  For Backtestd: `zsh -c 'source ~/.zsh/freemem.zsh; freemem --calc'`; a Mac without that file runs nothing and says so once.

Nothing is left after a job: when it ends (done, failed or stopped) the spoke stops what still lives in its process group (TERM, then
KILL after 2 s) and checks the group is empty before it reports the end. When a run ends (no job left waiting or running) the hub
sends `serve` again with a new count of ended runs, and every spoke restarts its `serve` program once, so its loaded candles leave
memory. All new fields are optional: an older spoke or hub ignores them (an older spoke still restarts its program, because the
body of `serve` changed).

One more optional entry, `web_port` (a whole number; absent or `0` = off): the hub serves a small web app on `127.0.0.1:<web_port>`
to watch and steer the work (README.md "Web app", web/CONTRACT.md). It must differ from `hub_port`, `pages_port` and
`candles_port`. An older `spokd` refuses the field, so add it only after the new build is installed.

And `labels` (an object, Mac name to a label of 1 to 24 printable characters, one label per Mac): what the web page,
`/status.txt` and `/log.txt` show for a Mac; names stay the identifiers. Read by the hub only (a spoke is not told). An older
`spokd` refuses it too.

## 6. The repository

`/Users/admin/CompilePlayGround/Spokd`, with its own git, next to Tradecore. Backtestd links to it: `Backtestd/backend/spokd -> ../../Spokd`.
Executd can use it later with its own `spokd.json`.

```
Spokd/
  SPOKD.md  README.md  NOTICE (cote's licence)  v.mod
  src/       link.v (connection, signatures)   find.v (broadcast)   hub.v   spoke.v   jobs.v (the list)
             files.v (sha256, copies)          relay.v (candles, pages)     serve.v (the API of a spoke)  status.v  main.v   *_test.v
             copy.v (candle snapshot to listed spokes, the local copy)       candles.v (the candle router of a listed spoke)
             balance.v (who gets the next job)   metrics.v (what a Mac reports)   cleanup.v (the command after each job)
  tools/     build.sh  test.sh  candles_snapshot.sh (the hub's daily snapshot of Candlesourcd)
```

## 7. Plan

| Step | What you get | How we know it works |
|---|---|---|
| 1. Hub, spoke, studies | the M1 finds the hub and shares the studies | same values as on the hub for 5 studies; at least as fast as `farm.sh` (105 studies in about 4 minutes); no job lost when the M1 is cut off; under 0.1 s between two jobs; progress every second |
| 2. Pages through the hub | pages use any spoke, without the ssh tunnel | same answer as today; the page still loads when no spoke is there |
| 3. `spokd install` on the M1 | starts with the Mac, stays awake, no ssh | killed, it comes back by itself |
| 4. Weekly pick and growth | the two longest waits are shared | same picks as the one-by-one run (40 minutes today); growth snapshots land on the hub |
| 5. Clean up | one tool | `refresh_all.sh` calls `spokd run all`; `farm.sh`, `farm.conf`, `m1_feed.sh` and `m1.sh lb-save` are removed |

## 8. Limits

- The hub must stay on: it has the candles and the results.
- The M1 has 8 GB and also runs Executd's engine. If it becomes slow, lower its `places`.
- The Macs must be on the same network. When the beacon (broadcast) is blocked, a spoke tries port 8140 on every address of its /24
  (about 2 s) and keeps the one that passes the handshake of the key. A hub outside that /24 (another subnet, a VPN) needs
  `spokd install --hub <address>`.
- The nightly job at 03:00 writes the same files, so `spokd run` refuses to start while it runs.
- About 105 studies stay "out of date" even after a good run, because Candlesourcd has no 1Min candles for some of their symbols. Each
  `spokd run studies` calculates them again.
