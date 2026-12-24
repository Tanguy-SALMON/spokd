// main.v: the program `spokd` (SPOKD.md section 1, PLAN.md "Commands"). It reads the command line and calls the other files.
//   hub, spoke          run until Ctrl-C (or TERM, or the end of the terminal), then stop their programs and leave.
//   run, status, stop   talk to the hub that runs on this Mac: one `user` Link on 127.0.0.1.
//   code, join          a 6-digit code from the running hub; a new Mac gives it to get the key (pair.v).
//   install             on a spoke, once: start `spokd spoke` with the system, again when it dies (install.v).
//   install hub         on the hub, once: `spokd hub` runs as a service of the user, again when it dies (install.v).
// Folders: ~/.spokd/key (config.v), ~/.spokd/hub (the state of hub.v, and `port`: where the running hub listens, so the
// commands need no configuration), ~/.spokd/work (the root of a spoke), ~/.spokd/bin/spokd and ~/.spokd/logs/spoke.log
// (the installed spoke and its log), ~/.spokd/logs/hub.log (the log of the hub service, its plist in ~/Library/LaunchAgents;
// install.v).
// Every error is one line on the error output, with exit code 1.
// Tests: src/main_test.v (the real program: a hub, a spoke, the commands).
module main

import os
import term
import x.json2

const main_usage = 'usage:
  spokd hub [--config path]                                    the main Mac; path: ./spokd.json when not given
  spokd spoke [--hub address] [--name name] [--places n]       this Mac works for the hub
  spokd run [--first] <kind> [id ...]                          add work, or go on after a stop; --first: before the rest
  spokd status                                                 what every Mac is doing
  spokd stop                                                   stop the work; the next run goes on with it
  spokd code                                                   on the hub: a 6-digit code for one new Mac (10 tries)
  spokd join [--hub address] <code>                            on a new Mac: get the key with that code
  spokd install [--hub address] [--name name]                  on a new Mac, once: the spoke starts with the Mac
  spokd install hub [--config path]                            on the main Mac, once: the hub runs as a service of the user'

// Time a spoke listens for the hub before it tries again: the hub calls every 2 s. A stop is not seen while it listens.
const main_find_s = 3

// Time a new Mac listens for the beacon of the hub when `join` is given no address: the hub calls every 2 s.
const main_join_find_s = 5

// Longest wait for an answer that needs no work: the hub sends a `view` every second.
const main_answer_s = 10

// Width of the status when it goes to a file or a program: the reason of a failure must not be cut.
const main_plain_width = 1000

// SIG_IGN of <signal.h>, the same on every system V supports.
const main_sig_ign = voidptr(1)

// MainSignal is the pipe between the signal handler and the thread that waits: write() is one of the few calls allowed in a
// handler (a channel or a mutex is not), and V has no other way to give a plain function its data than a constant.
@[heap]
struct MainSignal {
mut:
	fds [2]i32 // int has 64 bits in V 0.5.3, a descriptor of C has 32
}

const main_signal = &MainSignal{}

fn C.pipe(fds &i32) i32

fn main() {
	main_command(os.args[1..]) or {
		eprintln('spokd: ${err.msg()}')
		exit(1)
	}
}

// main_command runs one command; args begins with its name.
fn main_command(args []string) ! {
	name := args[0] or { return error('no command\n${main_usage}') }
	rest := args[1..]
	match name {
		'hub' {
			main_hub(main_options(rest, ['config'])!)!
		}
		'spoke' {
			main_spoke(main_options(rest, ['hub', 'name', 'places'])!)!
		}
		'run' {
			main_run(rest)!
		}
		'join' {
			main_join(rest)!
		}
		'install' {
			// the word `hub`, not the option --hub of the spoke install
			if rest.len > 0 && rest[0] == 'hub' {
				main_install_hub(main_options(rest[1..], ['config'])!)!
			} else {
				main_install(main_options(rest, ['hub', 'name'])!)!
			}
		}
		'status', 'stop', 'code' {
			if rest.len > 0 {
				return error('`spokd ${name}` takes nothing more')
			}
			match name {
				'status' { main_status()! }
				'stop' { main_stop()! }
				else { main_code()! }
			}
		}
		else {
			return error('unknown command "${name}"\n${main_usage}')
		}
	}
}

// main_options reads `--name value` pairs; only the names of `known` are accepted.
fn main_options(args []string, known []string) !map[string]string {
	mut out := map[string]string{}
	for i := 0; i < args.len; i += 2 {
		name := args[i].trim_string_left('--')
		if name == args[i] || name !in known {
			return error('unknown option "${args[i]}"; known: ${known.map('--' + it).join(', ')}')
		}
		out[name] = args[i + 1] or { return error('--${name} needs a value') }
	}
	return out
}

// main_dir is a file or folder of ~/.spokd.
fn main_dir(name string) string {
	return os.join_path(os.home_dir(), '.spokd', name)
}

// ---- the two programs that stay ----

