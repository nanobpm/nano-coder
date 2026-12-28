/// The SSH bridge between two machines' peer registries (issue #663): the
/// link and the processes at its two ends. What crosses it is described in
/// `nano.remote_proto`.
///
/// One link per remote per machine. Every session with messages on runs a
/// dialler thread for each remote it can dial (`Remotes`); the one holding
/// `<name>.lock` owns the link: it runs `ssh <dest> nano-coder peers bridge`
/// and speaks the protocol over its stdin/stdout. When that session ends in
/// any way the kernel drops the lock, `ssh` sees the end of its stdin and
/// takes the far end down with it, and another session's thread takes over
/// within a second. The far end is `runBridge`, which exits with its stdin.
///
/// Whoever serves the link to a machine, dialler or bridge, holds
/// `<name>.bind` and listens on a Unix socket for the local sessions'
/// requests, so two links to one machine can't both be in use. Files in
/// `<peers>/remotes/`:
///
///   - `<name>.lock`: held by the session that dials.
///   - `<name>.bind`: held by whoever serves the link, or is dialling.
///   - `<name>.state`: what the holder of `.bind` last did, for display.
///   - `<name>.key`: the secret this machine shows when it dials `<name>`.
///   - `<name>.peer`: the hash of the secret `<name>` shows when it dials
///     us, learned over our own (ssh-authenticated) link to it.
///   - `<name>.in`: which bridge for `<name>` is the newest; older ones exit.
///   - `<12 hex digits>.s`: the link's socket.
///   - the queue of messages for each machine, and what this one remembers of
///     those it took (`nano.outbox`). Whoever serves the link sends the queue.
module nano.remotes;
@safe:

import core.sys.posix.poll : pollfd;
import core.time : Duration, MonoTime, msecs, seconds;
import std.format : format;
import std.json;
import std.string : indexOf, representation, strip;

import nano.clock : monoNow, since, sleepFor;
import nano.option : Option, none, orElse, some, unwrap;
import nano.peers : Status, ensureDir, maxMessageBytes, readOwnSmall, replaceOwnSmall;
import nano.remote_proto : Hello, Outcome, Remote, RemoteSession, backoffMs, clean, exitCause, frameLine, helloLine, intField,
    maxLineBytes, parseFrame, parseHello, parseSessions, parseStatus, protocolVersion, sessionsJson, sshCommand, stampInbound,
    textField, unverifiedName, machineName;
import nano.result : Result, unwrap, unwrapErr;
import nano.safeio : Chan, ExclusiveLock, JoinHandle, LockResult, Shared, closeFd, jsonText,
    lockExclusive, pollFds, readFd, setCloexec, setNonBlocking, spawnDaemon, tryLockFile, writeNoSigpipe;

// setsid(2) takes nothing and returns a pid.
extern (C) private int setsid() nothrow @nogc;

/// What a machine's end of any link needs to know; sendable to its threads.
struct Site
{
    string peersDir; /// the local registry
    string sessionDir; /// where the session logs are
    string self; /// this machine's name
    string version_; /// this build's version
    immutable(Remote)[] remotes; /// `[[session_remotes]]`

    /// The configured remote called `name`, or none.
    Option!Remote remote(string name) const
    {
        foreach (r; remotes)
            if (r.name == name) return some(Remote(r.name, r.ssh, r.trust));
        return Option!Remote(none);
    }

    /// The file with `ext` kept for machine `name`. Every such path is made
    /// here: a name may come from a model, so one that no machine can have
    /// (`../x`) is hashed, and can't lead out of the directory.
    private string file(string name, string ext) const
    {
        import nano.handle : invalidHandle;
        import std.path : buildPath;
        return buildPath(resolvedDir, (invalidHandle(name) is null ? name : sha256(name)) ~ ext);
    }

    /// The `remotes` directory with the registry's own path resolved, as the
    /// calls that follow no link need: the user may reach the registry
    /// through one, but what is planted inside it is distrusted.
    private string resolvedDir() const
    {
        return imported!"nano.outbox".remotesDir(peersDir);
    }

    /// Remove the link socket of machine `name`, if any; whether it is gone.
    /// False also when a link was planted in place of the directory.
    private bool dropSocket(string name) const
    {
        import core.stdc.errno : ENOENT, errno;
        import nano.safeio : unlinkLogNoFollow;
        import std.path : baseName, buildPath;
        return unlinkLogNoFollow(buildPath(resolvedDir, socket(name).baseName)) == 0 || errno == ENOENT;
    }

    /// The link socket of machine `name`: hashed and not resolved, as a
    /// socket path is short.
    private string socket(string name) const
    {
        import std.path : buildPath;
        return buildPath(peersDir, "remotes", sha256(name)[0 .. 12] ~ ".s");
    }

    /// Create the `remotes` directory; false when it can't be private.
    private bool prepare() const
    {
        return imported!"nano.outbox".prepareRemotes(peersDir);
    }
}

/// This machine as configured: `peersDir` and the names in `cfg`.
Site siteOf(const ref imported!"nano.config".Config cfg, string sessionDir, string version_)
{
    import nano.peers : peersDir;
    import std.socket : Socket, SocketException;
    string self = cfg.sessionMachineName;
    if (!self.length)
    {
        try self = machineName(Socket.hostName);
        catch (SocketException) self = machineName(null); // unnamed host: a neutral name
    }
    return Site(peersDir(), sessionDir, self, version_, cfg.sessionRemotes.idup);
}

private string sha256(string s)
{
    import std.digest : LetterCase, toHexString;
    import std.digest.sha : sha256Of;
    return toHexString!(LetterCase.lower)(sha256Of(s)).idup;
}

/// 64 random hex digits from the OS; throws when it has none to give.
string randomHex()
{
    import std.digest : LetterCase, toHexString;
    import std.stdio : File;
    ubyte[32] buf;
    if (File("/dev/urandom", "rb").rawRead(buf[]).length != buf.length)
        throw new Exception("short read from the random source");
    return toHexString!(LetterCase.lower)(buf).idup;
}

/// The content of a `Site.file`; null when absent or not a plain file of ours.
private string readSmall(string path) => readOwnSmall(path).strip;

/// Lock a `Site.file`. Like `readSmall` it neither follows nor waits on what
/// a sandboxed command may have planted there; the lock is then not held.
private ExclusiveLock lockSmall(string path, bool wait = false) => lockExclusive(path, wait, true);

/// Replace the content of a `Site.file`; whether that worked. Like `readSmall`
/// it follows no link. Most callers ignore a failure: this is bookkeeping, and
/// a full disk must not end the link.
private bool writeSmall(string path, string text) => replaceOwnSmall(path, text);

/// Claim a machine's link by writing `token` to `path`; what the file holds
/// from now on until a newer link claims it. When it can't be written that is
/// its earlier content: the claim is then unknown to others, but still good.
private string claim(string path, string token)
{
    immutable before = readSmall(path);
    return writeSmall(path, token) ? token : before;
}

unittest // a claim that can't be written over an older one expects the older one
{
    import std.array : replicate;
    import nano.safeio : realPath;
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    auto dir = buildPath(realPath("/tmp"), format("nr-claim-%s", thisProcessID));
    scope (exit) rmdirRecurse(dir);
    assert(ensureDir(dir));
    // No room in the name for the temporary file's suffix: fails for root too.
    immutable stuck = buildPath(dir, "x".replicate(250)), good = buildPath(dir, "in");
    write(stuck, "older");
    auto expected = claim(stuck, "mine");
    assert(expected == "older" && readSmall(stuck) == expected);
    write(stuck, "newer");
    assert(readSmall(stuck) != expected, "a later claim is seen");
    write(good, "older");
    assert(claim(good, "mine") == "mine" && readSmall(good) == "mine");
}

