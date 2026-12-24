// proc_test.v: tests of proc.v (start a program, exit code, live last line, stop kills the whole group).
module main

import os
import time

// testsuite_begin: started again by a test with PROC_TEST_KID, this program starts three programs and waits to be killed.
// The first has a child and both ignore TERM; the second has already ended; the third starts after the guard was killed.
fn testsuite_begin() {
	d := os.getenv('PROC_TEST_KID')
	if d == '' {
		return
	}
	log := os.join_path(d, 'log')
	pidf := os.join_path(d, 'pids')
	proc_start('trap "" TERM; sleep 63 & echo \$\$ \$! >> ${pidf}; wait', d, {}, log) or { panic(err) }
	mut short := proc_start('exit 0', d, {}, log) or { panic(err) }
	short.wait()
	os.system_args(['pkill', '-9', '-P', os.getpid().str(), '-f', 'read -r'])
	proc_start('sleep 64 & echo \$\$ \$! >> ${pidf}; wait', d, {}, log) or { panic(err) }
	time.sleep(60 * time.second)
	exit(0)
}

// proc_tmp makes an empty folder for one test; the caller removes it.
fn proc_tmp(name string) string {
	d := os.join_path(os.temp_dir(), 'spokd-proc-test-${name}-${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

// proc_alive says whether a process with this pid exists (a zombie counts as existing).
fn proc_alive(pid int) bool {
	return os.system_args(['kill', '-0', pid.str()]) == 0
}

// proc_zombie says whether the pid is a zombie (state Z in ps).
fn proc_zombie(pid int) bool {
	r := os.exec(['ps', '-o', 'stat=', '-p', pid.str()])
	return r.output.trim_space().starts_with('Z')
}

fn test_exit_0() {
	d := proc_tmp('e0')
	defer { os.rmdir_all(d) or {} }
	mut p := proc_start('echo hello', d, {}, os.join_path(d, 'log'))!
	c1 := p.wait()
	assert c1 == 0
	assert os.read_file(os.join_path(d, 'log'))!.trim_space() == 'hello'
}

fn test_exit_3() {
	d := proc_tmp('e3')
	defer { os.rmdir_all(d) or {} }
	mut p := proc_start('echo oops 1>&2; exit 3', d, {}, os.join_path(d, 'log'))!
	c2 := p.wait()
	assert c2 == 3
	assert os.read_file(os.join_path(d, 'log'))!.contains('oops') // errors go to the log too
	c3 := p.wait()
	assert c3 == 3 // a second wait gives the same answer
}

fn test_killed_by_signal() {
	d := proc_tmp('sig')
	defer { os.rmdir_all(d) or {} }
	mut p := proc_start('kill -9 \$\$', d, {}, os.join_path(d, 'log'))!
	c4 := p.wait()
	assert c4 == 128 + 9
}

fn test_missing_folder_is_an_error() {
	d := proc_tmp('nodir')
	defer { os.rmdir_all(d) or {} }
	if _ := proc_start('echo x', os.join_path(d, 'absent'), {}, os.join_path(d, 'log')) {
		assert false, 'a missing folder must be an error'
	}
}

fn test_runs_in_folder_with_env_and_appends() {
	d := proc_tmp('env')
	defer { os.rmdir_all(d) or {} }
	log := os.join_path(d, 'log')
	os.write_file(log, 'before\n')!
	mut p := proc_start('pwd; echo "\$SPOKD_X \$HOME"', d, {
		'SPOKD_X': 'val 1'
	}, log)!
	c5 := p.wait()
	assert c5 == 0
	t := os.read_file(log)!
	assert t.starts_with('before\n') // appended, not truncated
	assert t.contains(os.real_path(d))
	assert t.contains('val 1 ${os.getenv('HOME')}') // current environment plus env
}

fn test_last_line_live() {
	d := proc_tmp('live')
	defer { os.rmdir_all(d) or {} }
	mut p := proc_start('echo one; echo two; echo; sleep 30', d, {}, os.join_path(d, 'log'))!
	mut seen := ''
	for _ in 0 .. 200 {
		seen = p.last_line()
		if seen == 'two' {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert seen == 'two' // last NON-EMPTY line, while the program still runs
	p.stop()
	c6 := p.wait()
	assert c6 == 128 + 15
}

fn test_last_line_limits() {
	d := proc_tmp('lim')
	defer { os.rmdir_all(d) or {} }
	// 100 KB of text then a long line: only the end of the log is read, the line is cut at 200.
	long := 'b'.repeat(500)
	mut p := proc_start('head -c 100000 /dev/zero | tr "\\0" "a"; echo; echo ${long}', d, {}, os.join_path(d, 'log'))!
	c7 := p.wait()
	assert c7 == 0
	assert p.last_line().len == 200
	assert p.last_line().starts_with('bbb')
}

fn test_child_of_child_is_gone_after_stop() {
	d := proc_tmp('tree')
	defer { os.rmdir_all(d) or {} }
	pidf := os.join_path(d, 'pids')
	// the program starts a shell which starts a sleep which ignores TERM (needs the KILL after 2 s)
	cmd := 'sh -c \'trap "" TERM; sleep 61 & echo \$! >> ${pidf}; wait\' & echo \$! >> ${pidf}; sleep 62; wait'
	mut p := proc_start(cmd, d, {}, os.join_path(d, 'log'))!
	mut pids := []int{}
	for _ in 0 .. 300 {
		pids = os.read_lines(pidf) or { [] }.map(it.int())
		if pids.len >= 2 {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert pids.len == 2
	for pid in pids {
		assert proc_alive(pid)
	}
	t0 := time.now()
	p.stop()
	took := time.since(t0)
	for pid in pids {
		assert !proc_alive(pid), 'process ${pid} survived stop'
	}
	assert took < 4 * time.second
	p.stop() // twice is safe
	p.wait()
	p.stop() // after the end is safe
}

fn test_stop_after_end_and_twice() {
	d := proc_tmp('late')
	defer { os.rmdir_all(d) or {} }
	mut p := proc_start('exit 0', d, {}, os.join_path(d, 'log'))!
	c8 := p.wait()
	assert c8 == 0
	p.stop()
	p.stop()
	c9 := p.wait()
	assert c9 == 0
}

fn test_wait_reacts_fast_and_idle() {
	d := proc_tmp('fast')
	defer { os.rmdir_all(d) or {} }
	mut p := proc_start('sleep 0.5', d, {}, os.join_path(d, 'log'))!
	t0 := time.now()
	c10 := p.wait()
	assert c10 == 0
	took := time.since(t0)
	assert took >= 400 * time.millisecond
	// 20 ms reaction + start of sh and sleep; 40 ms spare for a loaded machine
	assert took < 560 * time.millisecond, 'wait took ${took} for a 0.5 s program'
}

fn test_50_short_programs_and_no_zombie() {
	d := proc_tmp('many')
	defer { os.rmdir_all(d) or {} }
	pidf := os.join_path(d, 'pids')
	t0 := time.now()
	for i in 0 .. 50 {
		// the program writes its own pid (the shell is the leader, no exec of another program)
		mut p := proc_start('echo run ${i}; echo \$\$ >> ${pidf}', d, {}, os.join_path(d, 'log'))!
		c11 := p.wait()
		assert c11 == 0
	}
	pids := os.read_lines(pidf)!.map(it.int())
	assert pids.len == 50
	per := f64(time.since(t0).milliseconds()) / 50.0
	eprintln('proc: 50 starts, ${per:.1f} ms per start+wait')
	assert per < 200
	for pid in pids {
		assert !proc_zombie(pid), 'zombie ${pid}'
	}
	assert os.read_lines(os.join_path(d, 'log'))!.len == 50
}

// test_last_line_of_a_log_over_2_gb: the log is a sparse file of 4 GB (no real disk use); the program
// appends one line to it and last_line must read the end, not overflow an int offset.
fn test_last_line_of_a_log_over_2_gb() {
	d := proc_tmp('big')
	defer { os.rmdir_all(d) or {} }
	log := os.join_path(d, 'log')
	os.write_file(log, 'start\n')!
	os.truncate(log, u64(4) * 1024 * 1024 * 1024)!
	mut p := proc_start('yes filler | head -n 1000; echo the-end-line', d, {}, log)!
	code := p.wait()
	assert code == 0
	line := p.last_line()
	assert line == 'the-end-line', 'last_line: "${line}"'
	assert os.file_size(log) > u64(4) * 1024 * 1024 * 1024
}

// test_programs_die_with_a_killed_spokd: nothing can clean up after kill -9, so the guard outside this program must do it.
fn test_programs_die_with_a_killed_spokd() {
	d := proc_tmp('kid')
	defer { os.rmdir_all(d) or {} }
	mut env := os.environ()
	env['PROC_TEST_KID'] = d
	mut kid := os.new_process(os.executable())
	kid.set_environment(env)
	kid.run()
	mut pids := []int{}
	for _ in 0 .. 1000 {
		pids = (os.read_file(os.join_path(d, 'pids')) or { '' }).fields().map(it.int())
		if pids.len >= 4 {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	alive := pids.filter(proc_alive(it))
	kid.signal_kill()
	kid.wait()
	t0 := time.now()
	mut left := pids.clone()
	for left.len > 0 && time.since(t0) < 2 * time.second {
		time.sleep(10 * time.millisecond)
		left = left.filter(proc_alive(it))
	}
	println('killed: ${pids.len} processes gone in ${time.since(t0).milliseconds()} ms')
	for pid in left {
		C.kill(pid, proc_sig_kill)
	}
	assert pids.len == 4 && alive == pids, 'started ${pids}, alive before the kill ${alive}'
	assert left.len == 0, 'still running after the kill: ${left}'
}

// test_reason_line_is_the_panic_not_the_backtrace_hint: a V program that panics prints its message, then the backtrace, then
// a hint; the reason of the failure is the message. Without such a line it is the last line.
fn test_reason_line_is_the_panic_not_the_backtrace_hint() {
	d := proc_tmp('reason')
	defer { os.rmdir_all(d) or {} }
	mut p := proc_start('echo working; echo "V panic: no bars for SPY"; echo " v hash: f49c872"; echo "0   job  0x0000000100 main__main + 52"; echo "(build with \\`-g\\` to see the .v line of every frame)"; exit 1',
		d, {}, os.join_path(d, 'log'))!
	code_p := p.wait()
	assert code_p == 1
	assert p.reason_line() == 'V panic: no bars for SPY'
	assert p.last_line().starts_with('(build with')
	mut q := proc_start('echo "error: candles: 503 Loading"; echo cleanup done; exit 2', d, {}, os.join_path(d,
		'log2'))!
	code_q := q.wait()
	assert code_q == 2
	assert q.reason_line() == 'error: candles: 503 Loading'
	mut s := proc_start('echo working; echo boom; exit 3', d, {}, os.join_path(d, 'log3'))!
	code_s := s.wait()
	assert code_s == 3
	assert s.reason_line() == 'boom'
	assert proc_is_reason('spokd: build: x.v:3:1: error: unknown function')
	assert !proc_is_reason('0   job  0x0000000100 main__main + 52')
}
