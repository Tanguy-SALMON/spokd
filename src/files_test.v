// files_test.v: tests of files.v. Question: can a received file end up outside its folder,
// or a broken one replace a good one? Each test works in its own temporary folder, removed at the end.
module main

import os
import time
import x.json2
import crypto.sha256

// ft_dir makes a new empty temporary folder and returns it.
fn ft_dir(name string) string {
	d := os.join_path(os.temp_dir(), 'spokd-files-test-${os.getpid()}-${time.sys_mono_now()}-${name}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

// ft_pattern makes n deterministic bytes that are not periodic at 1 MB.
fn ft_pattern(n int) []u8 {
	mut b := []u8{len: n}
	mut x := u32(2463534242)
	for i in 0 .. n {
		x ^= x << 13
		x ^= x >> 17
		x ^= x << 5
		b[i] = u8(x)
	}
	return b
}

// ft_ref builds the FileRef that describes `data` at `path`.
fn ft_ref(path string, data []u8, mode int) FileRef {
	return FileRef{
		path: path
		sha:  sha256.sum(data).hex()
		size: data.len
		mode: mode
	}
}

// ft_send copies `data` into tmp through files_receive in pieces of `piece` bytes.
fn ft_send(tmp string, f FileRef, data []u8, piece int) {
	if data.len == 0 {
		files_receive(tmp, f, 0, []u8{}) or { panic(err) }
		return
	}
	mut off := 0
	for off < data.len {
		end := if off + piece < data.len { off + piece } else { data.len }
		files_receive(tmp, f, off, data[off..end]) or { panic(err) }
		off = end
	}
}

fn test_pieces_of_a_3mb_file_give_the_same_content() {
	src := ft_dir('src')
	tmp := ft_dir('tmp')
	dst := ft_dir('dst')
	defer {
		os.rmdir_all(src) or {}
		os.rmdir_all(tmp) or {}
		os.rmdir_all(dst) or {}
	}
	data := ft_pattern(3 * 1024 * 1024 + 17)
	os.write_file_array(os.join_path(src, 'big.bin'), data)!
	refs := files_list(src, ['big.bin'])!
	assert refs.len == 1
	assert refs[0].sha == sha256.sum(data).hex()
	assert refs[0].size == data.len
	// the sender reads in pieces of 1 MB, never more
	mut off := i64(0)
	mut got := 0
	for {
		p := files_piece(src, 'big.bin', off, 100 * 1024 * 1024)!
		assert p.len <= 1024 * 1024
		if p.len == 0 {
			break
		}
		files_receive(tmp, refs[0], off, p)!
		off += p.len
		got++
	}
	assert got == 4
	assert off == data.len
	assert files_missing(dst, refs).len == 1
	files_install(tmp, dst, refs)!
	assert os.read_bytes(os.join_path(dst, 'big.bin'))! == data
	assert files_missing(dst, refs).len == 0
}

fn test_empty_file() {
	src := ft_dir('src')
	tmp := ft_dir('tmp')
	dst := ft_dir('dst')
	defer {
		os.rmdir_all(src) or {}
		os.rmdir_all(tmp) or {}
		os.rmdir_all(dst) or {}
	}
	os.write_file(os.join_path(src, 'empty'), '')!
	refs := files_list(src, ['empty'])!
	assert refs.len == 1
	assert refs[0].size == 0
	assert refs[0].sha == sha256.sum([]u8{}).hex()
	assert files_piece(src, 'empty', 0, 1024)!.len == 0
	ft_send(tmp, refs[0], []u8{}, 1024)
	files_install(tmp, dst, refs)!
	assert os.exists(os.join_path(dst, 'empty'))
	assert os.file_size(os.join_path(dst, 'empty')) == 0
}

fn test_executable_mode_is_kept_and_folders_are_created() {
	src := ft_dir('src')
	tmp := ft_dir('tmp')
	dst := ft_dir('dst')
	defer {
		os.rmdir_all(src) or {}
		os.rmdir_all(tmp) or {}
		os.rmdir_all(dst) or {}
	}
	os.mkdir_all(os.join_path(src, 'bin', 'deep'))!
	os.write_file(os.join_path(src, 'bin', 'deep', 'run.sh'), '#!/bin/sh\necho hi\n')!
	os.chmod(os.join_path(src, 'bin', 'deep', 'run.sh'), 0o755)!
	os.write_file(os.join_path(src, 'bin', 'plain.txt'), 'x')!
	os.chmod(os.join_path(src, 'bin', 'plain.txt'), 0o644)!
	refs := files_list(src, ['bin'])!
	mut by := map[string]FileRef{}
	for r in refs {
		by[r.path] = r
	}
	assert 'bin/deep/run.sh' in by
	assert 'bin/plain.txt' in by
	assert by['bin/deep/run.sh'].mode == 0o755
	assert by['bin/plain.txt'].mode == 0o644
	for r in refs {
		if r.sha == '' {
			files_receive(tmp, r, 0, []u8{})!
			continue
		}
		d := os.read_bytes(os.join_path(src, r.path))!
		ft_send(tmp, r, d, 4)
	}
	files_install(tmp, dst, refs)!
	st := os.stat(os.join_path(dst, 'bin', 'deep', 'run.sh'))!
	assert st.mode & 0o777 == 0o755
	assert os.stat(os.join_path(dst, 'bin', 'plain.txt'))!.mode & 0o777 == 0o644
	assert os.is_dir(os.join_path(dst, 'bin', 'deep'))
}

fn test_dotdot_in_every_position_is_refused() {
	root := ft_dir('root')
	defer {
		os.rmdir_all(root) or {}
	}
	os.mkdir_all(os.join_path(root, 'a', 'b'))!
	bad := ['..', '../x', 'a/../../x', 'a/b/..', 'a/b/../../../x', '../', 'a/..', 'a/./../..',
		'..\\x', 'a/b/../../..', '/etc/passwd', '/', '', 'a/\0b']
	for p in bad {
		if _ := files_safe(root, p) {
			assert false, 'accepted: ${p}'
		}
		if _ := files_piece(root, p, 0, 10) {
			assert false, 'piece accepted: ${p}'
		}
	}
	// the same names are refused as a received path
	tmp := ft_dir('tmp')
	defer {
		os.rmdir_all(tmp) or {}
	}
	for p in bad {
		if _ := files_receive(tmp, FileRef{ path: p, size: 1 }, 0, [u8(1)]) {
			assert false, 'receive accepted: ${p}'
		}
	}
	// a harmless path is accepted and stays inside
	ok := files_safe(root, 'a/b/new.txt')!
	assert ok.starts_with(os.real_path(root) + '/')
	// a name that only looks like a dot dot is a normal name
	assert files_safe(root, 'a/..b')! != ''
	assert files_safe(root, 'a/b..')! != ''
}

fn test_symlink_pointing_out_is_refused_and_inside_is_followed() {
	root := ft_dir('root')
	outside := ft_dir('outside')
	defer {
		os.rmdir_all(root) or {}
		os.rmdir_all(outside) or {}
	}
	os.write_file(os.join_path(outside, 'secret.txt'), 'secret')!
	os.mkdir_all(os.join_path(root, 'real'))!
	os.write_file(os.join_path(root, 'real', 'in.txt'), 'inside')!
	os.symlink(outside, os.join_path(root, 'out'))!
	os.symlink(os.join_path(outside, 'secret.txt'), os.join_path(root, 'out.txt'))!
	os.symlink(os.join_path(root, 'real'), os.join_path(root, 'link'))!
	// a link to the root itself must not loop forever
	os.symlink(root, os.join_path(root, 'real', 'loop'))!
	for p in ['out', 'out/secret.txt', 'out.txt', 'out/new.txt'] {
		if _ := files_safe(root, p) {
			assert false, 'accepted: ${p}'
		}
		if _ := files_piece(root, p, 0, 10) {
			assert false, 'piece accepted: ${p}'
		}
	}
	assert files_safe(root, 'link/in.txt')! != ''
	refs := files_list(root, ['.'])!
	paths := refs.map(it.path)
	assert 'real/in.txt' in paths
	assert 'link/in.txt' in paths
	for p in paths {
		assert !p.contains('secret'), p
		assert !p.starts_with('out'), p
	}
	// a received file cannot go through a link out of the destination either
	tmp := ft_dir('tmp')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.symlink(outside, os.join_path(tmp, 'esc'))!
	if _ := files_receive(tmp, FileRef{ path: 'esc/x', size: 1 }, 0, [u8(1)]) {
		assert false
	}
	assert !os.exists(os.join_path(outside, 'x'))
	// install: a folder of the root that is a link out
	data := 'abc'.bytes()
	r := ft_ref('out/evil.txt', data, 0o644)
	os.mkdir_all(os.join_path(tmp, 'out'))!
	os.write_file_array(os.join_path(tmp, 'out', 'evil.txt'), data)!
	if _ := files_install(tmp, root, [r]) {
		assert false
	}
	assert !os.exists(os.join_path(outside, 'evil.txt'))
}

fn test_one_wrong_byte_installs_nothing() {
	tmp := ft_dir('tmp')
	dst := ft_dir('dst')
	defer {
		os.rmdir_all(tmp) or {}
		os.rmdir_all(dst) or {}
	}
	good := ft_pattern(5000)
	mut bad := good.clone()
	bad[4999] ^= 1
	a := ft_ref('a.bin', good, 0o644)
	b := ft_ref('sub/b.bin', good, 0o644)
	c := ft_ref('c.bin', good, 0o644)
	// an older good file is already in place and must survive
	os.write_file('${dst}/b_keep', 'old')!
	os.mkdir_all('${dst}/sub')!
	os.write_file('${dst}/sub/b.bin', 'OLD')!
	ft_send(tmp, a, good, 1000)
	ft_send(tmp, b, good, 1000)
	// c arrives with the right size and one wrong byte
	files_receive(tmp, c, 0, bad)!
	if _ := files_install(tmp, dst, [a, b, c]) {
		assert false, 'a broken file was installed'
	}
	assert !os.exists('${dst}/a.bin')
	assert !os.exists('${dst}/c.bin')
	assert os.read_file('${dst}/sub/b.bin')! == 'OLD'
	// a missing piece (short file) also installs nothing
	tmp2 := ft_dir('tmp2')
	defer {
		os.rmdir_all(tmp2) or {}
	}
	files_receive(tmp2, a, 0, good[..4000])!
	if _ := files_install(tmp2, dst, [a]) {
		assert false, 'a half file was installed'
	}
	assert !os.exists('${dst}/a.bin')
	// a piece that is not the next one is refused
	if _ := files_receive(tmp2, a, 4500, good[4500..]) {
		assert false
	}
	// a file that was never received is refused
	if _ := files_install(tmp2, dst, [c]) {
		assert false
	}
	// the right bytes install
	ft_send(tmp, c, good, 1000)
	files_install(tmp, dst, [a, b, c])!
	assert os.read_bytes('${dst}/a.bin')! == good
	assert os.read_bytes('${dst}/sub/b.bin')! == good
}

fn test_cache_notices_a_changed_file_and_hides_itself() {
	root := ft_dir('root')
	defer {
		os.rmdir_all(root) or {}
	}
	f := os.join_path(root, 'x.txt')
	os.write_file(f, 'aaaa')!
	r1 := files_list(root, ['.'])!
	assert r1.map(it.path) == ['x.txt']
	assert r1[0].sha == sha256.hexhash('aaaa')
	cache := os.join_path(root, '.spokd-sha.json')
	assert os.exists(cache)
	// the cache is used while size and mtime are the same
	mut m := json2.decode[map[string]FilesCacheEntry](os.read_file(cache)!)!
	assert 'x.txt' in m
	mut e := m['x.txt']
	e.sha = 'f'.repeat(64)
	m['x.txt'] = e
	os.write_file(cache, json2.encode(m))!
	assert files_list(root, ['x.txt'])![0].sha == 'f'.repeat(64)
	// same size, other content, other mtime: the sha is computed again
	os.write_file(f, 'bbbb')!
	r2 := files_list(root, ['x.txt'])!
	assert r2[0].sha == sha256.hexhash('bbbb')
	// the cache file is never listed, and no temporary file stays
	r3 := files_list(root, ['.'])!
	assert r3.map(it.path) == ['x.txt']
	for n in os.ls(root)! {
		assert n == 'x.txt' || n == '.spokd-sha.json', n
	}
	// files_missing sees the changed file
	want := [FileRef{
		path: 'x.txt'
		sha:  sha256.hexhash('aaaa')
		size: 4
		mode: 0o644
	}]
	assert files_missing(root, want).len == 1
	os.write_file(f, 'aaaa')!
	assert files_missing(root, want).len == 0
	// the cache file itself can not be asked for or installed
	if _ := files_safe(root, '.spokd-sha.json') {
		assert false
	}
}

// test_a_read_error_is_an_error_not_the_end: reading a folder as a file fails (EISDIR); the old code
// took that for the end of the file and answered the sha of an empty file.
fn test_a_read_error_is_an_error_not_the_end() {
	root := ft_dir('readerr')
	defer {
		os.rmdir_all(root) or {}
	}
	os.mkdir_all(os.join_path(root, 'd'))!
	if sha := files_sha256(os.join_path(root, 'd')) {
		assert false, 'a read error gave the sha ${sha}'
	}
	// an ordinary file and an empty one still work
	os.write_file(os.join_path(root, 'e'), '')!
	assert files_sha256(os.join_path(root, 'e'))! == sha256.hexhash('')
}

// test_cache_forgets_deleted_files: a deleted file leaves no line in the cache, even when only
// another path is listed afterwards.
fn test_cache_forgets_deleted_files() {
	root := ft_dir('forget')
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'a.txt'), 'aaaa')!
	os.write_file(os.join_path(root, 'b.txt'), 'bbbb')!
	files_list(root, ['.'])!
	cache := os.join_path(root, '.spokd-sha.json')
	assert json2.decode[map[string]FilesCacheEntry](os.read_file(cache)!)!.len == 2
	os.rm(os.join_path(root, 'a.txt'))!
	files_list(root, ['b.txt'])!
	m := json2.decode[map[string]FilesCacheEntry](os.read_file(cache)!)!
	assert 'a.txt' !in m, 'the sha of a deleted file stayed in the cache'
	assert 'b.txt' in m
	// files_missing forgets too
	os.rm(os.join_path(root, 'b.txt'))!
	files_missing(root, [FileRef{
		path: 'zz.txt'
		sha:  'f'.repeat(64)
		size: 1
	}])
	m2 := json2.decode[map[string]FilesCacheEntry](os.read_file(cache)!)!
	assert m2.len == 0, 'cache after missing: ${m2.keys()}'
}

