// hub_test.v: tests of hub.v. The hub and its spokes run in this program, on free ports of 127.0.0.1, with a temporary app
// folder and small shell jobs; no real app, no other Mac. HOME is a temporary folder, so ~/.spokd of the user is never
// touched. Every test ends with close and checks that no program, folder, descriptor or thread is left.
module main

import net
import os
import time
import x.json2

const hub_test_key = 'hub-test-key-0123456789abcdefghi'.bytes()

// The job of the tests: one line in the tally when it starts (id, folder), then a result with the id and a 300 KB file.
const hub_test_prog = 'echo "\$1 \$(pwd)" >> "\$TALLY"
echo working on \$1
sleep \${2:-0.1}
mkdir -p out/\$1/sub
echo "result of \$1" > out/\$1/r.txt
head -c 300000 /dev/zero | tr "\\0" "\$(echo \$1 | tail -c 2)" > out/\$1/sub/big.bin
'

// testsuite_begin: started again by a test with HUB_TEST_SPOKE, this program is a spoke in a process of its own.
fn testsuite_begin() {
	addr := os.getenv('HUB_TEST_SPOKE')
	if addr != '' {
		spoke_run('kid', fn [addr] () !string {
			return addr
		}, hub_test_key, os.getenv('HUB_TEST_ROOT'), 2, chan bool{cap: 1})
		exit(0)
	}
	proc_guard_update(0) // started once for the whole program: its pipe must not look like a leak of the first test
}

// HtSpoke is a spoke running in this program.
struct HtSpoke {
	stop chan bool
	run  thread
}

// HtRig is a temporary app, its hub and its spokes.
struct HtRig {
mut:
	dir     string
	home    string
	cfg     Config
	hub     &Hub = unsafe { nil }
	spokes  []HtSpoke
	fds     int
	threads int
}

// ht_kind is the usual kind: 40 ids from a list, one needed program, one results folder, one `after`.
fn ht_kind(dir string) Kind {
	return Kind{
		list:    'seq -f j%g 1 40; echo noise >&2'
		run:     'sh bin/prog.sh {id} 0.1'
		env:     {
			'TALLY': '${dir}/tally'
		}
		needs:   ['bin']
		results: ['out/{id}']
		after:   'echo "+{id}" >> after.log; sleep 0.01; echo "-{id}" >> after.log'
	}
}

// ht_rig makes the folder and starts a hub with `places` places of its own and the kinds given (none = `jobs`).
fn ht_rig(name string, places int, kinds map[string]Kind) !HtRig {
	return ht_rig_order(name, places, kinds, []string{})
}

// ht_rig_order is ht_rig with the `priority` of the configuration (balance.v).
fn ht_rig_order(name string, places int, kinds map[string]Kind, priority []string) !HtRig {
	dir := os.real_path(os.temp_dir()) + '/spokd-hub-${name}-${os.getpid()}'
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir + '/app/bin')!
	os.write_file(dir + '/app/bin/prog.sh', hub_test_prog)!
	mut r := HtRig{
		dir:     dir
		home:    os.home_dir()
		fds:     ht_fds()
		threads: ht_threads()
		cfg:     Config{
			root:     dir + '/app'
			places:   {
				'hub': places
			}
			kinds:    if kinds.len > 0 {
				kinds
			} else {
				{
					'jobs': ht_kind(dir)
				}
			}
			priority: priority
		}
	}
	os.setenv('HOME', dir, true)
	r.start()!
	return r
}

// start starts the hub, on the same port as before when it has already run.
fn (mut r HtRig) start() ! {
	r.hub = hub_start(r.cfg, hub_test_key, r.dir + '/state')!
	r.hub.ps = ['/usr/bin/true'] // the real programs of this Mac must not decide a test
	r.cfg = Config{
		...r.cfg
		hub_port: r.hub.port
	}
}

// spoke starts a spoke with n places in this program.
fn (mut r HtRig) spoke(name string, n int) {
	addr := '127.0.0.1:${r.hub.port}'
	stop := chan bool{cap: 1}
	r.spokes << HtSpoke{stop, spawn spoke_run(name, fn [addr] () !string {
		return addr
	}, hub_test_key, '${r.dir}/${name}', n, stop)}
}

// finish stops everything; nothing may remain. Returns how long the hub took to close.
fn (mut r HtRig) finish() f64 {
	for s in r.spokes {
		s.stop <- true
	}
	for s in r.spokes {
		s.run.wait()
	}
	t0 := place_now()
	r.hub.close()
	took := place_now() - t0
	assert (os.ls(r.dir + '/state/tmp') or { [] }).len == 0, 'temporary files are left'
	os.setenv('HOME', r.home, true)
	fds, threads := r.fds, r.threads
	assert ht_wait(5, fn [fds, threads] () bool {
		return ht_fds() <= fds && ht_threads() <= threads
	}), 'left: ${ht_fds()} descriptors (${r.fds} before), ${ht_threads()} threads (${r.threads} before)'
	assert ht_children() == '', 'programs are left: ${ht_children()}'
	os.rmdir_all(r.dir) or {}
	return took
}

// ht_wait polls f for up to s seconds.
fn ht_wait(s f64, f fn () bool) bool {
	end := place_now() + s
	for place_now() < end {
		if f() {
			return true
		}
		time.sleep(2 * time.millisecond)
	}
	return f()
}

// ht_fds counts the open descriptors of this program.
fn ht_fds() int {
	return (os.ls('/dev/fd') or { [] }).len
}

// ht_threads counts the threads of this program.
fn ht_threads() int {
	return os.exec(['/bin/ps', '-M', '-p', os.getpid().str()]).output.split_into_lines().len - 1
}

// ht_children lists the living children of this program, without its guard (proc.v), which stays as long as the program.
fn ht_children() string {
	out := os.exec(['/bin/ps', '-Ao', 'ppid=,pid=,stat=,command=']).output
	return out.split_into_lines().filter(it.fields()[0].int() == os.getpid()
		&& it.fields()[1].int() != proc_guard.sh.pid && !it.contains('/bin/ps')).join('; ')
}

// until waits for the counts of the hub.
fn (mut r HtRig) until(s f64, done int, failed int) bool {
	mut h := r.hub
	ok := ht_wait(s, fn [mut h, done, failed] () bool {
		v := h.view()
		return v.left == 0 && v.done == done && v.failed == failed
	})
	if !ok {
		println(view_text(h.view(), 100))
		h.mu.lock()
		println(h.jobs.all.filter(jobs_active(it.state)))
		h.mu.unlock()
	}
	return ok
}

// lines reads a file of the rig as lines.
fn (r &HtRig) lines(name string) []string {
	return (os.read_file('${r.dir}/${name}') or { '' }).split_into_lines()
}

// macs_up waits until that many Macs have all their places ready.
fn (mut r HtRig) places_ready(n int) bool {
	mut h := r.hub
	return ht_wait(5, fn [mut h, n] () bool {
		h.mu.lock()
		defer {
			h.mu.unlock()
		}
		return h.places.filter(it.ready).len == n
	})
}

