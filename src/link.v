// link.v: one TCP connection of Spokd between two programs that know the key (SPOKD.md section 3, PLAN.md "link.v").
// Handshake: each side sends 32 random bytes; each then proves the key with an HMAC over a label of its side and both
// random values; the connection key is an HMAC of both values under another label. After it every message is a signed
// frame (frame.v), the counters start at 0 for each direction.
// A stranger gets 32 random bytes and nothing else; the listener reads nothing more, and allocates nothing large,
// before the proof is accepted, and the whole handshake has 5 s, however slowly the bytes come.
// A frame that stops half way is given up after 10 s without a byte, also by next(0). After the handshake a write that
// waits 30 s without room is given up too.
// Tests: src/link_test.v.
module main

import crypto.rand
import net
import sync
import time

// Size of a random value and of a proof (HMAC-SHA256).
const link_nonce_len = 32

// Time allowed to the whole handshake: a stranger or a stuck program must not hold the listener.
const link_handshake_s = 5

// Longest silence allowed inside a frame that has begun: the 10 s after which SPOKD.md calls a Mac lost.
const link_stall_s = 10

// Longest wait of a write for room after the handshake: a Mac that no longer reads must not block emit for ever.
// Well above link_stall_s, so a Mac that is only busy for a moment is not cut.
const link_write_timeout_s = 30

// Label of the proof of the side that dials; differs from the other so a proof sent back (reflection) is refused.
const link_label_dial = 'spokd1 proof dial'

// Label of the proof of the side that listens.
const link_label_listen = 'spokd1 proof listen'

// Label of the connection key, so it is never equal to a proof.
const link_label_conn = 'spokd1 connection key'

// Direction byte signed in every frame sent by the dialing side.
const link_dir_dial = u8(1)

// Direction byte signed in every frame sent by the listening side.
const link_dir_listen = u8(2)

// Length and tag that open every frame on the wire (frame.v): u32 length, then the 32 bytes HMAC.
const link_head_len = 36

// Largest length accepted before the payload is allocated: the data limit of frame.v plus room for the head.
const link_payload_max = frame_max + 64 * 1024

// Flags of the look of is_dead: MSG_PEEK (0x02 on every system; private in net) leaves the byte there, and it never waits.
const link_peek = 0x02 | net.msg_dontwait

// Link is one authenticated TCP connection. emit may be called from any thread, next from one thread only.
// close may be called from any thread at any time, it also ends a next or an emit that is waiting.
@[heap]
pub struct Link {
mut:
	conn    &net.TcpConn = unsafe { nil }
	key     []u8 // connection key: signs the frames
	dir_out u8   // direction byte of what this side sends
	dir_in  u8   // direction byte of what the other side sends
	n_out   u64  // messages sent, guarded by wmu
	n_in    u64  // messages received, used by the one reader only
	wmu     &sync.Mutex = sync.new_mutex() // one writer at a time: a whole message is written
	smu     &sync.Mutex = sync.new_mutex() // guards closed, busy, fd_shut (never held during network waits)
	closed  bool
	busy    int  // emit and next in progress; the descriptor is closed when the last one leaves
	fd_shut bool // the descriptor is closed
	handle  int
}

// link_random returns 32 random bytes.
fn link_random() ![]u8 {
	mut b := []u8{len: link_nonce_len}
	rand.read(mut b)!
	return b
}

// link_cat joins byte arrays into one new array.
fn link_cat(parts [][]u8) []u8 {
	mut out := []u8{}
	for p in parts {
		out << p
	}
	return out
}

// link_proof returns the proof of one side: HMAC(key, label | dial random | listen random).
fn link_proof(key []u8, label string, nd []u8, nl []u8) []u8 {
	return frame_hmac(key, link_cat([label.bytes(), nd, nl]))
}

// link_read_exact reads exactly buf.len bytes. A timeout is returned as the error of net (code err_timed_out_code);
// the number of bytes read before it goes to `got`, so the caller can say where a frame was cut, and may start with the first bytes already there.
fn link_read_exact(mut c net.TcpConn, mut buf []u8, got &int) ! {
	for unsafe { *got } < buf.len {
		done := unsafe { *got }
		n := c.read_ptr(unsafe { &u8(buf.data) + done }, buf.len - done)!
		if n <= 0 {
			return error('link: closed by the other side')
		}
		unsafe {
			*got += n
		}
	}
}

// link_read_until reads n bytes in a fresh array (n is small, handshake only), all of them before `end`, a time of
// time.sys_mono_now: the timeout of net restarts at every byte, so it is cut to the time left before each read.
fn link_read_until(mut c net.TcpConn, n int, end u64) ![]u8 {
	mut buf := []u8{len: n}
	mut got := 0
	for got < n {
		now := time.sys_mono_now()
		if now >= end {
			return error('link: too slow')
		}
		// at least 1 ms: the system takes a timeout rounded to 0 as no timeout
		left := time.Duration(i64(end - now))
		c.set_read_timeout(if left < time.millisecond { time.millisecond } else { left })
		got += c.read_ptr(unsafe { &u8(buf.data) + got }, n - got)!
	}
	return buf
}