/// The secret this machine shows when it dials `name`, made on first use; or
/// why there is none. Without the lock none is made: two processes could each
/// make one, and the machine would learn the one that is then replaced.
private Result!(string, string) ownKey(const ref Site site, string name)
{
    alias R = typeof(return);
    immutable path = site.file(name, ".key"), lock = site.file("keys", ".guard");
    auto guard = lockSmall(lock, true);
    auto key = readSmall(path);
    if (key.length == 64) return R.ok(key);
    if (!guard.held) return R.err("can't lock " ~ lock ~ " to make this machine's key");
    key = randomHex();
    if (!writeSmall(path, key)) return R.err("can't write this machine's key to " ~ path);
    return R.ok(key);
}

/// What the holder of a machine's link last recorded.
struct LinkState
{
    string phase; /// "connecting", "live" or "down"
    string direction; /// "out" (we dialled) or "in"
    string why; /// down: the cause
    string hash; /// in: the caller's key hash
}

private void setState(const ref Site site, string name, LinkState s)
{
    writeSmall(site.file(name, ".state"), JSONValue(["phase": s.phase, "direction": s.direction, "why": s.why,
        "hash": s.hash]).jsonText);
}

/// The recorded state of the link to `name` (all empty when none is).
LinkState linkState(const ref Site site, string name)
{
    LinkState s;
    foreach (j; parseFrame(readSmall(site.file(name, ".state"))))
        s = LinkState(textField(j, "phase"), textField(j, "direction"), clean(textField(j, "why"), 600), textField(j, "hash"));
    return s;
}

/// Sleep for `total` in slices, so a stop is noticed at once.
private void nap(Duration total, Shared!bool stop)
{
    auto start = monoNow;
    while (!stop.get && since(start) < total) sleepFor(50.msecs);
}

// ---------------------------------------------------------------------------
// The wire: one link's two pipes, never blocking and always bounded.
// ---------------------------------------------------------------------------

/// Most bytes waiting to be written to a link; a peer that reads slower
/// than this while asking for more is cut off.
private enum size_t maxUnsent = 8 * 1024 * 1024;

/// Write `line` to a link's local socket, non-blocking `fd`, within a second;
/// whether all of it went. Not `writeBoundedFd`: that redirects the few
/// descriptor numbers registered for the terminal, also once such a number is
/// closed and one of these sockets has it.
private bool sendLine(int fd, string line)
{
    import core.stdc.errno : EAGAIN, EINTR, errno;
    import core.sys.posix.poll : POLLOUT;
    const(ubyte)[] left = line.representation;
    for (auto start = monoNow; left.length && since(start) < 1.seconds; )
    {
        immutable sent = writeNoSigpipe(fd, left);
        if (sent > 0) left = left[sent .. $];
        else if (sent == 0 || (errno != EAGAIN && errno != EINTR)) return false;
        else
        {
            pollfd[1] room = [pollfd(fd, POLLOUT)];
            pollFds(room[], 50);
        }
    }
    return !left.length;
}

private struct Wire
{
    int inFd, outFd;
    int errFd = -1; /// the link command's stderr
    bool ended; /// nothing more will arrive
    string fault; /// why, when it was the other side's doing
    string errTail; /// the last of stderr
    MonoTime heard; /// when anything last arrived
    private char[] input;
    private size_t scanned;
    private const(char)[] unsent;

    void put(string line)
    {
        if (unsent.length + line.length > maxUnsent) { ended = true; fault = "it does not read what it is sent"; return; }
        unsent ~= line;
    }

    /// Write nothing more. Called before `outFd` is closed: its number may
    /// at once be another thread's connection.
    void dropOutput() { outFd = -1; unsent = null; }

    /// Wait up to `ms` for the link or `more`, then move what is ready.
    /// What has arrived and not been read with `next` is capped here, so a
    /// caller that only waits can't let the other side fill the memory.
    void pump(int ms, pollfd[] more = null)
    {
        import core.stdc.errno : EAGAIN, EINTR, errno;
        import core.sys.posix.poll : POLLIN, POLLOUT;
        pollfd[] fds = [pollfd(ended ? -1 : inFd, POLLIN), pollfd(unsent.length ? outFd : -1, POLLOUT), pollfd(errFd, POLLIN)];
        fds ~= more;
        immutable n = pollFds(fds, ms);
        foreach (i, ref m; more) m.revents = n > 0 ? fds[3 + i].revents : 0;
        if (n <= 0) return;
        ubyte[16_384] buf = void;
        if (fds[2].revents)
        {
            immutable got = readFd(errFd, buf[]);
            if (got > 0)
            {
                errTail ~= text(buf[0 .. got]);
                if (errTail.length > 2000) errTail = errTail[$ - 2000 .. $];
            }
            else if (got == 0 || errno != EAGAIN) errFd = -1;
        }
        if (fds[1].revents)
        {
            immutable sent = writeNoSigpipe(outFd, unsent.representation);
            if (sent > 0) unsent = sent == unsent.length ? null : unsent[sent .. $];
            else if (sent < 0 && errno != EAGAIN && errno != EINTR) { ended = true; unsent = null; }
        }
        if (fds[0].revents)
        {
            immutable got = readFd(inFd, buf[]);
            if (got > 0) { input ~= text(buf[0 .. got]); heard = monoNow; }
            else if (got == 0 || errno != EAGAIN) ended = true;
            // `next` leaves at most `maxLineBytes`, and this read added to it.
            if (input.length > maxLineBytes + buf.length) overflow("it sent more than was asked for");
        }
    }

    private void overflow(string why)
    {
        ended = true;
        fault = why;
        input = null;
        scanned = 0;
    }

    /// The next whole line, if one has arrived. A line longer than
    /// `maxLineBytes`, finished or not, ends the link.
    bool next(out string line)
    {
        immutable at = input[scanned .. $].indexOf('\n');
        if ((at < 0 ? input.length : scanned + at) > maxLineBytes)
        {
            overflow("it sent an over-long line");
            return false;
        }
        if (at < 0) { scanned = input.length; return false; }
        line = input[0 .. scanned + at].idup;
        input = input[scanned + at + 1 .. $]; // no copy: many short lines stay cheap
        scanned = 0;
        return true;
    }

    /// Wait up to `total` for a line; false when none came.
    bool await(Duration total, Shared!bool stop, out string line)
    {
        auto start = monoNow;
        while (!next(line))
        {
            if (ended || stop.get || since(start) > total) return false;
            pump(50);
        }
        return true;
    }

    /// Give what is queued up to `total` to leave.
    void flush(Duration total)
    {
        auto start = monoNow;
        while (unsent.length && !ended && since(start) < total) pump(20);
    }

    private static string text(scope const(ubyte)[] b)
    {
        string s;
        s.reserve(b.length);
        foreach (c; b) s ~= char(c);
        return s;
    }
}

// ---------------------------------------------------------------------------
// The live link.
// ---------------------------------------------------------------------------

/// Heartbeat timing; tests shorten it.
struct Beat
{
    Duration every = 15.seconds; /// a ping is sent this often
    Duration dead = 45.seconds; /// silence that ends the link
    Duration check = 1.seconds; /// how often it is checked that the link is still wanted
}

/// Most requests served for the other machine at once, and most waiting
/// local requests.
private enum size_t maxWorkers = 8, maxClients = 32;
/// Longest wait for the other machine's answer: over the receiver's own
/// 120 s limit.
private enum answerLimit = 150.seconds;

