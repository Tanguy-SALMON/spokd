// place_test.v: tests of place.v (the places of one Mac). The bar: the gap between two jobs of a place is under 0.1 s
// while files arrive and results leave. A small fake hub (below) speaks the events of PLAN.md on a free port of
// 127.0.0.1; no real app, no other Mac. Every test ends with quit and checks that nothing is left behind.
module main

import net
import os
import sync
import time
import x.json2

const place_test_key = 'place-test-key-0123456789abcdef!'.bytes()

// FhJob is one job the fake hub hands out.
struct FhJob {
	id      string
	run     string
	needs   []FileRef
	results []string
	dir     string
}

// FakeHub is a hub that gives jobs on `ready`, sends the needs on `want`, asks for the results and checks them.
@[heap]
struct FakeHub {
mut:
	ln      &net.TcpListener = unsafe { nil }
	addr    string
	dir     string // src (the files it can send) and recv (what came back)
	mu      &sync.Mutex = sync.new_mutex()
	queue   []FhJob
	given   []string          // ids of the jobs sent, in order
	started map[string]f64    // id -> time of `started`
	ok      map[string]bool   // id -> every result arrived and its sha is right
	fails   map[string]string // id -> why
	sent    map[string]int    // path -> times the file was sent
	readies int
	conns   int
	ended   int     // connections read to their end: every message of them was heard
	hold    bool    // true: `ready` is noted, no job given until give_waiting
	waiting []&Link // links that said ready while hold
	cut_on  string  // id: the link is closed when that job has started
	dup     bool    // send the first job twice
	bad     bool    // send an unknown event after the first job
	stop    bool
	slow_ms int            // pause after each piece of a result: a slow line
	events  []string       // `started`, `failed` and `done` with the job id, in order
	peaks   map[string]int // id -> peak_mb of its `done`
	links   []&Link
	threads []thread
}

// fh_new starts the fake hub on a free port.
fn fh_new(dir string) !&FakeHub {
	mut ln := net.listen_tcp(.ip, '127.0.0.1:0')!
	ln.set_accept_timeout(200 * time.millisecond)
	port := ln.addr()!.port()!
	os.mkdir_all(os.join_path(dir, 'src'))!
	os.mkdir_all(os.join_path(dir, 'recv'))!
	mut h := &FakeHub{
		ln:   ln
		addr: '127.0.0.1:${port}'
		dir:  dir
	}
	h.threads << spawn h.accept_loop()
	return h
}

// accept_loop takes connections until stop; each one gets its own thread.
fn (mut h FakeHub) accept_loop() {
	for {
		h.mu.lock()
		stop := h.stop
		h.mu.unlock()
		if stop {
			return
		}
		mut c := h.ln.accept() or { continue }
		l := link_accept(mut c, place_test_key) or { continue }
		h.mu.lock()
		h.conns++
		h.links << l
		h.threads << spawn h.serve(l)
		h.mu.unlock()
	}
}

// close stops the hub and every thread of it.
fn (mut h FakeHub) close() {
	h.mu.lock()
	h.stop = true
	mut links := h.links.clone()
	h.mu.unlock()
	for mut l in links {
		l.close()
	}
	for t in h.threads {
		t.wait()
	}
	h.ln.close() or {}
}

// give sends the next job of the queue on l, if there is one.
fn (mut h FakeHub) give(mut l Link) {
	h.mu.lock()
	if h.queue.len == 0 {
		h.mu.unlock()
		return
	}
	j := h.queue[0]
	h.queue.delete(0)
	h.given << j.id
	dup := h.dup && h.given.len == 1
	bad := h.bad && h.given.len == 1
	h.mu.unlock()
	body := json2.encode(PlaceJobBody{
		dir:     j.dir
		run:     j.run
		needs:   j.needs
		results: j.results
	})
	l.emit(Msg{ ev: 'job', job: j.id, att: 1, body: body }) or {
		// the link is gone: the job stays in the list
		h.mu.lock()
		h.queue.prepend(j)
		h.mu.unlock()
		return
	}
	if dup {
		l.emit(Msg{ ev: 'job', job: j.id, att: 1, body: body }) or { return }
	}
	if bad {
		l.emit(Msg{ ev: 'wat' }) or { return }
	}
}

