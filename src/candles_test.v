// candles_test.v: tests of candles.v (PLAN-CANDLES.md T7). The bar: a request is answered locally only when R1-R4 and L1-L6 all
// hold, and each single failure goes to the hub with the hub's bytes unchanged (compared with a direct request); a local
// timeout or an oversize answer goes to the hub; a head split over several reads is still read; truncated pages are each
// answered locally with the hub's rows; the shadow mode always answers from the hub and logs same / diff / skip; a non-candle
// path and a second request on a kept connection go to the hub. A fake Candlesourcd is written here (the shape of
// Candlesourcd serve/iex.v); every port is on 127.0.0.1 and asked from the system.
module main

import net
import os
import time

const ct_key = 'candles-test-key-0123456789abcd!'.bytes()

// Stored minutes of the fake series: t0 + i*60 for i in 0..ct_bars, every 7th from i=3 missing (IEX leaves minutes out).
const ct_t0 = i64(1766000040)
const ct_bars = 400
const ct_settled = ct_t0 + 350 * 60 // the manifest's settled_until
const ct_id = 'abcdef0123456789'

// CtCs is a fake Candlesourcd; the test changes its fields between requests.
@[heap]
struct CtCs {
mut:
	source   string = 'iex'
	state    string = 'ready'
	status   int    = 200
	cu_add   i64 // added to complete_until
	delay_ms int
	pad      int  // bytes of an extra key, for the oversize case
	diff     bool // one close price differs (shadow diff)
}

// ct_rows are the stored minutes.
fn ct_rows() []i64 {
	mut r := []i64{}
	for i in 0 .. ct_bars {
		if i % 7 != 3 {
			r << ct_t0 + i64(i) * 60
		}
	}
	return r
}

// ct_param is the value of key k in a query string.
fn ct_param(query string, k string) string {
	for pair in query.split('&') {
		if pair.all_before('=') == k {
			return pair.all_after('=')
		}
	}
	return ''
}

// body answers one request target like Candlesourcd: (status, body).
fn (s &CtCs) body(target string) (int, string) {
	path := target.all_before('?')
	query := target.all_after('?')
	if path == '/v1/series' {
		return 200, '{"series":[{"symbol":"NASDAQ:AAPL"}]}'
	}
	if path != '/v1/candles' {
		return 404, '{"error":"not_found"}'
	}
	if s.status != 200 {
		return s.status, '{"error":"source_off"}'
	}
	if ct_param(query, 'symbol') != 'AAPL' {
		return 404, '{"error":"unknown_symbol"}'
	}
	from := ct_param(query, 'from').i64()
	to := ct_param(query, 'to').i64()
	lim_s := ct_param(query, 'limit')
	limit := if lim_s == '' { 20000 } else { lim_s.int() }
	all := ct_rows()
	mut rows := []i64{}
	mut truncated := false
	for ts in all {
		if ts >= from && ts <= to {
			if rows.len == limit {
				truncated = true
				break
			}
			rows << ts
		}
	}
	cu := all[all.len - 1] + 60 + s.cu_add
	mut b := '{"symbol":"NASDAQ:AAPL","timeframe":"1Min","source":"${s.source}","adjustment":"raw","state":"${s.state}","complete_until":${cu},"truncated":${truncated},"candles":['
	for i, ts in rows {
		c := if s.diff && i == 0 { '1.26' } else { '1.25' }
		b += '${if i > 0 { ',' } else { '' }}[${ts},1.5,2.5,0.5,${c},100]'
	}
	b += '],"versions":['
	for i, _ in rows {
		b += '${if i > 0 { ',' } else { '' }}[1766000000000,"live"]'
	}
	b += ']'
	if s.pad > 0 {
		b += ',"pad":"${'x'.repeat(s.pad)}"'
	}
	return 200, b + '}'
}

// serve_conn answers the requests of one client (kept alive unless it asks Connection: close).
fn (s &CtCs) serve_conn(mut c net.TcpConn) {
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
		target := text.all_before('\r\n').split(' ')[1]
		if s.delay_ms > 0 {
			time.sleep(s.delay_ms * time.millisecond)
		}
		code, body := s.body(target)
		c.write_string('HTTP/1.1 ${code} OK\r\nContent-Type: application/json\r\nContent-Length: ${body.len}\r\nConnection: keep-alive\r\n\r\n${body}') or {
			c.close() or {}
			return
		}
		if text[..end].to_lower().contains('connection: close') {
			c.close() or {}
			return
		}
	}
}