// ht_watch measures, until stop, the longest time a place that runs nothing had to wait while a job waited that balance.v
// gives it (may_give: its Mac is the one chosen). A place held back by a rule of balance.v (the 5 s rule) is not counted.
fn ht_watch(mut h Hub, stop chan bool) f64 {
	mut since := map[int]f64{}
	mut worst := 0.0
	for !spoke_stopped(stop) {
		now := place_now()
		h.mu.lock()
		for s in h.places {
			if s.ready && !s.closed && !s.busy() && !h.memo.paused && h.waits(s.own) && h.may_give(s) {
				from := since[s.id] or { now }
				since[s.id] = from
				worst = f64_max(worst, now - from)
			} else {
				since.delete(s.id)
			}
		}
		h.mu.unlock()
		time.sleep(time.millisecond)
	}
	return worst
}

// check_results: every job has its complete result in the app of the hub.
fn (r &HtRig) check_results(ids []string) {
	for id in ids {
		text := os.read_file('${r.dir}/app/out/${id}/r.txt') or { 'none' }
		assert text == 'result of ${id}\n', id
		big := os.read_file('${r.dir}/app/out/${id}/sub/big.bin') or { '' }
		assert big.len == 300000 && big[0] == id[id.len - 1] && big[299999] == big[0], id
	}
}

fn test_hub_40_jobs_with_two_spokes_each_once() {
	mut r := ht_rig('forty', 2, {})!
	r.spoke('a', 2)
	r.spoke('b', 2)
	assert r.places_ready(6)
	stop := chan bool{cap: 1}
	mut h := r.hub
	w := spawn ht_watch(mut h, stop)
	t0 := place_now()
	assert h.run_kind('jobs', [])! == 40
	assert h.run_kind('jobs', [])! <= 40 // twice the same: nothing is done twice
	assert r.until(60, 40, 0)
	took := place_now() - t0
	stop <- true
	idle := w.wait()
	tally := r.lines('tally')
	ids := tally.map(it.fields()[0])
	assert ids.len == 40, 'jobs started ${ids.len} times'
	for i in 1 .. 41 {
		assert ids.filter(it == 'j${i}').len == 1, 'j${i}'
	}
	r.check_results(ids)
	mut by := map[string]int{}
	for t in tally {
		by[os.base(t.fields()[1])]++
	}
	assert by.len == 3, 'every Mac worked: ${by}'
	assert ht_wait(10, fn [r] () bool {
		return r.lines('app/after.log').len == 80
	}), 'after: ${r.lines('app/after.log').len} lines'
	log := r.lines('app/after.log')
	for i := 0; i < 80; i += 2 {
		assert log[i][0] == `+` && log[i + 1] == '-' + log[i][1..], 'after is not alone at line ${i}'
	}
	gaps := h.view().macs.map('${it.name} ${it.gap_s:.4f}')
	println('40 jobs in ${took:.2f} s (6 places x 0.1 s = 0.67 s at best), shares ${by}, gaps ${gaps}, longest idle place while a job waited ${idle * 1000:.1f} ms')
	println('close: ${r.finish():.2f} s')
	assert idle < 0.5
}

// ht_link opens one connection as a spoke would.
fn (r &HtRig) link(use string, name string) !&Link {
	mut l := link_dial('127.0.0.1:${r.hub.port}', hub_test_key)!
	l.emit(Msg{ ev: 'hello', body: json2.encode(PlaceHello{ use: use, name: name, places: 1, cores: 1 }) })!
	return l
}

// ht_next is the next message that is not `alive`.
fn ht_next(mut l Link, s int) !Msg {
	end := place_now() + s
	for place_now() < end {
		m := l.next(1) or {
			if link_idle(err) {
				continue
			}
			return err
		}
		if m.ev != 'alive' {
			return m
		}
	}
	return error('nothing in ${s} s')
}

fn test_hub_a_waiting_place_is_answered_within_10_ms() {
	mut r := ht_rig('fast', 0, {})!
	mut live := r.link('live', 'x')!
	mut p := r.link('place', 'x')!
	p.emit(Msg{ ev: 'ready' })!
	assert r.places_ready(1)
	mut took := []f64{}
	for i in 0 .. 20 {
		t0 := place_now()
		r.hub.add('jobs', ['f${i}'])!
		m := p.next(2)!
		took << place_now() - t0
		assert m.ev == 'job' && m.job == 'f${i}'
		p.emit(Msg{ ev: 'started', job: m.job, att: m.att })!
		p.emit(Msg{ ev: 'ready' })!
		p.emit(Msg{ ev: 'done', job: m.job, att: m.att, body: '{"seconds":1,"results":[]}' })!
		assert r.until(2, 1, 0) // nothing was left, so each one is a new run
		time.sleep(20 * time.millisecond)
	}
	took.sort()
	println('job added -> received: median ${took[10] * 1000:.2f} ms, worst ${took[19] * 1000:.2f} ms')
	assert took[10] < 0.010
	live.close()
	p.close()
	r.finish()
}

fn test_hub_the_names_and_uses_it_refuses() {
	mut r := ht_rig('names', 1, {})!
	assert r.places_ready(1)
	for use, name in {
		'live':    'hub'
		'place':   'hub'
		'page':    'hub'
		'candles': 'hub'
		'other':   'x'
	} {
		mut l := r.link(use, name)!
		ht_next(mut l, 3) or {
			assert !err.msg().starts_with('nothing'), '${use} ${name} was not refused'
			l.close()
			continue
		}
		assert false, '${use} ${name} was served'
	}
	mut l := r.link('live', '')!
	if m := ht_next(mut l, 3) {
		assert false, 'no name: ${m}'
	}
	l.close()
	assert r.hub.view().macs.map(it.name) == ['hub']
	if _ := link_dial('127.0.0.1:${r.hub.port}', 'another key'.bytes()) {
		assert false, 'a wrong key was accepted'
	}
	r.finish()
}

fn test_hub_late_and_foreign_results_are_ignored() {
	mut r := ht_rig('late', 0, {})!
	mut live := r.link('live', 'x')!
	mut p := r.link('place', 'x')!
	p.emit(Msg{ ev: 'ready' })!
	r.hub.add('jobs', ['one'])!
	m := p.next(2)!
	b := json2.decode[PlaceJobBody](m.body)!
	assert b.run == "rm -rf -- 'out/one' || exit\nsh bin/prog.sh one 0.1" && b.results == ['out/one'] && b.dir == ''
	assert b.needs.map(it.path) == ['bin', 'bin/prog.sh']
	// a file it needs is given, another one ends the connection
	p.emit(Msg{ ev: 'want', body: '{"path":"bin/prog.sh"}' })!
	f := p.next(2)!
	assert f.ev == 'piece' && f.data.bytestr() == hub_test_prog
	// a result of an attempt that does not exist
	p.emit(Msg{ ev: 'done', job: 'one', att: m.att + 1, body: '{"seconds":1,"results":[]}' })!
	p.emit(Msg{ ev: 'done', job: 'two', att: 1, body: '{"seconds":1,"results":[]}' })!
	p.emit(Msg{ ev: 'started', job: m.job, att: m.att })!
	mut h := r.hub
	assert ht_wait(2, fn [mut h] () bool {
		h.mu.lock()
		defer {
			h.mu.unlock()
		}
		return h.jobs.all[0].state == .running
	})
	// the live connection is lost: the job goes back, the place is closed, its result would come too late
	live.close()
	assert ht_wait(2, fn [mut h] () bool {
		h.mu.lock()
		defer {
			h.mu.unlock()
		}
		return h.jobs.all[0].state == .waiting && h.places.len == 0
	})
	assert r.hub.view().macs.last().away_since.len == 5
	// the same Mac comes back; a result outside the folder of the job fails it (no place on the hub: for good)
	mut live2 := r.link('live', 'x')!
	mut q := r.link('place', 'x')!
	q.emit(Msg{ ev: 'ready' })!
	m2 := q.next(2)!
	assert m2.job == 'one' && m2.att == 2
	q.emit(Msg{ ev: 'started', job: 'one', att: 2 })!
	q.emit(Msg{ ev: 'done', job: 'one', att: 2, body: '{"seconds":1,"results":[{"path":"bin/prog.sh","sha":"${'0'.repeat(64)}","size":1,"mode":420}]}' })!
	assert r.until(2, 0, 1)
	assert r.hub.view().fails[0].why == 'results: bin/prog.sh is not a result of this job'
	q.emit(Msg{ ev: 'want', body: '{"path":"spokd.json"}' })!
	if x := q.next(2) {
		assert false, 'a file nobody needs was given: ${x.ev}'
	}
	p.close()
	q.close()
	live2.close()
	r.finish()
}

