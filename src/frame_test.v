// frame_test.v: tests of frame.v (signed messages). The bar: a changed, repeated, reordered, wrong-way,
// wrong-key or oversized message is never accepted; HMAC matches RFC 4231; 1 MB messages go at 200 MB/s or more.
module main

import time

const frame_test_key = '0123456789abcdef0123456789abcdef'.bytes() // 32 bytes, test only

// frame_test_split cuts a wire message the way a reader does (length, mac, payload); a length that
// does not match the bytes received is refused, as the connection would hang or read too little.
fn frame_test_split(wire []u8) !([]u8, []u8) {
	if wire.len < 36 {
		return error('short')
	}
	n := int(u32(wire[0]) << 24 | u32(wire[1]) << 16 | u32(wire[2]) << 8 | u32(wire[3]))
	if n != wire.len - 36 {
		return error('length mismatch')
	}
	return wire[4..36].clone(), wire[36..].clone()
}

fn frame_test_decode(key []u8, dir u8, n u64, wire []u8) !Msg {
	mac, payload := frame_test_split(wire)!
	return frame_decode(key, dir, n, mac, payload)
}

fn frame_test_small() Msg {
	return Msg{
		ev:   'job'
		job:  'scalper-v3'
		att:  2
		body: '{"run":"x","é":1}'
		data: [u8(0), 1, 2, 255]
	}
}

fn frame_test_hex(b []u8) string {
	return b.hex()
}

fn test_hmac_rfc4231_case1() {
	got := frame_hmac([]u8{len: 20, init: 0x0b}, 'Hi There'.bytes())
	assert frame_test_hex(got) == 'b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7'
}

fn test_hmac_rfc4231_case2() {
	got := frame_hmac('Jefe'.bytes(), 'what do ya want for nothing?'.bytes())
	assert frame_test_hex(got) == '5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843'
}

fn test_hmac_rfc4231_case6() {
	data := 'Test Using Larger Than Block-Size Key - Hash Key First'.bytes()
	got := frame_hmac([]u8{len: 131, init: 0xaa}, data)
	assert frame_test_hex(got) == '60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54'
}

fn test_equal() {
	assert frame_equal([u8(1), 2, 3], [u8(1), 2, 3])
	assert !frame_equal([u8(1), 2, 3], [u8(1), 2, 4])
	assert !frame_equal([u8(1), 2, 3], [u8(1), 2])
	assert frame_equal([]u8{}, []u8{})
}

fn test_round_trip_small() {
	m := frame_test_small()
	wire := frame_encode(frame_test_key, 1, 7, m)!
	got := frame_test_decode(frame_test_key, 1, 7, wire)!
	assert got == m
}

fn test_round_trip_empty_data_and_fields() {
	m := Msg{}
	wire := frame_encode(frame_test_key, 0, 0, m)!
	got := frame_test_decode(frame_test_key, 0, 0, wire)!
	assert got == m
}

fn test_round_trip_binary_data() {
	mut d := []u8{len: 256}
	for i in 0 .. 256 {
		d[i] = u8(i)
	}
	m := Msg{
		ev:   'piece'
		job:  'j'
		data: d
	}
	wire := frame_encode(frame_test_key, 1, 1, m)!
	got := frame_test_decode(frame_test_key, 1, 1, wire)!
	assert got.data == d
}

fn test_round_trip_accents() {
	m := Msg{
		ev:   'échec'
		job:  'étude-à-ç'
		att:  3
		body: '{"why":"pas de bougies pour SQQQ é ü 日本"}'
	}
	wire := frame_encode(frame_test_key, 1, 9, m)!
	got := frame_test_decode(frame_test_key, 1, 9, wire)!
	assert got == m
}

fn test_every_changed_byte_refused() {
	wire := frame_encode(frame_test_key, 1, 5, frame_test_small())!
	for i in 0 .. wire.len {
		mut bad := wire.clone()
		bad[i] ^= 0x01
		if _ := frame_test_decode(frame_test_key, 1, 5, bad) {
			assert false, 'changed byte ${i} of ${wire.len} was accepted'
		}
	}
}

fn test_every_changed_byte_with_all_bits_refused() {
	wire := frame_encode(frame_test_key, 1, 5, frame_test_small())!
	for i in 0 .. wire.len {
		mut bad := wire.clone()
		bad[i] = ~bad[i]
		if _ := frame_test_decode(frame_test_key, 1, 5, bad) {
			assert false, 'inverted byte ${i} was accepted'
		}
	}
}

