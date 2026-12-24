// beacon.v: how a spoke finds the hub. The hub shouts "spokd1 <hub port> <unix time> <hex HMAC>" by UDP every 2 s;
// a spoke listens, accepts only a text signed with the shared key and recent, and takes the sender's address.
// A new Mac that has no key yet (`spokd join`, pair.v) can only check the shape of the text (beacon_find_unsigned).
// Wired in: hub and spoke commands (main.v, later). Plan: PLAN.md, "Contract between the files".
module main

import crypto.hmac
import crypto.sha256
import net
import time

const beacon_every_ms = 2000 // the hub repeats every 2 s, so a spoke that starts anywhere hears it in at most 2 s
const beacon_step_ms = 100 // sleep slice: the stop signal is seen within 100 ms
const beacon_max_age_s = 60 // clocks may differ by 60 s at most; more and the hub is not found (documented limit)
const beacon_max_text = 256 // a real text is about 100 bytes; the rest is not ours

// beacon_hmac is HMAC-SHA256 of data (V's crypto.hmac), the signature of a text.
fn beacon_hmac(key []u8, data []u8) []u8 {
	return hmac.new(key, data, sha256.sum, sha256.block_size)
}

// beacon_hex writes bytes as lowercase hex.
fn beacon_hex(b []u8) string {
	return b.hex()
}

// beacon_text builds the signed text for a hub port at a unix time.
fn beacon_text(key []u8, hub_port int, ts i64) string {
	head := 'spokd1 ${hub_port} ${ts}'
	return '${head} ${beacon_hex(beacon_hmac(key, head.bytes()))}'
}

// beacon_parse checks a received text: shape, port range, HMAC (constant time), time within 60 s.
// Returns the hub port from the text. Anything else is an error: the caller ignores it.
fn beacon_parse(key []u8, text string, now i64) !int {
	port := beacon_shape(text)!
	parts := text.split(' ')
	got := beacon_unhex(parts[3]) or { return error('bad hex') }
	want := beacon_hmac(key, 'spokd1 ${parts[1]} ${parts[2]}'.bytes())
	if got.len != want.len || !hmac.equal(got, want) {
		return error('bad signature')
	}
	ts := parts[2].i64()
	if ts < now - beacon_max_age_s || ts > now + beacon_max_age_s {
		return error('bad time')
	}
	return port
}

// beacon_shape checks what can be checked without the key: four words, `spokd1`, a port from 1 to 65535, a time of
// digits, a signature of 64 lowercase hex characters. Returns the port. A new Mac that pairs (pair.v) has no key yet.
fn beacon_shape(text string) !int {
	parts := text.split(' ')
	if parts.len != 4 || parts[0] != 'spokd1' {
		return error('not a beacon')
	}
	if parts[1].len == 0 || parts[1].len > 5 || !beacon_digits(parts[1]) || !beacon_digits(parts[2])
		|| parts[2].len > 12 {
		return error('bad number')
	}
	port := parts[1].int()
	if port < 1 || port > 65535 {
		return error('bad port')
	}
	sig := beacon_unhex(parts[3]) or { return error('bad hex') }
	if sig.len != 32 {
		return error('bad signature length')
	}
	return port
}

// beacon_digits is true for a non empty text of ASCII digits only.
fn beacon_digits(s string) bool {
	if s.len == 0 {
		return false
	}
	for c in s {
		if c < `0` || c > `9` {
			return false
		}
	}
	return true
}

// beacon_unhex decodes lowercase hex (exactly what beacon_hex writes); anything else is an error.
fn beacon_unhex(s string) ![]u8 {
	if s.len % 2 != 0 {
		return error('odd length')
	}
	for c in s {
		if !((c >= `0` && c <= `9`) || (c >= `a` && c <= `f`)) {
			return error('not lowercase hex')
		}
	}
	mut out := []u8{cap: s.len / 2}
	for i := 0; i < s.len; i += 2 {
		out << u8(s[i..i + 2].parse_uint(16, 8)!)
	}
	return out
}

