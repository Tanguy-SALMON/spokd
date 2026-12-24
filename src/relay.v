// relay.v: passes the bytes of a TCP connection through a Link, both ways, as they are (SPOKD.md section 3, PLAN.md "relay.v").
// Used for the candles (a program asks 127.0.0.1 on a spoke, the request reaches the hub's Candlesourcd) and for the pages
// (Backtestd asks the hub on 127.0.0.1, the request reaches the Backtestd of the Mac with the fewest requests in progress).
// Event `bytes`: data = raw bytes of one read; empty data = that side has finished sending (a half close, like shutdown(write)).
// Every connection has its own Link, so there is no mixing of requests; nothing is parsed, so nothing is changed.
// Where it is wired: spoke.v (relay_candles_routed, relay_page) and hub.v (Pages, relay_pipe on the hub side of a candles Link).
// On a spoke with a copy of Candlesourcd, relay_candle_conn gives the connection to the candle router (candles.v) instead.
// Tests: src/relay_test.v.
module main

import net
import sync
import time

// Event name of the bytes of a connection.
const relay_ev = 'bytes'

// Size of one read of a connection: a piece far below frame_max, big enough for speed (one HMAC and one write per piece).
const relay_chunk = 128 * 1024

// Time the client side gets to finish sending after the other side has finished: a client that never closes must not keep the relay.
const relay_grace_s = 5

// Number of `page` Links a spoke keeps ready, so a request never waits for a new connection.
const relay_page_ready = 4

// Pause before a spoke redials a ready Link that was cut: stops a tight loop when the hub refuses at once.
const relay_redial_ms = 200

// relay_cut ends both sides now: the Link is closed (its reader is woken) and the socket is shut down (its reader is woken).
fn relay_cut(mut c net.TcpConn, mut l Link) {
	l.close()
	net.shutdown(c.sock.handle)
}

// relay_up copies the connection to the Link until the connection ends (a read of 0 bytes or an error), then sends the empty
// message that says "finished". A Link that cannot be written cuts everything. `done` gets true when it returns.
fn relay_up(mut c net.TcpConn, mut l Link, done chan bool) {
	mut buf := []u8{len: relay_chunk}
	for {
		n := c.read_ptr(buf.data, buf.len) or { 0 }
		if n <= 0 {
			l.emit(Msg{ ev: relay_ev }) or { relay_cut(mut c, mut l) }
			break
		}
		l.emit(Msg{ ev: relay_ev, data: buf[..n].clone() }) or {
			relay_cut(mut c, mut l)
			break
		}
	}
	done <- true
}

// RelayTee keeps a copy of the first `max` bytes the other side sends (candles.v shadow mode compares the hub's answer);
// max 0 = no copy. The bytes to the client are not changed.
struct RelayTee {
	max int
mut:
	got []u8
}

// relay_down copies the Link to the connection until the empty message arrives (then the connection is half closed: the client
// sees the end of the answer) or until something fails (then everything is cut). Returns true when it ended cleanly.
fn relay_down(mut c net.TcpConn, mut l Link, mut tee RelayTee) bool {
	for {
		m := l.next(0) or {
			relay_cut(mut c, mut l)
			return false
		}
		if m.ev != relay_ev {
			continue
		}
		if m.data.len == 0 {
			net.shutdown(c.sock.handle, how: .write)
			return true
		}
		c.write(m.data) or {
			relay_cut(mut c, mut l)
			return false
		}
		if tee.got.len < tee.max {
			tee.got << m.data[..int_min(tee.max - tee.got.len, m.data.len)]
		}
	}
	return false
}

// relay_run is relay_pipe; `down_over` = the other side has already said it has finished (its empty message was read);
// `tee` gets a copy of what the other side sends (RelayTee).
fn relay_run(mut c net.TcpConn, mut l Link, down_over bool, mut tee RelayTee) {
	c.set_read_timeout(time.infinite)
	done := chan bool{cap: 1}
	up := spawn relay_up(mut c, mut l, done)
	if !down_over {
		relay_down(mut c, mut l, mut tee)
	}
	// The other side is finished: the client normally closes at once; if not, it is cut after the grace time.
	select {
		_ := <-done {
		}
		relay_grace_s * time.second {
			relay_cut(mut c, mut l)
			_ := <-done
		}
	}
	up.wait()
	l.close()
	c.close() or {}
}

// relay_pipe passes bytes both ways between c and l (event `bytes`; empty data = that side has finished) and returns when both
// sides have finished or one is cut. The connection and the Link are closed when it returns: one pair is for one request.
pub fn relay_pipe(mut c net.TcpConn, mut l Link) {
	mut no_tee := RelayTee{}
	relay_run(mut c, mut l, false, mut no_tee)
}

// relay_candle_conn serves one connection of a program on a spoke: when this Mac has a copy of Candlesourcd (router r not nil
// and the Mac listed), the router decides (candles.v); otherwise one new Link to the hub, then relay_pipe, as before.
fn relay_candle_conn(mut c net.TcpConn, dial fn () !&Link, r &CandleRouter) {
	if !isnil(r) {
		mut rr := unsafe { r }
		if rr.is_listed() {
			rr.serve(mut c, dial)
			return
		}
	}
	mut l := dial() or {
		c.close() or {}
		return
	}
	relay_pipe(mut c, mut l)
}

// relay_accept_loop accepts the connections of ln until it is closed and gives each to its own thread with `serve`.
fn relay_accept_loop(mut ln net.TcpListener, serve fn (mut c net.TcpConn)) {
	for {
		mut c := ln.accept() or { return }
		spawn serve(mut c)
	}
}

