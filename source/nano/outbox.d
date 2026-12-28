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
///     took from other machines, each with the token of the file it was
///     written to, and the lock for this and the next.
///   - `<token>-<seq>-<until>-<session>.taken`: an input that session took and
///     has not read yet: messages from another machine. It is gone once the
///     input is in the session's log, whose record of it has the token too: a
///     file that a crash left behind is recognized by that (`wasRead`).
///   - `<token>-<seq>-<until>-<session>.<name>.report`: likewise, what became
///     of messages it sent to machine `<name>`.
///   - `retire.guard`: held while such a file is given up or changes hands.
///   - `undelivered.log`: the outcomes whose sender was gone.
///
/// Locks are taken in this order: `retire.guard`, `<name>.qlock`,
/// `seen.guard`, and last the log's.
///
/// A message is written here before its sender is told so, and leaves only
/// when the other machine has answered for it, it expired or the user threw
/// it away. A lost answer makes it be sent again under the same id, which the
/// receiving machine recognizes: `remember` is called by the receiving
/// session itself, just before it takes a message.
module nano.outbox;
@safe:

import core.time : Duration, seconds;
import std.algorithm : any, canFind, count, map, min, sum;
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
/// Most ids remembered, outcomes kept per machine, and unread messages kept
/// for the sessions here.
private enum size_t maxSeen = 20_000, maxOutcomes = 200, maxTaken = 200;
/// Most bytes read of a file here, and kept in the log.
private enum size_t maxFile = 2 * 1024 * 1024, maxLog = 256 * 1024;
/// Most bytes of outcomes, as stored, in one machine's file: with everything
/// that may wait there, well under `maxFile`.
private enum size_t maxOutcomeBytes = 512 * 1024;
/// Most characters kept of a target's address, and of what was said about it.
private enum size_t maxAddress = 200, maxNote = 400;
/// Where one report to a session stops; the rest makes the next one.
private enum size_t maxReport = 64 * 1024;
/// How long a report waits for its session to be resumed.
private enum long reportKeep = 86_400;
/// How long one round goes on to files whose session's log has to be read
/// (`wasRead`). A sandboxed command may plant many, each with a long log.
enum Duration scanLimit = 2.seconds;

/// A message waiting for a machine.
struct Waiting
{
    string to; /// the session, as addressed: resolved there on arrival
    PeerMessage pm;
    long sentAt, expiresAt; /// Unix times
    long leasedUntil; /// being delivered until then (0: not)
    string why; /// what came of the last try
    long maybeUntil; /// a try without an answer may still arrive until then (0: none)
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
    string id; /// the message's: what tells it from another just like it
    bool maybe; /// a try had no answer: it may have arrived all the same
}

/// What the other machine said about one message of a batch.
struct Delivery
{
    Status status;
    string note;
    bool retry; /// it was not taken, but may be later: keep it
    bool uncertain; /// there was no answer: it may still be arriving
}

private alias now = unixNow;

/// The current Unix time.
long unixNow()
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

/// The `remotes` directory of `peersDir` as a session or user is told of it:
/// under the path that was configured. The resolved one is no text to tell, as
/// a sandboxed command may have named the directory that a link leads to.
private string shownRemotes(string peersDir) pure => peersDir ~ "/remotes";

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
        "leased": JSONValue(w.leasedUntil), "maybe": JSONValue(w.maybeUntil), "why": JSONValue(w.why), "params": paramsOf(w.pm)]);
}

private size_t sizeOf(const Waiting w) => w.toJson.jsonText.length;

private JSONValue toJson(const Undelivered u)
{
    return JSONValue(["sender": JSONValue(u.sender), "to": JSONValue(u.to), "note": JSONValue(u.note),
        "preview": JSONValue(u.preview), "thread": JSONValue(u.thread), "hop": JSONValue(long(u.hop)),
        "sent": JSONValue(u.sentAt), "at": JSONValue(u.at), "id": JSONValue(u.id),
        "maybe": JSONValue(u.maybe)]);
}

/// The queue in `text`; what isn't one (a file someone planted) is empty.
private Book parseBook(string text)
{
    import nano.remote_proto : intField, textField;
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
            intField(e, "leased", 0), textField(e, "why"), intField(e, "maybe", 0));
    }
    foreach (e; list("outcomes")) b.outcomes ~= parseOutcome(e);
    return b;
}

