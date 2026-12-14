/// Known secret values read from credential files (issue #467).
///
/// Masking (`nano.secretmask`) finds a secret by its key name, its token
/// shape or a known value. A command that reshapes a value (`jq -r '.user +
/// ":" + .pass'`) strips the first two, so nano-coder reads the well-known
/// credential stores itself, outside the sandbox and without putting the
/// values in context, and adds the secret values in them to the known
/// values. The values are then masked verbatim, base64- or URL-encoded,
/// wherever they appear.
///
/// The parsing here is pure; `SeedWatch` does the I/O, re-reading a file
/// when its size or modification time changes.
module nano.secretseed;

@safe:

import std.algorithm : canFind, endsWith, startsWith;
import std.array : Appender;
import std.string : indexOf, lastIndexOf, lineSplitter, strip, toLower;
import nano.secretmask : KnownSecret, minKnownLength, namesSecret, ordinaryValue;

/// The name prefix of every seeded known value (`file:<basename>`).
enum string seedPrefix = "file:";

/// The largest credential file read; a bigger one is skipped.
enum size_t maxSeedFileBytes = 1024 * 1024;

/// The most values taken from all the files together.
enum size_t maxSeedValues = 512;

/// The most bytes of values taken from all the files together.
enum size_t maxSeedBytes = 256 * 1024;

/// The secret values in the credential file `text`, named `name` (its base
/// name): the values under secret-named keys (the `key_name` detector's
/// rules, plus `extraKeys`), URL passwords, `netrc` passwords and Docker
/// `auth` entries; and for a username and password pair, `user:pass` (base64
/// forms are matched by the mask itself). JSON is parsed as JSON; anything
/// else line by line as YAML, TOML, INI, `.env` or `netrc`.
/// At most `maxValues` values of at most `maxBytes` bytes together are
/// taken; each is a copy, so a small value never pins the whole `text`.
KnownSecret[] secretsInFile(string name, string text, const string[] extraKeys = null,
    size_t maxValues = maxSeedValues, size_t maxBytes = maxSeedBytes)
{
    Collector c;
    c.name = seedPrefix ~ name;
    c.extraKeys = extraKeys;
    c.maxValues = maxValues;
    c.maxBytes = maxBytes;
    auto t = text.strip;
    if (t.startsWith("{") || t.startsWith("["))
    {
        import nano.memory : tryParseJson;
        import std.json : JSONValue;
        JSONValue j;
        if (tryParseJson(t, j)) { c.walk(j, 0); return c.values; }
    }
    if (name.toLower.canFind("netrc")) c.netrc(text);
    else c.lines(text);
    return c.values;
}

private struct Collector
{
    string name;
    const(string)[] extraKeys;
    KnownSecret[] values;
    size_t maxValues = maxSeedValues, maxBytes = maxSeedBytes, bytes;
    bool[string] seen;

    /// Whether no more values are taken.
    bool full() const pure nothrow @nogc { return values.length >= maxValues || bytes >= maxBytes; }

    void add(string v) pure
    {
        if (full || v.length < minKnownLength || bytes + v.length > maxBytes) return;
        if (v in seen) return;
        // A copy: a slice of a line would keep the whole file alive.
        auto copy = v.idup;
        seen[copy] = true;
        bytes += copy.length;
        values ~= KnownSecret(name, copy);
    }

    /// A secret-named key's value.
    void keyed(string key, string v) pure
    {
        if (!namesSecret(key, extraKeys) || ordinaryValue(v, true)) return;
        add(v);
        if (key.toLower == "auth") dockerAuth(v);
    }

    /// Docker's `auth`: base64 of `user:pass`.
    void dockerAuth(string v) pure
    {
        string dec;
        if (!decodeBase64(v, dec)) return;
        const colon = dec.indexOf(':');
        if (colon <= 0) return;
        add(dec);
        if (!ordinaryValue(dec[colon + 1 .. $], true)) add(dec[colon + 1 .. $]);
    }

