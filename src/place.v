// place.v: the places of one Mac (PLAN.md, "place.v"; SPOKD.md sections 2 and 3). A place is one connection to the hub
// that runs one job at a time and holds the next one in advance, so a job starts the moment the one before ends.
// It does not know whether its Mac is the hub or a spoke. Used by spoke.v; the hub side is hub.v.
// Order of a job in a place (decision of PLAN.md): ask (`ready`) while the current job runs, receive the next job and its
// files, hold it, start it the moment the current one ends, and only then send the results of the finished one.
// The threads of one place, so that asking, sending and running never wait for each other:
//   reader  (the place thread): reads the link, stores pieces, installs finished files, queues `want`.
//   prepare (one per job, short): asks for the files that are missing and are not already asked for by another place.
//   runner: starts the held job at once when the program ends; never writes to the network.
//   sender: the short messages `started`, `ready`, `done`, `failed`, in the order they are queued.
//   shipper: lists the results of a finished job and sends their pieces; a `ready` passes between two pieces.
// Two locks: `mu` guards the state and is never held during a disk, network or program wait; `disk` serialises the
// file work of all places, because files_list and files_missing share one sha cache in the root.
// A job received twice, or an event that is not known, is an error on that connection only: it is closed, its
// program stopped, and the place connects again after 1 s. Same for a cut connection.
// Tests: src/place_test.v (a small fake hub on a free port of 127.0.0.1).
module main

import os
import runtime
import sync
import time
import x.json2

// Pause before a place connects again, after a cut or a failed dial (contract: every 1 s).
const place_retry_ms = 1000

// Granularity of every wait that must notice quit.
const place_tick_ms = 20

// How often a place waiting for a file asked by another place looks again (no network, no disk wait).
const place_poll_ms = 2

// Size of a piece of a result, the one of files_piece.
const place_piece = 1024 * 1024

// Errors kept for the tests: they are all printed, only the last ones stay in memory.
const place_errs_max = 32

// Gaps kept for gap(): enough for a long run, bounded in memory.

const place_gaps_max = 4096

// PlaceJobBody is the body of event `job`. dir is relative to the root of the Mac ('' = the root).
struct PlaceJobBody {
	run     string
	dir     string
	env     map[string]string
	needs   []FileRef
	results []string
}

// PlaceHello is the body of event `hello`.
struct PlaceHello {
	use    string
	name   string
	cores  int
	places int // 0 = the hub decides
}

// PlaceWant is the body of `want`: the path (relative to the root) of a file the other side asks for.
struct PlaceWant {
	path string
}

// PlacePiece is the body of `piece`: where in the file the data of the message belongs.
struct PlacePiece {
	path   string
	offset i64
}

// PlaceDone is the body of `done`: the time the program took, the files of the results, and the peak memory of its
// process group (PLAN-BALANCE.md "Memory per job"; 0 = never measured: it ended before the first sample, or an older spoke).
struct PlaceDone {
	seconds f64
	results []FileRef
	peak_mb int
}

// PlaceFailed is the body of `failed`: the time and the reason (the panic or error line, else the last line printed, and
// the exit code).
struct PlaceFailed {
	seconds f64
	why     string
}

// PlaceJob is one running job, for `alive`.
pub struct PlaceJob {
pub:
	id      string
	seconds f64
	line    string
	mb      int // memory of its process group at the last sample (0 = not measured yet, or an older spoke)
}

// PlaceRun is a job in this Mac: fetching its files, held, then running. Fields are guarded by the mutex of Places.
@[heap]
struct PlaceRun {
	id   string
	att  int
	body PlaceJobBody
	quit bool // the sentinel that ends the runner
mut:
	state     int // 0 fetching, 1 held, 2 started
	cancelled bool
	stopped   bool // stopped by stop_jobs
	held_at   f64
	began     f64 // start of the program
	proc      &Proc = unsafe { nil }
	mem_mb    int // memory of its process group at the last sample (sample_memory)
	peak_mb   int // the most seen
}

// PlaceOut is one thing for the shipper thread: kind 'finished' (run, code, seconds, error), 'want' (m), 'quit'.
struct PlaceOut {
	kind    string
	m       Msg // the `want` of the hub
	run     &PlaceRun = unsafe { nil }
	code    int
	seconds f64
	error   string // why the program could not start
}

