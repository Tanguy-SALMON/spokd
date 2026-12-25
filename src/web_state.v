// web_state.v: the body of GET /api/state (web/CONTRACT.md section 5) and the history ring. Built only from what the hub already
// holds: the list, the memo, the Macs (their last `alive`), the places, the `serve` connections, the page relay, the failed
// `after`. What is under h.mu is copied under it, then the page relay under its own mutex, then the last action under the web
// mutex; nothing is encoded or written while a mutex is held. The JSON is written by hand: fixed key order, every key present.
// The ring (WebHist) is preallocated, sampled every 5th beat (hub.v beat), memory only. Tests: src/web_state_test.v.
module main

import math
import strings

// Version of the shape of /api/state; bumped when CONTRACT.md changes it incompatibly.
const web_version = 1

// Shown by the page next to the pause and priority controls.
const web_memory_note = 'Pause and priority are kept in memory only: a restart of the hub resets them.'

// Waiting jobs listed in `queue`, at most (queue_total counts them all).
const web_queue_shown = 50

// Failures listed, at most.
const web_fails_max = 200

// A text that came from a program or a spoke is cut to this many characters.
const web_text_max = 300

// Points kept per ring: 120 x 5 s = 10 minutes.
const web_hist_n = 120

// Macs kept in the ring; the one gone longest is dropped first.
const web_hist_macs = 16

// The ring is sampled every this many beats (one beat a second).
const web_hist_every = 5

// WebRunPt is one sample of the run: [t, waiting, held, running, done, failed].
struct WebRunPt {
	t       f64
	waiting int
	held    int
	running int
	done    int
	failed  int
}

// WebMacPt is one sample of a connected Mac: [t, load, running jobs, mem_free_mb].
struct WebMacPt {
	t       f64
	load    f64
	running int
	mem     int
}

// WebMacRing is the ring of one Mac; name '' = a free slot. seen = the time of its last sample.
struct WebMacRing {
mut:
	name string
	seen f64
	n    int
	head int
	pts  [web_hist_n]WebMacPt
}

// WebSlot is a used slot of the ring, to list the Macs by name.
struct WebSlot {
	name string
	idx  int
}

// WebHist is the whole ring, guarded by h.mu. beats counts the beats, to sample every 5th.
@[heap]
struct WebHist {
mut:
	beats int
	n     int
	head  int
	run   [web_hist_n]WebRunPt
	macs  [web_hist_macs]WebMacRing
}

// WebCounts are the counts of the run: done, failed and left as Hub.view, waiting, held and running over the whole list, and
// the kinds of the current run in the order view finds them.
struct WebCounts {
mut:
	kinds   []string
	done    int
	failed  int
	left    int
	waiting int
	held    int
	running int
}

// WebQ is one waiting job, with its index in the list for a stable order.
struct WebQ {
	idx   int
	first bool
	usual f64
}

// WebJob is one running job of a Mac.
struct WebJob {
	id      string
	kind    string
	seconds f64
	usual   f64
	line    string
	mb      int
}

// WebMac is one Mac of the state, copied under h.mu; the page relay part is filled after.
struct WebMac {
mut:
	name        string
	label       string // spokd.json "labels", else the name: what the page shows (the name stays the identifier)
	is_hub      bool
	connected   bool
	away_since  string
	paused      bool
	rank        int
	places      int
	free_places int
	cores       int
	load        f64
	mem_free_mb int
	mem_total   int
	pressure    int
	thermal     int
	fan         bool
	gap_s       f64
	held        string
	running     []WebJob
	holding     []string
	serving     bool // a `serve` connection is open (a spoke, with `serve` in the configuration)
	links       int
	busy        int
}

// WebFail is one failure: stage "job" (a job of the current run) or "after" (h.bad).
struct WebFail {
	id    string
	kind  string
	mac   string
	stage string
	why   string
}

// WebSnap is everything /api/state shows, copied out of the hub.
struct WebSnap {
mut:
	now          f64
	started      f64
	counts       WebCounts
	stopped      bool
	since        f64
	kinds        []string
	lists        []bool
	priority     []string
	priority_cfg []string
	queue_total  int
	queue        []Job
	usual        []f64
	peak         []int
	macs         []WebMac
	fails        []WebFail
	action       WebDone
	hist_run     []WebRunPt
	hist_names   []string
	hist_macs    [][]WebMacPt
}

