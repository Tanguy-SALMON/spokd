// install.v: `spokd install [--hub address] [--name name]` (SPOKD.md section 1 "Add a Mac", section 4; PLAN.md "Commands").
// Run once on a spoke Mac by its normal user. It makes `spokd spoke` start with the system, restart when it dies (a
// LaunchDaemon with KeepAlive, running as that user), and the spoke keeps the Mac awake on the power adapter (spoke.v,
// spoke_keep_awake). Order: refuse root, the key (as `join`), the program in ~/.spokd/bin, the plist in ~/.spokd, then the
// three sudo steps. sudo asks the password itself on the terminal: this program never reads or stores a password.
// The plist text and the sudo commands come from pure functions (install_plist, install_steps), so the tests check them
// without running anything privileged. Tests: src/install_test.v; the real program with a fake sudo in src/main_test.v.
module main

import os
import time

#include <pwd.h>

struct C.passwd {
	pw_name &char
}

fn C.getpwuid(uid u32) &C.passwd

const install_label = 'com.spokd.spoke' // the name of the job for launchd
const install_plist_file = '/Library/LaunchDaemons/com.spokd.spoke.plist' // where launchd reads it at every start
const install_sudo = '/usr/bin/sudo' // asks the password itself, on the terminal
const install_launchctl = '/bin/launchctl'
const install_path_env = '/usr/bin:/bin:/usr/sbin:/sbin' // PATH of the spoke: launchd gives almost none
// The log of the spoke. Job logs are folders logs/<name of the spoke> (spoke.v), so that name is refused as a spoke name.
const install_log_name = 'spoke.log'

// bootout may return before the old job is gone: bootstrap is tried again, every 0.5 s for up to 10 s.
const install_retry_ms = 500
const install_retries = 20

// InstallStep is one command run with sudo. may_fail: its failure is ignored; retry: tried again while it fails.
struct InstallStep {
	what     string
	args     []string
	may_fail bool
	retry    bool
}

// InstallRun runs a command on the terminal of the user and returns its exit code (a function, so tests run none).
type InstallRun = fn (args []string) int

// main_install is `spokd install`: the real home, the real user, the real sudo.
fn main_install(opt map[string]string) ! {
	install_refuse_root(os.getuid())!
	if !os.exists(main_dir('key')) {
		main_join([])! // reads the code from the keyboard, never prints it
	}
	user := install_user()!
	println(install_run(os.home_dir(), user, opt, install_terminal)!)
}

// install_run does steps (c) to (f) for the user `user` whose home is `home`, the key being there. It returns the lines to
// print. run executes the sudo commands.
fn install_run(home string, user string, opt map[string]string, run InstallRun) !string {
	name := opt['name'] or { '' }
	if 'name' in opt && name in ['', jobs_hub_name, install_log_name] {
		return error('a spoke cannot be named "${name}"')
	}
	if 'hub' in opt && opt['hub'] == '' {
		return error('--hub needs an address')
	}
	base := os.join_path(home, '.spokd')
	prog := install_program(os.executable(), os.join_path(base, 'bin', 'spokd'))!
	os.mkdir_all(os.join_path(base, 'logs'))! // the user owns it: launchd writes the log as the user
	log := os.join_path(base, 'logs', install_log_name)
	if !os.exists(log) {
		os.write_file(log, '')!
	}
	tmp := os.join_path(base, '${install_label}.plist.tmp-${os.getpid()}')
	os.write_file(tmp, install_plist(home, user, prog, opt))!
	defer {
		os.rm(tmp) or {}
	}
	install_apply(install_steps(tmp), run, install_retry_ms)!
	return install_done(prog, log)
}

// install_refuse_root: launchd would run the spoke as root, and ~/.spokd would be root's.
fn install_refuse_root(uid int) ! {
	if uid == 0 {
		return error('run `spokd install` as the normal user of this Mac, not as root (not with sudo): it asks for the password itself')
	}
}

// install_user is the name of the user that runs this program (from the system, not from the environment).
fn install_user() !string {
	pw := C.getpwuid(u32(os.getuid()))
	if isnil(pw) || isnil(pw.pw_name) {
		return error('who is this user? getpwuid gives no name')
	}
	return unsafe { cstring_to_vstring(pw.pw_name) }
}