// PlaceSess is one connection of one place, from the dial to the cut.
@[heap]
struct PlaceSess {
mut:
	p      &Places = unsafe { nil }
	link   &Link   = unsafe { nil }
	id     int
	tmp    string // received files, a folder of its own; removed at the end
	wg     &sync.WaitGroup = sync.new_waitgroup()
	startq chan &PlaceRun  = chan &PlaceRun{cap: 16}
	sendq  chan Msg        = chan Msg{cap: 1024} // to the sender; an empty event ends it
	shipq  chan PlaceOut   = chan PlaceOut{cap: 1024}
	// guarded by the mutex of Places
	busy    bool // a job is being fetched or held: the one slot is taken
	cur     &PlaceRun = unsafe { nil } // the job fetched or held
	running &PlaceRun = unsafe { nil }
	ended   bool
	seen    map[string]bool    // id|att of every job received on this connection
	refs    map[string]FileRef // files being received, by path
	got     map[string]i64     // bytes received of each
	claimed []string           // keys path|sha this connection asks for
}

// Places is shared by the places of one Mac, under one mutex. name is told to the hub in `hello`.
@[heap]
pub struct Places {
pub:
	root string
	tmp  string
	logs string
pub mut:
	name    string // told to the hub in `hello`; spoke.v sets it before work
	cleanup &Cleanup = unsafe { nil } // asked for after each job (cleanup.v); nil = none (the hub, a test). Set before work
mut:
	mu       &sync.Mutex = sync.new_mutex()
	disk     &sync.Mutex = sync.new_mutex() // taken before mu, never while mu is held
	places   int
	quitting bool
	sess     []&PlaceSess
	claims   map[string]int // key path|sha -> session id that asks for it
	gaps     []f64
	errs     []string
	next_id  int
	threads  []thread
}

// places_new makes the places of a Mac: root = the folder of the app, tmp = where files arrive, logs = one log per job.
pub fn places_new(root string, tmp string, logs string) &Places {
	return &Places{
		root: root
		tmp:  tmp
		logs: logs
	}
}

// place_now is the monotonic clock in seconds.
fn place_now() f64 {
	return f64(time.sys_mono_now()) / 1e9
}

// place_key is the key of a file in the table of the files being asked for.
fn place_key(f FileRef) string {
	return '${f.path}|${f.sha}'
}

// place_log_name makes a file name of a job id (no '/', no leading dot).
fn place_log_name(id string, att int) string {
	mut s := ''
	for c in id {
		s += if c.is_letter() || c.is_digit() || c in [`-`, `_`] { c.ascii_str() } else { '_' }
	}
	return '${s}-${att}.log'
}

// work starts `places` places and returns. Each one dials with `dial`, works until the connection is cut or an error
// ends it, then dials again every second, until quit.
pub fn (mut p Places) work(dial fn () !&Link, places int) {
	p.places = places
	for _ in 0 .. places {
		p.threads << spawn p.place_loop(dial)
	}
}

// is_quitting tells whether quit was called.
fn (mut p Places) is_quitting() bool {
	p.mu.lock()
	defer {
		p.mu.unlock()
	}
	return p.quitting
}

// nap sleeps `ms` in small steps and returns false as soon as quit was called.
fn (mut p Places) nap(ms int) bool {
	mut left := ms
	for left > 0 {
		if p.is_quitting() {
			return false
		}
		time.sleep(place_tick_ms * time.millisecond)
		left -= place_tick_ms
	}
	return !p.is_quitting()
}

// place_loop is the life of one place: dial, serve, wait 1 s, again.
fn (mut p Places) place_loop(dial fn () !&Link) {
	mut said := '' // the last dial error printed: once, not every second
	for !p.is_quitting() {
		l := dial() or {
			if err.msg() != said {
				said = err.msg()
				eprintln('place: cannot connect: ${said}')
			}
			p.nap(place_retry_ms)
			continue
		}
		said = ''
		mut s := p.session(l)
		s.serve()
		p.nap(place_retry_ms)
	}
}

