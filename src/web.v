// web.v: the web app of the hub (web/CONTRACT.md): one page and its JSON, on 127.0.0.1:<web_port> only, to watch the work and
// steer it (stop, run, retry, pause a Mac, priority). Off unless spokd.json has `web_port`.
// Threads, fixed for the life of the hub (a thread per request keeps about 16 KB on macOS, and a capturing closure is never freed:
// Backtestd doc_guides/V-MEMORY-4.md): one accept thread, web_workers workers fed by a channel of connections, one control
// thread for the slow actions (`run`, `retry`: run_kind_as builds and lists, it can take minutes). No closure per request.
// HTTP/1.1 by hand, one request per connection, `Connection: close`; size and time limits below; security: CONTRACT.md section 7.
// The three files of the page are embedded ($embed_file), so the install stays one file. The state JSON: web_state.v.
// Hooks elsewhere: hub.v (start, close, paused Macs, live priority, ring sample in `beat`), config.v (`web_port`).
// Tests: src/web_test.v, src/web_state_test.v.
module main

import net
import strings
import sync
import time
import x.json2

// Workers that answer requests; a third request waits in the channel.
const web_workers = 2

// Connections accepted and not yet taken by a worker; one more is closed at once.
const web_queue = 16

// Request line and headers, at most (bytes).
const web_head_max = 8 * 1024

// Body of a POST, at most (bytes).
const web_body_max = 16 * 1024

// Headers in one request, at most.
const web_headers_max = 64

// The whole request must arrive within this time; an answer must be written within it too.
const web_io_s = 5

// After the answer, what the client still sends is read and dropped for this long at most (a close with unread bytes resets
// the connection, and the client could lose the answer).
const web_drain_ms = 500

// Bytes read and dropped after the answer, at most.
const web_drain_max = 64 * 1024

// Ids in one `run`, at most, and the length of one id.
const web_ids_max = 1000
const web_id_len_max = 128

// Names in one `priority`, at most.
const web_priority_max = 32

// Every answer has this policy: the page has no inline script or style (CONTRACT.md section 7.5).
const web_csp = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"

// The routes of the controls, all POST.
const web_posts = ['/api/stop', '/api/run', '/api/retry', '/api/pause', '/api/priority']

// The routes read with GET or HEAD.
const web_gets = ['/', '/index.html', '/app.css', '/app.js', '/jobs', '/jobs.js', '/down.js',
	'/down.css', '/dist.js', '/api/state', '/api/jobs', '/api/runtimes', '/log.txt', '/status.txt',
	'/llms.txt']

// WebErr is a request refused before it is handled, with its HTTP status.
struct WebErr {
	Error
	status int
	why    string
}

fn (e WebErr) msg() string {
	return e.why
}

fn (e WebErr) code() int {
	return e.status
}

// WebReq is one request: the method, the path and its query apart, the headers by lower-case name (every value kept, to see a
// header given twice) and the body.
struct WebReq {
	method  string
	path    string
	query   string // after the "?", '' when none (only the text endpoints read it: web_text.v)
	headers map[string][]string
mut:
	body string
}

// WebResp is one answer. allow is the `Allow` header of a 405; extra = more header lines, each ending in \r\n (the cursors of
// /log.txt).
struct WebResp {
	status int
	ctype  string
	body   string
	allow  string
	extra  string
}

// WebAction is a slow action handed to the control thread: `run` (one kind) or `retry` (one entry per kind, in name order).
struct WebAction {
	what  string
	seq   int
	kinds []string
	ids   [][]string
	first bool
}

// WebDone is the last slow action as /api/state shows it; seq 0 = none yet (null).
struct WebDone {
	seq     int
	what    string
	state   string // queued, running, ok, error
	message string
	started f64
	ended   f64
}

// Web is the server of one hub. Fields after `mu` are guarded by it; the channels are safe on their own.
@[heap]
struct Web {
	port    int
	conns   chan &net.TcpConn = chan &net.TcpConn{cap: web_queue}
	actions chan WebAction    = chan WebAction{cap: 1}
mut:
	ln   &net.TcpListener = unsafe { nil }
	mu   &sync.Mutex      = sync.new_mutex()
	seq  int
	busy bool // an action is queued or running
	last WebDone
}

