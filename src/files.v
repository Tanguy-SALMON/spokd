// files.v: files of Spokd that travel between Macs. What it does: list the files of a folder with their
// sha256, say which ones are missing, read a file in pieces of 1 MB, receive pieces into a temporary folder
// and install the finished files into the real folder, only when every one is complete and correct.
// Rules: a path never leaves its root ('..', absolute path, symlink out); a broken or half file replaces nothing.
// Contract: PLAN.md, section "Contract between the files". Test: files_test.v.
module main

import os
import sync
import x.json2

#include <CommonCrypto/CommonDigest.h>
#include <sys/stat.h>

// the C field is st_mtimespec on macOS; V's own C.stat declares other names, so a C macro reads it
#define spokd_mtime_ns(st) ((long long)(st)->st_mtimespec.tv_sec * 1000000000LL + (st)->st_mtimespec.tv_nsec)

fn C.spokd_mtime_ns(st &C.stat) i64

// C.CC_SHA256_CTX is the CommonCrypto streaming state (opaque to V, its size comes from the C header).
@[typedef]
struct C.CC_SHA256_CTX {}

fn C.CC_SHA256_Init(c &C.CC_SHA256_CTX) int
fn C.CC_SHA256_Update(c &C.CC_SHA256_CTX, data voidptr, len u32) int
fn C.CC_SHA256_Final(md &u8, c &C.CC_SHA256_CTX) int

// files_piece_max is the largest piece sent or hashed at once; it keeps memory flat and fits in frame_max.
const files_piece_max = 1024 * 1024

// files_cache_name is the cache of sha values, one JSON file at the root of the listed folder.
const files_cache_name = '.spokd-sha.json'

// files_max_depth stops a folder tree that is deeper than any real one (a loop through links).
const files_max_depth = 40

pub struct FileRef {
pub:
	path string // relative to a root; a folder has an empty sha and size 0
	sha  string // lower case hex sha256 of the content
	size i64
	mode int // permission bits only (0o755)
}

// FilesCacheEntry is one line of the cache: the sha is valid while size and mtime stay the same.
struct FilesCacheEntry {
mut:
	size  i64
	mtime i64 // nanoseconds since the epoch
	sha   string
}

// files_mtime_ns returns the modification time of a file in nanoseconds, or an error.
fn files_mtime_ns(path string) !i64 {
	mut st := C.stat{}
	if unsafe { C.stat(&char(path.str), &st) } != 0 {
		return error('cannot stat ${path}')
	}
	return C.spokd_mtime_ns(&st)
}

// files_sha256 hashes a whole file by reading pieces of 1 MB (never the whole file in memory).
fn files_sha256(path string) !string {
	mut f := os.open(path)!
	defer { f.close() }
	mut ctx := C.CC_SHA256_CTX{}
	C.CC_SHA256_Init(&ctx)
	mut buf := []u8{len: files_piece_max}
	for {
		n := f.read(mut buf) or {
			if err is os.Eof {
				break
			}
			return error('cannot read ${path}: ${err.msg()}') // a read error is never the end of the file
		}
		if n <= 0 {
			return error('cannot read ${path}: empty read before the end')
		}
		C.CC_SHA256_Update(&ctx, buf.data, u32(n))
	}
	mut md := []u8{len: 32}
	C.CC_SHA256_Final(md.data, &ctx)
	return md.hex()
}

// files_bad_name says whether a relative path is unusable: empty, absolute, a '..' part, a NUL,
// a backslash, or the cache file. Folders named '..x' or 'x..' are fine.
fn files_bad_name(path string) bool {
	if path == '' || path[0] == `/` || path.contains('\0') || path.contains('\\') {
		return true
	}
	for part in path.split('/') {
		if part == '..' {
			return true
		}
	}
	return path.split('/').filter(it != '' && it != '.').last() == files_cache_name
}

// files_inside says whether `p` is `root` or below it (root and p both already resolved).
fn files_inside(root string, p string) bool {
	return p == root || p.starts_with(root.trim_right('/') + '/')
}

// files_safe returns the absolute path of `path` inside `root`, or an error: '..', an absolute path,
// or a symlink that leads out. The deepest existing part is resolved through the links, the rest is joined.
pub fn files_safe(root string, path string) !string {
	if files_bad_name(path) {
		return error('unsafe path: ${path}')
	}
	real_root := os.real_path(root)
	parts := path.split('/').filter(it != '' && it != '.')
	mut cur := real_root
	for i, part in parts {
		next := os.join_path(cur, part)
		if !os.exists(next) && !os.is_link(next) {
			// nothing exists from here: the remaining names are plain new names
			return os.join_path(cur, parts[i..].join('/'))
		}
		cur = os.real_path(next)
		if !files_inside(real_root, cur) {
			return error('path leaves its folder: ${path}')
		}
	}
	return cur
}