fn test_hub_a_wrong_result_installs_nothing_and_the_hub_does_the_job() {
	mut r := ht_rig('wrong', 1, {})!
	assert r.places_ready(1)
	mut live := r.link('live', 'x')!
	mut p := r.link('place', 'x')!
	p.emit(Msg{ ev: 'ready' })!
	assert r.places_ready(2)
	ids := ['w1', 'w2', 'w3', 'w4']
	r.hub.add('jobs', ids)!
	m := p.next(2)!
	p.emit(Msg{ ev: 'started', job: m.job, att: m.att })!
	p.emit(Msg{ ev: 'done', job: m.job, att: m.att, body: '{"seconds":1,"results":[{"path":"out/${m.job}/r.txt","sha":"${'0'.repeat(64)}","size":3,"mode":420}]}' })!
	w := p.next(2)!
	assert w.ev == 'want' && w.job == m.job && w.body == '{"path":"out/${m.job}/r.txt"}'
	p.emit(Msg{ ev: 'piece', job: m.job, att: m.att, body: '{"path":"out/${m.job}/r.txt","offset":0}', data: 'bad'.bytes() })!
	assert r.until(10, 4, 0)
	r.check_results(ids)
	live.close()
	p.close()
	r.finish()
}

fn test_hub_a_failing_job_is_tried_on_the_hub_once_then_listed() {
	dir := os.real_path(os.temp_dir()) + '/spokd-hub-fail-${os.getpid()}'
	mut r := ht_rig('fail', 1, {
		'jobs': Kind{
			run:   'echo "{id} \$(pwd)" >> ${dir}/tally; sleep 0.2; echo no candles for {id}; exit 3'
			after: 'echo never > after.log'
		}
		'ok':   Kind{
			run:   'sleep 0.3'
			after: 'echo locked >&2; exit 2'
		}
	})!
	r.spoke('a', 1)
	assert r.places_ready(2)
	r.hub.run_kind('jobs', ['f1', 'f2'])!
	assert r.until(20, 0, 2)
	tally := r.lines('tally')
	for id in ['f1', 'f2'] {
		where := tally.filter(it.starts_with(id)).map(os.base(it.fields()[1]))
		println('${id} ran in ${where}')
		assert where == ['app'] || where == ['a', 'app']
	}
	assert tally.any(it.ends_with('/a')), 'the spoke tried none'
	for f in r.hub.view().fails {
		assert f.mac == 'hub' && f.why == 'no candles for ${f.id} (exit code 3)'
	}
	assert !os.exists('${r.dir}/app/after.log')
	// a new run starts its counts at 0; an `after` that fails is shown
	r.hub.run_kind('ok', ['g1'])!
	mut h := r.hub
	assert ht_wait(5, fn [mut h] () bool {
		return h.view().fails.len == 1
	})
	v := h.view()
	assert v.done == 1 && v.failed == 0 && v.fails[0].why == 'after: after: locked (exit code 2)'
	assert v.kind == 'ok'
	r.finish()
}

fn test_hub_what_run_kind_refuses() {
	mut r := ht_rig('refuse', 0, {
		'jobs':  Kind{
			run:   'true'
			needs: ['bin']
			build: 'echo built >> built.log'
		}
		'bad':   Kind{
			run:   'true'
			build: 'echo cannot compile >&2; exit 1'
		}
		'gone':  Kind{
			run:   'true'
			needs: ['bin/none']
		}
		'empty': Kind{
			run:  'true'
			list: 'true'
		}
	})!
	mut h := r.hub
	why := fn [mut h] (kind string, ids []string) string {
		h.run_kind(kind, ids) or { return err.msg() }
		return ''
	}
	assert why('studies', []).starts_with('unknown kind "studies"')
	assert why('jobs', []) == 'kind "jobs" has no list: give the ids'
	assert why('jobs', ['a; rm -rf x']).contains('is not a job')
	assert why('jobs', ['-rf']).contains('is not a job')
	assert why('bad', ['a']) == 'build: cannot compile (exit code 1)'
	assert why('gone', ['a']) == 'needs: missing: bin/none'
	assert h.run_kind('empty', [])! == 0
	assert h.view().left == 0
	h.ps = ['/bin/echo', '/bin/zsh backend/tools/farm.sh run']
	assert why('jobs', ['a']) == 'refused, this program writes the same files: /bin/zsh backend/tools/farm.sh run'
	h.ps = ['/usr/bin/false']
	assert why('jobs', ['a']).starts_with('cannot list the programs')
	h.ps = ['/usr/bin/true']
	assert h.run_kind('jobs', ['a', 'b', 'a'])! == 2
	assert h.run_kind('jobs', ['a', 'c'])! == 1
	assert r.lines('app/built.log').len == 5 // each run, before its list; not the ones refused
	assert hub_foreign('x\nbin/backtestd-lbsave lb-nightly') or { '' } == 'bin/backtestd-lbsave lb-nightly'
	assert hub_foreign('zsh /x/farm.sh run a b') != none
	for line in ['bin/backtestd-lbsave lb-nightly --dry-run', 'farm.sh status', 'farm.sh', '',
		'zsh -c grep something farm.sh run', 'bin/backtestd-lbsave leaderboard-save x y'] {
		assert hub_foreign(line) == none, line
	}
	r.finish()
}

fn test_hub_a_list_of_files_too_long_for_a_message_goes_to_the_hub() {
	mut r := ht_rig('long', 1, {
		'jobs': Kind{
			run:   'sleep 0.2; pwd > where.txt'
			needs: ['bin']
		}
	})!
	for i in 0 .. 700 {
		os.write_file('${r.dir}/app/bin/a-file-with-quite-a-long-name-${i}', '${i}')!
	}
	r.spoke('a', 1)
	assert r.places_ready(2)
	r.hub.run_kind('jobs', ['l1', 'l2', 'l3'])!
	assert r.until(20, 3, 0)
	r.hub.mu.lock()
	why := r.hub.jobs.all.map(it.why).filter(it != '')
	r.hub.mu.unlock()
	println('refused for the spoke: ${why}')
	assert why.len > 0 && why[0].contains('does not fit in a message')
	assert !os.exists('${r.dir}/a/where.txt')
	r.finish()
}

