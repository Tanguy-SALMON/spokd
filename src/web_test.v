// web_test.v: tests of web.v (web/CONTRACT.md sections 3, 4, 6, 7 and 9). The pure checks are called directly; the server runs
// in a hub of this program (hub_start with hub_port 0, no pages, no beacon, a free web_port), HOME and the state in a temporary
// folder, so ~/.spokd of the user is never touched. Every hub test ends with close and checks no thread or descriptor is left.
module main

import net
import os
import time
import x.json2

const wt_key = 'web-test-key-0123456789abcdefghij'.bytes()

// testsuite_begin starts the guard of proc.v once for the whole program: its pipe must not look like a leak of the first test.
fn testsuite_begin() {
	proc_guard_update(0)
}

// WtRig is a temporary app and its hub with the web app on.
struct WtRig {
mut:
	dir     string
	home    string
	cfg     Config
	hub     &Hub = unsafe { nil }
	port    int
	fds     int
	threads int
}

// wt_free_port is a port of 127.0.0.1 nobody listens on now.
fn wt_free_port() int {
	mut ln := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	port := ln.addr() or { panic(err) }.port() or { panic(err) }
	ln.close() or {}
	return port
}

// wt_rig makes the app folder and starts a hub with one place of its own and the kinds of these tests.
fn wt_rig(name string, priority []string) !WtRig {
	dir := os.real_path(os.temp_dir()) + '/spokd-web-${name}-${os.getpid()}'
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir + '/app')!
	port := wt_free_port()
	mut r := WtRig{
		dir:     dir
		home:    os.home_dir()
		port:    port
		fds:     ht_fds_web()
		threads: ht_threads_web()
		cfg:     Config{
			root:     dir + '/app'
			places:   {
				'hub': 1
			}
			kinds:    {
				'jobs':   Kind{
					list: 'echo a1; echo a2'
					run:  'sleep 0.05'
				}
				'nolist': Kind{
					run: 'sleep 0.05'
				}
				'slow':   Kind{
					build: 'sleep 1.5'
					list:  'echo s1'
					run:   'true'
				}
				'bad':    Kind{
					run: 'echo broken; exit 3'
				}
			}
			priority: priority
			web_port: port
		}
	}
	os.setenv('HOME', dir, true)
	r.hub = hub_start(r.cfg, wt_key, dir + '/state')!
	r.hub.ps = ['/usr/bin/true'] // the real programs of this Mac must not decide a test
	return r
}

// finish closes the hub; nothing may remain.
fn (mut r WtRig) finish() {
	r.hub.close()
	os.setenv('HOME', r.home, true)
	fds, threads := r.fds, r.threads
	assert wt_wait(8, fn [fds, threads] () bool {
		return ht_fds_web() <= fds && ht_threads_web() <= threads
	}), 'left: ${ht_fds_web()} descriptors (${r.fds} before), ${ht_threads_web()} threads (${r.threads} before)'
	os.rmdir_all(r.dir) or {}
}

// wt_wait polls f for up to s seconds.
fn wt_wait(s f64, f fn () bool) bool {
	end := place_now() + s
	for place_now() < end {
		if f() {
			return true
		}
		time.sleep(5 * time.millisecond)
	}
	return f()
}

// ht_fds_web counts the open descriptors of this program.
fn ht_fds_web() int {
	return (os.ls('/dev/fd') or { [] }).len
}

// ht_threads_web counts the threads of this program.
fn ht_threads_web() int {
	return os.exec(['/bin/ps', '-M', '-p', os.getpid().str()]).output.split_into_lines().len - 1
}

// wt_raw sends raw bytes to the web app and reads the whole answer: status, head, body.
fn wt_raw(port int, text string) !(int, string, string) {
	mut c := net.dial_tcp('127.0.0.1:${port}')!
	c.set_read_timeout(10 * time.second)
	c.write_string(text)!
	mut out := []u8{}
	mut buf := []u8{len: 4096}
	for {
		n := c.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		out << buf[..n]
	}
	c.close() or {}
	s := out.bytestr()
	head := s.all_before('\r\n\r\n')
	return head.all_after(' ').all_before(' ').int(), head, s.all_after('\r\n\r\n')
}