// web_in_run: whether a job belongs to the current run (a live one always does). The counters and /api/jobs share it, so
// the list of a state has as many jobs as its card says.
fn (h &Hub) web_in_run(j Job) bool {
	return jobs_active(j.state) || j.since >= h.memo.since
}

// web_counts counts the list. The mutex is held by the caller.
fn (h &Hub) web_counts() WebCounts {
	mut c := WebCounts{}
	for j in h.jobs.all {
		match j.state {
			.waiting { c.waiting++ }
			.held { c.held++ }
			.running { c.running++ }
			else {}
		}
		if !h.web_in_run(j) {
			continue // an earlier run
		}
		if j.kind !in c.kinds {
			c.kinds << j.kind
		}
		match j.state {
			.done { c.done++ }
			.failed { c.failed++ }
			else { c.left++ }
		}
	}
	return c
}

// web_q_cmp orders waiting jobs as they are handed out (jobs_before; equal ones in list order, as jobs_next).
fn web_q_cmp(a &WebQ, b &WebQ) int {
	if jobs_before(Job{ first: a.first }, a.usual, Job{ first: b.first }, b.usual) {
		return -1
	}
	if jobs_before(Job{ first: b.first }, b.usual, Job{ first: a.first }, a.usual) {
		return 1
	}
	return if a.idx < b.idx {
		-1
	} else if a.idx > b.idx {
		1
	} else {
		0
	}
}

// web_queue_order is the index of every waiting job, in hand-out order. The mutex is held by the caller.
fn (h &Hub) web_queue_order() []int {
	mut qs := []WebQ{}
	for i, j in h.jobs.all {
		if j.state == .waiting {
			qs << WebQ{i, j.first, h.jobs.usual[j.id]}
		}
	}
	qs.sort_with_compare(web_q_cmp)
	return qs.map(it.idx)
}

// web_snap copies the state out of the hub, then reads the page relay and the last action.
fn (mut h Hub) web_snap() WebSnap {
	mut s := WebSnap{}
	h.mu.lock()
	s.now = hub_now()
	s.started = h.started
	s.counts = h.web_counts()
	s.stopped = h.memo.paused
	s.since = h.memo.since
	mut kinds := h.cfg.kinds.keys()
	kinds.sort()
	for k in kinds {
		s.kinds << k
		s.lists << (h.cfg.kinds[k] or { Kind{} }).list != ''
	}
	s.priority = h.priority.clone()
	s.priority_cfg = h.cfg.priority.clone()
	order := h.web_queue_order()
	s.queue_total = order.len
	for i in order[..int_min(order.len, web_queue_shown)] {
		j := h.jobs.all[i]
		s.queue << j
		s.usual << h.jobs.usual[j.id]
		s.peak << h.jobs.peak[j.id]
	}
	mut names := h.macs.keys().filter(it != jobs_hub_name)
	names.sort()
	if jobs_hub_name in h.macs {
		names.prepend(jobs_hub_name)
	}
	for name in names {
		m := h.macs[name] or { continue }
		s.macs << h.web_mac(m)
	}
	s.fails = h.web_fails()
	h.web_hist_copy(mut s)
	h.mu.unlock()
	mut p := h.pages
	p.mu.lock()
	for mut m in s.macs {
		if pm := p.macs[m.name] {
			m.links = pm.links.len
			m.busy = pm.busy
		}
	}
	p.mu.unlock()
	if !isnil(h.web) {
		mut w := h.web
		w.mu.lock()
		s.action = w.last
		w.mu.unlock()
	}
	return s
}