/// One local session's request on the link's socket.
private struct Client
{
    int fd;
    char[] input;
    long id; /// its id on the link; 0 until it has asked
    MonoTime since;
    bool done;
}

private JSONValue lostAnswer(string why)
{
    return JSONValue(["status": JSONValue("unreachable"), "uncertain": JSONValue(true), "note": JSONValue(why)]);
}

/// Added to the cause when a message's answer was lost.
private enum maybeArrived = "; the message may or may not have arrived";

/// Serve the link on `w` to `machine` until it ends; why it did (null when
/// `stop` was set). `up` announces the link, once local sessions can use it:
/// one that sees it live must be able to connect. `check` runs once a second and may end it with a reason;
/// it is told whether the link is idle. `busy` counts the requests being
/// served for this machine; it outlives the link, so reconnecting doesn't get
/// the other machine more of them.
private string serveLink(const ref Site site, string machine, bool trusted, ref Wire w, Shared!bool stop,
    Beat beat, Shared!size_t busy, scope void delegate() @safe up, scope string delegate(bool idle) @safe check)
{
    import core.sys.posix.poll : POLLIN;
    import core.sys.posix.unistd : getuid;
    import nano.peers : unixSocket;
    import nano.safeio : acceptFd, socketPeerUid;
    import std.socket : SocketException, UnixAddress;

    // The caller holds `<name>.bind`, so a socket still there is stale.
    immutable path = site.socket(machine);
    // Sends what waited for the machine. It is a client of the socket below,
    // so it is waited for only once that is closed (its answer comes at
    // once), but before the caller gives `<name>.bind` up: that makes it the
    // only one to send this queue.
    auto halt = Shared!bool.make(false);
    JoinHandle[] flusher;
    scope (exit)
    {
        halt.update((ref bool b) { b = true; });
        foreach (ref t; flusher) t.join();
    }
    auto listener = unixSocket();
    scope (exit) listener.close();
    if (!site.dropSocket(machine)) return "cannot replace " ~ path;
    try
    {
        listener.bind(new UnixAddress(path));
        listener.listen(64);
        listener.blocking = false;
    }
    catch (SocketException e) return "cannot listen on " ~ path ~ ": " ~ e.msg;
    scope (exit) site.dropSocket(machine);

    up();
    Site here = site;
    flusher = [spawnDaemon(&flushQueue, here, machine, halt)];

    Client[] clients;
    long lastId;
    size_t workers;
    auto answers = Chan!string.make;
    // Nobody waits for an answer once the link is gone: its workers give up.
    auto over = Shared!bool.make(false);
    scope (exit) over.update((ref bool b) { b = true; });
    void answer(ref Client c, const JSONValue j)
    {
        sendLine(c.fd, frameLine(j)); // a client that is gone needs no answer
        closeFd(c.fd);
        c.done = true;
    }
    scope (exit) foreach (ref c; clients) if (!c.done) answer(c, lostAnswer("the link was lost before the answer came"));

    auto lastPing = monoNow, lastCheck = monoNow;
    w.heard = monoNow;
    for (;;)
    {
        pollfd[] more = [pollfd(clients.length < maxClients ? int(listener.handle) : -1, POLLIN)];
        // An asker is watched too: it hangs up when its session gives up.
        foreach (ref c; clients) more ~= pollfd(c.fd, POLLIN);
        w.pump(workers ? 10 : 100, more);

        foreach (i, ref c; clients)
            if (more[1 + i].revents) readClient(c, w, lastId);
            else if (since(c.since) > (c.id ? answerLimit : 10.seconds)) answer(c, lostAnswer("no answer in time"));
        if (more[0].revents)
        {
            int err;
            immutable fd = acceptFd(listener.handle, err);
            if (fd >= 0 && socketPeerUid(fd) != long(getuid())) closeFd(fd);
            else if (fd >= 0)
            {
                setNonBlocking(fd);
                setCloexec(fd);
                clients ~= Client(fd, null, 0, monoNow);
            }
        }

        string line;
        while (w.next(line))
            foreach (j; parseFrame(line)) // a line that isn't a frame is dropped
            {
                if (auto why = textField(j, "fatal")) return clean(why, 600);
                if (auto why = textField(j, "bye")) return clean(why, 600);
                if (immutable re = intField(j, "re", 0))
                {
                    foreach (ref c; clients)
                        if (c.id == re && !c.done) answer(c, j);
                }
                else if (textField(j, "op").length)
                {
                    immutable id = intField(j, "id", 0);
                    if (!busy.update!bool((ref size_t n) { if (n >= maxWorkers) return false; n++; return true; }))
                        w.put(frameLine(JSONValue(["re": JSONValue(id), "status": JSONValue("refused"),
                            "note": JSONValue("the target machine is busy; try again")])));
                    else
                    {
                        Site mine = site;
                        scope (failure) busy.update((ref size_t n) { n--; });
                        spawnDaemon(&work, mine, machine, trusted, line, answers, busy, over);
                        workers++;
                    }
                }
            }
        string reply;
        while (answers.tryTake(reply)) { workers--; w.put(reply); }
        size_t kept;
        foreach (ref c; clients) if (!c.done) clients[kept++] = c;
        clients = clients[0 .. kept];

        if (stop.get) return null;
        if (w.ended) return w.fault.length ? w.fault : "the connection closed";
        if (since(w.heard) > beat.dead) return "the connection went silent";
        if (since(lastPing) > beat.every) { lastPing = monoNow; w.put("{\"ping\":1}\n"); }
        if (since(lastCheck) > beat.check)
        {
            lastCheck = monoNow;
            if (auto why = check(!clients.length && !workers)) return why;
        }
    }
}

/// Send what waits for `machine`, now and as it comes in, until `halt`.
private void flushQueue(Site site, string machine, Shared!bool halt)
{
    import nano.outbox : waitingFor;
    import std.algorithm : min;
    enum first = 1.seconds;
    Duration pause = first;
    for (; !halt.get; )
    {
        if (!waitingFor(site.peersDir, machine)) { pause = first; nap(500.msecs, halt); continue; }
        // What must wait on (a full inbox) isn't asked about all the time.
        if (flushOnce(site, machine)) pause = first;
        else { nap(pause, halt); pause = min(pause * 2, 30.seconds); }
    }
}

/// Send all that waits for `machine` in one request and record the answers;
/// whether nothing of it has to be sent again.
private bool flushOnce(const ref Site site, string machine)
{
    import nano.clock : stdTimeNow;
    import nano.outbox : Delivery, lease, settle;
    import nano.peers : paramsOf;
    import std.algorithm : any;
    import std.datetime.systime : stdTimeToUnixTime;
    auto batch = lease(site.peersDir, machine);
    if (!batch.length) return false;
    JSONValue[] messages;
    immutable now = stdTimeToUnixTime!long(stdTimeNow);
    foreach (w; batch)
    {
        auto pm = w.pm;
        pm.age = now - w.sentAt;
        messages ~= JSONValue(["to": JSONValue(w.to), "params": paramsOf(pm)]);
    }
    auto a = askAll(site, [machine], JSONValue(["op": JSONValue("deliver"), "messages": JSONValue(messages)]), answerLimit + 5.seconds)[0];
    // No answer for a message: it stays, whatever came of it. The other
    // machine recognizes the ones it did take.
    auto lost = Delivery(Status.unreachable, a.why, true);
    // (Then the lease outlasts whatever the other machine is still doing.)
    Delivery[] results;
    bool maybe = a.uncertain;
    if (a.ok)
    {
        lost.note = parseStatus(a.reply).note;
        if (auto u = "uncertain" in a.reply.objectNoRef) maybe = u.type == JSONType.true_;
        if (auto list = "results" in a.reply.objectNoRef)
            if (list.type == JSONType.array)
                foreach (e; list.arrayNoRef)
                {
                    immutable o = parseStatus(e);
                    auto again = e.type == JSONType.object ? "retry" in e.objectNoRef : null;
                    results ~= Delivery(o.status, o.note, again !is null && again.type == JSONType.true_);
                }
    }
    lost.uncertain = maybe;
    if (maybe) lost.note ~= maybeArrived;
    settle(site.peersDir, machine, batch, results, lost);
    return results.length >= batch.length && !results.any!(d => d.retry);
}

