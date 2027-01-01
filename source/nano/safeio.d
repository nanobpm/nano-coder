/// @safe access to the process's standard streams and other small escapes
/// from Phobos/POSIX calls that are not marked @safe. Each one is `@trusted`
/// on its own, with the reason it is memory safe next to it, so the rest of
/// the code base can be `@safe:` throughout (enforced by
/// `safer-d-check`).
module nano.safeio;

@safe:

import std.stdio : File;

/// druntime GC options, read once before `main`. The GC returns memory to
/// the OS only a whole pool at a time (`GC.minimize`), and by default pools
/// grow to 64 MB. After a resume parses a long session log, the survivors are
/// spread over those large pools, so almost none of the freed heap goes back
/// (a 59 MB log kept ~330 MB resident with 38 MB live). Small fixed-size pools
/// let far more of them empty out and be released: 336 -> 237 MB there.
/// `heapSizeFactor` (default 2) is how far the heap may outgrow the live
/// set before a collection: a resume's replay decodes thousands of folded
/// messages of short-lived garbage, and at 2 the heap doubled into pools the
/// few survivors then pinned. Resuming an 82 MB log settled at 139 MB at the
/// default, 91 MB at 1.25 (1.1: 82 MB, for ~8% more CPU on the resume).
extern (C) __gshared string[] rt_options = ["gcopt=maxPoolSize:4 incPoolSize:0 initReserve:0 heapSizeFactor:1.25"];

/// `std.stdio.stdout`. Phobos marks it @system only because the `File` is a
/// `__gshared` global; every `File` operation locks the stream itself.
@property ref File stdOut() @trusted
{
    import std.stdio : stdout;
    return stdout;
}

/// `std.stdio.stderr`; see `stdOut`.
@property ref File stdErr() @trusted
{
    import std.stdio : stderr;
    return stderr;
}

/// `std.file.read` as bytes. The `void[]` it returns is freshly allocated
/// and untyped, so viewing it as `ubyte[]` aliases nothing else.
ubyte[] readBytes(string path) @trusted
{
    import std.file : read;
    return cast(ubyte[]) read(path);
}

/// A file's bytes, reading at most `cap + 1`; null when it holds more than
/// `cap` (checked while reading, so a growing file can't slip past).
ubyte[] readCapped(string path, ulong cap) @safe
{
    import std.stdio : File;
    return readCapped(File(path, "rb"), cap);
}

/// `readCapped` of the open file `f`, from where it stands.
ubyte[] readCapped(imported!"std.stdio".File f, ulong cap) @safe
{
    import std.algorithm : min;
    auto size = f.size; // a hint only: the file may grow while read
    auto buf = new ubyte[cast(size_t) min(cap + 1, size == ulong.max ? 64 * 1024 : size + 1)];
    size_t got;
    for (;;)
    {
        if (got == buf.length)
        {
            if (buf.length > cap) break;
            buf.length = cast(size_t) min(buf.length * 2, cap + 1);
        }
        auto r = f.rawRead(buf[got .. $]);
        if (!r.length) break;
        got += r.length;
    }
    if (got > cap) return null;
    return got ? buf[0 .. got] : [];
}

/// Replaces this process with `path` run with `args` (argv[0] included).
/// Returns only on failure, with the reason. `@trusted`: the strings are
/// copied into NUL-terminated buffers that outlive the call, and the array
/// ends in null as execv requires.
string execProgram(string path, const string[] args) @trusted
{
    import core.stdc.errno : errno;
    import core.stdc.string : strerror;
    import core.sys.posix.unistd : execv;
    import std.string : toStringz, fromStringz;
    const(char)*[] argv;
    foreach (a; args) argv ~= a.toStringz;
    argv ~= null;
    execv(path.toStringz, argv.ptr);
    return strerror(errno).fromStringz.idup;
}

/// `std.file.read` as immutable bytes: the buffer is freshly allocated and
/// only this result refers to it.
immutable(ubyte)[] readImmutableBytes(string path) @trusted
{
    import std.file : read;
    return cast(immutable(ubyte)[]) read(path);
}

/// `std.file.read` as (possibly invalid) UTF-8 text, without validating it.
string readRawText(string path) @trusted
{
    import std.file : read;
    return cast(string) read(path);
}

/// The bytes of `path` from byte `offset` to the end (`File.seek` and
/// `byChunk`; each chunk is copied before the buffer is reused).
ubyte[] readFrom(string path, ulong offset) @trusted
{
    import std.stdio : File;
    auto f = File(path, "rb");
    f.seek(offset);
    return readToEnd(f);
}

import std.stdio : File;
/// Everything left in `f` (a pipe or file), copied out of `byChunk`'s reused
/// buffer.
ubyte[] readToEnd(File f) @trusted
{
    ubyte[] r;
    foreach (chunk; f.byChunk(64 * 1024)) r ~= chunk;
    return r;
}

/// A byte buffer nothing else references, viewed as (possibly invalid) UTF-8
/// text. The caller must hand over the only reference: the bytes become
/// immutable, so a later write through another alias would break that.
string ownText(ubyte[] unique) @trusted pure nothrow
{
    return cast(string) unique;
}

/// `ownText` for a `char[]` buffer.
string ownText(char[] unique) @trusted pure nothrow
{
    return cast(string) unique;
}

// POSIX calls taking D strings and slices. Each passes a NUL-terminated copy
// (`toStringz`) or a slice's own pointer and length, so the C side never reads
// or writes past memory the caller owns.

/// `open(2)`; returns the fd or -1 (errno set).
int openPath(string path, int flags, uint mode = 0) @trusted nothrow
{
    import core.sys.posix.fcntl : open;
    import std.string : toStringz;
    import core.sys.posix.sys.types : mode_t;
    return open(path.toStringz, flags, cast(mode_t) mode);
}

extern (C) private int unlinkat(int dirfd, scope const(char)* path, int flags) @system nothrow @nogc;
extern (C) private int renameat(int fromFd, scope const(char)* from, int toFd, scope const(char)* to) @system nothrow @nogc;

/// The descriptor of the directory `dir` (absolute), reached one component
/// at a time from `/` with `O_NOFOLLOW` (issue #490): a symlink a sandboxed
/// command swapped in for an ancestor is never followed. A symlink is
/// followed only where its parent is a root-owned directory nobody else may
/// write (`/var` -> `/private/var` on macOS), which a sandboxed command can't
/// plant or swap. With `create`, a missing component is made 0700. Returns
/// the close-on-exec fd, or -1 with errno set.
private int openDirChainNoFollow(string dir, bool create) @trusted nothrow
{
    import core.sys.posix.fcntl : open, openat, O_RDONLY, O_NOFOLLOW, O_NONBLOCK;
    import core.sys.posix.sys.stat : mkdirat, fstat, stat_t, S_IFMT, S_IFDIR;
    import core.sys.posix.unistd : close;
    import core.stdc.errno : errno, EEXIST, ELOOP, ENOTDIR, EINVAL, ENOENT;
    import std.string : toStringz;
    import std.conv : octal;
    if (dir.length == 0 || dir[0] != '/') { errno = EINVAL; return -1; }
    // Walk with O_PATH on Linux: a lookup needs only search permission,
    // not read, so an ancestor a Landlock sandbox lets us traverse but not
    // list (`/`, `/home` in a worker sandbox, issue #543) is still reached.
    // The last component is opened O_RDONLY from its parent (fchmod and
    // getdents refuse O_PATH) without needing search permission on it, so a
    // 0600 log directory can still be repaired to 0700.
    version (linux)
    {
        import core.sys.posix.fcntl : O_DIRECTORY;
        enum int O_PATH = 0x200000; // x86_64, aarch64 and most Linux ABIs
        // O_DIRECTORY: O_PATH | O_NOFOLLOW would open a symlink itself;
        // requiring a directory makes it fail ENOTDIR so the ownership check
        // below still decides whether to follow it.
        enum flags = O_PATH | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK;
        enum lastFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK;
    }
    else
    {
        enum flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK;
        enum lastFlags = flags;
    }
    // End of the last real component: it is opened with lastFlags.
    size_t lastEnd = 0;
    {
        size_t f = 0;
        foreach (j; 0 .. dir.length + 1)
        {
            if (j < dir.length && dir[j] != '/') continue;
            auto c = dir[f .. j];
            f = j + 1;
            if (c.length != 0 && c != ".") lastEnd = j;
        }
    }
    bool walked = false;
    int fd = open("/", flags);
    if (fd < 0) return -1;
    size_t from = 0;
    foreach (j; 0 .. dir.length + 1)
    {
        if (j < dir.length && dir[j] != '/') continue;
        auto c = dir[from .. j];
        from = j + 1;
        if (c.length == 0 || c == ".") continue;
        if (c == "..") { close(fd); errno = EINVAL; return -1; }
        auto cz = c.toStringz;
        immutable fl = j == lastEnd ? lastFlags : flags;
        int next = openat(fd, cz, fl);
        if (next < 0 && errno == ENOENT && create)
        {
            if (mkdirat(fd, cz, octal!700) != 0 && errno != EEXIST) { close(fd); return -1; }
            next = openat(fd, cz, fl);
        }
        if (next < 0 && (errno == ELOOP || errno == ENOTDIR))
        {
            // Possibly a symlink: trusted only inside a root-owned directory
            // only root may write, so nobody but root can have put it there.
            // Not when we run as root: sandboxed children are root too.
            import core.sys.posix.unistd : geteuid;
            stat_t pst;
            if (geteuid() != 0 && fstat(fd, &pst) == 0 && pst.st_uid == 0 && (pst.st_mode & octal!22) == 0)
                next = openat(fd, cz, (fl & ~O_NOFOLLOW) | O_NONBLOCK);
        }
        close(fd);
        if (next < 0) return -1;
        fd = next;
        walked = true;
    }
    version (linux) if (!walked)
    {
        // `dir` is "/": reopen the O_PATH fd for real (fchmod and getdents
        // refuse O_PATH); "." relative to it is the same directory.
        immutable ro = openat(fd, ".", O_RDONLY | O_NONBLOCK);
        if (ro < 0)
        {
            close(fd);
            return -1;
        }
        close(fd);
        fd = ro;
    }
    setCloexec(fd);
    stat_t st;
    if (fstat(fd, &st) != 0 || (st.st_mode & S_IFMT) != S_IFDIR)
    {
        close(fd);
        errno = ENOTDIR;
        return -1;
    }
    return fd;
}

/// The descriptor of `path`'s directory (`openDirChainNoFollow`) and its
/// last component in `leaf`; -1 with errno set when it can't be reached.
/// The directory is opened once and every later step is relative to that
/// fd (`openat`/`unlinkat`), and it must be private to this user (owned by
/// it, no group or other access, as `makeLogDirNoFollow` leaves it): a
/// sandboxed command that can write its parent (the temp directory of a
/// `--no-session` run) and swapped in a directory of its own is refused
/// (EPERM), never read, rotated or chmodded through (issue #503).
/// `anyDir` skips that last check, for a file the user keeps in a directory of
/// their own choice.
private int parentFdNoFollow(string path, out string leaf, bool anyDir = false) @trusted nothrow
{
    import core.sys.posix.sys.stat : fstat, stat_t;
    import core.sys.posix.unistd : close, getuid;
    import core.stdc.errno : errno, EINVAL, EPERM;
    import std.conv : octal;
    ptrdiff_t i = -1;
    foreach (j, ch; path) if (ch == '/') i = j;
    if (i < 0 || i + 1 >= path.length) { errno = EINVAL; return -1; }
    leaf = path[i + 1 .. $];
    if (leaf == "." || leaf == "..") { errno = EINVAL; return -1; }
    immutable fd = openDirChainNoFollow(i == 0 ? "/" : path[0 .. i], false);
    if (fd < 0) return -1;
    stat_t st;
    if (!anyDir && (fstat(fd, &st) != 0 || st.st_uid != getuid() || (st.st_mode & octal!77) != 0))
    {
        close(fd);
        errno = EPERM;
        return -1;
    }
    return fd;
}

/// Remove the log file `path` relative to its private directory's fd
/// (`parentFdNoFollow`): `unlinkat` never follows the last component, and
/// a symlink swapped in for the directory is never followed, so nothing
/// outside the log directory is removed (issue #503). Returns 0, or -1
/// with errno set (ENOENT when it is already gone).
int unlinkLogNoFollow(string path) nothrow
{
    return replaceOwnFileNoFollow(path, null, Replace.removeOnly);
}

/// Give the file `path` the name `leaf` in its private directory, relative to
/// that directory's fd (`parentFdNoFollow`): a symlink swapped in for the
/// directory is never followed, so nothing outside it is renamed. Returns 0,
/// or -1 with errno set.
int renameOwnNoFollow(string path, string leaf) nothrow
{
    import core.stdc.errno : errno, EINVAL;
    import std.string : representation;
    bool plain = leaf.length && leaf != "." && leaf != "..";
    foreach (c; leaf.representation) if (c == '/' || c == 0) plain = false;
    if (!plain) { errno = EINVAL; return -1; }
    return replaceOwnFileNoFollow(path, leaf.representation, Replace.renameOnly);
}

/// Make the log directory `dir` (absolute) a private directory of this user,
/// creating it and its missing ancestors 0700 (issue #490). The chain is
/// walked as in `openDirChainNoFollow` and the mode is set through the
/// directory's fd, so a symlink a sandboxed command put in place of the
/// directory or an ancestor is never followed nor chmodded. Returns 0, or -1
/// with errno set (also when the directory belongs to someone else).
int makeLogDirNoFollow(string dir) @trusted nothrow
{
    import core.sys.posix.sys.stat : fstat, fchmod, stat_t;
    import core.sys.posix.unistd : close, getuid;
    import core.stdc.errno : errno, EPERM;
    import std.conv : octal;
    immutable fd = openDirChainNoFollow(dir, true);
    if (fd < 0) return -1;
    scope (exit) close(fd);
    stat_t st;
    if (fstat(fd, &st) != 0) return -1;
    if (st.st_uid != getuid()) { errno = EPERM; return -1; }
    return fchmod(fd, octal!700);
}

// issue #543: an ancestor that may be searched but not listed (as an outer
// Landlock sandbox leaves `/` and `/home`) doesn't stop the walk on Linux.
version (linux) unittest
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists, isDir;
    import std.path : buildPath, absolutePath;
    import std.process : thisProcessID;
    import std.format : format;
    import std.conv : octal;
    import core.sys.posix.unistd : geteuid;
    if (geteuid() == 0) return; // root may read a 0111 directory anyway: nothing to check
    auto top = buildPath(tempDir, format("nano-safeio-searchonly-%s", thisProcessID)).absolutePath;
    auto mid = buildPath(top, "searchonly");
    mkdirRecurse(buildPath(mid, "inner"));
    scope (exit) { chmodPath(mid, octal!700); rmdirRecurse(top); }
    chmodPath(top, octal!700);
    chmodPath(mid, octal!111);
    assert(makeLogDirNoFollow(buildPath(mid, "inner", "logs")) == 0);
    assert(makeLogDirNoFollow(buildPath(mid, "inner")) == 0, "an existing directory below it");
    chmodPath(mid, octal!700);
    assert(isDir(buildPath(mid, "inner", "logs")));
}

/// A 0600 log directory (no search bit, issue #543 review) is still opened
/// and repaired to 0700 by its non-root owner.
version (linux) unittest
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, getAttributes;
    import std.path : buildPath, absolutePath;
    import std.process : thisProcessID;
    import std.format : format;
    import std.conv : octal;
    import core.sys.posix.unistd : geteuid;
    if (geteuid() == 0) return; // root bypasses the search bit: nothing to check
    auto top = buildPath(tempDir, format("nano-safeio-nosearch-%s", thisProcessID)).absolutePath;
    auto logs = buildPath(top, "logs");
    mkdirRecurse(logs);
    scope (exit) { chmodPath(logs, octal!700); rmdirRecurse(top); }
    chmodPath(top, octal!700);
    chmodPath(logs, octal!600);
    assert(makeLogDirNoFollow(logs) == 0, "a 0600 directory is repaired");
    assert((getAttributes(logs) & octal!777) == octal!700);
}