// web_mac is one Mac for the state. The mutex is held by the caller.
fn (h &Hub) web_mac(m &HubMac) WebMac {
	mm := m.last.metrics
	away := m.away != ''
	label := h.mac_label(m.name)
	mut out := WebMac{
		name:        m.name
		label:       if label == '' { m.name } else { label }
		is_hub:      m.name == jobs_hub_name
		connected:   !away
		away_since:  m.away
		paused:      h.paused[m.name]
		rank:        balance_rank(m.name, h.priority, jobs_hub_name)
		places:      m.places
		free_places: if away { 0 } else { h.balance_mac(m).free_places }
		cores:       if mm.cores > 0 { mm.cores } else { m.cores }
		load:        if mm.load > 0 { mm.load } else { m.last.load }
		mem_free_mb: if mm.mem_free_mb > 0 { mm.mem_free_mb } else { m.last.mem_free_mb }
		mem_total:   mm.mem_total_mb
		pressure:    mm.pressure
		thermal:     mm.thermal
		fan:         mm.fan
		gap_s:       m.last.gap_s
		held:        h.mac_hold(m.name)
		serving:     m.name != jobs_hub_name && h.cfg.serve.run != '' && m.name in h.serves
	}
	for pj in m.last.jobs {
		i := h.jobs.jobs_index(pj.id)
		out.running << WebJob{
			id:      pj.id
			kind:    if i >= 0 { h.jobs.all[i].kind } else { '' }
			seconds: pj.seconds
			usual:   h.jobs.usual[pj.id]
			line:    pj.line
			mb:      pj.mb
		}
	}
	for j in h.jobs.all {
		if j.state == .held && j.mac == m.name {
			out.holding << j.id
		}
	}
	return out
}

// web_fails is the failures of the current run (as view: the last try is on the hub), then the failed `after`, by id; 200 at
// most. The mutex is held by the caller.
fn (h &Hub) web_fails() []WebFail {
	mut out := []WebFail{}
	for j in h.jobs.all {
		if j.state == .failed && j.since >= h.memo.since && out.len < web_fails_max {
			out << WebFail{j.id, j.kind, jobs_hub_name, 'job', j.why}
		}
	}
	mut ids := h.bad.keys()
	ids.sort()
	for id in ids {
		if out.len >= web_fails_max {
			break
		}
		out << WebFail{id, '', jobs_hub_name, 'after', h.bad[id] or { '' }}
	}
	return out
}

// ---- the ring ----

// web_sample adds one point to the ring every 5th beat (hub.v beat); nothing when the web app is off.
fn (mut h Hub) web_sample() {
	if isnil(h.hist) {
		return
	}
	h.mu.lock()
	defer {
		h.mu.unlock()
	}
	mut r := h.hist
	r.beats++
	if r.beats % web_hist_every != 0 {
		return
	}
	now := hub_now()
	c := h.web_counts()
	r.push_run(WebRunPt{now, c.waiting, c.held, c.running, c.done, c.failed})
	for name, m in h.macs {
		if m.away == '' {
			mm := m.last.metrics
			load := if mm.load > 0 { mm.load } else { m.last.load }
			mem_free := if mm.mem_free_mb > 0 { mm.mem_free_mb } else { m.last.mem_free_mb }
			r.push_mac(name, WebMacPt{now, load, m.last.jobs.len, mem_free})
		}
	}
}

// push_run adds a point of the run, over the oldest when the ring is full.
fn (mut r WebHist) push_run(p WebRunPt) {
	r.run[r.head] = p
	r.head = (r.head + 1) % web_hist_n
	if r.n < web_hist_n {
		r.n++
	}
}

// push_mac adds a point of the Mac `name`: its slot, else a free one, else the one whose last sample is the oldest (reset).
fn (mut r WebHist) push_mac(name string, p WebMacPt) {
	mut slot := -1
	for i in 0 .. web_hist_macs {
		if r.macs[i].name == name {
			slot = i
			break
		}
	}
	if slot < 0 {
		for i in 0 .. web_hist_macs {
			if r.macs[i].name == '' {
				slot = i
				break
			}
		}
	}
	if slot < 0 {
		slot = 0
		for i in 1 .. web_hist_macs {
			if r.macs[i].seen < r.macs[slot].seen {
				slot = i
			}
		}
	}
	if r.macs[slot].name != name {
		r.macs[slot].name = name
		r.macs[slot].n = 0
		r.macs[slot].head = 0
	}
	r.macs[slot].pts[r.macs[slot].head] = p
	r.macs[slot].head = (r.macs[slot].head + 1) % web_hist_n
	if r.macs[slot].n < web_hist_n {
		r.macs[slot].n++
	}
	r.macs[slot].seen = p.t
}