fn test_truncated_and_extended_refused() {
	wire := frame_encode(frame_test_key, 1, 5, frame_test_small())!
	for cut in 1 .. wire.len {
		if _ := frame_test_decode(frame_test_key, 1, 5, wire[..wire.len - cut]) {
			assert false, 'truncated by ${cut} accepted'
		}
	}
	mut longer := wire.clone()
	longer << u8(0)
	if _ := frame_test_decode(frame_test_key, 1, 5, longer) {
		assert false, 'extended message accepted'
	}
}

fn test_wrong_counter_refused() {
	wire := frame_encode(frame_test_key, 1, 5, frame_test_small())!
	// replayed (the receiver already moved on), reordered (skipped ahead) and the first one again
	for n in [u64(0), 4, 6, 100, 1 << 40] {
		if _ := frame_test_decode(frame_test_key, 1, n, wire) {
			assert false, 'counter ${n} accepted'
		}
	}
	// the same message twice: accepted at its counter, refused at the next one
	frame_test_decode(frame_test_key, 1, 5, wire)!
	if _ := frame_test_decode(frame_test_key, 1, 6, wire) {
		assert false, 'replay accepted'
	}
}

fn test_wrong_direction_refused() {
	wire := frame_encode(frame_test_key, 1, 5, frame_test_small())!
	if _ := frame_test_decode(frame_test_key, 2, 5, wire) {
		assert false, 'wrong direction accepted'
	}
	if _ := frame_test_decode(frame_test_key, 0, 5, wire) {
		assert false, 'wrong direction 0 accepted'
	}
}

fn test_wrong_key_refused() {
	wire := frame_encode(frame_test_key, 1, 5, frame_test_small())!
	mut other := frame_test_key.clone()
	other[31] ^= 1
	if _ := frame_test_decode(other, 1, 5, wire) {
		assert false, 'wrong key accepted'
	}
}

fn test_oversized_refused() {
	// encode: data above frame_max
	big := Msg{
		ev:   'piece'
		data: []u8{len: frame_max + 1}
	}
	if _ := frame_encode(frame_test_key, 1, 1, big) {
		assert false, 'encode accepted data above frame_max'
	}
	// decode: payload above frame_max + 64 KB is refused before any work, even with a valid-looking mac
	huge := []u8{len: frame_max + 64 * 1024 + 1}
	if _ := frame_decode(frame_test_key, 1, 1, []u8{len: 32}, huge) {
		assert false, 'decode accepted a payload above the limit'
	}
	// exactly frame_max of data still goes through
	ok := Msg{
		ev:   'piece'
		data: []u8{len: frame_max}
	}
	wire := frame_encode(frame_test_key, 1, 1, ok)!
	got := frame_test_decode(frame_test_key, 1, 1, wire)!
	assert got.data.len == frame_max
}

fn test_bad_mac_length_refused() {
	wire := frame_encode(frame_test_key, 1, 5, frame_test_small())!
	payload := wire[36..]
	if _ := frame_decode(frame_test_key, 1, 5, wire[4..35], payload) {
		assert false, 'short mac accepted'
	}
	if _ := frame_decode(frame_test_key, 1, 5, []u8{}, payload) {
		assert false, 'empty mac accepted'
	}
}

// A correctly signed payload whose head is garbage must be an error, not a crash.
fn test_signed_garbage_head_refused() {
	for payload in [[]u8{}, [u8(0)], [u8(0), 9, 1], [u8(0), 2, `x`, `y`], [u8(255), 255, 1, 2]] {
		mut signed := [u8(1), 0, 0, 0, 0, 0, 0, 0, 3]
		signed << payload
		mac := frame_hmac(frame_test_key, signed)
		if _ := frame_decode(frame_test_key, 1, 3, mac, payload) {
			assert false, 'garbage head accepted: ${payload}'
		}
	}
}

fn test_speed_1mb() {
	m := Msg{
		ev:   'piece'
		job:  'j'
		data: []u8{len: 1024 * 1024, init: u8(index)}
	}
	rounds := 200
	sw := time.new_stopwatch()
	for i in 0 .. rounds {
		wire := frame_encode(frame_test_key, 1, u64(i), m)!
		got := frame_test_decode(frame_test_key, 1, u64(i), wire)!
		assert got.data.len == m.data.len
	}
	secs := f64(sw.elapsed().nanoseconds()) / 1e9
	mbps := f64(rounds) / secs
	println('frame speed: ${rounds} x 1 MB encode+decode in ${secs:.3f} s = ${mbps:.0f} MB/s (bar 200)')
	assert mbps >= 200.0
}
