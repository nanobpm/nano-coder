/// Inter-session messages (issue #272, part of #264): a session that opts in
/// (`session_messages = true`, or `/messages on`) listens on a Unix socket in
/// the peer registry, and another session's `session_send` tool delivers a
/// message into its steer/queue path.
///
/// Registry: `<peers dir>/<session-id>.sock`, one per listening session, in a
/// directory created mode 0700. The peers dir is `NANO_CODER_PEERS`, else a
/// `peers` folder next to the session logs. A stale socket (a session that
/// died without `close`) is removed by whoever finds it: a refused `connect`
/// whose owner process is gone means the file is unlinked and the sender
/// reports `not running`. Each listener records its owner in
/// `<session-id>.pid` (pid and process start time); while that process runs,
/// a refusing socket is kept and reported busy (issue #349).
///
/// Wire format: one JSON object per line, A2A-shaped so a later A2A bridge
/// maps it directly:
///
///   - request:  `{"jsonrpc":"2.0","id":N,"method":"message/send","params":{
///                 "message":{"role":"user","parts":[{"kind":"text","text":…}],
///                 "messageId":…,"contextId":<sender session id>,
///                 "metadata":{"nano":{"title":…,"confirm":bool}}}}`
///   - response: `{"jsonrpc":"2.0","id":N,"result":{"status":"delivered"|
///                 "queued"|"awaiting confirmation"|"refused"|"not running",
///                 "message":…}}`
///
/// Trust: the receiver serves only a peer whose uid is its own
/// (`socketPeerUid`), and the registry directory is 0700, so another user can
/// neither plant a socket nor connect to one.
///
/// Delivery: the listener thread hands the labelled message to a shared
/// `PeerInbox` the UI thread drains: mid-turn it is queued like a steer
/// (visible, editable and withdrawable in `/queue`); idle it starts a turn.
/// With confirmation on, the UI thread first asks the user to accept or
/// decline and reports the outcome back through the inbox.
///
/// The loop guard (two agents must not ping-pong) lives with the sender: a
/// turn started by a peer message marks the agent (`PeerMessaging.peerTurn`, held by `Agent`), its
/// sends carry `hop` (metadata `nano.hop`) one more than the message that
/// started it, and beyond `session_messages_max_hops` they are refused; a
/// per-pair hourly cap backs it up (issue #350). The target's confirm
/// setting applies as for any send.
module nano.peers;

@safe:

import std.algorithm : canFind, endsWith, startsWith;
import std.array : appender, join;
import std.format : format;
import std.json;
import std.string : strip;
import std.conv : octal;
import core.time : Duration, MonoTime, seconds;

import nano.option : NotNull, nullable;
import nano.result : Result, unwrap, unwrapErr;
import nano.safeio : Chan, Locked, Shared, spawnDaemon, JoinHandle, jsonText;



/// The tool `session_send` registers as (permission rules name it).
enum sendTool = "session_send";

/// The largest message accepted (the request line included): bigger sends
/// are refused before they are read whole.
enum size_t maxMessageBytes = 64 * 1024;
/// Cap on the bytes of idle deliveries awaiting the user: a slow or absent
/// user must not let peers grow the session's memory without bound.
enum size_t maxQueuedBytes = 1024 * 1024;

/// The longest request line a listener reads: a batch of messages that waited
/// for this machine (`sendBatch`). A single message keeps `maxMessageBytes`.
enum size_t maxBatchBytes = 512 * 1024;

/// The label a delivered message carries, e.g.
/// `[from session ab88e980 · ts-performance-matrix] …`, or with the sender's
/// handle (issue #300) `[from perf-matrix · ts-performance-matrix] …`. `late`
/// says when a message that was held up was sent (issue #664).
string label(string senderId, string title, string name = null, string late = null) pure
{
    immutable tail = (title.strip.length ? " · " ~ title.strip : "") ~ (late.length ? " · " ~ late : "") ~ "]";
    if (name.strip.length) return "[from " ~ name.strip ~ tail;
    // Generated ids are `sess-<timestamp>-<random>`: their prefix is shared
    // by every session, so a short label must keep the distinguishing tail.
    auto brief = senderId.length > 8 ? senderId[$ - 8 .. $] : senderId;
    return "[from session " ~ brief ~ tail;
}

unittest
{
    assert(label("rest-ab88e980", "ts-performance-matrix") == "[from session ab88e980 · ts-performance-matrix]");
    assert(label("rest-ab88e980", "  ") == "[from session ab88e980]");
    assert(label("sess-20261124T101010-1234abcd", "") != label("sess-20261124T101010-9876fedc", ""));
    assert(label("short", "t") == "[from session short · t]");
    assert(label("rest-ab88e980", "matrix", "perf") == "[from perf · matrix]");
    assert(label("rest-ab88e980", "", "perf") == "[from perf]");
    assert(label("rest-ab88e980", "t", "perf", "sent then") == "[from perf · t · sent then]");
    assert(label("rest-ab88e980", "", null, "sent then") == "[from session ab88e980 · sent then]");
}

/// The peers directory: `NANO_CODER_PEERS`, else `peers` next to the
/// session logs (`sessionDir`'s parent). Created mode 0700 by `ensureDir`.
string peersDir()
{
    import std.process : environment;
    import std.path : buildPath, dirName;
    import nano.session : sessionDir;
    if (auto x = environment.get("NANO_CODER_PEERS")) return x;
    return buildPath(sessionDir().dirName, "peers");
}

/// Create the peers directory (and parents) mode 0700; tighten an existing
/// one's mode. Returns false when it can't be made a private directory.
bool ensureDir(string dir)
{
    import std.file : exists, isDir, mkdirRecurse, getAttributes;
    import std.path : dirName;
    import nano.safeio : mkdirMode;
    import core.stdc.errno : errno, EEXIST;
    if (dir.exists) return dir.isDir && tighten(dir);
    auto parent = dir.dirName;
    if (parent.length && parent != dir && !parent.exists) mkdirRecurse(parent);
    if (mkdirMode(dir, octal!700) != 0 && errno != EEXIST) return false;
    return tighten(dir);
}

private bool tighten(string dir)
{
    import std.file : getAttributes;
    import nano.safeio : chmodPath;
    if ((getAttributes(dir) & octal!777) == octal!700) return true;
    return chmodPath(dir, octal!700) == 0;
}

unittest
{
    import std.file : tempDir, rmdirRecurse, exists, getAttributes, mkdirRecurse;
    import std.path : buildPath;
    auto root = buildPath(tempDir, "nano-d-peers-dir");
    scope (exit) rmdirRecurse(root);
    auto dir = buildPath(root, "a", "peers");
    assert(ensureDir(dir));
    assert(dir.exists);
    assert((getAttributes(dir) & octal!777) == octal!700, "private to the user");
    assert(ensureDir(dir), "idempotent");
    // A permissive existing directory is tightened.
    auto loose = buildPath(root, "loose");
    mkdirRecurse(loose);
    assert((getAttributes(loose) & octal!777) != octal!700);
    assert(ensureDir(loose));
    assert((getAttributes(loose) & octal!777) == octal!700);
}

/// One message as the wire carries it (already decoded).
struct PeerMessage
{
    string senderId;
    string senderTitle;
    string text;
    string messageId;
    /// The sender asks the receiver to confirm even when its own
    /// `session_messages_confirm` is off.
    bool confirm;
    /// The sender's handle (issue #300), or null.
    string senderName;
    /// How many sends this thread has taken, this one included (issue #350):
    /// 1 from a user-started turn, N+1 from a turn a hop-N message started.
    /// A message without it (an older sender) counts as hop 1.
    uint hop = 1;
    /// The thread: the originating message's contextId, kept by replies in
    /// both directions (null from an older sender).
    string thread;
    /// For how many seconds the receiver must remember `messageId`, as the
    /// sender may send the message again (issue #664); 0: it is sent once.
    long keep;
    /// How many seconds ago it was sent, for one that waited for a link.
    long age;
    /// The file that keeps it until its session has read it
    /// (`outbox.remember`): this machine's own, never on the wire.
    string taken;
}

/// The `message/send` params, or the error the sender reads.
Result!(PeerMessage, string) parseMessage(JSONValue params) pure
{
    alias R = Result!(PeerMessage, string);
    if (params.type != JSONType.object) return R.err("params must be an object");
    auto m = "message" in params.objectNoRef;
    if (m is null || m.type != JSONType.object) return R.err("params.message must be an object");
    PeerMessage pm;
    if (auto v = "messageId" in m.objectNoRef)
        if (v.type == JSONType.string) pm.messageId = v.str;
    if (auto v = "contextId" in m.objectNoRef)
        if (v.type == JSONType.string) pm.senderId = v.str;
    if (!pm.senderId.length) return R.err("message.contextId (the sender's session id) is required");
    if (auto v = "parts" in m.objectNoRef)
        if (v.type == JSONType.array)
            foreach (p; v.arrayNoRef)
            {
                if (p.type != JSONType.object) continue;
                auto t = "text" in p.objectNoRef;
                if (t !is null && t.type == JSONType.string)
                    pm.text ~= (pm.text.length ? "\n" : "") ~ t.str;
            }
    if (!pm.text.strip.length) return R.err("message has no text part");
    if (auto md = "metadata" in m.objectNoRef)
        if (md.type == JSONType.object)
            if (auto n = "nano" in md.objectNoRef)
                if (n.type == JSONType.object)
                {
                    if (auto v = "title" in n.objectNoRef)
                        if (v.type == JSONType.string) pm.senderTitle = v.str;
                    if (auto v = "name" in n.objectNoRef)
                        if (v.type == JSONType.string) pm.senderName = v.str;
                    if (auto v = "confirm" in n.objectNoRef)
                        if (v.type == JSONType.true_ || v.type == JSONType.false_) pm.confirm = v.boolean;
                    if (auto v = "hop" in n.objectNoRef)
                        if (v.type == JSONType.integer && v.integer >= 1 && v.integer <= uint.max)
                        {
                            import std.conv : to;
                            pm.hop = v.integer.to!uint;
                        }
                    if (auto v = "thread" in n.objectNoRef)
                        if (v.type == JSONType.string) pm.thread = v.str;
                    if (auto v = "keep" in n.objectNoRef)
                        if (v.type == JSONType.integer && v.integer > 0) pm.keep = v.integer;
                    if (auto v = "age" in n.objectNoRef)
                        if (v.type == JSONType.integer && v.integer > 0) pm.age = v.integer;
                }
    return R.ok(pm);
}

/// The request line for `pm` (one JSON object, newline-terminated).
string requestLine(PeerMessage pm, long id) pure
{
    return rpcLine("message/send", paramsOf(pm), id);
}

private string rpcLine(string method, JSONValue params, long id) pure
{
    JSONValue req = [
        "jsonrpc": JSONValue("2.0"),
        "id": JSONValue(id),
        "method": JSONValue(method),
        "params": params,
    ];
    return req.jsonText(JSONOptions.doNotEscapeSlashes) ~ "\n";
}

/// The `message/send` params for `pm`: what `parseMessage` reads.
JSONValue paramsOf(const PeerMessage pm) pure
{
    JSONValue nano = ["title": JSONValue(pm.senderTitle), "confirm": JSONValue(pm.confirm)];
    if (pm.senderName.length) nano["name"] = pm.senderName;
    nano["hop"] = pm.hop ? pm.hop : 1;
    if (pm.thread.length) nano["thread"] = pm.thread;
    if (pm.keep > 0) nano["keep"] = pm.keep;
    if (pm.age > 0) nano["age"] = pm.age;
    JSONValue part = ["kind": JSONValue("text"), "text": JSONValue(pm.text)];
    JSONValue msg = [
        "role": JSONValue("user"),
        "parts": JSONValue([part]),
        "messageId": JSONValue(pm.messageId.length ? pm.messageId : "msg-0"),
        "contextId": JSONValue(pm.senderId),
        "metadata": JSONValue(["nano": nano]),
    ];
    return JSONValue(["message": msg]);
}

unittest
{
    auto line = requestLine(PeerMessage("sess-sender", "a title", "hello there", "m-1", true), 7);
    assert(line.endsWith("\n") && line.canFind(`"method":"message/send"`), line);
    auto v = parseJSON(line);
    auto pm = parseMessage(v["params"]).unwrap("valid request");
    assert(pm.senderId == "sess-sender" && pm.senderTitle == "a title" && pm.text == "hello there" && pm.confirm);
    assert(pm.senderName is null);
    auto named = parseMessage(parseJSON(requestLine(PeerMessage("s", "t", "x", "m", false, "perf"), 1))["params"]);
    assert(named.unwrap("valid").senderName == "perf");
    assert(pm.messageId == "m-1");
    // Two text parts join with a newline.
    auto two = parseJSON(`{"message":{"role":"user","parts":[{"kind":"text","text":"a"},{"kind":"text","text":"b"}],"messageId":"m","contextId":"s"}}`);
    assert(parseMessage(two).unwrap("two parts").text == "a\nb");
    // No text, no contextId: refused.
    assert(parseMessage(parseJSON(`{"message":{"role":"user","parts":[],"messageId":"m","contextId":"s"}}`)).isErr);
    assert(parseMessage(parseJSON(`{"message":{"role":"user","parts":[{"kind":"text","text":"x"}],"messageId":"m"}}`)).isErr);
    // Issue #350: hop and thread round-trip; a message without them is hop 1.
    auto hopped = PeerMessage("s", "t", "x", "m");
    hopped.hop = 3;
    hopped.thread = "s/msg-1";
    auto back = parseMessage(parseJSON(requestLine(hopped, 1))["params"]).unwrap("valid");
    assert(back.hop == 3 && back.thread == "s/msg-1");
    assert(pm.hop == 1 && two.parseMessage.unwrap("old").hop == 1);
}

/// The delivery outcomes `session_send` reports (the response's `status`).
enum Status : string
{
    delivered = "delivered",
    queued = "queued",
    awaiting = "awaiting confirmation",
    refused = "refused",
    notRunning = "not running",
    /// The target's machine can't be reached (issue #663).
    unreachable = "unreachable",
}

/// The response line for one request; `retry`: not taken, but it may be later.
private string responseLine(JSONValue id, Status status, string message, bool retry = false) pure
{
    JSONValue result = ["status": JSONValue(status), "message": JSONValue(message)];
    if (retry) result["retry"] = true;
    JSONValue resp = [
        "jsonrpc": JSONValue("2.0"),
        "id": id,
        "result": result,
    ];
    return resp.jsonText(JSONOptions.doNotEscapeSlashes) ~ "\n";
}

/// Binding the registry socket failed (another live session of the same id,
/// or an unwritable directory).
class ListenError : Exception
{
    this(string msg) pure @safe { super(msg); }
}

/// How the listener reacts to a failed `accept`.
enum AcceptFailure
{
    transient, /// the pending peer's own failure (a probe that left): retry at once
    resource,  /// out of fds/memory: retry after a back-off so the loop can't spin
    fatal,     /// the listening socket itself is gone: stop serving
}

/// Classify an `accept` errno. A peer that connected and left at once (a
/// liveness probe) fails with ECONNABORTED, or EINVAL on macOS; anything not
/// known to be per-connection backs off rather than busy-looping.
AcceptFailure classifyAcceptError(int err) pure nothrow @nogc
{
    import core.stdc.errno : EBADF, ENOTSOCK, ECONNABORTED, EINVAL, EINTR,
        EAGAIN, EWOULDBLOCK, EPROTO;
    if (err == EBADF || err == ENOTSOCK) return AcceptFailure.fatal;
    if (err == ECONNABORTED || err == EINVAL || err == EINTR || err == EAGAIN
        || err == EWOULDBLOCK || err == EPROTO)
        return AcceptFailure.transient;
    return AcceptFailure.resource;
}

unittest // accept errors: probes retry, resource exhaustion backs off, a dead socket stops
{
    import core.stdc.errno : EBADF, ENOTSOCK, ECONNABORTED, EINVAL, EMFILE,
        ENFILE, ENOBUFS, ENOMEM;
    assert(classifyAcceptError(ECONNABORTED) == AcceptFailure.transient);
    assert(classifyAcceptError(EINVAL) == AcceptFailure.transient);
    foreach (e; [EMFILE, ENFILE, ENOBUFS, ENOMEM])
        assert(classifyAcceptError(e) == AcceptFailure.resource);
    assert(classifyAcceptError(EBADF) == AcceptFailure.fatal);
    assert(classifyAcceptError(ENOTSOCK) == AcceptFailure.fatal);
}

/// One accepted connection's parsed message, handed from the listener
/// thread to the UI thread (which routes it and fills `reply`).
struct PeerRequest
{
    PeerMessage pm;
    /// The UI thread's answer: status and note for the sender (a handle:
    /// default-constructible, always set before the request is put).
    Shared!ReplyCell reply;
    /// The messages that come with `pm`, after it (`sendBatch`).
    immutable(PeerMessage)[] more;
    /// The registry's directory, where taken messages are remembered.
    string dir;
    /// The session that takes them.
    string session;
    /// No message, but word that the session has outcomes of its own queued
    /// messages to read (`outbox.takeOutcomes`); its id is `pm.senderId`.
    bool outcomes;
    /// No message, but word that messages which this session, `pm.senderId`,
    /// took before it was restarted are still unread (`outbox.takenIn`).
    bool unread;
    /// When its sender stops waiting for the answer: not taken after that.
    MonoTime by = MonoTime.max;

    /// Whether to route it: claims it unless its sender was, or is about to
    /// be, told that it was not taken.
    private bool claim()
    {
        import nano.clock : monoNow;
        bool live;
        immutable late = monoNow >= by;
        reply.update((ref ReplyCell c) {
            if (late && !c.resolved) c.expired = true;
            if (!c.expired) { c.claimed = true; live = true; }
        });
        return live;
    }
}

struct ReplyCell
{
    bool resolved;
    Status status;
    string note;
    /// Routing took the request (it is about to be answered): a timeout
    /// must wait for that answer rather than expire it.
    bool claimed;
    /// The listener gave up waiting and told the sender `refused`: routing
    /// must drop the request, or a retry of the "failed" send runs twice.
    bool expired;
    /// Refused, but only for now.
    bool retry;
}

/// The peers-dir file whose flock serializes every listener's owner claim
/// (issue #370); one fixed name, so the directory never grows per session.
enum claimLockName = ".claim.lock";