// wt_get is a GET of the page, as a browser sends it.
fn wt_get(port int, path string) string {
	return 'GET ${path} HTTP/1.1\r\nHost: 127.0.0.1:${port}\r\nAccept: */*\r\n\r\n'
}

// wt_post is a POST of the page: JSON, X-Spokd, its Origin; `extra` = more header lines, each ending in \r\n.
fn wt_post(port int, path string, body string, extra string) string {
	return 'POST ${path} HTTP/1.1\r\nHost: localhost:${port}\r\nContent-Type: application/json\r\nX-Spokd: 1\r\nOrigin: http://localhost:${port}\r\nSec-Fetch-Site: same-origin\r\nContent-Length: ${body.len}\r\n${extra}\r\n${body}'
}

// wt_req parses a request text (head and body) as the server does.
fn wt_req(text string) WebReq {
	mut req := web_parse_head(text.all_before('\r\n\r\n')) or { panic(err) }
	req.body = text.all_after('\r\n\r\n')
	return req
}

// wt_do is a POST through web_answer (no socket): status and body.
fn (mut r WtRig) wt_do(path string, body string) (int, string) {
	resp := r.hub.web_answer(wt_req(wt_post(r.port, path, body, '')))
	return resp.status, resp.body
}

// wt_json reads a JSON object.
fn wt_json(text string) map[string]json2.Any {
	return (json2.decode[json2.Any](text) or { panic('not JSON: ${text}') }).as_map()
}

// wt_action waits until the last slow action has ended; returns its state and message.
fn (mut r WtRig) wt_action(seq int) (string, string) {
	mut h := r.hub
	assert wt_wait(10, fn [mut h, seq] () bool {
		a := wt_json(h.web_state_json())['action'] or { json2.null }
		if a !is map[string]json2.Any {
			return false
		}
		m := a.as_map()
		return (m['seq'] or { 0 }).int() == seq && (m['state'] or { '' }).str() in [
			'ok',
			'error',
		]
	}), 'action ${seq} did not end'
	a := (wt_json(h.web_state_json())['action'] or { json2.null }).as_map()
	return (a['state'] or { '' }).str(), (a['message'] or { '' }).str()
}

// ---- configuration ----

fn wt_cfg(extra string) !Config {
	text := '{"places": {}, "kinds": {"k": {"run": "true", "needs": [], "results": []}}${extra}}'
	return config_parse(json2.decode[json2.Any](text)!.as_map(), '/tmp')
}

fn test_web_port_in_the_configuration() {
	assert wt_cfg('')!.web_port == 0, 'absent = off'
	assert wt_cfg(', "web_port": 0')!.web_port == 0, '0 = off'
	assert wt_cfg(', "web_port": 8142')!.web_port == 8142
	for bad in [', "web_port": 8140', ', "web_port": 18103', ', "web_port": 18122',
		', "hub_port": 9000, "web_port": 9000'] {
		wt_cfg(bad) or {
			assert err.msg().contains('"web_port"') && err.msg().contains('already used'), err.msg()
			continue
		}
		assert false, '${bad} accepted'
	}
	for bad in [', "web_port": 70000', ', "web_port": -1', ', "web_port": "8142"', ', "web_port": 1.5'] {
		wt_cfg(bad) or {
			assert err.msg().contains('"web_port"'), err.msg()
			continue
		}
		assert false, '${bad} accepted'
	}
}

// ---- the pure checks ----

fn test_web_head_parsing_and_its_limits() {
	req := web_parse_head('GET /api/state?x=1 HTTP/1.1\r\nHost: a\r\nX-Two: 1\r\nx-two: 2') or {
		panic(err)
	}
	assert req.method == 'GET' && req.path == '/api/state'
	assert req.headers['x-two'] or { [] } == ['1', '2']
	for bad in ['GET / HTTP/2', 'GET nopath HTTP/1.1', 'GET /', 'GET  / HTTP/1.1',
		'GET / HTTP/1.1\r\nno colon', 'GET / HTTP/1.1\r\n folded: x', 'GET / HTTP/1.1\r\nBad Name: x'] {
		web_parse_head(bad) or {
			assert err.code() == 400, bad
			continue
		}
		assert false, '${bad} accepted'
	}
	mut many := 'GET / HTTP/1.1'
	for i in 0 .. 65 {
		many += '\r\nH${i}: x'
	}
	web_parse_head(many) or { assert err.code() == 400 }
	web_parse_head('GET / HTTP/1.1\r\nBig: ${'x'.repeat(9000)}') or { assert err.code() == 413 }
}

