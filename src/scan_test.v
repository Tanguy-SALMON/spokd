// scan_test.v: tests of scan.v. Every address is on 127.0.0.1 (free ports asked from the system): the real network is never
// scanned. A real hub (st_rig) answers the pairing; a Link listener answers the handshake of the key.
module main

import net
import os
import time

const scan_test_key = 'scan-test-key-0123456789abcdefgh'.bytes()

// StRig is a temporary folder (HOME too, so ~/.spokd of the user is never touched) and a real hub in it, with no beacon.
struct StRig {
	dir  string
	home string
mut:
	hub &Hub = unsafe { nil }
}

// st_rig starts a hub with one place of its own and no work, on a free port of 127.0.0.1.
fn st_rig(name string) !StRig {
	dir := os.real_path(os.temp_dir()) + '/spokd-scan-${name}-${os.getpid()}'
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir + '/app')!
	home := os.home_dir()
	os.setenv('HOME', dir + '/home', true)
	mut h := hub_start(Config{
		root:   dir + '/app'
		places: {
			'hub': 1
		}
	}, scan_test_key, dir + '/state')!
	h.ps = ['/usr/bin/true']
	return StRig{
		dir:  dir
		home: home
		hub:  h
	}
}

// addr is where the hub listens.
fn (r &StRig) addr() string {
	return '127.0.0.1:${r.hub.port}'
}

// finish stops the hub and removes the folder; HOME is given back.
fn (mut r StRig) finish() {
	r.hub.close()
	os.setenv('HOME', r.home, true)
	os.rmdir_all(r.dir) or {}
}

// st_fds counts the open file descriptors of this process (macOS /dev/fd).
fn st_fds() int {
	return (os.ls('/dev/fd') or { []string{} }).len
}

// st_free_port is a port where nothing listens (asked from the system, then closed).
fn st_free_port() !int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := l.addr()!.port()!
	l.close()!
	return port
}

// st_stranger accepts connections on ln and closes each at once (a program on the port that is not a hub), n times.
fn st_stranger(mut ln net.TcpListener, n int) {
	for _ in 0 .. n {
		mut c := ln.accept() or { return }
		c.close() or {}
	}
}

// st_hub accepts connections on ln like a hub: the connect of the scan (closed without a byte), then the handshake of the
// key of scan_paired. Returns after the first handshake that passes, or after 3 connections.
fn st_hub(mut ln net.TcpListener, key []u8) {
	for _ in 0 .. 3 {
		mut c := ln.accept() or { return }
		mut l := link_accept(mut c, key) or { continue }
		l.close()
		return
	}
}

// st_listen opens a listener on a free port of 127.0.0.1 and returns it with its address.
fn st_listen() !(&net.TcpListener, string) {
	mut ln := net.listen_tcp(.ip, '127.0.0.1:0')!
	return ln, '127.0.0.1:${ln.addr()!.port()!}'
}

fn test_scan_private_addresses_and_their_24() {
	for ip in ['192.168.1.7', '10.0.0.1', '172.16.0.1', '172.31.255.254'] {
		assert scan_private(ip), ip
	}
	for ip in ['127.0.0.1', '169.254.3.4', '172.32.0.1', '8.8.8.8', 'fe80::1', '192.168.1',
		'192.168.1.300', ''] {
		assert !scan_private(ip), ip
	}
	got := scan_addrs(['127.0.0.1', '192.168.1.7', 'fe80::1', '192.168.1.20', '10.1.2.3'], 8140)
	assert got.len == 2 * 254 // 192.168.1.0/24 once, then 10.1.2.0/24
	assert got[0] == '192.168.1.1:8140'
	assert got[253] == '192.168.1.254:8140'
	assert got[254] == '10.1.2.1:8140'
	assert scan_addrs(['127.0.0.1'], 8140).len == 0
}