// install_program puts the program `exe` at `dest` and returns dest. Nothing is done when it already is that file. Copied
// to a temporary name and renamed, mode 755: a signed arm64 program overwritten in place is killed by macOS.
fn install_program(exe string, dest string) !string {
	if os.exists(dest) && os.real_path(exe) == os.real_path(dest) {
		return dest
	}
	os.mkdir_all(os.dir(dest))!
	tmp := '${dest}.tmp-${os.getpid()}'
	os.cp(exe, tmp) or { return error('cannot copy the program to ${tmp}: ${err.msg()}') }
	os.chmod(tmp, 0o755) or {
		os.rm(tmp) or {}
		return err
	}
	os.rename(tmp, dest) or {
		os.rm(tmp) or {}
		return err
	}
	return dest
}

// install_xml escapes a value for the text of a plist.
fn install_xml(s string) string {
	return s.replace_each(['&', '&amp;', '<', '&lt;', '>', '&gt;', '"', '&quot;', "'", '&apos;'])
}

// install_args is the command line of the spoke: the program, `spoke`, then --hub and --name as given (no --places: the hub
// sends them).
fn install_args(prog string, opt map[string]string) []string {
	mut args := [prog, 'spoke']
	for k in ['hub', 'name'] {
		if v := opt[k] {
			args << ['--${k}', v]
		}
	}
	return args
}

// install_plist is the LaunchDaemon: the spoke as `user`, at the start of the system, started again when it ends.
fn install_plist(home string, user string, prog string, opt map[string]string) string {
	base := os.join_path(home, '.spokd')
	log := install_xml(os.join_path(base, 'logs', install_log_name))
	args := install_args(prog, opt).map('\t\t<string>${install_xml(it)}</string>').join('\n')
	return '<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>${install_label}</string>
	<key>ProgramArguments</key>
	<array>
${args}
	</array>
	<key>UserName</key>
	<string>${install_xml(user)}</string>
	<key>EnvironmentVariables</key>
	<dict>
		<key>HOME</key>
		<string>${install_xml(home)}</string>
		<key>PATH</key>
		<string>${install_path_env}</string>
	</dict>
	<key>WorkingDirectory</key>
	<string>${install_xml(base)}</string>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>StandardOutPath</key>
	<string>${log}</string>
	<key>StandardErrorPath</key>
	<string>${log}</string>
</dict>
</plist>
'
}

// install_steps are the sudo commands, in order, for the plist written at `tmp`.
fn install_steps(tmp string) []InstallStep {
	return [
		InstallStep{
			what: 'copy the plist to ${install_plist_file}'
			args: [install_sudo, '/usr/bin/install', '-o', 'root', '-g', 'wheel', '-m', '644',
				tmp, install_plist_file]
		},
		InstallStep{
			what:     'stop the spoke installed before'
			args:     [install_sudo, install_launchctl, 'bootout', 'system/${install_label}']
			may_fail: true // not loaded yet
		},
		InstallStep{
			what:  'start the spoke (launchctl bootstrap)'
			args:  [install_sudo, install_launchctl, 'bootstrap', 'system', install_plist_file]
			retry: true // the old job may still be leaving
		},
	]
}

// install_apply runs the steps in order; the first that fails (and may not) is an error that names it.
fn install_apply(steps []InstallStep, run InstallRun, retry_ms int) ! {
	for s in steps {
		mut code := run(s.args)
		for n := 1; code != 0 && s.retry && n < install_retries; n++ {
			time.sleep(retry_ms * time.millisecond)
			code = run(s.args)
		}
		if code != 0 && !s.may_fail {
			return error('install: cannot ${s.what} (exit code ${code})')
		}
	}
}

// install_done is what `spokd install` prints at the end.
fn install_done(prog string, log string) string {
	return 'installed: ${prog} runs `spoke` at every start of this Mac, again when it stops, and keeps it awake on the power adapter
log: ${log}
to remove it: sudo launchctl bootout system/${install_label}; sudo rm ${install_plist_file}'
}

// install_terminal runs a command on the terminal of this program (sudo asks the password there) and waits for it.
fn install_terminal(args []string) int {
	mut p := os.new_process(args[0])
	p.set_args(args[1..])
	p.run()
	if p.pid <= 0 {
		p.close()
		return -1
	}
	p.wait()
	code := p.code
	p.close()
	return code
}
