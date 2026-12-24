# Spokd: build plan

One task = one file + its test. A phase starts when every test of the phase before passes. What Spokd does: [SPOKD.md](SPOKD.md).

| Phase | Task | File | The test that proves it |
|---|---|---|---|
| 1 | Signed message | `frame.v` | same message back after encode/decode; one changed byte, a replayed or a too big message is refused |
| 1 | List of work | `jobs.v` | longest first; two Macs never get the same job; lost Mac, retry on the hub, held job released, restart |
| 1 | Files | `files.v` | same content after a copy in pieces; a path leaving the folder is refused; a half copy installs nothing |
| 1 | Run a program | `proc.v` | exit code, last line live, stop kills its children too |
| 1 | Configuration | `config.v`, `Backtestd/spokd.json`, `spokd_list.sh` | the real file is read; the list equals the one of `farm.sh` |
| 1 | Finding the hub | `beacon.v` | a listener on this Mac hears the hub in 3 s; a wrong key is ignored |
| 1 | Status screen | `view.v` | a fixed state gives exactly the expected text |
| 2 | Connection | `link.v` | both sides prove the key; 1000 messages in order from 4 threads; a cut is seen by the other side |
| 3 | One place of a spoke | `place.v` | 20 short fake jobs: gap between two jobs under 0.1 s; results sent while the next job runs |
| 3 | Candles and pages | `relay.v` | same bytes through the relay as direct; no spoke = refused at once |
| 4 | Hub | `hub.v` | hub and 2 spokes on this Mac, 40 fake jobs: each done once; `alive` every second |
| 4 | Spoke | `spoke.v` | hub stopped and started again: the spoke reconnects by itself |
| 4 | Commands | `main.v` | `run`, `status`, `stop`, then `run` continues |
| 5 | Real test with the M1 | none | same values, speed, cut, stop, pages (one tester per point) |
| 6 | Commands: `spokd install` (a spoke starts with the Mac, restarts, stays awake) | `install.v` | the plist passes `plutil -lint`; the sudo commands as text; the real program with a fake sudo; caffeinate ends with a spoke killed with -9 |
| 6 | Commands: `spokd install hub` (the hub as a service of the user, no sudo) | `install.v` | the plist passes `plutil -lint`; the launchctl commands as text; the real program with a fake launchctl: a hub started by hand refused, the service reinstalled, the key never printed; each install refused on the Mac of the other |
| 6 | pick, growth, clean up | later | as in SPOKD.md, steps 4 and 5 |
| 7 | Pages: the API runs on the spoke (`serve` in the configuration) | `serve.v` | the program runs on the spoke with the files of the hub; no page Link before it answers; again 5 s after it ends and at once when its files change, one at a time; it ends with the spoke; none without `serve` nor on the hub itself. Real API (temporary hub and spoke on this Mac): same body through the hub as direct; no spoke = computed locally |
| 7 | Pairing: `spokd code`, `spokd join [--hub address] <code>` (a 6-digit code instead of the 64-character key) | `pair.v` | the right code gives the key; a wrong one says the tries left; the 10th wrong try ends the code; a second use, no code open, a false hub are refused |

## Contract between the files (frozen: change it here first)

All files are `module main` in `src/`. Every name that is not in this contract starts with its file's prefix (`frame_`, `jobs_`, ...).