// web_open opens the port of the web app, on 127.0.0.1 only; none when web_port is 0 (off).
fn web_open(port int) !&Web {
	ln := hub_listen('127.0.0.1:${port}')!
	return &Web{
		port: port
		ln:   ln
	}
}

// web_start_threads starts the threads of the web app, when it is on (hub.v start_threads); close joins them with the others.
fn (mut h Hub) web_start_threads() {
	if isnil(h.web) {
		return
	}
	h.threads << spawn h.web_accept()
	for _ in 0 .. web_workers {
		h.threads << spawn h.web_worker()
	}
	h.threads << spawn h.web_control()
}

// web_accept hands each connection to the workers until close; a full queue closes it at once. At the end it closes the port and
// the channels, so the workers (after the connections still queued) and the control thread end.
fn (mut h Hub) web_accept() {
	mut w := h.web
	for !h.is_closing() {
		mut c := w.ln.accept() or {
			if !link_idle(err) {
				h.say('web: cannot accept a connection: ${err.msg()}')
				time.sleep(100 * time.millisecond) // no descriptor left: no tight loop
			}
			continue
		}
		C.fcntl(c.sock.handle, C.F_SETFD, C.FD_CLOEXEC)
		if w.conns.try_push(c) != .success {
			c.close() or {}
		}
	}
	w.ln.close() or {}
	w.conns.close() // the workers still take what is queued (a closed channel gives its items), then end

	w.actions.close()
}

// web_worker answers the connections of the queue, one at a time, until the queue is closed.
fn (mut h Hub) web_worker() {
	mut w := h.web
	for {
		mut c := <-w.conns or { return }
		h.web_conn(mut c)
	}
}

// web_conn reads one request, answers it and closes the connection. A request that does not arrive in time is closed unanswered.
fn (mut h Hub) web_conn(mut c net.TcpConn) {
	end := time.now().add(web_io_s * time.second)
	c.set_read_deadline(end)
	c.set_write_deadline(end)
	resp, head_only := h.web_read_answer(mut c) or {
		if err is WebErr {
			web_error(err.status, err.why), false
		} else {
			c.close() or {}
			return
		}
	}
	web_write(mut c, resp, head_only)
	net.shutdown(c.sock.handle, how: .write)
	web_drain(mut c)
	c.close() or {}
}

// web_read_answer reads the head, checks it (web_gate), reads the body of a POST and answers; true for HEAD (no body sent).
fn (mut h Hub) web_read_answer(mut c net.TcpConn) !(WebResp, bool) {
	mut req, rest := web_read_head(mut c)!
	head_only := req.method == 'HEAD'
	if refused := h.web_gate(req) {
		return refused, head_only
	}
	if req.method == 'POST' {
		req.body = web_read_body(mut c, rest, web_length(req) or { 0 })!
	}
	return h.web_handle(req), head_only
}

// web_read_head reads up to the end of the headers (8 KB at most) and parses them; returns the bytes read after them.
fn web_read_head(mut c net.TcpConn) !(WebReq, []u8) {
	mut got := []u8{cap: 4096}
	mut buf := []u8{len: 4096}
	for {
		end := web_head_end(got)
		if end >= 0 {
			return web_parse_head(got[..end].bytestr())!, got[end + 4..].clone()
		}
		if got.len > web_head_max {
			return WebErr{
				status: 413
				why:    'the request line and headers are longer than 8 KB'
			}
		}
		n := c.read(mut buf)!
		got << buf[..n]
	}
	return error('unreachable')
}

// web_head_end is where "\r\n\r\n" starts in b, -1 when it is not there yet.
fn web_head_end(b []u8) int {
	for i := 0; i + 3 < b.len; i++ {
		if b[i] == `\r` && b[i + 1] == `\n` && b[i + 2] == `\r` && b[i + 3] == `\n` {
			return i
		}
	}
	return -1
}

