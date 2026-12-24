# Spokd architecture

A map of the program as the code has it (`src/`, checked on 2026-12-24). What it is for and the plan: [SPOKD.md](SPOKD.md),
[PLAN.md](PLAN.md). Where those texts and the code disagree, this page follows the code (list at the end).

## 1. What Spokd does

Spokd lets your two Macs share Backtestd's long calculations. The main Mac runs `spokd hub`: it keeps the list of work, the
candles (Candlesourcd) and the results. The other Mac (the M1) runs `spokd spoke`: it finds the hub on the network by itself,
receives the program and files it needs, runs jobs, and sends the results back. The hub also works, as a spoke named `hub`,
but a free place of the M1 takes a waiting job first. You type `spokd run studies` on the main Mac, watch `spokd status`,
and `spokd stop` pauses everything; the next `run` continues. If the M1 disappears, its jobs go back on the list and the hub
does them. What the work is comes from one file in the app: `Backtestd/spokd.json` (today one kind, `studies`).

## 2. Mind map

```mermaid
mindmap
  Spokd
    Roles
      hub on the main Mac
        list of work, jobs.v
        own spoke named hub
        installs results, runs after
      spoke on the M1
        finds the hub by beacon
        places run jobs
        keeps the Mac awake with caffeinate
    Connections
      beacon UDP 8141 every 2 s
      hub TCP 8140, spokes dial in
      kinds of link
        live, config and alive every second
        place, one per job slot
        candles, relay to Candlesourcd
        page, relay to a Backtestd API
        user, the command line on the hub
    Security
      shared key, 32 bytes, in home .spokd key
      handshake proves the key with HMAC
      every message signed, not encrypted
    Work
      kind studies in spokd.json
      build, list, dir, run, after
      longest job first
      next job held ready in each place
      failed on a spoke, retried once on the hub
      lost spoke, jobs back on the list
    Files
      sha256 of each file, only missing ones travel
      pieces of 1 MB
      checked in tmp, then installed
    Commands
      hub, spoke
      run, status, stop
      code, join
      install, LaunchDaemon on a spoke
```

Same map as text:

```
Spokd
├── Roles
│   ├── hub (main Mac)
│   │   ├── list of work (jobs.v)
│   │   ├── own spoke named "hub"
│   │   └── installs results, runs `after`
│   └── spoke (M1)
│       ├── finds the hub by beacon
│       ├── places run jobs
│       └── keeps the Mac awake (caffeinate -s)
├── Connections
│   ├── beacon: UDP 8141, every 2 s
│   ├── hub: TCP 8140, spokes dial in
│   └── kinds of link (first message `hello`, field `use`)
│       ├── live: `config`, then `alive` every second
│       ├── place: one per job slot
│       ├── candles: relay to Candlesourcd
│       ├── page: relay to a Backtestd API
│       └── user: the command line, on the hub only
├── Security
│   ├── shared key, 32 bytes, ~/.spokd/key
│   ├── handshake proves the key (HMAC-SHA256)
│   └── every message signed, not encrypted
├── Work
│   ├── kind "studies" in spokd.json
│   ├── build, list, dir, run, after
│   ├── longest job first
│   ├── next job held ready in each place
│   ├── failed on a spoke: retried once on the hub
│   └── lost spoke: its jobs back on the list
├── Files
│   ├── sha256 of each file, only missing ones travel
│   ├── pieces of 1 MB
│   └── checked in tmp, then installed
└── Commands
    ├── hub, spoke
    ├── run, status, stop
    ├── code, join
    └── install (LaunchDaemon on a spoke)
```

## 3. The two Macs

Arrows point from the side that opens the connection. A spoke opens no port to the network; everything it serves is on
127.0.0.1.

```mermaid
flowchart LR
  subgraph MAIN["Main Mac: spokd hub"]
    CLI["spokd run / status / stop"]
    HUB["hub<br/>TCP 0.0.0.0:8140"]
    OWN["own spoke 'hub'<br/>6 places, private port 127.0.0.1:random"]
    PAGES["pages relay<br/>127.0.0.1:18103"]
    CS["Candlesourcd<br/>127.0.0.1:8120"]
    BT["Backtestd API :8102<br/>BACKTESTD_PEERS still 127.0.0.1:18102"]
    STATE["~/.spokd/hub<br/>jobs.json, memo.json, port"]
    APP["Backtestd folder<br/>spokd.json, results"]
  end
  subgraph M1["M1: spokd spoke"]
    SPOKE["spoke<br/>8 places"]
    CREL["candle relay<br/>127.0.0.1:18122"]
    JOB["job program<br/>backtestd-lbsave"]
    PREL["page slots, 4 ready"]
    BT2["Backtestd API 127.0.0.1:8102<br/>not started by Spokd"]
  end
  HUB -- "beacon UDP to 255.255.255.255:8141 every 2 s" --> SPOKE
  SPOKE -- "live, place, candles, page links to 8140" --> HUB
  CLI -- "user link, 127.0.0.1 only" --> HUB
  OWN -- "live and place links" --> HUB
  OWN -- "jobs use 8120 directly" --> CS
  HUB -- "candles link piped" --> CS
  JOB -- "CANDLESOURCD_URL" --> CREL
  CREL -- "candles link" --> HUB
  PAGES -- "a ready page link" --> PREL
  PREL --> BT2
  HUB --- STATE
  HUB --- APP
  BT -. "not wired: 18102 is not 18103" .-> PAGES
```

