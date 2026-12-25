// jobs.v: the list of work of the hub. Pure logic: no network, no clock (the caller gives `now` in seconds).
// The hub calls it under one mutex. A job is in exactly one state: waiting, held (given to a Mac, not yet
// confirmed running), running, done or failed. Hub and spokes: see PLAN.md, "Contract between the files".
module main

import x.json2
import os

// JobState is where a job is in its life.
pub enum JobState {
	waiting
	held
	running
	done
	failed
}

// Job is one unit of work. `att` counts the times it was handed out; a result of an old attempt is ignored.
pub struct Job {
pub mut:
	id       string
	kind     string
	state    JobState
	mac      string // the Mac holding it (held, running), empty otherwise
	att      int
	since    f64    // time of the last change of holder or state
	why      string // the reason of a final failure
	hub_only bool   // failed once on a spoke: only the hub may retry it
	usual    f64    // seconds of the last good run, 0 = unknown
	first    bool   // added by `spokd run --first`: handed out before every job without it (absent in an older list = false)
	ran      string // the Mac of the last end (done or failed): `mac` is empty then; for /api/jobs
	seconds  f64    // seconds of the last end, 0 = not measured
	ended    f64    // time of the last end, 0 = unknown (not ended, or saved by an older hub)
}

// Run is one successful end of a job: what the run time statistics are made of.
pub struct Run {
pub mut:
	id      string
	kind    string
	mac     string
	seconds f64
	at      f64
}

// Good runs kept per kind (about 80 bytes each in jobs.json).
const jobs_runs_max = 500

// Jobs is the whole list plus the memory of how long each job usually takes and the peak memory it needed (MB, measured
// by the spoke, PLAN-BALANCE.md "Memory per job"; absent in a list saved by an older hub = never measured).
pub struct Jobs {
pub mut:
	all   []Job
	usual map[string]f64
	peak  map[string]int
	runs  []Run // the last good runs, oldest first, at most jobs_runs_max per kind (/api/runtimes)
}

// jobs_active tells if a state still has to be worked on or is being worked on.
fn jobs_active(s JobState) bool {
	return s == .waiting || s == .held || s == .running
}

// jobs_index returns the entry of `id` (the live one first, else the finished one), or -1.
fn (j &Jobs) jobs_index(id string) int {
	mut found := -1
	for i, x in j.all {
		if x.id != id {
			continue
		}
		if jobs_active(x.state) {
			return i
		}
		found = i
	}
	return found
}

// jobs_holds returns the index of `id` when it is held or running with this attempt, else -1.
fn (j &Jobs) jobs_holds(id string, att int, running_only bool) int {
	i := j.jobs_index(id)
	if i < 0 || j.all[i].att != att {
		return -1
	}
	s := j.all[i].state
	if s == .running || (!running_only && s == .held) {
		return i
	}
	return -1
}

// jobs_back puts a held or running job back on the list; its attempt number stays, take adds one.
fn (mut j Jobs) jobs_back(i int) {
	j.all[i].state = .waiting
	j.all[i].mac = ''
}

// add puts jobs on the list. An id already waiting, held or running is skipped; a finished one is run again
// (its old entry is replaced, so an id is never twice in the list).
pub fn (mut j Jobs) add(kind string, ids []string) {
	j.add_as(kind, ids, false)
}

// add_as is add; with `first` (`spokd run --first`) the jobs go before every job without it, and an id already on the
// list that is not finished becomes a first one too (it is not added twice).
pub fn (mut j Jobs) add_as(kind string, ids []string, first bool) {
	for id in ids {
		i := j.jobs_index(id)
		if i >= 0 && jobs_active(j.all[i].state) {
			if first {
				j.all[i].first = true
			}
			continue
		}
		fresh := Job{
			id:    id
			kind:  kind
			usual: j.usual[id]
			att:   if i >= 0 { j.all[i].att } else { 0 }
			first: first
		}
		if i >= 0 {
			j.all[i] = fresh
		} else {
			j.all << fresh
		}
	}
}

// jobs_longer is true when job a goes before job b: an unknown time counts as longer than any known one.
fn jobs_longer(a f64, b f64) bool {
	if a == b {
		return false
	}
	if a == 0 {
		return true
	}
	if b == 0 {
		return false
	}
	return a > b
}

// jobs_before is true when job a is handed out before job b: a `--first` job before one without it, then the longer one
// (jobs_longer on the usual times, an unknown time first). The hub uses it for the jobs held behind a running one too.
fn jobs_before(a Job, a_usual f64, b Job, b_usual f64) bool {
	if a.first != b.first {
		return a.first
	}
	return jobs_longer(a_usual, b_usual)
}

// jobs_next is the index of the waiting job a Mac may take that goes first (jobs_before: the `--first` ones, then the
// longest), or -1. A spoke never gets a hub_only job.
fn (j &Jobs) jobs_next(is_hub bool) int {
	mut best := -1
	for i, x in j.all {
		if x.state != .waiting || (x.hub_only && !is_hub) {
			continue
		}
		if best < 0 || jobs_before(x, j.usual[x.id], j.all[best], j.usual[j.all[best].id]) {
			best = i
		}
	}
	return best
}

