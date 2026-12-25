// config.v: the configuration of Spokd (a JSON file, for Backtestd: Backtestd/spokd.json) and the key file of the hub.
// Rules: a missing or unknown field is an error that names it; a wrong type is an error; the ports have defaults. `root` is the
// folder of the file: every path of the file is relative to it. The key is 32 bytes from crypto.rand, in ~/.spokd/key, never printed.
module main

import crypto.rand
import os
import x.json2

// Kind: one sort of work (for example "studies"): how to list it, build the program, find the results folder, run one job and
// what a spoke needs. Strings hold {id} (the job) and {dir} (its results folder), filled by config_fill.
pub struct Kind {
pub:
	list    string            // command: the ids still to do, one per line (run on the hub, in root)
	build   string            // command: builds the program before a run (on the hub, in root)
	dir     string            // command: prints the results folder of {id}, relative to root
	run     string            // command of one job (a spoke runs it in its own root)
	env     map[string]string // environment of the job
	needs   []string          // the program and every file it reads when it runs, relative to root (files and folders)
	results []string          // what the job writes and the hub keeps, relative to root
	after   string            // command on the hub after a job is done and its results installed
}

// Config: the whole file. places = how many jobs each Mac runs at once, by name of the Mac.
pub struct Config {
pub:
	root         string
	hub_port     int
	find_port    int
	candles_port int
	candles_to   string
	pages_port   int
	pages_to     string
	places       map[string]int
	kinds        map[string]Kind
	serve        Kind              // the program each spoke keeps running (build, needs, run); run empty = none (serve.v)
	candles_copy CandlesCopy       // a copy of Candlesourcd on some spokes (copy.v); root empty = none
	priority     []string          // who gets a waiting job first, by Mac name (balance.v); empty = the spokes, then the hub
	cleanup      string            // run on a spoke after each job, in the background (cleanup.v); '' = none. Never on the hub
	web_port     int               // the web app on 127.0.0.1 (web.v); 0 = off
	labels       map[string]string // a name to show for a Mac, by its name ("hub" for the hub): the page, /status.txt, /log.txt; names stay the identifiers
}

// CandlesCopy: the optional top-level "candles_copy" (PLAN-CANDLES.md, T3). The hub runs `build` (in the root of the app) once a day
// at `at`, or when no snapshot exists; it publishes root/snap/<id>/ and root/latest (tools/candles_snapshot.sh). The spokes named in
// `macs` get it (copy.v) and start it on `port`; a candle request goes there instead of to the hub when the rule of candles.v passes
// (`mode` "local"), or is only compared ("shadow"). Absent: root is empty and nothing of it runs.
pub struct CandlesCopy {
pub:
	build       string   // command on the hub that makes a snapshot
	root        string   // absolute folder of the snapshots on the hub (snap/<id>/, latest)
	macs        []string // the spokes that get a copy; any other gets nothing
	port        int      // on a spoke: where its Candlesourcd copy listens
	settle_s    int      // a range must have ended this long before the snapshot to be answered by the copy
	at          string   // HH:MM, hub local time: the daily snapshot
	mode        string   // "shadow" (answer from the hub, compare) or "local" (answer from the copy when the rule passes)
	max_body_mb int      // largest local answer the router buffers, in MB
}

const config_default_hub_port = 8140 // spokd hub: where the spokes connect (TCP)
const config_default_find_port = 8141 // where a spoke listens for the hub's beacon (UDP)
const config_default_candles_port = 18122 // on a spoke: the relay of Candlesourcd (the programs ask 127.0.0.1 here)
const config_default_candles_to = '127.0.0.1:8120' // on the hub: the real Candlesourcd
const config_default_pages_port = 18103 // on the hub: the relay of page requests to a spoke
const config_default_pages_to = '127.0.0.1:8102' // on a spoke: its own Backtestd API

const config_top_fields = ['hub_port', 'find_port', 'candles_port', 'candles_to', 'pages_port',
	'pages_to', 'places', 'kinds', 'serve', 'candles_copy', 'priority', 'cleanup', 'web_port',
	'labels']! // the only fields of the file
