// hub.v: the main Mac (PLAN.md, "hub.v"; SPOKD.md sections 2 and 3). It keeps the list of work (jobs.v), gives a job to every
// place that says `ready`, installs the results, and shows what every Mac does.
// Threads: two accept loops (the network, and a private port for the hub's own spoke), one thread per Link that reads it, one
// more per place that gives (so a slow Mac never delays another one, and reading never waits for sending), one for `after`,
// and one beat per second (save, look again for a job to move).
// The hub is also a spoke, named `hub`, in this same program. It connects to the private port with a key made at each
// start: nobody else can be `hub`, so a Mac of the network that takes that name is refused.
// One mutex, `mu`, guards the list and all the records; it is never held during a network, disk or program wait.
// Who gets a job: every ready place is woken when there may be one (and once a second while one waits). balance.v chooses
// (PLAN-BALANCE.md): a free place of the first Mac in `priority` that may take one, by its metrics of `alive` and the peak
// memory the job needed last time; a place that already runs a job holds the next one only when no free place may take
// it. When nothing waits, a job held behind a running one is taken back for a free place whose Mac may take one.
// `spokd run --first` (event `run_first`): its jobs go before every job without it, waiting or held behind a running one.
// Files of `state`: jobs.json (the list and the durations), memo.json (stopped or not, the `after` still to run), logs/, tmp/.
// The program every spoke keeps running for the pages (`serve` of the configuration, its `serve` connections): serve.v.
// A new Mac gets the key with the 6-digit code of `spokd code` (the `code` command of a `user` Link), on the network port: pair.v.
// Tests: src/hub_test.v.
module main

import crypto.rand
import net
import os
import runtime
import sync
import time
import x.json2

// Time between two beats: the list is saved at most that often, and a job that could not be moved is asked for again.
const hub_beat_s = 1

// Nothing heard on a live connection for this long = the Mac is lost (SPOKD.md section 2).
const hub_silence_s = 10

// An `alive` is due this long after the last one. A little under 1 s: the thread wakes with each `alive` of the spoke, about
// every second, and one that comes a moment early must not skip a turn.
const hub_alive_s = 0.9

// Time given to the first message of a connection, `hello`.
const hub_hello_s = 5

// How often an accept loop looks whether the hub is closing.
const hub_accept_ms = 500

// A new Mac opens its connections almost together: a place may be heard before the live connection. It waits this long.
const hub_live_wait_ms = 1000

// The list of needed files is read again when it is older: the program may have been built again during a run.
const hub_needs_s = 1.0

// Messages waiting for the giving thread of a place: more than the files one job can ask for (a list is 64 KB at most).
const hub_todo_max = 1024

// HubStage is where a job given to a place is. loose = the place has dropped it without starting it (released, or it
// cannot start): the message that says which one is on its way. over = the program has ended, its results are coming.
enum HubStage {
	held
	loose
	running
	over
}

// HubGive is one attempt of one job, given to one place.
@[heap]
struct HubGive {
	key string // id|attempt
	mac string
	job Job
mut:
	stage   HubStage
	asked   f64 // time of the `release` sent for it, 0 = none
	results []string
	after   string
	needs   []FileRef
	seconds f64
	peak_mb int                // the peak memory of its program, from `done` (0 = not measured)
	refs    []FileRef          // the files of the results on the spoke
	missing []FileRef          // the ones that differ here
	open    map[string]FileRef // the ones still to receive, by path
	got     map[string]i64     // bytes received of each
}

// HubPlace is the connection of one place of one Mac. results is used by its reading thread only.
@[heap]
struct HubPlace {
	id   int
	mac  string
	own  bool // a place of the hub itself
	tmp  string
	todo chan Msg = chan Msg{cap: hub_todo_max} // to the giving thread: `look`, `want`; an empty event ends it
mut:
	link    &Link = unsafe { nil }
	ready   bool
	closed  bool
	mine    map[string]&HubGive // what it has not finished, by key
	results []&HubGive          // finished programs whose results are still to be installed, in order
}

// HubMac is one Mac that is or was connected.
@[heap]
struct HubMac {
	name   string
	cores  int
	places int
mut:
	link  &Link = unsafe { nil }
	away  string // since when, '' = connected
	last  SpokeAlive
	given f64 // place_now() when a free place of it last got a job, 0 = never (balance.v rule 3: 5 s)
}

// HubAfter is a command to run once results are installed.
struct HubAfter {
	id  string
	cmd string
}

// HubMemo is what must survive a restart and is not in the list.
struct HubMemo {
mut:
	paused bool // stop_work was called: no job is given until the next run_kind
	since  f64  // start of the current run, for the counts of view
	afters []HubAfter
}

// HubNeeds is a list of files with the time it was made.
struct HubNeeds {
	refs []FileRef
	at   f64
}

// HubRun is the body of `run` on a `user` connection.
struct HubRun {
	kind string
	ids  []string
}

// HubAdded is the body of the answer `ok` to `run`.
struct HubAdded {
	added int
}

// HubWhy is the body of `error`.
struct HubWhy {
	why string
}

// Hub is the main Mac. Every field after `mu` is guarded by it.
@[heap]
pub struct Hub {
	cfg    Config
	key    []u8
	state  string
	tick   &sync.Semaphore = sync.new_semaphore() // posted once, by close
	afterq &sync.Semaphore = sync.new_semaphore() // one post per `after` to run, one by close
	conns  &sync.WaitGroup = sync.new_waitgroup()
mut:
	port       int // the real one, when cfg.hub_port is 0
	ps         []string         = ['/bin/ps', '-axo', 'command='] // lists the programs of this Mac; replaced in the tests
	settle_s   f64              = balance_settle_s                // balance.v rule 3 (5 s); shortened in the tests
	pages      &Pages           = &Pages{}
	pages_ln   &net.TcpListener = unsafe { nil }
	pair       &Pairing         = &Pairing{} // the code of `spokd code` (pair.v), guarded by its own mutex
	threads    []thread
	own_stop   chan bool   = chan bool{cap: 1}
	air_stop   chan bool   = chan bool{cap: 1}
	mu         &sync.Mutex = sync.new_mutex()
	closing    bool
	dirty      bool // something to save
	busy       bool // a run_kind is being prepared
	jobs       Jobs
	memo       HubMemo
	macs       map[string]&HubMac
	places     []&HubPlace
	links      map[int]&Link // every connection being served
	used       []&Link       // `page` connections: their life is in relay.v, kept here to close them
	next_id    int
	progs      []&Proc
	dirs       map[string]string   // results folder, by kind|id
	needs      map[string]HubNeeds // by the paths asked
	bad        map[string]string   // `after` that failed: id -> reason
	said       string
	buildmu    &sync.Mutex = sync.new_mutex() // one build at a time: a kind and `serve` may build the same program
	serves     map[string]&Link // the `serve` connection of each Mac (serve.v)
	serve_at   string           // the last body of `serve` sent, '' = none yet
	serve_fs   []FileRef        // its files: the only ones a `want` of a `serve` connection gets
	was_active bool             // jobs were waiting or running at the last beat (note_run_end)
	runs_ended int              // runs that ended since the start: in `serve`, so each end restarts the program of the spokes once
	copies     HubCopy          // the copy of Candlesourcd sent to some spokes (copy.v)
	started    f64              // hub_now() when hub_start ran (web_state.v)
	web        &Web     = unsafe { nil } // the web app, nil when web_port is 0 (web.v)
	hist       &WebHist = unsafe { nil } // its history ring, nil when web_port is 0 (web_state.v)
	paused     map[string]bool // Macs paused from the web app: no new job (balance_macs, may_take_back); memory only
	priority   []string        // the live order of balance_rank: cfg.priority at start, changed from the web app; memory only
	ev         &EvLog = unsafe { nil } // the event log (events.v); nil in a hub record of the tests that was not started
	job_logs   string            // the folder of the outputs of the jobs the hub ran itself (place.v place_log_name)
	serve_seen map[string]string // the page service of each spoke at the last beat (ev_serve_look): starting or ready
}