/// Open `path` read-only for a log reader that runs outside the sandbox
/// (issue #490): its directory is reached without following a planted
/// symlink (`parentFdNoFollow`), the last component must not be a symlink
/// (`O_NOFOLLOW`) and the file must be a regular file this user owns with a
/// single link, so a sandboxed command that can write the log directory can't
/// swap in a symlink or a hard link to a file it may not read itself. The fd
/// is close-on-exec and non-blocking (a planted FIFO can't hang the open);
/// `size` is its size. The directory must be private to this user, unless
/// `anyDir`. With `anyOwner` the file may be another user's, and with
/// `anyLinks` it may have more links. Returns the fd, or -1 with errno set
/// (EMLINK: more links; EINVAL: otherwise not such a file).
int openOwnRegularNoFollow(string path, out ulong size, bool anyDir = false, bool anyOwner = false,
    bool anyLinks = false) @trusted nothrow
{
    import core.sys.posix.fcntl : openat, O_RDONLY, O_NOFOLLOW, O_NONBLOCK;
    import core.sys.posix.sys.stat : fstat, stat_t, S_IFMT, S_IFREG;
    import core.sys.posix.unistd : close, getuid;
    import core.stdc.errno : errno, EINVAL, EMLINK;
    import std.string : toStringz;
    string leaf;
    immutable dfd = parentFdNoFollow(path, leaf, anyDir);
    if (dfd < 0) return -1;
    immutable fd = openat(dfd, leaf.toStringz, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    close(dfd);
    if (fd < 0) return -1;
    setCloexec(fd);
    stat_t st;
    if (fstat(fd, &st) != 0 || (st.st_mode & S_IFMT) != S_IFREG
        || (!anyOwner && st.st_uid != getuid()))
    {
        close(fd);
        errno = EINVAL;
        return -1;
    }
    if (!anyLinks && st.st_nlink != 1)
    {
        close(fd);
        errno = EMLINK;
        return -1;
    }
    size = st.st_size;
    return fd;
}

/// When `replaceOwnFileNoFollow` drops the old entry.
enum Replace
{
    unlinkFirst, /// before the new one is written, which so may use its space
    /// By renaming the new one, synced to disk, over it: a reader sees the old
    /// content or the new, and a failed write leaves the old.
    atomic,
    removeOnly, /// nothing is written (`unlinkLogNoFollow`)
    renameOnly, /// nothing is written: the data is its new name (`renameOwnNoFollow`)
}

/// Replace `path` with a new 0600 file holding `data`, for a log writer that
/// runs outside the sandbox (issue #490). Relative to its directory's fd
/// (`parentFdNoFollow`), the old entry is unlinked (which never follows a
/// link) and the new one made with `O_CREAT | O_EXCL | O_NOFOLLOW`, so a
/// symlink or hard link a sandboxed command planted there, or in place of
/// the directory, is never written through or chmodded. `how` says when the
/// old entry goes. Returns 0, or -1 with errno set.
int replaceOwnFileNoFollow(string path, const(ubyte)[] data, Replace how = Replace.unlinkFirst) @trusted nothrow
{
    import core.sys.posix.fcntl : openat, O_WRONLY, O_CREAT, O_EXCL, O_NOFOLLOW;
    import core.sys.posix.unistd : close, fsync, getpid, write;
    import core.sys.posix.sys.stat : fchmod;
    import core.stdc.errno : errno, ENOENT, EINTR;
    import std.conv : to;
    import std.exception : assumeWontThrow;
    import std.random : uniform;
    import std.string : toStringz;
    string leaf;
    immutable dfd = parentFdNoFollow(path, leaf);
    if (dfd < 0) return -1;
    scope (exit) close(dfd);
    auto z = leaf.toStringz, target = z;
    final switch (how)
    {
        case Replace.removeOnly: return unlinkat(dfd, z, 0);
        case Replace.renameOnly:
            import std.string : assumeUTF;
            return renameat(dfd, z, dfd, data.assumeUTF.toStringz);
        case Replace.unlinkFirst:
            if (unlinkat(dfd, z, 0) != 0 && errno != ENOENT) return -1;
            break;
        case Replace.atomic:
            z = assumeWontThrow(leaf ~ ".tmp-" ~ getpid().to!string ~ "-" ~ uniform!ulong.to!string).toStringz;
            break;
    }
    immutable fd = openat(dfd, z, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, octal600);
    if (fd < 0) return -1;
    bool done;
    scope (exit) if (!done && how == Replace.atomic)
    {
        immutable why = errno;
        unlinkat(dfd, z, 0);
        errno = why;
    }
    setCloexec(fd);
    scope (exit) close(fd);
    if (fchmod(fd, octal600) != 0) return -1;
    size_t off;
    while (off < data.length)
    {
        immutable n = write(fd, data.ptr + off, data.length - off);
        if (n < 0) { if (errno == EINTR) continue; return -1; }
        off += n;
    }
    if (how == Replace.atomic)
    {
        fsync(fd); // best effort: some file systems can't
        if (renameat(dfd, z, dfd, target) != 0) return -1;
    }
    done = true;
    return 0;
}

unittest // an atomic replacement follows no link, and leaves the old file and no other when it fails
{
    import std.array : array;
    import std.file : dirEntries, isSymlink, mkdirRecurse, readText, rmdirRecurse, SpanMode, symlink, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.conv : to;
    import std.string : representation;
    immutable root = buildPath(realPath(tempDir), "nano-replace-" ~ thisProcessID.to!string), dir = buildPath(root, "d");
    scope (exit) rmdirRecurse(root);
    assert(makeLogDirNoFollow(dir) == 0);
    immutable outside = buildPath(root, "outside"), f = buildPath(dir, "f");
    int put(string path, string text) => replaceOwnFileNoFollow(path, text.representation, Replace.atomic);
    write(outside, "precious");
    symlink(outside, f);
    assert(put(f, "one") == 0 && !f.isSymlink && f.readText == "one");
    assert(put(f, "two") == 0 && f.readText == "two");
    // Through a link in place of the directory: refused.
    symlink(dir, buildPath(root, "link"));
    assert(put(buildPath(root, "link", "f"), "three") != 0 && f.readText == "two");
    // Renaming stays in the directory, and follows no link either.
    assert(renameOwnNoFollow(buildPath(root, "link", "f"), "g") != 0 && f.readText == "two");
    foreach (bad; ["", ".", "..", "../g", "a/b", "a\0b"]) assert(renameOwnNoFollow(f, bad) != 0 && f.readText == "two");
    assert(renameOwnNoFollow(f, "g") == 0 && buildPath(dir, "g").readText == "two" && renameOwnNoFollow(f, "g") != 0);
    // What can't be replaced: a directory.
    mkdirRecurse(buildPath(dir, "sub"));
    assert(put(buildPath(dir, "sub"), "x") != 0);
    assert(outside.readText == "precious");
    assert(dirEntries(dir, SpanMode.shallow).array.length == 2, "no temporary file is left");
}

/// Truncate the log at `path` to empty in place (the child keeps appending to
/// it), refusing a symlink (in place of the file or its directory), a hard
/// link or a file another user owns, like `openOwnRegularNoFollow` (issue
/// #490). Returns 0, or -1 with errno set.
int truncateOwnRegularNoFollow(string path) @trusted nothrow
{
    import core.sys.posix.fcntl : openat, O_WRONLY, O_NOFOLLOW, O_NONBLOCK;
    import core.sys.posix.sys.stat : fstat, stat_t, S_IFMT, S_IFREG;
    import core.sys.posix.unistd : close, getuid, ftruncate;
    import core.stdc.errno : errno, EINVAL;
    import std.string : toStringz;
    string leaf;
    immutable dfd = parentFdNoFollow(path, leaf);
    if (dfd < 0) return -1;
    immutable fd = openat(dfd, leaf.toStringz, O_WRONLY | O_NOFOLLOW | O_NONBLOCK);
    close(dfd);
    if (fd < 0) return -1;
    setCloexec(fd);
    scope (exit) close(fd);
    stat_t st;
    if (fstat(fd, &st) != 0 || (st.st_mode & S_IFMT) != S_IFREG || st.st_nlink != 1 || st.st_uid != getuid())
    {
        errno = EINVAL;
        return -1;
    }
    return ftruncate(fd, 0);
}

/// Open the log at `path` for appending by a child that runs in the sandbox
/// (issue #490), creating it 0600 when absent. Its directory is reached
/// without following a planted symlink (`parentFdNoFollow`) and the open is
/// `O_NOFOLLOW`, so a symlink a sandboxed command swapped in is never
/// followed, and the result must be a regular file this user owns with a
/// single link (no planted hard link); it is then made 0600 through the fd,
/// never the path. Returns the close-on-exec fd, or -1 with errno set.
int openLogAppendNoFollow(string path) nothrow
{
    import core.sys.posix.fcntl : O_WRONLY, O_APPEND, O_CREAT;
    return openOwnRegularNoFollow(path, O_WRONLY | O_APPEND | O_CREAT, true);
}

/// Open `path` with `flags` plus `O_NOFOLLOW | O_NONBLOCK`, its directory
/// reached by `parentFdNoFollow`; keep it only if it is a regular file this
/// user owns with a single link (and, with `chmod600`, made 0600 by fd).
private int openOwnRegularNoFollow(string path, int flags, bool chmod600) @trusted nothrow
{
    import core.sys.posix.fcntl : openat, O_CREAT, O_NOFOLLOW, O_NONBLOCK;
    import core.sys.posix.sys.stat : fstat, fchmod, stat_t, S_IFMT, S_IFREG;
    import core.sys.posix.unistd : close, getuid;
    import core.stdc.errno : errno, EINVAL, ENOENT;
    import std.string : toStringz;
    string leaf;
    immutable dfd = parentFdNoFollow(path, leaf);
    if (dfd < 0) return -1;
    int fd = openat(dfd, leaf.toStringz, flags | O_NOFOLLOW | O_NONBLOCK, octal600);
    // On macOS the loser of two calls that create one file at once can get
    // ENOENT, though the directory is there: the file is, a moment later.
    for (int tries = 0; fd < 0 && errno == ENOENT && (flags & O_CREAT) && tries < 100; tries++)
        fd = openat(dfd, leaf.toStringz, flags | O_NOFOLLOW | O_NONBLOCK, octal600);
    close(dfd);
    if (fd < 0) return -1;
    setCloexec(fd);
    stat_t st;
    if (fstat(fd, &st) != 0 || (st.st_mode & S_IFMT) != S_IFREG || st.st_nlink != 1 || st.st_uid != getuid()
        || (chmod600 && fchmod(fd, octal600) != 0))
    {
        close(fd);
        errno = EINVAL;
        return -1;
    }
    return fd;
}

/// Wrap an open fd (from `openLogAppendNoFollow`) in a `File` that owns it.
/// Takes the fd either way: it is closed when wrapping it throws.
imported!"std.stdio".File fileFromFd(int fd, string mode) @trusted
{
    import std.stdio : File;
    File f;
    scope (failure) closeFd(fd);
    // fdopen takes ownership of a valid fd we just opened; nothing else holds it.
    f.fdopen(fd, mode);
    return f;
}

unittest // an fd that can't be wrapped is closed, not leaked
{
    import std.exception : assertThrown, ErrnoException;
    int[2] fds;
    assert(pipeFds(fds) == 0);
    scope (exit) closeFd(fds[1]);
    assertThrown!ErrnoException(fileFromFd(fds[0], "not a mode"));
    // Its read end is gone, so the pipe has no reader. (Asked of the pipe: another
    // test's thread may already have reused the number.)
    import core.sys.posix.poll : pollfd, POLLERR, POLLHUP, POLLOUT;
    auto p = [pollfd(fds[1], POLLOUT)];
    assert(pollFds(p, 0) == 1 && (p[0].revents & (POLLERR | POLLHUP)) != 0);
}

private enum uint octal600 = 384; // 0600

/// `access(path, W_OK)` (issue #384): whether the real user may write
/// `path`, so `/update` can refuse an install prefix it can't write before
/// running the installer.
bool accessWritable(string path) @trusted nothrow
{
    import core.sys.posix.unistd : access, W_OK;
    import std.string : toStringz;
    return access(path.toStringz, W_OK) == 0;
}

/// Whether `path` is a regular file the real user may execute (issue #418),
/// so `/relaunch` never execs a missing or unusable binary. `@trusted`: the
/// path is copied into a NUL-terminated buffer and `st` is a local the
/// kernel fills.
bool isExecutableFile(string path) @trusted nothrow
{
    import core.sys.posix.unistd : access, X_OK;
    import core.sys.posix.sys.stat : stat, stat_t, S_ISREG;
    import std.string : toStringz;
    if (!path.length) return false;
    auto z = path.toStringz;
    stat_t st;
    return stat(z, &st) == 0 && S_ISREG(st.st_mode) && access(z, X_OK) == 0;
}

/// `chmod(2)`; returns 0 or -1.
int chmodPath(string path, uint mode) @trusted nothrow
{
    import core.sys.posix.sys.stat : chmod;
    import std.string : toStringz;
    import core.sys.posix.sys.types : mode_t;
    return chmod(path.toStringz, cast(mode_t) mode);
}

/// `fchmod(2)`; returns 0 or -1.
int fchmodFd(int fd, uint mode) @trusted
{
    import core.sys.posix.sys.stat : fchmod;
    import core.sys.posix.sys.types : mode_t;
    return fchmod(fd, cast(mode_t) mode);
}

/// `mkdir(2)` with an explicit mode (subject to the umask); returns 0 or -1
/// (errno set). Used where the mode is part of the contract — the peer
/// registry's 0700 directory (issue #272) — since `std.file.mkdir` always
/// passes 0777.
int mkdirMode(string path, uint mode) @trusted nothrow
{
    import core.sys.posix.sys.stat : mkdir;
    import std.string : toStringz;
    import core.sys.posix.sys.types : mode_t;
    return mkdir(path.toStringz, cast(mode_t) mode);
}

version (Posix)
{
    private import core.sys.posix.sys.socket : socklen_t, SOL_SOCKET;
    private import core.sys.posix.sys.types : uid_t, gid_t;
    private import std.socket : socket_t;
}

/// Duplicate a socket fd (`dup(2)`), returning `socket_t.init` on error.
/// Used so a background thread can wrap its own `std.socket.Socket` without
/// sharing the fd with another `Socket` whose GC finalizer would close it.
/// The copy is close-on-exec atomically (F_DUPFD_CLOEXEC), so the orphan
/// sweep (`closeOrphanedPeerFds`) never sees it without the flag.
socket_t dupSocket(socket_t fd) nothrow @nogc
{
    version (linux) enum F_DUPFD_CLOEXEC = 1030;
    else version (OSX) enum F_DUPFD_CLOEXEC = 67;
    else version (FreeBSD) enum F_DUPFD_CLOEXEC = 17;
    else static assert(0, "F_DUPFD_CLOEXEC unknown on this platform");
    auto n = fcntlInt(fd, F_DUPFD_CLOEXEC, 0);
    return n < 0 ? socket_t.init : cast(socket_t) n;
}

/// Accept one connection on the listening socket `listener`: the new fd,
/// close-on-exec and (on macOS) SO_NOSIGPIPE, or `socket_t.init` with the
/// accept errno in `err`. Wrap it with `new Socket(fd, family)`.
///
/// Not `std.socket.Socket.accept`: on macOS it stores the fd in a new
/// `Socket` and then sets SO_NOSIGPIPE, which fails (EINVAL) for a peer that
/// already left; it closes the fd and throws, but the abandoned `Socket`
/// still holds the number, and its GC finalizer closes that number again
/// later, closing whatever socket or file of another thread reused it
/// (issue #388).
socket_t acceptFd(socket_t listener, out int err) @trusted nothrow @nogc
{
    import core.sys.posix.sys.socket : accept, setsockopt, SOL_SOCKET;
    import core.sys.posix.unistd : close;
    import core.stdc.errno : errno;
    // accept(2) with null address arguments writes no memory; setsockopt
    // reads exactly `one`, whose size it is given; close(2) closes only the
    // fd this call just received and nothing else holds.
    auto fd = accept(listener, null, null);
    if (fd < 0)
    {
        err = errno;
        return socket_t.init;
    }
    version (OSX)
    {
        enum soNoSigpipe = 0x1022;
        int one = 1;
        if (setsockopt(fd, SOL_SOCKET, soNoSigpipe, &one, one.sizeof) != 0)
        {
            err = errno;
            close(fd);
            return socket_t.init;
        }
    }
    setCloexec(fd);
    return cast(socket_t) fd;
}

/// Whether `fd` is a listening socket (SO_ACCEPTCONN). The orphan sweep
/// closes only listeners: accepted connections report the listener's path
/// from getsockname and may briefly lack close-on-exec.
bool isListeningSocket(int fd) @trusted nothrow @nogc
{
    import core.sys.posix.sys.socket : getsockopt, SOL_SOCKET, socklen_t, sockaddr;
    version (linux) enum SO_ACCEPTCONN = 30;
    else version (OSX) enum SO_ACCEPTCONN = 0x0002;
    else version (FreeBSD) enum SO_ACCEPTCONN = 0x0002;
    else static assert(0, "SO_ACCEPTCONN unknown on this platform");
    int v;
    socklen_t n = int.sizeof;
    // getsockopt writes at most `n` (= int.sizeof) bytes into the local `v`.
    if (getsockopt(fd, SOL_SOCKET, SO_ACCEPTCONN, &v, &n) == 0) return v != 0;
    // macOS rejects SO_ACCEPTCONN on Unix sockets (ENOPROTOOPT). A listener
    // has no peer, an accepted connection does: getpeername tells them apart.
    import core.sys.posix.sys.socket : getpeername, sockaddr_storage;
    import core.stdc.errno : errno, ENOTCONN;
    sockaddr_storage peer;
    socklen_t pn = peer.sizeof;
    // getpeername writes at most `pn` bytes into the local `peer`.
    return getpeername(fd, cast(sockaddr*) &peer, &pn) != 0 && errno == ENOTCONN;
}

/// Mark `fd` close-on-exec, so a `/relaunch` exec doesn't inherit it.
/// std.socket never sets the flag: an inherited peer listener keeps the
/// relaunched session's socket path "live" with nobody accepting, and
/// `/messages on` then fails with "Address already in use".
/// Returns false if fcntl fails.
bool setCloexec(int fd) nothrow @nogc
{
    import core.sys.posix.fcntl : F_GETFD, F_SETFD, FD_CLOEXEC;
    return addFdFlag(fd, F_GETFD, F_SETFD, FD_CLOEXEC);
}

/// Clear `fd`'s close-on-exec flag. Tests use it to make an accepted
/// connection look like one `serve()` has not flagged yet (issue #349).
/// Returns false if fcntl fails.
bool clearCloexec(int fd) nothrow @nogc
{
    import core.sys.posix.fcntl : F_GETFD, F_SETFD, FD_CLOEXEC;
    immutable flags = fcntlInt(fd, F_GETFD, 0);
    return flags >= 0 && fcntlInt(fd, F_SETFD, flags & ~FD_CLOEXEC) == 0;
}

/// Whether `fd` has FD_CLOEXEC set (false if fcntl fails). An fd without it
/// that names a peer socket was inherited across exec (issue #349).
bool hasCloexec(int fd) nothrow @nogc
{
    import core.sys.posix.fcntl : F_GETFD, FD_CLOEXEC;
    immutable flags = fcntlInt(fd, F_GETFD, 0);
    return flags >= 0 && (flags & FD_CLOEXEC) != 0;
}

/// The filesystem path `fd` is bound to when it is a Unix-domain socket
/// (`getsockname(2)`), or null (not a socket, unbound, or an error). Lets a
/// session find a peer listener it inherited but no longer knows about.
string unixSocketPathOf(int fd) @trusted nothrow
{
    import core.sys.posix.sys.socket : getsockname, sockaddr, socklen_t, AF_UNIX;
    import core.sys.posix.sys.un : sockaddr_un;
    sockaddr_un a;
    socklen_t n = sockaddr_un.sizeof;
    // getsockname writes at most `n` bytes into `a` (its size handed over).
    if (getsockname(fd, cast(sockaddr*) &a, &n) != 0 || a.sun_family != AF_UNIX) return null;
    immutable off = sockaddr_un.sun_path.offsetof;
    if (n <= off) return null;
    size_t len = n - off;
    if (len > a.sun_path.length) len = a.sun_path.length;
    size_t end;
    while (end < len && a.sun_path[end] != 0) end++;
    if (end == 0) return null;
    // sun_path holds bytes of the bound path; idup copies them out.
    return (cast(const(char)[]) cast(const(ubyte)[]) a.sun_path[0 .. end]).idup;
}

/// The fds this process has open (from /dev/fd), or empty if unlisted.
int[] openFds()
{
    import std.file : dirEntries, SpanMode, FileException;
    import std.path : baseName;
    import std.conv : to;
    import std.algorithm : all;
    import std.ascii : isDigit;
    int[] fds;
    try
        foreach (e; dirEntries("/dev/fd", SpanMode.shallow, false))
        {
            auto n = e.name.baseName;
            if (n.length && n.length < 9 && n.all!isDigit) fds ~= n.to!int;
        }
    catch (FileException) {} // no /dev/fd listing: nothing to report
    return fds;
}

/// Whether process `pid` exists (`kill(pid, 0)`: success or EPERM).
bool processExists(int pid)
{
    import core.stdc.errno : errno, EPERM;
    if (pid <= 0) return false;
    return killPid(pid, 0) == 0 || errno == EPERM;
}

/// When process `pid` started, in seconds since the epoch on macOS or clock
/// ticks since boot on Linux; 0 when unknown. Paired with the pid, it tells
/// a live owner from an unrelated process that reused the pid (issue #349).
long processStartTime(int pid) @trusted
{
    if (pid <= 0) return 0;
    version (OSX)
    {
        return darwinProc(pid).start;
    }
    else version (linux)
    {
        import std.file : read, FileException;
        import std.format : format;
        const(ubyte)[] s;
        try s = cast(const(ubyte)[]) read(format("/proc/%d/stat", pid));
        catch (FileException) return 0; // gone or unreadable: unknown
        // The command name (field 2) may hold spaces or any bytes: count
        // fields from the last ')'.
        size_t i = s.length;
        while (i > 0 && s[i - 1] != ')') i--;
        if (i == 0) return 0;
        int field = 2;
        bool inField;
        long v;
        foreach (c; s[i .. $])
        {
            if (c == ' ' || c == '\n') { inField = false; continue; }
            if (!inField) { inField = true; field++; }
            if (field == 22)
            {
                if (c < '0' || c > '9') return 0;
                v = v * 10 + (c - '0');
            }
            else if (field > 22) break;
        }
        return field >= 22 ? v : 0;
    }
    else return 0;
}

/// The scheduler state letter of a `/proc/<pid>/stat` line (field 3, after
/// the last ')'), or 0 when the line is malformed. Pure so it can be tested
/// without a process.
char procStatState(scope const(ubyte)[] s) pure nothrow @nogc
{
    size_t i = s.length;
    while (i > 0 && s[i - 1] != ')') i--;
    if (i == 0) return 0;
    foreach (c; s[i .. $])
        if (c != ' ') return c == '\n' ? 0 : cast(char) c;
    return 0;
}

unittest
{
    assert(procStatState(cast(const(ubyte)[]) "12 (a) b) Z 1 2") == 'Z');
    assert(procStatState(cast(const(ubyte)[]) "12 (sh) S 1") == 'S');
    assert(procStatState(cast(const(ubyte)[]) "garbage") == 0);
    assert(procStatState(cast(const(ubyte)[]) "1 (x)") == 0);
}

/// Whether `pid` is a zombie: exited but not yet waited for by its parent.
/// `kill(pid, 0)` succeeds on a zombie, so a process that is not our child
/// (one adopted on resume) would otherwise pass for running until its own
/// parent reaps it (issue #537). False when unknown or the pid is gone.
bool processIsZombie(int pid)
{
    if (pid <= 0) return false;
    version (linux)
    {
        import std.exception : ErrnoException;
        import std.format : format;
        import std.stdio : File;
        ubyte[1024] buf;
        const(ubyte)[] s;
        try s = File(format("/proc/%d/stat", pid), "rb").rawRead(buf[]).dup;
        catch (ErrnoException) return false; // gone or unreadable: not known to be a zombie
        return procStatState(s) == 'Z';
    }
    else version (OSX)
    {
        return darwinProc(pid).zombie;
    }
    else
    {
        // No /proc: ask ps, as the detached watcher in bgproc.d does.
        import std.algorithm : canFind;
        import std.conv : to;
        import std.process : execute, ProcessException;
        import std.string : strip;
        try
        {
            auto r = execute(["/bin/ps", "-o", "stat=", "-p", pid.to!string]);
            return r.status == 0 && r.output.strip.canFind('Z');
        }
        catch (ProcessException) return false; // no ps: not known to be a zombie
    }
}

unittest // an exited, unwaited child is a zombie; a live process is not
{
    import std.process : spawnProcess, thisProcessID, wait;
    assert(!processIsZombie(thisProcessID));
    assert(!processIsZombie(-1));
    auto pid = spawnProcess(["true"]);
    while (!exitedUnreaped(pid.processID)) {}
    assert(processIsZombie(pid.processID));
    wait(pid);
}

/// `processStartTime` without allocating or throwing, for a signal handler
/// (async-signal-safe: proc_pidinfo on macOS; open/read/close of
/// `/proc/<pid>/stat` into a stack buffer on Linux). 0 when unknown.
long processStartTimeRaw(int pid) @trusted nothrow @nogc
{
    if (pid <= 0) return 0;
    version (OSX)
    {
        return darwinProc(pid).start;
    }
    else version (linux)
    {
        import core.sys.posix.fcntl : open, O_RDONLY;
        import core.sys.posix.unistd : read, close;
        char[32] path = 0;
        // "/proc/" ~ pid ~ "/stat", built by hand (no allocation).
        enum pre = "/proc/";
        size_t n = pre.length;
        path[0 .. n] = pre;
        char[12] digits;
        size_t d;
        for (uint q = cast(uint) pid; q; q /= 10) digits[d++] = cast(char)('0' + q % 10);
        while (d) path[n++] = digits[--d];
        enum suf = "/stat";
        path[n .. n + suf.length] = suf;
        immutable fd = open(path.ptr, O_RDONLY);
        if (fd < 0) return 0;
        ubyte[1024] buf;
        // read writes at most buf.length bytes into buf.
        immutable got = read(fd, buf.ptr, buf.length);
        close(fd);
        if (got <= 0) return 0;
        const s = buf[0 .. got];
        size_t i = s.length;
        while (i > 0 && s[i - 1] != ')') i--;
        if (i == 0) return 0;
        int field = 2;
        bool inField;
        long v;
        foreach (c; s[i .. $])
        {
            if (c == ' ' || c == '\n') { inField = false; continue; }
            if (!inField) { inField = true; field++; }
            if (field == 22)
            {
                if (c < '0' || c > '9') return 0;
                v = v * 10 + (c - '0');
            }
            else if (field > 22) break;
        }
        return field >= 22 ? v : 0;
    }
    else return 0;
}

/// Whether `pid` has exited but is not yet reaped (a zombie), without
/// allocating or throwing, for a signal handler (async-signal-safe, like
/// `processStartTimeRaw`). A zombie keeps its start time, so a caller that
/// pins a pid by start time uses this to tell a natural exit from a live
/// process (issue #535). False when the state is unknown.
bool processExitedRaw(int pid) @trusted nothrow @nogc
{
    if (pid <= 0) return false;
    version (OSX)
    {
        return darwinProc(pid).zombie;
    }
    else version (linux)
    {
        import core.sys.posix.fcntl : open, O_RDONLY;
        import core.sys.posix.unistd : read, close;
        char[32] path = 0;
        enum pre = "/proc/";
        size_t n = pre.length;
        path[0 .. n] = pre;
        char[12] digits;
        size_t d;
        for (uint q = cast(uint) pid; q; q /= 10) digits[d++] = cast(char)('0' + q % 10);
        while (d) path[n++] = digits[--d];
        enum suf = "/stat";
        path[n .. n + suf.length] = suf;
        immutable fd = open(path.ptr, O_RDONLY);
        if (fd < 0) return false;
        ubyte[1024] buf;
        // read writes at most buf.length bytes into buf.
        immutable got = read(fd, buf.ptr, buf.length);
        close(fd);
        if (got <= 0) return false;
        const s = buf[0 .. got];
        size_t i = s.length;
        while (i > 0 && s[i - 1] != ')') i--;
        // Field 3 (state) follows ") ".
        if (i == 0 || i + 1 >= s.length) return false;
        return s[i + 1] == 'Z' || s[i + 1] == 'X';
    }
    else return false;
}

unittest // a running process is not exited; an unreaped one is (issue #535)
{
    import std.process : spawnProcess, wait, thisProcessID;
    assert(!processExitedRaw(thisProcessID));
    assert(!processExitedRaw(-1));
    auto pid = spawnProcess(["true"]);
    // Wait for the exit but leave the zombie unreaped.
    while (!exitedUnreaped(pid.processID)) {}
    assert(processExitedRaw(pid.processID));
    assert(processStartTimeRaw(pid.processID) != 0, "a zombie keeps its identity");
    wait(pid);
}

unittest // the signal-safe start time agrees with processStartTime
{
    import std.process : thisProcessID;
    assert(processStartTimeRaw(thisProcessID) == processStartTime(thisProcessID));
    assert(processStartTimeRaw(-1) == 0);
}

version (OSX)
{
    /// A process's start time (seconds since the epoch) and whether it is a
    /// zombie, from `sysctl(KERN_PROC_PID)`. Unlike proc_pidinfo, which
    /// fails with ESRCH on a zombie, it still answers for an exited,
    /// unreaped process and for another user's: without it a zombie's
    /// identity was unknown and it passed for running (the macOS legs of
    /// the release workflow). Async-signal-safe: one syscall into a stack
    /// buffer. `start` is 0 when the pid is gone or unreadable.
    private struct DarwinProc { long start; bool zombie; }

    /// ditto
    private DarwinProc darwinProc(int pid) @trusted nothrow @nogc
    {
        import core.sys.darwin.sys.sysctl : sysctl, CTL_KERN, KERN_PROC, KERN_PROC_PID;
        // struct kinfo_proc is 648 bytes on 64-bit macOS; its kp_proc
        // (struct extern_proc) starts with p_starttime (struct timeval,
        // tv_sec an i64 at offset 0) and holds p_stat (a char) at offset
        // 36, where SZOMB is 5.
        ubyte[648] buf;
        size_t len = buf.length;
        int[4] mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid];
        // sysctl writes at most `len` (the buffer's size) bytes into buf
        // and stores the length written in `len`.
        if (sysctl(mib.ptr, cast(uint) mib.length, buf.ptr, &len, null, 0) != 0 || len != buf.length)
            return DarwinProc.init;
        ulong sec;
        foreach_reverse (i; 0 .. 8) sec = (sec << 8) | buf[i];
        return DarwinProc(cast(long) sec, buf[36] == 5);
    }

    unittest // a zombie keeps its start time and reads as a zombie; a reaped pid reads as gone
    {
        import std.process : spawnProcess, wait, thisProcessID;
        immutable self = darwinProc(thisProcessID);
        assert(self.start != 0 && !self.zombie);
        assert(darwinProc(1).start != 0, "another user's process (launchd) is readable");
        auto pid = spawnProcess(["sleep", "30"]);
        immutable p = pid.processID;
        immutable live = darwinProc(p);
        assert(live.start != 0 && !live.zombie);
        killPid(p, 9);
        while (!exitedUnreaped(p)) {}
        immutable z = darwinProc(p);
        assert(z.zombie && z.start == live.start, "a zombie keeps its identity");
        assert(processExitedRaw(p) && processIsZombie(p) && processStartTime(p) == live.start);
        wait(pid);
        assert(darwinProc(p) == DarwinProc.init);
    }
}

