/// Messages kept for a linked machine that can't be reached now (issue
/// #664), and what a receiving machine remembers so none runs twice.
///
/// Files, beside the link's own in `<peers>/remotes/` (see `nano.remotes`),
/// each replaced as a whole under a lock, so every session of this machine
/// and the process that serves a link can use them:
///
///   - `<name>.queue`: the messages waiting for machine `<name>`, oldest
///     first, and what became of those that will not arrive, until their
///     senders were told. There is none when both are empty.
///   - `<name>.qlock`: held while `<name>.queue` changes.
///   - `seen.ids`, `seen.guard`: the ids of the messages that sessions here
///     took from other machines, and its lock.
///   - `undelivered.log`: the outcomes whose sender was gone.
///
/// A message is written here before its sender is told so, and leaves only
/// when the other machine has answered for it, it expired or the user threw
/// it away. A lost answer makes it be sent again under the same id, which the
/// receiving machine recognizes: `remember` is called by the receiving
/// session itself, just before it takes a message.
module nano.outbox;
@safe:

import std.algorithm : any, canFind, map, sum;
import std.format : format;
import std.json;

import nano.handle : invalidHandle, plausibleId;
import nano.option : Option, none, some;
import nano.peers : PeerMessage, Status, ensureDir, parseMessage, paramsOf, readOwnSmall, replaceOwnSmall;
import nano.result : unwrap;
import nano.safeio : ExclusiveLock, jsonText, lockExclusive;

/// Most messages, and most bytes of them as stored, waiting for one machine.
/// All of them fit in one line of the link (`remote_proto.maxLineBytes`).
enum size_t maxWaiting = 100, maxWaitingBytes = 256 * 1024;
/// How long a batch counts as being delivered: over the link's own limit for
/// an answer. Meanwhile its messages neither expire nor can be discarded.
enum long leaseSeconds = 170;
/// How long an outcome waits for a sender that accepts no messages.
enum long graceSeconds = 60;
/// How much longer than a message may wait the receiver remembers it.
enum long keepMargin = 3600;
/// Most ids remembered, and most outcomes kept per machine.
private enum size_t maxSeen = 20_000, maxOutcomes = 200;
/// Most bytes read of a file here, and kept in the log.
private enum size_t maxFile = 2 * 1024 * 1024, maxLog = 256 * 1024;

/// A message waiting for a machine.
struct Waiting
{
    string to; /// the session, as addressed: resolved there on arrival
    PeerMessage pm;
    long sentAt, expiresAt; /// Unix times
    long leasedUntil; /// being delivered until then (0: not)
    string why; /// what came of the last try
}

/// A message that will not arrive, for its sender to hear of.
struct Undelivered
{
    string sender; /// its session id
    string to; /// `perf@build-server`
    string note; /// what happened
    string preview; /// how the message began
    string thread; /// the message's, so the loop guard holds in the turn that hears of it
    uint hop; /// ditto
    long sentAt, at; /// Unix times: when it was sent, and when this was found
}

/// What the other machine said about one message of a batch.
struct Delivery
{
    Status status;
    string note;
    bool retry; /// it was not taken, but may be later: keep it
}

/// The current Unix time.
private long now()
{
    import nano.clock : stdTimeNow;
    import std.datetime.systime : stdTimeToUnixTime;
    return stdTimeToUnixTime!long(stdTimeNow);
}

/// Unix time `t` as local date and time, to the minute.
string timeText(long t)
{
    import std.datetime.systime : SysTime;
    const s = SysTime.fromUnixTime(t);
    return format("%04d-%02d-%02d %02d:%02d", s.year, int(s.month), s.day, s.hour, s.minute);
}

/// What a message written `age` seconds ago has in its label; null for one
/// that was not delayed.
string lateText(long age)
{
    return age < 60 ? null : format("sent %s, %s ago", timeText(now - age), spanText(age));
}

/// `seconds` in the largest unit that fits.
string spanText(long seconds) pure
{
    immutable n = seconds >= 2 * 86_400 ? seconds / 86_400 : seconds >= 3600 ? seconds / 3600 : seconds / 60;
    immutable unit = seconds >= 2 * 86_400 ? "day" : seconds >= 3600 ? "hour" : "minute";
    return format("%s %s%s", n, unit, n == 1 ? "" : "s");
}

