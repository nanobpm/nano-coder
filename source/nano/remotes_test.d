/// Tests of the SSH bridge (issue #663) against ends that misbehave. The
/// whole of it, with real sessions, is in `scripts/test-peer-bridge.py`.
module nano.remotes_test;
@safe:

version (unittest):

import core.time : msecs, seconds;
import std.algorithm : canFind, endsWith, startsWith;
import std.array : replicate;
import std.conv : to;
import std.file : exists, mkdirRecurse, readText, rmdirRecurse;
import std.json;
import std.path : buildPath;
import std.process : Pipe, pipe, thisProcessID;

import nano.clock : monoNow, since, sleepFor;
import nano.peers : PeerMessage, Status, ensureDir;
import nano.remote_proto : Remote, maxLineBytes;
import nano.remotes;
import nano.safeio : Shared, spawn;

private int bridge(Site site, string from, int inFd, int outFd, Shared!bool stop, Beat beat)
    => runBridge(site, from, inFd, outFd, stop, beat);

private Site siteAt(string root, immutable(Remote)[] remotes = null)
{
    mkdirRecurse(buildPath(root, "sessions"));
    return Site(buildPath(root, "peers"), buildPath(root, "sessions"), "here", "nano-coder test", remotes);
}

// Not in `tempDir`: a macOS one leaves no room for a socket path (at most 104
// bytes), so no link could listen.
private string scratch(string name) => buildPath("/tmp", "nrt-" ~ name ~ "-" ~ thisProcessID.to!string);

/// A raw caller of `runBridge`.
private struct Caller
{
    Pipe up, down;
    Shared!bool stop;
    imported!"nano.safeio".Join!int thread;

    static Caller dial(Site site, string from = null, Beat beat = Beat.init)
    {
        Caller c;
        c.up = pipe();
        c.down = pipe();
        c.stop = Shared!bool.make(false);
        c.thread = spawn(&bridge, site, from, c.up.readEnd.fileno, c.down.writeEnd.fileno, c.stop, beat);
        return c;
    }

    void say(string line) { up.writeEnd.writeln(line); up.writeEnd.flush(); }
    JSONValue hear() => parseJSON(down.readEnd.readln);

    void hangUp()
    {
        up.writeEnd.close();
        thread.join();
    }
}

private enum key1 = "ab12".replicate(16), key2 = "cd34".replicate(16);
private enum hello = `{"nano":"bridge","v":2,"name":"there","version":"x","key":"` ~ key1 ~ `"}`;

unittest // a caller may list and send, nothing else, and never as a configured machine it isn't
{
    auto root = scratch("ops");
    scope (exit) rmdirRecurse(root);
    auto site = siteAt(root, [Remote("there", "there", true)]);
    auto c = Caller.dial(site);
    c.say(hello);
    const mine = c.hear;
    assert(mine["name"].str == "here" && "key" !in mine, "our secret is never shown to a caller");
    assert(c.hear["ready"].integer == 1);
    assert(linkState(site, "there-unverified").phase == "live" && !linkState(site, "there").phase.length);
    c.say("not json");
    c.say(`["not","an","object"]`);
    c.say(`{"op":"history_read","id":1,"to":"x"}`);
    auto r = c.hear;
    assert(r["re"].integer == 1 && r["status"].str == "refused");
    c.say(`{"op":"send","id":2,"to":"../../etc/passwd","params":{}}`);
    r = c.hear;
    assert(r["re"].integer == 2 && r["status"].str == "refused");
    c.say(`{"op":"send","id":3,"to":"sess-1"}`);
    assert(c.hear["status"].str == "refused");
    c.say(`{"op":"resolve","id":4,"to":"nobody"}`);
    assert(c.hear["status"].str == "not running");
    c.say(`{"op":"list","id":5}`);
    assert(c.hear["sessions"].arrayNoRef.length == 0);
    // Another machine can't take over the name while it is linked.
    auto d = Caller.dial(site);
    d.say(`{"nano":"bridge","v":2,"name":"there","version":"x","key":"` ~ key2 ~ `"}`);
    d.hear;
    assert(d.hear["fatal"].str.canFind("session_machine_name"));
    d.hangUp();
    c.hangUp();
    assert(linkState(site, "there-unverified").phase == "down");
}

