// copy.v: a copy of Candlesourcd on some spokes (PLAN-CANDLES.md section 2 step 3, tasks T4 hub half and T5 spoke half).
// Configuration: the optional top-level "candles_copy" of spokd.json (config.v, CandlesCopy).
// Hub (first half): once a day at `at` (hub local time), or when no snapshot exists and a listed spoke is connected, it runs `build`
// (tools/candles_snapshot.sh), which publishes root/snap/<id>/ and writes the id to root/latest. On each `copy` connection of a
// spoke named in `macs` it lists snap/<latest>/ and sends `copy` {id, manifest, needs}; it sends it again to every such spoke when
// the id of root/latest changes (looked at every beat), and answers `want` with `piece`s of a file of that list only. A spoke that
// is not listed, and the hub's own places, get nothing: the connection is refused at once.
// Spoke (second half): a Mac the hub lists (SpokeCfg.copy_port > 0) keeps a `copy` connection per round, asks for the files it
// lacks into ~/.spokd/candles/incoming/<id>/ (by sha, all or nothing), checks them against the manifest, clones them (cp -c) into
// run/<id>/ and starts that Candlesourcd with a whitelist environment (offline, serve-stored, no .env) beside the active one. Only
// when it answers health and a probe of one manifest series (200, not 409) does it become the active copy; the previous one is
// then stopped and deleted. Ended: started again after 5 s. Hub lost: the copy keeps running (D-5). The router (candles.v, T6)
// asks CopyLocal.active(). Log ~/.spokd/logs/<name>/candles.log.
// Where it is wired: hub.v (talk: use "copy"; beat: copy_tick; lost: the copy Link is closed; spoke_cfg: copy_port), spoke.v
// (Spoke.copy, turn: configure and copy_loop, spoke_run: finish). Tests: src/copy_test.v (hub), src/copy_spoke_test.v (spoke).
module main

import net
import net.urllib
import os
import sync
import time
import x.json2

// While no snapshot exists, a build that failed (or whose gate refused) is tried again after this long, not every beat.
const copy_retry_s = 3600.0

// Name of the build in the logs of the hub: state/logs/candles-build.out and .err.
const copy_build_name = 'candles-build'

// Longest id accepted in root/latest (the snapshot script writes 16 hex digits).
const copy_id_max = 64

// CopySpec is the body of `copy`: the snapshot, the text of its manifest.json and every file of snap/<id>/ with its sha
// (paths relative to the root of the snapshots).
struct CopySpec {
	id       string
	manifest string
	needs    []FileRef
}

// CopyHead is what the hub reads in a manifest: its id (must be the name of its folder) and the time of the cut.
struct CopyHead {
	id  string
	cut i64
}

// HubCopy is what the hub knows of the copy; every field is guarded by Hub.mu.
struct HubCopy {
mut:
	links    map[string]&Link // the `copy` connection of each listed Mac
	id       string           // the snapshot of `body`, '' = none sent yet
	body     string           // the last `copy` sent
	fs       []FileRef        // its files: the only ones a `want` gets
	seen     string           // the id last read in root/latest
	seen_cut i64              // the cut of its manifest (epoch s), 0 = unreadable
	building bool             // a build runs
	looking  bool             // a listing runs
	tried    f64              // when the last build started (hub_now)
	day      string           // the local day (YYYY-MM-DD) of the last daily build started
}

// copy_conn (hub): the `copy` connection of a spoke, until it ends. Refused for a Mac not in candles_copy.macs. A newer connection
// of the same Mac replaces it.
fn (mut h Hub) copy_conn(mut l Link, mac string, own bool) ! {
	cc := h.cfg.candles_copy
	if own || cc.root == '' || mac !in cc.macs {
		return error('no candle copy for ${mac}')
	}
	if !h.live_soon(mac) {
		return error('a copy connection of ${mac} without its live connection')
	}
	mut old := &Link(unsafe { nil })
	h.mu.lock()
	if x := h.copies.links[mac] {
		old = x
	}
	h.copies.links[mac] = l
	h.mu.unlock()
	if !isnil(old) {
		old.close()
	}
	defer {
		h.mu.lock()
		if x := h.copies.links[mac] {
			if x == l {
				h.copies.links.delete(mac)
			}
		}
		h.mu.unlock()
	}
	h.copy_tick()
	if !h.copy_look() { // unchanged: the others have it already, this one not yet
		h.mu.lock()
		body := h.copies.body
		h.mu.unlock()
		if body != '' {
			l.emit(Msg{ ev: 'copy', body: body })!
		}
	}
	for {
		m := l.next(0) or { return }
		if m.ev != 'want' {
			return error('unknown event "${m.ev}" on a copy connection')
		}
		h.copy_want(mut l, m)!
	}
}

