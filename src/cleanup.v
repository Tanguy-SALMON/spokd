// cleanup.v: the optional "cleanup" command of spokd.json (PLAN-BALANCE.md, "freemem after every job"). The hub sends it to the
// spokes in `config` (spoke_cfg in hub.v); the hub itself never runs it. A spoke runs it after each job ends (place.v end_group),
// in the background, one at a time: a job that ends while it runs or waits to run asks for nothing more. It runs in the home
// folder with the environment of spokd, its output appended to ~/.spokd/logs/<name>/cleanup.log, and it is stopped, whole
// process group, after 2 minutes. A failure (for example a Mac without the file the command sources) is said once.
// One thread, started at the first cleanup asked for, ended by finish: never one per job (each ended thread keeps ~16 KB).
// Where it is wired: spoke.v (spoke_run makes it, turn gives it the command of the hub), place.v (end_group). Tests: cleanup_test.v.
module main

import os
import sync
import time

// A cleanup that runs longer than this is stopped, its whole group (PLAN-BALANCE.md asks 2 minutes).
const cleanup_timeout_s = 120.0

// How often the thread looks whether the command has ended, its time is over, or spokd stops.
const cleanup_poll_ms = 50

// Log of the command, in the log folder of the spoke (~/.spokd/logs/<name>).
const cleanup_log = 'cleanup.log'

// Cleanup is the cleanup of one spoke. Every field after `mu` is guarded by it; the thread never holds it during a wait.
@[heap]
struct Cleanup {
	name string // of the spoke: the hub (jobs_hub_name) never runs one
	log  string
	dir  string // where the command runs: the home folder
mut:
	mu        &sync.Mutex = sync.new_mutex()
	cmd       string // the command of the hub, '' = none (none configured, or a hub of an older version)
	busy      bool   // one is asked for or runs: a job that ends now asks for nothing more
	started   bool   // the thread runs
	quit      bool   // finish was called
	kicks     chan bool = chan bool{cap: 1}
	proc      &Proc     = unsafe { nil } // the command running now
	runs      int    // cleanups that ended (for the tests)
	said      string // the last trouble printed: once, not after every job
	timeout_s f64 = cleanup_timeout_s // shortened in the tests
	ths       []thread
}

// cleanup_new makes the cleanup of the spoke `name`, whose logs are in `logs`. Nothing runs until set gives a command.
fn cleanup_new(name string, logs string) &Cleanup {
	return &Cleanup{
		name: name
		log:  os.join_path(logs, cleanup_log)
		dir:  os.home_dir()
	}
}

// set takes the command the hub sent in `config` ('' = none). Ignored on the hub itself: it never runs a cleanup.
fn (mut c Cleanup) set(cmd string) {
	c.mu.lock()
	defer {
		c.mu.unlock()
	}
	c.cmd = if c.name == jobs_hub_name { '' } else { cmd.trim_space() }
}

// kick asks for one cleanup, after a job ended. Nothing when there is no command, or one is already asked for or running.
// It never waits: the runner of the place calls it between two jobs.
fn (mut c Cleanup) kick() {
	c.mu.lock()
	defer {
		c.mu.unlock()
	}
	if c.cmd == '' || c.busy || c.quit {
		return
	}
	c.busy = true
	if !c.started {
		c.started = true
		c.ths << spawn c.loop()
	}
	c.kicks.try_push(true) // cap 1 and busy was false: there is room
}

// loop is the one thread: it runs a cleanup each time one is asked for, until finish closes the channel.
fn (mut c Cleanup) loop() {
	for {
		_ := <-c.kicks or { return }
		c.mu.lock()
		cmd := c.cmd
		quit := c.quit
		c.mu.unlock()
		if quit {
			return
		}
		if cmd != '' {
			c.run(cmd)
		}
		c.mu.lock()
		c.busy = false
		c.runs++
		c.mu.unlock()
	}
}

// run starts the command and waits for it, at most timeout_s; then it is stopped, whole group, as it is when spokd stops.
fn (mut c Cleanup) run(cmd string) {
	os.mkdir_all(os.dir(c.log)) or {}
	mut p := proc_start(cmd, c.dir, map[string]string{}, c.log) or {
		c.say('cannot start: ${err.msg()}')
		return
	}
	c.mu.lock()
	c.proc = p
	timeout := c.timeout_s
	c.mu.unlock()
	end := place_now() + timeout
	mut why := ''
	for !serve_ended(p) {
		c.mu.lock()
		quit := c.quit
		c.mu.unlock()
		if quit {
			why = 'stopped with spokd'
			break
		}
		if place_now() >= end {
			why = 'stopped after ${int(timeout)} s'
			break
		}
		time.sleep(cleanup_poll_ms * time.millisecond)
	}
	if why != '' {
		p.stop()
	}
	code := p.wait()
	p.end_group() // what it left in its group goes too
	c.mu.lock()
	c.proc = unsafe { nil }
	c.mu.unlock()
	if why == '' && code == 0 {
		return
	}
	if why == '' {
		why = 'failed (exit code ${code})'
	}
	c.say('${why}; log ${c.log}')
}

// say prints a trouble of the cleanup once, as long as it stays the same (a Mac without the file fails after every job).
fn (mut c Cleanup) say(what string) {
	c.mu.lock()
	again := c.said == what
	c.said = what
	c.mu.unlock()
	if !again {
		eprintln('spoke ${c.name}: cleanup: ${what}')
	}
}

// finish stops a running cleanup, whole group, and ends the thread; nothing runs after it. Called once, when spokd stops.
fn (mut c Cleanup) finish() {
	c.mu.lock()
	c.quit = true
	c.cmd = ''
	c.mu.unlock()
	c.kicks.close()
	c.ths.wait()
	c.ths.clear()
}

// cleanup_runs is how many cleanups have ended (for the tests).
fn (mut c Cleanup) cleanup_runs() int {
	c.mu.lock()
	defer {
		c.mu.unlock()
	}
	return c.runs
}