fn test_scan_open_finds_only_listening_ports_and_closes_everything() {
	mut a, addr_a := st_listen()!
	mut b, addr_b := st_listen()!
	mut gone, addr_gone := st_listen()!
	gone.close()! // a closed port: refused at once
	before := st_fds()
	// 200 addresses: four batches; the open ones in the order given
	mut addrs := []string{}
	for i in 0 .. 200 {
		addrs << if i == 70 {
			addr_b
		} else if i == 150 {
			addr_a
		} else {
			addr_gone
		}
	}
	t0 := time.sys_mono_now()
	got := scan_open(addrs, scan_wait_ms)
	took := (time.sys_mono_now() - t0) / time.millisecond
	println('scan of ${addrs.len} addresses: ${got} in ${took} ms')
	assert got == [addr_b, addr_a]
	assert took < 2000
	assert st_fds() <= before, 'a socket of the scan is still open'
	a.close()!
	b.close()!
}

fn test_scan_paired_skips_a_stranger_and_takes_the_hub() {
	mut s, addr_s := st_listen()!
	mut h, addr_h := st_listen()!
	ts := spawn st_stranger(mut s, 2) // the scan's connect, then the handshake
	th := spawn st_hub(mut h, scan_test_key)
	got := scan_paired([addr_s, addr_h], scan_test_key)!
	assert got == addr_h
	th.wait()
	s.close()!
	ts.wait()
	h.close()!
}

fn test_scan_paired_nobody_says_so() {
	mut gone, addr := st_listen()!
	gone.close()!
	scan_paired([addr], scan_test_key) or {
		assert err.msg().contains('no hub answered on TCP port'), err.msg()
		assert err.msg().contains('127.0.0.0/24'), err.msg()
		return
	}
	assert false, 'found a hub where nothing listens'
}

fn test_scan_no_private_address() {
	scan_paired([], scan_test_key) or {
		assert err.msg().contains('no private IPv4 address'), err.msg()
		return
	}
	assert false
}

fn test_scan_pair_with_a_real_hub_spends_one_try_only_there() {
	mut r := st_rig('scan')!
	defer {
		r.finish()
	}
	mut s, addr_s := st_listen()!
	ts := spawn st_stranger(mut s, 2)
	code := r.hub.pair.open()!
	// a wrong code: the hub says so, the search ends there (one try spent)
	if _, _ := scan_pair([addr_s, r.addr()], if code == '000000' { '000001' } else { '000000' }) {
		assert false, 'a wrong code gave a key'
	} else {
		assert err.code() == pair_err_wrong, err.msg()
		assert err.msg().starts_with('wrong code: 9 tries'), err.msg()
	}
	ts.wait()
	// the right code: the stranger first in the list, then the hub
	ts2 := spawn st_stranger(mut s, 2)
	addr, key := scan_pair([addr_s, r.addr()], code)!
	assert addr == r.addr()
	assert key == scan_test_key
	s.close()!
	ts2.wait()
}

fn test_scan_pair_spends_no_try_on_a_hub_without_a_code() {
	mut r := st_rig('scan-nocode')!
	defer {
		r.finish()
	}
	scan_pair([r.addr()], '123456') or {
		assert err.msg().contains('no hub answered'), err.msg()
		assert err.msg().contains('no code open'), err.msg()
		return
	}
	assert false
}

fn test_main_pair_scans_when_no_beacon_is_heard() {
	find := st_free_port()! // nobody shouts there
	mut r := st_rig('scan-join')!
	defer {
		r.finish()
	}
	code := r.hub.pair.open()!
	hub := r.addr()
	main_pair('', code, find, fn [hub] () []string {
		return [hub]
	})!
	assert os.read_bytes(r.dir + '/home/.spokd/key')! == scan_test_key
}

fn test_main_find_scans_when_no_beacon_is_heard() {
	find := st_free_port()!
	mut h, addr_h := st_listen()!
	th := spawn st_hub(mut h, scan_test_key)
	got := main_find(scan_test_key, find, fn [addr_h] () []string {
		return [addr_h]
	})!
	assert got == addr_h
	th.wait()
	h.close()!
}

fn test_main_pair_wrong_code_found_by_scan_says_only_wrong_code() {
	find := st_free_port()!
	mut r := st_rig('scan-join-wrong')!
	defer {
		r.finish()
	}
	code := r.hub.pair.open()!
	hub := r.addr()
	main_pair('', if code == '000000' { '000001' } else { '000000' }, find, fn [hub] () []string {
		return [hub]
	}) or {
		assert err.msg().starts_with('wrong code'), err.msg()
		assert !err.msg().contains('--hub'), err.msg()
		return
	}
	assert false, 'a wrong code joined'
}
