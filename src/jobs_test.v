// Tests of jobs.v: order, one holder per job, retry on the hub, lost Macs, restart, and 20,000 random operations.
module main

import os
import rand
import x.json2

fn jt_find(j Jobs, id string) Job {
	for x in j.all {
		if x.id == id {
			return x
		}
	}
	panic('job ${id} not found')
}

fn jt_count(j Jobs, st JobState) int {
	mut n := 0
	for x in j.all {
		if x.state == st {
			n++
		}
	}
	return n
}

fn test_add_no_duplicate() ! {
	mut j := Jobs{}
	j.add('study', ['a', 'b'])
	j.add('study', ['a', 'c'])
	assert j.all.len == 3
	j.take('m1', false, 1.0) or { panic('none') }
	j.add('study', ['a', 'b']) // held and waiting: not added twice
	assert j.all.len == 3
}

fn test_longest_first_unknown_before_known() ! {
	mut j := Jobs{}
	j.usual = {
		'short': 5.0
		'long':  500.0
		'mid':   50.0
	}
	j.add('study', ['short', 'new', 'long', 'mid'])
	order := [j.take('m', false, 0)?.id, j.take('m', false, 0)?.id, j.take('m', false, 0)?.id,
		j.take('m', false, 0)?.id]
	assert order == ['new', 'long', 'mid', 'short']
	assert j.take('m', false, 0) == none
}

fn test_two_macs_never_same_job() ! {
	mut j := Jobs{}
	j.add('s', ['a', 'b'])
	x := j.take('m1', false, 0)?
	y := j.take('m2', false, 0)?
	assert x.id != y.id
	assert x.att == 1
	assert j.take('m3', false, 0) == none
}

fn test_started_and_late_attempts() ! {
	mut j := Jobs{}
	j.add('s', ['a'])
	x := j.take('m1', false, 1.0)?
	assert !j.started('a', x.att + 1, 2.0)
	assert j.started('a', x.att, 2.0)
	assert jt_find(j, 'a').state == .running
	assert !j.finished('a', x.att + 5, true, '', 3.0, false)
	assert jt_find(j, 'a').state == .running
}

fn test_good_finish_updates_usual() ! {
	mut j := Jobs{}
	j.add('s', ['a'])
	x := j.take('m1', false, 0)?
	assert j.finished('a', x.att, true, '', 12.5, false)
	assert jt_find(j, 'a').state == .done
	assert j.usual['a'] == 12.5
	assert !j.finished('a', x.att, true, '', 99.0, false) // second result ignored
	assert j.usual['a'] == 12.5
}

fn test_failure_on_spoke_retries_on_hub_once() ! {
	mut j := Jobs{}
	j.add('s', ['a'])
	x := j.take('m1', false, 0)?
	assert j.finished('a', x.att, false, 'boom', 1.0, false)
	w := jt_find(j, 'a')
	assert w.state == .waiting && w.hub_only
	assert j.take('m2', false, 1.0) == none // a spoke may not take it
	y := j.take('hub', true, 1.0)?
	assert y.att == 2
	assert j.finished('a', y.att, false, 'boom hub', 1.0, true)
	f := jt_find(j, 'a')
	assert f.state == .failed && f.why == 'boom hub'
}

fn test_second_spoke_failure_is_final_even_if_taken_by_hub_only_flag() ! {
	mut j := Jobs{}
	j.add('s', ['a'])
	mut x := j.take('m1', false, 0)?
	j.finished('a', x.att, false, 'one', 1.0, false)
	x = j.take('hub', true, 0)?
	j.finished('a', x.att, false, 'two', 1.0, true)
	assert jt_find(j, 'a').why == 'two'
	assert jt_find(j, 'a').state == .failed
}

fn test_failure_on_hub_is_final() ! {
	mut j := Jobs{}
	j.add('s', ['a'])
	x := j.take('hub', true, 0)?
	assert j.finished('a', x.att, false, 'bad', 1.0, true)
	assert jt_find(j, 'a').state == .failed
}

