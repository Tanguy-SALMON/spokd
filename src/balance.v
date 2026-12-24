// balance.v: who gets the next job (PLAN-BALANCE.md, "Who gets the next job"). Pure functions: no I/O, no clock;
// the caller passes the time (`now`, in seconds) and the metrics each Mac last sent in `alive`.
// Order: the Macs listed in `priority` (spokd.json) in list order, then the unlisted ones, then the hub unless listed.
// A Mac with a free place takes the job unless balance_hold gives a reason; running jobs are never stopped or moved.
// MacMetrics is defined in metrics.v. Tests: src/balance_test.v.
module main

// A job never measured counts as 1 GB (PLAN-BALANCE.md, "Memory per job").
const balance_default_need_mb = 1024

// Memory pressure level macOS reports as critical (kern.memorystatus_vm_pressure_level: 1 normal, 2 warn, 4 critical).
const balance_pressure_critical = 4

// Thermal level that holds a Mac without a fan (1 = moderate: an Air slows down already).
const balance_thermal_nofan = 1

// Thermal level that holds a Mac with a fan (2 = heavy).
const balance_thermal_fan = 2

// Thermal level that holds even an idle Mac (3+ = critical), the only thermal reason that may stall a run.
const balance_thermal_critical = 3

// Seconds after a job is given before the same busy Mac gets another: the new job's memory is not visible yet.
const balance_settle_s = 5.0

// BalanceMac is what the hub knows of one Mac when it chooses where a waiting job goes.
pub struct BalanceMac {
pub:
	name        string
	metrics     MacMetrics
	free_places int // places with no job and no held job
	running     int // jobs running now on this Mac
	last_given  f64 // time (s) the last job was given to it, 0 = never
	pending_mb  int // what its running jobs have yet to grow to (MB)
}

// balance_rank gives the order of a Mac: its index in `priority` when listed, then every unlisted Mac
// (priority.len), then the hub (priority.len + 1) unless the hub is listed. Lower comes first.
pub fn balance_rank(name string, priority []string, hub string) int {
	idx := priority.index(name)
	if idx >= 0 {
		return idx
	}
	if name == hub {
		return priority.len + 1
	}
	return priority.len
}

// balance_need returns the memory a job is expected to need: its last measured peak, or 1 GB when never measured (0 or less).
fn balance_need(need_mb int) int {
	return if need_mb > 0 { need_mb } else { balance_default_need_mb }
}

// balance_hot returns a reason when the Mac is too hot for a new job beside running ones, '' otherwise.
// No fan: held from thermal 1 (moderate); with a fan: from thermal 2 (heavy).
fn balance_hot(mm MacMetrics) string {
	if !mm.fan && mm.thermal >= balance_thermal_nofan {
		return 'hot (thermal ${mm.thermal}, no fan)'
	}
	if mm.fan && mm.thermal >= balance_thermal_fan {
		return 'hot (thermal ${mm.thermal})'
	}
	return ''
}

// balance_idle_hold returns the reason an idle Mac (no running job) may not take one: only critical pressure or
// critical heat, so a run never stalls on memory estimates or a moderate thermal level. '' when it may take one.
fn balance_idle_hold(mm MacMetrics) string {
	if mm.pressure >= balance_pressure_critical {
		return 'memory pressure critical'
	}
	if mm.thermal >= balance_thermal_critical {
		return 'hot (thermal ${mm.thermal}, critical)'
	}
	return ''
}

// balance_hold returns '' when the Mac may take a new job now, else a short plain reason for the status screen.
// need_mb is the peak the job needed last time (0 = never measured = 1 GB); now is the hub's time in seconds.
// Rules in order: no free place; idle Mac (balance_idle_hold); heat; critical pressure; the job does not fit in
// free memory less what the running jobs have yet to grow to (skipped when mem_total_mb is 0: an old spoke);
// a job was given less than 5 s ago.
pub fn balance_hold(m BalanceMac, need_mb int, now f64) string {
	if m.free_places <= 0 {
		return 'no free place'
	}
	mm := m.metrics
	if m.running == 0 {
		return balance_idle_hold(mm)
	}
	hot := balance_hot(mm)
	if hot != '' {
		return hot
	}
	if mm.pressure >= balance_pressure_critical {
		return 'memory pressure critical'
	}
	need := balance_need(need_mb)
	if mm.mem_total_mb > 0 && mm.mem_free_mb - m.pending_mb < need {
		return 'memory: ${mm.mem_free_mb - m.pending_mb} MB free after running jobs, job needs ${need} MB'
	}
	if now - m.last_given < balance_settle_s {
		return 'job given ${now - m.last_given:.1f} s ago'
	}
	return ''
}

// balance_pick returns the name of the first Mac, by balance_rank (ties keep the order of `macs`), that is not
// held by balance_hold; none when every Mac is held or the list is empty.
pub fn balance_pick(macs []BalanceMac, need_mb int, priority []string, hub string, now f64) ?string {
	mut best := -1
	mut best_rank := 0
	for i, m in macs {
		if balance_hold(m, need_mb, now) != '' {
			continue
		}
		r := balance_rank(m.name, priority, hub)
		if best < 0 || r < best_rank {
			best = i
			best_rank = r
		}
	}
	if best < 0 {
		return none
	}
	return macs[best].name
}
