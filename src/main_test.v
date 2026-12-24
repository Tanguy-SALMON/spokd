// main_test.v: the commands of main.v, from start to end, as real programs: one hub, one spoke, and the command line.
// The program is built from a copy of src/ in a temporary folder, by tools/build.sh. In that copy only, the default ports of
// config.v are free ones (the real ones belong to the real apps), and the look for the nightly job sees nothing.
// HOME is a temporary folder: ~/.spokd of the user is never touched. At the end no program and no folder is left.
module main

import net
import os
import time

// Time allowed to each step: the Mac may be very busy.
const main_test_s = 60

// One job: one line in the tally when it starts and one when it ends, then a result. j1 to j4 end at once, the others when the
// file `gate` exists: so the test stops the work at a known place, however slow the Mac is.
const main_test_prog = 'echo "start \$1 \$(pwd)" >> "\$TALLY"
echo working on \$1
case \$1 in j[1-4]) ;; *) while [ ! -e "\$GATE" ]; do sleep 0.05; done;; esac
mkdir -p out/\$1
echo "result of \$1" > out/\$1/r.txt
echo "end \$1" >> "\$TALLY"
'

// A fake sudo for `spokd install` (DIR = the folder of the test): it records each command and runs none. The copy of the
// plist keeps it for plutil; it fails when the file sudo.fail exists; the first print finds the old job (still leaving), the
// next ones not; the first bootstrap fails with launchctl's message, as when the old job is leaving.
const mt_fake_sudo = '#!/bin/sh
echo "\$*" >> DIR/sudo.log
case "\$1 \$2" in
"/usr/bin/install -o") [ -e DIR/sudo.fail ] && exit 4; cp "\$8" DIR/installed.plist;;
"/bin/launchctl print") [ -e DIR/sudo.gone ] && exit 113; : > DIR/sudo.gone; echo "state = running";;
"/bin/launchctl bootstrap") [ -e DIR/sudo.boot ] || { : > DIR/sudo.boot; echo "Bootstrap failed: 5: Input/output error" >&2; exit 5; };;
esac
exit 0
'

// A fake launchctl for `spokd install hub` (DIR = the folder of the test): it records each command and loads nothing.
// print: the service runs (a pid) when the file lc.pid exists, else it is not loaded. bootout stops it (removes lc.pid), or
// fails when nothing is loaded; the first bootstrap fails with launchctl's message, as when the old job is leaving, the next
// ones keep the plist for plutil.
const mt_fake_launchctl = '#!/bin/sh
echo "\$*" >> DIR/launchctl.log
case "\$1" in
print) [ -e DIR/lc.pid ] || exit 113; printf "%s = {\\n\\tstate = running\\n\\tpid = 4242\\n}\\n" "\$2";;
bootout) [ -e DIR/lc.pid ] || { echo "Boot-out failed: 3: No such process" >&2; exit 3; }; rm DIR/lc.pid;;
bootstrap) [ -e DIR/lc.boot ] || { : > DIR/lc.boot; echo "Bootstrap failed: 5: Input/output error" >&2; exit 5; }; cp "\$3" DIR/agent.plist;;
esac
exit 0
'

// MtRig is the temporary folder: src/, tools/ and bin/spokd (the program), app/ (the fake app), home/ and one log per program.
struct MtRig {
	dir string
mut:
	ports []int // hub, find, candles, pages, candles_to, pages_to, and two that only a spoke deaf to the hub would use
}

// mt_ports asks the system for n free ports.
fn mt_ports(n int) ![]int {
	mut open := []&net.TcpListener{}
	mut ports := []int{}
	for _ in 0 .. n {
		mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
		ports << l.addr()!.port()!
		open << l
	}
	for mut l in open {
		l.close()!
	}
	return ports
}

// mt_swap replaces one text of a source file of the copy; it must be there.
fn mt_swap(file string, from string, to string) ! {
	text := os.read_file(file)!
	if !text.contains(from) {
		return error('${file} no longer holds: ${from}')
	}
	os.write_file(file, text.replace(from, to))!
}

