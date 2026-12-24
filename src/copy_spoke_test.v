// copy_spoke_test.v: tests of the spoke half of copy.v (PLAN-CANDLES.md T5). HOME is a temporary folder, so ~/.spokd of the user
// is never touched. Candlesourcd is a fake: a shell script that only sleeps (or records its environment), and the HTTP answers
// (health, probe) come from CopyLocal.get, a function the tests set. One test runs the hub half too, on free ports of 127.0.0.1.
module main

import net
import os
import time
import x.json2

const cs_key = 'copy-spoke-test-key-0123456789ab'.bytes()

// The fake Candlesourcd: started as `./bin/candlesourcd --config <dir>/config.toml serve`, it only waits.
const cs_sleeper = '#!/bin/sh\nexec /bin/sleep 60\n'

// CsFake is what the fake copy answers: health always ok, the probe `probe` with source `source`.
@[heap]
struct CsFake {
mut:
	probe  int    = 200
	source string = 'binance'
}

// cs_get answers as the fake copy f does now.
fn cs_get(f &CsFake) CopyGet {
	return fn [f] (port int, path string) !(int, string) {
		if path == '/v1/health' {
			return 200, '{"status":"ok","integrity":{"status":"ok"}}'
		}
		assert path.starts_with('/v1/candles?symbol=BINANCE%3ABTCUSDT&timeframe=1Min&from=3600&to=7200&limit=1'), path
		return f.probe, '{"source":"${f.source}","state":"ready","candles":[]}'
	}
}

// cs_home makes a temporary HOME for one test; the caller puts the old one back with cs_done.
fn cs_home(name string) !(string, string) {
	dir := os.real_path(os.temp_dir()) + '/spokd-cs-${name}-${os.getpid()}'
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir)!
	old := os.home_dir()
	os.setenv('HOME', dir, true)
	return dir, old
}

fn cs_done(dir string, old string) {
	os.setenv('HOME', old, true)
	os.rmdir_all(dir) or {}
}

// cs_snap writes snapshot `id` into `folder`/<id>/ as the snapshot script does (a real SQLite database with its schema
// version, a program, a config, a manifest with the right sha) and returns the text of the manifest.
fn cs_snap(folder string, id string, program string) !string {
	d := os.join_path(folder, id)
	os.rmdir_all(d) or {}
	os.mkdir_all(d + '/bin')!
	os.mkdir_all(d + '/data')!
	copy_run(copy_sqlite, [d + '/data/candlesourcd.db',
		'CREATE TABLE schema_version(version INTEGER); INSERT INTO schema_version VALUES(3);'])!
	os.write_file(d + '/bin/candlesourcd', program)!
	os.chmod(d + '/bin/candlesourcd', 0o755)!
	os.write_file(d + '/config.toml', 'data_dir = "data"\nport = 18124\nextra_ports = []\nreaders = 8\n\n[binance]\nenabled = false\n')!
	os.write_file(d + '/data/us_sessions.json', '{}')!
	man := '{"id":"${id}","db_sha256":"${files_sha256(d + '/data/candlesourcd.db')!}","db_bytes":1,' +
		'"binary_sha256":"${files_sha256(d + '/bin/candlesourcd')!}","schema_version":3,"cut":10000,"settle_s":3600,' +
		'"settled_until":6400,"series":{"BINANCE:BTCUSDT":{"source":"binance","first_ts":60,"last_ts":7200,"count":3}},"days":{}}'
	os.write_file(d + '/manifest.json', man)!
	return man
}

// cs_local is a CopyLocal of spoke m2 answering as f, its usual port a free one (never 18124 of a real copy).
fn cs_local(f &CsFake) !&CopyLocal {
	mut c := copy_local_new('m2', os.join_path(os.home_dir(), '.spokd', 'logs', 'm2'))
	c.get = cs_get(f)
	c.port = copy_free_port()!
	c.mode = 'shadow'
	c.max_mb = 16
	return c
}

// cs_offer puts snapshot `id` in incoming/ and offers it, as a finished transfer does.
fn cs_offer(mut c CopyLocal, id string, program string) ! {
	incoming := os.join_path(c.base, 'incoming')
	man := cs_snap(incoming, id, program)!
	c.offer(id, man, files_list(incoming, [id])!)!
}

// cs_wait polls `ok` every 50 ms for at most `s` seconds.
fn cs_wait(s f64, ok fn () bool) bool {
	end := place_now() + s
	for place_now() < end {
		if ok() {
			return true
		}
		time.sleep(50 * time.millisecond)
	}
	return ok()
}