private Undelivered parseOutcome(const JSONValue e)
{
    import nano.remote_proto : intField, textField;
    import std.conv : to;
    immutable hop = intField(e, "hop", 1);
    const maybe = e.type == JSONType.object ? "maybe" in e.objectNoRef : null;
    return Undelivered(textField(e, "sender"), textField(e, "to"), textField(e, "note"), textField(e, "preview"),
        textField(e, "thread"), hop > 0 && hop <= uint.max ? hop.to!uint : 1, intField(e, "sent", 0), intField(e, "at", 0),
        textField(e, "id"), maybe !is null && maybe.type == JSONType.true_);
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
        if (!q.held) return q;
        q.book = load(peersDir, machine);
        if (!q.book.outcomes.length) return q;
        // A report owns its outcomes from when it is written. Those a crash
        // left here as well must not be told, or logged, a second time.
        // (The guard: a report is not renamed while it is looked for.)
        auto guard = lockExclusive(fileIn(peersDir, "seen.guard"), true, true);
        if (!guard.held) { q.lock = ExclusiveLock.init; return q; }
        // Only this machine's reports: what else is unread can be long.
        foreach (t; takenIn(peersDir))
            if (t.machine == machine) q.release(readTaken(peersDir, t));
        return q;
    }

    bool held() const => lock.held;

    /// Drop the outcomes that the report `k` has.
    private void release(const Kept k)
    {
        import std.algorithm : filter;
        import std.array : array;
        if (k.machine != machine || !k.outcomes.length) return;
        book.outcomes = book.outcomes.filter!(u => !k.outcomes.any!(o => o.id == u.id)).array;
    }

    /// Write it back; false, with the file as it was, when that failed. The
    /// oldest outcomes over the caps go to the log: a file that `load` finds
    /// too long would count as empty, and lose what waits.
    bool save()
    {
        import core.stdc.errno : ENOENT, errno;
        import nano.safeio : unlinkLogNoFollow;
        import std.array : array;
        immutable path = queueFile(peersDir, machine);
        size_t first = book.outcomes.length, bytes;
        while (first > 0 && book.outcomes.length - first < maxOutcomes)
        {
            bytes += book.outcomes[first - 1].toJson.jsonText.length + 1;
            if (bytes > maxOutcomeBytes) break;
            first--;
        }
        if (first > 0)
        {
            if (!logOutcomes(peersDir, book.outcomes[0 .. first])) return false;
            book.outcomes = book.outcomes[first .. $];
        }
        if (!book.waiting.length && !book.outcomes.length) return unlinkLogNoFollow(path) == 0 || errno == ENOENT;
        immutable text = JSONValue(["waiting": JSONValue(book.waiting.map!(w => w.toJson).array),
            "outcomes": JSONValue(book.outcomes.map!(u => u.toJson).array)]).jsonText;
        return text.length <= maxFile && replaceOwnSmall(path, text);
    }

    /// Stop trying to deliver `w`, with `note` for its sender. A try without
    /// an answer may have left it with a session there, which can still read
    /// it days later: only the other machine could say that it won't, so the
    /// outcome then says that it may have arrived.
    private void giveUp(const Waiting w, string note)
    {
        import nano.queue : preview;
        book.outcomes ~= Undelivered(w.pm.senderId, preview(w.to, maxAddress) ~ "@" ~ machine, preview(note, 2 * maxNote), preview(w.pm.text, 80),
            w.pm.thread, w.pm.hop, w.sentAt, now, w.pm.messageId, w.maybeUntil > 0 || w.leasedUntil > 0);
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

/// Whether `w` may be arriving at time `at`: then its sender can't be told
/// that it failed, so it neither expires nor can be discarded.
private bool arriving(const Waiting w, long at) pure nothrow @nogc => at < w.leasedUntil || at < w.maybeUntil;

private bool expired(const Waiting w, long at) pure nothrow @nogc => at >= w.expiresAt && !arriving(w, at);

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
/// `why` is what stopped a delivery now; with `uncertain` that one had no
/// answer, and may still arrive.
string enqueue(string peersDir, string machine, string to, PeerMessage pm, long lifetime, string why, out long expiresAt,
    bool uncertain = false)
{
    import nano.peers : maxMessageBytes;
    import nano.queue : preview;
    if (invalidHandle(machine) !is null) return "not a machine name";
    if (!prepareRemotes(peersDir)) return "can't create the private directory " ~ shownRemotes(peersDir);
    auto q = Queue.open(peersDir, machine);
    if (!q.held) return "can't lock the queue for " ~ machine;
    q.expire(); // makes room
    immutable sent = now;
    auto w = Waiting(to, pm, sent, sent + lifetime, 0, preview(why, maxNote), uncertain ? sent + leaseSeconds : 0);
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
/// still marked is one whose link is gone, and which may still arrive. What
/// is past its time is not sent again, though it stays while it may arrive.
Waiting[] lease(string peersDir, string machine)
{
    import std.algorithm : max;
    import std.file : exists;
    if (!queueFile(peersDir, machine).exists) return null;
    auto q = Queue.open(peersDir, machine);
    if (!q.held) return null;
    q.expire();
    Waiting[] batch;
    foreach (ref w; q.book.waiting)
    {
        w.maybeUntil = max(w.maybeUntil, w.leasedUntil);
        w.leasedUntil = 0;
        if (now >= w.expiresAt) continue;
        w.leasedUntil = now + leaseSeconds;
        batch ~= w;
    }
    return q.save() ? batch : null;
}

/// Record what became of the leased `batch`: `results[i]` for `batch[i]`,
/// and `lost` for those without one. What the other machine took is done
/// with; what it refused for good is an outcome; the rest waits on.
void settle(string peersDir, string machine, const Waiting[] batch, const Delivery[] results, Delivery lost)
{
    import nano.queue : preview;
    import std.algorithm : max;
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
            // An answer to this try says nothing about an earlier one.
            if (d.uncertain) w.maybeUntil = max(w.maybeUntil, w.leasedUntil);
            w.leasedUntil = 0;
            w.why = preview(d.note, maxNote);
            left ~= w;
        }
        else final switch (d.status)
        {
            case Status.delivered, Status.queued, Status.awaiting: break;
            case Status.refused, Status.notRunning, Status.unreachable:
                immutable string status = d.status;
                w.leasedUntil = 0; // this try was answered
                q.giveUp(w, status ~ (d.note.length ? ": " ~ d.note : ""));
        }
    }
    q.book.waiting = left;
    q.save();
}

/// Throw away what waits for `machine`, for its user; how many. Their
/// senders hear of it. `kept` are those that may be arriving right now.
size_t discard(string peersDir, string machine, out size_t kept)
{
    if (!waitingFor(peersDir, machine)) return 0;
    auto q = Queue.open(peersDir, machine);
    if (!q.held) return 0;
    size_t n;
    Waiting[] left;
    foreach (w; q.book.waiting)
        if (arriving(w, now)) left ~= w;
        else { n++; q.giveUp(w, "this machine's user discarded it" ~ (w.why.length ? " (last try: " ~ w.why ~ ")" : "")); }
    q.book.waiting = left;
    kept = left.length;
    return q.save() ? n : 0;
}

/// A session's regular round: expire what is due in every queue, and log the
/// outcomes whose sender has stopped `accepting` messages. Whether there are
/// outcomes for the session `self` itself, for `takeOutcomes`. Files of unread
/// messages are given up until `limit` is over; the next round goes on.
bool tend(string peersDir, string self, scope bool delegate(string id) @safe accepting, Duration limit = scanLimit)
{
    import nano.clock : monoNow, since;
    bool mine;
    foreach (machine; queuedMachines(peersDir))
    {
        auto b = load(peersDir, machine);
        bool orphan(const Undelivered u) =>
            u.sender != self && now - u.at >= graceSeconds && !(plausibleId(u.sender) && accepting(u.sender));
        // Mostly nothing is due, and then nothing is locked or written.
        if (b.waiting.any!(w => expired(w, now)) || b.outcomes.any!orphan)
        {
            auto q = Queue.open(peersDir, machine);
            if (!q.held) continue;
            q.expire();
            Undelivered[] keep, drop;
            foreach (u; q.book.outcomes)
                if (orphan(u)) drop ~= u;
                else keep ~= u;
            // One that can't be logged stays, for the next round.
            if (!drop.length || logOutcomes(peersDir, drop)) q.book.outcomes = keep;
            q.save();
            b = q.book;
        }
        if (b.outcomes.any!(u => u.sender == self)) mine = true;
    }
    immutable start = monoNow;
    foreach (t; takenIn(peersDir))
    {
        if (t.until > now || t.session == self || accepting(t.session)) continue;
        giveUpTaken(peersDir, t);
        if (since(start) >= limit) break;
    }
    return mine;
}

