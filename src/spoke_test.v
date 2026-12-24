// spoke_test.v: tests of spoke.v. A small fake hub on a free port of 127.0.0.1 speaks the events of PLAN.md; no real app, no
// other Mac. HOME is a temporary folder, so ~/.spokd of the user is never touched. Every test ends with stop and checks that
// the spoke has left no program, no temporary file, no descriptor and no thread.
module main

import net
import os
import sync
import time
import x.json2

const spoke_test_key = 'spoke-test-key-0123456789abcdef!'.bytes()

// ShHub is the fake hub. Everything in it is guarded by mu.
@[heap]
struct ShHub {
mut:
	mu     &sync.Mutex      = sync.new_mutex()
	ln     &net.TcpListener = unsafe { nil }
	port   int
	open   bool
	mute   bool // says nothing on the live connection (a Mac that vanished without a word)
	links  []&Link
	thr    []thread
	hellos []PlaceHello
	lives  []&Link        // live connections, in order
	alives []f64          // time of every alive
	bodies []string       // body of every alive
	queue  []PlaceJobBody // given one by one, to the places that say ready
	given  int
	events []string // 'ev job att' of every other event
	pages  &Pages = &Pages{}
	web    string   // where the candles go
	cfg    SpokeCfg // what it tells a spoke; its places count only when the spoke asks for none
}

// sh_now is the monotonic clock in seconds.
fn sh_now() f64 {
	return f64(time.sys_mono_now()) / 1e9
}

// start listens (on the same port when it has already run) and accepts until close.
fn (mut h ShHub) start() ! {
	mut ln := net.listen_tcp(.ip, '127.0.0.1:${h.port}')!
	// the spoke of this test lives in the same program: its children must not keep the port of the hub
	C.fcntl(ln.sock.handle, C.F_SETFD, C.FD_CLOEXEC)
	ln.set_accept_timeout(50 * time.millisecond)
	h.mu.lock()
	h.ln = ln
	h.port = ln.addr()!.port()!
	h.open = true
	h.mu.unlock()
	h.thr << spawn h.accept_loop()
	h.thr << spawn h.beat()
}

// is_open tells whether the hub runs.
fn (mut h ShHub) is_open() bool {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return h.open
}

// accept_loop gives each connection to a thread of its own.
fn (mut h ShHub) accept_loop() {
	mut ths := []thread{}
	for h.is_open() {
		mut c := h.ln.accept() or { continue }
		l := link_accept(mut c, spoke_test_key) or { continue }
		h.mu.lock()
		h.links << l
		open := h.open
		h.mu.unlock()
		ths << spawn h.serve(l)
		if !open {
			mut x := unsafe { l }
			x.close()
		}
	}
	ths.wait()
}

// beat says alive on every live connection, every 0.5 s, unless the hub is mute.
fn (mut h ShHub) beat() {
	for h.is_open() {
		h.mu.lock()
		mut to := if h.mute { []&Link{} } else { h.lives.clone() }
		h.mu.unlock()
		for mut l in to {
			l.emit(Msg{ ev: 'alive' }) or {}
		}
		time.sleep(500 * time.millisecond)
	}
}

// serve reads one connection to its end.
fn (mut h ShHub) serve(l &Link) {
	mut lk := unsafe { l }
	first := lk.next(2) or { return }
	hello := json2.decode[PlaceHello](first.body) or { return }
	h.mu.lock()
	h.hellos << hello
	if hello.use == 'live' {
		cfg := SpokeCfg{
			...h.cfg
			places: if hello.places > 0 { hello.places } else { h.cfg.places }
		}
		lk.emit(Msg{ ev: 'config', body: json2.encode(cfg) }) or {}
		h.lives << l
	}
	web := h.web
	h.mu.unlock()
	if hello.use == 'page' {
		h.pages.offer(hello.name, l)
		return
	}
	if hello.use == 'serve' { // a program that only waits; sh_follow answers at pages_to while it runs
		lk.emit(Msg{ ev: 'serve', body: json2.encode(ServeSpec{ run: 'echo \$\$ >> pids; exec sleep 600' }) }) or {}
		for {
			lk.next(0) or { return }
		}
	}
	if hello.use == 'candles' {
		mut c := net.dial_tcp(web) or {
			lk.close()
			return
		}
		relay_pipe(mut c, mut lk)
		return
	}
	for {
		m := lk.next(0) or { return }
		h.on(mut lk, m)
	}
}

