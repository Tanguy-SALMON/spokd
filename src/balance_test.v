// balance_test.v: tests of balance.v (priority order, every hold reason and its boundary, the stall rule, an old spoke
// that sends no new metric, no Mac free). Pure: no network, no clock.
module main

// Priority list of the test (PLAN-BALANCE.md: M2, then M1, then the hub).
const bt_priority = ['Tanguys-Macbook', 'm1', 'hub']

// Hub name of the test.
const bt_hub = 'hub'

// A time far from any last_given, so the 5 s rule never holds unless a test sets it.
const bt_now = 1000.0

// bt_metrics returns healthy metrics of a 16 GB Mac with a fan: nothing holds it.
fn bt_metrics() MacMetrics {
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

// bt_busy returns a Mac with one running job, one free place and healthy metrics.
fn bt_busy(name string, mm MacMetrics) BalanceMac {
	return BalanceMac{
		name:        name
		metrics:     mm
		free_places: 1
		running:     1
		last_given:  0
	}
}

// test_rank_listed_then_unlisted_then_hub checks the order: listed Macs in list order, unlisted, then an unlisted hub.
fn test_rank_listed_then_unlisted_then_hub() {
	assert balance_rank('Tanguys-Macbook', bt_priority, bt_hub) == 0
	assert balance_rank('m1', bt_priority, bt_hub) == 1
	assert balance_rank('hub', bt_priority, bt_hub) == 2
	assert balance_rank('other', bt_priority, bt_hub) == 3
	// hub not listed: after every unlisted Mac
	assert balance_rank('other', ['m1'], bt_hub) == 1
	assert balance_rank('hub', ['m1'], bt_hub) == 2
	assert balance_rank('hub', []string{}, bt_hub) == 1
	assert balance_rank('x', []string{}, bt_hub) == 0
}

// test_pick_follows_priority checks that the first free Mac by priority wins, whatever the order of the list.
fn test_pick_follows_priority() {
	macs := [bt_busy('hub', bt_metrics()), bt_busy('m1', bt_metrics()),
		bt_busy('Tanguys-Macbook', bt_metrics())]
	assert balance_pick(macs, 500, bt_priority, bt_hub, bt_now) or { '' } == 'Tanguys-Macbook'
	// the M2 full: the M1
	mut full := bt_busy('Tanguys-Macbook', bt_metrics())
	full = BalanceMac{
		...full
		free_places: 0
	}
	macs2 := [macs[0], macs[1], full]
	assert balance_pick(macs2, 500, bt_priority, bt_hub, bt_now) or { '' } == 'm1'
	// only the hub left
	m1_full := BalanceMac{
		...macs[1]
		free_places: 0
	}
	assert balance_pick([macs[0], m1_full, full], 500, bt_priority, bt_hub, bt_now) or { '' } == 'hub'
}

// test_pick_unlisted_before_unlisted_hub checks that an unlisted spoke goes before a hub that is not listed.
fn test_pick_unlisted_before_unlisted_hub() {
	macs := [bt_busy('hub', bt_metrics()), bt_busy('extra', bt_metrics())]
	assert balance_pick(macs, 500, ['m1'], bt_hub, bt_now) or { '' } == 'extra'
}

// test_no_mac_free checks that none comes back when every Mac is held, and for an empty list.
fn test_no_mac_free() {
	mut a := bt_busy('m1', bt_metrics())
	a = BalanceMac{
		...a
		free_places: 0
	}
	b := BalanceMac{
		...bt_busy('hub', bt_metrics())
		last_given: bt_now - 1
	}
	if _ := balance_pick([a, b], 500, bt_priority, bt_hub, bt_now) {
		assert false, 'expected none'
	}
	if _ := balance_pick([]BalanceMac{}, 500, bt_priority, bt_hub, bt_now) {
		assert false, 'expected none for an empty list'
	}
}

// test_hold_no_free_place checks the first rule, also for an idle Mac and a negative count.
fn test_hold_no_free_place() {
	m := BalanceMac{
		name:        'm1'
		metrics:     bt_metrics()
		free_places: 0
	}
	assert balance_hold(m, 500, bt_now) == 'no free place'
	assert balance_hold(BalanceMac{ ...m, free_places: -1 }, 500, bt_now) == 'no free place'
	assert balance_hold(BalanceMac{ ...m, free_places: 1 }, 500, bt_now) == ''
}

// test_hold_thermal_no_fan checks the no-fan boundary: thermal 0 takes, thermal 1 holds.
fn test_hold_thermal_no_fan() {
	air := MacMetrics{
		...bt_metrics()
		fan: false
	}
	assert balance_hold(bt_busy('m1', air), 500, bt_now) == ''
	r := balance_hold(bt_busy('m1', MacMetrics{ ...air, thermal: 1 }), 500, bt_now)
	assert r.starts_with('hot'), r
}

// test_hold_thermal_fan checks the fan boundary: thermal 1 takes, thermal 2 holds.
fn test_hold_thermal_fan() {
	assert balance_hold(bt_busy('m1', MacMetrics{ ...bt_metrics(), thermal: 1 }), 500, bt_now) == ''
	r := balance_hold(bt_busy('m1', MacMetrics{ ...bt_metrics(), thermal: 2 }), 500, bt_now)
	assert r.starts_with('hot'), r
}

// test_hold_pressure checks the pressure boundary on a busy Mac: 2 (warn) takes, 4 (critical) holds.
fn test_hold_pressure() {
	assert balance_hold(bt_busy('m1', MacMetrics{ ...bt_metrics(), pressure: 2 }), 500, bt_now) == ''
	assert balance_hold(bt_busy('m1', MacMetrics{ ...bt_metrics(), pressure: 4 }), 500, bt_now) == 'memory pressure critical'
}

// test_hold_memory_fit checks free memory less pending against the need, at the exact boundary.
fn test_hold_memory_fit() {
	mm := MacMetrics{
		...bt_metrics()
		mem_free_mb: 3000
	}
	m := BalanceMac{
		...bt_busy('m1', mm)
		pending_mb: 1000
	}
	// 3000 - 1000 = 2000 free after running jobs
	assert balance_hold(m, 2000, bt_now) == ''
	r := balance_hold(m, 2001, bt_now)
	assert r.starts_with('memory:'), r
	// need 0 = never measured = 1024
	low := BalanceMac{
		...m
		pending_mb: 3000 - 1023
	}
	assert balance_hold(low, 0, bt_now).starts_with('memory:')
	assert balance_hold(BalanceMac{ ...low, pending_mb: 3000 - 1024 }, 0, bt_now) == ''
}

// test_hold_memory_unknown checks that mem_total_mb 0 (memory unknown) skips the fit rule.
fn test_hold_memory_unknown() {
	mm := MacMetrics{
		...bt_metrics()
		mem_free_mb:  0
		mem_total_mb: 0
	}
	assert balance_hold(bt_busy('m1', mm), 4000, bt_now) == ''
}

// test_hold_recent_job checks the 5 s rule on a busy Mac: 4.9 s ago holds, 5 s ago takes.
fn test_hold_recent_job() {
	m := bt_busy('m1', bt_metrics())
	r := balance_hold(BalanceMac{ ...m, last_given: bt_now - 4.9 }, 500, bt_now)
	assert r.starts_with('job given'), r
	assert balance_hold(BalanceMac{ ...m, last_given: bt_now - 5.0 }, 500, bt_now) == ''
}

// test_idle_mac_never_stalls checks that a Mac running nothing takes one job despite heat below critical, warn
// pressure, a job given just now and too little memory; only critical pressure or thermal >= 3 hold it.
fn test_idle_mac_never_stalls() {
	mm := MacMetrics{
		...bt_metrics()
		mem_free_mb: 100
		pressure:    2
		thermal:     2
		fan:         false
	}
	idle := BalanceMac{
		name:        'm1'
		metrics:     mm
		free_places: 1
		running:     0
		last_given:  bt_now
		pending_mb:  50
	}
	assert balance_hold(idle, 2600, bt_now) == ''
	assert balance_hold(BalanceMac{ ...idle, metrics: MacMetrics{ ...mm, pressure: 4 } }, 2600,
		bt_now) == 'memory pressure critical'
	r := balance_hold(BalanceMac{ ...idle, metrics: MacMetrics{ ...mm, thermal: 3 } }, 2600,
		bt_now)
	assert r.starts_with('hot'), r
	assert balance_pick([idle], 2600, bt_priority, bt_hub, bt_now) or { '' } == 'm1'
}

// test_old_spoke_zero_metrics checks that a spoke sending none of the new fields (zero values, fan true) is not held,
// busy or idle.
fn test_old_spoke_zero_metrics() {
	old := BalanceMac{
		name:        'm1'
		metrics:     MacMetrics{}
		free_places: 2
		running:     1
	}
	assert old.metrics.fan
	assert balance_hold(old, 2600, bt_now) == ''
	assert balance_hold(BalanceMac{ ...old, running: 0 }, 0, bt_now) == ''
}

// test_last_given_zero_is_never checks that last_given 0 means "never given": a monotonic clock may read under 5 s
// just after the Mac starts, and that must not hold a busy Mac.
fn test_last_given_zero_is_never() {
	m := bt_busy('m1', bt_metrics())
	assert balance_hold(m, 500, 1.0) == ''
	assert balance_hold(m, 500, 0.0) == ''
	r := balance_hold(BalanceMac{ ...m, last_given: 0.5 }, 500, 1.0)
	assert r.starts_with('job given'), r
}

// test_settle_comes_from_the_mac checks that the 5 s of rule 3 is the default and that the hub may pass its own.
fn test_settle_comes_from_the_mac() {
	m := BalanceMac{
		...bt_busy('m1', bt_metrics())
		last_given: bt_now - 1
	}
	assert m.settle_s == 5.0
	assert balance_hold(m, 500, bt_now) != ''
	assert balance_hold(BalanceMac{ ...m, settle_s: 0.5 }, 500, bt_now) == ''
}

// test_still_never_negative checks what a running job has yet to grow to: never below 0, even above its expected peak.
fn test_still_never_negative() {
	assert balance_still(1024, 0) == 1024
	assert balance_still(1024, 1000) == 24
	assert balance_still(1024, 1024) == 0
	assert balance_still(1024, 5000) == 0
}

// test_choose_stall_rule checks rule 4 as a whole: when no Mac runs anything, the first Mac by rank with a free place
// gets the job even when every one is held (critical); when one runs a job, none (its end makes the hub look again).
fn test_choose_stall_rule() {
	crit := MacMetrics{
		...bt_metrics()
		pressure: 4
		thermal:  3
	}
	idle := [
		BalanceMac{
			name:        'hub'
			metrics:     crit
			free_places: 2
		},
		BalanceMac{
			name:        'm1'
			metrics:     crit
			free_places: 1
		},
		BalanceMac{
			name:    'Tanguys-Macbook'
			metrics: crit
		},
	]
	assert balance_pick(idle, 500, bt_priority, bt_hub, bt_now) == none
	assert balance_choose(idle, 500, bt_priority, bt_hub, bt_now) or { '' } == 'm1'
	mut busy := idle.clone()
	busy[2] = BalanceMac{
		...busy[2]
		running: 1
	}
	if got := balance_choose(busy, 500, bt_priority, bt_hub, bt_now) {
		assert false, 'gave to ${got} while a Mac runs a job'
	}
	// not held: balance_choose is balance_pick
	assert balance_choose([bt_busy('hub', bt_metrics()), bt_busy('m1', bt_metrics())], 500,
		bt_priority, bt_hub, bt_now) or { '' } == 'm1'
	if _ := balance_choose([]BalanceMac{}, 500, bt_priority, bt_hub, bt_now) {
		assert false, 'expected none for an empty list'
	}
}

// test_ahead_by_rank_not_hot checks who holds a job behind a running one: first by rank, never a hot Mac or one at
// critical pressure, never a Mac without such a place; memory and the 5 s rule do not count (it replaces a running job).
fn test_ahead_by_rank_not_hot() {
	ahead := fn (name string, mm MacMetrics) BalanceMac {
		return BalanceMac{
			name:         name
			metrics:      mm
			ahead_places: 1
			running:      1
			last_given:   bt_now
			pending_mb:   99999
		}
	}
	macs := [ahead('hub', bt_metrics()), ahead('m1', bt_metrics()),
		ahead('Tanguys-Macbook', bt_metrics())]
	assert balance_ahead(macs, bt_priority, bt_hub) or { '' } == 'Tanguys-Macbook'
	hot := [ahead('hub', bt_metrics()), ahead('m1', bt_metrics()),
		ahead('Tanguys-Macbook', MacMetrics{ ...bt_metrics(), thermal: 2 })]
	assert balance_ahead(hot, bt_priority, bt_hub) or { '' } == 'm1'
	crit := [ahead('hub', bt_metrics()), ahead('m1', MacMetrics{ ...bt_metrics(), pressure: 4 })]
	assert balance_ahead(crit, bt_priority, bt_hub) or { '' } == 'hub'
	none_ahead := [BalanceMac{
		...ahead('m1', bt_metrics())
		ahead_places: 0
	}]
	if got := balance_ahead(none_ahead, bt_priority, bt_hub) {
		assert false, 'gave to ${got} without a place'
	}
}

// test_hold_cpu_load_above_cores checks the load rule (asked 2026-12-24): a Mac that runs a job takes no new one while its
// 1-minute load is above its cores; equal is not above; unknown cores (0, an old spoke) skip the rule; a Mac that runs
// nothing still takes one (the stall rule); a job held behind a running one replaces it, so balance_ahead ignores the load.
fn test_hold_cpu_load_above_cores() {
	assert balance_hold(bt_busy('m1', MacMetrics{ ...bt_metrics(), load: 8.0 }), 500, bt_now) == ''
	assert balance_hold(bt_busy('m1', MacMetrics{ ...bt_metrics(), load: 9.5 }), 500, bt_now) == 'cpu: load 9.5 above 8 cores'
	assert balance_hold(bt_busy('m1', MacMetrics{ ...bt_metrics(), load: 50, cores: 0 }), 500,
		bt_now) == ''
	idle := BalanceMac{
		...bt_busy('m1', MacMetrics{ ...bt_metrics(), load: 50 })
		running: 0
	}
	assert balance_hold(idle, 500, bt_now) == ''
	hot := BalanceMac{
		name:         'm1'
		metrics:      MacMetrics{
			...bt_metrics()
			load: 50
		}
		ahead_places: 1
		running:      1
	}
	assert balance_ahead([hot], bt_priority, bt_hub) or { '' } == 'm1'
	// it comes after heat and pressure, before memory and the 5 s rule
	both := BalanceMac{
		...bt_busy('m1', MacMetrics{ ...bt_metrics(), load: 9.5, mem_free_mb: 10 })
		last_given: bt_now
	}
	assert balance_hold(both, 500, bt_now).starts_with('cpu:')
	assert balance_hold(bt_busy('m1', MacMetrics{ ...bt_metrics(), load: 9.5, thermal: 2 }),
		500, bt_now).starts_with('hot')
}
