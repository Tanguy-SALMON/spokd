// candles.v: the candle router of a spoke that has a copy of Candlesourcd (PLAN-CANDLES.md section 3, task T6).
// A program on the spoke asks 127.0.0.1:candles_port. Without a copy (this Mac not in candles_copy.macs) nothing changes: relay.v
// passes the bytes to the hub as they are. With one, the router reads the request head first and answers from the local copy
// only when every check of section 3.4 holds; anything else goes to the hub with the bytes already read, then the rest of the
// connection is relayed as today (the hub's answer is never touched). It never mixes local and hub rows in one answer.
//   R1 an active copy (copy.v CopyLocal.active: started, healthy, probed, no swap), mode "local"
//   R2 GET /v1/candles, head <= 16 KB, no body, query keys only symbol timeframe from to limit _ (each once)
//   R3 timeframe=1Min, from and to decimal, 0 <= from <= to, limit absent or 1..20000
//   R4 to + 60 <= manifest.settled_until
//   L1 local answers 200 with the iex/binance shape (connect and answer within 10 s, body <= max_body_mb)
//   L2 source iex or binance, equal to manifest.series[symbol].source   L3 state "ready"
//   L4 complete_until >= to + 60   L5 from >= series.first_ts   L6 complete_until <= series.last_ts + 60
// Pass: the local answer with `Connection: close` and `X-Spokd-Candles: local <id>`. Mode "shadow": the hub always answers; for a
// request the rule accepts, the local answer is asked after the client is served and compared (candles array, source,
// truncated). One line per request in ~/.spokd/logs/<name>/candles-router.log: `<time> local|hub|shadow same|shadow diff|
// shadow skip <check> detail=... id= symbol= from= to= ms=`.
// Where it is wired: relay.v (relay_candle_conn calls CandleRouter.serve when the Mac is listed), spoke.v (open_candles).
// Tests: src/candles_test.v, added cases in src/relay_test.v.
module main

import net
import net.urllib
import os
import strings
import sync
import time
import x.json2

const candles_head_max = 16 * 1024 // R2: a request head larger than this goes to the hub
const candles_read_chunk = 4096 // one read of a request head
const candles_head_wait_ms = 10000 // a client that has not sent its whole head by then goes to the hub with what came
const candles_limit_max = 20000 // R3: the largest page Backtestd asks (adapters/candlesourcd.v page_limit)
const candles_keys = ['symbol', 'timeframe', 'from', 'to', 'limit', '_']! // R2: the only query keys answered locally
const candles_bar_s = i64(60) // one 1Min candle: a request for [from, to] needs data through to + 60
const candles_local_ms = 10000 // L1: the whole local request (connect, send, answer)
const candles_head_slack = 64 * 1024 // room for the HTTP head of an answer, above max_body_mb
const candles_log_name = 'candles-router.log'
const candles_log_max = i64(32 * 1024 * 1024) // the router log is renamed to .1 beyond this
const candles_shape = '{"symbol":' // L1: an iex/binance answer starts so (Candlesourcd serve/iex.v, serve/binance.v)
const candles_array_key = '"candles":['
const candles_drop_headers = ['connection', 'keep-alive', 'content-length', 'transfer-encoding']! // set again by the router

// CandleMan is what the router reads of a manifest (PLAN-CANDLES.md 3.2): the end of the settled range and every 1Min series.
struct CandleMan {
	id            string
	settled_until i64
	series        map[string]CopySeries
}

// CandleReq is the head of a request as it came: `bad` names a fault of the head itself ('' = none).
struct CandleReq {
	method string
	target string // path and query, as sent
	extra  int    // bytes received after the head (a body or a second request)
	body   bool   // Content-Length above 0 or a Transfer-Encoding
	bad    string
}

// CandleQ is the query of an eligible request.
struct CandleQ {
	symbol string
	from   i64 = -1
	to     i64 = -1
}

// LocalAns is the answer of the local copy: status, raw head (status line and headers, no blank line), body; `fail` = the
// check that failed while asking ('' = a whole answer was read).
struct LocalAns {
	code int
	head string
	body string
	fail string
}