// session registers a new connection; when quit was already called the link is closed at once.
fn (mut p Places) session(l &Link) &PlaceSess {
	p.mu.lock()
	p.next_id++
	id := p.next_id
	mut s := &PlaceSess{
		p:    p
		link: l
		id:   id
		tmp:  os.join_path(p.tmp, 's${id}')
	}
	p.sess << s
	quitting := p.quitting
	p.mu.unlock()
	if quitting {
		s.link.close()
	}
	return s
}

// fail prints an error that ends a connection; the last ones are kept for the tests.
fn (mut p Places) fail(id int, what string) {
	line := 'place connection ${id}: ${what}'
	eprintln(line)
	p.mu.lock()
	if p.errs.len >= place_errs_max {
		p.errs.delete(0)
	}
	p.errs << line
	p.mu.unlock()
}

// place_errors returns the last errors.
fn (mut p Places) place_errors() []string {
	p.mu.lock()
	defer {
		p.mu.unlock()
	}
	return p.errs.clone()
}

// serve runs the connection: the reader loop here, the runner, sender and shipper in their own threads.
fn (mut s PlaceSess) serve() {
	os.mkdir_all(s.tmp) or {
		s.p.fail(s.id, 'cannot make ${s.tmp}: ${err.msg()}')
		s.link.close()
		s.finish()
		return
	}
	rt := spawn s.runner()
	st := spawn s.sender()
	sh := spawn s.shipper()
	s.read_loop()
	s.end(rt, st, sh)
}

// read_loop sends `hello` and the first `ready`, then handles every message until an error or the end.
fn (mut s PlaceSess) read_loop() {
	hello := json2.encode(PlaceHello{
		use:    'place'
		name:   s.p.name
		cores:  runtime.nr_cpus()
		places: s.p.places
	})
	s.link.emit(Msg{ ev: 'hello', body: hello }) or { return }
	s.link.emit(Msg{ ev: 'ready' }) or { return }
	for {
		// no timeout: a cut, an error elsewhere and quit all close the link, which ends the wait
		m := s.link.next(0) or { return }
		s.handle(m) or {
			s.p.fail(s.id, err.msg())
			return
		}
	}
}

// handle treats one message of the hub: job, piece, want. Anything else is an error.
fn (mut s PlaceSess) handle(m Msg) ! {
	match m.ev {
		'job' { s.on_job(m)! }
		'piece' { s.on_piece(m)! }
		'want' {
			s.shipq <- PlaceOut{
				kind: 'want'
				m:    m
			}
		}
		else { return error('unknown event "${m.ev}"') }
	}
}

// on_job takes a job: one slot only, and never twice the same attempt. The files are asked for by a thread of its own.
fn (mut s PlaceSess) on_job(m Msg) ! {
	body := json2.decode[PlaceJobBody](m.body) or { return error('bad job body of ${m.job}: ${err.msg()}') }
	key := '${m.job}|${m.att}'
	s.p.mu.lock()
	if key in s.seen {
		s.p.mu.unlock()
		return error('job ${m.job} received twice')
	}
	if s.busy {
		s.p.mu.unlock()
		return error('job ${m.job} received while the place has no room')
	}
	s.seen[key] = true
	s.busy = true
	r := &PlaceRun{
		id:   m.job
		att:  m.att
		body: body
	}
	s.cur = r
	s.p.mu.unlock()
	s.wg.add(1)
	spawn s.prepare(r)
}

// on_piece stores a piece of a needed file; the finished file is installed at once (its sha is checked there).
fn (mut s PlaceSess) on_piece(m Msg) ! {
	pc := json2.decode[PlacePiece](m.body) or { return error('bad piece body: ${err.msg()}') }
	s.p.mu.lock()
	f := s.refs[pc.path] or {
		s.p.mu.unlock()
		return error('piece of a file not asked for: ${pc.path}')
	}
	s.p.mu.unlock()
	files_receive(s.tmp, f, pc.offset, m.data)!
	s.p.mu.lock()
	have := (s.got[pc.path] or { i64(0) }) + m.data.len
	s.got[pc.path] = have
	s.p.mu.unlock()
	if have < f.size {
		return
	}
	s.p.disk.lock()
	defer {
		s.p.disk.unlock()
	}
	// installed and unclaimed in one step for the places that look (claim_and_ask)
	files_install(s.tmp, s.p.root, [f])!
	s.p.mu.lock()
	s.refs.delete(pc.path)
	s.got.delete(pc.path)
	s.p.claims.delete(place_key(f))
	s.p.mu.unlock()
}

