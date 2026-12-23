/// Per-host egress allowlist for sandboxed commands (issue #334): the pure
/// half. Sandboxed commands may connect only to a localhost proxy
/// (`nano.egress_proxy`), which lets a request through only when its host
/// matches `[sandbox] allow_hosts`. This module holds what that needs without
/// I/O: host normalization (case, trailing dot, IDN to punycode, IP
/// literals), pattern matching, parsing a proxy request head, the proxy
/// environment for commands and the message a denied command gets.
///
/// Patterns (`allow_hosts` entries):
///
/// - `example.com` matches that host only; `*.example.com` matches its
///   subdomains (not `example.com` itself); `*` matches every host.
/// - Without a port a pattern allows ports 80 and 443; `host:8443` allows
///   that port, `host:*` every port.
/// - IP literals (`192.0.2.1`, `[2001:db8::1]`) match exactly; wildcards
///   never match an IP.
/// - Non-ASCII names are compared in their punycode (`xn--`) form, so a
///   pattern and a request may use either spelling.
/// - `@default` stands for `defaultAllowHosts` (GitHub, the common package
///   registries).
module nano.egress;
@safe:
pure:

import std.algorithm : canFind, startsWith, endsWith;
import std.format : format;
import std.string : indexOf, lastIndexOf, toLower;
import nano.result : Result;

/// The hosts `@default` stands for: GitHub (git, `gh`, release downloads)
/// and the common package registries, so `git clone`, `npm ci`, `cargo
/// fetch`, `dub build`, `go mod download` and `pip install` work.
immutable string[] defaultAllowHosts = [
    "github.com", "*.github.com", "*.githubusercontent.com", "ghcr.io", "*.ghcr.io",
    "registry.npmjs.org", "registry.yarnpkg.com", "*.npmjs.org",
    "crates.io", "*.crates.io", "static.rust-lang.org",
    "proxy.golang.org", "sum.golang.org", "storage.googleapis.com",
    "code.dlang.org", "*.dlang.org",
    "pypi.org", "files.pythonhosted.org",
    "repo.maven.apache.org", "repo1.maven.org", "plugins.gradle.org", "services.gradle.org",
    "rubygems.org", "*.rubygems.org", "api.nuget.org",
];

/// A host and port a command wants to reach.
struct Target
{
    /// The normalized host (`normalizeHost`): lowercase ASCII, an IPv6
    /// literal without brackets.
    string host;
    /// The TCP port.
    ushort port;
}

