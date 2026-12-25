// web_state_test.v: tests of web_state.v without a running hub: the ring, the counts against Hub.view, the queue order, the
// JSON writer (numbers, strings, null action, every key). The hub's own state test is in web_test.v.
module main

import math
import x.json2

// ws_hub is a hub record with a list, not started: enough for the functions that read it under its mutex.
fn ws_hub(jobs []Job) &Hub {
	mut h := &Hub{}
	h.jobs = Jobs{
		all: jobs
	}
	h.hist = &WebHist{}
	return h
}

fn test_web_ring_keeps_at_most_120_points_oldest_first() {
	mut r := WebHist{}
	for i in 0 .. 300 {
		r.push_run(WebRunPt{
			t:       f64(i)
			waiting: i
		})
	}
	assert r.n == 120
	mut h := ws_hub([])
	h.hist = &r
	mut s := WebSnap{}
	h.web_hist_copy(mut s)
	assert s.hist_run.len == 120
	assert s.hist_run[0].waiting == 180 && s.hist_run[119].waiting == 299, 'oldest first, newest last'
}

fn test_web_ring_keeps_16_macs_and_drops_the_one_gone_longest() {
	mut r := WebHist{}
	for i in 0 .. 16 {
		r.push_mac('m${i:02}', WebMacPt{
			t: f64(100 + i)
		})
	}
	for k in 0 .. 130 {
		r.push_mac('m05', WebMacPt{
			t:       f64(200 + k)
			running: k
		})
	}
	r.push_mac('new', WebMacPt{
		t: 400
	}) // m00 was seen longest ago: its slot goes
	mut h := ws_hub([])
	h.hist = &r
	mut s := WebSnap{}
	h.web_hist_copy(mut s)
	assert s.hist_names.len == 16
	assert 'm00' !in s.hist_names && 'new' in s.hist_names
	i := s.hist_names.index('m05')
	assert s.hist_macs[i].len == 120 && s.hist_macs[i][119].running == 129
	assert s.hist_names == s.hist_names.sorted(), 'by name'
}

fn test_web_sample_runs_every_5th_beat_only_when_on() {
	mut off := &Hub{}
	off.web_sample() // web app off: nothing, no crash
	mut h := ws_hub([Job{
		id:    'w'
		state: .waiting
	}])
	for _ in 0 .. 12 {
		h.web_sample()
	}
	assert h.hist.n == 2, '12 beats = 2 samples'
	assert h.hist.run[0].waiting == 1
}

fn test_web_counts_are_those_of_view() {
	mut h := ws_hub([
		Job{
			id:    'oldfail'
			state: .failed
			since: 1
		},
		Job{
			id:    'old'
			state: .done
			since: 1
		},
		Job{
			id:    'a'
			kind:  'k1'
			state: .done
			since: 20
		},
		Job{
			id:    'b'
			kind:  'k2'
			state: .failed
			since: 20
			why:   'x'
		},
		Job{
			id:    'c'
			kind:  'k1'
			state: .waiting
		},
		Job{
			id:    'd'
			kind:  'k1'
			state: .held
			mac:   'm1'
		},
		Job{
			id:    'e'
			kind:  'k1'
			state: .running
			mac:   'hub'
		},
	])
	h.memo.since = 10
	v := h.view()
	h.mu.lock()
	c := h.web_counts()
	h.mu.unlock()
	assert c.done == v.done && c.failed == v.failed && c.left == v.left
	assert c.kinds.join(', ') == v.kind
	assert c.waiting == 1 && c.held == 1 && c.running == 1

	// the list of each state has as many jobs as its counter, the older run left out
	for state, n in {
		'done':    c.done
		'running': c.running
		'waiting': c.waiting
		'held':    c.held
		'failed':  c.failed
	} {
		body := h.web_jobs('state=${state}').body
		doc := json2.decode[json2.Any](body) or { panic(body) }
		assert (doc.as_map()['total'] or { json2.null }).int() == n, state
	}
}

fn test_web_queue_order_is_the_hand_out_order() {
	mut jobs := []Job{}
	for id in ['short', 'unknown1', 'long', 'first-short', 'unknown2', 'running'] {
		jobs << Job{
			id:    id
			state: if id == 'running' { JobState.running } else { JobState.waiting }
			first: id.starts_with('first')
		}
	}
	mut h := ws_hub(jobs)
	h.jobs.usual = {
		'short':       5.0
		'long':        50.0
		'first-short': 1.0
		'running':     99.0
	}
	h.mu.lock()
	order := h.web_queue_order().map(h.jobs.all[it].id)
	// the list takes the same one first, each time the first is taken
	mut want := []string{}
	mut copy := Jobs{
		all:   h.jobs.all.clone()
		usual: h.jobs.usual.clone()
	}
	for {
		j := copy.take('hub', true, 0) or { break }
		want << j.id
	}
	h.mu.unlock()
	assert order == ['first-short', 'unknown1', 'unknown2', 'long', 'short']
	assert order == want
}

fn test_web_numbers_and_strings() {
	assert web_num(1798189572.4) == '1798189572.4'
	assert web_num(7.9) == '7.9'
	assert web_num(0) == '0'
	assert web_num(-0.0001) == '0'
	assert web_num(12) == '12'
	assert web_num(0.1234) == '0.123'
	assert web_num(math.nan()) == '0'
	assert web_num(math.inf(1)) == '0'
	mut s := WebSnap{}
	s.fails << WebFail{
		id:    'x\x1b[31m"y\\'
		stage: 'job'
		why:   '<b>' + 'é'.repeat(400)
	}
	out := web_encode(s)
	doc := json2.decode[json2.Any](out) or { panic('not JSON: ${out}') }
	f := (doc.as_map()['failures'] or { json2.null }).as_array()[0].as_map()
	assert (f['id'] or { '' }).str() == 'x[31m"y\\', 'control characters removed, quotes kept'
	why := (f['why'] or { '' }).str()
	assert why.runes().len == 300 && why.starts_with('<b>')
	assert !out.contains('<'), 'no markup in the JSON text'
}

fn test_web_encode_has_every_key_and_a_null_action() {
	mut s := WebSnap{}
	s.macs << WebMac{
		name:    'm1'
		serving: true
		links:   0
	}
	out := web_encode(s)
	doc := (json2.decode[json2.Any](out) or { panic('not JSON: ${out}') }).as_map()
	assert doc.keys() == ['now', 'hub_started', 'web_version', 'memory_only_note', 'run', 'kinds',
		'priority', 'priority_config', 'queue_total', 'queue', 'macs', 'failures', 'action', 'history']
	assert (doc['action'] or { 1 }) is json2.Null
	m := (doc['macs'] or { json2.null }).as_array()[0].as_map()
	serve := (m['serve'] or { json2.null }).as_map()
	assert (serve['state'] or { '' }).str() == 'starting', 'a serve connection with no ready link'
	s.action = WebDone{
		seq:     3
		what:    'run'
		state:   'ok'
		message: '12 jobs added'
		started: 5
		ended:   6.5
	}
	a := (json2.decode[json2.Any](web_encode(s)) or { panic(err) }).as_map()['action'] or { json2.null }
	am := a.as_map()
	assert (am['seq'] or { 0 }).int() == 3 && (am['message'] or { '' }).str() == '12 jobs added'
	assert (am['ended'] or { 0 }).f64() == 6.5
}