// prepare gets the files a job needs, then holds the job (puts it where the runner takes it).
// A file another place already asks for is not asked again: this place waits for it, and asks itself if that place fails.
fn (mut s PlaceSess) prepare(r &PlaceRun) {
	defer {
		s.wg.done()
	}
	mut run := unsafe { r }
	for {
		missing := s.claim_and_ask(r.body.needs) or {
			if !s.is_over() {
				s.p.fail(s.id, err.msg())
			}
			s.link.close()
			return
		}
		if missing.len == 0 {
			break
		}
		if !s.wait_for(missing, run) {
			s.drop(run)
			return
		}
	}
	s.p.mu.lock()
	if s.ended || run.cancelled {
		s.p.mu.unlock()
		s.drop(run)
		return
	}
	run.state = 1
	run.held_at = place_now()
	s.p.mu.unlock()
	s.startq <- run
}

// claim_and_ask makes the missing folders, claims the missing files nobody asks for yet and sends a `want` for each.
// It returns the files still to come. Looking and claiming are one step under `disk`, so a file that another place
// installs in between is not asked for again.
fn (mut s PlaceSess) claim_and_ask(needs []FileRef) ![]FileRef {
	mut mine := []FileRef{}
	s.p.disk.lock()
	missing := files_missing(s.p.root, needs)
	files_install(s.tmp, s.p.root, missing.filter(it.sha == '')) or {
		s.p.disk.unlock()
		return error('folder: ${err.msg()}')
	}
	files := missing.filter(it.sha != '')
	s.p.mu.lock()
	for f in files {
		if place_key(f) in s.p.claims {
			continue
		}
		s.p.claims[place_key(f)] = s.id
		s.claimed << place_key(f)
		s.refs[f.path] = f
		s.got[f.path] = 0
		mine << f
	}
	s.p.mu.unlock()
	s.p.disk.unlock()
	for f in mine {
		s.link.emit(Msg{ ev: 'want', body: json2.encode(PlaceWant{ path: f.path }) })!
	}
	return files
}

// wait_for waits until none of the files is asked for any more (arrived, or its asker is gone); false when the session ends or the job is cancelled.
fn (mut s PlaceSess) wait_for(files []FileRef, r &PlaceRun) bool {
	for {
		s.p.mu.lock()
		over := s.ended || s.p.quitting || r.cancelled
		mut open := false
		for f in files {
			if place_key(f) in s.p.claims {
				open = true
			}
		}
		s.p.mu.unlock()
		if over {
			return false
		}
		if !open {
			return true
		}
		time.sleep(place_poll_ms * time.millisecond)
	}
	return false
}

// drop frees the slot of a job that will not run (cancelled or the session ended) and asks for another when the link lives.
fn (mut s PlaceSess) drop(r &PlaceRun) {
	s.p.mu.lock()
	ask := !s.ended && !s.p.quitting && s.cur == r && s.busy
	if s.cur == r {
		s.busy = false
		s.cur = unsafe { nil }
	}
	s.p.mu.unlock()
	if ask {
		s.link.emit(Msg{ ev: 'ready' }) or {}
	}
}

