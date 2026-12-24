# Spokd architecture

A map of the program as the code has it (`src/`, `install.sh`, `tools/`, checked on 2026-12-24 at the commit that added `install.sh`).
How to install and use it: [README.md](README.md). What it is for and the plan: [SPOKD.md](SPOKD.md), [PLAN.md](PLAN.md). Where those
texts and the code disagree, this page follows the code (list at the end).

## 1. What Spokd does

Spokd lets several Macs share an app's long calculations (written for Backtestd). The main Mac runs `spokd hub`: it keeps the list of
work, the candles (Candlesourcd) and the results. Every other Mac runs `spokd spoke`: it finds the hub on the network by itself,
receives the program and the files it needs, runs jobs and sends the results back. The hub also works, as a spoke named `hub`, but a
free place of another Mac takes a waiting job first. You type `spokd run studies` on the hub, watch `spokd status`, and `spokd stop`
pauses everything; the next `run` continues. If a spoke disappears, its jobs go back on the list and another Mac does them. What the
work is comes from one file in the app: `spokd.json` (section 7; today one kind, `studies`).

Both roles run as services: the hub as a per-user LaunchAgent (`spokd install hub`, no sudo), each spoke as a LaunchDaemon
(`spokd install`, usually through `install.sh`). The programs are built with clang, which links the garbage collector into them: a spoke
needs no V and no `libgc.dylib`, neither for `spokd` nor for the job program it receives.

## 2. Mind map

```mermaid
mindmap
  Spokd
    Roles
      hub on the main Mac
        list of work, jobs.v
        own spoke named hub
        installs results, runs after
        LaunchAgent of the user, no sudo
      spoke on each other Mac
        finds the hub by beacon
        places run jobs
        keeps the Mac awake with caffeinate
        LaunchDaemon, run as the user
    Connections
      beacon UDP 8141 every 2 s
      hub TCP 8140, spokes dial in
      candle router on a listed spoke, local copy 18124
      kinds of link
        live, config and alive every second
        place, one per job slot
        candles, relay to Candlesourcd
        copy, daily Candlesourcd snapshot to listed spokes
        page, relay to a Backtestd API
        user, the command line on the hub
    Security
      shared key, 32 bytes, in home .spokd key
      handshake proves the key with HMAC
      pairing: a 6-digit code gives the key to a new Mac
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
    Install and release
      install.sh, curl then sh
      checksum from the dist branch
      tools release.sh publishes dist
      built with clang, no V on a spoke
    Commands
      hub, spoke
      run, status, stop
      code, join
      install, install hub
```

## 3. The Macs and their ports

Arrows point from the side that opens the connection. A spoke opens no TCP port to the network: what it serves is on 127.0.0.1. It
listens on UDP 8141 for the beacon while it looks for the hub, and when none is heard tries TCP 8140 on every address of the /24 of
each private IPv4 address (scan.v: one thread, 64 non-blocking connects at once, poll(), about 2 s per /24; the handshake of the key
decides which answer is the hub). Neither when started with `--hub`.

```mermaid
flowchart LR
  subgraph MAIN["Main Mac: spokd hub"]
    CLI["spokd run / status / stop"]
    HUB["hub<br/>TCP 0.0.0.0:8140"]
    OWN["own spoke 'hub'<br/>places from spokd.json, private port 127.0.0.1:random"]
    PAGES["page relay<br/>127.0.0.1:18103"]
    CS["Candlesourcd<br/>127.0.0.1:8120"]
    BT["Backtestd API :8102<br/>BACKTESTD_PEERS still 127.0.0.1:18102"]
    STATE["~/.spokd/hub<br/>jobs.json, memo.json, port"]
    APP["app folder<br/>spokd.json, results"]
  end
  subgraph SP["Each spoke: spokd spoke"]
    SPOKE["spoke<br/>places = jobs at once"]
    CREL["candle relay<br/>127.0.0.1:18122"]
    LCS["candle copy, listed spokes only<br/>127.0.0.1:18124"]
    JOB["job program<br/>backtestd-lbsave"]
    PREL["page links, 4 ready"]
    BT2["Backtestd API 127.0.0.1:8102<br/>not started by Spokd"]
  end
  HUB -- "beacon UDP to 255.255.255.255:8141 every 2 s" --> SPOKE
  SPOKE -- "live, place, candles, page, copy links to 8140" --> HUB
  CLI -- "user link, 127.0.0.1 only" --> HUB
  OWN -- "live and place links" --> HUB
  OWN -- "jobs use 8120 directly" --> CS
  HUB -- "candles link piped" --> CS
  JOB -- "CANDLESOURCD_URL" --> CREL
  CREL -- "candles link" --> HUB
  CREL -.->|"settled ranges, router rule"| LCS
  PAGES -- "a ready page link" --> PREL
  PREL --> BT2
  HUB --- STATE
  HUB --- APP
  BT -.->|"not wired, 18102 is not 18103"| PAGES
```

