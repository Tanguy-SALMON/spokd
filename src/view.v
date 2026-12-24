module main

// view.v: the text of `spokd status` (SPOKD.md section 1). Pure: a View in, the text out.
// No clock and no terminal: the caller passes the width and prints the result.
// Layout: a summary line, one block per Mac (or "away since"): its header, a line with free memory, thermal, fan and
// why it is held back, one line per job,
// then the failures with their exact reason. Every line is cut to the width in
// characters and has no trailing spaces. Control characters are removed from every
// text that came from a program (a job line, a reason, a name).

// ViewJob is one running job as the status screen shows it. seconds is the time spent,
// usual the usual time for this kind (0 = not known yet), line the program's last line.
pub struct ViewJob {
pub:
	id      string
	seconds f64
	usual   f64
	line    string
}

// ViewMac is one Mac: its load against its cores, its idle gap, and its jobs.
// away_since is set when the Mac is not reachable (the screen then shows no jobs).
pub struct ViewMac {
pub:
	name        string
	places      int
	load        f64
	cores       int
	mem_free_mb int
	gap_s       f64
	away_since  string
	jobs        []ViewJob
	thermal     int    // 0 nominal .. 3+ critical (metrics.v)
	no_fan      bool   // a MacBook Air: held from thermal 1
	pressure    int    // 1 normal, 2 warn, 4 critical, 0 unknown
	held        string // why it gets no new job now (balance.v), '' = it may
}

// ViewFail is one failed job: the job, the Mac it failed on and the exact reason.
pub struct ViewFail {
pub:
	id  string
	mac string
	why string
}

// View is the whole status: the kind of work, the counts, every Mac and every failure.
pub struct View {
pub:
	kind   string
	done   int
	failed int
	left   int
	macs   []ViewMac
	fails  []ViewFail
}

// view_indent puts the jobs under their Mac's name.
const view_indent = '       '

// view_est_w is the width of the estimate column ("~92 %"), so "new" lines up with it.
const view_est_w = 5

// view_est_new is the estimate for a job with no usual time yet (nothing to compare with).
const view_est_new = 'new'

// ViewCols holds the widths of the columns, measured over the whole view so that
// every Mac and every job line up under one another.
struct ViewCols {
mut:
	name     int
	count    int
	load     int
	id       int
	sec      int
	fail_id  int
	fail_mac int
}

// view_text returns the whole status screen for v, every line at most width characters.
// An empty view gives the summary line only.
pub fn view_text(v View, width int) string {
	c := view_clean(v)
	cols := view_measure(c)
	mut out := []string{}
	out << view_line('${c.kind}   ${c.done} done   ${c.failed} failed   ${c.left} left', width)
	for m in c.macs {
		out << view_mac_lines(m, cols, width)
	}
	if c.fails.len > 0 {
		out << view_line('failed', width)
		for f in c.fails {
			out << view_fail_line(f, cols, width)
		}
	}
	return out.join('\n')
}

// view_clean removes control characters from every text of v (see view_strip).
fn view_clean(v View) View {
	mut macs := []ViewMac{}
	for m in v.macs {
		mut jobs := []ViewJob{}
		for j in m.jobs {
			jobs << ViewJob{ id: view_strip(j.id), seconds: j.seconds, usual: j.usual, line: view_strip(j.line) }
		}
		macs << ViewMac{ name: view_strip(m.name), places: m.places, load: m.load, cores: m.cores, mem_free_mb: m.mem_free_mb, gap_s: m.gap_s, away_since: view_strip(m.away_since), jobs: jobs, thermal: m.thermal, no_fan: m.no_fan, pressure: m.pressure, held: view_strip(m.held) }
	}
	mut fails := []ViewFail{}
	for f in v.fails {
		fails << ViewFail{ id: view_strip(f.id), mac: view_strip(f.mac), why: view_strip(f.why) }
	}
	return View{ kind: view_strip(v.kind), done: v.done, failed: v.failed, left: v.left, macs: macs, fails: fails }
}

// view_strip drops the bytes below 0x20 and the byte 0x7f (escape, tab, carriage return,
// bell, ...). Text after them is kept, so "\x1b[31mred" becomes "[31mred".
fn view_strip(s string) string {
	mut keep := []u8{}
	for b in s.bytes() {
		if b >= 0x20 && b != 0x7f {
			keep << b
		}
	}
	return keep.bytestr()
}

