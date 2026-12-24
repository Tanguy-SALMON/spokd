// spoke.v: the life of one Mac that lends its processor (PLAN.md, "spoke.v"; SPOKD.md sections 2 to 4).
// It finds the hub, keeps ONE `live` connection to it, says `alive` every second (also without work), and comes back by
// itself after a cut. The work itself is in place.v (one connection per place), the candles and the pages in relay.v.
// The program it keeps running for the pages, and when its page slots are open: serve.v. Its copy of Candlesourcd: copy.v.
// One connection is one round: find, dial, `hello`, the `config` of the hub, new places, `alive` until the cut, then
// everything of that round is closed and the next round starts 1 s later. The places have no heartbeat of their own, so they
// never outlive their round.
// Threads of a round: the thread of spoke_run (sends `alive`, sees stop) and one reader (hears the hub).
// The hub is a spoke too, under the name `hub`, with the real folder of the app as root and without relays.
// Folders: ~/.spokd/tmp/<name> (files that arrive, emptied at the start and at the end) and ~/.spokd/logs/<name>.
// They are not in the root, because the root of the hub is the folder of the app.
// Tests: src/spoke_test.v (a small fake hub on a free port of 127.0.0.1).
module main

import net
import os
import runtime
import sync
import time
import x.json2

#include <stdlib.h>
#include <sys/sysctl.h>

fn C.getloadavg(loads &f64, n i32) i32

fn C.sysctlbyname(name &char, old voidptr, old_len &uint, new voidptr, new_len uint) i32

// Time between two `alive` (contract: every second).
const spoke_alive_ms = 1000

// Nothing heard for this long = the hub is lost (SPOKD.md section 2: 10 s of silence).
const spoke_silence_s = 10

// Pause before the next round, so that a hub that is away is not called in a tight loop.
const spoke_retry_ms = 1000

// Granularity of the waits that must notice stop, a cut or the next `alive`.
const spoke_tick_ms = 20

// SpokeCfg is the body of `config`, the answer of the hub to the `hello` of a live connection: how this Mac works for it.
pub struct SpokeCfg {
pub:
	candles_port int    // the port its programs ask for candles; 0 = no candle relay (the hub itself)
	pages_to     string // the address of the program it serves (its own Backtestd); '' = no pages
	places       int    // how many jobs at once
	serve        bool   // the hub has a program for it to keep running (serve.v); pages only then, once it answers
	// a copy of Candlesourcd on this Mac (copy.v, spokd.json "candles_copy"): its usual port, 0 = this Mac gets none
	copy_port        int
	copy_mode        string // "shadow" or "local" (the router, candles.v)
	copy_max_body_mb int    // largest local answer the router buffers
	cleanup          string // spokd.json "cleanup": run after each job, in the background (cleanup.v); '' = none, or an older hub
}

// SpokeAlive is the body of `alive` from a spoke. load and mem_free_mb stay for a hub of an older version; metrics is new
// (PLAN-BALANCE.md): an older spoke sends none, and its zero value holds nothing back (MacMetrics).
struct SpokeAlive {
	load        f64
	mem_free_mb int
	jobs        []PlaceJob
	gap_s       f64
	metrics     MacMetrics
}

// Spoke is what the threads of one spoke share. addr, round and links are guarded by mu, never held during a wait.
@[heap]
struct Spoke {
	name   string
	key    []u8
	root   string
	tmp    string
	logs   string
	places int // asked for on this Mac; 0 = the hub decides
mut:
	candles      &net.TcpListener = unsafe { nil } // kept from round to round, as long as its port is the same
	candles_port int    // the port of candles, 0 = not open
	said         string // last trouble printed: once, not every second (thread of spoke_run only)
	mu           &sync.Mutex = sync.new_mutex()
	addr         string  // the hub, while the live connection stands; '' = no hub
	round        int     // number of the current round
	links        []&Link // `candles` and `serve` Links of this round, closed with it
	pagel        []&Link // `page` Links of this round, closed with it or when the program it serves stops
	pages        int     // the set of page slots that may dial (serve_pages); 0 = none
	pages_seq    int     // the last set given out
	copy         &CopyLocal = unsafe { nil } // the copy of Candlesourcd (copy.v); it outlives the rounds
	cleanup      &Cleanup   = unsafe { nil } // the cleanup after each job (cleanup.v); it outlives the rounds, nil on the hub
}