// web_parse_head parses the request line and the headers (the text before the blank line). Only HTTP/1.0 and 1.1; the path
// must start with "/"; its query is kept apart (the static files and /api/state ignore it).
fn web_parse_head(text string) !WebReq {
	if text.len > web_head_max {
		return WebErr{
			status: 413
			why:    'the request line and headers are longer than 8 KB'
		}
	}
	lines := text.split('\r\n')
	parts := lines[0].split(' ')
	if parts.len != 3 || parts[0] == '' || !parts[1].starts_with('/')
		|| parts[2] !in ['HTTP/1.1', 'HTTP/1.0'] {
		return WebErr{
			status: 400
			why:    'bad request line'
		}
	}
	if lines.len - 1 > web_headers_max {
		return WebErr{
			status: 400
			why:    'more than ${web_headers_max} headers'
		}
	}
	mut headers := map[string][]string{}
	for line in lines[1..] {
		i := line.index(':') or { -1 }
		if i <= 0 || line[0] in [` `, `\t`] {
			return WebErr{
				status: 400
				why:    'bad header line'
			}
		}
		name := line[..i].to_lower()
		if name.contains_any(' \t') {
			return WebErr{
				status: 400
				why:    'bad header name'
			}
		}
		headers[name] << line[i + 1..].trim(' \t')
	}
	return WebReq{
		method:  parts[0]
		path:    parts[1].all_before('?')
		query:   if parts[1].contains('?') { parts[1].all_after('?') } else { '' }
		headers: headers
	}
}

// web_one is the value of a header given once; none when it is absent or given more than once.
fn web_one(req WebReq, name string) ?string {
	v := req.headers[name] or { return none }
	if v.len != 1 {
		return none
	}
	return v[0]
}

// web_length is the Content-Length of a request: none when absent; -1 when it is not one plain number or given twice.
fn web_length(req WebReq) ?int {
	v := req.headers['content-length'] or { return none }
	if v.len != 1 || v[0] == '' || v[0].len > 9 || !v[0].bytes().all(it.is_digit()) {
		return -1
	}
	return v[0].int()
}

// web_read_body reads a body of n bytes (n <= web_body_max, checked by web_gate), the first ones already in `rest`.
fn web_read_body(mut c net.TcpConn, rest []u8, n int) !string {
	mut got := rest.clone()
	mut buf := []u8{len: 4096}
	for got.len < n {
		k := c.read(mut buf)!
		got << buf[..k]
	}
	if got.len > n {
		return WebErr{
			status: 400
			why:    'the body is longer than its Content-Length'
		}
	}
	return got.bytestr()
}

// web_gate checks a request before its body is read (CONTRACT.md section 7): the Host, the method of the path, and for a POST
// its headers and its length. none = go on; else the answer that refuses it.
fn (mut h Hub) web_gate(req WebReq) ?WebResp {
	if !web_host_ok(req, h.web_port()) {
		return web_error(403, 'the Host header must be 127.0.0.1:${h.web_port()} or localhost:${h.web_port()}')
	}
	if refused := web_method_check(req.method, req.path) {
		return refused
	}
	if req.method != 'POST' {
		return none
	}
	if why := web_post_check(req, h.web_port()) {
		return why
	}
	if h.is_closing() {
		return web_error(503, 'the hub is closing')
	}
	return none
}

// web_port is the port of the web app (0 when off).
fn (h &Hub) web_port() int {
	return if isnil(h.web) { 0 } else { h.web.port }
}

// web_host_ok: one Host header, exactly 127.0.0.1:<port> or localhost:<port> (the name in any case): another name is a DNS
// rebinding attempt.
fn web_host_ok(req WebReq, port int) bool {
	host := web_one(req, 'host') or { return false }
	return host == '127.0.0.1:${port}' || host.to_lower() == 'localhost:${port}'
}

// web_method_check: 404 for an unknown path, 405 (with Allow) for a method the path does not take.
fn web_method_check(method string, path string) ?WebResp {
	if path in web_gets {
		if method in ['GET', 'HEAD'] {
			return none
		}
		return WebResp{
			...web_error(405, 'this path takes GET or HEAD')
			allow: 'GET, HEAD'
		}
	}
	if path in web_posts {
		if method == 'POST' {
			return none
		}
		return WebResp{
			...web_error(405, 'this path takes POST')
			allow: 'POST'
		}
	}
	return web_error(404, 'not found')
}

