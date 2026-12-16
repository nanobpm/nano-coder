/// Tests that a CA bundle named in the environment (issue #483) is what lets
/// a request through to a TLS server whose certificate the default store
/// does not trust.
module nano.http_ca_test;

@safe:
import nano.http;

version (unittest):

/// Whether a missing `openssl` must fail the test rather than skip it: on
/// macOS (the system LibreSSL `openssl` and Secure Transport/LibreSSL libcurl
/// the macOS workers use) and in CI, so the bundle is proven honoured there.
private bool opensslRequired()
{
    import std.process : environment;
    version (OSX) return true;
    else return environment.get("CI", "").length > 0;
}

/// Runs `argv`: false when the binary is missing (the caller skips, unless
/// `opensslRequired`); a nonzero exit fails the test with its output.
private bool run(string[] argv)
{
    import std.process : execute;
    typeof(execute(argv)) r;
    try r = execute(argv);
    catch (Exception e)
    {
        // A missing binary: skip, except where the test must run.
        assert(!opensslRequired(), "openssl is required here to test the CA bundle: " ~ e.msg);
        return false;
    }
    assert(r.status == 0, r.output);
    return true;
}

/// A CA at `dir/name-ca.pem` and a server certificate it signs for
/// 127.0.0.1 at `dir/name.pem` (key `name.key`). The server certificate is a
/// leaf (CA:FALSE) with the key usages and serverAuth EKU Apple's TLS policy
/// requires (Secure Transport rejects a self-signed CA used as the leaf).
private bool makeCert(string dir, string name)
{
    import std.path : buildPath;
    import std.file : write;
    const ca = buildPath(dir, name ~ "-ca");
    const leaf = buildPath(dir, name);
    write(leaf ~ ".ext", "basicConstraints=critical,CA:FALSE\n"
        ~ "keyUsage=critical,digitalSignature,keyEncipherment\n"
        ~ "extendedKeyUsage=serverAuth\n"
        ~ "subjectAltName=IP:127.0.0.1\n");
    write(ca ~ ".ext", "basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n");
    return run(["openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes",
            "-subj", "/CN=nano test CA " ~ name, "-keyout", ca ~ ".key", "-out", ca ~ ".csr"])
        && run(["openssl", "x509", "-req", "-days", "2", "-in", ca ~ ".csr", "-signkey", ca ~ ".key",
            "-extfile", ca ~ ".ext", "-out", ca ~ ".pem"])
        && run(["openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes",
            "-subj", "/CN=127.0.0.1", "-keyout", leaf ~ ".key", "-out", leaf ~ ".csr"])
        && run(["openssl", "x509", "-req", "-days", "2", "-in", leaf ~ ".csr", "-CA", ca ~ ".pem",
            "-CAkey", ca ~ ".key", "-set_serial", "1", "-extfile", leaf ~ ".ext", "-out", leaf ~ ".pem"]);
}

/// Whether something accepts TCP connections on 127.0.0.1:`port`.
private bool listening(ushort port)
{
    import std.socket : TcpSocket, InternetAddress;
    auto s = new TcpSocket;
    scope (exit) s.close();
    try { s.connect(new InternetAddress("127.0.0.1", port)); return true; }
    catch (Exception e) return false; // refused: the server is not up yet
}

/// A free local TCP port.
private ushort freePort()
{
    import std.socket : TcpSocket, InternetAddress;
    auto s = new TcpSocket;
    scope (exit) s.close();
    s.bind(new InternetAddress("127.0.0.1", 0));
    import std.conv : to;
    return s.localAddress.toPortString.to!ushort;
}