// hub_now is the time in seconds since 1970: unlike a monotonic clock it keeps its meaning in a saved list.
fn hub_now() f64 {
	return f64(time.now().unix_milli()) / 1000
}

// hub_key names one attempt of one job.
fn hub_key(id string, att int) string {
	return '${id}|${att}'
}

// hub_start opens the ports, loads the list left by the last run and goes on with it, starts the hub's own places, the
// pages and the beacon. state is a folder of the hub, on the same disk as the app. hub_port 0 = any free port;
// pages_port or find_port 0 = no pages, no beacon.
pub fn hub_start(cfg Config, key []u8, state string) !&Hub {
	os.mkdir_all(os.join_path(state, 'logs'))!
	os.rmdir_all(os.join_path(state, 'tmp')) or {} // left by a crash; absent is the normal case
	mut h := &Hub{
		cfg:      cfg
		key:      key
		state:    state
		started:  hub_now()
		priority: cfg.priority.clone()
		ev:       ev_open(os.join_path(state, 'logs'))!
		job_logs: os.join_path(os.home_dir(), '.spokd', 'logs', jobs_hub_name)
	}
	h.load()!
	mut ln := hub_listen('0.0.0.0:${cfg.hub_port}')!
	h.port = ln.addr()!.port()!
	mut own := hub_listen('127.0.0.1:0') or {
		ln.close() or {}
		return err
	}
	h.pages.priority = cfg.priority
	if cfg.pages_port > 0 {
		h.pages_ln = h.pages.serve(cfg.pages_port) or {
			ln.close() or {}
			own.close() or {}
			return error('pages port ${cfg.pages_port}: ${err.msg()}')
		}
		C.fcntl(h.pages_ln.sock.handle, C.F_SETFD, C.FD_CLOEXEC)
	}
	mut web_said := if cfg.web_port > 0 {
		'web page on 127.0.0.1:${cfg.web_port}'
	} else {
		'no web page'
	}
	if cfg.web_port > 0 {
		// a busy port is not fatal: the hub runs without its page (the jobs matter more than the page)
		if w := web_open(cfg.web_port) {
			h.web = w
			h.hist = &WebHist{}
		} else {
			web_said = 'web page off: port ${cfg.web_port}: ${err.msg()}'
			eprintln('hub: ${web_said}')
			h.event('warn', jobs_hub_name, web_said)
		}
	}
	h.event('info', jobs_hub_name, 'hub started, ${cfg.kinds.len} kinds, ${web_said}')
	h.start_threads(mut ln, mut own)!
	return h
}

// hub_listen opens a port that the programs of the jobs do not inherit: one that outlives the hub would keep it busy.
fn hub_listen(addr string) !&net.TcpListener {
	mut ln := net.listen_tcp(.ip, addr) or { return error('port ${addr}: ${err.msg()}') }
	C.fcntl(ln.sock.handle, C.F_SETFD, C.FD_CLOEXEC)
	ln.set_accept_timeout(hub_accept_ms * time.millisecond)
	return ln
}

// start_threads starts everything that lives as long as the hub.
fn (mut h Hub) start_threads(mut ln net.TcpListener, mut own net.TcpListener) ! {
	own_key := rand.bytes(key_size)!
	addr := '127.0.0.1:${own.addr()!.port()!}'
	h.threads << spawn h.accept_loop(mut ln, h.key, false)
	h.threads << spawn h.accept_loop(mut own, own_key, true)
	h.threads << spawn h.beat()
	h.threads << spawn h.after_loop()
	h.threads << spawn spoke_run(jobs_hub_name, fn [addr] () !string {
		return addr
	}, own_key, h.cfg.root, h.own_places(), h.own_stop)
	if h.cfg.find_port > 0 {
		h.threads << spawn beacon_send(h.key, h.port, h.cfg.find_port, h.air_stop)
	}
	h.web_start_threads()
}

// own_places is how many jobs this Mac runs at once; one per core when the configuration does not say.
fn (h &Hub) own_places() int {
	return h.cfg.places[jobs_hub_name] or { runtime.nr_cpus() }
}

// close stops the hub: its programs are stopped, the unfinished jobs go back on the list, and the list is saved. The next
// hub_start continues. An `after` that was running is stopped too and runs again then.
pub fn (mut h Hub) close() {
	h.mu.lock()
	if h.closing {
		h.mu.unlock()
		return
	}
	h.closing = true
	h.event('info', jobs_hub_name, 'hub stopping')
	mut links := h.links.values()
	links << h.used
	procs := h.progs.clone()
	macs := h.macs.keys()
	h.mu.unlock()
	h.own_stop <- true
	h.air_stop <- true
	if !isnil(h.pages_ln) {
		h.pages_ln.close() or {}
	}
	for m in macs {
		h.pages.gone(m)
	}
	for mut l in links {
		l.close()
	}
	place_stop_all(procs)
	h.tick.post()
	h.afterq.post()
	h.threads.wait() // the accept loops end first, so nothing is added to conns below
	h.conns.wait()
	h.save()
	h.event_flush()
}

// is_closing tells whether close was called.
fn (mut h Hub) is_closing() bool {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return h.closing
}

// say prints a trouble, once as long as it stays the same.
fn (mut h Hub) say(what string) {
	h.mu.lock()
	again := h.said == what
	h.said = what
	h.mu.unlock()
	if !again {
		eprintln('hub: ${what}')
		h.event('warn', jobs_hub_name, what)
	}
}

// ---- the saved state ----

// load reads what the last run left; no file is an empty list, an unreadable one is an error.
fn (mut h Hub) load() ! {
	list := os.join_path(h.state, 'jobs.json')
	if os.exists(list) {
		h.jobs = jobs_load(list) or { return error('${list}: ${err.msg()}') }
	}
	memo := os.join_path(h.state, 'memo.json')
	if os.exists(memo) {
		h.memo = json2.decode[HubMemo](os.read_file(memo)!) or { return error('${memo}: ${err.msg()}') }
	}
	for _ in h.memo.afters {
		h.afterq.post()
	}
}

// save writes the list when it has changed. Only the beat calls it, then close, so there is one writer. The memo goes first:
// after a crash between the two an `after` may run twice, it is never forgotten.
fn (mut h Hub) save() {
	h.mu.lock()
	if !h.dirty {
		h.mu.unlock()
		return
	}
	h.dirty = false
	list := Jobs{
		all:   h.jobs.all.clone()
		usual: h.jobs.usual.clone()
		peak:  h.jobs.peak.clone()
		runs:  h.jobs.runs.clone()
	}
	mut memo := h.memo
	memo.afters = h.memo.afters.clone()
	h.mu.unlock()
	hub_write(memo, list, h.state) or {
		h.mu.lock()
		h.dirty = true
		h.mu.unlock()
		h.say('cannot save the list: ${err.msg()}')
	}
}

// hub_write writes the two files, each complete or not at all.
fn hub_write(memo HubMemo, list Jobs, state string) ! {
	path := os.join_path(state, 'memo.json')
	os.write_file(path + '.tmp', json2.encode(memo))!
	os.rename(path + '.tmp', path)!
	list.save(os.join_path(state, 'jobs.json'))!
}

// beat runs once a second until close.
fn (mut h Hub) beat() {
	for !h.tick.timed_wait(hub_beat_s * i64(time.second)) {
		h.wake_waiting()
		h.forget_asks()
		h.look_release()
		h.note_run_end()
		h.serve_look()
		h.copy_tick()
		h.web_sample()
		h.ev_serve_look()
		h.save()
		h.event_flush()
	}
}