// copy_want answers a `want` of a copy connection: only a file of the snapshot last sent is given, from the root of the
// snapshots. Anything else ends the connection.
fn (mut h Hub) copy_want(mut l Link, m Msg) ! {
	path := json2.decode[PlaceWant](m.body)!.path
	mut size := i64(-1)
	h.mu.lock()
	for f in h.copies.fs {
		if f.path == path && f.sha != '' {
			size = f.size
		}
	}
	h.mu.unlock()
	if size < 0 {
		return error('asks for a file outside the snapshot: ${path}')
	}
	hub_pieces(mut l, h.cfg.candles_copy.root, path, size)!
}

// copy_tick (every beat, and for a new connection): starts the build when it is due, and a listing when root/latest names
// another snapshot than the one sent. Both run on a thread of their own: hashing a new database takes seconds. The manifest is
// read once per new id in root/latest, never while mu is held.
fn (mut h Hub) copy_tick() {
	cc := h.cfg.candles_copy
	if cc.root == '' {
		return
	}
	latest := copy_latest_id(cc.root) or { '' }
	h.mu.lock()
	known := h.copies.seen
	h.mu.unlock()
	mut cut := i64(0)
	if latest != '' && latest != known {
		cut = (copy_head(cc.root, latest) or { CopyHead{} }).cut
	}
	h.mu.lock()
	if h.closing {
		h.mu.unlock()
		return
	}
	if latest != known {
		h.copies.seen = latest
		h.copies.seen_cut = cut
	}
	build := !h.copies.building && copy_build_due(cc.at, time.now(), latest != '',
		h.copies.seen_cut, h.copies.tried, h.copies.day, h.copies.links.len > 0, hub_now())
	if build {
		h.copies.building = true
		h.copies.tried = hub_now()
		if latest != '' {
			h.copies.day = time.now().ymmdd()
		}
		h.conns.add(1)
	}
	look := latest != '' && latest != h.copies.id && h.copies.links.len > 0 && !h.copies.looking
	if look {
		h.conns.add(1)
	}
	h.mu.unlock()
	if build {
		spawn h.copy_build()
	}
	if look {
		spawn h.copy_look_bg()
	}
}

// copy_build_due: whether the snapshot is to be made now. No snapshot yet: when a listed spoke waits for one, at most once
// every copy_retry_s. Otherwise once a day, from `at` (local time of `now`), unless the latest snapshot was cut today after `at`
// (a restart of the hub does not make a second one) or a build was already started today.
fn copy_build_due(at string, now time.Time, have bool, cut i64, tried f64, day string, waiting bool, now_s f64) bool {
	if !have {
		return waiting && (tried == 0 || now_s - tried >= copy_retry_s)
	}
	today := now.ymmdd()
	if now.hhmm() < at || day == today {
		return false
	}
	made := time.unix(cut).local()
	return !(made.ymmdd() == today && made.hhmm() >= at)
}

// copy_build runs `build` in the root of the app (one at a time), then lists the new snapshot. A failure, or a gate that
// refuses (exit 3 of the script), is said; the previous snapshot stays.
fn (mut h Hub) copy_build() {
	defer {
		h.mu.lock()
		h.copies.building = false
		h.mu.unlock()
		h.conns.done()
	}
	h.program(copy_build_name, copy_build_cmd(h.cfg.candles_copy)) or {
		h.say('candles copy: ${err.msg()}')
		return
	}
	h.copy_look()
}

// copy_build_cmd is the shell text of the build: `settle_s` of the config is exported as CANDLES_SETTLE_S, which the snapshot
// script writes into the manifest's settled_until (the router's R4); without it the script's default would hold whatever the
// config says. A build command that sets the variable itself still wins (it comes after).
fn copy_build_cmd(cc CandlesCopy) string {
	return 'export CANDLES_SETTLE_S=${cc.settle_s}\n${cc.build}'
}

// copy_look_bg is copy_look on its own thread (started by copy_tick).
fn (mut h Hub) copy_look_bg() {
	defer {
		h.conns.done()
	}
	h.copy_look()
}

// copy_look lists snap/<latest>/ and, when its id differs from the one last sent, sends `copy` to every listed spoke
// connected. Nothing while no spoke is connected or another listing runs. Returns true when it sent.
fn (mut h Hub) copy_look() bool {
	root := h.cfg.candles_copy.root
	h.mu.lock()
	idle := root == '' || h.copies.links.len == 0 || h.closing || h.copies.looking
	if !idle {
		h.copies.looking = true
	}
	h.mu.unlock()
	if idle {
		return false
	}
	defer {
		h.mu.lock()
		h.copies.looking = false
		h.mu.unlock()
	}
	id := copy_latest_id(root) or {
		h.say('candles copy: ${err.msg()}')
		return false
	}
	h.mu.lock()
	same := id == h.copies.id
	h.mu.unlock()
	if same {
		return false
	}
	m, refs := copy_message(root, id) or {
		h.say('candles copy: ${err.msg()}')
		return false
	}
	h.mu.lock()
	h.copies.id = id
	h.copies.body = m.body
	h.copies.fs = refs
	mut links := h.copies.links.values()
	h.mu.unlock()
	eprintln('hub: candles copy ${id}: ${refs.len} files sent to ${links.len} spokes')
	for mut x in links {
		x.emit(m) or {} // a cut one ends its own connection
	}
	return true
}

