/// The egress proxy (issue #334): an HTTP proxy on `127.0.0.1` that
/// sandboxed commands are pointed at (`nano.egress.proxyEnv`) and that the OS
/// sandbox leaves as their only way out. It accepts only `CONNECT host:port`
/// tunnels (plain-HTTP requests get `501`: forwarding them safely would mean
/// authorizing every request of a kept-alive connection and rewriting its
/// `Host`), lets through only targets that
/// `[sandbox] allow_hosts` allows (`nano.egress`) and answers anything else
/// with `403` and `denialMessage`.
///
/// Memory is bounded: at most `maxConnections` connections at a time, each
/// with a request head of at most `maxHeadBytes` and one relay buffer of
/// `relayBufferBytes`; nothing is kept once a connection closes except the
/// last `maxDenials` denied targets, which the bash tool reports to the model
/// (`deniedSince`).
module nano.egress_proxy;
@safe:

import core.time : Duration, seconds, minutes;
import std.format : format;
import std.socket : Socket, socket_t, SocketException, AddressFamily, SocketType, SocketSet, SocketShutdown,
    SocketOption, SocketOptionLevel, InternetAddress;
import nano.egress;
import nano.safeio : Locked, spawnDaemon;

/// Most connections served at once; more get `503` at once.
enum maxConnections = 64;
/// Most bytes of a request head (request line and headers).
enum maxHeadBytes = 16 * 1024;
/// The bytes each relay read moves at most.
enum relayBufferBytes = 32 * 1024;
/// How many recent denials are remembered.
enum maxDenials = 16;
/// The longest denied host kept (longer names are cut).
enum maxDeniedHostBytes = 260;

/// A denied target, numbered in the order the proxy refused them.
struct Denial
{
    /// Its number (the first is 1).
    ulong seq;
    /// `host:port` as requested (normalized).
    string target;
}

private struct DenialLog
{
    ulong seq;
    Denial[maxDenials] recent;
}

private shared Locked!DenialLog denialLog;
private shared int activeConnections;

shared static this()
{
    denialLog = new shared Locked!DenialLog(DenialLog.init);
}

/// The number of the last denial so far: pass it to `deniedSince` after a
/// command to learn what that command was refused.
ulong denialMark()
{
    import core.atomic : atomicLoad;
    return atomicLoad(denialLog).get().seq;
}

/// The distinct targets denied after `mark` (at most `maxDenials`).
string[] deniedSince(ulong mark)
{
    import core.atomic : atomicLoad;
    import std.algorithm : canFind;
    auto log = atomicLoad(denialLog).get();
    string[] r;
    foreach (d; log.recent)
        if (d.seq > mark && !r.canFind(d.target)) r ~= d.target;
    return r;
}

/// Remember that `target` was denied.
void recordDenial(string target)
{
    import core.atomic : atomicLoad;
    if (target.length > maxDeniedHostBytes) target = target[0 .. maxDeniedHostBytes];
    atomicLoad(denialLog).update((ref DenialLog l) {
        ++l.seq;
        l.recent[l.seq % maxDenials] = Denial(l.seq, target);
    });
}

/// The note added to a command's output when the proxy refused hosts while
/// it ran (session-wide: the proxy doesn't know which process asked).
string denialNote(const string[] targets) pure
{
    import std.array : join;
    if (!targets.length) return null;
    // The proxy can't tell which process asked, so this is reported as what
    // the proxy refused while the command ran, from any sandboxed command.
    return format("[sandbox: while this command ran, the egress proxy blocked outbound connections to %s "
        ~ "(from this or another sandboxed command, e.g. a background process): not in [sandbox] allow_hosts. "
        ~ "The user can allow a host by adding it to allow_hosts in the config.]", targets.join(", "));
}

/// A fresh random secret for `startProxy` (32 hex digits from the OS
/// random source). Throws when the source can't be read, so the caller
/// fails closed rather than run an unauthenticated proxy.
string newProxyToken()
{
    import std.stdio : File;
    import std.exception : ErrnoException;
    import std.digest : toHexString, LetterCase;
    ubyte[16] buf;
    ubyte[] bytes;
    try bytes = File("/dev/urandom", "rb").rawRead(buf[]).dup;
    catch (ErrnoException e) throw new SocketException("egress proxy: no random source: " ~ e.msg);
    if (bytes.length != buf.length) throw new SocketException("egress proxy: short read from the random source");
    return toHexString!(LetterCase.lower)(bytes).idup;
}