/// The `remotes` directory of registry `peersDir`, with the registry's own
/// path resolved, as the calls that follow no link need: the user may reach
/// the registry through one, but what is planted inside it is distrusted.
string remotesDir(string peersDir)
{
    import nano.safeio : realPath;
    import std.path : buildPath;
    immutable real_ = realPath(peersDir);
    return buildPath(real_.length ? real_ : peersDir, "remotes");
}

/// Create the `remotes` directory; false when it can't be private.
bool prepareRemotes(string peersDir)
{
    import nano.safeio : makeLogDirNoFollow;
    import std.file : FileException;
    try return ensureDir(peersDir) && makeLogDirNoFollow(remotesDir(peersDir)) == 0;
    catch (FileException) return false; // the caller reports it
}

private string fileIn(string peersDir, string name)
{
    import std.path : buildPath;
    return buildPath(remotesDir(peersDir), name);
}

// ---------------------------------------------------------------------------
// One machine's queue file.
// ---------------------------------------------------------------------------

private struct Book
{
    Waiting[] waiting;
    Undelivered[] outcomes;
}

private JSONValue toJson(const Waiting w)
{
    return JSONValue(["to": JSONValue(w.to), "sent": JSONValue(w.sentAt), "expires": JSONValue(w.expiresAt),
        "leased": JSONValue(w.leasedUntil), "why": JSONValue(w.why), "params": paramsOf(w.pm)]);
}

private size_t sizeOf(const Waiting w) => w.toJson.jsonText.length;

private JSONValue toJson(const Undelivered u)
{
    return JSONValue(["sender": JSONValue(u.sender), "to": JSONValue(u.to), "note": JSONValue(u.note),
        "preview": JSONValue(u.preview), "thread": JSONValue(u.thread), "hop": JSONValue(long(u.hop)),
        "sent": JSONValue(u.sentAt), "at": JSONValue(u.at)]);
}

/// The queue in `text`; what isn't one (a file someone planted) is empty.
private Book parseBook(string text)
{
    import nano.remote_proto : intField, textField;
    import std.conv : to;
    Book b;
    if (!text.length) return b;
    JSONValue v;
    try v = parseJSON(text, 16);
    catch (JSONException) return b; // not ours: nothing is waiting
    if (v.type != JSONType.object) return b;
    const(JSONValue)[] list(string key)
    {
        if (auto a = key in v.objectNoRef)
            if (a.type == JSONType.array) return a.arrayNoRef;
        return null;
    }
    foreach (e; list("waiting"))
    {
        if (e.type != JSONType.object) continue;
        auto params = "params" in e.objectNoRef;
        if (params is null) continue;
        auto pm = parseMessage(*params);
        if (pm.isErr) continue;
        b.waiting ~= Waiting(textField(e, "to"), pm.unwrap("checked isErr"), intField(e, "sent", 0), intField(e, "expires", 0),
            intField(e, "leased", 0), textField(e, "why"));
    }
    foreach (e; list("outcomes"))
    {
        immutable hop = intField(e, "hop", 1);
        b.outcomes ~= Undelivered(textField(e, "sender"), textField(e, "to"), textField(e, "note"), textField(e, "preview"),
            textField(e, "thread"), hop > 0 && hop <= uint.max ? hop.to!uint : 1, intField(e, "sent", 0), intField(e, "at", 0));
    }
    return b;
}

private string queueFile(string peersDir, string machine) => fileIn(peersDir, machine ~ ".queue");

private Book load(string peersDir, string machine) => parseBook(readOwnSmall(queueFile(peersDir, machine), maxFile));

/// A machine's queue, locked for a change.
private struct Queue
{
    private ExclusiveLock lock;
    private string peersDir, machine;
    Book book;

    static Queue open(string peersDir, string machine)
    {
        auto q = Queue(lockExclusive(fileIn(peersDir, machine ~ ".qlock"), true, true), peersDir, machine);
        if (q.held) q.book = load(peersDir, machine);
        return q;
    }

