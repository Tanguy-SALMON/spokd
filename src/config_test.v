// config_test.v: tests of config.v. The real file of Backtestd (spokd.json) is read and its list of studies is compared with the one
// of farm.sh; the strict rules (missing or unknown field, wrong type) and the key file are tested on temporary files.
module main

import os

// config_test_real: the path of the real configuration of Backtestd.
fn config_test_real() string {
	return '/Users/admin/CompilePlayGround/Backtestd/spokd.json'
}

// config_test_tmp: a new empty temporary folder; the caller removes it.
fn config_test_tmp(name string) string {
	d := os.join_path(os.temp_dir(), 'spokd-config-test-${name}-${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

// config_test_write: writes `text` as spokd.json in a new temp folder and returns the path.
fn config_test_write(name string, text string) string {
	d := config_test_tmp(name)
	p := os.join_path(d, 'spokd.json')
	os.write_file(p, text) or { panic(err) }
	return p
}

const config_test_min = '{"places":{"hub":2},"kinds":{"k":{"run":"x {id}","needs":["a"],"results":["{dir}/r"]}}}'

fn test_config_defaults_and_root() {
	p := config_test_write('defaults', config_test_min)
	defer {
		os.rmdir_all(os.dir(p)) or {}
	}
	c := config_load(p)!
	assert c.root == os.real_path(os.dir(p))
	assert c.hub_port == 8140
	assert c.find_port == 8141
	assert c.candles_port == 18122
	assert c.candles_to == '127.0.0.1:8120'
	assert c.pages_port == 18103
	assert c.pages_to == '127.0.0.1:8102'
	assert c.places['hub'] == 2
	k := c.kinds['k']
	assert k.run == 'x {id}'
	assert k.needs == ['a']
	assert k.results == ['{dir}/r']
	assert k.list == '' && k.build == '' && k.dir == '' && k.after == ''
	assert k.env.len == 0
	assert c.serve.run == '' && c.serve.needs.len == 0, 'no "serve": no program to serve'
	assert c.candles_copy == CandlesCopy{}, 'a file without "candles_copy" loads: no copy'
	assert c.priority.len == 0, 'a file without "priority" loads: the spokes, then the hub'
}

// config_test_copy: the minimal file with a "candles_copy" made of the three required fields and `extra` (',"k":v...' or '').
fn config_test_copy(extra string) string {
	return config_test_min.all_before_last('}') +
		',"candles_copy":{"build":"tools/snap.sh","root":"/tmp/ch","macs":["m2"]${extra}}}'
}

// test_config_candles_copy: the optional "candles_copy": the required fields, the defaults, and every value given.
fn test_config_candles_copy() {
	p := config_test_write('copy', config_test_copy(''))
	defer {
		os.rmdir_all(os.dir(p)) or {}
	}
	c := config_load(p)!
	assert c.candles_copy == CandlesCopy{
		build:       'tools/snap.sh'
		root:        '/tmp/ch'
		macs:        ['m2']
		port:        18124
		settle_s:    3600
		at:          '05:15'
		mode:        'shadow'
		max_body_mb: 16
	}
	q := config_test_write('copy-all', config_test_copy(',"port":18130,"settle_s":21600,"at":"00:00","mode":"local","max_body_mb":1'))
	defer {
		os.rmdir_all(os.dir(q)) or {}
	}
	d := config_load(q)!.candles_copy
	assert d.port == 18130 && d.settle_s == 21600 && d.at == '00:00' && d.mode == 'local'
		&& d.max_body_mb == 1
	r := config_test_write('copy-two', config_test_min.all_before_last('}') +
		',"candles_copy":{"build":"b","root":"/r","macs":["Tanguys-Macbook","m3"],"at":"23:59"}}')
	defer {
		os.rmdir_all(os.dir(r)) or {}
	}
	e := config_load(r)!.candles_copy
	assert e.macs == ['Tanguys-Macbook', 'm3'] && e.at == '23:59'
}

// test_config_candles_copy_missing_and_bad_values: each mistake is refused and the error names the field.
fn test_config_candles_copy_missing_and_bad_values() {
	min := config_test_min.all_before_last('}')
	for bad, why in {
		min + ',"candles_copy":{"root":"/r","macs":["m2"]}}':                  'missing field "candles_copy.build"'
		min + ',"candles_copy":{"build":"b","macs":["m2"]}}':                  'missing field "candles_copy.root"'
		min + ',"candles_copy":{"build":"b","root":"/r"}}':                    'missing field "candles_copy.macs"'
		min + ',"candles_copy":"x"}':                                          '"candles_copy" must be an object'
		config_test_copy(',"prot":18124'):                                     'unknown field "candles_copy.prot"'
		min + ',"candles_copy":{"build":" ","root":"/r","macs":["m2"]}}':      '"candles_copy.build" is empty'
		min + ',"candles_copy":{"build":"b","root":"r/x","macs":["m2"]}}':     '"candles_copy.root" must be an absolute path'
		min + ',"candles_copy":{"build":"b","root":"~/x","macs":["m2"]}}':     '"candles_copy.root" must be an absolute path'
		min + ',"candles_copy":{"build":"b","root":"/r","macs":[]}}':          '"candles_copy.macs" names no spoke'
		min + ',"candles_copy":{"build":"b","root":"/r","macs":"m2"}}':        '"candles_copy.macs" must be an array of strings'
		min + ',"candles_copy":{"build":"b","root":"/r","macs":["hub"]}}':     '"candles_copy.macs[0]" is not the name of a spoke'
		min + ',"candles_copy":{"build":"b","root":"/r","macs":["m2",""]}}':   '"candles_copy.macs[1]" is not the name of a spoke'
		min + ',"candles_copy":{"build":"b","root":"/r","macs":["a b"]}}':     '"candles_copy.macs[0]" is not the name of a spoke'
		min + ',"candles_copy":{"build":"b","root":"/r","macs":["m2","m2"]}}': 'names m2 twice'
		config_test_copy(',"port":8120'):                                      '"candles_copy.port" 8120 is already used'
		config_test_copy(',"port":8103'):                                      '"candles_copy.port" 8103 is already used'
		config_test_copy(',"port":18122'):                                     '"candles_copy.port" 18122 is already used'
		config_test_copy(',"port":8102'):                                      '"candles_copy.port" 8102 is already used'
		config_test_copy(',"port":0'):                                         '"candles_copy.port"'
		config_test_copy(',"port":"18124"'):                                   '"candles_copy.port"'
		config_test_copy(',"settle_s":59'):                                    '"candles_copy.settle_s" must be at least 60'
		config_test_copy(',"settle_s":"3600"'):                                '"candles_copy.settle_s" must be a whole number'
		config_test_copy(',"at":"5:15"'):                                      '"candles_copy.at" must be a time HH:MM'
		config_test_copy(',"at":"24:00"'):                                     '"candles_copy.at" must be a time HH:MM'
		config_test_copy(',"at":"05:60"'):                                     '"candles_copy.at" must be a time HH:MM'
		config_test_copy(',"at":"05-15"'):                                     '"candles_copy.at" must be a time HH:MM'
		config_test_copy(',"mode":"live"'):                                    '"candles_copy.mode" must be "shadow" or "local"'
		config_test_copy(',"max_body_mb":0'):                                  '"candles_copy.max_body_mb" must be from 1 to 1024'
		config_test_copy(',"max_body_mb":2000'):                               '"candles_copy.max_body_mb" must be from 1 to 1024'
	} {
		q := config_test_write('copy-bad', bad)
		config_load(q) or {
			assert err.msg().contains(why), '${bad}: ${err.msg()}'
			os.rmdir_all(os.dir(q)) or {}
			continue
		}
		os.rmdir_all(os.dir(q)) or {}
		assert false, 'accepted: ${bad}'
	}
	// the port check follows the file: another candles_port frees 18122 and takes its own
	p := config_test_write('copy-port', '{"candles_port":18130,' + config_test_copy(',"port":18122')[1..])
	defer {
		os.rmdir_all(os.dir(p)) or {}
	}
	assert config_load(p)!.candles_copy.port == 18122
	q := config_test_write('copy-port2', '{"candles_port":18130,' + config_test_copy(',"port":18130')[1..])
	defer {
		os.rmdir_all(os.dir(q)) or {}
	}
	config_load(q) or {
		assert err.msg().contains('18130 is already used')
		return
	}
	assert false, 'the port of candles_port was accepted for the copy'
}

// test_config_serve: the optional "serve" holds build, needs and run only; run and needs are required.
fn test_config_serve() {
	p := config_test_write('serve', config_test_min.all_before_last('}') +
		',"serve":{"build":"make","needs":["bin/app"],"run":"exec bin/app"}}')
	defer {
		os.rmdir_all(os.dir(p)) or {}
	}
	c := config_load(p)!
	assert c.serve == Kind{
		build: 'make'
		needs: ['bin/app']
		run:   'exec bin/app'
	}
	for bad, why in {
		'"serve":{"needs":["a"],"run":"x","env":{}}': 'unknown field "serve.env"'
		'"serve":{"needs":["a"]}':                    'missing field "serve.run"'
		'"serve":{"run":"x"}':                        'missing field "serve.needs"'
		'"serve":{"needs":["a"],"run":""}':           '"serve.run" is empty'
		'"serve":"x"':                                '"serve" must be an object'
		'"serve":{"needs":"a","run":"x"}':            '"serve.needs" must be an array of strings'
	} {
		q := config_test_write('serve-bad', config_test_min.all_before_last('}') + ',' + bad + '}')
		config_load(q) or {
			assert err.msg().contains(why), err.msg()
			os.rmdir_all(os.dir(q)) or {}
			continue
		}
		os.rmdir_all(os.dir(q)) or {}
		assert false, 'accepted: ${bad}'
	}
}

fn test_config_missing_field_is_named() {
	p := config_test_write('missing', '{"places":{"hub":2}}')
	defer {
		os.rmdir_all(os.dir(p)) or {}
	}
	config_load(p) or {
		assert err.msg().contains('kinds')
		return
	}
	assert false, 'a missing "kinds" was accepted'
}

fn test_config_missing_kind_field_is_named() {
	p := config_test_write('missingk',
		'{"places":{"hub":2},"kinds":{"k":{"run":"x","results":[]}}}')
	defer {
		os.rmdir_all(os.dir(p)) or {}
	}
	config_load(p) or {
		assert err.msg().contains('needs') && err.msg().contains('k')
		return
	}
	assert false, 'a missing "needs" was accepted'
}

fn test_config_unknown_field_is_named() {
	p := config_test_write('unknown',
		'{"places":{"hub":2},"hub_prot":1,"kinds":{"k":{"run":"x","needs":[],"results":[]}}}')
	defer {
		os.rmdir_all(os.dir(p)) or {}
	}
	config_load(p) or {
		assert err.msg().contains('hub_prot')
		return
	}
	assert false, 'an unknown field was accepted'
}

fn test_config_unknown_kind_field_is_named() {
	p := config_test_write('unknownk',
		'{"places":{"hub":2},"kinds":{"k":{"run":"x","needs":[],"results":[],"rnu":"y"}}}')
	defer {
		os.rmdir_all(os.dir(p)) or {}
	}
	config_load(p) or {
		assert err.msg().contains('rnu') && err.msg().contains('k')
		return
	}
	assert false, 'an unknown kind field was accepted'
}

fn test_config_wrong_types_are_refused() {
	bad := [
		'{"hub_port":"8140","places":{"hub":2},"kinds":{}}',
		'{"hub_port":0,"places":{"hub":2},"kinds":{}}',
		'{"hub_port":70000,"places":{"hub":2},"kinds":{}}',
		'{"places":{"hub":-1},"kinds":{}}',
		'{"places":{"hub":"2"},"kinds":{}}',
		'{"places":{"hub":2},"kinds":{"k":{"run":3,"needs":[],"results":[]}}}',
		'{"places":{"hub":2},"kinds":{"k":{"run":"x","needs":"a","results":[]}}}',
		'{"places":{"hub":2},"kinds":{"k":{"run":"x","needs":[1],"results":[]}}}',
		'{"places":{"hub":2},"kinds":{"k":{"run":"x","env":{"A":1},"needs":[],"results":[]}}}',
		'[1,2]',
		'{"places":{"hub":2},"kinds":',
		'{"places":{"hub":2},"kinds":{},"priority":"m1"}',
		'{"places":{"hub":2},"kinds":{},"priority":["m1",2]}',
	]
	for i, text in bad {
		p := config_test_write('bad${i}', text)
		config_load(p) or {
			os.rmdir_all(os.dir(p)) or {}
			continue
		}
		os.rmdir_all(os.dir(p)) or {}
		assert false, 'accepted: ${text}'
	}
	config_load('/nonexistent/spokd.json') or { return }
	assert false, 'a missing file was accepted'
}

fn test_config_fill() {
	assert config_fill('run {id} ../{dir}/x', 'day-filter', 'results/a') == 'run day-filter ../results/a/x'
	assert config_fill('{id}{id}', 'a', 'b') == 'aa'
	// one pass: a value that holds a placeholder is not expanded again
	assert config_fill('{dir} {id}', 'x', '{id}') == '{id} x'
	assert config_fill('{unknown} {', 'a', 'b') == '{unknown} {'
	assert config_fill('', 'a', 'b') == ''
}

// test_config_real_file: the real file of Backtestd loads and describes the "studies" kind of farm.sh.
fn test_config_real_file() {
	c := config_load(config_test_real())!
	assert c.root == os.dir(config_test_real())
	assert c.hub_port == 8140 && c.find_port == 8141
	assert c.candles_port == 18122 && c.candles_to == '127.0.0.1:8120'
	assert c.pages_port == 18103 && c.pages_to == '127.0.0.1:8102'
	assert c.places['hub'] == 4 && c.places['m1'] == 10
	k := c.kinds['studies']
	assert k.env['CANDLESOURCD_URL'] == 'http://127.0.0.1:18122'
	// BACKTESTD_ALGOMATIC_SOURCE was removed from the real file on purpose: it must not come back
	assert 'BACKTESTD_ALGOMATIC_SOURCE' !in k.env
	assert k.env['BACKTESTD_CACHE_DIR'] == 'data/cache'
	assert k.run.contains('leaderboard-save {id} ../{dir}')
	assert k.after.contains('survivors-best {id}')
	assert k.results == ['{dir}/leaderboard', '{dir}/by-symbol']
	// everything the program reads must exist on the hub
	assert k.needs.len > 0
	for n in k.needs {
		assert os.exists(os.join_path(c.root, n)), 'needs: ${n} does not exist'
	}
	// the API each spoke serves (when the file has it): what it reads must exist too, and it never offloads again
	if c.serve.run != '' {
		assert c.serve.run.contains('BACKTESTD_PEERS= ')
		assert c.serve.run.contains('CANDLESOURCD_URL=http://127.0.0.1:${c.candles_port}')
		assert c.serve.run.contains('BACKTESTD_PORT=${c.pages_to.all_after_last(':')}')
		for n in c.serve.needs {
			assert os.exists(os.join_path(c.root, n)), 'serve.needs: ${n} does not exist'
		}
	}
}

// config_test_sh: runs `cmd` in `dir` through sh and returns its output (the test fails when it does not exit 0).
fn config_test_sh(dir string, cmd string) string {
	r := os.exec(['/bin/sh', '-c', 'cd ${dir} && ${cmd}'])
	assert r.exit_code == 0, '${cmd}: ${r.output}'
	return r.output
}

// test_config_list_equals_farm: the list of the config (spokd_list.sh) is the list that farm.sh builds, line by line, in the same order.
fn test_config_list_equals_farm() {
	c := config_load(config_test_real())!
	k := c.kinds['studies']
	got := config_test_sh(c.root, k.list).trim_space().split_into_lines()
	// the two pipelines of farm.sh "run" (light, then heavy), copied here and checked against the text of farm.sh below
	light := "awk '/^reasons/{exit} NF>=2 && (\$2 ~ /^(2w|6w|6m)/) {print \$1}'"
	heavy := 'awk \'/^reasons/{exit} NF>=2 && \$2=="heavy" {print \$1}\''
	farm_text := os.read_file(os.join_path(c.root, 'backend', 'tools', 'farm.sh'))!
	assert farm_text.contains(light.all_after('awk ').trim("'")), 'farm.sh no longer holds the light awk program'
	assert farm_text.contains(heavy.all_after('awk ').trim("'")), 'farm.sh no longer holds the heavy awk program'
	want := config_test_sh(c.root,
		'(cd backend && bin/backtestd-lbsave lb-nightly --dry-run | ${light}; bin/backtestd-lbsave lb-nightly --dry-run | ${heavy})').trim_space().split_into_lines()
	assert want.len > 0
	assert got == want, 'config list (${got.len}) differs from the farm.sh list (${want.len})'
}

// test_config_dir: the "dir" command answers the folder leaderboard_save.sh gives, and {dir} fills into run and results.
fn test_config_dir_and_results() {
	c := config_load(config_test_real())!
	k := c.kinds['studies']
	id := 'day-filter'
	dir := config_test_sh(c.root, config_fill(k.dir, id, '')).trim_space()
	assert dir == 'results/research/_by-symbol/${id}' || dir.starts_with('results/research/'), dir
	assert dir.ends_with('/${id}')
	run := config_fill(k.run, id, dir)
	assert run.contains('leaderboard-save ${id} ../${dir}')
	res := k.results.map(config_fill(it, id, dir))
	assert res == ['${dir}/leaderboard', '${dir}/by-symbol']
}

// test_key_create_and_reuse: a temporary HOME; the key is 32 random bytes, folder 700, file 600, the same on the second call.
fn test_key_create_and_reuse() {
	home := config_test_tmp('home')
	old := os.getenv('HOME')
	os.setenv('HOME', home, true)
	defer {
		os.setenv('HOME', old, true)
		os.rmdir_all(home) or {}
	}
	k1 := key_load_or_create()!
	assert k1.len == 32
	dir := os.join_path(home, '.spokd')
	file := os.join_path(dir, 'key')
	assert os.stat(dir)!.mode & 0o777 == 0o700
	assert os.stat(file)!.mode & 0o777 == 0o600
	assert os.file_size(file) == 32
	k2 := key_load_or_create()!
	assert k1 == k2
	// not all zero, and another home gives another key
	mut nonzero := false
	for b in k1 {
		if b != 0 {
			nonzero = true
		}
	}
	assert nonzero
	home2 := config_test_tmp('home2')
	os.setenv('HOME', home2, true)
	k3 := key_load_or_create()!
	os.rmdir_all(home2) or {}
	os.setenv('HOME', home, true)
	assert k3 != k1
}

// test_key_wrong_size_is_an_error: a damaged key file is reported and never replaced.
fn test_key_wrong_size_is_an_error() {
	home := config_test_tmp('home3')
	old := os.getenv('HOME')
	os.setenv('HOME', home, true)
	defer {
		os.setenv('HOME', old, true)
		os.rmdir_all(home) or {}
	}
	os.mkdir_all(os.join_path(home, '.spokd'))!
	file := os.join_path(home, '.spokd', 'key')
	os.write_file(file, 'short')!
	key_load_or_create() or {
		assert err.msg().contains(file)
		assert os.read_file(file)! == 'short'
		return
	}
	assert false, 'a key of 5 bytes was accepted'
}

// test_config_port_too_big_is_refused: numbers that wrap or lose precision when cut to an int are not ports.
fn test_config_port_too_big_is_refused() {
	bad := ['4294975436', '4294967297', '18446744073709559756', '9223372036854783948', '1e19',
		'65536', '8140.5', '-8140']
	// (1e400 is refused earlier, as not JSON)
	for i, n in bad {
		for field in ['hub_port', 'find_port', 'candles_port', 'pages_port'] {
			text := '{"${field}":${n},"places":{"hub":2},"kinds":{}}'
			p := config_test_write('port${i}', text)
			defer {
				os.rmdir_all(os.dir(p)) or {}
			}
			if c := config_load(p) {
				assert false, 'accepted ${field}=${n} as ${c.hub_port}/${c.find_port}/${c.candles_port}/${c.pages_port}'
			} else {
				assert err.msg().contains(field), 'the error does not name ${field}: ${err.msg()}'
			}
		}
	}
}

// test_key_file_must_be_owner_only: a key that others can read is refused (and never printed).
fn test_key_file_must_be_owner_only() {
	home := config_test_tmp('home4')
	old := os.getenv('HOME')
	os.setenv('HOME', home, true)
	defer {
		os.setenv('HOME', old, true)
		os.rmdir_all(home) or {}
	}
	key_load_or_create()!
	file := os.join_path(home, '.spokd', 'key')
	for mode in [0o644, 0o640, 0o604, 0o660, 0o666] {
		os.chmod(file, mode)!
		if _ := key_load_or_create() {
			assert false, 'a key file of mode ${mode:o} was accepted'
		} else {
			assert err.msg().contains(file) && err.msg().contains('600'), err.msg()
		}
	}
	os.chmod(file, 0o400)! // read-only for the owner is fine
	assert key_load_or_create()!.len == 32
}

// test_key_appears_complete_or_not_at_all: 16 threads create (25 times) the key at the same moment; every one of them
// gets the same 32 bytes, none sees a half written file, and nothing but `key` stays in the folder.
fn test_key_appears_complete_or_not_at_all() {
	for round in 0 .. 25 {
		config_test_key_race(round) or { assert false, err.msg() }
	}
}

// config_test_key_race: one round of the race, in a new HOME.
fn config_test_key_race(round int) ! {
	home := config_test_tmp('home5-${round}')
	old := os.getenv('HOME')
	os.setenv('HOME', home, true)
	defer {
		os.setenv('HOME', old, true)
		os.rmdir_all(home) or {}
	}
	mut ts := []thread ![]u8{}
	for _ in 0 .. 16 {
		ts << spawn key_load_or_create()
	}
	mut keys := [][]u8{}
	for t in ts {
		keys << t.wait() or { panic('a thread saw ${err.msg()}') }
	}
	for k in keys {
		assert k == keys[0]
		assert k.len == 32
	}
	assert os.ls(os.join_path(home, '.spokd'))! == ['key']
}

// test_config_priority: the optional "priority" (PLAN-BALANCE.md) is read in its order.
fn test_config_priority() {
	p := config_test_write('priority', config_test_min.all_before_last('}') +
		',"priority":["Tanguys-Macbook","m1","hub"]}')
	defer {
		os.rmdir_all(os.dir(p)) or {}
	}
	c := config_load(p)!
	assert c.priority == ['Tanguys-Macbook', 'm1', 'hub']
}

// test_config_cleanup: the optional "cleanup" (PLAN-BALANCE.md, W6) is one command; absent it is empty; not a string is refused.
fn test_config_cleanup() {
	p := config_test_write('cleanup', config_test_min.all_before_last('}') +
		',"cleanup":"zsh -c \'echo freed\'"}')
	defer {
		os.rmdir_all(os.dir(p)) or {}
	}
	assert config_load(p)!.cleanup == "zsh -c 'echo freed'"
	q := config_test_write('cleanup-none', config_test_min)
	assert config_load(q)!.cleanup == ''
	os.rmdir_all(os.dir(q)) or {}
	b := config_test_write('cleanup-bad', config_test_min.all_before_last('}') + ',"cleanup":["x"]}')
	config_load(b) or {
		assert err.msg().contains('cleanup'), err.msg()
		os.rmdir_all(os.dir(b)) or {}
		return
	}
	os.rmdir_all(os.dir(b)) or {}
	assert false, 'a cleanup that is not a string was accepted'
}