/// Whether the request `head` carries `Proxy-Authorization: Basic` with the
/// credentials `nano:<token>` (header name case-insensitive). The listener is
/// on the shared loopback, so without this any local process, including a
/// command in another session's sandbox, could use this session's allowlist.
bool proxyAuthorized(const(char)[] head, const(char)[] token) pure
{
    import std.algorithm : splitter;
    import std.base64 : Base64;
    import std.string : indexOf, strip;
    import std.uni : sicmp;
    import std.string : representation;
    if (!token.length) return false;
    const want = "Basic " ~ Base64.encode(("nano:" ~ token).representation);
    foreach (line; head.splitter("\r\n"))
    {
        auto colon = line.indexOf(':');
        if (colon <= 0 || sicmp(line[0 .. colon], "Proxy-Authorization") != 0) continue;
        auto value = line[colon + 1 .. $].strip;
        auto sp = value.indexOf(' ');
        if (sp > 0 && sicmp(value[0 .. sp], "Basic") == 0 && value[sp + 1 .. $].strip == want["Basic ".length .. $])
            return true;
    }
    return false;
}

unittest // issue #334: only the session's credentials open the proxy
{
    import std.base64 : Base64;
    import std.string : representation;
    auto good = "Basic " ~ Base64.encode("nano:s3cret".representation);
    assert(proxyAuthorized("CONNECT a:443 HTTP/1.1\r\nProxy-Authorization: " ~ good ~ "\r\n\r\n", "s3cret"));
    assert(proxyAuthorized("CONNECT a:443 HTTP/1.1\r\nproxy-authorization:  basic " ~ good[6 .. $] ~ "\r\n\r\n", "s3cret"));
    assert(!proxyAuthorized("CONNECT a:443 HTTP/1.1\r\n\r\n", "s3cret"), "no credentials");
    assert(!proxyAuthorized("CONNECT a:443 HTTP/1.1\r\nProxy-Authorization: " ~ good ~ "\r\n\r\n", "other"), "wrong token");
    assert(!proxyAuthorized("CONNECT a:443 HTTP/1.1\r\nX-Proxy-Authorization: " ~ good ~ "\r\n\r\n", "s3cret"));
    assert(!proxyAuthorized("CONNECT a:443 HTTP/1.1\r\nProxy-Authorization: Bearer s3cret\r\n\r\n", "s3cret"));
    assert(!proxyAuthorized("CONNECT a:443 HTTP/1.1\r\nProxy-Authorization: " ~ good ~ "\r\n\r\n", ""), "empty token never matches");
    auto t = newProxyToken();
    assert(t.length == 32 && t != newProxyToken());
}

/// Start the proxy on `127.0.0.1` with an ephemeral port, allowing
/// `patterns` for clients that present `token` (`proxyAuthorized`; others
/// get 407); returns the port. Throws when it can't listen. The proxy
/// thread is a daemon and serves for the rest of the process.
ushort startProxy(immutable(Pattern)[] patterns, string token)
{
    if (!token.length) throw new SocketException("egress proxy: refusing to start without a client token");
    import nano.safeio : dupSocket;
    auto listener = new Socket(AddressFamily.INET, SocketType.STREAM);
    scope (exit) listener.close();
    listener.bind(new InternetAddress("127.0.0.1", 0));
    listener.listen(64);
    import std.conv : to;
    auto port = listener.localAddress.toPortString.to!ushort;
    auto fd = dupSocket(listener.handle);
    if (fd == socket_t.init) throw new SocketException("egress proxy: cannot dup the listener");
    // A thread that can't start leaves the dup without an owner: close it and
    // report a SocketException so startup continues with networking blocked.
    import core.thread : ThreadException;
    import nano.safeio : closeFd;
    try spawnDaemon(&acceptLoop, fd, patterns, token);
    catch (ThreadException e)
    {
        closeFd(fd);
        throw new SocketException("egress proxy: cannot start the accept thread: " ~ e.msg);
    }
    return port;
}

