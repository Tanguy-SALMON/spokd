module main

// view_test.v: the status screen text, checked against exact expected text.
// Expected lines are written out in full so a changed column shows at once.

// view_main_state is three Macs (hub, m1 and an away m2) with one failure.
fn view_main_state() View {
	return View{
		kind:   'studies'
		done:   61
		failed: 1
		left:   30
		macs:   [
			ViewMac{
				name:   'hub'
				places: 6
				load:   7.9
				cores:  10
				gap_s:  0.0
				jobs:   [
					ViewJob{
						id:      'scalper-v3'
						seconds: 23
						usual:   25
						line:    'writing by-symbol'
					},
					ViewJob{
						id:      'volume-spike'
						seconds: 11
						usual:   27.5
						line:    'loading SPY'
					},
				]
			},
			ViewMac{
				name:        'm1'
				places:      2
				load:        7.4
				cores:       8
				gap_s:       0.1
				mem_free_mb: 812
				thermal:     1
				no_fan:      true
				held:        'hot (thermal 1, no fan)'
				jobs:        [
					ViewJob{
						id:      'opening-fade'
						seconds: 4
						usual:   7.2
						line:    'loading IWM'
					},
					ViewJob{
						id:      'new-kind'
						seconds: 3
						usual:   0
						line:    'first run'
					},
				]
			},
			ViewMac{
				name:       'm2'
				away_since: '14:02'
			},
		]
		fails:  [
			ViewFail{
				id:  'regime-exits'
				mac: 'hub'
				why: 'no 1Min candles for SQQQ'
			},
		]
	}
}

fn test_view_full_state_exact_text() {
	got := view_text(view_main_state(), 80)
	want := [
		'studies   61 done   1 failed   30 left',
		'hub   2 jobs   load 7.9/10   idle 0.0 s',
		'       free 0 MB   thermal 0   fan',
		'       scalper-v3     23 s   ~92 %   writing by-symbol',
		'       volume-spike   11 s   ~40 %   loading SPY',
		'm1    2 jobs   load 7.4/8    idle 0.1 s',
		'       free 812 MB   thermal 1   no fan   held: hot (thermal 1, no fan)',
		'       opening-fade    4 s   ~55 %   loading IWM',
		'       new-kind        3 s   new     first run',
		'm2    away since 14:02',
		'failed',
		'  regime-exits   hub   no 1Min candles for SQQQ',
	].join('\n')
	assert got == want, 'got:\n${got}\nwant:\n${want}'
}

fn test_view_empty_state_is_only_the_summary() {
	got := view_text(View{ kind: 'studies' }, 80)
	assert got == 'studies   0 done   0 failed   0 left', 'got: ${got}'
}

fn test_view_sixty_jobs_fit_the_width() {
	mut jobs := []ViewJob{}
	for i in 0 .. 60 {
		jobs << ViewJob{
			id:      'j${i:02}'
			seconds: 1
			usual:   2
			line:    'x'
		}
	}
	v := View{ kind: 'studies', done: 60, left: 0, macs: [ViewMac{ name: 'hub', cores: 4, load: 3.0, jobs: jobs }] }
	lines := view_text(v, 40).split('\n')
	assert lines.len == 63, 'lines: ${lines.len}'
	assert lines[3] == '       j00   1 s   ~50 %   x', 'line 4: ${lines[3]}'
	for l in lines {
		assert l.runes().len <= 40, 'too long (${l.runes().len}): ${l}'
	}
}

fn test_view_long_names_are_cut_to_width() {
	long := 'a-very-long-mac-name-that-goes-on-and-on-for-a-while'
	v := View{ kind: 'studies', macs: [ViewMac{ name: long, cores: 8, load: 1.0, jobs: [ViewJob{ id: long, seconds: 5, usual: 10, line: long }] }], fails: [ViewFail{ id: long, mac: long, why: long }] }
	wide := view_text(v, 1000).split('\n')
	narrow := view_text(v, 30).split('\n')
	assert narrow.len == wide.len
	for i, l in wide {
		want := if l.runes().len > 30 { l.runes()[..30].string().trim_right(' ') } else { l }
		assert narrow[i] == want, 'line ${i}: got "${narrow[i]}" want "${want}"'
		assert narrow[i].runes().len <= 30
	}
}

