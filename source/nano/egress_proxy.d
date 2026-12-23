/// The egress proxy (issue #334): an HTTP proxy on `127.0.0.1` that
/// sandboxed commands are pointed at (`nano.egress.proxyEnv`) and that the OS
/// sandbox leaves as their only way out. It accepts `CONNECT host:port`
/// tunnels and plain-HTTP requests, lets through only targets that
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

/// The note added to a command's output when the proxy refused hosts for it.
string denialNote(const string[] targets) pure
{
    import std.array : join;
    if (!targets.length) return null;
    return format("[sandbox: outbound connections to %s were blocked: not in [sandbox] allow_hosts. "
        ~ "The user can allow a host by adding it to allow_hosts in the config.]", targets.join(", "));
}

/// Start the proxy on `127.0.0.1` with an ephemeral port, allowing
/// `patterns`; returns the port. Throws when it can't listen. The proxy
/// thread is a daemon and serves for the rest of the process.
ushort startProxy(immutable(Pattern)[] patterns)
{
    import nano.safeio : dupSocket;
    auto listener = new Socket(AddressFamily.INET, SocketType.STREAM);
    scope (exit) listener.close();
    listener.bind(new InternetAddress("127.0.0.1", 0));
    listener.listen(64);
    import std.conv : to;
    auto port = listener.localAddress.toPortString.to!ushort;
    auto fd = dupSocket(listener.handle);
    if (fd == socket_t.init) throw new SocketException("egress proxy: cannot dup the listener");
    spawnDaemon(&acceptLoop, fd, patterns);
    return port;
}

private void acceptLoop(socket_t fd, immutable(Pattern)[] patterns)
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
        if (atomicLoad(activeConnections) >= maxConnections)
        {
            auto s = new Socket(conn, AddressFamily.INET);
            scope (exit) s.close();
            sendAll(s, reply(503, "nano-coder egress proxy: too many connections"));
            continue;
        }
        atomicOp!"+="(activeConnections, 1);
        spawnDaemon(&serveConnection, conn, patterns);
    }
}

private void serveConnection(socket_t fd, immutable(Pattern)[] patterns)
{
    import core.atomic : atomicOp;
    scope (exit) atomicOp!"-="(activeConnections, 1);
    auto client = new Socket(fd, AddressFamily.INET);
    scope (exit) client.close();
    // The proxy thread must not die on a peer that vanished.
    try handle(client, patterns);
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
        case 502: reason = "Bad Gateway"; break;
        case 503: reason = "Service Unavailable"; break;
        default: reason = "Error"; break;
    }
    auto body_ = message ~ "\n";
    return format("HTTP/1.1 %s %s\r\nContent-Type: text/plain\r\nContent-Length: %s\r\nConnection: close\r\n"
        ~ "X-Nano-Egress: %s\r\n\r\n%s", status, reason, body_.length, status == 403 ? "denied" : "error", body_);
}

/// Read the request head (up to `maxHeadBytes`): the head and any bytes
/// already read past it, or null on EOF, timeout or an overlong head.
private bool readHead(Socket s, out string head, out ubyte[] extra)
{
    auto buf = new ubyte[maxHeadBytes];
    size_t n;
    while (n < buf.length)
    {
        auto got = receiveRetry(s, buf[n .. $]);
        if (got <= 0) return false;
        n += got;
        import std.algorithm : countUntil;
        import std.string : assumeUTF;
        immutable ubyte[4] blank = [13, 10, 13, 10];
        auto end = buf[0 .. n].countUntil(blank[]);
        if (end >= 0)
        {
            head = buf[0 .. end + 4].assumeUTF.idup;
            extra = buf[end + 4 .. n].dup;
            return true;
        }
    }
    return false;
}

private void handle(Socket client, immutable(Pattern)[] patterns)
{
    import nano.result : match;
    client.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 30.seconds);
    string head;
    ubyte[] extra;
    if (!readHead(client, head, extra))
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
    if (req.connect) sendAll(client, "HTTP/1.1 200 Connection established\r\n\r\n");
    else sendAll(upstream, req.forwardHead);
    if (extra.length) sendBytes(upstream, extra);
    relay(client, upstream, 10.minutes);
}

private Socket connectTo(const Target t)
{
    import std.socket : getAddress;
    auto addrs = getAddress(t.host, t.port);
    SocketException last;
    foreach (a; addrs)
    {
        auto s = new Socket(a.addressFamily, SocketType.STREAM);
        try
        {
            s.connect(a);
            return s;
        }
        catch (SocketException e)
        {
            s.close();
            last = e;
        }
    }
    throw last !is null ? last : new SocketException("no address");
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
        int n;
        try n = Socket.select(set, null, null, 1.seconds);
        catch (SocketException) continue; // EINTR (a GC stop-the-world): wait again
        if (n == 0)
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
        auto buf = new ubyte[64];
        auto n = receiveRetry(c, buf);
        if (n > 0) c.send(buf[0 .. n]);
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
    auto proxy = startProxy(patterns);
    auto echo = echoServer();
    auto established = "HTTP/1.1 200 Connection established\r\n\r\n";
    auto ok = roundTrip(proxy, format("CONNECT 127.0.0.1:%s HTTP/1.1\r\n\r\nping", echo), established.length + 4);
    assert(ok == established ~ "ping", ok);
    auto mark = denialMark();
    auto denied = roundTrip(proxy, "CONNECT example.com:443 HTTP/1.1\r\n\r\n", size_t.max);
    assert(denied.canFind("403 Forbidden") && denied.canFind("example.com:443") && denied.canFind("allow_hosts"), "[" ~ denied ~ "]");
    assert(deniedSince(mark).canFind("example.com:443"), format("%s %s %s", mark, denialMark(), deniedSince(mark)));
    auto bad = roundTrip(proxy, "NONSENSE\r\n\r\n", size_t.max);
    assert(bad.canFind("400 Bad Request"), "[" ~ bad ~ "]");
}