/// A listening session's end of the registry: the socket file it owns.
/// `close` stops the listener and removes the socket (idempotent). A struct
/// (one impl per listener), so no new reference type.
struct PeerListener
{
    import std.socket : Socket;
    import nano.option : NotNull, nullable;
    private NotNull!Impl impl;

    private static final class Impl
    {
        string path;
        /// The registry directory and session id (for the pid file).
        string dir, id;
        string sessionDir; /// see `listen`
        /// Set at listen() and never nulled (close() is idempotent via
        /// `closed`); a bare reference because the impl is filled by field.
        @nullable("set at listen(), never nulled")
        Socket listener;
        JoinHandle thread;
        bool closed;
        /// Set by close(): the listener thread stops waiting on an
        /// unanswered request and exits promptly instead of after 120 s.
        Shared!bool stop;
        /// The listener thread's duplicate of the fd (owned by `serve`).
        imported!"std.socket".socket_t serveFd = imported!"std.socket".socket_t.init;
    }

    /// Listen on `<dir>/<id>.sock` (the directory must exist); accepted
    /// messages go to `requests`, whose consumer must answer each promptly
    /// (the sender blocks on the reply). Throws when the socket can't be
    /// bound (another live session of the same id). `sessionDir`, where the
    /// session's log is, is recorded in the registry for other processes
    /// that look for it (`listenerSessionDir`).
    static PeerListener listen(string dir, string id, Chan!PeerRequest requests, string sessionDir = null)
    {
        import std.socket : Socket, UnixAddress, SocketException, AddressFamily, SocketType;
        import std.file : exists, remove, FileException;
        auto path = socketPath(dir, id);
        // Listeners this process inherited across exec (a `/relaunch` from a
        // build without close-on-exec, or any fd leak) keep a path "live"
        // with nobody accepting: close them first so the bind below can
        // replace the socket (issue #349).
        closeOrphanedPeerFds(dir);
        // Serialize owner inspection, claim and bind across processes
        // (issue #370): without it, a second listener could see a claim in
        // progress (an empty pid file) as stale, replace it, and both would
        // proceed. Released when this function returns. One lock file for
        // the whole directory, not one per id, so sessions leave no file
        // behind (removing a flock file races a waiter holding its inode).
        // Fail closed: an unheld lock would bring the race back.
        import nano.safeio : lockExclusive;
        immutable lockPath = imported!"std.path".buildPath(dir, claimLockName);
        auto claimLock = lockExclusive(lockPath);
        if (!claimLock.held)
            throw new ListenError(format("cannot lock %s to claim %s", lockPath, path));
        Socket socket;
        try socket = unixSocket();
        catch (SocketException e)
            throw new ListenError(format("cannot create a socket for %s: %s", path, e.msg));
        bool claimed; // this call created the pid file, so its failure removes it
        try
        {
            // A stale socket from a dead session is replaced; a live one
            // refuses the bind. A socket that refuses connections while its
            // owner still runs (a full backlog) is not stale: leave it.
            if (path.exists && !live(path))
            {
                int pid;
                if (ownerOf(dir, id, pid) == Owner.alive)
                {
                    socket.close();
                    throw new ListenError(format("cannot listen on %s: process %s still owns it", path, pid));
                }
                remove(path);
            }
            // Record the owner BEFORE bind (issue #370): between bind and
            // listen the socket refuses connections, and a peer probing then
            // must see a live owner, not a missing or stale pid file, or it
            // deletes our fresh socket. Claimed exclusively, so of two
            // listeners racing for one id only the first records itself and
            // the loser never deletes the winner's pid file.
            if (!path.exists)
            {
                int other;
                // A record already naming this process belongs to another
                // listener here (a repeated `listen`): not ours to remove.
                int self;
                immutable already = ownerOf(dir, id, self) == Owner.self;
                string error;
                if (!claimOwner(dir, id, other, error))
                {
                    socket.close();
                    throw new ListenError(error.length
                        ? format("cannot listen on %s: %s", path, error)
                        : format("cannot listen on %s: process %s still owns it", path, other));
                }
                claimed = !already;
            }
            socket.bind(new UnixAddress(path));
            // Only now is the id surely ours: a failed bind must leave a live
            // owner's record alone. Before listen, so whoever finds the
            // session accepting finds the record too.
            writeSessionDir(dir, id, sessionDir);
            socket.listen(listenBacklog);
        }
        catch (SocketException e)
        {
            socket.close();
            if (claimed) removeOwner(dir, id);
            throw new ListenError(format("cannot listen on %s: %s", path, e.msg));
        }
        catch (FileException e)
        {
            // An unremovable stale socket path: report it like a bind failure.
            socket.close();
            if (claimed) removeOwner(dir, id);
            throw new ListenError(format("cannot replace stale socket %s: %s", path, e.msg));
        }
        registerOwnListener(path);
        auto impl = new Impl;
        impl.path = path;
        impl.dir = dir;
        impl.id = id;
        impl.sessionDir = sessionDir;
        impl.listener = socket;
        impl.stop = Shared!bool.make;
        // Duplicate the fd for the listener thread so `serve` owns its own
        // `Socket` (its GC finalizer cannot close `impl.listener`'s fd, and
        // `close()` shutting down `impl.listener` still wakes `serve`'s
        // select/accept on the shared open file description).
        import nano.safeio : dupSocket;
        import std.socket : socket_t;
        auto serveFd = dupSocket(impl.listener.handle);
        if (serveFd == socket_t.init)
        {
            socket.close();
            unregisterOwnListener(path);
            removeIfThere(path);
            removeOwner(dir, id);
            throw new ListenError(format("cannot dup listener fd for %s", path));
        }
        impl.serveFd = serveFd;
        // Before anything new: what it took and didn't read before a restart.
        tellUnread(requests, dir, id);
        impl.thread = spawnDaemon(&serve, serveFd, requests, impl.stop, dir, id);
        return PeerListener(NotNull!Impl(impl));
    }

    /// The socket's path (for diagnostics).
    string path() { return impl.path; }

    /// Stop the listener thread and remove the socket file (idempotent).
    void close()
    {
        import std.file : exists, remove;
        import std.socket : SocketShutdown, SocketException;
        if (impl.closed) return;
        impl.closed = true;
        auto l = impl.listener;
        // Flag the thread (it polls the flag at least every 100 ms, also
        // while waiting on an unanswered request), wake the accept loop, and
        // join it before closing the fd, so the thread never sees the fd
        // closed (and possibly reused) under it.
        impl.stop.update((ref bool b) { b = true; });
        // Wake the select with a throwaway connection: on macOS a shutdown
        // listening socket doesn't wake select, so every close waited out
        // the 100 ms poll. The loop drops the connection (stop is set).
        try
        {
            import std.socket : Socket, UnixAddress, AddressFamily, SocketType;
            auto wake = new Socket(AddressFamily.UNIX, SocketType.STREAM);
            scope (exit) wake.close();
            wake.connect(new UnixAddress(impl.path));
        }
        catch (SocketException) {} // not listening any more: the poll or shutdown ends the loop
        try l.shutdown(SocketShutdown.BOTH);
        catch (SocketException) {} // already closed: fine
        impl.thread.join();
        l.close();
        unregisterOwnListener(impl.path);
        if (impl.path.exists) removeIfThere(impl.path);
        removeOwner(impl.dir, impl.id);
    }

    private static void serve(imported!"std.socket".socket_t handle_, Chan!PeerRequest requests, Shared!bool stop,
        string dir, string id)
    {
        import nano.clock : monoNow, since;
        import core.time : msecs;
        import std.socket : Socket, SocketSet, SocketException, AddressFamily, SocketType;
        import core.sys.posix.unistd : getuid;
        import nano.safeio : socketPeerUid;
        auto listener = new Socket(handle_, AddressFamily.UNIX);
        scope (exit) listener.close();
        auto set = new SocketSet;
        // Messages this machine holds for others (issue #664): their expiry
        // needs somebody to notice it, and this session its outcomes.
        auto told = Shared!ReplyCell.make;
        bool telling;
        auto lastRound = monoNow;
        void round()
        {
            import core.time : seconds;
            import nano.outbox : tend;
            if (since(lastRound) < 2.seconds) return;
            lastRound = monoNow;
            immutable mine = tend(dir, id, (string other) => accepts(dir, other));
            tellUnread(requests, dir, id); // those there was no room for
            if (!mine) return;
            // One word at a time, however long the session takes to read it.
            bool pending;
            told.update((ref ReplyCell c) { pending = telling && !c.resolved; });
            if (pending) return;
            telling = true;
            told = Shared!ReplyCell.make;
            requests.put(PeerRequest(PeerMessage(id), told, null, dir, id, true));
        }
        while (!stop.get)
        {
            import core.stdc.errno : errno, EINTR;
            round();
            set.reset();
            set.add(listener);
            int n;
            try n = Socket.select(set, null, null, 100.msecs);
            catch (SocketException)
            {
                if (errno == EINTR) continue; // GC stop-the-world / signal
                return; // closed by `close`
            }
            if (n <= 0) continue; // timeout: poll again (close wakes select)
            // Not `listener.accept()`: on macOS it leaves a GC finalizer that
            // closes a reused fd number (nano.safeio.acceptFd, issue #388).
            import nano.safeio : acceptFd;
            import std.socket : socket_t;
            int acceptErr;
            immutable fd = acceptFd(listener.handle, acceptErr);
            if (fd == socket_t.init)
            {
                // `close` sets `stop` before shutting the socket down.
                if (stop.get) return;
                final switch (classifyAcceptError(acceptErr))
                {
                case AcceptFailure.transient: continue;
                case AcceptFailure.fatal: return;
                case AcceptFailure.resource:
                    // EMFILE/ENOBUFS/...: the connection stays queued, so
                    // select fires again at once. Back off instead of spinning.
                    import nano.clock : sleepFor;
                    sleepFor(100.msecs);
                    continue;
                }
            }
            auto conn = new Socket(fd, AddressFamily.UNIX);
            scope (exit) conn.close();
            if (stop.get) return; // `close`'s wake-up connection
            // Same uid only: anything else is dropped unanswered.
            if (socketPeerUid(conn.handle) != long(getuid())) continue;
            // Bound framing I/O: a client that connects and never finishes
            // its line must not pin the sole listener (or `close`'s join).
            import std.socket : SocketOptionLevel, SocketOption;
            import core.time : seconds;
            try
            {
                conn.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 5.seconds);
                conn.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, 5.seconds);
            }
            catch (SocketException) continue; // the peer already left (EINVAL on macOS)
            handle(conn, requests, stop, dir, id);
        }
    }

    /// Have the router look for messages session `id` took and hasn't read.
    private static void tellUnread(Chan!PeerRequest requests, string dir, string id)
    {
        import nano.outbox : takenIn;
        import std.algorithm : any;
        if (!takenIn(dir).any!(t => t.session == id)) return;
        // One word is enough, however long the session takes to read it.
        requests.edit((ref PeerRequest[] a) {
            if (a.any!(q => q.unread)) return;
            PeerRequest q = PeerRequest(PeerMessage(id), Shared!ReplyCell.make, null, dir);
            q.unread = true;
            a ~= q;
        });
    }

    /// One request/response exchange on an accepted connection: parse, hand
    /// to the UI thread, wait for its answer (bounded, so a stuck consumer
    /// never pins the listener), reply.
    private static void handle(Socket conn, Chan!PeerRequest requests, Shared!bool stop, string dir, string session)
    {
        import nano.clock : monoNow;
        import core.time : hnsecs, seconds;
        auto line = readLine(conn, 30.seconds, Shared!bool.init, maxBatchBytes);
        if (line is null) return;
        JSONValue id0 = JSONValue(0);
        if (line.length > maxBatchBytes)
        {
            sendReply(conn, responseLine(id0, Status.refused, "message too long"));
            return;
        }
        JSONValue id = JSONValue(0);
        string reply;
        JSONValue v;
        try v = parseJSON(line);
        catch (JSONException e)
        {
            reply = responseLine(id, Status.refused, "not JSON: " ~ e.msg);
            sendReply(conn, reply);
            return;
        }
        // Refuse anything that isn't a JSON object *before* any objectNoRef
        // lookup: `[]`, `5`, `"x"` are valid JSON but objectNoRef throws on
        // them, and nothing here catches it — the listener thread would die
        // and the session would silently stop accepting messages while its
        // socket file stayed in place.
        if (v.type != JSONType.object)
        {
            sendReply(conn, responseLine(id, Status.refused, "expected a message/send request"));
            return;
        }
        if (auto pid = "id" in v.objectNoRef) id = *pid;
        auto method = "method" in v.objectNoRef;
        auto params = "params" in v.objectNoRef;
        immutable name = method !is null && method.type == JSONType.string ? method.str : null;
        if ((name != "message/send" && name != batchMethod) || params is null)
        {
            sendReply(conn, responseLine(id, Status.refused, noBatch));
            return;
        }
        if (name == "message/send" && line.length > maxMessageBytes)
        {
            sendReply(conn, responseLine(id, Status.refused, "message too long"));
            return;
        }
        const(JSONValue)[] each;
        if (name == "message/send") each = [*params];
        else if (params.type == JSONType.object)
            if (auto list = "messages" in params.objectNoRef)
                if (list.type == JSONType.array) each = list.arrayNoRef;
        immutable(PeerMessage)[] messages;
        foreach (e; each)
        {
            auto pm = parseMessage(e);
            if (pm.isErr)
            {
                sendReply(conn, responseLine(id, Status.refused, pm.unwrapErr("isErr")));
                return;
            }
            messages ~= pm.unwrap("isOk");
        }
        if (!messages.length)
        {
            sendReply(conn, responseLine(id, Status.refused, "no messages"));
            return;
        }
        auto cell = Shared!ReplyCell.make;
        auto request = PeerRequest(messages[0], cell, messages[1 .. $], dir);
        request.session = session;
        auto wait = 120.seconds;
        // Not longer than a sender that says how long it waits: one that gave
        // up has told that nothing was taken.
        if (params.type == JSONType.object)
            if (auto t = "by" in params.objectNoRef)
                if (t.type == JSONType.integer)
                {
                    import std.algorithm : clamp;
                    immutable left = clamp(t.integer - ticksNow, 0, wait.total!"hnsecs");
                    wait = left.hnsecs;
                    request.by = monoNow + wait;
                }
        requests.put(request);
        // The UI thread answers within moments (mid-turn) or after the user
        // decides (idle, confirm on): block on the cell's condition (woken
        // by the answering update), bounded so a wedged consumer never pins
        // the listener thread.
        ReplyCell r;
        auto answered = awaitOrStop(cell, stop, r, wait);
        if (!answered)
        {
            // Expire it atomically unless routing already claimed it (then
            // its answer is moments away): an expired request never runs.
            bool expired;
            cell.update((ref ReplyCell c) {
                if (!c.resolved && !c.claimed) { c.expired = true; expired = true; }
            });
            if (expired)
            {
                purgeExpired(requests);
                sendReply(conn, responseLine(id, Status.refused, "the target session did not answer in time", true));
                return;
            }
            // Never report success for an unanswered request.
            if (!awaitOrStop(cell, stop, r))
            {
                sendReply(conn, responseLine(id, Status.refused, "the target session did not answer in time", true));
                return;
            }
        }
        sendReply(conn, responseLine(id, r.status, r.note, r.retry));
    }

    /// Drop every expired request still waiting in `requests`: while the
    /// consumer is stalled (e.g. a confirmation picker), each timed-out
    /// send would otherwise keep its full message in the channel, growing
    /// memory without bound.
    package(nano) static void purgeExpired(Chan!PeerRequest requests)
    {
        requests.edit((ref PeerRequest[] a) {
            size_t w;
            foreach (ref q; a)
            {
                bool gone;
                q.reply.update((ref ReplyCell c) { gone = c.expired; });
                if (!gone) a[w++] = q;
            }
            foreach (ref q; a[w .. $]) q = PeerRequest.init;
            a = a[0 .. w];
        });
    }

    /// Wait up to `most` for `cell` to resolve, in short slices so close()
    /// (setting `stop`) ends the wait promptly; true when it resolved.
    private static bool awaitOrStop(Shared!ReplyCell cell, Shared!bool stop, out ReplyCell r,
        Duration most = 120.seconds)
    {
        import nano.clock : monoNow, since;
        import core.time : msecs, seconds;
        ReplyCell got;
        auto start = monoNow;
        while (since(start) < most)
        {
            if (cell.await((ref const ReplyCell c) => c.resolved, (ref ReplyCell c) { got = c; }, 100.msecs))
            {
                r = got;
                return true;
            }
            if (stop.get) return false;
        }
        return false;
    }

    private static void sendReply(Socket conn, string reply)
    {
        import std.string : representation;
        import std.socket : SocketException;
        try sendAll(conn, reply.representation);
        catch (SocketException) {} // the sender gave up waiting: nothing to do
    }
}

/// Write every byte of `data` to `conn`, retrying on `EINTR` (e.g. a GC
/// stop-the-world signal) and short writes; returns false on error/closed.
private bool sendAll(imported!"std.socket".Socket conn, const(ubyte)[] data)
{
    import core.stdc.errno : errno, EINTR;
    size_t sent = 0;
    while (sent < data.length)
    {
        auto n = conn.send(data[sent .. $]);
        if (n == conn.ERROR)
        {
            if (errno == EINTR) continue;
            return false;
        }
        if (n <= 0) return false;
        sent += size_t(n);
    }
    return true;
}

/// Remove a socket file, ignoring a concurrent removal (a successor may
/// have replaced it, or another cleaner got there first).
private void removeIfThere(string path)
{
    import std.file : remove, FileException;
    try remove(path);
    catch (FileException) {} // already gone: fine
}

/// `<dir>/<id>.sock`; the id is validated (it names a file).
string socketPath(string dir, string id)
{
    import std.path : buildPath;
    import nano.session : validateId;
    validateId(id);
    return buildPath(dir, id ~ ".sock");
}

