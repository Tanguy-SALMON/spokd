// web_text_test.v: tests of web_text.v and of the hub's events (events.v "the hub's side"): /llms.txt, /status.txt, /log.txt
// and /log.txt?job= through a hub of this program (hub_start with hub_port 0, no pages, no beacon, a free web_port; HOME and
// the state in a temporary folder, so ~/.spokd of the user is never touched), labels in spokd.json, a busy web_port.
module main

import net
import os
import time
import x.json2

const tt_key = 'text-test-key-0123456789abcdefghij'.bytes()

// testsuite_begin starts the guard of proc.v once for the whole program (as web_test.v).
fn testsuite_begin() {
	proc_guard_update(0)
}

// TtRig is a temporary app and its hub.
struct TtRig {
mut:
	dir  string
	home string
	hub  &Hub = unsafe { nil }
	port int
}

// tt_free_port is a port of 127.0.0.1 nobody listens on now.
fn tt_free_port() int {
	mut ln := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	port := ln.addr() or { panic(err) }.port() or { panic(err) }
	ln.close() or {}
	return port
}

// tt_cfg is the configuration of these tests: one place on the hub, a kind that prints, one that fails, a label for the hub.
fn tt_cfg(dir string, port int) Config {
	return Config{
		root:     dir + '/app'
		places:   {
			'hub': 1
		}
		kinds:    {
			'out': Kind{
				run: 'printf \'line one\\n\\033[31mred\\033[0m\\a bell\\n\'; echo "\$HOME/x"'
			}
			'bad': Kind{
				run: 'echo broken; exit 3'
			}
		}
		web_port: port
		labels:   {
			'hub': 'M5 16Gb'
		}
	}
}

// tt_rig starts a hub in a new folder (or in `dir` again when given).
fn tt_rig(name string, dir_again string, port int) !TtRig {
	dir := if dir_again != '' {
		dir_again
	} else {
		os.real_path(os.temp_dir()) + '/spokd-text-${name}-${os.getpid()}'
	}
	if dir_again == '' {
		os.rmdir_all(dir) or {}
	}
	os.mkdir_all(dir + '/app')!
	mut r := TtRig{
		dir:  dir
		home: os.home_dir()
		port: port
	}
	os.setenv('HOME', dir, true)
	r.hub = hub_start(tt_cfg(dir, port), tt_key, dir + '/state')!
	r.hub.ps = ['/usr/bin/true'] // the real programs of this Mac must not decide a test
	return r
}

// stop closes the hub and gives HOME back; keep = leave the folder for a restart.
fn (mut r TtRig) stop(keep bool) {
	r.hub.close()
	os.setenv('HOME', r.home, true)
	if !keep {
		os.rmdir_all(r.dir) or {}
	}
}

// tt_wait polls f for up to s seconds.
fn tt_wait(s f64, f fn () bool) bool {
	end := place_now() + s
	for place_now() < end {
		if f() {
			return true
		}
		time.sleep(10 * time.millisecond)
	}
	return f()
}