// web_post_check: the headers a POST of the page has and a plain form or a cross-site request cannot have (CONTRACT.md 7.3),
// then its length. none = accepted.
fn web_post_check(req WebReq, port int) ?WebResp {
	if !web_json_type(web_one(req, 'content-type') or { '' }) {
		return web_error(415, 'Content-Type must be application/json')
	}
	if (web_one(req, 'x-spokd') or { '' }) != '1' {
		return web_error(403, 'the header X-Spokd: 1 is missing')
	}
	if 'origin' in req.headers {
		origin := web_one(req, 'origin') or { '' }
		if origin !in ['http://127.0.0.1:${port}', 'http://localhost:${port}'] {
			return web_error(403, 'this Origin is not the page of the hub')
		}
	}
	if 'sec-fetch-site' in req.headers {
		if (web_one(req, 'sec-fetch-site') or { '' }) !in ['same-origin', 'none'] {
			return web_error(403, 'a request of another site is refused')
		}
	}
	if 'transfer-encoding' in req.headers {
		return web_error(400, 'a chunked body is not accepted: send Content-Length')
	}
	n := web_length(req) or { return web_error(411, 'Content-Length is required') }
	if n < 0 {
		return web_error(400, 'bad Content-Length')
	}
	if n > web_body_max {
		return web_error(413, 'the body is longer than 16 KB')
	}
	return none
}

// web_json_type: "application/json", optionally followed by "; charset=utf-8", in any case.
fn web_json_type(v string) bool {
	parts := v.to_lower().split(';').map(it.trim(' \t'))
	if parts[0] != 'application/json' {
		return false
	}
	return parts.len == 1 || (parts.len == 2 && parts[1] == 'charset=utf-8')
}

// web_answer is web_gate then web_handle: a whole request whose body is already there (the tests use it without a socket).
fn (mut h Hub) web_answer(req WebReq) WebResp {
	if refused := h.web_gate(req) {
		return refused
	}
	if req.method == 'POST' && req.body.len != (web_length(req) or { -1 }) {
		return web_error(400, 'the body does not have its Content-Length')
	}
	return h.web_handle(req)
}

// web_handle answers an accepted request: a file of the page, the state, or a control.
fn (mut h Hub) web_handle(req WebReq) WebResp {
	match req.path {
		'/', '/index.html' {
			return WebResp{200, 'text/html; charset=utf-8', $embed_file('../web/app/index.html').to_string(), '', ''}
		}
		'/app.css' {
			return WebResp{200, 'text/css; charset=utf-8', $embed_file('../web/app/app.css').to_string(), '', ''}
		}
		'/app.js' {
			return WebResp{200, 'text/javascript; charset=utf-8', $embed_file('../web/app/app.js').to_string(), '', ''}
		}
		'/jobs' {
			return WebResp{200, 'text/html; charset=utf-8', $embed_file('../web/app/jobs.html').to_string(), '', ''}
		}
		'/jobs.js' {
			return WebResp{200, 'text/javascript; charset=utf-8', $embed_file('../web/app/jobs.js').to_string(), '', ''}
		}
		'/down.js' {
			return WebResp{200, 'text/javascript; charset=utf-8', $embed_file('../web/app/down.js').to_string(), '', ''}
		}
		'/down.css' {
			return WebResp{200, 'text/css; charset=utf-8', $embed_file('../web/app/down.css').to_string(), '', ''}
		}
		'/dist.js' {
			return WebResp{200, 'text/javascript; charset=utf-8', $embed_file('../web/app/dist.js').to_string(), '', ''}
		}
		'/api/jobs' {
			return h.web_jobs(req.query)
		}
		'/api/runtimes' {
			return h.web_runtimes(req.query)
		}
		'/api/state' {
			return web_json(200, h.web_state_json())
		}
		'/log.txt' {
			return h.web_log_txt(req.query)
		}
		'/status.txt' {
			return h.web_status_txt(req.query)
		}
		'/llms.txt' {
			return h.web_llms_txt(req.query)
		}
		else {}
	}
	body := web_body(req.body) or { return web_error(400, err.msg()) }
	return match req.path {
		'/api/stop' { h.web_stop(body) }
		'/api/run' { h.web_run(body) }
		'/api/retry' { h.web_retry(body) }
		'/api/pause' { h.web_pause(body) }
		'/api/priority' { h.web_priority(body) }
		else { web_error(404, 'not found') }
	}
}

