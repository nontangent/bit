///| JS host registry bridge for exported `src/lib` operations.

///|
priv struct LibJsHostFs {
  host_id : Int32
}

///|
fn LibJsHostFs::new(host_id : Int32) -> LibJsHostFs {
  { host_id, }
}

///|
fn js_make_host_fs(host_id : Int32) -> LibJsHostFs {
  js_set_host_worktree_probe(host_id)
  LibJsHostFs::new(host_id)
}

///|
/// Worktree stat for the JS backend comes from the host (`host.stat(path)`).
/// Without it `status` cannot tell unchanged files apart and `add` writes
/// mtime 0 into the index, so every status re-reads and re-hashes every file.
fn js_host_entry_meta(host_id : Int32, path : String) -> @bitio.WorktreeEntryMeta? {
  match lib_js_host_stat(host_id, path) {
    None => None
    Some(v) =>
      Some(
        @bitio.WorktreeEntryMeta::new(
          @bitio.WorktreeKindMeta::regular(),
          v[0],
          Some(v[1]),
          Some(v[2]),
          Some(v[3]),
        ),
      )
  }
}

///|
/// mtime of the index file itself. A worktree file whose mtime is not older
/// than this may have changed within the same tick the index was written
/// ("racily clean"), so its stat cannot be trusted.
fn js_index_stamp(fs : LibJsHostFs, git_dir : String) -> (Int, Int) {
  match lib_js_host_stat(fs.host_id, join_path(git_dir, "index")) {
    Some(v) => (v[2], v[3])
    None => (0, 0)
  }
}

///|
/// True when the worktree file's mode, size and mtime equal the index entry
/// and the entry is not racily clean, so its content need not be re-hashed.
fn js_stat_unchanged(
  host_id : Int32,
  abs_path : String,
  entry : IndexEntry,
  index_stamp : (Int, Int),
) -> Bool {
  if entry.mtime_sec == 0 && entry.mtime_nsec == 0 {
    return false
  }
  match js_host_entry_meta(host_id, abs_path) {
    Some(
      { mode, size: Some(size), mtime_sec: Some(sec), mtime_nsec: Some(nsec), .. }
    ) => {
      let (stamp_sec, stamp_nsec) = index_stamp
      let racy = sec > stamp_sec || (sec == stamp_sec && nsec >= stamp_nsec)
      !racy &&
      mode == entry.mode &&
      size == entry.size &&
      sec == entry.mtime_sec &&
      nsec == entry.mtime_nsec
    }
    _ => false
  }
}

///|
/// Host whose stat/readdir the process-wide worktree probe currently uses.
let js_probe_host : Ref[Int32?] = { val: None }

///|
/// Uninstall the probe of a destroyed host, so later file system operations
/// do not call into a host that no longer exists.
fn js_clear_host_worktree_probe(host_id : Int32) -> Unit {
  if js_probe_host.val == Some(host_id) {
    js_probe_host.val = None
    @bitio.set_worktree_probe(@bitio.WorktreeProbeProvider::none())
  }
}

///|
fn js_set_host_worktree_probe(host_id : Int32) -> Unit {
  js_probe_host.val = Some(host_id)
  let sync_meta : (&@bit.RepoFileSystem, String) -> @bitio.WorktreeEntryMeta? = fn(
    _fs,
    abs_path,
  ) {
    js_host_entry_meta(host_id, abs_path)
  }
  @bitio.set_worktree_probe(
    @bitio.WorktreeProbeProvider::new(
      fn(
        _fs : &@bit.RepoFileSystem,
        abs_path : String,
      ) -> @bitio.WorktreeEntryMeta? noraise {
        js_host_entry_meta(host_id, abs_path)
      },
      fn(_path : String) { None },
      entry_meta_sync=sync_meta,
      readdir_typed=fn(path) { js_host_readdir_typed(host_id, path) },
    ),
  )
}