Ports and where they are set (`src/config.v`, all can be changed in `spokd.json`):

| Port | Field | Who listens | What |
|---|---|---|---|
| 8140 TCP | `hub_port` | hub, 0.0.0.0 | every link of the spokes; commands only from 127.0.0.1 |
| 8141 UDP | `find_port` | spoke, while it searches | the hub's signed beacon, sent to 255.255.255.255 and 127.0.0.1 |
| 18122 TCP | `candles_port` | spoke, 127.0.0.1 | the job program asks candles here; bytes go to the hub, then to `candles_to` |
| 18124 TCP | `candles_copy.port` | Candlesourcd copy on a spoke in `candles_copy.macs`, 127.0.0.1 | the read-only candle copy (copy.v); the router (candles.v) asks it for settled ranges. While a new copy replaces the old one it listens on another free port |
| 127.0.0.1:8120 | `candles_to` | Candlesourcd on the hub | the hub's own jobs have `127.0.0.1:18122` in their environment replaced by this |
| 18103 TCP | `pages_port` | hub, 127.0.0.1 | page requests, passed to the Mac with the fewest in progress (not used by Backtestd yet) |
| 127.0.0.1:8102 | `pages_to` | the Backtestd API of a spoke | where a spoke's page links end |
| random TCP | none | hub, 127.0.0.1 | the private port of the hub's own spoke, with a key made at each start |

## 4. One job, from `spokd run` to installed results

```mermaid
sequenceDiagram
  participant U as spokd run studies
  participant H as hub, main Mac
  participant P as place on a spoke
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

## 5. Install and release

```mermaid
flowchart TD
  SRC["src/ at a commit"] --> REL["tools/release.sh<br/>build with clang, check, SHA256SUMS"]
  REL -- "force-push one commit" --> DIST["branch dist on GitHub<br/>spokd, SHA256SUMS, LICENSE-libgc.txt"]
  CURL["curl install.sh | sh<br/>on a spoke Mac"] --> CHECK["install.sh<br/>Darwin, arm64, macOS 11+, not root, a terminal"]
  CHECK -- "download over https" --> DIST
  CHECK --> SUM["sha256 matches SHA256SUMS<br/>and spokd starts"]
  SUM --> INST["spokd install<br/>6-digit code, sudo password"]
  INST --> LD["/Library/LaunchDaemons/com.spokd.spoke.plist<br/>spokd spoke as the user"]
  HB["tools/build.sh on the main Mac"] --> IH["spokd install hub<br/>in the app folder, no sudo"]
  IH --> LA["~/Library/LaunchAgents/com.spokd.hub.plist<br/>spokd hub --config absolute path"]
```

- **`tools/build.sh`**: `v -cc clang -o bin/spokd src/` with `MACOSX_DEPLOYMENT_TARGET=11.0`. clang links the garbage collector into
  the program (the default tcc build would load `libgc.dylib` from the V folder of the Mac that built it). `SPOKD_OUT` changes the output.
- **`tools/test.sh`**: `v test src/` (or the files given) with `VFLAGS="-cc clang"`, so the tests check what is shipped.
- **`tools/release.sh [--dry-run]`**: builds into a temporary folder, checks that `spokd` is arm64, links only system libraries, is built
  for at most the macOS of `MIN_MACOS` in `install.sh`, and holds no IP address other than loopback and broadcast; writes
  `LICENSE-libgc.txt` (from `~/v/thirdparty/libgc`: it expects V installed in `~/v`) and `SHA256SUMS`; commits them in a temporary repository and force-pushes it as
  `dist`. Refuses uncommitted changes in `src/` or `v.mod` unless dry (or `SPOKD_RELEASE_DIRTY=1`); `SPOKD_RELEASE_OUT=dir` also copies the
  files there.
- **`install.sh`**: refuses a non-macOS system, a Mac without an Apple chip, macOS below `MIN_MACOS` (11), root, and a run without a
  terminal (it asks the 6-digit code and the password on `/dev/tty`). Downloads `SHA256SUMS` and `spokd` from
  `https://raw.githubusercontent.com/Tanguy-SALMON/spokd/dist` (https only), checks the sha256, checks that `spokd` starts (prints its
  usage), then runs `spokd install` with the arguments given after `sh -s --`. `SPOKD_DIST_URL` replaces the address, for tests.