// runner starts the held job the moment the program before it ends, and hands every finished job to the shipper.
// gap = time from the end of one program to the start of the next one, counted when that job was already held.
fn (mut s PlaceSess) runner() {
	mut prev_end := 0.0
	for {
		mut r := <-s.startq
		if r.quit {
			return
		}
		s.p.mu.lock()
		if r.cancelled || s.ended || s.p.quitting {
			s.p.mu.unlock()
			continue
		}
		r.state = 2
		s.running = r
		if s.cur == r {
			s.cur = unsafe { nil }
			s.busy = false
		}
		s.p.mu.unlock()
		mut failure := ''
		mut pr := s.start_program(r) or {
			failure = 'cannot start: ${err.msg()}'
			&Proc(unsafe { nil })
		}
		if failure == '' {
			if prev_end > 0 && r.held_at <= prev_end {
				s.p.note_gap(place_now() - prev_end)
			}
			s.sendq <- Msg{
				ev:  'started'
				job: r.id
				att: r.att
			}
		}
		s.sendq <- Msg{
			ev: 'ready'
		}
		code := if failure == '' { pr.wait() } else { -1 }
		prev_end = place_now() // the time of the job; a child stopped below does not count in it
		if failure == '' {
			s.end_group(r, mut pr)
		}
		s.p.mu.lock()
		s.running = unsafe { nil }
		s.p.mu.unlock()
		s.shipq <- PlaceOut{
			kind:    'finished'
			run:     r
			code:    code
			seconds: if failure == '' { prev_end - r.began } else { 0.0 }
			error:   failure
		}
	}
}

// end_group makes sure nothing of a job is left once its program has ended (done, failed, or stopped): what lingers in
// its process group is stopped (Proc.end_group), then the group is checked empty; a group that still lives is said, with
// the job. Then the cleanup of this Mac, if any, is asked for (cleanup.v): in the background, so the next job starts now.
fn (mut s PlaceSess) end_group(r &PlaceRun, mut pr Proc) {
	if !pr.end_group() {
		s.p.fail(s.id, 'job ${r.id}: its process group ${pr.pid} still lives after KILL')
	}
	if !isnil(s.p.cleanup) {
		mut c := s.p.cleanup
		c.kick()
	}
}

// start_program starts the program of r in its folder, with its output in a log of its own.
fn (mut s PlaceSess) start_program(r &PlaceRun) !&Proc {
	mut run := unsafe { r }
	dir := if r.body.dir == '' { s.p.root } else { files_safe(s.p.root, r.body.dir)! }
	os.mkdir_all(s.p.logs)!
	log := os.join_path(s.p.logs, place_log_name(r.id, r.att))
	pr := proc_start(r.body.run, dir, r.body.env, log)!
	s.p.mu.lock()
	run.began = place_now()
	run.proc = pr
	// the session ended or stop_jobs came while the program was starting: they could not see it
	late := s.ended || run.stopped
	s.p.mu.unlock()
	if late {
		mut prm := unsafe { pr }
		prm.stop()
	}
	return pr
}

// note_gap keeps one gap, in seconds.
fn (mut p Places) note_gap(g f64) {
	p.mu.lock()
	if p.gaps.len >= place_gaps_max {
		p.gaps.delete(0)
	}
	p.gaps << g
	p.mu.unlock()
}

// sender sends the short messages in order. A message that cannot be sent is recorded and closes the connection, so the
// hub puts the job back on its list instead of waiting for ever. After that the queue is only emptied, until the end.
fn (mut s PlaceSess) sender() {
	mut cut := false
	for {
		m := <-s.sendq
		if m.ev == '' {
			return
		}
		if cut {
			continue
		}
		s.link.emit(m) or {
			cut = true
			if !s.is_over() {
				s.p.fail(s.id, 'cannot send ${m.ev} ${m.job}: ${err.msg()}')
			}
			s.link.close()
		}
	}
}

// is_over tells whether the session has ended or quit was called: a send that fails then is expected.
fn (mut s PlaceSess) is_over() bool {
	s.p.mu.lock()
	defer {
		s.p.mu.unlock()
	}
	return s.ended || s.p.quitting
}

// shipper does the slow part of what leaves the Mac: the list of the results and their pieces.
fn (mut s PlaceSess) shipper() {
	for {
		o := <-s.shipq
		match o.kind {
			'quit' {
				return
			}
			'want' {
				s.send_file(o.m) or {
					if !s.is_over() {
						s.p.fail(s.id, 'result: ${err.msg()}')
					}
					s.link.close()
				}
			}
			else {
				s.sendq <- s.verdict(o)
			}
		}
	}
}

