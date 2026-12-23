// beacon_test.v: tests of beacon.v on this Mac only (ports 18951 to 18959, never 8141).
module main

import net
import time

// beacon_raw sends one text to 127.0.0.1:port, as a stranger would.
fn beacon_raw(port int, text string) {
	mut c := net.dial_udp('127.0.0.1:${port}') or { panic(err) }
	c.write_string(text) or { panic(err) }
	c.close() or {}
}

// beacon_signed builds a well formed text with the given key, port and time.
fn beacon_signed(key []u8, hub_port int, ts i64) string {
	head := 'spokd1 ${hub_port} ${ts}'
	return '${head} ${beacon_hex(beacon_hmac(key, head.bytes()))}'
}

// beacon_spam repeats a text every 100 ms for ms milliseconds (a stranger shouting).
fn beacon_spam(port int, text string, ms int) {
	for _ in 0 .. ms / 100 {
		beacon_raw(port, text)
		time.sleep(100 * time.millisecond)
	}
}

const beacon_key = '0123456789abcdef0123456789abcdef'.bytes()

fn test_beacon_hub_found_under_3s() {
	stop := chan bool{cap: 1}
	t := spawn beacon_send(beacon_key, 18141, 18951, stop)
	sw := time.new_stopwatch()
	addr := beacon_find(beacon_key, 18951, 3) or { panic(err) }
	took := sw.elapsed().seconds()
	stop <- true
	t.wait()
	println('found ${addr} in ${took:.2f} s')
	assert addr == '127.0.0.1:18141'
	assert took < 3.0
}

fn test_beacon_send_ends_within_1s_of_stop() {
	stop := chan bool{cap: 1}
	t := spawn beacon_send(beacon_key, 18141, 18952, stop)
	time.sleep(300 * time.millisecond)
	sw := time.new_stopwatch()
	stop <- true
	t.wait()
	took := sw.elapsed().seconds()
	println('beacon_send ended ${took:.2f} s after stop')
	assert took < 1.0
}

fn test_beacon_wrong_key_ignored() {
	other := 'ffffffffffffffffffffffffffffffff'.bytes()
	text := beacon_signed(other, 18141, time.now().unix())
	t := spawn beacon_spam(18953, text, 1500)
	if addr := beacon_find(beacon_key, 18953, 1) {
		assert false, 'accepted a wrong key: ${addr}'
	}
	t.wait()
}

fn test_beacon_old_time_ignored() {
	text := beacon_signed(beacon_key, 18141, time.now().unix() - 120)
	t := spawn beacon_spam(18954, text, 1500)
	if addr := beacon_find(beacon_key, 18954, 1) {
		assert false, 'accepted an old time: ${addr}'
	}
	t.wait()
}

fn test_beacon_future_time_ignored() {
	text := beacon_signed(beacon_key, 18141, time.now().unix() + 120)
	t := spawn beacon_spam(18958, text, 1500)
	if addr := beacon_find(beacon_key, 18958, 1) {
		assert false, 'accepted a future time: ${addr}'
	}
	t.wait()
}

fn test_beacon_garbage_ignored() {
	good := beacon_signed(beacon_key, 18141, time.now().unix())
	garbage := ['hello', '', 'spokd1', 'spokd1 1 2', 'spokd1 x y z', 'spokd2 18141 1 00',
		good + ' extra', good[..good.len - 2], good.to_upper(), 'spokd1 0 ${time.now().unix()} zz',
		'spokd1 99999 ${time.now().unix()} ' + 'ab'.repeat(32)]
	t := spawn fn [garbage] () {
		for _ in 0 .. 12 {
			for g in garbage {
				beacon_raw(18955, g)
			}
			time.sleep(100 * time.millisecond)
		}
	}()
	if addr := beacon_find(beacon_key, 18955, 1) {
		assert false, 'accepted garbage: ${addr}'
	}
	t.wait()
}

fn test_beacon_nobody_there_errors_after_wait() {
	sw := time.new_stopwatch()
	beacon_find(beacon_key, 18956, 2) or {
		took := sw.elapsed().seconds()
		println('nobody: "${err}" after ${took:.2f} s')
		assert took >= 1.9 && took < 3.0
		return
	}
	assert false, 'found a hub from nothing'
}

fn test_beacon_sender_address_with_port_from_text() {
	text := beacon_signed(beacon_key, 18777, time.now().unix())
	t := spawn beacon_spam(18957, text, 600)
	addr := beacon_find(beacon_key, 18957, 2) or { panic(err) }
	t.wait()
	assert addr == '127.0.0.1:18777'
}
