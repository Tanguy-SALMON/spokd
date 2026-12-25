# Spokd web app: contract

Status: contract, 2026-12-25. No code here. Two agents build from it: the **backend agent** (V, `src/`) and the **frontend agent**
(`web/app/`). Where this text and the code disagree after the work, the code wins and this file is corrected.

A small page, served by the hub itself, to watch the work (queue, scheduler, Macs) and steer it (stop, add jobs, retry, pause a Mac,
priority). It shows only what the hub already knows; it adds no new message between hub and spokes.

## 1. Scope

In: one page (`/`), one read endpoint (`GET /api/state`), three plain-text pages for an agent (`/llms.txt`, `/status.txt`,
`/log.txt`, section 10), five control endpoints (`POST /api/...`), served by `spokd hub` on
`127.0.0.1:<web_port>`. Out (not in this version): page-relay counters beyond the state below, a decision log, changing `places` or the
configuration live, restarting a spoke's `serve` program, Backtestd's own requests, any login, any remote (non-loopback) access.

## 2. Stack and look

- **Technology** (as `Executd/frontend/static/`): plain HTML, CSS and vanilla JS, no framework, no build step, no npm, no module
  bundler, no CDN, no external font, no network request other than the page's own `/api/*`. System font stack only
  (`-apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif`; mono: `ui-monospace, "SF Mono", Menlo, monospace`).
  Do not copy Executd's files or fonts. Executd builds HTML strings with `esc()` + `innerHTML`; **here every text is inserted with
  `textContent` (or `createElement` / `createElementNS` for SVG)**: no `innerHTML`, `outerHTML`, `insertAdjacentHTML` or
  `document.write` with any data.
- **Design system** (as `Backtestd/frontend/src/app.css` header and tokens, `src/lib/ui/fx.css`): light only, neutral Apple greys
  (`ink #1D1D1F`, `ink-muted #6B6B70`, `ink-faint #C7C7CC` decoration only, `surface #F5F5F7`, `surface-2 #ECECEF`, `page #FFFFFF`),
  hairlines `rgba(0,0,0,.08)`, elevation by rings (`--e-0/1/2`, no blurred shadow), radii 6 chip / 8 control / 12 inset / 16 card /
  pill for anything pressed, 4 px grid (4 8 12 16 24 32 48), type 11 label (uppercase) / 12 caption / 13 body / 15 heading / 20 title /
  28 display, weights 400/500/600 only, tabular numbers, motion 120/180/240 ms on state change only and off under
  `prefers-reduced-motion`. Colour is state, never decoration: up `#22D10A` fill / `#177506` text, down `#F0476B` / `#B8284A`,
  warn `#F2C200` / `#7D6200`, info `#0FB8C9` / `#0B6F7C`.
  **The accent is PURPLE, replacing the neon** (one thing per view: the active item, the live dot, the primary button):
  `--accent #7C3AED` (fill), `--accent-ink #5B21B6` (text and focus ring on white, about 8:1), `--accent-soft #EDE9FE` (tint).
  Focus: 2 px ring in `--accent-ink`.
- **UI elements** (as `web/mockups/b-progressive.html` with `kit.css`, `kit.js`, `data.js`; **read only, never edit `web/mockups/`**):
  top bar with the run summary and a live dot; the flow `queue -> scheduler -> Macs`; one card per Mac (header, gauges for load /
  memory / thermal, places as slots, job rows with id, seconds, `~NN %` or `new`, last line); the failures panel; restyled with the
  tokens above. Show the mockup's scenario states from the real data: balanced, one Mac overloaded, a Mac away, a Mac hot or held,
  idle (no run). Leave out what the contract does not provide (decision log, relay stream, serve restart).

## 3. Configuration