    bool held() const => lock.held;

    /// Write it back; false, with the file as it was, when that failed.
    bool save()
    {
        import core.stdc.errno : ENOENT, errno;
        import nano.safeio : unlinkLogNoFollow;
        import std.array : array;
        immutable path = queueFile(peersDir, machine);
        if (!book.waiting.length && !book.outcomes.length) return unlinkLogNoFollow(path) == 0 || errno == ENOENT;
        return replaceOwnSmall(path, JSONValue(["waiting": JSONValue(book.waiting.map!(w => w.toJson).array),
            "outcomes": JSONValue(book.outcomes.map!(u => u.toJson).array)]).jsonText);
    }

    /// Take `w` for lost, with `note` for its sender.
    private void giveUp(const Waiting w, string note)
    {
        import nano.queue : preview;
        book.outcomes ~= Undelivered(w.pm.senderId, w.to ~ "@" ~ machine, note, preview(w.pm.text, 80),
            w.pm.thread, w.pm.hop, w.sentAt, now);
    }

    /// Move every message whose time is up to the outcomes.
    private void expire()
    {
        Waiting[] left;
        foreach (w; book.waiting)
            if (!expired(w, now)) left ~= w;
            else giveUp(w, format("it expired after waiting %s for the machine%s", spanText(w.expiresAt - w.sentAt),
                w.why.length ? " (last try: " ~ w.why ~ ")" : ""));
        book.waiting = left;
    }
}

private bool expired(const Waiting w, long at) pure nothrow @nogc => at >= w.expiresAt && at >= w.leasedUntil;

/// The machines that have a queue file.
string[] queuedMachines(string peersDir)
{
    import std.algorithm : sort;
    import std.file : FileException, SpanMode, dirEntries, exists;
    import std.path : baseName, stripExtension;
    string[] names;
    immutable dir = remotesDir(peersDir);
    try
        if (dir.exists)
            foreach (e; dirEntries(dir, "*.queue", SpanMode.shallow))
            {
                immutable name = e.name.baseName.stripExtension;
                if (invalidHandle(name) is null) names ~= name;
            }
    catch (FileException) {} // an unreadable directory has no queue we could use
    names.sort();
    return names;
}

/// How many messages wait for `machine`.
size_t waitingFor(string peersDir, string machine)
{
    if (invalidHandle(machine) !is null) return 0;
    return load(peersDir, machine).waiting.length;
}

/// A line per machine that messages wait for, for `/messages`.
string[] waitingLines(string peersDir)
{
    string[] r;
    foreach (machine; queuedMachines(peersDir))
    {
        const ws = load(peersDir, machine).waiting;
        if (!ws.length) continue;
        r ~= format("%s: %s message%s waiting, sent since %s, kept until %s (/messages discard %s)", machine, ws.length,
            ws.length == 1 ? "" : "s", timeText(ws[0].sentAt), timeText(ws[$ - 1].expiresAt), machine);
    }
    return r;
}

/// Keep `pm` for session `to` of `machine` for `lifetime` seconds, behind
/// what is already waiting; null once it is on disk, else why it is refused.
/// `why` is what stopped a delivery now.
string enqueue(string peersDir, string machine, string to, PeerMessage pm, long lifetime, string why, out long expiresAt)
{
    import nano.peers : maxMessageBytes;
    if (invalidHandle(machine) !is null) return "not a machine name";
    if (!prepareRemotes(peersDir)) return "can't create the private directory " ~ remotesDir(peersDir);
    auto q = Queue.open(peersDir, machine);
    if (!q.held) return "can't lock the queue for " ~ machine;
    q.expire(); // makes room
    immutable sent = now;
    auto w = Waiting(to, pm, sent, sent + lifetime, 0, why);
    immutable size = sizeOf(w), used = q.book.waiting.map!sizeOf.sum(size_t(0));
    // Room for what the link adds to it (its age).
    if (size + 256 > maxMessageBytes) return "message too long";
    if (q.book.waiting.length >= maxWaiting)
        return format("the queue for %s is full (%s messages, the most it holds)", machine, maxWaiting);
    if (used + size > maxWaitingBytes)
        return format("the queue for %s is full (%s of %s bytes used, this message needs %s)", machine, used, maxWaitingBytes, size);
    q.book.waiting ~= w;
    if (!q.save()) return "can't write the queue for " ~ machine;
    expiresAt = w.expiresAt;
    return null;
}