const config_copy_fields = ['build', 'root', 'macs', 'port', 'settle_s', 'at', 'mode', 'max_body_mb']! // the only fields of "candles_copy"
const config_copy_required = ['build', 'root', 'macs']! // they have no default
const config_copy_default_port = 18124 // on a spoke: the Candlesourcd copy
const config_copy_default_settle_s = 3600 // PLAN-CANDLES.md D-3
const config_copy_default_at = '05:15' // after the US close (04:00 ICT) and the 04:10 summaries
const config_copy_default_mode = 'shadow' // "local" only after the shadow check passes (PLAN-CANDLES.md T10-T12)
const config_copy_default_max_body_mb = 16 // a page of 20000 rows is about 2-4 MB
const config_copy_taken_ports = [8120, 8103]! // Candlesourcd's own ports (the hub's, and m1's own instance)
const config_serve_fields = ['build', 'needs', 'run']! // the only fields of "serve", each with its meaning in a kind
const config_kind_fields = ['list', 'build', 'dir', 'run', 'env', 'needs', 'results', 'after']! // the only fields of a kind
const config_kind_required = ['run', 'needs', 'results']! // a job cannot run without them; the others may be left out (= none)

// config_load: reads and checks the file. Errors name the file and the field.
pub fn config_load(path string) !Config {
	text := os.read_file(path) or { return error('${path}: ${err.msg()}') }
	doc := json2.decode[json2.Any](text) or { return error('${path}: not JSON: ${err.msg()}') }
	if doc !is map[string]json2.Any {
		return error('${path}: the file must be a JSON object')
	}
	return config_parse(doc.as_map(), os.dir(os.real_path(path))) or {
		return error('${path}: ${err.msg()}')
	}
}

// config_parse: the top level of the file.
fn config_parse(m map[string]json2.Any, root string) !Config {
	config_check_fields(m, config_top_fields[..], '')!
	for req in ['places', 'kinds'] {
		if req !in m {
			return error('missing field "${req}"')
		}
	}
	mut places := map[string]int{}
	pm := config_object(m['places'] or { json2.null }, 'places')!
	for name, v in pm {
		n := config_int(v, 'places.${name}')!
		if n < 0 {
			return error('"places.${name}" must not be negative')
		}
		places[name] = n
	}
	mut kinds := map[string]Kind{}
	km := config_object(m['kinds'] or { json2.null }, 'kinds')!
	for name, v in km {
		kinds[name] = config_kind(config_object(v, 'kinds.${name}')!, name)!
	}
	mut serve := Kind{}
	if sv := m['serve'] {
		serve = config_serve(config_object(sv, 'serve')!)!
	}
	mut priority := []string{}
	if pv := m['priority'] {
		priority = config_strings(pv, 'priority')!
	}
	candles_port := config_port(m, 'candles_port', config_default_candles_port)!
	hub_port := config_port(m, 'hub_port', config_default_hub_port)!
	pages_port := config_port(m, 'pages_port', config_default_pages_port)!
	web_port := config_web_port(m, [hub_port, pages_port, candles_port])!
	pages_to := config_str(m, 'pages_to', config_default_pages_to)!
	mut cc := CandlesCopy{}
	if cv := m['candles_copy'] {
		cc = config_copy(config_object(cv, 'candles_copy')!, [candles_port,
			pages_to.all_after_last(':').int()])!
	}
	return Config{
		root:         root
		hub_port:     hub_port
		find_port:    config_port(m, 'find_port', config_default_find_port)!
		candles_port: candles_port
		candles_to:   config_str(m, 'candles_to', config_default_candles_to)!
		pages_port:   pages_port
		pages_to:     pages_to
		places:       places
		kinds:        kinds
		serve:        serve
		candles_copy: cc
		priority:     priority
		cleanup:      config_str(m, 'cleanup', '')!
		web_port:     web_port
		labels:       config_labels(m)!
	}
}

