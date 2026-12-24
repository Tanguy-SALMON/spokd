// serve.v: the one program each spoke keeps running for the hub (SPOKD.md section 3, "Pages"; PLAN.md "serve.v"). For Backtestd it
// is its API, so that a page request the hub passes on (relay.v) is calculated on the spoke. Configuration: the optional top-level
// "serve" of spokd.json, {build, needs, run}, with the meaning they have in a kind (config.v).
// Hub: on each `serve` connection of a spoke it runs `build` (one build at a time, also with the build of a kind), lists `needs`
// and sends `serve` {run, needs, runs}; it sends it again to every spoke whenever that list changes (looked at every beat)
// and when a run ends (`runs`, the count of hub.v note_run_end: the spoke restarts its program once, so its loaded candles go), and answers
// `want` with `piece`s, as for a job. The hub's own places never serve: the hub runs its own app.
// Spoke: asks for the files it lacks, installs them in its root, starts `run` there (own process group, log
// ~/.spokd/logs/<name>/serve.log), starts it again 5 s after it ends, and at once (stopped first) when `serve` changes. It stops it,
// whole group, when the connection ends (hub lost, stop). No job place is used. The program is up when the address pages_to accepts
// a connection: only then does the spoke keep `page` Links ready on the hub; when the program stops they are closed. So a spoke
// without a program, or whose program is not up yet, gets no page request (the hub closes the request at once: Backtestd computes).
// Where it is wired: hub.v (talk: use "serve"; beat; lost; spoke_cfg), spoke.v (turn, dial_page). Tests: src/serve_test.v.
module main

import net
import os
import time
import x.json2

// Pause before the program is started again after it ended by itself: a program that fails at once does not run in a loop.
const serve_restart_s = 5.0

// How often, in seconds, the spoke looks whether its program has ended or answers, when the hub says nothing.
const serve_tick_s = 1

// Log of the program, in the log folder of the spoke (~/.spokd/logs/<name>).
const serve_log = 'serve.log'

// ServeSpec is the body of `serve`: the command and the files it needs, with their sha.
struct ServeSpec {
	run   string
	needs []FileRef
	runs  int // runs ended on the hub (note_run_end): a new count changes the body, so the spoke restarts its program once
}

// ---- hub ----

// serve_conn (hub): the `serve` connection of a spoke, until it ends. It builds the program, sends `serve` and answers the `want`
// of the spoke. A newer connection of the same Mac replaces it.
fn (mut h Hub) serve_conn(mut l Link, mac string, own bool) ! {
	if own || h.cfg.serve.run == '' {
		return error('no program to serve for ${mac}')
	}
	if !h.live_soon(mac) {
		return error('a serve connection of ${mac} without its live connection')
	}
	mut old := &Link(unsafe { nil })
	h.mu.lock()
	if x := h.serves[mac] {
		old = x
	}
	h.serves[mac] = l
	h.mu.unlock()
	if !isnil(old) {
		old.close()
	}
	defer {
		h.mu.lock()
		if x := h.serves[mac] {
			if x == l {
				h.serves.delete(mac)
			}
		}
		h.mu.unlock()
	}
	h.serve_build()
	if !h.serve_look() { // unchanged: the others have it already, this one not yet
		h.mu.lock()
		body := h.serve_at
		h.mu.unlock()
		if body != '' {
			l.emit(Msg{ ev: 'serve', body: body })!
		}
	}
	for {
		m := l.next(0) or { return }
		if m.ev != 'want' {
			return error('unknown event "${m.ev}" on a serve connection')
		}
		h.serve_want(mut l, m)!
	}
}

// serve_build runs the `build` of serve, if any, while no other build runs. A failure is said; the files already there are
// served anyway.
fn (mut h Hub) serve_build() {
	if h.cfg.serve.build == '' {
		return
	}
	h.buildmu.lock()
	h.program('serve-build', h.cfg.serve.build) or { h.say('serve: ${err.msg()}') }
	h.buildmu.unlock()
}