fn test_web_host_check() {
	port := 8142
	for host, ok in {
		'127.0.0.1:8142': true
		'localhost:8142': true
		'LocalHost:8142': true
		'127.0.0.1:8143': false
		'localhost':      false
		'evil.com:8142':  false
		'127.0.0.2:8142': false
		'':               false
	} {
		req := web_parse_head('GET / HTTP/1.1\r\nHost: ${host}') or { panic(err) }
		assert web_host_ok(req, port) == ok, host
	}
	assert !web_host_ok(web_parse_head('GET / HTTP/1.1') or { panic(err) }, port), 'absent'
	assert !web_host_ok(web_parse_head('GET / HTTP/1.1\r\nHost: 127.0.0.1:8142\r\nHost: 127.0.0.1:8142') or {
		panic(err)
	}, port), 'twice'
}

// wt_check is web_post_check of a POST with these header lines (Content-Length 2 unless given).
fn wt_check(lines string) int {
	req := web_parse_head('POST /api/stop HTTP/1.1\r\nHost: 127.0.0.1:8142${lines}') or { panic(err) }
	r := web_post_check(req, 8142) or { return 0 }
	return r.status
}

fn test_web_post_checks() {
	good := '\r\nContent-Type: application/json\r\nX-Spokd: 1\r\nContent-Length: 2'
	assert wt_check(good) == 0
	assert wt_check('\r\nContent-Type: Application/JSON; Charset=UTF-8\r\nX-Spokd: 1\r\nContent-Length: 2') == 0
	assert wt_check('\r\nContent-Type: application/json;charset=utf-8\r\nX-Spokd: 1\r\nContent-Length: 2') == 0
	for ct in ['', '\r\nContent-Type: text/plain', '\r\nContent-Type: application/x-www-form-urlencoded',
		'\r\nContent-Type: application/json; charset=latin1', '\r\nContent-Type: application/jsonx',
		'\r\nContent-Type: application/json\r\nContent-Type: application/json'] {
		assert wt_check('${ct}\r\nX-Spokd: 1\r\nContent-Length: 2') == 415, ct
	}
	assert wt_check('\r\nContent-Type: application/json\r\nContent-Length: 2') == 403, 'no X-Spokd'
	assert wt_check('\r\nContent-Type: application/json\r\nX-Spokd: 2\r\nContent-Length: 2') == 403
	assert wt_check('${good}\r\nX-Spokd: 1') == 403, 'X-Spokd twice'
	assert wt_check('${good}\r\nOrigin: http://127.0.0.1:8142') == 0
	assert wt_check('${good}\r\nOrigin: http://localhost:8142') == 0
	for o in ['null', 'http://evil.com', 'http://127.0.0.1:8143', 'https://127.0.0.1:8142',
		'http://localhost:8142/'] {
		assert wt_check('${good}\r\nOrigin: ${o}') == 403, o
	}
	assert wt_check('${good}\r\nOrigin: http://localhost:8142\r\nOrigin: http://localhost:8142') == 403
	assert wt_check('${good}\r\nSec-Fetch-Site: same-origin') == 0
	assert wt_check('${good}\r\nSec-Fetch-Site: none') == 0
	for s in ['cross-site', 'same-site', ''] {
		assert wt_check('${good}\r\nSec-Fetch-Site: ${s}') == 403, s
	}
	no_len := '\r\nContent-Type: application/json\r\nX-Spokd: 1'
	assert wt_check(no_len) == 411
	assert wt_check('${no_len}\r\nTransfer-Encoding: chunked') == 400
	assert wt_check('${no_len}\r\nContent-Length: abc') == 400
	assert wt_check('${no_len}\r\nContent-Length: 2\r\nContent-Length: 2') == 400
	assert wt_check('${no_len}\r\nContent-Length: 16384') == 0
	assert wt_check('${no_len}\r\nContent-Length: 16385') == 413
}