- **`spokd install [--hub address] [--name name]`** (spoke): refuses root and a Mac with the hub service; asks the 6-digit code when
  `~/.spokd/key` is missing and pairs with the hub at `--hub`, or the sender of the first well-formed beacon, or else the first address
  of the /24 scan that pairs with the code (`pair.v`, `scan.v`: a try is spent only on a real hub with a code open); copies itself to `~/.spokd/bin/spokd`; writes the plist; then three sudo steps: install the plist
  (root:wheel 644), `launchctl bootout system/com.spokd.spoke` (may fail), `launchctl bootstrap system` (retried for up to 10 s). The
  daemon runs `spokd spoke` as the user with `HOME`, a fixed `PATH`, RunAtLoad and KeepAlive. Running it again replaces the install.
- **`spokd install hub [--config path]`** (hub): refuses root and a Mac with the spoke daemon; loads the configuration and keeps its
  absolute path; refuses a hub started by hand (one answers, but `launchctl print` gives the service no pid); creates the key; copies
  itself to `~/.spokd/bin/spokd`; writes the LaunchAgent (working folder = the configuration's folder, `PATH` = the terminal's); then
  `launchctl bootout gui/<uid>/com.spokd.hub` (may fail) and `launchctl bootstrap gui/<uid>` (retried). No sudo.

## 6. Source files

| File | What it does |
|---|---|
| `src/main.v` | the command line: `hub`, `spoke`, `run`, `status`, `stop`, `code`, `join`, `install`, `install hub`; signals; `~/.spokd` paths |
| `src/hub.v` | the hub: accept loops, `hello`, live/place/candles/page/user links, giving jobs, receiving results, `after`, saved state |
| `src/spoke.v` | one spoke: find the hub, one `live` link, `alive` every second, reconnect, candle port, page slots, caffeinate |
| `src/place.v` | the places of one Mac: ask, receive and hold the next job, run, ship results while the next runs |
| `src/jobs.v` | the list of work, pure logic: waiting, held, running, done, failed; longest first; lost; save and load |
| `src/link.v` | one TCP connection: key handshake, signed frames, timeouts (5 s handshake, 10 s stall, 30 s write) |
| `src/pair.v` | pairing: the 6-digit code of the hub (10 tries, one Mac), the exchange that gives the key to a new Mac |
| `src/frame.v` | the signed message: length, HMAC-SHA256 (CommonCrypto), head JSON, data; 8 MB at most |
| `src/relay.v` | byte relays: candles (spoke 127.0.0.1:port to hub to Candlesourcd; on a spoke with a candle copy the connection goes to the router of `candles.v` first), pages (hub 127.0.0.1:port to the Backtestd API of the Mac with the fewest requests in progress) |
| `src/copy.v` | the `copy` link: the hub builds the daily Candlesourcd snapshot (`candles_copy.build`) and sends it to the spokes in `candles_copy.macs` only; the spoke receives it by sha256, checks it, clones it, starts it on 127.0.0.1 (18124) with a whitelist environment, probes it, swaps it in, restarts it after 5 s, keeps it when the hub is lost |
| `src/candles.v` | the candle router of a listed spoke: reads the request head, checks R1-R4, asks the local copy, checks L1-L6, answers locally (`X-Spokd-Candles: local <id>`) or passes the bytes to the hub; shadow mode compares; one log line per request (PLAN-CANDLES.md section 3) |
| `src/files.v` | sha256 lists with a cache (`.spokd-sha.json`), missing files, 1 MB pieces, safe paths, checked install |
| `src/proc.v` | runs one shell program in its own process group, log file, last line, reason of a failure (the panic or error line), stop (TERM, KILL after 2 s), guard |
| `src/config.v` | reads `spokd.json` (ports, places, kinds), `{id}` and `{dir}`, the key file `~/.spokd/key` |
| `src/beacon.v` | the hub's signed UDP shout every 2 s, and the spoke's listener (clocks within 60 s) |
| `src/scan.v` | when no beacon is heard: TCP 8140 on every address of the /24 of each private IPv4 address, one thread with poll(); the handshake or the pairing picks the hub |
| `src/view.v` | the text of `spokd status` |
| `src/install.v` | `spokd install` (LaunchDaemon, three sudo steps) and `spokd install hub` (LaunchAgent, two launchctl steps); plists and steps are pure functions |
| `src/*_test.v` | one test file per source file (`tools/test.sh`); `main_test.v` runs the real program with a fake sudo and launchctl |
| `install.sh` | the one-line installer of a spoke (section 5) |
| `tools/build.sh`, `tools/test.sh`, `tools/release.sh` | build with clang, test with clang, publish the `dist` branch (section 5) |
| `tools/candles_snapshot.sh` | the hub's snapshot of Candlesourcd: health gate, read-only `VACUUM INTO`, checks, `manifest.json`, publish `snap/<id>/` and `latest` under the copy root (run by copy.v) |

