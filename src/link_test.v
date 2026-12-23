// link_test.v: tests of link.v (the authenticated connection). The bar: two programs that know the key get every message
// once and in order; a stranger, a wrong key, a reflected proof, or a man in the middle that repeats, drops or changes
// a message gets nothing through. Every port is asked from the system (port 0), on 127.0.0.1 only.
module main

import net
import os
import sync
import time

const link_test_key = 'link-test-key-0123456789abcdef!'.bytes()
const link_test_other = 'another-key-0123456789abcdef-xx'.bytes()

// link_test_read reads exactly n bytes with the timeout already set on c.
fn link_test_read(mut c net.TcpConn, n int) ![]u8 {
	mut buf := []u8{len: n}
	mut got := 0
	link_read_exact(mut c, mut buf, &got)!
	return buf
}

// link_test_listen opens a listener on a free port of 127.0.0.1 and returns it with its "host:port".
fn link_test_listen() !(&net.TcpListener, string) {
	mut ln := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := ln.addr()!.port()!
	return ln, '127.0.0.1:${port}'
}

// link_test_accept accepts one connection of ln and runs the handshake with key (a thread body).
fn link_test_accept(mut ln net.TcpListener, key []u8) !&Link {
	mut c := ln.accept()!
	return link_accept(mut c, key)
}

// link_test_pair returns a connected (dialer, listener) pair over loopback.
fn link_test_pair() !(&Link, &Link) {
	mut ln, addr := link_test_listen()!
	t := spawn link_test_accept(mut ln, link_test_key)
	d := link_dial(addr, link_test_key)!
	l := t.wait()!
	ln.close() or {}
	return d, l
}

// link_test_msg builds a small message: job tells the sender, att the number.
fn link_test_msg(job string, att int) Msg {
	return Msg{
		ev:   'piece'
		job:  job
		att:  att
		body: '{"n":${att}}'
	}
}

// link_test_fds counts the open file descriptors of this process (macOS /dev/fd).
fn link_test_fds() int {
	return (os.ls('/dev/fd') or { []string{} }).len
}

// link_test_emit_many sends `count` numbered messages tagged `job` (a thread body).
fn link_test_emit_many(mut l Link, job string, count int) {
	for i in 0 .. count {
		l.emit(link_test_msg(job, i)) or { return }
	}
}

fn test_link_basic_exchange_and_round_trip() {
	mut d, mut l := link_test_pair()!
	d.emit(Msg{ ev: 'hello', body: '{"use":"live"}', data: [u8(1), 2, 3] })!
	m := l.next(2)!
	assert m.ev == 'hello' && m.body == '{"use":"live"}' && m.data == [u8(1), 2, 3]
	l.emit(link_test_msg('back', 7))!
	b := d.next(2)!
	assert b.job == 'back' && b.att == 7
	// round trip of a small message: d sends, l echoes, many times
	t := spawn fn (mut l Link, n int) {
		for _ in 0 .. n {
			m := l.next(5) or { return }
			l.emit(m) or { return }
		}
	}(mut l, 2000)
	mut times := []f64{}
	for i in 0 .. 2000 {
		t0 := time.sys_mono_now()
		d.emit(link_test_msg('rtt', i))!
		e := d.next(5)!
		assert e.att == i
		times << f64(time.sys_mono_now() - t0) / 1000.0
	}
	t.wait()
	times.sort()
	println('LINK RTT small message (2000 echoes, loopback): median ${times[1000]:.0f} us, p99 ${times[1980]:.0f} us, max ${times[1999]:.0f} us')
	assert times[1000] < 5000.0
	d.close()
	l.close()
}

fn test_link_nodelay_is_on() {
	mut d, mut l := link_test_pair()!
	mut v := 0
	mut sz := u32(sizeof(int))
	rc := C.getsockopt(d.handle, C.IPPROTO_TCP, C.TCP_NODELAY, &v, &sz)
	assert rc == 0
	assert v != 0
	d.close()
	l.close()
}

fn test_link_1000_messages_from_4_threads_in_order() {
	mut d, mut l := link_test_pair()!
	mut ts := []thread{}
	for k in 0 .. 4 {
		ts << spawn link_test_emit_many(mut d, 't${k}', 250)
	}
	mut next_of := map[string]int{}
	mut total := 0
	for total < 1000 {
		m := l.next(5)!
		assert m.att == next_of[m.job] // in order per thread, none lost, none twice
		next_of[m.job] = m.att + 1
		total++
	}
	ts.wait()
	for k in 0 .. 4 {
		assert next_of['t${k}'] == 250
	}
	// nothing more waits: a short timeout is an idle error, not data
	l.next(1) or {
		assert link_idle(err)
		d.close()
		l.close()
		return
	}
	assert false
}