/// Read one newline-terminated line (bounded), or null on a clean close.
private string readLine(imported!"std.socket".Socket conn, Duration total = 30.seconds, Shared!bool cancel = Shared!bool.init,
    size_t most = maxMessageBytes)
{
    import core.stdc.errno : EAGAIN, errno, EINTR;
    import nano.clock : monoNow, since;
    auto buf = appender!(char[]);
    ubyte[1] b;
    auto start = monoNow;
    while (buf.data.length < most + 1)
    {
        // A total deadline, not only the per-receive timeout: a sender
        // trickling one byte at a time must not hold the listener.
        if (since(start) > total) return null;
        auto n = conn.receive(b[]);
        if (n == 0) return buf.data.length ? buf.data.idup : null; // closed
        if (n == conn.ERROR)
        {
            // A GC stop-the-world signal (SIGUSR1/SIGUSR2) or SIGCHLD can
            // interrupt blocking recv() with EINTR while the peer is fine.
            if (errno == EINTR) continue;
            // With `cancel` a receive times out often, only to look at it.
            if (cancel && errno == EAGAIN && !cancel.get) continue;
            return null; // timed out or errored: treat as closed
        }
        if (b[0] == '\n') return buf.data.idup;
        buf ~= char(b[0]);
    }
    return buf.data.idup; // overlong: the caller reports it
}

/// A new Unix stream socket, close-on-exec: a `/relaunch` exec must not
/// inherit a peer socket (an inherited listener keeps the session's path
/// "live" with nobody accepting, so the relaunched session can't listen).
package(nano) imported!"std.socket".Socket unixSocket()
{
    import std.socket : Socket, AddressFamily, SocketType;
    import nano.safeio : setCloexec;
    auto s = new Socket(AddressFamily.UNIX, SocketType.STREAM);
    setCloexec(s.handle);
    return s;
}

/// Whether a live session still answers the socket at `path`. The probe
/// never waits: a non-blocking connect that would block (a full backlog)
/// counts as live, and the socket is closed at once.
package(nano) bool live(string path)
{
    return probe(path, false);
}

/// Whether the socket at `path` positively accepts connections: a connect
/// that succeeds or would block. Unlike `live`, any other error (EACCES, …)
/// counts as not accepting, so discovery never advertises an unreachable
/// socket.
package(nano) bool connectable(string path)
{
    return probe(path, true);
}

/// Shared non-blocking connect probe; `strict` makes every error other than
/// would-block count as unreachable, otherwise only stale errors do.
private bool probe(string path, bool strict)
{
    import std.socket : UnixAddress, SocketException, SocketOSException;
    import core.stdc.errno : EAGAIN, EINPROGRESS;
    auto s = unixSocket();
    scope (exit) s.close();
    s.blocking = false;
    try
    {
        s.connect(new UnixAddress(path));
        return true;
    }
    catch (SocketOSException e)
        return e.errorCode == EAGAIN || e.errorCode == EINPROGRESS
            || (!strict && !stale(e.errorCode));
    catch (SocketException) return false; // no OS error code: treat as stale
}

/// The backlog of a peer listener: generous, so a burst of senders (or
/// probes) is queued rather than refused (on macOS a full backlog refuses,
/// which a sender could mistake for a dead session).
private enum listenBacklog = 64;

/// `<dir>/<id>.pid`: the listener's owner record, `<pid> <start time>`,
/// written next to its socket so others can tell a busy session from a dead
/// one before removing the socket (issue #349).
string pidPath(string dir, string id)
{
    import std.path : buildPath;
    import nano.session : validateId;
    validateId(id);
    return buildPath(dir, id ~ ".pid");
}

/// Who owns a registry socket, from its pid file.
enum Owner
{
    unknown, /// no (readable) pid file: an older build, or none written
    self,    /// this very process
    alive,   /// another running process
    gone,    /// the process has exited (or its pid was reused)
}

/// Parse a pid file's `<pid> <start time>`; false when malformed.
bool parseOwner(string text, out int pid, out long start) pure
{
    import std.string : strip, split;
    import std.conv : to, ConvException;
    auto f = text.strip.split;
    if (f.length != 2) return false;
    try
    {
        pid = f[0].to!int;
        start = f[1].to!long;
    }
    catch (ConvException) return false; // malformed: no owner
    return pid > 0;
}

unittest
{
    int pid;
    long start;
    assert(parseOwner("123 456\n", pid, start) && pid == 123 && start == 456);
    assert(parseOwner("7 0", pid, start) && pid == 7 && start == 0);
    assert(!parseOwner("", pid, start));
    assert(!parseOwner("x 1", pid, start));
    assert(!parseOwner("0 1", pid, start));
    assert(!parseOwner("1 2 3", pid, start));
}

/// Whether session `id` listens, as its files tell; nobody is asked.
bool accepts(string dir, string id)
{
    import std.file : exists;
    int pid;
    return socketPath(dir, id).exists && ownerOf(dir, id, pid) != Owner.gone;
}

/// Who owns `<dir>/<id>.sock`, per its pid file; `pid` is the recorded pid.
Owner ownerOf(string dir, string id, out int pid)
{
    import std.process : thisProcessID;
    import nano.safeio : processExists, processStartTime;
    long start;
    // None (an older listener) or garbage: no owner.
    if (!parseOwner(readRegistryFile(dir, pidPath(dir, id)), pid, start)) return Owner.unknown;
    if (!processExists(pid)) return Owner.gone;
    immutable now = processStartTime(pid);
    // A different start time means the pid was reused by another process.
    if (start != 0 && now != 0 && now != start) return Owner.gone;
    return pid == thisProcessID ? Owner.self : Owner.alive;
}

/// Record this process as the owner of `<dir>/<id>.sock` (best effort: a
/// missing pid file only makes others fall back to the connect probe).
private void writeOwner(string dir, string id)
{
    import std.file : write, FileException;
    import std.process : thisProcessID;
    import nano.safeio : processStartTime;
    immutable pid = thisProcessID;
    try write(pidPath(dir, id), format("%s %s\n", pid, processStartTime(pid)));
    catch (FileException) {} // best effort: senders fall back to the probe
}

/// Create `<dir>/<id>.pid` naming this process, exclusively. An existing
/// file naming a dead process (or nobody) is replaced; one naming this
/// process is kept. Returns false when the claim fails: `other` is set when
/// another live process owns it (two listeners racing for one id must not
/// both write it, issue #370), else `error` says why the record could not be
/// written. Fails closed on I/O errors: without a readable owner record a
/// sender probing before `listen` would delete the fresh socket. A partly
/// written file is removed.
private bool claimOwner(string dir, string id, out int other, out string error)
{
    import std.stdio : File;
    import std.exception : ErrnoException;
    import std.process : thisProcessID;
    import nano.safeio : processStartTime;
    immutable pid = thisProcessID;
    immutable path = pidPath(dir, id);
    foreach (attempt; 0 .. 2)
    {
        bool created;
        try
        {
            auto f = File(path, "wx");
            created = true;
            f.writef("%s %s\n", pid, processStartTime(pid));
            f.close();
            return true;
        }
        catch (ErrnoException e)
        {
            import core.stdc.errno : EEXIST;
            if (created || e.errno != EEXIST)
            {
                if (created) removeIfThere(path);
                error = format("cannot write %s: %s", path, e.msg);
                return false;
            }
        }
        final switch (ownerOf(dir, id, other))
        {
            case Owner.self: return true;
            case Owner.alive: return false;
            case Owner.gone:
            case Owner.unknown:
                removeIfThere(path);
                break;
        }
    }
    error = format("cannot claim %s: replaced concurrently", path);
    return false;
}

/// Remove `<dir>/<id>.pid` if it names this process (a successor may own
/// it now).
private void removeOwner(string dir, string id)
{
    int pid;
    if (ownerOf(dir, id, pid) != Owner.self) return;
    removeIfThere(sessionDirPath(dir, id));
    removeIfThere(pidPath(dir, id));
}

/// `<dir>/<id>.dir`: the directory of the listening session's log. Sessions
/// with different `session_dir`s share the registry, so whoever lists it
/// can't know where to look (issue #663).
private string sessionDirPath(string dir, string id)
{
    import std.path : setExtension;
    return pidPath(dir, id).setExtension("dir");
}

/// `path`, a file in the registry `dir`, with the registry's own path
/// resolved, as the no-follow calls need: only what is planted inside the
/// registry is distrusted.
private string inResolved(string dir, string path)
{
    import nano.safeio : realPath;
    import std.path : baseName, buildPath;
    return buildPath(realPath(dir), path.baseName);
}

/// The text of the registry file `path`, a direct child of `dir`; see
/// `readOwnSmall`.
string readRegistryFile(string dir, string path) => readOwnSmall(inResolved(dir, path));

/// Replace the registry file `path`, a direct child of `dir`; whether that
/// worked. See `replaceOwnSmall`.
bool replaceRegistryFile(string dir, string path, string text) => replaceOwnSmall(inResolved(dir, path), text);

/// Lock the registry file `path`, a direct child of `dir`, waiting for it. A
/// link or anything else planted there is not followed: the lock is not held.
imported!"nano.safeio".ExclusiveLock lockRegistryFile(string dir, string path)
{
    import nano.safeio : lockExclusive;
    return lockExclusive(inResolved(dir, path), true, true);
}

/// Replace the file `path`, whose directory is already resolved, with a
/// private one holding `text`, in one step; whether that worked. Neither a
/// link planted at `path` nor one in place of its directory is followed.
bool replaceOwnSmall(string path, string text)
{
    import nano.safeio : Replace, replaceOwnFileNoFollow;
    import std.string : representation;
    return replaceOwnFileNoFollow(path, text.representation, Replace.atomic) == 0;
}

/// The text of the small file `path`, whose directory is already resolved;
/// null when there is none. A sandboxed command may be able to write the
/// registry, so only a plain file of this user is read, and only so much: a
/// planted link, FIFO, endless file or non-text counts as no file, and none
/// of them is waited on (issue #663). So does one over `most` bytes.
string readOwnSmall(string path, size_t most = 8191) // more than the longest path
{
    import nano.safeio : closeFd, openOwnRegularNoFollow, readFd;
    import std.string : assumeUTF;
    import std.utf : UTFException, validate;
    ulong size;
    immutable fd = openOwnRegularNoFollow(path, size);
    if (fd < 0) return null;
    scope (exit) closeFd(fd);
    if (size > most) return null;
    auto buf = new ubyte[](most > 8191 ? size + 1 : most + 1);
    size_t n;
    while (n < buf.length)
    {
        immutable got = readFd(fd, buf[n .. $]);
        if (got < 0) return null;
        if (!got) break;
        n += got;
    }
    if (!n || n == buf.length) return null; // empty, or it grew
    string text = buf[0 .. n].idup.assumeUTF;
    try validate(text);
    catch (UTFException) return null; // garbage: none
    return text;
}

/// Record `sessionDir`. The old entry is replaced, never written through: a
/// sandboxed command that can write the registry may have planted a link.
private void writeSessionDir(string dir, string id, string sessionDir)
{
    import std.path : absolutePath;
    if (!sessionDir.length || !replaceRegistryFile(dir, sessionDirPath(dir, id), absolutePath(sessionDir) ~ "\n"))
        removeIfThere(sessionDirPath(dir, id)); // unrecorded: found only in the reader's own directory
}

/// Where the log of the session listening as `id` is, as it recorded it;
/// null when it didn't (an older build).
string listenerSessionDir(string dir, string id)
{
    import std.path : isAbsolute;
    import std.string : chomp;
    immutable text = readRegistryFile(dir, sessionDirPath(dir, id)).chomp("\n");
    return text.isAbsolute ? text : null;
}

/// Whether session `id` accepts messages: its socket answers a probe and its
/// owner process (when recorded) is still running. Used by `sessions_list`.
bool accepting(string dir, string id)
{
    import std.file : exists;
    auto path = socketPath(dir, id);
    if (!path.exists || !connectable(path)) return false;
    int pid;
    return ownerOf(dir, id, pid) != Owner.gone;
}

/// Socket paths of this process's live `PeerListener`s, one per line. The
/// orphan sweep skips fds bound to them: a live listener's accepted
/// connection names the listener's path and lacks close-on-exec until
/// `serve` sets it, and on macOS (no SO_ACCEPTCONN for Unix sockets) one
/// whose client already hung up looks like a listener. Closing it would
/// leave `serve`'s `Socket` to close the fd number again later, after
/// another thread reused it.
private shared Locked!string ownListenerPathsCell;
private shared bool ownListenerPathsMade;

/// The `ownListenerPathsCell`, made on first use (a module constructor here
/// would form a constructor cycle with nano.landlock).
private shared(Locked!string) ownListenerPaths()
{
    import core.atomic : atomicLoad, atomicStore, cas;
    if (cas(&ownListenerPathsMade, false, true))
        atomicStore(ownListenerPathsCell, new shared Locked!string);
    // Another thread won the race: its store lands at once.
    while (atomicLoad(ownListenerPathsCell) is null) {}
    return atomicLoad(ownListenerPathsCell);
}

private string normalizedSocketPath(string p)
{
    import std.path : absolutePath, buildNormalizedPath;
    return buildNormalizedPath(absolutePath(p));
}

private void registerOwnListener(string path)
{
    immutable line = normalizedSocketPath(path) ~ "\n";
    ownListenerPaths.update((ref string all) { all ~= line; });
}

private void unregisterOwnListener(string path)
{
    immutable line = normalizedSocketPath(path) ~ "\n";
    ownListenerPaths.update((ref string all) {
        import std.string : indexOf;
        immutable i = all.indexOf(line);
        if (i >= 0) all = all[0 .. i] ~ all[i + line.length .. $];
    });
}

private bool isOwnListenerPath(string path)
{
    import std.string : lineSplitter;
    import std.algorithm : canFind;
    immutable want = normalizedSocketPath(path);
    return ownListenerPaths.get.lineSplitter.canFind(want);
}

/// Close this process's inherited listeners in `dir`: Unix sockets bound to
/// a path there, listening, whose fd lacks close-on-exec (every socket this build makes
/// sets it, so such an fd came across an exec, orphaned). Returns how many
/// were closed. Run at startup and before listening (issue #349).
size_t closeOrphanedPeerFds(string dir)
{
    import std.path : dirName, extension, absolutePath, buildNormalizedPath;
    import nano.safeio : openFds, hasCloexec, unixSocketPathOf, closeFd, isListeningSocket;
    if (!dir.length) return 0;
    immutable want = buildNormalizedPath(absolutePath(dir));
    size_t n;
    foreach (fd; openFds())
    {
        if (fd < 3 || hasCloexec(fd)) continue;
        // Only listeners: an accepted connection of a live listener here
        // names the same path and lacks the flag until serve() sets it.
        if (!isListeningSocket(fd)) continue;
        auto p = unixSocketPathOf(fd);
        if (!p.length || p.extension != ".sock") continue;
        if (buildNormalizedPath(absolutePath(p.dirName)) != want) continue;
        if (isOwnListenerPath(p)) continue; // a live listener's connection
        if (closeFd(fd) == 0) n++;
    }
    return n;
}

/// Whether the last socket error proves nobody listens (refused or no
/// such file); other errors (EINTR, EAGAIN, …) keep the socket.
private bool stale(int code) pure nothrow @nogc
{
    import core.stdc.errno : ECONNREFUSED, ENOENT;
    return code == ECONNREFUSED || code == ENOENT;
}

unittest
{
    import core.stdc.errno : ECONNREFUSED, ENOENT, EINTR, EAGAIN;
    assert(stale(ECONNREFUSED) && stale(ENOENT));
    assert(!stale(EINTR) && !stale(EAGAIN));
}

/// Deliver `pm` to the session listening at `<dir>/<to>.sock`; the outcome,
/// with the receiver's note in `note`. A stale socket (connection refused
/// and its owner process gone, per `<to>.pid`) is removed, so a dead session
/// reports `not running` and its file is gone; a refusing socket whose owner
/// still runs is kept and reported busy (issue #349). Setting `cancel` ends
/// the wait for the receiver's answer.
Status send(string dir, string to, PeerMessage pm, out string note, Shared!bool cancel = Shared!bool.init)
{
    bool retry;
    return exchange(dir, to, requestLine(pm, 1), note, retry, cancel, cancel ? 130.seconds : 140.seconds);
}

/// The method of a request that carries several messages, and what a listener
/// says to a method it doesn't know.
private enum batchMethod = "message/deliver", noBatch = "expected a message/send request";

/// Deliver `pms`, which waited for this machine (issue #664), to session `to`
/// as one input, in order: `send` for several. One status holds for all; one
/// that was already taken is not taken again. `retry` says that a refusal is
/// only for now. An answer is waited for at most `limit`; the session takes
/// them somewhat before that or not at all, so that a refusal for lack of an
/// answer is true.
Status sendBatch(string dir, string to, const PeerMessage[] pms, out string note, out bool retry, Shared!bool cancel,
    Duration limit)
{
    JSONValue[] each;
    foreach (pm; pms) each ~= paramsOf(pm);
    immutable by = ticksNow + limit.total!"hnsecs" / 5 * 4;
    immutable status = exchange(dir, to, rpcLine(batchMethod, JSONValue(["messages": JSONValue(each), "by": JSONValue(by)]), 1), note, retry, cancel, limit);
    if (status == Status.refused && note == noBatch)
        note = "the target session runs an older nano-coder, which can't take messages that waited; it must be restarted";
    return status;
}

/// The monotonic clock, which all processes of this machine share, in hnsecs.
private long ticksNow()
{
    import nano.clock : monoNow;
    return (monoNow - MonoTime.zero).total!"hnsecs";
}