// LocalHead is the head of an iex/binance answer, read up to "candles":[. complete_until is -1 when it is null.
struct LocalHead {
	symbol         string
	timeframe      string
	source         string
	state          string
	complete_until i64 = -1
	truncated      bool
}

// candles_parse reads the request head in `raw` (what the client sent so far). Pure.
fn candles_parse(raw []u8) CandleReq {
	text := raw.bytestr()
	end := text.index('\r\n\r\n') or {
		return CandleReq{
			bad: if raw.len > candles_head_max { 'head over 16 KB' } else { 'head incomplete' }
		}
	}
	if end + 4 > candles_head_max {
		return CandleReq{
			bad: 'head over 16 KB'
		}
	}
	lines := text[..end].split('\r\n')
	parts := lines[0].split(' ')
	if parts.len != 3 || parts[2] !in ['HTTP/1.0', 'HTTP/1.1'] {
		return CandleReq{
			bad: 'request line'
		}
	}
	mut body := false
	for line in lines[1..] {
		if !line.contains(':') {
			return CandleReq{
				bad: 'header line'
			}
		}
		name := line.all_before(':').trim_space().to_lower()
		val := line.all_after(':').trim_space()
		if name == 'transfer-encoding' || (name == 'content-length' && val != '0') {
			body = true
		}
	}
	return CandleReq{
		method: parts[0]
		target: parts[1]
		extra:  raw.len - end - 4
		body:   body
	}
}

// candles_query splits a query string into its keys (R2: known keys only, each once). Values stay as sent.
fn candles_query(query string) !map[string]string {
	mut m := map[string]string{}
	if query == '' {
		return m
	}
	for pair in query.split('&') {
		k := pair.all_before('=')
		if k !in candles_keys {
			return error('key "${k}"')
		}
		if k in m {
			return error('key "${k}" twice')
		}
		m[k] = if pair.contains('=') { pair.all_after('=') } else { '' }
	}
	return m
}

// candles_decimal is a non-negative decimal of at most 18 digits (no sign, no space).
fn candles_decimal(s string) !i64 {
	if s.len == 0 || s.len > 18 || !s.bytes().all(it >= `0` && it <= `9`) {
		return error('not decimal')
	}
	return s.i64()
}

// candles_eligible applies R2, R3 and R4 (R1 is the router's: it needs the copy). Returns the first failed check ('' = all
// hold) and the query. Pure: the spoke clock is not used, only the hub's settled_until (PLAN-CANDLES.md section 4, clocks).
fn candles_eligible(req CandleReq, man CandleMan) (string, CandleQ) {
	if req.bad != '' {
		return 'R2 ${req.bad}', CandleQ{}
	}
	if req.method != 'GET' {
		return 'R2 method ${req.method}', CandleQ{}
	}
	if req.target.all_before('?') != '/v1/candles' {
		return 'R2 path', CandleQ{}
	}
	if req.body {
		return 'R2 body', CandleQ{}
	}
	if req.extra > 0 {
		return 'R2 bytes after the head', CandleQ{}
	}
	query := if req.target.contains('?') { req.target.all_after('?') } else { '' }
	keys := candles_query(query) or { return 'R2 ${err.msg()}', CandleQ{} }
	if (keys['timeframe'] or { '' }) != '1Min' {
		return 'R3 timeframe', CandleQ{}
	}
	from := candles_decimal(keys['from'] or { '' }) or { return 'R3 from', CandleQ{} }
	to := candles_decimal(keys['to'] or { '' }) or { return 'R3 to', CandleQ{} }
	if from > to {
		return 'R3 from after to', CandleQ{}
	}
	if lim := keys['limit'] {
		n := candles_decimal(lim) or { return 'R3 limit', CandleQ{} }
		if n < 1 || n > candles_limit_max {
			return 'R3 limit', CandleQ{}
		}
	}
	symbol := urllib.query_unescape(keys['symbol'] or { '' }) or { '' }
	if symbol == '' {
		return 'R3 symbol', CandleQ{}
	}
	q := CandleQ{
		symbol: symbol
		from:   from
		to:     to
	}
	if to + candles_bar_s > man.settled_until {
		return 'R4 not settled', q
	}
	return '', q
}

