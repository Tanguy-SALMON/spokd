// relay_test.v: tests of relay.v. The bar: a program gets exactly the same bytes through the relay as directly (50 requests at
// once, a 20 MB answer, a kept-alive connection, a server that closes first), a client that leaves early leaves nothing open
// (file handles are counted), the hub chooses the Mac with fewer requests in progress, forgets a Mac that went away, refuses at
// once when none is there, and a used page Link is replaced so that 20 requests in a row never wait.
// Every port is asked from the system or taken in 19000-19999, on 127.0.0.1 only; a small HTTP server is written here.
module main

import net
import os
import sync
import time

const relay_test_key = 'relay-test-key-0123456789abcdef!'.bytes()

// RelayTestSrv is the fake HTTP server: `name` is what the hold mode answers.
@[heap]
struct RelayTestSrv {
	name string
}

// relay_test_body returns the n bytes the server sends: a pattern that depends on the position, so a lost, repeated or moved
// byte changes the hash.
fn relay_test_body(n int) []u8 {
	mut b := []u8{len: n}
	for i in 0 .. n {
		b[i] = u8(i * 131 + (i >> 8) * 7 + (i >> 16))
	}
	return b
}

// relay_test_hash is FNV-1a over a slice, folded into a running value.
fn relay_test_hash(h u64, b []u8) u64 {
	mut x := h
	for v in b {
		x = (x ^ u64(v)) * 1099511628211
	}
	return x
}

// relay_test_expected is the hash of relay_test_body(n).
fn relay_test_expected(n int) u64 {
	return relay_test_hash(14695981039346656037, relay_test_body(n))
}

// relay_test_free_port returns a port nobody listens on, in 19000-19999 (asked from the system first, kept in the range by retry).
fn relay_test_free_port() int {
	for p in 19000 .. 20000 {
		mut ln := net.listen_tcp(.ip, '127.0.0.1:${p}') or { continue }
		ln.close() or {}
		return p
	}
	return 0
}

// relay_test_fds counts the open file descriptors of this process (macOS /dev/fd).
fn relay_test_fds() int {
	return (os.ls('/dev/fd') or { []string{} }).len
}

// relay_test_settle waits (at most 3 s, in small steps) until the process has no more descriptors than `base`; returns the count.
fn relay_test_settle(base int) int {
	mut n := relay_test_fds()
	for _ in 0 .. 150 {
		if n <= base {
			break
		}
		time.sleep(20 * time.millisecond)
		n = relay_test_fds()
	}
	return n
}

// relay_test_read_head reads from c until the end of the headers; returns the text read so far (may hold the start of the body).
fn relay_test_read_head(mut c net.TcpConn) ![]u8 {
	mut got := []u8{}
	mut buf := []u8{len: 4096}
	for {
		n := c.read(mut buf)!
		if n <= 0 {
			return error('closed before the end of the headers')
		}
		got << buf[..n]
		if got.bytestr().contains('\r\n\r\n') {
			return got
		}
		if got.len > 1 << 20 {
			return error('headers too long')
		}
	}
	return got
}

// serve_conn answers the requests of one client: `GET /<mode>/<n>`. size: n bytes then waits for the next request (kept alive);
// close: n bytes then closes first; hold: writes its name and a newline and waits for the client to close; dead: closes at once.
fn (s &RelayTestSrv) serve_conn(mut c net.TcpConn) {
	c.set_read_timeout(20 * time.second)
	mut pending := []u8{}
	mut buf := []u8{len: 4096}
	for {
		for !pending.bytestr().contains('\r\n\r\n') {
			n := c.read(mut buf) or { 0 }
			if n <= 0 {
				c.close() or {}
				return
			}
			pending << buf[..n]
		}
		text := pending.bytestr()
		end := text.index('\r\n\r\n') or { 0 }
		pending = pending[end + 4..].clone()
		parts := text.all_before(' HTTP').all_after('GET ').split('/')
		mode := parts[1]
		n := parts[2].int()
		match mode {
			'hold' {
				c.write_string('${s.name}\n') or {}
				for {
					r := c.read(mut buf) or { 0 }
					if r <= 0 {
						break
					}
				}
				c.close() or {}
				return
			}
			'dead' {
				c.close() or {}
				return
			}
			else {
				c.write_string('HTTP/1.1 200 OK\r\nContent-Length: ${n}\r\n\r\n') or {}
				c.write(relay_test_body(n)) or {
					c.close() or {}
					return
				}
				if mode == 'close' {
					c.close() or {}
					return
				}
			}
		}
	}
}