/// `host` in the form patterns are compared in: lowercase, without a
/// trailing dot or IPv6 brackets, each non-ASCII label in punycode. An error
/// for an empty or malformed host.
Result!(string, string) normalizeHost(string host)
{
    alias R = Result!(string, string);
    if (host.startsWith("[") && host.endsWith("]")) host = host[1 .. $ - 1];
    if (host.endsWith(".")) host = host[0 .. $ - 1];
    if (!host.length || host.length > 253) return R.err("empty or overlong host name");
    if (host.canFind(':'))
    {
        // IPv6 literal: hex digits, colons and an embedded IPv4 tail.
        foreach (c; host)
            if (!(c == ':' || c == '.' || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')))
                return R.err(format("bad IPv6 address %s", host));
        return R.ok(host.toLower);
    }
    string result;
    foreach (label; splitLabels(host))
    {
        if (!label.length || label.length > 63 * 4) return R.err(format("bad host name %s", host));
        string ascii;
        if (isAscii(label)) ascii = label.toLower;
        else
        {
            import std.uni : uniLower = toLower;
            import std.utf : toUTF32, UTFException;
            dstring d;
            // A malformed UTF-8 name can't name a host.
            try d = toUTF32(label).uniLower;
            catch (UTFException) return R.err(format("bad host name %s", host));
            auto p = punycode(d);
            if (!p.length) return R.err(format("bad host name %s", host));
            ascii = "xn--" ~ p;
        }
        if (ascii.length > 63) return R.err(format("bad host name %s", host));
        foreach (c; ascii)
            if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_'))
                return R.err(format("bad host name %s", host));
        result ~= (result.length ? "." : "") ~ ascii;
    }
    return R.ok(result);
}

private string[] splitLabels(string host)
{
    import std.array : split;
    return host.split(".");
}

private bool isAscii(string s) nothrow @nogc
{
    foreach (c; s) if (c >= 0x80) return false;
    return true;
}

/// Whether `host` (normalized) is an IP literal.
bool isIpLiteral(string host) nothrow @nogc
{
    if (count(host, ':')) return true;
    if (!host.length) return false;
    foreach (c; host) if (!(c == '.' || (c >= '0' && c <= '9'))) return false;
    return true;
}

/// The punycode encoding (RFC 3492) of `input`, without the `xn--` prefix;
/// empty on overflow.
string punycode(dstring input)
{
    enum uint base = 36, tmin = 1, tmax = 26, skew = 38, damp = 700, initialBias = 72, initialN = 128;
    static uint adapt(ulong delta, uint numPoints, bool first)
    {
        delta = first ? delta / damp : delta / 2;
        delta += delta / numPoints;
        uint k;
        while (delta > ((base - tmin) * tmax) / 2) { delta /= base - tmin; k += base; }
        immutable uint tail = ((base - tmin + 1) * delta / (delta + skew)) & uint.max;
        return k + tail;
    }
    static immutable alphabet = "abcdefghijklmnopqrstuvwxyz0123456789";
    static char digit(ulong d) { return alphabet[d]; }
    string o;
    uint b;
    foreach (c; input) if (c < 0x80) { o ~= c; ++b; }
    uint h = b;
    if (b) o ~= '-';
    uint n = initialN, bias = initialBias;
    ulong delta;
    while (h < input.length)
    {
        uint m = uint.max;
        foreach (c; input) if (c >= n && c < m) m = c;
        delta += ulong(m - n) * (h + 1);
        if (delta > uint.max) return null;
        n = m;
        foreach (c; input)
        {
            if (c < n && ++delta > uint.max) return null;
            if (c == n)
            {
                ulong q = delta;
                for (uint k = base;; k += base)
                {
                    immutable t = k <= bias ? tmin : k >= bias + tmax ? tmax : k - bias;
                    if (q < t) break;
                    o ~= digit(t + (q - t) % (base - t));
                    q = (q - t) / (base - t);
                }
                o ~= digit(q);
                bias = adapt(delta, h + 1, h == b);
                delta = 0;
                ++h;
            }
        }
        ++delta;
        ++n;
    }
    return o;
}

/// A parsed `allow_hosts` entry.
struct Pattern
{
    /// The normalized host, or the part after `*.` for a wildcard.
    string host;
    /// `*.host`: subdomains of `host`.
    bool subdomains;
    /// `*`: every host.
    bool any;
    /// The allowed port; 0 means 80 and 443.
    ushort port;
    /// `host:*`: every port.
    bool anyPort;
}

/// Parse one `allow_hosts` entry; an error names what is wrong with it.
Result!(Pattern, string) parsePattern(string s)
{
    alias R = Result!(Pattern, string);
    Pattern p;
    string hostPart = s;
    string portPart;
    if (s.startsWith("["))
    {
        auto close = s.indexOf(']');
        if (close < 0) return R.err(format("allow_hosts entry %s: unclosed [", s));
        hostPart = s[0 .. close + 1];
        auto rest = s[close + 1 .. $];
        if (rest.length)
        {
            if (rest[0] != ':') return R.err(format("allow_hosts entry %s: expected :port after ]", s));
            portPart = rest[1 .. $];
            if (!portPart.length) return R.err(format("allow_hosts entry %s: empty port", s));
        }
    }
    else if (s.count(':') == 1)
    {
        auto i = s.lastIndexOf(':');
        hostPart = s[0 .. i];
        portPart = s[i + 1 .. $];
        if (!portPart.length) return R.err(format("allow_hosts entry %s: empty port", s));
    }
    if (portPart == "*") p.anyPort = true;
    else if (portPart.length)
    {
        auto port = parsePort(portPart);
        if (port == 0) return R.err(format("allow_hosts entry %s: bad port %s", s, portPart));
        p.port = port;
    }
    if (hostPart == "*") { p.any = true; return R.ok(p); }
    if (hostPart.startsWith("*."))
    {
        p.subdomains = true;
        hostPart = hostPart[2 .. $];
    }
    if (hostPart.canFind('*')) return R.err(format("allow_hosts entry %s: `*` is only allowed as a leading `*.`", s));
    import nano.result : match;
    string err;
    normalizeHost(hostPart).match!((h) { p.host = h; }, (e) { err = e; });
    if (err.length) return R.err(format("allow_hosts entry %s: %s", s, err));
    if (p.subdomains && isIpLiteral(p.host)) return R.err(format("allow_hosts entry %s: an IP address can't have subdomains", s));
    return R.ok(p);
}

private size_t count(string s, char c) nothrow @nogc
{
    size_t n;
    foreach (x; s) if (x == c) ++n;
    return n;
}

/// A decimal port 1-65535, or 0.
ushort parsePort(string s) nothrow
{
    if (!s.length || s.length > 5) return 0;
    uint v;
    foreach (c; s)
    {
        if (c < '0' || c > '9') return 0;
        v = v * 10 + (c - '0');
    }
    ushort r;
    if (v >= 1 && v <= 65_535) r = v & 0xFFFF;
    return r;
}

/// Expand `@default` and parse every entry; the first bad entry is the error.
Result!(immutable(Pattern)[], string) parsePatterns(const string[] entries)
{
    alias R = Result!(immutable(Pattern)[], string);
    import nano.result : match;
    immutable(Pattern)[] list;
    string err;
    foreach (e; expandDefaults(entries))
    {
        parsePattern(e).match!((p) { list ~= p; }, (m) { if (!err.length) err = m; });
        if (err.length) return R.err(err);
    }
    return R.ok(list);
}

/// `entries` with `@default` replaced by `defaultAllowHosts`.
string[] expandDefaults(const string[] entries)
{
    string[] r;
    foreach (e; entries)
        if (e == "@default") r ~= defaultAllowHosts.dup;
        else r ~= e;
    return r;
}

/// Whether `p` allows `t` (`t.host` normalized).
bool matches(const Pattern p, const Target t) nothrow
{
    bool portOk = p.anyPort || (p.port ? t.port == p.port : t.port == 80 || t.port == 443);
    if (!portOk) return false;
    // `*` matches names only: an IP literal needs an exact entry.
    if (p.any) return !isIpLiteral(t.host);
    if (p.subdomains)
        return !isIpLiteral(t.host) && t.host.length > p.host.length + 1 && t.host[$ - p.host.length .. $] == p.host
            && t.host[$ - p.host.length - 1] == '.';
    return t.host == p.host;
}

/// Whether any of `patterns` allows `t`.
bool allowed(const Pattern[] patterns, const Target t) nothrow
{
    foreach (ref p; patterns) if (matches(p, t)) return true;
    return false;
}

/// What a proxy request asks for.
struct Request
{
    /// `CONNECT host:port` (a tunnel, usually TLS).
    bool connect;
    /// Where it goes.
    Target target;
    /// Plain HTTP: the head to send upstream (request line in origin form).
    string forwardHead;
}

/// Parse a proxy request head (everything up to and including the blank
/// line): `CONNECT host:port HTTP/1.1`, or a plain-HTTP request in absolute
/// form (`GET http://host/path HTTP/1.1`) or origin form with a `Host` header.
Result!(Request, string) parseHead(string head)
{
    alias R = Result!(Request, string);
    import nano.result : match;
    auto eol = head.indexOf("\r\n");
    if (eol < 0) return R.err("malformed request");
    auto line = head[0 .. eol];
    auto rest = head[eol .. $];
    auto sp1 = line.indexOf(' ');
    auto sp2 = line.lastIndexOf(' ');
    if (sp1 <= 0 || sp2 <= sp1) return R.err("malformed request line");
    auto method = line[0 .. sp1], uri = line[sp1 + 1 .. sp2], version_ = line[sp2 + 1 .. $];
    if (!version_.startsWith("HTTP/")) return R.err("malformed request line");
    Request r;
    string hostPort;
    ushort defaultPort = 80;
    if (method == "CONNECT")
    {
        r.connect = true;
        hostPort = uri;
        defaultPort = 0;
    }
    else if (uri.toLower.startsWith("http://"))
    {
        auto after = uri[7 .. $];
        auto slash = after.indexOf('/');
        hostPort = slash < 0 ? after : after[0 .. slash];
        auto path = slash < 0 ? "/" : after[slash .. $];
        if (hostPort.canFind('@')) return R.err("credentials in the proxy URL are not supported");
        r.forwardHead = method ~ " " ~ path ~ " " ~ version_ ~ rest;
    }
    else if (uri.startsWith("/"))
    {
        hostPort = headerValue(rest, "host");
        if (!hostPort.length) return R.err("request without a Host header");
        r.forwardHead = head;
    }
    else return R.err(format("unsupported request %s %s (use CONNECT for https)", method, uri));
    string err;
    splitHostPort(hostPort, defaultPort).match!((t) { r.target = t; }, (e) { err = e; });
    if (err.length) return R.err(err);
    return R.ok(r);
}

/// The value of header `name` (lowercase) in `headers`, or null.
string headerValue(string headers, string name)
{
    import std.string : lineSplitter, strip;
    foreach (l; headers.lineSplitter)
    {
        auto c = l.indexOf(':');
        if (c > 0 && l[0 .. c].strip.toLower == name) return l[c + 1 .. $].strip;
    }
    return null;
}

/// `host:port` (or `[v6]:port`) as a normalized target; `defaultPort` 0
/// means the port is required.
Result!(Target, string) splitHostPort(string s, ushort defaultPort)
{
    alias R = Result!(Target, string);
    import nano.result : match;
    string host = s;
    string port;
    if (s.startsWith("["))
    {
        auto close = s.indexOf(']');
        if (close < 0) return R.err(format("bad address %s", s));
        host = s[0 .. close + 1];
        if (close + 1 < s.length)
        {
            if (s[close + 1] != ':') return R.err(format("bad address %s", s));
            port = s[close + 2 .. $];
        }
    }
    else if (s.count(':') == 1)
    {
        auto i = s.lastIndexOf(':');
        host = s[0 .. i];
        port = s[i + 1 .. $];
    }
    else if (s.count(':') > 1) return R.err(format("bad address %s (an IPv6 address needs [brackets])", s));
    Target t;
    if (port.length)
    {
        t.port = parsePort(port);
        if (!t.port) return R.err(format("bad port in %s", s));
    }
    else if (defaultPort) t.port = defaultPort;
    else return R.err(format("%s has no port", s));
    string err;
    normalizeHost(host).match!((h) { t.host = h; }, (e) { err = e; });
    if (err.length) return R.err(err);
    return R.ok(t);
}

/// The message a command (and the model) gets when the proxy refuses `host`.
string denialMessage(string host, ushort port)
{
    return format("nano-coder sandbox: outbound connection to %s:%s blocked: the host is not in [sandbox] "
        ~ "allow_hosts. To allow it, the user can add %s to allow_hosts in the config.",
        host, port, suggestedEntry(host, port));
}

/// The allow_hosts entry that admits `host:port`: IPv6 bracketed, and the
/// port included unless it is 80 or 443 (a bare host only admits those).
string suggestedEntry(string host, ushort port)
{
    auto h = isIpLiteral(host) && host.canFind(':') ? "[" ~ host ~ "]" : host;
    return port == 80 || port == 443 ? format(`"%s"`, h) : format(`"%s:%s"`, h, port);
}

/// The environment variables that point a sandboxed command at the proxy on
/// `127.0.0.1:port`: the `*_PROXY` variables (both cases; `NO_PROXY` emptied
/// so no host bypasses the proxy, which the OS sandbox would block anyway),
/// npm's proxy settings, and git's `http.proxy` plus `url.<https>.insteadOf`
/// for GitHub SSH remotes (SSH can't go through an HTTP proxy). Git settings
/// are appended after any `GIT_CONFIG_COUNT` entries already in `current`.
/// A non-empty `token` goes into the URL's credentials (user `nano`), which
/// clients send as `Proxy-Authorization` (`nano.egress_proxy.proxyAuthorized`).
string[string] proxyEnv(ushort port, const string[string] current, string token = null)
{
    import std.conv : to;
    auto url = token.length ? format("http://nano:%s@127.0.0.1:%s", token, port) : format("http://127.0.0.1:%s", port);
    string[string] env;
    foreach (k; ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy",
            "npm_config_proxy", "npm_config_https_proxy"])
        env[k] = url;
    env["NO_PROXY"] = "";
    env["no_proxy"] = "";
    size_t n;
    if (auto c = "GIT_CONFIG_COUNT" in current)
    {
        // A malformed count would make git fail: start ours after a valid one only.
        bool ok = c.length > 0 && c.length < 6;
        foreach (ch; *c) ok = ok && ch >= '0' && ch <= '9';
        if (ok) n = (*c).to!size_t;
    }
    immutable string[2][] git = [
        ["http.proxy", url],
        ["url.https://github.com/.insteadOf", "git@github.com:"],
        ["url.https://github.com/.insteadOf", "ssh://git@github.com/"],
    ];
    foreach (i, kv; git)
    {
        env["GIT_CONFIG_KEY_" ~ (n + i).to!string] = kv[0];
        env["GIT_CONFIG_VALUE_" ~ (n + i).to!string] = kv[1];
    }
    env["GIT_CONFIG_COUNT"] = (n + git.length).to!string;
    return env;
}

unittest // host normalization: case, trailing dot, brackets, IDN
{
    import nano.result : orElse;
    assert(normalizeHost("GitHub.COM.").orElse("") == "github.com");
    assert(normalizeHost("[2001:DB8::1]").orElse("") == "2001:db8::1");
    assert(normalizeHost("bücher.example").orElse("") == "xn--bcher-kva.example");
    assert(normalizeHost("MÜNCHEN.de").orElse("") == "xn--mnchen-3ya.de");
    assert(normalizeHost("例え.jp").orElse("") == "xn--r8jz45g.jp");
    assert(normalizeHost("").orElse("x") == "x");
    assert(normalizeHost("a..b").orElse("x") == "x");
    assert(normalizeHost("evil.com/x").orElse("x") == "x");
    assert(normalizeHost("a b").orElse("x") == "x");
}

unittest // pattern matching: exact, wildcards, ports, IPs, IDNs
{
    import nano.result : unwrap, orElse;
    auto ps = parsePatterns(["github.com", "*.githubusercontent.com", "registry.example:8443", "10.0.0.1",
        "[::1]:*", "bücher.example", "*.wild.test:*"]).unwrap("valid patterns");
    bool ok(string h, ushort port) { return allowed(ps, Target(normalizeHost(h).unwrap("valid host"), port)); }
    assert(ok("github.com", 443) && ok("GITHUB.com.", 80));
    assert(!ok("github.com", 22) && !ok("api.github.com", 443) && !ok("evilgithub.com", 443));
    assert(ok("objects.githubusercontent.com", 443) && ok("a.b.githubusercontent.com", 443));
    assert(!ok("githubusercontent.com", 443) && !ok("xgithubusercontent.com", 443));
    assert(ok("registry.example", 8443) && !ok("registry.example", 443));
    assert(ok("10.0.0.1", 443) && !ok("10.0.0.2", 443));
    assert(ok("::1", 5) && ok("[::1]", 65_535));
    assert(ok("xn--bcher-kva.example", 443) && ok("BÜCHER.example", 443));
    assert(ok("a.wild.test", 9) && !ok("wild.test", 443));
    auto any = parsePatterns(["*"]).unwrap("valid");
    assert(allowed(any, Target("x.test", 443)) && !allowed(any, Target("x.test", 25)));
    assert(!allowed(any, Target("1.2.3.4", 443)) && !allowed(any, Target("::1", 443)));
    // A wildcard never matches an IP literal.
    assert(!allowed(parsePatterns(["*.0.0.1"]).orElse(null), Target("10.0.0.1", 443)));
}

unittest // bad patterns are refused with the entry named
{
    import nano.result : errOption;
    import nano.option : orElse;
    assert(parsePattern("git*hub.com").errOption.orElse("").canFind("git*hub.com"));
    assert(parsePattern("host:0").errOption.orElse("").canFind("bad port"));
    assert(parsePattern("host:").errOption.orElse("").canFind("empty port"));
    assert(parsePattern("[::1").errOption.orElse("").canFind("unclosed"));
    assert(parsePattern("*.[::1]").errOption.orElse("").length);
    assert(parsePatterns(["ok.com", "bad host"]).errOption.orElse("").canFind("bad host"));
    assert(!parsePatterns(["@default"]).errOption.orElse("").length);
}

unittest // request heads: CONNECT, absolute form, origin form, errors
{
    import nano.result : unwrap, errOption;
    import nano.option : orElse;
    auto c = parseHead("CONNECT GitHub.com:443 HTTP/1.1\r\nHost: github.com:443\r\n\r\n").unwrap("valid");
    assert(c.connect && c.target == Target("github.com", 443));
    auto v6 = parseHead("CONNECT [::1]:8080 HTTP/1.1\r\n\r\n").unwrap("valid");
    assert(v6.target == Target("::1", 8080));
    auto g = parseHead("GET http://example.com:8080/a?b HTTP/1.1\r\nHost: example.com:8080\r\n\r\n").unwrap("valid");
    assert(!g.connect && g.target == Target("example.com", 8080));
    assert(g.forwardHead == "GET /a?b HTTP/1.1\r\nHost: example.com:8080\r\n\r\n");
    auto bare = parseHead("GET http://example.com HTTP/1.0\r\n\r\n").unwrap("valid");
    assert(bare.target == Target("example.com", 80) && bare.forwardHead.startsWith("GET / HTTP/1.0"));
    auto o = parseHead("GET /x HTTP/1.1\r\nhost: Example.org\r\n\r\n").unwrap("valid");
    assert(o.target == Target("example.org", 80));
    assert(parseHead("CONNECT example.com HTTP/1.1\r\n\r\n").errOption.orElse("").canFind("no port"));
    assert(parseHead("GET https://x/ HTTP/1.1\r\n\r\n").errOption.orElse("").canFind("CONNECT"));
    assert(parseHead("garbage").errOption.orElse("").length);
    assert(parseHead("GET /x HTTP/1.1\r\n\r\n").errOption.orElse("").canFind("Host"));
    assert(parseHead("GET http://u:p@x/ HTTP/1.1\r\n\r\n").errOption.orElse("").canFind("credentials"));
}

unittest // the proxy environment and the denial message
{
    auto e = proxyEnv(4242, null);
    assert(e["HTTPS_PROXY"] == "http://127.0.0.1:4242" && e["no_proxy"] == "");
    assert(e["GIT_CONFIG_COUNT"] == "3" && e["GIT_CONFIG_KEY_0"] == "http.proxy");
    assert(e["GIT_CONFIG_VALUE_1"] == "git@github.com:");
    auto after = proxyEnv(1, ["GIT_CONFIG_COUNT": "2"]);
    assert(after["GIT_CONFIG_COUNT"] == "5" && after["GIT_CONFIG_KEY_2"] == "http.proxy");
    assert(proxyEnv(1, ["GIT_CONFIG_COUNT": "x"])["GIT_CONFIG_COUNT"] == "3");
    auto m = denialMessage("example.com", 443);
    assert(m.canFind("example.com:443") && m.canFind("allow_hosts") && m.canFind(`"example.com"`));
    assert(denialMessage("::1", 80).canFind(`"[::1]"`));
    assert(denialMessage("example.com", 8443).canFind(`"example.com:8443"`));
    assert(denialMessage("::1", 8443).canFind(`"[::1]:8443"`));
    import nano.result : unwrap;
    // The suggestion is itself a valid entry that admits the target.
    assert(allowed(parsePatterns([suggestedEntry("example.com", 8443)[1 .. $ - 1]]).unwrap("valid"),
        Target("example.com", 8443)));
}