/// Everything that waits for `machine`, oldest first, marked as being
/// delivered. Only whoever holds the machine's link may call this: a batch
/// still marked is one whose link is gone.
Waiting[] lease(string peersDir, string machine)
{
    import std.file : exists;
    if (!queueFile(peersDir, machine).exists) return null;
    auto q = Queue.open(peersDir, machine);
    if (!q.held) return null;
    foreach (ref w; q.book.waiting) w.leasedUntil = 0;
    q.expire();
    foreach (ref w; q.book.waiting) w.leasedUntil = now + leaseSeconds;
    return q.save() ? q.book.waiting : null;
}

/// Record what became of the leased `batch`: `results[i]` for `batch[i]`,
/// and `lost` for those without one. What the other machine took is done
/// with; what it refused for good is an outcome; the rest waits on.
void settle(string peersDir, string machine, const Waiting[] batch, const Delivery[] results, Delivery lost)
{
    auto q = Queue.open(peersDir, machine);
    // Unrecorded, it is sent again and recognized there.
    if (!q.held) return;
    Waiting[] left;
    foreach (w; q.book.waiting)
    {
        size_t at = batch.length;
        foreach (i, ref b; batch) if (b.pm.messageId == w.pm.messageId) at = i;
        if (at == batch.length) { left ~= w; continue; } // came in since
        const d = at < results.length ? results[at] : lost;
        if (d.retry)
        {
            w.leasedUntil = 0;
            w.why = d.note;
            left ~= w;
        }
        else final switch (d.status)
        {
            case Status.delivered, Status.queued, Status.awaiting: break;
            case Status.refused, Status.notRunning, Status.unreachable:
                immutable string status = d.status;
                q.giveUp(w, status ~ (d.note.length ? ": " ~ d.note : ""));
        }
    }
    q.book.waiting = left;
    q.save();
}

/// Throw away what waits for `machine`, for its user; how many. Their
/// senders hear of it. `kept` are those being delivered right now.
size_t discard(string peersDir, string machine, out size_t kept)
{
    if (!waitingFor(peersDir, machine)) return 0;
    auto q = Queue.open(peersDir, machine);
    if (!q.held) return 0;
    size_t n;
    Waiting[] left;
    foreach (w; q.book.waiting)
        if (w.leasedUntil > now) left ~= w;
        else { n++; q.giveUp(w, "this machine's user discarded it"); }
    q.book.waiting = left;
    kept = left.length;
    return q.save() ? n : 0;
}

/// A session's regular round: expire what is due in every queue, and log the
/// outcomes whose sender has stopped `accepting` messages. Whether there are
/// outcomes for the session `self` itself, for `takeOutcomes`.
bool tend(string peersDir, string self, scope bool delegate(string id) @safe accepting)
{
    bool mine;
    foreach (machine; queuedMachines(peersDir))
    {
        auto b = load(peersDir, machine);
        bool orphan(const Undelivered u) =>
            u.sender != self && now - u.at >= graceSeconds && !(plausibleId(u.sender) && accepting(u.sender));
        // Mostly nothing is due, and then nothing is locked or written.
        if (b.waiting.any!(w => expired(w, now)) || b.outcomes.length > maxOutcomes || b.outcomes.any!orphan)
        {
            auto q = Queue.open(peersDir, machine);
            if (!q.held) continue;
            q.expire();
            Undelivered[] keep, drop;
            foreach (i, u; q.book.outcomes)
                if (orphan(u) || q.book.outcomes.length - i > maxOutcomes) drop ~= u;
                else keep ~= u;
            // One that can't be logged stays, for the next round.
            if (!drop.length || logOutcomes(peersDir, drop)) q.book.outcomes = keep;
            q.save();
            b = q.book;
        }
        if (b.outcomes.any!(u => u.sender == self)) mine = true;
    }
    return mine;
}