// give_waiting gives a job to every link that said ready while hold.
fn (mut h FakeHub) give_waiting() {
	h.mu.lock()
	h.hold = false
	mut ws := h.waiting.clone()
	h.waiting.clear()
	h.mu.unlock()
	for mut l in ws {
		h.give(mut l)
	}
}

// serve is the loop of one connection.
fn (mut h FakeHub) serve(l &Link) {
	mut lk := unsafe { l }
	mut pending := map[string]FileRef{} // results still to come on this connection, by path
	mut job_of := map[string]string{}
	for {
		h.mu.lock()
		stop := h.stop
		h.mu.unlock()
		if stop {
			return
		}
		m := lk.next(1) or {
			if link_idle(err) {
				continue
			}
			h.mu.lock()
			h.ended++
			h.mu.unlock()
			return
		}
		h.on(mut lk, m, mut pending, mut job_of)
	}
}

// on handles one message of a place.
fn (mut h FakeHub) on(mut l Link, m Msg, mut pending map[string]FileRef, mut job_of map[string]string) {
	if m.ev in ['started', 'failed', 'done'] {
		h.mu.lock()
		h.events << '${m.ev} ${m.job}'
		h.mu.unlock()
	}
	match m.ev {
		'ready' {
			h.mu.lock()
			h.readies++
			if h.hold || h.queue.len == 0 {
				h.waiting << l
				h.mu.unlock()
				return
			}
			h.mu.unlock()
			h.give(mut l)
		}
		'started' {
			h.mu.lock()
			h.started[m.job] = f64(time.sys_mono_now()) / 1e9
			cut := h.cut_on == m.job
			h.mu.unlock()
			if cut {
				l.close()
			}
		}
		'failed' {
			h.mu.lock()
			h.fails[m.job] = json2.decode[PlaceFailed](m.body) or { PlaceFailed{} }.why
			h.mu.unlock()
		}
		'done' {
			d := json2.decode[PlaceDone](m.body) or { return }
			h.mu.lock()
			h.peaks[m.job] = d.peak_mb
			h.mu.unlock()
			for r in d.results {
				if r.sha == '' {
					continue
				}
				pending[r.path] = r
				job_of[r.path] = m.job
				l.emit(Msg{ ev: 'want', job: m.job, att: m.att, body: json2.encode(PlaceWant{ path: r.path }) }) or {
					return
				}
			}
			if d.results.len == 0 {
				h.mu.lock()
				h.ok[m.job] = true
				h.mu.unlock()
			}
		}
		'want' {
			h.send_file(mut l, m)
		}
		'piece' {
			h.take_piece(m, mut pending, job_of)
			time.sleep(h.slow_ms * time.millisecond)
		}
		else {}
	}
}

// send_file answers a `want` of a place with the pieces of the file of src.
fn (mut h FakeHub) send_file(mut l Link, m Msg) {
	w := json2.decode[PlaceWant](m.body) or { return }
	root := os.join_path(h.dir, 'src')
	size := i64(os.file_size(os.join_path(root, w.path)))
	h.mu.lock()
	h.sent[w.path]++
	h.mu.unlock()
	mut off := i64(0)
	for {
		data := files_piece(root, w.path, off, 1024 * 1024) or { return }
		l.emit(Msg{ ev: 'piece', job: m.job, att: m.att, body: json2.encode(PlacePiece{ path: w.path, offset: off }), data: data }) or {
			return
		}
		off += data.len
		if off >= size {
			return
		}
	}
}