// link_new wraps an authenticated connection and keeps the descriptor for close. The socket becomes non-blocking:
// V applies a write timeout only then (a blocking send waits for ever); reads then wait with select, same timeouts.
fn link_new(mut c net.TcpConn, key []u8, dialer bool) !&Link {
	net.set_blocking(c.sock.handle, false)!
	c.is_blocking = false
	c.set_write_timeout(link_write_timeout_s * time.second)
	return &Link{
		conn:    c
		key:     key
		dir_out: if dialer { link_dir_dial } else { link_dir_listen }
		dir_in:  if dialer { link_dir_listen } else { link_dir_dial }
		handle:  c.sock.handle
	}
}

// link_deadline is the end of a handshake that starts now, a time of time.sys_mono_now: link_handshake_s from now.
fn link_deadline() u64 {
	return time.sys_mono_now() + u64(link_handshake_s * time.second)
}

// link_handshake runs the handshake of one side on c and returns the connection key.
// Dialer: sends its random, reads the other, sends its proof, checks the proof of the listener.
// Listener: reads the random of the dialer (link_first), then link_listen.
// All of it ends within link_handshake_s; the few bytes written always fit in the buffer of a new connection.
fn link_handshake(mut c net.TcpConn, key []u8, dialer bool) ![]u8 {
	end := link_deadline()
	if !dialer {
		return link_listen(mut c, key, link_first(mut c, end)!, end)
	}
	c.set_write_timeout(link_handshake_s * time.second)
	nd := link_random()!
	c.write(nd)!
	nl := link_read_until(mut c, link_nonce_len, end)!
	c.write(link_proof(key, link_label_dial, nd, nl))!
	theirs := link_read_until(mut c, link_nonce_len, end)!
	if !frame_equal(theirs, link_proof(key, link_label_listen, nd, nl)) {
		return error('link: the listener does not know the key')
	}
	return frame_hmac(key, link_cat([link_label_conn.bytes(), nd, nl]))
}

// link_first reads the first 32 bytes of a connection just accepted (the random of a dialer, or the mark of a pairing,
// pair.v), all before `end` (link_deadline), and gives the writes of the handshake the same time.
fn link_first(mut c net.TcpConn, end u64) ![]u8 {
	c.set_write_timeout(link_handshake_s * time.second)
	return link_read_until(mut c, link_nonce_len, end)
}

// link_listen is the rest of the listening side, the random `nd` of the dialer read: it sends its own random, checks the
// proof of the dialer, and only then sends its proof. Returns the connection key.
fn link_listen(mut c net.TcpConn, key []u8, nd []u8, end u64) ![]u8 {
	nl := link_random()!
	c.write(nl)!
	theirs := link_read_until(mut c, link_nonce_len, end)!
	if !frame_equal(theirs, link_proof(key, link_label_dial, nd, nl)) {
		return error('link: the dialer does not know the key')
	}
	c.write(link_proof(key, link_label_listen, nd, nl))!
	return frame_hmac(key, link_cat([link_label_conn.bytes(), nd, nl]))
}

// link_start runs the handshake on c; on failure c is closed and nothing is returned.
fn link_start(mut c net.TcpConn, key []u8, dialer bool) !&Link {
	if key.len == 0 {
		c.close() or {}
		return error('link: empty key')
	}
	ck := link_handshake(mut c, key, dialer) or {
		c.close() or {}
		return error('link: handshake failed: ${err.msg()}')
	}
	return link_wrap(mut c, ck, dialer)
}

// link_wrap makes the Link of a connection whose handshake gave the connection key ck; on failure c is closed.
fn link_wrap(mut c net.TcpConn, ck []u8, dialer bool) !&Link {
	return link_new(mut c, ck, dialer) or {
		c.close() or {}
		return error('link: ${err.msg()}')
	}
}

// link_dial connects to addr ("host:port") and proves the key to the listener; an error when the listener
// is not reachable or does not know the key. TCP_NODELAY is on (the default of V's net, checked in the tests).
pub fn link_dial(addr string, key []u8) !&Link {
	mut c := net.dial_tcp(addr)!
	return link_start(mut c, key, true)
}

// link_accept takes over a connection just accepted by a listener: the other side must prove the key within 5 s.
// On any failure the connection is closed. Before the proof it reads 64 bytes in all, and allocates nothing large.
pub fn link_accept(mut c net.TcpConn, key []u8) !&Link {
	return link_start(mut c, key, false)
}

