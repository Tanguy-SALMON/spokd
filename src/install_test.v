// install_test.v: tests of install.v without anything privileged. The plist and the sudo commands are checked as text, the
// plist also by plutil; the steps run against a fake runner that records them. HOME is a temporary folder.
// The real program with a fake sudo: src/main_test.v (test_main_install_with_a_fake_sudo).
module main

import os
import x.json2

// it_dir is an empty temporary folder for one test; the caller removes it.
fn it_dir(name string) string {
	d := os.join_path(os.real_path(os.temp_dir()), 'spokd-install-${name}-${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

// ItRun is a fake sudo: it records every command and answers with the codes given, one per call (0 when none is left).
@[heap]
struct ItRun {
mut:
	calls [][]string
	codes []int
}

fn (mut r ItRun) runner() InstallRun {
	return fn [mut r] (args []string) int {
		r.calls << args
		return if r.codes.len > 0 { r.codes.pop_left() } else { 0 }
	}
}

fn test_install_refuses_root() {
	install_refuse_root(0) or {
		assert err.msg().contains('not as root')
		install_refuse_root(501)!
		return
	}
	assert false, 'root accepted'
}

fn test_install_user_is_the_one_of_the_system() {
	assert install_user()! == os.exec(['/usr/bin/id', '-un']).output.trim_space()
}

fn test_install_plist_text_and_lint() {
	d := it_dir('plist')
	defer {
		os.rmdir_all(d) or {}
	}
	home := d + '/h&<o>"m\'e'
	opt := {
		'hub':  '10.0.0.2:8140'
		'name': 'm<1>&'
	}
	text := install_plist(home, 'bob', home + '/.spokd/bin/spokd', opt)
	assert text.contains('<string>com.spokd.spoke</string>')
	assert text.contains('h&amp;&lt;o&gt;&quot;m&apos;e/.spokd/logs/spoke.log')
	assert !text.contains('m<1>') && !text.contains('--places')
	file := d + '/s.plist'
	os.write_file(file, text)!
	lint := os.exec(['/usr/bin/plutil', '-lint', file])
	println(lint.output.trim_space())
	assert lint.exit_code == 0, lint.output
	js := os.exec(['/usr/bin/plutil', '-convert', 'json', '-o', '-', file])
	assert js.exit_code == 0, js.output
	m := json2.decode[json2.Any](js.output)!.as_map()
	assert m['Label']!.str() == 'com.spokd.spoke'
	assert m['ProgramArguments']!.as_array().map(it.str()) == [
		home + '/.spokd/bin/spokd',
		'spoke',
		'--hub',
		'10.0.0.2:8140',
		'--name',
		'm<1>&',
	]
	assert m['UserName']!.str() == 'bob'
	env := m['EnvironmentVariables']!.as_map()
	assert env['HOME']!.str() == home && env['PATH']!.str() == '/usr/bin:/bin:/usr/sbin:/sbin'
	assert m['WorkingDirectory']!.str() == home + '/.spokd'
	assert m['RunAtLoad']!.bool() && m['KeepAlive']!.bool()
	assert m['StandardOutPath']!.str() == home + '/.spokd/logs/spoke.log'
	assert m['StandardErrorPath']!.str() == home + '/.spokd/logs/spoke.log'
	assert m.len == 9, m.keys().str()
}

fn test_install_args_as_given() {
	assert install_args('/p', {}) == ['/p', 'spoke']
	assert install_args('/p', {
		'name': 'm1'
	}) == ['/p', 'spoke', '--name', 'm1']
	assert install_args('/p', {
		'name': 'm1'
		'hub':  'h'
	}) == ['/p', 'spoke', '--hub', 'h', '--name', 'm1']
}

fn test_install_steps_are_the_three_sudo_commands() {
	s := install_steps('/t/x.plist')
	assert s.map(it.args) == [
		['/usr/bin/sudo', '/usr/bin/install', '-o', 'root', '-g', 'wheel', '-m', '644', '/t/x.plist',
			'/Library/LaunchDaemons/com.spokd.spoke.plist'],
		['/usr/bin/sudo', '/bin/launchctl', 'bootout', 'system/com.spokd.spoke'],
		['/usr/bin/sudo', '/bin/launchctl', 'bootstrap', 'system',
			'/Library/LaunchDaemons/com.spokd.spoke.plist'],
	]
	assert s.map(it.may_fail) == [false, true, false]
	assert s.map(it.retry) == [false, false, true]
}

fn test_install_apply_ignores_bootout_and_tries_bootstrap_again() {
	steps := install_steps('/t/x.plist')
	// not loaded yet (bootout 3), the old job still leaving (bootstrap 5 twice)
	mut r := &ItRun{
		codes: [0, 3, 5, 5, 0]
	}
	install_apply(steps, r.runner(), 1)!
	assert r.calls.len == 5 && r.calls[4][2] == 'bootstrap'
	// a copy that fails stops everything, and the error names the step
	mut c := &ItRun{
		codes: [1]
	}
	install_apply(steps, c.runner(), 1) or {
		assert err.msg() == 'install: cannot copy the plist to /Library/LaunchDaemons/com.spokd.spoke.plist (exit code 1)'
		assert c.calls.len == 1
		// bootstrap that never works: an error after install_retries tries
		mut b := &ItRun{
			codes: []int{len: 2 + install_retries, init: if index < 2 { 0 } else { 5 }}
		}
		install_apply(steps, b.runner(), 1) or {
			assert err.msg().contains('cannot start the spoke') && err.msg().contains('exit code 5')
			assert b.calls.len == 2 + install_retries
			return
		}
		assert false, 'bootstrap failure accepted'
		return
	}
	assert false, 'copy failure accepted'
}

fn test_install_run_writes_in_the_home_and_calls_sudo() {
	home := it_dir('run')
	defer {
		os.rmdir_all(home) or {}
	}
	mut r := &ItRun{}
	for bad in ['hub', 'spoke.log', ''] {
		install_run(home, 'bob', {
			'name': bad
		}, r.runner()) or {
			assert err.msg().contains('cannot be named')
			continue
		}
		assert false, 'name accepted: ${bad}'
	}
	assert r.calls.len == 0 && !os.exists(home + '/.spokd')
	out := install_run(home, 'bob', {
		'name': 'm1'
	}, r.runner())!
	println(out)
	prog := home + '/.spokd/bin/spokd'
	assert out.split_into_lines().len == 3 && out.contains('log: ${home}/.spokd/logs/spoke.log')
	assert out.contains('sudo launchctl bootout system/com.spokd.spoke; sudo rm /Library/LaunchDaemons/com.spokd.spoke.plist')
	assert os.read_bytes(prog)! == os.read_bytes(os.executable())!
	assert os.stat(prog)!.mode & 0o777 == 0o755
	assert os.is_file(home + '/.spokd/logs/spoke.log')
	assert r.calls.len == 3
	tmp := r.calls[0][8]
	assert tmp.starts_with(home + '/.spokd/') && !os.exists(tmp), 'the temporary plist is left'
	assert os.ls(home + '/.spokd')!.sorted() == ['bin', 'logs']
	assert os.ls(home + '/.spokd/bin')! == ['spokd']
}

fn test_install_program_is_left_when_it_is_already_there() {
	d := it_dir('prog')
	defer {
		os.rmdir_all(d) or {}
	}
	dest := d + '/bin/spokd'
	os.mkdir_all(d + '/bin')!
	os.write_file(dest, 'x')!
	os.chmod(dest, 0o700)!
	assert install_program(dest, dest)! == dest
	assert os.read_file(dest)! == 'x' && os.stat(dest)!.mode & 0o777 == 0o700
	os.write_file(d + '/new', 'y')!
	install_program(d + '/new', dest)!
	assert os.read_file(dest)! == 'y' && os.stat(dest)!.mode & 0o777 == 0o755
	assert os.ls(d + '/bin')! == ['spokd']
}