/// Take what local client `c` sent; its one request goes out on the link
/// under a fresh id. A client that hangs up or misbehaves is closed.
private void readClient(ref Client c, ref Wire w, ref long lastId)
{
    import core.stdc.errno : EAGAIN, errno;
    ubyte[16_384] buf = void;
    immutable got = readFd(c.fd, buf[]);
    if (got < 0 && errno == EAGAIN) return;
    void drop() { closeFd(c.fd); c.done = true; }
    if (got <= 0 || c.id) return drop();
    c.input ~= Wire.text(buf[0 .. got]);
    immutable at = c.input.indexOf('\n');
    if ((at < 0 ? c.input.length : at) > maxLineBytes) return drop();
    if (at < 0) return;
    auto j = parseFrame(c.input[0 .. at]);
    c.input = null;
    if (j.isNone) return drop();
    auto req = j.unwrap("checked isNone");
    c.id = ++lastId;
    c.since = monoNow;
    req["id"] = c.id;
    w.put(frameLine(req));
}

// ---------------------------------------------------------------------------
// What the other machine may ask for: listing and sending, nothing else.
// ---------------------------------------------------------------------------

/// A worker: run one request and queue its answer, then free its place in
/// `busy`. It gives up waiting once `over`.
private void work(Site site, string machine, bool trusted, string line, Chan!string answers, Shared!size_t busy,
    Shared!bool over)
{
    scope (exit) busy.update((ref size_t n) { n--; });
    string reply;
    // Whatever goes wrong, the asker gets an answer and the slot is freed.
    try reply = serveOp(site, machine, trusted, line, over);
    catch (Exception e)
        reply = frameLine(JSONValue(["re": JSONValue(intField(parseFrame(line).orElse(JSONValue(null)), "id", 0)),
            "status": JSONValue("refused"), "note": JSONValue("failed on the target machine: " ~ e.msg)]));
    answers.put(reply);
}

/// The answer to one request from `machine`. An unknown `op` is refused;
/// a target is always a session of this machine, so nothing is relayed.
private string serveOp(const ref Site site, string machine, bool trusted, string line, Shared!bool over)
{
    import nano.handle : plausibleId;
    auto req = parseFrame(line).orElse(JSONValue(string[string].init));
    JSONValue r = ["re": JSONValue(intField(req, "id", 0))];
    void refuse(Status s, string note) { immutable string status = s; r["status"] = status; r["note"] = note; }
    immutable to = textField(req, "to");
    switch (textField(req, "op"))
    {
        case "list":
            r["sessions"] = sessionsJson(listening(site));
            break;
        case "resolve":
            Outcome why;
            RemoteSession[] found;
            immutable id = resolveHere(site, to, why);
            foreach (s; listening(site)) if (id.length && s.id == id) found ~= s;
            if (found.length) r["sessions"] = sessionsJson(found);
            else if (id.length) refuse(Status.notRunning, "the session has just ended");
            else refuse(why.status, why.note);
            break;
        case "send":
            if (!plausibleId(to)) { refuse(Status.refused, "the target is not a session id"); break; }
            auto params = "params" in req.objectNoRef;
            if (params is null) { refuse(Status.refused, "no message"); break; }
            auto pm = stampInbound(*params, machine, trusted);
            if (pm.isErr) { refuse(Status.refused, pm.unwrapErr("checked isErr")); break; }
            string note;
            immutable status = imported!"nano.peers".send(site.peersDir, to, pm.unwrap("checked isErr"), note, over);
            refuse(status, note);
            break;
        case "deliver":
            r["results"] = deliverAll(site, machine, trusted, req, over);
            break;
        default:
            refuse(Status.refused, "not something a linked machine may ask for");
    }
    return frameLine(r);
}

/// Hand `pms` to session `id`: a thread of `deliverGroups`.
private imported!"nano.outbox".Delivery deliverGroup(string peersDir, string id, immutable(imported!"nano.peers".PeerMessage)[] pms,
    Shared!bool over, Duration limit)
{
    typeof(return) d;
    d.status = imported!"nano.peers".sendBatch(peersDir, id, pms, d.note, d.retry, over, limit);
    return d;
}

/// The messages for one session, and where in the request each of them is.
private struct Group { string id; immutable(imported!"nano.peers".PeerMessage)[] pms; size_t[] at; }

/// Hand each of `groups` to its session; what came of each. `total` is for
/// all of them, `each` for one. Sessions that are slow to answer must not hold
/// up the others: several are asked at once, so that even the last of a full
/// batch (`maxWaiting` sessions) has its turn in time.
private imported!"nano.outbox".Delivery[] deliverGroups(string peersDir, const Group[] groups, Shared!bool over, Duration total,
    Duration each)
{
    import nano.outbox : Delivery;
    import nano.safeio : Join, spawn;
    import std.algorithm : min;
    enum size_t atOnce = 16;
    Delivery[] results;
    auto start = monoNow;
    while (results.length < groups.length)
    {
        auto turn = groups[results.length .. min(results.length + atOnce, groups.length)];
        immutable left = total - since(start);
        Join!Delivery[] running;
        if (left > 1.seconds && !over.get)
            foreach (g; turn)
            {
                Duration limit = min(left, each);
                running ~= spawn(&deliverGroup, peersDir, g.id, g.pms, over, limit);
            }
        foreach (n; 0 .. turn.length)
            results ~= n < running.length ? running[n].join()
                : Delivery(Status.unreachable, "the target machine ran out of time", true);
    }
    return results;
}

/// Hand out messages that waited for this machine, those for one session
/// together and in order; what came of each. `retry` marks the ones that
/// should be sent again.
private JSONValue deliverAll(const ref Site site, string machine, bool trusted, const JSONValue req, Shared!bool over)
{
    import nano.outbox : Delivery, seen;
    import nano.peers : PeerMessage;
    import std.algorithm : any;
    const(JSONValue)[] all;
    if (auto list = "messages" in req.objectNoRef)
        if (list.type == JSONType.array) all = list.arrayNoRef;
    if (all.length > imported!"nano.outbox".maxWaiting) all = all[0 .. imported!"nano.outbox".maxWaiting];
    auto results = new Delivery[all.length];
    Group[] groups;
    auto start = monoNow;
    // Under the sender's own limit for an answer to all of them.
    enum total = 100.seconds;
    PeerMessage[] parsed;
    size_t[] from; // where in `all` each of them is
    foreach (i, e; all)
    {
        auto params = e.type == JSONType.object ? "params" in e.objectNoRef : null;
        if (params is null) { results[i] = Delivery(Status.refused, "no message"); continue; }
        auto pm = stampInbound(*params, machine, trusted);
        if (pm.isErr) { results[i] = Delivery(Status.refused, pm.unwrapErr("checked isErr")); continue; }
        parsed ~= pm.unwrap("checked isErr");
        from ~= i;
    }
    // Before the targets are looked up, which may be gone since. Once for
    // all: the file can be long.
    const taken = seen(site.peersDir, parsed);
    foreach (n, m; parsed)
    {
        immutable i = from[n];
        if (taken[n]) { results[i] = Delivery(Status.delivered); continue; }
        Outcome why;
        immutable id = resolveHere(site, textField(all[i], "to"), why);
        if (!id.length) { results[i] = Delivery(why.status, why.note); continue; }
        size_t g;
        while (g < groups.length && groups[g].id != id) g++;
        if (g == groups.length) groups ~= Group(id);
        groups[g].pms ~= m;
        groups[g].at ~= i;
    }
    foreach (n, d; deliverGroups(site.peersDir, groups, over, total - since(start), 10.seconds))
        foreach (i; groups[n].at) results[i] = d;
    // One may have been taken with its answer too late: it did arrive.
    if (results.any!(d => d.retry))
        foreach (n, there; seen(site.peersDir, parsed))
            if (there && results[from[n]].retry) results[from[n]] = Delivery(Status.delivered);
    JSONValue[] r;
    foreach (d; results)
    {
        immutable string status = d.status;
        r ~= JSONValue(["status": JSONValue(status), "note": JSONValue(d.note), "retry": JSONValue(d.retry)]);
    }
    return JSONValue(r);
}