/// The outcomes for session `self`, which hears of them now: they are gone
/// from the queues.
Undelivered[] takeOutcomes(string peersDir, string self)
{
    Undelivered[] r;
    foreach (machine; queuedMachines(peersDir))
    {
        if (!load(peersDir, machine).outcomes.any!(u => u.sender == self)) continue;
        auto q = Queue.open(peersDir, machine);
        if (!q.held) continue;
        Undelivered[] mine, others;
        foreach (u; q.book.outcomes) (u.sender == self ? mine : others) ~= u;
        q.book.outcomes = others;
        if (q.save()) r ~= mine;
    }
    return r;
}

/// What a session is told about its `lost` messages.
string outcomeText(const Undelivered[] lost)
{
    string s = lost.length == 1 ? "[undelivered] A message you sent to another machine did not arrive."
        : format("[undelivered] %s messages you sent to other machines did not arrive.", lost.length);
    s ~= " No reply will come. Send again only if it still matters.";
    foreach (u; lost)
        s ~= format("\n- to %s, sent %s: %s. It began: \"%s\"", u.to, timeText(u.sentAt), u.note, u.preview);
    return s;
}

/// Append `lost` to `undelivered.log`, dropping its oldest lines over
/// `maxLog` bytes; whether that worked.
private bool logOutcomes(string peersDir, const Undelivered[] lost)
{
    import std.string : indexOf;
    immutable path = fileIn(peersDir, "undelivered.log");
    auto guard = lockExclusive(fileIn(peersDir, "undelivered.guard"), true, true);
    if (!guard.held) return false;
    string text = readOwnSmall(path, maxFile);
    foreach (u; lost)
        text ~= format("%s session %s to %s, sent %s: %s. It began: \"%s\"\n", timeText(u.at), u.sender, u.to,
            timeText(u.sentAt), u.note, u.preview);
    if (text.length > maxLog)
    {
        text = text[$ - maxLog .. $];
        text = text[text.indexOf('\n') + 1 .. $];
    }
    return replaceOwnSmall(path, text);
}

// ---------------------------------------------------------------------------
// The receiving machine's memory.
// ---------------------------------------------------------------------------

/// A message's entry in the memory: its id, which its sender drew at random,
/// at a fixed length whatever it sent. Not with the sender's name: that
/// changes once this machine knows the caller.
private string keyOf(const PeerMessage pm)
{
    import std.digest : LetterCase, toHexString;
    import std.digest.sha : sha256Of;
    return toHexString!(LetterCase.lower)(sha256Of(pm.messageId))[0 .. 32].idup;
}

/// The ids still remembered, each with the time to forget it.
private long[string] loadSeen(string peersDir)
{
    import std.conv : ConvException, to;
    import std.string : lineSplitter;
    long[string] r;
    foreach (line; readOwnSmall(fileIn(peersDir, "seen.ids"), maxFile).lineSplitter)
    {
        if (line.length < 34) continue;
        long until;
        try until = line[33 .. $].to!long;
        catch (ConvException) continue; // not a line of ours
        if (until > now) r[line[0 .. 32]] = until;
    }
    return r;
}

/// Which of `ms` a session here has already taken.
bool[] seen(string peersDir, const PeerMessage[] ms)
{
    import std.array : array;
    auto known = loadSeen(peersDir);
    return ms.map!(m => m.keep > 0 && (keyOf(m) in known) !is null).array;
}