// candles_field is the string value of key k of an answer head.
fn candles_field(m map[string]json2.Any, k string) !string {
	v := m[k] or { return error('no ${k}') }
	if v is string {
		return v
	}
	return error('${k} is not a string')
}

// candles_head reads the head of an iex/binance answer: the keys before "candles":[ (the rows are not parsed). Pure.
fn candles_head(body string) !LocalHead {
	if !body.starts_with(candles_shape) || !body.ends_with('}') {
		return error('shape')
	}
	i := body.index(candles_array_key) or { return error('no candles') }
	m := (json2.decode[json2.Any](body[..i] + '"candles":null}') or {
		return error('head is not JSON')
	}).as_map()
	cu := m['complete_until'] or { return error('no complete_until') }
	mut until := i64(-1)
	if cu !is json2.Null {
		if cu is string || cu is bool {
			return error('complete_until is not a number')
		}
		until = cu.i64()
	}
	tr := m['truncated'] or { return error('no truncated') }
	if tr !is bool {
		return error('truncated is not a boolean')
	}
	return LocalHead{
		symbol:         candles_field(m, 'symbol')!
		timeframe:      candles_field(m, 'timeframe')!
		source:         candles_field(m, 'source')!
		state:          candles_field(m, 'state')!
		complete_until: until
		truncated:      tr.bool()
	}
}

// candles_decide applies L1 to L6 to the local answer of an eligible request. Returns the first failed check, '' = answer
// locally. Pure.
fn candles_decide(q CandleQ, ans LocalAns, man CandleMan) string {
	if ans.code != 200 {
		return 'L1 status ${ans.code}'
	}
	h := candles_head(ans.body) or { return 'L1 ${err.msg()}' }
	if h.timeframe != '1Min' {
		return 'L1 timeframe ${h.timeframe}'
	}
	if h.source !in ['iex', 'binance'] {
		return 'L2 source ${h.source}'
	}
	s := man.series[h.symbol] or { return 'L2 symbol not in the manifest' }
	if h.source != s.source {
		return 'L2 source ${h.source} not ${s.source}'
	}
	if h.state != 'ready' {
		return 'L3 state ${h.state}'
	}
	if h.complete_until < q.to + candles_bar_s {
		return 'L4 complete_until ${h.complete_until}'
	}
	if q.from < s.first_ts {
		return 'L5 before the first minute'
	}
	if h.complete_until > s.last_ts + candles_bar_s {
		return 'L6 complete_until after the snapshot'
	}
	return ''
}

// candles_array is the text of the "candles" array of an answer, brackets included; none when it is not complete. Pure.
fn candles_array(body string) ?string {
	i := body.index(candles_array_key) or { return none }
	start := i + candles_array_key.len - 1
	mut depth := 0
	mut in_str := false
	mut esc := false
	for j := start; j < body.len; j++ {
		ch := body[j]
		if in_str {
			if esc {
				esc = false
			} else if ch == `\\` {
				esc = true
			} else if ch == `"` {
				in_str = false
			}
			continue
		}
		if ch == `"` {
			in_str = true
		} else if ch == `[` {
			depth++
		} else if ch == `]` {
			depth--
			if depth == 0 {
				return body[start..j + 1]
			}
		}
	}
	return none
}

// candles_split_answer splits the first HTTP answer in `raw` into status, head and body (Content-Length framing only, as
// Candlesourcd answers). Error when the answer is not complete in `raw`.
fn candles_split_answer(raw []u8) !LocalAns {
	text := raw.bytestr()
	end := text.index('\r\n\r\n') or { return error('no end of head') }
	head := text[..end]
	parts := head.all_before('\r\n').split(' ')
	if parts.len < 2 || !parts[0].starts_with('HTTP/') {
		return error('no status line')
	}
	mut want := -1
	for line in head.split('\r\n')[1..] {
		name := line.all_before(':').trim_space().to_lower()
		if name == 'transfer-encoding' {
			return error('chunked')
		}
		if name == 'content-length' {
			want = int(candles_decimal(line.all_after(':').trim_space()) or {
				return error('bad Content-Length')
			})
		}
	}
	rest := text[end + 4..]
	if want >= 0 {
		if rest.len < want {
			return error('answer cut')
		}
		return LocalAns{
			code: parts[1].int()
			head: head
			body: rest[..want]
		}
	}
	return LocalAns{
		code: parts[1].int()
		head: head
		body: rest
	}
}

