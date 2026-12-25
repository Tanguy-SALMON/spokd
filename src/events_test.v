// events_test.v: tests of events.v without a hub: lines and seq, restart, rotation, cursors (after, before, too old, reset),
// filters, limits, the binary search against a plain scan, and the line readers (long lines, a last line with no newline).
module main

import os
import time

// et_dir is a new empty folder for one test.
fn et_dir(name string) string {
	dir := os.join_path(os.real_path(os.temp_dir()), 'spokd-ev-${name}-${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

// et_log opens a log in dir and writes n events: level by i % 3, mac m<i % 2>, message "event <i>".
fn et_log(dir string, n int) &EvLog {
	mut e := ev_open(dir) or { panic(err) }
	et_add(mut e, 0, n)
	return e
}

// et_add writes the events from..to-1 as et_log does, flushing as the beat would.
fn et_add(mut e EvLog, from int, to int) {
	for i in from .. to {
		e.push(ev_levels[i % 3], 'm${i % 2}', 'event ${i}')
		if i % 5000 == 4999 {
			e.flush()
		}
	}
	e.flush()
}

// et_seqs is the seq of each line of a page.
fn et_seqs(p EvPage) []i64 {
	return p.lines.map(ev_line_seq(it))
}

fn test_ev_time_is_iso_8601_with_its_offset() {
	t := time.Time{
		year:   2026
		month:  12
		day:    5
		hour:   9
		minute: 7
		second: 3
	}
	assert ev_time(t, 7 * 3600) == '2026-12-05T09:07:03+07:00'
	assert ev_time(t, -(5 * 3600 + 30 * 60)) == '2026-12-05T09:07:03-05:30'
	assert ev_time(t, 0) == '2026-12-05T09:07:03+00:00'
	now := ev_now()
	assert now.len == 25 && now[10] == `T` && now[19] in [`+`, `-`], now
}

fn test_ev_lines_have_seq_time_level_mac_message_on_one_line() {
	dir := et_dir('lines')
	mut e := ev_open(dir) or { panic(err) }
	e.push('warn', 'my mac', 'two\nlines\tand \x1b[31mcolour')
	e.push('info', '', 'x'.repeat(3000))
	p := e.page(EvQuery{})
	assert p.lines.len == 2
	seq, t, level, mac, msg, ok := ev_fields(p.lines[0])
	assert ok && seq == '1' && t.len == 25 && level == 'warn' && mac == 'my_mac', p.lines[0]
	assert msg == 'twolines and [31mcolour', msg
	assert p.lines[1].ends_with(' info - ' + 'x'.repeat(ev_msg_max))
	assert p.next_after == 2 && p.prev_before == 1 && !p.more
	os.rmdir_all(dir) or {}
}

fn test_ev_seq_goes_on_after_a_restart_and_a_cut_line_is_ended() {
	dir := et_dir('restart')
	mut e := et_log(dir, 10)
	assert e.seq == 10
	// a crash in the middle of a write: the last line has no newline
	mut f := os.open_append(os.join_path(dir, ev_name)) or { panic(err) }
	f.write_string('11 2026-12-25T00:00:00+07:00 info hub half') or { panic(err) }
	f.close()
	mut e2 := ev_open(dir) or { panic(err) }
	assert e2.seq == 11
	e2.push('info', 'hub', 'after the restart')
	p := e2.page(EvQuery{})
	assert et_seqs(p) == [i64(1), 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]
	assert p.lines.last().ends_with('after the restart')
	os.rmdir_all(dir) or {}
}

fn test_ev_rotation_keeps_two_files_and_the_cursors_cross_them() {
	dir := et_dir('rotate')
	mut e := et_log(dir, 70000) // about 3 MB of lines: one rotation
	cur := os.join_path(dir, ev_name)
	old := os.join_path(dir, ev_old_name)
	assert os.exists(old) && i64(os.file_size(cur)) <= ev_cap && i64(os.file_size(old)) <= ev_cap
	mut f := os.open(old) or { panic(err) }
	first_cur := ev_seq_at(f, 0)
	f.close()
	mut g := os.open(cur) or { panic(err) }
	boundary := ev_seq_at(g, 0)
	g.close()
	assert first_cur == 1 && boundary > 1
	// after: a page that starts in the old file and ends in the current one
	p := e.page(EvQuery{ after: boundary - 3, limit: 5 })
	assert et_seqs(p) == [boundary - 2, boundary - 1, boundary, boundary + 1, boundary + 2]
	assert p.more && p.next_after == boundary + 2 && p.prev_before == boundary - 2
	// before: the same lines, read backward
	b := e.page(EvQuery{ before: boundary + 3, limit: 5 })
	assert et_seqs(b) == et_seqs(p) && b.more && b.prev_before == boundary - 2
	// a third file's worth: the oldest lines are gone, an old cursor answers from the oldest kept line and says so
	et_add(mut e, 70000, 140000)
	mut h := os.open(old) or { panic(err) }
	oldest := ev_seq_at(h, 0)
	h.close()
	assert oldest > boundary
	q := e.page(EvQuery{ after: 5, limit: 3 })
	assert et_seqs(q) == [oldest, oldest + 1, oldest + 2] && q.note.contains('older than the oldest'), q.note
	z := e.page(EvQuery{ before: oldest, limit: 3 })
	assert z.lines.len == 0 && !z.more && z.note.contains('nothing older')
	os.rmdir_all(dir) or {}
}

fn test_ev_tail_polling_and_a_cursor_from_a_removed_log() {
	dir := et_dir('poll')
	mut e := et_log(dir, 500)
	t := e.page(EvQuery{ limit: 50 })
	assert et_seqs(t)[0] == 451 && et_seqs(t).last() == 500 && t.more && t.next_after == 500
	assert t.prev_before == 451
	none_new := e.page(EvQuery{ after: t.next_after })
	assert none_new.lines.len == 0 && none_new.next_after == 500 && !none_new.more
	et_add(mut e, 500, 503)
	nw := e.page(EvQuery{ after: t.next_after })
	assert et_seqs(nw) == [i64(501), 502, 503] && nw.next_after == 503 && !nw.more
	older := e.page(EvQuery{ before: t.prev_before, limit: 50 })
	assert et_seqs(older)[0] == 401 && et_seqs(older).last() == 450 && older.more
	first := e.page(EvQuery{ before: 3 })
	assert et_seqs(first) == [i64(1), 2] && !first.more
	// the log was removed: a cursor from before starts again from the oldest line
	os.rmdir_all(dir) or {}
	mut e2 := et_log(et_dir('poll'), 5)
	r := e2.page(EvQuery{ after: 503 })
	assert et_seqs(r) == [i64(1), 2, 3, 4, 5] && r.note.contains('reset'), r.note
	mut em := ev_open(et_dir('poll-empty')) or { panic(err) }
	ep := em.page(EvQuery{ after: 7 })
	assert ep.lines.len == 0 && ep.next_after == 0 && ep.note != ''
	os.rmdir_all(e2.dir) or {}
	os.rmdir_all(em.dir) or {}
}

fn test_ev_filters_level_mac_and_text() {
	dir := et_dir('filter')
	mut e := et_log(dir, 300)
	warn := e.page(EvQuery{ level: 1, limit: 2000 })
	assert warn.lines.len == 200 && warn.lines.all(!it.contains(' info '))
	errs := e.page(EvQuery{ level: 2, mac: 'm1', limit: 2000 })
	// error = i % 3 == 2, m1 = i odd: i % 6 == 5
	assert errs.lines.len == 50 && errs.lines.all(it.contains(' error m1 '))
	txt := e.page(EvQuery{ q: 'event 29', limit: 2000 })
	assert txt.lines.len == 1 + 10 // event 29, 290..299
	// a filter does not stop the cursor: next_after is the newest line read
	assert txt.next_after == 300
	// q looks in the line as /log.txt shows it, the label of its Mac included
	labelled := e.page(EvQuery{
		q:      '[m1 8gb] event 29'
		labels: {
			'm1': 'M1 8Gb'
		}
		limit:  2000
	})
	assert labelled.lines.len == 1 + 5 // the odd ones: event 29, 291, 293, 295, 297, 299
	assert e.page(EvQuery{ q: '[m1 8gb]', limit: 2000 }).lines.len == 0, 'no label given: no match'
	os.rmdir_all(dir) or {}
}

fn test_ev_seek_finds_what_a_plain_scan_finds() {
	dir := et_dir('seek')
	et_log(dir, 20000)
	path := os.join_path(dir, ev_name)
	size := i64(os.file_size(path))
	mut f := os.open(path) or { panic(err) }
	text := os.read_file(path) or { panic(err) }
	mut starts := map[i64]i64{} // seq -> byte
	mut at := i64(0)
	for line in text.split_into_lines() {
		starts[ev_line_seq(line)] = at
		at += line.len + 1
	}
	for c in [i64(0), 1, 2, 777, 9999, 10000, 15123, 19998, 19999, 20000, 20001] {
		want := starts[c + 1] or { size }
		assert ev_seek(f, size, c) == want, 'c=${c}'
	}
	f.close()
	os.rmdir_all(dir) or {}
}

fn test_ev_line_readers_long_lines_and_an_unfinished_last_line() {
	dir := et_dir('readers')
	path := os.join_path(dir, 'out.log')
	long := 'y'.repeat(150 * 1024)
	os.write_file(path, 'a\n\nbb\n${long}\ntail') or { panic(err) }
	size := i64(os.file_size(path))
	mut f := os.open(path) or { panic(err) }
	mut r := line_fwd(f, 0, size)
	mut got := []string{}
	for {
		line, _, _ := r.next(false) or { break }
		got << line
	}
	assert got.len == 3 + 3, 'long line in 3 pieces' // a, '', bb, 64K, 64K, 22K
	assert got[..3] == ['a', '', 'bb'] && got[3..].join('') == long
	assert r.at_offset() == size - 4, 'the unfinished line waits'
	mut r2 := line_fwd(f, size - 4, size)
	line, start, end := r2.next(true) or { panic('partial') }
	assert line == 'tail' && start == size - 4 && end == size
	mut b := line_back(f, size, 0)
	mut back := []string{}
	for {
		l, _, _ := b.prev() or { break }
		back << l
	}
	assert back[0] == 'tail' && back.last() == 'a' && back[back.len - 2] == ''
	assert back[1..back.len - 3].reverse().join('') == long
	assert back.all(it.len <= ev_line_read_max), 'backward pieces are 64 KB at most, as forward'
	assert line_last_start(f, size) == size - 4
	f.close()
	os.rmdir_all(dir) or {}
}

fn test_txt_strip_removes_c1_and_bidi_controls_and_keeps_the_rest() {
	assert txt_strip('a\x1b[31mb\x07c\x7f') == 'a[31mbc'
	nel := [u8(0xc2), 0x85].bytestr()
	csi := [u8(0xc2), 0x9b].bytestr()
	rlo := [u8(0xe2), 0x80, 0xae].bytestr()
	lri := [u8(0xe2), 0x81, 0xa6].bytestr()
	lrm := [u8(0xe2), 0x80, 0x8e].bytestr()
	assert txt_strip('x${nel}y${csi}z${rlo}w${lri}v${lrm}u') == 'xyzwvu'
	assert txt_strip('été 16Gb — ok ½ ✓') == 'été 16Gb — ok ½ ✓', 'printable text is kept'
	broken := [u8(`a`), 0xc2].bytestr()
	assert txt_strip(broken) == broken, 'a cut sequence is kept as it is'
	assert ev_clean('job x${nel} failed\tnow') == 'job x failed now'
}