/// The outcomes at one machine for session `self`, oldest first, which hears
/// of them now: they move from the queue to the file that `taken` names, where
/// they stay until `forget`, as the session may end before it reads them.
/// Those whose report (`outcomeText`) would take over `room` bytes, or make it
/// very long, and those at other machines, wait for the next call.
Undelivered[] takeOutcomes(string peersDir, string self, size_t room, out string taken)
{
    import std.algorithm : min;
    foreach (machine; queuedMachines(peersDir))
    {
        if (!load(peersDir, machine).outcomes.any!(u => u.sender == self)) continue;
        auto q = Queue.open(peersDir, machine);
        if (!q.held) continue;
        size_t used;
        bool full, maybe;
        Undelivered[] mine, others;
        foreach (u; q.book.outcomes)
        {
            if (u.sender == self && !full)
            {
                immutable size = outcomeLine(u).length + u.thread.length;
                // The first may be longer than a report should be.
                full = outcomeHead(mine.length + 1, maybe || u.maybe).length + used + size > (mine.length ? min(room, maxReport) : room);
                if (!full) { used += size; maybe = maybe || u.maybe; mine ~= u; continue; }
            }
            others ~= u;
        }
        if (!mine.length) continue;
        // The report first: `finishReport` completes what a crash in between
        // leaves half done.
        string file;
        {
            auto guard = lockExclusive(fileIn(peersDir, "seen.guard"), true, true);
            if (!guard.held) continue;
            import std.array : array;
            foreach (t; newTaken(peersDir, now + reportKeep, self, machine))
                if (writeTaken(peersDir, t, JSONValue(["outcomes": JSONValue(mine.map!(u => u.toJson).array)])))
                    file = takenName(peersDir, t);
        }
        if (!file.length) continue;
        q.book.outcomes = others;
        if (!q.save()) { forget(file); continue; }
        taken = file;
        return mine;
    }
    return null;
}

/// Remove the outcomes of the report `k` from the queue they came from, if
/// they are still there; false when that failed, and it may not be told yet.
bool finishReport(string peersDir, const Kept k)
{
    if (!k.outcomes.length || invalidHandle(k.machine) !is null) return true;
    if (!load(peersDir, k.machine).outcomes.any!(u => k.outcomes.any!(o => o.id == u.id))) return true;
    auto q = Queue.open(peersDir, k.machine);
    if (!q.held) return false;
    q.release(k);
    return q.save();
}

/// What a session is told about its `lost` messages.
string outcomeText(const Undelivered[] lost)
{
    string s = outcomeHead(lost.length, lost.any!(u => u.maybe));
    foreach (u; lost) s ~= outcomeLine(u);
    return s;
}

/// How a report on `n` messages begins; `maybe`: some may have arrived.
private string outcomeHead(size_t n, bool maybe) pure
{
    immutable what = n == 1 ? "A message you sent to another machine" : format("%s messages you sent to other machines", n);
    return "[undelivered] " ~ what ~ (maybe
        ? (n == 1 ? " may not have arrived." : " did not arrive, or may not have.")
            ~ " Send again only if it still matters, and one that may have arrived only if a repeat does no harm."
        : " did not arrive. No reply will come. Send again only if it still matters.");
}

/// What a session is told instead by a host that can't ask its user to
/// confirm a report: no word of it, as a sandboxed command may have written
/// that, but where to find it. `pure`, as nothing on disk may add to it.
string withheldText(string peersDir) pure
{
    return "[undelivered] Messages you sent to other machines did not arrive, or may not have. This session can't ask its "
        ~ "user to confirm the report on them, so it was added to " ~ shownRemotes(peersDir) ~ "/undelivered.log instead.";
}

private string outcomeLine(const Undelivered u)
{
    return format("\n- to %s, sent %s: %s", u.to, timeText(u.sentAt), u.told);
}