```v
// frame.v: bytes on the wire = u32 length | 32 bytes HMAC-SHA256 | payload. Integers are big endian.
// The HMAC covers: direction byte, u64 counter (not sent, each side counts), payload. payload = u16 head length | head JSON | data.
pub struct Msg { pub mut: ev string  job string  att int  body string  data []u8 }   // body: JSON text of the event
pub fn frame_encode(key []u8, dir u8, n u64, m Msg) ![]u8
pub fn frame_decode(key []u8, dir u8, n u64, mac []u8, payload []u8) !Msg
pub fn frame_hmac(key []u8, data []u8) []u8        // CommonCrypto
pub fn frame_equal(a []u8, b []u8) bool            // constant time
pub const frame_max = 8 * 1024 * 1024              // files travel in pieces of 1 MB

// jobs.v: pure logic, no network, no clock (now = seconds, given by the caller); the hub calls it under one mutex.
pub enum JobState { waiting  held  running  done  failed }
pub struct Job { pub mut: id string  kind string  state JobState  mac string  att int  since f64  why string  hub_only bool  usual f64 }
pub struct Jobs { pub mut: all []Job  usual map[string]f64 }
pub fn (mut j Jobs) add(kind string, ids []string)                       // an id already waiting, held or running is not added twice
pub fn (mut j Jobs) take(mac string, is_hub bool, now f64) ?Job          // the longest waiting job -> held; att + 1
pub fn (mut j Jobs) started(id string, att int, now f64) bool            // held -> running; false when the attempt is not current
pub fn (mut j Jobs) finished(id string, att int, ok bool, why string, seconds f64, is_hub bool) bool  // false = late result, ignore it
pub fn (mut j Jobs) released(id string, att int)                         // held -> waiting
pub fn (j &Jobs) to_release(mac string) ?Job                             // nothing waits and `mac` has room: a job held by another Mac
pub fn (mut j Jobs) lost(mac string)                                     // held and running of this Mac -> waiting
pub fn (j &Jobs) save(path string) !
pub fn jobs_load(path string) !Jobs                                      // held and running -> waiting

// files.v
pub struct FileRef { pub: path string  sha string  size i64  mode int }  // path relative to a root
pub fn files_list(root string, paths []string) ![]FileRef               // files and folders; sha kept in a cache (path, size, mtime)
pub fn files_missing(root string, want []FileRef) []FileRef
pub fn files_safe(root string, path string) !string                     // absolute path inside root, or an error ('..', absolute, symlink out)
pub fn files_piece(root string, path string, offset i64, max int) ![]u8
pub fn files_receive(tmp string, f FileRef, offset i64, data []u8) !    // writes one piece under tmp
pub fn files_install(tmp string, root string, refs []FileRef) !         // checks every sha first, then renames one by one

// proc.v
pub struct Proc { ... }
pub fn proc_start(cmd string, dir string, env map[string]string, log string) !&Proc   // own process group, output to the log file
pub fn (mut p Proc) wait() int                                          // exit code; 128 + signal when killed
pub fn (p &Proc) last_line() string                                     // last non-empty line printed so far, at most 200 characters
pub fn (mut p Proc) stop()                                              // TERM to the group, KILL after 2 s

// config.v
pub struct Kind { pub: list string  build string  dir string  run string  env map[string]string  needs []string  results []string  after string }
pub struct Config { pub: root string  hub_port int  find_port int  candles_port int  candles_to string  pages_port int  pages_to string  places map[string]int  kinds map[string]Kind  serve Kind }  // serve: build, needs, run; run '' = none
pub fn config_load(path string) !Config
pub fn config_fill(text string, id string, dir string) string          // {id} {dir}
pub fn key_load_or_create() ![]u8                                      // ~/.spokd/key, 32 random bytes, folder 700, file 600

// beacon.v: UDP. Text: "spokd1 <hub port> <unix time> <hex HMAC of the text before>"
pub fn beacon_send(key []u8, hub_port int, find_port int, stop chan bool)             // every 2 s, to 255.255.255.255 and 127.0.0.1
pub fn beacon_find(key []u8, find_port int, wait_s int) !string                       // "ip:port" of the hub

// view.v
pub struct ViewJob { pub: id string  seconds f64  usual f64  line string }
pub struct ViewMac { pub: name string  places int  load f64  cores int  mem_free_mb int  gap_s f64  away_since string  jobs []ViewJob }
pub struct ViewFail { pub: id string  mac string  why string }
pub struct View { pub: kind string  done int  failed int  left int  macs []ViewMac  fails []ViewFail }
pub fn view_text(v View, width int) string

// link.v
pub struct Link { ... }                                                 // one TCP connection; emit from any thread, next from one
pub fn link_dial(addr string, key []u8) !&Link
pub fn link_accept(mut c net.TcpConn, key []u8) !&Link
pub fn (mut l Link) emit(m Msg) !
pub fn (mut l Link) next(timeout_s int) !Msg
pub fn (mut l Link) close()

// place.v: the places of one Mac. It does not know whether that Mac is the hub or a spoke.
@[heap] pub struct Places { pub: root string  tmp string  logs string ... }     // shared by its places, under one mutex
pub struct PlaceJob { pub: id string  seconds f64  line string }
pub fn places_new(root string, tmp string, logs string) &Places
pub fn (mut p Places) work(dial fn () !&Link, places int)               // starts the places and returns; each reconnects by itself
pub fn (mut p Places) jobs() []PlaceJob                                 // the running ones, for `alive`
pub fn (mut p Places) release(id string, att int) bool                  // true = it had not started and is given back
pub fn (mut p Places) gap() f64                                         // median seconds between two jobs in a place, work being left
pub fn (mut p Places) stop_jobs()                                       // stops every program; the places stay
pub fn (mut p Places) quit()                                            // stop_jobs, then the places end

// relay.v: passes bytes both ways between a local TCP connection and a Link (event `bytes`; empty data = that side has finished)
pub fn relay_pipe(mut c net.TcpConn, mut l Link)                        // returns when both sides have finished or one is cut
pub fn relay_candles(port int, dial fn () !&Link) !&net.TcpListener     // spoke: 127.0.0.1:port, one Link per connection
@[heap] pub struct Pages { ... }                                        // hub: the `page` Links that spokes keep ready
pub fn (mut p Pages) offer(mac string, l &Link)
pub fn (mut p Pages) gone(mac string)
pub fn (mut p Pages) serve(port int) !&net.TcpListener                  // 127.0.0.1:port -> the Mac with the fewest requests in progress; none = close at once
pub fn relay_page(dial fn () !&Link, to string)                         // spoke: keeps 4 `page` Links ready, connects each used one to `to`

// spoke.v
pub fn spoke_run(name string, find fn () !string, key []u8, root string, places int, stop chan bool)  // places 0 = as the hub says
// on macOS it runs `caffeinate -s -w <own pid>` for as long as it lives (none when it cannot start: one line, it works anyway)
pub struct SpokeCfg { pub: candles_port int  pages_to string  places int  serve bool }  // body of `config`; port 0 = no candle relay (the hub itself);
// serve: keep the program of `serve` running (serve.v); pages_to is '' without it, and for the hub itself
pub fn (mut s Spoke) dial_page(round int, set int) !&Link                 // a `page` Link of the set of slots `set`; an error once that set is closed

// serve.v: the one program each spoke keeps running for the pages (top-level `serve` of the configuration). No place is used.
struct ServeSpec { run string  needs []FileRef }                       // body of `serve`
fn (mut h Hub) serve_conn(mut l Link, mac string, own bool) !           // hub: build, send `serve`, answer `want` until the connection ends
fn (mut h Hub) serve_look() bool                                        // hub, every beat: the list changed -> `serve` to every spoke
fn (mut s Spoke) serve_loop(round int, to string, mut p Places)          // spoke: the `serve` connection of a round; the program stops with it
// the spoke starts `run` in its root (own process group, log ~/.spokd/logs/<name>/serve.log), again 5 s after it ends, at once when
// `serve` changes; once `to` (pages_to) accepts a connection it opens 4 page slots (relay_page), closed when the program stops

// install.v: `spokd install [--hub address] [--name name]`, as the normal user (root refused). LaunchDaemon com.spokd.spoke runs
// ~/.spokd/bin/spokd spoke as that user (RunAtLoad, KeepAlive), log ~/.spokd/logs/spoke.log. Pure: the tests run nothing privileged.
fn install_plist(home string, user string, prog string, opt map[string]string) string
fn install_steps(tmp string) []InstallStep   // sudo: install root:wheel 644, launchctl bootout (may fail), bootstrap (tried again)
// `spokd install hub [--config path]`, as the normal user (root refused), no sudo. LaunchAgent com.spokd.hub in
// ~/Library/LaunchAgents runs ~/.spokd/bin/spokd hub --config <absolute path> in the folder of the configuration (RunAtLoad,
// KeepAlive), environment HOME and the PATH of the installing terminal, log ~/.spokd/logs/hub.log. Refused: a hub started by
// hand (it answers and launchctl print gives the service no pid), the spoke daemon installed; `spokd install` is refused where
// the hub plist is. Spoke names refused: '', hub, spoke.log, hub.log.
fn install_hub_plist(home string, prog string, cfg string, path_env string) string
fn install_hub_steps(uid int, plist string) []InstallStep   // launchctl bootout gui/<uid>/com.spokd.hub (may fail), bootstrap gui/<uid> (tried again)

// hub.v
@[heap] pub struct Hub { ... }
pub fn hub_start(cfg Config, key []u8, state string) !&Hub              // state = folder of the list, the durations and the logs
pub fn (mut h Hub) run_kind(kind string, ids []string) !int             // no ids = the list of the kind; returns how many were added
pub fn (mut h Hub) stop_work()
pub fn (mut h Hub) view() View
pub fn (mut h Hub) close()
```

