// pair_test.v: tests of pair.v. A real hub (hub_start) runs in this program on free ports of 127.0.0.1, its beacon on a free
// find port (never 8141, where a real hub may call); HOME is a temporary folder, so ~/.spokd of the user is never touched.
module main

import net
import os
import time

const pair_test_key = 'pair-test-key-0123456789abcdefgh'.bytes()

// PtRig is a temporary folder and its hub.
struct PtRig {
	dir  string
	home string
mut:
	hub &Hub = unsafe { nil }
}

// pt_port asks the system for a free port.
fn pt_port() !int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := l.addr()!.port()!
	l.close()!
	return port
}

// pt_rig starts a hub with one place of its own and no work; find_port 0 = no beacon.
fn pt_rig(name string, find_port int) !PtRig {
	dir := os.real_path(os.temp_dir()) + '/spokd-pair-${name}-${os.getpid()}'
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir + '/app')!
	home := os.home_dir()
	os.setenv('HOME', dir + '/home', true)
	cfg := Config{
		root:      dir + '/app'
		find_port: find_port
		places:    {
			'hub': 1
		}
	}
	mut h := hub_start(cfg, pair_test_key, dir + '/state')!
	h.ps = ['/usr/bin/true']
	return PtRig{
		dir:  dir
		home: home
		hub:  h
	}
}

// addr is where the hub listens.
fn (r &PtRig) addr() string {
	return '127.0.0.1:${r.hub.port}'
}

// finish stops the hub and removes the folder; HOME is given back.
fn (mut r PtRig) finish() {
	r.hub.close()
	os.setenv('HOME', r.home, true)
	os.rmdir_all(r.dir) or {}
}

// pt_wrong is a code that is not `code`.
fn pt_wrong(code string) string {
	return if code == '000000' { '000001' } else { '000000' }
}

fn test_pair_right_code_gives_the_key_once() {
	mut r := pt_rig('right', 0)!
	defer {
		r.finish()
	}
	code := r.hub.pair.open()!
	assert pair_code_ok(code), code
	assert pair_dial(r.addr(), code)! == pair_test_key
	// second use: the code is closed, the connection is closed at once
	t0 := time.sys_mono_now()
	pair_dial(r.addr(), code) or {
		assert err.msg().contains('no code open'), err.msg()
		assert time.sys_mono_now() - t0 < 2 * time.second, 'closed at once, not after the 5 s of the handshake'
		// a Link with the key still works next to it
		mut l := link_dial(r.addr(), pair_test_key)!
		l.close()
		return
	}
	assert false, 'a code worked twice'
}

fn test_pair_no_code_open_and_bad_codes() {
	mut r := pt_rig('none', 0)!
	defer {
		r.finish()
	}
	pair_dial(r.addr(), '123456') or { assert err.msg().contains('no code open'), err.msg() }
	for bad in ['', '12345', '1234567', '12345a', ' 123456', '0x1234'] {
		pair_dial(r.addr(), bad) or {
			assert err.msg().contains('not a code')
			continue
		}
		assert false, 'accepted: ${bad}'
	}
	assert !r.hub.pair.is_open()
}

fn test_pair_ten_wrong_tries_end_the_code() {
	mut r := pt_rig('wrong', 0)!
	defer {
		r.finish()
	}
	code := r.hub.pair.open()!
	wrong := pt_wrong(code)
	for i in 1 .. 10 {
		pair_dial(r.addr(), wrong) or {
			left := 10 - i
			want := 'wrong code: ${left} ${if left == 1 { 'try' } else { 'tries' }} left'
			assert err.msg() == want, err.msg()
			continue
		}
		assert false, 'a wrong code worked'
	}
	// the 10th wrong try: the last one, then the code is dead, also for the right code
	pair_dial(r.addr(), wrong) or { assert err.msg().contains('no try is left'), err.msg() }
	assert !r.hub.pair.is_open()
	pair_dial(r.addr(), code) or {
		assert err.msg().contains('no code open'), err.msg()
		return
	}
	assert false, 'the right code worked after 10 wrong tries'
}

fn test_pair_a_cut_try_counts_and_a_new_code_replaces_the_old() {
	mut r := pt_rig('cut', 0)!
	defer {
		r.finish()
	}
	code := r.hub.pair.open()!
	// a try that stops after the hub's random: one try is gone
	mut c := net.dial_tcp(r.addr())!
	c.write(link_cat([pair_mark(), link_random()!]))!
	c.set_read_timeout(5 * time.second)
	nh := link_read_until(mut c, link_nonce_len, link_deadline())!
	assert nh.len == 32
	c.close()!
	assert ht_wait_pair(fn [r] () bool {
		return r.hub.pair.left == 9
	}), 'the cut try is counted'
	pair_dial(r.addr(), pt_wrong(code)) or { assert err.msg() == 'wrong code: 8 tries left', err.msg() }
	// a new code: the old one ends, the new one has 10 tries again
	code2 := r.hub.pair.open()!
	if code2 != code {
		pair_dial(r.addr(), code) or { assert err.msg().starts_with('wrong code: 9 tries'), err.msg() }
	}
	assert pair_dial(r.addr(), code2)! == pair_test_key
}