///|
/// Directory listing with d_type (4 = dir, 8 = file, 10 = symlink) from the
/// host, so the worktree walk does not stat every entry to learn its kind.
fn js_host_readdir_typed(host_id : Int32, path : String) -> Array[(String, Int)]? {
  match lib_js_host_readdir_typed(host_id, path) {
    None => None
    Some(rows) =>
      Some(
        Array::makei(rows.length(), fn(i) {
          let row = rows[i]
          let sep = row.find(":").unwrap()
          let kind = @string.parse_int(row[:sep]) catch { _ => 0 }
          (row[sep + 1:].to_owned(), kind)
        }),
      )
  }
}

///|
extern "js" fn lib_js_host_readdir_typed(
  host_id : Int32,
  path : String,
) -> FixedArray[String]? =
  #| (hostId, path) => {
  #|   const state = globalThis.__bitGitJsState ??= { nextHostId: 1, hosts: new Map() };
  #|   const host = state.hosts.get(hostId);
  #|   if (!host) throw new Error(`bit-git js host ${hostId} not found`);
  #|   if (typeof host.readdirTyped !== 'function') {
  #|     throw new Error('bit-git js host.readdirTyped(path) is required (returns [[name, d_type], ...] or null)');
  #|   }
  #|   const rows = host.readdirTyped(path);
  #|   if (rows == null) return undefined;
  #|   return Array.from(rows, ([name, kind]) => `${Number(kind)}:${name}`);
  #| }

///|
extern "js" fn lib_js_host_stat(host_id : Int32, path : String) -> FixedArray[Int32]? =
  #| (hostId, path) => {
  #|   const state = globalThis.__bitGitJsState ??= { nextHostId: 1, hosts: new Map() };
  #|   const host = state.hosts.get(hostId);
  #|   if (!host) throw new Error(`bit-git js host ${hostId} not found`);
  #|   if (typeof host.stat !== 'function') {
  #|     throw new Error('bit-git js host.stat(path) is required (returns [mode, size, seconds, nanoseconds] or null)');
  #|   }
  #|   const value = host.stat(path);
  #|   if (value == null) return undefined;
  #|   const out = Array.isArray(value) && value.length === 4 ? value.map(Number) : null;
  #|   if (!out || !out.every(Number.isInteger)) {
  #|     throw new Error(`bit-git js host.stat(path) must return [mode, size, seconds, nanoseconds] or null: ${path}`);
  #|   }
  #|   return out;
  #| }

///|
fn js_host_error_message() -> String {
  lib_js_host_last_error()
}

///|
fn js_unwrap_host_write(result : String?) -> Result[Unit, String] {
  match result {
    Some(error) => Err(error)
    None => Ok(())
  }
}

///|
extern "js" fn lib_js_host_last_error() -> String =
  #| () => globalThis.__bitGitJsLastError ?? ""

///|
extern "js" fn lib_js_host_write_file(
  host_id : Int32,
  path : String,
  content : Bytes,
) -> String? =
  #| (hostId, path, content) => {
  #|   const state = globalThis.__bitGitJsState ??= { nextHostId: 1, hosts: new Map() };
  #|   const host = state.hosts.get(hostId);
  #|   if (!host) {
  #|     return `bit-git js host ${hostId} not found`;
  #|   }
  #|   if (typeof host.writeFile !== 'function') {
  #|     return 'bit-git js host.writeFile(path, bytes) is required';
  #|   }
  #|   try {
  #|     host.writeFile(path, ArrayBuffer.isView(content)
  #|       ? content
  #|       : Uint8Array.from(content ?? []));
  #|     return undefined;
  #|   } catch (error) {
  #|     return String(error?.message ?? error);
  #|   }
  #| }

///|
extern "js" fn lib_js_host_write_string(
  host_id : Int32,
  path : String,
  content : String,
) -> String? =
  #| (hostId, path, content) => {
  #|   const state = globalThis.__bitGitJsState ??= { nextHostId: 1, hosts: new Map() };
  #|   const host = state.hosts.get(hostId);
  #|   if (!host) {
  #|     return `bit-git js host ${hostId} not found`;
  #|   }
  #|   if (typeof host.writeString !== 'function') {
  #|     return 'bit-git js host.writeString(path, content) is required';
  #|   }
  #|   try {
  #|     host.writeString(path, content);
  #|     return undefined;
  #|   } catch (error) {
  #|     return String(error?.message ?? error);
  #|   }
  #| }