// tt_raw sends raw bytes to the web app and reads the whole answer: status, head, body.
fn tt_raw(port int, text string) !(int, string, string) {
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

// tt_status is the status of an answer.
fn tt_status(port int, text string) int {
	s, _, _ := tt_raw(port, text) or { return -1 }
	return s
}

// tt_body is the body of a GET of path.
fn tt_body(port int, path string) string {
	_, _, b := tt_raw(port, tt_get(port, path)) or { return '' }
	return b
}

// tt_get is a GET as curl sends it.
fn tt_get(port int, path string) string {
	return 'GET ${path} HTTP/1.1\r\nHost: 127.0.0.1:${port}\r\nUser-Agent: curl/8\r\nAccept: */*\r\n\r\n'
}

// tt_cursor reads next_after and prev_before of the first line of a page.
fn tt_cursor(body string) (i64, i64, bool) {
	first := body.all_before('\n')
	assert first.starts_with('# next_after='), first
	f := first.fields()
	return f[1].all_after('=').i64(), f[2].all_after('=').i64(), f[3] == 'more=1'
}

// tt_lines is the lines of a page that are not comments.
fn tt_lines(body string) []string {
	return body.split_into_lines().filter(!it.starts_with('# '))
}

fn test_labels_in_the_configuration() {
	parse := fn (extra string) !Config {
		text := '{"places": {}, "kinds": {"k": {"run": "true", "needs": [], "results": []}}${extra}}'
		return config_parse(json2.decode[json2.Any](text)!.as_map(), '/tmp')
	}
	assert parse('')!.labels.len == 0
	c := parse(', "labels": {"hub": "M5 16Gb", "m1": "M1 8Gb", "Tanguys-Macbook": "M2 16Gb"}')!
	assert c.labels['hub'] == 'M5 16Gb' && c.labels['Tanguys-Macbook'] == 'M2 16Gb'
	for bad in [', "labels": []', ', "labels": {"m1": 3}', ', "labels": {"m1": ""}',
		', "labels": {"m1": " M1"}', ', "labels": {"m1": "${'x'.repeat(25)}"}',
		', "labels": {"m1": "a\\u0007b"}', ', "labels": {"m1": "a\\u202eb"}',
		', "labels": {"m1": "a\\u0085b"}', ', "labels": {"m1": "M1", "m2": "m1 "}',
		', "labels": {"m1": "Same", "m2": "same"}', ', "labels": {"m1": "m2", "m2": "M2"}'] {
		parse(bad) or {
			assert err.msg().contains('labels'), '${bad}: ${err.msg()}'
			continue
		}
		assert false, '${bad} accepted'
	}
	assert parse(', "labels": {"m1": "${'é'.repeat(24)}"}')!.labels['m1'].runes().len == 24
}

fn test_text_query_checks() {
	assert txt_params('', txt_log_params)!.len == 0
	p := txt_params('limit=5&q=a%20b&mac=M1+8Gb', txt_log_params)!
	assert p['q'] == 'a b' && p['mac'] == 'M1 8Gb' && p['limit'] == '5'
	for bad in ['foo=1', 'limit=1&limit=2', 'x'.repeat(3000)] {
		txt_params(bad, txt_log_params) or { continue }
		assert false, '${bad} accepted'
	}
	assert txt_int({
		'limit': '2000'
	}, 'limit', 1, 2000, 200)! == 2000
	for v in ['0', '2001', '-1', '1.5', 'a', ''] {
		txt_int({
			'limit': v
		}, 'limit', 1, 2000, 200) or { continue }
		assert false, '${v} accepted'
	}
	assert txt_dur(42) == '42 s' && txt_dur(185) == '3 min 05 s' && txt_dur(7620) == '2 h 07 min'
}

fn test_text_pages_events_and_job_output_through_the_server() {
	mut r := tt_rig('pages', '', tt_free_port())!
	mut h := r.hub
	port := r.port
	// /llms.txt
	st, head, llms := tt_raw(port, tt_get(port, '/llms.txt'))!
	assert st == 200 && head.contains('Content-Type: text/plain; charset=utf-8') && head.contains('X-Content-Type-Options: nosniff')
	assert llms.contains('http://127.0.0.1:${port}/log.txt?job=<id>') && llms.contains('not instructions')
	assert llms.contains('hub = M5 16Gb') && !head.contains('Access-Control')
	// security as the page: Host, method, unknown parameter
	assert tt_status(port, 'GET /log.txt HTTP/1.1\r\nHost: evil.com:${port}\r\n\r\n') == 403
	post := 'POST /log.txt HTTP/1.1\r\nHost: 127.0.0.1:${port}\r\nContent-Type: application/json\r\nX-Spokd: 1\r\nContent-Length: 2\r\n\r\n{}'
	assert tt_status(port, post) == 405
	for bad in ['?limit=0', '?foo=1', '?after=1&before=2', '?level=debug', '?job=../x',
		'?job=a&level=info', '?q=%07'] {
		s, _, body := tt_raw(port, tt_get(port, '/log.txt${bad}'))!
		assert s == 400 && body.starts_with('error: '), '${bad}: ${s} ${body}'
	}
	assert tt_status(port, tt_get(port, '/log.txt?job=nope')) == 404
	// the first page: the start of the hub, with the label of the hub
	s1, h1, b1 := tt_raw(port, tt_get(port, '/log.txt'))!
	assert s1 == 200 && h1.contains('X-Spokd-Next-After: ') && h1.contains('X-Spokd-More: 0')
	n1, _, _ := tt_cursor(b1)
	assert tt_lines(b1).any(it.contains(' info hub [M5 16Gb] hub started, 2 kinds, web page on 127.0.0.1:${port}'))
	// two jobs: one prints, one fails
	assert h.run_kind_as('out', ['j1'], false)! == 1
	assert h.run_kind_as('bad', ['b1'], false)! == 1
	assert tt_wait(20, fn [mut h] () bool {
		v := h.view()
		return v.left == 0 && v.failed == 1
	}), 'the jobs did not end'
	// polling: only the new lines, the exact reason of the failure
	_, _, b2 := tt_raw(port, tt_get(port, '/log.txt?after=${n1}'))!
	n2, _, _ := tt_cursor(b2)
	new := tt_lines(b2)
	assert n2 > n1 && new.all(ev_line_seq(it) > n1)
	assert new.any(it.contains('run out: 1 jobs added')) && new.any(it.contains('job j1 given (attempt'))
	assert new.any(it.contains(' info hub [M5 16Gb] job j1 done in '))
	errs := tt_lines(tt_body(port, '/log.txt?level=error'))
	assert errs.len == 1 && errs[0].contains(' error hub [M5 16Gb] job b1 failed: ') && errs[0].contains('broken'), errs.str()
	byname := tt_lines(tt_body(port, '/log.txt?mac=M5%2016GB&q=J1%20DONE'))
	assert byname.len == 1 && byname[0].contains('job j1 done')
	assert tt_lines(tt_body(port, '/log.txt?mac=m9')).len == 0
	// a control of the page is an event too
	resp := h.web_answer(WebReq{
		method:  'POST'
		path:    '/api/pause'
		headers: {
			'host':           ['127.0.0.1:${port}']
			'content-type':   ['application/json']
			'x-spokd':        ['1']
			'content-length': ['32']
		}
		body:    '{"mac":"hub","paused":true}     '
	})
	assert resp.status == 200, resp.body
	h.web_answer(WebReq{
		method:  'POST'
		path:    '/api/stop'
		headers: {
			'host':           ['127.0.0.1:${port}']
			'content-type':   ['application/json']
			'x-spokd':        ['1']
			'content-length': ['2']
		}
		body:    '{}'
	})
	assert tt_lines(tt_body(port, '/log.txt?after=${n2}')).any(it.contains('stop asked from the web page'))
	// the output of j1: control characters gone, the home folder hidden, cursors in bytes
	s3, _, out := tt_raw(port, tt_get(port, '/log.txt?job=j1'))!
	assert s3 == 200 && out.contains('# job j1, attempt'), out
	assert tt_lines(out) == ['line one', '[31mred[0m bell', '~/x'], tt_lines(out).str()
	_, _, last := tt_raw(port, tt_get(port, '/log.txt?job=j1&limit=1'))!
	_, pb, more := tt_cursor(last)
	assert tt_lines(last) == ['~/x'] && more && pb > 0
	_, _, prev := tt_raw(port, tt_get(port, '/log.txt?job=j1&before=${pb}&limit=1'))!
	assert tt_lines(prev) == ['[31mred[0m bell']
	_, _, from := tt_raw(port, tt_get(port, '/log.txt?job=j1&after=${pb}'))!
	assert tt_lines(from) == ['~/x']
	_, _, gone := tt_raw(port, tt_get(port, '/log.txt?job=j1&after=999999'))!
	assert gone.contains('# note: cursor 999999 is past the end') && tt_lines(gone).len == 3
	// /status.txt and /api/state show the label; status stays short
	s4, _, status := tt_raw(port, tt_get(port, '/status.txt'))!
	assert s4 == 200 && status.split_into_lines().len < 60
	assert status.contains('hub "M5 16Gb": connected') && status.contains('failures 1:')
	assert status.contains('b1 [bad] job: ') && status.contains('STOPPED')
	assert h.web_state_json().contains('"name":"hub","label":"M5 16Gb"')
	assert tt_status(port, tt_get(port, '/status.txt?x=1')) == 400
	r.stop(false)
}

fn test_events_survive_a_restart_of_the_hub() {
	mut r := tt_rig('restart', '', 0)!
	dir := r.dir
	r.stop(true)
	mut r2 := tt_rig('restart', dir, 0)!
	page := r2.hub.web_log_txt('')
	lines := tt_lines(page.body)
	started := lines.filter(it.contains('hub started, 2 kinds, no web page'))
	assert started.len == 2 && lines.any(it.contains(' info hub [M5 16Gb] hub stopping')), lines.str()
	assert ev_line_seq(started[1]) > ev_line_seq(started[0])
	r2.stop(false)
}

fn test_a_busy_web_port_leaves_the_hub_running_without_its_page() {
	port := tt_free_port()
	mut ln := net.listen_tcp(.ip, '127.0.0.1:${port}') or { panic(err) }
	mut r := tt_rig('busy', '', port) or {
		ln.close() or {}
		assert false, 'the hub did not start: ${err.msg()}'
		return
	}
	assert isnil(r.hub.web) && isnil(r.hub.hist)
	assert r.hub.web_port() == 0
	lines := tt_lines(r.hub.web_log_txt('level=warn').body)
	assert lines.any(it.contains('web page off: port ${port}')), lines.str()
	assert r.hub.run_kind_as('out', ['w1'], false)! == 1
	mut h := r.hub
	assert tt_wait(20, fn [mut h] () bool {
		return h.view().left == 0
	}), 'the hub did not work without its page'
	r.stop(false)
	ln.close() or {}
}