/// Send `request` to the socket of session `to` and read the answer.
private Status exchange(string dir, string to, string request, out string note, out bool retry, Shared!bool cancel,
    Duration limit)
{
    import std.socket : Socket, UnixAddress, AddressFamily, SocketType;
    import std.file : exists, remove;
    auto path = socketPath(dir, to);
    if (!path.exists)
    {
        note = format("session %s is not listening (messages off, or not running)", to);
        return Status.notRunning;
    }
    auto s = unixSocket();
    scope (exit) s.close();
    import std.socket : SocketException, SocketOSException, SocketOption, SocketOptionLevel, wouldHaveBlocked;
    import core.time : msecs, seconds;
    // Bound the whole exchange: a full backlog would block connect, and a
    // suspended receiver the reply read, pinning this tool call. The read
    // outlasts the receiver's own 120 s answer deadline.
    s.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, 10.seconds);
    s.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, cancel ? 100.msecs : 130.seconds);
    retry = true; // until an answer or a dead session says otherwise
    bool failed;
    int code;
    try s.connect(new UnixAddress(path));
    catch (SocketOSException e) { failed = true; code = e.errorCode; }
    catch (SocketException) failed = true; // no OS code: not provably stale
    if (failed)
    {
        // A timeout is a busy receiver, not a dead one: keep its socket.
        if (wouldHaveBlocked())
        {
            note = format("session %s did not accept the connection in time", to);
            return Status.refused;
        }
        // Only refused/missing proves nobody listens; keep it otherwise.
        if (!stale(code))
        {
            note = format("session %s could not be reached; try again", to);
            return Status.refused;
        }
        // Refused is not proof the session is dead (a full backlog refuses
        // on macOS): while its owner process runs, keep the socket.
        int pid;
        final switch (ownerOf(dir, to, pid))
        {
            case Owner.alive:
            case Owner.self:
                note = format("session %s is busy or unreachable (its process %s is running); try again", to, pid);
                return Status.refused;
            case Owner.gone:
                removeIfThere(sessionDirPath(dir, to));
                removeIfThere(pidPath(dir, to));
                break;
            case Owner.unknown:
                // No pid file: an older build that never writes one. Current
                // listeners write it before bind (issue #370), so a refused
                // socket without one is not a listener mid-startup: stale.
                break;
        }
        // Stale: nobody is accepting. Remove it so the next listing is clean.
        removeIfThere(path);
        retry = false;
        note = format("session %s is not running (removed a stale socket)", to);
        return Status.notRunning;
    }
    string line;
    try
    {
        import std.string : representation;
        if (!sendAll(s, request.representation))
        {
            note = "delivery failed: could not send request";
            return Status.refused;
        }
        line = readLine(s, limit, cancel);
    }
    catch (SocketException e)
    {
        note = "delivery failed: " ~ e.msg;
        return Status.refused;
    }
    if (line is null)
    {
        note = "the receiver closed without answering";
        return Status.refused;
    }
    try
    {
        auto v = parseJSON(line);
        if (v.type != JSONType.object)
        {
            note = "a malformed response from the receiver";
            return Status.refused;
        }
        auto r = "result" in v.objectNoRef;
        if (r is null || r.type != JSONType.object)
        {
            note = "a malformed response from the receiver";
            return Status.refused;
        }
        retry = false;
        if (auto again = "retry" in r.objectNoRef) retry = again.type == JSONType.true_;
        if (auto m = "message" in r.objectNoRef)
            if (m.type == JSONType.string) note = m.str;
        if (auto st = "status" in r.objectNoRef)
            if (st.type == JSONType.string)
                switch (st.str)
                {
                    case "delivered": return Status.delivered;
                    case "queued": return Status.queued;
                    case "awaiting confirmation": return Status.awaiting;
                    case "refused": return Status.refused;
                    case "unreachable": return Status.unreachable;
                    default: return Status.notRunning;
                }
        note = note.length ? note : "a malformed response from the receiver";
        return Status.refused;
    }
    catch (JSONException e)
    {
        note = "a malformed response from the receiver: " ~ e.msg;
        return Status.refused;
    }
}

// ---------------------------------------------------------------------------
// The receiving session's side: shared state the UI thread drains.
// ---------------------------------------------------------------------------

/// One delivered message waiting for the UI thread (idle: confirm and/or
/// start a turn).
struct Inbound
{
    /// The wire message (its strings are immutable: sendable as-is).
    PeerMessage pm;
    /// The labelled text, ready to run as a prompt.
    string labelled;
    /// The receiver's confirm setting asks the user first.
    bool needsConfirm;
    /// The sender hears the outcome through this cell (the request's
    /// reply; a handle, always set before the message can wait here).
    Shared!ReplyCell outcome;
    /// How many messages this is: those that waited for this machine
    /// (issue #664) come as one, `labelled` holding each with its label.
    size_t count = 1;
}

/// Resolve an inbound the user answered (or one that needs no answer):
/// accepted messages report `delivered`, declined ones `refused`.
void settle(ref Inbound m, bool accepted, string note = null)
{
    if (!accepted) imported!"nano.outbox".forget(m.pm.taken); // for good
    m.outcome.update((ref ReplyCell r) {
        r.resolved = true;
        r.status = accepted ? Status.delivered : Status.refused;
        r.note = note.length ? note
            : accepted ? "accepted by the target session's user" : "declined by the target session's user";
    });
}

/// The question a confirm prompt asks.
string confirmQuestion(const ref Inbound m) pure
{
    import nano.queue : preview;
    if (m.count > 1)
        return format("Accept %s messages that waited for this machine? \"%s\"", m.count, preview(m.labelled, 400));
    if (m.labelled.startsWith("[undelivered]")) return format("Accept a report on what this session sent? \"%s\"", preview(m.labelled, 400));
    return format("Accept a message %s? \"%s\"", label(m.pm.senderId, m.pm.senderTitle, m.pm.senderName), preview(m.pm.text, 120));
}

/// The receiving session's router: the UI thread drains the listener's
/// channel (`requests`), routes each message — mid-turn it joins the running
/// turn's steers under a `/queue` id (answered `queued` at once); idle it
/// waits in `waiting` for the prompt loop to confirm and/or start a turn —
/// and answers the sender through the request's cell.
struct PeerRouter
{
    import nano.control : TurnControl;
    /// The listener hands accepted messages here.
    Chan!PeerRequest requests;
    /// The running turn's controls (steers), so a mid-turn delivery is
    /// `/queue`-visible like a typed steer. Set by make() before any use; a
    /// bare reference so the router stays default-constructible (the prompt
    /// loop declares it before the agent exists).
    @nullable("set by PeerRouter.make before any use")
    private shared TurnControl control;
    /// Idle deliveries the prompt loop hasn't settled yet (a channel: the
    /// listener thread puts, the prompt loop takes).
    private Chan!WaitingItem waiting;
    /// The receiver's confirm setting (the prompt loop keeps it current).
    private Shared!bool confirmSetting;
    /// Whether the agent is mid-turn (set at each turn boundary).
    private Shared!bool midTurnFlag;
    /// Bytes held by `waiting` (bounded by `maxQueuedBytes`).
    private Shared!size_t queuedBytes;
    /// Set when the host has no way to ask its user (ACP): a message that
    /// needs confirmation is refused at routing time, before the sender's
    /// reply is resolved, so the sender reliably hears the refusal.
    private Shared!bool noConfirmChannel;
    /// Serialises routing passes with `midTurn` changes.
    private Shared!bool routeLock;
    /// The kept messages (`PeerMessage.taken`) this process has, read or not,
    /// so none is taken up again while its file is still there.
    private Shared!(immutable(string)[]) inHand;
    /// How long a pass goes on to unread messages (`outbox.scanLimit`).
    private Duration scanLimit = imported!"nano.outbox".scanLimit;

    // A waiting delivery: the message's strings are immutable (sendable).
    private struct WaitingItem
    {
        PeerMessage pm;
        string labelled;
        bool needsConfirm;
        Shared!ReplyCell outcome;
        size_t count = 1;
    }

    static PeerRouter make(shared TurnControl control)
    {
        import core.atomic : atomicLoad, atomicStore;
        PeerRouter r = PeerRouter(Chan!PeerRequest.make, atomicLoad(control), Chan!WaitingItem.make,
            Shared!bool.make(true), Shared!bool.make(false));
        r.queuedBytes = Shared!size_t.make(0);
        r.noConfirmChannel = Shared!bool.make(false);
        r.routeLock = Shared!bool.make(false);
        r.inHand = Shared!(immutable(string)[]).make(null);
        return r;
    }

    private this(Chan!PeerRequest requests, shared TurnControl control, Chan!WaitingItem waiting,
            Shared!bool confirmSetting, Shared!bool midTurnFlag)
    {
        import core.atomic : atomicStore;
        this.requests = requests;
        atomicStore(this.control, control);
        this.waiting = waiting;
        this.confirmSetting = confirmSetting;
        this.midTurnFlag = midTurnFlag;
    }

    bool opCast(B : bool)() pure const { return !!requests; }

    /// The receiver's confirm setting, as routing applies it.
    void confirm(bool on) { confirmSetting.update((ref bool b) { b = on; }); }
    bool confirm() { return confirmSetting.get; }

    /// The host can't ask its user to confirm (ACP): refuse such messages
    /// in routing, with an explanatory note, instead of queueing them.
    void confirmUnavailable(bool on) { noConfirmChannel.update((ref bool b) { b = on; }); }

    /// Whether an idle delivery is waiting for `takeWaiting`.
    bool hasWaiting() { return queuedBytes.get > 0; }

    /// Route every request the listener accepted so far. Mid-turn each
    /// becomes a steer (its `/queue` id reserved from `queue`); idle each
    /// waits for the prompt loop. Call at each turn boundary and prompt.
    void routePending(ref imported!"nano.queue".MessageQueue queue)
    {
        // Under the routing lock, so `midTurn(false)` can't slip between
        // reading the flag and inserting a steer: a steer added after the
        // turn's final drain would sit unseen until unrelated traffic.
        routeLock.update((ref bool _) { routePendingLocked(queue); });
    }

    /// The pass ends after a request that may have a log read
    /// (`outbox.wasRead`): the listener goes on asking during it, so one pass
    /// for all of them might never give the lock back. What is left waits for
    /// the next pass.
    private void routePendingLocked(ref imported!"nano.queue".MessageQueue queue)
    {
        import std.algorithm : filter;
        import std.array : array;
        PeerRequest req;
        while (requests.tryTake(req))
        {
            // Unless the listener already timed it out (the sender was told
            // `refused`, so it must not run).
            if (!req.claim) continue;
            if (req.outcomes) return tellOutcomes(req, queue);
            if (req.unread)
            {
                takeUnread(req, queue);
                // Asked again meanwhile: the listener's next round does too,
                // and the session gets on until then.
                requests.edit((ref PeerRequest[] a) { a = a.filter!(q => !q.unread).array; });
                return;
            }
            PeerMessage[] all = [req.pm];
            foreach (m; req.more) all ~= m;
            admit(req, all, queue);
        }
    }

    /// Take the messages `all` of `req` as one input, or refuse them.
    private void admit(PeerRequest req, PeerMessage[] all, ref imported!"nano.queue".MessageQueue queue)
    {
        import nano.outbox : remember, seen;
        import std.algorithm : any;
        void dropTaken(const bool[] taken)
        {
            PeerMessage[] left;
            foreach (i, m; all) if (!taken[i]) left ~= m;
            all = left;
        }
        // A sender that missed our answer sends again (issue #664).
        immutable known = req.dir.length && all.any!(m => m.keep > 0);
        if (known) dropTaken(seen(req.dir, all));
        enum again = "it had already arrived";
        if (!all.length) return answer(req.reply, Status.delivered, again);
        auto confirm = this.confirm || all.any!(m => m.confirm);
        if (confirm && noConfirmChannel.get)
            return answer(req.reply, Status.refused,
                "the target session can't ask its user to confirm; it accepts only sends without confirm, and only if its own session_messages_confirm is off");
        // Confirmation-requiring messages always wait for the user,
        // even mid-turn: steering them in would bypass the approval.
        immutable steer = midTurn && !confirm;
        auto one = merged(all);
        if (!hasRoom(steer, one)) return answer(req.reply, Status.refused, "the target session's inbox is full; try again later", true);
        // From here on they are taken: remembered first, so that a crash
        // can't make one run twice.
        if (known)
        {
            bool recorded;
            string file;
            foreach (fresh; remember(req.dir, all, req.session, file))
            {
                recorded = true;
                auto taken = new bool[fresh.length];
                foreach (i, f; fresh) taken[i] = !f;
                dropTaken(taken); // another delivery of it got here first
            }
            if (!recorded) return answer(req.reply, Status.refused, "the target machine can't record which messages it took", true);
            if (!all.length) return answer(req.reply, Status.delivered, again);
            one = merged(all);
            hold(req.dir, one, file);
        }
        if (steer)
        {
            put(one, false, req.reply, queue);
            return answer(req.reply, Status.queued, "queued in the target session (visible and editable in /queue)");
        }
        put(one, confirm, req.reply, queue);
        // Confirm off: delivered at once (the prompt loop starts the
        // turn). Confirm on: the sender hears awaiting-confirmation
        // at once — a slow user never pins the sender; the outcome
        // is visible in the target's own log and /queue.
        answer(req.reply, confirm ? Status.awaiting : Status.delivered,
            confirm ? "waiting for the target session's user to accept or decline"
                : "starts a turn in the target session");
    }

    /// Note that `one`, kept in `file`, is in this process's hands.
    private void hold(string dir, ref Arrival one, string file)
    {
        import nano.outbox : takenIn, takenName;
        import std.algorithm : canFind;
        one.pm.taken = file;
        immutable(string)[] there; // the rest was read, and is forgotten
        foreach (t; takenIn(dir)) there ~= takenName(dir, t);
        inHand.update((ref immutable(string)[] held) {
            immutable(string)[] left;
            foreach (h; held) if (there.canFind(h)) left ~= h;
            held = left ~ file;
        });
    }

    /// Take up what this session took before it was restarted and never read:
    /// messages, whose senders were answered then, and reports. Those there is
    /// no room for, and all after them, stay on disk, as do messages that
    /// nobody can confirm here. A report is no safer than a message: any
    /// session's sandboxed commands may be able to write the registry. So the
    /// pass, which holds the routing lock, also ends when it took too long over
    /// their logs; the listener's next round asks for the rest.
    private void takeUnread(PeerRequest req, ref imported!"nano.queue".MessageQueue queue)
    {
        import nano.outbox : Taken, finishReport, giveUpTaken, loadTaken, removeTaken, takenIn, takenName, unixNow, wasRead;
        import nano.clock : monoNow, since;
        import std.algorithm : any, canFind;
        immutable start = monoNow;
        bool scanned; // so each pass gets on, however slow
        bool read(const Taken t) { scanned = true; return wasRead(req.dir, t); }
        bool giveUp(const Taken t) { scanned = true; return giveUpTaken(req.dir, t); }
        foreach (t; takenIn(req.dir))
        {
            immutable file = takenName(req.dir, t);
            if (t.session != req.pm.senderId || inHand.get.canFind(file)) continue;
            if (scanned && since(start) >= scanLimit) break;
            if (t.until <= unixNow) { giveUp(t); continue; }
            auto kept = loadTaken(req.dir, t);
            if (kept.empty) { removeTaken(req.dir, t); continue; } // it is sent again
            if (!finishReport(req.dir, kept)) continue;
            immutable report = kept.outcomes.length > 0;
            immutable confirm = this.confirm || kept.messages.any!(m => m.confirm);
            if (confirm && noConfirmChannel.get)
            {
                if (!report) continue;
                auto notice = withheld(req.dir, t.session);
                if (!hasRoom(midTurn, notice)) break;
                if (read(t)) { removeTaken(req.dir, t); continue; }
                if (giveUp(t)) put(sameThread(notice, kept.outcomes), false, Shared!ReplyCell.make, queue);
                continue;
            }
            auto one = report ? reportOf(kept.outcomes, t.session) : merged(kept.messages);
            if (kept.edited.length) one.labelled = one.pm.text = kept.edited;
            if (!hasRoom(midTurn && !confirm, one)) break; // the next would overtake it
            if (read(t)) { removeTaken(req.dir, t); continue; } // a crash kept it from being removed
            hold(req.dir, one, file);
            put(one, confirm, Shared!ReplyCell.make, queue);
        }
    }

    /// Tell this session what became of messages it sent (issue #664), as an
    /// input of its own, which follows the confirm setting like a message. With
    /// no room for that they stay for the next word. With nobody to confirm it
    /// they are logged, and the session is told just that.
    private void tellOutcomes(PeerRequest req, ref imported!"nano.queue".MessageQueue queue)
    {
        import core.atomic : atomicLoad;
        import nano.arith : saturatingSub;
        import nano.outbox : giveUpTaken, takeOutcomes, takenIn, takenName;
        scope (exit) answer(req.reply, Status.delivered, null);
        immutable confirm = this.confirm;
        string file;
        if (confirm && noConfirmChannel.get)
        {
            auto notice = withheld(req.dir, req.pm.senderId);
            if (!hasRoom(midTurn, notice)) return;
            const held = takeOutcomes(req.dir, req.pm.senderId, size_t.max, file);
            if (!held.length) return;
            foreach (t; takenIn(req.dir))
                if (takenName(req.dir, t) == file && giveUpTaken(req.dir, t)) put(sameThread(notice, held), false, req.reply, queue);
            return;
        }
        // What `hasRoom` will count besides the report: ids. An idle inbox
        // holds the text twice.
        immutable steer = midTurn && !confirm;
        immutable used = (steer ? atomicLoad(control).pendingSteerBytes : queuedBytes.get) + 2 * req.pm.senderId.length;
        immutable left = saturatingSub(maxQueuedBytes, used);
        const lost = takeOutcomes(req.dir, req.pm.senderId, steer ? left : left / 2, file);
        if (!lost.length) return;
        auto a = reportOf(lost, req.pm.senderId);
        hold(req.dir, a, file);
        put(a, confirm, req.reply, queue);
    }

    /// The report of `lost` to `session`, which sent them.
    private static Arrival reportOf(const imported!"nano.outbox".Undelivered[] lost, string session)
    {
        import nano.outbox : outcomeText;
        Arrival a;
        a.labelled = outcomeText(lost);
        a.pm.senderId = session;
        a.pm.text = a.labelled;
        return sameThread(a, lost);
    }

    /// What `session` is told in place of a report nobody can confirm.
    private static Arrival withheld(string dir, string session)
    {
        import nano.outbox : withheldText;
        Arrival a;
        a.labelled = withheldText(dir);
        a.pm.senderId = session;
        a.pm.text = a.labelled;
        return a;
    }

    /// `a` as far along the thread as the furthest of the `lost` messages.
    private static Arrival sameThread(Arrival a, const imported!"nano.outbox".Undelivered[] lost)
    {
        foreach (u; lost)
            if (u.hop >= a.pm.hop) { a.pm.hop = u.hop; a.pm.thread = u.thread; }
        return a;
    }

    /// Messages as one input.
    private static struct Arrival
    {
        PeerMessage pm; /// what it counts as: the furthest hop among them
        string labelled;
        size_t count = 1;
    }

    private static Arrival merged(const PeerMessage[] all)
    {
        import nano.outbox : lateText;
        Arrival a;
        a.pm = all[0];
        a.count = all.length;
        string[] each;
        foreach (m; all)
        {
            each ~= label(m.senderId, m.senderTitle, m.senderName, lateText(m.age)) ~ " " ~ m.text;
            if (m.hop > a.pm.hop) a.pm = m;
        }
        a.labelled = each.join("\n\n");
        if (all.length > 1) a.pm.text = a.labelled;
        return a;
    }

