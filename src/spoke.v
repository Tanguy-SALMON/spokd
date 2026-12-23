// spoke.v: the life of one Mac that lends its processor (PLAN.md, "spoke.v"; SPOKD.md sections 2 to 4).
// It finds the hub, keeps ONE `live` connection to it, says `alive` every second (also without work), and comes back by
// itself after a cut. The work itself is in place.v (one connection per place), the candles and the pages in relay.v.
// One connection is one round: find, dial, `hello`, new places, `alive` until the cut, then everything of that round is
// closed and the next round starts 1 s later. The places have no heartbeat of their own, so they never outlive their round.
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

// SpokeCfg says which relays this Mac runs: the port its programs ask for candles, and the address of its own Backtestd.
pub struct SpokeCfg {
pub:
	candles_port int    // 0 = no candle relay (the hub itself)
	pages_to     string // '' = no pages
}

// SpokeAlive is the body of `alive` from a spoke.
struct SpokeAlive {
	load        f64
	mem_free_mb int
	jobs        []PlaceJob
	gap_s       f64
}

// Spoke is what the threads of one spoke share. addr, round and links are guarded by mu, never held during a wait.
@[heap]
struct Spoke {
	name   string
	key    []u8
	root   string
	tmp    string
	logs   string
	places int
	cfg    SpokeCfg
mut:
	candles &net.TcpListener = unsafe { nil } // opened once, kept from round to round
	said    string // last trouble printed: once, not every second (thread of spoke_run only)
	mu      &sync.Mutex = sync.new_mutex()
	addr    string  // the hub, while the live connection stands; '' = no hub
	round   int     // number of the current round
	links   []&Link // `candles` and `page` Links of this round, closed with it
}

// spoke_run lends this Mac to the hub until `stop` gets a value or is closed; it returns when its programs are stopped and
// its connections closed. find gives the address of the hub ("host:port") and must return within a few seconds, because
// stop is not seen while it searches. root is the folder of the app on this Mac, made when absent.
pub fn spoke_run(name string, find fn () !string, key []u8, root string, places int, cfg SpokeCfg, stop chan bool) {
	base := os.join_path(os.home_dir(), '.spokd')
	folder := name.replace('/', '_')
	mut s := &Spoke{
		name:   name
		key:    key
		root:   root
		tmp:    os.join_path(base, 'tmp', folder)
		logs:   os.join_path(base, 'logs', folder)
		places: places
		cfg:    cfg
	}
	mut awake := spoke_keep_awake() // before any socket is opened: a child inherits the open sockets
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
	os.rmdir_all(s.tmp) or {}
	awake.signal_kill()
	awake.wait()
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

// spoke_keep_awake starts `caffeinate -s -w <this program>`: this Mac does not sleep while it is plugged in and this
// program lives. It ends by itself when this program dies, even killed.
fn spoke_keep_awake() &os.Process {
	mut p := os.new_process('/usr/bin/caffeinate')
	p.set_args(['-s', '-w', os.getpid().str()])
	p.run()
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
	s.open_candles()!
	addr := find()!
	if spoke_stopped(stop) {
		return true
	}
	mut l := link_dial(addr, s.key)!
	l.emit(s.hello('live')) or {
		l.close()
		return err
	}
	round := s.begin(addr)
	mut p := places_new(s.root, s.tmp, s.logs)
	p.name = s.name
	p.work(fn [mut s, round] () !&Link {
		return link_dial(s.hub(round)!, s.key)
	}, s.places)
	if s.cfg.pages_to != '' {
		relay_page(fn [mut s, round] () !&Link {
			return s.dial_page(round)
		}, s.cfg.pages_to)
	}
	eprintln('spoke ${s.name}: connected to ${addr}')
	s.said = ''
	lost := chan string{cap: 1}
	reader := spawn spoke_hear(mut l, mut p, lost)
	stopped := spoke_talk(mut l, mut p, lost, stop)
	// the hub hears the cut first, so it puts our jobs back on its list instead of reading that they failed
	s.over(mut l)
	p.quit()
	reader.wait()
	if !stopped {
		s.say('connection lost: ${<-lost}')
	}
	return stopped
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
	mut links := s.links.clone()
	s.links.clear()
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
		mut kept := []&Link{cap: s.links.len + 1}
		for mut x in s.links {
			if !x.is_dead() {
				kept << x
			}
		}
		kept << l
		s.links = kept
	}
	s.mu.unlock()
	if !alive {
		l.close()
		return error('no hub')
	}
	return l
}

// dial_page is dial for a `page` Link: it tries again every second as long as the round lasts, because an error ends the
// slot of relay_page for good.
fn (mut s Spoke) dial_page(round int) !&Link {
	for {
		return s.dial('page', round) or {
			s.hub(round)!
			time.sleep(spoke_retry_ms * time.millisecond)
			continue
		}
	}
	return error('no hub')
}

// open_candles listens on the candle port of this Mac, once. A request that comes while there is no hub is closed at once.
fn (mut s Spoke) open_candles() ! {
	if s.cfg.candles_port == 0 || !isnil(s.candles) {
		return
	}
	s.candles = relay_candles(s.cfg.candles_port, fn [mut s] () !&Link {
		s.mu.lock()
		round := s.round
		s.mu.unlock()
		return s.dial('candles', round)
	}) or { return error('candle port ${s.cfg.candles_port}: ${err.msg()}') }
	// the programs of the jobs must not inherit it: one that outlives a killed spoke would keep the port busy
	C.fcntl(s.candles.sock.handle, C.F_SETFD, C.FD_CLOEXEC)
}

// spoke_alive makes the message `alive`: load, free memory, running jobs, idle time between two jobs.
fn spoke_alive(mut p Places) Msg {
	return Msg{
		ev:   'alive'
		body: json2.encode(SpokeAlive{
			load:        spoke_load()
			mem_free_mb: spoke_mem_free_mb()
			jobs:        p.jobs()
			gap_s:       p.gap()
		})
	}
}

// spoke_talk sends `alive` at once and then every second, counted from the start so that no delay adds up. Returns true
// when stop is seen, false when the connection is lost (the reader then says why in `lost`).
fn spoke_talk(mut l Link, mut p Places, lost chan string, stop chan bool) bool {
	step := u64(spoke_alive_ms * time.millisecond)
	mut due := time.sys_mono_now()
	for lost.len == 0 {
		if spoke_stopped(stop) {
			return true
		}
		now := time.sys_mono_now()
		if now >= due {
			l.emit(spoke_alive(mut p)) or {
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