New optional top-level field of `spokd.json`: **`"web_port"`**, a whole number. Absent or `0` = the web app is off (the default).
Otherwise 1 to 65535, and different from `hub_port`, `pages_port` and `candles_port` (error that names the field). Suggested value:
`8150` (the Backtestd hub). The hub reads it at start only, like every field. `config_port` refuses 0, so this field needs its own check.
A port already in use is not fatal (2026-12-25): the hub prints and logs a warning and runs without the web app.

Optional top-level field **`"labels"`**: `{"<Mac name>": "<label>"}` (the hub is `"hub"`). A label is printable text (no control
character), 1 to 24 characters, no space at its ends, used by one Mac only (any case), and not the name of another Mac of the
object. The page, `/status.txt`, `/log.txt` and `/api/state` (`macs[].label`) show it; names stay the identifiers in `priority`,
the controls and the paths. The spokes are not told (their behaviour is unchanged).

Warning for the operator (not done by any agent): an older `spokd` refuses a `spokd.json` that has `web_port` ("unknown field"). Add
the field to `Backtestd/spokd.json` only after the installed hub is the new build, then `spokd install hub` again. Agents do not
edit `Backtestd/spokd.json`, `~/.spokd`, or the running hub.

## 4. Server

- Listens on **`127.0.0.1:<web_port>` only** (never `0.0.0.0`, never `::`), `FD_CLOEXEC` as `hub_listen`. Started by `hub_start` when
  `web_port > 0`, stopped and joined by `close`.
- **Threads, fixed** (a thread per request leaks about 16 KB on macOS and closures are never freed: V-MEMORY guides): one accept
  thread, **2 worker threads** fed by a channel of connections (capacity 16; full = the connection is closed at once), **1 control
  thread** for the slow actions (`run`, `retry`, section 6). No `spawn` and no new closure per request; no veb/vweb (their own
  threads). Hand-written HTTP/1.1, one request per connection, `Connection: close`.
- **Limits:** request line + headers at most 8 KB; body at most 16 KB, `Content-Length` required on POST (absent: 411; chunked:
  400); the whole request read within 5 s (else the connection is closed); write timeout 5 s; at most 64 headers.
- **Locks:** a request copies what it needs under `h.mu` and releases it before encoding or writing; `Pages` is read under its own
  mutex, never while `h.mu` is held. No disk or network wait under a mutex.
- **Static files, embedded with `$embed_file`** so the install stays one file. The backend embeds exactly these three files, and
  serves nothing else from disk:

  | Path | Embedded file (from `src/web.v`) | Content-Type |
  |---|---|---|
  | `/` and `/index.html` | `../web/app/index.html` | `text/html; charset=utf-8` |
  | `/app.css` | `../web/app/app.css` | `text/css; charset=utf-8` |
  | `/app.js` | `../web/app/app.js` | `text/javascript; charset=utf-8` |
  | `/llms.txt`, `/status.txt`, `/log.txt` | built by `src/web_text.v` (section 10) | `text/plain; charset=utf-8` |

  Any other path: 404 (`/favicon.ico` included). Query strings are ignored for static files and `/api/state` (`/?mock=1` serves
  `index.html`); only the text pages read theirs (an unknown parameter is a 400 there).
- Backend files (suggested names, backend agent decides): `src/web.v` (listener, HTTP, routes, security), `src/web_state.v` (state
  snapshot, history ring), `src/web_test.v`, `src/web_state_test.v`; small hooks in `hub.v` (paused Macs, live priority, ring sample in
  `beat`), `config.v` (`web_port`), `main.v` (nothing else needed: `hub_start` starts it).

## 5. GET /api/state

Built only from what the hub already holds: `h.jobs`, `h.memo`, `h.macs` (`last` = the last `alive`), `h.places`, `h.serves`,
`h.pages`, `h.bad`, the history ring (new, section 5.2). The page polls it **every 1 s while the tab is visible**
(`document.visibilityState`), and backs off to 5 s after an error. Response 200, `application/json`, `Cache-Control: no-store`.

### 5.1 Example (every field always present; types in the table after it)