version (OSX)
{
    // confstr writes at most `len` bytes (NUL included) at `buf`.
    private extern (C) size_t confstr(int name, char* buf, size_t len) nothrow @nogc @system;
    // sandbox_check reads no memory of ours when `operation` is null.
    private extern (C) int sandbox_check(int pid, const(char)* operation, int type) nothrow @nogc @system;
    private enum csDarwinUserTempDir = 65537; // _CS_DARWIN_USER_TEMP_DIR
}

/// macOS's per-user temp directory (`/var/folders/…/T/`), or null elsewhere
/// or when unknown. Apple tools (sips, the xcrun shim behind /usr/bin/git)
/// write there (and to its sibling cache dir) whatever TMPDIR says, so the
/// sandbox grants it even when TMPDIR points elsewhere (issue #406).
string darwinUserTempDir() @trusted nothrow
{
    version (OSX)
    {
        // confstr writes at most buf.length bytes into buf and returns the
        // size it needs (NUL included); 0 means unknown.
        char[1024] buf;
        immutable n = confstr(csDarwinUserTempDir, buf.ptr, buf.length);
        if (n <= 1 || n > buf.length) return null;
        return buf[0 .. n - 1].idup;
    }
    else return null;
}

/// Whether this process already runs inside an OS sandbox where a nested one
/// can't apply. macOS: a seatbelt sandbox (a nested `sandbox-exec` fails).
/// Linux: an outer sandbox (Landlock, as in a Nano Workforce worker) denies
/// listing `/`, which every system makes world-readable; a nested Landlock
/// sandbox then can't enumerate the read rules it needs (issue #543).
bool processIsSandboxed() @trusted nothrow @nogc
{
    version (OSX)
    {
        import core.sys.posix.unistd : getpid;
        // A null operation with SANDBOX_FILTER_NONE (0) only asks whether the
        // process is sandboxed; nothing is read or written through a pointer.
        return sandbox_check(getpid(), null, 0) != 0;
    }
    else version (linux)
    {
        import core.sys.posix.fcntl : open, O_RDONLY;
        import core.sys.posix.unistd : close;
        import core.stdc.errno : errno, EACCES;
        // A literal path and no buffers: nothing is read through a pointer.
        // `/` is always a directory, so plain O_RDONLY tests read access.
        immutable fd = open("/", O_RDONLY);
        if (fd >= 0) { close(fd); return false; }
        return errno == EACCES;
    }
    else return false;
}

unittest
{
    version (OSX) assert(darwinUserTempDir().length > 1);
    else assert(darwinUserTempDir() is null);
    version (OSX)
    {
        // Cross-check against the effect the answer predicts: sandbox-exec
        // can only apply a profile when we are not already sandboxed. This
        // fails an always-true (or always-false) detector in either setting.
        import std.process : execute;
        immutable r = execute(["/usr/bin/sandbox-exec", "-p",
            "(version 1)(allow default)", "/usr/bin/true"]);
        assert(processIsSandboxed() == (r.status != 0), r.output);
    }
    else version (linux)
    {
        // The same effect the answer predicts: `/` can be listed exactly
        // when we are not confined by an outer sandbox.
        import std.file : dirEntries, SpanMode;
        import std.exception : collectException;
        immutable listed = collectException({ foreach (e; dirEntries("/", SpanMode.shallow, false)) break; }()) is null;
        assert(processIsSandboxed() == !listed);
    }
    else assert(!processIsSandboxed());
}

/// OR `bit` into the flags read with `get` and written with `set` (an
/// F_GETFD/F_SETFD or F_GETFL/F_SETFL pair); false if fcntl fails.
private bool addFdFlag(int fd, int get, int set, int bit) nothrow @nogc
{
    immutable flags = fcntlInt(fd, get, 0);
    return flags >= 0 && fcntlInt(fd, set, flags | bit) == 0;
}

/// `fcntl(2)` for the F_GETFD/F_SETFD/F_GETFL/F_SETFL/F_DUPFD_CLOEXEC
/// commands only.
private int fcntlInt(int fd, int cmd, int arg) @trusted nothrow @nogc
{
    import core.sys.posix.fcntl : fcntl;
    // fcntl is variadic (so @system); the get/set flag commands callers pass
    // take and return plain ints and touch no memory of ours.
    return fcntl(fd, cmd, arg);
}

/// The uid on the other end of a connected Unix-domain socket, or -1 when
/// the platform can't say. The peer registry (issue #272) drops a peer whose
/// uid is not the process's own, so a socket planted by another user is
/// never served (an unknown uid fails closed).
long socketPeerUid(socket_t fd) @trusted nothrow @nogc
{
    version (linux)
    {
        // SO_PEERCRED fills a ucred: the call writes only within `c` (its
        // size handed over through `n`).
        UCred c;
        socklen_t n = UCred.sizeof;
        if (getsockopt(fd, SOL_SOCKET, socPeercred, &c, &n) != 0) return -1;
        return c.uid;
    }
    else version (OSX)
    {
        uid_t uid;
        gid_t gid;
        if (getpeereid(fd, &uid, &gid) != 0) return -1;
        return uid;
    }
    else return -1; // unsupported platform: fail closed
}

version (linux)
{
    private enum socPeercred = 17; // SO_PEERCRED on Linux
    private struct UCred { int pid; uint uid; uint gid; }
    // getsockopt writes at most *optlen bytes at optval; here exactly the
    // UCred the length says.
    private extern (C) int getsockopt(socket_t, int, int, void*, socklen_t*) nothrow @nogc @system;
}
else version (OSX)
{
    private extern (C) int getpeereid(socket_t, uid_t*, gid_t*) nothrow @nogc @system;
}

version (linux)
{
    private extern (C) int unshare(int flags) nothrow @nogc @system;
    private extern (C) int mount(const(char)* src, const(char)* target, const(char)* fs, ulong flags, const(void)* data) nothrow @nogc @system;
}

/// Linux: move this process into a new user and mount namespace (its uid and
/// gid mapped to themselves, so file ownership is unchanged) and mount a fresh
/// tmpfs of at most `bytes` on `/dev/shm`, giving it and its children a
/// private `/dev/shm` (issue #437). Returns "step: error" on failure, or null.
/// Call it single-threaded (a threaded process can't enter a user namespace).
/// `@trusted`: unshare/mount take string literals or NUL-terminated copies
/// that outlive the call, and write(2) gets a D slice's own pointer and length.
string enterPrivateShm(ulong bytes) @trusted
{
    version (linux)
    {
        import core.sys.posix.fcntl : open, O_WRONLY;
        import core.sys.posix.unistd : getuid, getgid, write, close;
        import std.format : format;
        import std.string : toStringz;
        enum int cloneNewns = 0x00020000, cloneNewuser = 0x10000000;
        enum ulong msNosuid = 2, msNodev = 4, msRec = 16384, msPrivate = 1 << 18;
        string lastErrno()
        {
            import core.stdc.errno : errno;
            import core.stdc.string : strerror;
            import std.string : fromStringz;
            return strerror(errno).fromStringz.idup;
        }
        string writeProc(string path, string text)
        {
            auto fd = open(path.toStringz, O_WRONLY);
            if (fd < 0) return format("open %s: %s", path, lastErrno());
            scope (exit) close(fd);
            auto n = write(fd, text.ptr, text.length);
            if (n < 0 || n != text.length) return format("write %s: %s", path, lastErrno());
            return null;
        }
        auto uid = getuid(), gid = getgid();
        if (unshare(cloneNewuser | cloneNewns) != 0) return "unshare: " ~ lastErrno();
        if (auto e = writeProc("/proc/self/setgroups", "deny")) return e;
        if (auto e = writeProc("/proc/self/uid_map", format("%s %s 1\n", uid, uid))) return e;
        if (auto e = writeProc("/proc/self/gid_map", format("%s %s 1\n", gid, gid))) return e;
        if (mount(null, "/", null, msRec | msPrivate, null) != 0) return "mount: make / private: " ~ lastErrno();
        if (mount("tmpfs", "/dev/shm", "tmpfs", msNosuid | msNodev, format("mode=1777,size=%s", bytes).toStringz) != 0)
            return "mount: tmpfs on /dev/shm: " ~ lastErrno();
        return null;
    }
    else
        return "unsupported on this platform";
}

/// How a non-blocking lock attempt ended.
enum LockResult { acquired, contended, unsupported }

/// Open `path` read-only and try the same exclusive non-blocking flock a
/// session writer holds for its life (issue #271: a `contended` answer means
/// a live process has the log open). The fd is closed before returning, so
/// the probe never holds the lock itself. `unsupported` is any other failure
/// (a missing file, ENOLCK, ...): the caller treats it as "not live".
/// EINTR is retried: an interrupted attempt says nothing about the lock.
/// With `noFollow` (issue #533: a lock beside a log a sandboxed command can
/// write) it is opened as `openLockNoFollow` does, so a symlinked directory,
/// a FIFO or a planted file is `unsupported` instead of followed. The open
/// never waits either way: a FIFO without a writer would block it for good.
LockResult tryLockFile(string path, bool noFollow = false) @trusted nothrow
{
    import core.sys.posix.fcntl : O_NONBLOCK, O_RDONLY;
    import core.sys.posix.unistd : close;
    import core.stdc.errno : errno, EWOULDBLOCK, EAGAIN, EINTR;
    auto fd = noFollow ? openLockNoFollow(path, false) : openPath(path, O_RDONLY | O_NONBLOCK);
    if (fd < 0) return LockResult.unsupported;
    setCloexec(fd);
    scope (exit) close(fd);
    for (;;)
    {
        if (flockFd(fd, flockEx | flockNb) == 0) return LockResult.acquired;
        immutable err = errno;
        if (err == EINTR) continue;
        return err == EWOULDBLOCK || err == EAGAIN ? LockResult.contended : LockResult.unsupported;
    }
}

