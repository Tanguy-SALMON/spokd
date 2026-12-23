# Spokd: one hub, many spokes

Status, 2026-12-23: this is the plan; the program is being built. Until it passes its tests, `Backtestd/backend/tools/farm.sh` does the work.

## 1. What Spokd does

Spokd makes several Macs work as one. Your main Mac is the **hub**: it has the candles, the results and the list of work. Every other Mac
is a **spoke**: it lends its processor. You work on the hub as usual, and the calculations go to whichever Mac has room.

It covers the two moments when you wait:

- **Long recalculations** (all the studies, the weekly pick, the growth snapshots) are shared between all the Macs.
- **Loading a page** while the main Mac is busy: a spoke calculates it. There is nothing to click.

### Add a Mac

On the new Mac, once:

1. Copy the `spokd` program to it (AirDrop, or `spokd send <name>` from the hub when Remote Login is on).
2. Run `./spokd install`. It asks for the join code, which `spokd code` shows on the hub, and for the Mac's password.

That is all. The Mac finds the hub by itself, receives the programs it needs, and starts working. It does so again after every restart.
It needs an Apple chip. It needs no V, no git, no source code and no ssh.

### Use it, on the hub

| Command | What it does |
|---|---|
| `spokd status` | what each Mac is doing, what is left, what failed and why |
| `spokd run studies` | recalculates the studies that are out of date |
| `spokd run pick` | recalculates "This week's set" |
| `spokd run growth` | recalculates the growth snapshots |
| `spokd run all` | the three above, in that order |
| `spokd stop` | stops the work; the next `spokd run` continues with what was left |

What `spokd status` will look like (example, not real output):

```
studies   61 done   4 failed   30 left
hub    6 jobs   scalper-v3 23 s, volume-spike 11 s, ...
m1     8 jobs   opening-fade 4 s, regime-side 12 s, ...
m2     away since 14:02 (asleep or off)
failed
  regime-exits   hub   no 1Min candles for SQQQ
```

### When something goes wrong

- **A job fails:** it is listed with its exact error, and the work goes on.
- **A spoke disappears:** its jobs go back on the list and the other Macs take them. When it returns, it takes work again.
- **No spoke is there:** the hub does everything, as before.

## 2. What comes from cote, and what changes

[cote](https://github.com/dashersw/cote) (MIT licence, copyright Armagan Amcalar) is a Node.js library that lets programs on a network
find each other and share requests without configuration. Spokd is a V program built on its principles, not a line-by-line translation.

| cote | Spokd |
|---|---|
| Programs announce themselves with a network broadcast | The same: the hub announces itself, the spokes hear it and connect |
| Requester / Responder | The hub asks, a spoke answers |
| PendingBalancedRequester: the request goes to the program with the fewest unanswered requests | The same, for pages |
| Work is always pushed to a program | **Changed for long work: a spoke asks for the next job when it has room** |
| A shared key separates groups of programs | **Stronger: hub and spoke prove to each other that they know the key, and every message is signed** |
| Publisher / Subscriber, browser sockets, monitoring site, Redis | Not needed |

Why spokes ask for work: our jobs last from 2 seconds to an hour. If the hub shared them out in advance, one Mac would finish early and
sit idle. When each Mac takes the next job itself, a faster Mac does more and none waits while work is left.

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
- **Places:** a spoke opens one connection per job it can run at once: one per core to start with, set by `places` in the config.
- **Longest first:** the hub remembers how long each job took and hands out the long ones first, so a run does not end on one long job.
- **Files by content:** each program or input file has a sha256. The hub sends only what the spoke lacks. All Macs always run the same version.
- **Results:** received in a temporary folder, checked, then moved into place. A job that fails changes nothing on the hub.
- **Shared files have one writer:** `survivors/best.json` is updated on the hub, one study at a time, after the place is already free.
- **Candles stay on the hub.** The program asks `127.0.0.1` on its own Mac, and the spoke passes the request to the hub's Candlesourcd.
- **Pages:** the hub listens on `127.0.0.1:18102` and passes each request to the spoke with the fewest requests in progress.
  Backtestd already sends its pages there when it is busy (`backend/src/serve/offload.v`), and calculates itself if no spoke answers.

### Security

A spoke runs programs that the hub sends, so it must be sure who the hub is.

- The key is created on the hub at installation and is given to a spoke once, as the join code. It is never sent over the network.
- At each connection, both sides prove that they know it (HMAC-SHA256 on random numbers). Every message is then signed.
- Messages are signed, not encrypted: someone on your network could read candles and results, but not change them or send work.
- A spoke gives access to two addresses only: the hub's Candlesourcd, and its own Backtestd API.

## 4. Keeping the spokes available

| Situation | What Spokd does |
|---|---|
| Mac plugged in, screen off | the spoke keeps it awake (`caffeinate`), whatever the system setting |
| Mac on battery | the spoke lets it sleep and takes no new long job |
| Spoke crashes | macOS restarts it at once (LaunchDaemon with KeepAlive) |
| Network lost, Mac wakes up | the spoke reconnects by itself within a few seconds |
| Mac restarts | the spoke starts with the system. **With FileVault on, someone must first type the password** |
| Lid closed without an external screen | macOS puts the Mac to sleep. Keep it open, or turn sleep off with `sudo pmset -a disablesleep 1` |

The M1 is always plugged in and already set not to sleep on the power adapter. FileVault is on, so it needs its password after a restart.

## 5. Configuration

Spokd knows nothing about Backtestd. Each app describes its work in one file. For Backtestd it is `Backtestd/spokd.json`. A kind of
work says how to list the jobs, the command to run, the files it needs, the results to bring back, and what to do on the hub afterwards.

## 6. The repository

`/Users/admin/CompilePlayGround/Spokd`, with its own git, next to Tradecore. Backtestd links to it: `Backtestd/backend/spokd -> ../../Spokd`.
Executd can use it later with its own `spokd.json`.

```
Spokd/
  SPOKD.md  README.md  NOTICE (cote's licence)  v.mod
  src/       link.v (connection, signatures)   find.v (broadcast)   hub.v   spoke.v   jobs.v (the list)
             files.v (sha256, copies)          relay.v (candles, pages)     status.v  main.v   *_test.v
  tools/     build.sh  test.sh
```

## 7. Plan

| Step | What you get | How we know it works |
|---|---|---|
| 1. Hub, spoke, studies | the M1 finds the hub and shares the studies | same values as on the hub for 5 studies; at least as fast as `farm.sh` (105 studies in about 4 minutes); no job lost when the M1 is cut off |
| 2. Pages through the hub | pages use any spoke, without the ssh tunnel | same answer as today; the page still loads when no spoke is there |
| 3. `spokd install` on the M1 | starts with the Mac, stays awake, no ssh | killed, it comes back by itself |
| 4. Weekly pick and growth | the two longest waits are shared | same picks as the one-by-one run (40 minutes today); growth snapshots land on the hub |
| 5. Clean up | one tool | `refresh_all.sh` calls `spokd run all`; `farm.sh`, `farm.conf`, `m1_feed.sh` and `m1.sh lb-save` are removed |

## 8. Limits

- The hub must stay on: it has the candles and the results.
- The M1 has 8 GB and also runs Executd's engine. If it becomes slow, lower its `places`.
- The Macs must be on the same network. If broadcast is blocked, give the spoke the hub's address: `spokd install --hub <address>`.
- The nightly job at 03:00 writes the same files, so `spokd run` refuses to start while it runs.
- About 105 studies stay "out of date" even after a good run, because Candlesourcd has no 1Min candles for some of their symbols. Each
  `spokd run studies` calculates them again.