fn test_link_wrong_key_gets_nothing() {
	mut ln, addr := link_test_listen()!
	t := spawn link_test_accept(mut ln, link_test_key)
	link_dial(addr, link_test_other) or {
		t.wait() or {
			ln.close() or {}
			return
		}
		assert false, 'the listener accepted a wrong key'
		return
	}
	assert false, 'the dialer accepted a wrong key'
}

fn test_link_stranger_gets_nothing() {
	check_stranger()!
}

// check_stranger: a raw client that sends garbage gets 32 bytes (the random) at most, then the end; the listener fails.
fn check_stranger() ! {
	mut ln, addr := link_test_listen()!
	t := spawn link_test_accept(mut ln, link_test_key)
	mut c := net.dial_tcp(addr)!
	c.write([]u8{len: 128, init: 7})!
	c.set_read_timeout(3 * time.second)
	mut got := 0
	mut buf := []u8{len: 256}
	for {
		n := c.read_ptr(unsafe { &u8(buf.data) + got }, buf.len - got) or { break }
		if n <= 0 {
			break
		}
		got += n
	}
	assert got <= 32 // only the random value, never a proof
	t.wait() or {
		ln.close() or {}
		return
	}
	assert false // the listener must refuse
}

fn test_link_listener_waits_at_most_5s_for_a_silent_stranger() {
	mut ln, addr := link_test_listen()!
	t := spawn link_test_accept(mut ln, link_test_key)
	mut c := net.dial_tcp(addr)!
	t0 := time.now()
	c.write([]u8{len: 32, init: 1})! // a random value, then silence
	t.wait() or {
		el := time.since(t0)
		assert el > 4 * time.second && el < 7 * time.second
		c.close() or {}
		ln.close() or {}
		return
	}
	assert false
}

// link_test_reflect plays a listener that has no key: it sends a random, reads the proof of the dialer and sends it back
// as its own. The dialer must refuse. Returns true when the dialer refused.
fn link_test_reflect(mut ln net.TcpListener) bool {
	mut c := ln.accept() or { return false }
	nd := link_test_read(mut c, 32) or { return false }
	nl := []u8{len: 32, init: 9}
	c.write(nl) or { return false }
	proof := link_test_read(mut c, 32) or { return false }
	c.write(proof) or {}
	_ = nd
	c.close() or {}
	return true
}

fn test_link_reflection_is_refused() {
	mut ln, addr := link_test_listen()!
	t := spawn link_test_reflect(mut ln)
	link_dial(addr, link_test_key) or {
		ok := t.wait()
		assert ok
		ln.close() or {}
		return
	}
	assert false
}

// link_test_proxy is a man in the middle (a thread body): it relays the handshake as it is, then reads the frames of the
// dialer one by one and applies `mode` to the frame number `at`: repeat, drop, change, big (huge length), short (length
// one too small). The listener side is relayed byte for byte.
fn link_test_proxy(mut pl net.TcpListener, target string, mode string, at int) {
	mut a := pl.accept() or { return }
	mut b := net.dial_tcp(target) or { return }
	a.set_read_timeout(8 * time.second)
	b.set_read_timeout(8 * time.second)
	back := spawn fn (mut a net.TcpConn, mut b net.TcpConn) {
		mut buf := []u8{len: 65536}
		for {
			n := b.read(mut buf) or { break }
			if n <= 0 {
				break
			}
			a.write(buf[..n]) or { break }
		}
	}(mut a, mut b)
	link_test_proxy_forward(mut a, mut b, mode, at) or {}
	b.close() or {}
	a.close() or {}
	back.wait()
}

fn link_test_proxy_forward(mut a net.TcpConn, mut b net.TcpConn, mode string, at int) ! {
	// handshake: 32 bytes from the dialer, then (the other way, relayed by `back`) 32, then the proof 32
	for _ in 0 .. 2 {
		x := link_test_read(mut a, 32)!
		b.write(x)!
	}
	mut i := 0
	for {
		head := link_test_read(mut a, 36)!
		size := int(u32(head[0]) << 24 | u32(head[1]) << 16 | u32(head[2]) << 8 | u32(head[3]))
		mut payload := link_test_read(mut a, size)!
		mut hd := head.clone()
		if i == at {
			match mode {
				'drop' {
					i++
					continue
				}
				'repeat' {
					b.write(hd)!
					b.write(payload)!
				}
				'change' {
					payload[payload.len - 1] ^= 1
				}
				'big' {
					hd[0] = 0x7f
				}
				'short' {
					hd[3] -= 1
				}
				else {}
			}
		}
		b.write(hd)!
		b.write(payload)!
		i++
	}
}