    /// Pair the user and password values of one scope (an object, a section).
    /// Users are indexed by key prefix first, so a scope of n entries
    /// costs O(n), not O(n²), and pairing stops once the values are full.
    void pairs(const Entry[] es) pure
    {
        if (full) return;
        string[][string] users;
        foreach (u; es)
        {
            const uw = splitLastWord(u.key);
            const isUser = ["user", "username", "login", "usr"].canFind(uw.last)
                || (uw.last == "id" && uw.prefix.endsWith("client"));
            if (isUser && u.value.length) users[uw.prefix] ~= u.value;
        }
        if (!users.length) return;
        foreach (p; es)
        {
            if (full) return;
            const pw = splitLastWord(p.key);
            if (!["password", "pass", "passwd", "secret", "pwd"].canFind(pw.last)) continue;
            if (ordinaryValue(p.value, true)) continue;
            if (auto us = pw.prefix in users)
                foreach (u; *us) add(u ~ ":" ~ p.value);
        }
    }

    void walk(const imported!"std.json".JSONValue j, size_t depth)
    {
        import std.json : JSONType;
        if (depth > 32 || full) return;
        if (j.type == JSONType.array)
        {
            foreach (e; j.arrayNoRef) walk(e, depth + 1);
            return;
        }
        if (j.type != JSONType.object) return;
        Entry[] scope_;
        foreach (k, v; j.objectNoRef)
        {
            if (v.type == JSONType.string)
            {
                keyed(k, v.str);
                scope_ ~= Entry(k, v.str);
                url(v.str);
            }
            else walk(v, depth + 1);
        }
        pairs(scope_);
    }

    /// `scheme://user:pass@host`: the password and `user:pass`.
    void url(string s)
    {
        import std.regex : matchAll;
        import nano.memsecret : re;
        if (!s.canFind("://")) return;
        foreach (m; s.matchAll(re(`[A-Za-z][A-Za-z0-9+.-]*://([^\s/:@"']+):([^\s/@"']+)@`)))
        {
            if (ordinaryValue(m[2], true)) continue;
            add(m[2]);
            add(m[1] ~ ":" ~ m[2]);
            // The decoded pair is what a Basic auth header carries.
            string user, dec;
            if (!tryDecode(m[1], user)) user = m[1];
            if (!tryDecode(m[2], dec)) dec = m[2];
            add(dec);
            add(user ~ ":" ~ dec);
        }
    }

    /// YAML, TOML, INI, `.env` and credential-store lines.
    void lines(string text)
    {
        import std.regex : matchFirst;
        import nano.memsecret : re;
        Entry[] scope_;
        size_t scopeIndent;
        foreach (line; text.lineSplitter)
        {
            if (full) break;
            url(line);
            auto body_ = line.strip;
            if (!body_.length || body_.startsWith("#") || body_.startsWith(";")) continue;
            size_t indent;
            while (indent < line.length && (line[indent] == ' ' || line[indent] == '\t')) ++indent;
            // A new INI/TOML section, or a YAML mapping at another depth,
            // starts a new scope for username/password pairs.
            if (body_.startsWith("[") || indent != scopeIndent)
            {
                pairs(scope_);
                scope_ = null;
                scopeIndent = indent;
                if (body_.startsWith("[")) continue;
            }
            auto m = body_.matchFirst(re(`^(?:export[ \t]+|-[ \t]+)?["']?([A-Za-z_][A-Za-z0-9_.-]*)["']?[ \t]*(?::[ \t]+|:$|=[ \t]*)(.*)$`));
            if (m.empty) continue;
            auto v = value(m[2]);
            if (!v.length) continue;
            keyed(m[1], v);
            scope_ ~= Entry(m[1], v);
        }
        pairs(scope_);
    }

    /// `machine h login L password P` (tokens may span lines).
    void netrc(string text) pure
    {
        import std.array : split;
        auto toks = text.split;
        string login;
        foreach (i, t; toks)
        {
            if (t == "machine" || t == "default") login = null;
            if (i + 1 >= toks.length) break;
            if (t == "login") login = toks[i + 1];
            else if (t == "password" || t == "account")
            {
                auto p = toks[i + 1];
                if (ordinaryValue(p, true)) continue;
                add(p);
                if (login.length) add(login ~ ":" ~ p);
            }
        }
    }
}

private struct Entry { string key, value; }

private struct Split { string prefix, last; }