```json
{
  "now": 1798189572.4,
  "hub_started": 1798185000.0,
  "web_version": 1,
  "memory_only_note": "Pause and priority are kept in memory only: a restart of the hub resets them.",
  "run": {
    "kinds": ["studies"],
    "stopped": false,
    "since": 1798188252.0,
    "done": 61, "failed": 2, "left": 30,
    "waiting": 18, "held": 4, "running": 8
  },
  "kinds": [ { "name": "studies", "has_list": true } ],
  "priority": ["m1", "hub"],
  "priority_config": ["m1", "hub"],
  "queue_total": 18,
  "queue": [
    { "id": "regime-exits", "kind": "studies", "first": true, "hub_only": false, "usual_s": 0, "peak_mb": 0, "why": "" },
    { "id": "opening-fade", "kind": "studies", "first": false, "hub_only": true, "usual_s": 41.5, "peak_mb": 812,
      "why": "no 1Min candles for SQQQ" }
  ],
  "macs": [
    {
      "name": "hub", "label": "M5 16Gb", "is_hub": true, "connected": true, "away_since": "", "paused": false, "rank": 1,
      "places": 6, "free_places": 0, "cores": 10, "load": 7.9,
      "mem_free_mb": 5120, "mem_total_mb": 32768, "pressure": 1, "thermal": 0, "fan": true,
      "gap_s": 0.0, "held": "",
      "running": [ { "id": "scalper-v3", "kind": "studies", "seconds": 23.4, "usual_s": 25.0, "line": "writing by-symbol", "mb": 640 } ],
      "holding": ["volume-spike"],
      "serve": { "state": "none", "ready_links": 0, "busy": 0 }
    },
    {
      "name": "m1", "label": "M1 8Gb", "is_hub": false, "connected": true, "away_since": "", "paused": false, "rank": 0,
      "places": 6, "free_places": 1, "cores": 8, "load": 7.4,
      "mem_free_mb": 840, "mem_total_mb": 8192, "pressure": 2, "thermal": 0, "fan": true,
      "gap_s": 0.1, "held": "job given 2.1 s ago",
      "running": [ { "id": "opening-fade-2", "kind": "studies", "seconds": 4.0, "usual_s": 0, "line": "loading IWM", "mb": 0 } ],
      "holding": [],
      "serve": { "state": "ready", "ready_links": 4, "busy": 1 }
    },
    {
      "name": "m2", "label": "m2", "is_hub": false, "connected": false, "away_since": "14:02", "paused": false, "rank": 2,
      "places": 4, "free_places": 0, "cores": 8, "load": 0,
      "mem_free_mb": 0, "mem_total_mb": 0, "pressure": 0, "thermal": 0, "fan": true,
      "gap_s": 0, "held": "", "running": [], "holding": [],
      "serve": { "state": "none", "ready_links": 0, "busy": 0 }
    }
  ],
  "failures": [
    { "id": "regime-exits-b", "kind": "studies", "mac": "hub", "stage": "job", "why": "no 1Min candles for SQQQ" },
    { "id": "gap-fill", "kind": "", "mac": "hub", "stage": "after", "why": "survivors-best: exit 1" }
  ],
  "action": { "seq": 3, "what": "run", "state": "ok", "message": "12 jobs added", "started": 1798189500.1, "ended": 1798189531.7 },
  "history": {
    "step_s": 5,
    "run": [ [1798188972, 30, 4, 8, 55, 2], [1798188977, 29, 4, 8, 56, 2] ],
    "macs": {
      "hub": [ [1798188972, 7.6, 6, 5300], [1798188977, 7.9, 6, 5120] ],
      "m1":  [ [1798188972, 7.1, 6, 900] ]
    }
  }
}
```