/// Open (with `create`, creating 0600) the lock file at `path` the way
/// `openLogAppendNoFollow` opens a log: no symlink followed anywhere in its
/// directory chain, never blocking (a FIFO is refused), and only a regular
/// file this user owns with one link. Returns a close-on-exec fd or -1.
private int openLockNoFollow(string path, bool create) nothrow
{
    import core.sys.posix.fcntl : O_RDWR, O_RDONLY, O_CREAT;
    return openOwnRegularNoFollow(path, create ? O_RDWR | O_CREAT : O_RDONLY, false);
}

unittest
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.conv : to;
    import std.file : symlink;
    import std.process : execute;
    // The no-follow chain refuses symlinked ancestors (macOS /var -> /private/var).
    auto dir = buildPath(realPath(tempDir), "nano-locknf-" ~ thisProcessID.to!string);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    // A no-follow lock needs a private (0700) parent, as a log directory is;
    // mkdirRecurse leaves the umask's mode (0755 on Linux).
    assert(chmodPath(dir, 448) == 0); // 0700
    // A FIFO lock is refused at once, never blocked on (issue #533).
    auto fifo = buildPath(dir, "f.lock");
    assert(execute(["mkfifo", fifo]).status == 0);
    assert(tryLockFile(fifo, true) == LockResult.unsupported);
    assert(tryLockFile(fifo) != LockResult.contended, "nor by a probe that follows links");
    assert(!lockExclusive(fifo, false, true).held);
    // A lock through a symlinked directory is refused, and none is created there.
    auto real_ = buildPath(dir, "real");
    mkdirRecurse(real_);
    assert(chmodPath(real_, 448) == 0); // 0700
    auto link = buildPath(dir, "link");
    symlink(real_, link);
    assert(!lockExclusive(buildPath(link, "x.lock"), false, true).held);
    assert(!exists(buildPath(real_, "x.lock")));
    write(buildPath(real_, "y.lock"), "");
    assert(tryLockFile(buildPath(link, "y.lock"), true) == LockResult.unsupported);
    // A plain lock still works and is seen as held.
    auto ok = buildPath(dir, "ok.lock");
    auto held = lockExclusive(ok, false, true);
    assert(held.held);
    assert(tryLockFile(ok, true) == LockResult.contended);
    // No lock survives an exec (a `/relaunch`), however it was opened.
    auto plain = lockExclusive(buildPath(dir, "plain.lock"));
    assert(plain.held && hasCloexec(plain.fd) && hasCloexec(held.fd));
}

/// An exclusive flock held on a file until `release` (or process exit):
/// serializes a check-then-write across processes (issue #300's handle
/// claims). Not copyable, so the fd has one owner.
struct ExclusiveLock
{
    private int fd = -1;
    @disable this(this);

    /// Whether the lock is held.
    bool held() const pure nothrow @nogc => fd >= 0;

    /// A duplicate of the locked fd (-1 if not held), sharing the lock: the
    /// flock stays held while any duplicate is open, so a process given it
    /// as an inherited fd keeps the lock after this one releases (issue #533).
    int dupHandle() nothrow @nogc => fd >= 0 ? dupFd(fd) : -1;

    /// Unlock and close (closing drops the flock).
    void release() @trusted nothrow
    {
        import core.sys.posix.unistd : close;
        // close(2) on an fd this struct alone owns touches no D memory.
        if (fd >= 0) close(fd);
        fd = -1;
    }

    ~this() nothrow { release(); }
}

/// Create (mode 0600) or open `path` and block until an exclusive flock is
/// held on it; `held` is false if the file can't be opened or locked.
/// EINTR is retried. With `wait` false it gives up at once when another
/// holds the lock; with `noFollow` a symlink at `path` is refused. The fd is
/// close-on-exec: a `/relaunch` would otherwise keep every lock held with
/// nobody left to release it.
ExclusiveLock lockExclusive(string path, bool wait = true, bool noFollow = false) @trusted nothrow
{
    import core.sys.posix.fcntl : O_RDWR, O_CREAT;
    import std.conv : octal;
    import core.stdc.errno : errno, EINTR;
    ExclusiveLock l;
    // With `noFollow` the lock sits beside a sandboxed child's log, so it is
    // opened like that log (issue #533): directory chain unfollowed, regular,
    // owned, single link, never blocking on a planted FIFO.
    auto fd = noFollow ? openLockNoFollow(path, true) : openPath(path, O_RDWR | O_CREAT, octal!600);
    if (fd < 0) return l;
    setCloexec(fd);
    l.fd = fd;
    while (flockFd(fd, flockEx | (wait ? 0 : flockNb)) != 0)
        if (errno != EINTR) { l.release(); break; }
    return l;
}

// flock(2) takes an fd and flags, touching no memory.
private extern (C) pragma(mangle, "flock") int flockFd(int, int) nothrow @nogc @system;
private enum flockEx = 2, flockNb = 4;

/// An incremental gzip inflate stream (issue #271: history and the session
/// index stream a compressed log instead of inflating it whole). The zlib
/// state is heap-allocated C data owned between `open` and `close`; every
/// method writes only within the caller's buffers (sizes tracked in
/// avail_in/avail_out), so the struct is memory safe to drive from @safe
/// code through these small @trusted wrappers.
struct InflateStream
{
    private void* zs; // etc.c.zlib z_stream

    /// How one `inflateInto` ended.
    enum Rc { ok, streamEnd, error }

    private ubyte[] input; // owned copy of the bytes zlib is reading

    /// Whether the stream was never opened (or closed already).
    bool isNone() const pure @safe nothrow { return zs is null; }

    /// A gzip inflate stream; throws when zlib can't start.
    static InflateStream open(string path)
    {
        import etc.c.zlib : z_stream, inflateInit2;
        // zlib's C API writes only within the caller's buffers; the stream
        // struct is plain C data, heap-allocated so the caller holds a
        // pointer, not the raw struct.
        auto p = () @trusted {
            auto z = new z_stream;
            if (inflateInit2(z, 15 + 16) != 0 /* Z_OK */)
                throw new Exception("inflate init failed for " ~ path);
            return cast(void*) z;
        }();
        return InflateStream(p);
    }

    /// End the zlib stream (idempotent).
    void close()
    {
        import etc.c.zlib : z_stream, inflateEnd;
        if (zs is null) return;
        // inflateEnd touches only the stream struct.
        () @trusted { inflateEnd(cast(z_stream*) zs); }();
        zs = null;
    }

    /// Compressed bytes still waiting to be consumed.
    uint availIn()
    {
        import etc.c.zlib : z_stream;
        if (zs is null) return 0;
        // Reads one field of the C struct (zs checked non-null above).
        return (() @trusted => (cast(z_stream*) zs).avail_in)();
    }

    /// Room left in the last output buffer.
    uint availOut()
    {
        import etc.c.zlib : z_stream;
        if (zs is null) return 0;
        // Reads one field of the C struct (zs checked non-null above).
        return (() @trusted => (cast(z_stream*) zs).avail_out)();
    }

    /// Point the stream at the next compressed bytes. They are copied into
    /// a buffer the stream owns, so zlib never keeps a pointer into the
    /// caller's (possibly short-lived) memory between calls. At most
    /// `uint.max` bytes are taken; throws on an unopened stream.
    void feed(scope const(ubyte)[] data)
    {
        import etc.c.zlib : z_stream;
        if (zs is null) throw new Exception("inflate: stream not open");
        immutable n = data.length > uint.max ? uint.max : cast(uint) data.length;
        if (input.length < n) input = new ubyte[](n);
        input[0 .. n] = data[0 .. n];
        // next_in points at the stream's own GC buffer, which lives as long
        // as this struct (and is only replaced by a later feed that resets
        // next_in); avail_in never exceeds its length.
        () @trusted {
            auto z = cast(z_stream*) zs;
            z.next_in = input.ptr;
            z.avail_in = n;
        }();
    }

    /// Inflate into `buf` (at most `uint.max` bytes of it); the filled size
    /// is `min(buf.length, uint.max) - availOut`. Throws on an unopened
    /// stream.
    Rc inflateInto(scope ubyte[] buf)
    {
        import etc.c.zlib : z_stream, inflate, Z_NO_FLUSH, Z_STREAM_END, Z_OK, Z_BUF_ERROR;
        if (zs is null) throw new Exception("inflate: stream not open");
        immutable n = buf.length > uint.max ? uint.max : cast(uint) buf.length;
        // zlib writes only within buf[0 .. n], n <= buf.length; next_out is
        // cleared before returning so no pointer into buf outlives the call.
        auto rc = () @trusted {
            auto z = cast(z_stream*) zs;
            z.next_out = buf.ptr;
            z.avail_out = n;
            auto r = inflate(z, Z_NO_FLUSH);
            z.next_out = null;
            return r;
        }();
        if (rc == Z_STREAM_END) return Rc.streamEnd;
        if (rc == Z_OK || rc == Z_BUF_ERROR) return Rc.ok;
        return Rc.error;
    }

    /// zlib's error text after `Rc.error`.
    string errorMessage()
    {
        import etc.c.zlib : z_stream;
        import core.stdc.string : strlen;
        if (zs is null) return "stream not open";
        // msg is a NUL-terminated C string owned by zlib; copied here.
        auto msg = (() @trusted => (cast(z_stream*) zs).msg)();
        if (msg is null) return "corrupt stream";
        // strlen counts the NUL terminator zlib guarantees.
        return (() @trusted => msg[0 .. strlen(msg)].idup)();
    }
}

/// The mode `open(2)` gives a new file created with 0666: 0666 less the
/// process umask, read once at startup (reading it means setting it, which
/// is only safe before other threads exist).
immutable uint newFileMode;

// Safe: umask(2) takes and returns a plain mode, touching no memory.
shared static this() @trusted
{
    import core.sys.posix.sys.stat : umask;
    import std.conv : octal;
    auto old = umask(0);
    umask(old);
    newFileMode = octal!666 & ~uint(old);
}

/// `stat(2)`'s `st_mode` for `path`; false when the path can't be stat'ed.
bool statMode(string path, out uint mode) @trusted
{
    import core.sys.posix.sys.stat : stat, stat_t;
    import std.string : toStringz;
    stat_t st;
    if (stat(path.toStringz, &st) != 0) return false;
    mode = st.st_mode;
    return true;
}

/// Create the directory `path` (absolute) as 0700 if absent and report
/// whether it is a private directory owned by `uid`: a real directory (rwx
/// for its owner, no group/other bits). Every component is opened with
/// `O_NOFOLLOW` from `/` and the last one is made with `mkdirat` on its
/// parent's descriptor, so a symlink anywhere in `path` (an ancestor a
/// sandboxed command swapped in, not only the final component) makes this
/// fail instead of creating a directory elsewhere (issue #434). Callers
/// canonicalise trusted system symlinks (macOS `/tmp`, `/var`) first.
bool makePrivateDirNoFollow(string path, uint uid) @trusted nothrow
{
    import core.sys.posix.fcntl : open, openat, O_RDONLY, O_NOFOLLOW, O_NONBLOCK;
    import core.sys.posix.sys.stat : mkdirat, fstat, stat_t, S_IFMT, S_IFDIR;
    import core.sys.posix.unistd : close;
    import core.stdc.errno : errno, EEXIST;
    import std.string : toStringz;
    import std.conv : octal;
    if (path.length == 0 || path[0] != '/') return false;
    string[] parts;
    size_t from = 0;
    foreach (j; 0 .. path.length + 1)
        if (j == path.length || path[j] == '/')
        {
            if (j > from) parts ~= path[from .. j];
            from = j + 1;
        }
    if (parts.length == 0) return false;
    foreach (c; parts) if (c == "." || c == "..") return false;
    // O_NONBLOCK: a FIFO planted in the path must not hang the open; a
    // non-directory fails the next openat (ENOTDIR) or the final S_IFDIR check.
    // Walk with O_PATH on Linux: a lookup needs only search permission,
    // not read, so an ancestor a Landlock sandbox lets us traverse but not
    // list (`/`, `/home` in a worker sandbox, issue #543) is still reached.
    version (linux)
    {
        import core.sys.posix.fcntl : O_DIRECTORY;
        enum int O_PATH = 0x200000; // x86_64, aarch64 and most Linux ABIs
        // O_DIRECTORY: O_PATH | O_NOFOLLOW would open a symlink itself;
        // requiring a directory makes it fail ENOTDIR so the ownership check
        // below still decides whether to follow it.
        enum flags = O_PATH | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK;
    }
    else
        enum flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK;
    int fd = open("/", flags);
    if (fd < 0) return false;
    foreach (i, c; parts)
    {
        auto cz = c.toStringz;
        if (i + 1 == parts.length && mkdirat(fd, cz, octal!700) != 0 && errno != EEXIST)
        {
            close(fd);
            return false;
        }
        immutable next = openat(fd, cz, flags);
        close(fd);
        if (next < 0) return false; // missing, not a directory, or a symlink
        fd = next;
    }
    scope (exit) close(fd);
    stat_t st;
    if (fstat(fd, &st) != 0) return false;
    return (st.st_mode & S_IFMT) == S_IFDIR && st.st_uid == uid && (st.st_mode & octal!777) == octal!700;
}

/// `write(2)` of (a prefix of) `data`; returns the bytes written or -1.
ptrdiff_t writeFd(int fd, scope const(ubyte)[] data) @trusted
{
    import core.sys.posix.unistd : write;
    return write(fd, data.ptr, data.length);
}

/// `dup(2)`; the new fd or -1.
int dupFd(int fd) @trusted nothrow @nogc
{
    import core.sys.posix.unistd : dup;
    return dup(fd);
}

/// `dup2(2)`; `to` or -1.
int dup2Fd(int from, int to) @trusted nothrow @nogc
{
    import core.sys.posix.unistd : dup2;
    return dup2(from, to);
}

/// `close(2)`; 0 or -1.
int closeFd(int fd) @trusted nothrow @nogc
{
    import core.sys.posix.unistd : close;
    return close(fd);
}

/// `pipe(2)` into `fds` (read end, write end); 0 or -1.
int pipeFds(ref int[2] fds) @trusted nothrow @nogc
{
    import core.sys.posix.unistd : pipe;
    return pipe(fds);
}

import core.sys.posix.termios : termios;
/// `tcgetattr(3)` into `t`; false on error (not a terminal).
bool tcGet(int fd, out termios t) @trusted nothrow @nogc
{
    import core.sys.posix.termios : tcgetattr;
    return tcgetattr(fd, &t) == 0;
}

/// `tcsetattr(3)` with `TCSANOW`; false on error.
bool tcSet(int fd, const ref termios t) @trusted nothrow @nogc
{
    import core.sys.posix.termios : tcsetattr, TCSANOW;
    return tcsetattr(fd, TCSANOW, &t) == 0;
}

/// A C signal handler. It runs asynchronously, so it is @system and must
/// only touch atomics and async-signal-safe calls.
alias SignalHandler = extern (C) void function(int) nothrow @nogc @system;

/// Install `handler` for `sig` with `sigaction(2)` (empty mask, no flags).
void onSignal(int sig, SignalHandler handler) @trusted nothrow @nogc
{
    import core.sys.posix.signal : sigaction, sigaction_t, sigemptyset;
    sigaction_t sa;
    sa.sa_handler = handler;
    sigemptyset(&sa.sa_mask);
    sigaction(sig, &sa, null);
}

private extern (C) int setsid() nothrow @nogc @system;

/// `Config.preExecFunction` for every command run on someone's behalf (bash
/// tool, background process, hook, key or secret command, ssh link): it
/// leads a session of its own and starts with the normal signal setup. An
/// ignored signal and the signal mask survive `exec`, so without this a
/// command inherits what nano-coder's parent ignored: node ignores SIGPIPE
/// and SIGXFSZ, and `yes | head -1` then fails with "Broken pipe" instead
/// of ending quietly (issue #690). SIGHUP and the like are left alone, so
/// `nohup nano-coder` still covers its commands.
bool commandChildSetup() @trusted nothrow @nogc
{
    // Runs in the forked child, on its only thread, just before `exec`: all
    // the calls are async-signal-safe, and `none` is a local.
    import core.sys.posix.signal : pthread_sigmask, sigemptyset, signal, sigset_t, SIG_DFL, SIG_SETMASK, SIGPIPE, SIGXFSZ;
    setsid();
    signal(SIGPIPE, SIG_DFL);
    signal(SIGXFSZ, SIG_DFL);
    sigset_t none;
    sigemptyset(&none);
    pthread_sigmask(SIG_SETMASK, &none, null);
    return true;
}

/// Restore `sig`'s default action and raise it: die of the signal as if it
/// had never been handled. Async-signal-safe.
void raiseDefault(int sig) @trusted nothrow @nogc
{
    import core.sys.posix.signal : raise, signal, SIG_DFL;
    signal(sig, SIG_DFL);
    raise(sig);
}

/// An `atexit(3)` handler.
alias ExitHandler = extern (C) void function() nothrow @system;

/// `atexit(3)`.
void atExit(ExitHandler f) @trusted nothrow @nogc
{
    import core.stdc.stdlib : atexit;
    atexit(f);
}

/// A `__gshared` value of a plain struct, read and written through @safe
/// code as `name` (getter and setter) over the storage `name_`. A struct copy
/// is not atomic, so this is only for state touched by one thread (or set
/// before the others start); keep anything shared across threads atomic.
mixin template GsharedValue(T, string name)
{
    mixin("private __gshared T " ~ name ~ "_;");
    // `@trusted`: plain loads and stores of the storage above (see the doc).
    mixin("@property T " ~ name ~ "() @trusted nothrow @nogc { return " ~ name ~ "_; }");
    // `@trusted`: the matching store.
    mixin("@property void " ~ name ~ "(T v) @trusted nothrow @nogc { " ~ name ~ "_ = v; }");
}

/// Line-buffer `stdout` (`setvbuf(_IOLBF)`), so a pipe gets whole lines.
void lineBufferStdout() @trusted
{
    import std.stdio : stdout;
    import core.stdc.stdio : _IOLBF;
    stdout.setvbuf(4096, _IOLBF);
}

/// Set by `beginForcedExit`: from then on `writeAllFd` never blocks for
/// long, so a forced exit cannot hang on a full PTY buffer or a stopped
/// reader (issue #499).
private shared bool forcedExit_;
/// Set once a bounded write timed out: later writes try once, without waiting.
private shared bool exitWriteStalled_;

/// How long one bounded write waits for the terminal to accept output
/// before the exit path gives up on it.
enum int forcedExitWriteWaitMs = 100;

