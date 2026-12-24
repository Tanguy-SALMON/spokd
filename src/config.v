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
	serve        Kind // the program each spoke keeps running (build, needs, run); run empty = none (serve.v)
}

const config_default_hub_port = 8140 // spokd hub: where the spokes connect (TCP)
const config_default_find_port = 8141 // where a spoke listens for the hub's beacon (UDP)
const config_default_candles_port = 18122 // on a spoke: the relay of Candlesourcd (the programs ask 127.0.0.1 here)
const config_default_candles_to = '127.0.0.1:8120' // on the hub: the real Candlesourcd
const config_default_pages_port = 18103 // on the hub: the relay of page requests to a spoke
const config_default_pages_to = '127.0.0.1:8102' // on a spoke: its own Backtestd API

const config_top_fields = ['hub_port', 'find_port', 'candles_port', 'candles_to', 'pages_port',
	'pages_to', 'places', 'kinds', 'serve']! // the only fields of the file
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
	return Config{
		root:         root
		hub_port:     config_port(m, 'hub_port', config_default_hub_port)!
		find_port:    config_port(m, 'find_port', config_default_find_port)!
		candles_port: config_port(m, 'candles_port', config_default_candles_port)!
		candles_to:   config_str(m, 'candles_to', config_default_candles_to)!
		pages_port:   config_port(m, 'pages_port', config_default_pages_port)!
		pages_to:     config_str(m, 'pages_to', config_default_pages_to)!
		places:       places
		kinds:        kinds
		serve:        serve
	}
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