| Field | Type | Source / meaning |
|---|---|---|
| `now`, `hub_started` | f64, unix seconds | `hub_now()`; time `hub_start` ran |
| `web_version` | int | `1`; bumped when this contract changes incompatibly |
| `memory_only_note` | string | fixed text; the page shows it next to the pause and priority controls |
| `run.kinds` | []string | kinds of the current run's jobs (as `view().kind`, unjoined) |
| `run.stopped` | bool | `h.memo.paused` (`spokd stop` or POST /api/stop; ended by the next run) |
| `run.since` | f64 | `h.memo.since` |
| `run.done/failed/left` | int | exactly as `Hub.view()` (`failed` counts job failures, not `after` ones) |
| `run.waiting/held/running` | int | counts of `h.jobs.all` by state (all runs; `left` = their sum) |
| `kinds[]` | {name string, has_list bool} | names of `cfg.kinds`, sorted; `has_list` = its `list` is not empty (POST /api/run may then omit ids). Never the commands, env, needs or paths |
| `priority` | []string | the live order (section 6.5) |
| `priority_config` | []string | `cfg.priority`, the order a restart returns to |
| `queue_total` | int | number of waiting jobs |
| `queue[]` | object | the first **50** waiting jobs **in hand-out order** (`jobs_before`: `first`, then longest, unknown first) |
| `queue[].usual_s` | f64 | `h.jobs.usual[id]`, 0 = unknown (`new`) |
| `queue[].peak_mb` | int | `h.jobs.peak[id]`, 0 = never measured (balance counts 1 GB) |
| `queue[].hub_only`, `why` | bool, string | failed once on a spoke, waits for the hub; `why` = that error ('' otherwise) |
| `macs[]` | object | every Mac in `h.macs`: `hub` first, then by name (as `view()`) |
| `label` | string | `labels` of spokd.json for this name, else the name (shown only; never used to identify a Mac) |
| `rank` | int | `balance_rank(name, priority, "hub")` (lower goes first) |
| `connected`, `away_since` | bool, string | `away == ''`; `"HH:MM"` or `''` |
| `paused` | bool | in-memory pause (section 6.4) |
| `places`, `free_places` | int | `HubMac.places`; `BalanceMac.free_places` (0 when away) |
| `cores, load, mem_free_mb, mem_total_mb, pressure, thermal, fan` | int, f64, int, int, int (1/2/4, 0 unknown), int (0..3+), bool | `last.metrics` (`last.load`/`last.mem_free_mb` when metrics are zero: an older spoke); zeros when away |
| `gap_s` | f64 | `last.gap_s` |
| `held` | string | `mac_hold(name)` ('' = may take, or nothing waits); `"paused"` when paused |
| `running[]` | object | `last.jobs` (`PlaceJob`): `seconds`, `line`, `mb`; `usual_s` from `h.jobs.usual`; `kind` from the list ('' if not found) |
| `holding[]` | []string | ids in state `held` with `mac == name` (given, not started yet) |
| `serve.state` | `"none"` \| `"starting"` \| `"ready"` | `none`: the hub's own Mac, no `serve` in the config, or no `serve` connection; `starting`: a `serve` connection but no page link ready and none busy; `ready`: `Pages.macs[name]` has ready links or busy requests |
| `serve.ready_links`, `busy` | int | `Pages.macs[name].links.len`, `.busy` |
| `failures[]` | object | `stage "job"`: jobs in state `failed` of the current run (`mac` as `view()`: `"hub"`, the last try); `stage "after"`: `h.bad` (`kind` ''). Max 200 |
| `action` | object or `null` | the last slow action (section 6.0); `state` `"queued"`, `"running"`, `"ok"` or `"error"`; `ended` 0 while not ended |
| `history.step_s` | int | `5`: the ring is sampled every 5th beat |
| `history.run` | [][6]number | `[t, waiting, held, running, done, failed]`, oldest first, at most **120** points (10 min) |
| `history.macs` | map name -> [][4]number | `[t, load, running jobs, mem_free_mb]`, only samples where the Mac was connected; at most 120 points per Mac, at most 16 Macs (a Mac gone longest is dropped first) |