// take_piece stores a piece of a result in recv and marks the job ok when its last file is right.
fn (mut h FakeHub) take_piece(m Msg, mut pending map[string]FileRef, _ map[string]string) {
	p := json2.decode[PlacePiece](m.body) or { return }
	r := pending[p.path] or { return }
	recv := os.join_path(h.dir, 'recv', m.job)
	files_receive(recv, r, p.offset, m.data) or { return }
	if p.offset + m.data.len < r.size {
		return
	}
	got := files_sha256(os.join_path(recv, r.path)) or { '' }
	pending.delete(p.path)
	if got == r.sha {
		h.mu.lock()
		h.ok[m.job] = true
		h.mu.unlock()
	}
}

// fh_wait polls f for up to s seconds.
fn fh_wait(s f64, f fn () bool) bool {
	t0 := time.sys_mono_now()
	for f64(time.sys_mono_now() - t0) / 1e9 < s {
		if f() {
			return true
		}
		time.sleep(5 * time.millisecond)
	}
	return f()
}

// PlaceRig is a hub, a root and the places of one test.
struct PlaceRig {
mut:
	dir string
	hub &FakeHub
	p   &Places
}

// rig_new makes the folders, the fake hub and the Places.
fn rig_new(name string) !PlaceRig {
	dir := os.join_path(os.temp_dir(), 'spokd-place-${name}-${os.getpid()}-${time.sys_mono_now()}')
	os.mkdir_all(dir)!
	hub := fh_new(dir)!
	p := places_new(os.join_path(dir, 'root'), os.join_path(dir, 'tmp'), os.join_path(dir, 'logs'))
	os.mkdir_all(p.root)!
	return PlaceRig{
		dir: dir
		hub: hub
		p:   p
	}
}

// start opens n places connected to the fake hub.
fn (mut r PlaceRig) start(n int) {
	addr := r.hub.addr
	r.p.work(fn [addr] () !&Link {
		return link_dial(addr, place_test_key)
	}, n)
}

// finish ends the places and the hub and removes the folders; it checks that nothing is left.
fn (mut r PlaceRig) finish() {
	r.p.quit()
	assert r.p.jobs().len == 0
	left := if os.is_dir(r.p.tmp) { os.ls(r.p.tmp) or { [] } } else { []string{} }
	assert left.len == 0, 'temporary folder not empty: ${left}'
	r.hub.close()
	os.rmdir_all(r.dir) or {}
}

// job_fast makes a job of `seconds` that writes a 1 MB result.
fn job_fast(id string, seconds string) FhJob {
	return FhJob{
		id:      id
		run:     'mkdir -p res; sleep ${seconds}; head -c 1048576 /dev/urandom > res/${id}.bin'
		results: ['res/${id}.bin']
	}
}

fn test_place_gap_20_jobs_2_places_with_1mb_results() {
	mut r := rig_new('gap')!
	for i in 0 .. 20 {
		r.hub.add(job_fast('j${i}', '0.2'))
	}
	r.start(2)
	assert fh_wait(20, fn [r] () bool {
		return r.hub.n_ok() == 20
	}), 'only ${r.hub.n_ok()} ok, fails ${r.hub.fails}, given ${r.hub.given.len}, started ${r.hub.started.len}, readies ${r.hub.readies}, errs ${r.p.place_errors()}'
	median := r.p.gap()
	worst := r.p.place_worst_gap()
	println('place gap: median ${median * 1000:.1f} ms, worst ${worst * 1000:.1f} ms, ${r.p.place_gaps_count()} gaps')
	assert r.p.place_gaps_count() >= 16
	assert worst < 0.1, 'worst gap ${worst} s'
	assert r.hub.why_failed('j0') == none
	r.finish()
}

