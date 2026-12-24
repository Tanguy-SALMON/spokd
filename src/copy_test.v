// copy_test.v: tests of the hub half of copy.v. A hub runs in this program on free ports of 127.0.0.1, with a temporary app
// folder and a temporary root of snapshots made by the test (or by a small shell `build`); the spokes are Links opened by the test.
// HOME is a temporary folder, so ~/.spokd of the user is never touched; no Candlesourcd, no real snapshot.
module main

import os
import time
import x.json2

const copy_test_key = 'copy-test-key-0123456789abcdef!!'.bytes()

// CtRig is a temporary app, its root of snapshots and its hub.
struct CtRig {
mut:
	dir  string
	home string
	root string // the root of the snapshots
	hub  &Hub = unsafe { nil }
}

// ct_rig starts a hub whose "candles_copy" lists the spoke m2; `build` is its build command ('' = one that does nothing).
fn ct_rig(name string, build string) !CtRig {
	dir := os.real_path(os.temp_dir()) + '/spokd-copy-${name}-${os.getpid()}'
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir + '/app')!
	os.mkdir_all(dir + '/ch')!
	mut r := CtRig{
		dir:  dir
		home: os.home_dir()
		root: dir + '/ch'
	}
	cfg := Config{
		root:         dir + '/app'
		places:       {
			'hub': 0
		}
		candles_copy: CandlesCopy{
			build:       if build == '' { 'true' } else { build }
			root:        r.root
			macs:        ['m2']
			port:        18124
			settle_s:    3600
			at:          '05:15'
			mode:        'shadow'
			max_body_mb: 16
		}
	}
	os.setenv('HOME', dir, true)
	r.hub = hub_start(cfg, copy_test_key, dir + '/state')!
	r.hub.ps = ['/usr/bin/true']
	return r
}

// finish stops the hub and removes the folder.
fn (mut r CtRig) finish() {
	r.hub.close()
	os.setenv('HOME', r.home, true)
	os.rmdir_all(r.dir) or {}
}

// snap publishes snapshot `id` (cut `cut`) as the snapshot script does: snap/<id>/ with a manifest, a database and a program,
// then root/latest.
fn (r &CtRig) snap(id string, cut i64) ! {
	d := '${r.root}/snap/${id}'
	os.mkdir_all(d + '/data')!
	os.mkdir_all(d + '/bin')!
	os.write_file(d + '/manifest.json', '{"id":"${id}","db_sha256":"x","cut":${cut},"settle_s":3600,"series":{"NASDAQ:AAPL":{"source":"iex","first_ts":1,"last_ts":2,"count":2}},"days":{}}')!
	os.write_file(d + '/data/candlesourcd.db', 'rows of ${id} '.repeat(1000))!
	os.write_file(d + '/bin/candlesourcd', '#!/bin/sh\n')!
	os.write_file(r.root + '/latest.tmp', id + '\n')!
	os.rename(r.root + '/latest.tmp', r.root + '/latest')!
}

// link opens one connection as a spoke would.
fn (r &CtRig) link(use string, name string) !&Link {
	mut l := link_dial('127.0.0.1:${r.hub.port}', copy_test_key)!
	l.emit(Msg{ ev: 'hello', body: json2.encode(PlaceHello{ use: use, name: name, places: 1, cores: 1 }) })!
	return l
}

// ct_next is the next message that is not `alive` or `config`, within `s` seconds; an error when the Link is closed.
fn ct_next(mut l Link, s int) !Msg {
	end := place_now() + s
	for place_now() < end {
		m := l.next(1) or {
			if link_idle(err) {
				continue
			}
			return err
		}
		if m.ev !in ['alive', 'config'] {
			return m
		}
	}
	return error('nothing in ${s} s')
}

// ct_closed: whether the hub closes `l` within `s` seconds without sending it anything but `alive` or `config`.
fn ct_closed(mut l Link, s int) bool {
	m := ct_next(mut l, s) or { return !err.msg().starts_with('nothing in') }
	eprintln('unexpected ${m.ev}: ${m.body}')
	return false
}

// ct_spec reads the next `copy` on `l`.
fn ct_spec(mut l Link, s int) !CopySpec {
	m := ct_next(mut l, s)!
	if m.ev != 'copy' {
		return error('got ${m.ev}, not copy')
	}
	return json2.decode[CopySpec](m.body)!
}

// ct_fetch asks for `path` and returns its bytes, piece by piece, until `size` bytes came.
fn ct_fetch(mut l Link, path string, size i64) ![]u8 {
	l.emit(Msg{ ev: 'want', body: json2.encode(PlaceWant{path}) })!
	mut got := []u8{}
	for {
		m := ct_next(mut l, 5)!
		if m.ev != 'piece' {
			return error('got ${m.ev}, not piece')
		}
		p := json2.decode[PlacePiece](m.body)!
		assert p.path == path && p.offset == got.len
		got << m.data
		if got.len >= size {
			return got
		}
	}
	return got
}

