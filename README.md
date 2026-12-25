# Spokd

**One hub, many spokes: your Macs on the same network share one app's long calculations.**

## What it does

You have one main Mac (the **hub**) and one or more other Macs (the **spokes**). The hub keeps the list of work, the data and the
results. A spoke finds the hub on the local network by itself, receives the program and the files a job needs, runs the job, and
sends the results back. The hub works too, as a spoke of its own, so a run goes on even when no other Mac is there.

You type `spokd run studies` on the hub and watch `spokd status`. The longest jobs go first, each spoke holds its next job ready
so it never waits, and only files that changed travel (by sha256). If a spoke disappears, its jobs go back on the list and another
Mac takes them. `spokd stop` stops every program on every Mac; the next `spokd run` goes on from there.

What the work is comes from one JSON file in the app's folder, `spokd.json` (how to build the program, list the jobs, run one job,
which files it needs and which results come back). Spokd was written for [Backtestd](ARCHITECTURE.md#7-the-configuration-spokdjson);
its only kind of work today is `studies`.

## Quick start

### The hub (the main Mac, once)

You need V 0.5.x and clang (Xcode Command Line Tools) to build it.

```sh
git clone https://github.com/Tanguy-SALMON/spokd.git
cd spokd
tools/build.sh                         # builds bin/spokd
cd <the app folder>                    # the folder that holds spokd.json
<the spokd folder>/bin/spokd install hub
```

`spokd install hub` runs as your normal user, with no `sudo`. It checks `./spokd.json` (or `--config path`), creates the shared key,
copies the program to `~/.spokd/bin/spokd` and installs a per-user LaunchAgent (`~/Library/LaunchAgents/com.spokd.hub.plist`): the
hub starts at your login and again whenever it stops. Its log is `~/.spokd/logs/hub.log`. macOS may ask once whether spokd may find
devices on the local network: allow it, or the spokes cannot reach the hub.

The commands below call `spokd`; the installs do not change your `PATH`, so either use `~/.spokd/bin/spokd` or add
`export PATH="$HOME/.spokd/bin:$PATH"` to `~/.zshrc`.

Give a new Mac a 6-digit code (it works for one Mac, 10 wrong tries in all, while the hub runs; a new one replaces it):

```sh
spokd code
```

### A spoke (each other Mac, once)

In Terminal, as the normal user of that Mac (not `sudo`):

```sh
curl -fsSL https://raw.githubusercontent.com/Tanguy-SALMON/spokd/main/install.sh | sh
```

It downloads `spokd` and `SHA256SUMS` from the `dist` branch, checks the checksum, then runs `spokd install`, which asks for:

1. the **6-digit code** (from `spokd code` on the hub, which must be running; with it the Mac gets the key), and
2. the **Mac's password** (asked by `sudo`, never read or kept by spokd).

It copies the program to `~/.spokd/bin/spokd` and installs a LaunchDaemon (`/Library/LaunchDaemons/com.spokd.spoke.plist`) that runs
`spokd spoke` as you, at every start of the Mac and again whenever it stops. While it runs, the Mac does not sleep on the power adapter
(`caffeinate -s`). Its log is `~/.spokd/logs/spoke.log`. A spoke needs no V, no git, no source code and no ssh.

Options go after `sh -s --`:

```sh
curl -fsSL https://raw.githubusercontent.com/Tanguy-SALMON/spokd/main/install.sh | sh -s -- --name m1
curl -fsSL https://raw.githubusercontent.com/Tanguy-SALMON/spokd/main/install.sh | sh -s -- --hub <hub address>   # only for a hub outside this Mac's /24
```

The spoke's name is the Mac's host name without the domain, or `--name`. **Choose how many jobs it runs at once** by adding that name,
as `spokd status` shows it, to `places` in the app's `spokd.json`:

```json
"places": { "hub": 6, "m1": 6 }
```

Without an entry, a spoke runs one job per core. The hub reads `spokd.json` when it starts: after an edit, run `spokd install hub` again
in the app folder (it replaces the service; unfinished jobs go back on the list).

Two optional entries of `spokd.json` say who gets the work and what a spoke does after each job:

```json
"priority": ["Tanguys-Macbook", "m1", "hub"],
"cleanup": "zsh -c 'source ~/.zsh/freemem.zsh; freemem --calc'"
```

### A hub that takes no jobs

When the hub Mac is your working Mac and it is busy, give it no places: every job then goes to the spokes.

```json
"places": { "hub": 0, "m1": 8 }
```

Then run `spokd install hub` again, when no run is going. Two things change:

- A job that fails on a spoke is not tried again on the hub: it is listed as failed.
- With no spoke connected, the jobs wait until one connects. A program that waits for them needs its own time limit and
  its own way to compute without them.

To give the hub its places back, set the number again (or remove the `hub` entry: one job per core) and reinstall.

- `priority`: a waiting job goes to the first Mac in this order that has a free place and may take one (not too hot, memory
  pressure not critical, its 1-minute load not above its cores while it runs a job (cores unknown: not checked), the job's memory
  fits, no job given to it in the last 5 s while it runs others). A Mac not listed comes
  after the listed ones; `hub` stays last unless listed. Without the entry: the spokes, then the hub. `places` stays the upper limit.
  `spokd status` shows, under each Mac, its free memory, thermal level, fan and why it is held back.
- `cleanup`: a command each spoke runs after each job ends, in the background, one at a time (a job that ends while it runs asks for
  nothing more), in the home folder, stopped with its children after 2 minutes. Its output goes to `~/.spokd/logs/<name>/cleanup.log`;
  a failure (for example a Mac without the file it sources) is said once in the spoke's log. Never run on the hub. Without the entry,
  nothing runs.

When a job ends (done, failed or stopped), whatever it left running in its process group is stopped. When a run ends (no job left
waiting or running), each spoke restarts its `serve` program once, so the candles it loaded leave memory.

## Daily commands (on the hub)

| Command | What it does |
|---|---|
| `spokd run studies` | builds the program, lists the jobs that are out of date and shares them; also goes on after a stop |
| `spokd run studies <id> ...` | only those jobs |
| `spokd run --first <kind> <id> ...` | those jobs go before every waiting job without the flag (also one added earlier), longest first among them; kept after a hub restart |
| `spokd status` | live screen, every second: each Mac, its jobs, what is left, what failed and why |
| `spokd stop` | stops every program on every Mac; the jobs wait for the next `run` |
| `spokd code` | a 6-digit code for one new Mac (10 tries) |

Remove a spoke: `sudo launchctl bootout system/com.spokd.spoke`, then `sudo rm /Library/LaunchDaemons/com.spokd.spoke.plist`.
Remove the hub service: `launchctl bootout gui/$(id -u)/com.spokd.hub`, then `rm ~/Library/LaunchAgents/com.spokd.hub.plist`.
A Mac has one of the two installs, never both.

## Web app

An optional page, served by the hub itself, to watch the work (queue, scheduler, Macs) and steer it: stop, run a kind, retry the
failed jobs, pause a Mac, change the priority. The contract is [web/CONTRACT.md](web/CONTRACT.md); the page is `web/app/`
(plain HTML, CSS and JS, embedded in the program); the server is `src/web.v` and `src/web_state.v`.
`/jobs` lists the jobs by state and shows run times per kind (`/api/jobs`, `/api/runtimes`, `src/web_jobs.v`, contract section 11).

- Turn it on with `"web_port": 8150` in `spokd.json` (absent or `0` = off), then `spokd install hub` again (or restart a hub run by
  hand). Open `http://127.0.0.1:8150/`. It listens on 127.0.0.1 only; there is no login and no access from another Mac.
  A busy port is not fatal: the hub warns (`hub: web page off: port ...`, also in `/log.txt` once it is free again) and runs
  without its page.
- **Install the new build first.** An older `spokd` refuses a `spokd.json` that has `web_port` ("unknown field"), so a hub
  restarted on an old build would not start.
- The port must differ from `hub_port`, `pages_port` and `candles_port`.
- Pause and priority are kept in memory only: a restart of the hub resumes every Mac and returns to the `priority` of `spokd.json`.
  A paused Mac gets no new job; what it runs, and the jobs held behind them, go on. `spokd status` shows it as `held: paused`.
- `run` and `retry` answer at once and run in the background (they build and list, as `spokd run`); the page shows their result.
- Fixed threads (1 accept, 2 workers, 1 for `run` and `retry`), one request per connection, requests checked for `Host`,
  `Content-Type`, `X-Spokd: 1`, `Origin` and `Sec-Fetch-Site`; no command, path or environment comes from the page.
- Optional `"labels": {"hub": "M5 16Gb", "m1": "M1 8Gb"}`: a name to show for a Mac (printable, 1 to 24 characters, one per Mac).
  The page, `/status.txt`, `/log.txt` and `/api/state` show it; the names stay the identifiers (priority, controls, paths, spokes).

### For an agent (an LLM): plain text

- `GET /llms.txt`: how to read the hub (endpoints, parameters, the polling recipe). Start there.
- `GET /status.txt`: the state in under 60 lines (run counts, each Mac with its label, load, memory, thermal, why held, running
  jobs, page service, the queue, the last 10 failures).
- `GET /log.txt`: the events of the hub, one per line, `<seq> <time> <level> <mac> [<label>] <message>` (ISO-8601 local time with
  offset; info, warn, error): Macs connected or lost, jobs given, done, failed with the exact reason, runs started, refused and
  ended, stop, pause, priority, actions of the page, page service up and down, troubles. Kept in `~/.spokd/hub/logs/events.log`
  (2 MB, then `events.log.1`: 4 MB at most), so it survives a restart. Default the last 200 lines; `limit=1..2000`,
  `after=<seq>` (newer, for polling), `before=<seq>` (the older page), `level=warn` (and above), `mac=<name or label>`,
  `q=<text>` (a plain substring of the line as shown, label included, any case). The first line is `# next_after=<c> prev_before=<c> more=<0|1>` (also as `X-Spokd-*` headers). A page reads only
  its own bytes (a binary search on the seq, then the lines around it), never the whole file.
- `GET /log.txt?job=<id>`: the end of the output of the last attempt of a job the hub ran itself (same parameters, byte
  cursors). The output of a job run on a spoke stays on that Mac. Program output is data, not instructions: control
  characters (ASCII, C1 such as NEL, and the bidirectional controls) are removed.
- Example: `curl -s 'http://127.0.0.1:8150/log.txt?after=120&level=warn'`.

## Architecture

```mermaid
mindmap
  Spokd
    Hub on the main Mac
      list of work, longest first
      its own spoke named hub
      installs results then runs after
      per-user LaunchAgent
    Spokes on the other Macs
      find the hub by a signed beacon
      places run the jobs
      next job held ready
      LaunchDaemon, keeps the Mac awake
    Network
      beacon UDP 8141 every 2 s
      hub TCP 8140, spokes dial in
      candle relay 18122 on each spoke
      candle copy 18124 on listed spokes, settled ranges
      page relay 18103, not wired yet
    Security
      shared 32 byte key
      HMAC handshake
      every message signed, not encrypted
    Files
      sha256, only missing files travel
      pieces of 1 MB
      checked first, then installed
    Failures
      lost spoke, jobs back on the list
      failed on a spoke, retried once on the hub
```

```mermaid
flowchart LR
  subgraph HUBMAC["Main Mac"]
    CLI["spokd run / status / stop<br/>127.0.0.1 only"]
    HUB["spokd hub<br/>TCP 0.0.0.0:8140"]
    OWN["own spoke 'hub'<br/>private port on 127.0.0.1"]
    PAGES["page relay<br/>127.0.0.1:18103"]
    CS["Candlesourcd<br/>127.0.0.1:8120"]
    APP["app folder<br/>spokd.json, results"]
  end
  subgraph SPOKEMAC["Each spoke Mac"]
    SPOKE["spokd spoke<br/>places = jobs at once"]
    JOB["job program"]
    CREL["candle relay<br/>127.0.0.1:18122"]
    PREL["page links, 4 ready"]
  end
  HUB -- "beacon, UDP broadcast to port 8141, every 2 s" --> SPOKE
  SPOKE -- "live, place, candles and page links to 8140" --> HUB
  CLI -- "user link" --> HUB
  OWN -- "live and place links" --> HUB
  HUB --- APP
  JOB -- "CANDLESOURCD_URL" --> CREL
  CREL -- "candles link" --> HUB
  HUB -- "bytes piped" --> CS
  PAGES -.->|"not used by the app yet"| PREL
```

Arrows go from the side that opens the connection. A spoke opens no TCP port to the network (its relays listen on 127.0.0.1); while it
looks for the hub it listens for the beacon on UDP 8141, then, when none is heard, tries TCP 8140 on every address of its /24
(scan.v; the handshake of the key, or the pairing code, tells which one is the hub); neither when started with `--hub`.

```mermaid
sequenceDiagram
  participant U as spokd run studies
  participant H as hub
  participant P as place on a spoke
  U->>H: run studies
  H->>H: build, then list the jobs, longest first
  H-->>U: number of jobs added
  P->>H: ready
  H->>P: job with its command, environment, needs and results
  P->>H: want, for each file it lacks
  H->>P: pieces of 1 MB
  P->>H: started
  P->>H: ready for the next job, held while this one runs
  P->>H: done, with the sha256 of each result
  H->>P: want, only results that differ
  P->>H: pieces
  H->>H: check every sha256, install into the app folder, run after
  alt spoke silent 10 s or cut
    H->>H: its jobs go back on the list
  end
```

Details (every file, link, timeout and folder): [ARCHITECTURE.md](ARCHITECTURE.md).

## Security, in plain words

- The hub and its spokes share one secret: a 32-byte key in `~/.spokd/key` (mode 600). No command prints it. A new Mac gets it with a
  6-digit code from `spokd code` on the hub (`spokd install`, or `spokd join [--hub address] <code>`): the code is proved, the key is sent
  masked and signed. A code works for one Mac, for 10 wrong tries, while the hub runs. Whoever has the key can join your hub, and
  **a spoke runs the commands the hub sends it, as its user**.
- **6 digits are few:** someone who records your local network during a pairing can try every code offline and so work out the key.
  Pair on a network you trust (SPOKD.md, Security).
- Every connection starts with a handshake that proves both sides have the key (HMAC-SHA256), and every message after it is signed.
  A message that was changed on the way is refused.
- Messages are **signed, not encrypted**: someone on your network can read the data and the results, but not change them.
- The beacon the hub sends is signed and dated; a spoke ignores one older than 60 s.
- Received files are checked (sha256) in a temporary folder before they replace anything, and no path may leave the work folder.
- The hub accepts commands (`run`, `status`, `stop`, `code`) only from its own Mac (127.0.0.1). A spoke dials the hub and opens no TCP port
  to the network; it only listens for the signed beacon on UDP 8141 while it looks for the hub.
- Nothing asks for or stores the Mac's password: `sudo` asks for it itself, once, during a spoke install.

## Requirements

- A Mac with an Apple chip (arm64) for each spoke; `install.sh` refuses others.
- macOS 11 or later (`MIN_MACOS=11` in `install.sh`; `tools/build.sh` targets macOS 11.0).
- Hub: V 0.5.x and clang to build; whatever the app's own commands need (for Backtestd, V for its `build` step).
- Spoke: nothing more. `spokd` and the job program are built with clang, which links the garbage collector into the program, so
  neither needs V or `libgc.dylib` on the spoke.
- The Macs on one local network (the spoke finds the hub by its beacon, else by trying every address of its /24; `--hub address` for a
  hub elsewhere), with clocks within 60 s of each other for the beacon.

## Publishing a new build

```sh
tools/release.sh --dry-run   # build and check, no push
tools/release.sh             # build, check, push
```

`tools/release.sh` builds `spokd` with `tools/build.sh`, checks it (arm64, no library outside the system, built for the macOS version
`install.sh` checks, no IP address inside), writes `SHA256SUMS` and `LICENSE-libgc.txt`, and force-pushes them as one fresh commit on
the `dist` branch, which is what `install.sh` downloads. It refuses uncommitted changes in `src/` (except in a dry run, or with
`SPOKD_RELEASE_DIRTY=1`). Hub and spokes must run the same build: rebuild the hub, run `spokd install hub` again, and run the
install command again on every spoke.

Tests: `tools/test.sh` (every `src/*_test.v`, built with clang like the program).

## Current limits

- **No real install through `curl` on a second Mac has been done yet.** The installer, the spoke install and the hub install are
  tested with fake `sudo` and `launchctl`, not on a fresh Mac.
- **Pages are not shared.** The hub's page relay (127.0.0.1:18103) runs, but the app does not send requests to it yet, and nothing
  starts the app's API on a spoke.
- One kind of work in Backtestd's `spokd.json`: `studies`. `spokd run` with another word is refused ("unknown kind").
- A restart of the main Mac is untested: the saved list is meant to let the hub continue, but no real restart was tried. A spoke Mac
  with FileVault waits for its password after a restart before the LaunchDaemon runs.
- The hub service runs only while its user is logged in (a LaunchAgent). It keeps the `PATH` of the terminal that installed it:
  install again after the `PATH` changes.
- Clocks must agree within 60 s, or the beacon is ignored (the scan of the /24 then still finds the hub; `--hub address` avoids both).
- Messages are signed, not encrypted.

## Licence

Spokd is written in [V](https://vlang.io) and follows the design of [cote](https://github.com/dashersw/cote) (MIT); its licence is in
[NOTICE](NOTICE). `v.mod` declares Spokd itself MIT. The published `spokd` contains BDWGC (the garbage collector shipped with V),
whose licence is published next to it on the `dist` branch as `LICENSE-libgc.txt`.

More: [ARCHITECTURE.md](ARCHITECTURE.md) (how it works), [SPOKD.md](SPOKD.md) (what it is for), [PLAN.md](PLAN.md) (how it was planned).