fn test_place_a_held_job_is_given_back_a_started_one_is_not() {
	mut r := rig_new('release')!
	r.hub.add(FhJob{
		id:  'A'
		run: 'sleep 1'
	})
	r.hub.add(FhJob{
		id:  'B'
		run: 'echo B > b.txt'
	})
	r.start(1)
	assert fh_wait(5, fn [r] () bool {
		return r.hub.was_given('B')
	})
	// "given" is the hub's side: wait until the place has the job
	mut released := false
	for _ in 0 .. 400 {
		released = r.p.release('B', 1)
		if released {
			break
		}
		time.sleep(5 * time.millisecond)
	}
	assert released

	assert !r.p.release('A', 1), 'a started job must be kept'
	assert !r.p.release('nope', 1)
	assert !r.p.release('B', 2), 'wrong attempt'
	assert fh_wait(1, fn [r] () bool {
		return r.hub.n_readies() >= 3
	}), 'the place does not ask again after a release (readies ${r.hub.n_readies()})'
	assert fh_wait(5, fn [r] () bool {
		return r.hub.is_ok('A')
	})
	time.sleep(300 * time.millisecond)
	assert !os.exists(os.join_path(r.p.root, 'b.txt')), 'a released job must not run'
	assert !r.hub.is_started('B')
	r.finish()
}

fn test_place_a_failing_job_gives_its_last_line_and_code() {
	mut r := rig_new('fail')!
	r.hub.add(FhJob{
		id:  'F'
		run: 'echo working; echo boom; echo; exit 3'
	})
	r.start(1)
	assert fh_wait(5, fn [r] () bool {
		return (r.hub.why_failed('F') or { '' }) != ''
	})
	why := r.hub.why_failed('F') or { '' }
	println('failed job says: ${why}')
	assert why.contains('boom')
	assert why.contains('3')
	assert !why.contains('working')
	r.finish()
}

fn test_place_a_cut_stops_the_program_then_work_goes_on() {
	mut r := rig_new('cut')!
	r.hub.add(FhJob{
		id:  'L'
		run: 'echo \$\$ > pid.txt; sleep 20'
	})
	r.start(1)
	pid_file := os.join_path(r.p.root, 'pid.txt')
	assert fh_wait(5, fn [pid_file] () bool {
		return os.is_file(pid_file) && os.file_size(pid_file) > 0
	})
	r.hub.cut_all()
	pid := os.read_file(pid_file) or { '0' }.trim_space().int()
	assert pid > 0
	assert fh_wait(3, fn [pid] () bool {
		return os.exec(['kill', '-0', '${pid}']).exit_code != 0
	}), 'the program of the cut connection still runs'
	r.hub.add(job_fast('M', '0.05'))
	t0 := time.sys_mono_now()
	assert fh_wait(5, fn [r] () bool {
		return r.hub.is_ok('M')
	}), 'no work after the cut'
	again := f64(time.sys_mono_now() - t0) / 1e9
	println('after the cut: work again in ${again:.2f} s, connections ${r.hub.n_conns()}')
	assert r.hub.n_conns() >= 2
	r.finish()
}

fn test_place_needs_are_sent_once_for_4_places() {
	mut r := rig_new('needs')!
	mut blob := []u8{len: 2_500_000}
	for i in 0 .. blob.len {
		blob[i] = u8((i * 31 + i / 251) & 0xff)
	}
	os.mkdir_all(os.join_path(r.dir, 'src', 'bin'))!
	os.write_file_array(os.join_path(r.dir, 'src', 'bin', 'tool'), blob)!
	refs := files_list(os.join_path(r.dir, 'src'), ['bin'])!
	assert refs.len == 2 // the folder and the file
	r.hub.hold = true
	for i in 0 .. 8 {
		r.hub.add(FhJob{
			id:    'n${i}'
			run:   'cat bin/tool | wc -c > n${i}.txt'
			needs: refs
		})
	}
	r.start(4)
	assert fh_wait(5, fn [r] () bool {
		return r.hub.n_waiting() == 4
	}), 'the 4 places did not all ask'
	r.hub.give_waiting()
	assert fh_wait(10, fn [r] () bool {
		return r.hub.n_ok() == 8
	}), 'only ${r.hub.n_ok()} jobs done'
	println('file sent ${r.hub.n_sent('bin/tool')} time(s) for 4 places and 8 jobs')
	assert r.hub.n_sent('bin/tool') == 1
	assert os.read_file(os.join_path(r.p.root, 'n7.txt'))!.trim_space() == '2500000'
	assert files_missing(r.p.root, refs).len == 0
	r.finish()
}