fn test_hub_an_old_result_of_a_spoke_does_not_come_back() {
	// the name of the folder has a space and a quote: it is put in a shell command
	mut r := ht_rig('old', 0, {
		'jobs': Kind{
			dir:     'echo "out/it\'s {id}"'
			run:     'mkdir -p "{dir}"; echo new > "{dir}/b.txt"; [ -e ../again ] || echo old-from-spoke > "{dir}/a.txt"'
			needs:   ['bin']
			results: ['{dir}']
		}
	})!
	r.spoke('a', 1)
	assert r.places_ready(1)
	r.hub.run_kind('jobs', ['k1'])!
	assert r.until(5, 1, 0)
	kept := "${r.dir}/app/out/it's k1/a.txt"
	assert os.read_file(kept)! == 'old-from-spoke\n'
	// the hub gets a newer file, and the next run on the spoke does not write that one
	os.write_file(kept, 'newer-on-hub')!
	os.write_file(r.dir + '/a/out/other.txt', 'of another job')!
	os.write_file(r.dir + '/again', '')!
	assert r.places_ready(1)
	r.hub.run_kind('jobs', ['k1'])!
	assert r.until(5, 1, 0)
	assert os.read_file(kept)! == 'newer-on-hub'
	assert os.ls("${r.dir}/a/out/it's k1")! == ['b.txt']
	assert os.exists(r.dir + '/a/out/other.txt') && os.exists(r.dir + '/a/bin/prog.sh')
	r.finish()
}

fn test_hub_results_that_a_spoke_cannot_empty_are_made_on_the_hub() {
	refs := [FileRef{ path: 'bin' }, FileRef{ path: 'bin/prog.sh' }]
	for path in ['', '.', './', '/', '/tmp/x', '..', 'out/../../x', 'bin', 'bin/prog.sh', './bin/'] {
		if run := hub_fresh_run('true', ['out', path], refs) {
			assert false, '"${path}" would be removed: ${run}'
		}
	}
	assert hub_fresh_run('true', [], refs)! == 'true'
	assert hub_fresh_run('true', ['binary', 'out/bin'], refs)! == "rm -rf -- 'binary' 'out/bin' || exit\ntrue"
	mut r := ht_rig('inside', 1, {
		'jobs': Kind{
			run:     'sleep 0.2; pwd > bin/{id}.txt'
			needs:   ['bin/prog.sh']
			results: ['bin']
		}
	})!
	r.spoke('a', 1)
	assert r.places_ready(2)
	r.hub.run_kind('jobs', ['i1', 'i2', 'i3'])!
	assert r.until(20, 3, 0)
	for id in ['i1', 'i2', 'i3'] {
		assert r.lines('app/bin/${id}.txt') == [r.dir + '/app'], id
	}
	r.hub.mu.lock()
	why := r.hub.jobs.all.map(it.why).filter(it != '')
	r.hub.mu.unlock()
	assert why.len > 0 && why[0] == 'results: "bin" holds bin/prog.sh, which the job needs'
	r.finish()
}

fn test_hub_a_spoke_killed_in_the_middle_loses_nothing() {
	mut r := ht_rig('kill', 1, {})!
	mut kid := os.new_process(os.executable())
	mut env := os.environ()
	env['HUB_TEST_SPOKE'] = '127.0.0.1:${r.hub.port}'
	env['HUB_TEST_ROOT'] = '${r.dir}/kid'
	kid.set_environment(env)
	kid.run()
	assert r.places_ready(3)
	ids := []string{len: 12, init: 'k${index}'}
	r.hub.run_kind('jobs', ids)!
	mut h := r.hub
	assert ht_wait(10, fn [r, mut h] () bool {
		return r.lines('tally').filter(it.ends_with('/kid')).len >= 3 && h.view().done > 0
	})
	h.mu.lock()
	installed := h.jobs.all.filter(it.state == .done).map(it.id)
	h.mu.unlock()
	kid.signal_kill()
	kid.wait()
	assert r.until(30, 12, 0)
	r.check_results(ids)
	tally := r.lines('tally').map(it.fields()[0])
	mut times := map[string]int{}
	for id in tally {
		times[id]++
	}
	again := ids.filter(times[it] > 1)
	println('installed before the kill: ${installed}; interrupted and done again: ${again}')
	// not a number of jobs: besides the two it runs, a spoke can die with finished ones that the hub has not installed yet
	assert again.all(it !in installed), 'an installed job was done again'
	assert ids.all(times[it] in [1, 2]), 'one kill, so each job starts twice at most: ${times}'
	assert r.hub.view().macs.filter(it.name == 'kid')[0].away_since != ''
	r.finish()
}

fn test_hub_closed_in_the_middle_goes_on_after_a_restart() {
	mut r := ht_rig('again', 2, {})!
	r.spoke('a', 2)
	assert r.places_ready(4)
	r.hub.run_kind('jobs', [])!
	mut h := r.hub
	assert ht_wait(20, fn [mut h] () bool {
		return h.view().done >= 12
	})
	h.close()
	before := h.view().done
	saved := jobs_load('${r.dir}/state/jobs.json')!
	assert saved.all.len == 40 && saved.all.filter(it.state == .done).len == before
	assert saved.all.filter(it.state == .waiting).len == 40 - before
	r.start()!
	assert r.until(60, 40, 0)
	ids := []string{len: 40, init: 'j${index + 1}'}
	r.check_results(ids)
	mut times := map[string]int{}
	for line in r.lines('tally') {
		times[line.fields()[0]]++
	}
	again := ids.filter(times[it] > 1)
	println('closed after ${before} jobs; ${again.len} were interrupted and done again')
	// as after a kill: what was installed is never done again, the rest starts twice at most
	installed := saved.all.filter(it.state == .done).map(it.id)
	assert again.all(it !in installed), 'an installed job was done again'
	assert ids.all(times[it] in [1, 2]), 'one restart, so each job starts twice at most: ${times}'
	assert ht_wait(10, fn [r, ids] () bool {
		done := r.lines('app/after.log').filter(it.starts_with('-')).map(it[1..])
		return ids.all(it in done)
	}), 'an after was forgotten'
	r.finish()
}

fn test_hub_stop_then_run_continues() {
	mut r := ht_rig('stop', 1, {
		'jobs': Kind{
			run: 'sleep 0.3; echo {id} >> ../tally'
		}
	})!
	r.spoke('a', 1)
	assert r.places_ready(2)
	r.hub.run_kind('jobs', ['s1', 's2', 's3', 's4', 's5', 's6'])!
	time.sleep(450 * time.millisecond)
	r.hub.stop_work()
	time.sleep(500 * time.millisecond)
	v := r.hub.view()
	assert v.left > 0 && v.failed == 0, 'a stop is not a failure: ${v.fails}'
	assert ht_children().split('; ').filter(it.contains('sleep')) == []
	n := r.lines('tally').len
	time.sleep(500 * time.millisecond)
	assert r.lines('tally').len == n && r.hub.view().left == v.left
	// a hub that restarts stays stopped
	r.hub.close()
	r.start()!
	time.sleep(500 * time.millisecond)
	assert r.hub.view().left == v.left && r.hub.view().macs.all(it.jobs.len == 0)
	assert r.hub.run_kind('jobs', ['s6'])! == 0
	assert r.until(20, 6, 0)
	mut all := r.lines('tally')
	all.sort()
	println('stopped with ${v.left} left, then ${all}')
	assert all == ['s1', 's2', 's3', 's4', 's5', 's6']
	r.finish()
}