fn ct_server_loop(mut ln net.TcpListener, s &CtCs) {
	for {
		mut c := ln.accept() or { return }
		spawn s.serve_conn(mut c)
	}
}

// ct_server starts a fake Candlesourcd; returns its listener and port.
fn ct_server(s &CtCs) !(&net.TcpListener, int) {
	mut ln := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := ln.addr()!.port()!
	spawn ct_server_loop(mut ln, s)
	return ln, int(port)
}

// ct_hub_conn is the hub side of a `candles` Link: it dials the hub's Candlesourcd and pipes.
fn ct_hub_conn(mut c net.TcpConn, server string) {
	mut l := link_accept(mut c, ct_key) or { return }
	mut s := net.dial_tcp(server) or {
		l.close()
		return
	}
	relay_pipe(mut s, mut l)
}

fn ct_hub_loop(mut ln net.TcpListener, server string) {
	for {
		mut c := ln.accept() or { return }
		spawn ct_hub_conn(mut c, server)
	}
}

// CtCopy is what get_active answers.
@[heap]
struct CtCopy {
mut:
	on     bool   = true
	mode   string = 'local'
	port   int
	max_mb int = 16
}

// CtRig: the hub's Candlesourcd, the hub side, the local copy and the spoke's router; a program asks `addr`.
struct CtRig {
mut:
	hub_cs   &CtCs         = unsafe { nil }
	local_cs &CtCs         = unsafe { nil }
	copy     &CtCopy       = unsafe { nil }
	router   &CandleRouter = unsafe { nil }
	lns      []&net.TcpListener
	direct   string // the hub's Candlesourcd
	addr     string // the spoke's candle port
	log      string
}

fn ct_manifest() string {
	return '{"id":"${ct_id}","settled_until":${ct_settled},"cut":${ct_settled + 3600},"settle_s":3600,' +
		'"series":{"NASDAQ:AAPL":{"source":"iex","first_ts":${ct_t0},"last_ts":${ct_t0 + (ct_bars - 1) * 60},"count":343}},' +
		'"days":{"NASDAQ:AAPL":[["2025-12-17",1,2,3]]}}'
}

fn ct_rig(name string) !CtRig {
	mut r := CtRig{
		hub_cs:   &CtCs{}
		local_cs: &CtCs{}
		copy:     &CtCopy{}
		log:      os.join_path(os.temp_dir(), 'spokd-candles-test-${os.getpid()}-${name}.log')
	}
	os.rm(r.log) or {}
	hln, hport := ct_server(r.hub_cs)!
	r.direct = '127.0.0.1:${hport}'
	lln, lport := ct_server(r.local_cs)!
	r.copy.port = lport
	mut hub := net.listen_tcp(.ip, '127.0.0.1:0')!
	hub_addr := '127.0.0.1:${hub.addr()!.port()!}'
	spawn ct_hub_loop(mut hub, r.direct)
	cp := r.copy
	r.router = candle_router_new(r.log, fn () bool {
		return true
	}, fn [cp] () ?CopyActive {
		if !cp.on {
			return none
		}
		return CopyActive{
			id:          ct_id
			port:        cp.port
			manifest:    ct_manifest()
			mode:        cp.mode
			max_body_mb: cp.max_mb
		}
	})
	mut probe := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := probe.addr()!.port()!
	probe.close() or {}
	spoke := relay_candles_routed(int(port), fn [hub_addr] () !&Link {
		return link_dial(hub_addr, ct_key)
	}, r.router)!
	r.addr = '127.0.0.1:${port}'
	r.lns = [hln, lln, hub, spoke]
	return r
}

fn (mut r CtRig) close() {
	for mut ln in r.lns {
		ln.close() or {}
	}
	os.rm(r.log) or {}
}

// ct_read_answer reads one answer (head, Content-Length body) from c; returns its raw bytes.
fn ct_read_answer(mut c net.TcpConn) ![]u8 {
	return ct_read_answers(mut c, 1)![0]
}

// ct_read_answers reads n answers that may arrive in the same reads (pipelined requests).
fn ct_read_answers(mut c net.TcpConn, count int) ![][]u8 {
	mut out := [][]u8{}
	mut got := []u8{}
	for out.len < count {
		mut want := candles_answer_size(got)
		mut buf := []u8{len: 64 * 1024}
		for want < 0 || got.len < want {
			n := c.read(mut buf)!
			if n <= 0 {
				return error('closed after ${got.len} bytes')
			}
			got << buf[..n]
			if want < 0 {
				want = candles_answer_size(got)
			}
		}
		out << got[..want].clone()
		got = got[want..].clone()
	}
	return out
}