// candles_compare compares the hub's first answer (raw bytes as relayed) with a local body the rule accepted: candles array,
// source, truncated and symbol. Returns 'same', 'diff <what>' or 'skip <why>' (the hub answer could not be read whole). Pure.
fn candles_compare(hub_raw []u8, local_body string) string {
	hub := candles_split_answer(hub_raw) or { return 'skip hub ${err.msg()}' }
	if hub.code != 200 {
		return 'diff hub-status-${hub.code}'
	}
	hh := candles_head(hub.body) or { return 'diff hub-${err.msg()}' }
	lh := candles_head(local_body) or { return 'diff local-${err.msg()}' }
	if hh.symbol != lh.symbol {
		return 'diff symbol'
	}
	if hh.source != lh.source {
		return 'diff source'
	}
	if hh.truncated != lh.truncated {
		return 'diff truncated'
	}
	ha := candles_array(hub.body) or { return 'diff hub-candles' }
	la := candles_array(local_body) or { return 'diff local-candles' }
	if ha != la {
		return 'diff candles'
	}
	return 'same'
}

// candles_read_head reads from the client until the end of the head, more than 16 KB, the client's end, an error or wait_ms.
// Returns every byte read (they go to the hub unchanged when the request is not answered locally).
fn candles_read_head(mut c net.TcpConn, wait_ms int) []u8 {
	deadline := time.now().add(wait_ms * time.millisecond)
	mut got := []u8{}
	mut buf := []u8{len: candles_read_chunk}
	for got.len <= candles_head_max {
		left := deadline - time.now()
		if left <= 0 {
			break
		}
		c.set_read_timeout(left)
		n := c.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		got << buf[..n]
		if got.bytestr().contains('\r\n\r\n') {
			break
		}
	}
	return got
}

// candles_local_ask asks the copy at 127.0.0.1:port for `target` (connect, send and answer within total_ms; body at most
// max_body bytes). A failure is in `fail` (L1 unreachable, timeout, oversize, cut, chunked).
fn candles_local_ask(port int, target string, max_body int, total_ms int) LocalAns {
	deadline := time.now().add(total_ms * time.millisecond)
	mut conn := net.dial_tcp('127.0.0.1:${port}') or {
		return LocalAns{
			fail: 'L1 local unreachable'
		}
	}
	defer {
		conn.close() or {}
	}
	conn.set_write_timeout(total_ms * time.millisecond)
	conn.write_string('GET ${target} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n') or {
		return LocalAns{
			fail: 'L1 local write'
		}
	}
	limit := max_body + candles_head_slack
	mut got := []u8{cap: 64 * 1024}
	mut buf := []u8{len: 64 * 1024}
	mut want := -1 // whole answer in bytes, once the head is read
	for want < 0 || got.len < want {
		left := deadline - time.now()
		if left <= 0 {
			return LocalAns{
				fail: 'L1 local timeout'
			}
		}
		conn.set_read_timeout(left)
		n := conn.read(mut buf) or {
			if time.now() >= deadline {
				return LocalAns{
					fail: 'L1 local timeout'
				}
			}
			0
		}
		if n <= 0 {
			break
		}
		got << buf[..n]
		if got.len > limit {
			return LocalAns{
				fail: 'L1 local oversize'
			}
		}
		if want < 0 {
			want = candles_answer_size(got)
		}
	}
	ans := candles_split_answer(got) or {
		return LocalAns{
			fail: 'L1 local ${err.msg()}'
		}
	}
	if ans.body.len > max_body {
		return LocalAns{
			fail: 'L1 local oversize'
		}
	}
	return ans
}