fn test_web_method_table() {
	for path in web_gets {
		for m in ['GET', 'HEAD'] {
			assert web_method_check(m, path) == none, '${m} ${path}'
		}
		for m in ['POST', 'PUT', 'DELETE', 'OPTIONS', 'PATCH'] {
			r := web_method_check(m, path) or { panic('${m} ${path} accepted') }
			assert r.status == 405 && r.allow == 'GET, HEAD', '${m} ${path}'
		}
	}
	for path in web_posts {
		assert web_method_check('POST', path) == none, path
		for m in ['GET', 'HEAD', 'PUT', 'OPTIONS'] {
			r := web_method_check(m, path) or { panic('${m} ${path} accepted') }
			assert r.status == 405 && r.allow == 'POST', '${m} ${path}'
		}
	}
	for path in ['/favicon.ico', '/api', '/api/state/', '/../spokd.json', '/web/app/app.js'] {
		r := web_method_check('GET', path) or { panic('${path} accepted') }
		assert r.status == 404, path
	}
}

// ---- the server, through a socket ----

fn test_web_server_files_headers_and_limits() {
	mut r := wt_rig('server', [])!
	p := r.port
	addr := r.hub.web.ln.addr()!
	assert addr.str() == '127.0.0.1:${p}', 'bound to ${addr}'
	html := os.read_file(os.join_path(@VMODROOT, 'web', 'app', 'index.html'))!
	for path, ctype in {
		'/':           'text/html; charset=utf-8'
		'/index.html': 'text/html; charset=utf-8'
		'/?mock=1':    'text/html; charset=utf-8'
		'/app.css':    'text/css; charset=utf-8'
		'/app.js':     'text/javascript; charset=utf-8'
		'/api/state':  'application/json'
	} {
		status, head, body := wt_raw(p, wt_get(p, path))!
		assert status == 200, path
		assert head.contains('\r\nContent-Type: ${ctype}\r\n'), path
		assert head.contains('\r\nContent-Length: ${body.len}\r\n'), path
		for want in ['Cache-Control: no-store', 'X-Content-Type-Options: nosniff',
			'X-Frame-Options: DENY', 'Referrer-Policy: no-referrer', 'Connection: close',
			"Content-Security-Policy: default-src 'none'; script-src 'self'"] {
			assert head.contains('\r\n${want}'), '${path}: ${want}'
		}
		assert !head.to_lower().contains('access-control'), path
		if path in ['/', '/index.html', '/?mock=1'] {
			assert body == html, path
		}
	}
	status, head, body := wt_raw(p, 'HEAD /api/state HTTP/1.1\r\nHost: 127.0.0.1:${p}\r\n\r\n')!
	assert status == 200 && body == '' && !head.contains('Content-Length: 0\r\n')
	for text, want in {
		wt_get(p, '/favicon.ico'):                                                                                                                                   404
		'PUT / HTTP/1.1\r\nHost: 127.0.0.1:${p}\r\nContent-Length: 0\r\n\r\n':                                                                                       405
		'OPTIONS /api/state HTTP/1.1\r\nHost: 127.0.0.1:${p}\r\n\r\n':                                                                                               405
		'GET /api/stop HTTP/1.1\r\nHost: 127.0.0.1:${p}\r\n\r\n':                                                                                                    405
		'GET / HTTP/1.1\r\nHost: 127.0.0.1:${p + 1}\r\n\r\n':                                                                                                        403
		'GET / HTTP/1.1\r\nHost: evil.com\r\n\r\n':                                                                                                                  403
		'GET / HTTP/1.1\r\n\r\n':                                                                                                                                    403
		'GET / HTTP/1.1\r\nBig: ${'x'.repeat(9000)}\r\n\r\n':                                                                                                        413
		wt_post(p, '/api/stop', 'x'.repeat(17000), ''):                                                                                                              413
		'POST /api/stop HTTP/1.1\r\nHost: 127.0.0.1:${p}\r\nContent-Type: application/json\r\nX-Spokd: 1\r\n\r\n{}':                                                 411
		'POST /api/stop HTTP/1.1\r\nHost: 127.0.0.1:${p}\r\nContent-Type: application/json\r\nX-Spokd: 1\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n': 400
		wt_post(p, '/api/stop', '{}', 'Origin: null\r\n'):                                                                                                           403
		wt_post(p, '/api/stop', 'not json', ''):                                                                                                                     400
		wt_post(p, '/api/stop', '[1]', ''):                                                                                                                          400
	} {
		got, h405, _ := wt_raw(p, text)!
		assert got == want, '${text.all_before('\r\n')}: ${got}'
		if want == 405 {
			assert h405.contains('\r\nAllow: '), text
		}
	}
	// a client that sends nothing is closed after the 5 s limit, and the server still answers others
	mut idle := net.dial_tcp('127.0.0.1:${p}')!
	got, _, _ := wt_raw(p, wt_get(p, '/api/state'))!
	assert got == 200
	idle.close() or {}
	ok, _, _ := wt_raw(p, wt_post(p, '/api/stop', '{}', ''))!
	assert ok == 200
	r.finish()
}

