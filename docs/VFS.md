# VFS promises

What the read-only virtual filesystem that `runtime/vfs.c` and `platform/windows/vfs.c`
put in front of a packed archive guarantees. Gaps that remain, and where they are
covered, are listed at the end.

## What is wrapped

| Layer | POSIX entry points (Linux and macOS) |
|---|---|
| Files | `open`, `openat`, `close`, `stat`, `statx`, `lstat`, `fstatat`, `access`, `faccessat`, `eaccess`, `fopen`, `realpath`, `readlink`, `chdir`, `fchdir`, `getcwd`, `truncate`, `utimensat`, `fchmod`, `fchown`, `futimens` |
| Descriptors | `read`, `pread`, `readv`, `lseek`, `mmap`, `dup`, `dup2`, `dup3`, `fcntl`, `fdopen`, `sendfile`, `copy_file_range` (Linux), `fcopyfile` (macOS), `execve`, `execv`, `posix_spawn`, `posix_spawnp` |
| Directories | `opendir`, `fdopendir`, `readdir`, `readdir_r`, `telldir`, `seekdir`, `rewinddir`, `closedir`, `dirfd` |
| Metadata bits | `getattrlist`, `fgetattrlist` (macOS) |
| Modification | `mkdir`, `mkdirat`, `mkfifo`, `rmdir`, `unlink`, `unlinkat`, `rename`, `renameat`, `link`, `linkat`, `symlink`, `symlinkat`, `chmod`, `fchmodat`, `chown`, `lchown`, `fchownat` |

On Windows the same surface is covered through kernel32 imports (`CreateFileW`, `CloseHandle`, `GetFileAttributesExW`, `FindFirstFileW`, …) instead of through POSIX; the CRT on top of those imports is where `telldir`, `seekdir` and `readdir_r` live, and the virtual directory they drive is a `FindFirstFileW` handle, so they keep working.

## Promises

- Every packed path appears under `/__koh__/` (`C:\__koh__\` on Windows), read-only.
- An opened packed file differs from a real file only where the operating system cannot tell:
  - an `open` of a packed file reads from memory, without a temp file. The descriptor is a placeholder, a
    directory opened read-only, and `read`, `pread`, `readv`, `lseek` and `fstat` answer for it. A private
    `mmap` is an anonymous copy. Anything the kernel itself must read through it (a dup, a lock, `sendfile`,
    a child inheriting it across `exec`) first makes it a real file in the same descriptor: an unlinked,
    sealed memfd on Linux, an unlinked temp file on macOS,
  - `fopen`, whose reads the C library makes itself, gets the real file from the start,
  - on Windows, `CreateFileW` and `_wopen` of a packed file read from memory too. The handle is a placeholder, the
    executable opened with `FILE_READ_ATTRIBUTES` only, so an unwrapped `ReadFile` fails with access denied.
    `ReadFile` (with or without an `OVERLAPPED` offset), `SetFilePointer(Ex)`, `GetFileSize(Ex)`, the lock calls,
    `DuplicateHandle`, the CRT's `_read`, `_lseeki64`, `_close`, `fstat64`, `eof`, `dup` and `dup2` answer for it.
    `_wfopen` and `CreateFileMapping` still extract a temp file, as do opens with `KOH_EXTRACT=1`,
  - device and inode come from the placeholder or the backing file, not the original,
  - modification times come from the binary, for every virtual entry.
- Directories behave as a normal read-only directory: `telldir`, `seekdir`, `rewinddir`,
  `readdir_r` report positions over the name list exactly as `readdir` does, and seeking
  past the end is ignored rather than erroring.
- A read attempt on a directory, or any write attempt, returns `EROFS` (`EACCES` on
  Windows) rather than corrupting anything.
- Packaged paths never collide with real ones: something already existing at `/__koh__`
  in the real filesystem gives way to the packed one, because lookups check the pack first.
  The surrounding, packed or not, resolves normally.

## Windows extraction cache

Only what still extracts (`_wfopen`, a mapping, or every open with `KOH_EXTRACT=1`) uses this. Each such open
writes a temp file that goes when it closes, except that the 16 most
recently written are held open, so opening one again reopens that file rather than writing it again. `KOH_CACHE=<dir>` writes
each file once instead, into `<dir>\koh-<crc>-<size>\`, named by the checksum and size the packer stored, so a
new pack never reads an old one's files. A file is written under a temp name and renamed into place, so another
process reading the cache sees all of it or none. It's opt in, as it leaves the packed code on disk; delete the
directory to clear it. `test/windows.sh` runs the vfs app through it twice with `KOH_EXTRACT=1` and prints both
times, and runs it once from memory and once extracting, against the same expected output.

## Intentionally not covered

- `preadv`, `io_uring` and other reads that bypass the wrapped calls see the placeholder, a directory,
  and fail with `EISDIR`. So does reopening `/proc/self/fd/N` of one, which opens `/`.
- A shared, writable `mmap` of a packed file is refused with `EACCES`, as for any read-only descriptor.
- `getdents`/`getdents64` are not wrapped directly; glibc (musl, the MSYS CRT) reaches a
  virtual directory through the wrapped `opendir`/`readdir` pair.
- `scandir`, `alphasort` and `glob` are library helpers that call the same wrapped
  functions above.
- `inotify`, `fanotify` and `kqueue` never fire for virtual files.
- Memory of the wrapped directory list is freed on `closedir`; a retained `struct dirent`
  past that point becomes a dangling pointer, as it would for a real directory.
- On Windows, no `telldir`/`seekdir`/`readdir_r` wrapper exists at the kernel32 level
  because the CRT provides them.
- On Windows, a memory handle a child process inherits is the bare placeholder there, so its reads fail. The
  CRT's own `_fstat64`, `_filelength` and `_tell`, called directly rather than through `fstat64`, see the
  executable's size.

## What is still missing

- Fuzzing proper. `test/apps/vfs` compares the pack with a real copy of its tree over a fixed seed's paths
  (`KOH_VFS_SEED` picks another), but asks only what Ruby asks, not the system calls directly.
- The POSIX table above predates the wraps added in the 2026-11-13 fixes: `execve`, `posix_spawn`,
  `freopen`, `creat`, `statfs`, `pathconf` and `utimes` (refused or redirected like the rest).
  On Windows they are `DeleteFileW`, `RemoveDirectoryW`, `SetFileAttributesW`, `MoveFileExW`/`MoveFileW`,
  `CreateHardLinkW`, `CreateSymbolicLinkW`, `CopyFileW`/`CopyFile2` and `LoadLibraryW`/`ExW`.
  Windows lookups ignore case and `FindFirstFileW` takes wildcards.
- `scandir`/`glob` only reach the wrapped functions on musl. macOS gets them through its own `scandir`
  wrapper plus a guard on the libSystem walkers.