// copy_message builds the `copy` of snapshot `id`: its manifest (whose id must be `id`) and the list of snap/<id>/ with the
// sha of every file. Returns the message and the list.
fn copy_message(root string, id string) !(Msg, []FileRef) {
	text := os.read_file(os.join_path(root, 'snap', id, 'manifest.json')) or {
		return error('snapshot ${id}: no manifest: ${err.msg()}')
	}
	head := json2.decode[CopyHead](text) or { return error('snapshot ${id}: bad manifest: ${err.msg()}') }
	if head.id != id {
		return error('snapshot ${id}: its manifest says id "${head.id}"')
	}
	refs := files_list(root, ['snap/${id}'])!
	m := Msg{
		ev:   'copy'
		body: json2.encode(CopySpec{
			id:       id
			manifest: text
			needs:    refs
		})
	}
	frame_payload(m) or {
		return error('snapshot ${id}: the manifest and the list of ${refs.len} files do not fit in a message')
	}
	return m, refs
}

// copy_latest_id: the id written in root/latest, checked (lower case hex digits and letters, at most copy_id_max) and
// with its folder snap/<id>/ present.
fn copy_latest_id(root string) !string {
	id := os.read_file(os.join_path(root, 'latest')) or { return error('no snapshot yet') }.trim_space()
	if id == '' || id.len > copy_id_max || !id.bytes().all((it >= `0` && it <= `9`) || (it >= `a` && it <= `z`)) {
		return error('${root}/latest does not hold a snapshot id')
	}
	if !os.is_dir(os.join_path(root, 'snap', id)) {
		return error('${root}/latest names ${id}, which is not in snap/')
	}
	return id
}

// copy_head reads the id and cut of the manifest of snapshot `id`.
fn copy_head(root string, id string) !CopyHead {
	text := os.read_file(os.join_path(root, 'snap', id, 'manifest.json'))!
	return json2.decode[CopyHead](text)!
}

// ---- spoke ----

// Longest wait, in seconds, for a copy just started to answer /v1/health and the probe.
const copy_health_s = 60.0

// Time limit, in seconds, of one request to the local copy (health or probe).
const copy_http_s = 5

// Largest answer of health or the probe read (the probe asks for one candle).
const copy_http_max = 1024 * 1024

// Pause before the copy is started again after it ended by itself (as serve.v).
const copy_restart_s = 5.0

// A snapshot that failed (transfer, check, start or probe) is not tried again before this long, not at every reconnection.
const copy_fail_s = 600.0

// Granularity of the keeper (start, restart, swap).
const copy_tick_ms = 500

// Free disk kept besides the files of a transfer: the copy's own writes and logs.
const copy_disk_margin = i64(512) * 1024 * 1024

// Log of the local Candlesourcd, in the log folder of the spoke (~/.spokd/logs/<name>).
const copy_log = 'candles.log'

// Tools of macOS used without a shell: the APFS clone and the read of the schema version.
const copy_cp = '/bin/cp'
const copy_sqlite = '/usr/bin/sqlite3'

// The only environment of the copy (PLAN-CANDLES.md 3.3): no secret, nothing collected, stored rows served. HOME is added.
const copy_env = ['PATH=/usr/bin:/bin', 'CANDLESOURCD_OFFLINE=1', 'CANDLESOURCD_SIP=0',
	'CANDLESOURCD_SERVE_STORED=1']!

// Files a snapshot must hold (relative to snap/<id>/).
const copy_must = ['manifest.json', 'config.toml', 'bin/candlesourcd', 'data/candlesourcd.db']!

// CopyGet asks the local copy at 127.0.0.1:port for `path`; returns the HTTP status and the body. A function, so tests can
// answer for a fake Candlesourcd.
type CopyGet = fn (port int, path string) !(int, string)

// CopyManifest is what the spoke reads of a manifest (PLAN-CANDLES.md 3.2); the other fields are for the router.
struct CopyManifest {
	id             string
	db_sha256      string
	binary_sha256  string
	schema_version int
	series         map[string]CopySeries
}

// CopySeries is one 1Min series of a manifest.
struct CopySeries {
	source   string
	first_ts i64
	last_ts  i64
	count    i64
}

// CopyActive is what the router (candles.v, T6) needs of the copy that answers now.
pub struct CopyActive {
pub:
	id          string
	port        int
	manifest    string // the text of its manifest.json
	mode        string // "shadow" or "local"
	max_body_mb int
}

// CopyInst is one copy of Candlesourcd on this Mac: its folder run/<id>/, its port and its program.
struct CopyInst {
mut:
	id       string
	dir      string
	port     int
	manifest string
	proc     &Proc = unsafe { nil }
	up       bool // answered health and the probe since it was last started
	started  f64  // place_now of the last start
	next     f64  // not started again before this
}