// web_hist_copy copies the ring into s, oldest first; Macs by name. The mutex is held by the caller.
fn (h &Hub) web_hist_copy(mut s WebSnap) {
	if isnil(h.hist) {
		return
	}
	r := h.hist
	for k in 0 .. r.n {
		s.hist_run << r.run[(r.head - r.n + k + web_hist_n) % web_hist_n]
	}
	mut slots := []WebSlot{}
	for i in 0 .. web_hist_macs {
		if r.macs[i].name != '' && r.macs[i].n > 0 {
			slots << WebSlot{r.macs[i].name, i}
		}
	}
	slots.sort(a.name < b.name)
	for sl in slots {
		ring := r.macs[sl.idx]
		mut pts := []WebMacPt{cap: ring.n}
		for k in 0 .. ring.n {
			pts << ring.pts[(ring.head - ring.n + k + web_hist_n) % web_hist_n]
		}
		s.hist_names << ring.name
		s.hist_macs << pts
	}
}

// ---- JSON ----

// web_state_json is the body of GET /api/state.
fn (mut h Hub) web_state_json() string {
	return web_encode(h.web_snap())
}

// web_encode writes a snapshot as the JSON of CONTRACT.md 5.1, keys in that order.
fn web_encode(s WebSnap) string {
	mut b := strings.new_builder(16 * 1024)
	b.write_string('{"now":${web_num(s.now)},"hub_started":${web_num(s.started)},"web_version":${web_version},"memory_only_note":')
	web_jstr(mut b, web_memory_note)
	c := s.counts
	b.write_string(',"run":{"kinds":')
	web_jstrs(mut b, c.kinds)
	b.write_string(',"stopped":${s.stopped},"since":${web_num(s.since)},"done":${c.done},"failed":${c.failed},"left":${c.left},"waiting":${c.waiting},"held":${c.held},"running":${c.running}},"kinds":[')
	for i, k in s.kinds {
		web_sep(mut b, i)
		b.write_string('{"name":')
		web_jstr(mut b, k)
		b.write_string(',"has_list":${s.lists[i]}}')
	}
	b.write_string('],"priority":')
	web_jstrs(mut b, s.priority)
	b.write_string(',"priority_config":')
	web_jstrs(mut b, s.priority_cfg)
	b.write_string(',"queue_total":${s.queue_total},"queue":[')
	for i, j in s.queue {
		web_sep(mut b, i)
		b.write_string('{"id":')
		web_jstr(mut b, j.id)
		b.write_string(',"kind":')
		web_jstr(mut b, j.kind)
		b.write_string(',"first":${j.first},"hub_only":${j.hub_only},"usual_s":${web_num(s.usual[i])},"peak_mb":${s.peak[i]},"why":')
		web_jstr(mut b, if j.hub_only { j.why } else { '' })
		b.write_string('}')
	}
	b.write_string('],"macs":[')
	for i, m in s.macs {
		web_sep(mut b, i)
		web_mac_json(mut b, m)
	}
	b.write_string('],"failures":[')
	for i, f in s.fails {
		web_sep(mut b, i)
		b.write_string('{"id":')
		web_jstr(mut b, f.id)
		b.write_string(',"kind":')
		web_jstr(mut b, f.kind)
		b.write_string(',"mac":')
		web_jstr(mut b, f.mac)
		b.write_string(',"stage":')
		web_jstr(mut b, f.stage)
		b.write_string(',"why":')
		web_jstr(mut b, f.why)
		b.write_string('}')
	}
	b.write_string('],"action":')
	web_action_json(mut b, s.action)
	b.write_string(',"history":')
	web_hist_json(mut b, s)
	b.write_string('}')
	return b.str()
}