private void acceptLoop(socket_t fd, immutable(Pattern)[] patterns, string token)
{
    import core.atomic : atomicOp, atomicLoad;
    import nano.safeio : acceptFd;
    import nano.clock : sleepFor;
    import core.time : msecs;
    auto listener = new Socket(fd, AddressFamily.INET);
    scope (exit) listener.close();
    for (;;)
    {
        int err;
        auto conn = acceptFd(listener.handle, err);
        if (conn == socket_t.init)
        {
            import core.stdc.errno : EINTR, ECONNABORTED;
            if (err != EINTR && err != ECONNABORTED) sleepFor(100.msecs); // EMFILE and the like: back off
            continue;
        }
        import nano.safeio : setCloexec;
        setCloexec(conn); // best effort: a /relaunch must not inherit client connections
        if (atomicLoad(activeConnections) >= maxConnections)
        {
            auto s = new Socket(conn, AddressFamily.INET);
            scope (exit) s.close();
            // Best effort and never blocking: a refused client can't stall or end the accept loop.
            s.blocking = false;
            import std.string : representation;
            s.send(reply(503, "nano-coder egress proxy: too many connections").representation);
            continue;
        }
        import core.thread : ThreadException;
        atomicOp!"+="(activeConnections, 1);
        try spawnDaemon(&serveConnection, conn, patterns, token);
        catch (ThreadException) // the thread couldn't start (out of threads or memory)
        {
            // No worker owns `conn`: close it, release its slot and keep accepting.
            atomicOp!"-="(activeConnections, 1);
            new Socket(conn, AddressFamily.INET).close();
            sleepFor(100.msecs);
        }
    }
}

private void serveConnection(socket_t fd, immutable(Pattern)[] patterns, string token)
{
    import core.atomic : atomicOp;
    scope (exit) atomicOp!"-="(activeConnections, 1);
    auto client = new Socket(fd, AddressFamily.INET);
    scope (exit) client.close();
    // The proxy thread must not die on a peer that vanished.
    try handle(client, patterns, token);
    catch (SocketException) {} // a socket error ends this connection only; both ends are closed above
}

/// The bytes of a response with `status` and a plain-text `message`.
string reply(int status, string message) pure
{
    string reason;
    switch (status)
    {
        case 400: reason = "Bad Request"; break;
        case 403: reason = "Forbidden"; break;
        case 407: reason = "Proxy Authentication Required"; break;
        case 501: reason = "Not Implemented"; break;
        case 502: reason = "Bad Gateway"; break;
        case 503: reason = "Service Unavailable"; break;
        default: reason = "Error"; break;
    }
    auto body_ = message ~ "\n";
    // A client in `anyauth` mode (Git's default) picks a scheme from this challenge.
    const challenge = status == 407 ? "Proxy-Authenticate: Basic realm=\"nano\"\r\n" : "";
    return format("HTTP/1.1 %s %s\r\nContent-Type: text/plain\r\nContent-Length: %s\r\nConnection: close\r\n"
        ~ "%sX-Nano-Egress: %s\r\n\r\n%s", status, reason, body_.length, challenge,
        status == 403 ? "denied" : "error", body_);
}

/// Read the request head (up to `maxHeadBytes`): the head and any bytes
/// already read past it, or false on EOF, an overlong head or when the
/// whole head took longer than `limit` (a deadline, not a per-read timeout,
/// so a slow sender can't hold a connection slot indefinitely).
private bool readHead(Socket s, Duration limit, out string head, out ubyte[] extra)
{
    import nano.clock : monoNow;
    import core.time : msecs;
    auto buf = new ubyte[maxHeadBytes];
    size_t n;
    immutable deadline = monoNow + limit;
    auto set = new SocketSet;
    while (n < buf.length)
    {
        auto left = deadline - monoNow;
        if (left <= Duration.zero) return false;
        set.reset();
        set.add(s);
        immutable ready = Socket.select(set, null, null, left < 1.seconds ? left : 1.seconds);
        if (ready <= 0) continue; // timeout slice or EINTR: recheck the deadline
        auto got = receiveRetry(s, buf[n .. $]);
        if (got <= 0) return false;
        n += got;
        import std.algorithm : countUntil;
        immutable ubyte[4] blank = [13, 10, 13, 10];
        auto end = buf[0 .. n].countUntil(blank[]);
        if (end >= 0)
        {
            // Validated: malformed UTF-8 is a bad head (400), never a
            // UTFException from the parser's Unicode operations.
            import nano.safeio : utf8Text;
            import std.utf : UTFException;
            try head = utf8Text(buf[0 .. end + 4]);
            catch (UTFException) return false;
            extra = buf[end + 4 .. n].dup;
            return true;
        }
    }
    return false;
}

