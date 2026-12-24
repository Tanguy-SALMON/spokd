// serve_test.v: tests of serve.v. A hub and a spoke run in this program, on free ports of 127.0.0.1, with a temporary app folder
// and a small shell program to serve; no real app, no other Mac. HOME is a temporary folder, so ~/.spokd of the user is never
// touched. The "pages" address is a listener of the test, opened when a test wants the program to answer there.
module main

import net
import os
import time

const serve_test_key = 'serve-test-key-0123456789abcdef!'.bytes()

// The served program: its pid in `pids` (exec keeps it), then it waits; SERVE_EXIT makes it end after 0.3 s.
const serve_test_prog = 'echo \$\$ >> "\$1/pids"
[ -n "\$2" ] && { sleep 0.3; exit 3; }
exec sleep 600
'

// StRig is a temporary app, its hub and one spoke `a`.
struct StRig {
mut:
	dir   string
	home  string
	cfg   Config
	hub   &Hub = unsafe { nil }
	stop  chan bool
	spoke thread
	web   &net.TcpListener = unsafe { nil } // the program "answering" at pages_to
}

// st_port is a port that is free now.
fn st_port() int {
	mut ln := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	p := ln.addr() or { panic(err) }.port() or { panic(err) }
	ln.close() or {}
	return int(p)
}

// st_rig makes the app and starts the hub; `serve` = the program it serves ('' = none). The spoke is started by begin.
fn st_rig(name string, serve string) !StRig {
	dir := os.real_path(os.temp_dir()) + '/spokd-serve-${name}-${os.getpid()}'
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir + '/app/bin')!
	os.write_file(dir + '/app/bin/prog.sh', serve_test_prog)!
	mut r := StRig{
		dir:  dir
		home: os.home_dir()
		stop: chan bool{cap: 1}
		cfg:  Config{
			root:       dir + '/app'
			pages_port: st_port()
			pages_to:   '127.0.0.1:${st_port()}'
			places:     {
				'hub': 0
				'a':   0
			}
			kinds:      {
				'jobs': Kind{
					run:     'true'
					results: ['out']
				}
			}
			serve:      Kind{
				build: if serve == '' { '' } else { 'echo built >> ${dir}/builds' }
				needs: ['bin']
				run:   serve
			}
		}
	}
	os.setenv('HOME', dir, true)
	r.hub = hub_start(r.cfg, serve_test_key, dir + '/state')!
	r.hub.ps = ['/usr/bin/true']
	return r
}

// begin starts the spoke `a`.
fn (mut r StRig) begin() {
	addr := '127.0.0.1:${r.hub.port}'
	r.spoke = spawn spoke_run('a', fn [addr] () !string {
		return addr
	}, serve_test_key, r.dir + '/a', 0, r.stop)
}

// answer opens the listener at pages_to: every request gets "page <what it sent>".
fn (mut r StRig) answer() ! {
	r.web = net.listen_tcp(.ip, r.cfg.pages_to)!
	C.fcntl(r.web.sock.handle, C.F_SETFD, C.FD_CLOEXEC)
	spawn st_web(mut r.web)
}

// end_spoke stops the spoke and waits for it.
fn (mut r StRig) end_spoke() {
	r.stop <- true
	r.spoke.wait()
}

// finish stops everything and removes the folder.
fn (mut r StRig) finish() {
	r.hub.close()
	if !isnil(r.web) {
		r.web.close() or {}
	}
	os.setenv('HOME', r.home, true)
	os.rmdir_all(r.dir) or {}
}

// pids is the list of the program's starts on the spoke.
fn (r &StRig) pids() []int {
	text := os.read_file(r.dir + '/pids') or { return [] }
	return text.split_into_lines().filter(it != '').map(it.int())
}

// links is the number of `page` Links the hub keeps for the spoke.
fn (r &StRig) links() int {
	mut h := r.hub
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	mut n := 0
	for mut x in h.used {
		n += int(!x.is_dead())
	}
	return n
}