// files_load_cache reads the cache of `root`; a missing or broken file is an empty cache.
fn files_load_cache(root string) map[string]FilesCacheEntry {
	text := os.read_file(os.join_path(root, files_cache_name)) or { return {} }
	return json2.decode[map[string]FilesCacheEntry](text) or { map[string]FilesCacheEntry{} }
}

// files_save_cache writes the cache to a temporary file, then renames it over the old one. The temporary name holds the
// process and the thread, so two savers of one root never share it; the last rename wins, and a line lost that way is
// only a sha computed again.
fn files_save_cache(root string, m map[string]FilesCacheEntry) ! {
	final := os.join_path(root, files_cache_name)
	tmp := '${final}.tmp${os.getpid()}-${sync.thread_id()}'
	os.write_file(tmp, json2.encode(m))!
	os.rename(tmp, final) or {
		os.rm(tmp) or {}
		return err
	}
}

// files_forget drops the cache lines of files that no longer exist (they would grow the cache for ever
// and a new file at the same path must never find an old sha). Sets `changed` when it dropped any.
fn files_forget(root string, mut cache map[string]FilesCacheEntry, mut changed &bool) {
	for rel in cache.keys() {
		if !os.is_file(os.join_path(root, rel)) {
			cache.delete(rel)
			unsafe {
				*changed = true
			}
		}
	}
}

// files_ref_of builds the FileRef of one file; the sha comes from the cache when size and mtime are the same.
fn files_ref_of(abs string, rel string, mut cache map[string]FilesCacheEntry, mut changed &bool) !FileRef {
	st := os.stat(abs)!
	mt := files_mtime_ns(abs)!
	size := i64(st.size)
	mut sha := ''
	if e := cache[rel] {
		if e.size == size && e.mtime == mt {
			sha = e.sha
		}
	}
	if sha == '' {
		sha = files_sha256(abs)!
		cache[rel] = FilesCacheEntry{size, mt, sha}
		unsafe {
			*changed = true
		}
	}
	return FileRef{rel, sha, size, int(st.mode & 0o777)}
}

// files_walk adds the ref of `rel` and, for a folder, of everything below it. A link is followed only
// when its target is inside the root; `chain` holds the folders being walked, to stop loops.
fn files_walk(root string, real_root string, rel string, chain []string, mut out []FileRef, mut cache map[string]FilesCacheEntry, mut changed &bool) ! {
	abs := os.join_path(real_root, rel)
	target := os.real_path(abs)
	if !files_inside(real_root, target) || chain.len > files_max_depth {
		return
	}
	if os.is_dir(abs) {
		if target in chain {
			return
		}
		st := os.stat(abs)!
		if rel != '' {
			out << FileRef{rel, '', 0, int(st.mode & 0o777)}
		}
		mut names := os.ls(abs)!
		names.sort()
		mut next := chain.clone()
		next << target
		for n in names {
			if n.starts_with(files_cache_name) {
				continue
			}
			files_walk(root, real_root, if rel == '' { n } else { '${rel}/${n}' }, next, mut
				out, mut cache, mut changed)!
		}
	} else if os.is_file(abs) {
		out << files_ref_of(abs, rel, mut cache, mut changed)!
	}
}

// files_list returns the refs of the given paths (files and folders, a folder walked recursively; '.' is
// the whole root), folders included. A path that leaves the root is an error. Updates <root>/.spokd-sha.json.
pub fn files_list(root string, paths []string) ![]FileRef {
	real_root := os.real_path(root)
	mut cache := files_load_cache(real_root)
	mut changed := false
	mut out := []FileRef{}
	for p in paths {
		clean := p.split('/').filter(it != '' && it != '.').join('/')
		if clean != '' || p != '.' {
			files_safe(root, p)!
		}
		if !os.exists(os.join_path(real_root, clean)) {
			return error('missing: ${p}')
		}
		files_walk(root, real_root, clean, []string{}, mut out, mut cache, mut changed)!
	}
	files_forget(real_root, mut cache, mut changed)
	if changed {
		files_save_cache(real_root, cache)!
	}
	return out
}