// note_run_end counts the end of a run: at the last beat a job was waiting, held or running, and now none is (all done or
// failed). serve_look puts the count in `serve`, so the program of every spoke is restarted once and its loaded candles
// leave memory (PLAN-BALANCE.md "Nothing left after a job"). A stop is no end: its jobs wait for the next run.
fn (mut h Hub) note_run_end() {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	active := h.jobs.all.any(jobs_active(it.state))
	if h.was_active && !active {
		h.runs_ended++
		c := h.web_counts()
		h.event('info', jobs_hub_name, 'run ended: ${c.done} done, ${c.failed} failed')
	}
	h.was_active = active
}

// ---- commands of the user ----

// run_kind builds the program of a kind, lists its jobs (or takes `ids`) and puts them on the list; it also ends a stop.
// Returns how many were added: a job already on the list is not added twice. It refuses while another program that writes
// the same files runs on this Mac.
pub fn (mut h Hub) run_kind(kind string, ids []string) !int {
	return h.run_kind_as(kind, ids, false)
}

// run_kind_as is run_kind; with `first` (`spokd run --first`) the jobs are handed out before every job without it, also the
// ones added by an earlier run (jobs.v jobs_before).
pub fn (mut h Hub) run_kind_as(kind string, ids []string, first bool) !int {
	k := h.cfg.kinds[kind] or {
		return error('unknown kind "${kind}"; known: ${h.cfg.kinds.keys().join(', ')}')
	}
	h.mu.lock()
	taken := h.busy
	h.busy = true
	h.mu.unlock()
	if taken {
		return error('another run is being prepared')
	}
	defer {
		h.mu.lock()
		h.busy = false
		h.mu.unlock()
	}
	todo := h.prepare_run(kind, k, ids) or {
		h.event('warn', jobs_hub_name, 'run ${kind} refused: ${err.msg()}')
		return err
	}
	added := h.add_as(kind, todo, first)!
	h.event('info', jobs_hub_name, 'run ${kind}${if first { ' --first' } else { '' }}: ${added} jobs added (${todo.len} asked)')
	return added
}

// prepare_run does the slow part of run_kind, without the mutex, and returns the ids to add.
fn (mut h Hub) prepare_run(kind string, k Kind, ids []string) ![]string {
	list := os.exec(h.ps)
	if list.exit_code != 0 {
		return error('cannot list the programs of this Mac: ${list.output.trim_space()}')
	}
	if line := hub_foreign(list.output) {
		return error('refused, this program writes the same files: ${line}')
	}
	if k.build != '' {
		h.buildmu.lock()
		h.program('build', k.build) or {
			h.buildmu.unlock()
			return err
		}
		h.buildmu.unlock()
	}
	mut todo := ids.clone()
	if ids.len == 0 {
		if k.list == '' {
			return error('kind "${kind}" has no list: give the ids')
		}
		todo = h.program('list', k.list)!.split_into_lines().map(it.trim_space()).filter(it != '')
	}
	for id in todo {
		if !hub_id_ok(id) {
			return error('"${id}" is not a job: letters, digits, "-", "_" and "." only')
		}
	}
	if k.needs.all(!it.contains('{')) {
		h.needs_of(k.needs) or { return error('needs: ${err.msg()}') } // a missing program is said now, not once per job
	}
	return todo
}

// hub_id_ok accepts the ids that are safe in a command: they are put in it as they are.
fn hub_id_ok(id string) bool {
	return id != '' && id[0] != `-` && id.bytes().all(it.is_alnum() || it in [`-`, `_`, `.`])
}

// hub_foreign looks in a list of commands, one per line, for `farm.sh run` or the nightly `backtestd-lbsave lb-nightly`.
// Its `--dry-run` only lists. The name must be among the first words, so a command that only mentions it does not count.
fn hub_foreign(list string) ?string {
	for line in list.split_into_lines() {
		w := line.fields()
		for i in 0 .. int_min(3, w.len - 1) {
			name := w[i].all_after_last('/')
			if (name == 'farm.sh' && w[i + 1] == 'run')
				|| (name == 'backtestd-lbsave' && w[i + 1] == 'lb-nightly' && '--dry-run' !in w) {
				return line.trim_space()
			}
		}
	}
	return none
}

// add puts the ids on the list and wakes the places. When nothing was left, a new run begins and the counts start at 0.
fn (mut h Hub) add(kind string, ids []string) !int {
	return h.add_as(kind, ids, false)
}

// add_as is add; `first` as in run_kind_as.
fn (mut h Hub) add_as(kind string, ids []string, first bool) !int {
	h.mu.lock()
	if h.closing {
		h.mu.unlock()
		return error('the hub is closing')
	}
	active := h.jobs.all.filter(jobs_active(it.state)).map(it.id)
	if active.len == 0 {
		h.memo.since = hub_now()
		h.bad.clear()
		h.event('info', jobs_hub_name, 'a new run begins')
	}
	mut fresh := map[string]bool{}
	for id in ids {
		if id !in active {
			fresh[id] = true
		}
	}
	h.jobs.add_as(kind, ids, first)
	h.memo.paused = false
	h.dirty = true
	h.mu.unlock()
	h.wake()
	return fresh.len
}

// stop_work stops every program on every Mac. The jobs go back on the list, where they wait for the next run_kind; the
// results that are already travelling are still installed.
pub fn (mut h Hub) stop_work() {
	h.mu.lock()
	h.memo.paused = true
	h.dirty = true
	for mut s in h.places {
		h.give_back(mut s, false)
	}
	mut lives := h.macs.values().filter(it.away == '').map(it.link)
	h.mu.unlock()
	for mut l in lives {
		l.emit(Msg{ ev: 'stop' }) or {}
	}
}

// view is what `spokd status` shows: the counts of the current run, every Mac as it was at its last `alive`, the failures.
pub fn (mut h Hub) view() View {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	mut kinds := []string{}
	mut fails := []ViewFail{}
	mut done, mut left := 0, 0
	for j in h.jobs.all {
		if !jobs_active(j.state) && j.since < h.memo.since {
			continue // an earlier run
		}
		if j.kind !in kinds {
			kinds << j.kind
		}
		match j.state {
			.done { done++ }
			.failed { fails << ViewFail{j.id, jobs_hub_name, j.why} } // the last try is always here
			else { left++ }
		}
	}
	failed := fails.len
	for id, why in h.bad {
		fails << ViewFail{id, jobs_hub_name, 'after: ${why}'}
	}
	mut names := h.macs.keys().filter(it != jobs_hub_name)
	names.sort()
	if jobs_hub_name in h.macs {
		names.prepend(jobs_hub_name)
	}
	mut macs := []ViewMac{}
	for name in names {
		m := h.macs[name] or { continue }
		macs << h.view_mac(m)
	}
	return View{
		kind:   kinds.join(', ')
		done:   done
		failed: failed
		left:   left
		macs:   macs
		fails:  fails
	}
}

// view_mac is one Mac for view. The mutex is held by the caller.
fn (h &Hub) view_mac(m &HubMac) ViewMac {
	return ViewMac{
		name:        m.name
		places:      m.places
		load:        m.last.load
		cores:       m.cores
		mem_free_mb: m.last.mem_free_mb
		gap_s:       m.last.gap_s
		away_since:  m.away
		thermal:     m.last.metrics.thermal
		no_fan:      !m.last.metrics.fan
		pressure:    m.last.metrics.pressure
		held:        h.mac_hold(m.name)
		jobs:        m.last.jobs.map(ViewJob{
			id:      it.id
			seconds: it.seconds
			usual:   h.jobs.usual[it.id]
			line:    it.line
		})
	}
}