/// `CAMUNDA_BASIC_AUTH_PASSWORD` → (`camunda_basic_auth`, `password`);
/// `clientSecret` → (`client`, `secret`).
private Split splitLastWord(string key) pure
{
    import std.ascii : isLower, isUpper;
    size_t cut = 0, from = 0;
    foreach (i, ch; key)
    {
        if (ch == '_' || ch == '-' || ch == '.') { cut = i; from = i + 1; }
        else if (i > 0 && isUpper(ch) && isLower(key[i - 1])) { cut = i; from = i; }
    }
    return Split(key[0 .. cut].toLower, key[from .. $].toLower);
}

/// A line's value without quotes or a trailing comment. A double-quoted
/// value ends at the first unescaped `"` and has its backslash escapes
/// decoded (`.env`, TOML, YAML); a single-quoted one is literal.
private string value(string raw) pure
{
    auto v = raw.strip;
    if (v.length >= 2 && v[0] == '\'')
    {
        const close = v[1 .. $].indexOf('\'');
        return close >= 0 ? v[1 .. 1 + close] : v[1 .. $];
    }
    if (v.length >= 2 && v[0] == '"')
    {
        import nano.secretmask : unescapeQuoted;
        size_t i = 1;
        while (i < v.length && v[i] != '"') i += v[i] == '\\' ? 2 : 1;
        return unescapeQuoted(v[1 .. i < v.length ? i : $]);
    }
    const hash = v.indexOf(" #");
    if (hash >= 0) v = v[0 .. hash].strip;
    if (v.endsWith(",")) v = v[0 .. $ - 1].strip;
    return v;
}

private bool decodeBase64(string v, out string dec) pure
{
    import std.base64 : Base64;
    import std.utf : validate;
    if (v.length < 8 || v.length % 4) return false;
    foreach (ch; v)
        if (!(ch >= 'A' && ch <= 'Z') && !(ch >= 'a' && ch <= 'z') && !(ch >= '0' && ch <= '9')
                && ch != '+' && ch != '/' && ch != '=') return false;
    if (v.indexOf('=') >= 0 && v[v.indexOf('=') .. $].canFind!(c => c != '=')) return false;
    const pad = v.endsWith("==") ? 2 : v.endsWith("=") ? 1 : 0;
    auto bytes = new ubyte[v.length / 4 * 3 - pad];
    // Base64.decode only throws on invalid input, checked above.
    auto got = Base64.decode(v, bytes[]);
    Appender!string a;
    foreach (ubyte b; got)
    {
        if (b < 0x20 || b >= 0x7f) return false;
        char ch = b;
        a ~= ch;
    }
    dec = a.data;
    return true;
}

/// `v` with its `%XX` escapes decoded; false when one is malformed.
private bool tryDecode(string v, out string dec) pure
{
    import std.conv : to;
    Appender!string a;
    for (size_t i = 0; i < v.length; ++i)
    {
        if (v[i] != '%') { a ~= v[i]; continue; }
        if (i + 2 >= v.length) return false;
        const h = hex(v[i + 1]), l = hex(v[i + 2]);
        if (h < 0 || l < 0) return false;
        a ~= to!char(h * 16 + l);
        i += 2;
    }
    dec = a.data;
    return true;
}