fn test_place_a_job_received_twice_or_an_unknown_event_cuts_that_connection() {
	for what in ['dup', 'bad'] {
		mut r := rig_new('err-${what}')!
		if what == 'dup' {
			r.hub.dup = true
		} else {
			r.hub.bad = true
		}
		r.hub.add(FhJob{
			id:  'X'
			run: 'sleep 0.5'
		})
		r.hub.add(job_fast('Y', '0.05'))
		r.start(1)
		assert fh_wait(6, fn [r] () bool {
			return r.hub.n_conns() >= 2
		}), '${what}: the place did not reconnect'
		assert fh_wait(6, fn [r] () bool {
			return r.hub.is_ok('Y')
		}), '${what}: no work after the error'
		assert r.p.place_errors().len >= 1
		println('${what}: ${r.p.place_errors()[0]}')
		r.finish()
	}
}

fn test_place_stop_jobs_stops_programs_and_places_stay() {
	mut r := rig_new('stop')!
	r.hub.add(FhJob{
		id:  'S'
		run: 'echo running; sleep 20'
	})
	r.start(1)
	assert fh_wait(5, fn [r] () bool {
		return r.hub.is_started('S')
	})
	assert fh_wait(2, fn [r] () bool {
		return r.p.jobs().len == 1
	})
	assert r.p.jobs()[0].id == 'S'
	assert fh_wait(2, fn [r] () bool {
		return r.p.jobs()[0].line == 'running'
	})
	r.p.stop_jobs()
	assert fh_wait(5, fn [r] () bool {
		return r.hub.why_failed('S') != none
	})
	r.hub.add(job_fast('T', '0.05'))
	assert fh_wait(5, fn [r] () bool {
		return r.hub.is_ok('T')
	}), 'the place does not work after stop_jobs'
	assert r.hub.n_conns() == 1
	r.finish()
}

// quit is a lost Mac for the hub: it hears nothing about the interrupted jobs, so it puts them back to waiting.
fn test_place_quit_says_nothing_about_the_jobs_it_interrupts() {
	for round in 0 .. 3 {
		mut r := rig_new('quit${round}')!
		// 4 run (the last one ends well on TERM), 4 are held
		for i in 0 .. 8 {
			r.hub.add(FhJob{
				id:  'q${i}'
				run: if i == 3 { 'trap "exit 0" TERM; sleep 20 & wait' } else { 'sleep 20' }
			})
		}
		r.start(4)
		assert fh_wait(10, fn [r] () bool {
			return r.p.jobs().len == 4 && r.hub.n_started() == 4 && r.hub.n_given() == 8
		}), 'started ${r.hub.n_started()}, given ${r.hub.n_given()}'
		r.p.quit()
		assert r.p.jobs().len == 0
		assert fh_wait(5, fn [r] () bool {
			return r.hub.n_ended() == 4
		}), 'the hub did not see the end of the 4 connections'
		heard := r.hub.all_events()
		println('quit with 4 running and 4 held jobs: the hub heard ${heard}, errors ${r.p.place_errors()}')
		assert heard.len == 4 && heard.all(it.starts_with('started ')), 'the hub heard ${heard}'
		assert r.p.place_errors().len == 0
		r.finish()
	}
}

// job_stubborn makes a job that ignores TERM: only KILL, after 2 s, ends it.
fn job_stubborn(id string) FhJob {
	return FhJob{
		id:  id
		run: 'trap "" TERM; echo deaf; sleep 20'
	}
}

// deaf_running tells whether n programs run and all ignore TERM by now.
fn deaf_running(mut p Places, n int) bool {
	jobs := p.jobs()
	return jobs.len == n && jobs.all(it.line == 'deaf')
}