// serve_look lists the files of the program (every beat, and for a new connection) and, when the list differs from the one
// last sent, sends `serve` to every spoke. Nothing while a build runs (a program half written) or no spoke is connected.
// Returns true when it sent.
fn (mut h Hub) serve_look() bool {
	h.mu.lock()
	idle := h.cfg.serve.run == '' || h.serves.len == 0 || h.closing
	runs := h.runs_ended
	h.mu.unlock()
	if idle || !h.buildmu.try_lock() {
		return false
	}
	refs := h.needs_of(h.cfg.serve.needs) or {
		h.buildmu.unlock()
		h.say('serve: needs: ${err.msg()}')
		return false
	}
	h.buildmu.unlock()
	m := Msg{
		ev:   'serve'
		body: json2.encode(ServeSpec{
			run:   h.cfg.serve.run
			needs: refs
			runs:  runs
		})
	}
	frame_payload(m) or {
		h.say('serve: the list of ${refs.len} needed files does not fit in a message')
		return false
	}
	h.mu.lock()
	if m.body == h.serve_at {
		h.mu.unlock()
		return false
	}
	h.serve_at = m.body
	h.serve_fs = refs
	mut links := h.serves.values()
	h.mu.unlock()
	for mut x in links {
		x.emit(m) or {} // a cut one ends its own connection
	}
	return true
}

// serve_want answers a `want` of a serve connection; only a file of the current list is given.
fn (mut h Hub) serve_want(mut l Link, m Msg) ! {
	path := json2.decode[PlaceWant](m.body)!.path
	mut size := i64(-1)
	h.mu.lock()
	for f in h.serve_fs {
		if f.path == path && f.sha != '' {
			size = f.size
		}
	}
	h.mu.unlock()
	if size < 0 {
		return error('asks for a file it does not serve: ${path}')
	}
	hub_pieces(mut l, h.cfg.root, path, size)!
}

// ---- spoke ----

// ServeRun is what a spoke knows of its program during one serve connection; one thread uses it.
struct ServeRun {
	tmp string // the files that arrive
	log string
mut:
	body   string // the `serve` followed now, '' = none yet
	spec   ServeSpec
	coming []FileRef          // its files that were missing, installed together when the last one is complete
	open   map[string]FileRef // those still to come, by path
	got    map[string]i64     // bytes received of each
	ready  bool               // every file is in the root: the program may run
	proc   &Proc = unsafe { nil }
	up     bool   // it answers at pages_to: page slots are open
	next   f64    // time (place_now) before which it is not started again
	said   string // the last trouble printed: once, not every 5 s
}

// serve_loop (spoke): the serve connection of a round, dialed again 1 s after a cut, until the round is over. `to` is the
// address of the program (pages_to). The files go through the disk lock of the places p, as theirs do.
fn (mut s Spoke) serve_loop(round int, to string, mut p Places) {
	for {
		mut l := s.dial('serve', round) or {
			s.hub(round) or { return }
			time.sleep(spoke_retry_ms * time.millisecond)
			continue
		}
		s.serve_session(mut l, round, to, mut p)
		s.hub(round) or { return }
		time.sleep(spoke_retry_ms * time.millisecond)
	}
}

// serve_session follows one serve connection: the messages of the hub, and every second the program. When the connection ends
// the program is stopped, whole group, and its page slots closed.
fn (mut s Spoke) serve_session(mut l Link, round int, to string, mut p Places) {
	mut r := ServeRun{
		tmp: os.join_path(s.tmp, 'serve')
		log: os.join_path(s.logs, serve_log)
	}
	for {
		m := l.next(serve_tick_s) or {
			if link_idle(err) {
				s.serve_tend(mut r, round, to)
				continue
			}
			break
		}
		s.serve_on(mut r, mut l, m, mut p) or {
			eprintln('spoke ${s.name}: serve: ${err.msg()}')
			break
		}
		s.serve_tend(mut r, round, to)
	}
	s.serve_stop(mut r)
	l.close()
	os.rmdir_all(r.tmp) or {}
}

// serve_on treats one message of the hub: a new `serve` (the program is stopped and the missing files are asked for), or a
// `piece` of one of them (the last one installs them all).
fn (mut s Spoke) serve_on(mut r ServeRun, mut l Link, m Msg, mut p Places) ! {
	match m.ev {
		'serve' {
			if m.body != r.body {
				s.serve_new(mut r, mut l, m.body, mut p)!
			}
		}
		'piece' {
			s.serve_piece(mut r, m, mut p)!
		}
		else {
			return error('unknown event "${m.ev}"')
		}
	}
}