// spoke_run lends this Mac to the hub until `stop` gets a value or is closed; it returns when its programs are stopped and
// its connections closed. find gives the address of the hub ("host:port") and must return within a few seconds, because
// stop is not seen while it searches. root is the folder of the app on this Mac, made when absent. places 0 = as many as the
// hub says.
pub fn spoke_run(name string, find fn () !string, key []u8, root string, places int, stop chan bool) {
	base := os.join_path(os.home_dir(), '.spokd')
	folder := name.replace('/', '_')
	mut s := &Spoke{
		name:   name
		key:    key
		root:   root
		tmp:    os.join_path(base, 'tmp', folder)
		logs:   os.join_path(base, 'logs', folder)
		places: places
	}
	s.copy = copy_local_new(name, s.logs)
	if name != jobs_hub_name { // the hub never runs the cleanup (PLAN-BALANCE.md)
		s.cleanup = cleanup_new(name, s.logs)
	}
	awake := spoke_keep_awake(name) // before any socket is opened: a child inherits the open sockets
	proc_guard_update(0) // same reason
	metrics_fixed() // same reason: system_profiler, once per program
	os.rmdir_all(s.tmp) or {} // left by a crash; absent is the normal case
	mut stopped := false
	for !stopped {
		stopped = s.turn(find, stop) or {
			s.say(err.msg())
			false
		}
		stopped = stopped || spoke_nap(stop)
	}
	if !isnil(s.candles) {
		s.candles.close() or {}
	}
	s.copy.finish() // kept through lost hubs (D-5), stopped with spokd
	if !isnil(s.cleanup) {
		s.cleanup.finish() // a cleanup still running is stopped with spokd, whole group
	}
	os.rmdir_all(s.tmp) or {}
	if mut a := awake {
		a.signal_kill() // still ours: not reaped before, so its number was not given to another program
		a.wait()
		a.close()
	}
}

// spoke_stopped tells whether stop has a value or is closed; it never waits. The value is consumed: the caller must end.
fn spoke_stopped(stop chan bool) bool {
	mut v := false
	return stop.try_pop(mut v) != .not_ready
}

// spoke_nap waits before the next round; true as soon as stop is seen.
fn spoke_nap(stop chan bool) bool {
	for _ in 0 .. spoke_retry_ms / spoke_tick_ms {
		if spoke_stopped(stop) {
			return true
		}
		time.sleep(spoke_tick_ms * time.millisecond)
	}
	return false
}

// spoke_keep_awake starts `caffeinate -s -w <this program>` on macOS: this Mac does not sleep while it is on the power
// adapter (-s) and this program lives. It ends by itself when this program dies, even killed with -9 (-w). It reads
// /dev/null, not the terminal, and holds no pipe of ours; the caller kills and reaps it at the end. none when it cannot
// start: the spoke says so in one line and works anyway.
fn spoke_keep_awake(name string) ?&os.Process {
	$if !macos {
		return none
	}
	exe := '/usr/bin/caffeinate'
	if !os.is_executable(exe) {
		eprintln('spoke ${name}: cannot keep this Mac awake: no ${exe}; working anyway')
		return none
	}
	mut p := os.new_process(exe)
	p.set_args(['-s', '-w', os.getpid().str()])
	p.set_stdin_path('/dev/null')
	p.run()
	if p.pid <= 0 { // never signal or wait for -1: that means every process
		eprintln('spoke ${name}: cannot keep this Mac awake: ${exe} does not start ${p.err}; working anyway')
		p.close()
		return none
	}
	return p
}

// spoke_load is the load of this Mac over the last minute (getloadavg, no process).
fn spoke_load() f64 {
	mut one := f64(0)
	C.getloadavg(&one, 1)
	return one
}

// spoke_sysctl reads one numeric system value of 4 or 8 bytes; 0 when it does not exist.
fn spoke_sysctl(name string) u64 {
	mut v := u64(0) // little endian: a value of 4 bytes fills the low half
	mut n := uint(sizeof(u64))
	if C.sysctlbyname(&char(name.str), &v, &n, unsafe { nil }, 0) != 0 {
		return 0
	}
	return v
}

// spoke_mem_free_mb is the memory macOS can give without swapping: pages that are free, read ahead, purgeable, or copies
// of files. The same count as Backtestd (mem_budget_macos.c.v).
fn spoke_mem_free_mb() int {
	pages := spoke_sysctl('vm.page_free_count') + spoke_sysctl('vm.page_speculative_count') +
		spoke_sysctl('vm.page_purgeable_count') + spoke_sysctl('vm.page_pageable_external_count')
	return int(pages * spoke_sysctl('hw.pagesize') / (1024 * 1024))
}

// say prints a trouble, once as long as it stays the same.
fn (mut s Spoke) say(what string) {
	if what != s.said {
		s.said = what
		eprintln('spoke ${s.name}: ${what}')
	}
}