// test_copy_a_listed_spoke_gets_the_snapshot_and_its_files: m2 gets `copy` with the id, the manifest and every file of
// snap/<id>/ with its sha; a file it asks for comes whole.
fn test_copy_a_listed_spoke_gets_the_snapshot_and_its_files() {
	mut r := ct_rig('listed', '')!
	id := 'aaaa000011112222'
	r.snap(id, time.now().unix())!
	mut live := r.link('live', 'm2')!
	mut l := r.link('copy', 'm2')!
	spec := ct_spec(mut l, 5)!
	assert spec.id == id
	assert spec.manifest == os.read_file('${r.root}/snap/${id}/manifest.json')!
	paths := spec.needs.map(it.path)
	for want in ['snap/${id}', 'snap/${id}/manifest.json', 'snap/${id}/data/candlesourcd.db',
		'snap/${id}/bin/candlesourcd'] {
		assert want in paths, '${want} not in ${paths}'
	}
	assert paths.all(it.starts_with('snap/${id}')), 'only files of the snapshot: ${paths}'
	db := spec.needs.filter(it.path == 'snap/${id}/data/candlesourcd.db')[0]
	assert db.sha == files_sha256('${r.root}/snap/${id}/data/candlesourcd.db')!
	got := ct_fetch(mut l, db.path, db.size)!
	assert got == os.read_bytes('${r.root}/snap/${id}/data/candlesourcd.db')!
	l.close()
	live.close()
	r.finish()
}

// test_copy_an_unlisted_spoke_gets_nothing: m3 (not in macs) is refused at once, before any `copy`; with no "candles_copy"
// at all even m2 gets nothing.
fn test_copy_an_unlisted_spoke_gets_nothing() {
	mut r := ct_rig('unlisted', '')!
	r.snap('bbbb000011112222', time.now().unix())!
	mut live := r.link('live', 'm3')!
	mut l := r.link('copy', 'm3')!
	assert ct_closed(mut l, 5), 'm3 got something'
	mut h := r.hub
	h.mu.lock()
	n := h.copies.links.len
	h.mu.unlock()
	assert n == 0
	live.close()
	r.finish()
	// a hub without the entry: nobody gets a copy
	dir := os.real_path(os.temp_dir()) + '/spokd-copy-none-${os.getpid()}'
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir + '/app')!
	old := os.home_dir()
	os.setenv('HOME', dir, true)
	mut bare := hub_start(Config{
		root:   dir + '/app'
		places: {
			'hub': 0
		}
	}, copy_test_key, dir + '/state')!
	mut lv := link_dial('127.0.0.1:${bare.port}', copy_test_key)!
	lv.emit(Msg{ ev: 'hello', body: json2.encode(PlaceHello{ use: 'live', name: 'm2', cores: 1 }) })!
	mut c := link_dial('127.0.0.1:${bare.port}', copy_test_key)!
	c.emit(Msg{ ev: 'hello', body: json2.encode(PlaceHello{ use: 'copy', name: 'm2', cores: 1 }) })!
	assert ct_closed(mut c, 5), 'no candles_copy: m2 got something'
	lv.close()
	bare.close()
	os.setenv('HOME', old, true)
	os.rmdir_all(dir) or {}
}

// test_copy_a_file_outside_the_snapshot_is_refused: a file of the root that is not in snap/<latest>/ (another snapshot,
// the latest file, a path that leaves the root) ends the connection with no piece.
fn test_copy_a_file_outside_the_snapshot_is_refused() {
	mut r := ct_rig('outside', '')!
	r.snap('cccc000011112222', time.now().unix() - 86400)!
	r.snap('dddd000011112222', time.now().unix())!
	os.write_file(r.dir + '/app/secret', 'x')!
	mut live := r.link('live', 'm2')!
	for path in ['snap/cccc000011112222/data/candlesourcd.db', 'latest', '../app/secret', '/etc/hosts',
		'snap/dddd000011112222'] {
		mut l := r.link('copy', 'm2')!
		spec := ct_spec(mut l, 5)!
		assert spec.id == 'dddd000011112222'
		l.emit(Msg{ ev: 'want', body: json2.encode(PlaceWant{path}) })!
		assert ct_closed(mut l, 5), 'a piece of ${path}'
	}
	live.close()
	r.finish()
}