///|
extern "js" fn lib_js_host_mkdir_p(host_id : Int32, path : String) -> String? =
  #| (hostId, path) => {
  #|   const state = globalThis.__bitGitJsState ??= { nextHostId: 1, hosts: new Map() };
  #|   const host = state.hosts.get(hostId);
  #|   if (!host) {
  #|     return `bit-git js host ${hostId} not found`;
  #|   }
  #|   if (typeof host.mkdirP !== 'function') {
  #|     return 'bit-git js host.mkdirP(path) is required';
  #|   }
  #|   try {
  #|     host.mkdirP(path);
  #|     return undefined;
  #|   } catch (error) {
  #|     return String(error?.message ?? error);
  #|   }
  #| }

///|
extern "js" fn lib_js_host_remove_file(
  host_id : Int32,
  path : String,
) -> String? =
  #| (hostId, path) => {
  #|   const state = globalThis.__bitGitJsState ??= { nextHostId: 1, hosts: new Map() };
  #|   const host = state.hosts.get(hostId);
  #|   if (!host) {
  #|     return `bit-git js host ${hostId} not found`;
  #|   }
  #|   if (typeof host.removeFile !== 'function') {
  #|     return 'bit-git js host.removeFile(path) is required';
  #|   }
  #|   try {
  #|     host.removeFile(path);
  #|     return undefined;
  #|   } catch (error) {
  #|     return String(error?.message ?? error);
  #|   }
  #| }

///|
extern "js" fn lib_js_host_remove_dir(
  host_id : Int32,
  path : String,
) -> String? =
  #| (hostId, path) => {
  #|   const state = globalThis.__bitGitJsState ??= { nextHostId: 1, hosts: new Map() };
  #|   const host = state.hosts.get(hostId);
  #|   if (!host) {
  #|     return `bit-git js host ${hostId} not found`;
  #|   }
  #|   if (typeof host.removeDir !== 'function') {
  #|     return 'bit-git js host.removeDir(path) is required';
  #|   }
  #|   try {
  #|     host.removeDir(path);
  #|     return undefined;
  #|   } catch (error) {
  #|     return String(error?.message ?? error);
  #|   }
  #| }

///|
extern "js" fn lib_js_host_read_file(
  host_id : Int32,
  path : String,
) -> Bytes? =
  #| (hostId, path) => {
  #|   const state = globalThis.__bitGitJsState ??= { nextHostId: 1, hosts: new Map() };
  #|   const host = state.hosts.get(hostId);
  #|   if (!host) {
  #|     globalThis.__bitGitJsLastError = `bit-git js host ${hostId} not found`;
  #|     return undefined;
  #|   }
  #|   if (typeof host.readFile !== 'function') {
  #|     globalThis.__bitGitJsLastError = 'bit-git js host.readFile(path) is required';
  #|     return undefined;
  #|   }
  #|   try {
  #|     const value = host.readFile(path);
  #|     if (value instanceof Uint8Array) {
  #|       return value;
  #|     }
  #|     if (value instanceof ArrayBuffer) {
  #|       return new Uint8Array(value);
  #|     }
  #|     if (Array.isArray(value)) {
  #|       return Uint8Array.from(value, (item) => Number(item) & 0xff);
  #|     }
  #|     if (typeof value === 'string') {
  #|       return new TextEncoder().encode(value);
  #|     }
  #|     globalThis.__bitGitJsLastError = 'bit-git js host.readFile must return Uint8Array, ArrayBuffer, Array<number>, or string';
  #|     return undefined;
  #|   } catch (error) {
  #|     globalThis.__bitGitJsLastError = String(error?.message ?? error);
  #|     return undefined;
  #|   }
  #| }