// view_measure finds the widest text of each column over the whole view.
fn view_measure(v View) ViewCols {
	mut c := ViewCols{}
	c.name = view_widest(v.macs.map(it.name))
	mut most := 0
	for m in v.macs {
		if m.jobs.len > most {
			most = m.jobs.len
		}
	}
	c.count = view_digits(most)
	c.load = view_widest(v.macs.map(view_load_text(it)))
	mut ids := []string{}
	mut secs := []string{}
	for m in v.macs {
		for j in m.jobs {
			ids << j.id
			secs << '${view_secs(j)}'
		}
	}
	c.id = view_widest(ids)
	c.sec = view_widest(secs)
	c.fail_id = view_widest(v.fails.map(it.id))
	c.fail_mac = view_widest(v.fails.map(it.mac))
	return c
}

// view_widest returns the length in characters of the longest text (0 for none).
fn view_widest(texts []string) int {
	mut w := 0
	for t in texts {
		if t.runes().len > w {
			w = t.runes().len
		}
	}
	return w
}

// view_digits returns how many characters n takes in decimal (at least 1).
fn view_digits(n int) int {
	return '${n}'.len
}

// view_load_text is "load 7.4/8": the Mac's load against its cores.
fn view_load_text(m ViewMac) string {
	return '${m.load:.1f}/${m.cores}'
}

// view_secs is the time spent on a job, in whole seconds.
fn view_secs(j ViewJob) int {
	return int(j.seconds)
}

// view_estimate is the time spent against the usual time, as "~92 %": an estimate, so
// it is capped at 99 and a job with no usual time yet shows "new".
fn view_estimate(j ViewJob) string {
	if j.usual <= 0 {
		return view_est_new
	}
	// capped as a float first: a huge or NaN quotient must never reach an integer cast
	q := j.seconds * 100 / j.usual
	if q != q || q < 0 {
		return '~0 %'
	}
	if q > 99 {
		return '~99 %'
	}
	return '~${int(q)} %'
}

// view_mac_lines is the block of one Mac: its header line, the line of what the load balancer sees, then one line per job.
// A Mac that is away has no jobs and shows its "away since" time only.
fn view_mac_lines(m ViewMac, c ViewCols, width int) []string {
	if m.away_since != '' {
		return [view_line('${view_pad(m.name, c.name)}   away since ${m.away_since}', width)]
	}
	mut out := []string{}
	header := '${view_pad(m.name, c.name)}   ${view_rpad('${m.jobs.len}', c.count)} jobs   load ${view_pad(view_load_text(m), c.load)}   idle ${m.gap_s:.1f} s'
	out << view_line(header, width)
	out << view_line(view_indent + view_balance_text(m), width)
	for j in m.jobs {
		out << view_job_line(j, c, width)
	}
	return out
}

// view_balance_text is what the load balancer sees of a Mac (PLAN-BALANCE.md), on the line under its header: free memory,
// the thermal level, fan or no fan, the memory pressure when not normal, and why it is held back. A spoke of an older
// version sends no metrics: it shows thermal 0 and fan, which hold nothing back.
fn view_balance_text(m ViewMac) string {
	mut s := 'free ${m.mem_free_mb} MB   thermal ${m.thermal}   ${if m.no_fan {
		'no fan'
	} else {
		'fan'
	}}'
	if m.pressure > 1 {
		s += '   pressure ${m.pressure}'
	}
	if m.held != '' {
		s += '   held: ${m.held}'
	}
	return s
}

// view_job_line is one job: id, seconds, estimate, and the last line the program printed.
fn view_job_line(j ViewJob, c ViewCols, width int) string {
	sec := view_rpad('${view_secs(j)}', c.sec)
	est := view_pad(view_estimate(j), view_est_w)
	return view_line('${view_indent}${view_pad(j.id, c.id)}   ${sec} s   ${est}   ${j.line}', width)
}

// view_fail_line is one failure: the job, the Mac it failed on and the exact reason.
fn view_fail_line(f ViewFail, c ViewCols, width int) string {
	return view_line('  ${view_pad(f.id, c.fail_id)}   ${view_pad(f.mac, c.fail_mac)}   ${f.why}', width)
}

// view_line cuts s to width characters and drops the trailing spaces it leaves.
fn view_line(s string, width int) string {
	r := s.runes()
	if width <= 0 {
		return ''
	}
	if r.len <= width {
		return s.trim_right(' ')
	}
	return r[..width].string().trim_right(' ')
}

// view_pad pads s on the right with spaces to n characters (left aligned).
fn view_pad(s string, n int) string {
	gap := n - s.runes().len
	if gap <= 0 {
		return s
	}
	return s + ' '.repeat(gap)
}

// view_rpad pads s on the left with spaces to n characters (right aligned).
fn view_rpad(s string, n int) string {
	gap := n - s.runes().len
	if gap <= 0 {
		return s
	}
	return ' '.repeat(gap) + s
}