// turn is one round, from the search to the cut. Returns true when stop was seen, false when the hub was lost, an error
// when the hub was not reached. Without its candle port a Mac takes no work: every job would fail for lack of candles.
fn (mut s Spoke) turn(find fn () !string, stop chan bool) !bool {
	os.mkdir_all(s.root)!
	addr := find()!
	if spoke_stopped(stop) {
		return true
	}
	mut l := link_dial(addr, s.key)!
	cfg := s.config(mut l) or {
		l.close()
		return err
	}
	round := s.begin(addr)
	mut p := places_new(s.root, s.tmp, s.logs)
	p.name = s.name
	if !isnil(s.cleanup) {
		s.cleanup.set(cfg.cleanup) // the command of this hub; '' from a hub that has none or is older
		p.cleanup = s.cleanup
	}
	p.work(fn [mut s, round] () !&Link {
		return link_dial(s.hub(round)!, s.key)
	}, cfg.places)
	mut served := []thread{}
	if cfg.serve {
		served << spawn s.serve_loop(round, cfg.pages_to, mut p)
	}
	if !isnil(s.copy) {
		s.copy.configure(cfg)
		if cfg.copy_port > 0 {
			served << spawn s.copy_loop(round)
		}
	}
	eprintln('spoke ${s.name}: connected to ${addr}')
	s.said = ''
	lost := chan string{cap: 1}
	reader := spawn spoke_hear(mut l, mut p, lost)
	stopped := spoke_talk(mut l, mut p, lost, stop)
	// the hub hears the cut first, so it puts our jobs back on its list instead of reading that they failed
	s.over(mut l)
	p.quit()
	served.wait() // its program is stopped, whole group, before the next round
	reader.wait()
	if !stopped {
		s.say('connection lost: ${<-lost}')
	}
	return stopped
}

// config says `hello` on a new live connection, reads the answer of the hub and opens the candle port it names.
fn (mut s Spoke) config(mut l Link) !SpokeCfg {
	l.emit(s.hello('live'))!
	m := l.next(hub_hello_s)!
	if m.ev != 'config' {
		return error('"${m.ev}" before config')
	}
	cfg := json2.decode[SpokeCfg](m.body) or { return error('bad config: ${err.msg()}') }
	s.open_candles(cfg.candles_port)!
	return cfg
}

// hello is the first message of a connection of this Mac.
fn (s &Spoke) hello(use string) Msg {
	return Msg{
		ev:   'hello'
		body: json2.encode(PlaceHello{
			use:    use
			name:   s.name
			cores:  runtime.nr_cpus()
			places: s.places
		})
	}
}

// begin opens a round with the hub at addr and returns its number.
fn (mut s Spoke) begin(addr string) int {
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	s.addr = addr
	s.round++
	return s.round
}

// over ends the round: no dial succeeds any more, and its Links are closed. A hub that vanished without a word would
// otherwise leave the threads of its relays waiting for ever.
fn (mut s Spoke) over(mut live Link) {
	s.mu.lock()
	s.addr = ''
	s.pages = 0
	mut links := s.links.clone()
	links << s.pagel
	s.links.clear()
	s.pagel.clear()
	s.mu.unlock()
	live.close()
	for mut l in links {
		l.close()
	}
}

// hub returns the address of the hub during that round; an error once it is over.
fn (mut s Spoke) hub(round int) !string {
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	if s.addr == '' || s.round != round {
		return error('no hub')
	}
	return s.addr
}

// dial opens a `candles` or `page` Link of that round, says `hello` on it and keeps it for over. The Links that have ended
// are forgotten here, so the list stays as short as the requests in progress.
fn (mut s Spoke) dial(use string, round int) !&Link {
	mut l := link_dial(s.hub(round)!, s.key)!
	l.emit(s.hello(use)) or {
		l.close()
		return err
	}
	s.mu.lock()
	alive := s.addr != '' && s.round == round
	if alive {
		if use == 'page' {
			s.pagel = spoke_keep(s.pagel, l)
		} else {
			s.links = spoke_keep(s.links, l)
		}
	}
	s.mu.unlock()
	if !alive {
		l.close()
		return error('no hub')
	}
	return l
}

// spoke_keep is the Links of `all` that have not ended, plus l.
fn spoke_keep(all []&Link, l &Link) []&Link {
	mut kept := []&Link{cap: all.len + 1}
	for x in all {
		if !x.is_dead() {
			kept << x
		}
	}
	kept << l
	return kept
}

// dial_page is dial for a `page` Link of the set of slots `set` (serve_pages): it tries again every second as long as the
// round lasts and the program it serves answers, because an error ends the slot of relay_page for good.
fn (mut s Spoke) dial_page(round int, set int) !&Link {
	for {
		s.page_set(round, set)!
		mut l := s.dial('page', round) or {
			time.sleep(spoke_retry_ms * time.millisecond)
			continue
		}
		// the program may have stopped while it was dialed: its Links were closed then, but not one kept after that
		s.page_set(round, set) or {
			l.close()
			return err
		}
		return l
	}
	return error('no hub')
}