fn test_hub_a_held_job_moves_to_a_place_that_is_free() {
	kind := Kind{
		run: 'echo "{id} \$(pwd)" >> ../tally; case {id} in long1) sleep 2.5;; long2) while [ ! -e ../go ]; do sleep 0.05; done;; *) sleep 0.1;; esac'
	}
	for spoke_places in [1, 0] {
		// 1: from the hub to a spoke; 0: from one place of the hub to the other
		mut r := ht_rig('move${spoke_places}', if spoke_places == 1 { 1 } else { 2 }, {
			'jobs': kind
		})!
		assert r.places_ready(if spoke_places == 1 { 1 } else { 2 })
		// this test is about taking back, not about balance.v: no 5 s rule, and jobs measured small, so the memory of this Mac
		// never holds a place back
		r.settle(0)
		r.peaks(['long1', 'long2', 'x1', 'x2'], 1)
		// one place runs long1 and holds the next one
		r.hub.add('jobs', if spoke_places == 1 {
			['long1', 'x1']
		} else {
			['long1', 'long2', 'x1', 'x2']
		})!
		mut h := r.hub
		held := if spoke_places == 1 { 1 } else { 2 }
		assert ht_wait(2, fn [mut h, held] () bool {
			h.mu.lock()
			defer {
				h.mu.unlock()
			}
			return h.jobs.all.filter(it.state == .held).len == held
		})
		if spoke_places == 0 {
			// both places are busy with a long job: end one of them
			os.write_file(r.dir + '/go', '')!
		}
		t0 := place_now()
		if spoke_places == 1 {
			r.spoke('a', 1)
		}
		assert ht_wait(1.8, fn [mut h] () bool {
			h.mu.lock()
			defer {
				h.mu.unlock()
			}
			return h.jobs.all.filter(it.id.starts_with('x') && it.state == .done).len == h.jobs.all.filter(it.id.starts_with('x')).len
		}), 'x waited behind a long job: ${r.lines('tally')}'
		println('moved and done ${place_now() - t0:.2f} s after a place was free: ${r.lines('tally').map(os.base(it))}')
		assert ht_wait(5, fn [mut h] () bool {
			return h.view().left == 0
		})
		assert r.lines('tally').len == if spoke_places == 1 { 2 } else { 4 }
		r.finish()
	}
}

// ht_shares counts the jobs started in the tally by place: the hub (its app folder) and the spokes (their own folders).
fn (r &HtRig) ht_shares() (int, int) {
	tally := r.lines('tally')
	hub := tally.filter(it.fields()[1].starts_with(r.dir + '/app')).len
	return hub, tally.len - hub
}

fn test_hub_a_silent_mac_is_lost_after_10_s() {
	mut r := ht_rig('mute', 0, {})!
	mut live := r.link('live', 'x')!
	mut p := r.link('place', 'x')!
	p.emit(Msg{ ev: 'ready' })!
	r.hub.add('jobs', ['one'])!
	assert p.next(2)!.job == 'one'
	mut at := []f64{}
	t0 := place_now()
	for place_now() - t0 < 14 {
		live.next(1) or {
			if link_idle(err) {
				continue
			}
			break
		}
		at << place_now()
	}
	took := place_now() - t0
	mut worst := 0.0
	for i in 1 .. at.len {
		worst = f64_max(worst, at[i] - at[i - 1])
	}
	println('lost after ${took:.2f} s; ${at.len} alive from the hub, longest interval ${worst:.2f} s')
	assert took > 9 && took < 12.5
	assert at.len >= 8 && worst < 2
	assert r.hub.view().left == 1 && r.hub.view().macs.last().away_since != ''
	p.close()
	live.close()
	r.finish()
}

fn test_hub_command_line_connection() {
	mut r := ht_rig('user', 1, {
		'jobs': Kind{
			run: 'echo step one of {id}; sleep 1.3'
		}
	})!
	assert r.places_ready(1)
	mut u := r.link('user', '')!
	u.emit(Msg{ ev: 'run', body: '{"kind":"nope","ids":[]}' })!
	e := u.next(3)!
	assert e.ev == 'error' && e.body.contains('unknown kind')
	u.emit(Msg{ ev: 'run', body: '{"kind":"jobs","ids":["u1","u2","u3","u4"]}' })!
	ok := u.next(3)!
	assert ok.ev == 'ok' && ok.body == '{"added":4}'
	u.emit(Msg{ ev: 'status' })!
	mut lines := []string{}
	t0 := place_now()
	for _ in 0 .. 4 {
		m := u.next(3)!
		assert m.ev == 'view'
		v := json2.decode[View](m.body)!
		assert v.kind == 'jobs' && v.macs[0].name == 'hub'
		lines << v.macs[0].jobs.map(it.line)
	}
	took := place_now() - t0
	println('4 views in ${took:.2f} s; lines ${lines}')
	assert took > 2.5 && took < 4.5
	assert lines.any(it.starts_with('step one of u'))
	u.emit(Msg{ ev: 'stop' })!
	for {
		if u.next(3)!.ev == 'ok' {
			break
		}
	}
	assert r.hub.view().left > 0
	u.close()
	r.finish()
}

// ht_echo answers every connection with its own bytes, `n` times.
fn ht_echo(mut ln net.TcpListener, n int, sign string) {
	for _ in 0 .. n {
		mut c := ln.accept() or { return }
		mut buf := []u8{len: 100}
		got := c.read(mut buf) or { 0 }
		c.write_string('${sign} ${buf[..got].bytestr()}') or {}
		c.close() or {}
	}
}

// ht_ask sends a text to a port and returns the answer.
fn ht_ask(port int, text string) !string {
	mut c := net.dial_tcp('127.0.0.1:${port}')!
	defer {
		c.close() or {}
	}
	c.write_string(text)!
	mut buf := []u8{len: 100}
	n := c.read(mut buf) or { 0 }
	return buf[..n].bytestr()
}

// ht_port is a port that is free now.
fn ht_port() int {
	mut ln := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	p := ln.addr() or { panic(err) }.port() or { panic(err) }
	ln.close() or {}
	return int(p)
}

fn test_hub_candles_pages_and_beacon() {
	mut candles := net.listen_tcp(.ip, '127.0.0.1:0')!
	web_port := ht_port() // the test answers there for the served program, once it runs: the spoke starts nothing at a taken address
	ec := spawn ht_echo(mut candles, 1, 'candles')
	port := ht_port()
	mut r := ht_rig('relay', 1, {
		'jobs': Kind{
			dir:     'echo data/{id}'
			run:     'echo "\$URL" > url.txt; mkdir -p {dir}/here'
			env:     {
				'URL': 'http://127.0.0.1:${port}/{id}'
			}
			results: ['url.txt']
		}
	})!
	r.hub.close()
	r.cfg = Config{
		...r.cfg
		pages_port:   ht_port()
		find_port:    ht_port()
		candles_port: port
		candles_to:   '127.0.0.1:${candles.addr()!.port()!}'
		pages_to:     '127.0.0.1:${web_port}'
		places:       {
			'hub': 1
			'a':   2
		}
		serve:        Kind{
			needs: ['bin']
			run:   'touch started; exec sleep 600'
		}
	}
	r.start()!
	assert r.places_ready(1)
	r.hub.run_kind('jobs', ['c1'])!
	assert r.until(5, 1, 0)
	assert os.is_dir('${r.dir}/app/data/c1/here'), 'the folder printed by dir is put in run'
	assert r.lines('app/url.txt') == ['http://${r.cfg.candles_to}/c1'], 'the hub asks Candlesourcd itself'
	addr := beacon_find(hub_test_key, r.cfg.find_port, 5)!
	assert addr.ends_with(':${r.hub.port}'), addr
	assert ht_ask(r.cfg.pages_port, 'x')! == '', 'no spoke: closed at once'
	stop := chan bool{cap: 1}
	r.spokes << HtSpoke{stop, spawn spoke_run('a', fn [addr] () !string {
		return addr
	}, hub_test_key, '${r.dir}/a', 0, stop)}
	assert ht_wait(5, fn [r] () bool {
		return os.exists('${r.dir}/a/started')
	}), 'the served program runs on the spoke'
	mut web := net.listen_tcp(.ip, '127.0.0.1:${web_port}')!
	ew := spawn ht_echo(mut web, 2, 'page') // the spoke first checks that its program answers (serve.v)
	mut h := r.hub
	assert ht_wait(5, fn [mut h] () bool {
		h.mu.lock()
		defer {
			h.mu.unlock()
		}
		return h.used.len == 4
	})
	assert h.view().macs.map(it.places) == [1, 2], 'the hub, and a with its entry'
	assert h.spoke_cfg(PlaceHello{ name: 'a', cores: 8, places: 3 }, false) == SpokeCfg{port, r.cfg.pages_to, 3, true, 0, '', 0, ''}, 'asked for on the spoke'
	assert h.spoke_cfg(PlaceHello{ name: 'b', cores: 8 }, false).places == 8, 'no entry: its cores'
	assert ht_ask(port, 'NVDA')! == 'candles NVDA'
	assert ht_ask(r.cfg.pages_port, 'board')! == 'page board'
	ec.wait()
	ew.wait()
	candles.close()!
	web.close()!
	r.finish()
}