// link_test_mitm sends 4 messages through a proxy that disturbs the one at index 1. Returns the messages the listener
// got before its error, and the error text.
fn link_test_mitm(mode string) ([]int, string) {
	mut ln, laddr := link_test_listen() or { return []int{}, 'listen' }
	mut pl, paddr := link_test_listen() or { return []int{}, 'listen' }
	ta := spawn link_test_accept(mut ln, link_test_key)
	tp := spawn link_test_proxy(mut pl, laddr, mode, 1)
	mut d := link_dial(paddr, link_test_key) or { return []int{}, 'dial ${err}' }
	mut l := ta.wait() or { return []int{}, 'accept ${err}' }
	for i in 0 .. 4 {
		d.emit(link_test_msg('m', i)) or { break }
	}
	mut got := []int{}
	mut why := ''
	for {
		m := l.next(1) or {
			why = err.msg()
			break
		}
		got << m.att
	}
	d.close()
	l.close()
	tp.wait()
	ln.close() or {}
	pl.close() or {}
	return got, why
}

fn test_link_man_in_the_middle_changes_nothing_unseen() {
	for mode in ['repeat', 'drop', 'change', 'big', 'short'] {
		got, why := link_test_mitm(mode)
		println('LINK mitm ${mode}: got ${got}, then: ${why}')
		want := if mode == 'repeat' { [0, 1] } else { [0] } // a repeat: the original arrives once, its copy never
		assert got == want, 'mode ${mode}: got ${got}, want ${want}'
		assert why != ''
	}
}

fn test_link_mitm_that_changes_nothing_is_transparent() {
	got, why := link_test_mitm('none')
	println('LINK mitm none: got ${got}, then: ${why}')
	assert got == [0, 1, 2, 3]
}

fn test_link_cut_is_seen_within_1s_by_both_sides() {
	mut d, mut l := link_test_pair()!
	l.close()
	t0 := time.now()
	d.next(5) or {
		assert time.since(t0) < time.second
		assert !link_idle(err)
		// the other direction
		mut d2, mut l2 := link_test_pair()!
		d2.close()
		t1 := time.now()
		l2.next(0) or {
			assert time.since(t1) < time.second
			// emit after a cut ends in an error too (the first write may still pass, the second cannot)
			mut failed := false
			for _ in 0 .. 50 {
				l.emit(link_test_msg('x', 0)) or {
					failed = true
					break
				}
			}
			assert failed
			d.close()
			l2.close()
			return
		}
		assert false
	}
	assert false
}

fn test_link_close_wakes_a_waiting_next_and_timeout_keeps_the_link() {
	mut d, mut l := link_test_pair()!
	// a timeout leaves the link usable
	t0 := time.now()
	l.next(1) or { assert link_idle(err) }
	assert time.since(t0) >= 900 * time.millisecond
	d.emit(link_test_msg('after', 1))!
	assert l.next(2)!.job == 'after'
	// next(0) waits for ever until another thread closes the link
	t := spawn fn (mut l Link) bool {
		l.next(0) or { return true }
		return false
	}(mut l)
	time.sleep(200 * time.millisecond)
	t1 := time.now()
	l.close()
	ok := t.wait()
	assert ok
	assert time.since(t1) < time.second
	d.close()
}

fn test_link_is_dead_looks_without_waiting_or_reading() {
	mut d, mut l := link_test_pair()!
	t0 := time.sys_mono_now()
	assert !l.is_dead(), 'an idle link is alive'
	assert f64(time.sys_mono_now() - t0) / 1e9 < 0.5, 'is_dead waited'
	d.emit(link_test_msg('kept', 5))!
	assert !l.is_dead()
	m := l.next(2)! // the look took nothing away
	assert m.job == 'kept' && m.att == 5
	d.close()
	mut dead := false
	for _ in 0 .. 200 {
		dead = l.is_dead()
		if dead {
			break
		}
		time.sleep(5 * time.millisecond)
	}
	assert dead, 'the other side has closed'
	assert d.is_dead(), 'closed by this side'
	l.close()
}