// ---- programs of the hub itself: build, list, dir, after ----

// program runs a command of the configuration in the folder of the app and returns what it printed. An exit code other
// than 0 is an error with the last line, of its errors first. What it printed stays in state/logs/<name>.out and .err.
fn (mut h Hub) program(name string, cmd string) !string {
	out := os.join_path(h.state, 'logs', '${name}.out')
	errs := os.join_path(h.state, 'logs', '${name}.err')
	for f in [out, errs] {
		os.write_file(f, '')!
	}
	// the path goes through the environment: nothing to quote. The newline ends a command that finishes with a comment.
	mut p := proc_start('{ ${cmd}\n} 2>"\$SPOKD_ERR"', h.cfg.root, {
		'SPOKD_ERR': errs
	}, out)!
	h.mu.lock()
	h.progs << p
	late := h.closing
	h.mu.unlock()
	if late {
		p.stop()
	}
	code := p.wait()
	h.mu.lock()
	h.progs = h.progs.filter(it != p)
	h.mu.unlock()
	if code != 0 {
		mut line := Proc{
			log: errs
		}.last_line()
		if line == '' {
			line = p.last_line()
		}
		return error('${name}: ${line} (exit code ${code})')
	}
	return os.read_file(out)!
}

// dir_of is the results folder of a job, relative to the root. The command of the configuration is asked once per job.
fn (mut h Hub) dir_of(k Kind, job Job, place int) !string {
	if k.dir == '' {
		return ''
	}
	key := '${job.kind}|${job.id}'
	h.mu.lock()
	known := h.dirs[key]
	h.mu.unlock()
	if known != '' {
		return known
	}
	dir := h.program('dir-${place}', config_fill(k.dir, job.id, ''))!.trim_space()
	if dir == '' || dir.contains('\n') {
		return error('dir: not one folder: "${dir}"')
	}
	h.mu.lock()
	h.dirs[key] = dir
	h.mu.unlock()
	return dir
}

// needs_of lists the files a spoke needs, with their sha; the list is used again during a second.
fn (mut h Hub) needs_of(paths []string) ![]FileRef {
	key := paths.join('\n')
	now := hub_now()
	h.mu.lock()
	old := h.needs[key]
	h.mu.unlock()
	if old.at > 0 && f64_abs(now - old.at) < hub_needs_s {
		return old.refs
	}
	refs := files_list(h.cfg.root, paths)!
	h.mu.lock()
	// the old lists go: with {id} in the paths there is one per job
	for k, v in h.needs.clone() {
		if f64_abs(now - v.at) >= hub_needs_s {
			h.needs.delete(k)
		}
	}
	h.needs[key] = HubNeeds{refs, hub_now()}
	h.mu.unlock()
	return refs
}

// after_loop runs the `after` commands alone and in order. One leaves the list only when it has run.
fn (mut h Hub) after_loop() {
	for {
		h.afterq.wait()
		h.mu.lock()
		if h.closing || h.memo.afters.len == 0 {
			h.mu.unlock()
			return
		}
		a := h.memo.afters[0]
		h.mu.unlock()
		mut why := ''
		h.program('after', a.cmd) or { why = err.msg() }
		h.mu.lock()
		if h.closing && why != '' {
			h.mu.unlock()
			return // stopped by close: it runs again at the next start
		}
		h.memo.afters.delete(0)
		h.dirty = true
		if why != '' {
			h.bad[a.id] = why
			h.event('error', jobs_hub_name, 'after ${a.id} failed: ${why}')
		} else {
			h.event('info', jobs_hub_name, 'after ${a.id} done')
		}
		h.mu.unlock()
	}
}

// ---- connections ----

// accept_loop gives each connection to a thread of its own until close, then closes the port.
fn (mut h Hub) accept_loop(mut ln net.TcpListener, key []u8, own bool) {
	for !h.is_closing() {
		mut c := ln.accept() or {
			if !link_idle(err) {
				h.say('cannot accept a connection: ${err.msg()}')
				time.sleep(100 * time.millisecond) // no descriptor left: no tight loop
			}
			continue
		}
		C.fcntl(c.sock.handle, C.F_SETFD, C.FD_CLOEXEC)
		h.conns.add(1)
		spawn h.serve(mut c, key, own)
	}
	ln.close() or {}
}

// serve is the life of one connection: the proof of the key, `hello`, then what it is for. On the network port a new Mac
// may pair instead (pair.v): it opens with pair_mark where a Link sends its random, and the connection does nothing else.
fn (mut h Hub) serve(mut c net.TcpConn, key []u8, own bool) {
	defer {
		h.conns.done()
	}
	from := c.peer_ip() or { '?' }
	end := link_deadline()
	first := link_first(mut c, end) or {
		c.close() or {}
		h.say('connection from ${from} refused: link: handshake failed: ${err.msg()}')
		return
	}
	if !own && frame_equal(first, pair_mark()) {
		said := pair_listen(mut c, mut h.pair, h.key, end) or { err.msg() }
		c.close() or {}
		h.say('${said} (from ${from})')
		return
	}
	mut l := link_accept_after(mut c, key, first, end) or {
		h.say('connection from ${from} refused: ${err.msg()}')
		return
	}
	h.mu.lock()
	h.next_id++
	id := h.next_id
	h.links[id] = l
	closing := h.closing
	h.mu.unlock()
	mut kept := false
	if !closing {
		kept = h.talk(mut l, id, own, from == '127.0.0.1') or {
			h.say('connection from ${from}: ${err.msg()}')
			false
		}
	}
	h.mu.lock()
	h.links.delete(id)
	h.mu.unlock()
	if !kept {
		l.close()
	}
}

// talk reads `hello` and serves the connection to its end. Returns true when the Link now belongs to the pages.
fn (mut h Hub) talk(mut l Link, id int, own bool, local bool) !bool {
	first := l.next(hub_hello_s)!
	if first.ev != 'hello' {
		return error('"${first.ev}" before hello')
	}
	hello := json2.decode[PlaceHello](first.body) or { return error('bad hello: ${err.msg()}') }
	if hello.use == 'user' {
		if !local {
			return error('commands are accepted on the hub only')
		}
		h.user(mut l)
		return false
	}
	if hello.name == '' || (hello.name == jobs_hub_name) != own {
		return error('a spoke cannot be named "${hello.name}"')
	}
	match hello.use {
		'live' { h.live(mut l, hello, own)! }
		'place' { h.place(mut l, id, hello.name, own)! }
		'page' { return h.offer(l, hello.name) }
		'candles' { h.candles(mut l)! }
		'serve' { h.serve_conn(mut l, hello.name, own)! }
		'copy' { h.copy_conn(mut l, hello.name, own)! }
		else { return error('unknown use "${hello.use}"') }
	}
	return false
}

// candles passes the requests of a spoke to Candlesourcd.
fn (mut h Hub) candles(mut l Link) ! {
	mut c := net.dial_tcp(h.cfg.candles_to) or {
		return error('candles at ${h.cfg.candles_to}: ${err.msg()}')
	}
	C.fcntl(c.sock.handle, C.F_SETFD, C.FD_CLOEXEC)
	relay_pipe(mut c, mut l)
}

// offer keeps a `page` Link ready for the pages, as long as its Mac is connected (the spoke dials again soon).
fn (mut h Hub) offer(l &Link, mac string) bool {
	if !h.live_soon(mac) {
		return false
	}
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	m := h.macs[mac] or { return false }
	if h.closing || m.away != '' {
		return false
	}
	mut used := []&Link{cap: h.used.len + 1}
	for mut x in h.used {
		if !x.is_dead() {
			used << x
		}
	}
	used << l
	h.used = used
	h.pages.offer(mac, l)
	return true
}