    /// Whether `a` fits: unread steers are bounded like the idle inbox; the
    /// budget frees as the turn reads them (or `/queue` withdraws them).
    private bool hasRoom(bool steer, const Arrival a)
    {
        import core.atomic : atomicLoad;
        return steer
            ? atomicLoad(control).pendingSteerBytes + a.labelled.length + a.pm.senderId.length + a.pm.thread.length <= maxQueuedBytes
            : queuedBytes.get + retainedBytes(a.pm, a.labelled) <= maxQueuedBytes;
    }

    /// Steer `a` into the running turn, or keep it for the prompt loop.
    private void put(Arrival a, bool confirm, Shared!ReplyCell reply, ref imported!"nano.queue".MessageQueue queue)
    {
        import core.atomic : atomicLoad;
        if (midTurn && !confirm)
        {
            auto m = imported!"nano.control".Steer(a.labelled);
            m.fromPeer = true;
            m.sender = a.pm.senderId;
            m.hop = a.pm.hop;
            m.thread = a.pm.thread;
            m.taken = a.pm.taken;
            queue.steer(atomicLoad(control), m);
            return;
        }
        immutable bytes = retainedBytes(a.pm, a.labelled);
        queuedBytes.update((ref size_t q) { q += bytes; });
        waiting.put(WaitingItem(a.pm, a.labelled, confirm, reply, a.count));
    }

    /// Whether the agent is mid-turn (set at each turn boundary by the
    /// prompt loop): mid-turn deliveries steer, idle ones wait.
    /// Set whether a turn is running. Waits for any in-flight routing pass,
    /// so after `midTurn(false)` returns no steer can still be added.
    void midTurn(bool on)
    {
        if (!routeLock) { if (midTurnFlag) midTurnFlag.update((ref bool b) { b = on; }); return; }
        routeLock.update((ref bool _) { midTurnFlag.update((ref bool b) { b = on; }); });
    }
    bool midTurn() { return midTurnFlag.get; }

    /// The next idle delivery the prompt loop must settle, if any.
    bool takeWaiting(out Inbound first)
    {
        WaitingItem item;
        if (!waiting.tryTake(item)) return false;
        auto bytes = retainedBytes(item.pm, item.labelled);
        queuedBytes.update((ref size_t q) { import nano.arith : saturatingSub; q = saturatingSub(q, bytes); });
        first = Inbound(item.pm, item.labelled, item.needsConfirm, item.outcome, item.count);
        return true;
    }

    /// Refuse everything addressed to the session being left: accepted
    /// requests not yet routed, idle deliveries and unread peer steers.
    /// Call with the listener stopped, before the session id changes, so
    /// none of it runs in the replacement session.
    void discardAll()
    {
        enum note = "the target session switched to another session before running it";
        PeerRequest req;
        while (requests.tryTake(req))
        {
            if (req.claim) answer(req.reply, Status.refused, note);
        }
        Inbound m;
        while (takeWaiting(m))
        {
            m.pm.taken = null; // stays on disk, for when its session is resumed
            settle(m, false, note);
        }
        inHand.update((ref immutable(string)[] held) { held = null; });
        import core.atomic : atomicLoad;
        atomicLoad(control).dropPeerSteers();
    }

    /// Run a peer's steer that missed its turn as a later peer prompt, so
    /// it keeps its provenance (the loop guard) instead of becoming an
    /// ordinary prompt. Its sender was answered when it was steered.
    /// Returns false when the inbox is full and the message was dropped.
    bool requeueLate(string labelled, string sender = null, uint hop = 1, string thread = null,
        string taken = null)
    {
        auto done = Shared!ReplyCell.make;
        answer(done, Status.queued, "queued");
        PeerMessage pm;
        pm.text = labelled;
        pm.senderId = sender;
        pm.hop = hop ? hop : 1;
        pm.thread = thread;
        pm.taken = taken;
        // Its steer budget was freed when the turn drained it, so admit it
        // against the inbox cap (with one steer budget of headroom, since its
        // sender was already told `queued`). Beyond that it is dropped: the
        // inbox must stay bounded across any number of turns.
        auto bytes = retainedBytes(pm, labelled);
        bool admitted;
        queuedBytes.update((ref size_t q) {
            if (q + bytes <= 2 * maxQueuedBytes) { q += bytes; admitted = true; }
        });
        if (!admitted) return false;
        waiting.put(WaitingItem(pm, labelled, false, done));
        return true;
    }

    /// Extract the sender label from a labelled peer message (e.g.
    /// `ab88e980` from `[from session ab88e980 · title] text`) for drop
    /// notices; returns `"peer"` when the prefix is missing. Control
    /// characters and terminal escape sequences are stripped so every
    /// caller gets a terminal-safe single-line value.
    static string senderFromLabel(string labelled) pure
    {
        import std.encoding : sanitize;
        import std.string : indexOf;
        import nano.trajectory : terminalSafe;
        enum prefix = "[from session ";
        if (labelled.length > prefix.length && labelled[0 .. prefix.length] == prefix)
        {
            auto rest = labelled[prefix.length .. $];
            auto close = rest.indexOf(']');
            if (close > 0)
            {
                auto clean = terminalSafe(sanitize(rest[0 .. close])).strip;
                return clean.length ? clean : "peer";
            }
        }
        return "peer";
    }

    /// Every string a waiting item retains, so the byte cap can't be
    /// dodged with a huge sender id, title or message id.
    private static size_t retainedBytes(const ref PeerMessage pm, string labelled) pure nothrow @nogc
    {
        return labelled.length + pm.text.length + pm.senderId.length + pm.senderTitle.length + pm.senderName.length + pm.messageId.length + pm.thread.length;
    }

    private static void answer(Shared!ReplyCell reply, Status status, string note, bool retry = false)
    {
        reply.update((ref ReplyCell r) { r.resolved = true; r.status = status; r.note = note; r.retry = retry; });
    }
}

/// The `session_send` tool definition (offered only with messages on).
imported!"nano.llm".ToolDefinition sendDefinition() pure
{
    import nano.llm : ToolDefinition;
    return ToolDefinition(sendTool,
        "Send a message to another running nano-coder session on this machine (one that turned "
        ~ "`session_messages` on; sessions_list marks it [messages]). `to` is a handle (a name the user set with /name), an id, a unique "
        ~ "id prefix or a title, resolved like the history tools' `session` argument; add `@machine` (perf@build-server) for a session on "
        ~ "a linked machine. The message joins the target's input "
        ~ "labelled with this session's handle or id; the target may confirm it first. The result is one of: delivered, "
        ~ "queued (the target is mid-turn; visible in its /queue), awaiting confirmation, refused (the target "
        ~ "has messages off or declined), not running, unreachable (its machine is not linked), or queued: machine offline (kept here "
        ~ "and delivered when its machine is linked again: don't resend it or wait for a reply; you are told if it can't be delivered). Whether the target's user confirms is the target's setting "
        ~ "(or pass confirm: true). A reply from a turn a peer started is one hop further along its thread; past "
        ~ "session_messages_max_hops the send is refused: if the exchange still makes progress, resend with "
        ~ "new_thread: true to start a new thread. Past session_messages_max_per_hour sends to one target (new threads "
        ~ "included) it is refused: then stop or ask your user.",
        parseJSON(`{"type":"object","properties":{"to":{"type":"string","description":"The target session: a handle, an id, a unique id prefix, or a title from sessions_list; @machine appended for one on a linked machine"},"text":{"type":"string","description":"The message text"},"confirm":{"type":"boolean","description":"Ask the target's user to accept even when their confirm setting is off (default false)"},"new_thread":{"type":"boolean","description":"Start a new thread at hop 1 instead of continuing the one this turn is on (default false)"}},"required":["to","text"]}`));
}

// ---------------------------------------------------------------------------
// Tests: two in-process sessions over real registry sockets.
// ---------------------------------------------------------------------------

/// The messaging state a resume brings a session to (issue #336): `listen`
/// and `confirm` are 1 on, 0 off, -1 keep what is live.
struct MessagesTarget
{
    int listen = -1; /// the listener (`/messages on|off`)
    int confirm = -1; /// `/messages confirm on|off`
}

/// What a resumed session's `settings` records (`recordOn`, `recordConfirm`:
/// 1, 0 or -1 for none) restore. With `reset` (an in-process `/resume`,
/// `session/load`), a setting the log never recorded goes back to the config
/// default (`defOn`, `defConfirm`) so the session being left does not leak
/// into it; on a startup `--resume` the live (launch) state stays.
MessagesTarget restoredMessages(int recordOn, int recordConfirm, bool reset, bool defOn, bool defConfirm)
    pure nothrow @nogc
{
    MessagesTarget t;
    t.listen = recordOn >= 0 ? recordOn : reset ? (defOn ? 1 : 0) : -1;
    t.confirm = recordConfirm >= 0 ? recordConfirm : reset ? (defConfirm ? 1 : 0) : -1;
    return t;
}

unittest // restoredMessages: the record wins; unrecorded settings reset only on reset
{
    assert(restoredMessages(1, 0, false, false, true) == MessagesTarget(1, 0));
    assert(restoredMessages(0, -1, true, true, false) == MessagesTarget(0, 0));
    assert(restoredMessages(-1, -1, false, true, true) == MessagesTarget(-1, -1));
    assert(restoredMessages(-1, -1, true, true, false) == MessagesTarget(1, 0));
}

/// Move an open listener to `newId` after the session log moved to a
/// recovery id (issue #338), so peers reach the session under its current
/// id: listen under the new id first, then close the old listener (which
/// removes its socket). What waits for the session, and what it sent, moves
/// along from `oldId`, also when no listener is open. Never throws (it runs
/// on the log's append path): returns why the new socket couldn't be bound,
/// keeping the old listener; null on success.
string moveListener(ref PeerListener[] listener, string dir, string oldId, string newId, Chan!PeerRequest requests) nothrow
{
    import std.exception : collectException;
    // On failure it is found when the old id is resumed.
    void move(string from) { if (collectException(imported!"nano.outbox".moveSession(dir, from, newId))) {} }
    if (!listener.length) { move(oldId); return null; }
    PeerListener[] next;
    if (auto e = collectException(next = [PeerListener.listen(dir, newId, requests, listener[0].impl.sessionDir)]))
        return "messages still go to the old id: " ~ e.msg;
    // A failed close leaves only a stale socket: the new listener is what counts.
    foreach (ref l; listener)
        if (collectException(l.close())) {}
    move(oldId);
    move(listener[0].impl.id); // an earlier move may have failed
    listener = next;
    return null;
}

/// Bring the live messaging state to `t` after a resume (issue #336), once
/// the session's log and id are set so `start` binds the resumed session's
/// socket. `listening`: a listener is open; `messagesOn`: the agent's switch,
/// updated. A listener that can't start leaves messages off and returns why
/// (the caller reports it; the resume goes on); null otherwise.
string applyMessagesTarget(MessagesTarget t, PeerRouter router, bool listening, ref bool messagesOn,
    scope string delegate() @safe start, scope void delegate() @safe stop)
{
    if (t.confirm >= 0) router.confirm(t.confirm != 0);
    if (t.listen < 0) return null;
    if (t.listen == 0)
    {
        if (listening) stop();
        messagesOn = false;
        return null;
    }
    if (listening && messagesOn) return null;
    if (listening) stop();
    if (auto failed = start())
    {
        messagesOn = false;
        return "messages are off: could not listen for peer messages (" ~ failed ~ ")";
    }
    messagesOn = true;
    return null;
}

version (unittest):

/// A stand-in for the prompt loop's routing pass: drains the listener's
/// channel into the router (answering mid-turn and confirm-off deliveries)
/// until `stop`. Confirm-on deliveries wait in the router for the test to
/// `takeWaiting` and `settle` them. Runs on a daemon thread because `send`
/// blocks the calling test thread until the receiver answers.
package(nano) struct TestPump
{
    import nano.queue : MessageQueue;
    import nano.safeio : Shared, JoinHandle, spawnDaemon;
    PeerRouter router;
    MessageQueue queue;
    Shared!bool halt;
    JoinHandle thread;

    static TestPump start(PeerRouter router)
    {
        auto p = TestPump(router, MessageQueue.make, Shared!bool.make(false));
        p.thread = spawnDaemon(&pump, p.router, p.queue, p.halt);
        return p;
    }

    void stop()
    {
        halt.update((ref bool b) { b = true; });
        thread.join();
    }

    private static void pump(PeerRouter router, MessageQueue queue, Shared!bool halt)
    {
        import core.time : msecs;
        import nano.clock : sleepFor;
        while (!halt.get)
        {
            router.routePending(queue);
            sleepFor(1.msecs);
        }
        router.routePending(queue);
    }
}

// A peer that connects and leaves before the accept (a liveness probe, as
// `sessions_list` makes) must not stop the listener: on macOS its accept
// fails with EINVAL, which once ended the serve loop for good.
unittest
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse;
    import std.path : buildPath;
    import std.socket : Socket, UnixAddress, AddressFamily, SocketType;
    import nano.control : TurnControl;
    import core.atomic : atomicLoad;
    import core.time : msecs;
    import nano.clock : sleepFor;
    auto root = buildPath(tempDir, "nano-d-peers-probe");
    scope (exit) rmdirRecurse(root);
    mkdirRecurse(root);
    auto control = new shared TurnControl;
    auto router = PeerRouter.make(atomicLoad(control));
    router.confirm(false);
    auto listener = PeerListener.listen(root, "sess-target", router.requests);
    scope (exit) listener.close();
    auto pump = TestPump.start(router);
    scope (exit) pump.stop();
    foreach (_; 0 .. 3)
    {
        auto probe = new Socket(AddressFamily.UNIX, SocketType.STREAM);
        probe.connect(new UnixAddress(socketPath(root, "sess-target")));
        probe.close();
    }
    sleepFor(150.msecs); // the listener's select wakes and meets the aborted connections
    string note;
    auto status = send(root, "sess-target", PeerMessage("sess-sender", null, "after the probes", "m-1", false), note);
    assert(status == Status.delivered, note);
    Inbound inbound;
    assert(router.takeWaiting(inbound));
    settle(inbound, true);
}

// issue #336: a resumed `/messages on` record starts the listener under the
// resumed id and a send from another session reaches it; `off` closes it;
// the confirm setting is applied; a failed listen is reported, not thrown.
unittest
{
    import std.file : exists, tempDir, mkdirRecurse, rmdirRecurse;
    import std.path : buildPath;
    import nano.control : TurnControl;
    import nano.session : SessionLog, SessionSettings, restore;
    import nano.llm : Message;
    import core.atomic : atomicLoad;
    auto root = buildPath(tempDir, "nano-d-peers-restore");
    if (root.exists) rmdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    mkdirRecurse(root);
    // A session that turned messages on with confirm off, then quit.
    auto log = new SessionLog(buildPath(root, "sessions"), "mock/m", root, "sess-resumed");
    auto sys = Message.system("sys");
    log.append(sys);
    SessionSettings on;
    on.messages = 1;
    log.settings(on);
    SessionSettings conf;
    conf.messagesConfirm = 0;
    log.settings(conf);
    log.close();
    auto r = restore(log.path);

    auto control = new shared TurnControl;
    auto router = PeerRouter.make(atomicLoad(control));
    router.confirm(true);
    PeerListener[] listener;
    scope (exit) foreach (ref l; listener) l.close();
    string startOk()
    {
        listener = [PeerListener.listen(root, r.id, router.requests)];
        return null;
    }
    void stop()
    {
        foreach (ref l; listener) l.close();
        listener = null;
    }
    bool messagesOn;
    auto t = restoredMessages(r.settings.messages, r.settings.messagesConfirm, false, false, true);
    assert(applyMessagesTarget(t, router, false, messagesOn, &startOk, &stop) is null);
    assert(messagesOn && listener.length == 1 && !router.confirm);

    auto pump = TestPump.start(router);
    string note;
    auto status = send(root, "sess-resumed", PeerMessage("sess-sender", "t", "after resume", "m-1", false), note);
    pump.stop();
    assert(status == Status.delivered, note);
    Inbound inbound;
    assert(router.takeWaiting(inbound) && inbound.pm.text == "after resume");
    settle(inbound, true);

    // An `off` record closes it.
    assert(applyMessagesTarget(MessagesTarget(0, 1), router, true, messagesOn, &startOk, &stop) is null);
    assert(!messagesOn && listener.length == 0 && router.confirm);

    // A listener that can't start: reported, messages stay off.
    string startFails() { return "Address already in use"; }
    auto failed = applyMessagesTarget(MessagesTarget(1, -1), router, false, messagesOn, &startFails, &stop);
    assert(failed.canFind("Address already in use") && !messagesOn, failed);
}

