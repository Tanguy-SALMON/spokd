// cleanup_test.v: tests of cleanup.v (W6 of PLAN-BALANCE.md). Small shell commands in a temporary folder stand for the real
// cleanup: the command of spokd.json is never run here. The log goes to the temporary folder, never to ~/.spokd.
module main

import os
import time

// ct_dir makes an empty temporary folder for one test.
fn ct_dir(name string) string {
	dir := os.join_path(os.real_path(os.temp_dir()), 'spokd-cleanup-${name}-${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

// ct_wait polls f every 20 ms for at most s seconds.
fn ct_wait(s f64, f fn () bool) bool {
	end := place_now() + s
	for place_now() < end {
		if f() {
			return true
		}
		time.sleep(20 * time.millisecond)
	}
	return f()
}

// ct_lines is the lines of a file, [] when it is not there.
fn ct_lines(path string) []string {
	return (os.read_file(path) or { '' }).split_into_lines()
}

// ct_started tells whether the thread of c runs.
fn ct_started(mut c Cleanup) bool {
	c.mu.lock()
	defer {
		c.mu.unlock()
	}
	return c.started
}

// test_cleanup_one_at_a_time_in_the_background: kick never waits, a job that ends while a cleanup runs asks for nothing
// more, the output goes to the log, and the next job end after it gives the next cleanup.
fn test_cleanup_one_at_a_time_in_the_background() {
	dir := ct_dir('once')
	mut c := cleanup_new('a', dir)
	c.set('echo cleaned >> "${dir}/count"; echo to the log; sleep 0.5')
	t0 := place_now()
	for _ in 0 .. 5 {
		c.kick() // five jobs end together
	}
	assert place_now() - t0 < 0.2, 'kick waited for the cleanup'
	assert ct_wait(5, fn [mut c] () bool {
		return c.cleanup_runs() == 1
	})
	time.sleep(300 * time.millisecond)
	assert c.cleanup_runs() == 1, 'a job that ended while it ran queued another'
	assert ct_lines('${dir}/count') == ['cleaned']
	assert ct_lines(os.join_path(dir, cleanup_log)) == ['to the log']
	c.kick() // the next job end, after it
	assert ct_wait(5, fn [mut c] () bool {
		return c.cleanup_runs() == 2
	})
	assert ct_lines('${dir}/count').len == 2
	c.finish()
	os.rmdir_all(dir) or {}
}

// test_cleanup_stopped_after_its_time_whole_group: a cleanup that runs too long is stopped with what it started, and the
// trouble is said; the time is 2 minutes, shortened here.
fn test_cleanup_stopped_after_its_time_whole_group() {
	assert cleanup_timeout_s == 120.0
	dir := ct_dir('time')
	mut c := cleanup_new('a', dir)
	c.timeout_s = 0.5
	c.set('sleep 30 & echo \$! > "${dir}/child"; sleep 30')
	t0 := place_now()
	c.kick()
	assert ct_wait(5, fn [mut c] () bool {
		return c.cleanup_runs() == 1
	})
	took := place_now() - t0
	assert took >= 0.5 && took < 4.0, 'stopped after ${took} s'
	child := ct_lines('${dir}/child')[0].int()
	assert child > 0
	assert ct_wait(1, fn [child] () bool {
		return C.kill(child, 0) != 0
	}), 'its child still lives'
	assert c.said.starts_with('stopped after 0 s; log '), c.said
	c.finish()
	os.rmdir_all(dir) or {}
}

// test_cleanup_none_on_the_hub_nor_without_a_command: the hub never runs one, an empty command (none in spokd.json, or a
// hub of an older version) runs nothing, and neither starts a thread.
fn test_cleanup_none_on_the_hub_nor_without_a_command() {
	dir := ct_dir('none')
	mut h := cleanup_new(jobs_hub_name, dir)
	h.set('echo hub >> "${dir}/count"')
	h.kick()
	mut s := cleanup_new('a', dir)
	s.set('')
	s.kick()
	time.sleep(300 * time.millisecond)
	assert !os.exists('${dir}/count') && !os.exists(os.join_path(dir, cleanup_log))
	assert !ct_started(mut h) && !ct_started(mut s), 'a thread for nothing'
	h.finish()
	s.finish()
	os.rmdir_all(dir) or {}
}

// test_cleanup_a_failure_is_said_once: a Mac without the file the command reads fails after every job; it is said once
// (the same trouble is not printed again), and the jobs go on.
fn test_cleanup_a_failure_is_said_once() {
	dir := ct_dir('fail')
	mut c := cleanup_new('a', dir)
	c.set('. "${dir}/no-such-file"')
	for i in 1 .. 4 {
		c.kick()
		assert ct_wait(5, fn [mut c, i] () bool {
			return c.cleanup_runs() == i
		})
	}
	assert c.said.starts_with('failed (exit code '), c.said
	assert c.said.ends_with('; log ${os.join_path(dir, cleanup_log)}')
	c.finish()
	os.rmdir_all(dir) or {}
}

// test_cleanup_finish_stops_a_running_one: spokd stopping ends a cleanup that runs, whole group, and the thread; a kick
// after it does nothing.
fn test_cleanup_finish_stops_a_running_one() {
	dir := ct_dir('finish')
	mut c := cleanup_new('a', dir)
	c.set('echo \$\$ > "${dir}/pid"; exec sleep 30')
	c.kick()
	assert ct_wait(5, fn [dir] () bool {
		return ct_lines('${dir}/pid').len == 1
	})
	pid := ct_lines('${dir}/pid')[0].int()
	t0 := place_now()
	c.finish()
	assert place_now() - t0 < 3.0
	assert C.kill(pid, 0) != 0, 'the cleanup outlived finish'
	c.kick()
	assert c.cleanup_runs() == 1
	os.rmdir_all(dir) or {}
}
