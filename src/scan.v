// scan.v: how a Mac finds the hub when no beacon is heard (broadcast blocked by the router, or a hub that just started):
// like cote, nothing to type. It tries TCP port 8140 on every address .1 to .254 of the /24 of each private IPv4 address
// of this Mac (192.168.x, 10.x, 172.16-31.x), and the answer decides which one is the hub: the handshake of the key
// (link.v) for a spoke that has the key, the pairing with the code (pair.v) for a new Mac. The beacon (beacon.v) stays
// first; an address given with --hub skips both.
// One thread, no spawn: non-blocking connects watched with poll(), 64 at once (well under 256, the file limit of a launchd
// job), each batch at most 400 ms, so a /24 takes under 2 s. Every socket is closed before the next batch: the long-running
// spoke keeps no descriptor and no thread (V threads leak on macOS: vlang SKILL section 9).
// Used by main.v (main_spoke, main_pair). Tests: src/scan_test.v (addresses of 127.0.0.1 only, never the real network).
module main

import net
import time

#include <poll.h>

struct C.pollfd {
mut:
	fd      i32
	events  i16
	revents i16
}

fn C.poll(fds &C.pollfd, nfds u32, timeout i32) i32

const scan_batch = 64 // sockets open at once: the spoke holds a few more, launchd allows 256
const scan_wait_ms = 400 // a Mac of the local network answers a connect in a few ms; silence = nobody there

// ScanAddrs gives the addresses to try ("host:port"); a function, so the tests give theirs and never scan the network.
type ScanAddrs = fn () []string

// scan_private is true for a private IPv4 address (RFC 1918): 10/8, 172.16/12, 192.168/16.
fn scan_private(ip string) bool {
	p := ip.split('.')
	if p.len != 4 || !p.all(beacon_digits(it) && it.len <= 3 && it.int() <= 255) {
		return false
	}
	a, b := p[0].int(), p[1].int()
	return a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168)
}

// scan_addrs is "a.b.c.i:port" for i from 1 to 254 of the /24 of each private address of `ips`, each /24 once, in order.
fn scan_addrs(ips []string, port int) []string {
	mut seen := []string{}
	mut out := []string{}
	for ip in ips {
		if !scan_private(ip) {
			continue
		}
		net24 := ip.all_before_last('.')
		if net24 in seen {
			continue
		}
		seen << net24
		for i in 1 .. 255 {
			out << '${net24}.${i}:${port}'
		}
	}
	return out
}

// scan_local is the list of the hub port on the /24 of every interface of this Mac that is up; empty when none is private.
fn scan_local() []string {
	mut ips := []string{}
	for f in net.interfaces() or { []net.Interface{} } {
		if f.up {
			ips << f.addrs
		}
	}
	return scan_addrs(ips, config_default_hub_port)
}

// scan_open tries every address of `addrs` and returns those that accept a TCP connection within wait_ms, in the order
// of `addrs`. Nothing is sent: each connection is closed as soon as it is open.
fn scan_open(addrs []string, wait_ms int) []string {
	mut out := []string{}
	for i := 0; i < addrs.len; i += scan_batch {
		out << scan_batch_open(addrs[i..int_min(i + scan_batch, addrs.len)], wait_ms)
	}
	return out
}

// scan_batch_open is scan_open for at most scan_batch addresses: one non-blocking socket each, poll() until all are
// decided or wait_ms passed, then every socket closed.
fn scan_batch_open(addrs []string, wait_ms int) []string {
	mut fds := []C.pollfd{cap: addrs.len}
	mut ok := []bool{len: addrs.len}
	for i, a in addrs {
		fd, open := scan_connect(a)
		ok[i] = open
		fds << C.pollfd{
			fd:     if open { -1 } else { fd } // poll skips a negative descriptor
			events: i16(C.POLLOUT)
		}
		if open {
			C.close(fd)
		}
	}
	end := time.sys_mono_now() + u64(wait_ms) * u64(time.millisecond)
	for fds.any(it.fd >= 0) {
		now := time.sys_mono_now()
		if now >= end {
			break
		}
		left := i32((end - now) / u64(time.millisecond)) + 1
		if C.poll(unsafe { &fds[0] }, u32(fds.len), left) < 0 && C.errno != C.EINTR {
			break
		}
		for i, mut p in fds {
			if p.fd >= 0 && p.revents != 0 {
				ok[i] = scan_connected(p.fd)
				C.close(p.fd)
				p.fd = -1
			}
		}
	}
	for p in fds {
		if p.fd >= 0 {
			C.close(p.fd) // nobody answered in time
		}
	}
	mut out := []string{}
	for i, a in addrs {
		if ok[i] {
			out << a
		}
	}
	return out
}

// scan_connect starts a non-blocking connect to "host:port". Returns the descriptor (-1 when it could not start) and
// whether it is already open.
fn scan_connect(addr string) (int, bool) {
	sa := (net.resolve_addrs(addr, .ip, .tcp) or { return -1, false })[0] or { return -1, false }
	fd := int(C.socket(C.AF_INET, C.SOCK_STREAM, 0))
	if fd < 0 {
		return -1, false
	}
	C.fcntl(fd, C.F_SETFD, C.FD_CLOEXEC) // the programs of the jobs never inherit it
	net.set_blocking(fd, false) or {
		C.close(fd)
		return -1, false
	}
	if C.connect(fd, voidptr(&sa), sa.len()) == 0 {
		return fd, true
	}
	if C.errno != C.EINPROGRESS {
		C.close(fd)
		return -1, false
	}
	return fd, false
}

// scan_connected is true when the connect of fd succeeded (SO_ERROR 0), once poll said it is decided.
fn scan_connected(fd int) bool {
	e := i32(0)
	n := u32(sizeof(e))
	return C.getsockopt(fd, C.SOL_SOCKET, C.SO_ERROR, &e, &n) == 0 && e == 0
}

// scan_none is the error when no address answered as a hub.
fn scan_none(addrs []string, tried []string) IError {
	if addrs.len == 0 {
		return error('this Mac has no private IPv4 address (192.168.x, 10.x, 172.16-31.x) to look for the hub on')
	}
	nets := addrs.map(it.all_before_last('.')).filter(it != '')
	mut seen := []string{}
	for n in nets {
		if n !in seen {
			seen << n
		}
	}
	port := addrs[0].all_after_last(':')
	head := 'no hub answered on TCP port ${port} of ${seen.map(it + '.0/24').join(', ')}'
	return error(if tried.len == 0 { head } else { '${head} (${tried.join('; ')})' })
}

// scan_paired finds the hub of a spoke that has the key: the first open address of `addrs` that passes the handshake of
// the key. The probe Link is closed at once; the caller dials again.
fn scan_paired(addrs []string, key []u8) !string {
	mut tried := []string{}
	for a in scan_open(addrs, scan_wait_ms) {
		mut l := link_dial(a, key) or {
			tried << '${a}: ${err.msg()}'
			continue
		}
		l.close()
		return a
	}
	return scan_none(addrs, tried)
}

// scan_pair pairs a new Mac: the first open address of `addrs` that pairs with `code` gives the key. A try of the code is
// spent only on a real hub with a code open (pair.v); a wrong code there ends the search, so no second hub spends one.
// Returns the address and the key.
fn scan_pair(addrs []string, code string) !(string, []u8) {
	mut tried := []string{}
	for a in scan_open(addrs, scan_wait_ms) {
		key := pair_dial(a, code) or {
			if err.code() == pair_err_wrong {
				return err
			}
			tried << err.msg()
			continue
		}
		return a, key
	}
	return scan_none(addrs, tried)
}
