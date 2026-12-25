// events.v: the event log of the hub, read by an agent through GET /log.txt (web_text.v, web/CONTRACT.md section 10). One line per
// event: "<seq> <time> <level> <mac> <message>", seq = a number that only grows (the cursor), time = ISO-8601 local with its offset,
// level info|warn|error, mac = the name of the Mac (the hub is "hub"). Kept in <state>/logs/events.log; past 2 MB it becomes
// events.log.1 (the one before is dropped), so at most 4 MB stay on disk and the log survives a restart of the hub (seq goes on
// from the last line). An event is only put in memory where it happens (`push`, under its own small mutex, never a disk wait, so
// it may be called under h.mu); the beat of the hub writes them once a second (`flush`), and a reader writes them first.
// A page is read in O(page): a binary search on the seq of the lines finds the cursor, then lines are read around it in pieces of
// 64 KB, never the whole file. Tests: src/events_test.v.
module main

import os
import strings
import sync
import time

// Name of the current file, and of the one before it, in the log folder of the hub.
const ev_name = 'events.log'
const ev_old_name = 'events.log.1'

// The current file is rotated when a write would take it past this size: two files, 4 MB at most.
const ev_cap = i64(2 * 1024 * 1024)

// Events waiting for the writer, at most (it runs once a second); more are dropped, and a line says how many.
const ev_pending_max = 10000

// A message is cut to this many characters.
const ev_msg_max = 1000

// The levels, lowest first: a filter on one level keeps it and the ones after it.
const ev_levels = ['info', 'warn', 'error']

// Lines of one page, at most, and by default.
const ev_limit_max = 2000
const ev_limit_default = 200

// Bytes read for one page, at most (a filter that matches little stops there, with more=1).
const ev_scan_max = i64(1024 * 1024)

// Bytes of the lines of one answer, at most.
const ev_out_max = 512 * 1024

// Bytes read at once.
const ev_chunk = 64 * 1024

// The binary search stops when the part left is this small, then reads it line by line.
const ev_seek_scan = i64(16 * 1024)

// A line longer than this (an output with no newline) is cut into pieces of this size.
const ev_line_read_max = 64 * 1024

// EvLog is the event log of one hub. seq, pending and dropped are guarded by mu; the files and size by wmu. Lock order: wmu, then
// mu; mu is never held during a disk wait.
@[heap]
struct EvLog {
	dir string
mut:
	mu      &sync.Mutex = sync.new_mutex()
	seq     i64
	pending []string
	dropped int
	wmu     &sync.Mutex = sync.new_mutex()
	size    i64    // bytes of the current file
	said    string // the last write error printed, so it is printed once
}

// EvQuery is what a reader asks: at most `limit` lines; after >= 0: only newer than this seq, oldest first; before >= 0: only older,
// the newest of them; neither: the last lines. level: the lowest level kept (index in ev_levels); mac: one Mac by name ('' = all);
// q: a text the line must hold, in lower case ('' = all).
struct EvQuery {
	limit  int = ev_limit_default
	after  i64 = -1
	before i64 = -1
	level  int
	mac    string
	q      string
	labels map[string]string // the labels of spokd.json by Mac name: q is looked for in the line as /log.txt shows it ("<mac> [<label>]")
}

// EvPage is one answer: the lines, oldest first; next_after = the cursor for newer lines, prev_before = the cursor for older
// ones, more = lines are left in the direction read (the limit or the byte budget stopped it); note = a word on the cursor.
struct EvPage {
mut:
	lines       []string
	next_after  i64
	prev_before i64
	more        bool
	note        string
}

// EvSeg is one file of the log and its size when the page began.
struct EvSeg {
	path string
	size i64
}

// ev_open opens the log of the folder `dir` (made when absent): the next seq follows the last line kept. A last line cut by a
// crash is ended, so the next one starts on a line of its own.
fn ev_open(dir string) !&EvLog {
	os.mkdir_all(dir)!
	mut e := &EvLog{
		dir: dir
	}
	cur := os.join_path(dir, ev_name)
	if os.exists(cur) {
		e.size = i64(os.file_size(cur))
	}
	if e.size > 0 {
		mut f := os.open(cur)!
		last := f.read_bytes_at(1, u64(e.size - 1))
		f.close()
		if last.len == 1 && last[0] != `\n` {
			mut a := os.open_append(cur)!
			a.write_string('\n')!
			a.close()
			e.size++
		}
	}
	e.seq = ev_last_seq(cur) or { ev_last_seq(os.join_path(dir, ev_old_name)) or { 0 } }
	return e
}