// live_soon waits a moment for the live connection of a Mac: the connections of a new Mac are heard in any order.
fn (mut h Hub) live_soon(mac string) bool {
	for _ in 0 .. hub_live_wait_ms / 10 {
		h.mu.lock()
		there := if m := h.macs[mac] { m.away == '' } else { false }
		over := h.closing
		h.mu.unlock()
		if there || over {
			return there && !over
		}
		time.sleep(10 * time.millisecond)
	}
	return false
}

// user serves the command line: `run`, `stop`, and `status`, which is answered by a `view` every second until the end.
fn (mut h Hub) user(mut l Link) {
	mut showing := false
	for {
		if showing {
			l.emit(Msg{ ev: 'view', body: json2.encode(h.view()) }) or { return }
		}
		m := l.next(if showing { 1 } else { 0 }) or {
			if link_idle(err) {
				continue
			}
			return
		}
		mut answer := Msg{
			ev: 'ok'
		}
		match m.ev {
			'status' {
				showing = true
				continue
			}
			'stop' {
				h.event('info', jobs_hub_name, 'stop asked from the command line')
				h.stop_work()
			}
			'code' {
				answer = h.user_code()
			}
			'run', 'run_first' {
				answer = h.user_run(m) or {
					Msg{
						ev:   'error'
						body: json2.encode(HubWhy{err.msg()})
					}
				}
			}
			else {
				answer = Msg{
					ev:   'error'
					body: json2.encode(HubWhy{'unknown command "${m.ev}"'})
				}
			}
		}
		l.emit(answer) or { return }
	}
}

// user_code is `code`: a new 6-digit code for a new Mac (pair.v), `ok` with the code; an earlier code ends.
fn (mut h Hub) user_code() Msg {
	code := h.pair.open() or {
		return Msg{
			ev:   'error'
			body: json2.encode(HubWhy{'no code: ${err.msg()}'})
		}
	}
	h.say('a code is open for a new Mac (${pair_tries} tries)')
	return Msg{
		ev:   'ok'
		body: json2.encode(PairCode{code})
	}
}

// user_run is `run`, or `run_first` (`spokd run --first`: the same body, its jobs go first): `ok` with the number of jobs
// added. A separate event, not a field of the body: a hub that does not know it answers "unknown command" instead of adding
// the jobs without their order, and the body of `run` stays as it was.
fn (mut h Hub) user_run(m Msg) !Msg {
	r := json2.decode[HubRun](m.body)!
	return Msg{
		ev:   'ok'
		body: json2.encode(HubAdded{h.run_kind_as(r.kind, r.ids, m.ev == 'run_first')!})
	}
}

// ---- the live connection of a Mac ----

// live hears a Mac until it is cut or silent for 10 s, and says `alive` every second. This one thread does both: it wakes
// with each message of the spoke, or after a second, so a Mac that no longer reads delays nobody else.
fn (mut h Hub) live(mut l Link, hello PlaceHello, own bool) ! {
	cfg := h.spoke_cfg(hello, own)
	mut m := &HubMac{
		name:   hello.name
		cores:  hello.cores
		places: cfg.places
		link:   l
	}
	h.mu.lock()
	mut old := h.macs[hello.name] or { &HubMac{} }
	h.mu.unlock()
	if old.name != '' {
		h.lost(mut old, 'connected again') // the cut of the old connection was not seen yet
	}
	// before the Mac is known to the other threads: `config` is the first message it hears
	l.emit(Msg{ ev: 'config', body: json2.encode(cfg) })!
	h.mu.lock()
	h.macs[hello.name] = m
	h.mu.unlock()
	eprintln('hub: ${m.name} connected, ${m.places} places')
	h.event('info', m.name, 'connected, ${m.places} places, ${m.cores} cores')
	h.lost(mut m, h.hear(mut l, mut m))
}

// spoke_cfg is what a Mac is told after its `hello`. Its places: the number it asks for, else its entry in the configuration,
// else one per core. The hub itself needs no relay and serves no program. Pages go to a spoke only when the configuration has a
// program to serve (`serve`): without it nothing on the spoke answers at pages_to. The cleanup of the configuration goes to the
// spokes only (cleanup.v).
fn (h &Hub) spoke_cfg(hello PlaceHello, own bool) SpokeCfg {
	places := if hello.places > 0 {
		hello.places
	} else {
		h.cfg.places[hello.name] or { hello.cores }
	}
	if own {
		return SpokeCfg{
			places: places
		}
	}
	serve := h.cfg.serve.run != ''
	cc := h.cfg.candles_copy
	listed := cc.root != '' && hello.name in cc.macs // copy.v: only the listed spokes get a copy
	return SpokeCfg{
		candles_port:     h.cfg.candles_port
		pages_to:         if serve { h.cfg.pages_to } else { '' }
		places:           places
		serve:            serve
		copy_port:        if listed { cc.port } else { 0 }
		copy_mode:        if listed { cc.mode } else { '' }
		copy_max_body_mb: if listed { cc.max_body_mb } else { 0 }
		cleanup:          h.cfg.cleanup
	}
}

// hear is the loop of live; it returns why it ended.
fn (mut h Hub) hear(mut l Link, mut m HubMac) string {
	mut heard := place_now()
	mut sent := 0.0
	for {
		if place_now() - sent >= hub_alive_s {
			l.emit(Msg{ ev: 'alive' }) or { return err.msg() }
			sent = place_now()
		}
		msg := l.next(1) or {
			if !link_idle(err) {
				return if err.msg() == '' { 'closed' } else { err.msg() }
			}
			if place_now() - heard >= hub_silence_s {
				return 'silent for ${hub_silence_s} s'
			}
			continue
		}
		heard = place_now()
		match msg.ev {
			'alive' {
				last := json2.decode[SpokeAlive](msg.body) or { return 'bad alive: ${err.msg()}' }
				h.mu.lock()
				m.last = last
				h.mu.unlock()
			}
			'released' {
				h.released(msg)
			}
			'kept' {} // it has started, or its `job` is still on the way: the beat asks again if it is still held
			else {
				return 'unknown event "${msg.ev}"'
			}
		}
	}
	return ''
}

// lost puts the jobs of a Mac back on the list and closes all its connections. Nothing happens the second time.
fn (mut h Hub) lost(mut m HubMac, why string) {
	h.mu.lock()
	if m.away != '' {
		h.mu.unlock()
		return
	}
	m.away = time.now().hhmm()
	m.last = SpokeAlive{}
	h.jobs.lost(m.name)
	mut links := [m.link]
	if sl := h.serves[m.name] {
		links << sl
	}
	if cl := h.copies.links[m.name] {
		links << cl
	}
	for mut s in h.places {
		if s.mac == m.name {
			s.closed = true
			s.mine.clear()
			links << s.link
		}
	}
	h.dirty = true
	quiet := h.closing
	h.mu.unlock()
	if !quiet {
		eprintln('hub: ${m.name} lost: ${why}')
		h.event('warn', m.name, 'lost: ${why}')
	}
	h.pages.gone(m.name)
	for mut l in links {
		l.close()
	}
	h.wake()
}

// released: the spoke gives back a job it had not started.
fn (mut h Hub) released(m Msg) {
	key := hub_key(m.job, m.att)
	h.mu.lock()
	for mut s in h.places {
		s.mine.delete(key)
	}
	h.jobs.released(m.job, m.att)
	h.dirty = true
	h.mu.unlock()
	h.wake()
}

// ---- giving ----

// busy tells whether a place runs a job, or is about to. The mutex is held by the caller, here and in the three below.
fn (s &HubPlace) busy() bool {
	for _, g in s.mine {
		if g.stage in [.held, .running] {
			return true
		}
	}
	return false
}

