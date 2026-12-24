// install.v: the two installs of SPOKD.md section 1 ("Add a Mac", "The hub as a service") and section 4; PLAN.md "Commands".
// `spokd install [--hub address] [--name name]`, once on a spoke Mac by its normal user: `spokd spoke` starts with the system,
// restarts when it dies (a LaunchDaemon with KeepAlive, running as that user), and the spoke keeps the Mac awake on the power
// adapter (spoke.v, spoke_keep_awake). Order: refuse root and a Mac with the hub service, the key (as `join`: the 6-digit code
// typed, the hub at --hub, or found by its beacon, else by the scan of the /24: scan.v), the program in
// ~/.spokd/bin, the plist in ~/.spokd, then the four sudo steps. sudo asks the password itself on the terminal: this program
// never reads or stores a password.
// Both installs stop the old job (bootout), wait until launchd no longer knows it (launchctl print fails), then load the new
// one (bootstrap, tried again while it fails). The output of those three launchctl steps is kept, not shown: a reinstall
// used to print "Bootstrap failed: 5: Input/output error" at every try while the old job was leaving. It is shown only in
// the error when loading finally fails.
// `spokd install hub [--config path]`, once on the main Mac by its normal user, no sudo: `spokd hub` runs as a LaunchAgent of
// that user (gui/<uid>, from the login on, again when it stops). Order: refuse root and a Mac with the spoke daemon, load the
// configuration (kept as an absolute path), refuse a hub started by hand, the key (made as `spokd hub` makes it), the program in ~/.spokd/bin, the plist in
// ~/Library/LaunchAgents, then launchctl bootout, the wait and bootstrap. One Mac has one of the two: the hub already works as a spoke.
// The plist texts and the launchctl commands come from pure functions (install_plist, install_steps, install_hub_plist,
// install_hub_steps), so the tests check them without loading anything. Tests: src/install_test.v; the real program with a
// fake sudo and a fake launchctl in src/main_test.v.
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

// The hub as a service of the user (a LaunchAgent: no sudo, it runs while the user is logged in).
const install_hub_label = 'com.spokd.hub'
const install_hub_launchctl = '/bin/launchctl' // without sudo: the job belongs to the user (gui/<uid>)
// The log of the hub, next to logs/hub/ (the job logs of the hub's own places): a spoke cannot take this name either.
const install_hub_log_name = 'hub.log'

// install_names_refused: a spoke with one of these names would mix its job logs (logs/<name>) with the hub's or a log file.
const install_names_refused = ['', jobs_hub_name, install_log_name, install_hub_log_name]

// bootout may return before the old job is gone: launchctl print is asked every 0.5 s for up to 10 s until the job is not
// known any more, then bootstrap is tried on the same schedule while it fails.
const install_retry_ms = 500
const install_retries = 20

// InstallStep is one command (with sudo for the spoke). may_fail: its failure is ignored. retry: tried again while it
// fails. until_gone: asked again while it succeeds (`launchctl print` of a job still there), never an error. quiet: what it
// prints is kept, not shown, and goes into the error when the step finally fails.
struct InstallStep {
	what       string
	args       []string
	may_fail   bool
	retry      bool
	until_gone bool
	quiet      bool
}

// InstallOut is the exit code of a command and, for a quiet one, what it printed (stdout and stderr).
struct InstallOut {
	code   int
	output string
}

// InstallRun runs a command and waits for it: on the terminal of the user, or with its output kept when quiet (a
// function, so tests run none).
type InstallRun = fn (args []string, quiet bool) InstallOut

// main_install is `spokd install`: the real home, the real user, the real sudo.
fn main_install(opt map[string]string) ! {
	install_refuse_root(os.getuid(), 'spokd install', 'it asks for the password itself')!
	install_refuse_hub(os.home_dir())!
	if 'hub' in opt && opt['hub'] == '' {
		return error('--hub needs an address')
	}
	if !os.exists(main_dir('key')) {
		// the code from the keyboard, never printed; --hub is the hub to pair with too
		main_pair(opt['hub'] or { '' }, os.input_opt('code: ') or { '' }, config_default_find_port,
			scan_local)!
	}
	user := install_user()!
	println(install_run(os.home_dir(), user, opt, install_terminal)!)
}