// web_body parses a body that must be a JSON object.
fn web_body(text string) !map[string]json2.Any {
	doc := json2.decode[json2.Any](text) or { return error('the body is not JSON') }
	if doc !is map[string]json2.Any {
		return error('the body must be a JSON object')
	}
	return doc.as_map()
}

// web_fields: an error naming the first field of `m` (by name) that is not in `allowed`.
fn web_fields(m map[string]json2.Any, allowed []string) ! {
	mut names := m.keys()
	names.sort()
	for k in names {
		if k !in allowed {
			return error('unknown field "${web_txt(k)}"')
		}
	}
}

// web_ok is a 200 with {"ok":true} and the given members (JSON text after the comma, '' = none).
fn web_ok(more string) WebResp {
	return web_json(200, if more == '' { '{"ok":true}' } else { '{"ok":true,${more}}' })
}

// web_json is a JSON answer.
fn web_json(status int, body string) WebResp {
	return WebResp{
		status: status
		ctype:  'application/json'
		body:   body
	}
}

// web_error is {"error": why} with that status.
fn web_error(status int, why string) WebResp {
	mut b := strings.new_builder(why.len + 16)
	b.write_string('{"error":')
	web_jstr(mut b, why)
	b.write_string('}')
	return web_json(status, b.str())
}

// ---- the controls (CONTRACT.md section 6) ----

// web_stop is `spokd stop`: every program on every Mac stops, the jobs wait for the next run.
fn (mut h Hub) web_stop(body map[string]json2.Any) WebResp {
	web_fields(body, []) or { return web_error(400, err.msg()) }
	h.event('info', jobs_hub_name, 'stop asked from the web page')
	h.stop_work()
	return web_ok('')
}

// web_run is `spokd run [--first] <kind> [id ...]`, done by the control thread: 202 with the action's number.
fn (mut h Hub) web_run(body map[string]json2.Any) WebResp {
	web_fields(body, ['kind', 'ids', 'first']) or { return web_error(400, err.msg()) }
	kv := body['kind'] or { return web_error(400, 'the field "kind" is missing') }
	if kv !is string {
		return web_error(400, '"kind" must be a string')
	}
	kind := kv.str()
	k := h.cfg.kinds[kind] or {
		mut known := h.cfg.kinds.keys()
		known.sort()
		return web_error(400, 'unknown kind "${web_txt(kind)}"; known: ${known.join(', ')}')
	}
	ids := web_ids(body['ids'] or { json2.Any([]json2.Any{}) }) or {
		return web_error(400, err.msg())
	}
	if ids.len == 0 && k.list == '' {
		return web_error(400, 'kind "${kind}" has no list: give the ids')
	}
	mut first := false
	if fv := body['first'] {
		if fv !is bool {
			return web_error(400, '"first" must be true or false')
		}
		first = fv as bool
	}
	return h.web_queue(WebAction{
		what:  'run'
		kinds: [kind]
		ids:   [ids]
		first: first
	})
}

// web_ids reads "ids": an array of at most 1000 strings, each at most 128 bytes and accepted by hub_id_ok.
fn web_ids(v json2.Any) ![]string {
	if v !is []json2.Any {
		return error('"ids" must be an array of strings')
	}
	arr := v.as_array()
	if arr.len > web_ids_max {
		return error('at most ${web_ids_max} ids')
	}
	mut out := []string{cap: arr.len}
	for e in arr {
		if e !is string {
			return error('"ids" must be an array of strings')
		}
		id := e.str()
		if id.len > web_id_len_max || !hub_id_ok(id) {
			return error('"${web_txt(id)}" is not a job: letters, digits, "-", "_" and "." only, 128 at most')
		}
		out << id
	}
	return out
}