// relay_test_server_loop accepts the clients of ln until it is closed (a thread body).
fn relay_test_server_loop(mut ln net.TcpListener, s &RelayTestSrv) {
	for {
		mut c := ln.accept() or { return }
		spawn s.serve_conn(mut c)
	}
}

// relay_test_server starts the fake server on a free port; returns its listener and "127.0.0.1:port".
fn relay_test_server(name string) !(&net.TcpListener, string) {
	mut ln := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := ln.addr()!.port()!
	s := &RelayTestSrv{
		name: name
	}
	spawn relay_test_server_loop(mut ln, s)
	return ln, '127.0.0.1:${port}'
}

// relay_test_hub_conn is the hub side of a `candles` Link: it dials the server and pipes (a thread body).
fn relay_test_hub_conn(mut c net.TcpConn, server string) {
	mut l := link_accept(mut c, relay_test_key) or { return }
	mut s := net.dial_tcp(server) or {
		l.close()
		return
	}
	relay_pipe(mut s, mut l)
}

// relay_test_hub_loop accepts the Links of the spoke until ln is closed (a thread body).
fn relay_test_hub_loop(mut ln net.TcpListener, server string) {
	for {
		mut c := ln.accept() or { return }
		spawn relay_test_hub_conn(mut c, server)
	}
}

// RelayRig is a server, the hub side that talks to it, and the spoke's candle listener: the program asks `addr`.
struct RelayRig {
mut:
	server &net.TcpListener = unsafe { nil }
	hub    &net.TcpListener = unsafe { nil }
	spoke  &net.TcpListener = unsafe { nil }
pub mut:
	direct string
	addr   string
}

// relay_test_rig builds a RelayRig.
fn relay_test_rig() !RelayRig {
	mut r := RelayRig{}
	r.server, r.direct = relay_test_server('srv')!
	mut hub := net.listen_tcp(.ip, '127.0.0.1:0')!
	hub_addr := '127.0.0.1:${hub.addr()!.port()!}'
	r.hub = hub
	spawn relay_test_hub_loop(mut hub, r.direct)
	port := relay_test_free_port()
	r.spoke = relay_candles(port, fn [hub_addr] () !&Link {
		return link_dial(hub_addr, relay_test_key)
	})!
	r.addr = '127.0.0.1:${port}'
	return r
}

// close stops the three listeners.
fn (mut r RelayRig) close() {
	r.spoke.close() or {}
	r.hub.close() or {}
	r.server.close() or {}
}

// relay_test_response reads one answer on c: the headers, then Content-Length bytes. Returns the hash of everything
// received (headers and body) and the number of bytes, so two answers compare byte for byte.
fn relay_test_response(mut c net.TcpConn) !(u64, int) {
	head := relay_test_read_head(mut c)!
	text := head.bytestr()
	end := (text.index('\r\n\r\n') or { return error('no end of headers') }) + 4
	want := text.all_after('Content-Length: ').all_before('\r\n').int()
	mut h := relay_test_hash(14695981039346656037, head[..end])
	mut total := end
	mut have := head.len - end
	h = relay_test_hash(h, head[end..])
	total += have
	mut buf := []u8{len: 256 * 1024}
	for have < want {
		n := c.read(mut buf)!
		if n <= 0 {
			return error('closed after ${have} of ${want} bytes')
		}
		h = relay_test_hash(h, buf[..n])
		have += n
		total += n
	}
	return h, total
}

// relay_test_open dials addr with a long read timeout.
fn relay_test_open(addr string) !&net.TcpConn {
	mut c := net.dial_tcp(addr)!
	c.set_read_timeout(20 * time.second)
	return c
}

// relay_test_ask sends one request on c and returns the hash and size of the answer.
fn relay_test_ask(mut c net.TcpConn, path string) !(u64, int) {
	c.write_string('GET ${path} HTTP/1.1\r\nHost: x\r\n\r\n')!
	return relay_test_response(mut c)
}