// mt_dir is the temporary folder of this run.
fn mt_dir() string {
	return os.join_path(os.real_path(os.temp_dir()), 'spokd-main-${os.getpid()}')
}

// mt_rig copies the source, builds the program and writes the fake app.
fn mt_rig() !MtRig {
	root := os.dir(os.dir(os.real_path(@FILE)))
	dir := mt_dir()
	os.rmdir_all(dir) or {}
	for d in ['src', 'tools', 'home', 'app/bin'] {
		os.mkdir_all(os.join_path(dir, d))!
	}
	for f in os.ls(root + '/src')!.filter(it.ends_with('.v') && !it.ends_with('_test.v')) {
		os.cp('${root}/src/${f}', '${dir}/src/${f}')!
	}
	os.cp(root + '/tools/build.sh', dir + '/tools/build.sh')!
	os.cp(root + '/v.mod', dir + '/v.mod')!
	p := mt_ports(8)!
	mt_swap(dir + '/src/config.v', 'find_port = 8141', 'find_port = ${p[1]}')!
	mt_swap(dir + '/src/config.v', 'candles_port = 18122', 'candles_port = ${p[6]}')!
	mt_swap(dir + '/src/config.v', "pages_to = '127.0.0.1:8102'", "pages_to = '127.0.0.1:${p[7]}'")!
	mt_swap(dir + '/src/hub.v', "'/bin/ps', '-axo', 'command='", "'/usr/bin/true'")!
	// the commands are tested here, not balance.v (hub_test.v): no 5 s rule, and a job never measured needs 1 MB, so the
	// free memory of this Mac never holds a place back
	mt_swap(dir + '/src/balance.v', 'const balance_settle_s = 5.0', 'const balance_settle_s = 0.0')!
	mt_swap(dir + '/src/balance.v', 'const balance_default_need_mb = 1024', 'const balance_default_need_mb = 1')!
	mt_swap(dir + '/src/install.v', "install_sudo = '/usr/bin/sudo'", "install_sudo = '${dir}/fakesudo'")!
	mt_swap(dir + '/src/install.v', "install_hub_launchctl = '/bin/launchctl'", "install_hub_launchctl = '${dir}/fakelaunchctl'")!
	mt_swap(dir + '/src/install.v', 'spoke := install_plist_file', "spoke := '${dir}/spoke.plist'")!
	os.write_file(dir + '/fakesudo', mt_fake_sudo.replace('DIR', dir))!
	os.chmod(dir + '/fakesudo', 0o755)!
	os.write_file(dir + '/fakelaunchctl', mt_fake_launchctl.replace('DIR', dir))!
	os.chmod(dir + '/fakelaunchctl', 0o755)!
	built := os.exec([dir + '/tools/build.sh'])
	if built.exit_code != 0 {
		return error('the program does not build: ${built.output}')
	}
	os.write_file(dir + '/app/bin/prog.sh', main_test_prog)!
	os.write_file(dir + '/app/spokd.json', '{
		"hub_port": ${p[0]}, "find_port": ${p[1]}, "candles_port": ${p[2]}, "pages_port": ${p[3]},
		"candles_to": "127.0.0.1:${p[4]}", "pages_to": "127.0.0.1:${p[5]}", "places": {"hub": 2, "m1": 1},
		"kinds": {"jobs": {"list": "for i in \$(seq 1 12); do [ -e out/j\$i/r.txt ] || echo j\$i; done", "run": "sh bin/prog.sh {id}", "env": {"TALLY": "${dir}/tally", "GATE": "${dir}/gate"},
			"needs": ["bin"], "results": ["out/{id}"]}},
		"serve": {"needs": ["bin"], "run": "touch ${dir}/started; sleep 600"}}')!
	return MtRig{
		dir:   dir
		ports: p
	}
}

