// metrics_test.v: the parsers of metrics.v on fixed outputs, the defaults an old spoke leaves, and the readers on this Mac.
module main

import os
import time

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
}

// test_group_rss_measures_a_real_group checks the one ps call of sample_memory on a real process group: a group that
// holds 64 MB more reads at least 48 MB more; an unknown group reads 0. It fails when the parser or the ps arguments
// read nothing (a sum of 0) or the wrong group.
fn test_group_rss_measures_a_real_group() {
	log := os.join_path(os.temp_dir(), 'spokd-metrics-rss-${os.getpid()}.log')
	defer {
		os.rm(log) or {}
	}
	// two processes in one group: a shell and a child holding 64 MB of written memory (perl is in every macOS)
	mut p := proc_start('perl -e \'my \$x = "x" x (64*1024*1024); sleep 30\' & sleep 30', os.temp_dir(),
		map[string]string{}, log)!
	defer {
		p.stop()
	}
	mut got := 0
	for _ in 0 .. 100 {
		r := os.exec(metrics_ps[..])
		assert r.exit_code == 0
		got = metrics_group_rss_mb(r.output, p.pid)
		if got >= 48 {
			break
		}
		time.sleep(50 * time.millisecond)
	}
	assert got >= 48, 'group ${p.pid} reads ${got} MB'
	assert got < 1024, 'group ${p.pid} reads ${got} MB'
	r := os.exec(metrics_ps[..])
	assert metrics_group_rss_mb(r.output, 999999) == 0
}

// test_sensor_reads_thermal_every_5_s checks that the thermal level is read at the first call and then only once 5 s
// have passed (notifyutil is a child process), and that fan and memory come from metrics_fixed.
fn test_sensor_reads_thermal_every_5_s() {
	mut s := MetricsSensor{}
	a := s.read(100.0)
	assert s.thermal_at == 100.0
	s.read(104.9)
	assert s.thermal_at == 100.0
	s.read(105.0)
	assert s.thermal_at == 105.0
	fan, total := metrics_fixed()
	assert a.fan == fan && a.mem_total_mb == total && total > 1024
	assert a.pressure in [1, 2, 4] && a.cores > 0
}

// test_read_fan_matches_the_model checks the fan reader against the Model Name read here.
fn test_read_fan_matches_the_model() {
	r := os.exec(['/usr/sbin/system_profiler', 'SPHardwareDataType'])
	assert r.exit_code == 0
	assert metrics_read_fan() == !r.output.contains('Model Name: MacBook Air')
}