fn test_view_removes_control_characters() {
	v := View{
		kind: 'stu\x1bdies'
		macs: [ViewMac{
			name:  'hub'
			cores: 4
			load:  1.0
			jobs:  [
				ViewJob{ id: 'x', seconds: 1, usual: 2, line: '\x1b[31mred\x07\tok\r' },
				ViewJob{ id: 'y', seconds: 1, usual: 2, line: '\x1b' },
			]
		}]
	}
	got := view_text(v, 80)
	want := [
		'studies   0 done   0 failed   0 left',
		'hub   2 jobs   load 1.0/4   idle 0.0 s',
		'       free 0 MB   thermal 0   fan',
		'       x   1 s   ~50 %   [31mredok',
		'       y   1 s   ~50 %',
	].join('\n')
	assert got == want, 'got:\n${got}\nwant:\n${want}'
	for b in got.bytes() {
		assert b == `\n` || (b >= 0x20 && b != 0x7f), 'control byte ${b} left in output'
	}
}

// test_view_estimate_above_99_percent_stays_99: a job slower than usual shows "~99 %" (an estimate is
// never 100 or more), even for absurd times, and the columns stay aligned.
fn test_view_estimate_above_99_percent_stays_99() {
	jobs := [
		ViewJob{ id: 'exact', seconds: 100, usual: 100, line: 'a' },
		ViewJob{ id: 'slow', seconds: 250, usual: 100, line: 'b' },
		ViewJob{ id: 'absurd', seconds: 1000000000, usual: 0.001, line: 'c' },
		ViewJob{ id: 'under', seconds: 99, usual: 100, line: 'd' },
		ViewJob{ id: 'zero', seconds: 0, usual: 100, line: 'e' },
	]
	v := View{ kind: 'studies', macs: [ViewMac{ name: 'hub', cores: 4, load: 1.0, jobs: jobs }] }
	got := view_text(v, 80)
	want := [
		'studies   0 done   0 failed   0 left',
		'hub   5 jobs   load 1.0/4   idle 0.0 s',
		'       free 0 MB   thermal 0   fan',
		'       exact           100 s   ~99 %   a',
		'       slow            250 s   ~99 %   b',
		'       absurd   1000000000 s   ~99 %   c',
		'       under            99 s   ~99 %   d',
		'       zero              0 s   ~0 %    e',
	].join('\n')
	assert got == want, 'got:\n${got}\nwant:\n${want}'
}

// test_view_estimate_extremes: a huge, infinite or NaN quotient is capped before any integer cast.
fn test_view_estimate_extremes() {
	assert view_estimate(ViewJob{ seconds: 1e300, usual: 1e-300 }) == '~99 %'
	zero := 0.0
	assert view_estimate(ViewJob{ seconds: zero / zero, usual: 5 }) == '~0 %'
	assert view_estimate(ViewJob{ seconds: -3, usual: 5 }) == '~0 %'
	assert view_estimate(ViewJob{ seconds: 99.9, usual: 100 }) == '~99 %'
	assert view_estimate(ViewJob{ seconds: 3, usual: 0 }) == 'new'
}

// test_view_balance_text checks the line the status shows under each Mac for the load balancer (W5 of PLAN-BALANCE.md):
// free memory, thermal level, fan or no fan always; the memory pressure when not normal; why it is held back when it is.
// A spoke of an older version (no metrics) shows thermal 0 and fan.
fn test_view_balance_text() {
	quiet := ViewMac{
		name:        'm1'
		cores:       8
		load:        1.0
		mem_free_mb: 1934
		pressure:    1
	}
	assert view_balance_text(quiet) == 'free 1934 MB   thermal 0   fan'
	busy := ViewMac{
		...quiet
		thermal:  1
		no_fan:   true
		pressure: 2
		held:     'hot (thermal 1, no fan)'
	}
	assert view_balance_text(busy) == 'free 1934 MB   thermal 1   no fan   pressure 2   held: hot (thermal 1, no fan)'
	lines := view_text(View{ kind: 'studies', macs: [busy] }, 200).split_into_lines()
	assert lines[1] == 'm1   0 jobs   load 1.0/8   idle 0.0 s', 'the header is unchanged'
	assert lines[2] == '       free 1934 MB   thermal 1   no fan   pressure 2   held: hot (thermal 1, no fan)'
	away := view_text(View{ macs: [ViewMac{ ...busy, away_since: '14:02' }] }, 200).split_into_lines()
	assert away.len == 2 && away[1] == 'm1   away since 14:02', 'a Mac that is away shows no metrics'
	// a reason from the network is cleaned like every other text
	assert !view_text(View{ macs: [ViewMac{ ...busy, held: 'a\x1b[31mb' }] }, 200).contains('\x1b')
}