// 8 programs that ignore TERM take 2 s each: stopped one after the other they would take 16 s.
fn test_place_8_programs_that_ignore_term_are_stopped_at_the_same_time() {
	mut r := rig_new('deaf')!
	r.hub.hold = true // one job each: a place that connects first must not take a second one in advance
	for i in 0 .. 8 {
		r.hub.add(job_stubborn('s${i}'))
	}
	r.start(8)
	assert fh_wait(10, fn [r] () bool {
		return r.hub.n_waiting() == 8
	}), 'the 8 places did not all ask'
	r.hub.give_waiting()
	mut p := r.p
	assert fh_wait(10, fn [mut p] () bool {
		return deaf_running(mut p, 8)
	}), 'running: ${r.p.jobs()}'
	t0 := time.sys_mono_now()
	r.p.stop_jobs()
	stop_s := f64(time.sys_mono_now() - t0) / 1e9
	assert fh_wait(5, fn [r] () bool {
		return r.hub.n_fails() == 8
	}), 'failed: ${r.hub.n_fails()}'
	assert r.hub.why_failed('s0') or { '' } == 'stopped'
	// each place asked again when its first job started, so the 8 new ones go to 8 places
	// the places stayed: 8 more, ended by quit this time
	for i in 8 .. 16 {
		r.hub.add(job_stubborn('s${i}'))
	}
	assert fh_wait(10, fn [mut p] () bool {
		return deaf_running(mut p, 8)
	}), 'running: ${r.p.jobs()}'
	t1 := time.sys_mono_now()
	r.p.quit()
	quit_s := f64(time.sys_mono_now() - t1) / 1e9
	println('8 programs that ignore TERM: stop_jobs ${stop_s:.2f} s, quit ${quit_s:.2f} s')
	assert stop_s < 6, 'stop_jobs took ${stop_s} s'
	assert quit_s < 6, 'quit took ${quit_s} s'
	r.finish()
}

fn test_place_a_job_is_asked_for_while_results_are_still_leaving() {
	mut r := rig_new('slow')!
	r.hub.slow_ms = 25 // 40 pieces of 1 MB: more than 1 s to leave
	r.hub.add(FhJob{
		id:      'A'
		run:     'head -c 41943040 /dev/zero > big.bin'
		results: ['big.bin']
	})
	r.hub.add(FhJob{
		id:  'B'
		run: 'sleep 0.3'
	})
	r.hub.add(FhJob{
		id:  'C'
		run: 'true'
	})
	r.hub.add(FhJob{
		id:  'D'
		run: 'true'
	})
	r.start(1)
	assert fh_wait(10, fn [r] () bool {
		return r.hub.was_given('D')
	})
	// D is asked for when C starts, while the pieces of A are on their way
	assert !r.hub.is_ok('A'), 'D was asked for only after the results of A had left'

	assert fh_wait(15, fn [r] () bool {
		return r.hub.is_ok('A')
	})
	r.finish()
}

fn test_place_a_job_that_cannot_start_fails_once() {
	mut r := rig_new('nostart')!
	r.hub.add(FhJob{
		id:  'N'
		run: 'true'
		dir: 'no/such/folder'
	})
	r.hub.add(FhJob{
		id:  'O'
		run: 'true'
	})
	r.start(1)
	assert fh_wait(5, fn [r] () bool {
		return r.hub.is_ok('O')
	})
	time.sleep(100 * time.millisecond)
	why := r.hub.why_failed('N') or { '' }
	println('unstartable job says: ${why}')
	assert why.contains('cannot start')
	assert r.hub.events_of('N') == ['failed N']
	r.finish()
}

// job_many makes a job that writes n small result files.
fn job_many(id string, n int) FhJob {
	return FhJob{
		id:      id
		run:     'mkdir -p ${id}; for i in $(seq ${n}); do echo \$i > ${id}/file\$i.txt; done'
		results: [id]
	}
}