// ---- balance.v through the hub: priority, every hold reason, the stall rule, the peak memory of a job ----

// settle sets the 5 s rule of balance.v of the hub (seconds).
fn (mut r HtRig) settle(s f64) {
	mut h := r.hub
	h.mu.lock()
	h.settle_s = s
	h.mu.unlock()
}

// peaks sets the peak memory of jobs, as if measured on an earlier run.
fn (mut r HtRig) peaks(ids []string, mb int) {
	mut h := r.hub
	h.mu.lock()
	for id in ids {
		h.jobs.note_peak(id, mb)
	}
	h.mu.unlock()
}

// HtFake is a Mac of a test made of raw Links: its live connection and its places, which do what the test says.
struct HtFake {
	name string
mut:
	live   &Link = unsafe { nil }
	places []&Link
}

// fake connects a Mac `name` with n places, each ready.
fn (mut r HtRig) fake(name string, n int) !HtFake {
	mut f := HtFake{
		name: name
		live: r.link('live', name)!
	}
	for _ in 0 .. n {
		r.fake_place(mut f)!
	}
	return f
}

// fake_place adds one ready place to f.
fn (mut r HtRig) fake_place(mut f HtFake) ! {
	mut p := r.link('place', f.name)!
	p.emit(Msg{ ev: 'ready' })!
	f.places << p
}

// close ends every connection of f.
fn (mut f HtFake) close() {
	f.live.close()
	for mut p in f.places {
		p.close()
	}
}

// ht_ok is a healthy 16 GB Mac with a fan: nothing holds it back.
fn ht_ok() MacMetrics {
	return MacMetrics{
		cores:        8
		load:         1.0
		mem_free_mb:  8000
		mem_total_mb: 16384
		pressure:     1
		thermal:      0
		fan:          true
	}
}

// say sends `alive` with these metrics and running jobs, as a spoke does, and waits until the hub has it.
fn (mut r HtRig) say(mut f HtFake, mm MacMetrics, jobs []PlaceJob) ! {
	body := json2.encode(SpokeAlive{
		load:        mm.load
		mem_free_mb: mm.mem_free_mb
		jobs:        jobs
		metrics:     mm
	})
	r.say_raw(mut f, body)!
}

// say_raw sends `alive` with this body and waits until the hub has it.
fn (mut r HtRig) say_raw(mut f HtFake, body string) ! {
	f.live.emit(Msg{ ev: 'alive', body: body })!
	want := json2.encode(json2.decode[SpokeAlive](body)!)
	mut h := r.hub
	name := f.name
	assert ht_wait(2, fn [mut h, name, want] () bool {
		h.mu.lock()
		defer {
			h.mu.unlock()
		}
		m := h.macs[name] or { return false }
		return json2.encode(m.last) == want
	}), 'the hub did not get the alive of ${name}'
}

// holder is the Mac holding the job `id` (held or running), '' when none.
fn (mut r HtRig) holder(id string) string {
	mut h := r.hub
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	i := h.jobs.jobs_index(id)
	return if i >= 0 { h.jobs.all[i].mac } else { '' }
}

// held_of is the reason `spokd status` gives for the Mac `name`.
fn (mut r HtRig) held_of(name string) string {
	for m in r.hub.view().macs {
		if m.name == name {
			return m.held
		}
	}
	return '?'
}

// fake_done: the fake place p starts the job of m, then ends it well with that peak memory; it waits until it is done.
fn (mut r HtRig) fake_done(mut p Link, m Msg, peak_mb int) ! {
	p.emit(Msg{ ev: 'started', job: m.job, att: m.att })!
	p.emit(Msg{ ev: 'ready' })!
	p.emit(Msg{
		ev:   'done'
		job:  m.job
		att:  m.att
		body: json2.encode(PlaceDone{ seconds: 1, peak_mb: peak_mb })
	})!
	mut h := r.hub
	id := m.job
	assert ht_wait(2, fn [mut h, id] () bool {
		h.mu.lock()
		defer {
			h.mu.unlock()
		}
		i := h.jobs.jobs_index(id)
		return i >= 0 && h.jobs.all[i].state == .done
	}), '${id} not done'
}

fn test_hub_order_m2_then_m1_then_hub() {
	// PLAN-BALANCE.md: priority M2, m1, hub. One place each; each job goes to the first Mac by priority that has room.
	for priority in [['Tanguys-Macbook', 'm1', 'hub'], ['m1']] {
		mut r := ht_rig_order('order${priority.len}', 1, {}, priority)!
		mut m2 := r.fake('Tanguys-Macbook', 1)!
		mut m1 := r.fake('m1', 1)!
		assert r.places_ready(3)
		r.say(mut m2, ht_ok(), [])!
		r.say(mut m1, ht_ok(), [])!
		// listed first; with ['m1'] the unlisted M2 comes after m1, and the hub last because it is not listed
		want := if priority.len == 3 {
			['Tanguys-Macbook', 'm1', 'hub']
		} else {
			['m1', 'Tanguys-Macbook', 'hub']
		}
		for i, mac in want {
			id := 'o${i}'
			r.hub.add('jobs', [id])!
			assert ht_wait(2, fn [mut r, id, mac] () bool {
				return if mac == 'hub' {
					r.lines('tally').any(it.starts_with('${id} '))
				} else {
					r.holder(id) == mac
				}
			}), '${id}: expected on ${mac}, held by "${r.holder(id)}" (priority ${priority})'
		}
		// the fakes never started theirs: they are held, not run; the hub ran its own
		assert r.lines('tally').map(it.fields()[0]) == ['o2']
		m2.close()
		m1.close()
		r.finish()
	}
}