/// Switches every later `writeAllFd` to bounded mode for the forced-exit
/// path: writes are non-blocking and wait at most `forcedExitWriteWaitMs`
/// in total for the fd to drain, then drop the rest. Async-signal-safe.
void beginForcedExit() nothrow @nogc
{
    import core.atomic : atomicStore;
    atomicStore(forcedExit_, true);
}

/// Slots for `prepareBoundedWrites`: fd `boundedSrc_[i]` (or -1) writes
/// through `boundedShadow_[i]`, its own non-blocking open file description.
private enum boundedSlots = 4;
private shared int[boundedSlots] boundedSrc_ = [-1, -1, -1, -1];
private shared int[boundedSlots] boundedShadow_ = [-1, -1, -1, -1];

/// Opens a private non-blocking open file description of what `fd` refers
/// to (the terminal device by name, or on Linux `/proc/self/fd/N`) and
/// registers it, so `writeBoundedFd(fd, …)` can write without ever blocking
/// and without touching the flags of the description other threads share:
/// `poll` reporting `POLLOUT` reserves no space, so a concurrent writer can
/// fill the buffer before a blocking `write` (issue #499). Call it outside
/// signal handlers (`ttyname_r` is not async-signal-safe), again whenever
/// `fd` is pointed elsewhere. Returns whether a shadow is now registered.
bool prepareBoundedWrites(int fd) @trusted nothrow @nogc
{
    import core.sys.posix.unistd : isatty, ttyname_r, close;
    import core.sys.posix.fcntl : open, fcntl, F_SETFD, FD_CLOEXEC, O_WRONLY, O_NONBLOCK, O_NOCTTY;
    import core.atomic : atomicLoad, atomicStore;
    import core.stdc.stdio : snprintf;
    // ttyname_r/snprintf write only into the stack buffer `path`, which is
    // NUL-terminated before `open` reads it; the fds are plain ints.
    char[256] path = 0;
    bool named;
    // Only terminals, pipes and sockets can block. A regular file reopened
    // by name would start at offset 0 without O_APPEND and overwrite what
    // `2>err.log` / `2>>err.log` already holds, so it keeps its own fd.
    import core.sys.posix.sys.stat : fstat, stat_t, S_IFMT, S_IFCHR, S_IFIFO, S_IFSOCK;
    stat_t st;
    immutable kind = fstat(fd, &st) == 0 ? (st.st_mode & S_IFMT) : 0;
    immutable shadowable = kind == S_IFCHR || kind == S_IFIFO || kind == S_IFSOCK;
    if (shadowable && isatty(fd) && ttyname_r(fd, path.ptr, path.length - 1) == 0) named = true;
    else if (shadowable)
    {
        version (linux)
            named = snprintf(path.ptr, path.length, "/proc/self/fd/%d", fd) > 0;
    }
    immutable shadow = named ? open(path.ptr, O_WRONLY | O_NONBLOCK | O_NOCTTY) : -1;
    if (shadow >= 0) fcntl(shadow, F_SETFD, FD_CLOEXEC);
    size_t slot = boundedSlots;
    foreach (i; 0 .. boundedSlots)
        if (atomicLoad(boundedSrc_[i]) == fd) { slot = i; break; }
    if (slot == boundedSlots)
        foreach (i; 0 .. boundedSlots)
            if (atomicLoad(boundedSrc_[i]) == -1) { slot = i; break; }
    if (slot == boundedSlots) { if (shadow >= 0) close(shadow); return false; }
    // A replaced shadow is not closed: a concurrent writer may still hold
    // it, and a closed number could be reused. One fd per re-point.
    atomicStore(boundedShadow_[slot], shadow);
    atomicStore(boundedSrc_[slot], shadow >= 0 ? fd : -1);
    return shadow >= 0;
}

/// The registered non-blocking shadow of `fd`, or -1. Async-signal-safe.
private int boundedShadow(int fd) nothrow @nogc
{
    import core.atomic : atomicLoad;
    foreach (i; 0 .. boundedSlots)
        if (atomicLoad(boundedSrc_[i]) == fd) return atomicLoad(boundedShadow_[i]);
    return -1;
}

/// Writes `s` to `fd` without blocking past `waitMs` in total, against ONE
/// monotonic deadline (retries, short writes and `EINTR` never restart the
/// budget). When `prepareBoundedWrites(fd)` registered a shadow, the write
/// goes through that private non-blocking description, so `EAGAIN` (a
/// concurrent writer filled the buffer) just waits for the deadline and
/// nothing can block. Without one, it `poll`s before each small chunk; that
/// fallback can still block if another writer fills the buffer between the
/// poll and the write. The fd's own flags are never changed. Returns the
/// bytes written; fewer than `s.length` means the fd did not drain in time.
/// Async-signal-safe.
size_t writeBoundedFd(int fd, scope const(char)[] s, int waitMs) @trusted nothrow @nogc
{
    import core.sys.posix.unistd : write;
    import core.sys.posix.poll : poll, pollfd, POLLOUT;
    import core.stdc.errno : errno, EINTR, EAGAIN, EWOULDBLOCK;
    // poll/write/clock_gettime on a caller-owned fd with a pointer into the
    // live slice `s`; no D memory is retained.
    immutable shadow = boundedShadow(fd);
    immutable out_ = shadow >= 0 ? shadow : fd;
    // Without a shadow: a chunk no larger than the smallest PIPE_BUF (512).
    immutable size_t chunk = shadow >= 0 ? size_t.max : 256;
    immutable deadline = monoMs() + (waitMs > 0 ? waitMs : 0);
    size_t done;
    bool mustPoll = shadow < 0;
    bool first = true;
    while (done < s.length)
    {
        immutable now = monoMs();
        immutable left = deadline > now ? cast(int)(deadline - now) : 0;
        // Past the deadline only the first attempt runs: an always-writable
        // fd must not keep a large write going beyond `waitMs`.
        if (left == 0 && !first) break;
        first = false;
        if (mustPoll)
        {
            pollfd p = pollfd(out_, POLLOUT, 0);
            immutable r = poll(&p, 1, left);
            if (r < 0 && errno == EINTR) { if (left == 0) break; continue; }
            if (r <= 0 || !(p.revents & POLLOUT)) break;
        }
        immutable len = s.length - done < chunk ? s.length - done : chunk;
        auto n = write(out_, s.ptr + done, len);
        if (n > 0) { done += n; mustPoll = shadow < 0; continue; }
        if (n < 0 && errno == EINTR && left > 0) continue;
        if (n < 0 && shadow >= 0 && (errno == EAGAIN || errno == EWOULDBLOCK) && left > 0)
        { mustPoll = true; continue; }
        break;
    }
    return done;
}

/// Monotonic milliseconds for `writeBoundedFd`'s deadline. Read straight
/// from `MonoTime` (a clock syscall, no allocation or lock), not the faked
/// `nano.clock`, because a signal handler calls this.
private long monoMs() nothrow @nogc
{
    import core.time : MonoTime;
    return MonoTime.currTime.ticks / (MonoTime.ticksPerSecond / 1000);
}

/// `write(2)` all of `s`, retrying short writes; stops at the first error.
/// After `beginForcedExit` the write is bounded (see `writeBoundedFd`).
void writeAllFd(int fd, scope const(char)[] s) @trusted nothrow @nogc
{
    import core.sys.posix.unistd : write;
    import core.atomic : atomicLoad, atomicStore;
    if (atomicLoad(forcedExit_))
    {
        immutable wait = atomicLoad(exitWriteStalled_) ? 0 : forcedExitWriteWaitMs;
        if (writeBoundedFd(fd, s, wait) < s.length) atomicStore(exitWriteStalled_, true);
        return;
    }
    while (s.length)
    {
        auto n = write(fd, s.ptr, s.length);
        if (n <= 0) return;
        s = s[n .. $];
    }
}

/// `read(2)` into `buf`; returns the bytes read, 0 at EOF, or -1. A read
/// interrupted by a signal (EINTR, e.g. Ctrl-C cancelling a turn) is
/// retried, so callers never mistake an interruption for end of input.
ptrdiff_t readFd(int fd, scope ubyte[] buf) @trusted
{
    import core.stdc.errno : errno, EINTR;
    import core.sys.posix.unistd : read;
    for (;;)
    {
        immutable n = read(fd, buf.ptr, buf.length);
        if (n >= 0 || errno != EINTR) return n;
    }
}

/// `kill(2)` (a negative `pid` signals the process group).
int killPid(int pid, int sig) @trusted nothrow @nogc
{
    import core.sys.posix.signal : kill;
    return kill(pid, sig);
}

/// Whether child `pid` has exited, WITHOUT reaping it (`waitid` with
/// `WNOWAIT`): the zombie keeps its pid reserved, so the caller can still
/// signal the child's session or group without hitting a reused pid. True
/// also when `pid` is no waitable child (nothing left to wait for).
bool exitedUnreaped(int pid) @trusted nothrow @nogc
{
    import core.sys.posix.sys.wait : waitid, idtype_t, WEXITED, WNOHANG, WNOWAIT;
    import core.sys.posix.signal : siginfo_t;
    // druntime's Darwin siginfo_t is 72 bytes but the kernel writes 104:
    // pad it so waitid can't overrun the stack.
    static struct Padded { siginfo_t info; ubyte[64] slack; }
    Padded b;
    // waitid writes only into `b`, which is large enough for any platform's
    // siginfo_t; WNOWAIT leaves the child waitable.
    if (waitid(idtype_t.P_PID, pid, &b.info, WEXITED | WNOHANG | WNOWAIT) != 0)
        return true;
    return b.info.si_pid == pid;
}

/// Per-child kernel counters, including descendants the child waited for.
struct ChildUsage
{
    long userUs, systemUs, maxRssBytes;
    int exitCode;
    bool measured;
}

private alias UsageRecord = imported!"core.sys.posix.sys.resource".rusage;
private extern (C) int wait4(int pid, int* status, int flags, UsageRecord* usage) nothrow @nogc;

/// The kernel writes only the local status and platform rusage; neither pointer escapes.
ChildUsage reapWithUsage(int pid, bool block) @trusted nothrow @nogc
{
    import core.sys.posix.sys.wait : WNOHANG, WIFEXITED, WEXITSTATUS, WIFSIGNALED, WTERMSIG;
    import core.stdc.errno : errno, EINTR;
    if (pid <= 0) return ChildUsage.init;
    UsageRecord usage;
    int status;
    for (;;)
    {
        auto got = wait4(pid, &status, block ? 0 : WNOHANG, &usage);
        if (got < 0 && errno == EINTR) continue;
        if (got != pid) return ChildUsage.init;
        if (WIFEXITED(status) || WIFSIGNALED(status)) break;
        if (!block) return ChildUsage.init;
    }
    version (OSX) long rss = usage.ru_opaque[0]; // Darwin's first long after the timevals is ru_maxrss, bytes.
    else long rss = usage.ru_maxrss * 1024L; // Linux reports KiB.
    return ChildUsage(usage.ru_utime.tv_sec * 1_000_000L + usage.ru_utime.tv_usec,
        usage.ru_stime.tv_sec * 1_000_000L + usage.ru_stime.tv_usec, rss,
        WIFEXITED(status) ? WEXITSTATUS(status) : -WTERMSIG(status), true);
}

/// Reap `pid` if it is an exited child of this process (`wait4` with
/// `WNOHANG`): true when it was reaped. A child adopted from a previous
/// session (after `/resume` or an exec) has no `Pid` handle, so without this
/// it would stay a zombie that looks alive.
bool reapExitedChild(int pid) nothrow @nogc
{
    return reapWithUsage(pid, false).measured;
}

/// `killpg(2)`.
int killGroup(int pgrp, int sig) @trusted
{
    import core.sys.posix.signal : killpg;
    return killpg(pgrp, sig);
}

/// `realpath(3)`: the canonical absolute path, or null when it can't be resolved.
string realPath(string path)
{
    int err;
    return realPath(path, err);
}

/// `realPath`, with the errno of a failure in `err` (0 on success), so a
/// caller can tell a missing path from one it can't reach.
string realPath(string path, out int err) @trusted
{
    import core.stdc.errno : errno;
    import core.sys.posix.stdlib : realpath;
    import core.stdc.stdlib : free;
    import std.string : fromStringz, toStringz;
    auto p = realpath(path.toStringz, null);
    if (p is null) { err = errno; return null; }
    scope (exit) free(p);
    return p.fromStringz.idup;
}

import std.file : DirEntry, SpanMode;
/// `std.file.dirEntries` collected into an array (see `eachDirEntry`).
/// Throws `FileException` as `dirEntries` does.
DirEntry[] listDir(string dir, SpanMode mode, bool followSymlink = false)
{
    DirEntry[] r;
    eachDirEntry(dir, (ref DirEntry e) { r ~= e; return true; }, mode, followSymlink);
    return r;
}

/// Visit the entries of `dir` lazily (no array of the whole listing):
/// `onEntry` returns false to stop early, so a caller can bound and cancel
/// the enumeration of a huge flat directory. Throws `FileException` as
/// `dirEntries` does. Phobos marks the iterator @system only for its
/// reference-counted handle; the entries themselves are plain values.
void eachDirEntry(string dir, scope bool delegate(ref DirEntry) @safe onEntry,
    SpanMode mode = SpanMode.shallow, bool followSymlink = false) @trusted
{
    import std.file : dirEntries;
    foreach (DirEntry e; dirEntries(dir, mode, followSymlink))
        if (!onEntry(e)) return;
}

/// Make `fd` non-blocking (`fcntl(F_SETFL, … | O_NONBLOCK)`).
void setNonBlocking(int fd)
{
    import core.sys.posix.fcntl : F_GETFL, F_SETFL, O_NONBLOCK;
    addFdFlag(fd, F_GETFL, F_SETFL, O_NONBLOCK);
}

/// `write(2)` of (a prefix of) `data` to a pipe or socket whose reader may be
/// gone: that is -1 with `errno` EPIPE and never raises SIGPIPE. The
/// process's own handling of SIGPIPE (the reaping handler) is left alone.
ptrdiff_t writeNoSigpipe(int fd, scope const(ubyte)[] data) @trusted nothrow @nogc
{
    import core.stdc.errno : EINTR, EPIPE, errno;
    import core.sys.posix.unistd : write;
    // `write` reads only the live slice `data`; the signal calls read and
    // write only the locals here, and the caller's mask is put back.
    version (OSX)
    {
        // macOS sends a pipe's SIGPIPE to the process, not to the writing
        // thread, so a thread's mask can't hold it back; the fd's flag can.
        enum F_SETNOSIGPIPE = 73;
        fcntlInt(fd, F_SETNOSIGPIPE, 1);
        return write(fd, data.ptr, data.length);
    }
    else
    {
        import core.sys.posix.signal : pthread_sigmask, sigaddset, sigemptyset, sigismember, sigpending,
            sigset_t, sigtimedwait, SIG_BLOCK, SIG_SETMASK, SIGPIPE;
        import core.sys.posix.time : timespec;
        sigset_t pipe, old, waiting;
        sigemptyset(&pipe);
        sigaddset(&pipe, SIGPIPE);
        sigemptyset(&waiting);
        sigpending(&waiting);
        // One already pending is somebody else's: it stays.
        immutable before = sigismember(&waiting, SIGPIPE) == 1;
        pthread_sigmask(SIG_BLOCK, &pipe, &old);
        immutable n = write(fd, data.ptr, data.length);
        immutable err = errno;
        if (n < 0 && err == EPIPE && !before)
        {
            timespec now;
            while (sigtimedwait(&pipe, null, &now) < 0 && errno == EINTR) {}
        }
        pthread_sigmask(SIG_SETMASK, &old, null);
        errno = err;
        return n;
    }
}

import core.sys.posix.poll : pollfd;
/// `poll(2)` on `fds`; returns the ready count, 0 on timeout, or -1.
int pollFds(scope pollfd[] fds, int timeoutMs) @trusted
{
    import core.sys.posix.poll : poll, nfds_t;
    return poll(fds.ptr, cast(nfds_t) fds.length, timeoutMs);
}

// druntime's Condition and Thread methods carry no attributes, so they are
// @system; they only take the object's own lock and state.
import core.sync.condition : Condition;
import core.thread : Thread;

/// `t.isRunning`.
bool threadRunning(Thread t) @trusted { return t.isRunning; }

/// Run `dg` with SIGPIPE ignored, restoring the previous handler after (so a
/// child that exits early, like a pager, can't kill the process).
T withSigpipeIgnored(T)(scope T delegate() @safe dg) @trusted
{
    import core.sys.posix.signal : signal, SIGPIPE, SIG_IGN;
    auto old = signal(SIGPIPE, SIG_IGN);
    scope (exit) signal(SIGPIPE, old);
    return dg();
}

import std.process : Pid;
import core.sys.posix.signal : SIGKILL;
/// Send `sig` (SIGKILL by default) to `pid`. SIGKILL is for a caller that gave
/// up on it and reaps it next: a child can ignore SIGTERM, and the `wait` would
/// then block for as long as it runs. Send SIGTERM first when the child may
/// need to clean up its own children. `std.process.kill` is @system only
/// because of the `Pid` class handle; the signal goes to the pid it holds.
void killProcess(Pid pid, int sig = SIGKILL) @trusted
{
    import std.process : kill;
    kill(pid, sig);
}

unittest // a child that ignores SIGTERM can be killed and reaped at once (issue #694)
{
    import core.sys.posix.signal : SIGKILL;
    import std.process : pipe, spawnProcess, wait;
    auto p = pipe();
    auto pid = spawnProcess(["sh", "-c", "trap '' TERM; echo ready; exec sleep 30"], File("/dev/null", "r"), p.writeEnd);
    p.writeEnd.close();
    ubyte[16] buf;
    assert(readFd(p.readEnd.fileno, buf[]) > 0, "the trap is set");
    killProcess(pid);
    assert(wait(pid) == -SIGKILL);
}

/// How long a timed-out child (the Herdr CLI, a skills git) gets after SIGTERM to clean up its own
/// children before it is SIGKILLed.
enum stopGrace = imported!"core.time".msecs(500);

/// Stop and reap a timed-out child: SIGTERM first, so a wrapper can kill and
/// reap what it started, then SIGKILL after `grace` if it ignores that,
/// so the reap can't block for as long as it runs.
void stopChild(Pid pid, Duration grace = stopGrace)
{
    import core.sys.posix.signal : SIGTERM;
    import std.process : tryWait, wait;
    import nano.clock : monoNow, sleepFor;
    import core.time : msecs;
    killProcess(pid, SIGTERM);
    immutable graceEnd = monoNow + grace;
    while (!tryWait(pid).terminated)
    {
        if (monoNow >= graceEnd)
        {
            killProcess(pid);
            wait(pid);
            return;
        }
        sleepFor(10.msecs);
    }
}