// config_copy: the optional top-level "candles_copy". build, root and macs are required, the others have defaults. `taken` = the
// ports a spoke already uses (candles_port, the port of pages_to): the port of the copy must differ from them and from Candlesourcd's.
fn config_copy(m map[string]json2.Any, taken []int) !CandlesCopy {
	at := 'candles_copy'
	config_check_fields(m, config_copy_fields[..], at)!
	for req in config_copy_required {
		if req !in m {
			return error('missing field "${at}.${req}"')
		}
	}
	c := CandlesCopy{
		build:       config_str(m, 'build', '')!
		root:        config_str(m, 'root', '')!
		macs:        config_strings(m['macs'] or { json2.null }, '${at}.macs')!
		port:        config_port(m, 'port', config_copy_default_port) or {
			return error('"${at}.port": ${err.msg()}')
		}
		settle_s:    config_int(m['settle_s'] or { json2.Any(config_copy_default_settle_s) },
			'${at}.settle_s')!
		at:          config_str(m, 'at', config_copy_default_at)!
		mode:        config_str(m, 'mode', config_copy_default_mode)!
		max_body_mb: config_int(m['max_body_mb'] or { json2.Any(config_copy_default_max_body_mb) },
			'${at}.max_body_mb')!
	}
	config_copy_check(c, taken)!
	return c
}

// config_copy_check: the values of "candles_copy" that have the right type but cannot work.
fn config_copy_check(c CandlesCopy, taken []int) ! {
	at := 'candles_copy'
	if c.build.trim_space() == '' {
		return error('"${at}.build" is empty')
	}
	if !c.root.starts_with('/') {
		return error('"${at}.root" must be an absolute path')
	}
	if c.port in config_copy_taken_ports || c.port in taken {
		return error('"${at}.port" ${c.port} is already used (Candlesourcd 8120 and 8103, candles_port, pages_to)')
	}
	if c.settle_s < 60 {
		return error('"${at}.settle_s" must be at least 60')
	}
	if !config_hhmm_ok(c.at) {
		return error('"${at}.at" must be a time HH:MM, 00:00 to 23:59')
	}
	if c.mode !in ['shadow', 'local'] {
		return error('"${at}.mode" must be "shadow" or "local"')
	}
	if c.max_body_mb < 1 || c.max_body_mb > 1024 {
		return error('"${at}.max_body_mb" must be from 1 to 1024')
	}
	config_copy_macs(c.macs)!
}

// config_copy_macs: the spokes of "candles_copy": at least one, each a name a spoke can have (not empty, not `hub`: the hub has its
// own Candlesourcd; no space, tab, newline or slash), none twice.
fn config_copy_macs(macs []string) ! {
	if macs.len == 0 {
		return error('"candles_copy.macs" names no spoke')
	}
	for i, n in macs {
		if n == '' || n == jobs_hub_name || n.contains_any(' \t\n/') {
			return error('"candles_copy.macs[${i}]" is not the name of a spoke: "${n}"')
		}
		if n in macs[..i] {
			return error('"candles_copy.macs" names ${n} twice')
		}
	}
}

// config_hhmm_ok: whether `s` is a time HH:MM (two digits each, 00:00 to 23:59).
fn config_hhmm_ok(s string) bool {
	if s.len != 5 || s[2] != `:` {
		return false
	}
	for i in [0, 1, 3, 4] {
		if !s[i].is_digit() {
			return false
		}
	}
	return s[..2].int() < 24 && s[3..].int() < 60
}

// config_serve: the optional top-level "serve", the one program every spoke keeps running (serve.v). Its fields mean what they
// mean in a kind: build (on the hub), needs (sent to the spoke), run (in the root of the spoke); run and needs are required.
fn config_serve(m map[string]json2.Any) !Kind {
	config_check_fields(m, config_serve_fields[..], 'serve')!
	for req in ['run', 'needs'] {
		if req !in m {
			return error('missing field "serve.${req}"')
		}
	}
	k := Kind{
		build: config_str(m, 'build', '')!
		run:   config_str(m, 'run', '')!
		needs: config_strings(m['needs'] or { json2.null }, 'serve.needs')!
	}
	if k.run == '' {
		return error('"serve.run" is empty')
	}
	return k
}