// CopyLocal is the copy of one spoke. It outlives the rounds: when the hub is lost the copy keeps answering (PLAN-CANDLES.md
// D-5). Folders: ~/.spokd/candles/incoming/<id>/ (received, never changed: its sha stays valid), run/<id>/ (an APFS clone the copy
// writes in), part/ (pieces on their way). Every field after mu is guarded by mu.
@[heap]
struct CopyLocal {
	base string // ~/.spokd/candles
	log  string
	name string
mut:
	get      CopyGet     = copy_http_get
	mu       &sync.Mutex = sync.new_mutex()
	port     int // from the hub (SpokeCfg.copy_port); 0 = this Mac gets no copy
	mode     string
	max_mb   int
	ready    string         // a received and checked snapshot, waiting to be started
	ready_m  string         // its manifest
	failed   map[string]f64 // snapshot -> when it failed (place_now)
	act      CopyInst       // the copy that answers, or is restarted
	swapping bool
	quit     bool
	keeping  bool // the keeper thread runs
	keeper   thread
	said     string
}

// copy_local_new makes the copy of spoke `name`; nothing runs until the hub gives it a port.
fn copy_local_new(name string, logs string) &CopyLocal {
	return &CopyLocal{
		base: os.join_path(os.home_dir(), '.spokd', 'candles')
		log:  os.join_path(logs, copy_log)
		name: name
	}
}

// say prints a trouble of the copy once, as long as it stays the same.
fn (mut c CopyLocal) say(what string) {
	c.mu.lock()
	same := what == c.said
	c.said = what
	c.mu.unlock()
	if !same {
		eprintln('spoke ${c.name}: candles copy: ${what}')
	}
}

// configure takes the copy part of the hub's `config`. A port starts the keeper; port 0 (no longer listed) makes the keeper
// stop the copy and delete its folders.
fn (mut c CopyLocal) configure(cfg SpokeCfg) {
	c.mu.lock()
	c.port = cfg.copy_port
	c.mode = cfg.copy_mode
	c.max_mb = cfg.copy_max_body_mb
	start := cfg.copy_port > 0 && !c.keeping && !c.quit
	if start {
		c.keeping = true
	}
	c.mu.unlock()
	if start {
		c.keeper = spawn c.keep()
	}
}

// active is the copy the router may ask now: started, healthy, probed, no swap in progress, this Mac still listed.
pub fn (mut c CopyLocal) active() ?CopyActive {
	c.mu.lock()
	defer {
		c.mu.unlock()
	}
	if c.port == 0 || c.swapping || !c.act.up || c.act.id == '' {
		return none
	}
	return CopyActive{
		id:          c.act.id
		port:        c.act.port
		manifest:    c.act.manifest
		mode:        c.mode
		max_body_mb: c.max_mb
	}
}

// finish (end of spoke_run): the keeper ends and the copy is stopped, whole group. Its folders stay for the next start.
fn (mut c CopyLocal) finish() {
	c.mu.lock()
	c.quit = true
	keeping := c.keeping
	c.mu.unlock()
	if keeping {
		c.keeper.wait()
	}
	c.mu.lock()
	mut p := c.act.proc
	c.act.proc = unsafe { nil }
	c.act.up = false
	c.mu.unlock()
	if !isnil(p) {
		p.stop()
	}
}

// failed_recently: whether snapshot `id` failed less than copy_fail_s ago.
fn (mut c CopyLocal) failed_recently(id string) bool {
	c.mu.lock()
	defer {
		c.mu.unlock()
	}
	at := c.failed[id] or { return false }
	return place_now() - at < copy_fail_s
}

// fail records that snapshot `id` failed and says why; the active copy, if any, stays.
fn (mut c CopyLocal) fail(id string, why string) {
	c.mu.lock()
	c.failed[id] = place_now()
	if c.ready == id {
		c.ready = ''
		c.ready_m = ''
	}
	c.mu.unlock()
	c.say('snapshot ${id} not used: ${why}')
}

// ---- spoke: receiving a snapshot (one `copy` connection) ----

// CopyRecv is what one copy connection knows; one thread uses it.
struct CopyRecv {
	part string // pieces on their way
mut:
	body    string // the last `copy` heard
	handled bool   // its files were asked for (or it failed)
	id      string
	man     string
	refs    []FileRef          // every file of the snapshot, paths relative to incoming/
	coming  []FileRef          // those that were missing, installed together when the last one is complete
	open    map[string]FileRef // those still to come, by the path the hub knows
	got     map[string]i64
}

// copy_loop (spoke): the copy connection of a round, dialed again 1 s after a cut, until the round is over.
fn (mut s Spoke) copy_loop(round int) {
	for {
		mut l := s.dial('copy', round) or {
			s.hub(round) or { return }
			time.sleep(spoke_retry_ms * time.millisecond)
			continue
		}
		s.copy.session(mut l)
		s.hub(round) or { return }
		time.sleep(spoke_retry_ms * time.millisecond)
	}
}