unittest // an unknown caller never gets a configured name nor ours, whatever it claims
{
    auto root = scratch("names");
    scope (exit) rmdirRecurse(root);
    auto site = siteAt(root, [Remote("there", "there", true), Remote("there-unverified", "other", true), Remote("here", "x", true)]);
    auto c = Caller.dial(site);
    c.say(hello);
    c.hear;
    assert(c.hear["ready"].integer == 1);
    assert(linkState(site, "there-unverified-2").phase == "live");
    assert(!linkState(site, "there-unverified").phase.length && !linkState(site, "there").phase.length);
    c.hangUp();
    // Nor may the user's own config hand our name out.
    auto d = Caller.dial(site, "here");
    d.say(hello);
    d.hear;
    assert(d.hear["fatal"].str.canFind("session_machine_name"));
    d.hangUp();
}

unittest // a version mismatch names both sides; an endless line ends the link
{
    auto root = scratch("bad");
    scope (exit) rmdirRecurse(root);
    auto site = siteAt(root);
    auto c = Caller.dial(site);
    c.say(`{"nano":"bridge","v":99,"name":"there","version":"nano-coder 9.9.9"}`);
    const why = c.hear["fatal"].str;
    assert(why.canFind("nano-coder 9.9.9") && why.canFind("nano-coder test"), why);
    c.hangUp();

    auto d = Caller.dial(site, "there");
    d.say(hello);
    d.hear;
    d.hear;
    assert(linkState(site, "there").phase == "live", "the user said who calls");
    auto flood = new char[](maxLineBytes + 2);
    flood[] = 'x';
    d.up.writeEnd.rawWrite(flood);
    d.up.writeEnd.flush();
    d.thread.join();
    assert(linkState(site, "there").why.canFind("over-long"));
}

unittest // a claim that can't be written leaves the link up, and a newer link still replaces it
{
    import std.file : rmdir;
    auto root = scratch("claim");
    scope (exit) rmdirRecurse(root);
    auto site = siteAt(root);
    immutable claim = buildPath(site.peersDir, "remotes", "there.in");
    mkdirRecurse(claim); // no file can take its place, for root neither
    immutable beat = Beat(0.seconds, 45.seconds, 0.seconds); // pings and checks every time round
    // The check after the first ping is done before the second goes out.
    void staysUp(ref Caller c)
    {
        foreach (_; 0 .. 2)
        {
            c.say("{}"); // wakes it
            const j = c.hear;
            assert("ping" in j, j.toString);
        }
    }
    auto old = Caller.dial(site, "there", beat);
    old.say(hello);
    old.hear;
    assert(old.hear["ready"].integer == 1);
    staysUp(old);

    rmdir(claim);
    auto next = Caller.dial(site, "there", beat);
    next.say(hello);
    next.hear;
    for (;;)
    {
        const j = old.hear;
        if ("ping" in j) continue;
        assert(j["bye"].str.canFind("newer link"), j.toString);
        break;
    }
    old.hangUp();
    assert(next.hear["ready"].integer == 1);
    staysUp(next);
    next.hangUp();
}

private string shownFor(Site site)
{
    const l = listRemotes(site, "there", 20.seconds);
    return l[0].why.length ? l[0].problem : l[0].sessions.length.to!string ~ " sessions";
}

unittest // a machine that refuses to list its sessions is shown with its reason, not as having none
{
    auto root = scratch("refused");
    scope (exit) rmdirRecurse(root);
    auto site = siteAt(root);
    auto c = Caller.dial(site, "there");
    c.say(hello);
    c.hear;
    c.hear;
    string shown(string answer)
    {
        auto asking = spawn(&shownFor, site);
        const req = c.hear;
        assert(req["op"].str == "list");
        c.say(`{"re":` ~ req["id"].integer.to!string ~ `,` ~ answer ~ `}`);
        return asking.join();
    }
    auto busy = shown(`"status":"refused","note":"the target machine is busy; try again"`);
    assert(busy == "there: linked, but didn't list its sessions (the target machine is busy; try again)", busy);
    auto empty = shown(`"sessions":[]`);
    assert(empty == "0 sessions", empty);
    c.hangUp();
}