// Two sessions: one listening, one sending. Delivery idle (confirm off) is
// accepted and waits for the prompt loop; the wire is the A2A shape.
unittest
{
    import std.file : exists, tempDir, mkdirRecurse, rmdirRecurse;
    import std.path : buildPath;
    import nano.control : TurnControl;
    import nano.queue : MessageQueue;
    import core.atomic : atomicLoad;
    auto root = buildPath(tempDir, "nano-d-peers-send");
    scope (exit) rmdirRecurse(root);
    mkdirRecurse(root);
    auto control = new shared TurnControl;
    auto router = PeerRouter.make(atomicLoad(control));
    router.confirm(false); // the receiver's setting is off until the test turns it on
    auto listener = PeerListener.listen(root, "sess-target", router.requests);
    scope (exit) listener.close();
    assert(socketPath(root, "sess-target").exists, "the registry socket exists");
    auto pump = TestPump.start(router);
    scope (exit) pump.stop();

    // Deliver: idle, confirm off → delivered at once, waiting for the loop.
    string note;
    auto status = send(root, "sess-target", PeerMessage("sess-sender", "a title", "hello there", "m-1", false), note);
    assert(status == Status.delivered, note);
    Inbound inbound;
    assert(router.takeWaiting(inbound), "the message waits for the prompt loop");
    assert(inbound.pm.senderId == "sess-sender" && inbound.pm.text == "hello there");
    assert(inbound.labelled == "[from session s-sender · a title] hello there", inbound.labelled);
    assert(!inbound.needsConfirm, "confirm off: no ask");
    settle(inbound, true);

    // Confirm on: the sender hears awaiting-confirmation at once (a slow
    // user never pins the sender); the test settles the waiting inbound.
    router.confirm(true);
    status = send(root, "sess-target", PeerMessage("sess-sender", null, "please review", "m-2", false), note);
    assert(status == Status.awaiting, note);
    assert(router.takeWaiting(inbound));
    assert(inbound.needsConfirm);
    settle(inbound, true); // accepted
    status = send(root, "sess-target", PeerMessage("sess-sender", null, "and this?", "m-3", false), note);
    assert(status == Status.awaiting, note);
    assert(router.takeWaiting(inbound));
    settle(inbound, false); // declined

    // Mid-turn: the message joins the steers under a /queue id (the pump
    // routes it; the steer is visible on the turn's control).
    router.midTurn(true);
    // Confirm on mid-turn: still waits for the user, never steered in.
    status = send(root, "sess-target", PeerMessage("sess-sender", null, "needs approval", "m-4a", false), note);
    assert(status == Status.awaiting, note);
    assert(control.pendingSteers.length == 0, "confirmation not bypassed mid-turn");
    assert(router.takeWaiting(inbound));
    settle(inbound, false);
    router.confirm(false);
    status = send(root, "sess-target", PeerMessage("sess-sender", null, "explicit", "m-4b", true), note);
    assert(status == Status.awaiting, "explicit confirm waits mid-turn: " ~ note);
    assert(router.takeWaiting(inbound));
    settle(inbound, false);
    // No confirm channel (ACP): a confirm message is refused in routing,
    // so the sender hears the refusal itself, idle and mid-turn.
    router.confirmUnavailable(true);
    status = send(root, "sess-target", PeerMessage("sess-sender", null, "explicit", "m-4c", true), note);
    assert(status == Status.refused && note.canFind("confirm"), note);
    assert(!router.hasWaiting, "nothing waits for a confirm that can't happen");
    router.midTurn(false);
    status = send(root, "sess-target", PeerMessage("sess-sender", null, "explicit", "m-4d", true), note);
    assert(status == Status.refused, note);
    router.midTurn(true);
    router.confirmUnavailable(false);
    status = send(root, "sess-target", PeerMessage("sess-sender", null, "mid-turn note", "m-4", false), note);
    assert(status == Status.queued, note);
    auto pending = control.pendingSteers;
    assert(pending.length == 1 && pending[0].text == "[from session s-sender] mid-turn note", pending[0].text);
    assert(pending[0].id >= 0, "listed in /queue");
    router.midTurn(false);

    // Setting off: no listener → not running. A dead listener leaves a stale
    // socket the next send removes.
    listener.close();
    assert(!socketPath(root, "sess-target").exists, "close removes the socket");
    status = send(root, "sess-target", PeerMessage("sess-sender", null, "anyone?", "m-5", false), note);
    assert(status == Status.notRunning, note);
    // A stale socket (no listener behind it) is removed by the sender.
    import std.socket : Socket, UnixAddress, AddressFamily, SocketType;
    auto stale = new Socket(AddressFamily.UNIX, SocketType.STREAM);
    stale.bind(new UnixAddress(socketPath(root, "sess-stale")));
    stale.close(); // bound but nobody accepts: connect is refused
    status = send(root, "sess-stale", PeerMessage("sess-sender", null, "hi", "m-6", false), note);
    assert(status == Status.notRunning, note);
    assert(!socketPath(root, "sess-stale").exists, "the stale socket is cleaned up: " ~ note);
}

@("a peer listener's fds are close-on-exec, so /relaunch can listen again")
unittest
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists;
    import std.path : buildPath;
    import std.process : spawnProcess, wait, Config, thisProcessID;
    import nano.control : TurnControl;
    import core.atomic : atomicLoad;
    auto root = buildPath(tempDir, "nano-d-peers-cx");
    if (root.exists) rmdirRecurse(root);
    mkdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    auto router = PeerRouter.make(atomicLoad(new shared TurnControl));
    auto listener = PeerListener.listen(root, "sess-rl", router.requests);
    scope (exit) listener.close();
    immutable fd = cast(int) listener.impl.listener.handle, dup = cast(int) listener.impl.serveFd;
    assert(dup >= 0);
    // An exec'd image (what /relaunch runs) must see neither fd. Before the
    // fix it inherited both, kept the path "live" with nobody accepting, and
    // its `/messages on` failed with "Address already in use".
    auto outPath = buildPath(root, "fds");
    auto script = format("ls /dev/fd > %s 2>&1; test ! -e /dev/fd/%s && test ! -e /dev/fd/%s", outPath, fd, dup);
    // inheritFDs: std.process closes nothing, so only FD_CLOEXEC can.
    auto pid = spawnProcess(["/bin/sh", "-c", script], null, Config.inheritFDs);
    import std.file : readText;
    immutable rc = wait(pid);
    assert(rc == 0, format("a peer listener fd survived exec: rc=%s fd=%s dup=%s child fds: %s", rc, fd, dup,
        outPath.exists ? readText(outPath) : "(none)"));
    // Sockets made for probing and sending are close-on-exec too.
    auto s = unixSocket();
    scope (exit) s.close();
    auto pid2 = spawnProcess(["/bin/sh", "-c", format("test ! -e /dev/fd/%s", cast(int) s.handle)], null,
        Config.inheritFDs);
    assert(wait(pid2) == 0, "a peer client socket survived exec");
}

// A same-uid client that sends valid *non-object* JSON (`[]`, `5`, `"x"`)
// gets a refusal, not a dead listener: the type check runs before any
// objectNoRef lookup, so the exception that killed the thread is gone and a
// later, valid send is still delivered. Regression test for the listener
// thread dying on objectNoRef's JSONException.
unittest
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse;
    import std.path : buildPath;
    import std.socket : Socket, UnixAddress, AddressFamily, SocketType;
    import std.string : representation;
    import nano.control : TurnControl;
    import core.atomic : atomicLoad;
    auto root = buildPath(tempDir, "nano-d-peers-nonobject");
    scope (exit) rmdirRecurse(root);
    mkdirRecurse(root);
    auto control = new shared TurnControl;
    auto router = PeerRouter.make(atomicLoad(control));
    router.confirm(false);
    auto listener = PeerListener.listen(root, "sess-target", router.requests);
    scope (exit) listener.close();
    auto pump = TestPump.start(router);
    scope (exit) pump.stop();

    // Send a raw non-object JSON line: refused, and the listener survives.
    auto raw = new Socket(AddressFamily.UNIX, SocketType.STREAM);
    scope (exit) raw.close();
    raw.connect(new UnixAddress(socketPath(root, "sess-target")));
    raw.send("[]\n".representation);
    auto reply = readLine(raw);
    assert(reply !is null, "the listener answers the non-object request");
    assert(parseJSON(reply)["result"]["status"].str == "refused", reply);

    // A second, valid send is still delivered: the listener thread lived.
    string note;
    auto status = send(root, "sess-target", PeerMessage("sess-sender", null, "still here", "m-1", false), note);
    assert(status == Status.delivered, note);
    Inbound inbound;
    assert(router.takeWaiting(inbound), "the valid message waits for the loop");
    settle(inbound, true);
}

// The same-uid check: a peer whose uid isn't the process's own is dropped.
// (Can't fake a foreign uid in-process; assert the probe answers our own uid
// and that the listener serves a same-uid peer — the drop path is the
// comparison in serve().)
unittest
{
    import std.socket : Socket, UnixAddress, AddressFamily, SocketType;
    import core.sys.posix.unistd : getuid;
    import nano.safeio : socketPeerUid;
    import std.file : tempDir, mkdirRecurse, rmdirRecurse;
    import std.path : buildPath;
    auto root = buildPath(tempDir, "nano-d-peers-uid");
    scope (exit) rmdirRecurse(root);
    mkdirRecurse(root);
    auto server = new Socket(AddressFamily.UNIX, SocketType.STREAM);
    server.bind(new UnixAddress(buildPath(root, "x.sock")));
    server.listen(1);
    scope (exit) server.close();
    auto client = new Socket(AddressFamily.UNIX, SocketType.STREAM);
    scope (exit) client.close();
    client.connect(new UnixAddress(buildPath(root, "x.sock")));
    auto conn = acceptedSocket(server); // not accept(): issue #393
    scope (exit) conn.close();
    assert(socketPeerUid(conn.handle) == long(getuid()), "our own peer is recognized");
}

// The loop guard lives in the agent's `PeerMessaging` (`peerTurn`): covered by the agent-level
// test in agent_peers_test.d.

// Review fixes: expired requests never run, every retained string counts
// against the inbox cap, peer steers have a byte budget, late peer steers
// keep their provenance, and a session switch refuses old deliveries.
unittest
{
    import nano.control : TurnControl;
    import nano.queue : MessageQueue;
    import core.atomic : atomicLoad;
    auto control = new shared TurnControl;
    auto router = PeerRouter.make(atomicLoad(control));
    router.confirm(false);
    auto queue = MessageQueue.make;

    // A request the listener timed out is dropped by routing.
    auto expired = Shared!ReplyCell.make;
    expired.update((ref ReplyCell c) { c.expired = true; });
    router.requests.put(PeerRequest(PeerMessage("sess-a", null, "late", "m", false), expired));
    router.routePending(queue);
    assert(!router.hasWaiting, "an expired request never runs");
    assert(!expired.get.resolved);

    // A routed request is claimed, so a timeout can't expire it any more.
    auto live = Shared!ReplyCell.make;
    router.requests.put(PeerRequest(PeerMessage("sess-a", null, "hi", "m", false), live));
    router.routePending(queue);
    assert(live.get.claimed && live.get.resolved && router.hasWaiting);
    Inbound m;
    assert(router.takeWaiting(m));
    assert(!router.hasWaiting, "the accounting returns to zero");

    // A tiny body with a huge message id is charged for the id.
    import std.array : replicate;
    auto big = "x".replicate(maxQueuedBytes / 2 + 1);
    auto c1 = Shared!ReplyCell.make, c2 = Shared!ReplyCell.make;
    router.requests.put(PeerRequest(PeerMessage("sess-a", null, "a", big, false), c1));
    router.requests.put(PeerRequest(PeerMessage("sess-a", null, "b", big, false), c2));
    router.routePending(queue);
    assert(c1.get.status == Status.delivered);
    assert(c2.get.status == Status.refused, "the second big message id overflows the cap");
    assert(router.takeWaiting(m));

    // Mid-turn: a late steer keeps its hop and thread through the requeue,
    // so a hop-4 message can't be reset to hop 1 (issue #350).
    router.midTurn(true);
    {
        auto hc = Shared!ReplyCell.make;
        auto hpm = PeerMessage("sess-h", null, "deep", "m", false);
        hpm.hop = 4;
        hpm.thread = "sess-x/msg-1";
        router.requests.put(PeerRequest(hpm, hc));
        router.routePending(queue);
        assert(hc.get.status == Status.queued);
        auto hs = control.takePending;
        assert(hs.length == 1 && hs[0].hop == 4 && hs[0].thread == "sess-x/msg-1", "the steer carries hop and thread");
        assert(router.requeueLate(hs[0].text, hs[0].sender, hs[0].hop, hs[0].thread));
        Inbound hl;
        assert(router.takeWaiting(hl));
        assert(hl.pm.hop == 4 && hl.pm.thread == "sess-x/msg-1", "a requeued steer keeps hop and thread");
    }

    // Mid-turn: peer steers are flagged and bounded by unread bytes.
    auto s1 = Shared!ReplyCell.make, s2 = Shared!ReplyCell.make;
    router.requests.put(PeerRequest(PeerMessage("sess-a", null, big, "m", false), s1));
    router.requests.put(PeerRequest(PeerMessage("sess-a", null, big, "m", false), s2));
    router.routePending(queue);
    assert(s1.get.status == Status.queued);
    assert(s2.get.status == Status.refused, "unread peer steers are capped");
    auto steers = control.takePending;
    assert(steers.length == 1 && steers[0].fromPeer, "a peer steer keeps its provenance");
    assert(steers[0].sender == "sess-a", "a peer steer keeps its full sender id");
    assert(router.requeueLate(steers[0].text, steers[0].sender));
    {
        Inbound late;
        assert(router.takeWaiting(late) && late.pm.senderId == "sess-a", "a requeued steer keeps its sender");
    }
    auto s3 = Shared!ReplyCell.make;
    router.requests.put(PeerRequest(PeerMessage("sess-a", null, big, "m", false), s3));
    router.routePending(queue);
    assert(s3.get.status == Status.queued, "the budget frees once steers are read");
    router.midTurn(false);

    // A late peer steer runs later as a (pre-answered) peer prompt.
    assert(router.requeueLate("[from session sess-a] later"));
    assert(router.takeWaiting(m) && m.labelled == "[from session sess-a] later" && !m.needsConfirm);
    assert(PeerRouter.senderFromLabel("[from session sess-a · title] hi") == "sess-a · title");
    assert(PeerRouter.senderFromLabel("[from session sess-a] hi") == "sess-a");
    assert(PeerRouter.senderFromLabel("unlabelled") == "peer");
    assert(PeerRouter.senderFromLabel("[from session sess-a · \x1b[31mevil\x1b[0m\nline] hi") == "sess-a · evilline");
    assert(PeerRouter.senderFromLabel("[from session \x1b[2J] hi") == "peer");
    assert(PeerRouter.senderFromLabel("[from session \xC3] hi").length > 0);

    // Late steers can't grow the inbox past its bound across turns.
    {
        auto quarter = "x".replicate(maxQueuedBytes / 4);
        size_t accepted, dropped;
        foreach (i; 0 .. 32)
        {
            if (router.requeueLate(quarter)) accepted++;
            else dropped++;
        }
        size_t n;
        while (router.takeWaiting(m)) n++;
        assert(n == accepted && accepted > 0 && dropped > 0, "dropped late steers are reported to the caller");
    }

    // Leaving a session refuses its queued, waiting and steered messages.
    auto w = Shared!ReplyCell.make, q = Shared!ReplyCell.make;
    router.requests.put(PeerRequest(PeerMessage("sess-a", null, "w", "m", false), w));
    router.routePending(queue);
    router.requests.put(PeerRequest(PeerMessage("sess-a", null, "q", "m", false), q));
    router.discardAll();
    assert(!router.hasWaiting && q.get.status == Status.refused);
    assert(!control.hasSteers, "the unread peer steer was dropped");
    assert(w.get.status == Status.refused, "a waiting delivery is refused");
}

// Timed-out sends are removed from the request channel, not left to pile
// up while the consumer is stalled.
unittest
{
    auto requests = Chan!PeerRequest.make;
    auto dead = Shared!ReplyCell.make;
    dead.update((ref ReplyCell c) { c.expired = true; });
    auto alive = Shared!ReplyCell.make;
    requests.put(PeerRequest(PeerMessage("sess-a", null, "dead", "m", false), dead));
    requests.put(PeerRequest(PeerMessage("sess-a", null, "alive", "m", false), alive));
    requests.put(PeerRequest(PeerMessage("sess-a", null, "dead2", "m", false), dead));
    PeerListener.purgeExpired(requests);
    PeerRequest got;
    assert(requests.tryTake(got) && got.pm.text == "alive");
    assert(!requests.tryTake(got));
}

unittest // listen: an unremovable stale path is a ListenError, not a FileException
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, exists;
    import std.path : buildPath;
    import std.exception : assertThrown;
    import nano.safeio : Chan;
    auto dir = buildPath(tempDir, "nano-peers-stale-" ~ imported!"std.conv".to!string(imported!"std.process".thisProcessID));
    mkdirRecurse(buildPath(dir, "blocked.sock", "child"));
    scope (exit) if (dir.exists) rmdirRecurse(dir);
    assertThrown!ListenError(PeerListener.listen(dir, "blocked", Chan!PeerRequest.make));
}

// issue #338: a log recovered to `<id>.recovered-1` moves the listener with
// it: a send to the new id is delivered and the old socket path is gone.
unittest
{
    import std.file : exists, tempDir, mkdirRecurse, rmdirRecurse, remove, write;
    import std.path : buildPath;
    import nano.control : TurnControl;
    import nano.session : SessionLog;
    import nano.llm : Message;
    import core.atomic : atomicLoad;
    auto root = buildPath(tempDir, "nd-rec");
    if (root.exists) rmdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    mkdirRecurse(root);
    auto control = new shared TurnControl;
    auto router = PeerRouter.make(atomicLoad(control));
    router.confirm(false);
    auto log = new SessionLog(buildPath(root, "sessions"), "mock/m", root, "r");
    scope (exit) log.close();
    log.warn = (string m) {};
    PeerListener[] listener = [PeerListener.listen(root, "r", router.requests)];
    scope (exit) foreach (ref l; listener) l.close();
    string failed = "unset";
    log.onIdChangeListener = (string oldId, string newId) {
        failed = moveListener(listener, root, oldId, newId, router.requests);
    };
    auto sys = Message.system("sys");
    log.append(sys);
    // A different (non-prefix) file at the path forces a recovery log.
    remove(log.path);
    write(log.path, "{\"type\":\"session\",\"data\":{\"id\":\"other\"}}\n");
    auto m = Message.user("after");
    log.append(m);
    assert(log.id == "r.recovered-1", log.id);
    assert(failed is null, failed);
    assert(!socketPath(root, "r").exists, "the old socket is gone");
    auto pump = TestPump.start(router);
    string note;
    auto status = send(root, "r.recovered-1", PeerMessage("sess-sender", null, "hi", "m-1", false), note);
    pump.stop();
    assert(status == Status.delivered, note);
    Inbound inbound;
    assert(router.takeWaiting(inbound) && inbound.pm.text == "hi");
    settle(inbound, true);
    // No listener open: only what is kept for the session moves.
    import nano.outbox : discard, enqueue, tend;
    PeerListener[] none;
    long expires;
    size_t kept;
    assert(enqueue(root, "there", "perf", PeerMessage("r", null, "hi", "m1"), 3600, "offline", expires) is null);
    assert(moveListener(none, root, "r", "x", router.requests) is null && none.length == 0);
    assert(discard(root, "there", kept) == 1 && tend(root, "x", (string) => true));
}

