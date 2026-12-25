// web_jobs.v: GET /api/jobs and GET /api/runtimes of the web app (web/CONTRACT.md section 11). Both copy what they need under
// h.mu and write the JSON after it is released. Run times come from Jobs.runs (jobs.v note_end). Tests: web_test.v.
module main

import math
import strings

// Samples in one /api/runtimes answer, at most.
const web_samples_max = 200

const web_job_states = ['done', 'running', 'waiting', 'held', 'failed']

// web_jstr_or_null writes s as a JSON string, null when it is empty.
fn web_jstr_or_null(mut b strings.Builder, s string) {
	if s == '' {
		b.write_string('null')
	} else {
		web_jstr(mut b, s)
	}
}

// web_num_or_null writes a measured number, null for 0 or less (never measured).
fn web_num_or_null(x f64) string {
	return if x > 0 { web_num(x) } else { 'null' }
}

// label_or_name is what the page shows for a Mac, '' for no Mac.
fn (h &Hub) label_or_name(mac string) string {
	label := h.mac_label(mac)
	return if label == '' { mac } else { label }
}

// web_jobs answers /api/jobs: the jobs of one state of the current run (as the counters of /api/state). done and failed: newest end first; running and held: oldest first;
// waiting: hand-out order. `seconds` of a running job is the time since it started.
fn (mut h Hub) web_jobs(query string) WebResp {
	p := txt_params(query, ['state', 'limit', 'offset', 'q']) or { return web_error(400, err.msg()) }
	state := p['state'] or { 'done' }
	if state !in web_job_states {
		return web_error(400, '"state" must be one of ${web_job_states.join(', ')}')
	}
	limit := txt_int(p, 'limit', 1, 500, 100) or { return web_error(400, err.msg()) }
	offset := txt_int(p, 'offset', 0, max_i32, 0) or { return web_error(400, err.msg()) }
	q := (p['q'] or { '' }).to_lower()
	if q.runes().len > txt_q_max {
		return web_error(400, '"q" is longer than ${txt_q_max} characters')
	}
	mut found := []Job{}
	h.mu.lock()
	for j in h.jobs.all {
		if j.state.str() != state || !h.web_in_run(j) {
			continue
		}
		mac := if jobs_active(j.state) { j.mac } else { j.ran }
		if q != '' && ![j.id, j.kind, mac, h.mac_label(mac), j.why].any(it.to_lower().contains(q)) {
			continue
		}
		found << Job{
			...j
			mac:   mac
			usual: h.jobs.usual[j.id]
		}
	}
	h.mu.unlock()
	match state {
		'done', 'failed' {
			found.sort(a.ended > b.ended)
		}
		'waiting' {
			found.sort_with_compare(fn (a &Job, b &Job) int {
				if jobs_before(*a, a.usual, *b, b.usual) {
					return -1
				}
				return if jobs_before(*b, b.usual, *a, a.usual) { 1 } else { 0 }
			})
		}
		else {
			found.sort(a.since < b.since)
		}
	}
	from := int(math.min(offset, i64(found.len)))
	to := int(math.min(offset + limit, i64(found.len)))
	now := hub_now()
	mut b := strings.new_builder(64 + (to - from) * 160)
	b.write_string('{"total":${found.len},"offset":${offset},"jobs":[')
	for i, j in found[from..to] {
		web_sep(mut b, i)
		seconds, finished := match j.state {
			.done, .failed { j.seconds, j.ended }
			.running { now - j.since, 0.0 }
			else { 0.0, 0.0 }
		}
		path, _ := h.job_log_file(j.id, j.att)
		b.write_string('{"id":')
		web_jstr(mut b, j.id)
		b.write_string(',"kind":')
		web_jstr(mut b, j.kind)
		b.write_string(',"mac":')
		web_jstr_or_null(mut b, j.mac)
		b.write_string(',"label":')
		web_jstr_or_null(mut b, h.label_or_name(j.mac))
		b.write_string(',"seconds":${web_num_or_null(seconds)},"finished":${web_num_or_null(finished)},"why":')
		web_jstr_or_null(mut b, j.why)
		b.write_string(',"log":${path != ''}}')
	}
	b.write_string(']}')
	return web_json(200, b.str())
}

// web_runtimes answers /api/runtimes: the last good run times of one kind, on every Mac or one. Without `kind`: the kind
// of the newest run.
fn (mut h Hub) web_runtimes(query string) WebResp {
	p := txt_params(query, ['kind', 'mac']) or { return web_error(400, err.msg()) }
	mac := h.mac_by(p['mac'] or { '' })
	mut kinds := h.cfg.kinds.keys()
	h.mu.lock()
	runs := h.jobs.runs.clone()
	h.mu.unlock()
	for r in runs {
		if r.kind !in kinds {
			kinds << r.kind
		}
	}
	kinds.sort()
	mut kind := p['kind'] or { '' }
	if kind == '' && runs.len > 0 {
		kind = runs.last().kind
	}
	mine := runs.filter(it.kind == kind && (mac == '' || it.mac == mac))
	tail := mine[math.max(0, mine.len - web_samples_max)..]
	mut b := strings.new_builder(256 + tail.len * 8)
	b.write_string('{"kinds":')
	web_jstrs(mut b, kinds)
	b.write_string(',"kind":')
	web_jstr(mut b, kind)
	b.write_string(',"n":${tail.len},"samples":[')
	for i, r in tail {
		web_sep(mut b, i)
		b.write_string(web_num(r.seconds))
	}
	b.write_string('],"last":')
	if tail.len == 0 {
		b.write_string('null')
	} else {
		r := tail.last()
		b.write_string('{"id":')
		web_jstr(mut b, r.id)
		b.write_string(',"mac":')
		web_jstr(mut b, r.mac)
		b.write_string(',"label":')
		web_jstr(mut b, h.label_or_name(r.mac))
		b.write_string(',"seconds":${web_num(r.seconds)}}')
	}
	b.write_string('}')
	return web_json(200, b.str())
}