private int hex(char c) pure nothrow @nogc
{
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

/// The credential files read for known values, for a user whose home is
/// `home`, working in `workspace`: the built-in `read_confine = "secrets"`
/// stores that can be parsed, the `[sandbox] deny_read` files, the
/// c8ctl/d8ctl profiles and `c8ctl-nano` config, the `.env*` files in the
/// workspace root and `[secrets] files`. `listDir` lists a directory's
/// entry names (empty when unreadable).
string[] seedPaths(string home, string workspace, const string[] denyRead, const string[] files,
    scope string[] delegate(string dir) @safe listDir)
{
    import nano.paths : expandTilde, joinPath;
    string[] r;
    void add(string p)
    {
        if (!p.length) return;
        p = expandTilde(p);
        if (!p.startsWith("/")) p = joinPath(workspace, p);
        if (!r.canFind(p)) r ~= p;
    }
    foreach (rel; [".config/gh/hosts.yml", ".netrc", ".git-credentials", ".config/git/credentials",
            ".aws/credentials", ".docker/config.json", ".pypirc", ".cargo/credentials.toml", ".cargo/credentials"])
        add(joinPath(home, rel));
    foreach (tool; ["c8ctl", "d8ctl"])
        foreach (base; [".config", "Library/Application Support"])
            add(joinPath(joinPath(home, base), tool ~ "/profiles.json"));
    foreach (base; [".config", "Library/Application Support"])
        add(joinPath(joinPath(home, base), "c8ctl-nano/config.json"));
    foreach (d; denyRead) add(d);
    foreach (name; listDir(workspace))
        if (name.startsWith(".env")) add(joinPath(workspace, name));
    foreach (f; files) add(f);
    return r;
}

/// The credential files being watched and the values last read from them.
/// `refresh` re-reads a file only when its size or modification time
/// changed, so calling it before each tool result is cheap.
struct SeedWatch
{
    string[] paths; /// the files watched (`seedPaths`)
    string[] extraKeys; /// `[secrets] mask_keys`
    private string[] stamps; // per path: "size/mtime", or null when absent
    private KnownSecret[][] found; // per path: the values in it

    /// Re-read the changed files; true when the values may have changed
    /// (`values` then has the new set). The values kept from all the files
    /// together stay within `maxSeedValues` and `maxSeedBytes`: a changed
    /// file gets only what the others leave.
    bool refresh()
    {
        if (stamps.length != paths.length) { stamps.length = paths.length; found.length = paths.length; }
        bool changed;
        foreach (i, p; paths)
        {
            string stamp, text;
            readIfChanged(p, stamps[i], stamp, text);
            if (stamp == stamps[i]) continue;
            changed = true;
            stamps[i] = stamp;
            import nano.paths : fileName;
            import nano.arith : saturatingSub;
            size_t n, bytes;
            foreach (j, vs; found)
                if (j != i)
                    foreach (v; vs) { ++n; bytes += v.value.length; }
            found[i] = text.length && n < maxSeedValues && bytes < maxSeedBytes
                ? secretsInFile(fileName(p), text, extraKeys, saturatingSub(maxSeedValues, n),
                    saturatingSub(maxSeedBytes, bytes))
                : null;
        }
        return changed;
    }

    /// Every value read, deduplicated and capped at `maxSeedValues`.
    KnownSecret[] values() const
    {
        KnownSecret[] r;
        foreach (vs; found)
            foreach (v; vs)
            {
                if (r.length >= maxSeedValues) return r;
                if (!r.canFind!(k => k.value == v.value)) r ~= v;
            }
        return r;
    }
}

/// Stamp `path` (size and modification time) and, when the stamp differs
/// from `old`, read it. An absent, unreadable, oversized or non-regular file
/// stamps as null and reads as nothing.
private void readIfChanged(string path, string old, out string stamp, out string text)
{
    import std.file : DirEntry;
    import std.format : format;
    import nano.safeio : readCapped;
    import nano.tools : lossyUtf8;
    import std.exception : collectException;
    // An absent or unreadable credential file has nothing to seed: skipped silently.
    if (collectException({
        auto e = DirEntry(path);
        if (!e.isFile || e.size > maxSeedFileBytes) return;
        stamp = format("%s/%s", e.size, e.timeLastModified.stdTime);
        if (stamp == old) return;
        text = lossyUtf8(readCapped(path, maxSeedFileBytes));
    }()) !is null) { stamp = null; text = null; }
}

// ---- tests ----

unittest // the jq example: a reshaped username:password pair is masked (issue #467)
{
    import nano.secretmask : MaskOptions, maskSecrets;
    auto cfg = `{"env": {"CAMUNDA_BASIC_AUTH_USERNAME": "nwf", "CAMUNDA_BASIC_AUTH_PASSWORD": "Qz7vLm2pXw9t"}}`;
    MaskOptions o;
    o.replaceKnown(seedPrefix, secretsInFile("config.json", cfg));
    auto m = maskSecrets("nwf:Qz7vLm2pXw9t\n", o);
    assert(!m.text.canFind("Qz7vLm2pXw9t"), m.text);
    assert(m.text == "[redacted:file:config.json]\n", m.text);
    // The Basic auth header form too.
    import std.base64 : Base64;
    import std.string : representation;
    auto b = Base64.encode("nwf:Qz7vLm2pXw9t".representation).idup;
    assert(!maskSecrets("Authorization header was " ~ b ~ " ok", o).text.canFind(b));
}

unittest // the formats: YAML, INI, .env, netrc, git-credentials, docker auths
{
    bool has(const KnownSecret[] ks, string v) { return ks.canFind!(k => k.value == v); }
    auto gh = secretsInFile("hosts.yml", "github.com:\n    user: me\n    oauth_token: gho_abcdefghij0123456789\n    git_protocol: https\n");
    assert(has(gh, "gho_abcdefghij0123456789") && gh.length == 1);
    auto aws = secretsInFile("credentials", "[default]\naws_access_key_id = AKIAABCDEFGHIJKLMNOP\naws_secret_access_key = wJalrXUtnFEMI/K7MDENG\n");
    assert(has(aws, "wJalrXUtnFEMI/K7MDENG"));
    auto env = secretsInFile(".env", "DB_USER=app\nDB_PASSWORD=\"s3cr3t-Pa55\" # prod\nPORT=8080\n");
    assert(has(env, "s3cr3t-Pa55") && has(env, "app:s3cr3t-Pa55") && env.length == 2);
    auto netrc = secretsInFile(".netrc", "machine example.com\n  login bob\n  password hunter2hunter2\n");
    assert(has(netrc, "hunter2hunter2") && has(netrc, "bob:hunter2hunter2"));
    auto gc = secretsInFile(".git-credentials", "https://bob:ghp_tok3nTok3nTok3n@github.com\n");
    assert(has(gc, "ghp_tok3nTok3nTok3n") && has(gc, "bob:ghp_tok3nTok3nTok3n"));
    // `auth` is base64("bob:pa55word99").
    auto docker = secretsInFile("config.json", `{"auths": {"r.io": {"auth": "Ym9iOnBhNTV3b3JkOTk="}}}`);
    assert(has(docker, "Ym9iOnBhNTV3b3JkOTk=") && has(docker, "bob:pa55word99") && has(docker, "pa55word99"));
    auto profiles = secretsInFile("profiles.json",
        `[{"name": "local", "baseUrl": "http://localhost:8080", "clientId": "my-client", "clientSecret": "Xy9Zk3pQ9vLm2"}]`);
    assert(has(profiles, "Xy9Zk3pQ9vLm2") && has(profiles, "my-client:Xy9Zk3pQ9vLm2"));
}

unittest // no false positives from ordinary configs
{
    auto pkg = secretsInFile("package.json", `{"name": "x", "version": "1.2.3", "scripts": {"build": "tsc -p ."},
        "dependencies": {"token-bucket": "^4.0.0"}, "description": "a password manager"}`);
    assert(!pkg.length);
    auto toml = secretsInFile("Cargo.toml", "[package]\nname = \"x\"\nversion = \"0.1.0\"\n[dependencies]\nsecrecy = \"0.8\"\n");
    assert(!toml.length);
    auto yml = secretsInFile("ci.yml", "env:\n  TOKEN: ${{ secrets.TOKEN }}\n  PASSWORD: ${DB_PASSWORD}\n  token_url: https://x/y\n");
    assert(!yml.length);
    // Unparseable input is skipped, not an error.
    assert(!secretsInFile("x.json", "{not json at all").length);
}

unittest // bounds: at most maxSeedValues values
{
    import std.format : format;
    Appender!string a;
    foreach (i; 0 .. maxSeedValues + 50) a ~= format("TOKEN_%s=Zq8%09dXyZ\n", i, i);
    assert(secretsInFile(".env", a.data).length == maxSeedValues);
}

unittest // seedPaths: the built-in stores, deny_read, .env* in the workspace, [secrets] files
{
    auto ps = seedPaths("/home/me", "/w", ["/etc/x.conf"], ["creds.json", "/abs/y"],
        (string d) => d == "/w" ? [".env", ".env.local", "main.d"] : null);
    foreach (p; ["/home/me/.config/gh/hosts.yml", "/home/me/.netrc", "/home/me/.docker/config.json",
            "/home/me/.config/c8ctl/profiles.json", "/home/me/.config/c8ctl-nano/config.json",
            "/etc/x.conf", "/w/.env", "/w/.env.local", "/w/creds.json", "/abs/y"])
        assert(ps.canFind(p), p);
    assert(!ps.canFind("/w/main.d"));
}

unittest // SeedWatch reads a file, re-reads it when it changes and skips a missing one
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    auto p = buildPath(tempDir, "nano-coder-secretseed-test.env");
    write(p, "API_TOKEN=Zk3pQ9vLm2XwA\n");
    scope (exit) remove(p);
    SeedWatch w;
    w.paths = [p, buildPath(tempDir, "nano-coder-secretseed-missing")];
    assert(w.refresh() && w.values.length == 1 && w.values[0].value == "Zk3pQ9vLm2XwA");
    assert(!w.refresh(), "unchanged files are not re-read");
    write(p, "API_TOKEN=Zk3pQ9vLm2XwBBB\n");
    assert(w.refresh() && w.values[0].value == "Zk3pQ9vLm2XwBBB");
}