// ---- /api/state through the real hub ----

fn test_web_state_has_every_field_and_no_secret() {
	mut r := wt_rig('state', ['m1', 'hub'])!
	mut h := r.hub
	assert wt_wait(5, fn [mut h] () bool {
		return h.view().macs.len == 1
	}), 'the own spoke did not connect'
	h.mu.lock()
	h.paused[jobs_hub_name] = true // the jobs below stay waiting
	h.mu.unlock()
	h.add('nolist', ['q-short', 'q-new', 'q-long'])!
	h.add_as('nolist', ['q-first'], true)!
	h.mu.lock()
	h.jobs.usual['q-short'] = 5
	h.jobs.usual['q-long'] = 50
	h.jobs.usual['q-first'] = 1
	h.jobs.peak['q-long'] = 812
	h.bad['after-x'] = 'survivors: exit 1'
	h.mu.unlock()
	status, _, body := wt_raw(r.port, wt_get(r.port, '/api/state'))!
	assert status == 200
	s := wt_json(body)
	for key, kind in {
		'now':              'num'
		'hub_started':      'num'
		'web_version':      'num'
		'memory_only_note': 'str'
		'run':              'obj'
		'kinds':            'arr'
		'priority':         'arr'
		'priority_config':  'arr'
		'queue_total':      'num'
		'queue':            'arr'
		'macs':             'arr'
		'failures':         'arr'
		'action':           'null'
		'history':          'obj'
	} {
		v := s[key] or { panic('no ${key}') }
		assert wt_type(v) == kind, '${key}: ${wt_type(v)}'
	}
	assert s.len == 14, 'keys: ${s.keys()}'
	run := (s['run'] or { json2.null }).as_map()
	for key in ['kinds', 'stopped', 'since', 'done', 'failed', 'left', 'waiting', 'held', 'running'] {
		assert key in run, 'run.${key}'
	}
	assert !(run['stopped'] or { true }).bool() && (run['waiting'] or { 0 }).int() == 4
	assert (s['queue_total'] or { 0 }).int() == 4
	// hand-out order (jobs_before): the --first one, then unknown time, then the longest
	q := (s['queue'] or { json2.null }).as_array().map(it.as_map())
	assert q.map((it['id'] or { '' }).str()) == ['q-first', 'q-new', 'q-long', 'q-short']
	for key in ['id', 'kind', 'first', 'hub_only', 'usual_s', 'peak_mb', 'why'] {
		assert key in q[0], 'queue.${key}'
	}
	assert (q[2]['peak_mb'] or { 0 }).int() == 812 && (q[2]['usual_s'] or { 0 }).f64() == 50
	kinds := (s['kinds'] or { json2.null }).as_array().map(it.as_map())
	assert kinds.map((it['name'] or { '' }).str()) == ['bad', 'jobs', 'nolist', 'slow']
	assert kinds.map((it['has_list'] or { false }).bool()) == [false, true, false, true]
	assert (s['priority'] or { json2.null }).as_array().map(it.str()) == ['m1', 'hub']
	macs := (s['macs'] or { json2.null }).as_array().map(it.as_map())
	assert macs.len == 1
	for key in ['name', 'label', 'is_hub', 'connected', 'away_since', 'paused', 'rank', 'places',
		'free_places', 'cores', 'load', 'mem_free_mb', 'mem_total_mb', 'pressure', 'thermal', 'fan',
		'gap_s', 'held', 'running', 'holding', 'serve'] {
		assert key in macs[0], 'macs.${key}'
	}
	assert macs[0].len == 21
	assert (macs[0]['label'] or { '' }).str() == 'hub', 'no label: the name'
	assert (macs[0]['name'] or { '' }).str() == 'hub' && (macs[0]['rank'] or { 0 }).int() == 1
	serve := (macs[0]['serve'] or { json2.null }).as_map()
	assert (serve['state'] or { '' }).str() == 'none'
	fails := (s['failures'] or { json2.null }).as_array().map(it.as_map())
	assert fails.len == 1 && (fails[0]['stage'] or { '' }).str() == 'after'
	assert (fails[0]['kind'] or { 'x' }).str() == '' && (fails[0]['id'] or { '' }).str() == 'after-x'
	hist := (s['history'] or { json2.null }).as_map()
	assert (hist['step_s'] or { 0 }).int() == 5 && 'run' in hist && 'macs' in hist
	// nothing of the configuration that is not for the page: no root, no command, no key
	for secret in [r.cfg.root, r.dir, 'sleep 0.05', 'echo a1', 'exit 3', wt_key.bytestr(),
		wt_key.hex()] {
		assert !body.contains(secret), 'the state shows "${secret}"'
	}
	r.finish()
}