/// Which of `ms` are new, remembering those for as long as their sender may
/// send them again. A message sent only once (`keep` 0) is always new. None
/// when that can't be recorded: then none of them may be taken.
Option!(bool[]) remember(string peersDir, const PeerMessage[] ms)
{
    import std.array : appender;
    auto fresh = new bool[ms.length];
    fresh[] = true;
    if (!ms.any!(m => m.keep > 0)) return some(fresh);
    if (!prepareRemotes(peersDir)) return Option!(bool[])(none);
    auto guard = lockExclusive(fileIn(peersDir, "seen.guard"), true, true);
    if (!guard.held) return Option!(bool[])(none);
    auto known = loadSeen(peersDir);
    foreach (i, m; ms)
    {
        if (m.keep <= 0) continue;
        immutable key = keyOf(m);
        if (key in known) { fresh[i] = false; continue; }
        known[key] = now + m.keep;
    }
    // Forgetting one early could run a message twice.
    if (known.length > maxSeen) return Option!(bool[])(none);
    auto text = appender!string;
    foreach (key, until; known) text ~= format("%s %s\n", key, until);
    return replaceOwnSmall(fileIn(peersDir, "seen.ids"), text.data) ? some(fresh) : Option!(bool[])(none);
}

// ---------------------------------------------------------------------------

version (unittest):

import core.time : hours, minutes, seconds;
import nano.clock : FakeClock;

private enum long day = 86_400;

private string scratch(string name)
{
    import std.file : exists, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : thisProcessID;
    auto dir = buildPath(tempDir, format("nd-outbox-%s-%s", name, thisProcessID));
    if (dir.exists) rmdirRecurse(dir);
    return dir;
}

private void remove(string dir)
{
    import std.file : exists, rmdirRecurse;
    if (dir.exists) rmdirRecurse(dir);
}

private FakeClock clockAt()
{
    import std.datetime.date : DateTime;
    import std.datetime.systime : SysTime;
    return FakeClock.install(SysTime(DateTime(2026, 12, 28, 9, 0)));
}

private PeerMessage message(string sender, string id, string text = "hi")
{
    auto pm = PeerMessage(sender, "title", text, id);
    pm.hop = 2;
    pm.thread = "th";
    return pm;
}

private string put(string dir, string id, string text = "hi", string sender = "sess-a", long lifetime = day)
{
    long expires;
    return enqueue(dir, "there", "perf", message(sender, id, text), lifetime, "offline", expires);
}

private string[] ids(const Waiting[] ws)
{
    import std.array : array;
    return ws.map!(w => w.pm.messageId.idup).array;
}

unittest // what waits is on disk, private, in order, and as it was sent
{
    import std.conv : octal;
    import std.file : exists, getAttributes;
    auto dir = scratch("order");
    scope (exit) remove(dir);
    auto clock = clockAt();
    long expires;
    assert(!waitingFor(dir, "there") && !lease(dir, "there").length && !queuedMachines(dir).length);
    assert(enqueue(dir, "there", "perf", message("sess-a", "m1", "é\n\"x\""), 2 * day, "offline", expires) is null);
    assert(expires == now + 2 * day);
    assert(put(dir, "m2") is null && put(dir, "m3") is null);
    assert(waitingLines(dir) == ["there: 3 messages waiting, sent since 2026-12-28 09:00, kept until 2026-12-29 09:00 (/messages discard there)"]);
    assert(queuedMachines(dir) == ["there"] && waitingFor(dir, "there") == 3);
    assert((getAttributes(queueFile(dir, "there")) & octal!777) == octal!600);
    auto got = lease(dir, "there");
    assert(got.ids == ["m1", "m2", "m3"]);
    assert(got[0].to == "perf" && got[0].pm == message("sess-a", "m1", "é\n\"x\"") && got[0].sentAt == now);
    settle(dir, "there", got, [Delivery(Status.delivered), Delivery(Status.queued), Delivery(Status.awaiting)], Delivery.init);
    assert(!queueFile(dir, "there").exists, "an empty queue leaves no file");
    assert(!takeOutcomes(dir, "sess-a").length, "an arrival is not reported");
    assert(enqueue(dir, "../x", "perf", message("sess-a", "m"), day, null, expires).length);
}