// beacon_stopped is true when the stop channel has a value or is closed; never blocks.
fn beacon_stopped(stop chan bool) bool {
	mut v := false
	select {
		_ := <-stop {
			v = true
		}
		else {
		}
	}
	return v
}

// beacon_shout sends the text once to the broadcast address and to this Mac; each failure is returned, not fatal.
fn beacon_shout(mut c net.UdpConn, text string, find_port int) {
	for host in ['255.255.255.255', '127.0.0.1'] {
		addrs := net.resolve_addrs('${host}:${find_port}', .ip, .udp) or { continue }
		c.write_to_string(addrs[0], text) or {} // no network: this try is lost, the next one in 2 s may work
	}
}

// beacon_open opens the sending socket (any local port, broadcast allowed).
fn beacon_open() !&net.UdpConn {
	mut c := net.listen_udp('0.0.0.0:0')!
	c.sock.set_option_bool(.broadcast, true)!
	return c
}

// beacon_send is the hub's voice: every 2 s it sends the signed text to 255.255.255.255 and 127.0.0.1, on find_port,
// until stop receives a value or is closed. A socket or send error never ends it: it opens again and retries.
// Ends within 100 ms of stop.
pub fn beacon_send(key []u8, hub_port int, find_port int, stop chan bool) {
	for {
		beacon_round(key, hub_port, find_port)
		if beacon_pause(stop) {
			return
		}
	}
}

// beacon_pause waits 2 s in slices of 100 ms; true as soon as stop has a value (the value is consumed, so the caller must return).
fn beacon_pause(stop chan bool) bool {
	for _ in 0 .. beacon_every_ms / beacon_step_ms {
		if beacon_stopped(stop) {
			return true
		}
		time.sleep(beacon_step_ms * time.millisecond)
	}
	return false
}

// beacon_round opens a fresh socket, shouts once, closes it. A fresh socket each round is what makes
// "no network" harmless: a failed open or send is lost, the next round (2 s later) tries again.
fn beacon_round(key []u8, hub_port int, find_port int) {
	mut c := beacon_open() or { return }
	beacon_shout(mut c, beacon_text(key, hub_port, time.now().unix()), find_port)
	c.close() or {}
}

// beacon_find listens on find_port for up to wait_s seconds and returns "ip:port" of the hub: the sender's address
// with the port written in the text. Texts that are not correctly signed, are too old or too new, or are garbage
// are ignored. Error when nothing valid came in time. Needs the clocks of hub and spoke within 60 s.
pub fn beacon_find(key []u8, find_port int, wait_s int) !string {
	return beacon_listen(find_port, wait_s, fn [key] (text string) !int {
		return beacon_parse(key, text, time.now().unix())
	})
}

// beacon_find_unsigned is beacon_find for a Mac that has no key yet (pairing, pair.v): it takes the first well-formed text
// (beacon_shape), signature and time unchecked. Anyone on the network can send one; the pairing itself notices a false hub.
pub fn beacon_find_unsigned(find_port int, wait_s int) !string {
	return beacon_listen(find_port, wait_s, beacon_shape)
}

// beacon_listen listens on find_port for up to wait_s seconds; `accept` gives the hub port of a text, or an error for a text
// to ignore. Returns "ip of the sender:port".
fn beacon_listen(find_port int, wait_s int, accept fn (string) !int) !string {
	mut c := net.listen_udp('0.0.0.0:${find_port}')!
	defer {
		c.close() or {}
	}
	c.set_read_timeout(100 * time.millisecond)
	end := time.now().add(wait_s * time.second)
	mut buf := []u8{len: 512}
	for time.now() < end {
		n, from := c.read(mut buf) or { continue } // timeout or transient error: look at the clock, try again
		if n <= 0 || n > beacon_max_text {
			continue
		}
		port := accept(buf[..n].bytestr()) or { continue }
		return '${beacon_host(from)}:${port}'
	}
	return error('no hub found on port ${find_port} in ${wait_s} s')
}

// beacon_host is the IP part of a sender address ("192.168.1.5:5000" gives "192.168.1.5").
fn beacon_host(a net.Addr) string {
	s := a.str()
	i := s.last_index(':') or { return s }
	return s[..i]
}