// wt_type names the JSON type of v.
fn wt_type(v json2.Any) string {
	return match v {
		map[string]json2.Any { 'obj' }
		[]json2.Any { 'arr' }
		string { 'str' }
		bool { 'bool' }
		json2.Null { 'null' }
		else { 'num' }
	}
}

// ---- the controls ----

fn test_web_pause_holds_a_mac_and_resume_lets_it_work() {
	mut r := wt_rig('pause', [])!
	mut h := r.hub
	assert wt_wait(5, fn [mut h] () bool {
		return h.view().macs.len == 1
	})
	status, body := r.wt_do('/api/pause', '{"mac":"hub","paused":true}')
	assert status == 200 && body == '{"ok":true,"paused":true}', body
	h.mu.lock()
	assert h.balance_macs(false).len == 0, 'a paused Mac is still chosen'
	h.mu.unlock()
	h.add('nolist', ['p1', 'p2'])!
	time.sleep(1500 * time.millisecond) // one beat and more: a job would have been given
	v := h.view()
	assert v.left == 2 && v.done == 0, 'a paused Mac got a job'
	assert v.macs[0].held == 'paused'
	assert view_text(v, 200).contains('held: paused')
	st := wt_json(h.web_state_json())
	m := (st['macs'] or { json2.null }).as_array()[0].as_map()
	assert (m['paused'] or { false }).bool() && (m['held'] or { '' }).str() == 'paused'
	for bad in ['{"mac":"m9","paused":true}', '{"mac":"hub"}', '{"mac":"hub","paused":"yes"}',
		'{"mac":"hub","paused":true,"x":1}'] {
		code, _ := r.wt_do('/api/pause', bad)
		assert code == 400, bad
	}
	status2, body2 := r.wt_do('/api/pause', '{"mac":"hub","paused":false}')
	assert status2 == 200 && body2 == '{"ok":true,"paused":false}'
	assert wt_wait(10, fn [mut h] () bool {
		v2 := h.view()
		return v2.left == 0 && v2.done == 2
	}), 'the jobs did not run after the resume'
	r.finish()
}