unittest // slow sessions don't keep a healthy one from its messages
{
    import nano.control : TurnControl;
    import nano.peers : PeerListener, PeerMessage, PeerRouter, TestPump;
    import core.atomic : atomicLoad;
    import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : thisProcessID;
    auto root = buildPath(tempDir, format("nd-r-fair-%s", thisProcessID));
    if (root.exists) rmdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    mkdirRecurse(root);
    PeerListener[] open;
    scope (exit) foreach (ref l; open) l.close();
    Group[] groups;
    void add(string to)
    {
        auto pm = PeerMessage("sess-s", "t", "hi", "id-" ~ to);
        pm.keep = 7200;
        groups ~= Group(to, [pm]);
    }
    foreach (i; 0 .. 5)
    {
        auto stuck = PeerRouter.make(atomicLoad(new shared TurnControl)); // nobody routes
        open ~= PeerListener.listen(root, format("slow-%s", i), stuck.requests, root);
        add(format("slow-%s", i));
    }
    auto router = PeerRouter.make(atomicLoad(new shared TurnControl));
    router.confirm(false);
    open ~= PeerListener.listen(root, "well", router.requests, root);
    add("well");
    auto pump = TestPump.start(router);
    scope (exit) pump.stop();
    // One after the other, two slow ones would use up the time.
    const r = deliverGroups(root, groups, Shared!bool.make(false), 1400.msecs, 300.msecs);
    assert(r.length == 6 && r[5].status == Status.delivered, r[$ - 1].note);
    foreach (d; r[0 .. 5]) assert(d.retry && d.status != Status.delivered, d.note);
}

/// The listening session here that `to` names, by the local rules but not
/// with their error texts, which would name directories; else null and `why`.
private string resolveHere(const ref Site site, string to, out Outcome why)
{
    import nano.cross_session : resolve;
    import nano.session_history : HistoryError;
    import std.algorithm : canFind;
    auto infos = asInfos(listening(site));
    try return resolve(to, infos).id;
    catch (HistoryError e)
        why = e.msg.canFind("ambiguous") ? Outcome(Status.refused, "the address matches several sessions there; use a handle or id")
            : Outcome(Status.notRunning, "no session listening for messages there matches");
    return null;
}

/// The sessions here that accept messages.
private RemoteSession[] listening(const ref Site site)
{
    import nano.cross_session : listeningSessions;
    RemoteSession[] r;
    foreach (i; listeningSessions(site.peersDir, site.sessionDir)) r ~= RemoteSession(i.id, i.name, i.title);
    return r;
}

private imported!"nano.cross_session".SessionInfo[] asInfos(const RemoteSession[] all)
{
    typeof(return) r;
    foreach (s; all)
    {
        imported!"nano.cross_session".SessionInfo i;
        i.id = s.id;
        i.name = s.name;
        i.title = s.title;
        i.live = true;
        r ~= i;
    }
    return r;
}

// ---------------------------------------------------------------------------
// The answering end: `nano-coder peers bridge`.
// ---------------------------------------------------------------------------

/// Why no other machine may go by this machine's own name: an answer to
/// `x@<it>` would stay here.
private string ownName(string self)
{
    return format("\"%s\" is the name of the machine it was given on; use another in [[session_remotes]] or --from, or set session_machine_name", self);
}

/// The configured remote whose learned key hash is that of `key`.
private Option!Remote identify(const ref Site site, string key)
{
    if (key.length)
        foreach (r; site.remotes)
            if (r.ssh.length && readSmall(site.file(r.name, ".peer")) == sha256(key))
                return some(Remote(r.name, r.ssh, r.trust));
    return Option!Remote(none);
}

/// Answer one link on `inFd`/`outFd` until it ends; the exit status. The
/// caller is `from` when this machine's user said so (a forced command in
/// `authorized_keys`), else the remote whose key it shows, else unknown: it
/// then goes by the name it claims, which can't be a configured one, and is
/// never trusted.
int runBridge(Site site, string from, int inFd, int outFd, Shared!bool stop, Beat beat = Beat.init)
{
    import nano.safeio : stdErr;
    setNonBlocking(inFd);
    setNonBlocking(outFd);
    auto w = Wire(inFd, outFd);
    int fail(string why)
    {
        w.put(frameLine(JSONValue(["fatal": why])));
        w.flush(2.seconds);
        return 1;
    }
    if (!site.prepare) return fail("the other machine can't create its private directory " ~ site.peersDir ~ "/remotes");
    string line;
    if (!w.await(30.seconds, stop, line)) return fail("no greeting arrived");
    auto greeting = parseHello(line, site.self, site.version_);
    if (greeting.isNone) return fail("the greeting is not one of nano-coder's");
    auto parsed = greeting.unwrap("checked isNone");
    if (parsed.isErr) return fail(parsed.unwrapErr("checked isErr"));
    auto hello = parsed.unwrap("checked isErr");

    auto known = from.length ? some(site.remote(from).orElse(Remote(from))) : identify(site, hello.key);
    auto claimed = site.remote(hello.name);
    Hello mine;
    mine.v = protocolVersion;
    mine.name = site.self;
    mine.version_ = site.version_;
    // Our own secret's hash, for the machine to know us by when we dial it.
    immutable own = known.isSome ? known.unwrap("checked isSome").name : hello.name;
    foreach (r; site.remote(own))
        if (r.ssh.length)
        {
            auto key = ownKey(site, own);
            if (key.isErr) return fail(key.unwrapErr("checked isErr"));
            mine.peer = sha256(key.unwrap("checked isErr"));
        }
    w.put(helloLine(mine));

    // When both machines dial at once each learns the other's hash from the
    // other's greeting: give our own dial a moment to get it.
    bool dialling()
    {
        foreach (r; claimed)
            return r.ssh.length && tryLockFile(site.file(r.name, ".lock"), true) == LockResult.contended;
        return false;
    }
    if (known.isNone && dialling)
        for (auto start = monoNow; known.isNone && since(start) < 3.seconds && !w.ended && !stop.get; w.pump(50))
            known = identify(site, hello.key);

    immutable identified = known.isSome;
    string[] taken = [site.self];
    foreach (r; site.remotes) taken ~= r.name;
    auto remote = known.orElse(Remote(unverifiedName(hello.name, taken)));
    if (remote.name == site.self) return fail(ownName(site.self));
    immutable name = remote.name, hash = sha256(hello.key);
    immutable token = randomHex();
    auto bind = lockSmall(site.file(name, ".bind"));
    string expected; // what our claim left in the file
    bool asked;
    for (auto start = monoNow; !bind.held; )
    {
        const s = linkState(site, name);
        if (s.direction == "in")
        {
            // The same machine calling again: its old link is dead or dying.
            if (!identified && s.hash != hash)
                return fail(format("another machine is already linked under the name \"%s\"; set session_machine_name on one of them", name));
            if (!asked) { asked = true; expected = claim(site.file(name, ".in"), token); }
        }
        // Of two simultaneous dials the one from the lesser name wins.
        else if (s.phase == "live" || (s.phase == "connecting" && site.self < hello.name))
        {
            w.put("{\"duplicate\":1}\n");
            w.flush(2.seconds);
            return 0;
        }
        if (since(start) > 20.seconds) return fail("the machines' other link did not end in time");
        if (w.ended || stop.get) return 0;
        w.pump(50);
        bind = lockSmall(site.file(name, ".bind"));
    }
    if (!asked) expected = claim(site.file(name, ".in"), token);
    auto why = serveLink(site, name, identified && remote.trust, w, stop, beat, Shared!size_t.make(0), () {
        setState(site, name, LinkState("live", "in", null, hash));
        w.put("{\"ready\":1}\n");
    }, (bool idle) {
        if (readSmall(site.file(name, ".in")) != expected) return "a newer link replaced this one";
        // Known by now: the caller redials and gets its configured name.
        if (!identified && idle && identify(site, hello.key).isSome) return "this machine now knows the caller";
        return null;
    });
    if (!w.ended) { w.put(frameLine(JSONValue(["bye": why.length ? why : "the bridge was stopped"]))); w.flush(1.seconds); }
    setState(site, name, LinkState("down", "in", why.length ? why : "the bridge was stopped", hash));
    return 0;
}