unittest // the caps refuse a new message and keep every accepted one
{
    import std.array : replicate;
    auto dir = scratch("caps");
    scope (exit) remove(dir);
    auto clock = clockAt();
    assert(put(dir, "m0") is null);
    {
        // All but the last in one write: a hundred take long on a slow disk.
        auto q = Queue.open(dir, "there");
        foreach (i; 1 .. maxWaiting - 1)
        {
            q.book.waiting ~= q.book.waiting[0];
            q.book.waiting[$ - 1].pm.messageId = format("m%s", i);
        }
        assert(q.save());
    }
    assert(put(dir, "last") is null);
    auto why = put(dir, "over");
    assert(why.canFind("full") && why.canFind("100 messages"), why);
    assert(waitingFor(dir, "there") == maxWaiting);
    clock.advance(25.hours);
    assert(put(dir, "later") is null, "expired ones make room");
    assert(waitingFor(dir, "there") == 1 && takeOutcomes(dir, "sess-a").length == maxWaiting);
    size_t n;
    while ((why = put(dir, format("b%s", n), "x".replicate(50_000))) is null) n++;
    assert(n == 5 && why.canFind("bytes") && waitingFor(dir, "there") == 6, why);
    assert(put(dir, "huge", "x".replicate(64 * 1024)) == "message too long");
}

unittest // expiry: once, told to the sender only, and never while it is being delivered
{
    auto dir = scratch("expiry");
    scope (exit) remove(dir);
    auto clock = clockAt();
    bool never(string) => false;
    bool always(string) => true;
    assert(put(dir, "m1", "first words", "sess-a", 3600) is null && put(dir, "m2", "hi", "sess-b", 7200) is null);
    clock.advance(59.minutes);
    assert(!tend(dir, "sess-a", &always));
    auto batch = lease(dir, "there");
    clock.advance(2.minutes);
    assert(!tend(dir, "sess-a", &always) && waitingFor(dir, "there") == 2, "it may be arriving");
    settle(dir, "there", batch, null, Delivery(Status.unreachable, "the link was lost", true));
    assert(tend(dir, "sess-a", &always) && waitingFor(dir, "there") == 1);
    assert(!takeOutcomes(dir, "sess-b").length);
    auto lost = takeOutcomes(dir, "sess-a");
    assert(lost.length == 1 && lost[0].hop == 2 && lost[0].thread == "th");
    auto text = outcomeText(lost);
    assert(text.canFind("to perf@there, sent 2026-12-28 09:00: it expired after waiting 1 hour"), text);
    assert(text.canFind("the link was lost") && text.canFind(`"first words"`), text);
    assert(!takeOutcomes(dir, "sess-a").length && !tend(dir, "sess-a", &always), "told once");
    // sess-b is gone when its message expires: logged after a while, once.
    clock.advance(1.hours);
    assert(!tend(dir, "sess-a", &never) && queuedMachines(dir).length == 1);
    clock.advance(61.seconds);
    assert(!tend(dir, "sess-a", &always) && queuedMachines(dir).length == 1, "it can still be told");
    assert(!tend(dir, "sess-a", &never) && !queuedMachines(dir).length);
    auto log = readOwnSmall(fileIn(dir, "undelivered.log"));
    assert(log.canFind("session sess-b to perf@there") && log.length < 200, log);
}

unittest // refusals and missing targets are outcomes; a transient failure or lost answer waits on
{
    auto dir = scratch("settle");
    scope (exit) remove(dir);
    auto clock = clockAt();
    foreach (id; ["m1", "m2", "m3", "m4"]) assert(put(dir, id) is null);
    auto batch = lease(dir, "there");
    assert(put(dir, "m5") is null, "sent meanwhile");
    settle(dir, "there", batch, [Delivery(Status.notRunning, "no such session"), Delivery(Status.refused, "inbox full", true),
        Delivery(Status.refused, "declined")], Delivery(Status.unreachable, "lost", true));
    assert(lease(dir, "there").ids == ["m2", "m4", "m5"]);
    auto lost = takeOutcomes(dir, "sess-a");
    assert(lost.length == 2 && lost[0].note == "not running: no such session" && lost[1].note == "refused: declined");
    // The link's next holder takes over a batch whose holder died with it.
    assert(lease(dir, "there").length == 3);
}