fn test_web_priority_changes_the_order_and_a_restart_resets_it() {
	mut r := wt_rig('prio', ['m1'])!
	mut h := r.hub
	assert wt_wait(5, fn [mut h] () bool {
		return h.view().macs.len == 1
	})
	status, body := r.wt_do('/api/priority', '{"priority":["hub","m1"]}')
	assert status == 200 && body == '{"ok":true,"priority":["hub","m1"]}', body
	h.mu.lock()
	assert h.priority == ['hub', 'm1']
	assert balance_rank('hub', h.priority, jobs_hub_name) < balance_rank('m1', h.priority, jobs_hub_name)
	assert h.cfg.priority == ['m1'], 'the configuration is not changed'
	h.mu.unlock()
	h.pages.mu.lock()
	assert h.pages.priority == ['hub', 'm1']
	h.pages.mu.unlock()
	st := wt_json(h.web_state_json())
	assert (st['priority'] or { json2.null }).as_array().map(it.str()) == ['hub', 'm1']
	assert (st['priority_config'] or { json2.null }).as_array().map(it.str()) == ['m1']
	mut many := []string{}
	for i in 0 .. 33 {
		many << '"x${i}"'
	}
	for bad in ['{"priority":["m9"]}', '{"priority":["hub","hub"]}', '{"priority":"hub"}',
		'{"priority":[1]}', '{}', '{"priority":[${many.join(',')}]}'] {
		code, _ := r.wt_do('/api/priority', bad)
		assert code == 400, bad
	}
	h.mu.lock()
	assert h.priority == ['hub', 'm1'], 'a refused order changed it'
	h.mu.unlock()
	empty, ebody := r.wt_do('/api/priority', '{"priority":[]}')
	assert empty == 200 && ebody == '{"ok":true,"priority":[]}'
	r.wt_do('/api/priority', '{"priority":["hub"]}')
	// a restart of the hub returns to spokd.json
	r.hub.close()
	r.hub = hub_start(r.cfg, wt_key, r.dir + '/state')!
	h = r.hub
	h.mu.lock()
	assert h.priority == ['m1']
	h.mu.unlock()
	r.finish()
}

fn test_web_run_checks_its_body_and_adds_nothing_on_a_bad_id() {
	mut r := wt_rig('run', [])!
	mut h := r.hub
	for bad in ['{"kind":"jobs","ids":["ok","-bad"]}', '{"kind":"jobs","ids":["a b"]}',
		'{"kind":"jobs","ids":["${'x'.repeat(129)}"]}', '{"kind":"jobs","ids":"a"}',
		'{"kind":"jobs","ids":[1]}', '{"kind":"nope"}', '{"kind":"nolist"}',
		'{"kind":"nolist","ids":[]}', '{"ids":["a"]}', '{"kind":"jobs","first":"yes"}',
		'{"kind":"jobs","run":"rm -rf /"}'] {
		code, body := r.wt_do('/api/run', bad)
		assert code == 400, '${bad}: ${body}'
	}
	code, body := r.wt_do('/api/run', '{"kind":"nope"}')
	assert code == 400 && body.contains('known: bad, jobs, nolist, slow'), body
	h.mu.lock()
	assert h.jobs.all.len == 0, 'a refused run added jobs'
	h.mu.unlock()
	mut ids := []string{}
	for i in 0 .. 1001 {
		ids << '"i${i}"'
	}
	big, _ := r.wt_do('/api/run', '{"kind":"nolist","ids":[${ids.join(',')}]}')
	assert big in [400, 413]
	r.finish()
}

fn test_web_a_slow_action_answers_202_and_a_second_one_409() {
	mut r := wt_rig('slow', [])!
	status, body := r.wt_do('/api/run', '{"kind":"slow"}')
	assert status == 202 && body == '{"ok":true,"seq":1}', body
	again, abody := r.wt_do('/api/run', '{"kind":"jobs","ids":["x1"]}')
	assert again == 409 && abody.contains('another action is running'), abody
	retry, _ := r.wt_do('/api/retry', '{}')
	assert retry in [400, 409] // nothing failed yet, or the run is still going
	stop, _ := r.wt_do('/api/stop', '{}')
	assert stop == 200, 'stop must not wait for a slow action'
	state, msg := r.wt_action(1)
	assert state == 'ok' && msg == '1 jobs added', msg
	r.finish()
}