// web_retry adds again the jobs that failed in the current run (all, or the ids given among them), once per kind in name order,
// by the control thread. A failure of `after` is not retried: its job is done.
fn (mut h Hub) web_retry(body map[string]json2.Any) WebResp {
	web_fields(body, ['ids']) or { return web_error(400, err.msg()) }
	mut only := []string{}
	if v := body['ids'] {
		only = web_ids(v) or { return web_error(400, err.msg()) }
	}
	failed := h.web_failed()
	for id in only {
		if id !in failed {
			return web_error(400, '"${id}" did not fail in this run')
		}
	}
	mut by_kind := map[string][]string{}
	for id, kind in failed {
		if only.len == 0 || id in only {
			by_kind[kind] << id
		}
	}
	if by_kind.len == 0 {
		return web_error(400, 'no failed job to retry')
	}
	mut kinds := by_kind.keys()
	kinds.sort()
	mut ids := [][]string{cap: kinds.len}
	for kind in kinds {
		mut list := by_kind[kind] or { []string{} }
		list.sort()
		ids << list
	}
	return h.web_queue(WebAction{
		what:  'retry'
		kinds: kinds
		ids:   ids
	})
}

// web_failed is every job that failed in the current run (as view): id -> kind.
fn (mut h Hub) web_failed() map[string]string {
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	mut out := map[string]string{}
	for j in h.jobs.all {
		if j.state == .failed && j.since >= h.memo.since {
			out[j.id] = j.kind
		}
	}
	return out
}

// web_queue hands a slow action to the control thread: 202 with its number, 409 when one is queued or running, 503 when the
// hub is closing (the channel is closed).
fn (mut h Hub) web_queue(a WebAction) WebResp {
	mut w := h.web
	w.mu.lock()
	if w.busy {
		w.mu.unlock()
		return web_error(409, 'another action is running')
	}
	w.seq++
	seq := w.seq
	act := WebAction{
		...a
		seq: seq
	}
	if w.actions.try_push(act) != .success {
		w.mu.unlock()
		return web_error(503, 'the hub is closing')
	}
	w.busy = true
	w.last = WebDone{
		seq:     seq
		what:    a.what
		state:   'queued'
		started: hub_now()
	}
	w.mu.unlock()
	h.event('info', jobs_hub_name, 'web page: ${a.what} #${seq} queued (${a.kinds.join(', ')})')
	return web_json(202, '{"ok":true,"seq":${seq}}')
}

// web_control runs the slow actions one after the other until the channel is closed.
fn (mut h Hub) web_control() {
	mut w := h.web
	for {
		a := <-w.actions or { return }
		w.mu.lock()
		w.last = WebDone{
			...w.last
			state:   'running'
			started: hub_now()
		}
		w.mu.unlock()
		mut added := 0
		mut why := ''
		for i, kind in a.kinds {
			added += h.run_kind_as(kind, a.ids[i], a.first) or {
				why = err.msg()
				break
			}
		}
		w.mu.lock()
		w.last = WebDone{
			...w.last
			state:   if why == '' { 'ok' } else { 'error' }
			message: if why == '' { '${added} jobs added' } else { why }
			ended:   hub_now()
		}
		w.busy = false
		w.mu.unlock()
		h.event(if why == '' { 'info' } else { 'warn' }, jobs_hub_name, 'web page: ${a.what} #${a.seq} ${if why == '' {
			'ok, ${added} jobs added'
		} else {
			'error: ${why}'
		}}')
	}
}

// web_pause pauses or resumes one Mac: a paused Mac gets no new job (balance_macs, may_take_back); what it runs or holds goes on.
// Memory only: a restart of the hub resumes every Mac.
fn (mut h Hub) web_pause(body map[string]json2.Any) WebResp {
	web_fields(body, ['mac', 'paused']) or { return web_error(400, err.msg()) }
	mv := body['mac'] or { return web_error(400, 'the field "mac" is missing') }
	pv := body['paused'] or { return web_error(400, 'the field "paused" is missing') }
	if mv !is string || pv !is bool {
		return web_error(400, '"mac" must be a string and "paused" true or false')
	}
	mac := mv.str()
	paused := pv as bool
	h.mu.lock()
	if mac != jobs_hub_name && mac !in h.macs {
		h.mu.unlock()
		return web_error(400, 'unknown Mac "${web_txt(mac)}"')
	}
	if paused {
		h.paused[mac] = true
	} else {
		h.paused.delete(mac)
	}
	h.event('info', mac, if paused {
		'paused from the web page: no new job'
	} else {
		'resumed from the web page'
	})
	h.mu.unlock()
	h.wake()
	return web_ok('"paused":${paused}')
}

