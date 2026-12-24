# PLAN-CANDLES: a local Candlesourcd on a spoke, delivered by Spokd, with the hub as fallback

Status (2026-12-24): code and tests written, not deployed. Author: the Advisor. Executors: the agents in section 7.
- T0 decisions (user): D-1 yes (Candlesourcd `CANDLESOURCD_SERVE_STORED`), D-2 trimmed copy, D-3 settle 1 h, D-4 m2 only (its spoke
  name is `Tanguys-Macbook`), D-5 yes (the copy keeps serving when the hub is lost), D-6 daily; D-7 done by T8.
- Written: T1 (the switch is in the Candlesourcd source), T2 `tools/candles_snapshot.sh`, T3 `candles_copy` in `src/config.v`, T4/T5
  `src/copy.v`, T6 `src/candles.v` (router, wired in `src/relay.v` and `src/spoke.v`), T7 `src/candles_test.v` and a case in
  `src/relay_test.v`, T8 SPOKD.md "Candles on a spoke", ARCHITECTURE.md, README.md.
- Open: no `candles_copy` block in `Backtestd/spokd.json` yet; the running hub and spokes still run the build without it; T9 (hub pilot),
  T10 (shadow night on m2), T11 (parity), T12 (local mode), T13 (drift check) not done.

## 0. Question and bar

The user asked for Candlesourcd on the M2, so it has a minimum way to get candles, with a fallback to another Mac when it has no candle
or no data, and for candles to use Spokd too.

**Bar (keep the feature when all of these hold):**

1. On a spoke with a copy (m2), at least 80 % of the candle requests of a study run (a full `spokd run studies` night) are answered
   locally. The `X-Spokd-Candles` trace in section 3.4 counts them.
2. Every study run on the spoke gives the same result as the same run through the hub: the same `bars_sha256` for every pull, and
   byte-identical `leaderboard/` and `by-symbol/` files for at least 3 studies (same build mode on both machines).
3. In shadow mode (T10), 0 local answers that the rule accepts have candles that differ from the hub's answer to the same request.
4. No provider credential, `.env` or admin token leaves the hub. The spoke's Candlesourcd collects nothing.
5. m1's own Candlesourcd is not touched: same pid, same files, same port.

**Close:** if bar 3 fails with a settle time of 6 h, or if T1 (the Candlesourcd change) is refused. Then the relay stays as it is today.

## 1. Facts checked (read from the code and the running hub, 2026-12-24)