// st_web answers every connection with "page " and what it received, until ln is closed.
fn st_web(mut ln net.TcpListener) {
	for {
		mut c := ln.accept() or { return }
		mut buf := []u8{len: 100}
		n := c.read(mut buf) or { 0 }
		c.write_string('page ${buf[..n].bytestr()}') or {}
		c.close() or {}
	}
}

// st_ask sends a text to a port and returns the answer; '' when the connection is closed at once.
fn st_ask(port int, text string) string {
	mut c := net.dial_tcp('127.0.0.1:${port}') or { return 'no listener' }
	defer {
		c.close() or {}
	}
	c.set_read_timeout(5 * time.second)
	c.write_string(text) or { return '' }
	mut buf := []u8{len: 100}
	n := c.read(mut buf) or { 0 }
	return buf[..n].bytestr()
}

// st_wait polls `ok` every 50 ms for at most `s` seconds.
fn st_wait(s f64, ok fn () bool) bool {
	end := place_now() + s
	for place_now() < end {
		if ok() {
			return true
		}
		time.sleep(50 * time.millisecond)
	}
	return ok()
}

// st_alive tells whether a process exists.
fn st_alive(pid int) bool {
	return pid > 0 && C.kill(pid, 0) == 0
}

fn test_serve_runs_the_program_and_pages_wait_until_it_answers() {
	mut r := st_rig('pages', 'sh bin/prog.sh ${os.real_path(os.temp_dir())}/spokd-serve-pages-${os.getpid()}')!
	r.begin()
	assert st_wait(10, fn [r] () bool {
		return r.pids().len == 1
	}), 'the program runs on the spoke'
	assert os.read_file(r.dir + '/a/bin/prog.sh')! == serve_test_prog, 'its files came from the hub'
	assert os.read_file(r.dir + '/builds')! == 'built\n', 'the hub built it'
	assert os.exists(r.dir + '/.spokd/logs/a/serve.log')
	time.sleep(1500 * time.millisecond)
	assert r.links() == 0, 'it does not answer yet: no page Link'
	assert st_ask(r.cfg.pages_port, '/a') == '', 'no spoke ready: closed at once'
	r.answer()!
	assert st_wait(5, fn [r] () bool {
		return r.links() == 4
	}), 'it answers: 4 page Links'
	assert st_ask(r.cfg.pages_port, '/a') == 'page /a'
	pid := r.pids()[0]
	r.end_spoke()
	assert !st_alive(pid), 'the program ends with the spoke'
	assert st_wait(3, fn [r] () bool {
		return r.links() == 0
	})
	assert st_ask(r.cfg.pages_port, '/b') == '', 'no spoke: closed at once'
	assert !os.exists(r.dir + '/.spokd/tmp/a'), 'no temporary file left'
	r.finish()
}

fn test_serve_starts_the_program_again_after_a_pause_and_when_its_files_change() {
	mut r := st_rig('again', 'sh bin/prog.sh ${os.real_path(os.temp_dir())}/spokd-serve-again-${os.getpid()} \$(cat bin/exit)')!
	os.write_file(r.dir + '/app/bin/exit', 'x')!
	r.begin()
	assert st_wait(10, fn [r] () bool {
		return r.pids().len == 1
	})
	t0 := place_now()
	assert st_wait(10, fn [r] () bool {
		return r.pids().len == 2
	}), 'started again after it ended'
	took := place_now() - t0
	assert took >= serve_restart_s - 1.0, 'too soon: ${took} s'
	// a changed file: the program (running or waiting for its pause) is started at once with the new files, and stays up
	os.write_file(r.dir + '/app/bin/exit', '')!
	assert st_wait(8, fn [r] () bool {
		return os.read_file(r.dir + '/a/bin/exit') or { 'x' } == ''
	}), 'the new file came'
	assert st_wait(8, fn [r] () bool {
		pids := r.pids()
		return pids.len >= 3 && st_alive(pids.last())
	}), 'started with the new files'
	n := r.pids().len
	last := r.pids().last()
	assert r.pids()[..n - 1].all(!st_alive(it)), 'one program at a time'
	r.answer()! // the test program does not listen: the test answers for it once it runs
	assert st_wait(5, fn [r] () bool {
		return r.links() == 4
	})
	assert st_ask(r.cfg.pages_port, '/c') == 'page /c'
	r.end_spoke()
	assert !st_alive(last)
	r.finish()
}