// The list of the results travels in the head of `done` (64 KB): 300 files fit, 600 do not.
fn test_place_a_result_list_too_long_for_a_message_fails_the_job_with_its_reason() {
	mut r := rig_new('many')!
	r.hub.add(job_many('few', 300))
	r.hub.add(job_many('many', 600))
	r.hub.add(job_fast('next', '0.05'))
	r.start(1)
	assert fh_wait(10, fn [r] () bool {
		return r.hub.why_failed('many') != none
	}), 'the hub heard only ${r.hub.events_of('many')}, errors ${r.p.place_errors()}'
	why := r.hub.why_failed('many') or { '' }
	println('job with 600 results says: ${why}')
	assert why.contains('results') && why.contains('65535')
	assert r.hub.events_of('many') == ['started many', 'failed many']
	assert r.p.place_errors().any(it.contains('many') && it.contains('65535'))
	assert r.hub.events_of('few') == ['started few', 'done few']
	// the place works on, on the same connection
	assert fh_wait(10, fn [r] () bool {
		return r.hub.is_ok('next')
	}), 'no work after the refused list'
	assert r.hub.n_conns() == 1
	r.finish()
}

// Any other message that cannot be sent closes the connection: the hub then puts the job back on its list.
fn test_place_a_message_that_cannot_be_sent_closes_the_connection() {
	mut r := rig_new('unsent')!
	r.start(1)
	assert fh_wait(5, fn [r] () bool {
		return r.hub.n_waiting() == 1
	})
	r.p.mu.lock()
	s := r.p.sess[0]
	r.p.mu.unlock()
	s.sendq <- Msg{
		ev:   'failed'
		job:  'big'
		body: 'x'.repeat(70_000)
	}
	assert fh_wait(5, fn [r] () bool {
		return r.hub.n_conns() >= 2
	}), 'the connection stayed open, errors ${r.p.place_errors()}'
	errs := r.p.place_errors()
	println('unsent message: ${errs}')
	assert errs.len == 1 && errs[0].contains('failed') && errs[0].contains('65535')
	r.finish()
}

// events_of returns what was said about job id, in order.
fn (mut h FakeHub) events_of(id string) []string {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return h.events.filter(it.ends_with(' ${id}'))
}

// n_ok is the number of jobs whose results arrived right.
fn (mut h FakeHub) n_ok() int {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return h.ok.len
}

// is_ok tells whether the results of job id arrived right.
fn (mut h FakeHub) is_ok(id string) bool {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return id in h.ok
}

// is_started tells whether `started` came for job id.
fn (mut h FakeHub) is_started(id string) bool {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return id in h.started
}

// was_given tells whether job id was sent to a place.
fn (mut h FakeHub) was_given(id string) bool {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return id in h.given
}

// why_failed returns the reason of a failed job, or none.
fn (mut h FakeHub) why_failed(id string) ?string {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return h.fails[id] or { return none }
}

// n_waiting is the number of links waiting for a job (hold).
fn (mut h FakeHub) n_waiting() int {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return h.waiting.len
}

// n_readies is the number of `ready` received.
fn (mut h FakeHub) n_readies() int {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return h.readies
}

// n_conns is the number of connections accepted.
fn (mut h FakeHub) n_conns() int {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return h.conns
}

// n_ended is the number of connections the hub has read to their end.
fn (mut h FakeHub) n_ended() int {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return h.ended
}

// n_sent is how many times the file path was sent.
fn (mut h FakeHub) n_sent(path string) int {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return h.sent[path]
}

// add queues a job.
fn (mut h FakeHub) add(j FhJob) {
	h.mu.lock()
	h.queue << j
	mut to := unsafe { &Link(nil) }
	if !h.hold && h.waiting.len > 0 {
		to = h.waiting[0]
		h.waiting.delete(0)
	}
	h.mu.unlock()
	if !isnil(to) {
		h.give(mut to)
	}
}

// cut_all closes every link of the hub, as a cut cable would.
fn (mut h FakeHub) cut_all() {
	h.mu.lock()
	mut links := h.links.clone()
	h.waiting.clear() // a lost Mac has no room any more
	h.mu.unlock()
	for mut l in links {
		l.close()
	}
}