// verdict makes `done` (with the list of the result files) or `failed` (reason_line and exit code) for a finished job.
// The list travels in the head of the message (64 KB at most): a job whose list does not fit is failed, with that reason.
fn (mut s PlaceSess) verdict(o PlaceOut) Msg {
	r := o.run
	s.p.mu.lock()
	stopped := r.stopped
	peak := r.peak_mb
	s.p.mu.unlock()
	mut why := o.error
	if stopped {
		why = 'stopped'
	} else if why == '' && o.code != 0 {
		line := r.proc.reason_line()
		why = if line == '' { 'exit code ${o.code}' } else { '${line} (exit code ${o.code})' }
	}
	if why == '' {
		s.p.disk.lock()
		refs := files_list(s.p.root, r.body.results) or {
			why = 'results: ${err.msg()}'
			[]FileRef{}
		}
		s.p.disk.unlock()
		if why == '' {
			body := json2.encode(PlaceDone{
				seconds: o.seconds
				results: refs
				peak_mb: peak
			})
			done := Msg{
				ev:   'done'
				job:  r.id
				att:  r.att
				body: body
			}
			if _ := frame_payload(done) {
				return done
			} else {
				why = 'results: the list of ${refs.len} files does not fit in a message: ${err.msg()}'
				s.p.fail(s.id, 'job ${r.id}: ${why}')
			}
		}
	}
	body := json2.encode(PlaceFailed{
		seconds: o.seconds
		why:     why
	})
	return Msg{
		ev:   'failed'
		job:  r.id
		att:  r.att
		body: body
	}
}

// send_file sends the file the hub asked for (`want`) in pieces of 1 MB; an empty file is one empty piece.
fn (mut s PlaceSess) send_file(m Msg) ! {
	w := json2.decode[PlaceWant](m.body)!
	abs := files_safe(s.p.root, w.path)!
	size := i64(os.file_size(abs))
	mut off := i64(0)
	for {
		data := files_piece(s.p.root, w.path, off, place_piece)!
		if data.len == 0 && off < size {
			return error('${w.path} became shorter while it was sent')
		}
		body := json2.encode(PlacePiece{
			path:   w.path
			offset: off
		})
		s.link.emit(Msg{ ev: 'piece', job: m.job, att: m.att, body: body, data: data })!
		off += data.len
		if off >= size {
			return
		}
	}
}

// end closes the connection, stops its program, ends the helper threads and removes its temporary folder.
fn (mut s PlaceSess) end(rt thread, st thread, sh thread) {
	s.p.mu.lock()
	s.ended = true
	run := s.running
	s.p.mu.unlock()
	s.link.close()
	if !isnil(run) && !isnil(run.proc) {
		mut pr := unsafe { run.proc }
		pr.stop()
	}
	s.startq <- &PlaceRun{
		quit: true
	}
	rt.wait()
	// the shipper feeds the sender, so it ends first
	s.shipq <- PlaceOut{
		kind: 'quit'
	}
	sh.wait()
	s.sendq <- Msg{}
	st.wait()
	s.wg.wait()
	s.finish()
}

// finish forgets the session: its claims, its folder.
fn (mut s PlaceSess) finish() {
	s.p.mu.lock()
	for k in s.claimed {
		if s.p.claims[k] or { 0 } == s.id {
			s.p.claims.delete(k)
		}
	}
	for i, x in s.p.sess {
		if x.id == s.id {
			s.p.sess.delete(i)
			break
		}
	}
	s.p.mu.unlock()
	os.rmdir_all(s.tmp) or {}
}

// jobs returns the running programs with their time, last line and memory at the last sample, for `alive`.
pub fn (mut p Places) jobs() []PlaceJob {
	now := place_now()
	mut runs := []&PlaceRun{}
	mut mbs := []int{}
	p.mu.lock()
	for s in p.sess {
		if !isnil(s.running) && !isnil(s.running.proc) {
			runs << s.running
			mbs << s.running.mem_mb
		}
	}
	p.mu.unlock()
	mut out := []PlaceJob{}
	for i, r in runs {
		out << PlaceJob{
			id:      r.id
			seconds: now - r.began
			line:    r.proc.last_line()
			mb:      mbs[i]
		}
	}
	return out
}