// start starts the program with args, in the folder of the app; what it prints goes to <log>.
fn (mut r MtRig) start(log string, args ...string) !&os.Process {
	return r.start_with(log, r.dir + '/bin/spokd', ...args)
}

// start_with is start for any program.
fn (mut r MtRig) start_with(log string, prog string, args ...string) !&os.Process {
	return r.start_at(r.dir + '/home', log, prog, ...args)
}

// start_at is start_with with another HOME: another Mac.
fn (mut r MtRig) start_at(home string, log string, prog string, args ...string) !&os.Process {
	mut p := os.new_process('/bin/sh')
	p.set_args(['-c', 'exec "\$0" "\$@" >>"\$LOG" 2>&1 </dev/null', prog, ...args])
	mut env := os.environ()
	env['HOME'] = home
	env['LOG'] = '${r.dir}/${log}'
	p.set_environment(env)
	p.set_work_folder(r.dir + '/app')
	p.run()
	return p
}

// cmd runs the program to its end and returns what it printed; code is the exit code expected.
fn (r &MtRig) cmd(code int, args ...string) string {
	return r.cmd_at(r.dir + '/home', code, ...args)
}

// cmd_at is cmd with another HOME: another Mac.
fn (r &MtRig) cmd_at(home string, code int, args ...string) string {
	out := os.exec(['/usr/bin/env', 'HOME=${home}', '${r.dir}/bin/spokd', ...args])
	assert out.exit_code == code, '${args}: ${out.output}'
	return out.output.trim_space()
}

// left lists the programs that still run from the folder of this test.
fn (r &MtRig) left() string {
	return os.exec(['/bin/ps', '-axo', 'pid=,command=']).output.split_into_lines().filter(it.contains(r.dir)).join('\n')
}

// testsuite_end stops what still runs and removes the folder, also after a failed assert (which skips the defers of the test).
fn testsuite_end() {
	r := MtRig{
		dir: mt_dir()
	}
	for line in r.left().split_into_lines() {
		pid := line.fields()[0].int()
		if pid > 1 {
			C.kill(pid, 9)
		}
	}
	os.rmdir_all(r.dir) or {}
}

// until polls f; when it stays false the logs are printed and the test fails.
fn (r &MtRig) until(what string, f fn () bool) {
	end := time.sys_mono_now() + u64(main_test_s * time.second)
	for !f() {
		if time.sys_mono_now() > end {
			for l in ['hub.log', 'spoke.log', 'tally'] {
				println('--- ${l}\n' + (os.read_file('${r.dir}/${l}') or { 'none' }))
			}
			assert false, 'not in ${main_test_s} s: ${what}'
			return
		}
		time.sleep(50 * time.millisecond)
	}
}

// says waits for a text in the log of a program.
fn (r &MtRig) says(log string, text string) {
	r.until('${log}: ${text}', fn [r, log, text] () bool {
		return (os.read_file('${r.dir}/${log}') or { '' }).contains(text)
	})
}

// tally returns the ids of the lines that begin with word.
fn (r &MtRig) tally(word string) []string {
	return (os.read_file(r.dir + '/tally') or { '' }).split_into_lines().filter(it.starts_with(word + ' ')).map(it.fields()[1])
}

// redraws: on a terminal (the one that `script` makes) the status is drawn again every second.
fn (mut r MtRig) redraws() {
	mut p := r.start_with('tty.log', '/usr/bin/script', '-q', '/dev/null', r.dir + '/bin/spokd', 'status') or { panic(err) }
	r.until('three drawings', fn [r] () bool {
		return (os.read_file(r.dir + '/tty.log') or { '' }).count('\x1b[H\x1b[J') >= 3
	})
	p.signal_term()
	p.wait()
}