// ct_ask sends `head` (already a whole request text) on a new connection and returns the raw answer.
fn ct_ask_raw(addr string, req string) ![]u8 {
	mut c := net.dial_tcp(addr)!
	c.set_read_timeout(20 * time.second)
	defer {
		c.close() or {}
	}
	c.write_string(req)!
	return ct_read_answer(mut c)
}

fn ct_req(target string) string {
	return 'GET ${target} HTTP/1.1\r\nHost: 127.0.0.1\r\nUser-Agent: v.http\r\n\r\n'
}

fn ct_get(addr string, target string) ![]u8 {
	return ct_ask_raw(addr, ct_req(target))
}

fn ct_candles(from i64, to i64, extra string) string {
	return '/v1/candles?symbol=AAPL&timeframe=1Min&from=${from}&to=${to}&limit=20000${extra}'
}

// ct_lines waits (at most 3 s) until the log has n lines; returns them.
fn ct_lines(path string, n int) []string {
	for _ in 0 .. 150 {
		lines := (os.read_file(path) or { '' }).split_into_lines()
		if lines.len >= n {
			return lines
		}
		time.sleep(20 * time.millisecond)
	}
	return (os.read_file(path) or { '' }).split_into_lines()
}

// ct_out is "<out> <check>" of a log line (the words after the time, before detail=).
fn ct_out(line string) string {
	return line.all_after(' ').all_before(' detail=')
}

fn ct_man() CandleMan {
	return json2_man(ct_manifest())
}

fn json2_man(text string) CandleMan {
	mut r := CandleRouter{
		is_listed:  fn () bool {
			return true
		}
		get_active: fn () ?CopyActive {
			return none
		}
	}
	return r.manifest(CopyActive{ id: 'x', manifest: text }) or { panic(err) }
}

fn ct_why(raw string) string {
	why, _ := candles_eligible(candles_parse(raw.bytes()), ct_man())
	return why
}

// ---- pure checks ----

fn test_candles_eligible_pass_and_each_r_check() {
	ok := ct_candles(ct_t0 + 600, ct_t0 + 200 * 60, '&_=12')
	assert ct_why(ct_req(ok)) == ''
	// the last settled minute passes: to + 60 == settled_until
	assert ct_why(ct_req(ct_candles(ct_t0, ct_settled - 60, ''))) == ''
	assert ct_why(ct_req('/v1/candles?symbol=BINANCE%3ABTCUSDT&timeframe=1Min&from=1&to=2')) == ''
	// R2
	assert ct_why(ct_req(ok).all_before('\r\n\r\n')) == 'R2 head incomplete'
	assert ct_why('GET ${ok} HTTP/1.1\r\nX: ${'y'.repeat(17000)}\r\n\r\n') == 'R2 head over 16 KB'
	assert ct_why('POST ${ok} HTTP/1.1\r\nHost: x\r\n\r\n') == 'R2 method POST'
	assert ct_why(ct_req('/v1/series')) == 'R2 path'
	assert ct_why(ct_req('/v1/candles/batch?symbol=AAPL')) == 'R2 path'
	assert ct_why('GET ${ok} HTTP/1.1\r\nContent-Length: 3\r\n\r\nabc') == 'R2 body'
	assert ct_why('GET ${ok} HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n') == 'R2 body'
	assert ct_why(ct_req(ok) + ct_req(ok)) == 'R2 bytes after the head'
	assert ct_why(ct_req(ct_candles(1, 2, '&source=iex'))) == 'R2 key "source"'
	assert ct_why(ct_req(ct_candles(1, 2, '&as_of_ms=5'))) == 'R2 key "as_of_ms"'
	assert ct_why(ct_req(ct_candles(1, 2, '&from=1'))) == 'R2 key "from" twice'
	assert ct_why('GET ${ok} HTTP/2\r\n\r\n') == 'R2 request line'
	// R3
	assert ct_why(ct_req('/v1/candles?symbol=AAPL&timeframe=5Min&from=1&to=2')) == 'R3 timeframe'
	assert ct_why(ct_req('/v1/candles?symbol=AAPL&timeframe=1Min&to=2')) == 'R3 from'
	assert ct_why(ct_req('/v1/candles?symbol=AAPL&timeframe=1Min&from=1&to=-2')) == 'R3 to'
	assert ct_why(ct_req('/v1/candles?symbol=AAPL&timeframe=1Min&from=1&to=2.5')) == 'R3 to'
	assert ct_why(ct_req('/v1/candles?symbol=AAPL&timeframe=1Min&from=3&to=2')) == 'R3 from after to'
	assert ct_why(ct_req('/v1/candles?symbol=AAPL&timeframe=1Min&from=1&to=2&limit=0')) == 'R3 limit'
	assert ct_why(ct_req('/v1/candles?symbol=AAPL&timeframe=1Min&from=1&to=2&limit=20001')) == 'R3 limit'
	assert ct_why(ct_req('/v1/candles?timeframe=1Min&from=1&to=2')) == 'R3 symbol'
	// R4: one minute past the settled range
	assert ct_why(ct_req(ct_candles(ct_t0, ct_settled - 59, ''))) == 'R4 not settled'
}