// serve_new follows a new `serve`: stop the program, then ask for the files that differ here.
fn (mut s Spoke) serve_new(mut r ServeRun, mut l Link, body string, mut p Places) ! {
	spec := json2.decode[ServeSpec](body) or { return error('bad serve: ${err.msg()}') }
	s.serve_stop(mut r)
	r.body = body
	r.spec = spec
	r.ready = false
	r.next = 0
	r.open.clear()
	r.got.clear()
	os.rmdir_all(r.tmp) or {}
	os.mkdir_all(r.tmp)!
	p.disk.lock()
	missing := files_missing(s.root, spec.needs)
	files_install(r.tmp, s.root, missing.filter(it.sha == '')) or {
		p.disk.unlock()
		return error('folder: ${err.msg()}')
	}
	p.disk.unlock()
	r.coming = missing.filter(it.sha != '')
	for f in r.coming {
		r.open[f.path] = f
		r.got[f.path] = 0
		l.emit(Msg{ ev: 'want', body: json2.encode(PlaceWant{ path: f.path }) })!
	}
	r.ready = r.coming.len == 0
}

// serve_piece stores a piece; when every file is complete they are checked and installed together.
fn (mut s Spoke) serve_piece(mut r ServeRun, m Msg, mut p Places) ! {
	pc := json2.decode[PlacePiece](m.body) or { return error('bad piece: ${err.msg()}') }
	f := r.open[pc.path] or { return error('piece of a file not asked for: ${pc.path}') }
	files_receive(r.tmp, f, pc.offset, m.data)!
	r.got[pc.path] = r.got[pc.path] + m.data.len
	if r.got[pc.path] < f.size {
		return
	}
	r.open.delete(pc.path)
	if r.open.len > 0 {
		return
	}
	p.disk.lock()
	files_install(r.tmp, s.root, r.coming) or {
		p.disk.unlock()
		return err
	}
	p.disk.unlock()
	r.ready = true
}

// serve_tend looks at the program: start it when its files are there and its pause is over, notice that it ended (pause, then
// again), and open the page slots once it answers at `to`.
fn (mut s Spoke) serve_tend(mut r ServeRun, round int, to string) {
	if !r.ready {
		return
	}
	if isnil(r.proc) {
		if place_now() < r.next {
			return
		}
		// another program holds the address (an old API, a tunnel): ours could not listen there, and the pages must not reach it
		if serve_answers(to) {
			s.serve_say(mut r, 'something else answers at ${to}; the program is not started, looked at again every ${serve_restart_s} s')
			r.next = place_now() + serve_restart_s
			return
		}
		os.mkdir_all(s.logs) or {}
		r.proc = proc_start(r.spec.run, s.root, map[string]string{}, r.log) or {
			s.serve_say(mut r, 'cannot start: ${err.msg()}')
			r.next = place_now() + serve_restart_s
			return
		}
		return
	}
	if serve_ended(r.proc) {
		code := r.proc.wait()
		s.serve_stop(mut r)
		r.next = place_now() + serve_restart_s
		s.serve_say(mut r, 'the program ended (exit code ${code}, log ${r.log}); it starts again every ${serve_restart_s} s')
		return
	}
	if !r.up && serve_answers(to) {
		r.up = true
		r.said = ''
		s.serve_pages(round, to)
		eprintln('spoke ${s.name}: serve: the program answers at ${to}; pages on')
	}
}

// serve_say prints a trouble of the program once, as long as it stays the same.
fn (mut s Spoke) serve_say(mut r ServeRun, what string) {
	if what != r.said {
		r.said = what
		eprintln('spoke ${s.name}: serve: ${what}')
	}
}

// serve_pages opens a new set of page slots (relay_page); they dial only as long as this set is the current one.
fn (mut s Spoke) serve_pages(round int, to string) {
	s.mu.lock()
	s.pages_seq++
	set := s.pages_seq
	s.pages = set
	s.mu.unlock()
	relay_page(fn [mut s, round, set] () !&Link {
		return s.dial_page(round, set)
	}, to)
}

// serve_stop closes the page slots and stops the program, its whole process group.
fn (mut s Spoke) serve_stop(mut r ServeRun) {
	s.mu.lock()
	s.pages = 0
	mut links := s.pagel.clone()
	s.pagel.clear()
	s.mu.unlock()
	for mut x in links {
		x.close()
	}
	r.up = false
	if !isnil(r.proc) {
		mut pr := r.proc
		pr.stop()
		r.proc = unsafe { nil }
	}
}

// serve_ended tells whether the program has ended (its leader was reaped); it never waits.
fn serve_ended(p &Proc) bool {
	mut pr := unsafe { p }
	pr.mu.lock()
	defer {
		pr.mu.unlock()
	}
	return pr.finished
}

// serve_answers tells whether something accepts a connection at `to`; the connection is closed at once.
fn serve_answers(to string) bool {
	mut c := net.dial_tcp(to) or { return false }
	c.close() or {}
	return true
}