private void handle(Socket client, immutable(Pattern)[] patterns, string token)
{
    import nano.result : match;
    client.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 30.seconds);
    client.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, sendTimeout);
    string head;
    ubyte[] extra;
    if (!readHead(client, 30.seconds, head, extra))
    {
        sendAll(client, reply(400, "nano-coder egress proxy: bad or overlong request"));
        return;
    }
    string err;
    Request req;
    parseHead(head).match!((r) { req = r; }, (e) { err = e; });
    if (err.length)
    {
        sendAll(client, reply(400, "nano-coder egress proxy: " ~ err));
        return;
    }
    if (!proxyAuthorized(head, token))
    {
        // No denial is recorded: this client isn't one of this session's commands.
        sendAll(client, reply(407, "nano-coder egress proxy: this proxy serves only its own session's commands"));
        return;
    }
    if (!req.connect)
    {
        sendAll(client, reply(501, "nano-coder egress proxy: plain HTTP is not supported; use https (CONNECT)"));
        return;
    }
    if (!allowed(patterns, req.target))
    {
        auto shown = req.target.host;
        import std.algorithm : canFind;
        if (shown.canFind(':')) shown = "[" ~ shown ~ "]";
        recordDenial(format("%s:%s", shown, req.target.port));
        sendAll(client, reply(403, denialMessage(req.target.host, req.target.port)));
        return;
    }
    Socket upstream;
    try upstream = connectTo(req.target);
    catch (SocketException e)
    {
        sendAll(client, reply(502, format("nano-coder egress proxy: cannot reach %s:%s: %s",
            req.target.host, req.target.port, e.msg)));
        return;
    }
    scope (exit) upstream.close();
    upstream.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, sendTimeout);
    sendAll(client, "HTTP/1.1 200 Connection established\r\n\r\n");
    if (extra.length) sendBytes(upstream, extra);
    relay(client, upstream, 10.minutes);
}

/// How long resolving and connecting to an upstream may take in total, so
/// an unreachable host can't hold a worker slot through per-address OS
/// connect timeouts.
private enum connectBudget = 15.seconds;

private Socket connectTo(const Target t)
{
    import std.socket : getAddress;
    import nano.safeio : setCloexec;
    import nano.clock : monoNow;
    immutable deadline = monoNow + connectBudget;
    // A name is resolved as absolute (trailing dot), so the resolver's search
    // suffixes can't turn an allowed name into a different one.
    auto addrs = getAddress(isIpLiteral(t.host) || t.host == "localhost" ? t.host : t.host ~ ".", t.port);
    SocketException last;
    foreach (a; addrs)
    {
        auto left = deadline - monoNow;
        if (left <= Duration.zero) break;
        auto s = new Socket(a.addressFamily, SocketType.STREAM);
        if (!setCloexec(s.handle))
        {
            s.close();
            throw new SocketException("egress proxy: cannot set close-on-exec");
        }
        try
        {
            connectWithin(s, a, left);
            return s;
        }
        catch (SocketException e)
        {
            s.close();
            last = e;
        }
    }
    if (monoNow >= deadline) throw new SocketException(format("timed out after %s", connectBudget));
    throw last !is null ? last : new SocketException("no address");
}