unittest // a timed-out wrapper gets SIGTERM first and can reap its child; one ignoring it is SIGKILLed
{
    import std.process : pipe, spawnProcess;
    import std.file : exists, remove, tempDir;
    import std.path : buildPath;
    import std.conv : text;
    import core.thread : getpid;
    import core.time : seconds, msecs;
    auto marker = buildPath(tempDir, text("nano-herdr-stop-", getpid()));
    scope (exit) if (marker.exists) remove(marker);
    auto p = pipe();
    auto pid = spawnProcess(["sh", "-c", `sleep 30 & c=$!; trap 'kill $c; wait $c; : > "$0"; exit 0' TERM; echo ready; wait`, marker],
        File("/dev/null", "r"), p.writeEnd);
    p.writeEnd.close();
    ubyte[16] buf;
    assert(readFd(p.readEnd.fileno, buf[]) > 0);
    // Generous, so a stalled machine can't SIGKILL the wrapper before its trap
    // has run; it returns as soon as the wrapper exits.
    stopChild(pid, 20.seconds);
    assert(marker.exists, "the wrapper's TERM trap ran and reaped its child");
    auto p2 = pipe();
    auto stubborn = spawnProcess(["sh", "-c", "trap '' TERM; echo ready; exec sleep 30"], File("/dev/null", "r"), p2.writeEnd);
    p2.writeEnd.close();
    assert(readFd(p2.readEnd.fileno, buf[]) > 0);
    stopChild(stubborn, 50.msecs); // returns after the grace instead of blocking 30 s
}

/// `fsync(2)`.
int fsyncFd(int fd) @trusted nothrow @nogc
{
    import core.sys.posix.unistd : fsync;
    return fsync(fd);
}

/// `c.notify()`.
void signalOne(Condition c) @trusted { c.notify(); }
/// `c.notifyAll()`.
void signalAll(Condition c) @trusted { c.notifyAll(); }
/// `c.wait()` (the caller holds `c`'s mutex).
void waitOn(Condition c) @trusted { c.wait(); }
/// `t.join()`; rethrows what the thread threw.
void joinThread(Thread t) @trusted { t.join(); }

/// `exit(3)`: run C atexit handlers and end the process.
noreturn exitProcess(int status) @trusted
{
    import core.stdc.stdlib : exit;
    exit(status);
}

/// `_exit(2)`: end the process at once, without atexit handlers or stdio
/// flushes. For the forced exit, where another thread may hold a stdio lock
/// while blocked on a full pipe.
noreturn quickExitProcess(int status) @trusted nothrow @nogc
{
    import core.sys.posix.unistd : _exit;
    _exit(status);
}

/// `std.stdio.readln` on stdin (@system only for the `__gshared` stdin).
string stdinLine() @trusted
{
    import std.stdio : readln;
    return readln();
}

// Issue #499: a bounded write to a full pipe (no reader draining it)
// returns after the wait instead of blocking.
unittest
{
    int[2] p;
    assert(pipeFds(p) == 0);
    scope (exit) { closeFd(p[0]); closeFd(p[1]); }
    auto big = new char[1 << 20];
    big[] = 'x';
    immutable n = writeBoundedFd(p[1], big, 1);
    assert(n > 0 && n < big.length);
    // The 1 ms deadline may expire before the pipe is full; top it up with
    // zero-wait writes until one makes no progress.
    while (writeBoundedFd(p[1], big, 0) > 0) {}
    assert(writeBoundedFd(p[1], "y", 0) == 0);
    // One deadline for the whole write: a full pipe costs about waitMs, not
    // waitMs per retry.
    import core.time : MonoTime, msecs;
    immutable t0 = MonoTime.currTime;
    assert(writeBoundedFd(p[1], big, 50) == 0);
    assert(MonoTime.currTime - t0 < 1000.msecs);
    // The fd's flags are untouched (a shared descriptor stays as it was).
    import core.sys.posix.fcntl : fcntl, F_GETFL, O_NONBLOCK;
    // fcntl F_GETFL only reads the flags of the test's own pipe fd.
    assert(!((() @trusted => fcntl(p[1], F_GETFL))() & O_NONBLOCK));
}

// Issue #525: past the deadline only the first attempt runs, so a large
// write to an always-writable fd stops at one chunk instead of retrying.
unittest
{
    // An empty pipe, not /dev/null: macOS poll() reports POLLNVAL for
    // devices, so /dev/null never looks writable there.
    int[2] p;
    assert(pipeFds(p) == 0);
    scope (exit) { closeFd(p[0]); closeFd(p[1]); }
    auto big = new char[1 << 20];
    big[] = 'x';
    assert(writeBoundedFd(p[1], big, 0) == 256);
}

// Issue #499: with a registered shadow, a writer that fills the buffer
// (as a concurrent frame writer would, after any POLLOUT) cannot make a
// bounded write block, and the shared fd stays blocking.
unittest
{
    import core.sys.posix.fcntl : fcntl, F_GETFL, O_NONBLOCK;
    import core.sys.posix.stdlib : posix_openpt, grantpt, unlockpt, ptsname;
    import core.sys.posix.fcntl : open, O_RDWR, O_NOCTTY;
    import core.time : MonoTime, msecs;
    int[2] pty = [-1, -1];
    // Opens a pseudo-terminal pair owned by this test; ptsname's static
    // buffer is read once on this thread before open.
    (() @trusted {
        pty[0] = posix_openpt(O_RDWR | O_NOCTTY);
        if (pty[0] < 0 || grantpt(pty[0]) != 0 || unlockpt(pty[0]) != 0) return;
        pty[1] = open(ptsname(pty[0]), O_RDWR | O_NOCTTY);
    })();
    scope (exit) { if (pty[0] >= 0) closeFd(pty[0]); if (pty[1] >= 0) closeFd(pty[1]); }
    immutable slave = pty[1];
    if (slave < 0) return;
    assert(prepareBoundedWrites(slave));
    auto big = new char[1 << 16];
    big[] = 'x';
    // Fill the terminal buffer (nobody reads the master). Linux moves pty
    // output to the master's buffer asynchronously, so a buffer that looked
    // full can gain room a moment later: keep writing with a bound until a
    // bounded write finds no room at all. Every attempt must return in time,
    // and the loop is capped, since the master's buffer is finite.
    while (writeBoundedFd(slave, big, 0) > 0) {}
    bool full;
    foreach (_; 0 .. 10_000)
    {
        immutable t0 = MonoTime.currTime;
        immutable n = writeBoundedFd(slave, big, 20);
        assert(MonoTime.currTime - t0 < 1000.msecs);
        if (n == 0) { full = true; break; }
    }
    assert(full);
    // fcntl F_GETFL only reads the flags of the test's own pty fd.
    assert(!((() @trusted => fcntl(slave, F_GETFL))() & O_NONBLOCK));
}

// Issue #499: a regular file (redirected stderr) gets no shadow, so its
// position and append mode are kept and earlier content is not overwritten.
unittest
{
    import std.file : fwrite = write, readText, remove, tempDir;
    import std.path : buildPath;
    import core.sys.posix.fcntl : open, O_WRONLY, O_APPEND;
    auto p = buildPath(tempDir, "nano-safeio-shadow-test");
    fwrite(p, "old\n");
    scope (exit) remove(p);
    import std.string : toStringz;
    immutable cp = p.toStringz;
    // open on a NUL-terminated copy of the test's own path.
    immutable fd = (() @trusted => open(cp, O_WRONLY | O_APPEND))();
    assert(fd >= 0);
    scope (exit) closeFd(fd);
    assert(!prepareBoundedWrites(fd));
    assert(writeBoundedFd(fd, "new\n", 20) == 4);
    assert(readText(p) == "old\nnew\n");
}

unittest
{
    import std.file : write, remove, tempDir;
    import std.path : buildPath;
    auto p = buildPath(tempDir, "nano-safeio-test");
    write(p, "hi");
    scope (exit) remove(p);
    assert(readBytes(p) == cast(const(ubyte)[]) "hi");
    assert(ownText(readBytes(p)) == "hi");
    assert(stdOut.isOpen && stdErr.isOpen);
}


/// A value shared between threads that is only reachable under its lock.
/// Declare it `shared` (`shared Locked!T x = new shared Locked!T;`): the
/// compiler then rejects any access that bypasses `get`/`update`. `T` may
/// not hold unshared mutable references, so neither a copy out of `get` nor
/// anything `update` stores can alias the locked value from another thread.
import std.traits : hasUnsharedAliasing;
import core.time : Duration;
final class Locked(T) if (!hasUnsharedAliasing!T)
{
    import core.sync.mutex : Mutex;
    private T value;
    private Mutex mutex;
    private Condition changed;

    /// `@trusted`: casts away `shared` only on a freshly built object.
    this(T v = T.init) shared @trusted
    {
        auto self = cast() this;
        self.value = v;
        self.mutex = new Mutex;
        self.changed = new Condition(self.mutex);
    }

    /// A copy of the value.
    /// `@trusted`: the unshared view of `value` is used only under the lock.
    T get() shared @trusted
    {
        auto self = cast() this;
        self.mutex.lock();
        scope (exit) self.mutex.unlock();
        return self.value;
    }

    /// Run `f` on the value under the lock, and wake `await`ers. `f` is
    /// `scope`: it can't keep the reference.
    /// `@trusted`: as for `get`; the `ref` can't outlive `f` (DIP1000).
    R update(R = void)(scope R delegate(ref T) @safe f) shared @trusted
    {
        auto self = cast() this;
        self.mutex.lock();
        scope (exit) self.mutex.unlock();
        scope (exit) self.changed.notifyAll();
        return f(self.value);
    }

    /// Block until `ready(value)` holds, then run `f` under the same lock.
    /// `@trusted`: as for `update`.
    R await(R = void)(scope bool delegate(ref const T) @safe ready, scope R delegate(ref T) @safe f) shared @trusted
    {
        auto self = cast() this;
        self.mutex.lock();
        scope (exit) self.mutex.unlock();
        while (!ready(self.value)) self.changed.wait();
        scope (exit) self.changed.notifyAll();
        return f(self.value);
    }

    /// `await` with a bound: false when `timeout` lapses before `ready`
    /// holds (nothing run); true after running `f` under the lock.
    /// `@trusted`: as for `update`.
    bool await(R = void)(scope bool delegate(ref const T) @safe ready, scope R delegate(ref T) @safe f,
        Duration timeout) shared @trusted
    {
        import core.time : MonoTime;
        auto self = cast() this;
        self.mutex.lock();
        scope (exit) self.mutex.unlock();
        auto deadline = MonoTime.currTime + timeout;
        while (!ready(self.value))
        {
            auto left = deadline - MonoTime.currTime;
            if (left <= Duration.zero) return false;
            self.changed.wait(left);
        }
        scope (exit) self.changed.notifyAll();
        f(self.value);
        return true;
    }
}

/// A copyable, sendable handle to a `shared Locked!T` (like Rust's
/// `Arc<Mutex<T>>`), so holders needn't spell `shared` or `atomicLoad`.
struct Shared(T)
{
    import core.atomic : atomicLoad;
    private shared Locked!T impl;
    /// A new cell holding `v`.
    static Shared make(T v = T.init) { return Shared(new shared Locked!T(v)); }
    /// Whether this handle refers to a cell.
    bool opCast(B : bool)() pure const { return atomicLoad(impl) !is null; }
    /// See `Locked`.
    T get() { return atomicLoad(impl).get(); }
    /// ditto
    R update(R = void)(scope R delegate(ref T) @safe f) { return atomicLoad(impl).update!R(f); }
    /// ditto
    R await(R = void)(scope bool delegate(ref const T) @safe ready, scope R delegate(ref T) @safe f)
    {
        return atomicLoad(impl).await!R(ready, f);
    }
    /// ditto
    bool await(R = void)(scope bool delegate(ref const T) @safe ready, scope R delegate(ref T) @safe f,
        Duration timeout)
    {
        return atomicLoad(impl).await!R(ready, f, timeout);
    }
}

@safe unittest
{
    static struct S { int n; string s; }
    shared Locked!S l = new shared Locked!S(S(1, "a"));
    l.update((ref S v) { v.n++; });
    assert(l.get == S(2, "a"));
    static assert(!__traits(compiles, new shared Locked!(int[])));
}

// ---- Sendable-only threads ----------------------------------------------
//
// The "E profile": threads start only through `spawn`, which takes a plain
// `function` (no hidden closure context) and arguments that are sendable,
// and threads talk through `Channel`s of sendable values or `Locked` state.
// safer-d-check bans `new Thread` outside this module (bar a shrinking
// budget), so data shared between threads is visible in the types.

/// Whether a value of type `T` may be handed to another thread: it holds no
/// unshared mutable references (immutable, `shared` or plain data, function
/// pointers), or it is an `Isolated` whose holder gives it up. Delegates are
/// not sendable: their context can reach anything.
enum bool isSendable(T) = !hasUnsharedAliasing!T || is(T : Isolated!U, U);

/// A value with exactly one owner: nothing outside it refers to it or to
/// anything it reaches, so it may move to another thread. It can't be
/// copied, only moved (`std.algorithm.move`) or taken with `unwrap`.
struct Isolated(T)
{
    private T payload;
    @disable this(this);

    /// Claim that nothing else refers to `value` (e.g. it was just built).
    /// The compiler can't check this; safer-d-check counts every call
    /// against the `isolation` budget (safer-d.json), so each claim gets reviewed.
    static Isolated assumeIsolated(T value) pure
    {
        Isolated r;
        r.payload = value;
        return r;
    }

    /// Take the value out (the holder is left empty).
    T unwrap() pure
    {
        auto v = payload;
        payload = T.init;
        return v;
    }

    /// Make it immutable: sound because nothing else can still change it.
    /// `@trusted`: the cast is what isolation licenses (`assumeUnique`).
    immutable(T) freeze() pure @trusted
    {
        auto v = unwrap();
        return cast(immutable) v;
    }
}

/// A started thread, to wait for or poll; `join` returns what its function
/// returned (an `R`, which must be sendable).
struct Join(R)
{
    private Thread thread;
    static if (!is(R == void)) private ResultBox!R box;

    /// Wait for the thread to finish (rethrows what killed it).
    R join()
    {
        joinThread(thread);
        static if (!is(R == void)) return takeResult(box);
    }

    /// Whether the thread is still running.
    bool running() { return threadRunning(thread); }
}

/// A thread whose function returns nothing.
alias JoinHandle = Join!void;

private final class ResultBox(R) { Unqual!R value; }

/// `@trusted`: the thread wrote `box.value` before it ended, and `join`
/// waited for that (a happens-before edge), so nothing else touches it now.
private R takeResult(R)(ResultBox!R box) pure @trusted
{
    import core.lifetime : move;
    return cast(R) move(box.value);
}

/// Run `fn(args)` on a new thread. `fn` is a plain function, so it can only
/// reach what it is given (and `shared` or thread-local globals), and every
/// argument, and the result, must be sendable.
Join!R spawn(R, Args...)(R function(Args) @safe fn, auto ref Args args)
    if (allSatisfy!(isSendable, Args) && (is(R == void) || isSendable!R))
{
    return startSpawned(fn, args, false);
}

/// `spawn` for a daemon thread, which doesn't keep the process alive.
Join!R spawnDaemon(R, Args...)(R function(Args) @safe fn, auto ref Args args)
    if (allSatisfy!(isSendable, Args) && (is(R == void) || isSendable!R))
{
    return startSpawned(fn, args, true);
}

import std.meta : allSatisfy, staticMap;
import std.traits : Unqual;
// `= void`: an argument type may have no default (`@disable this()`, as
// NotNull does); each slot is filled by `moveEmplace` before any read.
private final class SpawnBox(Args...) { staticMap!(Unqual, Args) args = void; }

/// `@trusted`: the arguments (checked sendable by `spawn`) are moved into a
/// box only the new thread can reach; `shared` is stripped for the move and
/// restored for the call. `fn` is a context-free function. The result goes
/// into a box read only after `join`.
private Join!R startSpawned(R, Args...)(R function(Args) @safe fn, ref Args args, bool daemon) @trusted
{
    import core.lifetime : move, moveEmplace;
    auto box = new SpawnBox!Args;
    static foreach (i; 0 .. Args.length)
        moveEmplace(*cast(Unqual!(Args[i])*) &args[i], box.args[i]);
    Join!R h;
    static if (is(R == void))
        auto t = new Thread({ mixin("fn(" ~ callArgs!(Args.length) ~ ");"); });
    else
    {
        auto rb = h.box = new ResultBox!R;
        auto t = new Thread({ mixin("rb.value = cast(Unqual!R) fn(" ~ callArgs!(Args.length) ~ ");"); });
    }
    t.isDaemon = daemon;
    h.thread = t.start();
    return h;
}

private template callArgs(size_t n)
{
    import std.conv : to;
    enum callArgs = () {
        string r;
        foreach (i; 0 .. n) r ~= (i ? ", " : "") ~ "cast(Args[" ~ i.to!string ~ "]) move(box.args[" ~ i.to!string ~ "])";
        return r;
    }();
}

/// A handle to a `Channel`: copyable and sendable, so each thread holds its
/// own (like Rust's `Arc<Channel>`). `Chan!T.make` creates one.
struct Chan(T)
{
    import core.atomic : atomicLoad;
    private shared Channel!T impl;

    /// A new, open channel.
    static Chan make() { return Chan(new shared Channel!T); }
    /// Whether this handle refers to a channel.
    bool opCast(B : bool)() pure const { return atomicLoad(impl) !is null; }
    /// See `Channel`.
    void put(T v, bool front = false) { atomicLoad(impl).put(v, front); }
    /// ditto
    void close() { atomicLoad(impl).close(); }
    /// ditto
    bool take(out T v) { return atomicLoad(impl).take(v); }
    /// ditto
    bool tryTake(out T v) { return atomicLoad(impl).tryTake(v); }
    /// ditto
    void edit(scope void delegate(ref T[]) @safe f) { atomicLoad(impl).edit(f); }
}

/// A blocking queue of sendable values between threads, closable. Use it
/// through `Chan`.
final class Channel(T) if (!hasUnsharedAliasing!T)
{
    import core.sync.mutex : Mutex;
    private Mutex lock;
    private Condition ready;
    private T[] items;
    private bool closed;

    /// `@trusted`: initialises the fresh object's own lock.
    this() shared @trusted
    {
        auto self = cast() this;
        self.lock = new Mutex;
        self.ready = new Condition(self.lock);
    }

    /// Append `v` (or put it first); wakes one taker.
    /// `@trusted`: the unshared view is used only while holding `lock`.
    void put(T v, bool front = false) shared @trusted
    {
        auto self = cast() this;
        self.lock.lock();
        scope (exit) self.lock.unlock();
        // `~=` appends in place (amortised): `take` only slices off the
        // front, so a long backlog isn't copied on every put.
        if (front) self.items = v ~ self.items;
        else self.items ~= v;
        self.ready.notify();
    }

    /// No more values: takers drain what is left, then get false.
    /// `@trusted`: as for `put`.
    void close() shared @trusted
    {
        auto self = cast() this;
        self.lock.lock();
        scope (exit) self.lock.unlock();
        self.closed = true;
        self.ready.notifyAll();
    }