// n_started is the number of jobs whose `started` came.
fn (mut h FakeHub) n_started() int {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return h.started.len
}

// n_given is the number of jobs sent to a place.
fn (mut h FakeHub) n_given() int {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return h.given.len
}

// n_fails is the number of failed jobs.
fn (mut h FakeHub) n_fails() int {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return h.fails.len
}

// all_events returns everything said about jobs (`started`, `failed`, `done`), in order.
fn (mut h FakeHub) all_events() []string {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return h.events.clone()
}

// test_place_measures_the_peak_memory_of_a_job checks W3 of PLAN-BALANCE.md: sample_memory (called once a second with
// `alive`) measures the whole process group of a running job, jobs() gives its memory now, and `done` carries the
// peak. A job that ends before any sample sends 0 (never measured).
fn test_place_measures_the_peak_memory_of_a_job() {
	mut r := rig_new('peak')!
	// a child of the shell holds 64 MB for 2 s: the group, not only the shell, must be measured
	r.hub.add(FhJob{
		id:  'P'
		run: 'perl -e \'my \$x = "x" x (64*1024*1024); sleep 2\'; true'
	})
	r.hub.add(FhJob{
		id:  'Q'
		run: 'true'
	})
	r.start(1)
	mut seen := 0
	for _ in 0 .. 60 {
		r.p.sample_memory()
		for j in r.p.jobs() {
			if j.id == 'P' && j.mb > seen {
				seen = j.mb
			}
		}
		if r.hub.is_ok('P') {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	assert fh_wait(5, fn [r] () bool {
		return r.hub.is_ok('P') && r.hub.is_ok('Q')
	})
	mut h := r.hub
	h.mu.lock()
	peak := h.peaks['P']
	q := h.peaks['Q']
	h.mu.unlock()
	println('peak of P: ${peak} MB (seen in alive ${seen} MB)')
	assert seen >= 48, 'jobs() saw ${seen} MB'
	assert peak >= seen && peak < 1024, 'peak ${peak} MB'
	assert q == 0
	r.finish()
}

// place_pid_of reads the pid a job wrote in the root of the rig; 0 when the file is not there.
fn place_pid_of(r &PlaceRig, name string) int {
	return (os.read_file(os.join_path(r.p.root, name)) or { '' }).trim_space().int()
}

// test_place_nothing_of_a_job_lingers_after_it_ends checks W4 of PLAN-BALANCE.md: when a job ends, done or failed, a
// child it left in its process group is stopped before the hub hears of the end; one that ignores TERM is killed after
// 2 s. Without end_group the three children would sleep on for 30 s.
fn test_place_nothing_of_a_job_lingers_after_it_ends() {
	mut r := rig_new('linger')!
	r.hub.add(FhJob{
		id:  'D'
		run: 'sleep 30 & echo \$! > D.pid; true'
	})
	r.hub.add(FhJob{
		id:  'F'
		run: 'sleep 30 & echo \$! > F.pid; exit 3'
	})
	r.hub.add(FhJob{
		id:  'T'
		run: 'sh -c \'trap "" TERM; while :; do sleep 0.05; done\' & echo \$! > T.pid; true'
	})
	r.start(1)
	assert fh_wait(10, fn [r] () bool {
		return r.hub.is_ok('D') && r.hub.why_failed('F') != none && r.hub.is_ok('T')
	}), 'events: ${r.hub.all_events()}'
	for name in ['D.pid', 'F.pid', 'T.pid'] {
		pid := place_pid_of(r, name)
		assert pid > 0, name
		// the end is sent once the group is empty; launchd may take a moment to reap the orphan
		assert fh_wait(1, fn [pid] () bool {
			return C.kill(pid, 0) != 0
		}), '${name}: ${pid} still lives after its job ended'
	}
	assert r.p.place_errors().len == 0, r.p.place_errors().str()
	r.finish()
}