unittest // a link shown as live takes requests: its socket is there first
{
    import std.algorithm : any;
    import std.file : SpanMode, dirEntries;
    auto root = scratch("live");
    scope (exit) rmdirRecurse(root);
    auto site = siteAt(root);
    foreach (_; 0 .. 40)
    {
        auto c = Caller.dial(site, "there");
        c.say(hello);
        for (auto start = monoNow; linkState(site, "there").phase != "live"; ) assert(since(start) < 10.seconds);
        assert(dirEntries(buildPath(root, "peers", "remotes"), SpanMode.shallow).any!(e => e.name.endsWith(".s")));
        c.hangUp();
    }
}

unittest // a link that goes silent is dropped and redialled; a lost answer is never resent
{
    auto root = scratch("dead");
    scope (exit) rmdirRecurse(root);
    auto site = siteAt(root, [Remote("there", "there", true)]);
    mkdirRecurse(root);
    immutable dials = buildPath(root, "dials");
    immutable script = `echo x >> "$0"; echo banner; echo '{"nano":"bridge","v":2,"name":"there","version":"x"}';`
        ~ ` echo '{"ready":1}'; exec sleep 20`;
    auto links = Remotes.start(site, ["sh", "-c", script, dials].idup, Beat(50.msecs, 200.msecs));
    void await(scope bool delegate() @safe done)
    {
        for (auto start = monoNow; !done(); sleepFor(5.msecs)) assert(since(start) < 10.seconds, "timed out");
    }
    string note;
    bool uncertain;
    // A link lives 200 ms here, so on a busy host a send can miss one: it
    // then says that nothing was sent, and the next link gets another.
    await(() {
        await(() => linkState(site, "there").phase == "live");
        assert(sendRemote(site, "sess-1", "there", PeerMessage.init, note, uncertain) == Status.unreachable, note);
        return uncertain;
    });
    assert(note.canFind("may or may not have arrived"), note);
    await(() => dials.readText.length >= 4);
    immutable start = monoNow;
    links.close();
    assert(since(start) < 5.seconds);
}

unittest // a machine name, which a model may choose, never reaches a file outside the registry
{
    import std.file : write;
    auto root = scratch("escape");
    scope (exit) rmdirRecurse(root);
    auto site = siteAt(root);
    assert(ensureDir(site.peersDir) && ensureDir(buildPath(site.peersDir, "remotes")));
    write(buildPath(root, "other.state"), `{"phase":"down","why":"LEAKED"}`);
    foreach (name; ["../../other", buildPath(root, "other"), "../remotes/../../other"])
    {
        assert(linkState(site, name) == LinkState.init, name);
        const l = listRemotes(site, name);
        assert(l.length == 1 && l[0].why.canFind("no machine"), l[0].why);
        Status status;
        string why;
        assert(resolveRemote(site, "x", name, status, why).isNone && !why.canFind("LEAKED"), why);
    }
}

unittest // a FIFO or link planted as any of a link's files is never waited on nor followed
{
    import std.file : remove, symlink, write;
    import std.process : execute;
    auto root = scratch("planted");
    scope (exit) rmdirRecurse(root);
    auto real_ = siteAt(root, [Remote("there", "there", true)]);
    immutable dir = buildPath(real_.peersDir, "remotes"), outside = buildPath(root, "outside");
    assert(ensureDir(real_.peersDir) && ensureDir(dir));
    symlink(real_.peersDir, buildPath(root, "alias"));
    // The registry itself may be reached through the user's own symlink.
    auto viaLink = real_;
    viaLink.peersDir = buildPath(root, "alias");
    void plant(string ext, bool fifo)
    {
        immutable path = buildPath(dir, "there" ~ ext);
        if (path.exists || path.isLink) remove(path);
        if (fifo) assert(execute(["mkfifo", path]).status == 0);
        else symlink(outside, path);
    }
    write(outside, `{"phase":"live","why":"PLANTED"}`);
    foreach (fifo; [true, false])
        foreach (site; [real_, viaLink])
        {
            foreach (ext; [".state", ".peer", ".key", ".in", ".lock"]) plant(ext, fifo);
            assert(linkState(site, "there") == LinkState.init);
            assert(!listRemotes(site, "there")[0].sessions.length);
            // Not known by its key, so whether we are dialling it is looked up.
            auto c = Caller.dial(site);
            c.say(hello);
            assert(c.hear["peer"].str.length == 64, "a planted key is replaced");
            assert(c.hear["ready"].integer == 1);
            c.hangUp();
            // As the machine itself: its state and claim are replaced.
            auto d = Caller.dial(site, "there");
            d.say(hello);
            d.hear;
            assert(d.hear["ready"].integer == 1);
            assert(linkState(site, "there").phase == "live");
            d.hangUp();
            assert(readText(outside).canFind("PLANTED"), "what a link names is untouched");
        }
    // Nor is a link made to dial through a planted lock file.
    remove(outside);
    foreach (ext; [".lock", ".bind"])
    {
        plant(ext, false);
        auto links = Remotes.start(real_, ["true"].idup);
        sleepFor(20.msecs);
        links.close();
        assert(!outside.exists, "no lock file is made where a link points");
        remove(buildPath(dir, "there" ~ ext));
    }
    // A directory of links elsewhere is refused as a whole.
    rmdirRecurse(dir);
    immutable elsewhere = buildPath(root, "elsewhere");
    mkdirRecurse(elsewhere);
    symlink(elsewhere, dir);
    auto links = Remotes.start(real_, ["true"].idup);
    scope (exit) links.close();
    string told;
    assert(links.notices.tryTake(told) && told.canFind("private directory"), told);
}