// ev_last_seq is the seq of the last line of a file that has one; none when the file is absent or holds none.
fn ev_last_seq(path string) ?i64 {
	if !os.exists(path) {
		return none
	}
	size := i64(os.file_size(path))
	mut f := os.open(path) or { return none }
	defer {
		f.close()
	}
	mut r := line_back(f, size, 0)
	for {
		line, _, _ := r.prev() or { return none }
		n := ev_line_seq(line)
		if n > 0 {
			return n
		}
	}
	return none
}

// ev_line_seq is the number at the start of a line, -1 when it does not start with one followed by a space.
fn ev_line_seq(line string) i64 {
	mut n := i64(0)
	for i in 0 .. line.len {
		c := line[i]
		if c == ` ` {
			return if i > 0 { n } else { -1 }
		}
		if c < `0` || c > `9` || i > 17 {
			return -1
		}
		n = n * 10 + i64(c - `0`)
	}
	return -1
}

// ev_time writes a time as ISO-8601 with its offset, at the second: 2026-12-25T11:07:03+07:00.
fn ev_time(t time.Time, offset_s int) string {
	sign := if offset_s < 0 { '-' } else { '+' }
	o := if offset_s < 0 { -offset_s } else { offset_s }
	return '${t.year:04}-${t.month:02}-${t.day:02}T${t.hour:02}:${t.minute:02}:${t.second:02}${sign}${o / 3600:02}:${(o % 3600) / 60:02}'
}

// ev_now is the local time now, as ev_time writes it.
fn ev_now() string {
	return ev_time(time.now(), time.offset())
}

// txt_strip is view_strip (ASCII control characters removed) that also removes the C1 controls (U+0080 to U+009F, NEL among
// them) and the bidirectional controls (U+200E, U+200F, U+202A to U+202E, U+2066 to U+2069), which could hide or reorder text
// shown to a reader. Works on bytes: any other byte, even of a broken UTF-8 sequence, is kept.
fn txt_strip(s string) string {
	b := view_strip(s).bytes()
	mut out := []u8{cap: b.len}
	mut i := 0
	for i < b.len {
		if i + 1 < b.len && b[i] == 0xc2 && b[i + 1] >= 0x80 && b[i + 1] <= 0x9f {
			i += 2
			continue
		}
		if i + 2 < b.len && b[i] == 0xe2 && txt_bidi(b[i + 1], b[i + 2]) {
			i += 3
			continue
		}
		out << b[i]
		i++
	}
	return out.bytestr()
}

// txt_bidi tells whether E2 x y (UTF-8) is a bidirectional control: U+200E, U+200F, U+202A to U+202E, U+2066 to U+2069.
fn txt_bidi(x u8, y u8) bool {
	return (x == 0x80 && (y == 0x8e || y == 0x8f || (y >= 0xaa && y <= 0xae)))
		|| (x == 0x81 && y >= 0xa6 && y <= 0xa9)
}

// ev_clean is a message on one line: control characters removed (txt_strip), a tab made a space, cut to ev_msg_max characters.
fn ev_clean(s string) string {
	clean := txt_strip(s.replace('\t', ' '))
	r := clean.runes()
	return if r.len > ev_msg_max { r[..ev_msg_max].string() } else { clean }
}

// ev_token is a Mac name as one word of the line ('-' when empty).
fn ev_token(s string) string {
	t := txt_strip(s).replace(' ', '_')
	return if t == '' { '-' } else { t }
}

// push records an event in memory; the beat writes it within a second. level is one of ev_levels.
fn (mut e EvLog) push(level string, mac string, msg string) {
	line := '${ev_now()} ${level} ${ev_token(mac)} ${ev_clean(msg)}'
	e.mu.lock()
	if e.pending.len >= ev_pending_max {
		e.dropped++
		e.mu.unlock()
		return
	}
	e.seq++
	e.pending << '${e.seq} ${line}'
	e.mu.unlock()
}

// flush writes the events waiting in memory.
fn (mut e EvLog) flush() {
	e.wmu.lock()
	defer {
		e.wmu.unlock()
	}
	e.flush_locked()
}