@("issue #349: a refused socket is kept while its owner runs, removed once it's gone")
unittest
{
    import std.file : rmdirRecurse, tempDir, exists, write;
    import std.path : buildPath;
    import std.process : spawnProcess, wait, thisProcessID;
    import std.socket : Socket, UnixAddress, AddressFamily, SocketType;
    import core.sys.posix.unistd : getppid;
    import nano.safeio : processStartTime;
    auto dir = buildPath(tempDir, format("np349a%s", thisProcessID));
    if (dir.exists) rmdirRecurse(dir);
    assert(ensureDir(dir)); // private, as a listener leaves it
    scope (exit) rmdirRecurse(dir);
    void refusing(string id)
    {
        auto s = new Socket(AddressFamily.UNIX, SocketType.STREAM);
        s.bind(new UnixAddress(socketPath(dir, id)));
        s.close(); // bound, nobody listening: connect is refused
    }
    string note;
    // Refused, but the owner (our parent: certainly running) is alive.
    refusing("sess-busy");
    immutable ppid = getppid();
    write(pidPath(dir, "sess-busy"), format("%s %s\n", ppid, processStartTime(ppid)));
    auto st = send(dir, "sess-busy", PeerMessage("sess-sender", null, "hi", "m", false), note);
    assert(st == Status.refused, note);
    assert(socketPath(dir, "sess-busy").exists && pidPath(dir, "sess-busy").exists, "a live owner's socket is kept");
    assert(note.canFind("busy or unreachable"), note);
    assert(!accepting(dir, "sess-busy"), "a refusing socket isn't listed as accepting");
    // The owner has exited: the socket and its pid file are removed.
    refusing("sess-dead");
    auto child = spawnProcess(["/bin/sh", "-c", "exit 0"]);
    immutable deadPid = child.processID;
    wait(child);
    write(pidPath(dir, "sess-dead"), format("%s 1\n", deadPid));
    st = send(dir, "sess-dead", PeerMessage("sess-sender", null, "hi", "m", false), note);
    assert(st == Status.notRunning, note);
    assert(!socketPath(dir, "sess-dead").exists && !pidPath(dir, "sess-dead").exists, note);
    // A reused pid (alive, but a different start time) counts as gone.
    refusing("sess-reused");
    write(pidPath(dir, "sess-reused"), format("%s %s\n", ppid, processStartTime(ppid) + 1));
    int pid;
    // On the supported platforms the lookup must work, or this check (and
    // pid-reuse detection itself) would silently pass on a zero start time.
    version (OSX) enum known = true;
    else version (linux) enum known = true;
    else enum known = false;
    static if (known) assert(processStartTime(ppid) != 0, "start time lookup failed");
    if (processStartTime(ppid) != 0) assert(ownerOf(dir, "sess-reused", pid) == Owner.gone);
}

@("issue #370: a refusing socket whose pid file names a live process is kept")
unittest
{
    import std.file : rmdirRecurse, tempDir, exists, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.socket : Socket, UnixAddress, AddressFamily, SocketType;
    import nano.safeio : processStartTime;
    auto dir = buildPath(tempDir, format("np370%s", thisProcessID));
    if (dir.exists) rmdirRecurse(dir);
    assert(ensureDir(dir)); // private, as a listener leaves it
    scope (exit) rmdirRecurse(dir);
    auto path = socketPath(dir, "sess-mid");
    // A listener caught between bind and listen: the socket exists and
    // refuses, and its pid file (written before bind) names a live process.
    auto s = new Socket(AddressFamily.UNIX, SocketType.STREAM);
    scope (exit) s.close();
    s.bind(new UnixAddress(path));
    write(pidPath(dir, "sess-mid"), format("%s %s\n", thisProcessID, processStartTime(thisProcessID)));
    string note;
    assert(send(dir, "sess-mid", PeerMessage("sess-sender", null, "hi", "m", false), note) == Status.refused, note);
    assert(path.exists && pidPath(dir, "sess-mid").exists, "the fresh socket must not be deleted");
}

@("issue #370: listen records the owner and a racing listener keeps it")
unittest
{
    import std.file : rmdirRecurse, tempDir, exists, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    auto dir = buildPath(tempDir, format("np370b%s", thisProcessID));
    if (dir.exists) rmdirRecurse(dir);
    assert(ensureDir(dir)); // private, as a listener leaves it
    scope (exit) rmdirRecurse(dir);
    int pid;
    string error;
    // A fresh claim names this process.
    assert(claimOwner(dir, "sess-a", pid, error));
    assert(ownerOf(dir, "sess-a", pid) == Owner.self && pid == thisProcessID);
    // A stale (garbage) pid file is replaced.
    write(pidPath(dir, "sess-b"), "garbage");
    assert(claimOwner(dir, "sess-b", pid, error));
    assert(ownerOf(dir, "sess-b", pid) == Owner.self);
    // A live other owner (pid 1, start time unknown) is not overwritten,
    // and the loser's cleanup leaves the winner's file alone.
    write(pidPath(dir, "sess-c"), "1 0\n");
    assert(!claimOwner(dir, "sess-c", pid, error) && pid == 1 && !error.length);
    removeOwner(dir, "sess-c");
    assert(pidPath(dir, "sess-c").exists && ownerOf(dir, "sess-c", pid) == Owner.alive);
    // An I/O error (here: a missing directory) fails the claim, closed,
    // instead of letting listen bind without an owner record.
    assert(!claimOwner(buildPath(dir, "missing"), "sess-d", pid, error));
    assert(error.length && pid == 0);
}

version (unittest)
{
    /// Accept one connection on `l` as a `Socket`, through
    /// `nano.safeio.acceptFd`, with close-on-exec cleared like a connection
    /// `serve()` has not flagged yet. Not `l.accept()`: on macOS it can
    /// abandon a `Socket` whose finalizer closes another thread's fd (#393).
    private imported!"std.socket".Socket acceptedSocket(imported!"std.socket".Socket l)
    {
        import std.socket : Socket, socket_t;
        import nano.safeio : acceptFd, clearCloexec;
        int err;
        immutable fd = acceptFd(l.handle, err);
        assert(fd != socket_t.init, "accept failed");
        clearCloexec(fd);
        return new Socket(fd, l.addressFamily);
    }
}

@("issue #349: listen closes this process's orphaned listener and rebinds")
unittest
{
    import std.file : rmdirRecurse, tempDir, exists, readText;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.socket : Socket, UnixAddress, AddressFamily, SocketType;
    import nano.safeio : dupFd, closeFd, unixSocketPathOf, hasCloexec;
    import nano.control : TurnControl;
    import core.atomic : atomicLoad;
    auto dir = buildPath(tempDir, format("np349b%s", thisProcessID));
    if (dir.exists) rmdirRecurse(dir);
    assert(ensureDir(dir)); // private, as a listener leaves it
    scope (exit) rmdirRecurse(dir);
    auto path = socketPath(dir, "sess-self");
    // An orphan like one inherited across exec: listening, not close-on-exec,
    // and owned by no `Socket` (a raw fd nobody in this image knows about).
    auto s = new Socket(AddressFamily.UNIX, SocketType.STREAM);
    s.bind(new UnixAddress(path));
    s.listen(4);
    immutable orphan = dupFd(cast(int) s.handle);
    s.close();
    assert(orphan >= 0 && !hasCloexec(orphan) && unixSocketPathOf(orphan) == path);
    assert(live(path), "the orphan answers probes");
    auto router = PeerRouter.make(atomicLoad(new shared TurnControl));
    router.confirm(false);
    auto listener = PeerListener.listen(dir, "sess-self", router.requests);
    scope (exit) listener.close();
    // The orphan fd is gone (or reused by a close-on-exec socket of ours).
    assert(unixSocketPathOf(orphan) != path || hasCloexec(orphan), "the orphan was closed");
    int pid;
    assert(ownerOf(dir, "sess-self", pid) == Owner.self && pid == thisProcessID);
    auto pump = TestPump.start(router);
    scope (exit) pump.stop();
    string note;
    assert(send(dir, "sess-self", PeerMessage("sess-sender", null, "hello", "m", false), note) == Status.delivered, note);
    Inbound inbound;
    assert(router.takeWaiting(inbound));
    settle(inbound, true);
    listener.close();
    assert(!path.exists && !pidPath(dir, "sess-self").exists, "close removes the socket and pid file");
}

@("issue #349: the orphan sweep spares accepted connections and dup'd sockets")
unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, exists;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.socket : UnixAddress;
    import nano.safeio : dupSocket, closeFd, unixSocketPathOf, hasCloexec, isListeningSocket;
    auto dir = buildPath(tempDir, format("np349d%s", thisProcessID));
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto path = socketPath(dir, "sess-live");
    auto l = unixSocket();
    scope (exit) l.close();
    l.bind(new UnixAddress(path));
    l.listen(4);
    auto c = unixSocket();
    scope (exit) c.close();
    c.connect(new UnixAddress(path));
    auto conn = acceptedSocket(l); // not close-on-exec yet, like serve() before setCloexec
    scope (exit) conn.close();
    assert(!hasCloexec(cast(int) conn.handle) && unixSocketPathOf(cast(int) conn.handle) == path);
    assert(!isListeningSocket(cast(int) conn.handle) && isListeningSocket(cast(int) l.handle));
    immutable d = dupSocket(l.handle);
    assert(cast(int) d >= 0 && hasCloexec(cast(int) d), "dupSocket is close-on-exec atomically");
    scope (exit) closeFd(cast(int) d);
    assert(closeOrphanedPeerFds(dir) == 0);
    assert(unixSocketPathOf(cast(int) conn.handle) == path, "the accepted connection survives");
}

@("issue #349: the orphan sweep spares a live listener's hung-up connections")
unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, exists;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import nano.control : TurnControl;
    import core.atomic : atomicLoad;
    auto dir = buildPath(tempDir, format("np349f%s", thisProcessID));
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto router = PeerRouter.make(atomicLoad(new shared TurnControl));
    auto listener = PeerListener.listen(dir, "sess-own", router.requests);
    scope (exit) listener.close();
    assert(isOwnListenerPath(socketPath(dir, "sess-own")));
    assert(closeOrphanedPeerFds(dir) == 0, "a live listener is not an orphan");
    listener.close();
    assert(!isOwnListenerPath(socketPath(dir, "sess-own")), "close unregisters the path");
}

@("issue #349: the orphan sweep spares a registered listener's disconnected accepted fd")
unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, exists;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.socket : UnixAddress;
    import nano.safeio : unixSocketPathOf, hasCloexec, isListeningSocket;
    auto dir = buildPath(tempDir, format("np349g%s", thisProcessID));
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto path = socketPath(dir, "sess-gone");
    auto l = unixSocket();
    scope (exit) l.close();
    l.bind(new UnixAddress(path));
    l.listen(4);
    auto c = unixSocket();
    c.connect(new UnixAddress(path));
    auto conn = acceptedSocket(l); // not close-on-exec yet, like serve() before setCloexec
    scope (exit) conn.close();
    c.close(); // the client hangs up: on macOS the fd now reads as a listener
    immutable fd = cast(int) conn.handle;
    assert(!hasCloexec(fd) && unixSocketPathOf(fd) == path);
    registerOwnListener(path);
    assert(closeOrphanedPeerFds(dir) == 0, "a registered listener's connection is not an orphan");
    assert(unixSocketPathOf(fd) == path && !hasCloexec(fd), "the accepted fd stays open");
    unregisterOwnListener(path);
    // Red without the guard: where the hung-up fd reads as listening, an
    // unregistered path lets the sweep take it.
    if (isListeningSocket(fd))
    {
        assert(closeOrphanedPeerFds(dir) == 1, "unguarded, the sweep closes it");
        conn.release(); // the sweep closed the fd: drop the handle so neither scope(exit) nor the GC finalizer closes its number again
    }
}

@("issue #349: a liveness probe of a full backlog never blocks")
unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, exists;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.socket : Socket, UnixAddress, AddressFamily, SocketType;
    import nano.clock : monoNow, since;
    auto dir = buildPath(tempDir, format("np349c%s", thisProcessID));
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto path = socketPath(dir, "sess-full");
    auto l = unixSocket();
    scope (exit) l.close();
    l.bind(new UnixAddress(path));
    l.listen(1); // never accepted
    Socket[] clients;
    scope (exit) foreach (c; clients) c.close();
    // Fill the backlog with non-blocking connects nobody accepts.
    foreach (i; 0 .. 8)
    {
        auto c = unixSocket();
        c.blocking = false;
        try c.connect(new UnixAddress(path));
        catch (imported!"std.socket".SocketException) {} // full: expected
        clients ~= c;
    }
    auto start = monoNow;
    live(path);
    accepting(dir, "sess-full");
    assert(since(start) < 1.seconds, "the probe waited on accept");
}

// Discovery is strict: a permission-denied socket is kept by cleanup
// (`live`) but never advertised as accepting messages (`connectable`).
unittest
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists, setAttributes;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.socket : Socket, AddressFamily, SocketType, UnixAddress;
    import std.conv : to;
    import core.sys.posix.unistd : geteuid;
    if (geteuid() == 0) return; // root bypasses the permission check
    auto dir = buildPath(tempDir, "np349e" ~ thisProcessID.to!string);
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto path = socketPath(dir, "sess-denied");
    auto s = new Socket(AddressFamily.UNIX, SocketType.STREAM);
    scope (exit) s.close();
    s.bind(new UnixAddress(path));
    s.listen(4);
    assert(connectable(path) && accepting(dir, "sess-denied"));
    setAttributes(path, octal!0);
    assert(live(path), "cleanup keeps a permission-denied socket");
    assert(!connectable(path), "discovery rejects a permission-denied socket");
    assert(!accepting(dir, "sess-denied"));
}

@("issue #370: a repeated listen for a live id keeps the owner's pid file")
unittest
{
    import std.file : rmdirRecurse, tempDir, exists;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import nano.control : TurnControl;
    import core.atomic : atomicLoad;
    auto dir = buildPath(tempDir, format("np370c%s", thisProcessID));
    if (dir.exists) rmdirRecurse(dir);
    assert(ensureDir(dir)); // private, as a listener leaves it
    scope (exit) rmdirRecurse(dir);
    auto router = PeerRouter.make(atomicLoad(new shared TurnControl));
    router.confirm(false);
    auto first = PeerListener.listen(dir, "sess-dup", router.requests);
    scope (exit) first.close();
    bool threw;
    try PeerListener.listen(dir, "sess-dup", router.requests).close();
    catch (ListenError) threw = true;
    assert(threw, "the second bind must fail");
    int pid;
    assert(ownerOf(dir, "sess-dup", pid) == Owner.self && pid == thisProcessID,
        "the failed listen must not remove the first listener's pid file");
}

@("issue #370: listen/close leaves no per-id lock file, only the shared claim lock")
unittest
{
    import std.file : exists, dirEntries, SpanMode, rmdirRecurse, tempDir;
    import std.path : buildPath, baseName;
    import std.process : thisProcessID;
    import std.conv : to;
    auto dir = buildPath(tempDir, "nano-peers-lock-" ~ thisProcessID.to!string);
    assert(ensureDir(dir)); // private, as a listener leaves it
    scope (exit) rmdirRecurse(dir);
    foreach (i; 0 .. 3)
    {
        auto l = PeerListener.listen(dir, "s" ~ i.to!string, Chan!PeerRequest.make);
        l.close();
    }
    string[] left;
    foreach (e; dirEntries(dir, SpanMode.shallow)) left ~= e.name.baseName;
    assert(left == [claimLockName], left.to!string);
}

@("issue #370: listen fails closed when the claim lock can't be taken")
unittest
{
    import std.exception : assertThrown;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.conv : to;
    auto dir = buildPath(tempDir, "nano-peers-nolock-" ~ thisProcessID.to!string);
    // A directory where the lock file should be: open(2) fails.
    mkdirRecurse(buildPath(dir, claimLockName));
    scope (exit) rmdirRecurse(dir);
    assertThrown!ListenError(PeerListener.listen(dir, "x", Chan!PeerRequest.make));
}

// issue #388: accepting a connection whose peer already left must not leave
// a `Socket` behind whose GC finalizer closes the fd number again: on macOS
// std.socket's `accept` did, and the finalizer later closed a sender's
// socket mid-exchange ("the receiver closed without answering").
unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, exists;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.socket : UnixAddress, socket_t;
    import core.memory : GC;
    import nano.safeio : acceptFd, closeFd, hasCloexec;
    auto dir = buildPath(tempDir, format("np388%s", thisProcessID));
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto path = socketPath(dir, "sess-gone");
    auto l = unixSocket();
    scope (exit) l.close();
    l.bind(new UnixAddress(path));
    l.listen(4);
    foreach (_; 0 .. 3)
    {
        auto c = unixSocket();
        c.connect(new UnixAddress(path));
        c.close(); // gone before the accept
        int err;
        immutable fd = acceptFd(l.handle, err);
        if (fd != socket_t.init)
        {
            assert(hasCloexec(cast(int) fd), "accepted close-on-exec");
            closeFd(cast(int) fd);
        }
    }
    // A fresh socket reuses the freed numbers; a stale finalizer would close it.
    auto s = unixSocket();
    scope (exit) s.close();
    GC.collect();
    assert(hasCloexec(cast(int) s.handle), "a collection closed a live socket's fd");
}

unittest // a send whose asker has gone doesn't wait for an answer (issue #663)
{
    import core.time : seconds;
    import nano.clock : monoNow, since;
    import std.conv : to;
    import std.file : exists, rmdirRecurse;
    import std.process : thisProcessID;
    immutable dir = "/tmp/np663-" ~ thisProcessID.to!string;
    assert(ensureDir(dir));
    scope (exit) rmdirRecurse(dir);
    // Nobody takes the requests, as when the session is suspended.
    auto listener = PeerListener.listen(dir, "sess-stuck", Chan!PeerRequest.make, "/some/where");
    scope (exit) listener.close();
    assert(listenerSessionDir(dir, "sess-stuck") == "/some/where" && listenerSessionDir(dir, "sess-other") is null);
    // A listen that fails leaves the live session's record alone.
    foreach (other; ["/else/where", null])
    {
        bool refused;
        try PeerListener.listen(dir, "sess-stuck", Chan!PeerRequest.make, other);
        catch (ListenError) refused = true;
        assert(refused && listenerSessionDir(dir, "sess-stuck") == "/some/where");
    }
    auto cancel = Shared!bool.make(true);
    string note;
    auto start = monoNow;
    assert(send(dir, "sess-stuck", PeerMessage("sess-sender", null, "hello", "m", false), note, cancel) == Status.refused);
    assert(since(start) < 30.seconds);
    listener.close();
    assert(!sessionDirPath(dir, "sess-stuck").exists, "close removes what it recorded");
}