// ---------------------------------------------------------------------------
// The dialling end: a thread per remote in each session with messages on.
// ---------------------------------------------------------------------------

/// A session's diallers. They stop with `close`, or with the process.
struct Remotes
{
    private Shared!bool stop;
    private JoinHandle[] threads;
    /// Lines for the user: a remote that can't be reached, with its cause,
    /// once per cause; of those not read yet only each remote's latest.
    Chan!string notices;

    /// Start a dialler for every remote with an ssh destination. `command`
    /// (tests) runs instead of ssh.
    static Remotes start(Site site, immutable(string)[] command = null, Beat beat = Beat.init)
    {
        Remotes r;
        r.stop = Shared!bool.make(false);
        r.notices = Chan!string.make;
        if (!site.prepare)
        {
            if (site.remotes.length) r.notices.put("can't create the private directory " ~ site.peersDir ~ "/remotes");
            return r;
        }
        foreach (m; site.remotes)
            if (m.name == site.self) r.notices.put(ownName(site.self));
            else if (m.ssh.length)
                r.threads ~= spawnDaemon(&dial, site, m.name, command.length ? command : sshCommand(m.ssh).idup, beat, r.stop, r.notices);
        return r;
    }

    /// Hang up what this session dialled and wait until it is gone.
    void close()
    {
        if (!stop) return;
        stop.update((ref bool b) { b = true; });
        foreach (ref t; threads) t.join();
        threads = null;
    }
}

/// Queue that `name` can't be reached. It replaces the machine's notice still
/// waiting, if any: a long turn leaves them unread while the cause may change
/// with every dial. Only `name`'s own dialler may call this for it.
private void putUnreachable(Chan!string notices, string name, string why)
{
    import std.algorithm : startsWith;
    immutable about = name ~ " is unreachable: "; // no other notice starts so: a name has no spaces
    bool replaced;
    notices.edit((ref string[] waiting) {
        foreach (ref n; waiting)
            if (n.startsWith(about)) { n = about ~ why; replaced = true; }
    });
    if (!replaced) notices.put(about ~ why);
}

unittest // causes that keep changing while nobody reads leave one notice per machine
{
    import std.conv : to;
    auto notices = Chan!string.make;
    notices.put("a start-up notice");
    foreach (i; 0 .. 100)
    {
        putUnreachable(notices, "there", "cause " ~ i.to!string);
        putUnreachable(notices, "there-2", "other " ~ i.to!string);
    }
    string[] waiting;
    for (string n; notices.tryTake(n); ) waiting ~= n;
    assert(waiting == ["a start-up notice", "there is unreachable: cause 99", "there-2 is unreachable: other 99"]);
    putUnreachable(notices, "there", "cause 99");
    string again;
    assert(notices.tryTake(again), "one that was read is not replaced");
}

private void dial(Site site, string name, immutable(string)[] command, Beat beat, Shared!bool stop, Chan!string notices)
{
    string told;
    void tell(string why)
    {
        if (why == told) return;
        told = why;
        if (why.length) putUnreachable(notices, name, why);
    }
    // Another session (or an inbound link) has it: pass its trouble on.
    void observe()
    {
        const s = linkState(site, name);
        if (s.phase == "live") told = null;
        else if (s.phase == "down" && s.direction == "out" && s.why.length) tell(s.why);
        nap(1.seconds, stop);
    }
    auto lockPath = site.file(name, ".lock"), bindPath = site.file(name, ".bind");
    auto owner = lockSmall(lockPath);
    for (; !owner.held; owner = lockSmall(lockPath))
    {
        observe();
        if (stop.get) return;
    }
    uint failures;
    auto busy = Shared!size_t.make(0);
    while (!stop.get)
    {
        bool live, duplicate;
        string why;
        {
            auto bind = lockSmall(bindPath);
            if (!bind.held) { observe(); continue; }
            try why = dialOnce(site, name, command, beat, stop, busy, live, duplicate);
            catch (Exception e) why = e.msg; // reported below like any failure to connect
            if (stop.get) why = null;
            setState(site, name, LinkState("down", "out", why));
        }
        if (live) { failures = 0; told = null; }
        if (stop.get) return;
        // A lost link is redialled quietly; only failing to connect is news.
        if (!live && !duplicate) tell(why);
        import std.random : uniform;
        nap(backoffMs(failures, uniform!uint).msecs, stop);
        if (failures < 30) failures++;
    }
}

