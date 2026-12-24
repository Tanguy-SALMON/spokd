// proc.v: run one shell program in its own process group, output to a log file.
// Used by the spoke (a job's program) and by the hub (its own jobs). Contract: PLAN.md, "proc.v".
// The programs never outlive this one, even after kill -9: a guard process outside it kills their groups (ProcGuard).
// Tests: proc_test.v. Built on os.Process (use_pgroup = setpgid in the child), nothing else.
module main

import os
import sync
import time

fn C.kill(pid int, sig int) int

fn C.setpgid(pid i32, pgid i32) i32

const proc_sig_term = 15 // polite stop, the program may clean up
const proc_sig_kill = 9 // cannot be caught or ignored
const proc_grace_ms = 2000 // time given to TERM before KILL (contract: 2 s)
const proc_poll_ms = 5 // how often stop looks whether the group is empty
const proc_tail_bytes = 4096 // last_line reads at most this many bytes of the log end
const proc_line_max = 200 // last_line returns at most this many characters
const proc_reason_bytes = 16384 // reason_line reads at most this many bytes: a V backtrace after the panic line fits

// The guard: it keeps the last complete line of its input, the groups that live now. The input ends when this program is
// gone, however it ended; then the guard kills them. KILL at once: the results of an interrupted job are never used, and a
// new spokd may already be starting the same jobs in the same folders.
const proc_guard_script = 'k=; while read -r l; do k=\$l; done; for g in \$k; do kill -9 -- "-\$g"; done'

// ProcGuard is the guard process and the groups it was told; one for the whole program, hence a constant.
@[heap]
struct ProcGuard {
mut:
	mu     &sync.Mutex = sync.new_mutex()
	sh     &os.Process = unsafe { nil }
	groups []int
}

const proc_guard = &ProcGuard{}

// proc_guard_update adds a group (0 = none), forgets the empty ones and tells the guard, which is started when there is none
// or when it was killed. Call it with 0 before any socket is opened: a child inherits the open sockets.
fn proc_guard_update(group int) {
	mut g := unsafe { proc_guard }
	g.mu.lock()
	defer { g.mu.unlock() }
	if group > 0 {
		g.groups << group
	}
	// an empty group leaves the list, so its number is never killed when the system gives it to another program
	g.groups = g.groups.filter(C.kill(-it, 0) == 0)
	line := g.groups.map(it.str()).join(' ') + '\n'
	if !isnil(g.sh) {
		if g.tell(line) {
			return
		}
		g.sh.wait() // it has ended, nobody reads the pipe any more
		g.sh.close()
	}
	g.sh = os.new_process('/bin/sh')
	g.sh.set_args(['-c', proc_guard_script])
	g.sh.use_pgroup = true // Ctrl-C and launchd end the group of spokd: the guard must outlive it
	g.sh.use_stdio_ctl = true // its input is a pipe that no other child inherits
	g.sh.run()
	if g.sh.pid <= 0 {
		g.sh.close()
		g.sh = unsafe { nil } // never wait for or signal the number -1: that means every process
		eprintln('proc: no guard: the programs would outlive a killed spokd')
		return
	}
	// a dead guard must be an error of write, not a signal that ends this program
	C.fcntl(g.sh.stdio_fd[0], C.F_SETNOSIGPIPE, 1)
	g.tell(line) // killed already: the next update sees it and starts another
}

// tell writes one line to the guard; false when it is gone.
fn (g &ProcGuard) tell(line string) bool {
	return C.write(g.sh.stdio_fd[0], line.str, line.len) == line.len
}

// Proc is one running program. wait() and stop() may be called from different threads.
@[heap]
pub struct Proc {
mut:
	mu       sync.Mutex
	proc     &os.Process = unsafe { nil }
	pid      int // also the process group id
	log      string
	code     int
	finished bool      // the leader has ended and was reaped (no zombie)
	gone     bool      // the whole group is empty: stop has nothing left to do
	done     chan bool // closed by the reaper thread when the leader ends
}

// proc_start runs `/bin/sh -c cmd` in folder `dir`, with the current environment plus `env`.
// Output and errors are appended to `log` (created when absent). The program gets its own
// process group so stop reaches its children. A reaper thread collects the exit status at once,
// so a finished program never stays a zombie. Returns an error when `dir` or the folder of
// `log` does not exist, or when the program cannot be started.
pub fn proc_start(cmd string, dir string, env map[string]string, log string) !&Proc {
	if !os.is_dir(dir) {
		return error('proc: folder "${dir}" does not exist')
	}
	log_abs := os.abs_path(log)
	if !os.is_dir(os.dir(log_abs)) {
		return error('proc: folder of the log "${log_abs}" does not exist')
	}
	mut all := os.environ()
	for k, v in env {
		all[k] = v
	}
	mut sp := os.new_process('/bin/sh')
	// $0 = log, $1 = cmd: no quoting of the command or the path is ever needed.
	sp.set_args(['-c', 'exec >>"\$0" 2>&1; eval "\$1"', log_abs, cmd])
	sp.set_work_folder(dir)
	sp.set_environment(all)
	sp.use_pgroup = true
	sp.run()
	if sp.pid <= 0 || sp.status != .running {
		return error('proc: cannot start "${cmd}": ${sp.err}')
	}
	// the child does the same; here too, because the guard looks at the group at once
	C.setpgid(sp.pid, sp.pid)
	proc_guard_update(sp.pid)
	mut p := &Proc{
		proc: sp
		pid:  sp.pid
		log:  log_abs
		done: chan bool{}
	}
	spawn p.reap()
	return p
}