fn test_main_hub_spoke_run_status_stop_and_run_again() {
	mut r := mt_rig()!
	// 1. nothing runs yet
	for args in [['run', 'jobs'], ['status'], ['stop']] {
		out := r.cmd(1, ...args)
		assert out.contains('no hub') && out.contains('spokd hub'), out
	}
	assert r.cmd(1, 'spoke').contains('spokd join')

	// 2. the hub, then a spoke that is given its address
	mut hub := r.start('hub.log', 'hub')!
	r.says('hub.log', 'hub connected')
	mut spoke := r.start('spoke.log', 'spoke', '--hub', '127.0.0.1:${r.ports[0]}', '--name', 'm1', '--places', '3')!
	r.says('hub.log', 'm1 connected, 3 places')
	assert r.cmd(1, 'hub', '--config', r.dir + '/app/spokd.json').contains('already runs')

	// 3. run, status, and the errors of the hub
	assert r.cmd(1, 'run', 'nothing').contains('unknown kind "nothing"')
	// --first is an option of run, not a kind: the hub gets `run_first` with the kind after it
	assert r.cmd(1, 'run', '--first', 'nothing').contains('unknown kind "nothing"')
	out := r.cmd(0, 'run', 'jobs')
	assert out.contains('12 added'), out
	r.until('4 jobs are done and every place works', fn [r] () bool {
		v := r.cmd(0, 'status')
		return v.starts_with('jobs   4 done   0 failed   8 left') && v.count('working on') == 5
	})
	status := r.cmd(0, 'status')
	println(status)
	lines := status.split_into_lines()
	assert lines.any(it.starts_with('hub   2 jobs')) && lines.any(it.starts_with('m1    3 jobs')), status
	assert !status.contains('\x1b'), 'one plain snapshot when it is not a terminal'
	where := (os.read_file(r.dir + '/tally') or { '' })
	assert where.contains(r.dir + '/app\n') && where.contains(r.dir + '/home/.spokd/work\n')
	r.redraws()

	// 4. stop in the middle: the programs end, nothing starts any more
	out2 := r.cmd(0, 'stop')
	assert out2.contains('stopped, 8 left'), out2
	r.until('no job runs', fn [r] () bool {
		return !r.left().contains('prog.sh')
	})
	os.write_file(r.dir + '/gate', '')! // from here on every job ends at once
	time.sleep(500 * time.millisecond)
	assert r.tally('end').len == 4 && r.tally('start').len == 9, 'work went on after stop'

	// 5. the spoke ends on a signal and comes back without an address: it hears the hub
	spoke.signal_term()
	spoke.wait()
	assert spoke.code == 0
	r.says('hub.log', 'm1 lost')
	spoke = r.start('spoke2.log', 'spoke', '--name', 'm1', '--places', '3')!
	r.says('spoke2.log', 'connected to ')

	// 6. run again: only what was left
	again := r.cmd(0, 'run', 'jobs')
	assert again.contains('0 added, 8 left'), again
	r.until('all is done', fn [r] () bool {
		return r.cmd(0, 'status').split_into_lines()[0].contains('12 done   0 failed   0 left')
	})
	for i in 1 .. 13 {
		assert os.read_file('${r.dir}/app/out/j${i}/r.txt')! == 'result of j${i}\n'
	}
	mut ended := r.tally('end')
	ended.sort()
	assert ended.len == 12 && r.tally('start').len == 9 + 8, 'a job was done twice: ${ended}'

	// 7. a spoke killed with -9 while it works leaves no program behind, and the next one works alone in its folder
	os.rm(r.dir + '/gate')!
	assert r.cmd(0, 'run', 'jobs', 'k1', 'k2', 'k3', 'k4', 'k5').contains('5 added')
	r.until('every place works again', fn [r] () bool {
		return r.tally('start').filter(it[0] == `k`).len == 5
	})
	awake := '/usr/bin/caffeinate -s -w ${spoke.pid}'
	assert mt_procs(awake) == 1
	assert r.left().count('/logs/m1/') - r.left().count('/logs/m1/serve.log') == 3
	spoke.signal_kill()
	spoke.wait()
	r.until('caffeinate ends with the killed spoke', fn [awake] () bool {
		return mt_procs(awake) == 0
	})
	r.until('the programs of the killed spoke are gone', fn [r] () bool {
		return !r.left().contains('/logs/m1/')
	})
	spoke = r.start('spoke3.log', 'spoke', '--hub', '127.0.0.1:${r.ports[0]}', '--name', 'm1', '--places', '3')!
	r.until('the new spoke has the 3 jobs', fn [r] () bool {
		return r.tally('start').filter(it[0] == `k`).len == 8
	})
	assert r.left().count('/logs/m1/') - r.left().count('/logs/m1/serve.log') == 3

	// 8. the end, while every place works: both programs leave on a signal, and their programs with them
	t0 := time.sys_mono_now()
	hub.signal_term()
	hub.wait()
	spoke.signal_term()
	spoke.wait()
	println('hub and spoke closed in ${f64(time.sys_mono_now() - t0) / 1e9:.2f} s')
	assert hub.code == 0 && spoke.code == 0
	assert r.left() == ''
	assert r.cmd(1, 'status').contains('no hub')
}