@("a link planted as a session's directory record is replaced, not followed")
unittest
{
    import std.conv : to;
    import std.file : exists, isSymlink, mkdirRecurse, readText, rmdirRecurse, symlink, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    immutable root = "/tmp/np665-" ~ thisProcessID.to!string;
    scope (exit) rmdirRecurse(root);
    immutable dir = buildPath(root, "peers"), alias_ = buildPath(root, "alias"), outside = buildPath(root, "outside");
    assert(ensureDir(dir));
    symlink(dir, alias_);
    write(outside, "/precious\n");
    immutable record = sessionDirPath(dir, "sess-1");
    // The registry itself may be reached through the user's own symlink.
    foreach (registry; [dir, alias_])
    {
        symlink(outside, record);
        assert(listenerSessionDir(registry, "sess-1") is null, "a link is no record");
        writeSessionDir(registry, "sess-1", "/some/where");
        assert(readText(outside) == "/precious\n", "what the link names is untouched");
        assert(!record.isSymlink && listenerSessionDir(registry, "sess-1") == "/some/where");
        writeSessionDir(registry, "sess-1", null);
        assert(!record.exists);
    }
    // One that can't be recorded leaves the link's target alone too.
    symlink(outside, record);
    writeSessionDir(dir, "sess-1", null);
    assert(!record.exists && readText(outside) == "/precious\n");
    // Something that can't be replaced: no record, and no failure.
    mkdirRecurse(buildPath(record, "child"));
    writeSessionDir(dir, "sess-1", "/some/where");
    assert(listenerSessionDir(dir, "sess-1") is null);
}

unittest // a batch whose sender stopped waiting is not taken later
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists;
    import std.path : buildPath;
    import nano.control : TurnControl;
    import nano.queue : MessageQueue;
    import core.atomic : atomicLoad;
    import core.time : msecs;
    auto root = buildPath(tempDir, "nd-p-by");
    if (root.exists) rmdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    mkdirRecurse(root);
    auto router = PeerRouter.make(atomicLoad(new shared TurnControl));
    router.confirm(false);
    auto listener = PeerListener.listen(root, "sess-t", router.requests);
    scope (exit) listener.close();
    auto pm = PeerMessage("s@laptop", "t", "hi", "m1");
    pm.keep = 7200;
    string note;
    bool retry;
    assert(sendBatch(root, "sess-t", [pm], note, retry, Shared!bool.make(false), 200.msecs) != Status.delivered && retry, note);
    auto queue = MessageQueue.make;
    router.routePending(queue);
    assert(!router.hasWaiting && !imported!"nano.outbox".seen(root, [pm])[0]);
}

unittest // mid-turn, outcomes wait on disk while unread steers fill the budget
{
    import std.array : replicate;
    import std.file : tempDir, rmdirRecurse, exists;
    import std.path : buildPath;
    import nano.control : TurnControl;
    import nano.outbox : discard, enqueue, tend;
    import nano.queue : MessageQueue;
    import core.atomic : atomicLoad;
    auto root = buildPath(tempDir, "nd-p-full");
    if (root.exists) rmdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    long expires;
    size_t kept;
    assert(enqueue(root, "there", "perf", PeerMessage("sess-a", null, "hi", "m1"), 3600, "offline", expires) is null);
    assert(discard(root, "there", kept) == 1);
    auto control = new shared TurnControl;
    auto router = PeerRouter.make(atomicLoad(control));
    auto queue = MessageQueue.make;
    router.confirm(false);
    router.midTurn(true);
    control.steerWithId("x".replicate(maxQueuedBytes - 100), 1, true, "sess-b");
    void tell()
    {
        router.requests.put(PeerRequest(PeerMessage("sess-a"), Shared!ReplyCell.make, null, root, "sess-a", true));
        router.routePending(queue);
    }
    tell();
    assert(control.pendingSteerBytes <= maxQueuedBytes && tend(root, "sess-a", (string) => true), "still on disk");
    control.clearSteers();
    tell();
    assert(control.pendingSteerBytes > 0 && !tend(root, "sess-a", (string) => true));
}

unittest // messages that waited (issue #664) come as one input, once, also across a restart
{
    import nano.outbox : forget, takenIn;
    import std.algorithm : count;
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists;
    import std.path : buildPath;
    import nano.control : TurnControl;
    import core.atomic : atomicLoad;
    auto root = buildPath(tempDir, "nd-p-batch");
    if (root.exists) rmdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    mkdirRecurse(root);
    PeerMessage late(string id, uint hop)
    {
        auto pm = PeerMessage("s@laptop", "t", "text " ~ id, id, false, "perf@laptop");
        pm.hop = hop;
        pm.keep = 7200;
        pm.age = 3 * 3600;
        return pm;
    }
    auto never = Shared!bool.make(false);
    string note;
    bool retry;
    Status deliver(PeerMessage[] pms...) => sendBatch(root, "sess-t", pms.dup, note, retry, never, 10.seconds);
    foreach (round; 0 .. 2)
    {
        auto control = new shared TurnControl;
        auto router = PeerRouter.make(atomicLoad(control));
        router.confirm(false);
        auto listener = PeerListener.listen(root, "sess-t", router.requests);
        scope (exit) listener.close();
        auto pump = TestPump.start(router);
        scope (exit) pump.stop();
        Inbound got;
        if (round)
        {
            // The steer that was unread when the process ended comes back.
            import nano.clock : sleepFor;
            import core.time : msecs;
            foreach (_; 0 .. 500) { if (router.hasWaiting) break; sleepFor(10.msecs); }
            assert(router.takeWaiting(got) && got.count == 2 && got.labelled.canFind("text m5") && got.labelled.canFind("text m6"));
            settle(got, true);
            forget(got.pm.taken);
            assert(!takenIn(root).length);
        }
        assert(deliver(late("m1", 2), late("m2", 4)) == Status.delivered, note);
        assert(router.takeWaiting(got) == (round == 0), "taken by the session before the restart");
        if (round) continue;
        assert(got.count == 2 && got.pm.hop == 4 && !router.hasWaiting);
        assert(got.labelled.count("[from perf@laptop · t · sent ") == 2 && got.labelled.canFind("3 hours ago] text m1\n\n[from"), got.labelled);
        settle(got, true);
        forget(got.pm.taken); // as the agent does once it is logged
        // Part of it is new: only that is taken. The same id twice is one.
        assert(deliver(late("m2", 1), late("m3", 1), late("m3", 1)) == Status.delivered);
        assert(router.takeWaiting(got) && got.count == 1 && got.pm.messageId == "m3");
        settle(got, false); // declined: it doesn't come back
        // A refused message was not taken, so it may come again.
        router.confirm(true);
        router.confirmUnavailable(true);
        assert(deliver(late("m4", 1)) == Status.refused && !retry && note.canFind("confirm"));
        router.confirm(false);
        assert(send(root, "sess-t", late("m4", 1), note) == Status.delivered);
        assert(router.takeWaiting(got) && got.pm.messageId == "m4");
        settle(got, true);
        forget(got.pm.taken);
        // Mid-turn they are one steer.
        router.midTurn(true);
        assert(deliver(late("m5", 1), late("m6", 1)) == Status.queued && !router.hasWaiting);
        router.midTurn(false);
    }
    assert(deliver(late("m7", 1)) == Status.notRunning && !retry);
}

unittest // what became of a queued message is one input of the session that sent it
{
    import std.file : tempDir, rmdirRecurse, exists;
    import std.path : buildPath;
    import nano.control : TurnControl;
    import nano.outbox : discard, enqueue;
    import nano.queue : MessageQueue;
    import core.atomic : atomicLoad;
    auto root = buildPath(tempDir, "nd-p-lost");
    if (root.exists) rmdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    long expires;
    size_t kept;
    auto pm = PeerMessage("sess-a", null, "first words", "m1");
    pm.hop = 3;
    pm.thread = "th";
    assert(enqueue(root, "there", "perf", pm, 3600, "offline", expires) is null);
    assert(discard(root, "there", kept) == 1);
    auto control = new shared TurnControl;
    auto router = PeerRouter.make(atomicLoad(control));
    auto queue = MessageQueue.make;
    router.confirm(false);
    foreach (i, id; ["sess-b", "sess-a", "sess-a"])
    {
        auto told = Shared!ReplyCell.make;
        router.requests.put(PeerRequest(PeerMessage(id), told, null, root, id, true));
        router.routePending(queue);
        Inbound got;
        assert(router.takeWaiting(got) == (i == 1), "told once, and nobody else");
        if (i != 1) continue;
        assert(!got.needsConfirm && got.pm.hop == 3 && got.pm.thread == "th" && got.pm.senderId == "sess-a");
        assert(got.labelled.canFind("perf@there") && got.labelled.canFind("discarded"), got.labelled);
    }
}

unittest // a report, which any session's sandboxed command may have planted, follows the confirm setting
{
    import std.file : tempDir, rmdirRecurse, exists;
    import std.path : buildPath;
    import nano.control : TurnControl;
    import nano.outbox : discard, enqueue, takenIn;
    import nano.queue : MessageQueue;
    import core.atomic : atomicLoad;
    auto root = buildPath(tempDir, "nd-p-plant");
    if (root.exists) rmdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    long expires;
    size_t kept;
    assert(enqueue(root, "there", "perf", PeerMessage("sess-t", null, "hi", "m1"), 3600, "offline", expires) is null);
    assert(discard(root, "there", kept) == 1);
    auto queue = MessageQueue.make;
    foreach (recovered; [false, true])
    {
        auto control = new shared TurnControl;
        auto router = PeerRouter.make(atomicLoad(control));
        void word()
        {
            auto req = PeerRequest(PeerMessage("sess-t"), Shared!ReplyCell.make, null, root, "sess-t", !recovered);
            req.unread = recovered;
            router.requests.put(req);
            router.routePending(queue);
        }
        router.midTurn(true);
        word();
        assert(!control.pendingSteerBytes, "not steered past the user");
        Inbound got;
        assert(router.takeWaiting(got) && got.needsConfirm);
        assert(confirmQuestion(got).canFind("report") && takenIn(root).length == 1);
        if (recovered) settle(got, false);
    }
    assert(!takenIn(root).length, "declined for good");
}

unittest // with nobody to confirm a report, the session hears that there is one, but not a word of it
{
    import std.algorithm : count;
    import std.conv : octal;
    import std.file : tempDir, mkdirRecurse, readText, rmdirRecurse, exists, setAttributes, symlink;
    import std.path : buildPath;
    import nano.control : TurnControl;
    import nano.outbox : discard, editTaken, enqueue, takeOutcomes, takenIn;
    import nano.queue : MessageQueue;
    import core.atomic : atomicLoad;
    // The registry is a link to a directory with a name that a sandboxed
    // command chose: that is not told either.
    auto top = buildPath(tempDir, "nd-p-withheld"), root = buildPath(top, "peers");
    if (top.exists) rmdirRecurse(top);
    scope (exit) rmdirRecurse(top);
    immutable real_ = buildPath(top, "x\n\nplanted path");
    mkdirRecurse(real_);
    setAttributes(real_, octal!700);
    symlink(real_, root);
    auto queue = MessageQueue.make;
    auto router = PeerRouter.make(atomicLoad(new shared TurnControl));
    router.confirmUnavailable(true);
    foreach (recovered; [false, true])
    {
        long expires;
        size_t kept;
        auto pm = PeerMessage("sess-t", null, "planted words", "m1");
        pm.hop = 3;
        assert(enqueue(root, "there", "perf", pm, 3600, "offline", expires) is null);
        assert(discard(root, "there", kept) == 1);
        string file;
        if (recovered) assert(takeOutcomes(root, "sess-t", size_t.max, file).length == 1 && editTaken(file, "planted edit"));
        foreach (i; 0 .. 2)
        {
            auto req = PeerRequest(PeerMessage("sess-t"), Shared!ReplyCell.make, null, root, "sess-t", !recovered);
            req.unread = recovered;
            router.requests.put(req);
            router.routePending(queue);
            Inbound got;
            assert(router.takeWaiting(got) == (i == 0), "told once");
            if (i) continue;
            assert(!got.needsConfirm && got.pm.hop == 3 && got.labelled.startsWith("[undelivered]"));
            assert(got.labelled.canFind("undelivered.log") && !got.labelled.canFind("planted"), got.labelled);
        }
        assert(!takenIn(root).length);
        assert(readText(buildPath(root, "remotes", "undelivered.log")).count("planted words") == 1 + recovered);
    }
}

unittest // a pass over unread messages stops when its time is over, and the next goes on
{
    import std.file : tempDir, rmdirRecurse, exists;
    import std.path : buildPath;
    import nano.control : TurnControl;
    import nano.outbox : remember;
    import nano.queue : MessageQueue;
    import core.atomic : atomicLoad;
    auto root = buildPath(tempDir, "nd-p-passes");
    if (root.exists) rmdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    foreach (id; ["m1", "m2", "m3"])
    {
        auto pm = PeerMessage("s@laptop", "t", "text " ~ id, id);
        pm.keep = 7200;
        string file;
        assert(remember(root, [pm], "sess-t", file).isSome);
    }
    auto router = PeerRouter.make(atomicLoad(new shared TurnControl));
    auto queue = MessageQueue.make;
    router.confirm(false);
    router.scanLimit = Duration.zero;
    foreach (id; ["m1", "m2", "m3"])
    {
        auto req = PeerRequest(PeerMessage("sess-t"), Shared!ReplyCell.make, null, root);
        req.unread = true;
        router.requests.put(req);
        router.routePending(queue);
        Inbound got;
        assert(router.takeWaiting(got) && got.pm.text == "text " ~ id);
        assert(!router.takeWaiting(got), "one for each pass");
    }
}

unittest // a pass ends after a request that may read a log, though more came in during it
{
    import std.file : tempDir, rmdirRecurse, exists;
    import std.path : buildPath;
    import nano.control : TurnControl;
    import nano.outbox : discard, enqueue, remember, takenIn;
    import nano.queue : MessageQueue;
    import core.atomic : atomicLoad;
    auto root = buildPath(tempDir, "nd-p-onescan");
    if (root.exists) rmdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    foreach (id; ["m1", "m2", "m3"])
    {
        auto pm = PeerMessage("s@laptop", "t", "text " ~ id, id);
        pm.keep = 7200;
        string file;
        assert(remember(root, [pm], "sess-t", file).isSome);
    }
    long expires;
    size_t kept;
    assert(enqueue(root, "there", "perf", PeerMessage("sess-t", null, "lost words", "m4"), 3600, "offline", expires) is null);
    assert(discard(root, "there", kept) == 1);
    auto router = PeerRouter.make(atomicLoad(new shared TurnControl));
    auto queue = MessageQueue.make;
    router.confirm(false);
    router.scanLimit = Duration.zero;
    void ask(bool unread)
    {
        auto req = PeerRequest(PeerMessage("sess-t"), Shared!ReplyCell.make, null, root, "sess-t", !unread);
        req.unread = unread;
        router.requests.put(req);
    }
    string[] pass()
    {
        router.routePending(queue);
        string[] told;
        for (Inbound got; router.takeWaiting(got); ) told ~= got.pm.text;
        return told;
    }
    // As the listener leaves them when it asks again during a reading.
    ask(true);
    ask(true);
    ask(false);
    auto live = PeerRequest(PeerMessage("s", "t", "live"), Shared!ReplyCell.make);
    router.requests.put(live);
    assert(pass() == ["text m1"]);
    auto report = pass(); // not the second word on unread messages
    assert(report.length == 1 && report[0].canFind("lost words"), "the report, and nothing after it");
    assert(pass() == ["live"], "what was left is not lost");
    assert(!pass().length, "until the listener's next round");
    ask(true);
    assert(pass() == ["text m2"]);
    assert(takenIn(root).length == 4, "all on disk until read");
}

unittest // an unread steer comes back as edited, and an unread report comes back too
{
    import std.file : tempDir, rmdirRecurse, exists;
    import std.path : buildPath;
    import nano.control : TurnControl;
    import nano.outbox : discard, enqueue, forget, takenIn;
    import nano.arith : toSize;
    import nano.queue : EditOp, MessageQueue, QueueOp, apply;
    import core.atomic : atomicLoad;
    auto root = buildPath(tempDir, "nd-p-unread");
    if (root.exists) rmdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    long expires;
    size_t kept;
    assert(enqueue(root, "there", "perf", PeerMessage("sess-t", null, "first words", "m1"), 3600, "offline", expires) is null);
    assert(discard(root, "there", kept) == 1);
    auto pm = PeerMessage("s@laptop", "t", "delete it all", "m2");
    pm.keep = 7200;
    pm.hop = 3;
    {
        auto control = new shared TurnControl;
        auto router = PeerRouter.make(atomicLoad(control));
        auto queue = MessageQueue.make;
        router.confirm(false);
        router.midTurn(true);
        router.requests.put(PeerRequest(pm, Shared!ReplyCell.make, null, root, "sess-t"));
        router.requests.put(PeerRequest(PeerMessage("sess-t"), Shared!ReplyCell.make, null, root, "sess-t", true));
        router.routePending(queue);
        const steers = control.pendingSteers;
        assert(steers.length == 2 && steers[1].text.canFind("[undelivered]"));
        immutable said = apply(queue, atomicLoad(control), QueueOp(EditOp(toSize(steers[0].id), "keep it all")));
        assert(said.canFind("updated"), said);
    } // the process ends, with both unread
    auto router = PeerRouter.make(atomicLoad(new shared TurnControl));
    auto queue = MessageQueue.make;
    router.confirm(false);
    foreach (_; 0 .. 2)
    {
        auto req = PeerRequest(PeerMessage("sess-t"), Shared!ReplyCell.make, null, root);
        req.unread = true;
        router.requests.put(req);
        router.routePending(queue);
    }
    Inbound got;
    assert(router.takeWaiting(got) && got.labelled == "keep it all" && got.pm.text == "keep it all");
    assert(got.pm.hop == 3 && got.pm.senderId == "s@laptop");
    forget(got.pm.taken);
    assert(router.takeWaiting(got) && got.labelled.canFind("first words") && !got.needsConfirm);
    forget(got.pm.taken);
    assert(!router.takeWaiting(got) && !takenIn(root).length);
}