    /// Wait for the next value; false once closed and empty.
    /// `@trusted`: as for `put`.
    bool take(out T v) shared @trusted
    {
        auto self = cast() this;
        self.lock.lock();
        scope (exit) self.lock.unlock();
        while (!self.items.length && !self.closed) self.ready.wait();
        if (!self.items.length) return false;
        v = self.items[0];
        // Clear the consumed slot: the backing array outlives this slice
        // (in-place appends), so a stale copy would pin the value for the GC.
        self.items[0] = T.init;
        self.items = self.items[1 .. $];
        return true;
    }

    /// The next value if one is waiting (doesn't block).
    /// `@trusted`: as for `put`.
    bool tryTake(out T v) shared @trusted
    {
        auto self = cast() this;
        self.lock.lock();
        scope (exit) self.lock.unlock();
        if (!self.items.length) return false;
        v = self.items[0];
        // Clear the consumed slot: the backing array outlives this slice
        // (in-place appends), so a stale copy would pin the value for the GC.
        self.items[0] = T.init;
        self.items = self.items[1 .. $];
        return true;
    }

    /// Run `f` on the queued values under the lock (e.g. to reorder them).
    /// `@trusted`: as for `put`; `f` can't keep the reference (`scope`).
    void edit(scope void delegate(ref T[]) @safe f) shared @trusted
    {
        auto self = cast() this;
        self.lock.lock();
        scope (exit) self.lock.unlock();
        f(self.items);
    }
}

@safe unittest // a long backlog stays FIFO with interleaved takes and front puts
{
    auto ch = Chan!int.make;
    foreach (i; 0 .. 10_000) ch.put(i);
    int v;
    foreach (i; 0 .. 5_000) { assert(ch.take(v) && v == i); ch.put(10_000 + i); }
    ch.put(-1, true);
    assert(ch.take(v) && v == -1);
    foreach (i; 5_000 .. 15_000) assert(ch.take(v) && v == i);
    assert(!ch.tryTake(v));
}

unittest // spawn moves an Isolated, Channel carries results back
{
    static void worker(Isolated!(int[]) xs, Chan!int ch)
    {
        auto a = xs.unwrap;
        foreach (x; a) ch.put(x * 2);
        ch.close();
    }
    import core.lifetime : move;
    auto ch = Chan!int.make;
    auto xs = Isolated!(int[]).assumeIsolated([1, 2, 3]);
    auto h = spawn(&worker, move(xs), ch);
    int v, sum;
    while (ch.take(v)) sum += v;
    h.join();
    assert(sum == 12);
    static assert(isSendable!(immutable(int)[]) && isSendable!string && isSendable!(Chan!int));
    static assert(!isSendable!(int[]) && !isSendable!(void delegate()) && !isSendable!Object);
    static int add(int a, int b) { return a + b; }
    assert(spawn(&add, 2, 3).join() == 5);
    static void bad(int[] a) {}
    static assert(!__traits(compiles, spawn(&bad, [1])));
}

/// Rows and columns of the terminal on `fd` (TIOCGWINSZ), or zeros when
/// unknown. `ioctl` only writes the local `winsize`.
size_t[2] terminalSize(int fd = 1) @trusted nothrow @nogc
{
    import core.sys.posix.sys.ioctl : ioctl, winsize, TIOCGWINSZ;
    winsize ws;
    if (ioctl(fd, TIOCGWINSZ, &ws) == 0 && ws.ws_row > 0 && ws.ws_col > 0) return [ws.ws_row, ws.ws_col];
    return [0, 0];
}

/// C `strtod` (correctly rounded, unlike `std.conv.to!double`) on `text`;
/// `consumed` is how many characters it read. The string is copied to a
/// NUL-terminated buffer, and `end` only points into that copy. Pure: strtod
/// reads only its input and the C locale, which stays "C" (safer-d-check bans
/// setlocale); the errno it may set on overflow is never read.
double cStrtod(string text, out size_t consumed) pure @trusted
{
    import core.stdc.stdlib : strtod;
    import std.string : toStringz;
    alias Strtod = double function(scope const(char)*, scope char**) pure nothrow @nogc;
    auto z = text.toStringz;
    char* end;
    auto v = (cast(Strtod) &strtod)(z, &end);
    consumed = end - z;
    return v;
}

/// ditto
double cStrtod(string text) pure
{
    size_t n;
    return cStrtod(text, n);
}

import std.json : JSONValue, JSONType;
/// `v[key]` when `v` is an object holding it, else null. Phobos marks
/// `JSONValue.object` @system because it returns the AA by reference; this
/// only looks a key up and returns a pointer into the GC-owned table.
const(JSONValue)* jsonGet(return scope const ref JSONValue v, string key) pure @trusted
{
    if (v.type != JSONType.object) return null;
    return key in v.object;
}

/// A deep, mutable copy of `v`, so a `const` tree can be merged into a
/// mutable one without casting `const` away (and without the two sharing
/// subtrees). Numbers are copied as stored, never re-parsed.
JSONValue jsonCopy(const JSONValue v) pure
{
    final switch (v.type)
    {
        case JSONType.null_: return JSONValue(null);
        case JSONType.string: return JSONValue(v.str);
        case JSONType.integer: return JSONValue(v.integer);
        case JSONType.uinteger: return JSONValue(v.uinteger);
        case JSONType.float_: return JSONValue(v.floating);
        case JSONType.true_: return JSONValue(true);
        case JSONType.false_: return JSONValue(false);
        case JSONType.array:
            JSONValue[] a;
            foreach (e; v.arrayNoRef) a ~= jsonCopy(e);
            return JSONValue(a);
        case JSONType.object:
            JSONValue[string] o;
            foreach (k, e; v.objectNoRef) o[k] = jsonCopy(e);
            return JSONValue(o);
    }
}

/// A mutable deep copy of a `const` value: arrays and maps are rebuilt,
/// JSON is copied with `jsonCopy`, structs field by field. Data that is
/// already immutable (strings) is shared. This replaces `cast()` copies out
/// of `const`, which would let the copy write into the original.
U deepCopy(U)(const U v) pure
{
    import std.traits : hasIndirections, isAssociativeArray, KeyType, ValueType;
    import std.typecons : Nullable;
    static if (!hasIndirections!U) return v;
    else static if (is(U == JSONValue)) return jsonCopy(v);
    else static if (is(U == E[], E))
    {
        static if (is(E == immutable)) return v;
        else
        {
            U r;
            r.reserve(v.length);
            foreach (ref e; v) r ~= deepCopy!E(e);
            return r;
        }
    }
    else static if (isAssociativeArray!U)
    {
        U r;
        foreach (k, ref e; v) r[deepCopy!(KeyType!U)(k)] = deepCopy!(ValueType!U)(e);
        return r;
    }
    else static if (is(U == Nullable!X, X))
    {
        U r;
        if (!v.isNull) r = deepCopy!X(v.get);
        return r;
    }
    else static if (is(U == struct))
    {
        U r;
        static foreach (i; 0 .. U.tupleof.length)
            r.tupleof[i] = deepCopy!(typeof(U.tupleof[i]))(v.tupleof[i]);
        return r;
    }
    else static assert(0, "deepCopy: unsupported type " ~ U.stringof);
}

@safe unittest
{
    static struct In { int[] xs; string s; }
    static struct Out { In[] ins; string[string] m; int n; }
    const Out o = Out([In([1, 2], "a")], ["k": "v"], 3);
    auto c = deepCopy(o);
    c.ins[0].xs[0] = 9;
    assert(o.ins[0].xs[0] == 1 && c.m["k"] == "v" && c.n == 3 && c.ins[0].s == "a");
}

@safe unittest
{
    import std.json : parseJSON;
    auto src = parseJSON(`{"a":[1,2.5,"x",true,null,{"b":18446744073709551615}]}`);
    const c = src;
    auto d = jsonCopy(c);
    assert(d.toString == src.toString);
    d["a"][0] = 9;
    assert(src["a"][0].integer == 1);
}

@safe unittest
{
    import std.json : parseJSON;
    size_t n;
    assert(cStrtod("0.7") == 0.7);
    assert(cStrtod("1.5x", n) == 1.5 && n == 3);
    auto j = parseJSON(`{"a":1}`);
    assert(jsonGet(j, "a").integer == 1 && jsonGet(j, "b") is null);
    auto n1 = JSONValue(1);
    assert(jsonGet(n1, "a") is null);
}

// --- JSON text, pure -------------------------------------------------------

import std.json : JSONOptions, JSONValue;

private string jsonTextImpl(const JSONValue v, JSONOptions options, bool pretty)
{
    return pretty ? v.toPrettyString(options) : v.toString(options);
}

/// `v.toString(options)`, but `pure`, so code that serializes JSON can be.
// why: std.json's toJSON recurses through a nested function, for which D
// infers no attributes, so it isn't marked pure; it only writes to its own
// appender (floats through std.format's pure formatter) and reads no globals.
string jsonText(const JSONValue v, JSONOptions options = JSONOptions.none) pure @trusted
{
    alias Impure = string function(const JSONValue, JSONOptions, bool) @safe;
    alias Pure = string function(const JSONValue, JSONOptions, bool) pure @safe;
    return (cast(Pure) cast(Impure) &jsonTextImpl)(v, options, false);
}

/// `v.toPrettyString(options)`, pure; see `jsonText`.
// why: as for jsonText.
string jsonPretty(const JSONValue v, JSONOptions options = JSONOptions.none) pure @trusted
{
    alias Impure = string function(const JSONValue, JSONOptions, bool) @safe;
    alias Pure = string function(const JSONValue, JSONOptions, bool) pure @safe;
    return (cast(Pure) cast(Impure) &jsonTextImpl)(v, options, true);
}

/// Through a pointer, as `p.toString` reads (UFCS doesn't dereference).
string jsonText(const(JSONValue)* v, JSONOptions options = JSONOptions.none) pure
{
    return jsonText(*v, options);
}

/// ditto
string jsonPretty(const(JSONValue)* v, JSONOptions options = JSONOptions.none) pure
{
    return jsonPretty(*v, options);
}

unittest
{
    import std.json : parseJSON;
    auto v = parseJSON(`{"a":[1,2.5,"x/y"],"b":null}`);
    assert(jsonText(v) == v.toString);
    assert(jsonText(v, JSONOptions.doNotEscapeSlashes) == v.toString(JSONOptions.doNotEscapeSlashes));
    assert(jsonPretty(v) == v.toPrettyString);
}

// Bytes to text. Viewing bytes as `char` skips UTF-8 validation, so bad
// input would become a `string` that throws wherever it is next decoded.
// These are the casts between the two; the rest of the code goes through
// them (text to bytes is `std.string.representation`, which needs no cast).

/// `b` as text, checked: throws `UTFException` at the first invalid byte.
/// The result aliases `b`.
inout(char)[] utf8View(return scope inout(ubyte)[] b) pure
{
    import std.utf : validate;
    auto s = cast(inout(char)[]) b;
    validate(s);
    return s;
}

/// `b` copied into a `string`, checked like `utf8View`.
string utf8Text(scope const(ubyte)[] b) pure
{
    return utf8View(b).idup;
}

/// `b` copied into a `string`, each invalid byte replaced with U+FFFD.
string lossyText(scope const(ubyte)[] b) pure
{
    import std.utf : decode, UTFException;
    import std.array : appender;
    auto s = cast(const(char)[]) b;
    auto o = appender!string;
    size_t i = 0;
    while (i < s.length)
    {
        if (s[i] < 0x80) { o.put(s[i]); ++i; continue; }
        size_t j = i;
        try { decode(s, j); o.put(s[i .. j]); i = j; }
        catch (UTFException) { o.put("\uFFFD"); ++i; }
    }
    return o[];
}

/// `b` as `char`s without validation, for byte-level scanning (searching
/// for ASCII delimiters) whose pieces are validated or treated as bytes
/// afterwards. Never let the result escape as a `string`.
inout(char)[] asChars(return scope inout(ubyte)[] b) pure nothrow @nogc
{
    return cast(inout(char)[]) b;
}

/// `s` as bytes owned by the caller: a mutable copy.
ubyte[] bytesOf(scope const(char)[] s) pure nothrow
{
    import std.string : representation;
    return s.representation.dup;
}

unittest
{
    import std.exception : assertThrown;
    import std.utf : UTFException;
    import std.string : representation;
    assert(utf8Text("héllo".representation) == "héllo");
    assertThrown!UTFException(utf8Text([0x61, 0xff, 0x62]));
    assert(lossyText([0x61, 0xff, 0x62]) == "a\uFFFDb");
    assert(lossyText("€".representation) == "€");
    ubyte[] m = [0x68, 0x69];
    char[] v = utf8View(m);
    assert(v == "hi");
    assert(bytesOf("hi") == [0x68, 0x69]);
}

/// Reads a whole JSON number that may be tagged either `integer` or
/// `uinteger` (std.json uses the latter for values > long.max and for
/// `JSONValue(1u)`). Reading `.integer` on a `uinteger` throws, so every
/// site that accepts both tags must go through here. Returns false for
/// non-integral types and for negative values.
bool jsonUnsigned(const JSONValue v, out ulong r) pure @safe
{
    if (v.type == JSONType.uinteger) { r = v.uinteger; return true; }
    if (v.type == JSONType.integer && v.integer >= 0) { r = cast(ulong) v.integer; return true; }
    return false;
}

/// Reads a whole JSON number of either tag as a `long`; false for
/// non-integral types and for a `uinteger` above `long.max`.
bool jsonSigned(const JSONValue v, out long r) pure @safe
{
    if (v.type == JSONType.integer) { r = v.integer; return true; }
    if (v.type == JSONType.uinteger && v.uinteger <= long.max) { r = cast(long) v.uinteger; return true; }
    return false;
}

/// A whole JSON number (either tag) as a double; NaN for other types.
double jsonWholeAsDouble(const JSONValue v) pure @safe
{
    if (v.type == JSONType.uinteger) return double(v.uinteger);
    if (v.type == JSONType.integer) return double(v.integer);
    return double.nan;
}

unittest
{
    ulong r;
    assert(jsonUnsigned(JSONValue(1u), r) && r == 1);
    assert(jsonUnsigned(JSONValue(ulong.max), r) && r == ulong.max);
    assert(jsonUnsigned(JSONValue(7), r) && r == 7);
    assert(!jsonUnsigned(JSONValue(-1), r));
    assert(!jsonUnsigned(JSONValue("1"), r));
    long l;
    assert(jsonSigned(JSONValue(1u), l) && l == 1);
    assert(jsonSigned(JSONValue(-4), l) && l == -4);
    assert(!jsonSigned(JSONValue(ulong.max), l));
    assert(!jsonSigned(JSONValue(1.5), l));
    assert(jsonWholeAsDouble(JSONValue(3u)) == 3.0);
    assert(jsonWholeAsDouble(JSONValue(-3)) == -3.0);
}

/// Create a fresh temp file beside `base` in `dir` holding `content`, opened
/// exclusively (`O_CREAT | O_EXCL`, which never follows a symlink) under an
/// unpredictable name, retrying on a collision. Returns its path. The file is
/// private (0600) while being written, then given `mode` (the replaced
/// file's permissions, or `newFileMode` for a fresh one) in a single step, so
/// it is never wider than that final mode. The name is bounded so a
/// long `base` can't push it past the filesystem's component limit.
string writeTemp(string dir, string base, const(ubyte)[] content, uint mode)
{
    import std.conv : octal;
    import std.file : FileException, remove;
    string tmp;
    auto f = createScratch(dir, base, tmp);
    scope (failure) { f.close(); try remove(tmp); catch (FileException) {} } // best effort; the write error propagates
    f.rawWrite(content);
    f.flush();
    // Apply the final mode once: never widen past it, even briefly.
    if (fchmodFd(f.fileno, mode & octal!7777) != 0) throw new FileException(tmp, "cannot set its mode");
    f.close();
    return tmp;
}

/// Create a fresh, empty, private (0600) scratch file beside `base` in `dir`,
/// opened exclusively (`O_CREAT | O_EXCL | O_NOFOLLOW`) under an
/// unpredictable name, and return it open for binary writing with its path
/// in `path`. A directory the sandboxed command can write to may hold a
/// planted symlink at any predictable name; this descriptor never follows one.
File createScratch(string dir, string base, out string path) @trusted
{
    import core.sys.posix.fcntl : open, O_WRONLY, O_CREAT, O_EXCL, O_NOFOLLOW;
    import core.stdc.errno : errno, EEXIST;
    import std.process : thisProcessID;
    import std.file : FileException;
    import std.format : format;
    import std.path : buildPath;
    import std.conv : octal;
    import std.random : uniform;
    import std.string : toStringz;
    enum maxBase = 240 - 20 - 10;
    if (base.length > maxBase) base = base[$ - maxBase .. $];
    foreach (_; 0 .. 100)
    {
        auto tmp = buildPath(dir, format(".%s.tmp-%s-%016x", base, thisProcessID, uniform!ulong));
        auto fd = open(tmp.toStringz, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, octal!600);
        if (fd < 0)
        {
            if (errno == EEXIST) continue;
            throw new FileException(tmp, errno);
        }
        fchmodFd(fd, octal!600); // never wider, whatever the umask
        path = tmp;
        return fileFromFd(fd, "wb");
    }
    throw new FileException(dir, "could not create a unique scratch file");
}

unittest // createScratch never follows a planted symlink and is private
{
    import std.conv : octal;
    import std.file : getAttributes, remove, tempDir, readText, write, symlink, exists;
    import std.path : buildPath;
    auto victim = buildPath(tempDir, "nano-scratch-victim-" ~ imported!"std.conv".to!string(imported!"std.process".thisProcessID));
    write(victim, "keep");
    scope (exit) remove(victim);
    string p;
    auto f = createScratch(tempDir, "nano-scratch", p);
    f.rawWrite("x");
    f.close();
    scope (exit) remove(p);
    assert(readText(p) == "x" && readText(victim) == "keep");
    assert((getAttributes(p) & octal!7777) == octal!600);
}

unittest // writeTemp applies the caller's final mode directly; a 0600 target's replacement is never widened
{
    import std.conv : octal;
    import std.file : getAttributes, remove, tempDir, readText;
    auto t = writeTemp(tempDir, "wt-mode-private", cast(const(ubyte)[]) "s\n", octal!600);
    scope (exit) remove(t);
    assert((getAttributes(t) & octal!7777) == octal!600);
    assert(readText(t) == "s\n");
    auto u = writeTemp(tempDir, "wt-mode-default", cast(const(ubyte)[]) "d\n", newFileMode);
    scope (exit) remove(u);
    assert((getAttributes(u) & octal!7777) == newFileMode);
}

// Issue #271 review: an unopened inflate stream is rejected rather than
// handed to zlib, and `feed` copies its input (no borrowed pointer kept).
unittest
{
    import std.exception : assertThrown;
    InflateStream z;
    auto buf = new ubyte[](8);
    assertThrown(z.inflateInto(buf));
    assertThrown(z.feed(buf));
    assert(z.availIn == 0 && z.availOut == 0);
}

/// `getsid(2)`: the session id of `pid`, or -1 when it is gone (or not ours
/// to inspect).
int sessionOf(int pid) @trusted nothrow @nogc
{
    import core.sys.posix.unistd : getsid;
    return getsid(pid);
}