fn ct_local(cs CtCs, from i64, to i64) LocalAns {
	code, body := cs.body(ct_candles(from, to, ''))
	return LocalAns{
		code: code
		body: body
	}
}

fn ct_decide(cs CtCs, from i64, to i64) string {
	_, q := candles_eligible(candles_parse(ct_req(ct_candles(from, to, '')).bytes()), ct_man())
	return candles_decide(q, ct_local(cs, from, to), ct_man())
}

fn test_candles_decide_pass_and_each_l_check() {
	from := ct_t0 + 600
	to := ct_t0 + 200 * 60
	assert ct_decide(CtCs{}, from, to) == ''
	assert ct_decide(CtCs{ status: 409 }, from, to) == 'L1 status 409'
	assert candles_decide(CandleQ{ from: from, to: to }, LocalAns{ code: 200, body: 'not json' },
		ct_man()) == 'L1 shape'
	assert candles_decide(CandleQ{ from: from, to: to }, LocalAns{
		code: 200
		body: '{"symbol":"NASDAQ:AAPL","timeframe":"1Min"}'
	}, ct_man()) == 'L1 no candles'
	assert ct_decide(CtCs{ source: 'binance' }, from, to) == 'L2 source binance not iex'
	assert ct_decide(CtCs{ source: 'tv' }, from, to) == 'L2 source tv'
	other := LocalAns{
		code: 200
		body: '{"symbol":"NYSE:IBM","timeframe":"1Min","source":"iex","state":"ready","complete_until":9999999999,"truncated":false,"candles":[]}'
	}
	assert candles_decide(CandleQ{ from: from, to: to }, other, ct_man()) == 'L2 symbol not in the manifest'
	assert ct_decide(CtCs{ state: 'empty' }, from, to) == 'L3 state empty'
	// L4: the copy holds data only through to (complete_until one minute short)
	last := ct_t0 + (ct_bars - 1) * 60
	assert ct_decide(CtCs{ cu_add: (to + 60) - (last + 60) - 60 }, from, to) == 'L4 complete_until ${to}'
	// L5: from before the first stored minute of the manifest
	assert ct_decide(CtCs{}, ct_t0 - 60, to) == 'L5 before the first minute'
	// L6: the running copy holds more than the manifest's snapshot
	assert ct_decide(CtCs{ cu_add: 60 }, from, to) == 'L6 complete_until after the snapshot'
}

fn test_candles_head_and_array() {
	h := candles_head('{"symbol":"A","timeframe":"1Min","source":"iex","state":"empty","complete_until":null,"truncated":false,"candles":[],"versions":[]}') or {
		panic(err)
	}
	assert h.complete_until == -1
	assert h.state == 'empty'
	assert (candles_array('{"x":1,"candles":[[1,"a]"],[2,"b\\"]"]],"v":[]}') or { '' }) == '[[1,"a]"],[2,"b\\"]"]]'
	if _ := candles_array('{"candles":[[1,2]') {
		assert false
	}
	if _ := candles_head('{"symbol":"A","timeframe":"1Min","source":"iex","state":"ready","complete_until":"5","truncated":false,"candles":[]}') {
		assert false
	}
}

// ---- through sockets ----