// page_set is an error once the round is over or the set of page slots `set` is no longer the current one.
fn (mut s Spoke) page_set(round int, set int) ! {
	s.hub(round)!
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	if s.pages != set {
		return error('no program answers')
	}
}

// open_candles listens on the candle port of this Mac; the one of an earlier round stays open when it is the same, else it
// is closed. A request that comes while there is no hub is closed at once. When the hub gives this Mac a copy of Candlesourcd
// (copy.v), the candle router (candles.v) answers settled ranges from it; otherwise the bytes are relayed as they are.
fn (mut s Spoke) open_candles(port int) ! {
	if port == s.candles_port {
		return
	}
	if !isnil(s.candles) {
		s.candles.close() or {}
		s.candles = unsafe { nil }
		s.candles_port = 0
	}
	if port == 0 {
		return
	}
	router := candle_router_new(os.join_path(s.logs, candles_log_name), fn [mut s] () bool {
		return !isnil(s.copy) && s.copy.listed()
	}, fn [mut s] () ?CopyActive {
		if isnil(s.copy) {
			return none
		}
		return s.copy.active()
	})
	s.candles = relay_candles_routed(port, fn [mut s] () !&Link {
		s.mu.lock()
		round := s.round
		s.mu.unlock()
		return s.dial('candles', round)
	}, router) or { return error('candle port ${port}: ${err.msg()}') }
	s.candles_port = port
	// the programs of the jobs must not inherit it: one that outlives a killed spoke would keep the port busy
	C.fcntl(s.candles.sock.handle, C.F_SETFD, C.FD_CLOEXEC)
}

// spoke_alive makes the message `alive`: load, free memory, running jobs with their memory (one ps call when a job
// runs, place.v sample_memory), idle time between two jobs, and the metrics of this Mac for the choice of the hub.
fn spoke_alive(mut p Places, mut sensor MetricsSensor) Msg {
	mm := sensor.read(place_now())
	p.sample_memory()
	return Msg{
		ev:   'alive'
		body: json2.encode(SpokeAlive{
			load:        mm.load
			mem_free_mb: mm.mem_free_mb
			jobs:        p.jobs()
			gap_s:       p.gap()
			metrics:     mm
		})
	}
}

// spoke_talk sends `alive` at once and then every second, counted from the start so that no delay adds up. Returns true
// when stop is seen, false when the connection is lost (the reader then says why in `lost`).
fn spoke_talk(mut l Link, mut p Places, lost chan string, stop chan bool) bool {
	step := u64(spoke_alive_ms * time.millisecond)
	mut due := time.sys_mono_now()
	mut sensor := MetricsSensor{} // thermal read now, then every 5 s
	for lost.len == 0 {
		if spoke_stopped(stop) {
			return true
		}
		now := time.sys_mono_now()
		if now >= due {
			l.emit(spoke_alive(mut p, mut sensor)) or {
				l.close() // wakes the reader
				return false
			}
			due += step
			if due <= now {
				due = now + step // more than a second late (very busy Mac): no burst to catch up
			}
		}
		time.sleep(spoke_tick_ms * time.millisecond)
	}
	return false
}

// spoke_hear reads the hub until the connection is cut or silent for 10 s, then closes it and gives the reason to `lost`.
fn spoke_hear(mut l Link, mut p Places, lost chan string) {
	for {
		m := l.next(spoke_silence_s) or {
			lost <- spoke_why(err)
			break
		}
		spoke_answer(mut l, mut p, m) or {
			lost <- err.msg()
			break
		}
	}
	l.close()
}

// spoke_answer treats one message of the hub. `released` = the job had not started and will not; `kept` = it has started,
// or it is not here. An unknown event is an error, as in place.v: hub and spoke run the same version.
fn spoke_answer(mut l Link, mut p Places, m Msg) ! {
	match m.ev {
		'alive' {}
		'release' {
			ev := if p.release(m.job, m.att) { 'released' } else { 'kept' }
			l.emit(Msg{ ev: ev, job: m.job, att: m.att })!
		}
		'stop' {
			p.stop_jobs()
		}
		else {
			return error('unknown event "${m.ev}"')
		}
	}
}

// spoke_why puts the end of a connection in words; a plain end of the connection comes without any.
fn spoke_why(err IError) string {
	if link_idle(err) {
		return 'silent for ${spoke_silence_s} s'
	}
	return if err.msg() == '' { 'closed by the hub' } else { err.msg() }
}