// The request reaches the local TLS server only when the bundle variable
// names its CA: unset, or naming another CA, verification fails; a missing
// file fails with the variable named.
unittest
{
    import std.process : environment, spawnProcess, wait, Pid;
    import nano.safeio : killProcess;
    import std.file : tempDir, mkdirRecurse, rmdirRecurse;
    import std.path : buildPath;
    import std.format : format;
    import std.stdio : File;
    import std.exception : collectExceptionMsg;
    import std.string : indexOf;
    import nano.clock : sleepFor, monoNow;
    import core.time : msecs, seconds;

    const dir = buildPath(tempDir, format("nano-http-ca-%s", imported!"std.process".thisProcessID));
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    if (!makeCert(dir, "server") || !makeCert(dir, "other")) return; // no openssl: nothing to test against
    const port = freePort();
    auto devNull = File("/dev/null", "r+");
    Pid pid = spawnProcess(["openssl", "s_server", "-quiet", "-www", "-accept", format("%s", port),
        "-cert", buildPath(dir, "server.pem"), "-key", buildPath(dir, "server.key")],
        devNull, devNull, devNull);
    scope (exit) { killProcess(pid); wait(pid); }

    foreach (v; caBundleVars) environment.remove(v);
    scope (exit) foreach (v; caBundleVars) environment.remove(v);

    Request req;
    req.url = format("https://127.0.0.1:%s/", port);
    req.method = "GET";
    req.connectTimeout = 2.seconds;
    req.totalTimeout = 2.seconds;
    req.noProxy = true;
    int get()
    {
        string body_;
        return perform(req, body_);
    }
    bool fails()
    {
        try { get(); return false; }
        catch (Exception e) return true; // TLS verification failed, as expected
    }

    // Wait for the server to accept TCP, then trust its CA: it must answer.
    const deadline = monoNow() + 10.seconds;
    while (!listening(port))
    {
        assert(monoNow() < deadline, "openssl s_server never listened");
        sleepFor(20.msecs);
    }
    const serverCa = buildPath(dir, "server-ca.pem");
    const otherCa = buildPath(dir, "other-ca.pem");
    environment["NANO_CODER_CA_BUNDLE"] = serverCa;
    int status;
    string lastError;
    while (true)
    {
        try { status = get(); break; }
        catch (Exception e) lastError = e.msg; // s_server may still be starting its TLS loop
        if (monoNow() >= deadline) break;
        sleepFor(20.msecs);
    }
    assert(status == 200, "the trusted CA was rejected: " ~ lastError);
    environment.remove("NANO_CODER_CA_BUNDLE");

    assert(fails()); // default store: the self-signed CA is untrusted
    // Each variable is honoured on its own: naming the right CA succeeds,
    // naming another CA fails.
    environment["CURL_CA_BUNDLE"] = serverCa;
    assert(get() == 200);
    environment["CURL_CA_BUNDLE"] = otherCa;
    assert(fails());
    environment.remove("CURL_CA_BUNDLE");
    environment["SSL_CERT_FILE"] = serverCa;
    assert(get() == 200);
    environment["SSL_CERT_FILE"] = otherCa;
    assert(fails());
    environment.remove("SSL_CERT_FILE");
    // Precedence order.
    environment["CURL_CA_BUNDLE"] = otherCa;
    assert(fails());
    environment["SSL_CERT_FILE"] = serverCa; // outranks CURL_CA_BUNDLE
    assert(get() == 200);
    environment["NANO_CODER_CA_BUNDLE"] = otherCa; // outranks both
    assert(fails());
    environment["NANO_CODER_CA_BUNDLE"] = buildPath(dir, "missing.pem");
    const msg = collectExceptionMsg(get());
    assert(msg.indexOf("NANO_CODER_CA_BUNDLE") >= 0, msg);
    // Readable but not a PEM bundle: libcurl cannot load it, reported as configuration.
    import std.file : write;
    write(buildPath(dir, "bad.pem"), "not a certificate\n");
    environment["NANO_CODER_CA_BUNDLE"] = buildPath(dir, "bad.pem");
    try { get(); assert(false, "a bad bundle was accepted"); }
    catch (RequestException e) assert(e.msg.indexOf("NANO_CODER_CA_BUNDLE") >= 0, e.msg);
}

/// A missing bundle fails the request at once with the variable's name; it is
/// not mistaken for a network outage and waited out (postJson and performOnline).
unittest
{
    import std.json : JSONValue;
    import std.process : environment;
    import std.string : indexOf;
    import core.time : seconds;
    import nano.retry : RetryPolicy;
    foreach (v; caBundleVars) environment.remove(v);
    scope (exit) foreach (v; caBundleVars) environment.remove(v);
    environment["SSL_CERT_FILE"] = "/nonexistent/nano-ca.pem";
    RetryPolicy p;
    p.offlineBudget = 3600.seconds; // an outage wait would hang the test
    string msg;
    try postJson("http://127.0.0.1:9/x", null, JSONValue(1), "probe", p, [], 5);
    catch (RequestException e) msg = e.msg;
    assert(msg.indexOf("SSL_CERT_FILE") >= 0, msg);
    msg = null;
    Request req;
    req.url = "http://127.0.0.1:9/x";
    req.method = "GET";
    string body_;
    try performOnline(req, body_, "probe", p);
    catch (RequestException e) msg = e.msg;
    assert(msg.indexOf("SSL_CERT_FILE") >= 0, msg);
}