// reap waits for the leader (blocking, no CPU), records its code and wakes every wait().
fn (mut p Proc) reap() {
	p.proc.wait()
	p.mu.lock()
	p.code = p.proc.code // 128 + signal when killed
	p.finished = true
	p.mu.unlock()
	p.done.close()
	proc_guard_update(0)
}

// wait blocks until the program ends and returns its exit code (128 + signal when killed).
// It can be called again and from several threads: the answer stays the same.
pub fn (mut p Proc) wait() int {
	_ := <-p.done
	p.mu.lock()
	defer { p.mu.unlock() }
	return p.code
}

// last_line returns the last non-empty line printed so far, at most 200 characters (longer
// lines are cut at the start of the line). Only the last 4 KB of the log are read.
// A carriage return also ends a line, so a progress bar shows its newest state.
pub fn (p &Proc) last_line() string {
	text := proc_tail(p.log, proc_tail_bytes)
	for part in text.split_any('\n\r').reverse() {
		line := part.trim_space()
		if line != '' {
			r := line.runes()
			return if r.len > proc_line_max { r[..proc_line_max].string() } else { line }
		}
	}
	return ''
}

// reason_line is why a failed program ended, for `failed`: the last panic or error line among the last 16 KB of the log
// ("V panic: ...", "error: ...", "... error: ..."), at most 200 characters; else last_line. A V program that panics prints
// its backtrace after the message and ends with a hint ("build with `-g` to see ..."), which says nothing of the failure.
pub fn (p &Proc) reason_line() string {
	text := proc_tail(p.log, proc_reason_bytes)
	for part in text.split_any('\n\r').reverse() {
		line := part.trim_space()
		if proc_is_reason(line) {
			r := line.runes()
			return if r.len > proc_line_max { r[..proc_line_max].string() } else { line }
		}
	}
	return p.last_line()
}

// proc_is_reason is true for a line that says why a program failed: a V panic, or a line that begins with or holds
// "error:" (any case), or begins with "fatal".
fn proc_is_reason(line string) bool {
	low := line.to_lower()
	return line.starts_with('V panic:') || low.starts_with('panic:') || low.starts_with('error')
		|| low.contains('error:') || low.starts_with('fatal')
}

// proc_tail is the last n_max bytes of the file at path; '' when it cannot be read.
fn proc_tail(path string, n_max int) string {
	mut f := os.open(path) or { return '' }
	defer { f.close() }
	size := i64(os.file_size(path)) // a log may be larger than 2 GB: never an int
	n := int(if size < n_max { size } else { i64(n_max) })
	f.seek(size - n, .start) or { return '' }
	mut buf := []u8{len: n}
	got := f.read(mut buf) or { return '' }
	return buf[..got].bytestr()
}

// group_alive says whether any process of the group still exists (a zombie counts).
fn (p &Proc) group_alive() bool {
	return C.kill(-p.pid, 0) == 0
}

// stop_wait polls until the group is empty or `ms` milliseconds passed; true when empty.
fn (mut p Proc) stop_wait(ms int) bool {
	mut left := ms
	for p.group_alive() {
		if left <= 0 {
			return false
		}
		time.sleep(proc_poll_ms * time.millisecond)
		left -= proc_poll_ms
	}
	return true
}

// end_group is called once the leader has ended (wait returned): a child it left behind in its process group (a `cmd &`,
// a helper that outlived it) is stopped like stop does, TERM then KILL after 2 s. Returns true when nothing of the group
// lives any more (PLAN-BALANCE.md "Nothing left after a job"). An empty group is not signalled: its number may already
// belong to another program.
pub fn (mut p Proc) end_group() bool {
	if p.group_alive() {
		p.stop()
	}
	return !p.group_alive()
}

// stop sends TERM to the whole group, then KILL to what is still there after 2 s, and returns
// once the group is empty. Safe to call twice, from another thread than wait(), and after the end
// (children that outlived the leader are still stopped).
pub fn (mut p Proc) stop() {
	p.mu.lock()
	already := p.gone
	p.mu.unlock()
	if already {
		return
	}
	C.kill(-p.pid, proc_sig_term)
	if !p.stop_wait(proc_grace_ms) {
		C.kill(-p.pid, proc_sig_kill)
		p.stop_wait(1000)
	}
	p.mu.lock()
	p.gone = true
	p.mu.unlock()
	proc_guard_update(0)
}