// ft_list_many changes one file and lists it, `times` times: every turn writes the sha cache of the root.
// It answers the errors met, so the test thread can show them.
fn ft_list_many(root string, name string, times int) []string {
	mut errs := []string{}
	for i in 0 .. times {
		text := '${name} ${i}'
		os.write_file(os.join_path(root, name), text) or {
			errs << err.msg()
			continue
		}
		refs := files_list(root, [name]) or {
			errs << err.msg()
			continue
		}
		if refs.len != 1 || refs[0].sha != sha256.hexhash(text) {
			errs << 'wrong ref of ${name} at turn ${i}: ${refs}'
		}
		files_missing(root, refs)
	}
	return errs
}

// test_two_threads_list_one_root_without_error: the temporary cache file of one thread was the one of the
// other, so the second rename found nothing.
fn test_two_threads_list_one_root_without_error() {
	root := ft_dir('threads')
	defer {
		os.rmdir_all(root) or {}
	}
	a := spawn ft_list_many(root, 'a.txt', 200)
	b := spawn ft_list_many(root, 'b.txt', 200)
	ea := a.wait()
	eb := b.wait()
	println('2 threads x 200 files_list on one root: ${ea.len} and ${eb.len} errors')
	assert ea.len == 0, ea[0]
	assert eb.len == 0, eb[0]
	// the cache left is whole, and no temporary file stays
	json2.decode[map[string]FilesCacheEntry](os.read_file(os.join_path(root, files_cache_name))!)!
	mut names := os.ls(root)!
	names.sort()
	assert names == [files_cache_name, 'a.txt', 'b.txt']
}