version (OSX) extern (C) private int proc_listallpids(void* buffer, int buffersize) nothrow @nogc @system;

/// The ids of every process on the machine (best effort: empty when they
/// can't be listed). Used to sweep a command's session for descendants
/// that left its process group.
int[] allPids() @trusted
{
    version (OSX)
    {
        auto buf = new int[4096];
        for (;;)
        {
            auto n = proc_listallpids(buf.ptr, cast(int)(buf.length * int.sizeof));
            if (n < 0) return null;
            if (n < buf.length) return buf[0 .. n];
            buf.length *= 2;
        }
    }
    else
    {
        import std.file : dirEntries, SpanMode;
        import std.conv : to;
        import std.ascii : isDigit;
        import std.algorithm : all;
        import std.path : baseName;
        int[] r;
        import std.file : FileException;
        try foreach (e; dirEntries("/proc", SpanMode.shallow, false))
        {
            auto b = e.name.baseName;
            if (b.length && b.all!isDigit) r ~= b.to!int;
        }
        catch (FileException) {} // no /proc: nothing to sweep
        return r;
    }
}

version (OSX)
{
    // forEachPidRaw's buffer: preallocated because a signal handler can't
    // allocate, and sized past macOS's kern.maxproc limit (it can't exceed
    // the 99998 pid space), so proc_listallpids never truncates the list.
    // Two of them, so a fatal signal arriving while another walk (ACP EOF
    // cleanup) holds one still lists every pid into the other.
    private __gshared int[100_000][2] gRawPidBuf;
    private shared bool gRawPidBusy0, gRawPidBusy1;
    // The busy flag of buffer i, by address: taking &gRawPidBusy[i] of a
    // shared array is "direct access" under -preview=nosharedaccess.
    private shared(bool)* rawPidBusy(int i) nothrow @nogc @safe
        => i == 0 ? &gRawPidBusy0 : &gRawPidBusy1;
}

version (linux)
{
    extern (C) private long syscall(long number, ...) nothrow @nogc @system;
    // The same numbers on every Linux architecture (the unified table).
    private enum sysPidfdSendSignal = 424, sysPidfdOpen = 434;
}

/// SIGKILL `pid` only if it is still in session `sid`, without racing pid
/// reuse where the OS allows it: on Linux the pid is pinned with a pidfd
/// before its session is checked, and the signal goes through that pidfd,
/// so a pid that exited and was reused in between can't be hit (issue #442).
/// Elsewhere (or on kernels before 5.3, where pidfd_open is ENOSYS) it is
/// check-then-kill; any other pidfd_open failure skips the pid. True when
/// the signal was delivered. Async-signal-safe.
bool killIfInSession(int pid, int sid) @trusted nothrow @nogc
{
    import core.sys.posix.signal : kill, SIGKILL;
    import core.sys.posix.unistd : getsid;
    version (linux)
    {
        import core.sys.posix.unistd : close;
        immutable fd = cast(int) syscall(sysPidfdOpen, pid, 0);
        if (fd >= 0)
        {
            scope (exit) close(fd);
            // The pidfd pins this process: getsid now names the same one.
            if (getsid(pid) != sid) return false;
            return syscall(sysPidfdSendSignal, fd, SIGKILL, null, 0) == 0;
        }
        // Fall back only when the kernel lacks pidfd_open (before 5.3); any
        // other failure (EMFILE, ESRCH) can't pin the pid, so skip it
        // rather than signal one that may have been reused.
        import core.stdc.errno : errno, ENOSYS;
        if (errno != ENOSYS) return false;
    }
    return getsid(pid) == sid && kill(pid, SIGKILL) == 0;
}

version (linux) extern (C) private ptrdiff_t getdents64(int fd, void* buf, size_t n) nothrow @nogc @system;

/// Call `dg` with the id of every process on the machine, without
/// allocating: async-signal-safe (proc_listallpids on macOS; open, getdents64
/// and close of `/proc` into a stack buffer on Linux), so a fatal-signal
/// handler can sweep a command's session (issue #442). Best effort: lists
/// nothing when `/proc` can't be read; on macOS the buffer covers the
/// highest kern.maxproc the kernel allows.
void forEachPidRaw(scope void delegate(int) nothrow @nogc @safe dg) @trusted nothrow @nogc
{
    version (OSX)
    {
        import core.atomic : cas, atomicStore;
        // Preallocated buffers, larger than macOS's kern.maxproc ceiling,
        // so a full machine is listed whole even with two walks at once.
        // Only a third concurrent walk falls back to a small stack buffer.
        int[1024] fallback;
        int[] buf = fallback[];
        int mine = -1;
        foreach (i; 0 .. 2)
            if (cas(rawPidBusy(i), false, true)) { mine = i; buf = gRawPidBuf[i][]; break; }
        scope (exit) if (mine >= 0) atomicStore(*rawPidBusy(mine), false);
        // proc_listallpids writes at most buffersize bytes into buf.
        immutable n = proc_listallpids(buf.ptr, cast(int)(buf.length * int.sizeof));
        if (n <= 0) return;
        foreach (p; buf[0 .. n < buf.length ? n : buf.length]) dg(p);
    }
    else version (linux)
    {
        import core.sys.posix.fcntl : open, O_RDONLY;
        import core.sys.posix.unistd : close;
        immutable fd = open("/proc", O_RDONLY);
        if (fd < 0) return;
        scope (exit) close(fd);
        align(8) ubyte[8192] buf;
        for (;;)
        {
            // getdents64 writes at most buf.length bytes of whole records.
            immutable got = getdents64(fd, buf.ptr, buf.length);
            if (got <= 0) return;
            size_t off;
            while (off + 19 < got)
            {
                // struct linux_dirent64: u64 ino, s64 off, u16 reclen, u8 type, name.
                immutable reclen = *cast(ushort*)(buf.ptr + off + 16);
                if (reclen <= 19 || off + reclen > got) return;
                int pid;
                bool digits = true, any;
                foreach (c; buf[off + 19 .. off + reclen])
                {
                    if (c == 0) break;
                    if (c < '0' || c > '9') { digits = false; break; }
                    pid = pid * 10 + (c - '0');
                    any = true;
                }
                if (digits && any) dg(pid);
                off += reclen;
            }
        }
    }
}

unittest // the signal-safe pid walk sees this process, like allPids
{
    import std.process : thisProcessID;
    import std.algorithm : canFind;
    bool seen;
    immutable me = thisProcessID;
    forEachPidRaw((int p) { if (p == me) seen = true; });
    assert(seen && allPids().canFind(me));
}

/// Whether `sig` is ignored (`SIG_IGN`), e.g. SIGHUP under `nohup`; such a
/// signal must stay ignored rather than get a handler.
bool signalIgnored(int sig) @trusted nothrow @nogc
{
    import core.sys.posix.signal : sigaction, sigaction_t, SIG_IGN;
    sigaction_t old;
    sigaction(sig, null, &old);
    return old.sa_handler == SIG_IGN;
}

version (OSX) extern (C) private int proc_pidinfo(int pid, int flavor, ulong arg, void* buffer, int buffersize) nothrow @nogc @system;

/// The resident size of `pid` in bytes, or -1 when it can't be read
/// (gone, a zombie, or not ours to inspect). macOS: `proc_pidinfo`
/// `PROC_PIDTASKINFO`; Linux: `/proc/<pid>/statm`; elsewhere -1.
long residentBytes(int pid) @trusted nothrow
{
    if (pid <= 0) return -1;
    version (OSX)
    {
        // struct proc_taskinfo is 96 bytes; pti_resident_size is the u64 at
        // offset 8. proc_pidinfo writes at most the buffer size given.
        ubyte[96] buf;
        if (proc_pidinfo(pid, 4 /* PROC_PIDTASKINFO */, 0, buf.ptr, cast(int) buf.length) != buf.length)
            return -1;
        ulong v;
        foreach_reverse (i; 8 .. 16) v = (v << 8) | buf[i];
        return v > long.max ? long.max : cast(long) v;
    }
    else version (linux)
    {
        import core.sys.posix.fcntl : open, O_RDONLY;
        import core.sys.posix.unistd : read, close, sysconf, _SC_PAGESIZE;
        char[40] path = 0;
        enum pre = "/proc/";
        size_t n = pre.length;
        path[0 .. n] = pre;
        char[12] digits;
        size_t d;
        for (uint q = cast(uint) pid; q; q /= 10) digits[d++] = cast(char)('0' + q % 10);
        while (d) path[n++] = digits[--d];
        enum suf = "/statm";
        path[n .. n + suf.length] = suf;
        immutable fd = open(path.ptr, O_RDONLY);
        if (fd < 0) return -1;
        ubyte[128] buf;
        // read writes at most buf.length bytes into buf.
        immutable got = read(fd, buf.ptr, buf.length);
        close(fd);
        if (got <= 0) return -1;
        size_t i;
        while (i < got && buf[i] != ' ') i++; // skip "size"
        i++;
        long pages;
        bool any;
        for (; i < got && buf[i] >= '0' && buf[i] <= '9'; i++) { pages = pages * 10 + (buf[i] - '0'); any = true; }
        if (!any) return -1;
        return pages * sysconf(_SC_PAGESIZE);
    }
    else return -1;
}

/// The parent pid of `pid`, or -1 when it can't be read (gone or not ours
/// to inspect). Linux: field 4 of `/proc/<pid>/stat`; macOS:
/// `proc_pidinfo` `PROC_PIDTBSDINFO`; elsewhere -1.
int parentOf(int pid) @trusted nothrow
{
    if (pid <= 0) return -1;
    version (OSX)
    {
        // struct proc_bsdinfo is 136 bytes; pbi_ppid is the u32 at offset 16.
        ubyte[136] buf;
        if (proc_pidinfo(pid, 3 /* PROC_PIDTBSDINFO */, 0, buf.ptr, cast(int) buf.length) != buf.length)
            return -1;
        uint v;
        foreach_reverse (i; 16 .. 20) v = (v << 8) | buf[i];
        return v > int.max ? -1 : cast(int) v;
    }
    else version (linux)
    {
        import core.sys.posix.fcntl : open, O_RDONLY;
        import core.sys.posix.unistd : read, close;
        char[40] path = 0;
        enum pre = "/proc/";
        size_t n = pre.length;
        path[0 .. n] = pre;
        char[12] digits;
        size_t d;
        for (uint q = cast(uint) pid; q; q /= 10) digits[d++] = cast(char)('0' + q % 10);
        while (d) path[n++] = digits[--d];
        enum suf = "/stat";
        path[n .. n + suf.length] = suf;
        immutable fd = open(path.ptr, O_RDONLY);
        if (fd < 0) return -1;
        ubyte[1024] buf;
        // read writes at most buf.length bytes into buf.
        immutable got = read(fd, buf.ptr, buf.length);
        close(fd);
        if (got <= 0) return -1;
        // "pid (comm) S ppid ...": comm may hold ')' so find the last one.
        size_t i = got;
        while (i > 0 && buf[i - 1] != ')') i--;
        if (i == 0) return -1;
        while (i < got && buf[i] == ' ') i++;
        while (i < got && buf[i] != ' ') i++; // state
        while (i < got && buf[i] == ' ') i++;
        long v;
        bool any;
        for (; i < got && buf[i] >= '0' && buf[i] <= '9'; i++) { v = v * 10 + (buf[i] - '0'); any = true; if (v > int.max) return -1; }
        return any ? cast(int) v : -1;
    }
    else return -1;
}

/// The pids of a command tree: every member of session `sid` plus every
/// descendant (by parent links) of one, so a child that started its own
/// session (`setsid`, `start_new_session=True`) still counts. `parents`
/// maps each listed pid to its parent (-1 when unreadable). Pure, so the
/// discovery rule is testable without real processes.
int[] treeMembers(int sid, const(int)[] pids, const(int)[] sessions, const(int)[] parents) pure nothrow
{
    // Linear: index children by parent once, then walk breadth-first from
    // the session's members (each pid is visited at most once).
    size_t[][int] children;
    foreach (k, p; pids)
        if (p > 1 && parents[k] > 1) children[parents[k]] ~= k;
    bool[int] inTree;
    int[] queue;
    foreach (k, p; pids)
        if (p > 1 && sessions[k] == sid && p !in inTree) { inTree[p] = true; queue ~= p; }
    for (size_t h = 0; h < queue.length; h++)
        if (auto kids = queue[h] in children)
            foreach (k; *kids)
                if (pids[k] !in inTree) { inTree[pids[k]] = true; queue ~= pids[k]; }
    int[] r;
    foreach (p; pids) if (p in inTree) r ~= p;
    return r;
}

unittest // a descendant in its own session is in the tree; strangers are not
{
    //            pid: 10 (leader), 11 (child), 12 (setsid grandchild), 13 (its child), 20 (stranger)
    const pids     = [13, 10, 11, 12, 20];
    const sessions = [12, 10, 10, 12, 20];
    const parents  = [12,  1, 10, 11,  1];
    assert(treeMembers(10, pids, sessions, parents) == [13, 10, 11, 12]);
    assert(treeMembers(20, pids, sessions, parents) == [20]);
}

unittest // a large chain listed child-first is discovered in one linear pass
{
    // 200_000 processes: leader 2, each next pid the child of the previous,
    // each in its own session, listed in reverse (the old fixpoint's worst case).
    enum n = 200_000;
    auto pids = new int[n], sessions = new int[n], parents = new int[n];
    foreach (i; 0 .. n)
    {
        immutable k = n - 1 - i;
        pids[k] = 2 + i;
        sessions[k] = 2 + i;
        parents[k] = i == 0 ? 1 : 1 + i;
    }
    auto t = treeMembers(2, pids, sessions, parents);
    assert(t.length == n && t[0] == n + 1 && t[$ - 1] == 2);
    // A cycle in stale parent links can't loop forever.
    assert(treeMembers(5, [5, 6], [5, 9], [6, 5]) == [5, 6]);
}

/// The summed resident size of a command tree (session `sid` and its
/// descendants, see `treeMembers`), in bytes, read once per member, or -1
/// when no measurement was possible (bad `sid`, process enumeration failed).
/// `complete` is false when a live member could not be read or attributed:
/// its read failed, its session or parent changed mid-read (a `setsid` or a
/// reparent is not proof of pid reuse), or a member `seen` by an earlier
/// poll is still listed but no longer linked to the tree (reparented after
/// its parent exited). A member that exits mid-read is not counted.
/// `seen` carries the members across polls of one command; it holds only
/// currently listed pids, so it stays bounded by the tree's size.
long sessionResidentBytes(int sid, ref bool[int] seen, out bool complete)
{
    complete = false;
    if (sid <= 1) return -1;
    auto pids = allPids();
    // An empty list means enumeration failed (this process is always
    // listed when it works): no measurement, not a measurement of zero.
    if (pids.length == 0) return -1;
    auto sessions = new int[pids.length];
    auto parents = new int[pids.length];
    foreach (k, p; pids)
    {
        sessions[k] = sessionOf(p);
        parents[k] = parentOf(p);
        // One retry: a transient ancestry read failure would otherwise
        // silently drop a setsid() descendant from the tree.
        if (parents[k] < 0 && sessions[k] != sid) parents[k] = parentOf(p);
    }
    bool[int] member;
    foreach (p; treeMembers(sid, pids, sessions, parents)) member[p] = true;
    complete = true;
    foreach (k, p; pids)
        // Only a process this one can inspect could be an unseen descendant
        // (they share an owner); others' pids are routinely unreadable.
        if (p !in member && ancestryUnknown(p, sessions[k], parents[k], sid)
            && residentBytes(p) >= 0 && !processExitedRaw(p))
            complete = false;
    bool[int] next;
    long total;
    size_t readOk;
    bool anyUnreadableLive;
    foreach (k, p; pids)
    {
        if (p !in member)
        {
            // An earlier member still listed but detached from the tree:
            // its RSS can't be attributed safely, so coverage is partial.
            if (p in seen && !processExitedRaw(p))
            {
                complete = false;
                next[p] = true;
            }
            continue;
        }
        next[p] = true;
        immutable rss = residentBytes(p);
        // Re-check identity after the read. A change is ambiguous (setsid,
        // reparent or pid reuse): don't count it, but don't claim full
        // coverage either unless the process is gone.
        if (sessionOf(p) != sessions[k] || parentOf(p) != parents[k])
        {
            if (!processExitedRaw(p)) { complete = false; anyUnreadableLive = true; }
            continue;
        }
        if (rss < 0)
        {
            if (!processExitedRaw(p)) { complete = false; anyUnreadableLive = true; }
            continue;
        }
        total = rss > long.max - total ? long.max : total + rss;
        readOk++;
    }
    seen = next;
    return sampleTotal(total, readOk, anyUnreadableLive);
}

/// True when a listed pid outside the tree could still be a descendant
/// because its parent could not be read: the poll can't claim full coverage.
bool ancestryUnknown(int pid, int session, int parent, int sid) pure nothrow @nogc
{
    return pid > 1 && session != sid && parent < 0;
}

unittest // an unreadable parent outside the session leaves membership unknown
{
    assert(ancestryUnknown(12, 12, -1, 10));
    assert(!ancestryUnknown(12, 12, 11, 10));
    assert(!ancestryUnknown(12, 10, -1, 10));
    assert(!ancestryUnknown(1, 1, -1, 10));
}

/// The value a session poll reports: -1 (no measurement) when a live member
/// could not be read and none was, so an unreadable poll never counts as zero
/// usage; otherwise the summed total (0 for an empty or fully exited tree).
long sampleTotal(long total, size_t readOk, bool anyUnreadableLive) pure nothrow @nogc
{
    return readOk == 0 && anyUnreadableLive ? -1 : total;
}

unittest // no successful read with an unreadable live member is no measurement
{
    assert(sampleTotal(0, 0, true) == -1);
    assert(sampleTotal(4096, 1, true) == 4096);
    assert(sampleTotal(8192, 2, false) == 8192);
    assert(sampleTotal(0, 0, false) == 0);
}

unittest // this process has a resident size; a gone pid has none
{
    import std.process : thisProcessID;
    assert(residentBytes(thisProcessID) > 0);
    assert(residentBytes(-1) == -1 && residentBytes(0) == -1);
    assert(parentOf(thisProcessID) > 0 && parentOf(-1) == -1);
    bool complete;
    bool[int] seen;
    assert(sessionResidentBytes(0, seen, complete) == -1 && !complete);
}

unittest // an earlier member detached from the tree makes coverage partial
{
    import std.process : thisProcessID;
    immutable self = thisProcessID;
    // Measure a session this process is not in, remembering this process
    // as an earlier member: it is live and detached, so not complete.
    immutable sid = sessionOf(self);
    if (sid <= 1) return;
    bool complete;
    bool[int] seen = [self: true];
    // A session id no process uses: nothing is in the tree.
    immutable rss = sessionResidentBytes(int.max - 7, seen, complete);
    if (rss < 0) return; // enumeration unavailable here
    assert(rss == 0 && !complete);
    assert(self in seen && seen.length == 1);
    // Without the memory the same poll is complete.
    bool[int] none;
    assert(sessionResidentBytes(int.max - 7, none, complete) == 0 && complete);
}