## Events

The first message of a connection is `hello`: body `{"use":"live"|"place"|"candles"|"page"|"serve"|"user","name":"m1","cores":8,"places":8}`
(on `live`, `places` 0 = the hub decides). A `user` connection is the command line on
the hub: it sends `run`, `stop` or `status`, and gets `ok`, `error`, or a `view` every second.

| Event | On | From | Content |
|---|---|---|---|
| `config` | live | hub, once, right after `hello` | `{"candles_port","pages_to","places","serve"}` from its `spokd.json` (`serve`: the file has a program to serve; `pages_to` is '' without it); `places` = the number in `hello`, else the entry of that Mac, else its cores. A change applies at the next connection |
| `alive` | live | both, every 1 s | spoke: `{"load","mem_free_mb","jobs":[{"id","seconds","line"}],"gap_s"}` |
| `release` / `released` / `kept` | live | hub / spoke / spoke | give back a held job; the spoke decides, it alone knows whether it started |
| `stop` | live | hub | stop every job |
| `ready` | place | spoke | "I have room for one more" |
| `job` | place | hub | `{"run","dir","env","needs":[FileRef],"results":[..]}` |
| `want`, `piece` | place | receiver / sender | a missing file, in pieces of 1 MB |
| `started` | place | spoke | the program runs |
| `done` / `failed` | place | spoke | `{"seconds","results":[FileRef]}` / `{"seconds","why"}` |
| `bytes` | candles, page | both | raw bytes, passed on as they are |
| `serve` | serve | hub | `{"run","needs":[FileRef]}`: at the start and whenever the list changes; the spoke stops its program and starts it with these files |
| `want`, `piece` | serve | spoke / hub | a missing file of `serve`, in pieces of 1 MB; only a file of the current list is given |