unittest // a `remotes` directory swapped for a link while a link is up redirects no write, and no key
{
    import std.array : array;
    import std.file : dirEntries, remove, rename, SpanMode, symlink, write;
    auto root = scratch("swapped");
    scope (exit) rmdirRecurse(root);
    auto site = siteAt(root, [Remote("there", "there", true)]);
    immutable dir = buildPath(site.peersDir, "remotes"), kept = buildPath(root, "kept"), elsewhere = buildPath(root, "elsewhere");
    assert(ensureDir(elsewhere)); // private and ours, as a directory worth attacking is
    string[] names;
    auto c = Caller.dial(site, "there");
    c.say(hello);
    c.hear;
    assert(c.hear["ready"].integer == 1);
    foreach (e; dirEntries(dir, SpanMode.shallow)) names ~= e.name[dir.length + 1 .. $];
    assert(names.canFind("there.state") && names.canFind!(n => n.endsWith(".s")), names.to!string);
    foreach (n; names) write(buildPath(elsewhere, n), "PRECIOUS");
    rename(dir, kept);
    symlink(elsewhere, dir);
    // Ending, it records its state and removes its socket.
    c.hangUp();
    void untouched()
    {
        assert(dirEntries(elsewhere, SpanMode.shallow).array.length == names.length);
        foreach (n; names) assert(readText(buildPath(elsewhere, n)) == "PRECIOUS", n);
    }
    untouched();
    // Nor does a session that was already dialling write there.
    remove(dir);
    rename(kept, dir);
    auto links = Remotes.start(site, ["false"].idup);
    rename(dir, kept);
    symlink(elsewhere, dir);
    sleepFor(50.msecs);
    links.close();
    untouched();
}

unittest // no key is made without the lock that keeps two processes from each making one
{
    import std.file : write;
    auto root = scratch("nolock");
    scope (exit) rmdirRecurse(root);
    auto site = siteAt(root, [Remote("there", "there", true)]);
    immutable dir = buildPath(site.peersDir, "remotes"), guard = buildPath(dir, "keys.guard");
    assert(ensureDir(site.peersDir) && ensureDir(dir));
    mkdirRecurse(guard); // can't be locked, for root either
    auto c = Caller.dial(site, "there");
    c.say(hello);
    immutable why = c.hear["fatal"].str;
    assert(why.canFind("can't lock"), why);
    c.hangUp();
    auto links = Remotes.start(site, ["cat"].idup);
    string told;
    for (auto start = monoNow; !links.notices.tryTake(told) && since(start) < 5.seconds; ) sleepFor(5.msecs);
    links.close();
    assert(told.canFind("can't lock"), told);
    assert(!exists(buildPath(dir, "there.key")));
    // A key that exists needs no lock.
    write(buildPath(dir, "there.key"), key1);
    auto d = Caller.dial(site, "there");
    d.say(hello);
    assert(d.hear["peer"].str.length == 64);
    d.hangUp();
}