// main_catch makes Ctrl-C, TERM and the end of the terminal wake main_wait instead of killing the program. A signal that is
// already ignored stays ignored: that is how nohup asks for it.
fn main_catch() ! {
	mut s := unsafe { main_signal }
	if C.pipe(&s.fds[0]) != 0 {
		return error('no pipe: ${os.last_error().msg()}')
	}
	for fd in s.fds {
		C.fcntl(fd, C.F_SETFD, C.FD_CLOEXEC) // not for the programs of the jobs
	}
	for sig in [os.Signal.int, .term, .hup] {
		old := os.signal_opt(sig, main_on_signal)!
		if voidptr(old) == main_sig_ign {
			os.signal_opt(sig, old)!
		}
	}
}

// main_on_signal is the handler: one byte in the pipe, nothing else.
fn main_on_signal(_ os.Signal) {
	b := u8(0)
	C.write(main_signal.fds[1], &b, 1)
}

// main_wait sleeps until a signal comes.
fn main_wait() {
	os.fd_read(main_signal.fds[0], 1)
}

// main_hub is `spokd hub`. A second hub on this Mac is refused before it touches the list of the first.
fn main_hub(opt map[string]string) ! {
	cfg := config_load(opt['config'] or { 'spokd.json' })!
	key := key_load_or_create()!
	if mut l := main_dial() {
		l.close()
		return error('a hub already runs on this Mac')
	}
	main_catch()!
	state := main_dir('hub')
	mut h := hub_start(cfg, key, state)!
	port := os.join_path(state, 'port')
	os.write_file(port, h.port.str()) or {
		h.close()
		return err
	}
	eprintln('hub: ready on port ${h.port} for ${cfg.root}')
	main_wait()
	eprintln('hub: stopping')
	os.rm(port) or {}
	h.close()
}

// main_spoke is `spokd spoke`. Without --hub it listens for the hub, then scans the local network for it (scan.v), again
// after each cut: the address may have changed.
fn main_spoke(opt map[string]string) ! {
	if !os.exists(main_dir('key')) {
		return error('this Mac has no key yet: `spokd code` on the hub gives a 6-digit code, `spokd join <code>` here gets the key')
	}
	key := key_load_or_create()!
	// without the domain: macOS changes it with the network, and the hub would see another Mac
	name := opt['name'] or { os.hostname()!.all_before('.') }
	if name in install_names_refused {
		return error('a spoke cannot be named "${name}"')
	}
	places := (opt['places'] or { '0' }).int() // 0 = as many as the hub says
	if 'places' in opt && places < 1 {
		return error('--places must be a number from 1')
	}
	addr := main_hub_addr(opt['hub'] or { '' })
	main_catch()!
	stop := chan bool{cap: 1}
	run := spawn spoke_run(name, fn [addr, key] () !string {
		return if addr != '' {
			addr
		} else {
			main_find(key, config_default_find_port, scan_local)!
		}
	}, key, main_dir('work'), places, stop)
	main_wait()
	eprintln('spoke ${name}: stopping')
	stop <- true
	run.wait()
}

// ---- the commands that talk to the running hub ----

// main_dial opens a `user` Link to the hub of this Mac.
fn main_dial() !&Link {
	none_yet := 'no hub runs on this Mac: start it with `spokd hub`'
	port := os.read_file(main_dir('hub/port')) or { return error(none_yet) }
	// the file of a hub that was killed is still there: then nothing answers
	mut l := link_dial('127.0.0.1:${port}', key_load_or_create()!) or {
		return error('${none_yet} (port ${port}: ${err.msg()})')
	}
	l.emit(Msg{ ev: 'hello', body: json2.encode(PlaceHello{ use: 'user' }) })!
	return l
}

// main_ask sends one command and returns the answer; wait_s 0 = as long as it takes. An `error` of the hub is an error here.
fn main_ask(mut l Link, m Msg, wait_s int) !Msg {
	l.emit(m)!
	answer := l.next(wait_s) or { return error('the hub does not answer: ${main_why(err)}') }
	if answer.ev == 'error' {
		return error(json2.decode[HubWhy](answer.body)!.why)
	}
	return answer
}

// main_why puts the end of a connection in words; a plain end comes without any.
fn main_why(err IError) string {
	return if err.msg() == '' { 'it has stopped' } else { err.msg() }
}

// main_view asks for the state of the work.
fn main_view(mut l Link) !View {
	return json2.decode[View](main_ask(mut l, Msg{ ev: 'status' }, main_answer_s)!.body)!
}

// main_run is `spokd run [--first] <kind> [id ...]`. The hub builds the program and makes the list first: that may take
// minutes. --first sends `run_first` instead of `run` (same body): those jobs are handed out before every job without it.
fn main_run(args []string) ! {
	first := args.len > 0 && args[0] == '--first'
	rest := if first { args[1..] } else { args }
	if rest.len == 0 {
		return error('run what? `spokd run [--first] <kind> [id ...]`')
	}
	mut l := main_dial()!
	defer {
		l.close()
	}
	body := json2.encode(HubRun{
		kind: rest[0]
		ids:  rest[1..]
	})
	ev := if first { 'run_first' } else { 'run' }
	added := json2.decode[HubAdded](main_ask(mut l, Msg{ ev: ev, body: body }, 0)!.body)!.added
	println('${rest[0]}: ${added} added, ${main_view(mut l)!.left} left; `spokd status` shows the progress')
}