## 7. The configuration, spokd.json

The hub reads it at start (`spokd hub --config path`, default `./spokd.json`); its folder is the root of the work, and every path in it
is relative to that folder. An unknown or missing field is an error that names it. Top-level fields: the ports of section 3, `places`
(required) and `kinds` (required). A kind has `run`, `needs` and `results` (required), and `list`, `build`, `dir`, `env`, `after`;
`{id}` and `{dir}` are filled per job. Backtestd's file has one kind, `studies`:

| Field | Backtestd's value (summary) |
|---|---|
| `build` | `backend/tools/spokd_list.sh build`: builds `backend/bin/backtestd-lbsave` with clang (macOS 11 target) when a source is newer |
| `list` | `backend/tools/spokd_list.sh studies`: the out-of-date study ids |
| `dir` | `backend/tools/leaderboard_save.sh --dir {id}` |
| `run` | `cd backend && nice -n 10 bin/backtestd-lbsave leaderboard-save {id} ../{dir}` |
| `env` | `CANDLESOURCD_URL=http://127.0.0.1:18122`, `BACKTESTD_CACHE_DIR=data/cache` |
| `needs` | `backend/bin/backtestd-lbsave` |
| `results` | `{dir}/leaderboard`, `{dir}/by-symbol` |
| `after` | `cd backend && bin/backtestd-lbsave survivors-best {id}` (on the hub, one at a time) |

**Places** (jobs at once): for a spoke, its `--places`, else its entry in `places` (by the name `spokd status` shows), else one per
core; for the hub, `places.hub`, else one per core. Backtestd sets `"places": { "hub": 6, "m1": 6 }`. The hub reads the file only at
start: after an edit, `spokd install hub` again (or restart a hub run by hand).

## 8. Folders and files on each Mac

Main Mac (hub):