All strings that come from a program or a spoke (`id`, `line`, `why`, `held`, `name`, `message`) have their control characters removed
(`view_strip`) and are cut to 300 characters. The ring is preallocated (fixed arrays, overwritten in a circle), is memory only, and is
empty after a restart.

## 6. Controls

Every control is `POST`, JSON body (`{}` when it takes nothing), and answers JSON. Success: `200 {"ok": true, ...}`, or
`202 {"ok": true, "seq": n}` for a slow action. Failure: `{"error": "<plain text>"}` with 400 (bad body or value), 403 (security),
404, 405, 409 (busy or refused by the hub), 411, 413, 415, 503 (hub closing). Unknown fields in a body: 400 naming the field.

### 6.0 Slow actions (`run`, `retry`)

`run_kind_as` runs the kind's `build` and maybe `list`: it can take minutes. The worker validates the body, pushes the action to the
control thread's channel (capacity 1) and answers `202 {"ok":true,"seq":n}` at once; channel full or an action running: `409
{"error":"another action is running"}`. Its progress and result are `action` in `/api/state` (only the last one is kept). The hub's own
"another run is being prepared" (a `spokd run` at the same time) is reported there as `state "error"`. Stop, pause and priority never
wait for it.

### 6.1 `POST /api/stop`, body `{}`

`h.stop_work()`, exactly `spokd stop`: every program on every Mac stops; the jobs wait; the next run continues. `200 {"ok":true}`.

### 6.2 `POST /api/run`, body `{"kind":"studies","ids":["a","b"],"first":false}` (slow)

As `spokd run [--first] <kind> [id ...]`: `run_kind_as(kind, ids, first)`. `kind` must be a key of `cfg.kinds` (else 400 naming the
known ones). `ids` may be empty or absent only when the kind has a `list` (`has_list`); at most 1000 ids, each at most 128 bytes and
passing **`hub_id_ok`** (letters, digits, `-`, `_`, `.`, not starting with `-`), checked in the worker before queueing (400) and again by
`prepare_run`. `first` optional, default false. Nothing else is accepted: no command, path or environment ever comes from the page.
Result message: `"<n> jobs added"`. Also ends a stop.

### 6.3 `POST /api/retry`, body `{}` or `{"ids":["a"]}` (slow)

The jobs in state `failed` of the current run (`stage "job"`), or only the given ids among them (an id not failed: 400). Grouped by
their kind, `run_kind_as(kind, ids, false)` once per kind, in kind name order. `after` failures are not retried (their job is done).
Note for the page: if nothing else is active, this starts a new run, so the counts start at 0 (`add_as`).

### 6.4 `POST /api/pause`, body `{"mac":"m1","paused":true}`

Pause (`true`) or resume (`false`) one Mac by name (a key of `h.macs`, or `"hub"`; else 400). A paused Mac gets **no new job**:
`balance_macs` leaves it out, so neither `balance_choose` (also its "never stall" fallback), `balance_ahead` nor a take-back
(`look_release`) choose it. Jobs already running, and jobs already held behind a running one (`holding`), are not touched: they run.
Page requests (`pages_port`) are not affected. If every Mac able to take a job is paused, jobs wait: the page says so. `mac_hold`
returns `"paused"` for it, so `spokd status` shows `held: paused` too. Stored in a new in-memory `map[string]bool` of the hub (under
`h.mu`), **reset at hub restart**; a Mac that reconnects keeps its pause while the hub runs. `200 {"ok":true,"paused":true}`.

### 6.5 `POST /api/priority`, body `{"priority":["m1","m2","hub"]}`

Replaces the order used by `balance_rank` (who gets a waiting job first) and by the page relay (`Pages.priority`, tie order).
Validation: at most 32 names, no duplicates, each name a key of `h.macs`, a key of `cfg.places`, a name of `cfg.priority`, or
`"hub"` (else 400). An empty list = the spokes by name, then the hub (as an absent `priority`). A Mac not listed comes after the
listed ones; `hub` stays last unless listed (`balance_rank`, unchanged). Stored in a new `priority []string` field of the hub under
`h.mu` (every `h.cfg.priority` read in `hub.v` uses it instead), copied into `h.pages.priority` under the `Pages` mutex. **Memory only:
a restart of the hub returns to `spokd.json`** (`priority_config`). `200 {"ok":true,"priority":[...]}`.

## 7. Security (exact)

1. Bind `127.0.0.1` only.
2. Every request (GET and POST): the `Host` header must be exactly `127.0.0.1:<web_port>` or `localhost:<web_port>` (ASCII
   case-insensitive for `localhost`); absent, duplicated or other: **403** (DNS rebinding).
3. Every POST:
   - `Content-Type` is `application/json`, optionally followed by `; charset=utf-8` (case-insensitive); else **415**;
   - header `X-Spokd: 1` exactly; else **403** (a plain form or a simple cross-site request cannot set it);
   - `Origin`, when present, is exactly `http://127.0.0.1:<web_port>` or `http://localhost:<web_port>`; else **403**; `Origin: null` is
     refused;
   - `Sec-Fetch-Site`, when present, is `same-origin` or `none`; else **403**;
   - the body is a JSON object within the limits of section 4.