// main_stop is `spokd stop`.
fn main_stop() ! {
	mut l := main_dial()!
	defer {
		l.close()
	}
	main_ask(mut l, Msg{ ev: 'stop' }, main_answer_s)!
	println('stopped, ${main_view(mut l)!.left} left; the next `spokd run` goes on with them')
}

// main_status is `spokd status`: on a terminal it draws the state again every second until Ctrl-C, elsewhere it prints it once.
fn main_status() ! {
	mut l := main_dial()!
	defer {
		l.close()
	}
	mut v := main_view(mut l)!
	if os.is_atty(1) <= 0 {
		println(view_text(v, main_plain_width))
		return
	}
	for {
		mut width, height := term.get_terminal_size()
		if width <= 0 { // a terminal that does not say its size
			width = main_plain_width
		}
		print('\x1b[H\x1b[J' + main_screen(view_text(v, width), height)) // top left, then clear to the end
		flush_stdout()
		m := l.next(main_answer_s) or {
			println('')
			return error('the hub does not answer: ${main_why(err)}')
		}
		v = json2.decode[View](m.body)!
	}
}

// main_screen keeps what fits in `height` lines: a longer text would scroll, and every new drawing would add to it.
fn main_screen(text string, height int) string {
	lines := text.split_into_lines()
	if lines.len <= height || height < 2 {
		return text
	}
	return lines[..height - 1].join('\n') + '\n... ${lines.len - height + 1} more lines'
}

// ---- the key ----

// main_hub_addr completes the address of a hub given by the user: the default port when it has none; '' stays ''.
fn main_hub_addr(addr string) string {
	return if addr != '' && !addr.contains(':') {
		addr + ':${config_default_hub_port}'
	} else {
		addr
	}
}

// main_code is `spokd code`: the running hub opens a new code (an earlier one ends) and it is printed with what to do.
fn main_code() ! {
	mut l := main_dial()!
	defer {
		l.close()
	}
	code := json2.decode[PairCode](main_ask(mut l, Msg{ ev: 'code' }, main_answer_s)!.body)!.code
	println(code)
	println('on the new Mac: `spokd join ${code}` (or type it when `spokd install` asks); it works for one Mac, ${pair_tries} tries, while this hub runs')
}

// main_join is `spokd join [--hub address] <code>`; without a code it is read from the keyboard. The code is never printed
// back.
fn main_join(args []string) ! {
	mut rest := args.clone()
	mut hub := ''
	if rest.len > 0 && rest[0] == '--hub' {
		hub = rest[1] or { return error('--hub needs an address') }
		if hub == '' {
			return error('--hub needs an address')
		}
		rest = rest[2..].clone()
	}
	if rest.len > 1 || (rest.len == 1 && rest[0].starts_with('--')) {
		return error('`spokd join [--hub address] <code>` takes one code')
	}
	main_pair(hub, rest[0] or { os.input_opt('code: ') or { '' } }, config_default_find_port,
		scan_local)!
}

// main_pair gets the key from the hub at `hub` with the code `typed`, and stores it. Without `hub`: the sender of the first
// beacon heard on find_port, else the first address of `scan` that pairs with the code (scan.v). A key that is already
// there is not replaced: on the hub, that would shut out every spoke.
fn main_pair(hub string, typed string, find_port int, scan ScanAddrs) ! {
	code := typed.trim_space()
	if !pair_code_ok(code) {
		return error('this is not a code: `spokd code` on the hub shows ${pair_digits} digits')
	}
	mut addr := main_hub_addr(hub)
	mut key := []u8{}
	if addr == '' {
		if heard := beacon_find_unsigned(find_port, main_join_find_s) {
			addr = heard
		} else {
			println('no beacon heard: looking for the hub on this network')
			addr, key = scan_pair(scan(), code) or {
				if err.code() == pair_err_wrong {
					return err // a hub was found: the code was wrong, --hub would not help
				}
				return error('${err.msg()}; no beacon heard either (UDP port ${find_port}, ${main_join_find_s} s): give its address with --hub')
			}
		}
	}
	if key.len == 0 {
		key = pair_dial(addr, code)!
	}
	file := main_dir('key')
	if !os.exists(file) {
		os.mkdir_all(os.dir(file), mode: 0o700)!
		config_key_publish(file, key)!
	}
	if !frame_equal(key_load_or_create()!, key) {
		return error('this Mac already has another key; to replace it, remove ${file} first')
	}
	println('joined the hub at ${addr}; `spokd spoke` now works for it')
}

// main_find is how a spoke that has the key finds the hub at each round: the beacon on find_port, else a scan of the
// addresses of `scan` (scan.v). Returns "host:port".
fn main_find(key []u8, find_port int, scan ScanAddrs) !string {
	return beacon_find(key, find_port, main_find_s) or {
		scan_paired(scan(), key) or {
			return error('${err.msg()}; no beacon heard either (UDP port ${find_port})')
		}
	}
}