| Path | What |
|---|---|
| `<Spokd folder>/bin/spokd` | the program, built by `tools/build.sh` |
| `~/.spokd/bin/spokd` | the installed copy, run by the LaunchAgent |
| `~/Library/LaunchAgents/com.spokd.hub.plist` | runs `spokd hub --config <absolute path>` from the login on, KeepAlive |
| `~/.spokd/logs/hub.log` | the hub service's own output |
| `<app folder>/spokd.json` | the configuration; its folder is the root of the work |
| `<app folder>/.spokd-sha.json` | sha256 cache of the needed files |
| `~/.spokd/key` | the shared key, mode 600; never printed (a new Mac gets it by pairing, `spokd code`) |
| `~/.spokd/hub/port` | the port of the running hub, read by `run`, `status`, `stop` |
| `~/.spokd/hub/jobs.json`, `memo.json` | the list, usual durations, paused flag, `after` still to run |
| `~/.spokd/hub/logs/` | output of `build`, `list`, `dir-<n>`, `after` (`.out`, `.err`) |
| `~/.spokd/hub/tmp/` | results arriving from spokes, before the check |
| `~/.spokd/logs/hub/` | one log per job run by the hub's own places, `<id>-<attempt>.log` |
| `~/.spokd/tmp/hub/` | temporary folder of the hub's own spoke |
| `candles_copy.root` (the script's default `~/.spokd/candles-hub/`) | the published candle snapshots `snap/<id>/` (last 2) and `latest`; build output in `~/.spokd/hub/logs/candles-build.out`, `.err` |

Spoke:

| Path | What |
|---|---|
| `~/.spokd/bin/spokd` | the installed program |
| `~/.spokd/key` | the same key, stored by `spokd join` or `spokd install` |
| `~/.spokd/work/` | the root of the work: the received program, inputs and results |
| `~/.spokd/tmp/<name>/` | files arriving, emptied at start and end |
| `~/.spokd/logs/<name>/` | one log per job, `<id>-<attempt>.log` |
| `~/.spokd/candles/` | spokes in `candles_copy.macs` only: `incoming/<id>/` (received snapshot, never changed), `run/<id>/` (the clone the copy runs in), `part/` (pieces on their way); deleted when the Mac is no longer listed |
| `~/.spokd/logs/<name>/candles.log`, `candles-router.log` | `candles.log`: the copy's own output. `candles-router.log`: one line per candle request (`local`, `hub <check>`, `shadow same/diff/skip`), renamed to `.1` beyond 32 MB |
| `~/.spokd/logs/spoke.log` | the spoke's own output under launchd |
| `/Library/LaunchDaemons/com.spokd.spoke.plist` | starts `spokd spoke` as the user, RunAtLoad, KeepAlive |

`<name>` is the Mac's host name without the domain, or `--name`; `hub`, `spoke.log` and `hub.log` are refused as names.

## 9. Commands

| Command | Where | What |
|---|---|---|
| `spokd install hub [--config path]` | hub, once | the hub as a LaunchAgent of the user (section 5) |
| `spokd install [--hub address] [--name name]` | spoke, once | the spoke as a LaunchDaemon (section 5); usually through `install.sh` |
| `spokd hub [--config path]` | hub | the hub in a terminal, until Ctrl-C (refused when a hub already answers) |
| `spokd spoke [--hub address] [--name name] [--places n]` | spoke | a spoke in a terminal; needs the key first |
| `spokd code` | hub | asks the running hub for a new 6-digit code (one Mac, 10 wrong tries, until the hub stops); replaces an earlier one |
| `spokd join [--hub address] <code>` | spoke | pairs with the hub (address, or found by its beacon, else by the /24 scan) and stores its key; refuses to replace another key |
| `spokd run <kind> [id ...]` | hub | build, list and share the work, or only those ids; also ends a stop |
| `spokd status` | hub | live screen every second; printed once when not a terminal |
| `spokd stop` | hub | stops every program on every Mac; the jobs wait for the next `run` |

Remove a spoke: `sudo launchctl bootout system/com.spokd.spoke`, then `sudo rm /Library/LaunchDaemons/com.spokd.spoke.plist`.
Remove the hub service: `launchctl bootout gui/$(id -u)/com.spokd.hub`, then `rm ~/Library/LaunchAgents/com.spokd.hub.plist`.

## 10. What does not work yet, or was not tested

- **No real install through `curl` on a second Mac has been done yet.** `install.sh`, `spokd install` and `spokd install hub` are
  tested with fake `sudo` and `launchctl` (`src/main_test.v`, `src/install_test.v`), and the `dist` branch exists, but no fresh Mac has
  run the one-line install.
- **Pages are not shared.** The hub listens on 127.0.0.1:18103, but Backtestd's `start.sh` still sets
  `BACKTESTD_PEERS=http://127.0.0.1:18102` (the old ssh tunnel), and nothing starts a Backtestd API on a spoke, so a page link there
  finds no 127.0.0.1:8102.
- **`spokd run all`, `run pick`, `run growth` do not exist.** `run` takes a kind of `spokd.json`, which has only `studies`; any other
  word is refused with "unknown kind".
- **A restart of the main Mac is untested**: the saved list (`jobs.json`, `memo.json`) is meant to let the next hub continue, but no real
  restart was tried. A restart of a spoke with FileVault waits for the password before the LaunchDaemon runs.
- **The hub service runs only while its user is logged in** (a LaunchAgent), and keeps the `PATH` of the terminal that installed it.
- **The installs do not add `~/.spokd/bin` to `PATH`.**
- **Hub and spokes must run the same build**: an unknown event closes the connection. A new release reaches a spoke only when its
  install is run again.
- **Clocks** of the Macs must be within 60 s, or the beacon is ignored (the /24 scan still finds the hub; `--hub address` avoids both).
- **Messages are signed, not encrypted**: someone on the network can read candles and results, not change them.

Docs that differ from the code (the code wins):

- SPOKD.md says the pages port is 18102 (code: `pages_port` 18103) and that `Backtestd/backend/spokd` links to Spokd (that link does
  not exist); its "Add a Mac" still says to copy the program by hand (now: `install.sh`).
- PLAN.md puts the spoke folder at `~/.spokd/work/<app folder name>` (code: `~/.spokd/work`).
- The header comment of `install.sh` says "macOS 15 or later"; the check is `MIN_MACOS=11`, and `tools/build.sh` targets 11.0.