// running tells whether a place runs a job: only then does the job it holds wait for something.
fn (s &HubPlace) running() bool {
	for _, g in s.mine {
		if g.stage == .running {
			return true
		}
	}
	return false
}

// waits tells whether a job waits that a place of the hub (own) or of a spoke may take.
fn (h &Hub) waits(own bool) bool {
	return h.jobs.all.any(it.state == .waiting && (own || !it.hub_only))
}

// may_give tells whether the ready place `s` takes the waiting job it would get (PLAN-BALANCE.md, balance.v): a free
// place only when its Mac is the one balance_choose names; a place that runs a job (it holds the next one behind it) only
// when no free place anywhere may take the job and balance_ahead names its Mac. A hub-only job is weighed among the hub
// alone. True when nothing waits for `s`: give then looks for a job to take back. The mutex is held by the caller.
fn (h &Hub) may_give(s &HubPlace) bool {
	job := h.jobs.peek(s.own) or { return true }
	macs := h.balance_macs(job.hub_only)
	need := h.jobs.peak[job.id]
	now := place_now()
	if !s.busy() {
		return (balance_choose(macs, need, h.priority, jobs_hub_name, now) or { return false }) == s.mac
	}
	if _ := balance_choose(macs, need, h.priority, jobs_hub_name, now) {
		return false // a free place takes it
	}
	return (balance_ahead(macs, h.priority, jobs_hub_name) or { return false }) == s.mac
}

// balance_macs is every connected Mac as balance.v sees it, in a stable order (by name); only the hub for a hub-only
// job. A Mac paused from the web app is left out: it gets no new job (web.v web_pause). The mutex is held by the caller.
fn (h &Hub) balance_macs(hub_only bool) []BalanceMac {
	mut names := h.macs.keys()
	names.sort()
	mut out := []BalanceMac{cap: names.len}
	for name in names {
		m := h.macs[name] or { continue }
		if m.away != '' || (hub_only && name != jobs_hub_name) || h.paused[name] {
			continue
		}
		out << h.balance_mac(m)
	}
	return out
}

// balance_mac is one Mac for balance.v: its places (free, or running and ready to hold the next job), the jobs it runs,
// the memory they have yet to grow to (expected peak less what each holds at its last `alive`, never negative; a job held
// behind a running one replaces it and adds nothing), its metrics of the last `alive`. The mutex is held by the caller.
fn (h &Hub) balance_mac(m &HubMac) BalanceMac {
	mut idle, mut ahead, mut busy, mut pending := 0, 0, 0, 0
	for s in h.places {
		if s.mac != m.name || s.closed {
			continue
		}
		runs := s.running()
		for _, g in s.mine {
			if g.stage == .running || (g.stage == .held && !runs) {
				need := balance_need(h.jobs.peak[g.job.id])
				pending += balance_still(need, hub_job_mb(m.last.jobs, g.job.id))
			}
		}
		if s.busy() {
			busy++
			if s.ready {
				ahead++
			}
		} else if s.ready {
			idle++
		}
	}
	return BalanceMac{
		name:         m.name
		metrics:      m.last.metrics
		free_places:  idle
		ahead_places: ahead
		running:      busy
		last_given:   m.given
		pending_mb:   pending
		settle_s:     h.settle_s
	}
}

// hub_job_mb is the memory of the job `id` at the last `alive` of its Mac; 0 when it is not there (not started yet, or an
// older spoke that does not measure it).
fn hub_job_mb(jobs []PlaceJob, id string) int {
	for j in jobs {
		if j.id == id {
			return j.mb
		}
	}
	return 0
}

// mac_hold is why the Mac `name` may not take the job that waits for it now (balance_hold), '' when it may or when nothing
// waits; 'no free place' is left out (the usual state of a busy Mac); 'paused' when paused from the web app. For `spokd
// status`. The mutex is held by the caller.
fn (h &Hub) mac_hold(name string) string {
	if h.paused[name] {
		return 'paused'
	}
	job := h.jobs.peek(name == jobs_hub_name) or { return '' }
	m := h.macs[name] or { return '' }
	if m.away != '' || (job.hub_only && name != jobs_hub_name) {
		return ''
	}
	why := balance_hold(h.balance_mac(m), h.jobs.peak[job.id], place_now())
	return if why == 'no free place' { '' } else { why }
}

// wake makes every ready place look for a job. A place with a full queue looks anyway, once it has served it.
fn (mut h Hub) wake() {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	for s in h.places {
		if s.ready && !s.closed {
			s.todo.try_push(Msg{ ev: 'look' })
		}
	}
}

// wake_waiting wakes the places while a job waits: a hold of balance.v ends with time (the 5 s rule, a cooler or freer
// Mac at its next `alive`), not with an event of the list. Called by the beat, once a second.
fn (mut h Hub) wake_waiting() {
	h.mu.lock()
	waiting := h.waits(true)
	h.mu.unlock()
	if waiting {
		h.wake()
	}
}

// giver sends what a place asks for, files and jobs, until an empty event. It waits on its queue, without polling.
fn (mut h Hub) giver(mut s HubPlace) {
	for {
		m := <-s.todo
		if m.ev == '' {
			return
		}
		if m.ev == 'want' {
			h.send_file(mut s, m) or {
				h.say('${s.mac}: ${err.msg()}')
				s.link.close() // the place starts again: an unanswered `want` would block it for ever
				continue
			}
		}
		h.give(mut s)
	}
}

// give sends the longest waiting job to a ready place; when none waits it looks for one to take back from another place.
fn (mut h Hub) give(mut s HubPlace) {
	for {
		h.mu.lock()
		if !s.ready || s.closed || h.closing || h.memo.paused || !h.may_give(s) {
			h.mu.unlock()
			return
		}
		to_free := !s.busy()
		if to_free {
			if _ := h.back_first(s) {
				// a `--first` job held behind a running one goes before the waiting one: ask for it back instead
				h.mu.unlock()
				h.look_release()
				return
			}
		}
		job := h.jobs.take(s.mac, s.own, hub_now()) or {
			h.mu.unlock()
			h.look_release()
			return
		}
		if to_free {
			// a job beside the running ones: its memory is not visible yet (balance.v rule 3)
			mut mac := h.macs[s.mac] or { &HubMac{} }
			mac.given = place_now()
		}
		s.ready = false
		mut g := &HubGive{
			key: hub_key(job.id, job.att)
			mac: s.mac
			job: job
		}
		s.mine[g.key] = g
		h.dirty = true
		h.event('info', s.mac, 'job ${job.id} given (attempt ${job.att})')
		more := h.waits(true)
		h.mu.unlock()
		if more {
			h.wake() // the places that left this turn to one that ran nothing
		}
		m := h.job_msg(mut g, s) or {
			h.mu.lock()
			s.ready = true // nothing was sent: the place still has room
			h.mu.unlock()
			h.finish(mut s, g, false, err.msg())
			continue
		}
		s.link.emit(m) or { s.link.close() } // its reading thread puts the job back
		return
	}
}

// job_msg makes the message `job`. For the hub itself: no files, they are all there, and Candlesourcd without the relay.
fn (mut h Hub) job_msg(mut g HubGive, s &HubPlace) !Msg {
	k := h.cfg.kinds[g.job.kind] or { return error('unknown kind "${g.job.kind}"') }
	id := g.job.id
	dir := h.dir_of(k, g.job, s.id)!
	g.results = k.results.map(config_fill(it, id, dir))
	g.after = config_fill(k.after, id, dir)
	mut env := map[string]string{}
	for name, v in k.env {
		env[name] = config_fill(v, id, dir)
		if s.own {
			env[name] = env[name].replace('127.0.0.1:${h.cfg.candles_port}', h.cfg.candles_to)
		}
	}
	mut run := config_fill(k.run, id, dir)
	if !s.own {
		g.needs = h.needs_of(k.needs.map(config_fill(it, id, dir))) or {
			return error('needs: ${err.msg()}')
		}
		run = hub_fresh_run(run, g.results, g.needs)!
	}
	m := Msg{
		ev:   'job'
		job:  id
		att:  g.job.att
		body: json2.encode(PlaceJobBody{
			run:     run
			env:     env
			needs:   g.needs
			results: g.results
		})
	}
	frame_payload(m) or { return error('the list of ${g.needs.len} needed files does not fit in a message') }
	return m
}