// files_missing returns the refs of `want` that are absent in `root` or whose content differs.
pub fn files_missing(root string, want []FileRef) []FileRef {
	real_root := os.real_path(root)
	mut cache := files_load_cache(real_root)
	mut changed := false
	mut out := []FileRef{}
	for w in want {
		abs := files_safe(root, w.path) or {
			out << w
			continue
		}
		if w.sha == '' {
			if !os.is_dir(abs) {
				out << w
			}
			continue
		}
		have := files_ref_of(abs, w.path, mut cache, mut changed) or {
			out << w
			continue
		}
		if have.sha != w.sha || have.size != w.size {
			out << w
		}
	}
	files_forget(real_root, mut cache, mut changed)
	if changed {
		files_save_cache(real_root, cache) or {}
	}
	return out
}

// files_piece reads at most `max` bytes (and never more than 1 MB) of a file from `offset`; an empty
// result means the end of the file.
pub fn files_piece(root string, path string, offset i64, max int) ![]u8 {
	if offset < 0 || max <= 0 {
		return error('bad offset or size')
	}
	abs := files_safe(root, path)!
	if !os.is_file(abs) {
		return error('not a file: ${path}')
	}
	mut f := os.open(abs)!
	defer { f.close() }
	size := i64(os.file_size(abs))
	if offset >= size {
		return []u8{}
	}
	n := int(if i64(if max < files_piece_max { max } else { files_piece_max }) < size - offset {
		i64(if max < files_piece_max { max } else { files_piece_max })
	} else {
		size - offset
	})
	return f.read_bytes_at(n, u64(offset))
}

// files_receive writes one piece of file `f` under `tmp`. Pieces come in order: offset 0 starts the file
// (a folder ref only creates the folder), any other offset must equal the bytes already there.
pub fn files_receive(tmp string, f FileRef, offset i64, data []u8) ! {
	abs := files_safe(tmp, f.path)!
	if offset < 0 || offset + data.len > f.size {
		return error('piece outside the file: ${f.path}')
	}
	if f.sha == '' {
		os.mkdir_all(abs)!
		return
	}
	os.mkdir_all(os.dir(abs))!
	// the parent may have been created through a link: check again
	files_safe(tmp, f.path)!
	if offset == 0 {
		os.write_file_array(abs, data)!
		return
	}
	if !os.is_file(abs) || i64(os.file_size(abs)) != offset {
		return error('piece out of order: ${f.path} at ${offset}')
	}
	mut out := os.open_append(abs)!
	defer { out.close() }
	out.write(data)!
}

// files_sha_ok says whether a sha is 64 lower case hex digits.
fn files_sha_ok(sha string) bool {
	if sha.len != 64 {
		return false
	}
	for c in sha {
		if !((c >= `0` && c <= `9`) || (c >= `a` && c <= `f`)) {
			return false
		}
	}
	return true
}

// files_check_one verifies one ref against the received copy under `tmp`: safe paths on both sides,
// the file there, its size and sha right, and nothing of another kind in the way at the destination.
fn files_check_one(tmp string, root string, r FileRef) ! {
	dest := files_safe(root, r.path)!
	if r.sha == '' {
		if os.exists(dest) && !os.is_dir(dest) {
			return error('not a folder: ${r.path}')
		}
		return
	}
	if !files_sha_ok(r.sha) {
		return error('bad sha: ${r.path}')
	}
	src := files_safe(tmp, r.path)!
	if !os.is_file(src) || i64(os.file_size(src)) != r.size {
		return error('incomplete: ${r.path}')
	}
	if os.is_dir(dest) {
		return error('a folder is in the way: ${r.path}')
	}
	if files_sha256(src)! != r.sha {
		return error('wrong content: ${r.path}')
	}
}

// files_install moves the received files of `tmp` into `root`. It checks every ref first and changes
// nothing if one is wrong; then it creates folders, sets the mode and renames file by file (same disk).
pub fn files_install(tmp string, root string, refs []FileRef) ! {
	for r in refs {
		files_check_one(tmp, root, r)!
	}
	for r in refs {
		dest := files_safe(root, r.path)!
		if r.sha == '' {
			os.mkdir_all(dest)!
			continue
		}
		os.mkdir_all(os.dir(dest))!
		// the parents may have been made through a link: check again before the rename
		dest2 := files_safe(root, r.path)!
		src := files_safe(tmp, r.path)!
		os.chmod(src, r.mode & 0o777)!
		os.rename(src, dest2)!
	}
}