// relay_candles (spoke): listens on 127.0.0.1:port; each connection gets its own Link from `dial` (the `candles` Link to the hub)
// and is piped through it. When the hub cannot be reached the connection is closed at once. Close the listener to stop.
pub fn relay_candles(port int, dial fn () !&Link) !&net.TcpListener {
	return relay_candles_routed(port, dial, unsafe { nil })
}

// relay_candles_routed is relay_candles with the candle router r of a spoke that may have a copy (candles.v); r nil = none.
fn relay_candles_routed(port int, dial fn () !&Link, r &CandleRouter) !&net.TcpListener {
	mut ln := net.listen_tcp(.ip, '127.0.0.1:${port}')!
	spawn relay_accept_loop(mut ln, fn [dial, r] (mut c net.TcpConn) {
		relay_candle_conn(mut c, dial, r)
	})
	return ln
}

// PageMac is what the hub knows of one Mac: the `page` Links it keeps ready and the requests it is serving.
struct PageMac {
mut:
	links []&Link
	busy  int
}

// Pages (hub): the `page` Links that spokes keep ready, by Mac name.
@[heap]
pub struct Pages {
mut:
	mu       &sync.Mutex = sync.new_mutex()
	macs     map[string]&PageMac
	priority []string // spokd.json "priority": who serves a page first when equally busy
}

// offer keeps a ready `page` Link of the Mac `mac` (it waits for the first bytes of a request).
pub fn (mut p Pages) offer(mac string, l &Link) {
	p.mu.lock()
	defer {
		p.mu.unlock()
	}
	if mac !in p.macs {
		p.macs[mac] = &PageMac{}
	}
	mut m := p.macs[mac] or { return }
	m.links << l
}

// gone forgets a Mac that went away: its ready Links are closed and it is no longer chosen.
pub fn (mut p Pages) gone(mac string) {
	p.mu.lock()
	m := p.macs[mac] or {
		p.mu.unlock()
		return
	}
	links := m.links.clone()
	p.macs.delete(mac)
	p.mu.unlock()
	for i in 0 .. links.len {
		links[i].close()
	}
}

// pick chooses the Mac with a ready Link and the fewest requests in progress (ties: the order of `priority`, then the name), takes one of its
// Links and counts the request. Returns the Mac's record and the Link; none when no Mac has a ready Link.
fn (mut p Pages) pick() ?(&PageMac, &Link) {
	p.mu.lock()
	defer {
		p.mu.unlock()
	}
	mut names := p.macs.keys()
	names.sort()
	mut ordered := []string{}
	for name in p.priority {
		if name in names {
			ordered << name
		}
	}
	ordered << names.filter(it !in p.priority)
	mut best := &PageMac(unsafe { nil })
	for name in ordered {
		m := p.macs[name] or { continue }
		if m.links.len > 0 && (isnil(best) || m.busy < best.busy) {
			best = m
		}
	}
	if isnil(best) {
		return none
	}
	l := best.links[0]
	best.links.delete(0)
	best.busy++
	return best, l
}

// finish uncounts a request of the Mac record m (a Mac forgotten meanwhile has no one to count).
fn (mut p Pages) finish(mut m PageMac) {
	p.mu.lock()
	m.busy--
	p.mu.unlock()
}

// serve_conn serves one client of the hub: a Link of the chosen Mac, or the connection is closed at once when there is none.
// A ready Link can die while it waits: it is dropped and the next one is picked, before any byte of the client is read.
fn (mut p Pages) serve_conn(mut c net.TcpConn) {
	for {
		mut m, mut l := p.pick() or {
			c.close() or {}
			return
		}
		if l.is_dead() {
			l.close()
			p.finish(mut m)
			continue
		}
		relay_pipe(mut c, mut l)
		p.finish(mut m)
		return
	}
}

// serve (hub): listens on 127.0.0.1:port; each client is passed to the Mac with the fewest requests in progress, through one of
// its ready Links. No Mac with a Link: the connection is closed at once (Backtestd then calculates the page itself).
// Close the listener to stop.
pub fn (mut p Pages) serve(port int) !&net.TcpListener {
	mut ln := net.listen_tcp(.ip, '127.0.0.1:${port}')!
	pp := p
	spawn relay_accept_loop(mut ln, fn [pp] (mut c net.TcpConn) {
		mut q := pp
		q.serve_conn(mut c)
	})
	return ln
}

// relay_page_serve (spoke): the first bytes of a request have arrived on the ready Link l: connect to `to`, give them, and pipe.
fn relay_page_serve(mut l Link, first Msg, to string) {
	mut c := net.dial_tcp(to) or {
		l.close()
		return
	}
	if first.data.len > 0 {
		c.write(first.data) or {
			l.close()
			c.close() or {}
			return
		}
	} else {
		net.shutdown(c.sock.handle, how: .write)
	}
	mut no_tee := RelayTee{}
	relay_run(mut c, mut l, first.data.len == 0, mut no_tee)
}

// relay_page_slot is one of the ready Links: dial, wait for the first bytes, start the replacement slot at once, then serve.
// A cut ready Link is dialed again after a short pause. It ends when `dial` fails (the caller decides: hub gone, stop).
fn relay_page_slot(dial fn () !&Link, to string) {
	for {
		mut l := dial() or { return }
		first := l.next(0) or {
			l.close()
			time.sleep(relay_redial_ms * time.millisecond)
			continue
		}
		spawn relay_page_slot(dial, to)
		relay_page_serve(mut l, first, to)
		return
	}
}

// relay_page (spoke): keeps 4 `page` Links ready (each from `dial`); a request on one is connected to `to` (this Mac's
// Backtestd) and the Link is replaced at once. Returns after starting; a slot ends when `dial` returns an error.
pub fn relay_page(dial fn () !&Link, to string) {
	for _ in 0 .. relay_page_ready {
		spawn relay_page_slot(dial, to)
	}
}