/// Connect `s` to `a`, nonblocking, giving up after `limit`; `s` is left
/// blocking. Throws SocketException on failure or timeout.
private void connectWithin(Socket s, imported!"std.socket".Address a, Duration limit)
{
    s.blocking = false;
    s.connect(a); // nonblocking: returns at once while in progress
    import nano.clock : monoNow;
    immutable deadline = monoNow + limit;
    auto w = new SocketSet;
    while (true)
    {
        auto left = deadline - monoNow;
        if (left <= Duration.zero)
            throw new SocketException(format("connect timed out after %s", limit));
        // The set is rebuilt each pass: select clears it on return.
        w.reset();
        w.add(s);
        // -1 is EINTR (a signal such as a GC stop-the-world): retry with the
        // time left on the same deadline instead of reporting a timeout.
        if (Socket.select(null, w, null, left) > 0) break;
    }
    int err;
    s.getOption(SocketOptionLevel.SOCKET, SocketOption.ERROR, err);
    if (err != 0)
    {
        import std.socket : formatSocketError;
        throw new SocketException("connect failed: " ~ formatSocketError(err));
    }
    s.blocking = true;
}

private void sendAll(Socket s, string text)
{
    import std.string : representation;
    sendBytes(s, text.representation);
}

private void sendBytes(Socket s, const(ubyte)[] data)
{
    while (data.length)
    {
        import core.stdc.errno : errno, EINTR;
        auto n = s.send(data);
        if (n < 0 && errno == EINTR) continue; // a signal (a GC stop-the-world) interrupted it: retry
        if (n <= 0) throw new SocketException("send failed");
        data = data[n .. $];
    }
}

/// `s.receive(buf)`, retried when a signal (a GC stop-the-world of another
/// thread) interrupts it, so an interruption doesn't read as a closed peer.
private ptrdiff_t receiveRetry(Socket s, scope ubyte[] buf)
{
    import core.stdc.errno : errno, EINTR;
    for (;;)
    {
        auto n = s.receive(buf);
        if (n < 0 && errno == EINTR) continue;
        return n;
    }
}

/// How long one send may block on a peer that stopped reading before the
/// connection is dropped (bounds backpressure, so a stalled peer can't hold
/// a worker slot forever).
enum sendTimeout = 60.seconds;

/// Copy bytes both ways until both sides are done or nothing moved for `idle`.
private void relay(Socket a, Socket b, Duration idle)
{
    import nano.clock : monoNow;
    auto buf = new ubyte[relayBufferBytes];
    bool aOpen = true, bOpen = true;
    auto set = new SocketSet;
    auto last = monoNow;
    while (aOpen || bOpen)
    {
        set.reset();
        if (aOpen) set.add(a);
        if (bOpen) set.add(b);
        // Socket.select returns -1 on EINTR (a GC stop-the-world) and throws
        // on other errors, which end this connection in serveConnection.
        immutable n = Socket.select(set, null, null, 1.seconds);
        if (n <= 0)
        {
            if (monoNow - last > idle) return;
            continue;
        }
        last = monoNow;
        foreach (pair; [[0, 1], [1, 0]])
        {
            auto from = pair[0] == 0 ? a : b, to = pair[0] == 0 ? b : a;
            bool* open = pair[0] == 0 ? &aOpen : &bOpen;
            if (!*open || !set.isSet(from)) continue;
            auto got = receiveRetry(from, buf);
            if (got <= 0)
            {
                *open = false;
                // Half-close: the other side sees EOF and can still answer.
                to.shutdown(SocketShutdown.SEND);
                continue;
            }
            sendBytes(to, buf[0 .. got]);
        }
    }
}

unittest // denial log: bounded, numbered, deduplicated per query
{
    auto mark = denialMark();
    recordDenial("a.test:443");
    recordDenial("a.test:443");
    recordDenial("b.test:80");
    import std.algorithm : canFind;
    auto d = deniedSince(mark);
    assert(d.length == 2 && d.canFind("a.test:443") && d.canFind("b.test:80"));
    foreach (i; 0 .. maxDenials * 2) recordDenial("c.test:1");
    assert(deniedSince(mark).length <= maxDenials);
    assert(!deniedSince(denialMark()).length);
    assert(denialNote(["x:1"]).canFind("x:1") && denialNote(null) is null);
}

unittest // reply formatting
{
    import std.algorithm : canFind;
    auto r = reply(403, "no");
    assert(r.canFind("HTTP/1.1 403 Forbidden\r\n") && r.canFind("Content-Length: 3\r\n") && r.canFind("X-Nano-Egress: denied"));
}