// ht_wait_pair polls f for up to 5 s.
fn ht_wait_pair(f fn () bool) bool {
	end := time.sys_mono_now() + u64(5 * time.second)
	for time.sys_mono_now() < end {
		if f() {
			return true
		}
		time.sleep(20 * time.millisecond)
	}
	return f()
}

// pt_false_hub answers one pairing like a hub that does not know the code: its random, then a `right` answer it made up.
fn pt_false_hub(mut ln net.TcpListener) {
	mut c := ln.accept() or { return }
	defer {
		c.close() or {}
	}
	end := link_deadline()
	link_read_until(mut c, 2 * link_nonce_len, end) or { return }
	c.write(link_random() or { return }) or { return }
	link_read_until(mut c, link_nonce_len, end) or { return }
	mut answer := [pair_right]
	answer << link_random() or { return }
	answer << link_random() or { return }
	c.write(answer) or {}
}

fn test_pair_a_false_hub_is_noticed() {
	mut ln := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := ln.addr()!.port()!
	t := spawn pt_false_hub(mut ln)
	pair_dial('127.0.0.1:${port}', '123456') or {
		assert err.msg().contains('not signed with this code'), err.msg()
		t.wait()
		ln.close()!
		return
	}
	assert false, 'a false hub gave a key'
}

fn test_pair_join_finds_the_hub_and_keeps_another_key() {
	find := pt_port()!
	mut r := pt_rig('join', find)!
	defer {
		r.finish()
	}
	// no address: the beacon, unsigned, gives the hub; the key is stored, mode 600
	code := r.hub.pair.open()!
	main_pair('', code, find, fn () []string {
		return []string{} // the beacon is heard: no scan
	})!
	file := r.dir + '/home/.spokd/key'
	assert os.read_bytes(file)! == pair_test_key
	assert os.stat(file)!.mode & 0o777 == 0o600
	// another key on this Mac is not replaced
	os.rm(file)!
	other := 'another-key-0123456789abcdefghij'.bytes()
	config_key_publish(file, other)!
	code2 := r.hub.pair.open()!
	main_pair(r.addr(), code2, 0, fn () []string {
		return []string{}
	}) or {
		assert err.msg().contains('already has another key'), err.msg()
		assert os.read_bytes(file)! == other
		return
	}
	assert false, 'the key was replaced'
}

fn test_pair_beacon_shape() {
	text := beacon_text(pair_test_key, 8140, 1000)
	assert beacon_shape(text)! == 8140
	for bad in ['spokd1 8140 1000', 'spokd1 0 1000 ' + 'a'.repeat(64),
		'spokd1 8140 1000 ' + 'a'.repeat(62), 'spokd1 8140 x ' + 'a'.repeat(64),
		'spokd2 8140 1000 ' + 'a'.repeat(64)] {
		if _ := beacon_shape(bad) {
			assert false, bad
		}
	}
}

// pt_try is one pairing for a thread: the error text, or 'KEY' when the key came.
fn pt_try(addr string, code string) string {
	pair_dial(addr, code) or { return err.msg() }
	return 'KEY'
}

fn test_pair_parallel_tries_never_pass_ten() {
	mut r := pt_rig('parallel', 0)!
	defer {
		r.finish()
	}
	code := r.hub.pair.open()!
	wrong := pt_wrong(code)
	// 30 wrong tries at once, each on its own connection: at most 10 reach the code
	mut ths := []thread string{}
	for _ in 0 .. 30 {
		ths << spawn pt_try(r.addr(), wrong)
	}
	said := ths.wait()
	tried := said.filter(it.starts_with('wrong code')).len
	assert tried == 10, said.str()
	assert said.filter(it == 'KEY').len == 0
	assert said.filter(it.starts_with('wrong code') || it.contains('no code open')).len == 30, said.str()
	assert !r.hub.pair.is_open()
	assert pt_try(r.addr(), code).contains('no code open')
}

fn test_pair_slow_or_huge_input_is_bounded() {
	mut r := pt_rig('slow', 0)!
	defer {
		r.finish()
	}
	r.hub.pair.open()!
	// only the mark, then silence: the hub hangs up within the 5 s of the handshake, and no try is used
	mut c := net.dial_tcp(r.addr())!
	c.write(pair_mark())!
	t0 := time.sys_mono_now()
	c.set_read_timeout(8 * time.second)
	mut one := []u8{len: 1}
	c.read(mut one) or {}
	c.close() or {}
	waited := time.sys_mono_now() - t0
	assert waited < 7 * time.second, 'hung up after ${waited / time.millisecond} ms'
	assert r.hub.pair.is_open() && r.hub.pair.left == 10
	// 4 MB without the code: read at most 96 bytes, one try used, a wrong answer
	mut h := net.dial_tcp(r.addr())!
	h.set_write_timeout(2 * time.second)
	mut junk := pair_mark()
	junk << []u8{len: 4 * 1024 * 1024, init: u8(7)}
	h.write(junk) or {} // the hub stops reading: the write may be cut
	h.close() or {}
	assert ht_wait_pair(fn [r] () bool {
		return r.hub.pair.left == 9
	}), 'one try used by the junk'
	assert r.hub.pair.is_open()
}