// flush_locked is flush; wmu is held by the caller. A write past ev_cap first moves the current file to events.log.1.
fn (mut e EvLog) flush_locked() {
	e.mu.lock()
	if e.dropped > 0 {
		e.seq++
		e.pending << '${e.seq} ${ev_now()} warn hub ${e.dropped} events were dropped: too many in one second'
		e.dropped = 0
	}
	lines := e.pending
	e.pending = []string{}
	e.mu.unlock()
	if lines.len == 0 {
		return
	}
	mut b := strings.new_builder(lines.len * 100)
	for l in lines {
		b.write_string(l)
		b.write_u8(`\n`)
	}
	text := b.str()
	cur := os.join_path(e.dir, ev_name)
	if e.size > 0 && e.size + text.len > ev_cap {
		os.rename(cur, os.join_path(e.dir, ev_old_name)) or {
			e.fail('cannot rotate the event log: ${err.msg()}')
			return
		}
		e.size = 0
	}
	mut f := os.open_append(cur) or {
		e.fail('cannot write the event log: ${err.msg()}')
		return
	}
	f.write_string(text) or { e.fail('cannot write the event log: ${err.msg()}') }
	f.close()
	e.size = i64(os.file_size(cur))
}

// fail prints a write error of the log, once as long as it stays the same (the events of that second are lost).
fn (mut e EvLog) fail(why string) {
	if e.said != why {
		e.said = why
		eprintln('hub: ${why}')
	}
}

// segs is the files of the log, oldest first, the empty ones left out. wmu is held by the caller.
fn (e &EvLog) segs() []EvSeg {
	mut out := []EvSeg{cap: 2}
	for name in [ev_old_name, ev_name] {
		path := os.join_path(e.dir, name)
		if os.exists(path) {
			size := i64(os.file_size(path))
			if size > 0 {
				out << EvSeg{path, size}
			}
		}
	}
	return out
}

// ev_fields splits a line: seq, time, level, mac, message; ok false when it is not a line of the log.
fn ev_fields(line string) (string, string, string, string, string, bool) {
	p := line.split_nth(' ', 5)
	if p.len < 4 {
		return '', '', '', '', '', false
	}
	return p[0], p[1], p[2], p[3], if p.len == 5 { p[4] } else { '' }, true
}

// ev_match tells whether a line passes the filters of q.
fn ev_match(line string, q EvQuery) bool {
	seq, t, level, mac, msg, ok := ev_fields(line)
	if !ok {
		return false
	}
	if q.level > 0 && ev_levels.index(level) < q.level {
		return false
	}
	if q.mac != '' && mac != q.mac {
		return false
	}
	if q.q == '' {
		return true
	}
	label := q.labels[mac] or { '' }
	shown := if label == '' { line } else { '${seq} ${t} ${level} ${mac} [${label}] ${msg}' }
	return shown.to_lower().contains(q.q)
}

// page reads one page of the log (EvQuery, EvPage). It writes the waiting events first, so a reader sees all that happened.
fn (mut e EvLog) page(q EvQuery) EvPage {
	e.wmu.lock()
	defer {
		e.wmu.unlock()
	}
	e.flush_locked()
	segs := e.segs()
	if segs.len == 0 {
		return EvPage{
			note: if q.after > 0 || q.before > 0 { 'the log is empty' } else { '' }
		}
	}
	mut files := []os.File{cap: segs.len}
	for s in segs {
		files << os.open(s.path) or {
			return EvPage{
				note: 'cannot read the log'
			}
		}
	}
	defer {
		for mut f in files {
			f.close()
		}
	}
	oldest := ev_seq_at(files[0], 0)
	newest := ev_last_seq(segs.last().path) or { 0 }
	if q.after >= 0 {
		return ev_forward(files, segs, q, oldest, newest)
	}
	return ev_backward(files, segs, q, oldest)
}