// peek is the job take would hand out now, without taking it: the hub asks balance.v where it goes first.
pub fn (j &Jobs) peek(is_hub bool) ?Job {
	i := j.jobs_next(is_hub)
	if i < 0 {
		return none
	}
	return j.all[i]
}

// take hands the longest waiting job to `mac` (held, attempt + 1). A spoke never gets a hub_only job.
pub fn (mut j Jobs) take(mac string, is_hub bool, now f64) ?Job {
	best := j.jobs_next(is_hub)
	if best < 0 {
		return none
	}
	j.all[best].state = .held
	j.all[best].mac = mac
	j.all[best].att++
	j.all[best].since = now
	j.all[best].usual = j.usual[j.all[best].id]
	return j.all[best]
}

// started marks a held job as running. False when the attempt is not the current one.
pub fn (mut j Jobs) started(id string, att int, now f64) bool {
	i := j.jobs_index(id)
	if i < 0 || j.all[i].att != att || j.all[i].state != .held {
		return false
	}
	j.all[i].state = .running
	j.all[i].since = now
	return true
}

// finished records a result. False (nothing changed) when the attempt is old or the job is not held or running.
// Good: done, and `seconds` becomes its usual time. Bad on a spoke: back to waiting for the hub, once.
// Bad on the hub, or a second time: failed for good with `why`.
pub fn (mut j Jobs) finished(id string, att int, ok bool, why string, seconds f64, is_hub bool) bool {
	i := j.jobs_holds(id, att, false)
	if i < 0 {
		return false
	}
	if ok {
		j.all[i].state = .done
		j.all[i].mac = ''
		j.all[i].usual = seconds
		j.usual[id] = seconds
	} else if is_hub || j.all[i].hub_only {
		j.all[i].state = .failed
		j.all[i].mac = ''
		j.all[i].why = why
	} else {
		j.jobs_back(i)
		j.all[i].hub_only = true
		j.all[i].why = why
	}
	return true
}

// note_end records how a job ended (after `finished` accepted it): on the job for /api/jobs, and, when it is done, in
// `runs`. A job that went back to waiting has not ended: nothing is recorded.
pub fn (mut j Jobs) note_end(id string, mac string, seconds f64, now f64) {
	i := j.jobs_index(id)
	if i < 0 || jobs_active(j.all[i].state) {
		return
	}
	j.all[i].ran = mac
	j.all[i].seconds = seconds
	j.all[i].ended = now
	if j.all[i].state != .done {
		return
	}
	kind := j.all[i].kind
	j.runs << Run{id, kind, mac, seconds, now}
	mut n, mut oldest := 0, -1
	for k, r in j.runs {
		if r.kind == kind {
			n++
			if oldest < 0 {
				oldest = k
			}
		}
	}
	if n > jobs_runs_max {
		j.runs.delete(oldest)
	}
}

// note_peak keeps the peak memory a job needed, for its next run (balance.v need_mb). 0 or less = not measured: the
// peak of an earlier run is kept.
pub fn (mut j Jobs) note_peak(id string, mb int) {
	if mb > 0 {
		j.peak[id] = mb
	}
}

// released gives a held job back (the spoke said it had not started it). Other attempts or states: ignored.
pub fn (mut j Jobs) released(id string, att int) {
	i := j.jobs_index(id)
	if i >= 0 && j.all[i].att == att && j.all[i].state == .held {
		j.jobs_back(i)
	}
}

// jobs_hub_name is the name the hub gives itself as a Mac (PLAN.md, Decisions: "connected to itself ... under the name hub").
const jobs_hub_name = 'hub'

// to_release finds a job held (not running) by another Mac that could be taken back for `mac`, which has
// room: only when nothing waits that `mac` could take. A job waiting for the hub only does not count for a
// spoke, and a hub-only job is never offered to a spoke. Order: jobs_before. The hub then sends `release` to the holder,
// which decides.
pub fn (j &Jobs) to_release(mac string) ?Job {
	spoke := mac != jobs_hub_name
	mut best := -1
	for i, x in j.all {
		if x.hub_only && spoke {
			continue
		}
		if x.state == .waiting {
			return none
		}
		if x.state == .held && x.mac != mac {
			if best < 0 || jobs_before(x, j.usual[x.id], j.all[best], j.usual[j.all[best].id]) {
				best = i
			}
		}
	}
	if best < 0 {
		return none
	}
	return j.all[best]
}

// lost puts every job held or running by `mac` back to waiting. Not a failure: no hub_only, no reason.
pub fn (mut j Jobs) lost(mac string) {
	for i, x in j.all {
		if (x.state == .held || x.state == .running) && x.mac == mac {
			j.jobs_back(i)
		}
	}
}

// save writes the list to a temporary file, then renames it over `path`, so a crash leaves the old file whole.
pub fn (j &Jobs) save(path string) ! {
	tmp := path + '.tmp'
	os.write_file(tmp, json2.encode(j))!
	os.rename(tmp, path) or {
		os.rm(tmp) or {}
		return err
	}
}

// jobs_load reads a saved list. Held and running jobs go back to waiting: after a restart nobody holds them.
pub fn jobs_load(path string) !Jobs {
	mut j := json2.decode[Jobs](os.read_file(path)!)!
	for i, x in j.all {
		if x.state == .held || x.state == .running {
			j.jobs_back(i)
		}
	}
	return j
}