// link_accept_after is link_accept when the first 32 bytes `nd` were already read by link_first with the deadline `end`
// (the hub reads them itself to tell a pairing from a Link). On any failure the connection is closed.
pub fn link_accept_after(mut c net.TcpConn, key []u8, nd []u8, end u64) !&Link {
	if key.len == 0 {
		c.close() or {}
		return error('link: empty key')
	}
	ck := link_listen(mut c, key, nd, end) or {
		c.close() or {}
		return error('link: handshake failed: ${err.msg()}')
	}
	return link_wrap(mut c, ck, false)
}

// link_enter registers an emit or a next; an error when the link is closed.
fn (mut l Link) enter() ! {
	l.smu.lock()
	defer {
		l.smu.unlock()
	}
	if l.closed {
		return error('link: closed')
	}
	l.busy++
}

// link_leave unregisters an emit or a next; the last one out closes the descriptor of a closed link.
fn (mut l Link) leave() {
	l.smu.lock()
	l.busy--
	last := l.closed && l.busy == 0 && !l.fd_shut
	if last {
		l.fd_shut = true
	}
	l.smu.unlock()
	if last {
		l.conn.close() or {}
	}
}

// close ends the connection now. A next or an emit waiting on another thread is woken (shutdown) and returns an
// error; the descriptor itself is closed by the last of them, so no thread ever reads a reused descriptor.
pub fn (mut l Link) close() {
	l.smu.lock()
	if l.closed {
		l.smu.unlock()
		return
	}
	l.closed = true
	now := l.busy == 0
	if now {
		l.fd_shut = true
	}
	// Under the mutex (shutdown does not wait): leave() cannot close the descriptor before, so its number cannot be reused.
	net.shutdown(l.handle)
	l.smu.unlock()
	if now {
		l.conn.close() or {}
	}
}

// emit sends one message, from any thread: one mutex, the whole message is written before the next one starts.
// Returns an error when the link is closed or cut (the link is then closed).
pub fn (mut l Link) emit(m Msg) ! {
	l.enter()!
	defer {
		l.leave()
	}
	l.wmu.lock()
	defer {
		l.wmu.unlock()
	}
	wire := frame_encode(l.key, l.dir_out, l.n_out, m)!
	l.n_out++
	l.conn.write(wire) or {
		l.close()
		return error('link: write failed: ${err.msg()}')
	}
}

// is_dead tells, without waiting and without reading anything away, whether the link is closed or the other side has
// closed it. For a Link that has been kept unused. A Mac that vanished without a word (asleep, cable) is not seen here.
fn (mut l Link) is_dead() bool {
	l.enter() or { return true }
	defer {
		l.leave()
	}
	mut b := u8(0)
	n := C.recv(l.handle, &b, 1, link_peek)
	// 0 = closed by the other side; an error other than "nothing to read now" = cut
	return n == 0 || (n < 0 && net.error_code() !in [net.error_eagain, net.error_ewouldblock])
}

// link_idle tells whether err is a read timeout.
fn link_idle(err IError) bool {
	return err.code() == net.err_timed_out_code
}

// link_wait_s turns the timeout of next into a duration: 0 = wait for ever.
fn link_wait_s(timeout_s int) time.Duration {
	if timeout_s <= 0 {
		return time.infinite
	}
	return timeout_s * time.second
}

// next returns the next message, from ONE thread. timeout_s 0 waits for ever. A timeout with nothing received returns
// an error and leaves the link usable (see link_idle); every other error (cut, bad length, bad signature: a changed,
// repeated, dropped or reordered message, or a frame that stops half way) closes the link.
pub fn (mut l Link) next(timeout_s int) !Msg {
	l.enter()!
	defer {
		l.leave()
	}
	l.conn.set_read_timeout(link_wait_s(timeout_s))
	m := l.read_frame(timeout_s <= 0 || timeout_s > link_stall_s) or {
		if !link_idle(err) {
			l.close()
		}
		return err
	}
	return m
}

// read_frame reads one frame: length and tag first, the length is checked before the payload is allocated.
// A timeout after the first byte is a cut frame: it is reported as a plain error, so next closes the link.
// limit: once the frame has begun, a silence of link_stall_s ends it (the timeout of next is longer or has no end).
fn (mut l Link) read_frame(limit bool) !Msg {
	mut head := []u8{len: link_head_len}
	mut got := l.conn.read_ptr(head.data, head.len)!
	if limit {
		l.conn.set_read_timeout(link_stall_s * time.second)
	}
	link_read_exact(mut l.conn, mut head, &got) or {
		return error('link: frame cut after ${got} bytes: ${err.msg()}')
	}
	size := int(u32(head[0]) << 24 | u32(head[1]) << 16 | u32(head[2]) << 8 | u32(head[3]))
	if size < 2 || size > link_payload_max {
		return error('link: length ${size} is not acceptable')
	}
	mut payload := []u8{len: size}
	mut pgot := 0
	link_read_exact(mut l.conn, mut payload, &pgot) or {
		return error('link: frame cut: ${err.msg()}')
	}
	m := frame_decode(l.key, l.dir_in, l.n_in, head[4..], payload)!
	l.n_in++
	return m
}