fn test_candles_local_answer_has_trace_header_and_the_hub_rows() {
	mut r := ct_rig('pass')!
	defer {
		r.close()
	}
	target := ct_candles(ct_t0 + 600, ct_t0 + 200 * 60, '')
	got := ct_get(r.addr, target)!.bytestr()
	want := ct_get(r.direct, target)!.bytestr()
	assert got.contains('\r\nX-Spokd-Candles: local ${ct_id}\r\n')
	assert got.contains('\r\nConnection: close\r\n')
	assert got.contains('\r\nContent-Type: application/json\r\n')
	assert !got.contains('keep-alive')
	assert got.all_after('\r\n\r\n') == want.all_after('\r\n\r\n')
	lines := ct_lines(r.log, 1)
	assert lines.len == 1
	assert ct_out(lines[0]) == 'local -'
	assert lines[0].contains(' id=${ct_id} symbol=AAPL from=${ct_t0 + 600} to=${ct_t0 + 200 * 60} ms=')
}

// ct_hub_case asks target through the router and directly; the answers must be byte-identical and the log must say `want`.
fn ct_hub_case(mut r CtRig, target string, want string, n int) ! {
	got := ct_get(r.addr, target)!
	direct := ct_get(r.direct, target)!
	assert got == direct, want
	lines := ct_lines(r.log, n)
	assert lines.len == n
	assert ct_out(lines[n - 1]) == want
}

fn test_candles_each_single_failure_goes_to_the_hub_byte_identical() {
	mut r := ct_rig('fail')!
	defer {
		r.close()
	}
	from := ct_t0 + 600
	to := ct_t0 + 200 * 60
	ok := ct_candles(from, to, '')
	mut n := 0
	// R1: no active copy (swap, down, not probed)
	r.copy.on = false
	n++
	ct_hub_case(mut r, ok, 'hub R1', n)!
	r.copy.on = true
	n++
	ct_hub_case(mut r, '/v1/series', 'hub R2', n)!
	n++
	ct_hub_case(mut r, ct_candles(from, to, '&source=iex'), 'hub R2', n)!
	n++
	ct_hub_case(mut r, '/v1/candles?symbol=AAPL&timeframe=5Min&from=${from}&to=${to}', 'hub R3', n)!
	n++
	ct_hub_case(mut r, ct_candles(from, ct_settled, ''), 'hub R4', n)!
	r.local_cs.status = 409
	n++
	ct_hub_case(mut r, ok, 'hub L1', n)!
	r.local_cs.status = 200
	r.local_cs.source = 'binance'
	n++
	ct_hub_case(mut r, ok, 'hub L2', n)!
	r.local_cs.source = 'iex'
	r.local_cs.state = 'empty'
	n++
	ct_hub_case(mut r, ok, 'hub L3', n)!
	r.local_cs.state = 'ready'
	r.local_cs.cu_add = -(ct_bars - 150) * 60
	n++
	ct_hub_case(mut r, ok, 'hub L4', n)!
	r.local_cs.cu_add = 0
	n++
	ct_hub_case(mut r, ct_candles(ct_t0 - 120, to, ''), 'hub L5', n)!
	r.local_cs.cu_add = 60
	n++
	ct_hub_case(mut r, ok, 'hub L6', n)!
	r.local_cs.cu_add = 0
	// and the same request passes again once nothing fails
	got := ct_get(r.addr, ok)!.bytestr()
	assert got.contains('X-Spokd-Candles: local ${ct_id}')
}

fn test_candles_local_timeout_and_oversize_go_to_the_hub() {
	mut r := ct_rig('slow')!
	defer {
		r.close()
	}
	ok := ct_candles(ct_t0 + 600, ct_t0 + 200 * 60, '')
	r.router.local_ms = 300
	r.local_cs.delay_ms = 900
	ct_hub_case(mut r, ok, 'hub L1', 1)!
	assert ct_lines(r.log, 1)[0].contains('detail=local_timeout')
	r.local_cs.delay_ms = 0
	r.router.local_ms = candles_local_ms
	r.copy.max_mb = 1
	r.local_cs.pad = 1200 * 1024
	ct_hub_case(mut r, ok, 'hub L1', 2)!
	assert ct_lines(r.log, 2)[1].contains('detail=local_oversize')
}