fn test_web_retry_adds_the_failed_jobs_again() {
	mut r := wt_rig('retry', [])!
	mut h := r.hub
	status, _ := r.wt_do('/api/run', '{"kind":"bad","ids":["b1","b2"],"first":true}')
	assert status == 202
	state, _ := r.wt_action(1)
	assert state == 'ok'
	assert wt_wait(10, fn [mut h] () bool {
		v := h.view()
		return v.left == 0 && v.failed == 2
	}), 'the jobs did not fail'
	st := wt_json(h.web_state_json())
	fails := (st['failures'] or { json2.null }).as_array().map(it.as_map())
	assert fails.len == 2 && (fails[0]['stage'] or { '' }).str() == 'job'
	assert (fails[0]['kind'] or { '' }).str() == 'bad' && (fails[0]['mac'] or { '' }).str() == 'hub'
	bad, bbody := r.wt_do('/api/retry', '{"ids":["zz"]}')
	assert bad == 400 && bbody.contains('did not fail'), bbody
	all, _ := r.wt_do('/api/retry', '{}')
	assert all == 202
	s2, m2 := r.wt_action(2)
	assert s2 == 'ok' && m2 == '2 jobs added', m2
	assert wt_wait(10, fn [mut h] () bool {
		v := h.view()
		return v.left == 0 && v.failed == 2
	})
	one, _ := r.wt_do('/api/retry', '{"ids":["b2"]}')
	assert one == 202
	s3, m3 := r.wt_action(3)
	assert s3 == 'ok' && m3 == '1 jobs added', m3
	assert wt_wait(10, fn [mut h] () bool {
		return h.view().left == 0
	})
	r.finish()
}

fn test_web_stop_and_a_closing_hub() {
	mut r := wt_rig('stop', [])!
	bad, body := r.wt_do('/api/stop', '{"x":1}')
	assert bad == 400 && body.contains('unknown field \\"x\\"'), body
	ok, obody := r.wt_do('/api/stop', '{}')
	assert ok == 200 && obody == '{"ok":true}'
	r.hub.mu.lock()
	assert r.hub.memo.paused
	r.hub.mu.unlock()
	mut h := r.hub
	h.close()
	closing, _ := r.wt_do('/api/stop', '{}')
	assert closing == 503
	r.finish()
}

fn test_web_new_files_jobs_and_runtimes() {
	mut r := wt_rig('jobs', [])!
	p := r.port
	for path, ctype in {
		'/jobs':     'text/html; charset=utf-8'
		'/jobs.js':  'text/javascript; charset=utf-8'
		'/down.js':  'text/javascript; charset=utf-8'
		'/down.css': 'text/css; charset=utf-8'
		'/dist.js':  'text/javascript; charset=utf-8'
	} {
		status, head, _ := wt_raw(p, wt_get(p, path))!
		assert status == 200, path
		assert head.contains('\r\nContent-Type: ${ctype}\r\n'), path
		assert head.contains("\r\nContent-Security-Policy: default-src 'none'"), path
	}
	_, _, empty := wt_raw(p, wt_get(p, '/api/runtimes?kind=jobs'))!
	assert empty.contains('"kind":"jobs","n":0,"samples":[],"last":null'), empty
	r.hub.run_kind('jobs', [])!
	mut h := r.hub
	assert wt_wait(10, fn [mut h] () bool {
		return h.web_runtimes('').body.contains('"n":2')
	})
	status, _, body := wt_raw(p, wt_get(p, '/api/jobs?state=done&limit=1&offset=1'))!
	assert status == 200
	m := wt_json(body)
	assert m['total']!.int() == 2 && m['offset']!.int() == 1
	list := m['jobs']!.as_array()
	assert list.len == 1
	job := list[0].as_map()
	assert job.keys() == ['id', 'kind', 'mac', 'label', 'seconds', 'finished', 'why', 'log']
	assert job['mac']!.str() == 'hub' && job['seconds']!.f64() > 0 && job['finished']!.f64() > 0
	assert job['log']!.bool()
	_, _, one := wt_raw(p, wt_get(p, '/api/jobs?q=A2'))!
	assert wt_json(one)['total']!.int() == 1, one
	_, _, rt := wt_raw(p, wt_get(p, '/api/runtimes?kind=jobs&mac=hub'))!
	v := wt_json(rt)
	assert v['n']!.int() == 2 && v['samples']!.as_array().len == 2
	assert v['last']!.as_map()['mac']!.str() == 'hub'
	assert 'bad' in v['kinds']!.as_array().map(it.str())
	_, _, nobody := wt_raw(p, wt_get(p, '/api/runtimes?kind=jobs&mac=zz'))!
	assert nobody.contains('"n":0'), nobody
	for path in ['/api/jobs?state=x', '/api/jobs?limit=0', '/api/jobs?limit=501', '/api/jobs?z=1',
		'/api/runtimes?z=1'] {
		code, _, _ := wt_raw(p, wt_get(p, path))!
		assert code == 400, path
	}
	r.finish()
}
