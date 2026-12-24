// pair.v: how a new Mac gets the key with a 6-digit code (SPOKD.md section 1 "Add a Mac" and section 3; PLAN.md "Commands").
// `spokd code` on the hub opens a code (Pairing.open, through the `user` Link of main.v); `spokd join <code>` or `spokd install`
// on the new Mac dials the hub's TCP port and pairs (pair_dial); the hub answers in Hub.serve (hub.v) with pair_listen.
// A code works for ONE Mac, for 10 wrong tries in all (any connection, any address; a try cut after the hub's random counts
// too), and until the hub stops (it lives in memory only). No time limit.
// Wire (all of it within link_handshake_s, at most 96 bytes read by the hub, nothing allocated by size):
//   new Mac -> hub   pair_mark (32 bytes), ns (32 random bytes)       no code open: the hub closes the connection here
//   hub -> new Mac   nh (32 random bytes)                              the try is counted from here
//   new Mac -> hub   proof = HMAC(k, "dial" | ns | nh)                 k = PBKDF2-SHA256(code, label | ns | nh, 100000)
//   hub -> new Mac   wrong: 0, tries left (2 bytes)
//                    right: 1, key XOR HMAC(k, "mask" | ns | nh), HMAC(k, "listen" | ns | nh | masked key) (65 bytes)
// The new Mac checks the last HMAC: a false hub (or a wrong address) that does not know the code is noticed.
// Known limit, said in SPOKD.md: 6 digits are 10^6 codes; whoever records the pairing on the network can try them all
// offline (about 40 hours of one core at 100000 rounds, far less with many) and so work out the key.
// Tests: src/pair_test.v; the real programs in src/main_test.v.
module main

import crypto.pbkdf2
import crypto.rand
import crypto.sha256
import net
import sync
import time

// Digits of a code: the user's choice ("only 6 digit").
const pair_digits = 6

// Wrong tries a code allows, in all: the user's choice ("10 time retry max"). Fits in the one byte of the answer.
const pair_tries = 10

// Rounds of PBKDF2: about 0.15 s per try on the hub (measured, clang build), and slower to guess offline.
const pair_rounds = 100_000

// Labels, so a proof is never equal to a mask or to the hub's signature.
const pair_label_key = 'spokd1 pair key'
const pair_label_dial = 'spokd1 pair dial'
const pair_label_mask = 'spokd1 pair mask'
const pair_label_listen = 'spokd1 pair listen'

// First byte of the hub's answer.
const pair_wrong = u8(0)
const pair_right = u8(1)

// Code of the error of pair_dial when a real hub said the code is wrong: its try is spent, the search for a hub ends (scan.v).
const pair_err_wrong = 2

// Pairing is the open code of the hub. Guarded by its own mutex; never held during a network wait or PBKDF2.
@[heap]
struct Pairing {
mut:
	mu   &sync.Mutex = sync.new_mutex()
	code string // '' = no code open
	left int    // tries not yet begun
	gen  int    // number of the code: a try of a code that was replaced cannot end the new one
}

// PairCode is the body of the answer `ok` to `code` on a `user` Link.
struct PairCode {
	code string
}

// pair_mark is what a pairing sends first instead of the random of a Link (32 bytes; a random equal to it: 2^-256).
fn pair_mark() []u8 {
	mut b := 'spokd1 pair'.bytes()
	b << []u8{len: link_nonce_len - b.len}
	return b
}

// pair_code_ok: exactly 6 ASCII digits.
fn pair_code_ok(code string) bool {
	return code.len == pair_digits && beacon_digits(code)
}

// open makes a new code from crypto.rand (leading zeros kept) with 10 tries; an earlier code ends.
fn (mut p Pairing) open() !string {
	n := rand.int_u64(1_000_000)!
	code := '${n:06}'
	p.mu.lock()
	p.code = code
	p.left = pair_tries
	p.gen++
	p.mu.unlock()
	return code
}

// is_open: a code is open and has tries left.
fn (mut p Pairing) is_open() bool {
	p.mu.lock()
	defer {
		p.mu.unlock()
	}
	return p.code != '' && p.left > 0
}

// take begins a try: one of the tries is used now, whatever comes next. Returns the code and its number, none when no code
// is open or no try is left.
fn (mut p Pairing) take() ?(string, int) {
	p.mu.lock()
	defer {
		p.mu.unlock()
	}
	if p.code == '' || p.left <= 0 {
		return none
	}
	p.left--
	return p.code, p.gen
}

// lost ends a wrong try of code number gen: returns the tries left; at 0 (or once replaced or used) the code is closed.
fn (mut p Pairing) lost(gen int) int {
	p.mu.lock()
	defer {
		p.mu.unlock()
	}
	if gen != p.gen || p.code == '' {
		return 0
	}
	if p.left <= 0 {
		p.code = ''
	}
	return p.left
}