// web_priority replaces the order of balance_rank and of the page relay. Each name: a Mac known to the hub, a name of `places`
// or of `priority` in spokd.json, or "hub"; none twice; at most 32. Memory only: a restart returns to spokd.json.
fn (mut h Hub) web_priority(body map[string]json2.Any) WebResp {
	web_fields(body, ['priority']) or { return web_error(400, err.msg()) }
	pv := body['priority'] or { return web_error(400, 'the field "priority" is missing') }
	if pv !is []json2.Any {
		return web_error(400, '"priority" must be an array of names')
	}
	arr := pv.as_array()
	if arr.len > web_priority_max {
		return web_error(400, 'at most ${web_priority_max} names')
	}
	mut names := []string{cap: arr.len}
	h.mu.lock()
	for e in arr {
		name := if e is string { e.str() } else { '' }
		known := name == jobs_hub_name || name in h.macs || name in h.cfg.places
			|| name in h.cfg.priority
		if !known || name in names {
			h.mu.unlock()
			return web_error(400, if !known {
				'unknown Mac "${web_txt(name)}"'
			} else {
				'"${web_txt(name)}" is listed twice'
			})
		}
		names << name
	}
	h.priority = names
	h.event('info', jobs_hub_name, 'priority set from the web page: ${if names.len == 0 {
		'(none: the spokes by name, then the hub)'
	} else {
		names.join(', ')
	}}')
	h.mu.unlock()
	mut p := h.pages
	p.mu.lock()
	p.priority = names.clone()
	p.mu.unlock()
	h.wake()
	mut b := strings.new_builder(64)
	b.write_string('"priority":')
	web_jstrs(mut b, names)
	return web_ok(b.str())
}

// ---- writing ----

// web_reason is the reason phrase of a status.
fn web_reason(status int) string {
	return match status {
		200 { 'OK' }
		202 { 'Accepted' }
		400 { 'Bad Request' }
		403 { 'Forbidden' }
		404 { 'Not Found' }
		405 { 'Method Not Allowed' }
		409 { 'Conflict' }
		411 { 'Length Required' }
		413 { 'Content Too Large' }
		415 { 'Unsupported Media Type' }
		503 { 'Service Unavailable' }
		else { 'Error' }
	}
}

// web_head_text is the status line and headers of an answer (CONTRACT.md 7.5); never a CORS header.
fn web_head_text(r WebResp) string {
	mut b := strings.new_builder(512)
	b.write_string('HTTP/1.1 ${r.status} ${web_reason(r.status)}\r\n')
	b.write_string('Content-Type: ${r.ctype}\r\nContent-Length: ${r.body.len}\r\n')
	b.write_string('Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\n')
	b.write_string('Referrer-Policy: no-referrer\r\nContent-Security-Policy: ${web_csp}\r\n')
	if r.allow != '' {
		b.write_string('Allow: ${r.allow}\r\n')
	}
	b.write_string(r.extra)
	b.write_string('Connection: close\r\n\r\n')
	return b.str()
}

// web_write sends an answer; the body is left out for HEAD. A client gone is not an error of the hub.
fn web_write(mut c net.TcpConn, r WebResp, head_only bool) {
	c.write_string(web_head_text(r)) or { return }
	if !head_only && r.body.len > 0 {
		c.write_string(r.body) or {}
	}
}

// web_drain reads and drops what the client still sends, for a short time, so the close does not reset the connection.
fn web_drain(mut c net.TcpConn) {
	c.set_read_deadline(time.now().add(web_drain_ms * time.millisecond))
	mut buf := []u8{len: 4096}
	mut total := 0
	for total < web_drain_max {
		n := c.read(mut buf) or { return }
		if n <= 0 {
			return
		}
		total += n
	}
}