## 4. One job, from `spokd run` to installed results

```mermaid
sequenceDiagram
  participant U as spokd run studies
  participant H as hub, main Mac
  participant P as place on the M1
  participant C as Candlesourcd 8120
  U->>H: user link, hello then run studies
  H->>H: ps check, refuses while farm.sh run or lb-nightly runs
  H->>H: build then list, spokd_list.sh, jobs added longest first
  H-->>U: ok with the number added
  P->>H: ready
  H->>H: dir of the job, sha256 of its needs
  H->>P: job with run, env, needs, results
  P->>H: want, for each missing file
  H->>P: piece, 1 MB each
  Note over P: the job is held ready while the current one runs
  P->>H: started, the moment the previous job ends
  P->>H: ready, room for the next one
  P->>H: candles link via 127.0.0.1:18122
  H->>C: same bytes, piped
  P->>H: done with seconds and result files and sha256
  H->>P: want, only results that differ
  P->>H: piece
  H->>H: check every sha256 in tmp, install into the app folder
  H->>H: after, survivors-best, one at a time
  Note over H,P: live link, alive both ways every second
  alt nothing waits and another place is free
    H->>P: release of a held job, on the live link
    P-->>H: released if not started, kept otherwise
  end
  alt spoke lost, cut or silent 10 s
    H->>H: its held and running jobs back to waiting
    H->>H: another place, often the hub, takes them
    P->>H: reconnects by itself, next round after 1 s
  end
  alt job failed on the spoke
    H->>H: back on the list for the hub only, tried once more there
  end
```

## 5. Source files