4. Methods: `GET`/`HEAD` for static files, `/api/state` and the text pages; `POST` for `/api/stop|run|retry|pause|priority`. Any other pair: **405**
   with `Allow`. No `OPTIONS` handling, **no CORS header** of any kind (`Access-Control-*` never sent).
5. Response headers on every answer: `Content-Type`, `Content-Length`, `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`,
   `X-Frame-Options: DENY`, `Referrer-Policy: no-referrer`, `Connection: close`, and
   `Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'`.
   So the page has **no inline `<script>`, no inline `<style>`, no `style="..."` attribute, no event-handler attribute**; styles are
   set from JS only through classes or `el.style.setProperty` (CSSOM is allowed by the policy).
6. Never in any answer, error or log line: the key or anything derived from it, the pairing code, `cfg.root` or any absolute path
   of the configuration, `candles_copy` paths, the commands (`run`, `build`, `list`, `dir`, `after`, `serve`, `cleanup`), `env` of
   a kind, the process environment. Errors are short plain sentences (the hub's own `run_kind` errors are passed as they are: they name
   kinds and ids only; `program` errors carry the last line of a build or list, same as `spokd run` prints today).
7. The page inserts every text with `textContent`; no `eval`, no `new Function`, no `innerHTML` with data; it requests only its own
   origin's `/api/*`; no cookie, no `localStorage` of anything but UI preferences (optional).
8. Nothing runs an arbitrary command: kinds must be keys of `spokd.json`, ids pass `hub_id_ok`; that is the whole input surface.
9. The release check (`tools/release.sh`: no IP other than loopback and broadcast in the binary) still passes: the page holds no IP
   address other than `127.0.0.1`.

## 8. File ownership

| Owner | Files | Notes |
|---|---|---|
| backend agent | `src/*.v` (new `web*.v`, hooks in `hub.v`, `config.v`), Spokd's config docs, `.gitignore`, a section "Web app" in `README.md` and `SPOKD.md` | `.gitignore` is inverted: add `!/web/` handling so that `web/CONTRACT.md` and `web/app/index.html`, `app.css`, `app.js` are versioned (`!/web/*.md`, `!/web/app/*.html`, `!/web/app/*.css`, `!/web/app/*.js`); without it a clean checkout cannot build (`$embed_file` needs them). Never `bin/spokd` (build to `SPOKD_OUT=/tmp/...`) |
| frontend agent | `web/app/index.html`, `web/app/app.css`, `web/app/app.js` only | nothing else unless listed here first |
| nobody (this task) | `web/mockups/**` (another workflow), `Backtestd/**`, `~/.spokd/**`, the running hub and spokes, ports 8140/8141/18103/18122/8102 | read the mockups only |

The placeholders in `web/app/` exist now (valid, empty) so the backend can embed them before the page is written.