// candles_answer_size is the size of the whole answer once its head is in `got` and has a Content-Length; -1 otherwise
// (read until the copy closes).
fn candles_answer_size(got []u8) int {
	text := got.bytestr()
	end := text.index('\r\n\r\n') or { return -1 }
	for line in text[..end].split('\r\n')[1..] {
		if line.all_before(':').trim_space().to_lower() == 'content-length' {
			n := candles_decimal(line.all_after(':').trim_space()) or { return -1 }
			return end + 4 + int(n)
		}
	}
	return -1
}

// candles_answer sends the local answer to the client with Connection: close and the trace header, then closes it.
fn candles_answer(mut c net.TcpConn, ans LocalAns, id string) {
	lines := ans.head.split('\r\n')
	mut sb := strings.new_builder(ans.head.len + 128)
	sb.write_string(lines[0])
	sb.write_string('\r\n')
	for line in lines[1..] {
		if line.all_before(':').trim_space().to_lower() in candles_drop_headers {
			continue
		}
		sb.write_string(line)
		sb.write_string('\r\n')
	}
	sb.write_string('Content-Length: ${ans.body.len}\r\nConnection: close\r\nX-Spokd-Candles: local ${id}\r\n\r\n')
	c.write_string(sb.str()) or {}
	c.write_string(ans.body) or {}
	c.close() or {}
}

// candles_hub sends the request to the hub: a new Link from `dial`, the bytes already read, then the relay as today (relay.v).
// `tee` keeps a copy of the hub's answer (shadow mode); max 0 = none. No hub: the connection is closed at once.
fn candles_hub(mut c net.TcpConn, dial fn () !&Link, pre []u8, mut tee RelayTee) {
	mut l := dial() or {
		c.close() or {}
		return
	}
	if pre.len > 0 {
		l.emit(Msg{ ev: relay_ev, data: pre }) or {
			relay_cut(mut c, mut l)
			c.close() or {}
			return
		}
	}
	relay_run(mut c, mut l, false, mut tee)
}

// CandleRouter decides each candle request of a spoke. is_listed: this Mac has a copy (else relay.v keeps the plain relay);
// get_active: the copy that may answer now. mu guards man_id, man and the log file.
@[heap]
struct CandleRouter {
	log_path string // '' = no log
mut:
	is_listed  fn () bool        @[required]
	get_active fn () ?CopyActive @[required]
	local_ms   int         = candles_local_ms
	wait_ms    int         = candles_head_wait_ms
	mu         &sync.Mutex = sync.new_mutex()
	man_id     string
	man        CandleMan
}

// candle_router_new makes the router of a spoke; its log is log_path.
fn candle_router_new(log_path string, is_listed fn () bool, get_active fn () ?CopyActive) &CandleRouter {
	return &CandleRouter{
		log_path:   log_path
		is_listed:  is_listed
		get_active: get_active
	}
}

// manifest is the parsed manifest of the active copy, parsed once per snapshot id.
fn (mut r CandleRouter) manifest(act CopyActive) !CandleMan {
	r.mu.lock()
	defer {
		r.mu.unlock()
	}
	if act.id != '' && r.man_id == act.id {
		return r.man
	}
	man := json2.decode[CandleMan](act.manifest)!
	if man.settled_until <= 0 || man.series.len == 0 {
		return error('no settled_until or no series')
	}
	r.man_id = act.id
	r.man = man
	return man
}

// log writes one line: `<utc time> <out> <check> detail=<words joined by _> id= symbol= from= to= ms=`.
fn (mut r CandleRouter) log(out string, why string, q CandleQ, id string, t0 time.Time) {
	if r.log_path == '' {
		return
	}
	check := if why == '' { '-' } else { why.all_before(' ') }
	detail := if why.contains(' ') { why.all_after(' ').replace(' ', '_') } else { '-' }
	ms := (time.now() - t0).milliseconds()
	line := '${time.utc().format_rfc3339()} ${out} ${check} detail=${detail} id=${if id == '' {
		'-'
	} else {
		id
	}} symbol=${if q.symbol == '' { '-' } else { q.symbol }} from=${q.from} to=${q.to} ms=${ms}\n'
	r.mu.lock()
	defer {
		r.mu.unlock()
	}
	os.mkdir_all(os.dir(r.log_path)) or {}
	if os.exists(r.log_path) && os.file_size(r.log_path) > u64(candles_log_max) {
		os.mv(r.log_path, r.log_path + '.1') or {}
	}
	mut f := os.open_append(r.log_path) or { return }
	f.write_string(line) or {}
	f.close()
}