// ev_forward is a page of lines newer than q.after, oldest first. A cursor older than the oldest line kept, or newer than the
// newest one (the log was removed), answers from the oldest line kept and says so.
fn ev_forward(files []os.File, segs []EvSeg, q EvQuery, oldest i64, newest i64) EvPage {
	mut c := q.after
	mut page := EvPage{}
	if c < oldest - 1 {
		page.note = 'cursor ${c} is older than the oldest line kept (${oldest}): answering from it'
		c = oldest - 1
	} else if c > newest {
		page.note = 'cursor ${c} is newer than the newest line (${newest}): the log was reset; answering from the oldest line kept'
		c = oldest - 1
	}
	// 1. the file and the place of the first line newer than c
	mut i := 0
	for i + 1 < segs.len && ev_seq_at(files[i + 1], 0) <= c + 1 {
		i++
	}
	mut pos := ev_seek(files[i], segs[i].size, c)
	// 2. read forward, file after file, until the limit or the budget
	mut lo, mut hi := i64(-1), i64(-1)
	mut scanned, mut out := i64(0), 0
	mut stopped := false
	for i < segs.len && !stopped {
		mut r := line_fwd(files[i], pos, segs[i].size)
		for {
			if page.lines.len >= q.limit || scanned >= ev_scan_max || out >= ev_out_max {
				stopped = true
				pos = r.at_offset()
				break
			}
			line, _, end := r.next(false) or { break }
			scanned += line.len + 1
			n := ev_line_seq(line)
			if n <= c {
				continue
			}
			if lo < 0 {
				lo = n
			}
			hi = n
			if ev_match(line, q) {
				page.lines << line
				out += line.len + 1
			}
			pos = end
		}
		if !stopped {
			i++
			pos = 0
		}
	}
	page.more = stopped && !(i == segs.len - 1 && pos >= segs[i].size)
	page.next_after = if hi >= 0 { hi } else { c }
	page.prev_before = if lo >= 0 { lo } else { c + 1 }
	return page
}

// ev_backward is a page of the newest lines older than q.before (or of the whole log), returned oldest first.
fn ev_backward(files []os.File, segs []EvSeg, q EvQuery, oldest i64) EvPage {
	mut page := EvPage{}
	c := if q.before >= 0 { q.before } else { max_i64 }
	if q.before >= 0 && c <= oldest {
		page.note = 'nothing older than ${c} is kept (the oldest line is ${oldest})'
		page.next_after = c - 1
		page.prev_before = oldest
		return page
	}
	// 1. the file and the place just after the last line older than c
	mut i := segs.len - 1
	for i > 0 && ev_seq_at(files[i], 0) >= c {
		i--
	}
	mut pos := if c == max_i64 { segs[i].size } else { ev_seek(files[i], segs[i].size, c - 1) }
	// 2. read backward, file after file, until the limit or the budget
	mut lo, mut hi := i64(-1), i64(-1)
	mut scanned, mut out := i64(0), 0
	mut stopped := false
	mut rev := []string{}
	for i >= 0 && !stopped {
		mut r := line_back(files[i], pos, 0)
		for {
			if rev.len >= q.limit || scanned >= ev_scan_max || out >= ev_out_max {
				stopped = true
				break
			}
			line, start, _ := r.prev() or { break }
			pos = start
			scanned += line.len + 1
			n := ev_line_seq(line)
			if n < 0 || n >= c {
				continue
			}
			if hi < 0 {
				hi = n
			}
			lo = n
			if ev_match(line, q) {
				rev << line
				out += line.len + 1
			}
		}
		if !stopped {
			i--
			if i >= 0 {
				pos = segs[i].size
			}
		}
	}
	page.more = stopped && !(i == 0 && pos == 0)
	for k := rev.len - 1; k >= 0; k-- {
		page.lines << rev[k]
	}
	page.next_after = if hi >= 0 {
		hi
	} else if c == max_i64 {
		0
	} else {
		c - 1
	}
	page.prev_before = if lo >= 0 {
		lo
	} else if c == max_i64 {
		0
	} else {
		c
	}
	return page
}

// ev_seq_at is the seq of the line that starts at byte `pos` of f, -1 when none.
fn ev_seq_at(f os.File, pos i64) i64 {
	b := f.read_bytes_at(24, u64(pos))
	return ev_line_seq(b.bytestr())
}

// ev_line_start is the first line start at or after byte p: p itself at 0 or after a newline, else after the next newline;
// size when there is none.
fn ev_line_start(f os.File, size i64, p i64) i64 {
	if p <= 0 {
		return 0
	}
	mut at := p - 1
	for at < size {
		b := f.read_bytes_at(4096, u64(at))
		if b.len == 0 {
			break
		}
		for k, c in b {
			if c == `\n` {
				return at + k + 1
			}
		}
		at += b.len
	}
	return size
}