unittest // the user can discard what waits, but not what is being delivered
{
    auto dir = scratch("discard");
    scope (exit) remove(dir);
    auto clock = clockAt();
    size_t kept;
    assert(discard(dir, "there", kept) == 0 && discard(dir, "../x", kept) == 0);
    assert(put(dir, "m1") is null);
    lease(dir, "there");
    assert(put(dir, "m2") is null);
    assert(discard(dir, "there", kept) == 1 && kept == 1);
    auto lost = takeOutcomes(dir, "sess-a");
    assert(lost.length == 1 && lost[0].note.canFind("discarded"));
    clock.advance(leaseSeconds.seconds);
    assert(discard(dir, "there", kept) == 1 && kept == 0);
}

version (unittest) private void putMany(string dir, string sender)
{
    foreach (i; 0 .. 10)
    {
        immutable refused = put(dir, format("%s-%02d", sender, i), "hi", sender);
        assert(refused is null, refused);
    }
}

unittest // two senders at once: nothing is lost, and each one's order holds
{
    import nano.safeio : spawn;
    import std.algorithm : filter, isSorted, startsWith;
    import std.array : array;
    auto dir = scratch("race");
    scope (exit) remove(dir);
    auto a = spawn(&putMany, dir, "sess-a"), b = spawn(&putMany, dir, "sess-b");
    a.join();
    b.join();
    auto got = lease(dir, "there").ids;
    assert(got.length == 20);
    foreach (s; ["sess-a", "sess-b"])
    {
        auto own = got.filter!(i => i.startsWith(s)).array;
        assert(own.length == 10 && own.isSorted);
    }
}

version (unittest) private void putOne(string dir, string sender)
{
    immutable refused = put(dir, sender, "hi", sender);
    assert(refused is null, refused);
}

unittest // the first two messages ever, at once: both find or make the files
{
    import nano.safeio : spawn;
    foreach (round; 0 .. 20)
    {
        auto dir = scratch("first");
        scope (exit) remove(dir);
        auto a = spawn(&putOne, dir, "sess-a"), b = spawn(&putOne, dir, "sess-b");
        a.join();
        b.join();
        assert(waitingFor(dir, "there") == 2);
    }
}

unittest // the memory outlives its process, and lasts as long as the sender may try again
{
    auto dir = scratch("seen");
    scope (exit) remove(dir);
    auto clock = clockAt();
    PeerMessage kept(string id) { auto m = message("sess-a@laptop", id); m.keep = day; return m; }
    bool[] fresh(PeerMessage[] ms...)
    {
        foreach (r; remember(dir, ms.dup)) return r;
        assert(0, "could not be recorded");
    }
    assert(fresh(kept("m1"), kept("m2")) == [true, true]);
    assert(seen(dir, [kept("m2"), kept("m3")]) == [true, false]);
    auto renamed = kept("m1");
    renamed.senderId = "sess-a@laptop-unverified";
    assert(fresh(renamed, kept("m3")) == [false, true], "however the sender is known");
    // A message that is sent only once has a plain id, which others share.
    assert(fresh(message("sess-a", "m1")) == [true] && seen(dir, [message("sess-a", "m1")]) == [false]);
    clock.advance(23.hours);
    assert(seen(dir, [kept("m1")]) == [true]);
    clock.advance(1.hours);
    assert(seen(dir, [kept("m1")]) == [false]);
}

unittest // files that aren't ours count as empty
{
    import std.file : write;
    auto dir = scratch("junk");
    scope (exit) remove(dir);
    assert(prepareRemotes(dir));
    foreach (junk; ["", "x", "[]", `{"waiting":3,"outcomes":[{}]}`, `{"waiting":[1,{},{"params":7}]}`])
    {
        write(queueFile(dir, "there"), junk);
        assert(!waitingFor(dir, "there") && !takeOutcomes(dir, "sess-a").length);
    }
    write(fileIn(dir, "seen.ids"), "short\n0123456789abcdef0123456789abcdef x\n");
    assert(seen(dir, [PeerMessage.init]) == [false]);
}

unittest // times as shown
{
    auto clock = clockAt();
    assert(lateText(59) is null && lateText(3 * 3600) == "sent 2026-12-28 06:00, 3 hours ago");
    assert(spanText(60) == "1 minute" && spanText(day) == "24 hours" && spanText(2 * day) == "2 days");
}