// serve decides one connection of a listed spoke (R1 to R4, then L1 to L6) and answers it locally or through the hub.
// No active copy: the plain relay, with no byte read first.
fn (mut r CandleRouter) serve(mut c net.TcpConn, dial fn () !&Link) {
	t0 := time.now()
	act := r.get_active() or {
		r.log('hub', 'R1 no active copy', CandleQ{}, '', t0)
		mut no_tee := RelayTee{}
		candles_hub(mut c, dial, []u8{}, mut no_tee)
		return
	}
	if act.mode !in ['local', 'shadow'] {
		r.log('hub', 'R1 mode ${act.mode}', CandleQ{}, act.id, t0)
		mut no_tee := RelayTee{}
		candles_hub(mut c, dial, []u8{}, mut no_tee)
		return
	}
	man := r.manifest(act) or {
		r.log('hub', 'R1 manifest ${err.msg()}', CandleQ{}, act.id, t0)
		mut no_tee := RelayTee{}
		candles_hub(mut c, dial, []u8{}, mut no_tee)
		return
	}
	raw := candles_read_head(mut c, r.wait_ms)
	req := candles_parse(raw)
	why, q := candles_eligible(req, man)
	if act.mode == 'shadow' {
		r.shadow(mut c, dial, raw, req, why, q, act, man, t0)
		return
	}
	if why != '' {
		r.log('hub', why, q, act.id, t0)
		mut no_tee := RelayTee{}
		candles_hub(mut c, dial, raw, mut no_tee)
		return
	}
	ans := candles_local_ask(act.port, req.target, act.max_body_mb * 1024 * 1024, r.local_ms)
	failed := if ans.fail != '' { ans.fail } else { candles_decide(q, ans, man) }
	if failed != '' {
		r.log('hub', failed, q, act.id, t0)
		mut no_tee := RelayTee{}
		candles_hub(mut c, dial, raw, mut no_tee)
		return
	}
	candles_answer(mut c, ans, act.id)
	r.log('local', '', q, act.id, t0)
}

// shadow (mode "shadow"): the hub answers every request; when R2 to R4 hold, the local copy is asked after the client is
// served and its answer compared with the hub's (logged `shadow same`, `shadow diff <what>` or `shadow skip <check>`).
fn (mut r CandleRouter) shadow(mut c net.TcpConn, dial fn () !&Link, raw []u8, req CandleReq, why string, q CandleQ, act CopyActive, man CandleMan, t0 time.Time) {
	if why != '' {
		r.log('shadow skip', why, q, act.id, t0)
		mut no_tee := RelayTee{}
		candles_hub(mut c, dial, raw, mut no_tee)
		return
	}
	max_body := act.max_body_mb * 1024 * 1024
	mut tee := RelayTee{
		max: max_body + candles_head_slack
	}
	candles_hub(mut c, dial, raw, mut tee)
	ans := candles_local_ask(act.port, req.target, max_body, r.local_ms)
	failed := if ans.fail != '' { ans.fail } else { candles_decide(q, ans, man) }
	if failed != '' {
		r.log('shadow skip', failed, q, act.id, t0)
		return
	}
	got := candles_compare(tee.got, ans.body)
	if got == 'same' {
		r.log('shadow same', '', q, act.id, t0)
	} else if got.starts_with('skip ') {
		r.log('shadow skip', got.all_after('skip '), q, act.id, t0)
	} else {
		r.log('shadow diff', got.all_after('diff '), q, act.id, t0)
	}
}

// listed tells the router whether this Mac has a copy (the hub gave it a port); a Mac that has none keeps the plain relay.
fn (mut c CopyLocal) listed() bool {
	c.mu.lock()
	defer {
		c.mu.unlock()
	}
	return c.port > 0
}