fn test_link_200_mb_both_ways_at_once() {
	mut d, mut l := link_test_pair()!
	piece := []u8{len: 1024 * 1024, init: u8(index % 251)}
	count := 200
	t0 := time.now()
	send := fn [piece] (mut x Link, count int) {
		for i in 0 .. count {
			x.emit(Msg{ ev: 'piece', att: i, data: piece }) or { return }
		}
	}
	recv := fn [piece] (mut x Link, count int) int {
		mut ok := 0
		for i in 0 .. count {
			m := x.next(20) or { return ok }
			if m.att != i || m.data.len != piece.len || m.data[1000] != piece[1000] {
				return ok
			}
			ok++
		}
		return ok
	}
	s1 := spawn send(mut d, count)
	s2 := spawn send(mut l, count)
	r1 := spawn recv(mut d, count)
	r2 := spawn recv(mut l, count)
	s1.wait()
	s2.wait()
	n1 := r1.wait()
	n2 := r2.wait()
	assert n1 == count
	assert n2 == count
	el := f64(time.since(t0)) / 1e9
	println('LINK 200 MB each way at once: ${el:.2f} s, ${200.0 / el:.0f} MB/s each way (${400.0 / el:.0f} MB/s total)')
	d.close()
	l.close()
}

fn test_link_200_connections_leak_no_descriptor() {
	mut ln, addr := link_test_listen()!
	before := link_test_fds()
	for i in 0 .. 200 {
		t := spawn link_test_accept(mut ln, link_test_key)
		mut d := link_dial(addr, link_test_key)!
		mut l := t.wait()!
		d.emit(link_test_msg('c', i))!
		assert l.next(2)!.att == i
		if i % 2 == 0 {
			d.close()
			l.close()
		} else {
			l.close()
			d.close()
		}
	}
	// a failed handshake leaks nothing either
	for _ in 0 .. 20 {
		t := spawn link_test_accept(mut ln, link_test_key)
		link_dial(addr, link_test_other) or {}
		t.wait() or {}
	}
	ln.close() or {}
	after := link_test_fds()
	println('LINK descriptors: before ${before}, after 220 connections ${after}')
	assert after <= before
}

fn test_link_writers_never_interleave() {
	mut d, mut l := link_test_pair()!
	// 4 threads send 1 MB messages at the same time: every message arrives whole
	mut ts := []thread{}
	for k in 0 .. 4 {
		ts << spawn fn (mut d Link, k int) {
			for i in 0 .. 5 {
				d.emit(Msg{ ev: 'big', job: 'w${k}', att: i, data: []u8{len: 1024 * 1024, init: u8(k + 1)} }) or { return }
			}
		}(mut d, k)
	}
	for _ in 0 .. 20 {
		m := l.next(10)!
		assert m.data.len == 1024 * 1024
		assert m.data[0] == u8(m.job[1..].int() + 1) && m.data[m.data.len - 1] == m.data[0]
	}
	ts.wait()
	d.close()
	l.close()
	_ = sync.new_mutex()
}

// link_test_trickle sends one byte every 400 ms, 64 at most, until the other side gives up (a thread body).
fn link_test_trickle(mut c net.TcpConn) {
	for _ in 0 .. 64 {
		c.write([u8(5)]) or { return }
		time.sleep(400 * time.millisecond)
	}
}

// link_test_refused runs one side of the handshake on c and returns the seconds until it was refused, or -1.
fn link_test_refused(mut c net.TcpConn, dialer bool) f64 {
	t0 := time.sys_mono_now()
	link_start(mut c, link_test_key, dialer) or { return f64(time.sys_mono_now() - t0) / 1e9 }
	return -1
}

fn test_link_whole_handshake_has_5s_against_a_trickle() {
	mut ln, addr := link_test_listen()!
	mut ts := []thread f64{}
	mut strangers := []thread{}
	for dialer in [false, true] {
		mut stranger := net.dial_tcp(addr)!
		mut c := ln.accept()!
		ts << spawn link_test_refused(mut c, dialer)
		strangers << spawn link_test_trickle(mut stranger)
	}
	took := ts.wait()
	strangers.wait()
	ln.close() or {}
	println('LINK trickle: listener refused after ${took[0]:.2f} s, dialer after ${took[1]:.2f} s')
	for s in took {
		assert s > 4.5 && s < 7.0
	}
}