// sample_memory measures the memory of every running program, its whole process group, with one ps call for all of
// them (none when nothing runs), and keeps the peak of each for `done`. Called once a second, with `alive` (spoke.v).
fn (mut p Places) sample_memory() {
	mut runs := []&PlaceRun{}
	p.mu.lock()
	for s in p.sess {
		if !isnil(s.running) && !isnil(s.running.proc) {
			runs << s.running
		}
	}
	p.mu.unlock()
	if runs.len == 0 {
		return
	}
	r := os.exec(metrics_ps[..])
	if r.exit_code != 0 {
		return // no sample this second: the peak keeps what was seen
	}
	p.mu.lock()
	for mut x in runs {
		mb := metrics_group_rss_mb(r.output, x.proc.pid)
		x.mem_mb = mb
		if mb > x.peak_mb {
			x.peak_mb = mb
		}
	}
	p.mu.unlock()
}

// release gives a job back to the hub when it has not started: it is dropped here (even while its files arrive)
// and the place asks for another. false = unknown, or already started (the hub keeps it).
pub fn (mut p Places) release(id string, att int) bool {
	p.mu.lock()
	mut found := false
	mut ask := unsafe { &PlaceSess(nil) }
	for mut s in p.sess {
		mut r := s.cur
		if isnil(r) || r.id != id || r.att != att || r.cancelled {
			continue
		}
		found = true
		r.cancelled = true
		if r.state == 1 {
			s.cur = unsafe { nil }
			s.busy = false
			ask = s
		}
		break
	}
	p.mu.unlock()
	if !isnil(ask) {
		ask.link.emit(Msg{ ev: 'ready' }) or {}
	}
	return found
}

// gap returns the median seconds between the end of a job and the start of the next one in a place, counted when work was left; 0 when none.
pub fn (mut p Places) gap() f64 {
	p.mu.lock()
	mut g := p.gaps.clone()
	p.mu.unlock()
	if g.len == 0 {
		return 0
	}
	g.sort()
	return g[g.len / 2]
}

// place_worst_gap returns the longest gap seen (a measure for the tests).
fn (mut p Places) place_worst_gap() f64 {
	p.mu.lock()
	defer {
		p.mu.unlock()
	}
	mut w := 0.0
	for g in p.gaps {
		if g > w {
			w = g
		}
	}
	return w
}

// place_gaps_count returns how many gaps were measured.
fn (mut p Places) place_gaps_count() int {
	p.mu.lock()
	defer {
		p.mu.unlock()
	}
	return p.gaps.len
}

// place_stop_all stops the programs at the same time and returns when all are gone: one that ignores TERM takes 2 s, so 8 of
// them one after the other would take 16 s.
fn place_stop_all(procs []&Proc) {
	mut ths := []thread{cap: procs.len}
	for pr in procs {
		mut prm := unsafe { pr }
		ths << spawn prm.stop()
	}
	ths.wait()
}

// stop_jobs stops every program; held jobs are dropped (the hub asked to stop); the places stay and ask for work again.
pub fn (mut p Places) stop_jobs() {
	mut procs := []&Proc{}
	mut asks := []&PlaceSess{}
	p.mu.lock()
	for mut s in p.sess {
		mut r := s.running
		if !isnil(r) {
			r.stopped = true
			if !isnil(r.proc) {
				procs << r.proc
			}
		}
		mut c := s.cur
		if !isnil(c) {
			c.cancelled = true
			if c.state == 1 {
				s.cur = unsafe { nil }
				s.busy = false
				asks << s
			}
		}
	}
	p.mu.unlock()
	place_stop_all(procs)
	for s in asks {
		s.link.emit(Msg{ ev: 'ready' }) or {}
	}
}

// quit ends the places and their programs: every thread is joined, no folder is left. The connections are closed first, so
// the hub hears nothing about the jobs that are interrupted: for it this Mac is lost, and they go back to waiting.
// Each place then stops its own program (end), all at the same time.
pub fn (mut p Places) quit() {
	p.mu.lock()
	p.quitting = true
	mut links := p.sess.map(it.link)
	p.mu.unlock()
	// a connection made after this moment is closed by session()
	for mut l in links {
		l.close()
	}
	for t in p.threads {
		t.wait()
	}
	p.threads.clear()
}