fn test_copy_config_sets_the_port_and_refuses_other_ports() {
	good := 'data_dir = "data"\nport = 18124\nextra_ports = []\n\n[alpaca_iex]\nport = 1\n'
	assert copy_config(good, 0)! == good
	assert copy_config(good, 40001)! == good.replace('port = 18124', 'port = 40001'), 'only the top-level port'
	for bad in ['port = 1\nextra_ports = [8103]\n', 'port = 1\n', 'extra_ports = []\n',
		'port = 1\nport = 2\nextra_ports = []\n'] {
		if got := copy_config(bad, 0) {
			assert false, 'accepted ${bad}: ${got}'
		}
	}
}

fn test_copy_paths_keep_the_snapshot_only() {
	id := 'abcd000011112222'
	mut needs := [FileRef{'snap/${id}', '', 0, 0o755}]
	for f in copy_must {
		needs << FileRef{'snap/${id}/${f}', 'a'.repeat(64), 1, 0o644}
	}
	refs := copy_paths(CopySpec{ id: id, needs: needs })!
	assert refs.map(it.path) == [id, '${id}/manifest.json', '${id}/config.toml',
		'${id}/bin/candlesourcd', '${id}/data/candlesourcd.db']
	for bad in [
		FileRef{'snap/other/x', 'a'.repeat(64), 1, 0},
		FileRef{'snap/${id}/.env', 'a'.repeat(64), 1, 0},
		FileRef{'snap/${id}/data/../../x', 'a'.repeat(64), 1, 0},
		FileRef{'latest', 'a'.repeat(64), 1, 0},
	] {
		mut more := needs.clone()
		more << bad
		if _ := copy_paths(CopySpec{ id: id, needs: more }) {
			assert false, 'accepted ${bad.path}'
		}
	}
	if _ := copy_paths(CopySpec{ id: id, needs: needs[..3].clone() }) {
		assert false, 'accepted a snapshot without its database'
	}
	if _ := copy_paths(CopySpec{ id: '../x', needs: needs }) {
		assert false, 'accepted a bad id'
	}
}

// test_copy_environment_is_only_the_whitelist: the copy sees HOME and the four values of copy_env, nothing of spokd's own
// environment (the shell of the fake adds its own PWD, SHLVL and _).
fn test_copy_environment_is_only_the_whitelist() {
	dir, old := cs_home('env')!
	os.setenv('SPOKD_CS_SECRET', 'must-not-leak', true)
	defer {
		os.unsetenv('SPOKD_CS_SECRET')
		cs_done(dir, old)
	}
	f := &CsFake{}
	mut c := cs_local(f)!
	run := os.join_path(c.base, 'run')
	cs_snap(run, 'e0', '#!/bin/sh\nd=$(/usr/bin/dirname "$2")\n/usr/bin/env > "$d/env.txt"\necho "$@" > "$d/args.txt"\nexec /bin/sleep 60\n')!
	mut inst := CopyInst{
		id:  'e0'
		dir: os.join_path(run, 'e0')
	}
	c.start(mut inst)!
	defer {
		mut p := inst.proc
		p.stop()
	}
	env_file := os.join_path(inst.dir, 'env.txt')
	assert cs_wait(5, fn [env_file] () bool {
		return (os.read_file(env_file) or { '' }).contains('CANDLESOURCD_SERVE_STORED')
	})
	lines := os.read_lines(env_file)!.filter(it != '')
	mut keys := lines.map(it.all_before('='))
	keys.sort()
	for want in copy_env {
		assert want in lines, '${want} not in ${lines}'
	}
	assert 'HOME=${dir}' in lines
	extra := keys.filter(it !in ['HOME', 'PATH', 'CANDLESOURCD_OFFLINE', 'CANDLESOURCD_SIP',
		'CANDLESOURCD_SERVE_STORED', 'PWD', 'SHLVL', '_', 'OLDPWD'])
	assert extra.len == 0, 'inherited: ${extra}'
	assert !lines.any(it.contains('must-not-leak'))
	assert os.read_file(os.join_path(inst.dir, 'args.txt'))!.trim_space() == '--config ${inst.dir}/config.toml serve'
}