// won ends a right try of code number gen: true when that code was still open (it is closed now: one Mac per code).
fn (mut p Pairing) won(gen int) bool {
	p.mu.lock()
	defer {
		p.mu.unlock()
	}
	if gen != p.gen || p.code == '' {
		return false
	}
	p.code = ''
	p.left = 0
	return true
}

// pair_secret is the key of one pairing: PBKDF2-SHA256 of the code, salted with both randoms.
fn pair_secret(code string, ns []u8, nh []u8) ![]u8 {
	salt := link_cat([pair_label_key.bytes(), ns, nh])
	return pbkdf2.key(code.bytes(), salt, pair_rounds, key_size, sha256.new())
}

// pair_mac is HMAC(k, label | ns | nh | more).
fn pair_mac(k []u8, label string, ns []u8, nh []u8, more []u8) []u8 {
	return frame_hmac(k, link_cat([label.bytes(), ns, nh, more]))
}

// pair_xor is a XOR b, both of the same length.
fn pair_xor(a []u8, b []u8) []u8 {
	mut out := []u8{len: a.len}
	for i in 0 .. a.len {
		out[i] = a[i] ^ b[i]
	}
	return out
}

// pair_listen is the hub's side, once pair_mark was read (by link_first, deadline `end`). It gives `key` to a Mac that knows
// the open code of p. The caller closes c. Returns what happened, for the log: an error for every try that did not join.
fn pair_listen(mut c net.TcpConn, mut p Pairing, key []u8, end u64) !string {
	if !p.is_open() {
		return error('pairing refused: no code open')
	}
	ns := link_read_until(mut c, link_nonce_len, end)!
	code, gen := p.take() or { return error('pairing refused: no code open') }
	nh := link_random()!
	c.write(nh) or {
		p.lost(gen)
		return err
	}
	proof := link_read_until(mut c, link_nonce_len, end) or {
		p.lost(gen)
		return error('pairing cut: ${err.msg()}')
	}
	k := pair_secret(code, ns, nh) or {
		p.lost(gen)
		return err
	}
	if !frame_equal(proof, pair_mac(k, pair_label_dial, ns, nh, [])) || !p.won(gen) {
		left := p.lost(gen)
		c.write([pair_wrong, u8(left)])!
		return error('pairing: wrong code (or used or replaced meanwhile), ${left} tries left')
	}
	masked := pair_xor(key, pair_mac(k, pair_label_mask, ns, nh, []))
	c.write(link_cat([[pair_right], masked, pair_mac(k, pair_label_listen, ns, nh, masked)]))!
	return 'a new Mac has the key; the code is used'
}

// pair_dial is the new Mac's side: it pairs with the hub at addr ("host:port") with `code` and returns the hub's key.
// The key is checked with the hub's signature before it is returned.
fn pair_dial(addr string, code string) ![]u8 {
	if !pair_code_ok(code) {
		return error('this is not a code: `spokd code` on the hub shows ${pair_digits} digits')
	}
	mut c := net.dial_tcp(addr) or { return error('no hub at ${addr}: ${err.msg()}') }
	defer {
		c.close() or {}
	}
	end := link_deadline()
	c.set_write_timeout(link_handshake_s * time.second)
	ns := link_random()!
	c.write(link_cat([pair_mark(), ns]))!
	nh := link_read_until(mut c, link_nonce_len, end) or {
		return error('the hub at ${addr} has no code open: `spokd code` on the hub gives a new one (a code ends after one Mac, after ${pair_tries} wrong tries, and when the hub stops)')
	}
	k := pair_secret(code, ns, nh)!
	c.write(pair_mac(k, pair_label_dial, ns, nh, []))!
	head := link_read_until(mut c, 1, end) or { return error('the hub at ${addr} did not answer: ${err.msg()}') }
	if head[0] == pair_wrong {
		left := int((link_read_until(mut c, 1, end) or { [u8(0)] })[0])
		if left == 0 {
			return error_with_code('wrong code, and no try is left: `spokd code` on the hub gives a new one',
				pair_err_wrong)
		}
		return error_with_code('wrong code: ${left} ${if left == 1 { 'try' } else { 'tries' }} left',
			pair_err_wrong)
	}
	rest := link_read_until(mut c, 2 * key_size, end) or {
		return error('the hub at ${addr} did not answer: ${err.msg()}')
	}
	masked := rest[..key_size]
	if head[0] != pair_right || !frame_equal(rest[key_size..], pair_mac(k, pair_label_listen, ns, nh, masked)) {
		return error('the answer from ${addr} is not signed with this code: not the hub (wrong address, or a false hub)')
	}
	return pair_xor(masked, pair_mac(k, pair_label_mask, ns, nh, []))
}