fn test_lost_is_not_a_failure() ! {
	mut j := Jobs{}
	j.add('s', ['a', 'b'])
	x := j.take('m1', false, 0)?
	j.started(x.id, x.att, 1.0)
	y := j.take('m1', false, 0)?
	j.lost('m1')
	assert jt_count(j, .waiting) == 2
	for t in j.all {
		assert !t.hub_only
		assert t.mac == ''
	}
	assert !j.finished(y.id, y.att, true, '', 1.0, false) // late result of a lost Mac
	z := j.take('m2', false, 0)?
	assert z.att == 2
}

fn test_released_and_to_release() ! {
	mut j := Jobs{}
	j.add('s', ['a', 'b'])
	x := j.take('m1', false, 0)?
	y := j.take('m1', false, 0)?
	assert j.to_release('m1') == none // nothing held by another Mac
	r := j.to_release('m2')?
	assert r.mac == 'm1'
	j.add('s', ['c'])
	assert j.to_release('m2') == none // something waits
	j.take('m2', false, 0)?
	j.released(x.id, x.att + 1) // old attempt: ignored
	j.released(x.id, x.att)
	assert jt_find(j, x.id).state == .waiting
	assert jt_find(j, y.id).state == .held
}

fn test_save_load_restart() ! {
	dir := os.join_path(os.temp_dir(), 'spokd_jobs_test_${os.getpid()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	path := os.join_path(dir, 'jobs.json')
	mut j := Jobs{}
	j.add('s', ['a', 'b', 'c', 'd'])
	a := j.take('m1', false, 0)?
	b := j.take('m1', false, 0)?
	j.started(b.id, b.att, 1.0)
	c := j.take('hub', true, 0)?
	j.finished(c.id, c.att, true, '', 7.0, true)
	j.save(path)!
	assert !os.exists(path + '.tmp')
	l := jobs_load(path)!
	assert l.all.len == 4
	assert l.usual[c.id] == 7.0
	assert jt_find(l, c.id).state == .done
	assert jt_find(l, a.id).state == .waiting
	assert jt_find(l, b.id).state == .waiting
	assert jt_find(l, a.id).mac == ''
	assert jt_find(l, a.id).att == a.att
	assert jt_load_missing(dir)
}

fn jt_load_missing(dir string) bool {
	jobs_load(os.join_path(dir, 'nope.json')) or { return true }
	return false
}

// jt_check verifies the invariants after one operation.
fn jt_check(j Jobs, added map[string]bool, atts map[string]int, step int) {
	mut seen := map[string]bool{}
	for x in j.all {
		assert x.id !in seen, 'step ${step}: ${x.id} twice'
		seen[x.id] = true
		match x.state {
			.held, .running {
				assert x.mac != '', 'step ${step}: held without Mac'
			}
			else {
				assert x.mac == '', 'step ${step}: ${x.id} ${x.state} has Mac ${x.mac}'
			}
		}
		assert x.att >= atts[x.id], 'step ${step}: attempt went back'
	}
	assert seen.len == added.len, 'step ${step}: a job disappeared'
	for id, _ in added {
		assert id in seen
	}
}

fn test_random_operations() ! {
	mut rng := rand.new_default(seed_: [u32(42), 7])
	macs := ['hub', 'm1', 'm2']
	mut j := Jobs{}
	mut added := map[string]bool{}
	mut atts := map[string]int{}
	mut next_id := 0
	for step in 0 .. 20000 {
		mac := macs[rng.intn(3)!]
		is_hub := mac == 'hub'
		match rng.intn(9)! {
			0 {
				ids := [rng.intn(40)!, rng.intn(40)!].map('j${it}')
				j.add('s', ids)
				for id in ids {
					added[id] = true
				}
				next_id++
			}
			1, 2 {
				if t := j.take(mac, is_hub, f64(step)) {
					assert t.att == atts[t.id] + 1, 'step ${step}: attempt not +1'
					assert t.mac == mac
					assert is_hub || !t.hub_only
				}
			}
			3 {
				x := j.all[rng.intn(j.all.len + 1)! % (j.all.len + 1)] or { Job{} }
				j.started(x.id, x.att - rng.intn(2)!, f64(step))
			}
			4, 5 {
				x := j.all[rng.intn(j.all.len + 1)! % (j.all.len + 1)] or { Job{} }
				ok := rng.intn(3)! != 0
				j.finished(x.id, x.att - rng.intn(2)!, ok, 'r', f64(rng.intn(100)!), is_hub)
			}
			6 {
				x := j.all[rng.intn(j.all.len + 1)! % (j.all.len + 1)] or { Job{} }
				j.released(x.id, x.att - rng.intn(2)!)
			}
			7 {
				j.lost(mac)
			}
			else {
				if t := j.to_release(mac) {
					assert t.mac != mac
					assert t.state == .held
					assert is_hub || !t.hub_only
					assert j.all.filter(it.state == .waiting && (is_hub || !it.hub_only)).len == 0
				}
			}
		}
		for x in j.all {
			atts[x.id] = x.att
		}
		jt_check(j, added, atts, step)
	}
	// The list always ends when Macs keep working: the hub and a spoke take and finish everything.
	mut guard := 0
	for jt_count(j, .waiting) + jt_count(j, .held) + jt_count(j, .running) > 0 {
		guard++
		assert guard < 10000, 'the list does not end'
		j.lost('m2') // a Mac that held jobs is gone
		for m in ['hub', 'm1'] {
			if t := j.take(m, m == 'hub', 0) {
				j.started(t.id, t.att, 0)
				j.finished(t.id, t.att, guard % 2 == 0, 'drain', 1.0, m == 'hub')
			}
		}
		// held by the Mac that is no longer taking: release by loss
		j.lost('hub')
		j.lost('m1')
	}
	jt_check(j, added, atts, -1)
	assert jt_count(j, .done) + jt_count(j, .failed) == added.len
}

// jt_hub_only makes a list where job `h` has failed once on a spoke (so it waits for the hub only).
fn jt_hub_only(mut j Jobs) {
	j.add('s', ['h'])
	t := j.take('m3', false, 0) or { panic('nothing to take') }
	assert j.finished(t.id, t.att, false, 'boom', 1.0, false)
	assert jt_find(j, 'h').hub_only && jt_find(j, 'h').state == .waiting
}

// test_to_release_ignores_a_waiting_hub_only_job: a job waiting for the hub only does not stop the
// release of a held job to a spoke (but the hub itself still sees that something waits for it).
fn test_to_release_ignores_a_waiting_hub_only_job() ! {
	mut j := Jobs{}
	jt_hub_only(mut j)
	j.add('s', ['a'])
	a := j.take('m1', false, 0)? // a is taken by a spoke; h is never offered to it
	assert a.id == 'a'
	r := j.to_release('m2')?
	assert r.id == 'a' && r.mac == 'm1'
	assert j.to_release('hub') == none
}

// test_to_release_never_offers_a_hub_only_job_to_a_spoke: a hub-only job held by the hub stays there.
fn test_to_release_never_offers_a_hub_only_job_to_a_spoke() ! {
	mut j := Jobs{}
	jt_hub_only(mut j)
	h := j.take('hub', true, 0)?
	assert h.id == 'h'
	assert j.to_release('m2') == none
	// a normal job held by the hub is still offered
	j.add('s', ['n'])
	n := j.take('hub', true, 0)?
	assert n.id == 'n'
	assert j.to_release('m2')?.id == 'n'
}

// test_peek_is_what_take_gives checks that peek names the job take hands out, and changes nothing.
fn test_peek_is_what_take_gives() {
	mut j := Jobs{}
	j.add('k', ['a', 'b', 'c'])
	j.usual['b'] = 50
	j.usual['c'] = 10
	p := j.peek(false) or { panic('none') }
	assert p.id == 'a' // never measured counts as longest
	assert j.all.all(it.state == .waiting)
	t := j.take('m1', false, 1.0) or { panic('none') }
	assert t.id == p.id
	assert (j.peek(false) or { panic('none') }).id == 'b'
	j.finished('a', t.att, false, 'boom', 1.0, false) // back for the hub only
	assert (j.peek(false) or { panic('none') }).id == 'b'
	assert (j.peek(true) or { panic('none') }).id == 'a'
	mut empty := Jobs{}
	assert empty.peek(true) == none
}

// test_peak_kept_and_saved checks the peak memory beside the usual time: 0 keeps the earlier one, it is saved, and a
// list saved by an older hub (no "peak") loads with none.
fn test_peak_kept_and_saved() {
	mut j := Jobs{}
	j.note_peak('a', 2600)
	j.note_peak('a', 0)
	j.note_peak('a', -1)
	assert j.peak['a'] == 2600
	j.note_peak('a', 150)
	assert j.peak['a'] == 150
	path := os.join_path(os.temp_dir(), 'spokd-jobs-peak-${os.getpid()}.json')
	defer {
		os.rm(path) or {}
	}
	j.save(path)!
	assert jobs_load(path)!.peak['a'] == 150
	os.write_file(path, '{"all":[],"usual":{"a":3.5}}')!
	old := jobs_load(path)!
	assert old.usual['a'] == 3.5 && old.peak.len == 0
}

// test_first_jobs_go_before_the_rest checks `spokd run --first`: those jobs are handed out before every job without the
// flag, also one added earlier and longer, longest first among themselves; an id already waiting becomes a first one
// without being added twice; the flag is saved, and a list saved by an older hub (no "first") loads with none.
fn test_first_jobs_go_before_the_rest() {
	mut j := Jobs{}
	j.usual = {
		'long':    500.0
		'w':       400.0
		'f_long':  50.0
		'f_short': 5.0
	}
	j.add('s', ['long', 'w', 'new'])
	j.add_as('s', ['f_short', 'f_long'], true)
	j.add_as('s', ['w'], true)
	assert j.all.len == 5
	assert (j.peek(false) or { panic('none') }).id == 'w'
	path := os.join_path(os.temp_dir(), 'spokd-jobs-first-${os.getpid()}.json')
	defer {
		os.rm(path) or {}
	}
	j.save(path)!
	mut l := jobs_load(path)!
	assert l.all.filter(it.first).map(it.id) == ['w', 'f_short', 'f_long']
	mut order := []string{}
	for _ in 0 .. 5 {
		order << (l.take('m', false, 0) or { panic('none') }).id
	}
	assert order == ['w', 'f_long', 'f_short', 'new', 'long']
	// a finished job added again without the flag is a plain one
	l.finished('w', 1, true, '', 1.0, false)
	l.add('s', ['w'])
	assert !l.all[l.jobs_index('w')].first
	// an older list: the same text without the field
	text := json2.encode(Jobs{
		all: [Job{
			id:   'a'
			kind: 's'
		}]
	})
	assert text.contains('"first":false')
	os.write_file(path, text.replace(',"first":false', ''))!
	old := jobs_load(path)!
	assert old.all.len == 1 && !old.all[0].first && (old.peek(false) or { panic('none') }).id == 'a'
}

fn test_runs_are_capped_saved_and_an_older_list_loads() {
	mut j := Jobs{}
	for i in 0 .. jobs_runs_max + 3 {
		j.add('k', ['j${i}'])
		t := j.take('m1', false, 1) or { panic('nothing') }
		assert j.finished(t.id, t.att, true, '', 2, false)
		j.note_end(t.id, t.mac, 2, f64(i + 10))
	}
	assert j.runs.len == jobs_runs_max
	assert j.runs[0].id == 'j3'
	// a failure on a spoke goes back: not an end; on the hub it is one, but no run
	j.add('k', ['x'])
	mut t := j.take('m1', false, 1) or { panic('nothing') }
	j.finished('x', t.att, false, 'no', 1, false)
	j.note_end('x', 'm1', 1, 5)
	assert j.all.last().ended == 0
	t = j.take('hub', true, 1) or { panic('nothing') }
	j.finished('x', t.att, false, 'no', 1, true)
	j.note_end('x', 'hub', 1, 6)
	assert j.all.last().ran == 'hub' && j.all.last().ended == 6
	assert j.runs.len == jobs_runs_max
	path := os.join_path(os.temp_dir(), 'spokd-runs-${os.getpid()}.json')
	defer {
		os.rm(path) or {}
	}
	j.save(path)!
	back := jobs_load(path)!
	assert back.runs == j.runs
	assert back.all[0].ran == 'm1' && back.all[0].seconds == 2
	os.write_file(path, '{"all":[{"id":"a","kind":"k","state":"done"}],"usual":{"a":3}}')!
	old := jobs_load(path)!
	assert old.runs.len == 0 && old.all[0].ended == 0
}