// relay_test_get opens a connection, asks one request, closes.
fn relay_test_get(addr string, path string) !(u64, int) {
	mut c := relay_test_open(addr)!
	h, n := relay_test_ask(mut c, path)!
	c.close() or {}
	return h, n
}

fn test_relay_same_bytes_as_direct_50_at_once() {
	base := relay_test_fds()
	mut rig := relay_test_rig()!
	mut ths := []thread !string{}
	for i in 0 .. 50 {
		addr := if i % 2 == 0 { rig.addr } else { rig.direct }
		ths << spawn fn (addr string, n int) !string {
			h, got := relay_test_get(addr, '/close/${n}')!
			return '${h} ${got}'
		}(addr, 1000 + i * 977)
	}
	for i, t in ths {
		got := t.wait()!
		// the same size asked through the relay and directly must give the same hash, so compare the pair
		addr := if i % 2 == 0 { rig.direct } else { rig.addr }
		h, n := relay_test_get(addr, '/close/${1000 + i * 977}')!
		assert got == '${h} ${n}', 'request ${i}: ${got} != ${h} ${n}'
	}
	rig.close()
	assert relay_test_settle(base) <= base
}

fn test_relay_20mb_answer_and_speed() {
	base := relay_test_fds()
	mut rig := relay_test_rig()!
	size := 20 * 1024 * 1024
	t0 := time.ticks()
	hd, nd := relay_test_get(rig.direct, '/size/${size}')!
	t1 := time.ticks()
	hr, nr := relay_test_get(rig.addr, '/size/${size}')!
	t2 := time.ticks()
	assert nd == nr
	assert hd == hr
	assert nr > size
	direct_s := f64(t1 - t0) / 1000.0
	relay_s := f64(t2 - t1) / 1000.0
	println('RELAY 20 MB: direct ${direct_s:.3f} s (${20.0 / direct_s:.0f} MB/s), relay ${relay_s:.3f} s (${20.0 / relay_s:.0f} MB/s)')
	rig.close()
	assert relay_test_settle(base) <= base
}

fn test_relay_kept_alive_connection() {
	base := relay_test_fds()
	mut rig := relay_test_rig()!
	mut c := relay_test_open(rig.addr)!
	mut d := relay_test_open(rig.direct)!
	for n in [10, 70000, 1, 300000, 5] {
		hr, nr := relay_test_ask(mut c, '/size/${n}')!
		hd, nd := relay_test_ask(mut d, '/size/${n}')!
		assert nr == nd && hr == hd
	}
	c.close() or {}
	d.close() or {}
	rig.close()
	assert relay_test_settle(base) <= base
}

fn test_relay_server_closes_first() {
	base := relay_test_fds()
	mut rig := relay_test_rig()!
	mut c := relay_test_open(rig.addr)!
	hr, nr := relay_test_ask(mut c, '/close/${3_000_000}')!
	hd, nd := relay_test_get(rig.direct, '/close/${3_000_000}')!
	assert nr == nd && hr == hd
	// the client sees the end of the stream although it has not closed: the server closed first
	mut buf := []u8{len: 16}
	n := c.read(mut buf) or { 0 }
	assert n == 0
	c.close() or {}
	// a server that closes without any answer: the client sees the end, not a hang
	mut e := relay_test_open(rig.addr)!
	e.write_string('GET /dead/0 HTTP/1.1\r\n\r\n')!
	m := e.read(mut buf) or { 0 }
	assert m == 0
	e.close() or {}
	rig.close()
	assert relay_test_settle(base) <= base
}

fn test_relay_client_leaves_early_nothing_stays_open() {
	base := relay_test_fds()
	mut rig := relay_test_rig()!
	for _ in 0 .. 5 {
		// leaves in the middle of a 20 MB answer
		mut c := relay_test_open(rig.addr)!
		c.write_string('GET /size/${20_000_000} HTTP/1.1\r\n\r\n')!
		mut buf := []u8{len: 4096}
		c.read(mut buf)!
		c.close() or {}
		// leaves before sending anything
		mut e := relay_test_open(rig.addr)!
		e.close() or {}
		// leaves after half a request
		mut f := relay_test_open(rig.addr)!
		f.write_string('GET /size/10 HT')!
		f.close() or {}
	}
	left := relay_test_settle(base + 3)
	assert left <= base + 3, 'descriptors ${left}, before ${base} (listeners still open: 3)'
	rig.close()
	assert relay_test_settle(base) <= base
}