| Fact | Evidence |
|---|---|
| Offline mode (`CANDLESOURCD_OFFLINE=1`) turns off `tv`, `iex`, `binance` and (unless `CANDLESOURCD_SIP=1`) `sip`. A missing `.env` is allowed: no admin token, so admin routes are refused. | `Candlesourcd/src/config/sources.v:72-78` (`env_switches`), `config/iex.v:24`, `config/binance.v:22`, `config/config.v:148,165-169` |
| **BLOCKER:** reads depend on the source flag. `candles_for` sends every request without `source=` to `iex` (stocks) or `binance` (crypto) and answers **409 `source_off`** when that source is off (`source_on` = `Manager.is_on` = `enabled[id]`). So an offline instance answers 409 to every request a study sends, even though the rows are stored. Offline mode alone does NOT serve stored candles. | `Candlesourcd/src/serve/handlers.v:61-68, 93-124`; `sourcectl/sourcectl.v:176-182`; DECISIONS D42/D43 (no fallback by design) |
| The only way to switch `iex`/`binance` on is to start their workers. Binance needs no key, so it would collect from Binance. IEX without keys gives 422 `missing_keys`. So nothing can be configured around the blocker: Candlesourcd must change (T1). | `run.v:59-110`, `sourcectl.v:93-113`, README "Sources" |
| What a study reads: `GET /v1/candles?symbol=&timeframe=1Min&from=&to=&limit=20000` (paged on `truncated`), probes with `limit=1` (`probe_source`, `series_spec`, `november_source`, the last two with `to=now`), `GET /v1/series` (cache tokens, the stock universe), and 1Day reads (`gcx_daily`, `xsc_daily`, `algomatic_daily_marks`, suspended). No `as_of_ms`, no batch, no stream. | `Backtestd/backend/src/adapters/candlesourcd.v:157-226,305-340,551-555`, `series_spec.v:58,109`, `november_source.v:57` |
| iex/binance answers: `{"symbol","timeframe":"1Min","source","adjustment"?,"state":"ready"|"empty","complete_until","truncated","candles":[...],"versions":[[received_ms,origin]...]}`. `complete_until` is the **last stored bar + 60** (a high-water mark), not a statement that there are no holes. `available_from` exists only for TV rows. 1Min only (other timeframes: 422). | `serve/iex.v:8-50`, `serve/binance.v:8-50` |
| Backtestd marks a pull partial when `complete_until < to + 60` and refuses mixed sources across pages. | `adapters/candlesourcd.v:166-203` |
| IEX and Binance rows change after they are written: `update` revisions, and REST repairs (`catch_up`) that add missing minutes after a reconnect or a host sleep. A copy taken during a catch-up would have holes the hub fills later: **the main trap** (a partial answer that looks valid). | README "Alpaca IEX pilot"; `sip/iex.v:164-202`; `sip/binance.v:107-236` |
| Hub database: `data/candlesourcd.db` 2.05 GB (WAL 0.2 MB). Rows: `candles` (TV) 11.3 M, `sip_candles` 8.5 M, `revisions` 5.2 M, **`iex_bars` 0.57 M** (2026-06-12 to 2026-12-23), **`binance_bars` 0.50 M** (2026-11-04 to now), `series` 602. No table or column holds a token, cookie or key (schema in `src/store/*.v`). Hub disk: 156 GB free. | `ls -la`, read-only `sqlite3` counts (`mode=ro`), `grep CREATE TABLE` |
| Hub sources now: `tv` off, `sip` off, `iex` on/running, `binance` on/running; `/v1/iex/status` and `/v1/binance/status` give `state`, `history_ok`, `last_received_ms`. `/v1/health` gives `status`, `sleep.last_ts`, `integrity`. There is no `/v1/version` route. | `curl 127.0.0.1:8120/v1/sources`, `/v1/health`, `/v1/iex/status` |
| A read-only database makes Candlesourcd report `down` (`writer.readonly`): the spoke copy must be a private, writable file. The binary links only `libSystem` (5 MB), so it runs on a spoke with no V. Config: `--config path`, `.env` next to the config (absent = no secrets), `port`, `extra_ports` (the default config also binds **8103**), `data_dir`, `readers` (32), `cache_mb` (128; footprint 13 MB idle, 200-425 MB under heavy load, README "Memory"). | `store/store.v:47-51`, `otool -L`, `config/config.v`, `config.toml` |
| Consistent snapshot: `/usr/bin/sqlite3` is 3.54.0. `VACUUM INTO` runs in ONE read transaction (a consistent picture of the WAL database) and works on a read-only connection; `.backup` restarts whenever the live writer commits (every minute), so it is not used. A long read only delays the WAL checkpoint while it runs. | SQLite docs (VACUUM INTO, backup API); README "Monitoring" (`wal_bytes`) |
| Spokd today: the spoke port 18122 is a raw byte relay to the hub's 8120 (`relay_candles`), nothing is parsed. Files travel by sha256 in 1 MB pieces into a temporary folder and are installed only when all are complete (`files_install`). `serve` keeps one program running per spoke and stops it when the hub link ends. The hub's own places get `candles_to` directly (unchanged by this plan). `hub_pieces` already takes a root, so a second root is cheap. | `Spokd/src/relay.v`, `files.v`, `serve.v`, `hub.v:751-758,1112-1123`, `config.v` |
| `spokd.json` (Backtestd): `places {hub: 6, m1: 6}`, every kind and `serve` use `CANDLESOURCD_URL=http://127.0.0.1:18122`. m2 is not listed (it gets one place per core). | `Backtestd/spokd.json` |

## 2. Design