// on notes one event, and gives a job to a place that is ready.
fn (mut h ShHub) on(mut l Link, m Msg) {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	match m.ev {
		'alive' {
			h.alives << sh_now()
			h.bodies << m.body
		}
		'ready' {
			if h.queue.len > 0 {
				job := h.queue[0]
				h.queue.delete(0)
				h.given++
				l.emit(Msg{ ev: 'job', job: 'j${h.given}', att: 1, body: json2.encode(job) }) or {}
			}
		}
		else {
			h.events << '${m.ev} ${m.job} ${m.att}'
		}
	}
}

// close stops the hub as a killed program would: every connection is cut and the port is free.
fn (mut h ShHub) close() {
	h.mu.lock()
	h.open = false
	mut links := h.links.clone()
	h.links.clear()
	h.lives.clear()
	h.mu.unlock()
	for mut l in links {
		l.close()
	}
	h.thr.wait()
	h.thr.clear()
	h.ln.close() or {}
}

// uses counts the connections of one use since the start.
fn (mut h ShHub) uses(use string) int {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return h.hellos.filter(it.use == use).len
}

// heard tells whether that event came.
fn (mut h ShHub) heard(ev string) bool {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return ev in h.events
}

// n_alives counts the alive received.
fn (mut h ShHub) n_alives() int {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return h.alives.len
}

// last_body is the body of the last alive.
fn (mut h ShHub) last_body() string {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	return if h.bodies.len > 0 { h.bodies.last() } else { '' }
}

// tell sends a message on the newest live connection.
fn (mut h ShHub) tell(m Msg) ! {
	h.mu.lock()
	mut l := h.lives.last()
	h.mu.unlock()
	l.emit(m)!
}

// sh_wait polls f for up to s seconds.
fn sh_wait(s f64, f fn () bool) bool {
	end := sh_now() + s
	for sh_now() < end {
		if f() {
			return true
		}
		time.sleep(5 * time.millisecond)
	}
	return f()
}

// sh_children counts the living children of this program whose command holds `what` (a zombie is counted by its state Z).
fn sh_children(what string) int {
	out := os.exec(['/bin/ps', '-Ao', 'ppid=,stat=,command=']).output
	mut n := 0
	for line in out.split_into_lines() {
		w := line.fields()
		if w.len > 2 && w[0].int() == os.getpid() && !line.contains('/bin/ps')
			&& (line.contains(what) || w[1].starts_with('Z')) {
			n++
		}
	}
	return n
}

// sh_threads counts the threads of this program.
fn sh_threads() int {
	return os.exec(['/bin/ps', '-M', '-p', os.getpid().str()]).output.split_into_lines().len - 1
}

// ShRig is a fake hub, a folder and a spoke.
struct ShRig {
mut:
	dir  string
	hub  &ShHub
	stop chan bool
	run  thread
	home string
}