/// Dial once and serve the link until it ends; why it did. `live` says
/// whether it came up, `duplicate` that the machines already have a link.
private string dialOnce(const ref Site site, string name, immutable(string)[] command, Beat beat,
    Shared!bool stop, Shared!size_t busy, out bool live, out bool duplicate)
{
    import nano.procreap : sweepSession, track, untrack;
    import nano.safeio : exitedUnreaped;
    import std.process : Config, pipe, spawnProcess, wait;
    setState(site, name, LinkState("connecting", "out"));
    auto key = ownKey(site, name);
    if (key.isErr) return key.unwrapErr("checked isErr");
    auto inP = pipe(), outP = pipe(), errP = pipe();
    Config cfg;
    // Its own session: Ctrl-C in the terminal must not reach it, ssh can't
    // prompt there, and the whole of it can be ended.
    cfg.preExecFunction = () nothrow @nogc { setsid(); return true; };
    auto pid = spawnProcess(command, inP.readEnd, outP.writeEnd, errP.writeEnd, null, cfg);
    immutable sid = pid.processID;
    track(sid);
    auto w = Wire(outP.readEnd.fileno, inP.writeEnd.fileno, errP.readEnd.fileno);
    foreach (fd; [w.inFd, w.outFd, w.errFd])
    {
        setNonBlocking(fd);
        // A /relaunch must not keep the command's stdin open: it would stay.
        setCloexec(fd);
    }

    /// End the command (at once unless it is ending by itself); its status.
    Option!int hangUp()
    {
        w.dropOutput();
        inP.writeEnd.close();
        // Its stdin ended, so it leaves by itself unless it is stuck.
        auto start = monoNow;
        bool left = exitedUnreaped(sid);
        for (; !left && since(start) <= 500.msecs; left = exitedUnreaped(sid)) w.pump(20);
        // Either way what it started (a ProxyCommand's child) may still run.
        // Sweep before `wait`: once reaped, its pid (= sid) can be reused.
        sweepSession(sid);
        untrack(sid);
        auto status = wait(pid);
        return left ? some(status) : Option!int(none);
    }
    bool hungUp;
    scope (exit) if (!hungUp) hangUp();
    string gone(string otherwise)
    {
        hungUp = true;
        immutable ended = w.ended && !w.fault.length;
        auto status = hangUp();
        w.pump(0); // the last of stderr
        foreach (s; status) if (ended) return exitCause(s, w.errTail);
        return w.fault.length ? w.fault : otherwise;
    }

    Hello mine;
    mine.v = protocolVersion;
    mine.name = site.self;
    mine.version_ = site.version_;
    mine.key = key.unwrap("checked isErr");
    w.put(helloLine(mine));
    string line;
    bool greeted;
    // A login banner may precede the greeting; ssh itself gives up first on
    // a host that doesn't answer.
    for (auto start = monoNow; since(start) < 45.seconds; )
    {
        if (!w.await(45.seconds, stop, line)) return gone("it did not answer in time");
        if (!greeted)
        {
            foreach (h; parseHello(line, site.self, site.version_))
            {
                if (h.isErr) return h.unwrapErr("checked isErr");
                auto theirs = h.unwrap("checked isErr");
                // Each end picks the links' lock and proves who it is by these
                // names: under another one, both machines' links would stay.
                if (theirs.name != name) return format("it is called \"%s\"; use that name in [[session_remotes]], or set session_machine_name = \"%s\" on it",
                    theirs.name, name);
                if (theirs.peer.length && readSmall(site.file(name, ".peer")) != theirs.peer)
                    writeSmall(site.file(name, ".peer"), theirs.peer);
                greeted = true;
            }
            continue;
        }
        foreach (j; parseFrame(line))
        {
            if (auto why = textField(j, "fatal")) return clean(why, 600);
            if (auto why = textField(j, "bye")) return clean(why, 600);
            if (intField(j, "duplicate", 0)) { duplicate = true; return "the machines are already linked"; }
            if (intField(j, "ready", 0))
            {
                immutable trusted = site.remote(name).orElse(Remote.init).trust;
                return serveLink(site, name, trusted, w, stop, beat, busy, () {
                    live = true;
                    setState(site, name, LinkState("live", "out"));
                }, (bool idle) => string.init);
            }
        }
    }
    return gone("it did not answer in time");
}

// ---------------------------------------------------------------------------
// The sessions' side: asking over a link this machine has.
// ---------------------------------------------------------------------------

/// What came of asking a machine something.
struct Answer
{
    JSONValue reply; /// the answer; null when there is none
    string why; /// no answer: the cause
    /// No answer, but the request may have been carried out.
    bool uncertain;

    /// Whether the machine answered.
    bool ok() const => !why.length;
}

/// Ask every machine in `names` `request` over its link, all at once, and
/// wait at most `limit` for all of them.
Answer[] askAll(const ref Site site, const string[] names, const JSONValue request, Duration limit)
{
    import core.sys.posix.poll : POLLIN;
    import nano.peers : unixSocket;
    import std.socket : Socket, SocketException, UnixAddress;
    auto line = frameLine(request);
    auto r = new Answer[names.length];
    auto input = new char[][names.length];
    auto socks = new Option!Socket[names.length];
    auto fds = new pollfd[names.length];
    foreach (i, name; names)
    {
        fds[i] = pollfd(-1, POLLIN);
        auto s = unixSocket();
        try
        {
            s.blocking = false;
            s.connect(new UnixAddress(site.socket(name)));
            if (!sendLine(s.handle, line)) throw new SocketException("busy");
            fds[i].fd = s.handle;
            socks[i] = some(s);
        }
        catch (SocketException)
        {
            // Nobody serves a link to it.
            s.close();
            r[i].why = unreachableWhy(site, name);
        }
    }
    scope (exit) foreach (ref o; socks) foreach (s; o) s.close();
    auto start = monoNow;
    for (;;)
    {
        size_t waiting;
        foreach (i, ref f; fds)
        {
            if (f.fd < 0) continue;
            waiting++;
            if (!f.revents) continue;
            f.revents = 0;
            ubyte[16_384] buf = void;
            immutable got = readFd(f.fd, buf[]);
            if (got > 0) input[i] ~= Wire.text(buf[0 .. got]);
            immutable at = input[i].indexOf('\n');
            if (at >= 0)
                foreach (j; parseFrame(input[i][0 .. at])) r[i].reply = j;
            if (at < 0 && got > 0 && input[i].length <= maxLineBytes) continue;
            f.fd = -1;
            waiting--;
            if (r[i].reply.type == JSONType.object) continue;
            r[i].why = "the link was lost";
            r[i].uncertain = true;
        }
        if (!waiting) return r;
        immutable left = (limit - since(start)).total!"msecs";
        if (left <= 0) break;
        pollFds(fds, left > 100 ? 100 : 20);
    }
    foreach (i, ref f; fds)
        if (f.fd >= 0) { r[i].why = "no answer in time"; r[i].uncertain = true; }
    return r;
}

/// Why no link to `name` exists.
string unreachableWhy(const ref Site site, string name)
{
    const s = linkState(site, name);
    auto conf = site.remote(name);
    if (s.phase == "connecting") return "still connecting";
    if (s.phase == "down" && s.why.length) return s.why;
    if (conf.isNone) return format("no machine \"%s\" is linked or configured in [[session_remotes]]", name);
    if (!conf.unwrap("checked isNone").ssh.length) return "it has not dialled in";
    return "not linked";
}

/// The machines worth asking: the configured ones, then others that are
/// linked because they dialled in.
string[] machines(const ref Site site)
{
    import nano.handle : invalidHandle;
    import std.algorithm : canFind, endsWith, sort;
    import std.file : FileException, SpanMode, dirEntries, exists;
    import std.path : baseName, buildPath;
    string[] names, inbound;
    foreach (r; site.remotes) if (r.name != site.self) names ~= r.name;
    immutable dir = buildPath(site.peersDir, "remotes");
    try
        if (dir.exists)
            foreach (e; dirEntries(dir, "*.state", SpanMode.shallow))
            {
                immutable name = e.name.baseName[0 .. $ - ".state".length];
                if (invalidHandle(name) is null && !names.canFind(name) && site.socket(name).exists) inbound ~= name;
            }
    catch (FileException) {} // an unreadable directory: only the configured ones
    inbound.sort();
    return names ~ inbound;
}

/// One machine's sessions, or why they are not known.
struct Listing
{
    string machine;
    RemoteSession[] sessions;
    string why; /// not known: the cause
    bool linked; /// with `why`: the machine did answer, but not with its sessions

    /// The line that says why the sessions are not known.
    string problem() const => format(linked ? "%s: linked, but didn't list its sessions (%s)" : "%s: unreachable (%s)", machine, why);
}

/// What `machine`'s answer to a `list` request says.
private Listing listingOf(string machine, const Answer a)
{
    if (!a.ok) return Listing(machine, null, a.why);
    if (a.reply.type == JSONType.object && textField(a.reply, "status").length)
    {
        auto list = "sessions" in a.reply.objectNoRef;
        if (list is null || list.type != JSONType.array)
        {
            auto got = parseStatus(a.reply);
            return Listing(machine, null, got.note.length ? got.note : "it gave no reason", got.status != Status.unreachable);
        }
    }
    return Listing(machine, parseSessions(a.reply));
}