///|
extern "js" fn lib_js_host_readdir(
  host_id : Int32,
  path : String,
) -> FixedArray[String]? =
  #| (hostId, path) => {
  #|   const state = globalThis.__bitGitJsState ??= { nextHostId: 1, hosts: new Map() };
  #|   const host = state.hosts.get(hostId);
  #|   if (!host) {
  #|     globalThis.__bitGitJsLastError = `bit-git js host ${hostId} not found`;
  #|     return undefined;
  #|   }
  #|   if (typeof host.readdir !== 'function') {
  #|     globalThis.__bitGitJsLastError = 'bit-git js host.readdir(path) is required';
  #|     return undefined;
  #|   }
  #|   try {
  #|     return Array.from(host.readdir(path) ?? [], (item) => String(item));
  #|   } catch (error) {
  #|     globalThis.__bitGitJsLastError = String(error?.message ?? error);
  #|     return undefined;
  #|   }
  #| }

///|
extern "js" fn lib_js_host_is_dir(host_id : Int32, path : String) -> Bool =
  #| (hostId, path) => {
  #|   const state = globalThis.__bitGitJsState ??= { nextHostId: 1, hosts: new Map() };
  #|   const host = state.hosts.get(hostId);
  #|   if (!host || typeof host.isDir !== 'function') {
  #|     return false;
  #|   }
  #|   try {
  #|     return !!host.isDir(path);
  #|   } catch (_error) {
  #|     return false;
  #|   }
  #| }

///|
extern "js" fn lib_js_host_is_file(host_id : Int32, path : String) -> Bool =
  #| (hostId, path) => {
  #|   const state = globalThis.__bitGitJsState ??= { nextHostId: 1, hosts: new Map() };
  #|   const host = state.hosts.get(hostId);
  #|   if (!host || typeof host.isFile !== 'function') {
  #|     return false;
  #|   }
  #|   try {
  #|     return !!host.isFile(path);
  #|   } catch (_error) {
  #|     return false;
  #|   }
  #| }

///|
extern "js" fn lib_js_host_mtime(
  host_id : Int32,
  path : String,
) -> FixedArray[Int32]? =
  #| (hostId, path) => {
  #|   const state = globalThis.__bitGitJsState ??= { nextHostId: 1, hosts: new Map() };
  #|   const host = state.hosts.get(hostId);
  #|   if (!host) {
  #|     globalThis.__bitGitJsLastError = `bit-git js host ${hostId} not found`;
  #|     return undefined;
  #|   }
  #|   if (typeof host.mtime !== 'function') {
  #|     globalThis.__bitGitJsLastError = 'bit-git js host.mtime(path) is required';
  #|     return undefined;
  #|   }
  #|   try {
  #|     const value = host.mtime(path);
  #|     if (!Array.isArray(value) || value.length !== 2) {
  #|       globalThis.__bitGitJsLastError = 'bit-git js host.mtime(path) must return [seconds, nanoseconds]';
  #|       return undefined;
  #|     }
  #|     const seconds = Number(value[0]);
  #|     const nanoseconds = Number(value[1]);
  #|     if (!Number.isInteger(seconds) || !Number.isInteger(nanoseconds)) {
  #|       globalThis.__bitGitJsLastError = 'bit-git js host.mtime(path) must return integer seconds and nanoseconds';
  #|       return undefined;
  #|     }
  #|     return [seconds, nanoseconds];
  #|   } catch (error) {
  #|     globalThis.__bitGitJsLastError = String(error?.message ?? error);
  #|     return undefined;
  #|   }
  #| }