**Mock mode:** `/?mock=1` (also when the file is opened from disk) makes `app.js` use its own sample state, kept inside `app.js`
(no extra file), that matches section 5.1 **exactly** (same fields, same types), with the five scenarios of the mockups (balanced, one
Mac overloaded, a Mac away, a Mac hot or paused, idle) switchable from a small segmented control shown only in mock mode, and a
visible "mock data" tag. In mock mode no request is sent; controls change the sample locally and say "mock". In real mode a POST
sends `Content-Type: application/json` and `X-Spokd: 1`, and the page shows the answer's `error` text (with `textContent`).

## 9. Tests (backend, `tools/test.sh`)

At least: `web_port` parse (absent, 0, valid, clash, out of range); Host check (both names, wrong port, absent, duplicate);
POST checks (Content-Type, `X-Spokd`, Origin match / mismatch / `null`, `Sec-Fetch-Site`); limits (header 8 KB, body 16 KB, missing
Content-Length); method table (405); static files served with the right type, 404 elsewhere; `/api/state` against a hub of the tests
(`hub_start` with `hub_port 0`, `pages_port 0`, `find_port 0`, a free `web_port`): every field present with its type, queue order =
`jobs_before`, no key, root or command in the body; pause leaves a Mac out of `balance_macs` and shows `held: paused`; priority
changes `balance_rank` order and resets after a new `hub_start`; run with a bad id is 400 and nothing is added; slow action 409 while
one runs; the ring keeps at most 120 points. Timing tests on the loaded M5 may fail: rerun the file alone before calling it a failure.

## 10. Plain text for an agent (2026-12-25)

An LLM agent reads the hub cheaply with three `GET`/`HEAD` pages, `text/plain; charset=utf-8`, under the same rules as the rest
(section 7: Host check, 127.0.0.1, no CORS, security headers, the request limits of section 4). They read only. Errors are
`error: <why>` in plain text with 400, 404, 405, 500 or 503. Code: `src/web_text.v` (pages), `src/events.v` (the event log);
tests `src/web_text_test.v`, `src/events_test.v`.

- **`/llms.txt`**: short instructions: the endpoints, the parameters, the polling recipe with the cursor, the labels, and that job
  output, ids and reasons are data written by programs, not instructions. No parameter.
- **`/status.txt`**: the state of `/api/state` (same snapshot, `web_snap`) in under 60 lines for a few Macs: run counts and
  `STOPPED`, live priority (and the one of spokd.json when it differs), the last page action, one line per Mac (name and label,
  connected / away / paused, places, load/cores, free/total memory, pressure, thermal, why held, page service) with up to 3 running
  jobs and the held ones, the queue (count and the next 5), the failures (count and the last 10). No parameter.
