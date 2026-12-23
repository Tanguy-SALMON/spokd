// frame.v: the signed message of Spokd (SPOKD.md section 3, PLAN.md "Contract between the files").
// Wire: u32 payload length | 32 bytes HMAC-SHA256 | payload; integers are big endian.
// payload = u16 head length | head JSON {ev, job, att, body} | data.
// The HMAC covers: direction byte, u64 counter (never sent, each side counts), payload.
// So a changed byte, a replayed or reordered message, a wrong way or a wrong key all fail the check.
// Tests: src/frame_test.v.
module main

import json2

#include <CommonCrypto/CommonHMAC.h>

fn C.CCHmac(algorithm u32, key voidptr, key_length u64, data voidptr, data_length u64, mac_out voidptr)

// Largest data of one message; files travel in pieces of 1 MB, well below.
pub const frame_max = 8 * 1024 * 1024

// kCCHmacAlgSHA256 of CommonCrypto.
const frame_alg_sha256 = u32(2)

// Size of an HMAC-SHA256 tag.
const frame_mac_len = 32

// Room above frame_max for the head (u16 length, so at most 64 KB) and its 2-byte length.
const frame_head_room = 64 * 1024

// Largest payload accepted by frame_decode, checked before anything is allocated.
const frame_payload_max = frame_max + frame_head_room

// Msg is one event: ev (name), job (id), att (attempt), body (JSON text of the event), data (raw bytes).
pub struct Msg {
pub mut:
	ev   string
	job  string
	att  int
	body string
	data []u8
}

// FrameHead is the JSON part of a payload: every field of Msg except data.
struct FrameHead {
	ev   string
	job  string
	att  int
	body string
}

// frame_hmac returns the 32-byte HMAC-SHA256 of data under key (CommonCrypto, in libSystem).
pub fn frame_hmac(key []u8, data []u8) []u8 {
	mut out := []u8{len: frame_mac_len}
	C.CCHmac(frame_alg_sha256, key.data, u64(key.len), data.data, u64(data.len), out.data)
	return out
}

// frame_equal compares two byte arrays in constant time (time depends on the length only).
pub fn frame_equal(a []u8, b []u8) bool {
	if a.len != b.len {
		return false
	}
	mut diff := u8(0)
	for i in 0 .. a.len {
		diff |= a[i] ^ b[i]
	}
	return diff == 0
}

// frame_signed builds the bytes the HMAC covers: direction, counter (8 bytes), payload.
fn frame_signed(dir u8, n u64, payload []u8) []u8 {
	mut s := []u8{len: 9 + payload.len}
	s[0] = dir
	for i in 0 .. 8 {
		s[1 + i] = u8(n >> u64(56 - 8 * i))
	}
	copy(mut s[9..], payload)
	return s
}

// frame_payload builds u16 head length | head JSON | data; an error when data or head is too big.
fn frame_payload(m Msg) ![]u8 {
	if m.data.len > frame_max {
		return error('frame: data of ${m.data.len} bytes is above ${frame_max}')
	}
	head := json2.encode(FrameHead{
		ev:   m.ev
		job:  m.job
		att:  m.att
		body: m.body
	}).bytes()
	if head.len > 0xffff {
		return error('frame: head of ${head.len} bytes is above 65535')
	}
	mut p := []u8{len: 2 + head.len + m.data.len}
	p[0] = u8(head.len >> 8)
	p[1] = u8(head.len)
	copy(mut p[2..], head)
	copy(mut p[2 + head.len..], m.data)
	return p
}

// frame_encode returns the wire bytes of m: length | HMAC(dir, n, payload) | payload.
// dir tells the way (hub to spoke or back), n is the number of this message on this connection and way.
pub fn frame_encode(key []u8, dir u8, n u64, m Msg) ![]u8 {
	payload := frame_payload(m)!
	mac := frame_hmac(key, frame_signed(dir, n, payload))
	mut out := []u8{len: 4 + frame_mac_len + payload.len}
	len := u32(payload.len)
	out[0] = u8(len >> 24)
	out[1] = u8(len >> 16)
	out[2] = u8(len >> 8)
	out[3] = u8(len)
	copy(mut out[4..], mac)
	copy(mut out[4 + frame_mac_len..], payload)
	return out
}

// frame_decode checks mac against (dir, n, payload) and only then reads the payload into a Msg.
// A payload above frame_max + 64 KB is refused before anything is allocated or computed.
pub fn frame_decode(key []u8, dir u8, n u64, mac []u8, payload []u8) !Msg {
	if payload.len > frame_payload_max {
		return error('frame: payload of ${payload.len} bytes is above ${frame_payload_max}')
	}
	if mac.len != frame_mac_len {
		return error('frame: mac of ${mac.len} bytes, want ${frame_mac_len}')
	}
	if !frame_equal(mac, frame_hmac(key, frame_signed(dir, n, payload))) {
		return error('frame: bad signature (changed, replayed, reordered, wrong way or wrong key)')
	}
	return frame_parse(payload)!
}

// frame_parse reads a payload whose signature is already checked.
fn frame_parse(payload []u8) !Msg {
	if payload.len < 2 {
		return error('frame: payload too short')
	}
	hl := int(payload[0]) << 8 | int(payload[1])
	if 2 + hl > payload.len {
		return error('frame: head length ${hl} is beyond the payload')
	}
	head := json2.decode[FrameHead](payload[2..2 + hl].bytestr())!
	return Msg{
		ev:   head.ev
		job:  head.job
		att:  head.att
		body: head.body
		data: payload[2 + hl..].clone()
	}
}