| File | What it does |
|---|---|
| `src/main.v` | the command line: `hub`, `spoke`, `run`, `status`, `stop`, `code`, `join`, `install`; signals; `~/.spokd` paths |
| `src/hub.v` | the hub: accept loops, `hello`, live/place/candles/page/user links, giving jobs, receiving results, `after`, saved state |
| `src/spoke.v` | one spoke: find the hub, one `live` link, `alive` every second, reconnect, candle port, page slots, caffeinate |
| `src/place.v` | the places of one Mac: ask, receive and hold the next job, run, ship results while the next runs |
| `src/jobs.v` | the list of work, pure logic: waiting, held, running, done, failed; longest first; lost; save and load |
| `src/link.v` | one TCP connection: key handshake, signed frames, timeouts (5 s handshake, 10 s stall, 30 s write) |
| `src/frame.v` | the signed message: length, HMAC-SHA256 (CommonCrypto), head JSON, data; 8 MB at most |
| `src/relay.v` | byte relays: candles (spoke 127.0.0.1:port to hub to Candlesourcd), pages (hub 127.0.0.1:port to the Backtestd API of the Mac with the fewest requests in progress) |
| `src/files.v` | sha256 lists with a cache (`.spokd-sha.json`), missing files, 1 MB pieces, safe paths, checked install |
| `src/proc.v` | runs one shell program in its own process group, log file, last line, stop (TERM, KILL after 2 s), guard |
| `src/config.v` | reads `spokd.json` (ports, places, kinds), `{id}` and `{dir}`, the key file `~/.spokd/key` |
| `src/beacon.v` | the hub's signed UDP shout every 2 s, and the spoke's listener (clocks within 60 s) |
| `src/view.v` | the text of `spokd status` |
| `src/install.v` | `spokd install`: copies the program, writes the plist, three sudo steps (the hub's LaunchAgent is being added) |
| `src/*_test.v` | one test file per source file (`tools/test.sh`) |
| `tools/build.sh`, `tools/test.sh` | `v -o bin/spokd src/` (default mode), `v test src/` |

## 6. Folders and files on each Mac

Main Mac (hub):

| Path | What |
|---|---|
| `~/CompilePlayGround/Spokd/bin/spokd` | the program, built by `tools/build.sh` |
| `~/CompilePlayGround/Backtestd/spokd.json` | the configuration; its folder is the root of the work |
| `~/CompilePlayGround/Backtestd/.spokd-sha.json` | sha256 cache of the needed files (ignored by git) |
| `~/.spokd/key` | the shared key, mode 600 (never print it) |
| `~/.spokd/hub/port` | the port of the running hub, read by `run`, `status`, `stop` |
| `~/.spokd/hub/jobs.json`, `memo.json` | the list, usual durations, paused flag, `after` still to run |
| `~/.spokd/hub/logs/` | output of `build`, `list`, `dir-<n>`, `after` (`.out`, `.err`) |
| `~/.spokd/hub/tmp/` | results arriving from spokes, before the check |
| `~/.spokd/logs/hub/` | one log per job run by the hub's own places, `<id>-<attempt>.log` |
| `~/.spokd/tmp/hub/` | temporary folder of the hub's own spoke |

M1 (spoke):

| Path | What |
|---|---|
| `~/.spokd/bin/spokd` | the installed program |
| `~/.spokd/key` | the same key, stored by `spokd join` or `spokd install` |
| `~/.spokd/work/` | the root of the work: the received program, inputs and results |
| `~/.spokd/tmp/<name>/` | files arriving, emptied at start and end |
| `~/.spokd/logs/<name>/` | one log per job, `<id>-<attempt>.log` |
| `~/.spokd/logs/spoke.log` | the spoke's own output under launchd |
| `/Library/LaunchDaemons/com.spokd.spoke.plist` | starts `spokd spoke` as the user, RunAtLoad, KeepAlive |

`<name>` is the Mac's host name without the domain, or `--name`.

## 7. Install and daily commands

Build and test, on the main Mac:

```
cd ~/CompilePlayGround/Spokd
tools/build.sh            # bin/spokd
tools/test.sh             # every src/*_test.v
```

Start the hub (in the Backtestd folder, or give the file):

```
spokd hub --config ~/CompilePlayGround/Backtestd/spokd.json
spokd code                # the join code for a new Mac (keep it private)
```

Add the M1, once, as its normal user (not `sudo`):

```
./spokd install [--hub address] [--name name]    # asks the code if missing, then sudo asks the password
```

Without `install`: `spokd join <code>` then `spokd spoke [--hub address] [--name name] [--places n]`.
Remove: `sudo launchctl bootout system/com.spokd.spoke` then `sudo rm /Library/LaunchDaemons/com.spokd.spoke.plist`.

Daily, on the main Mac:

| Command | What |
|---|---|
| `spokd run studies` | build, list the out-of-date studies, share them; also ends a stop |
| `spokd run studies <id> ...` | only those ids |
| `spokd status` | live screen every second; printed once when not a terminal |
| `spokd stop` | stops every program on every Mac; the jobs wait for the next `run` |

The hub's `places` come from `spokd.json`: `hub` 6, `m1` 8 (otherwise one per core).

## 8. What does not work yet, or was not tested

- **Pages are not shared.** The hub listens on 127.0.0.1:18103, but Backtestd's `start.sh` still sets
  `BACKTESTD_PEERS=http://127.0.0.1:18102` (the old ssh tunnel), and nothing starts a Backtestd API on the M1, so a page
  link there finds no 127.0.0.1:8102.
- **The program is not standalone.** `bin/spokd` links `@rpath/libgc.dylib` with rpath `/Users/admin/v/thirdparty/tcc/lib`. A Mac
  without V at that path cannot start it, despite "needs no V" in SPOKD.md.
- **`spokd run all`, `run pick`, `run growth` do not exist.** `run` takes a kind of `spokd.json`, which has only `studies`; any other
  word is refused with "unknown kind".
- **`spokd install hub`** (a LaunchAgent for the hub) is half written at the time of this check (2026-12-24 11:20):
  `src/install.v` already has its label `com.spokd.hub`, its plist path `~/Library/LaunchAgents/com.spokd.hub.plist`, its log
  name `hub.log`, and makes `spokd install` refuse a Mac that has that plist; but the plist text and the launchctl steps are not
  written yet, and `src/main.v` does not accept `install hub` (`--config` is refused as an unknown option). Until it lands, the hub
  runs only when started by hand.
- **A restart of the main Mac is untested**: the saved list (`jobs.json`, `memo.json`) is meant to let the next `spokd hub` continue,
  but no real restart was tried. A restart of the M1 with FileVault waits for the password before the LaunchDaemon runs.
- **Clocks** of the two Macs must be within 60 s, or the beacon is ignored (`--hub address` avoids the beacon).
- **Messages are signed, not encrypted**: someone on the network can read candles and results, not change them.

Docs that differ from the code (the code wins): SPOKD.md says the pages port is 18102 (code: `pages_port` 18103) and that
`Backtestd/backend/spokd` links to Spokd (that link does not exist); PLAN.md puts the spoke folder at `~/.spokd/work/<app folder name>`
(code: `~/.spokd/work`).