```
hub (m5)                                                     spoke with a copy (m2)
--------                                                     ----------------------
Candlesourcd :8120 (live, untouched)                         Backtestd job / serve  --CANDLESOURCD_URL--> 127.0.0.1:18122
   | read-only VACUUM INTO, after the US close                                                               |
   v                                                         Spokd candle router (src/candles.v)  <----------+
~/.spokd/candles-hub/snap/<id>/  (db, manifest, binary,          | 1. eligible and settled?  --no-->  relay bytes to the hub (today's path)
   config without secrets)                                       | 2. ask local 127.0.0.1:18124
   | Spokd "copy" link (files by sha, 1 MB pieces)               | 3. coverage rule on the answer head --fail--> hub
   +-------------------------------------------------------->   | 4. pass: answer from local (header X-Spokd-Candles: local <id>)
                                                             Candlesourcd :18124, offline, serve-stored, no .env, own data dir
```

1. **Candlesourcd learns a "serve stored" read mode (T1, in the Candlesourcd repo, needs the user's OK).** New switch
   `CANDLESOURCD_SERVE_STORED=1`, accepted only with `CANDLESOURCD_OFFLINE=1`: `source_on` answers true for `iex` and `binance` when
   reading (no worker starts, `/v1/sources` still shows them `off`, `running:false`), the routing of D42/D43 is unchanged. Without the
   switch, behaviour is exactly as today (409). Recorded as a new decision (D45). The meaning of plain `CANDLESOURCD_OFFLINE=1` does not
   change, so test instances and m1 behave as before.
2. **The hub makes a snapshot (T2, shell).** `Spokd/tools/candles_snapshot.sh`, run by Spokd on the hub once a day at 05:15 ICT (after the
   US close at 04:00 ICT and the 04:10 summaries; outside 21:00-04:10 ICT, as SYNC.md asks for heavy reads), and only when the gate passes:
   `/v1/health` `status=ok`, `integrity.status=ok`, `sleep.last_ts` null or older than 2 h, and `iex` and `binance` both
   `state=subscribed`, `history_ok=true`. Otherwise it keeps the previous snapshot and logs why. Steps: `VACUUM INTO` through
   `sqlite3 'file:<db>?mode=ro'` into `~/.spokd/candles-hub/tmp/`, `cut` = the hub time just before the read starts; optional trim (section
   6, decision D-2) on the copy; `PRAGMA quick_check` and `PRAGMA integrity_check` on the copy; the manifest (3.2) from the copy; a copy of
   `Candlesourcd/bin/candlesourcd` and `data/us_sessions.json`; a generated `config.toml` (3.3); then an atomic rename to
   `snap/<id>/` (id = first 16 hex of the database sha256). Keeps the last 2 snapshots. It never writes inside `Candlesourcd/`.
3. **Spokd delivers it (T3-T5, V).** New top-level `candles_copy` in `spokd.json` and a new connection kind `copy` (like `serve`). The hub
   sends `copy {id, manifest, needs}` to the listed spokes only; the spoke fetches the missing files into `~/.spokd/candles/incoming/<id>/`
   (files by sha, all or nothing), then clones the database with `cp -c` (APFS clone: no extra space, the received file stays pristine
   so its sha stays valid) into `~/.spokd/candles/run/<id>/data/`, starts the new Candlesourcd on the local port with a clean
   environment (3.3), waits for `/v1/health` `status=ok`, makes it the active copy, then stops the previous one and deletes its folders.
   During the swap the router sends everything to the hub. If the hub link drops, the local Candlesourcd keeps running (it holds no
   secret and only serves settled data): this is the "minimum way to get candles" the user asked for. Default chosen by the Advisor, see D-5.
4. **The router decides per request (T6, V).** Section 3. A request goes to the hub unless the rule passes. It never mixes local and hub rows
   in one answer. Paging works: each page is a separate request decided on its own; for settled ranges both sides hold the same rows.
5. **Shadow first (T10).** `candles_copy.mode = "shadow"`: the router always answers from the hub, and for each request the rule accepts it
   also asks local and compares the `candles` arrays (and `source`, `truncated`); it logs one line per request (`shadow same|diff|skip`).
   `mode = "local"` only after the bar-3 check passes.

Not in scope: m1 (it has its own Candlesourcd and 8 GB shared with Executd; a copy there is D-4); batch requests; `as_of_ms`; 1Day/VIX
(suspended); syncing tables between machines (SYNC.md/D41 stays the route for m5 and m1 TV data).

## 3. The exact coverage rule and where it lives

### 3.1 Where

One function in `Spokd/src/candles.v`: `candles_decide(req CandleReq, head LocalHead, man Manifest) Decision` (pure, no I/O), plus
`candles_eligible(req, man, now)` for the checks that need no local request. Unit tests: `Spokd/src/candles_test.v`, one case per
condition. Nothing about coverage goes into Backtestd or Candlesourcd. The manifest is the only input from the hub.

### 3.2 Manifest (`snap/<id>/manifest.json`, written by T2, read by the router)

```
{ "id": "<16 hex>", "db_sha256": "...", "db_bytes": N, "binary_sha256": "...", "schema_version": 1,
  "cut": <epoch s, hub clock, just before VACUUM INTO>, "settle_s": 3600, "settled_until": cut - settle_s,
  "gate": {"health":"ok","integrity":"ok","iex":"subscribed/history_ok","binance":"subscribed/history_ok","last_sleep_ts":...},
  "trimmed": true|false,
  "series": { "NASDAQ:AAPL": {"source":"iex","first_ts":...,"last_ts":...,"count":...},
              "BINANCE:BTCUSDT": {"source":"binance", ...}, ... },      // 1Min only, from the copy
  "days": { "NASDAQ:AAPL": [["2026-12-22", count, sum_ts, sum_close_1e6], ...] }   // for the drift check (T13)
}
```

`series` is built from the copy: `iex_bars` and `binance_bars` grouped by `series_id`, joined to `series` / `instruments` for the resolved
symbol (the `symbol` field Candlesourcd returns), 1Min series only.

### 3.3 Spoke instance (generated by T2, started by T5)

`config.toml`: `data_dir="data"`, `port=18124`, `extra_ports=[]`, `readers=8`, `cache_mb=32`, `memory_soft_limit_mb=128`,
`calendar_file="data/us_sessions.json"`, `foreign_databases=[]`, `[tradingview] enabled=false`, `[alpaca_sip] enabled=false`,
`[alpaca_iex] enabled=false` (its symbols kept for validation), `[binance] enabled=false`. No `.env` file is shipped or created.
Environment, a whitelist (nothing inherited): `HOME`, `PATH=/usr/bin:/bin`, `CANDLESOURCD_OFFLINE=1`, `CANDLESOURCD_SIP=0`,
`CANDLESOURCD_SERVE_STORED=1`. Started as `bin/candlesourcd --config <run dir>/config.toml serve`, own process group, log in
`~/.spokd/logs/<name>/candles.log` plus its own `data/logs/`.

### 3.4 The rule (a request is answered locally only if ALL hold; anything else goes to the hub)

Request checks (before asking local, `candles_eligible`):

- **R1** The router is in `local` mode, has an active copy that started with `/v1/health status=ok`, and no swap is in progress.
- **R2** Method `GET`, path exactly `/v1/candles`, the head fits in 16 KB, no body. Query keys only `symbol`, `timeframe`, `from`, `to`,
  `limit`, `_`; each at most once. (`source`, `as_of_ms` or any other key: hub.)
- **R3** `timeframe=1Min`. `from` and `to` are both present, decimal, `0 <= from <= to`. `limit` absent or 1..20000.
- **R4** `to + 60 <= man.settled_until` (the whole requested range ended at least `settle_s` before the snapshot was taken).

Answer checks (after asking `127.0.0.1:18124`, connect 1 s, total 10 s, body at most 16 MB; `candles_decide` reads only the head of the
JSON, up to `"candles":[`):

- **L1** HTTP 200 and a body that starts with the iex/binance shape (section 1).
- **L2** `source` is `iex` or `binance`, and equals `man.series[symbol].source` for the returned `symbol` (a symbol the copy does not list:
  hub).
- **L3** `state == "ready"`.
- **L4** `complete_until >= to + 60` (the copy holds data through the end of the range).
- **L5** `from >= man.series[symbol].first_ts` (before the first stored minute the hub may have backfilled since the cut).
- **L6** `complete_until <= man.series[symbol].last_ts + 60` (the running instance is the copy of the manifest, not something newer or
  older).

Pass: the local bytes go to the client with `Connection: close` and the header `X-Spokd-Candles: local <id>`. Fail at any point
(including a local error, timeout or oversize): the bytes already read from the client are sent to the hub through a `candles` Link and the
rest is relayed as today; the hub answer gets no header change (the relay stays byte-exact). The router logs one line per request:
`local|hub <first failed check>`, so the hit rate and the reasons are countable.

What the rule guarantees: for a passing request, the hub held exactly these rows when the snapshot was taken, the range had been settled for
`settle_s` with the hub's workers healthy, and the copy covers the range from its first minute to past its end. Missing minutes inside a
passing range are the same missing minutes the hub had (IEX leaves minutes missing when it has no bar); the drift check (T13) proves
nightly that the hub did not fill them later. What it does not guarantee: identical `complete_until` (the copy's high-water mark is older
than the hub's). Backtestd stores it in `Pull` and its disk cache but does not use it in any result once L4 holds (`partial` is false on
both). This is checked by T11.

## 4. Failure cases

| Case | What happens |
|---|---|
| Candlesourcd without T1 (no serve-stored) | Every local answer is 409: L1 fails, all to the hub. T5 refuses to activate a copy whose probe answers 409, and says so. |
| Snapshot during a hub catch-up (woke from sleep, reconnect) | The gate refuses (sleep < 2 h, `history_ok` false, not subscribed, health not ok); the old copy stays. |
| A repair or revision on the hub after the cut, inside a settled range | Residual risk. Settle time covers normal updates; the drift check (T13) compares the previous manifest's `days` with the new copy and logs `drift` per series/day; any drift: raise `settle_s` (D-3) and report. |
| Copying the live file / partial file | Never done: only `VACUUM INTO`; files by sha, installed all or nothing; a cut transfer leaves the active copy as it is. |
| Corrupt copy | `quick_check` + `integrity_check` on the hub before publishing; sha checked on arrival; the spoke instance's own integrity check (60 s after start) failing = router back to hub, logged. |
| Local instance down, slow, crashing | L1 fails or timeout: hub. Spokd restarts it after 5 s (like `serve`). |
| Hub unreachable | Settled ranges are still answered locally; the rest fails as today (connection closed, Backtestd reports the error). |
| Requests near now (probes with `to=now`, the live edge) | R4 fails: hub. |
| `/v1/series`, `/v1/health`, batch, stream, explicit `source=` | R2: hub. The stock universe and the cache tokens always come from the hub. |
| A symbol registered after the cut | Local 404 or not in the manifest: hub. |
| Port conflicts on a spoke (m1 has Candlesourcd on 8120 and 8103) | The copy uses 18124 and `extra_ports=[]`; only Macs listed in `candles_copy.macs` get it (m2). m1 gets nothing: no file, no process, no port. |
| Disk full on the spoke | The transfer fails, the old copy stays, Spokd says why. Needs: section 5. |
| Hub Candlesourcd upgraded with a schema change | The snapshot ships the hub's binary and `schema_version`; T5 refuses a copy whose binary sha or schema differs from its manifest. |
| A secret on the way | No `.env` shipped; the config is generated; the environment is a whitelist; the schema has no secret column; a check (T9) lists every shipped file and every table/column. The spoke instance has no admin token, so admin routes refuse. |
| Clock difference hub/spoke | The rule uses only the hub's `cut` and the request's timestamps; the spoke clock is not used. |

## 5. Cost

- **Transfer:** full copy about 2.0 GB a day (after VACUUM maybe a little less); trimmed copy (iex + binance + registry) estimated
  0.1-0.2 GB (1.07 M rows; T9 measures it). On gigabit about 20 s full; on Wi-Fi 2-5 min full. Spokd hashes the file once (CommonCrypto,
  about 1-2 s per GB) and caches the sha by size + mtime.
- **Hub:** `VACUUM INTO` reads the whole database once a day (pilot time in T9; estimate 20-60 s of disk I/O); the WAL checkpoint waits for
  it. Disk: 2 snapshots x (2.0 or 0.2) GB in `~/.spokd/candles-hub/`.
- **Spoke disk:** peak about 2 copies during a swap (incoming + clone share blocks; the previous copy until the new one is active):
  about 4-4.5 GB full, under 0.5 GB trimmed, plus Candlesourcd logs (at most about 80 MB).
- **Spoke memory:** Candlesourcd with `readers=8`, `cache_mb=32`, soft limit 128 MB: about 15 MB idle, under about 150 MB while jobs read
  (README "Memory" measured 13 MB idle, 200-425 MB at cache 128 MB / 32 readers). Router: one local answer buffered at a time per
  connection, at most 16 MB (a 20000-row page is about 2-4 MB).

## 6. Decisions for the user

- **D-1 Candlesourcd change (blocker).** Allow T1 in the Candlesourcd repo: a new `CANDLESOURCD_SERVE_STORED=1` (only with offline) that
  lets stored iex/binance rows be read with no worker. Alternative: change the meaning of plain offline mode (affects every offline test
  instance; not recommended). Without one of the two, the plan stops at T0.
- **D-2 Full or trimmed copy.** Full copy (2.0 GB, exactly the hub's database) or trimmed copy (the same `VACUUM INTO`, then the TV, SIP,
  revisions, parity and import tables emptied on the copy and vacuumed: estimated under 0.2 GB). Studies read only iex/binance today, and
  TV/SIP are off on the hub. Advisor's recommendation: trimmed.
- **D-3 Settle time.** Default 3600 s with the nightly snapshot at 05:15 ICT (the last US session is then fully local). Raise to 6 h or
  24 h if the drift check ever finds a change.
- **D-4 Which spokes.** m2 only (default). m1 could get a copy on 18124 without touching its own Candlesourcd, but it has 8 GB and runs
  Executd.
- **D-5 Hub lost.** Keep the local copy serving settled ranges when the hub link drops (default chosen by the Advisor), or stop it like
  `serve`.
- **D-6 Refresh.** Once a day after the US close (default), or also after a hub change you name.
- **D-7** This plan changes a principle written in Spokd's SPOKD.md / ARCHITECTURE.md ("Candles stay on the hub"). T8 rewrites it.

## 7. Tasks (DAG)

Every worker prompt follows the orchestrator skill (8 blocks). V workers: Opus, and they read the vlang skill, the V docs and the three
V-MEMORY guides first. V code in Spokd is built and tested with Spokd's own scripts (`Spokd/tools/`), default mode; no `-prod`, no other
flag. No Python anywhere. Other agents edit Spokd and Backtestd: each task names its files, changes only its own hunks, and reads
`git status` first. No task restarts the hub's Candlesourcd or touches m1. Commit after every finished step, explicit paths, never push.

```
T0 (decisions D-1..D-7)
 ├── T1 Candlesourcd serve-stored ─────────────┐
 ├── T2 snapshot script ── T9 hub pilot ───────┤
 └── T3 config ── T4 hub copy link ── T5 spoke copy + local instance ── T6 router ── T7 tests ──┐
                                                                                                ├── T10 shadow on m2 ── T11 parity ── T12 local mode ── T13 drift check nightly
     T8 docs (after T7) ───────────────────────────────────────────────────────────────────────┘
```

| Task | What | Files | Success check | Model |
|---|---|---|---|---|
| T0 | Get D-1..D-7 from the user. | none | answers recorded at the top of this file | lead |
| T1 | `CANDLESOURCD_SERVE_STORED=1` (with offline only): `source_on` true for iex/binance reads, no worker, D45, README line. Owner of the Candlesourcd repo does it, or the user allows it. | `Candlesourcd/src/config/sources.v`, `src/serve/handlers.v` (`source_on`), `src/run.v`, `src/serve/serve_test.v`, `src/config/sources_test.v`, `DECISIONS.md`, `README.md` | `tools/test.sh` green; a fixture instance with offline + serve-stored answers 200 for `AAPL 1Min` and `BTCUSDT 1Min` with stored rows, `/v1/sources` shows iex/binance `running:false`; without the switch: 409 as before; admin route without token refused | Opus (V) |
| T2 | Snapshot script: gate, `VACUUM INTO` read-only, optional trim (D-2), checks, manifest, binary + calendar copy, generated config, atomic publish, keep 2, a `--dry-run` that only prints the gate. Writes only under `~/.spokd/candles-hub/`. | `Spokd/tools/candles_snapshot.sh` (new) | on a fixture db: manifest valid JSON with every field of 3.2; `quick_check` ok; no `.env` in the output; the gate refuses when a status field is wrong (fake URLs) | Sonnet (shell) |
| T3 | `candles_copy` config: `{build, root, macs, port (18124), settle_s (3600), at (05:15), mode ("shadow"/"local"), max_body_mb (16)}`, defaults, checks (port != 8120/8103/candles_port, root absolute, macs known). | `Spokd/src/config.v`, `src/config_test.v` | `config_test.v` covers good, missing and bad values; old `spokd.json` without the field still loads | Opus (V) |
| T4 | Hub side of a `copy` link: run `build` at `at` (or when no snapshot exists), list `snap/<latest>/`, send `copy {id, manifest, needs}` to listed spokes only, answer `want` with `hub_pieces(root, ...)`; re-send when the id changes. | `Spokd/src/copy.v` (new, hub half), `src/hub.v` (one `match` line for `use:"copy"`, beat hook) | `copy_test.v`: an unlisted spoke gets nothing; a file outside the snapshot is refused; a new id is pushed | Opus (V) |
| T5 | Spoke side: receive into `incoming/<id>`, verify, `cp -c` to `run/<id>`, start Candlesourcd with the whitelist environment, health and a probe (`/v1/candles` of one manifest symbol: 200, not 409), activate, stop and delete the previous; restart after 5 s on exit; keep running when the hub link drops (D-5). | `Spokd/src/copy.v` (spoke half), `src/spoke.v` (start/stop hooks), `src/proc.v` if a helper is needed | tests with a fake candlesourcd script: swap keeps the old active until the new probe passes; a bad sha or a 409 probe never activates; environment contains only the whitelist | Opus (V) |
| T6 | Router on `candles_port`: read the request head, `candles_eligible`, local request, `candles_decide`, answer local or pass the read bytes + the rest to the hub Link; shadow mode; one log line per request. | `Spokd/src/candles.v` (new), `src/relay.v` (`relay_candle_conn` calls the router when a copy is configured; byte relay unchanged otherwise) | see T7 | Opus (V) |
| T7 | Tests: one case per check R1-R4, L1-L6 (pass and each single failure goes to hub); local timeout and oversize; a request split over several TCP reads; truncated paging (page 1 local, page 2 local, same rows as the hub fake); hub bytes byte-identical through the router; non-candle paths untouched. | `Spokd/src/candles_test.v` (new), `src/relay_test.v` (added cases only) | Spokd test script green; Haiku re-runs it and reports counts | Opus writes, Haiku checks |
| T8 | Docs: SPOKD.md section "Candles on a spoke", ARCHITECTURE.md ports table (18124) and files table (`candles.v`, `copy.v`), README mind map line; mark this plan's status. | `Spokd/SPOKD.md`, `Spokd/ARCHITECTURE.md`, `Spokd/README.md`, this file | every path and port named exists; Haiku checks against the code | Sonnet |
| T9 | Hub pilot of T2 (after 05:15 ICT, never in a US session, user not developing): time it, sizes full and trimmed, WAL size before/after, manifest content, list of shipped files and of tables/columns (no secret names), Candlesourcd still `ok`. | output under `~/.spokd/candles-hub/` only | report: duration, bytes, `wal_bytes` peak, `health` ok after; no file changed in `Candlesourcd/` except by its own writer | Sonnet runs, Haiku checks |
| T10 | Deploy to m2 in `mode:"shadow"` through `spokd.json` (`candles_copy.macs:["m2"]`) for one `spokd run studies` night. | `Backtestd/spokd.json` (one new block; coordinate with the agents editing it) | log counts: eligible, `shadow same`, `shadow diff` (must be 0), skip reasons; m1 untouched (same Candlesourcd pid, no `~/.spokd/candles` there, visible in `spokd status`) | Sonnet deploys, Haiku checks |
| T11 | Parity on m2: for the stock basket (NVDA, AAPL, TSLA, AMD, MSFT, SPY, QQQ, IWM, SOXL, TQQQ) and crypto basket (BTC, ETH, SOL, XRP, BNB), windows 2w and 6w (and H1 where the copy covers it), compare `bars_sha256` via 18122 local against the hub; then 3 studies `leaderboard-save` on m2 (mode local, forced) and on the hub, same build mode, `diff -r` of `leaderboard/` and `by-symbol/`. | read only; results in the task report | 0 differences; any difference stops the rollout (bar 2) | Haiku (checks), with a Sonnet shell helper if needed |
| T12 | Switch m2 to `mode:"local"`; one night; hit rate from the router log. | `Backtestd/spokd.json` (`mode`) | at least 80 % local of candle requests (bar 1); 0 failed jobs caused by candles | Sonnet, Haiku checks |
| T13 | Drift check in T2: compare the previous manifest's `days` (up to its `settled_until`) with the new copy; log `drift <symbol> <day>`; the router refuses a copy whose drift check found a change on a day it would serve, until the user decides D-3 again. | `Spokd/tools/candles_snapshot.sh`, `Spokd/src/copy.v` (read the drift flag) | fixture test: an inserted minute in an old day is reported; 0 drift for 5 nights in a row | Sonnet (shell), Opus (V part) |

Estimate (work, not waiting): T1 half a day; T2 2 h; T3-T7 1.5-2 days; T8 1 h; T9 30 min at 05:15 ICT; T10-T12 three nights.

## 8. Risks

1. **Silent difference (main risk):** a minute the hub fills or revises after `settled_until` makes a spoke answer differ from the hub with
   no error. Mitigations: the gate, `settle_s`, L4-L6, shadow mode before local, the nightly drift check, and the trace header so any
   result can be traced to `local <id>` or the hub.
2. **The Candlesourcd change (T1)** is in another repo with its own decisions (D42/D43 forbid fallbacks); it must stay a read switch, never
   a routing change. If its owner refuses, the plan closes (bar).
3. **Concurrent edits** in Spokd (`install.v`, `main.v`, `place.v`, `proc.v`, `scan.v` are being changed now) and in `Backtestd/spokd.json`:
   T4-T6 touch `hub.v`, `spoke.v`, `relay.v`; rebase on the current tree and keep hunks small.
4. **The router parses HTTP** in a program whose relay was designed "nothing is parsed". Every non-matching byte stream must keep the old
   path exactly; T7 checks byte identity.
5. **The snapshot read** delays the hub's WAL checkpoint while it runs; measured in T9, run only after the close.
6. **Disk and memory on m2** are not known to the Advisor (no ssh). T10 first reads them from `spokd status` (free memory) and the
   spoke's own report; the full copy needs about 4.5 GB free.
7. **Two build modes:** studies compared in T11 must run in the same mode on both Macs, or float bits differ for reasons that have nothing
   to do with candles.

## Not checked by the Advisor

The m2's disk, RAM and network speed; whether m2 is currently connected as a spoke; the real duration and output size of `VACUUM INTO`
(T9); the exact HTTP behaviour of V's `net.http` client on keep-alive (T7 covers a split head, a second request on one connection goes to
the hub path); whether Candlesourcd's schema migration code touches a copy at start (T5 checks `schema_version`).