// hub_fresh_run puts before the command of a job, on a spoke, the removal of its old results: a file of an earlier run that
// this one does not write would be listed as a result, and replace a newer one on the hub. Only on a spoke: the folder of the
// hub is the real one. An error when that would remove more than results; the hub then does the job (finish).
fn hub_fresh_run(run string, results []string, needs []FileRef) !string {
	for r in results {
		// '.' and './' are the whole folder; files_bad_name refuses absolute paths and '..'
		if r.split('/').all(it in ['', '.']) || files_bad_name(r) {
			return error('results: "${r}" is not a path inside the app')
		}
		for f in needs {
			if hub_under(f.path, [r]) {
				return error('results: "${r}" holds ${f.path}, which the job needs')
			}
		}
	}
	if results.len == 0 {
		return run
	}
	// `exit` without a number keeps the one of rm. The command follows on its own line, unchanged.
	return 'rm -rf -- ${results.map(os.quoted_path(it)).join(' ')} || exit\n${run}'
}

// send_file answers a `want` in pieces of 1 MB; only a file that a job of this place needs is given.
fn (mut h Hub) send_file(mut s HubPlace, m Msg) ! {
	path := json2.decode[PlaceWant](m.body)!.path
	h.mu.lock()
	mut size := i64(-1)
	for _, g in s.mine {
		for f in g.needs {
			if f.path == path {
				size = f.size
			}
		}
	}
	over := s.closed
	h.mu.unlock()
	if over {
		return
	}
	if size < 0 {
		return error('asks for a file it does not need: ${path}')
	}
	hub_pieces(mut s.link, h.cfg.root, path, size)!
}

// hub_pieces sends the file `path` of root on l in pieces of 1 MB (event `piece`); an empty file is one empty piece.
fn hub_pieces(mut l Link, root string, path string, size i64) ! {
	mut off := i64(0)
	for {
		data := files_piece(root, path, off, place_piece)!
		if data.len == 0 && off < size {
			return error('${path} became shorter while it was sent')
		}
		l.emit(Msg{ ev: 'piece', body: json2.encode(PlacePiece{path, off}), data: data })!
		off += data.len
		if off >= size {
			return
		}
	}
}

// look_release: for each place that runs nothing and finds nothing to do, asks for one job held behind a running one, on
// any Mac. The spoke decides: it alone knows whether the job has started. Not Jobs.to_release: it does not see which job is
// about to start, nor one held on the same Mac. A place that would get a waiting job without `--first` asks back a
// `--first` one held behind a running one instead (back_first): it goes before every job without the flag.
fn (mut h Hub) look_release() {
	mut asks := []&HubGive{}
	mut links := []&Link{}
	h.mu.lock()
	if !h.closing && !h.memo.paused {
		mut asked := 0
		for s in h.places {
			for _, g in s.mine {
				asked += int(g.stage == .held && g.asked > 0)
			}
		}
		for t in h.places {
			if !t.ready || t.closed || t.busy() {
				continue
			}
			waits := h.waits(t.own)
			if waits && h.back_first(t) == none {
				continue // the waiting job goes to t
			}
			if asked > 0 {
				asked-- // a job is already on its way for this one
				continue
			}
			mut g := h.movable(t.own, waits) or { continue }
			if !h.may_take_back(t, g) {
				continue
			}
			m := h.macs[g.mac] or { continue }
			g.asked = place_now()
			asks << g
			links << m.link
		}
	}
	h.mu.unlock()
	for i, g in asks {
		links[i].emit(Msg{ ev: 'release', job: g.job.id, att: g.job.att }) or {}
	}
}

// may_take_back tells whether the free place t may take back the held job g: a Mac that may not take a job (balance.v:
// heat, pressure, a load above its cores, memory, the 5 s rule) does not take one back either, since that starts one more
// job at once on it; nor does a Mac paused from the web app. The mutex is held by the caller.
fn (h &Hub) may_take_back(t &HubPlace, g &HubGive) bool {
	if h.paused[t.mac] {
		return false
	}
	tm := h.macs[t.mac] or { return true }
	return balance_hold(h.balance_mac(tm), h.jobs.peak[g.job.id], place_now()) == ''
}

// back_first is the `--first` job held behind a running one that the free place t asks back rather than take the waiting
// job it would get now, which has no `--first`; none when the waiting job has it, when nothing waits (look_release then
// takes back any held job), when no such job is held, or when t's Mac may not take it back. The mutex is held by the caller.
fn (h &Hub) back_first(t &HubPlace) ?&HubGive {
	next := h.jobs.peek(t.own) or { return none }
	if next.first {
		return none
	}
	g := h.movable(t.own, true)?
	if !h.may_take_back(t, g) {
		return none
	}
	return g
}

// give_first tells whether the job of g is a `--first` one now: the list says (add_as may have marked it since it was given).
// The mutex is held by the caller.
fn (h &Hub) give_first(g &HubGive) bool {
	i := h.jobs.jobs_holds(g.job.id, g.job.att, false)
	return i >= 0 && h.jobs.all[i].first
}

// movable is the job held behind a running one and not asked for yet that goes first (jobs_before: `--first`, then the
// longest); only a `--first` one when first_only; one for the hub only stays on the hub. The mutex is held by the caller.
fn (h &Hub) movable(own bool, first_only bool) ?&HubGive {
	mut best := &HubGive(unsafe { nil })
	mut best_first := false
	for s in h.places {
		if s.closed || !s.running() {
			continue
		}
		for _, g in s.mine {
			if g.stage != .held || g.asked > 0 || (g.job.hub_only && !own) {
				continue
			}
			first := h.give_first(g)
			if first_only && !first {
				continue
			}
			if isnil(best) || jobs_before(Job{ first: first }, g.job.usual, Job{
				first: best_first
			}, best.job.usual)
			{
				best = g
				best_first = first
			}
		}
	}
	if isnil(best) {
		return none
	}
	return best
}

// forget_asks lets a job that was kept a second ago be asked for again: its `job` had not arrived yet.
fn (mut h Hub) forget_asks() {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	for s in h.places {
		for _, g in s.mine {
			if g.asked > 0 && place_now() - g.asked >= hub_beat_s {
				mut x := unsafe { g }
				x.asked = 0
			}
		}
	}
}

// give_back puts the jobs of a place back on the list, except, unless `all`, the ones whose results are travelling. The
// mutex is held by the caller.
fn (mut h Hub) give_back(mut s HubPlace, all bool) {
	for key in s.mine.keys() {
		g := s.mine[key] or { continue }
		if g.stage == .over && !all {
			continue
		}
		i := h.jobs.jobs_holds(g.job.id, g.job.att, false)
		if i >= 0 {
			h.jobs.jobs_back(i)
			h.dirty = true
		}
		s.mine.delete(key)
	}
}

// ---- the connection of a place ----