///|
extern "js" fn lib_js_create_memory_host() -> Int32 =
  #| () => {
  #|   const state = globalThis.__bitGitJsState ??= { nextHostId: 1, hosts: new Map() };
  #|   const encoder = new TextEncoder();
  #|   const decoder = new TextDecoder();
  #|   const normalizePath = (path) => {
  #|     if (path === '' || path == null) return '/';
  #|     let normalized = String(path).replace(/\/+/g, '/');
  #|     if (!normalized.startsWith('/')) normalized = `/${normalized}`;
  #|     if (normalized.length > 1 && normalized.endsWith('/')) {
  #|       normalized = normalized.slice(0, -1);
  #|     }
  #|     return normalized;
  #|   };
  #|   const parentDir = (path) => {
  #|     const normalized = normalizePath(path);
  #|     if (normalized === '/') return '/';
  #|     const index = normalized.lastIndexOf('/');
  #|     return index <= 0 ? '/' : normalized.slice(0, index);
  #|   };
  #|   const baseName = (path) => {
  #|     const normalized = normalizePath(path);
  #|     if (normalized === '/') return '/';
  #|     const index = normalized.lastIndexOf('/');
  #|     return index < 0 ? normalized : normalized.slice(index + 1);
  #|   };
  #|   const ensureDirs = (dirs, path) => {
  #|     const normalized = normalizePath(path);
  #|     if (normalized === '/') {
  #|       dirs.add('/');
  #|       return;
  #|     }
  #|     const parts = normalized.split('/').filter(Boolean);
  #|     let current = '';
  #|     for (const part of parts) {
  #|       current += `/${part}`;
  #|       dirs.add(current);
  #|     }
  #|   };
  #|   const createHost = () => {
  #|     const files = new Map();
  #|     const mtimes = new Map();
  #|     const dirs = new Set(['/']);
  #|     return {
  #|       mkdirP(path) {
  #|         ensureDirs(dirs, path);
  #|       },
  #|       writeFile(path, content) {
  #|         const normalized = normalizePath(path);
  #|         ensureDirs(dirs, parentDir(normalized));
  #|         files.set(normalized, Uint8Array.from(content));
  #|         const now = Date.now();
  #|         mtimes.set(normalized, [
  #|           Math.floor(now / 1000),
  #|           (now % 1000) * 1_000_000,
  #|         ]);
  #|       },
  #|       writeString(path, content) {
  #|         this.writeFile(path, encoder.encode(String(content)));
  #|       },
  #|       removeFile(path) {
  #|         const normalized = normalizePath(path);
  #|         if (!files.delete(normalized)) {
  #|           throw new Error(`File not found: ${normalized}`);
  #|         }
  #|         mtimes.delete(normalized);
  #|       },
  #|       removeDir(path) {
  #|         const normalized = normalizePath(path);
  #|         if (!dirs.has(normalized)) {
  #|           throw new Error(`Directory not found: ${normalized}`);
  #|         }
  #|         for (const filePath of files.keys()) {
  #|           if (parentDir(filePath) === normalized) {
  #|             throw new Error(`Directory not empty: ${normalized}`);
  #|           }
  #|         }
  #|         for (const dirPath of dirs.values()) {
  #|           if (dirPath !== normalized && parentDir(dirPath) === normalized) {
  #|             throw new Error(`Directory not empty: ${normalized}`);
  #|           }
  #|         }
  #|         dirs.delete(normalized);
  #|       },
  #|       readFile(path) {
  #|         const normalized = normalizePath(path);
  #|         const value = files.get(normalized);
  #|         if (!value) {
  #|           throw new Error(`File not found: ${normalized}`);
  #|         }
  #|         return Uint8Array.from(value);
  #|       },
  #|       readdir(path) {
  #|         const normalized = normalizePath(path);
  #|         if (!dirs.has(normalized)) {
  #|           throw new Error(`Directory not found: ${normalized}`);
  #|         }
  #|         const entries = new Set();
  #|         for (const filePath of files.keys()) {
  #|           if (parentDir(filePath) === normalized) {
  #|             entries.add(baseName(filePath));
  #|           }
  #|         }
  #|         for (const dirPath of dirs.values()) {
  #|           if (dirPath !== normalized && parentDir(dirPath) === normalized) {
  #|             entries.add(baseName(dirPath));
  #|           }
  #|         }
  #|         return Array.from(entries).sort();
  #|       },
  #|       isDir(path) {
  #|         return dirs.has(normalizePath(path));
  #|       },
  #|       isFile(path) {
  #|         return files.has(normalizePath(path));
  #|       },
  #|       stat(path) {
  #|         const normalized = normalizePath(path);
  #|         const content = files.get(normalized);
  #|         if (!content) return null;
  #|         const [seconds, nanoseconds] = mtimes.get(normalized);
  #|         return [0o100644, content.length, seconds, nanoseconds];
  #|       },
  #|       readdirTyped(path) {
  #|         const normalized = normalizePath(path);
  #|         if (!dirs.has(normalized)) return null;
  #|         return this.readdir(normalized).map((name) => {
  #|           const child = normalized === '/' ? `/${name}` : `${normalized}/${name}`;
  #|           return [name, dirs.has(child) ? 4 : 8];
  #|         });
  #|       },
  #|       mtime(path) {
  #|         const normalized = normalizePath(path);
  #|         const value = mtimes.get(normalized);
  #|         if (!value) {
  #|           throw new Error(`File not found: ${normalized}`);
  #|         }
  #|         return value;
  #|       },
  #|       readString(path) {
  #|         return decoder.decode(this.readFile(path));
  #|       },
  #|     };
  #|   };
  #|   const hostId = state.nextHostId++;
  #|   state.hosts.set(hostId, createHost());
  #|   return hostId;
  #| }