fn test_hub_each_hold_reason_and_the_peak_memory() {
	// one Mac, m1, with 2 places; the hub has none, so a job held back by a rule waits instead of going elsewhere
	mut r := ht_rig('holds', 0, {})!
	r.settle(0)
	mut m1 := r.fake('m1', 1)!
	assert r.places_ready(1)
	r.say(mut m1, ht_ok(), [])!
	// run1 runs on the first place, which asks for no next job: the second place is the only free one
	r.hub.add('jobs', ['run1'])!
	mut p0 := m1.places[0]
	run1 := ht_next(mut p0, 2)!
	assert run1.job == 'run1'
	p0.emit(Msg{ ev: 'started', job: run1.job, att: run1.att })!
	running := [PlaceJob{
		id: 'run1'
		mb: 0
	}]
	r.fake_place(mut m1)!
	mut p1 := m1.places[1]
	assert r.places_ready(1)
	cases := {
		'hot (thermal 1, no fan)':                                   MacMetrics{
			...ht_ok()
			thermal: 1
			fan:     false
		}
		'hot (thermal 2)':                                           MacMetrics{
			...ht_ok()
			thermal: 2
		}
		'memory pressure critical':                                  MacMetrics{
			...ht_ok()
			pressure: 4
		}
		// 1500 free, less 1024 that run1 (never measured = 1 GB) has yet to grow to, is under the 1024 of a new job
		'memory: 476 MB free after running jobs, job needs 1024 MB': MacMetrics{
			...ht_ok()
			mem_free_mb: 1500
		}
	}
	mut i := 0
	for why, mm in cases {
		r.say(mut m1, mm, running)!
		id := 'h${i}'
		i++
		r.hub.add('jobs', [id])!
		assert ht_wait(2, fn [mut r, why] () bool {
			return r.held_of('m1') == why
		}), 'expected "${why}", status says "${r.held_of('m1')}"'
		time.sleep(300 * time.millisecond)
		assert r.holder(id) == '', '${id} was given while m1 is held: ${why}'
		if mm.thermal > 0 {
			assert view_text(r.hub.view(), 200).contains('held: ${why}')
		}
		// the hold ends with the next `alive`: the free place gets the job, without any other event
		r.say(mut m1, ht_ok(), running)!
		m := ht_next(mut p1, 3)!
		assert m.job == id
		r.fake_done(mut p1, m, if id == 'h3' { 3000 } else { 0 })!
	}
	// the peak of h3 (3000 MB) is kept beside its usual time, saved, and is its need now: 3500 free less 1024 for run1
	mut h := r.hub
	h.mu.lock()
	assert h.jobs.peak['h3'] == 3000 && h.jobs.peak['h0'] == 0 // 0 = not measured: not stored
	h.dirty = true
	h.mu.unlock()
	h.save()
	saved := jobs_load(r.dir + '/state/jobs.json')!
	assert saved.peak['h3'] == 3000 && saved.usual['h3'] == 1
	low := MacMetrics{
		...ht_ok()
		mem_free_mb: 3500
	}
	r.say(mut m1, low, running)!
	r.hub.add('jobs', ['h3'])!
	assert ht_wait(2, fn [mut r] () bool {
		return r.held_of('m1') == 'memory: 2476 MB free after running jobs, job needs 3000 MB'
	}), r.held_of('m1')
	// run1 now holds 1000 MB of its 1024: only 24 MB still to come, so 3476 MB are free for h3
	r.say(mut m1, low, [PlaceJob{ id: 'run1', mb: 1000 }])!
	m := ht_next(mut p1, 3)!
	assert m.job == 'h3'
	r.fake_done(mut p1, m, 2900)!
	// the 5 s rule (shortened to 1.5 s): a job given just now holds the next one on a Mac that runs a job
	r.settle(1.5)
	r.say(mut m1, ht_ok(), running)!
	r.hub.add('jobs', ['g1'])!
	// h3 was given less than 1.5 s ago: g1 waits for the rule to end, then the beat wakes the free place
	g1 := ht_next(mut p1, 3)!
	assert g1.job == 'g1'
	r.fake_done(mut p1, g1, 0)!
	r.hub.add('jobs', ['g2'])!
	assert ht_wait(1, fn [mut r] () bool {
		return r.held_of('m1').starts_with('job given ')
	}), r.held_of('m1')
	g2 := ht_next(mut p1, 3)!
	assert g2.job == 'g2'
	r.fake_done(mut p1, g2, 0)!
	r.settle(0)
	// a spoke of an older version: `alive` without metrics holds nothing back, even with little free memory
	r.say_raw(mut m1, '{"load":1,"mem_free_mb":10,"jobs":[{"id":"run1","seconds":1,"line":""}],"gap_s":0}')!
	r.hub.add('jobs', ['old1'])!
	old1 := ht_next(mut p1, 2)!
	assert old1.job == 'old1'
	r.fake_done(mut p1, old1, 0)!
	// nothing runs anywhere: m1, idle and at critical pressure, still gets the job (a run never stalls)
	p0.emit(Msg{ ev: 'ready' })!
	p0.emit(Msg{ ev: 'done', job: run1.job, att: run1.att, body: json2.encode(PlaceDone{ seconds: 9 }) })!
	assert ht_wait(2, fn [mut r] () bool {
		return r.hub.view().left == 0
	})
	r.say(mut m1, MacMetrics{ ...ht_ok(), pressure: 4, thermal: 3 }, [])!
	r.hub.add('jobs', ['s1'])!
	assert ht_wait(3, fn [mut r] () bool {
		return r.holder('s1') == 'm1'
	}), 's1 stalled'
	m1.close()
	r.finish()
}

// test_hub_the_cleanup_runs_on_a_spoke_after_its_jobs_never_on_the_hub checks W6 of PLAN-BALANCE.md through the real hub and
// spoke: the "cleanup" of the configuration reaches the spoke in `config`, runs there after its jobs (at most one per job,
// one at a time), with its output in ~/.spokd/logs/<name>/cleanup.log; the hub, which runs jobs too, never runs it.
fn test_hub_the_cleanup_runs_on_a_spoke_after_its_jobs_never_on_the_hub() {
	mut r := ht_rig_order('cleanup', 1, {}, ['a'])!
	r.hub.close() // the cleanup is part of the configuration: start again with it
	r.cfg = Config{
		...r.cfg
		cleanup: 'echo cleaned by \$PPID; sleep 0.2'
	}
	r.start()!
	r.settle(0)
	assert r.hub.spoke_cfg(PlaceHello{ name: 'hub', cores: 2 }, true).cleanup == '', 'the hub is told none'
	r.spoke('a', 1)
	assert r.places_ready(2)
	ids := ['c1', 'c2', 'c3', 'c4', 'c5', 'c6']
	r.hub.add('jobs', ids)!
	assert r.until(30, ids.len, 0)
	on_a := r.lines('tally').filter(it.fields()[1].starts_with('${r.dir}/a')).len
	log := '${r.dir}/.spokd/logs/a/cleanup.log'
	assert on_a > 0, 'the spoke ran no job'
	assert ht_wait(3, fn [log] () bool {
		return (os.read_file(log) or { '' }).contains('cleaned by')
	}), 'no cleanup on the spoke'
	n := (os.read_file(log) or { '' }).split_into_lines().filter(it.starts_with('cleaned by')).len
	assert n >= 1 && n <= on_a, '${n} cleanups for ${on_a} jobs on a'
	assert !os.exists('${r.dir}/.spokd/logs/hub/cleanup.log'), 'the hub ran the cleanup'
	r.finish()
}

// ---- the load rule and `spokd run --first` through the hub (asked 2026-12-24) ----

