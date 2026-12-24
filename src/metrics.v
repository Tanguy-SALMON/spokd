// metrics.v: what a Mac reports about itself for the load balancer (PLAN-BALANCE.md, "What each Mac reports").
// MacMetrics is the shared type sent in `alive`; the parsers are pure (tested in metrics_test.v), the readers run a
// system tool or a sysctl. No sudo, no powermetrics, no private Apple API.
module main

import os

// metrics_notifyutil is called by absolute path: launchd gives PATH=/usr/bin:/bin:/usr/sbin:/sbin only.
const metrics_notifyutil = '/usr/bin/notifyutil'

// metrics_profiler is called by absolute path, same reason as metrics_notifyutil.
const metrics_profiler = '/usr/sbin/system_profiler'

// metrics_thermal_key is the notify key macOS itself uses to slow the CPU down (0 nominal .. 3+ critical).
const metrics_thermal_key = 'com.apple.system.thermalpressurelevel'

// metrics_model_label is the line of `system_profiler SPHardwareDataType` that names the Mac.
const metrics_model_label = 'Model Name:'

// metrics_no_fan_word: every MacBook Air has no fan; every other Apple silicon Mac has one.
const metrics_no_fan_word = 'Air'

// MacMetrics is what one Mac says about itself. An old spoke sends none of the new fields: the zero values and
// fan = true mean "no reason to hold"; mem_total_mb == 0 means memory is unknown, so the fit rule is skipped.
pub struct MacMetrics {
pub:
	cores        int
	load         f64
	mem_free_mb  int
	mem_total_mb int
	pressure     int // 1 normal, 2 warn, 4 critical, 0 unknown
	thermal      int // 0 nominal, 1 moderate, 2 heavy, 3+ critical
	fan          bool = true
}

// metrics_thermal_parse reads the output of `notifyutil -g com.apple.system.thermalpressurelevel`
// ("com.apple.system.thermalpressurelevel 0"). Returns the level, or 0 when the output is unreadable.
fn metrics_thermal_parse(out string) int {
	for line in out.split_into_lines() {
		f := line.fields()
		if f.len == 2 && f[0] == metrics_thermal_key && metrics_is_digits(f[1]) {
			return f[1].int()
		}
	}
	return 0
}

// metrics_is_digits is true when s is a non-empty run of ASCII digits (a plain `.int()` reads junk as 0 silently).
fn metrics_is_digits(s string) bool {
	if s.len == 0 {
		return false
	}
	for c in s {
		if !c.is_digit() {
			return false
		}
	}
	return true
}

// metrics_fan_from_model reads the output of `system_profiler SPHardwareDataType`. Returns false when the
// 'Model Name:' line holds "Air" (no fan), true otherwise, and true when no such line is found (unreadable).
fn metrics_fan_from_model(out string) bool {
	for line in out.split_into_lines() {
		t := line.trim_space()
		if t.starts_with(metrics_model_label) {
			return !t.all_after(metrics_model_label).contains(metrics_no_fan_word)
		}
	}
	return true
}

// metrics_group_rss_mb sums the resident memory of one process group from the output of `ps -axo pgid=,rss=`
// (rss in KB). Lines that are not two numbers are skipped. Returns MB, rounded down.
fn metrics_group_rss_mb(ps_out string, pgid int) int {
	mut kb := i64(0)
	for line in ps_out.split_into_lines() {
		f := line.fields()
		if f.len == 2 && metrics_is_digits(f[0]) && metrics_is_digits(f[1]) && f[0].int() == pgid {
			kb += f[1].i64()
		}
	}
	return int(kb / 1024)
}

// metrics_read_thermal runs notifyutil and returns the thermal level; 0 when the tool fails.
fn metrics_read_thermal() int {
	r := os.exec([metrics_notifyutil, '-g', metrics_thermal_key])
	if r.exit_code != 0 {
		return 0
	}
	return metrics_thermal_parse(r.output)
}

// metrics_read_fan runs system_profiler once (it takes about a second: call it at start only); true when it fails.
fn metrics_read_fan() bool {
	r := os.exec([metrics_profiler, 'SPHardwareDataType'])
	if r.exit_code != 0 {
		return true
	}
	return metrics_fan_from_model(r.output)
}

// metrics_read_pressure is kern.memorystatus_vm_pressure_level (1 normal, 2 warn, 4 critical); 0 when unreadable.
fn metrics_read_pressure() int {
	return int(spoke_sysctl('kern.memorystatus_vm_pressure_level'))
}

// metrics_read_total_mb is the installed memory (hw.memsize) in MB; 0 when unreadable.
fn metrics_read_total_mb() int {
	return int(spoke_sysctl('hw.memsize') / (1024 * 1024))
}