fn test_relay_added_time_per_request() {
	mut rig := relay_test_rig()!
	n := 200
	mut direct := f64(0)
	mut relayed := f64(0)
	relay_test_get(rig.direct, '/close/100')! // warm up
	relay_test_get(rig.addr, '/close/100')!
	for _ in 0 .. n {
		t0 := time.ticks()
		relay_test_get(rig.direct, '/close/100')!
		t1 := time.ticks()
		relay_test_get(rig.addr, '/close/100')!
		t2 := time.ticks()
		direct += f64(t1 - t0)
		relayed += f64(t2 - t1)
	}
	println('RELAY added time per request (new connection, handshake included): direct ${direct / n:.2f} ms, relay ${relayed / n:.2f} ms, added ${(relayed - direct) / n:.2f} ms')
	rig.close()
}

// ---- pages ----

// RelayMac is a fake Mac: its fake Backtestd, the hub-side listener of its Links, and what its relay_page counts.
@[heap]
struct RelayMac {
mut:
	web    &net.TcpListener = unsafe { nil }
	hub    &net.TcpListener = unsafe { nil }
	mu     &sync.Mutex      = sync.new_mutex()
	dials  int
	closed bool // the Mac is gone: dial fails, so its slots end
	live   int  // slots that have not ended
}

// relay_test_mac_accept takes the `page` Links of one Mac and offers them to the hub (a thread body).
fn relay_test_mac_accept(mut ln net.TcpListener, name string, mut p Pages) {
	for {
		mut c := ln.accept() or { return }
		l := link_accept(mut c, relay_test_key) or { continue }
		p.offer(name, l)
	}
}

// relay_test_mac starts a fake Mac `name` (answering its name in hold mode) that keeps its page Links ready toward hub_addr.
fn relay_test_mac(name string, mut p Pages) !&RelayMac {
	mut m := &RelayMac{}
	mut web, web_addr := relay_test_server(name)!
	m.web = web
	mut hub := net.listen_tcp(.ip, '127.0.0.1:0')!
	hub_addr := '127.0.0.1:${hub.addr()!.port()!}'
	m.hub = hub
	spawn relay_test_mac_accept(mut hub, name, mut p)
	mut mm := m
	relay_page(fn [mut mm, hub_addr] () !&Link {
		mm.mu.lock()
		gone := mm.closed
		mm.dials++
		mm.mu.unlock()
		if gone {
			return error('this Mac is gone')
		}
		return link_dial(hub_addr, relay_test_key)
	}, web_addr)
	return m
}

// close makes the Mac go away: its listeners close and its next dial fails.
fn (mut m RelayMac) close() {
	m.mu.lock()
	m.closed = true
	m.mu.unlock()
	m.hub.close() or {}
	m.web.close() or {}
}

// relay_test_hold opens a request in hold mode on the hub port and returns the connection and the name that answered
// ('' = the hub closed it at once, without an answer).
fn relay_test_hold(port int) (&net.TcpConn, string) {
	mut c := relay_test_open('127.0.0.1:${port}') or { return unsafe { nil }, '' }
	c.write_string('GET /hold/0 HTTP/1.1\r\n\r\n') or { return c, '' }
	mut buf := []u8{len: 64}
	n := c.read(mut buf) or { 0 }
	return c, buf[..n].bytestr().trim_space()
}