// session follows one copy connection: `copy` (a snapshot: ask for the files missing here) and `piece`s. An error ends the
// connection; the copy that runs is not touched.
fn (mut c CopyLocal) session(mut l Link) {
	mut r := CopyRecv{
		part: os.join_path(c.base, 'part')
	}
	os.rmdir_all(r.part) or {}
	for {
		m := l.next(1) or {
			if link_idle(err) {
				c.recv_tend(mut r, mut l) or { break }
				continue
			}
			break
		}
		c.recv_on(mut r, mut l, m) or {
			c.say(err.msg())
			break
		}
	}
	l.close()
	os.rmdir_all(r.part) or {}
}

// recv_on treats one message of the hub on a copy connection.
fn (mut c CopyLocal) recv_on(mut r CopyRecv, mut l Link, m Msg) ! {
	match m.ev {
		'copy' {
			if m.body != r.body {
				if r.open.len > 0 {
					return error('a new snapshot while ${r.id} was coming') // its pieces may still be on the way
				}
				r.body = m.body
				r.handled = false
			}
			c.recv_tend(mut r, mut l)!
		}
		'piece' {
			c.recv_piece(mut r, m) or {
				c.fail(r.id, err.msg())
				return err
			}
		}
		else {
			return error('unknown event "${m.ev}" on the copy connection')
		}
	}
}

// recv_tend asks for the files of the last `copy` once, unless that snapshot failed recently (then it waits, connected).
fn (mut c CopyLocal) recv_tend(mut r CopyRecv, mut l Link) ! {
	if r.body == '' || r.handled {
		return
	}
	spec := json2.decode[CopySpec](r.body) or { return error('bad copy: ${err.msg()}') }
	if c.failed_recently(spec.id) {
		return
	}
	r.handled = true
	c.recv_start(mut r, mut l, spec) or {
		if copy_link_ended(err) {
			return err
		}
		r.handled = false // asked again once copy_fail_s has passed
		c.fail(spec.id, err.msg())
	}
}

// copy_link_ended: whether an error is the end of the connection (link.v: "link: closed", "link: write failed"); the rest are
// troubles of a snapshot.
fn copy_link_ended(err IError) bool {
	return err.msg() == '' || err.msg().starts_with('link: ')
}

// recv_start checks the list of a snapshot, keeps what is already in incoming/ and asks for the rest.
fn (mut c CopyLocal) recv_start(mut r CopyRecv, mut l Link, spec CopySpec) ! {
	refs := copy_paths(spec)!
	man := json2.decode[CopyManifest](spec.manifest) or { return error('bad manifest: ${err.msg()}') }
	if man.id != spec.id {
		return error('its manifest says id "${man.id}"')
	}
	incoming := os.join_path(c.base, 'incoming')
	os.mkdir_all(incoming)!
	os.rmdir_all(r.part) or {}
	os.mkdir_all(r.part)!
	missing := files_missing(incoming, refs)
	files_install(r.part, incoming, missing.filter(it.sha == ''))!
	r.id = spec.id
	r.man = spec.manifest
	r.refs = refs
	r.coming = missing.filter(it.sha != '')
	r.open.clear()
	r.got.clear()
	mut need := copy_disk_margin
	for f in r.coming {
		need += f.size
	}
	avail := i64((os.disk_usage(c.base) or { os.DiskUsage{} }).available)
	if r.coming.len > 0 && avail < need {
		return error('${avail / 1048576} MB free on the disk, ${need / 1048576} MB needed')
	}
	for f in r.coming {
		r.open['snap/${f.path}'] = f
		r.got['snap/${f.path}'] = 0
		l.emit(Msg{ ev: 'want', body: json2.encode(PlaceWant{ path: 'snap/${f.path}' }) })!
	}
	if r.coming.len == 0 {
		c.offer(r.id, r.man, r.refs)!
	}
}

// recv_piece stores a piece; when every file is complete they are checked (sha) and installed together, then offered.
fn (mut c CopyLocal) recv_piece(mut r CopyRecv, m Msg) ! {
	pc := json2.decode[PlacePiece](m.body) or { return error('bad piece: ${err.msg()}') }
	f := r.open[pc.path] or { return error('piece of a file not asked for: ${pc.path}') }
	files_receive(r.part, f, pc.offset, m.data)!
	r.got[pc.path] = r.got[pc.path] + m.data.len
	if r.got[pc.path] < f.size {
		return
	}
	r.open.delete(pc.path)
	if r.open.len > 0 {
		return
	}
	files_install(r.part, os.join_path(c.base, 'incoming'), r.coming)!
	c.offer(r.id, r.man, r.refs)!
}