## Decisions

- **One served program per spoke** (`serve`, serve.v): it is not a job (no place, no list, no result) and only spokes run it: the hub runs
  its own app. Pages wait until it answers at `pages_to`, so a request never reaches a Mac whose program is down or still starting. It is not started while something else answers at `pages_to`: that other program would get the pages.
  One build at a time on the hub (`buildmu`): the build of a kind and the one of `serve` may write the same program.
- **The hub is also a spoke**, connected to itself on 127.0.0.1 under the name `hub`, with the real folder of the app as root. For it
  the hub sends no file list (everything is already there) and replaces `127.0.0.1:<candles_port>` by `candles_to` in the environment.
  So there is one way of running a job, not two.
- **Order of a job in a place:** ask (`ready`) while the current job runs, receive the next job and its files, hold it, start it the
  moment the current one ends, and only then send the results of the finished one. Asking, sending and running are separate threads.
- **Folder of a spoke:** `~/.spokd/work/<app folder name>`. Results stay there; the next version overwrites them.
- **Reason of a failure:** the last panic or error line the program printed (`V panic: ...`, `error: ...`), else the last line that is not empty, plus its exit code. The full log is kept.
- **After a good job**, the hub installs the results, frees nothing (the place is already busy again) and runs `after` alone, in order.
- **The spokes take the load first** (user, 2026-12-24: "even for small task I'd like the M1 to take charge of the load"): a free
  place of the hub leaves a waiting job to a free place of a spoke (`better`, `hub.v`). It takes jobs only when no spoke place is free,
  when a hub-only job waits, or with no spoke connected; a lost or closed spoke has no ready place, so nothing waits for it.
- **A study needs only its program.** It reads no earlier result (checked in `Backtestd/backend/src/leaderboard_save_main.v`).

## Carried over from the check of phase 1

| File | To fix |
|---|---|
| `files.v` | a read error must be an error, not the end of the file; forget the sha of deleted files |
| `config.v` | the key file appears complete or not at all (temporary file, then link); a number too big for a port is refused; the key file must be readable by its owner only |
| `jobs.v` | `to_release(mac)`: jobs waiting for the hub only must not stop the release of a held job to a spoke, and a hub-only job is never offered to a spoke |
| `proc.v` | the log may be larger than 2 GB |
| `view.v` | a test for an estimate above 99 % |

## Carried over from the checks of phases 2 and 3

| File | To fix or respect |
|---|---|
| `link.v` | `close()` calls `shutdown` while still holding its mutex; an explicit write timeout after the handshake (today the 5 s of the handshake stays) |
| `hub.v` | a spoke that names itself `hub` is refused (the name decides who gets hub-only jobs) |
| `hub.v` | call `Pages.gone(mac)` when the live connection of a Mac is lost |
| `spoke.v` | the `dial` given to `relay_page` fails once the hub is gone or on stop: it is the only way its slots end |
| all | `relay_pipe` closes the connection and the Link: never reuse them |
| `spoke.v` | when the live connection is lost, call `Places.quit()` and start new places: the place connections have no heartbeat of their own |
| `hub.v` | answer every `want` or close that connection; the lists travel in the message head (64 KB at most): refuse a job whose list does not fit, with its reason |
| `hub.v` | a ready `page` connection can die while its Mac lives: a request that meets a dead one takes the next |