fn test_link_half_frame_is_given_up_by_next_0() {
	// 10 bytes = half of the length and tag; 40 bytes = a length of 8 MB, its tag, and the start of the payload
	for size in [10, 40] {
		mut d, mut l := link_test_pair()!
		mut part := []u8{len: size}
		part[1] = 0x80 // big endian: 0x00800000 = 8 MB
		done := chan f64{cap: 1}
		t := spawn fn (mut l Link, done chan f64) {
			t0 := time.sys_mono_now()
			l.next(0) or {
				done <- f64(time.sys_mono_now() - t0) / 1e9
				return
			}
			done <- -1.0
		}(mut l, done)
		d.conn.write(part)!
		mut took := 0.0
		select {
			s := <-done {
				took = s
			}
			15 * time.second {
				took = 99.0
			}
		}
		mut again := '' // the link is closed, not only idle
		if took < 99.0 {
			l.next(1) or { again = err.msg() }
		}
		l.close()
		d.close()
		t.wait()
		println('LINK half frame of ${size} bytes: next(0) gave up after ${took:.2f} s')
		assert took > 9.0 && took < 13.0
		assert again == 'link: closed'
	}
}

fn test_link_next_0_waits_longer_than_a_stall_when_idle() {
	mut d, mut l := link_test_pair()!
	t := spawn fn (mut l Link) !Msg {
		return l.next(0)
	}(mut l)
	for _ in 0 .. 22 {
		time.sleep(500 * time.millisecond) // 11 s in all, one more than link_stall_s
	}
	d.emit(link_test_msg('late', 1))!
	m := t.wait()!
	assert m.job == 'late'
	d.close()
	l.close()
}

fn test_link_write_timeout_after_the_handshake_is_30s() {
	mut d, mut l := link_test_pair()!
	assert d.conn.write_timeout() == 30 * time.second
	assert l.conn.write_timeout() == 30 * time.second
	d.close()
	l.close()
}

// link_test_fill emits 1 MB messages that nobody reads until emit fails, and says why (a thread body).
fn link_test_fill(mut l Link, done chan string) {
	piece := []u8{len: 1024 * 1024}
	for _ in 0 .. 256 {
		l.emit(Msg{ ev: 'piece', data: piece }) or {
			done <- err.msg()
			return
		}
	}
	done <- 'all sent'
}

// link_test_result waits for the text of link_test_fill, at most wait_s seconds.
fn link_test_result(done chan string, wait_s int) string {
	mut why := 'still blocked'
	select {
		s := <-done {
			why = s
		}
		wait_s * time.second {
		}
	}
	return why
}

fn test_link_emit_gives_up_when_the_other_side_stops_reading() {
	mut d, mut l := link_test_pair()!
	d.conn.set_write_timeout(time.second) // the 30 s of the link, shortened for the test
	done := chan string{cap: 1}
	t0 := time.sys_mono_now()
	t := spawn link_test_fill(mut d, done)
	why := link_test_result(done, 10)
	took := f64(time.sys_mono_now() - t0) / 1e9
	println('LINK stalled reader: emit ended after ${took:.2f} s: ${why}')
	l.close() // also frees an emit that is still blocked
	t.wait()
	assert why.starts_with('link: write failed')
	d.emit(link_test_msg('x', 0)) or {
		assert err.msg() == 'link: closed'
		d.close()
		return
	}
	assert false
}

fn test_link_close_ends_a_blocked_emit() {
	mut d, mut l := link_test_pair()!
	done := chan string{cap: 1}
	t := spawn link_test_fill(mut d, done)
	assert link_test_result(done, 1) == 'still blocked'
	t0 := time.sys_mono_now()
	d.close()
	why := link_test_result(done, 10)
	println('LINK close with a blocked emit: ended after ${f64(time.sys_mono_now() - t0) / 1e9:.3f} s: ${why}')
	l.close()
	t.wait()
	assert why.starts_with('link: write failed')
}

// link_test_close_race closes l while its next returns by itself, then opens a new pair (which may get the descriptor
// number of l) and checks that the close did not shut the new connection down.
fn link_test_close_race() ! {
	mut d, mut l := link_test_pair()!
	reader := spawn fn (mut l Link) {
		l.next(5) or {}
	}(mut l)
	time.sleep(20 * time.millisecond)
	closer := spawn fn (mut l Link) {
		l.close()
	}(mut l)
	time.sleep(20 * time.millisecond)
	d.emit(link_test_msg('wake', 0)) or {}
	reader.wait()
	mut d2, mut l2 := link_test_pair()!
	closer.wait()
	d2.emit(link_test_msg('alive', 1))!
	assert l2.next(5)!.job == 'alive'
	l2.emit(link_test_msg('alive', 2))!
	assert d2.next(5)!.att == 2
	d.close()
	d2.close()
	l2.close()
}

fn test_link_close_never_shuts_down_a_reused_descriptor() {
	for _ in 0 .. 5 {
		link_test_close_race()!
	}
}