// test_copy_swap_keeps_the_old_until_the_new_probe_passes: a new snapshot whose probe answers 409 is never made active, the old
// copy keeps running and answering; once its probe passes, the new one is active and the old is stopped and deleted.
fn test_copy_swap_keeps_the_old_until_the_new_probe_passes() {
	dir, old := cs_home('swap')!
	defer {
		cs_done(dir, old)
	}
	mut f := &CsFake{}
	mut c := cs_local(f)!
	usual := c.port
	cs_offer(mut c, '1111000011112222', cs_sleeper)!
	c.tend()
	a := c.active() or { panic('the first copy is not active') }
	assert a.id == '1111000011112222' && a.port == usual && a.mode == 'shadow' && a.max_body_mb == 16
	first := c.act.proc
	// a Candlesourcd without serve-stored: never active, the old one stays
	f.probe = 409
	cs_offer(mut c, '3333000011112222', cs_sleeper)!
	c.tend()
	still := c.active() or { panic('no active copy after a refused swap') }
	assert still.id == '1111000011112222' && still.port == usual
	assert !serve_ended(first) && first.group_alive(), 'the old copy keeps running'
	assert !os.exists(os.join_path(c.base, 'run', '3333000011112222')), 'the refused one is deleted'
	assert c.failed_recently('3333000011112222')
	assert c.ready == ''
	// a wrong source in the probe: refused too
	f.probe = 200
	f.source = 'iex'
	c.failed.clear()
	cs_offer(mut c, '3333000011112222', cs_sleeper)!
	c.tend()
	assert (c.active() or { panic('none') }).id == '1111000011112222'
	// now it passes: it becomes active on another port, the old one is stopped and its folders deleted
	f.source = 'binance'
	c.failed.clear()
	cs_offer(mut c, '3333000011112222', cs_sleeper)!
	c.tend()
	b := c.active() or { panic('the second copy is not active') }
	assert b.id == '3333000011112222' && b.port != usual
	assert !first.group_alive(), 'the old copy is stopped'
	for sub in ['run', 'incoming'] {
		assert !os.exists(os.join_path(c.base, sub, '1111000011112222')), '${sub} of the old one'
		assert os.exists(os.join_path(c.base, sub, '3333000011112222')), '${sub} of the new one'
	}
	// the received database is not the file the copy writes in (an APFS clone)
	assert os.read_file(os.join_path(c.base, 'run', '3333000011112222', 'config.toml'))!.contains('port = ${b.port}')
	assert os.read_file(os.join_path(c.base, 'incoming', '3333000011112222', 'config.toml'))!.contains('port = 18124')
	second := c.act.proc
	c.finish()
	assert !second.group_alive(), 'stopped with spokd'
}

// test_copy_a_bad_sha_never_activates: a database whose sha is not the manifest's, or a piece with the wrong content, is
// refused; nothing is offered to the keeper.
fn test_copy_a_bad_sha_never_activates() {
	dir, old := cs_home('sha')!
	defer {
		cs_done(dir, old)
	}
	f := &CsFake{}
	mut c := cs_local(f)!
	incoming := os.join_path(c.base, 'incoming')
	id := '4444000011112222'
	man := cs_snap(incoming, id, cs_sleeper)!
	os.write_file(os.join_path(incoming, id, 'data', 'candlesourcd.db'), 'changed')!
	c.offer(id, man, files_list(incoming, [id])!) or { assert err.msg().contains('sha') }
	assert c.ready == ''
	// a schema version that is not the manifest's
	id2 := '5555000011112222'
	man2 := cs_snap(incoming, id2, cs_sleeper)!.replace('"schema_version":3', '"schema_version":4')
	c.offer(id2, man2, files_list(incoming, [id2])!) or { assert err.msg().contains('schema') }
	assert c.ready == ''
	// a piece whose content is not its sha: not installed
	part := os.join_path(c.base, 'part')
	os.mkdir_all(part)!
	ref := FileRef{'6666000011112222/data/candlesourcd.db', files_sha256(os.join_path(incoming, id2, 'manifest.json'))!, 3, 0o644}
	mut r := CopyRecv{
		part:   part
		id:     '6666000011112222'
		coming: [ref]
	}
	r.open['snap/${ref.path}'] = ref
	r.got['snap/${ref.path}'] = 0
	c.recv_piece(mut r, Msg{
		ev:   'piece'
		body: json2.encode(PlacePiece{'snap/${ref.path}', 0})
		data: 'abc'.bytes()
	}) or { assert err.msg().contains('wrong content') }
	assert !os.exists(os.join_path(incoming, ref.path))
	c.tend()
	assert cs_none(mut c)
}