unittest // startup cost is bounded: a large hosts.yml parses quickly
{
    import std.format : format;
    Appender!string a;
    foreach (i; 0 .. 5000) a ~= format("host%s.example.com:\n    user: u%s\n    oauth_token: gho_%020d\n", i, i, i);
    auto ks = secretsInFile("hosts.yml", a.data);
    assert(ks.length == maxSeedValues);
}

unittest // review round 2: .env escapes, decoded URL pairs, linear pairing, global cap and copies
{
    bool has(const KnownSecret[] ks, string v) { return ks.canFind!(k => k.value == v); }
    // An escaped quote does not end a double-quoted value; escapes are decoded.
    auto env = secretsInFile(".env", "DB_PASSWORD=\"prefix123\\\"suffix456\"\n");
    assert(has(env, "prefix123\"suffix456") && !has(env, "prefix123\\"));
    // Single quotes are literal.
    assert(has(secretsInFile(".env", "DB_PASSWORD='a\\b-c0nst4nt'\n"), "a\\b-c0nst4nt"));
    // The decoded user:password pair (the Basic auth form) is registered.
    auto gc = secretsInFile(".git-credentials", "https://b%40b:Qz7v%40Lm2pXw9t@host\n");
    assert(has(gc, "Qz7v@Lm2pXw9t") && has(gc, "b@b:Qz7v@Lm2pXw9t"));
    // Many password entries in one scope pair in linear time and stop at the cap.
    import std.format : format;
    import nano.clock : monoNow, since;
    Appender!string a;
    a ~= "APP_USER=someone\n";
    foreach (i; 0 .. 10_000) a ~= format("K%s_PASSWORD=Zq8%09dXyZ\n", i, i);
    const t0 = monoNow;
    assert(secretsInFile(".env", a.data).length == maxSeedValues);
    assert(since(t0).total!"msecs" < 2000);
    // Values are copies, not slices of the file text.
    import std.array : overlap;
    const src = "API_TOKEN=Zk3pQ9vLm2XwA\n".idup;
    auto ks = secretsInFile(".env", src);
    assert(ks.length == 1 && !overlap(ks[0].value, src).length);
    // The byte budget.
    assert(secretsInFile(".env", a.data, null, maxSeedValues, 40).length <= 3);
}

unittest // review round 2: SeedWatch keeps maxSeedValues across all the files
{
    import std.file : remove, tempDir, write;
    import std.format : format;
    import std.path : buildPath;
    string[] ps;
    foreach (f; 0 .. 3)
    {
        Appender!string a;
        foreach (i; 0 .. maxSeedValues) a ~= format("TOKEN_%s=Zq8%04d%05dXyZ\n", i, f, i);
        auto p = buildPath(tempDir, format("nano-coder-secretseed-cap-%s.env", f));
        write(p, a.data);
        ps ~= p;
    }
    scope (exit) foreach (p; ps) remove(p);
    SeedWatch w;
    w.paths = ps;
    w.refresh();
    size_t n;
    foreach (vs; w.found) n += vs.length;
    assert(n <= maxSeedValues, format("%s", n));
}