// ev_seek is the byte where the first line with a seq above c starts in f (size when none): a binary search over the line
// starts (no line start in [hi, ans), every line start before lo is c or older), then a scan of the last few KB.
fn ev_seek(f os.File, size i64, c i64) i64 {
	mut lo, mut hi, mut ans := i64(0), size, size
	for hi - lo > ev_seek_scan {
		mid := lo + (hi - lo) / 2
		s := ev_line_start(f, size, mid)
		if s >= hi {
			hi = mid
			continue
		}
		if ev_seq_at(f, s) <= c {
			lo = s + 1
		} else {
			hi = s
			ans = s
		}
	}
	mut r := line_fwd(f, ev_line_start(f, size, lo), size)
	for {
		line, start, _ := r.next(false) or { break }
		if start >= hi {
			break
		}
		if ev_line_seq(line) > c {
			return start
		}
	}
	return ans
}

// ---- reading lines of a file around a byte, forward or backward (also for job outputs, web_text.v) ----

// LineFwd reads the lines of f from a byte, forward, in pieces of 64 KB.
struct LineFwd {
	f   os.File
	end i64 // read no further
mut:
	pos  i64  // the next byte to read from the file
	buf  []u8 // bytes read; buf[at..] are not returned yet
	at   int
	base i64 // the byte of the file of buf[at]
}

// line_fwd reads f from byte `from` to byte `end`.
fn line_fwd(f os.File, from i64, end i64) LineFwd {
	return LineFwd{
		f:    f
		end:  end
		pos:  from
		base: from
	}
}

// at_offset is the byte of the next line this reader would return.
fn (r &LineFwd) at_offset() i64 {
	return r.base
}

// next is the next line (without its newline), the byte it starts at and the byte after its newline. A last line with no
// newline is returned only when `partial` (it may still be written); a line of more than 64 KB comes in pieces.
fn (mut r LineFwd) next(partial bool) ?(string, i64, i64) {
	for {
		mut k := r.at
		for k < r.buf.len && r.buf[k] != `\n` {
			k++
		}
		left := k - r.at
		if k < r.buf.len || left >= ev_line_read_max || (r.pos >= r.end && partial && left > 0) {
			take := int_min(left, ev_line_read_max)
			line := r.buf[r.at..r.at + take].bytestr()
			start := r.base
			step := if k < r.buf.len && take == left { take + 1 } else { take }
			r.at += step
			r.base += step
			return line, start, r.base
		}
		if r.pos >= r.end {
			return none
		}
		n := int(i64_min(i64(ev_chunk), r.end - r.pos))
		got := r.f.read_bytes_at(n, u64(r.pos))
		if got.len == 0 {
			return none
		}
		mut joined := []u8{cap: left + got.len}
		joined << r.buf[r.at..]
		joined << got
		r.buf = joined
		r.at = 0
		r.pos += got.len
	}
	return none
}

// LineBack reads the lines of f that end before a byte, backward, in pieces of 64 KB.
struct LineBack {
	f     os.File
	start i64 // read no earlier
mut:
	pos i64  // the byte of the file of buf[0]: what is before it is not read yet
	buf []u8 // bytes not yet returned, up to the end of the last line returned
}

// line_back reads f backward from byte `from` (a line start, or the end) to byte `start`.
fn line_back(f os.File, from i64, start i64) LineBack {
	return LineBack{
		f:     f
		start: start
		pos:   from
	}
}

// prev is the line before the last one returned: its text, the byte it starts at and the byte after it (its newline included).
fn (mut r LineBack) prev() ?(string, i64, i64) {
	for {
		mut stop := r.buf.len
		if stop > 0 && r.buf[stop - 1] == `\n` {
			stop--
		}
		mut k := stop - 1
		for k >= 0 && r.buf[k] != `\n` {
			k--
		}
		if k >= 0 || r.pos <= r.start || stop >= ev_line_read_max {
			if stop == 0 && k < 0 && r.buf.len == 0 {
				return none
			}
			// a line longer than 64 KB comes in pieces of 64 KB at most, its end first
			from := if k >= 0 && stop - (k + 1) <= ev_line_read_max {
				k + 1
			} else if stop > ev_line_read_max {
				stop - ev_line_read_max
			} else {
				0
			}
			line := r.buf[from..stop].bytestr()
			start := r.pos + from
			end := r.pos + r.buf.len
			r.buf = r.buf[..from]
			return line, start, end
		}
		n := i64_min(i64(ev_chunk), r.pos - r.start)
		got := r.f.read_bytes_at(int(n), u64(r.pos - n))
		if got.len == 0 {
			return none
		}
		mut joined := []u8{cap: got.len + r.buf.len}
		joined << got
		joined << r.buf
		r.buf = joined
		r.pos -= got.len
	}
	return none
}