private bool isLink(string path)
{
    import std.file : FileException, isSymlink;
    try return path.isSymlink;
    catch (FileException) return false; // nothing there
}

unittest // a failure to connect is told once, with its cause, and holds nothing up
{
    auto root = scratch("fail");
    scope (exit) rmdirRecurse(root);
    auto site = siteAt(root, [Remote("there", "there", true)]);
    mkdirRecurse(root);
    auto links = Remotes.start(site, ["sh", "-c", "echo 'Host key verification failed.' >&2; exit 255"].idup);
    string told;
    for (auto start = monoNow; !links.notices.tryTake(told); sleepFor(5.msecs)) assert(since(start) < 10.seconds);
    assert(told.startsWith("there is unreachable: ") && told.canFind("Host key verification failed"), told);
    immutable start = monoNow;
    const l = listRemotes(site);
    assert(l.length == 1 && l[0].why.canFind("Host key"), l[0].why);
    assert(since(start) < 1.seconds);
    links.close();
    assert(!links.notices.tryTake(told));
}

unittest // what the link command started is gone with it, also when the command ends by itself
{
    import nano.safeio : killPid, processExists, processIsZombie;
    import std.array : split;
    auto root = scratch("orphan");
    scope (exit) rmdirRecurse(root);
    auto site = siteAt(root, [Remote("there", "there", true)]);
    immutable pids = buildPath(root, "pids");
    // Off the pipes, like a ProxyCommand's helper: a closed stdin won't end it.
    immutable script = `sleep 60 </dev/null >/dev/null 2>&1 & echo $! >> "$0"; exit 7`;
    auto links = Remotes.start(site, ["sh", "-c", script, pids].idup);
    scope (exit) links.close();
    string told;
    for (auto start = monoNow; !links.notices.tryTake(told); sleepFor(5.msecs)) assert(since(start) < 10.seconds);
    assert(told.canFind("status 7"), "its own exit status is still told: " ~ told);
    immutable child = pids.readText.split[0].to!int;
    scope (failure) killPid(child, 9);
    // Killed by now, but its new parent may take a moment to reap it.
    for (auto start = monoNow; processExists(child) && !processIsZombie(child); sleepFor(5.msecs))
        assert(since(start) < 5.seconds, "the child outlived the link");
}

unittest // an answer reaches its asker also on the number of a closed descriptor that had a shadow
{
    import nano.safeio : closeFd, dupFd, pipeFds, prepareBoundedWrites;
    auto root = scratch("shadow");
    scope (exit) rmdirRecurse(root);
    auto site = siteAt(root);
    auto c = Caller.dial(site, "there");
    c.say(hello);
    c.hear;
    c.hear;
    // As `prepareBoundedWrites` callers may: registered, then closed. The asker
    // gets the first number freed, its connection's other end one of the rest.
    int[2] old;
    assert(pipeFds(old) == 0);
    scope (exit) closeFd(old[0]); // still open: a write to the shadow would succeed
    int[2] shadowed = [dupFd(old[1]), dupFd(old[1])];
    foreach (fd; shadowed) prepareBoundedWrites(fd);
    foreach (fd; [old[1], shadowed[0], shadowed[1]]) closeFd(fd);
    auto asking = spawn(&shownFor, site);
    const req = c.hear;
    c.say(`{"re":` ~ req["id"].integer.to!string ~ `,"sessions":[]}`);
    immutable got = asking.join();
    assert(got == "0 sessions", got);
    c.hangUp();
}

unittest // a machine that goes by another name than its entry is refused, with the name to use
{
    auto root = scratch("alias");
    scope (exit) rmdirRecurse(root);
    auto site = siteAt(root, [Remote("build", "there", true)]);
    immutable script = `echo '{"nano":"bridge","v":2,"name":"there","version":"x"}'; echo '{"ready":1}'; exec sleep 20`;
    auto links = Remotes.start(site, ["sh", "-c", script].idup);
    scope (exit) links.close();
    string told;
    for (auto start = monoNow; !links.notices.tryTake(told); sleepFor(5.msecs))
    {
        assert(linkState(site, "build").phase != "live", "linked under the wrong name");
        assert(since(start) < 10.seconds);
    }
    assert(told.startsWith("build is unreachable: ") && told.canFind(`it is called "there"`), told);
}