// test_copy_a_new_id_is_pushed: while m2 is connected, a new snapshot in root/latest is sent to it without being asked for,
// and its files are given; the files of the old one are no longer.
fn test_copy_a_new_id_is_pushed() {
	mut r := ct_rig('new', '')!
	r.snap('eeee000011112222', time.now().unix() - 86400)!
	mut live := r.link('live', 'm2')!
	mut l := r.link('copy', 'm2')!
	assert ct_spec(mut l, 5)!.id == 'eeee000011112222'
	r.snap('ffff000011112222', time.now().unix())!
	spec := ct_spec(mut l, 5)!
	assert spec.id == 'ffff000011112222', 'pushed at the next beat'
	m := spec.needs.filter(it.path == 'snap/ffff000011112222/manifest.json')[0]
	assert ct_fetch(mut l, m.path, m.size)!.bytestr() == spec.manifest
	l.emit(Msg{
		ev:   'want'
		body: json2.encode(PlaceWant{'snap/eeee000011112222/manifest.json'})
	})!
	assert ct_closed(mut l, 5), 'the old snapshot is no longer given'
	live.close()
	r.finish()
}

// test_copy_build_runs_when_no_snapshot_exists: with no snapshot and m2 connected, the hub runs `build` once; its snapshot
// is sent. A build that fails is said and not run again at every beat.
fn test_copy_build_runs_when_no_snapshot_exists() {
	dir := os.real_path(os.temp_dir()) + '/spokd-copy-build-${os.getpid()}'
	id := '0123456789abcdef'
	cmd := 'echo run \$CANDLES_SETTLE_S >> ${dir}/builds; d=${dir}/ch/snap/${id}; mkdir -p \$d; ' +
		'printf \'{"id":"${id}","cut":1}\' > \$d/manifest.json; echo ${id} > ${dir}/ch/latest'
	mut r := ct_rig('build', cmd)!
	mut live := r.link('live', 'm2')!
	mut l := r.link('copy', 'm2')!
	spec := ct_spec(mut l, 10)!
	assert spec.id == id
	assert os.read_file(dir + '/builds')! == 'run 3600\n', 'built once, with settle_s of the config'
	l.close()
	live.close()
	r.finish()
	mut f := ct_rig('fail', 'echo run >> ${dir}-fail.txt; exit 3')!
	mut lv := f.link('live', 'm2')!
	mut c := f.link('copy', 'm2')!
	time.sleep(3 * time.second)
	assert os.read_file('${dir}-fail.txt')! == 'run\n', 'a failed build is not run again at once'
	c.close()
	lv.close()
	f.finish()
	os.rm('${dir}-fail.txt') or {}
}

// test_copy_build_due: when the daily snapshot is made (at 05:15, local time). A cut is an epoch: local fields minus the offset.
fn test_copy_build_due() {
	day := time.new(year: 2026, month: 12, day: 24, hour: 5, minute: 15)
	before := time.new(year: 2026, month: 12, day: 24, hour: 5, minute: 14)
	now_s := f64(day.unix())
	yesterday := time.new(year: 2026, month: 12, day: 23, hour: 5, minute: 20).unix() - time.offset()
	today := time.new(year: 2026, month: 12, day: 24, hour: 5, minute: 16).unix() - time.offset()
	early := time.new(year: 2026, month: 12, day: 24, hour: 1, minute: 0).unix() - time.offset()
	// a snapshot exists
	assert copy_build_due('05:15', day, true, yesterday, 0, '', false, now_s), 'at 05:15 after yesterday'
	assert !copy_build_due('05:15', before, true, yesterday, 0, '', false, now_s), 'not before 05:15'
	assert !copy_build_due('05:15', day, true, yesterday, 0, '2026-12-24', false, now_s), 'once a day'
	assert !copy_build_due('05:15', day, true, today, 0, '', false, now_s), 'already cut today after 05:15'
	assert copy_build_due('05:15', day, true, early, 0, '', false, now_s), 'cut today before 05:15'
	// none yet: only when a listed spoke waits, at most once an hour
	assert !copy_build_due('05:15', before, false, 0, 0, '', false, now_s)
	assert copy_build_due('05:15', before, false, 0, 0, '', true, now_s)
	assert !copy_build_due('05:15', before, false, 0, now_s - 60, '', true, now_s)
	assert copy_build_due('05:15', before, false, 0, now_s - copy_retry_s, '', true, now_s)
}

// test_copy_latest_id: root/latest must name a folder of snap/ with a plain id.
fn test_copy_latest_id() {
	d := os.real_path(os.temp_dir()) + '/spokd-copy-latest-${os.getpid()}'
	os.rmdir_all(d) or {}
	os.mkdir_all(d + '/snap/abc123')!
	defer {
		os.rmdir_all(d) or {}
	}
	copy_latest_id(d) or { assert err.msg() == 'no snapshot yet' }
	for bad in ['', '../x', 'ABC', 'abc123/..', 'zzz', 'a'.repeat(65)] {
		os.write_file(d + '/latest', bad)!
		if got := copy_latest_id(d) {
			assert false, 'accepted ${bad} as ${got}'
		}
	}
	os.write_file(d + '/latest', 'abc123\n')!
	assert copy_latest_id(d)! == 'abc123'
}