// copy_paths checks the list of a `copy` and gives it relative to incoming/ (snap/<id>/x becomes <id>/x): every path in
// snap/<id>/, no .env anywhere, and the files a copy needs present.
fn copy_paths(spec CopySpec) ![]FileRef {
	id := spec.id
	if id == '' || id.len > copy_id_max || !id.bytes().all((it >= `0` && it <= `9`) || (it >= `a` && it <= `z`)) {
		return error('bad snapshot id "${id}"')
	}
	mut out := []FileRef{cap: spec.needs.len}
	for f in spec.needs {
		if f.path != 'snap/${id}' && !f.path.starts_with('snap/${id}/') {
			return error('a file outside snap/${id}: ${f.path}')
		}
		if f.path.split('/').any(it == '.env' || it == '..') {
			return error('refused file: ${f.path}')
		}
		out << FileRef{f.path.all_after('snap/'), f.sha, f.size, f.mode}
	}
	for want in copy_must {
		if !out.any(it.path == '${id}/${want}' && it.sha != '') {
			return error('no ${want} in the snapshot')
		}
	}
	return out
}

// offer checks a complete snapshot in incoming/<id>/ against its manifest (program and database sha, schema version, a
// config that opens no other port) and hands it to the keeper.
fn (mut c CopyLocal) offer(id string, man_text string, refs []FileRef) ! {
	man := json2.decode[CopyManifest](man_text)!
	dir := os.join_path(c.base, 'incoming', id)
	for want, sha in {
		'bin/candlesourcd':     man.binary_sha256
		'data/candlesourcd.db': man.db_sha256
	} {
		have := refs.filter(it.path == '${id}/${want}')
		if have.len != 1 || have[0].sha != sha {
			return error('${want}: its sha is not the one of the manifest')
		}
	}
	schema := copy_run(copy_sqlite, ['-readonly', os.join_path(dir, 'data', 'candlesourcd.db'),
		'SELECT version FROM schema_version'])!.trim_space()
	if schema != man.schema_version.str() {
		return error('schema version ${schema} in the database, ${man.schema_version} in the manifest')
	}
	copy_config(os.read_file(os.join_path(dir, 'config.toml'))!, 0)!
	if man.series.len == 0 {
		return error('the manifest lists no series')
	}
	c.mu.lock()
	c.ready = id
	c.ready_m = man_text
	c.mu.unlock()
}

// copy_config checks the config.toml of a snapshot (one top-level `port`, `extra_ports = []`) and, for port > 0, gives it
// with that port.
fn copy_config(text string, port int) !string {
	mut lines := text.split('\n')
	mut ports := 0
	mut extra := false
	for i, line in lines {
		t := line.trim_space()
		if t.starts_with('[') {
			break // the rest is the tables of the sources
		}
		key := t.all_before('=').trim_space()
		if key == 'port' {
			ports++
			if port > 0 {
				lines[i] = 'port = ${port}'
			}
		} else if key == 'extra_ports' {
			extra = t.all_after('=').replace(' ', '') == '[]'
			if !extra {
				return error('config.toml opens other ports: ${t}')
			}
		}
	}
	if ports != 1 || !extra {
		return error('config.toml needs one port and extra_ports = []')
	}
	return lines.join('\n')
}

// copy_run runs a tool without a shell and returns what it printed; an error with its message when it fails.
fn copy_run(exe string, args []string) !string {
	mut p := os.new_process(exe)
	p.set_args(args)
	p.set_redirect_stdio()
	p.run()
	out := p.stdout_slurp()
	er := p.stderr_slurp()
	p.wait()
	code := p.code
	p.close()
	if code != 0 {
		return error('${os.base(exe)} failed (${code}): ${er.trim_space()}')
	}
	return out
}

// ---- spoke: the keeper (start, swap, restart) ----

// keep runs until finish: it starts a received snapshot, restarts the copy 5 s after it ended, and drops everything when this
// Mac is no longer listed.
fn (mut c CopyLocal) keep() {
	for {
		c.mu.lock()
		quit := c.quit
		c.mu.unlock()
		if quit {
			return
		}
		c.tend()
		time.sleep(copy_tick_ms * time.millisecond)
	}
}

// tend is one look of the keeper.
fn (mut c CopyLocal) tend() {
	c.mu.lock()
	port := c.port
	ready := c.ready
	man := c.ready_m
	have := c.act.id
	c.mu.unlock()
	if port == 0 {
		if have != '' || ready != '' {
			c.drop()
		}
		return
	}
	if ready != '' && ready != have {
		c.activate(ready, man, port)
		return
	}
	if ready != '' {
		c.mu.lock()
		if c.ready == have {
			c.ready = '' // sent again after a reconnection: it is the one that runs
			c.ready_m = ''
		}
		c.mu.unlock()
	}
	c.watch()
}

// drop stops the copy and deletes every folder of it: this Mac is no longer in candles_copy.macs.
fn (mut c CopyLocal) drop() {
	c.mu.lock()
	mut p := c.act.proc
	c.act = CopyInst{}
	c.ready = ''
	c.ready_m = ''
	c.mu.unlock()
	if !isnil(p) {
		p.stop()
	}
	os.rmdir_all(c.base) or {}
	c.say('this Mac is no longer listed: copy stopped and deleted')
}