unittest // a refusal to list is not an empty list
{
    import std.algorithm : startsWith;
    Listing of(string reply) => listingOf("there", Answer(parseJSON(reply)));
    auto busy = of(`{"re":1,"status":"refused","note":"the target machine is busy;\u001btry again"}`);
    assert(busy.why == "the target machine is busy; try again" && busy.linked, busy.why);
    assert(busy.problem == "there: linked, but didn't list its sessions (the target machine is busy; try again)", busy.problem);
    assert(of(`{"re":1,"status":"refused"}`).why.length, "also without a note");
    // Our own end answers so when the link is lost.
    auto lost = listingOf("there", Answer(lostAnswer("no answer in time")));
    assert(lost.why.length && lost.problem.startsWith("there: unreachable (no answer in time"), lost.problem);
    assert(listingOf("there", Answer(JSONValue(null), "no route")).problem == "there: unreachable (no route)");
    assert(of(`{"re":1,"sessions":[]}`) == Listing("there"));
    assert(of(`{"re":1,"sessions":[{"id":"s1"}]}`).sessions.length == 1);
}

/// The sessions listening on `only`, or on every known machine, asked all at
/// once for at most `limit`, so a slow one can't hold a listing up.
Listing[] listRemotes(const ref Site site, string only = null, Duration limit = 3.seconds)
{
    auto names = only.length ? [only] : machines(site);
    Listing[] r;
    foreach (i, a; askAll(site, names, JSONValue(["op": "list"]), limit))
    {
        // A machine that only dialled in is no longer known once it left.
        if (!a.ok && !a.uncertain && !only.length && site.remote(names[i]).isNone) continue;
        r ~= listingOf(names[i], a);
    }
    return r;
}

/// A line per known machine for `/messages`.
string[] statusLines(const ref Site site)
{
    string[] r;
    foreach (l; listRemotes(site))
        r ~= l.why.length ? l.problem
            : format("%s: linked, %s session%s listening%s", l.machine, l.sessions.length, l.sessions.length == 1 ? "" : "s",
                site.remote(l.machine).orElse(Remote.init).trust ? ", trusted" : "");
    return r ~ imported!"nano.outbox".waitingLines(site.peersDir);
}

/// Whether messages for `machine` may be kept while it can't be reached: it
/// is configured, or has been linked. Any other name may be a typo.
bool mayQueue(const ref Site site, string machine)
{
    return machine != site.self && (site.remote(machine).isSome || linkState(site, machine).phase.length);
}

/// The session `to` on `machine` per that machine's rules, or none with why
/// (and the status to report) set. A link still being set up gets a moment.
Option!RemoteSession resolveRemote(const ref Site site, string to, string machine, out Status status, out string why)
{
    auto req = JSONValue(["op": "resolve", "to": to]);
    Answer a;
    for (auto start = monoNow; ; sleepFor(100.msecs))
    {
        a = askAll(site, [machine], req, 20.seconds)[0];
        if (a.ok || a.uncertain || linkState(site, machine).phase != "connecting" || since(start) > 5.seconds) break;
    }
    if (!a.ok) { status = Status.unreachable; why = a.why; return Option!RemoteSession(none); }
    foreach (s; parseSessions(a.reply)) return some(s);
    auto got = parseStatus(a.reply);
    status = got.status;
    why = got.note;
    return Option!RemoteSession(none);
}

/// Deliver `pm` to session `id` on `machine`, trying once. A message whose answer was lost is `unreachable` with `uncertain` set.
Status sendRemote(const ref Site site, string id, string machine, imported!"nano.peers".PeerMessage pm,
    out string note, out bool uncertain)
{
    import nano.peers : paramsOf;
    auto req = JSONValue(["op": JSONValue("send"), "to": JSONValue(id),
        "params": paramsOf(pm)]);
    // The other side reads no longer line; say so rather than lose the link.
    if (frameLine(req).length > maxMessageBytes) { note = "message too long"; return Status.refused; }
    auto a = askAll(site, [machine], req, answerLimit + 10.seconds)[0];
    if (!a.ok)
    {
        note = a.uncertain ? a.why ~ maybeArrived : a.why;
        uncertain = a.uncertain;
        return Status.unreachable;
    }
    auto got = parseStatus(a.reply);
    note = got.note;
    if (got.status == Status.unreachable)
        if (auto u = "uncertain" in a.reply.objectNoRef) uncertain = u.type == JSONType.true_;
    if (uncertain) note ~= maybeArrived;
    return got.status;
}

// ---------------------------------------------------------------------------

version (unittest) private bool readable(int fd)
{
    import core.sys.posix.poll : POLLIN;
    pollfd[] p = [pollfd(fd, POLLIN)];
    return pollFds(p, 0) > 0;
}

unittest // a link that is hung up writes nothing more: its descriptor may be another's by then
{
    import std.process : pipe;
    auto p = pipe();
    auto w = Wire(-1, p.writeEnd.fileno);
    w.put("stale\n");
    w.dropOutput();
    w.pump(0);
    assert(!readable(p.readEnd.fileno));
    w.outFd = p.writeEnd.fileno;
    w.put("x\n");
    w.pump(0);
    assert(readable(p.readEnd.fileno), "the check sees a write");
}

version (unittest) private int serveFds(Site site, int inFd, int outFd, Shared!bool stop, Shared!size_t busy)
{
    auto w = Wire(inFd, outFd);
    serveLink(site, "there", false, w, stop, Beat.init, busy, () {}, (bool idle) => string.init);
    return 0;
}

unittest // a new link gets no more workers than are left from the ones before
{
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse;
    import std.path : buildPath;
    import std.process : pipe, thisProcessID;
    // Not in the temp dir: a macOS one leaves no room for a socket path.
    auto root = buildPath("/tmp", "nr-busy-" ~ thisProcessID.to!string);
    scope (exit) rmdirRecurse(root);
    mkdirRecurse(root);
    auto site = Site(buildPath(root, "p"), root, "here", "test");
    assert(site.prepare);
    string answered(size_t before)
    {
        auto up = pipe(), down = pipe();
        auto busy = Shared!size_t.make(before);
        auto stop = Shared!bool.make(false);
        up.writeEnd.write("{\"op\":\"nonsense\",\"id\":1}\n");
        up.writeEnd.flush();
        auto serving = imported!"nano.safeio".spawn(&serveFds, site, up.readEnd.fileno, down.writeEnd.fileno, stop, busy);
        auto line = down.readEnd.readln;
        stop.update((ref bool b) { b = true; });
        serving.join();
        for (auto start = monoNow; busy.get != before; sleepFor(1.msecs)) assert(since(start) < 10.seconds, "its place is freed");
        return line;
    }
    import std.algorithm : canFind;
    assert(answered(maxWorkers).canFind("busy"));
    assert(answered(maxWorkers - 1).canFind("not something"));
}

unittest // a caller that is only waited on can't fill the memory
{
    import std.process : pipe;
    auto p = pipe();
    setNonBlocking(p.writeEnd.fileno);
    auto w = Wire(p.readEnd.fileno, -1);
    auto flood = new char[](16_384);
    flood[] = '\n';
    foreach (_; 0 .. 2 * maxLineBytes / flood.length + 4)
    {
        writeNoSigpipe(p.writeEnd.fileno, flood.representation);
        w.pump(0);
        assert(w.input.length <= maxLineBytes + 16_384);
    }
    assert(w.ended && w.fault.length);
}