// test_copy_restarts_after_it_ends: a copy that ends is not asked (active is none), and is started again after 5 s.
fn test_copy_restarts_after_it_ends() {
	dir, old := cs_home('restart')!
	defer {
		cs_done(dir, old)
	}
	f := &CsFake{}
	mut c := cs_local(f)!
	cs_offer(mut c, '7777000011112222', '#!/bin/sh\n/bin/sleep 1\nexit 7\n')!
	c.tend()
	assert (c.active() or { panic('not active') }).id == '7777000011112222'
	assert cs_wait(5, fn [mut c] () bool {
		c.tend()
		return cs_none(mut c)
	}), 'an ended copy is not asked'
	assert cs_wait(copy_restart_s + 3, fn [mut c] () bool {
		c.tend()
		return !cs_none(mut c)
	}), 'started again'
	c.finish()
}

// test_copy_http_get reads the status and the body of a plain HTTP answer.
fn test_copy_http_get() {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := int(l.addr()!.port()!)
	t := spawn fn (mut l net.TcpListener) {
		mut c := l.accept() or { return }
		mut buf := []u8{len: 4096}
		c.read(mut buf) or {}
		c.write_string('HTTP/1.1 409 Conflict\r\nContent-Length: 20\r\nConnection: close\r\n\r\n{"error":"source_off"}') or {}
		c.close() or {}
	}(mut l)
	code, body := copy_http_get(port, '/v1/candles?symbol=X')!
	t.wait()
	l.close()!
	assert code == 409
	assert body == '{"error":"source_off"}'
	if _, _ := copy_http_get(port, '/v1/health') {
		assert false, 'an answer from a closed port'
	}
}

// test_copy_end_to_end_with_the_hub: the hub lists m2 (spoke_cfg gives it the port, m3 and the hub get none), sends the
// snapshot; the spoke asks for every file, checks it, and the keeper makes it the active copy.
fn test_copy_end_to_end_with_the_hub() {
	dir, old := cs_home('hub')!
	defer {
		cs_done(dir, old)
	}
	root := dir + '/ch'
	os.mkdir_all(dir + '/app')!
	id := '8888000011112222'
	cs_snap(root + '/snap', id, cs_sleeper)!
	os.write_file(root + '/latest', id + '\n')!
	mut h := hub_start(Config{
		root:         dir + '/app'
		places:       {
			'hub': 0
		}
		candles_copy: CandlesCopy{
			build:       'true'
			root:        root
			macs:        ['m2']
			port:        18124
			settle_s:    3600
			at:          '05:15'
			mode:        'local'
			max_body_mb: 16
		}
	}, cs_key, dir + '/state')!
	defer {
		h.close()
	}
	got := h.spoke_cfg(PlaceHello{ name: 'm2', cores: 1 }, false)
	assert got.copy_port == 18124 && got.copy_mode == 'local' && got.copy_max_body_mb == 16
	assert h.spoke_cfg(PlaceHello{ name: 'm3', cores: 1 }, false).copy_port == 0
	assert h.spoke_cfg(PlaceHello{ name: 'hub', cores: 1 }, true).copy_port == 0
	mut live := link_dial('127.0.0.1:${h.port}', cs_key)!
	live.emit(Msg{ ev: 'hello', body: json2.encode(PlaceHello{ use: 'live', name: 'm2', cores: 1 }) })!
	mut l := link_dial('127.0.0.1:${h.port}', cs_key)!
	l.emit(Msg{ ev: 'hello', body: json2.encode(PlaceHello{ use: 'copy', name: 'm2', cores: 1 }) })!
	f := &CsFake{}
	mut c := cs_local(f)!
	c.mode = 'local'
	sess := spawn fn (mut c CopyLocal, mut l Link) {
		c.session(mut l)
	}(mut c, mut l)
	assert cs_wait(10, fn [mut c, id] () bool {
		c.mu.lock()
		defer {
			c.mu.unlock()
		}
		return c.ready == id
	}), 'received and checked'
	for p in ['manifest.json', 'config.toml', 'bin/candlesourcd', 'data/candlesourcd.db',
		'data/us_sessions.json'] {
		assert files_sha256('${c.base}/incoming/${id}/${p}')! == files_sha256('${root}/snap/${id}/${p}')!, p
	}
	assert os.is_executable('${c.base}/incoming/${id}/bin/candlesourcd')
	c.tend()
	a := c.active() or { panic('not active') }
	assert a.id == id && a.mode == 'local'
	assert a.manifest == os.read_file('${root}/snap/${id}/manifest.json')!
	l.close()
	sess.wait()
	live.close()
	c.finish()
}

// cs_none: whether the router would get no copy now.
fn cs_none(mut c CopyLocal) bool {
	c.active() or { return true }
	return false
}