// test_hub_a_mac_over_its_cores_takes_no_new_job_beside_a_running_one checks the load rule through the real hub: a Mac that
// runs nothing takes a job whatever its load (the stall rule); one that runs a job gets no new one on a free place while its
// 1-minute load is above its cores, and `spokd status` says why; equal to its cores, or cores unknown, it does. A job held
// behind a running one is held there by the load rule instead (it starts nothing more), and is not taken back for a free
// place of that Mac until its load goes down.
fn test_hub_a_mac_over_its_cores_takes_no_new_job_beside_a_running_one() {
	mut r := ht_rig('cpu', 0, {})!
	r.settle(0)
	mut m1 := r.fake('m1', 1)!
	assert r.places_ready(1)
	busy := MacMetrics{
		...ht_ok()
		load:  9.5
		cores: 8
	}
	r.say(mut m1, busy, [])!
	// 1. it runs nothing: it takes run1 despite its load
	r.hub.add('jobs', ['run1'])!
	mut p0 := m1.places[0]
	run1 := ht_next(mut p0, 2)!
	assert run1.job == 'run1'
	p0.emit(Msg{ ev: 'started', job: run1.job, att: run1.att })!
	running := [PlaceJob{
		id: 'run1'
		mb: 0
	}]
	r.fake_place(mut m1)!
	mut p1 := m1.places[1]
	assert r.places_ready(1)
	r.say(mut m1, busy, running)!
	// 2. it runs run1: c1 waits, the status says why
	r.hub.add('jobs', ['c1'])!
	assert ht_wait(2, fn [mut r] () bool {
		return r.held_of('m1') == 'cpu: load 9.5 above 8 cores'
	}), 'status says "${r.held_of('m1')}"'
	assert view_text(r.hub.view(), 200).contains('held: cpu: load 9.5 above 8 cores')
	time.sleep(300 * time.millisecond)
	assert r.holder('c1') == '', 'c1 was given to a Mac over its cores'
	// equal to its cores is not above: the next `alive` gives it
	r.say(mut m1, MacMetrics{ ...busy, load: 8.0 }, running)!
	c1 := ht_next(mut p1, 3)!
	assert c1.job == 'c1'
	r.fake_done(mut p1, c1, 0)!
	// 3. cores unknown (an older spoke): the rule is skipped
	r.say(mut m1, MacMetrics{ ...busy, cores: 0 }, running)!
	r.hub.add('jobs', ['c2'])!
	c2 := ht_next(mut p1, 3)!
	assert c2.job == 'c2'
	r.fake_done(mut p1, c2, 0)!
	// 4. over its cores again: x1 cannot go to the free place p1, so p0 holds it behind run1 (that adds no work)
	r.say(mut m1, busy, running)!
	p0.emit(Msg{ ev: 'ready' })!
	r.hub.add('jobs', ['x1'])!
	x1 := ht_next(mut p0, 3)!
	assert x1.job == 'x1'
	// nothing waits and p1 is free, but taking x1 back for it would run two jobs at once on m1: no `release`
	mut live := m1.live
	if m := ht_next_live(mut live, 2) {
		assert false, 'the hub sent ${m.ev} ${m.job} to a Mac over its cores'
	}
	assert r.holder('x1') == 'm1'
	// the load goes down: x1 is asked back and goes to the free place
	r.say(mut m1, MacMetrics{ ...busy, load: 2.0 }, running)!
	rel := ht_next_live(mut live, 3)!
	assert rel.ev == 'release' && rel.job == 'x1'
	live.emit(Msg{ ev: 'released', job: x1.job, att: x1.att })!
	again := ht_next(mut p1, 3)!
	assert again.job == 'x1'
	m1.close()
	r.finish()
}

// test_hub_run_first_goes_before_the_rest_also_after_a_restart checks `spokd run --first` through the hub: the event
// `run_first` of the command line adds its jobs as first ones; they are handed out before the jobs of an earlier batch
// without the flag, even longer ones, longest first among themselves, and the order survives a restart (the saved list).
fn test_hub_run_first_goes_before_the_rest_also_after_a_restart() {
	mut r := ht_rig('first', 0, {})!
	mut h := r.hub
	h.mu.lock()
	h.jobs.usual = {
		'n1': 900.0
		'n2': 800.0
		'f1': 10.0
		'f2': 20.0
	}
	h.mu.unlock()
	r.hub.add('jobs', ['n1', 'n2'])!
	mut u := r.link('user', '')!
	u.emit(Msg{ ev: 'run_first', body: '{"kind":"jobs","ids":["f1","f2","n2"]}' })!
	ok := u.next(3)!
	assert ok.ev == 'ok' && ok.body == '{"added":2}', ok.body
	u.close()
	// the list saved by close keeps the flag; n2, already waiting, became a first one
	r.hub.close()
	saved := jobs_load('${r.dir}/state/jobs.json')!
	assert saved.all.filter(it.first).map(it.id) == ['n2', 'f1', 'f2']
	r.start()!
	r.settle(0)
	mut m1 := r.fake('m1', 1)!
	mut p := m1.places[0]
	mut order := []string{}
	for _ in 0 .. 4 {
		m := ht_next(mut p, 3)!
		order << m.job
		r.fake_done(mut p, m, 0)!
	}
	assert order == ['n2', 'f2', 'f1', 'n1']
	m1.close()
	r.finish()
}

// test_hub_a_first_job_held_behind_a_running_one_goes_before_a_waiting_one checks that a `--first` job held behind a
// running one is preferred as a waiting one would be: a free place does not take the waiting job without the flag; the hub
// asks the holder to give the first one back, and the free place gets it.
fn test_hub_a_first_job_held_behind_a_running_one_goes_before_a_waiting_one() {
	mut r := ht_rig('firstheld', 0, {})!
	r.settle(0)
	mut m1 := r.fake('m1', 1)!
	assert r.places_ready(1)
	r.say(mut m1, ht_ok(), [])!
	r.hub.add('jobs', ['run1'])!
	mut p0 := m1.places[0]
	run1 := ht_next(mut p0, 2)!
	p0.emit(Msg{ ev: 'started', job: run1.job, att: run1.att })!
	p0.emit(Msg{ ev: 'ready' })!
	r.hub.add_as('jobs', ['f1'], true)!
	f1 := ht_next(mut p0, 3)!
	assert f1.job == 'f1' // held behind run1: no free place
	r.hub.add('jobs', ['n1'])!
	time.sleep(200 * time.millisecond)
	assert r.holder('n1') == ''
	// a free place comes: it asks f1 back instead of taking n1
	r.fake_place(mut m1)!
	mut p1 := m1.places[1]
	mut live := m1.live
	rel := ht_next_live(mut live, 3)!
	assert rel.ev == 'release' && rel.job == 'f1', '${rel.ev} ${rel.job}'
	assert r.holder('n1') == '', 'n1 was given before the --first job'
	live.emit(Msg{ ev: 'released', job: f1.job, att: f1.att })!
	got := ht_next(mut p1, 3)!
	assert got.job == 'f1'
	r.fake_done(mut p1, got, 0)!
	n1 := ht_next(mut p1, 3)!
	assert n1.job == 'n1'
	m1.close()
	r.finish()
}

// ht_next_live is the next message of a live connection that is not `alive` or the `config` it got first.
fn ht_next_live(mut l Link, s int) !Msg {
	end := place_now() + s
	for place_now() < end {
		m := ht_next(mut l, 1) or { continue }
		if m.ev != 'config' {
			return m
		}
	}
	return error('nothing in ${s} s')
}