// sh_rig makes the folder and a started hub.
fn sh_rig(name string) !ShRig {
	dir := os.join_path(os.temp_dir(), 'spokd-spoke-${name}-${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir)!
	home := os.home_dir()
	os.setenv('HOME', dir, true)
	mut hub := &ShHub{}
	hub.start()!
	return ShRig{
		dir:  dir
		hub:  hub
		stop: chan bool{cap: 1}
		home: home
	}
}

// begin starts the spoke `m1` with n places (0 = the ones of cfg); cfg is what the hub tells it.
fn (mut r ShRig) begin(n int, cfg SpokeCfg) {
	r.hub.cfg = cfg
	addr := '127.0.0.1:${r.hub.port}'
	find := fn [addr] () !string {
		return addr
	}
	r.run = spawn spoke_run('m1', find, spoke_test_key, os.join_path(r.dir, 'root'), n, r.stop)
}

// finish stops the spoke and returns how long it took; nothing of it may remain.
fn (mut r ShRig) finish() f64 {
	t0 := sh_now()
	r.stop <- true
	r.run.wait()
	took := sh_now() - t0
	assert sh_children('caffeinate') == 0, 'caffeinate is still there'
	assert !os.exists(os.join_path(r.dir, '.spokd', 'tmp', 'm1')), 'the temporary folder is still there'
	r.hub.close()
	os.setenv('HOME', r.home, true)
	os.rmdir_all(r.dir) or {}
	return took
}

fn test_spoke_alive_every_second_without_work() {
	mut r := sh_rig('alive')!
	mut h := r.hub
	r.begin(2, SpokeCfg{})
	assert sh_wait(5, fn [mut h] () bool {
		return h.n_alives() >= 1
	})
	first := h.n_alives()
	end := sh_now() + 5
	for sh_now() < end {
		time.sleep(50 * time.millisecond)
	}
	n := h.n_alives() - first
	h.mu.lock()
	mut worst := 0.0
	for i in 1 .. h.alives.len {
		worst = f64_max(worst, h.alives[i] - h.alives[i - 1])
	}
	h.mu.unlock()
	println('alive: ${n} in 5 s, longest interval ${worst:.3f} s, body ${h.last_body()}')
	assert n in [4, 5, 6]
	assert worst < 1.9
	a := json2.decode[SpokeAlive](h.last_body())!
	assert a.load > 0 && a.mem_free_mb > 0 && a.jobs.len == 0
	// the metrics of PLAN-BALANCE.md: this Mac as metrics_fixed and the sysctls read it
	fan, total := metrics_fixed()
	assert a.metrics.mem_total_mb == total && a.metrics.fan == fan && a.metrics.cores > 0
	assert a.metrics.pressure in [1, 2, 4] && a.metrics.thermal >= 0 && a.metrics.mem_free_mb > 0
	assert h.uses('live') == 1 && h.uses('place') == 2
	assert h.hellos.all(it.name == 'm1' && it.places == 2 && it.cores > 0)
	assert sh_children('caffeinate -s -w ${os.getpid()}') == 1
	took := r.finish()
	println('stop without work: ${took:.3f} s')
	assert took < 2
}

fn test_spoke_load_and_memory_agree_with_the_system() {
	load := os.exec(['/usr/sbin/sysctl', '-n', 'vm.loadavg']).output.fields()[1].f64()
	total := os.exec(['/usr/sbin/sysctl', '-n', 'hw.memsize']).output.trim_space().i64() / (1024 * 1024)
	println('load ${spoke_load():.2f} (sysctl ${load}), free ${spoke_mem_free_mb()} MB of ${total}')
	assert f64_abs(spoke_load() - load) < 1.5
	assert spoke_mem_free_mb() > 0 && spoke_mem_free_mb() < total
}

fn test_spoke_comes_back_after_the_hub_restarts() {
	mut r := sh_rig('restart')!
	mut h := r.hub
	h.queue << PlaceJobBody{
		run: 'echo \$\$ > pid.txt; echo half way; sleep 30'
	}
	r.begin(2, SpokeCfg{})
	assert sh_wait(5, fn [mut h] () bool {
		return h.last_body().contains('half way')
	}), 'the running job is not in alive: ${h.last_body()}'
	a := json2.decode[SpokeAlive](h.last_body())!
	assert a.jobs.len == 1 && a.jobs[0].id == 'j1' && a.jobs[0].line == 'half way'
	pid := os.read_file(os.join_path(r.dir, 'root', 'pid.txt'))!.int()
	h.close()
	assert sh_wait(4, fn [pid] () bool {
		return C.kill(pid, 0) != 0
	}), 'the program of a lost round still runs'
	before := h.uses('place')
	h.queue << PlaceJobBody{
		run: 'true'
	}
	t0 := sh_now()
	h.start()!
	assert sh_wait(8, fn [mut h] () bool {
		return h.uses('live') == 2 && h.heard('done j2 1')
	}), 'did not come back: ${h.uses('live')} live, events ${h.events}'
	println('hub back: the spoke works again after ${sh_now() - t0:.2f} s')
	assert h.uses('place') - before == 2, 'the places of the old round came back too'
	assert !h.events.any(it.starts_with('failed')), 'the cut was told as a failure: ${h.events}'
	r.finish()
}

fn test_spoke_leaves_a_silent_hub_after_10_s() {
	mut r := sh_rig('silent')!
	mut h := r.hub
	h.mute = true
	r.begin(1, SpokeCfg{})
	assert sh_wait(5, fn [mut h] () bool {
		return h.uses('live') == 1
	})
	t0 := sh_now()
	assert sh_wait(16, fn [mut h] () bool {
		return h.uses('live') == 2
	}), 'the spoke stays with a silent hub'
	took := sh_now() - t0
	println('silent hub: new connection after ${took:.2f} s')
	assert took > 9.5 && took < 14
	r.finish()
}

fn test_spoke_release_gives_back_a_held_job_and_keeps_a_started_one() {
	mut r := sh_rig('release')!
	mut h := r.hub
	h.queue << PlaceJobBody{
		run: 'sleep 1'
	}
	h.queue << PlaceJobBody{
		run: 'echo ran > ran.txt'
	}
	r.begin(1, SpokeCfg{})
	assert sh_wait(5, fn [mut h] () bool {
		return h.heard('started j1 1') && h.given == 2
	})
	h.tell(Msg{ ev: 'release', job: 'j1', att: 1 })!
	h.tell(Msg{ ev: 'release', job: 'nope', att: 1 })!
	// j2 may still be on its way to the place, and is then `kept`: a hub asks again
	assert sh_wait(0.9, fn [mut h] () bool {
		h.tell(Msg{ ev: 'release', job: 'j2', att: 1 }) or {}
		return sh_wait(0.1, fn [mut h] () bool {
			return h.heard('released j2 1')
		})
	}), 'j2 was not given back: ${h.events}'
	assert h.heard('kept j1 1') && h.heard('kept nope 1') && !h.heard('released j1 1')
	assert sh_wait(5, fn [mut h] () bool {
		return h.heard('done j1 1')
	})
	time.sleep(300 * time.millisecond)
	assert !os.exists(os.join_path(r.dir, 'root', 'ran.txt')), 'a job given back must not run'
	r.finish()
}

fn test_spoke_stop_event_stops_the_jobs_and_stays_connected() {
	mut r := sh_rig('stopev')!
	mut h := r.hub
	h.queue << PlaceJobBody{
		run: 'sleep 31.7'
	}
	r.begin(1, SpokeCfg{})
	assert sh_wait(5, fn [mut h] () bool {
		return h.heard('started j1 1')
	})
	h.tell(Msg{ ev: 'stop' })!
	assert sh_wait(4, fn [mut h] () bool {
		return h.heard('failed j1 1')
	})
	assert sh_children('sleep 31.7') == 0
	n := h.n_alives()
	assert sh_wait(3, fn [mut h, n] () bool {
		return h.n_alives() >= n + 2
	})
	assert h.uses('live') == 1 && h.uses('place') == 1
	r.finish()
}

fn test_spoke_stop_ends_a_running_job_also_one_that_ignores_term() {
	mut r := sh_rig('stop')!
	mut h := r.hub
	h.queue << PlaceJobBody{
		run: 'trap "" TERM; while true; do sleep 0.1; done; echo stubborn'
	}
	r.begin(1, SpokeCfg{})
	assert sh_wait(5, fn [mut h] () bool {
		return h.heard('started j1 1')
	})
	took := r.finish()
	println('stop with a stubborn program: ${took:.2f} s')
	assert took < 5
	assert sh_children('stubborn') == 0
	assert !h.heard('failed j1 1')
}

fn test_spoke_stop_by_closing_the_channel_while_there_is_no_hub() {
	mut r := sh_rig('nohub')!
	r.hub.close()
	r.begin(1, SpokeCfg{})
	time.sleep(400 * time.millisecond)
	t0 := sh_now()
	r.stop.close()
	r.run.wait()
	took := sh_now() - t0
	println('stop without a hub: ${took:.2f} s')
	assert took < 1
	assert sh_children('caffeinate') == 0
	os.setenv('HOME', r.home, true)
	os.rmdir_all(r.dir)!
}

// sh_web answers every connection with `name` and what it received, until ln is closed.
fn sh_web(mut ln net.TcpListener, name string) {
	for {
		mut c := ln.accept() or { return }
		mut buf := []u8{len: 256}
		n := c.read(mut buf) or { 0 }
		c.write_string('${name}:${buf[..n].bytestr()}') or {}
		c.close() or {}
	}
}

// sh_ask sends text to a port of 127.0.0.1 and returns the whole answer; '' when it is closed at once.
fn sh_ask(port int, text string) string {
	mut c := net.dial_tcp('127.0.0.1:${port}') or { return 'no listener' }
	defer {
		c.close() or {}
	}
	c.set_read_timeout(5 * time.second)
	c.write_string(text) or { return '' }
	mut out := ''
	mut buf := []u8{len: 256}
	for {
		n := c.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		out += buf[..n].bytestr()
	}
	return out
}

// sh_listen returns a listener on a free port and that port.
fn sh_listen() !(&net.TcpListener, int) {
	mut ln := net.listen_tcp(.ip, '127.0.0.1:0')!
	return ln, int(ln.addr()!.port()!)
}

// sh_follow stands for the served program at 127.0.0.1:port (answers `name:<request>`): its listener is open only while the
// program whose pid is last in the file `pids` runs, as the program's own would be, until `stop` is closed. The spoke starts
// nothing while another program holds the address (serve.v), so a listener open all along would keep it from starting.
fn sh_follow(pids string, port int, name string, stop chan bool) {
	mut ln := &net.TcpListener(unsafe { nil })
	for !stop.closed {
		text := os.read_file(pids) or { '' }
		lines := text.split_into_lines().filter(it != '')
		pid := if lines.len > 0 { lines.last().int() } else { 0 }
		alive := pid > 0 && C.kill(pid, 0) == 0
		if alive && isnil(ln) {
			ln = net.listen_tcp(.ip, '127.0.0.1:${port}') or { unsafe { nil } }
			if !isnil(ln) {
				spawn sh_web(mut ln, name)
			}
		} else if !alive && !isnil(ln) {
			ln.close() or {}
			ln = unsafe { nil }
		}
		time.sleep(20 * time.millisecond)
	}
	if !isnil(ln) {
		ln.close() or {}
	}
}

fn test_spoke_candles_and_pages_go_through_also_after_a_restart_of_the_hub() {
	mut r := sh_rig('relay')!
	mut h := r.hub
	mut source, source_port := sh_listen()!
	mut app, app_port := sh_listen()!
	app.close()!
	app_stop := chan bool{}
	app_follow := spawn sh_follow(os.join_path(r.dir, 'root', 'pids'), app_port, 'page', app_stop)
	spawn sh_web(mut source, 'candles')
	mut free, candles_port := sh_listen()!
	free.close()!
	mut pages := h.pages.serve(0)!
	pages_port := int(pages.addr()!.port()!)
	h.web = '127.0.0.1:${source_port}'
	r.begin(1, SpokeCfg{ candles_port: candles_port, pages_to: '127.0.0.1:${app_port}', serve: true })
	assert sh_wait(5, fn [mut h] () bool {
		return h.uses('page') == 4
	})
	assert sh_ask(candles_port, 'SPY') == 'candles:SPY'
	assert sh_ask(pages_port, '/a') == 'page:/a'
	h.close()
	h.pages.gone('m1')
	assert sh_wait(3, fn [candles_port] () bool {
		return sh_ask(candles_port, 'SPY') == ''
	}), 'without a hub a candle request is closed at once'
	h.start()!
	assert sh_wait(8, fn [mut h] () bool {
		return h.uses('live') == 2
	})
	pages_before := h.uses('page')
	assert sh_wait(5, fn [mut h] () bool {
		return h.uses('page') >= 4 + 4
	}), 'pages after the restart: ${pages_before}'
	for i in 0 .. 20 {
		assert sh_ask(candles_port, 'S${i}') == 'candles:S${i}'
		assert sh_wait(2, fn [pages_port, i] () bool {
			return sh_ask(pages_port, '/${i}') == 'page:/${i}'
		})
	}
	r.finish()
	h.pages.gone('m1')
	pages.close()!
	source.close()!
	app_stop.close()
	app_follow.wait()
	assert sh_ask(candles_port, 'x') == 'no listener'
}

fn test_spoke_a_changed_config_applies_at_the_next_connection() {
	mut r := sh_rig('config')!
	mut h := r.hub
	mut source, source_port := sh_listen()!
	spawn sh_web(mut source, 'candles')
	h.web = '127.0.0.1:${source_port}'
	mut free, one := sh_listen()!
	mut free2, two := sh_listen()!
	free.close()!
	free2.close()!
	r.begin(0, SpokeCfg{ candles_port: one, places: 1 })
	assert sh_wait(5, fn [mut h] () bool {
		return h.uses('place') == 1
	})
	assert sh_ask(one, 'SPY') == 'candles:SPY'
	h.close()
	h.cfg = SpokeCfg{
		candles_port: two
		places:       3
	}
	h.start()!
	assert sh_wait(8, fn [mut h] () bool {
		return h.uses('live') == 2 && h.uses('place') == 1 + 3
	}), '${h.uses('place')} places'
	assert sh_ask(two, 'SPY') == 'candles:SPY'
	assert sh_ask(one, 'SPY') == 'no listener'
	r.finish()
	source.close()!
	assert sh_ask(two, 'x') == 'no listener'
}

fn test_spoke_a_silent_hub_leaves_no_thread_and_no_descriptor() {
	mut r := sh_rig('leak')!
	mut h := r.hub
	mut s := &Spoke{
		name:   'm1'
		key:    spoke_test_key
		places: 1
	}
	addr := '127.0.0.1:${h.port}'
	threads, fds := sh_threads(), sh_fds()
	for _ in 0 .. 10 {
		round := s.begin(addr)
		mut live := link_dial(addr, spoke_test_key)!
		mut sp := s
		sp.mu.lock()
		sp.pages_seq++
		set := sp.pages_seq
		sp.pages = set
		sp.mu.unlock()
		relay_page(fn [mut sp, round, set] () !&Link {
			return sp.dial_page(round, set)
		}, '127.0.0.1:9')
		assert sh_wait(3, fn [mut sp] () bool {
			sp.mu.lock()
			defer {
				sp.mu.unlock()
			}
			return sp.pagel.len == 4
		})
		s.over(mut live) // the hub said nothing and closed nothing
		assert s.dial('candles', round) or { &Link(unsafe { nil }) } == unsafe { nil }
	}
	// the hub still holds its ends open: only the spoke can end its threads
	assert sh_wait(5, fn [threads] () bool {
		return sh_threads() <= threads + 1
	}), 'threads ${threads} -> ${sh_threads()}'
	h.pages.gone('m1')
	println('10 rounds with 4 page links: threads ${threads} -> ${sh_threads()}, descriptors ${fds} -> ${sh_fds()}')
	h.close()
	assert sh_fds() <= fds
	os.setenv('HOME', r.home, true)
	os.rmdir_all(r.dir)!
}

// sh_fds counts the open descriptors of this program.
fn sh_fds() int {
	return (os.ls('/dev/fd') or { []string{} }).len
}