// i64_min is the smaller of two i64.
fn i64_min(a i64, b i64) i64 {
	return if a < b { a } else { b }
}

// ---- the hub's side ----

// event records one event of the hub (a no-op in a hub record of the tests that was not started). May be called under h.mu.
// The folder of the app and the home folder are written as <root> and ~: an answer never shows an absolute path of the
// configuration (web/CONTRACT.md 7.6).
fn (mut h Hub) event(level string, mac string, msg string) {
	if isnil(h.ev) {
		return
	}
	mut e := h.ev
	e.push(level, mac, h.ev_hide(msg))
}

// ev_hide replaces the folder of the app by <root> and the home folder by ~ in a text.
fn (h &Hub) ev_hide(s string) string {
	mut out := s
	if h.cfg.root.len > 1 {
		out = out.replace(h.cfg.root, '<root>')
	}
	home := os.home_dir()
	if home.len > 1 {
		out = out.replace(home, '~')
	}
	return out
}

// event_flush writes the events waiting in memory (the beat, once a second, and close).
fn (mut h Hub) event_flush() {
	if isnil(h.ev) {
		return
	}
	mut e := h.ev
	e.flush()
}

// ev_serve_look records each change of the page service of a spoke, as /api/state shows it (`serve.state`): starting (a `serve`
// connection, no page link ready yet), ready (page links ready or busy), down (none of them, after one of the others). Beat only.
fn (mut h Hub) ev_serve_look() {
	if h.cfg.serve.run == '' {
		return
	}
	h.mu.lock()
	mut serving := map[string]bool{}
	for name, m in h.macs {
		if name != jobs_hub_name && m.away == '' && name in h.serves {
			serving[name] = true
		}
	}
	mut names := h.macs.keys().filter(it != jobs_hub_name)
	h.mu.unlock()
	mut links := map[string]int{}
	mut p := h.pages
	p.mu.lock()
	for name in names {
		if pm := p.macs[name] {
			links[name] = pm.links.len + pm.busy
		}
	}
	p.mu.unlock()
	for name in h.serve_seen.keys() {
		if name !in names {
			names << name
		}
	}
	names.sort()
	for name in names {
		now := if !serving[name] {
			''
		} else if links[name] > 0 {
			'ready'
		} else {
			'starting'
		}
		was := h.serve_seen[name] or { '' }
		// a ready spoke whose links are all taken for a moment stays ready: only up and down are news
		if now == was || (was == 'ready' && now == 'starting') {
			continue
		}
		match now {
			'ready' { h.event('info', name, 'page service ready') }
			'starting' { h.event('info', name, 'page service starting') }
			else { h.event('warn', name, 'page service down') }
		}
		if now == '' {
			h.serve_seen.delete(name)
		} else {
			h.serve_seen[name] = now
		}
	}
}

// ev_finish records the end of a job (Hub.finish, after the mutex): done, failed for good, or failed on a spoke and back on the
// list for the hub. An end that is not counted (an old attempt) is not an event.
fn (mut h Hub) ev_finish(g &HubGive, ok bool, why string, counted bool) {
	if !counted {
		return
	}
	if ok {
		h.event('info', g.mac, 'job ${g.job.id} done in ${web_num(g.seconds)} s')
		return
	}
	h.mu.lock()
	i := h.jobs.jobs_index(g.job.id)
	final := i >= 0 && h.jobs.all[i].state == .failed
	h.mu.unlock()
	if final {
		h.event('error', g.mac, 'job ${g.job.id} failed: ${why}')
	} else {
		h.event('warn', g.mac, 'job ${g.job.id} failed, it waits for the hub: ${why}')
	}
}

// line_last_start is the byte where the last line of f starts (size bytes long); 0 when it has one line.
fn line_last_start(f os.File, size i64) i64 {
	mut r := line_back(f, size, 0)
	_, start, _ := r.prev() or { return 0 }
	return start
}