// place serves one place until its connection ends; what it had not finished goes back on the list.
fn (mut h Hub) place(mut l Link, id int, mac string, own bool) ! {
	if !h.live_soon(mac) {
		return error('a place of ${mac} without its live connection')
	}
	mut s := &HubPlace{
		id:   id
		mac:  mac
		own:  own
		tmp:  os.join_path(h.state, 'tmp', '${id}')
		link: l
	}
	h.mu.lock()
	h.places << s
	h.mu.unlock()
	giver := spawn h.giver(mut s)
	why := h.read_place(mut s)
	h.mu.lock()
	h.give_back(mut s, true)
	quiet := s.closed || h.closing
	s.closed = true
	h.places = h.places.filter(it != s)
	h.mu.unlock()
	l.close()
	s.todo <- Msg{}
	giver.wait()
	os.rmdir_all(s.tmp) or {} // made only when results came
	h.wake()
	if why != '' && !quiet {
		return error('place of ${mac}: ${why}')
	}
}

// read_place treats the messages of a place until the connection ends; returns why, '' for a plain end.
fn (mut h Hub) read_place(mut s HubPlace) string {
	for {
		// no timeout: a silent Mac is seen on its live connection, and lost() closes this one
		m := s.link.next(0) or { return err.msg() }
		h.on_place(mut s, m) or { return err.msg() }
	}
	return ''
}

// on_place treats one message of a place. A result of an attempt that is no longer this place's is ignored.
fn (mut h Hub) on_place(mut s HubPlace, m Msg) ! {
	match m.ev {
		'ready' {
			h.on_ready(mut s)
		}
		'started' {
			h.on_started(mut s, m)!
		}
		'want' {
			s.todo <- m
		}
		'done' {
			mut g := h.ended(mut s, m) or { return }
			d := json2.decode[PlaceDone](m.body)!
			g.seconds = d.seconds
			g.refs = d.results
			g.peak_mb = d.peak_mb
			s.results << g
			if s.results.len == 1 {
				h.next_results(mut s)
			}
		}
		'failed' {
			mut g := h.ended(mut s, m) or { return }
			d := json2.decode[PlaceFailed](m.body)!
			g.seconds = d.seconds
			h.finish(mut s, g, false, d.why)
		}
		'piece' {
			h.on_piece(mut s, m)!
		}
		else {
			return error('unknown event "${m.ev}"')
		}
	}
}

// on_ready: the place has room. A job still held was dropped by the place; `released` or `failed` will say why.
fn (mut h Hub) on_ready(mut s HubPlace) {
	h.mu.lock()
	s.ready = true
	for _, mut g in s.mine {
		if g.stage == .held {
			g.stage = .loose
		}
	}
	h.mu.unlock()
	s.todo.try_push(Msg{ ev: 'look' })
}

// on_started: the program runs. When the job is no longer this place's (stopped or given back while it was on its way),
// the connection is closed: that stops this program, and only this one.
fn (mut h Hub) on_started(mut s HubPlace, m Msg) ! {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	mut g := s.mine[hub_key(m.job, m.att)] or { return error('${m.job} started but it was taken back') }
	if !h.jobs.started(m.job, m.att, hub_now()) {
		return error('${m.job} started twice')
	}
	g.stage = .running
	h.dirty = true
}

// ended: the program of a job has ended. The place looks for work again when it has nothing else.
fn (mut h Hub) ended(mut s HubPlace, m Msg) ?&HubGive {
	h.mu.lock()
	mut g := s.mine[hub_key(m.job, m.att)] or {
		h.mu.unlock()
		return none
	}
	if g.stage == .over {
		h.mu.unlock()
		return none
	}
	g.stage = .over
	h.mu.unlock()
	s.todo.try_push(Msg{ ev: 'look' })
	return g
}

// finish records the end of a job, once its results are installed. A bad one on a spoke goes back on the list for the
// hub, which is told once with its reason; without places of its own the hub cannot try again.
fn (mut h Hub) finish(mut s HubPlace, g &HubGive, ok bool, why string) {
	h.mu.lock()
	s.mine.delete(g.key)
	last := s.own || h.own_places() == 0
	counted := h.jobs.finished(g.job.id, g.job.att, ok, why, g.seconds, last)
	if counted {
		h.jobs.note_end(g.job.id, g.job.mac, g.seconds, hub_now())
	}
	if counted && ok {
		h.jobs.note_peak(g.job.id, g.peak_mb)
	}
	if counted && ok && g.after != '' {
		h.memo.afters << HubAfter{g.job.id, g.after}
		h.afterq.post()
	}
	h.dirty = true
	h.mu.unlock()
	if counted && !ok {
		eprintln('hub: ${g.job.id} failed on ${g.mac}: ${why}')
	}
	h.ev_finish(g, ok, why, counted)
	h.wake()
}

// ---- results ----

// next_results takes the finished jobs of a place one after the other: it stops at the first whose files must come. So the
// files asked for at one time are those of one job, less than the queues of both sides can hold.
fn (mut h Hub) next_results(mut s HubPlace) {
	for s.results.len > 0 {
		mut g := s.results[0]
		coming := h.fetch(mut s, mut g) or {
			h.finish(mut s, g, false, 'results: ${err.msg()}')
			false
		}
		if coming {
			return
		}
		s.results.delete(0)
	}
}

// fetch asks for the result files that differ here; true = they are on their way. None: the job is finished at once.
fn (mut h Hub) fetch(mut s HubPlace, mut g HubGive) !bool {
	if !s.own {
		for f in g.refs {
			if !hub_under(f.path, g.results) {
				return error('${f.path} is not a result of this job')
			}
		}
		g.missing = files_missing(h.cfg.root, g.refs)
	}
	for f in g.missing {
		if f.sha != '' {
			g.open[f.path] = f
		}
	}
	if g.open.len == 0 {
		h.install(mut s, mut g)!
		return false
	}
	for path, _ in g.open {
		s.link.emit(Msg{
			ev:   'want'
			job:  g.job.id
			att:  g.job.att
			body: json2.encode(PlaceWant{path})
		}) or { return true } // cut: the reading loop ends and the job goes back on the list
	}
	return true
}

// hub_under tells whether a path is one of the results asked for, or in one of them.
fn hub_under(path string, results []string) bool {
	p := path.split('/').filter(it != '' && it != '.').join('/')
	return results.any(fn [p] (r string) bool {
		clean := r.split('/').filter(it != '' && it != '.').join('/')
		return clean == '' || p == clean || p.starts_with(clean + '/')
	})
}

// on_piece stores a piece of the results being received. A piece of a job that has been given up is ignored.
fn (mut h Hub) on_piece(mut s HubPlace, m Msg) ! {
	pc := json2.decode[PlacePiece](m.body)!
	if s.results.len == 0 || s.results[0].key != hub_key(m.job, m.att) {
		return
	}
	mut g := s.results[0]
	f := g.open[pc.path] or { return }
	h.store(mut s, mut g, f, pc.offset, m.data) or {
		h.finish(mut s, g, false, 'results: ${err.msg()}')
		g.open.clear()
	}
	if g.open.len == 0 {
		os.rmdir_all(s.tmp) or {}
		s.results.delete(0)
		h.next_results(mut s)
	}
}

// store writes one piece; the last one of the job installs its results.
fn (mut h Hub) store(mut s HubPlace, mut g HubGive, f FileRef, offset i64, data []u8) ! {
	os.mkdir_all(s.tmp)!
	files_receive(s.tmp, f, offset, data)!
	g.got[f.path] = g.got[f.path] + data.len
	if g.got[f.path] < f.size {
		return
	}
	g.open.delete(f.path)
	if g.open.len == 0 {
		h.install(mut s, mut g)!
	}
}

// install checks and installs the results, then finishes the job. Not when the job was given to someone else meanwhile.
fn (mut h Hub) install(mut s HubPlace, mut g HubGive) ! {
	h.mu.lock()
	current := h.jobs.jobs_holds(g.job.id, g.job.att, false) >= 0
	h.mu.unlock()
	if current && !s.own {
		files_install(s.tmp, h.cfg.root, g.missing)!
	}
	h.finish(mut s, g, true, '')
}