// web_mac_json writes one Mac.
fn web_mac_json(mut b strings.Builder, m WebMac) {
	b.write_string('{"name":')
	web_jstr(mut b, m.name)
	b.write_string(',"label":')
	web_jstr(mut b, m.label)
	b.write_string(',"is_hub":${m.is_hub},"connected":${m.connected},"away_since":')
	web_jstr(mut b, m.away_since)
	b.write_string(',"paused":${m.paused},"rank":${m.rank},"places":${m.places},"free_places":${m.free_places},"cores":${m.cores},"load":${web_num(m.load)},"mem_free_mb":${m.mem_free_mb},"mem_total_mb":${m.mem_total},"pressure":${m.pressure},"thermal":${m.thermal},"fan":${m.fan},"gap_s":${web_num(m.gap_s)},"held":')
	web_jstr(mut b, if m.paused { 'paused' } else { m.held })
	b.write_string(',"running":[')
	for i, j in m.running {
		web_sep(mut b, i)
		b.write_string('{"id":')
		web_jstr(mut b, j.id)
		b.write_string(',"kind":')
		web_jstr(mut b, j.kind)
		b.write_string(',"seconds":${web_num(j.seconds)},"usual_s":${web_num(j.usual)},"line":')
		web_jstr(mut b, j.line)
		b.write_string(',"mb":${j.mb}}')
	}
	b.write_string('],"holding":')
	web_jstrs(mut b, m.holding)
	state := if !m.serving {
		'none'
	} else if m.links > 0 || m.busy > 0 {
		'ready'
	} else {
		'starting'
	}
	b.write_string(',"serve":{"state":"${state}","ready_links":${m.links},"busy":${m.busy}}}')
}

// web_action_json writes the last slow action, or null when there was none.
fn web_action_json(mut b strings.Builder, a WebDone) {
	if a.seq == 0 {
		b.write_string('null')
		return
	}
	b.write_string('{"seq":${a.seq},"what":')
	web_jstr(mut b, a.what)
	b.write_string(',"state":')
	web_jstr(mut b, a.state)
	b.write_string(',"message":')
	web_jstr(mut b, a.message)
	b.write_string(',"started":${web_num(a.started)},"ended":${web_num(a.ended)}}')
}

// web_hist_json writes the ring: run points, then each Mac's points.
fn web_hist_json(mut b strings.Builder, s WebSnap) {
	b.write_string('{"step_s":${web_hist_every},"run":[')
	for i, p in s.hist_run {
		web_sep(mut b, i)
		b.write_string('[${web_num(p.t)},${p.waiting},${p.held},${p.running},${p.done},${p.failed}]')
	}
	b.write_string('],"macs":{')
	for i, name in s.hist_names {
		web_sep(mut b, i)
		web_jstr(mut b, name)
		b.write_string(':[')
		for k, p in s.hist_macs[i] {
			web_sep(mut b, k)
			b.write_string('[${web_num(p.t)},${web_num(p.load)},${p.running},${p.mem}]')
		}
		b.write_string(']')
	}
	b.write_string('}}')
}

// web_sep writes the comma before every element but the first.
fn web_sep(mut b strings.Builder, i int) {
	if i > 0 {
		b.write_u8(`,`)
	}
}

// web_num is a float as JSON: at most 3 decimals, no trailing zeros; 0 for NaN and infinities (not JSON).
fn web_num(x f64) string {
	if math.is_nan(x) || math.is_inf(x, 0) {
		return '0'
	}
	s := '${x:.3f}'
	t := s.trim_right('0').trim_right('.')
	return if t == '-0' || t == '' { '0' } else { t }
}

// web_txt is a text for the page: control characters removed (view_strip), cut to 300 characters.
fn web_txt(s string) string {
	clean := view_strip(s)
	r := clean.runes()
	return if r.len > web_text_max { r[..web_text_max].string() } else { clean }
}

// web_jstr writes a string as JSON (after web_txt); `<`, `>` and `&` escaped too, so no text reads as markup.
fn web_jstr(mut b strings.Builder, s string) {
	b.write_u8(`"`)
	for ch in web_txt(s).bytes() {
		match ch {
			`"` { b.write_string('\\"') }
			`\\` { b.write_string('\\\\') }
			`<` { b.write_string('\\u003c') }
			`>` { b.write_string('\\u003e') }
			`&` { b.write_string('\\u0026') }
			else { b.write_u8(ch) }
		}
	}
	b.write_u8(`"`)
}

// web_jstrs writes an array of strings.
fn web_jstrs(mut b strings.Builder, list []string) {
	b.write_u8(`[`)
	for i, s in list {
		web_sep(mut b, i)
		web_jstr(mut b, s)
	}
	b.write_u8(`]`)
}