// activate starts snapshot `id` beside the active copy (which keeps answering), waits for its health and the probe, then makes
// it the active one and stops and deletes the previous one. On any failure the new one is stopped and deleted, the old stays.
fn (mut c CopyLocal) activate(id string, man string, want int) {
	c.mu.lock()
	c.swapping = true
	old_port := c.act.port
	c.mu.unlock()
	defer {
		c.mu.lock()
		c.swapping = false
		c.mu.unlock()
	}
	mut inst := c.prepare(id, man, want, old_port) or {
		c.fail(id, err.msg())
		return
	}
	c.start(mut inst) or {
		c.fail(id, err.msg())
		os.rmdir_all(inst.dir) or {}
		return
	}
	c.wait_up(mut inst) or {
		mut p := inst.proc
		p.stop()
		os.rmdir_all(inst.dir) or {}
		c.fail(id, err.msg())
		return
	}
	c.mu.lock()
	old := c.act
	c.act = inst
	if c.ready == id {
		c.ready = ''
		c.ready_m = ''
	}
	c.said = ''
	c.mu.unlock()
	if !isnil(old.proc) {
		mut p := old.proc
		p.stop()
	}
	c.sweep(id)
	eprintln('spoke ${c.name}: candles copy ${id} answers on 127.0.0.1:${inst.port}')
}

// prepare clones incoming/<id>/ into run/<id>/ (cp -c: APFS clone, the received files stay as they came) and writes the port
// in its config.toml: `want` unless the active copy or another program holds it, then a free port.
fn (mut c CopyLocal) prepare(id string, man string, want int, busy int) !CopyInst {
	src := os.join_path(c.base, 'incoming', id)
	dir := os.join_path(c.base, 'run', id)
	os.rmdir_all(dir) or {}
	os.mkdir_all(os.join_path(c.base, 'run'))!
	copy_run(copy_cp, ['-c', '-R', src, dir])!
	port := if want != busy && !serve_answers('127.0.0.1:${want}') {
		want
	} else {
		copy_free_port()!
	}
	cfg := os.join_path(dir, 'config.toml')
	text := copy_config(os.read_file(cfg)!, port)!
	os.rm(cfg)! // a clone shares its blocks: write a new file, never into the old one
	os.write_file(cfg, text)!
	return CopyInst{
		id:       id
		dir:      dir
		port:     port
		manifest: man
	}
}

// copy_free_port is a port of 127.0.0.1 nobody listens on now.
fn copy_free_port() !int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := int(l.addr()!.port()!)
	l.close()!
	return port
}

// start runs the copy in its folder with ONLY the environment of copy_env (env -i: nothing of spokd's is inherited), in its
// own process group, output to candles.log.
fn (mut c CopyLocal) start(mut inst CopyInst) ! {
	os.mkdir_all(os.dir(c.log))!
	inst.proc = proc_start(copy_command(inst.dir), inst.dir, map[string]string{}, c.log)!
	inst.started = place_now()
	inst.up = false
}

// copy_command is the shell line that starts the copy of folder `dir`.
fn copy_command(dir string) string {
	env := copy_env.map(copy_quote(it)).join(' ')
	home := copy_quote('HOME=${os.home_dir()}')
	return 'exec /usr/bin/env -i ${home} ${env} ./bin/candlesourcd --config ${copy_quote(os.join_path(dir, 'config.toml'))} serve'
}

// copy_quote puts a word between single quotes for /bin/sh.
fn copy_quote(s string) string {
	return "'" + s.replace("'", "'\\''") + "'"
}

// wait_up waits until the copy answers health and the probe; an error when it ends, refuses, or copy_health_s passes.
fn (mut c CopyLocal) wait_up(mut inst CopyInst) ! {
	mut why := 'no answer'
	for place_now() - inst.started < copy_health_s {
		if serve_ended(inst.proc) {
			mut p := inst.proc
			return error('it ended (exit code ${p.wait()}, log ${c.log})')
		}
		c.mu.lock()
		quit := c.quit
		c.mu.unlock()
		if quit {
			return error('spokd stops')
		}
		c.check(inst.port, inst.manifest) or {
			why = err.msg()
			if err is CopyRefused {
				return err // a Candlesourcd without serve-stored, or another source, never gets better
			}
			time.sleep(copy_tick_ms * time.millisecond)
			continue
		}
		inst.up = true
		return
	}
	return error('not ready after ${copy_health_s} s: ${why}')
}