///|
extern "js" fn lib_js_destroy_host(host_id : Int32) -> Unit =
  #| (hostId) => {
  #|   const state = globalThis.__bitGitJsState ??= { nextHostId: 1, hosts: new Map() };
  #|   state.hosts.delete(hostId);
  #| }

///|
#export_name("createMemoryHost")
pub fn js_create_memory_host() -> Int32 {
  lib_js_create_memory_host()
}

///|
#export_name("destroyHost")
pub fn js_destroy_host(host_id : Int32) -> Unit {
  js_clear_host_worktree_probe(host_id)
  lib_js_destroy_host(host_id)
}

///|
#export_name("hostWriteString")
pub fn js_host_write_string(
  host_id : Int32,
  path : String,
  content : String,
) -> Result[Unit, String] {
  js_unwrap_host_write(lib_js_host_write_string(host_id, path, content))
}

///|
#export_name("hostReadString")
pub fn js_host_read_string(
  host_id : Int32,
  path : String,
) -> Result[String, String] {
  match lib_js_host_read_file(host_id, path) {
    Some(content) => Ok(@utf8.decode_lossy(content[:]))
    None => Err(js_host_error_message())
  }
}

///|
impl @bit.FileSystem for LibJsHostFs with fn mkdir_p(self, path) {
  match lib_js_host_mkdir_p(self.host_id, path) {
    Some(error) => raise @bit.GitError::IoError(error)
    None => ()
  }
}

///|
impl @bit.FileSystem for LibJsHostFs with fn write_file(self, path, content) {
  match lib_js_host_write_file(self.host_id, path, content) {
    Some(error) => raise @bit.GitError::IoError(error)
    None => ()
  }
}

///|
impl @bit.FileSystem for LibJsHostFs with fn write_string(self, path, content) {
  match lib_js_host_write_string(self.host_id, path, content) {
    Some(error) => raise @bit.GitError::IoError(error)
    None => ()
  }
}

///|
impl @bit.FileSystem for LibJsHostFs with fn remove_file(self, path) {
  match lib_js_host_remove_file(self.host_id, path) {
    Some(error) => raise @bit.GitError::IoError(error)
    None => ()
  }
}

///|
impl @bit.FileSystem for LibJsHostFs with fn remove_dir(self, path) {
  match lib_js_host_remove_dir(self.host_id, path) {
    Some(error) => raise @bit.GitError::IoError(error)
    None => ()
  }
}

///|
impl @bit.RepoFileSystem for LibJsHostFs with fn read_file(self, path) {
  match lib_js_host_read_file(self.host_id, path) {
    Some(content) => content
    None => raise @bit.GitError::IoError(js_host_error_message())
  }
}

///|
impl @bit.RepoFileSystem for LibJsHostFs with fn readdir(self, path) {
  match lib_js_host_readdir(self.host_id, path) {
    Some(entries) => Array::from_fixed_array(entries)
    None => raise @bit.GitError::IoError(js_host_error_message())
  }
}

///|
impl @bit.RepoFileSystem for LibJsHostFs with fn is_dir(self, path) {
  lib_js_host_is_dir(self.host_id, path)
}

///|
impl @bit.RepoFileSystem for LibJsHostFs with fn is_file(self, path) {
  lib_js_host_is_file(self.host_id, path)
}

///|
impl @bit.RepoFileSystem for LibJsHostFs with fn mtime(self, path) {
  match lib_js_host_mtime(self.host_id, path) {
    Some(value) => (value[0], value[1])
    None => raise @bit.GitError::IoError(js_host_error_message())
  }
}