fn test_candles_head_split_over_several_reads() {
	mut r := ct_rig('split')!
	defer {
		r.close()
	}
	req := ct_req(ct_candles(ct_t0 + 600, ct_t0 + 200 * 60, ''))
	mut c := net.dial_tcp(r.addr)!
	c.set_read_timeout(20 * time.second)
	for part in [req[..9], req[9..40], req[40..req.len - 2], req[req.len - 2..]] {
		c.write_string(part)!
		time.sleep(60 * time.millisecond)
	}
	got := ct_read_answer(mut c)!.bytestr()
	c.close() or {}
	assert got.contains('X-Spokd-Candles: local ${ct_id}')
	assert ct_out(ct_lines(r.log, 1)[0]) == 'local -'
}

fn test_candles_truncated_pages_each_local_same_rows_as_the_hub() {
	mut r := ct_rig('pages')!
	defer {
		r.close()
	}
	from := ct_t0
	to := ct_t0 + 300 * 60
	mut cur := from
	mut local_rows := []string{}
	mut hub_rows := []string{}
	mut pages := 0
	for {
		target := '/v1/candles?symbol=AAPL&timeframe=1Min&from=${cur}&to=${to}&limit=100'
		got := ct_get(r.addr, target)!.bytestr()
		hub := ct_get(r.direct, target)!.bytestr()
		assert got.contains('X-Spokd-Candles: local ${ct_id}')
		body := got.all_after('\r\n\r\n')
		assert body == hub.all_after('\r\n\r\n')
		local_rows << candles_array(body) or { '' }
		hub_rows << candles_array(hub.all_after('\r\n\r\n')) or { '' }
		pages++
		h := candles_head(body)!
		if !h.truncated {
			break
		}
		arr := candles_array(body) or { '' }
		last := arr.all_after_last('[').all_before(',').i64()
		cur = last + 60
	}
	assert pages == 3
	assert local_rows == hub_rows
	lines := ct_lines(r.log, 3)
	assert lines.len == 3
	assert lines.all(ct_out(it) == 'local -')
}

fn test_candles_shadow_answers_from_the_hub_and_compares() {
	mut r := ct_rig('shadow')!
	defer {
		r.close()
	}
	r.copy.mode = 'shadow'
	ok := ct_candles(ct_t0 + 600, ct_t0 + 200 * 60, '')
	ct_hub_case(mut r, ok, 'shadow same -', 1)!
	r.local_cs.diff = true
	ct_hub_case(mut r, ok, 'shadow diff candles', 2)!
	r.local_cs.diff = false
	ct_hub_case(mut r, ct_candles(ct_t0, ct_settled, ''), 'shadow skip R4', 3)!
	r.local_cs.status = 409
	ct_hub_case(mut r, ok, 'shadow skip L1', 4)!
}

fn test_candles_second_request_on_a_kept_connection_goes_to_the_hub() {
	mut r := ct_rig('kept')!
	defer {
		r.close()
	}
	ok := ct_candles(ct_t0 + 600, ct_t0 + 200 * 60, '')
	// a hub-path connection stays a plain relay: the second request is answered by the hub too
	mut c := net.dial_tcp(r.addr)!
	c.set_read_timeout(20 * time.second)
	c.write_string(ct_req('/v1/series'))!
	first := ct_read_answer(mut c)!
	c.write_string(ct_req(ok))!
	second := ct_read_answer(mut c)!
	c.close() or {}
	assert first == ct_get(r.direct, '/v1/series')!
	assert second == ct_get(r.direct, ok)!
	// two requests in one write: R2, both answered by the hub, byte for byte
	mut d := net.dial_tcp(r.addr)!
	d.set_read_timeout(20 * time.second)
	d.write_string(ct_req(ok) + ct_req('/v1/series'))!
	both := ct_read_answers(mut d, 2)!
	a := both[0]
	b := both[1]
	d.close() or {}
	assert a == ct_get(r.direct, ok)!
	assert b == ct_get(r.direct, '/v1/series')!
	// a local answer closes the connection after it (Connection: close)
	mut e := net.dial_tcp(r.addr)!
	e.set_read_timeout(5 * time.second)
	e.write_string(ct_req(ok))!
	ans := ct_read_answer(mut e)!.bytestr()
	assert ans.contains('X-Spokd-Candles: local')
	mut buf := []u8{len: 16}
	n := e.read(mut buf) or { 0 }
	assert n == 0
	e.close() or {}
	lines := ct_lines(r.log, 3)
	assert ct_out(lines[0]) == 'hub R2'
	assert ct_out(lines[1]) == 'hub R2'
	assert ct_out(lines[2]) == 'local -'
}