// watch looks at the active copy: restart 5 s after it ended, mark it up once health and the probe pass, stop it when it does
// not within copy_health_s of a restart.
fn (mut c CopyLocal) watch() {
	c.mu.lock()
	mut a := c.act
	c.mu.unlock()
	if a.id == '' {
		return
	}
	if isnil(a.proc) {
		if place_now() < a.next {
			return
		}
		c.start(mut a) or {
			c.say('cannot start ${a.id}: ${err.msg()}')
			a.next = place_now() + copy_restart_s
		}
		c.put(a)
		return
	}
	if serve_ended(a.proc) {
		mut p := a.proc
		code := p.wait()
		p.stop()
		a.proc = unsafe { nil }
		a.up = false
		a.next = place_now() + copy_restart_s
		c.put(a)
		c.say('copy ${a.id} ended (exit code ${code}, log ${c.log}); started again every ${copy_restart_s} s')
		return
	}
	if a.up {
		return
	}
	c.check(a.port, a.manifest) or {
		if place_now() - a.started >= copy_health_s {
			mut p := a.proc
			p.stop()
			a.proc = unsafe { nil }
			a.next = place_now() + copy_restart_s
			c.put(a)
			c.say('copy ${a.id} not ready after a restart: ${err.msg()}')
		}
		return
	}
	a.up = true
	c.put(a)
}

// put writes back the active copy, unless a swap replaced it meanwhile.
fn (mut c CopyLocal) put(a CopyInst) {
	c.mu.lock()
	if c.act.id == a.id && c.act.dir == a.dir {
		c.act = a
	}
	c.mu.unlock()
}

// CopyRefused is an answer of the copy that waiting cannot change (409 source_off, another source): no retry until the timeout.
struct CopyRefused {
	Error
	why string
}

// msg is the reason of the refusal.
fn (e CopyRefused) msg() string {
	return e.why
}

// check asks the copy at `port` for /v1/health (200, status ok or degraded, integrity not failed) and for one candle of a
// series of its manifest (200 and an iex or binance answer; 409 = a Candlesourcd without serve-stored, PLAN-CANDLES.md T1).
fn (mut c CopyLocal) check(port int, man_text string) ! {
	code, body := c.get(port, '/v1/health')!
	if code != 200 {
		return error('health answers ${code}')
	}
	h := (json2.decode[json2.Any](body) or { return error('health is not JSON') }).as_map()
	status := (h['status'] or { json2.Any('') }).str()
	integ := ((h['integrity'] or { json2.Any(map[string]json2.Any{}) }).as_map()['status'] or {
		json2.Any('')
	}).str()
	if status !in ['ok', 'degraded'] || integ == 'failed' {
		return error('health says ${status}, integrity ${integ}')
	}
	sym, s := copy_probe_series(man_text)!
	path := '/v1/candles?symbol=${urllib.query_escape(sym)}&timeframe=1Min&from=${s.last_ts - 3600}&to=${s.last_ts}&limit=1'
	pcode, pbody := c.get(port, path)!
	if pcode == 409 {
		return CopyRefused{
			why: 'the probe answers 409 (Candlesourcd without serve-stored)'
		}
	}
	if pcode != 200 {
		return error('the probe answers ${pcode}')
	}
	p := (json2.decode[json2.Any](pbody) or { return error('the probe is not JSON') }).as_map()
	src := (p['source'] or { json2.Any('') }).str()
	if src != s.source {
		return CopyRefused{
			why: 'the probe answers source "${src}", the manifest says "${s.source}"'
		}
	}
}

// copy_probe_series is the first series of a manifest (by name), for the probe.
fn copy_probe_series(man_text string) !(string, CopySeries) {
	man := json2.decode[CopyManifest](man_text)!
	mut names := man.series.keys()
	names.sort()
	if names.len == 0 {
		return error('the manifest lists no series')
	}
	return names[0], man.series[names[0]]
}

// copy_http_get asks 127.0.0.1:port for `path` (HTTP/1.0, closed after the answer), at most copy_http_s seconds per read.
fn copy_http_get(port int, path string) !(int, string) {
	mut conn := net.dial_tcp('127.0.0.1:${port}')!
	defer {
		conn.close() or {}
	}
	conn.set_read_timeout(copy_http_s * time.second)
	conn.set_write_timeout(copy_http_s * time.second)
	conn.write_string('GET ${path} HTTP/1.0\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n')!
	mut got := []u8{}
	mut buf := []u8{len: 64 * 1024}
	for got.len < copy_http_max {
		n := conn.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		got << buf[..n]
	}
	text := got.bytestr()
	head := text.all_before('\r\n\r\n')
	parts := head.all_before('\r\n').split(' ')
	if parts.len < 2 || !parts[0].starts_with('HTTP/') {
		return error('no HTTP answer on port ${port}')
	}
	return parts[1].int(), text.all_after('\r\n\r\n')
}

// sweep deletes the folders of every snapshot in run/ and incoming/ but `keep` and the one waiting to start; only names that
// are snapshot ids are touched.
fn (mut c CopyLocal) sweep(keep string) {
	c.mu.lock()
	ready := c.ready
	c.mu.unlock()
	for sub in ['run', 'incoming'] {
		folder := os.join_path(c.base, sub)
		for n in os.ls(folder) or { []string{} } {
			if n == keep || n == ready || n.starts_with('.') || n.len > copy_id_max
				|| !n.bytes().all((it >= `0` && it <= `9`) || (it >= `a` && it <= `z`)) {
				continue
			}
			os.rmdir_all(os.join_path(folder, n)) or {}
		}
	}
}