// install_run does steps (c) to (f) for the user `user` whose home is `home`, the key being there. It returns the lines to
// print. run executes the sudo commands.
fn install_run(home string, user string, opt map[string]string, run InstallRun) !string {
	name := opt['name'] or { '' }
	if 'name' in opt && name in install_names_refused {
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

// install_refuse_root: launchd would run the program as root, and ~/.spokd would be root's. cmd is the command, why the end
// of the message.
fn install_refuse_root(uid int, cmd string, why string) ! {
	if uid == 0 {
		return error('run `${cmd}` as the normal user of this Mac, not as root (not with sudo): ${why}')
	}
}

// install_hub_plist_file is the plist of the hub service in the home `home`.
fn install_hub_plist_file(home string) string {
	return os.join_path(home, 'Library', 'LaunchAgents', '${install_hub_label}.plist')
}

// install_refuse_hub: on the Mac of the hub service, the hub already works as a spoke (its own places); a second spoke there
// would run the same jobs twice over in the same folders.
fn install_refuse_hub(home string) ! {
	if os.exists(install_hub_plist_file(home)) {
		return error('this Mac runs the hub service (${install_hub_plist_file(home)}): the hub already works as a spoke here; `spokd install` is for the other Macs')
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
			quiet:    true
		},
		InstallStep{
			what:       'wait until the spoke installed before is gone'
			args:       [install_sudo, install_launchctl, 'print', 'system/${install_label}']
			until_gone: true // print fails (113) once launchd no longer knows the job
			quiet:      true
		},
		InstallStep{
			what:  'start the spoke (launchctl bootstrap)'
			args:  [install_sudo, install_launchctl, 'bootstrap', 'system', install_plist_file]
			retry: true // the old job may still be leaving after the wait
			quiet: true
		},
	]
}

// install_apply runs the steps in order; the first that fails (and may not) is an error that names it, with what the
// command printed when it was quiet. A wait step (until_gone) is never an error: after its last try, bootstrap decides.
fn install_apply(steps []InstallStep, run InstallRun, retry_ms int) ! {
	for s in steps {
		mut out := run(s.args, s.quiet)
		for n := 1; n < install_retries && install_again(s, out.code); n++ {
			time.sleep(retry_ms * time.millisecond)
			out = run(s.args, s.quiet)
		}
		if out.code != 0 && !s.may_fail && !s.until_gone {
			return error(install_failed(s, out))
		}
	}
}

// install_again: a wait step is asked again while the job is still there (exit code 0), a retry step while it fails.
fn install_again(s InstallStep, code int) bool {
	return (s.until_gone && code == 0) || (s.retry && code != 0)
}

// install_failed is the error of the step s that failed with out: the step, the exit code, and the last thing the command
// printed (one line) when there is one.
fn install_failed(s InstallStep, out InstallOut) string {
	msg := 'install: cannot ${s.what} (exit code ${out.code})'
	said := out.output.trim_space().split_into_lines().map(it.trim_space()).filter(it != '').join(' / ')
	return if said == '' { msg } else { '${msg}: ${said}' }
}

// install_done is what `spokd install` prints at the end.
fn install_done(prog string, log string) string {
	return 'installed: ${prog} runs `spoke` at every start of this Mac, again when it stops, and keeps it awake on the power adapter
log: ${log}
to remove it: sudo launchctl bootout system/${install_label}; sudo rm ${install_plist_file}'
}

// install_terminal runs a command and waits for it. Not quiet: on the terminal of this program (sudo asks the password
// there). Quiet: its stdout and stderr are kept and returned (sudo still asks on the terminal itself, /dev/tty, when its
// earlier answer has expired).
fn install_terminal(args []string, quiet bool) InstallOut {
	if quiet {
		r := os.exec(args)
		return InstallOut{r.exit_code, r.output}
	}
	mut p := os.new_process(args[0])
	p.set_args(args[1..])
	p.run()
	if p.pid <= 0 {
		p.close()
		return InstallOut{-1, ''}
	}
	p.wait()
	code := p.code
	p.close()
	return InstallOut{code, ''}
}

// ---- the hub as a service ----

// InstallAsk runs a command and returns what it printed, '' when it fails (a function, so tests run none).
type InstallAsk = fn (args []string) string

// main_install_hub is `spokd install hub`: the real home, the real user, the real launchctl. Every refusal comes before
// anything is written.
fn main_install_hub(opt map[string]string) ! {
	install_refuse_root(os.getuid(), 'spokd install hub', 'the hub is a service of that user')!
	spoke := install_plist_file // the plist of the spoke install: a Mac has one of the two
	cfg := install_hub_config(opt['config'] or { 'spokd.json' }, spoke)!
	if install_hub_by_hand(install_hub_answers, install_ask, os.getuid()) {
		return error('a hub started by hand runs on this Mac: stop it (Ctrl-C in its terminal), then run `spokd install hub` again')
	}
	key_load_or_create()! // as `spokd hub` makes it, never printed
	println(install_hub_run(os.home_dir(), cfg, os.getuid(), os.getenv('PATH'), install_terminal)!)
}

// install_hub_config refuses a Mac with the spoke daemon (its plist at `spoke`), loads the configuration at `path` and returns
// its absolute path: the service does not start in the folder of the terminal.
fn install_hub_config(path string, spoke string) !string {
	if os.exists(spoke) {
		return error('this Mac runs the spoke service (${spoke}): remove it first (sudo launchctl bootout system/${install_label}; sudo rm ${spoke}); the hub works as a spoke too')
	}
	config_load(path)!
	return os.real_path(path)
}

// install_hub_answers: a hub answers on this Mac (the check of main_hub).
fn install_hub_answers() bool {
	if mut l := main_dial() {
		l.close()
		return true
	}
	return false
}

// install_hub_by_hand: a hub answers and it is not the service (launchd gives the service no pid when it does not run).
// Reinstalling while the service runs is allowed: bootout stops it, its unfinished jobs go back on its list.
fn install_hub_by_hand(answers fn () bool, ask InstallAsk, uid int) bool {
	if !answers() {
		return false
	}
	return install_pid(ask([install_hub_launchctl, 'print', 'gui/${uid}/${install_hub_label}'])) <= 0
}

// install_pid reads `pid = N` in the output of `launchctl print`; 0 when there is none (not loaded, or not running).
fn install_pid(text string) int {
	for line in text.split_into_lines() {
		t := line.trim_space()
		if t.starts_with('pid = ') {
			return t.all_after('pid = ').int()
		}
	}
	return 0
}

// install_ask runs a command and returns its output; '' when it fails.
fn install_ask(args []string) string {
	r := os.exec(args)
	return if r.exit_code == 0 { r.output } else { '' }
}

// install_hub_run does the rest for the home `home`, the key being there: the program, the log, the plist in
// ~/Library/LaunchAgents (temporary name, then renamed), then the launchctl steps for user `uid`. path_env is the PATH of the
// terminal: the jobs and the `build` step call v, zsh and nice, and launchd gives almost no PATH. It returns the lines to print.
fn install_hub_run(home string, cfg string, uid int, path_env string, run InstallRun) !string {
	base := os.join_path(home, '.spokd')
	prog := install_program(os.executable(), os.join_path(base, 'bin', 'spokd'))!
	os.mkdir_all(os.join_path(base, 'logs'))!
	log := os.join_path(base, 'logs', install_hub_log_name)
	if !os.exists(log) {
		os.write_file(log, '')!
	}
	plist := install_hub_plist_file(home)
	os.mkdir_all(os.dir(plist))!
	tmp := '${plist}.tmp-${os.getpid()}'
	os.write_file(tmp, install_hub_plist(home, prog, cfg, if path_env == '' {
		install_path_env
	} else {
		path_env
	}))!
	os.rename(tmp, plist) or {
		os.rm(tmp) or {}
		return err
	}
	install_apply(install_hub_steps(uid, plist), run, install_retry_ms)!
	return install_hub_done(prog, cfg, log, plist, uid)
}

// install_hub_plist is the LaunchAgent: `spokd hub --config cfg` in the folder of the configuration, at the login of the user,
// started again when it ends.
fn install_hub_plist(home string, prog string, cfg string, path_env string) string {
	log := install_xml(os.join_path(home, '.spokd', 'logs', install_hub_log_name))
	args := [prog, 'hub', '--config', cfg].map('\t\t<string>${install_xml(it)}</string>').join('\n')
	return '<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>${install_hub_label}</string>
	<key>ProgramArguments</key>
	<array>
${args}
	</array>
	<key>EnvironmentVariables</key>
	<dict>
		<key>HOME</key>
		<string>${install_xml(home)}</string>
		<key>PATH</key>
		<string>${install_xml(path_env)}</string>
	</dict>
	<key>WorkingDirectory</key>
	<string>${install_xml(os.dir(cfg))}</string>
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

// install_hub_steps are the launchctl commands (no sudo), in order, for the plist at `plist` and the user `uid`.
fn install_hub_steps(uid int, plist string) []InstallStep {
	return [
		InstallStep{
			what:     'stop the hub service installed before'
			args:     [install_hub_launchctl, 'bootout', 'gui/${uid}/${install_hub_label}']
			may_fail: true // not loaded yet
			quiet:    true
		},
		InstallStep{
			what:       'wait until the hub service installed before is gone'
			args:       [install_hub_launchctl, 'print', 'gui/${uid}/${install_hub_label}']
			until_gone: true // print fails (113) once launchd no longer knows the job
			quiet:      true
		},
		InstallStep{
			what:  'start the hub service (launchctl bootstrap)'
			args:  [install_hub_launchctl, 'bootstrap', 'gui/${uid}', plist]
			retry: true // the old job may still be leaving after the wait
			quiet: true
		},
	]
}

// install_hub_done is what `spokd install hub` prints at the end.
fn install_hub_done(prog string, cfg string, log string, plist string, uid int) string {
	return 'installed: ${prog} runs `hub --config ${cfg}` from your login on, and again when it stops
log: ${log}
a new Mac needs a 6-digit code: `spokd code` on this Mac gives one; on the other Mac, `spokd install` asks for it
macOS may ask once whether spokd may find devices on the local network: allow it, or the spokes cannot reach the hub (System Settings, Privacy & Security, Local Network)
to remove it: launchctl bootout gui/${uid}/${install_hub_label}; rm ${plist}'
}