// mt_web answers every connection with `name` and what it received, until ln is closed.
fn mt_web(mut ln net.TcpListener, name string) {
	for {
		mut c := ln.accept() or { return }
		mut buf := []u8{len: 256}
		n := c.read(mut buf) or { 0 }
		c.write_string('${name} ${buf[..n].bytestr()}') or {}
		c.close() or {}
	}
}

// mt_ask sends text to a port of 127.0.0.1 and returns the first bytes of the answer; '' when there is none.
fn mt_ask(port int, text string) string {
	mut c := net.dial_tcp('127.0.0.1:${port}') or { return '' }
	defer {
		c.close() or {}
	}
	c.set_read_timeout(5 * time.second)
	c.write_string(text) or { return '' }
	mut buf := []u8{len: 256}
	n := c.read(mut buf) or { 0 }
	return buf[..n].bytestr()
}

fn test_main_the_spoke_follows_the_file_of_the_hub() {
	mut r := mt_rig()!
	mut candles := net.listen_tcp(.ip, '127.0.0.1:${r.ports[4]}')!
	spawn mt_web(mut candles, 'candles')
	mut hub := r.start('hub.log', 'hub')!
	r.says('hub.log', 'hub connected')
	mut spoke := r.start('spoke.log', 'spoke', '--hub', '127.0.0.1:${r.ports[0]}', '--name', 'm1')!
	r.says('hub.log', 'm1 connected')
	// the test answers for the served program once it runs: the spoke starts nothing at a taken address (serve.v)
	r.until('the served program runs', fn [r] () bool {
		return os.exists(r.dir + '/started')
	})
	mut app := net.listen_tcp(.ip, '127.0.0.1:${r.ports[5]}')!
	spawn mt_web(mut app, 'page')
	want := ['1 places', 'candles SPY', 'page /a']
	mut got := []string{}
	for _ in 0 .. 100 {
		log := os.read_file(r.dir + '/hub.log')!
		got = [log.all_after('m1 connected, ').all_before('\n'), mt_ask(r.ports[2], 'SPY'),
			mt_ask(r.ports[3], '/a')]
		if got == want {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	spoke.signal_term()
	spoke.wait()
	hub.signal_term()
	hub.wait()
	candles.close()!
	app.close()!
	assert got == want
	assert r.left() == ''
}

fn test_main_code_goes_to_a_new_mac() {
	mut r := mt_rig()!
	other := r.dir + '/newmac' // the HOME of the new Mac
	// 1. no hub: `code` says so; a code that is not 6 digits is refused before anything is asked
	assert r.cmd(1, 'code').contains('no hub'), 'no hub runs yet'
	for bad in ['12345', '1234567', 'abcdef', '0123456789abcdef'.repeat(4)] {
		out := r.cmd_at(other, 1, 'join', '--hub', '127.0.0.1:${r.ports[0]}', bad)
		assert out.contains('not a code') && !out.contains(bad), out
	}
	assert r.cmd(1, 'join', '--hub').contains('--hub needs an address')
	mut hub := r.start('hub.log', 'hub')!
	r.says('hub.log', 'hub connected')
	key := os.read_bytes(r.dir + '/home/.spokd/key')!
	// 2. the code: 6 digits and one line; the key is never shown
	out := r.cmd(0, 'code')
	lines := out.split_into_lines()
	code := lines[0]
	assert lines.len == 2 && pair_code_ok(code) && lines[1].contains('spokd join ${code}'), out
	assert !out.contains(key.hex())
	// 3. a wrong code says how many tries are left; then the right one, with the address, stores the key
	wrong := if code == '000000' { '000001' } else { '000000' }
	assert r.cmd_at(other, 1, 'join', '--hub', '127.0.0.1:${r.ports[0]}', wrong).contains('wrong code: 9 tries left')
	joined := r.cmd_at(other, 0, 'join', '--hub', '127.0.0.1:${r.ports[0]}', code)
	assert joined.contains('joined the hub at 127.0.0.1:${r.ports[0]}') && !joined.contains(key.hex()), joined
	assert os.read_bytes(other + '/.spokd/key')! == key
	// 4. used: a second Mac with the same code is refused
	assert r.cmd_at(r.dir + '/third', 1, 'join', '--hub', '127.0.0.1:${r.ports[0]}', code).contains('no code open')
	// 5. a new code, no address: the new Mac hears the beacon (on the test's own find port)
	code2 := r.cmd(0, 'code').split_into_lines()[0]
	found := r.cmd_at(r.dir + '/fourth', 0, 'join', code2)
	assert found.contains(':${r.ports[0]}'), found
	assert os.read_bytes(r.dir + '/fourth/.spokd/key')! == key
	hub.signal_term()
	hub.wait()
	assert hub.code == 0
	assert r.left() == ''
}

fn test_main_options_and_errors() {
	assert main_options(['--hub', 'h:1', '--places', '3'], ['hub', 'places'])! == {
		'hub':    'h:1'
		'places': '3'
	}
	for args in [['--no', '1'], ['hub', 'x'], ['--hub']] {
		if _ := main_options(args, ['hub']) {
			assert false, '${args}'
		}
	}
	for args in [[]string{}, ['nothing'], ['install', 'x'], ['install', '--places', '3'],
		['install', 'hub', 'x'], ['install', 'hub', '--name', 'm1'], ['install', 'hub', '--hub',
			'h'], ['status', 'x'], ['run'], ['join', 'a', 'b']] {
		if _ := main_command(args) {
			assert false, '${args}'
		}
	}
}

fn test_main_screen_fits_the_terminal() {
	assert main_screen('a\nb\nc', 3) == 'a\nb\nc'
	assert main_screen('a\nb\nc\nd', 3) == 'a\nb\n... 2 more lines'
}

// mt_procs counts the programs whose command line is exactly `command`.
fn mt_procs(command string) int {
	return os.exec(['/bin/ps', '-axo', 'command=']).output.split_into_lines().filter(it.trim_space() == command).len
}

// install runs `spokd install` with the code given on its input ('' = an empty input) and returns what it printed.
fn (r &MtRig) install(prog string, code string, args ...string) os.Result {
	return os.exec(['/usr/bin/env', 'HOME=${r.dir}/home', '/bin/sh', '-c',
		'c=\$1; shift; printf "%s" "\$c" | exec "\$0" install "\$@"', prog, code, ...args])
}

fn test_main_install_with_a_fake_sudo() {
	mut r := mt_rig()!
	home := r.dir + '/home'
	prog := r.dir + '/bin/spokd'
	// 1. no code on this Mac and none typed: nothing is written, sudo is never called
	no := r.install(prog, '')
	assert no.exit_code == 1 && no.output.contains('not a code'), no.output
	assert !os.exists(r.dir + '/sudo.log') && !os.exists(home + '/.spokd/bin')

	// 2. the code typed: the key from the hub at --hub (another HOME: another Mac), the program, the plist, then the steps
	// (the first bootstrap fails and is tried again)
	hub_home := r.dir + '/hubhome'
	hub_at := '127.0.0.1:${r.ports[0]}'
	mut hub := r.start_at(hub_home, 'hub.log', prog, 'hub')!
	r.says('hub.log', 'hub connected')
	code := r.cmd_at(hub_home, 0, 'code').split_into_lines()[0]
	yes := r.install(prog, code + '\n', '--hub', hub_at, '--name', 'm1')
	hub.signal_term()
	hub.wait()
	println(yes.output)
	assert yes.exit_code == 0, yes.output
	assert !yes.output.contains(code), 'the code is shown'
	assert yes.output.contains('log: ${home}/.spokd/logs/spoke.log')
	assert yes.output.contains('sudo launchctl bootout system/com.spokd.spoke; sudo rm /Library/LaunchDaemons/com.spokd.spoke.plist')
	assert os.read_bytes(home + '/.spokd/key')! == os.read_bytes(hub_home + '/.spokd/key')!
	installed := home + '/.spokd/bin/spokd'
	assert os.read_bytes(installed)! == os.read_bytes(prog)!
	assert !yes.output.contains('Bootstrap failed') && !yes.output.contains('state = running'), 'launchctl shown'
	sudo := os.read_lines(r.dir + '/sudo.log')!
	assert sudo.len == 6 && sudo[0].starts_with('/usr/bin/install -o root -g wheel -m 644 ${home}/.spokd/')
	assert sudo[1..] == ['/bin/launchctl bootout system/com.spokd.spoke',
		'/bin/launchctl print system/com.spokd.spoke', '/bin/launchctl print system/com.spokd.spoke',
		'/bin/launchctl bootstrap system /Library/LaunchDaemons/com.spokd.spoke.plist',
		'/bin/launchctl bootstrap system /Library/LaunchDaemons/com.spokd.spoke.plist']
	lint := os.exec(['/usr/bin/plutil', '-lint', r.dir + '/installed.plist'])
	println(lint.output.trim_space())
	assert lint.exit_code == 0
	plist := os.read_file(r.dir + '/installed.plist')!
	assert plist.contains('<string>${installed}</string>\n\t\t<string>spoke</string>\n\t\t<string>--hub</string>\n\t\t<string>${hub_at}</string>\n\t\t<string>--name</string>\n\t\t<string>m1</string>\n')
	assert os.ls(home + '/.spokd')!.sorted() == ['bin', 'key', 'logs']

	// 3. again, by the installed program itself and with the key there: it is not copied over itself, nothing is asked
	t := os.stat(installed)!.mtime
	again := r.install(installed, '')
	assert again.exit_code == 0, again.output
	assert os.stat(installed)!.mtime == t && os.ls(home + '/.spokd/bin')! == ['spokd']

	// 4. a sudo step that fails: exit code 1, the step named, nothing after it
	os.write_file(r.dir + '/sudo.fail', '')!
	n := os.read_lines(r.dir + '/sudo.log')!.len
	bad := r.install(prog, '')
	assert bad.exit_code == 1 && bad.output.contains('cannot copy the plist'), bad.output
	assert os.read_lines(r.dir + '/sudo.log')!.len == n + 1
	assert r.left() == ''
}

fn test_main_install_hub_with_a_fake_launchctl() {
	mut r := mt_rig()!
	home := r.dir + '/home'
	prog := r.dir + '/bin/spokd'
	cfg := r.dir + '/app/spokd.json'
	agent := home + '/Library/LaunchAgents/com.spokd.hub.plist'
	uid := os.getuid()
	// 1. refused before anything is written: the spoke service is here, the configuration is missing, an unknown option
	os.write_file(r.dir + '/spoke.plist', '')!
	assert r.cmd(1, 'install', 'hub', '--config', cfg).contains('runs the spoke service')
	os.rm(r.dir + '/spoke.plist')!
	assert r.cmd(1, 'install', 'hub', '--config', r.dir + '/none.json').contains('none.json')
	assert r.cmd(1, 'install', 'hub', '--hub', '10.0.0.2').contains('unknown option "--hub"')
	assert !os.exists(home + '/.spokd') && !os.exists(home + '/Library')
	assert !os.exists(r.dir + '/launchctl.log')

	// 2. no hub runs: the key, the program, the log, the plist, then bootout (fails, ignored) and bootstrap (tried again)
	out := r.cmd(0, 'install', 'hub', '--config', r.dir + '/app/../app/spokd.json')
	println(out)
	key := os.read_bytes(home + '/.spokd/key')!.hex()
	assert key.len == 64 && !out.contains(key), 'the key is shown'
	installed := home + '/.spokd/bin/spokd'
	assert os.read_bytes(installed)! == os.read_bytes(prog)!
	assert out.contains('log: ${home}/.spokd/logs/hub.log') && os.is_file(home + '/.spokd/logs/hub.log')
	assert out.contains('to remove it: launchctl bootout gui/${uid}/com.spokd.hub; rm ${agent}')
	assert !out.contains('Bootstrap failed') && !out.contains('Boot-out failed'), 'launchctl shown'
	assert os.read_lines(r.dir + '/launchctl.log')! == [
		'bootout gui/${uid}/com.spokd.hub',
		'print gui/${uid}/com.spokd.hub',
		'bootstrap gui/${uid} ${agent}',
		'bootstrap gui/${uid} ${agent}',
	]
	lint := os.exec(['/usr/bin/plutil', '-lint', r.dir + '/agent.plist'])
	println(lint.output.trim_space())
	assert lint.exit_code == 0
	plist := os.read_file(agent)!
	assert plist == os.read_file(r.dir + '/agent.plist')!
	assert plist.contains('<string>${installed}</string>\n\t\t<string>hub</string>\n\t\t<string>--config</string>\n\t\t<string>${cfg}</string>\n')
	assert plist.contains('<key>WorkingDirectory</key>\n\t<string>${r.dir}/app</string>')
	assert plist.contains('<key>PATH</key>\n\t\t<string>${os.getenv('PATH')}</string>')

	// 3. a spoke install on this Mac is refused in one line; sudo is never called
	no := r.install(prog, '')
	assert no.exit_code == 1 && no.output.trim_space().split_into_lines().len == 1, no.output
	assert no.output.contains('hub already works as a spoke') && !os.exists(r.dir + '/sudo.log')

	// 4. a hub started by hand: refused, nothing changed; when launchd says the service runs, it is reinstalled
	mut hub := r.start('hub.log', 'hub')!
	r.says('hub.log', 'hub connected')
	n := os.read_lines(r.dir + '/launchctl.log')!.len
	t := os.stat(agent)!.mtime
	assert r.cmd(1, 'install', 'hub', '--config', cfg).contains('started by hand')
	assert os.read_lines(r.dir + '/launchctl.log')![n..] == ['print gui/${uid}/com.spokd.hub']
	assert os.stat(agent)!.mtime == t
	os.write_file(r.dir + '/lc.pid', '')!
	again := os.exec(['/usr/bin/env', 'HOME=${home}', installed, 'install', 'hub', '--config',
		cfg])
	assert again.exit_code == 0, again.output
	assert os.read_lines(r.dir + '/launchctl.log')![n + 1..] == [
		'print gui/${uid}/com.spokd.hub',
		'bootout gui/${uid}/com.spokd.hub',
		'print gui/${uid}/com.spokd.hub',
		'bootstrap gui/${uid} ${agent}',
	]
	assert !os.exists(r.dir + '/lc.pid'), 'the service was not stopped'
	assert os.ls(home + '/.spokd/bin')! == ['spokd'] && os.ls(home + '/Library/LaunchAgents')! == ['com.spokd.hub.plist']
	hub.signal_term()
	hub.wait()
	assert hub.code == 0
	assert r.left() == ''
}