version (unittest)
{
    /// Echo one connection on 127.0.0.1; returns the port.
    private ushort echoServer()
    {
        import nano.safeio : dupSocket;
        import std.conv : to;
        auto l = new Socket(AddressFamily.INET, SocketType.STREAM);
        scope (exit) l.close();
        l.bind(new InternetAddress("127.0.0.1", 0));
        l.listen(4);
        auto port = l.localAddress.toPortString.to!ushort;
        spawnDaemon(&echoOnce, dupSocket(l.handle));
        return port;
    }

    private void echoOnce(socket_t fd)
    {
        import nano.safeio : acceptFd;
        auto l = new Socket(fd, AddressFamily.INET);
        scope (exit) l.close();
        int err;
        auto c = new Socket(acceptFd(l.handle, err), AddressFamily.INET);
        scope (exit) c.close();
        // TCP may split the payload: read all four bytes, then echo them whole.
        auto buf = new ubyte[4];
        size_t n;
        while (n < buf.length)
        {
            auto got = receiveRetry(c, buf[n .. $]);
            if (got <= 0) return;
            n += got;
        }
        sendBytes(c, buf);
    }

    private string roundTrip(ushort proxy, string request, size_t want)
    {
        auto s = new Socket(AddressFamily.INET, SocketType.STREAM);
        scope (exit) s.close();
        s.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 5.seconds);
        s.connect(new InternetAddress("127.0.0.1", proxy));
        sendAll(s, request);
        string got;
        auto buf = new ubyte[4096];
        while (got.length < want)
        {
            auto n = receiveRetry(s, buf);
            if (n <= 0) break;
            import std.string : assumeUTF;
            got ~= buf[0 .. n].assumeUTF;
        }
        return got;
    }
}

unittest // the proxy tunnels to an allowed host and refuses others with 403
{
    import std.algorithm : canFind;
    import nano.result : unwrap;
    auto patterns = parsePatterns(["127.0.0.1:*"]).unwrap("valid");
    import std.base64 : Base64;
    import std.string : representation;
    auto proxy = startProxy(patterns, "tok");
    immutable auth = ("Proxy-Authorization: Basic " ~ Base64.encode("nano:tok".representation) ~ "\r\n").idup;
    auto echo = echoServer();
    auto established = "HTTP/1.1 200 Connection established\r\n\r\n";
    auto ok = roundTrip(proxy, format("CONNECT 127.0.0.1:%s HTTP/1.1\r\n%s\r\nping", echo, auth), established.length + 4);
    assert(ok == established ~ "ping", ok);
    auto mark = denialMark();
    auto denied = roundTrip(proxy, "CONNECT example.com:443 HTTP/1.1\r\n" ~ auth ~ "\r\n", size_t.max);
    assert(denied.canFind("403 Forbidden") && denied.canFind("example.com:443") && denied.canFind("allow_hosts"), "[" ~ denied ~ "]");
    assert(deniedSince(mark).canFind("example.com:443"), format("%s %s %s", mark, denialMark(), deniedSince(mark)));
    // Malformed UTF-8 in the head is a 400, not a dropped connection.
    auto badUtf = roundTrip(proxy, "CONNECT \xff\xfe.example:443 HTTP/1.1\r\n\r\n", size_t.max);
    assert(badUtf.canFind("400 "), "[" ~ badUtf ~ "]");
    auto bad = roundTrip(proxy, "NONSENSE\r\n\r\n", size_t.max);
    assert(bad.canFind("400 Bad Request"), "[" ~ bad ~ "]");
    // Plain HTTP is refused even to an allowed host (only CONNECT is relayed).
    auto plain = roundTrip(proxy, format("GET http://127.0.0.1:%s/ HTTP/1.1\r\nHost: evil.test\r\n%s\r\n", echo, auth), size_t.max);
    assert(plain.canFind("501 Not Implemented"), "[" ~ plain ~ "]");
    // Another session's (or any unauthenticated) client gets 407 even for an allowed host.
    auto anon = roundTrip(proxy, format("CONNECT 127.0.0.1:%s HTTP/1.1\r\n\r\n", echo), size_t.max);
    assert(anon.canFind("407 Proxy Authentication Required"), "[" ~ anon ~ "]");
    assert(anon.canFind("\r\nProxy-Authenticate: Basic realm=\"nano\"\r\n"), "[" ~ anon ~ "]");
}