/// What happened to `u`, and how it began.
private string told(const Undelivered u) pure
{
    return format("%s. %sIt began: \"%s\"", u.note,
        u.maybe ? "It may have arrived all the same, or still arrive: a try to deliver it had no answer. " : "", u.preview);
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
        text ~= format("%s session %s to %s, sent %s: %s\n", timeText(u.at), u.sender, u.to, timeText(u.sentAt), u.told);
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

/// That a message was taken: until when to remember it, and the token of the
/// file it was written to. Only that file's session has it: another that
/// names the same message was left by a crash before this was recorded.
private struct Receipt
{
    long until;
    string token;
}

/// The ids still remembered.
private Receipt[string] loadSeen(string peersDir)
{
    import std.array : split;
    import std.conv : ConvException, to;
    import std.string : lineSplitter;
    Receipt[string] r;
    foreach (line; readOwnSmall(fileIn(peersDir, "seen.ids"), maxFile).lineSplitter)
    {
        const f = line.split(' ');
        if (f.length != 3 || f[0].length != 32) continue;
        long until;
        try until = f[1].to!long;
        catch (ConvException) continue; // not a line of ours
        if (until > now) r[f[0]] = Receipt(until, f[2]);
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
///
/// The new ones are also written down for `session`, which takes them, in the
/// file that `taken` names: they are answered for from here on, and the
/// session may end before it reads them. `forget` removes it.
Option!(bool[]) remember(string peersDir, const PeerMessage[] ms, string session, out string taken)
{
    import std.array : appender;
    auto fresh = new bool[ms.length];
    fresh[] = true;
    if (!ms.any!(m => m.keep > 0)) return some(fresh);
    if (!prepareRemotes(peersDir)) return Option!(bool[])(none);
    auto guard = lockExclusive(fileIn(peersDir, "seen.guard"), true, true);
    if (!guard.held) return Option!(bool[])(none);
    auto known = loadSeen(peersDir);
    string[] keys;
    long until;
    JSONValue[] unread;
    foreach (i, m; ms)
    {
        if (m.keep > 0)
        {
            immutable key = keyOf(m);
            if (key in known) { fresh[i] = false; continue; }
            known[key] = Receipt(now + m.keep);
            if (until < known[key].until) until = known[key].until;
            keys ~= key;
        }
        unread ~= paramsOf(m);
    }
    // Forgetting one early could run a message twice.
    if (known.length > maxSeen) return Option!(bool[])(none);
    if (!keys.length) return some(fresh);
    dropUncommitted(peersDir, known);
    // Before the ids: a crash in between leaves a file that no id names,
    // which `loadTaken` ignores, as the sender then sends again.
    foreach (t; newTaken(peersDir, until, session))
    {
        import nano.safeio : unlinkLogNoFollow;
        if (!writeTaken(peersDir, t, JSONValue(["at": JSONValue(now), "messages": JSONValue(unread)]))) break;
        foreach (key; keys) known[key].token = t.token;
        auto text = appender!string;
        foreach (key, e; known) text ~= format("%s %s %s\n", key, e.until, e.token);
        if (!replaceOwnSmall(fileIn(peersDir, "seen.ids"), text.data))
        {
            unlinkLogNoFollow(fileIn(peersDir, t.name));
            break;
        }
        taken = takenName(peersDir, t);
        return some(fresh);
    }
    return Option!(bool[])(none);
}

/// Remove the files of messages that a crash kept from being recorded in
/// `known`: their senders send them again. With `seen.guard` held.
private void dropUncommitted(string peersDir, const Receipt[string] known)
{
    bool[string] tokens;
    foreach (e; known) tokens[e.token] = true;
    foreach (t; takenIn(peersDir))
        if (t.until > now && t.token !in tokens && !t.machine.length) removeTaken(peersDir, t);
}

/// A name for the next input that `session` takes, after all that are kept
/// (for a report, with the `machine` it is about); none when too many are. With `seen.guard` held until it is written.
private Option!Taken newTaken(string peersDir, long until, string session, string machine = null)
{
    import std.digest : LetterCase, toHexString;
    import std.exception : ErrnoException;
    import std.stdio : File;
    const there = takenIn(peersDir);
    if (there.length >= maxTaken) return Option!Taken(none);
    ubyte[8] buf;
    try
        if (File("/dev/urandom", "rb").rawRead(buf[]).length != buf.length) return Option!Taken(none);
    catch (ErrnoException) return Option!Taken(none); // the caller refuses
    return some(Taken(toHexString!(LetterCase.lower)(buf).idup, there.length ? min(there[$ - 1].seq, long.max - 1) + 1 : 1, until, session, machine));
}

private bool writeTaken(string peersDir, const Taken t, const JSONValue content)
{
    immutable text = content.jsonText;
    return text.length <= maxFile && replaceOwnSmall(fileIn(peersDir, t.name), text);
}

/// What the name of a file of taken messages says.
struct Taken
{
    string token; /// random: what its messages' receipts name
    long seq; /// its place in the order in which they were taken
    long until; /// how long the sender may send them again
    string session; /// who took them
    string machine; /// for a report: whose queue its outcomes came from; else null

    private string name() const => format("%s-%s-%s-%s%s", token, seq, until, session,
        machine.length ? "." ~ machine ~ ".report" : ".taken");
}

/// The inputs that sessions here took and have not read, in that order. Only
/// files named just as we name them: a sandboxed command may be able to plant
/// others here, and what is done to a `Taken` is done to the file of its name.
Taken[] takenIn(string peersDir)
{
    import std.algorithm : all, findSplit, sort;
    import std.ascii : isDigit;
    import std.conv : ConvException, to;
    import std.file : FileException, SpanMode, dirEntries, exists;
    import std.path : baseName, extension, stripExtension;
    Taken[] r;
    immutable dir = remotesDir(peersDir);
    try
        if (dir.exists)
            foreach (e; dirEntries(dir, "*.{taken,report}", SpanMode.shallow))
            {
                string stem = e.name.baseName.stripExtension, machine;
                if (e.name.extension == ".report")
                {
                    machine = stem.extension;
                    if (!machine.length || invalidHandle(machine[1 .. $]) !is null) continue;
                    machine = machine[1 .. $];
                    stem = stem.stripExtension;
                }
                const token = stem.findSplit("-");
                const seq = token[2].findSplit("-");
                const until = seq[2].findSplit("-");
                if (token[0].length != 16 || !token[0].all!(c => c.isDigit || (c >= 'a' && c <= 'f')) || !plausibleId(until[2])) continue;
                try
                {
                    const t = Taken(token[0], seq[0].to!long, until[0].to!long, until[2], machine);
                    if (t.name == e.name.baseName) r ~= t;
                }
                catch (ConvException) continue; // not a file of ours
            }
    catch (FileException) {} // an unreadable directory has none we could use
    r.sort!((a, b) => a.seq < b.seq);
    return r;
}

/// What a file of taken messages holds: messages, or a report's outcomes.
struct Kept
{
    PeerMessage[] messages; /// as old as they are now
    Undelivered[] outcomes;
    string machine; /// whose queue the outcomes came from
    string edited; /// what the user made of the input, or null

    bool empty() const => !messages.length && !outcomes.length;
}

/// What `t` holds. Nothing for messages whose sender was never told that
/// they were taken by this session: it sends them again.
Kept loadTaken(string peersDir, const Taken t)
{
    auto k = readTaken(peersDir, t);
    if (!k.messages.length || t.until <= now) return k; // too long ago to tell
    auto known = loadSeen(peersDir);
    foreach (m; k.messages)
        if (m.keep > 0)
            if (auto e = keyOf(m) in known)
                if (e.token == t.token) return k;
    return Kept.init;
}

/// How many such files this thread read, for the test that few are.
version (unittest) private size_t takenReads;

private Kept readTaken(string peersDir, const Taken t)
{
    version (unittest) takenReads++;
    import nano.remote_proto : intField, textField;
    Kept k;
    JSONValue v;
    try v = parseJSON(readOwnSmall(fileIn(peersDir, t.name), maxFile), 16);
    catch (JSONException) return k; // not ours
    if (v.type != JSONType.object) return k;
    immutable at = intField(v, "at", now);
    k.machine = t.machine;
    k.edited = textField(v, "edited");
    if (auto list = (t.machine.length ? "outcomes" : "messages") in v.objectNoRef)
        if (list.type == JSONType.array)
            foreach (e; list.arrayNoRef)
            {
                if (t.machine.length) { k.outcomes ~= parseOutcome(e); continue; }
                auto pm = parseMessage(e);
                if (pm.isErr) continue;
                auto m = pm.unwrap("checked isErr");
                if (now > at) m.age += now - at;
                k.messages ~= m;
            }
    return k;
}

/// The user made `text` of the unread input that `taken` names: that is what
/// a resumed session gets. False, with the file as it was, when that can't be
/// kept.
bool editTaken(string taken, string text)
{
    import std.path : baseName, dirName;
    if (!taken.length) return true;
    if (text.length > maxWaitingBytes) return false;
    immutable peersDir = taken.dirName.dirName;
    auto guard = lockExclusive(fileIn(peersDir, "seen.guard"), true, true);
    if (!guard.held) return false;
    foreach (t; takenIn(peersDir))
    {
        if (t.token != taken.baseName) continue;
        JSONValue v;
        try v = parseJSON(readOwnSmall(fileIn(peersDir, t.name), maxFile), 16);
        catch (JSONException) return false;
        if (v.type != JSONType.object) return false;
        v["edited"] = text;
        return writeTaken(peersDir, t, v);
    }
    return true; // no file: nothing would bring the old text back
}

/// The input that `taken` (from `remember` or `takeOutcomes`) names is in its
/// session's log, or its user withdrew them.
void forget(string taken)
{
    import std.path : baseName, dirName;
    if (!taken.length) return;
    immutable peersDir = taken.dirName.dirName;
    foreach (t; takenIn(peersDir))
        if (t.token == taken.baseName) removeTaken(peersDir, t);
}

/// Remove the file of `t`, and no other: its name may be planted, with the
/// token of another.
void removeTaken(string peersDir, const Taken t)
{
    import nano.safeio : unlinkLogNoFollow;
    unlinkLogNoFollow(fileIn(peersDir, t.name));
}

/// Whether `t` is in its session's log already: a crash came between that and
/// `forget`. This reads the log, so ask only about a file that is to be told
/// or given up.
bool wasRead(string peersDir, const Taken t)
{
    import nano.peers : listenerSessionDir;
    import nano.session : logHasTaken, sessionDir;
    immutable recorded = listenerSessionDir(peersDir, t.session);
    return logHasTaken(recorded.length ? recorded : sessionDir(), t.session, t.token);
}

/// The name `forget` knows `t` by.
string takenName(string peersDir, const Taken t) => fileIn(peersDir, t.token);

/// Session `from` goes by `to` now: so do the messages it sent, and with them
/// what it is to hear of them, and those it took. What can't be locked stays
/// with `from`, for when that is resumed: it may be being edited, or the
/// directory not be ours.
void moveSession(string peersDir, string from, string to)
{
    if (from == to) return;
    foreach (machine; queuedMachines(peersDir))
    {
        const b = load(peersDir, machine);
        if (!b.waiting.any!(w => w.pm.senderId == from) && !b.outcomes.any!(u => u.sender == from)) continue;
        auto q = Queue.open(peersDir, machine);
        if (!q.held) continue;
        foreach (ref w; q.book.waiting) if (w.pm.senderId == from) w.pm.senderId = to;
        foreach (ref u; q.book.outcomes) if (u.sender == from) u.sender = to;
        q.save();
    }
    if (takenIn(peersDir).any!(t => t.session == from)) moveTaken(peersDir, from, to);
}

private void moveTaken(string peersDir, string from, string to)
{
    import nano.safeio : renameOwnNoFollow;
    auto retiring = lockExclusive(fileIn(peersDir, "retire.guard"), true, true);
    if (!retiring.held) return;
    auto guard = lockExclusive(fileIn(peersDir, "seen.guard"), true, true);
    if (!guard.held) return;
    foreach (t; takenIn(peersDir)) // one that is gone was read meanwhile
        if (t.session == from) renameOwnNoFollow(fileIn(peersDir, t.name), Taken(t.token, t.seq, t.until, to, t.machine).name);
}

/// Log the messages of `t`, or the outcomes that nobody read, and remove it.
/// Every session here may find that it is time to: only the first does it, and
/// none for a file that changed hands. Whether this call did.
bool giveUpTaken(string peersDir, const Taken t)
{
    import nano.queue : preview;
    auto retiring = lockExclusive(fileIn(peersDir, "retire.guard"), true, true);
    if (!retiring.held || !takenIn(peersDir).canFind(t)) return false;
    auto k = loadTaken(peersDir, t);
    if (!finishReport(peersDir, k)) return false; // the next round tries again
    // Nothing in it, nothing to look up.
    if (k.empty || wasRead(peersDir, t)) { removeTaken(peersDir, t); return true; }
    auto lost = k.outcomes;
    foreach (m; k.messages)
        lost ~= Undelivered(m.senderId, t.session, "the session ended before reading it, and was not resumed in time",
            preview(m.text, 80), m.thread, m.hop, now - m.age, now);
    if (lost.length && !logOutcomes(peersDir, lost)) return false;
    removeTaken(peersDir, t);
    return true;
}

// ---------------------------------------------------------------------------

version (unittest):

import core.time : hours, minutes;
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

/// The outcomes for `self` that fit, as if it had read them.
private Undelivered[] takeOutcomes(string dir, string self, size_t room = size_t.max)
{
    string taken;
    auto r = takeOutcomes(dir, self, room, taken);
    assert(!r.length == !taken.length);
    forget(taken);
    return r;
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

unittest // a refusal names the directory as configured, not what a link there leads to
{
    import std.file : mkdir, symlink, write;
    import std.path : buildPath;
    auto dir = scratch("shown");
    scope (exit) remove(dir);
    mkdir(dir);
    immutable target = buildPath(dir, "x\n\nplanted path"), link = buildPath(dir, "peers");
    mkdir(target);
    symlink(target, link);
    write(buildPath(target, "remotes"), "in the way");
    assert(put(link, "m1") == "can't create the private directory " ~ link ~ "/remotes");
}

version (unittest) private void putOne(string dir, string sender)
{
    immutable refused = put(dir, sender, "hi", sender);
    assert(refused is null, refused);
}

unittest // the first two messages ever, at once: both find or make the files
{
    import nano.safeio : spawn;
    foreach (round; 0 .. 12)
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
        string taken;
        foreach (r; remember(dir, ms.dup, "sess-t", taken)) return r;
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

unittest // outcomes are bounded in bytes: what waits is never lost to a file too long to read
{
    import std.array : replicate;
    auto dir = scratch("bytes");
    scope (exit) remove(dir);
    auto clock = clockAt();
    long expires;
    foreach (i; 0 .. 2)
    {
        assert(enqueue(dir, "there", "x".replicate(60_000), message("sess-a", format("m%s", i)), day, "y".replicate(9000), expires) is null);
        size_t kept;
        assert(discard(dir, "there", kept) == 1);
    }
    assert(put(dir, "keep") is null && waitingFor(dir, "there") == 1);
    auto lost = takeOutcomes(dir, "sess-a");
    assert(lost.length == 2 && lost[0].to.length < 1000 && lost[0].note.length < 4000);
    // Also with outcomes an earlier version stored whole: the oldest are logged.
    {
        auto q = Queue.open(dir, "there");
        foreach (i; 0 .. 36)
            q.book.outcomes ~= Undelivered("sess-a", format("%s-", i) ~ "x".replicate(60_000), "n", "p", null, 1, now, now);
        assert(q.save());
    }
    assert(waitingFor(dir, "there") == 1);
    const left = load(dir, "there").outcomes;
    assert(left.length == 8 && left[$ - 1].to[0 .. 3] == "35-");
    assert(readOwnSmall(fileIn(dir, "undelivered.log"), maxFile).canFind("27-x"));
}

unittest // a report takes what fits; the rest stays for the next one
{
    auto dir = scratch("report");
    scope (exit) remove(dir);
    auto clock = clockAt();
    size_t kept;
    foreach (id; ["m1", "m2", "m3"]) assert(put(dir, id) is null);
    assert(discard(dir, "there", kept) == 3);
    assert(!takeOutcomes(dir, "sess-a", 10).length);
    auto two = takeOutcomes(dir, "sess-a", outcomeText(null).length + 2 * outcomeLine(load(dir, "there").outcomes[0]).length + 10);
    assert(two.length == 2);
    assert(takeOutcomes(dir, "sess-a").length == 1 && !takeOutcomes(dir, "sess-a").length);
}

unittest // with no answer at all, nothing is reported lost while it may still arrive
{
    auto dir = scratch("uncertain");
    scope (exit) remove(dir);
    auto clock = clockAt();
    size_t kept;
    assert(put(dir, "m1") is null);
    settle(dir, "there", lease(dir, "there"), null, Delivery(Status.unreachable, "lost", true, true));
    assert(discard(dir, "there", kept) == 0 && kept == 1);
    clock.advance(leaseSeconds.seconds);
    assert(discard(dir, "there", kept) == 1 && kept == 0);
}

unittest // a live send without an answer: no failure is told while it may arrive, whatever later tries say
{
    auto dir = scratch("maybe");
    scope (exit) remove(dir);
    auto clock = clockAt();
    size_t kept;
    long expires;
    assert(enqueue(dir, "there", "perf", message("sess-a", "m1"), day, "lost", expires, true) is null);
    assert(discard(dir, "there", kept) == 0 && kept == 1);
    // The next try is answered, but says nothing about the first.
    auto batch = lease(dir, "there");
    assert(batch.ids == ["m1"]);
    settle(dir, "there", batch, [Delivery(Status.refused, "no answer in time", true)], Delivery.init);
    assert(discard(dir, "there", kept) == 0 && kept == 1);
    clock.advance(leaseSeconds.seconds);
    assert(discard(dir, "there", kept) == 1 && kept == 0);
    // Expiry waits as well, also when the link is back; it is not sent again.
    assert(enqueue(dir, "there", "perf", message("sess-a", "m2"), 60, "lost", expires, true) is null);
    clock.advance(61.seconds);
    assert(!lease(dir, "there").length && waitingFor(dir, "there") == 1);
    clock.advance(leaseSeconds.seconds);
    assert(!lease(dir, "there").length && !waitingFor(dir, "there"));
    // So does a batch whose link's holder died with it.
    assert(takeOutcomes(dir, "sess-a").length == 2 && put(dir, "m3", "hi", "sess-a", 60) is null);
    assert(lease(dir, "there").length == 1);
    clock.advance(61.seconds);
    assert(!lease(dir, "there").length && waitingFor(dir, "there") == 1);
    clock.advance(leaseSeconds.seconds);
    assert(!tend(dir, "sess-z", (string) => true) && takeOutcomes(dir, "sess-a")[0].maybe);
}

unittest // a message that had no answer to some try is never said to be lost for sure (it may wait there for its user)
{
    auto dir = scratch("doubt");
    scope (exit) remove(dir);
    auto clock = clockAt();
    size_t kept;
    long expires;
    enum doubt = "It may have arrived all the same";
    void send(string id, bool uncertain, long lifetime = day)
    {
        assert(enqueue(dir, "there", "perf", message("sess-a", id), lifetime, "x", expires, uncertain) is null);
    }
    string told()
    {
        auto lost = takeOutcomes(dir, "sess-a");
        return lost.length ? outcomeText(lost) : null;
    }
    // Discarded once the try is over, and expired.
    send("m1", true);
    clock.advance(leaseSeconds.seconds);
    assert(discard(dir, "there", kept) == 1);
    auto text = told();
    assert(text.canFind(doubt) && text.canFind("may not have arrived.") && !text.canFind("No reply will come"), text);
    send("m2", true, 3600);
    clock.advance(2.hours);
    assert(tend(dir, "sess-a", (string) => true));
    assert(told().canFind(doubt));
    // Its session has ended there meanwhile, but gets it when resumed.
    send("m3", true);
    settle(dir, "there", lease(dir, "there"), [Delivery(Status.notRunning, "no such session")], Delivery.init);
    assert(told().canFind(doubt));
    // The batch's answer was lost, or whoever sent it ended.
    foreach (ended; [false, true])
    {
        send("m4", false);
        auto batch = lease(dir, "there");
        if (!ended) settle(dir, "there", batch, null, Delivery(Status.unreachable, "lost", true, true));
        clock.advance(leaseSeconds.seconds);
        assert(discard(dir, "there", kept) == 1);
        if (!ended) { assert(told().canFind(doubt)); continue; }
        // The log says so too.
        clock.advance(61.seconds);
        assert(!tend(dir, "sess-z", (string) => false) && readOwnSmall(fileIn(dir, "undelivered.log")).canFind(doubt));
    }
    // Every try answered: sure. Both kinds in one report: each is told apart.
    send("m5", false);
    settle(dir, "there", lease(dir, "there"), [Delivery(Status.refused, "inbox full", true)], Delivery.init);
    settle(dir, "there", lease(dir, "there"), [Delivery(Status.refused, "declined")], Delivery.init);
    send("m6", true);
    clock.advance(leaseSeconds.seconds);
    assert(discard(dir, "there", kept) == 1);
    text = told();
    assert(text.canFind("2 messages you sent to other machines did not arrive, or may not have.") && text.count(doubt) == 1, text);
}

unittest // a taken message is kept until it is read; one whose sender got no answer is not taken up
{
    import std.file : remove_ = remove;
    auto dir = scratch("taken");
    scope (exit) remove(dir);
    auto clock = clockAt();
    PeerMessage kept(string id) { auto m = message("sess-a@laptop", id); m.keep = day; return m; }
    string file;
    assert(remember(dir, [kept("m1"), kept("m2")], "sess-t", file).isSome && file.length);
    auto t = takenIn(dir);
    assert(t.length == 1 && t[0].session == "sess-t" && takenName(dir, t[0]) == file);
    clock.advance(1.hours);
    auto back = loadTaken(dir, t[0]).messages;
    assert(back.length == 2 && back[1].messageId == "m2" && back[0].age == 3600);
    moveSession(dir, "sess-t", "sess-u");
    assert(takenIn(dir)[0].session == "sess-u");
    t[0].until = 0;
    giveUpTaken(dir, t[0]);
    assert(takenIn(dir).length == 1, "whoever still sees the old name leaves it alone");
    // Its session never came back: logged, once.
    clock.advance(24.hours);
    assert(!tend(dir, "sess-z", (string) => false) && !takenIn(dir).length);
    assert(readOwnSmall(fileIn(dir, "undelivered.log")).canFind("sess-u"));
    assert(remember(dir, [kept("m3")], "sess-t", file).isSome);
    remove_(fileIn(dir, "seen.ids")); // as if it ended before writing that
    assert(loadTaken(dir, takenIn(dir)[0]).empty);
    forget(file);
    assert(!takenIn(dir).length);
}

unittest // unread messages come back in the order they were taken, whatever their lifetimes
{
    import std.array : array;
    auto dir = scratch("sequence");
    scope (exit) remove(dir);
    auto clock = clockAt();
    string file;
    foreach (i, hours; [25, 2, 9])
    {
        auto m = message("sess-a@laptop", format("m%s", i));
        m.keep = hours * 3600;
        assert(remember(dir, [m], "sess-t", file).isSome);
    }
    assert(takenIn(dir).map!(t => loadTaken(dir, t).messages[0].messageId.idup).array == ["m0", "m1", "m2"]);
}

unittest // a receipt is for one session's file: another's, left by a crash, is not taken up
{
    import std.file : readText, remove_ = remove, write;
    auto dir = scratch("receipt");
    scope (exit) remove(dir);
    auto clock = clockAt();
    auto m = message("sess-a@laptop", "m1");
    m.keep = day;
    string a, b;
    assert(remember(dir, [m], "sess-a", a).isSome);
    remove_(fileIn(dir, "seen.ids")); // sess-a ended before writing that
    const left = takenIn(dir)[0];
    immutable was = readText(fileIn(dir, left.name));
    assert(remember(dir, [m], "sess-b", b).isSome);
    assert(takenIn(dir).length == 1 && takenIn(dir)[0].session == "sess-b", "the leftover is removed");
    // And if it were still there, only sess-b has the message.
    write(fileIn(dir, left.name), was);
    foreach (t; takenIn(dir)) assert(loadTaken(dir, t).empty == (t.session == "sess-a"));
    forget(a);
    assert(takenIn(dir).length == 1 && !loadTaken(dir, takenIn(dir)[0]).empty, "forgetting one leaves the other");
}

unittest // a report is on disk until it is read, and is told once after a crash half way
{
    import std.file : readText, write;
    auto dir = scratch("journal");
    scope (exit) remove(dir);
    auto clock = clockAt();
    size_t kept;
    assert(put(dir, "m1") is null && discard(dir, "there", kept) == 1);
    immutable before = readText(queueFile(dir, "there"));
    string file;
    assert(takeOutcomes(dir, "sess-a", size_t.max, file).length == 1 && !queuedMachines(dir).length);
    const t = takenIn(dir)[0];
    assert(takenName(dir, t) == file && t.session == "sess-a");
    // Another message taken here doesn't mistake it for a leftover.
    auto m = message("sess-x@laptop", "x");
    m.keep = 3 * day;
    string other;
    assert(remember(dir, [m], "sess-t", other).isSome && takenIn(dir).length == 2);
    write(queueFile(dir, "there"), before); // as if it had ended before that was saved
    auto k = loadTaken(dir, t);
    assert(k.outcomes.length == 1 && k.machine == "there");
    assert(finishReport(dir, k) && !queuedMachines(dir).length && finishReport(dir, k));
    // Nobody resumes it: logged, once.
    clock.advance(25.hours);
    foreach (_; 0 .. 2) assert(!tend(dir, "sess-z", (string) => false));
    immutable log = readOwnSmall(fileIn(dir, "undelivered.log"));
    assert(log.count("session sess-a to perf@there") == 1 && takenIn(dir).length == 1, log);
}

unittest // an outcome that a crash left in the queue as well as in its report is told or logged once
{
    import std.file : readText, write;
    auto dir = scratch("owner");
    scope (exit) remove(dir);
    auto clock = clockAt();
    size_t kept;
    assert(put(dir, "m1") is null && discard(dir, "there", kept) == 1);
    immutable before = readText(queueFile(dir, "there"));
    string file;
    assert(takeOutcomes(dir, "sess-a", size_t.max, file).length == 1);
    write(queueFile(dir, "there"), before); // as if it had ended before that was saved
    assert(!takeOutcomes(dir, "sess-a").length, "its report is still to be read");
    clock.advance(61.seconds);
    assert(!tend(dir, "sess-z", (string) => false) && !queuedMachines(dir).length);
    assert(!readOwnSmall(fileIn(dir, "undelivered.log")).length, "the report has it");
    clock.advance(25.hours);
    foreach (_; 0 .. 2) assert(!tend(dir, "sess-z", (string) => false));
    assert(readOwnSmall(fileIn(dir, "undelivered.log")).count("session sess-a") == 1 && !takenIn(dir).length);
}

unittest // a report's owner is told by its name: no other unread input is read to find it
{
    auto dir = scratch("unrelated");
    scope (exit) remove(dir);
    auto clock = clockAt();
    size_t kept;
    assert(put(dir, "m1") is null && discard(dir, "there", kept) == 1);
    immutable same = `{"machine":"there","outcomes":[{"id":"m1"}],"messages":[]}`;
    replaceOwnSmall(fileIn(dir, Taken("0123456789abcdef", 1, now + day, "sess-t").name), same);
    replaceOwnSmall(fileIn(dir, Taken("0123456789abcdeb", 2, now + day, "s.recovered-1", "elsewhere").name), same);
    replaceOwnSmall(fileIn(dir, "0123456789abcdec-3-9999999999-sess-t.UP.report"), same);
    assert(takenIn(dir).length == 2 && takenIn(dir)[1].session == "s.recovered-1" && takenIn(dir)[1].machine == "elsewhere");
    assert(loadTaken(dir, takenIn(dir)[0]).empty, "messages only");
    assert(loadTaken(dir, takenIn(dir)[1]).outcomes.length == 1);
    takenReads = 0;
    string file;
    assert(takeOutcomes(dir, "sess-a", size_t.max, file).length == 1 && !takenReads);
    assert(put(dir, "m2") is null && discard(dir, "there", kept) == 1 && !takenReads);
    { auto q = Queue.open(dir, "there"); }
    assert(takenReads == 1, "its own machine's report only");
}

version (unittest) private void retire(string dir, immutable(Taken)[] all)
{
    foreach (t; all) giveUpTaken(dir, t);
}

unittest // a planted file is removed alone, whatever its name says, and can't hide a new one
{
    auto dir = scratch("names");
    scope (exit) remove(dir);
    auto clock = clockAt();
    PeerMessage taken(string id)
    {
        auto m = message("sess-a@laptop", id);
        m.keep = day;
        return m;
    }
    string file, other;
    assert(remember(dir, [taken("m1")], "sess-t", file).isSome);
    const mine = takenIn(dir)[0];
    void plant(string name) { assert(replaceOwnSmall(fileIn(dir, name), "{}")); }
    // A pattern for a token, the token of another file, and numbers that are
    // not written as we write them.
    foreach (token; ["****************", "????????????????", "[0-9a-f]*[0-9a-f]", "0123456789ABCDEF", mine.token])
        plant(token ~ "-3-1-sess-z.evil.report");
    plant("0123456789abcdef-+3-01-sess-z.evil.report");
    assert(takenIn(dir).length == 2, "only the one with a token");
    assert(!tend(dir, "sess-y", (string) => false));
    assert(takenIn(dir) == [mine] && !loadTaken(dir, mine).empty, "the message is still there");
    // One that claims the last place leaves room for the next.
    plant(Taken("0123456789abcdef", long.max, now + day, "sess-z", "evil").name);
    assert(remember(dir, [taken("m2")], "sess-t", other).isSome);
    assert(takenIn(dir).length == 3 && takenIn(dir).any!(t => takenName(dir, t) == other && !loadTaken(dir, t).empty));
    forget(file);
    assert(takenIn(dir).length == 2 && !takenIn(dir).canFind(mine));
}

unittest // a round stops when its time is over, and the next goes on
{
    auto dir = scratch("rounds");
    scope (exit) remove(dir);
    auto clock = clockAt();
    size_t kept;
    foreach (id; ["m1", "m2", "m3"])
    {
        string file;
        assert(put(dir, id) is null && discard(dir, "there", kept) == 1);
        assert(takeOutcomes(dir, "sess-a", size_t.max, file).length == 1);
    }
    clock.advance(48.hours);
    foreach (left; [2, 1, 0])
    {
        tend(dir, "sess-z", (string) => false, Duration.zero);
        assert(takenIn(dir).length == left);
    }
    assert(readOwnSmall(fileIn(dir, "undelivered.log")).count("session sess-a to perf@there") == 3);
}

unittest // two sessions that give up the same reports at once log each of them once
{
    import nano.safeio : spawn;
    import std.conv : to;
    auto dir = scratch("retire");
    scope (exit) remove(dir);
    size_t kept;
    enum n = 12;
    foreach (i; 0 .. n)
    {
        string file;
        assert(put(dir, i.to!string) is null && discard(dir, "there", kept) == 1);
        assert(takeOutcomes(dir, "sess-a", size_t.max, file).length == 1);
    }
    immutable(Taken)[] all;
    foreach (t; takenIn(dir)) all ~= t;
    auto a = spawn(&retire, dir, all), b = spawn(&retire, dir, all);
    a.join();
    b.join();
    assert(!takenIn(dir).length);
    assert(readOwnSmall(fileIn(dir, "undelivered.log")).count("session sess-a to perf@there") == n);
}

unittest // a session that goes by another id hears of what it sent before, wherever that is kept
{
    auto dir = scratch("renamed");
    scope (exit) remove(dir);
    auto clock = clockAt();
    size_t kept;
    string file;
    moveSession(dir, "sess-a", "sess-z"); // nothing there yet
    assert(put(dir, "m1") is null && discard(dir, "there", kept) == 1);
    assert(takeOutcomes(dir, "sess-a", size_t.max, file).length == 1); // unread
    assert(put(dir, "m2") is null && discard(dir, "there", kept) == 1); // an outcome
    assert(put(dir, "m3") is null && put(dir, "m4", "hi", "sess-b") is null); // waiting
    moveSession(dir, "sess-a", "sess-a.recovered-1");
    assert(takenIn(dir)[0].session == "sess-a.recovered-1" && takenIn(dir)[0].machine == "there");
    assert(discard(dir, "there", kept) == 2);
    assert(!takeOutcomes(dir, "sess-a").length && takeOutcomes(dir, "sess-a.recovered-1").length == 2);
    assert(takeOutcomes(dir, "sess-b").length == 1, "another's stay its own");
}

unittest // two messages just alike: the report of one leaves the other's outcome
{
    auto dir = scratch("alike");
    scope (exit) remove(dir);
    auto clock = clockAt();
    size_t kept;
    assert(put(dir, "m1") is null && put(dir, "m2") is null && discard(dir, "there", kept) == 2);
    immutable one = outcomeText(load(dir, "there").outcomes[0 .. 1]).length + 10;
    string file;
    assert(takeOutcomes(dir, "sess-a", one, file).length == 1);
    // It is resumed before it read that, and the other is still to be told.
    assert(finishReport(dir, loadTaken(dir, takenIn(dir)[0])));
    auto rest = takeOutcomes(dir, "sess-a");
    assert(rest.length == 1 && rest[0].id == "m2");
}

unittest // a planted link in place of the directory: nothing behind it is renamed
{
    import std.file : exists, mkdirRecurse, symlink, write;
    import std.path : buildPath;
    auto dir = scratch("planted");
    scope (exit) remove(dir);
    immutable outside = buildPath(dir, "outside"), name = Taken("0123456789abcdef", 1, day, "sess-t").name;
    mkdirRecurse(outside);
    write(buildPath(outside, name), "x");
    symlink(outside, buildPath(dir, "remotes"));
    assert(takenIn(dir).length == 1);
    moveSession(dir, "sess-t", "sess-u");
    assert(buildPath(outside, name).exists);
}

unittest // an edit is kept with the input, and refused when it can't be
{
    import std.array : replicate;
    import std.file : write;
    auto dir = scratch("edit");
    scope (exit) remove(dir);
    auto clock = clockAt();
    auto m = message("sess-a@laptop", "m1");
    m.keep = day;
    string file;
    assert(remember(dir, [m], "sess-t", file).isSome);
    assert(editTaken(file, "é\nnew") && loadTaken(dir, takenIn(dir)[0]).edited == "é\nnew");
    moveSession(dir, "sess-t", "sess-u");
    assert(editTaken(file, "newer") && takenIn(dir).length == 1);
    assert(!editTaken(file, "x".replicate(maxWaitingBytes + 1)));
    const k = loadTaken(dir, takenIn(dir)[0]);
    assert(k.edited == "newer" && k.messages.length == 1);
    write(fileIn(dir, takenIn(dir)[0].name), "junk");
    assert(!editTaken(file, "x"));
    forget(file);
    assert(editTaken(file, "x") && !takenIn(dir).length && editTaken(null, "x"));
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