fn test_relay_pages_fewer_requests_gone_and_none() {
	base := relay_test_fds()
	mut p := &Pages{}
	mut a := relay_test_mac('A', mut p)!
	mut b := relay_test_mac('B', mut p)!
	port := relay_test_free_port()
	mut ln := p.serve(port)!
	// let the 4 ready Links of each Mac arrive
	for _ in 0 .. 100 {
		p.mu.lock()
		ready := (p.macs['A'] or { &PageMac{} }).links.len + (p.macs['B'] or { &PageMac{} }).links.len
		p.mu.unlock()
		if ready >= 8 {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	// hold 6 requests open: the Mac with fewer requests in progress is chosen, so 3 and 3
	mut held := []&net.TcpConn{}
	mut who_held := []string{}
	mut count := map[string]int{}
	for _ in 0 .. 6 {
		c, who := relay_test_hold(port)
		assert who in ['A', 'B'], 'refused with Macs there'
		count[who]++
		held << c
		who_held << who
		diff := count['A'] - count['B']
		assert diff >= -1 && diff <= 1, 'unbalanced ${count}'
	}
	assert count['A'] == 3 && count['B'] == 3
	// free one request of A (wait until the hub has counted it): A has fewer in progress, so it takes the next
	idx := who_held.index('A')
	held[idx].close() or {}
	for _ in 0 .. 100 {
		p.mu.lock()
		busy := (p.macs['A'] or { &PageMac{} }).busy
		p.mu.unlock()
		if busy == 2 {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	c2, who2 := relay_test_hold(port)
	held << c2
	assert who2 == 'A', 'the Mac with fewer requests in progress was not chosen: ${who2}'
	// a Mac that goes away is no longer chosen
	b.close()
	p.gone('B')
	for _ in 0 .. 3 {
		c, who := relay_test_hold(port)
		assert who == 'A', 'chose ${who} after B went away'
		held << c
	}
	// none: the connection is closed in under 0.2 s
	a.close()
	p.gone('A')
	t0 := time.ticks()
	mut dead, who := relay_test_hold(port)
	took := time.ticks() - t0
	dead.close() or {}
	assert who == ''
	assert took < 200, 'refused after ${took} ms'
	println('RELAY refusal with no Mac: ${took} ms')
	for mut c in held {
		c.close() or {}
	}
	ln.close() or {}
	assert relay_test_settle(base) <= base
}

fn test_relay_pages_used_link_replaced_20_in_a_row() {
	base := relay_test_fds()
	mut p := &Pages{}
	mut a := relay_test_mac('A', mut p)!
	relay_test_wait_ready(mut p, 4)
	port := relay_test_free_port()
	mut ln := p.serve(port)!
	mut worst := i64(0)
	for i in 0 .. 20 {
		t0 := time.ticks()
		mut c, who := relay_test_hold(port)
		took := time.ticks() - t0
		c.close() or {}
		assert who == 'A', 'request ${i} was refused'
		if took > worst {
			worst = took
		}
	}
	println('RELAY 20 page requests in a row: all served, slowest ${worst} ms')
	assert worst < 200, 'a request waited ${worst} ms'
	// each used Link was replaced: the Mac dialed 4 + 20 times (the last replacements may still be in flight)
	for _ in 0 .. 100 {
		a.mu.lock()
		d := a.dials
		a.mu.unlock()
		if d >= 24 {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert a.dials >= 24, 'dials ${a.dials}'
	// the Mac goes away: its slots end (no dial after the failed ones), the descriptors come back
	a.close()
	p.gone('A')
	ln.close() or {}
	assert relay_test_settle(base) <= base
	time.sleep(500 * time.millisecond) // the 4 idle slots dial once more, fail and end
	a.mu.lock()
	before := a.dials
	a.mu.unlock()
	time.sleep(400 * time.millisecond)
	a.mu.lock()
	after := a.dials
	a.mu.unlock()
	assert before == after, 'slots still dialing'
}

// relay_test_dead_link offers the hub a ready `page` Link of Mac `name` whose spoke side has already closed.
fn relay_test_dead_link(name string, mut p Pages) ! {
	mut ln := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := '127.0.0.1:${ln.addr()!.port()!}'
	t := spawn fn (mut ln net.TcpListener) !&Link {
		mut c := ln.accept()!
		return link_accept(mut c, relay_test_key)
	}(mut ln)
	mut spoke := link_dial(addr, relay_test_key)!
	l := t.wait()!
	ln.close() or {}
	spoke.close()
	p.offer(name, l)
}

fn test_relay_pages_a_dead_ready_link_does_not_cost_the_request() {
	base := relay_test_fds()
	mut p := &Pages{}
	// A is chosen first (no request, first name): its 3 ready Links are dead, then B serves
	for _ in 0 .. 3 {
		relay_test_dead_link('A', mut p)!
	}
	// B: two dead ones in front of its own 4 live ones
	for _ in 0 .. 2 {
		relay_test_dead_link('B', mut p)!
	}
	mut b := relay_test_mac('B', mut p)!
	relay_test_wait_ready(mut p, 9)
	port := relay_test_free_port()
	mut ln := p.serve(port)!
	t0 := time.ticks()
	mut c, who := relay_test_hold(port)
	took := time.ticks() - t0
	println('RELAY 5 dead ready Links before a live one: served by "${who}" in ${took} ms')
	assert who == 'B', 'the request met a dead Link and was lost'
	assert took < 1000
	p.mu.lock()
	busy_a := (p.macs['A'] or { &PageMac{} }).busy
	busy_b := (p.macs['B'] or { &PageMac{} }).busy
	p.mu.unlock()
	assert busy_a == 0 && busy_b == 1, 'requests in progress: A ${busy_a}, B ${busy_b}'
	c.close() or {}
	b.close()
	p.gone('B')
	// only dead Links left: refused, not kept waiting
	relay_test_dead_link('A', mut p)!
	mut d, none_there := relay_test_hold(port)
	assert none_there == ''
	d.close() or {}
	ln.close() or {}
	assert relay_test_settle(base) <= base
}

// relay_test_wait_ready waits (at most 1 s) until the hub holds at least `want` ready Links in all.
fn relay_test_wait_ready(mut p Pages, want int) {
	for _ in 0 .. 100 {
		p.mu.lock()
		mut n := 0
		for _, m in p.macs {
			n += m.links.len
		}
		p.mu.unlock()
		if n >= want {
			return
		}
		time.sleep(10 * time.millisecond)
	}
}

// A spoke with a candle router but no copy (not in candles_copy.macs): the bytes are relayed exactly as before, nothing is read
// first and nothing is logged (candles.v is never asked). Added for PLAN-CANDLES.md T7.
fn test_relay_router_without_a_copy_keeps_the_plain_relay() {
	mut r := relay_test_rig()!
	defer {
		r.close()
	}
	log := os.join_path(os.temp_dir(), 'spokd-relay-router-${os.getpid()}.log')
	os.rm(log) or {}
	mut asked := &RelayTestCount{}
	router := candle_router_new(log, fn () bool {
		return false
	}, fn [mut asked] () ?CopyActive {
		asked.n++
		return none
	})
	port := relay_test_free_port()
	hub_addr := '127.0.0.1:${r.hub.addr()!.port()!}'
	mut spoke := relay_candles_routed(port, fn [hub_addr] () !&Link {
		return link_dial(hub_addr, relay_test_key)
	}, router)!
	defer {
		spoke.close() or {}
	}
	addr := '127.0.0.1:${port}'
	for path in ['/size/1000', '/close/300000'] {
		h, n := relay_test_get(addr, path)!
		dh, dn := relay_test_get(r.direct, path)!
		assert h == dh
		assert n == dn
	}
	// a kept-alive connection still carries several requests
	mut c := relay_test_open(addr)!
	dh, dn := relay_test_get(r.direct, '/size/5000')!
	for _ in 0 .. 3 {
		h, n := relay_test_ask(mut c, '/size/5000')!
		assert h == dh
		assert n == dn
	}
	c.close() or {}
	assert asked.n == 0
	assert !os.exists(log)
}

// RelayTestCount counts calls from a closure.
@[heap]
struct RelayTestCount {
mut:
	n int
}

// Equally busy Macs: the order of `priority` decides, not the name; a busier one is passed over.
fn test_relay_pages_priority_decides_ties() {
	mut p := &Pages{
		priority: ['B']
	}
	for name in ['A', 'B'] {
		relay_test_dead_link(name, mut p)!
		relay_test_dead_link(name, mut p)!
	}
	mut first, l1 := p.pick() or { panic('no Mac') }
	assert first == p.macs['B'] or { panic('B') }
	mut second, l2 := p.pick() or { panic('no Mac') }
	assert second == p.macs['A'] or { panic('A') }
	p.finish(mut first)
	p.finish(mut second)
	l1.close()
	l2.close()
	p.gone('A')
	p.gone('B')
}