fn test_serve_does_not_start_while_another_program_holds_its_address() {
	mut r := st_rig('taken', 'sh bin/prog.sh ${os.real_path(os.temp_dir())}/spokd-serve-taken-${os.getpid()}')!
	r.answer()! // something else (an old API, a tunnel) answers at pages_to
	r.begin()
	time.sleep(3 * time.second)
	assert r.pids().len == 0, 'not started while the address is taken'
	assert r.links() == 0, 'no page Link to the other program'
	assert st_ask(r.cfg.pages_port, '/a') == '', 'closed at once: Backtestd computes'
	r.web.close() or {}
	r.web = unsafe { nil }
	assert st_wait(8, fn [r] () bool {
		return r.pids().len == 1
	}), 'started once the address is free'
	r.end_spoke()
	r.finish()
}

fn test_serve_none_without_the_entry_and_none_on_the_hub_itself() {
	mut r := st_rig('none', '')!
	r.answer()!
	r.begin()
	mut h := r.hub
	assert st_wait(5, fn [mut h] () bool {
		h.mu.lock()
		defer {
			h.mu.unlock()
		}
		return 'a' in h.macs
	})
	time.sleep(1500 * time.millisecond)
	assert r.links() == 0, 'no program to serve: no page Link'
	assert st_ask(r.cfg.pages_port, '/a') == ''
	assert h.spoke_cfg(PlaceHello{ name: 'a', cores: 2 }, false) == SpokeCfg{0, '', 0, false, 0, '', 0, ''}
	assert !os.exists(r.dir + '/pids')
	r.end_spoke()
	r.finish()
	mut s := st_rig('own', 'exec sleep 600')!
	assert s.hub.spoke_cfg(PlaceHello{ name: 'hub', cores: 2 }, true).serve == false, 'the hub runs its own app'
	assert s.hub.spoke_cfg(PlaceHello{ name: 'a', cores: 2 }, false) == SpokeCfg{s.cfg.candles_port, s.cfg.pages_to, 0, true, 0, '', 0, ''}
	s.finish()
}

// test_serve_the_program_is_restarted_once_when_a_run_ends checks W4 of PLAN-BALANCE.md: when the last job of a run is
// done, the hub sends `serve` with a new count of ended runs, and the spoke restarts its program once (the old one is
// stopped), so the candles it loaded leave memory. Nothing places a job here: the run is set by hand on the list.
fn test_serve_the_program_is_restarted_once_when_a_run_ends() {
	mut r := st_rig('runend', 'sh bin/prog.sh ${os.real_path(os.temp_dir())}/spokd-serve-runend-${os.getpid()}')!
	r.begin()
	assert st_wait(10, fn [r] () bool {
		return r.pids().len == 1
	})
	mut h := r.hub
	h.add('jobs', ['x'])!
	time.sleep(2500 * time.millisecond) // a beat sees the run going
	assert r.pids().len == 1, 'restarted while the run goes on'
	h.mu.lock()
	for mut j in h.jobs.all {
		j.state = .done
	}
	h.mu.unlock()
	assert st_wait(5, fn [r] () bool {
		return r.pids().len == 2
	}), 'not restarted when the run ended'
	first := r.pids()[0]
	assert !st_alive(first), 'the old program still lives'
	time.sleep(3 * time.second)
	assert r.pids().len == 2, 'restarted more than once'
	assert st_alive(r.pids()[1])
	r.end_spoke()
	r.finish()
}