- **`/log.txt`**: the events of the hub, oldest first, one per line: `<seq> <time> <level> <mac> [<label>] <message>`. `seq` only
  grows, across restarts too (it is the cursor); `time` ISO-8601 local with offset, to the second; `level` `info`, `warn` or
  `error`; `mac` the name (`hub` for the hub), its label in brackets when it has one. Messages have no control character (ASCII, C1, bidirectional: `txt_strip`), are cut
  to 1000 characters, and show the app folder as `<root>` and the home folder as `~`.
  - Events: hub started (and whether the page is on) and stopping; a Mac connected (places, cores) or lost (the reason); a job given
    (attempt), done (seconds), failed for good (`error`, the exact reason) or failed on a spoke and back for the hub (`warn`); an
    `after` done or failed; a new run, `run <kind>: n jobs added` or `refused: <why>`, a run ended (done, failed); stop (command
    line or page), pause and resume, priority, page actions queued and their result; page service of a spoke starting, ready,
    down (sampled each beat, as `serve.state`); every trouble the hub prints (`say`, `warn`).
  - Storage: `<state>/logs/events.log` (`~/.spokd/hub/logs/` for the installed hub). Events are put in memory where they happen
    (never a disk wait under `h.mu`) and written by the beat once a second; a reader writes them first. Past 2 MB the file
    becomes `events.log.1` (the previous one is dropped): 4 MB at most on disk. A line cut by a crash is ended at the next start.
    More than 10,000 events in one second: the rest are dropped and a `warn` line says how many.
  - Parameters (each at most once; any other is a 400): `limit` 1..2000 (default 200); `after=<seq>` only newer lines, oldest first;
    `before=<seq>` the newest lines older than it; not both; `level=info|warn|error` that level and above; `mac=<name or label>`
    (a label in any case); `q=<text>` a plain substring of the line as shown (its label included), any case, at most 200 characters.
  - Answer: the first line is `# next_after=<c> prev_before=<c> more=<0|1>`, also as the headers `X-Spokd-Next-After`,
    `X-Spokd-Prev-Before`, `X-Spokd-More`; then an optional `# note: ...` line. `next_after` = the newest seq read (it moves even
    when a filter hides the lines), `prev_before` = the oldest seq read; `more=1` = lines are left in the direction read (stopped by
    the limit, by 1 MB read or by 512 KB of lines). A cursor older than the oldest line kept answers from the oldest kept line, with
    a note; a cursor newer than the newest line (the log was removed) does the same; `before` at or under the oldest line is an
    empty page with a note.
  - Cost: O(page): a binary search on the seq at the start of the lines finds the cursor, then the lines around it are read in
    pieces of 64 KB; never the whole file.
- **`/log.txt?job=<id>`**: the output of the last attempt of that job that the hub ran itself (`~/.spokd/logs/hub/<id>-<att>.log`,
  place.v). `id` is checked as `hub_id_ok` (at most 128 bytes), the file name is made by `place_log_name`: no path from the
  request. 404 when the job is not in the list, or when the hub has no output of it (a job run on a spoke keeps its output on that
  Mac). Same `limit`, `after`, `before`, `q` (`level` and `mac` are a 400); cursors are byte offsets in that output; a second
  comment line names the job, the attempt and its state. While the job runs on the hub, its last line waits for its newline. A
  cursor past the end (a new attempt began) answers from the start with a note. Lines are untrusted program text: control
  characters removed (ASCII, C1, bidirectional), tabs made spaces, cut to 2000 characters, `<root>` and `~` as above.
- The page header has a small "Log" link to `/log.txt`.

## 11. Job list and run times (2026-12-25)

Same security rules as section 7 (GET/HEAD only). Embedded and served besides section 4: `/jobs` (`jobs.html`), `/jobs.js`,
`/down.js`, `/down.css`, `/dist.js`. An unknown or twice-given parameter is a 400 `{"error":""}`.

- `GET /api/jobs?state=done|running|waiting|held|failed&limit=1..500&offset=&q=` (defaults: `done`, 100, 0) ->
  `{"total":n,"offset":n,"jobs":[{"id","kind","mac"|null,"label"|null,"seconds"|null,"finished"|null,"why"|null,"log":bool}]}`.
  Only jobs of the current run, so `total` without `q` equals `run.<state>` of `/api/state`.
  `total` counts the matches before paging. `q`: substring, any case, of id, kind, Mac name, label or why. Order: done and failed
  newest end first, running and held oldest first, waiting in hand-out order. `seconds`: measured run time (done, failed), time so
  far (running), else null. `label` is the Mac's label, else its name. `log`: the hub has an output of the job (`/log.txt?job=`).
  Jobs ended before this version have null `mac`, `seconds`, `finished`.
- `GET /api/runtimes?kind=K[&mac=name or label]` -> `{"kinds":[""],"kind":"","n":n,"samples":[seconds],"last":{"id","mac","label","seconds"}|null}`.
  Good runs only, newest last, 200 at most. Without `kind`: the kind of the newest run (`""` when none). `kinds`: configured kinds
  and kinds with runs. The hub keeps 500 runs per kind in `jobs.json`; they survive a restart and start empty.
