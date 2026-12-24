// metrics_test.v: the parsers of metrics.v on fixed outputs, the defaults an old spoke leaves, and the readers on this Mac.
module main

import os

// test_thermal_parse_reads_the_level checks every level notifyutil prints.
fn test_thermal_parse_reads_the_level() {
	assert metrics_thermal_parse('com.apple.system.thermalpressurelevel 0\n') == 0
	assert metrics_thermal_parse('com.apple.system.thermalpressurelevel 1') == 1
	assert metrics_thermal_parse('com.apple.system.thermalpressurelevel 2\n') == 2
	assert metrics_thermal_parse('com.apple.system.thermalpressurelevel 4\n') == 4
}

// test_thermal_parse_unreadable_is_zero checks that junk never reads as a hold.
fn test_thermal_parse_unreadable_is_zero() {
	assert metrics_thermal_parse('') == 0
	assert metrics_thermal_parse('com.apple.system.thermalpressurelevel') == 0
	assert metrics_thermal_parse('com.apple.system.thermalpressurelevel x2') == 0
	assert metrics_thermal_parse('com.apple.system.thermalpressurelevel -1') == 0
	assert metrics_thermal_parse('other.key 3') == 0
	assert metrics_thermal_parse('notifyutil: command not found') == 0
}

// test_fan_from_model_air_has_none checks the Air rule on real-looking output.
fn test_fan_from_model_air_has_none() {
	air := 'Hardware:\n\n    Hardware Overview:\n\n      Model Name: MacBook Air\n      Chip: Apple M2\n'
	pro := 'Hardware:\n\n    Hardware Overview:\n\n      Model Name: MacBook Pro\n      Chip: Apple M5\n'
	mini := '      Model Name: Mac mini\n      Model Identifier: Macmini9,1\n'
	assert metrics_fan_from_model(air) == false
	assert metrics_fan_from_model(pro) == true
	assert metrics_fan_from_model(mini) == true
}

// test_fan_from_model_unreadable_is_true checks that missing output means "has a fan" (no reason to hold).
fn test_fan_from_model_unreadable_is_true() {
	assert metrics_fan_from_model('') == true
	assert metrics_fan_from_model('Chip: Apple M1\nModel Identifier: MacBookAir10,1\n') == true
}

// test_group_rss_sums_one_group checks the sum, the KB to MB step and the skipped lines.
fn test_group_rss_sums_one_group() {
	out := '    1  13952\n  500  1024000\n  500   524288\n  501  999999\n garbage line\n 500\n\n'
	assert metrics_group_rss_mb(out, 500) == 1512
	assert metrics_group_rss_mb(out, 501) == 976
	assert metrics_group_rss_mb(out, 777) == 0
	assert metrics_group_rss_mb('', 500) == 0
}

// test_old_spoke_defaults_mean_no_hold checks the zero values a spoke without the new fields leaves.
fn test_old_spoke_defaults_mean_no_hold() {
	m := MacMetrics{
		cores: 8
		load:  1.5
	}
	assert m.fan == true
	assert m.thermal == 0
	assert m.pressure == 0
	assert m.mem_total_mb == 0
	assert m.mem_free_mb == 0
}

// test_readers_on_this_mac checks the readers give sane values here (macOS only).
fn test_readers_on_this_mac() {
	assert metrics_read_total_mb() > 1024
	p := metrics_read_pressure()
	assert p in [1, 2, 4]
	t := metrics_read_thermal()
	assert t >= 0 && t < 10
	ps := os.exec(['/bin/ps', '-axo', 'pgid=,rss=', '-p', os.getpid().str()])
	assert ps.exit_code == 0
	assert metrics_group_rss_mb(ps.output, os.getpid()) >= 0
}

// test_read_fan_matches_the_model checks the fan reader against the Model Name read here.
fn test_read_fan_matches_the_model() {
	r := os.exec(['/usr/sbin/system_profiler', 'SPHardwareDataType'])
	assert r.exit_code == 0
	assert metrics_read_fan() == !r.output.contains('Model Name: MacBook Air')
}