// config_kind: one entry of "kinds".
fn config_kind(m map[string]json2.Any, name string) !Kind {
	at := 'kinds.${name}'
	config_check_fields(m, config_kind_fields[..], at)!
	for req in config_kind_required {
		if req !in m {
			return error('missing field "${at}.${req}"')
		}
	}
	mut env := map[string]string{}
	for k, v in config_object(m['env'] or { json2.Any(map[string]json2.Any{}) }, '${at}.env')! {
		env[k] = config_text(v, '${at}.env.${k}')!
	}
	k := Kind{
		list:    config_str(m, 'list', '')!
		build:   config_str(m, 'build', '')!
		dir:     config_str(m, 'dir', '')!
		run:     config_str(m, 'run', '')!
		env:     env
		needs:   config_strings(m['needs'] or { json2.null }, '${at}.needs')!
		results: config_strings(m['results'] or { json2.null }, '${at}.results')!
		after:   config_str(m, 'after', '')!
	}
	if k.run == '' { // a required field holding nothing is a mistake too
		return error('"${at}.run" is empty')
	}
	return k
}

// config_check_fields: an error naming the first field of `m` that is not in `allowed` (`at` = the path of the object, or '').
fn config_check_fields(m map[string]json2.Any, allowed []string, at string) ! {
	mut names := m.keys()
	names.sort()
	for k in names {
		if k !in allowed {
			return error('unknown field "${if at == '' { k } else { at + '.' + k }}"')
		}
	}
}

// config_object: `v` as an object, or an error naming `name`.
fn config_object(v json2.Any, name string) !map[string]json2.Any {
	if v !is map[string]json2.Any {
		return error('"${name}" must be an object')
	}
	return v.as_map()
}

// config_text: `v` as a string, or an error naming `name`.
fn config_text(v json2.Any, name string) !string {
	if v !is string {
		return error('"${name}" must be a string')
	}
	return v.str()
}

// config_str: the string field `key` of `m`, or `fallback` when it is absent.
fn config_str(m map[string]json2.Any, key string, fallback string) !string {
	v := m[key] or { return fallback }
	return config_text(v, key)!
}

// config_strings: `v` as an array of strings, or an error naming `name`.
fn config_strings(v json2.Any, name string) ![]string {
	if v !is []json2.Any {
		return error('"${name}" must be an array of strings')
	}
	mut out := []string{}
	for i, e in v.as_array() {
		out << config_text(e, '${name}[${i}]')!
	}
	return out
}

// config_int: `v` as a whole number, or an error naming `name`.
fn config_int(v json2.Any, name string) !int {
	match v {
		int, i64, u64 {
			return v.int()
		}
		f64 {
			if v == f64(int(v)) {
				return int(v)
			}
		}
		else {}
	}
	return error('"${name}" must be a whole number')
}

// config_port: the TCP/UDP port field `key` (1 to 65535), or `fallback` when it is absent.
fn config_port(m map[string]json2.Any, key string, fallback int) !int {
	v := m[key] or { return fallback }
	n := config_int(v, key)!
	if n < 1 || n > 65535 {
		return error('"${key}" must be a port from 1 to 65535')
	}
	return n
}

// config_web_port: the optional "web_port" (web.v): absent or 0 = the web app is off; else a port from 1 to 65535 that is none
// of `taken` (hub_port, pages_port, candles_port). Not config_port: that one refuses 0.
fn config_web_port(m map[string]json2.Any, taken []int) !int {
	v := m['web_port'] or { return 0 }
	n := config_int(v, 'web_port')!
	if n == 0 {
		return 0
	}
	if n < 1 || n > 65535 {
		return error('"web_port" must be 0 (off) or a port from 1 to 65535')
	}
	if n in taken {
		return error('"web_port" ${n} is already used (hub_port, pages_port or candles_port)')
	}
	return n
}

// config_fill: replaces {id} and {dir} in `text`, in one pass (a value that holds "{id}" is not expanded again); any other
// text, braces included, is kept as it is.
pub fn config_fill(text string, id string, dir string) string {
	mut out := []u8{cap: text.len + id.len}
	mut i := 0
	for i < text.len {
		if text[i] == `{` && text[i..].starts_with('{id}') {
			out << id.bytes()
			i += 4
		} else if text[i] == `{` && text[i..].starts_with('{dir}') {
			out << dir.bytes()
			i += 5
		} else {
			out << text[i]
			i++
		}
	}
	return out.bytestr()
}

const key_size = 32 // bytes: the size of an HMAC-SHA256 key

// key_load_or_create: ~/.spokd/key. Exists: its 32 bytes (another size is an error, the file is never replaced). Else a new key from
// crypto.rand, created in one step with mode 600 (folder 700). The key is never printed or put in an error message.
pub fn key_load_or_create() ![]u8 {
	dir := os.join_path(os.home_dir(), '.spokd')
	file := os.join_path(dir, 'key')
	os.mkdir_all(dir, mode: 0o700)!
	os.chmod(dir, 0o700)!
	if os.exists(file) {
		return key_read(file)
	}
	key := rand.bytes(key_size)!
	config_key_publish(file, key)!
	return key_read(file)
}

// config_key_publish: writes `key` to a private temporary file, closes it, then hard-links it to `file`. The link either
// creates the complete file or fails because the file exists (another process won): `file` is never seen half written.
// Whoever loses the race keeps the winner's key (the caller reads `file` afterwards). The temporary name is removed at the end.
fn config_key_publish(file string, key []u8) ! {
	tmp := '${file}.tmp-${rand.bytes(8)!.hex()}'
	defer {
		os.rm(tmp) or {}
	}
	mut f := os.open_file(tmp, 'wx', 0o600) or { return error('cannot create ${tmp}: ${err.msg()}') }
	f.write(key) or {
		f.close()
		return error('cannot write ${tmp}: ${err.msg()}')
	}
	f.close()
	os.link(tmp, file) or {
		if os.exists(file) { // another process created it first: its key stands
			return
		}
		return error('cannot create ${file}: ${err.msg()}')
	}
}

// key_read: the key file, 32 bytes exactly, owner-only.
fn key_read(file string) ![]u8 {
	mode := os.stat(file)!.mode & 0o777
	if mode & 0o077 != 0 {
		return error('${file}: the key file must be readable by its owner only (mode 600), this one has mode ${mode:o}')
	}
	b := os.read_bytes(file)!
	if b.len != key_size {
		return error('${file}: the key must be ${key_size} bytes, this file has ${b.len}')
	}
	return b
}

// A label is shown, never used to find anything but a Mac in ?mac= of /log.txt: at most this many characters.
const config_label_max = 24

// config_labels: the optional "labels", {"<Mac name>": "<label>"}. A label is printable text (no control character), not empty,
// at most 24 characters, without spaces at its ends, and used by one Mac only; it may not be the name of another Mac listed.
fn config_labels(m map[string]json2.Any) !map[string]string {
	v := m['labels'] or { return map[string]string{} }
	obj := config_object(v, 'labels')!
	mut out := map[string]string{}
	mut seen := map[string]string{}
	for name, lv in obj {
		at := 'labels.${name}'
		if name == '' || txt_strip(name) != name {
			return error('"labels" has a bad Mac name')
		}
		if lv !is string {
			return error('"${at}" must be a text')
		}
		label := lv.str()
		if label == '' || label.trim_space() != label || txt_strip(label) != label
			|| label.runes().len > config_label_max {
			return error('"${at}" must be printable text of 1 to ${config_label_max} characters, no space at its ends')
		}
		key := label.to_lower()
		if other := seen[key] {
			return error('"${at}": the label "${label}" is also the one of "${other}"')
		}
		seen[key] = name
		out[name] = label
	}
	for name, label in out {
		if label != name && label in out {
			return error('"labels.${name}": "${label}" is the name of another Mac')
		}
	}
	return out
}
