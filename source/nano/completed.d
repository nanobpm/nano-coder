/// The cache of completed inputs (issue #312): finished turns by input id, so
/// a redelivered input returns its recorded response instead of running the
/// turn again. Bounded in bytes; evicted ids are remembered in a fixed-size
/// filter so the agent can read them back from the session log. Kept apart
/// from the agent loop so its bookkeeping is testable without one; it does
/// no I/O.
module nano.completed;
@safe:
pure:

import std.json : JSONValue;
import nano.arith : saturatingSub;
import nano.option : Option;

/// Bytes of recent final responses an agent keeps for idempotent
/// redelivery (issue #312); older ones are read back from the session log.
enum size_t completedMaxBytes = 1024 * 1024;

/// A fixed-size Bloom filter of evicted completed-input ids (issue #312):
/// its memory is constant however many turns a session evicts. `mayContain`
/// has no false negatives; a false positive is harmless (a log lookup).
struct EvictedIds
{
    private enum words = 4_096; // 32 KiB, 262_144 bits
    private ulong[] bits;

    private static size_t[2] slots(string id) pure nothrow @nogc
    {
        immutable h = hashOf(id);
        immutable g = hashOf(id, 0x9E37_79B9_7F4A_7C15UL) | 1;
        return [h % (words * 64), (h + g) % (words * 64)];
    }

    /// Record `id` as evicted.
    void add(string id) pure nothrow
    {
        if (bits.length == 0) bits = new ulong[words];
        foreach (s; slots(id)) bits[s / 64] |= 1UL << (s % 64);
    }

    /// Whether `id` may have been evicted (never false for an added id).
    bool mayContain(string id) const pure nothrow @nogc
    {
        if (bits.length == 0) return false;
        foreach (s; slots(id)) if (!(bits[s / 64] & (1UL << (s % 64)))) return false;
        return true;
    }

    /// The bytes the filter holds: constant once anything was added.
    size_t byteSize() const pure nothrow @nogc => bits.length * ulong.sizeof;
}

unittest
{
    import std.conv : to;
    EvictedIds e;
    assert(!e.mayContain("x") && e.byteSize == 0);
    foreach (i; 0 .. 20_000) e.add("in-" ~ i.to!string);
    immutable size = e.byteSize;
    foreach (i; 0 .. 20_000) assert(e.mayContain("in-" ~ i.to!string));
    foreach (i; 20_000 .. 40_000) e.add("in-" ~ i.to!string);
    assert(e.byteSize == size && size <= 32 * 1024);
}

/// Finished turns by input id, bounded by `completedCap` bytes.
struct CompletedCache
{
    /// Finished turns by input id (see `Restored.completed`): redelivering
    /// one returns the recorded response without re-running the turn.
    string[string] completedInputs;
    /// The stop reason of a finished turn that did not end normally.
    string[string] completedStops;
    /// The `report_outcome` a finished turn recorded, if any.
    JSONValue[string] completedOutcomes;
    /// The ids in `completedInputs`, oldest first, and the bytes their
    /// responses hold: past `completedMaxBytes` the oldest are evicted
    /// (issue #312).
    string[] completedOrder;
    /// The bytes `completedInputs` is charged for (`completedCost`).
    size_t completedBytes;
    /// The byte cap on `completedInputs` (tests lower it).
    size_t completedCap = completedMaxBytes;
    /// Ids evicted from `completedInputs`, as a fixed-size Bloom filter so
    /// it never grows with the session: redelivering one reads its response
    /// back from the session log's `turn_end` record. A false positive only
    /// costs a log scan that finds nothing; the turn then runs normally.
    EvictedIds completedEvicted;

    /// Record a finished turn: its response, its stop reason when it did not
    /// end normally, and its outcome if any; then evict past the cap.
    /// `canEvict` is whether a session log exists to read evicted ids back.
    void record(string id, string response, Option!string stop, Option!JSONValue outcome, bool canEvict) pure
    {
        rememberCompleted(id, response);
        completedStops.remove(id);
        foreach (s; stop) completedStops[id] = s;
        completedOutcomes.remove(id);
        foreach (o; outcome) completedOutcomes[id] = o;
        evictCompleted(canEvict);
    }

    /// Settle entries loaded from a restored session (assigned as a struct
    /// literal, as the pure core takes no mutable arguments): recompute the byte
    /// total, reset the evicted filter, replace an order that doesn't match
    /// the entries (a hand-built `Restored`) with any order, then evict.
    void settleRestored(bool canEvict) pure
    {
        completedEvicted = EvictedIds.init;
        if (completedOrder.length != completedInputs.length) completedOrder = completedInputs.keys;
        completedBytes = 0;
        foreach (k, v; completedInputs) completedBytes += completedCost(k, v);
        evictCompleted(canEvict);
    }

    /// Forget every entry and the evicted filter, as a new session must not
    /// answer from the previous one's cache (issue #248). The cap stays.
    void clear() pure nothrow
    {
        completedInputs = null;
        completedStops = null;
        completedOutcomes = null;
        completedOrder = null;
        completedBytes = 0;
        completedEvicted = EvictedIds.init;
    }

    /// Record `response` as input `id`'s, oldest-first for eviction.
    private void rememberCompleted(string id, string response) pure
    {
        if (auto old = id in completedInputs) completedBytes = saturatingSub(completedBytes, completedCost(id, *old));
        else completedOrder ~= id;
        completedInputs[id] = response;
        completedBytes += completedCost(id, response);
    }

    /// What one completed entry counts against `completedCap`: its response,
    /// its id (held as a key and in `completedOrder`) and a fixed charge for
    /// the map/order metadata, so even empty responses are bounded.
    static size_t completedCost(string id, string response) pure nothrow @nogc
    {
        return response.length + 2 * id.length + 64;
    }

    /// Drop the oldest completed responses past `completedCap` (the
    /// newest is always kept); their ids stay redeliverable from the log.
    private void evictCompleted(bool canEvict) pure
    {
        // Without a session log an evicted response could not be read back,
        // and a redelivered input would run (and repeat side effects) again.
        if (!canEvict) return;
        size_t drop;
        while (completedBytes > completedCap && drop + 1 < completedOrder.length)
        {
            auto id = completedOrder[drop++];
            if (auto r = id in completedInputs) completedBytes = saturatingSub(completedBytes, completedCost(id, *r));
            completedInputs.remove(id);
            completedStops.remove(id);
            completedOutcomes.remove(id);
            completedEvicted.add(id);
        }
        // A fresh array: a front slice would keep growing its old block.
        if (drop) completedOrder = completedOrder[drop .. $].dup;
    }
}

version (unittest)
{
    private enum Option!string noStop = Option!string.init;
    private enum Option!JSONValue noOutcome = Option!JSONValue.init;
}

// Without a session log nothing is evicted, however far past the cap.
unittest
{
    import nano.option : some;
    import std.array : replicate;
    CompletedCache c;
    c.completedCap = 100;
    foreach (id; ["a", "b", "c"]) c.record(id, "x".replicate(200), noStop, noOutcome, false);
    assert(c.completedInputs.length == 3 && c.completedOrder.length == 3);
    assert(!c.completedEvicted.mayContain("a") && c.completedBytes > c.completedCap);
}

// With a log the oldest go first; the newest stays even over the cap.
unittest
{
    import nano.option : some;
    import std.array : replicate;
    CompletedCache c;
    c.completedCap = 100;
    c.record("a", "short", some("max_tokens"), some(JSONValue(1)), true);
    c.record("b", "x".replicate(500), noStop, noOutcome, true);
    assert(c.completedInputs.keys == ["b"] && c.completedOrder == ["b"]);
    assert("a" !in c.completedStops && "a" !in c.completedOutcomes);
    assert(c.completedEvicted.mayContain("a") && !c.completedEvicted.mayContain("b"));
    assert(c.completedBytes == CompletedCache.completedCost("b", "x".replicate(500)));
}

// Recording an id again replaces its response, charge, stop and outcome,
// and keeps its place in the order.
unittest
{
    import nano.option : some;
    import std.array : replicate;
    CompletedCache c;
    c.record("a", "one", some("max_tokens"), some(JSONValue(1)), true);
    c.record("b", "two", noStop, noOutcome, true);
    c.record("a", "longer", noStop, noOutcome, true);
    assert(c.completedOrder == ["a", "b"] && c.completedInputs["a"] == "longer");
    assert("a" !in c.completedStops && "a" !in c.completedOutcomes);
    assert(c.completedBytes == CompletedCache.completedCost("a", "longer") + CompletedCache.completedCost("b", "two"));
}

// The order is a fresh array after an eviction, not a slice of the old one.
unittest
{
    import nano.option : some;
    import std.array : replicate;
    CompletedCache c;
    c.completedCap = 200;
    foreach (id; ["a", "b", "c"]) c.record(id, "x".replicate(100), noStop, noOutcome, false);
    c.completedOrder.reserve(16);
    c.record("d", "x".replicate(100), noStop, noOutcome, true);
    assert(c.completedOrder == ["d"]);
    // A front slice would share the reserved block and have no room to grow
    // in place; a fresh array owns its block.
    assert(c.completedOrder.capacity > 0);
}

// Restoring recomputes the bytes, resets the filter, accepts a missing
// order, then evicts.
unittest
{
    import nano.option : some;
    import std.array : replicate;
    CompletedCache c;
    c.completedEvicted.add("old");
    c = CompletedCache(["a": "r1", "b": "r2"], ["a": "max_tokens"], null, null, 12_345, 7, c.completedEvicted);
    c.settleRestored(false);
    assert(c.completedCap == 7);
    assert(!c.completedEvicted.mayContain("old") && c.completedOrder.length == 2);
    assert(c.completedBytes == CompletedCache.completedCost("a", "r1") + CompletedCache.completedCost("b", "r2"));
    c.completedCap = 1;
    c = CompletedCache(["a": "r1", "b": "r2"], ["a": "max_tokens"], null, ["a", "b"], 0, 1);
    c.settleRestored(true);
    assert(c.completedOrder == ["b"] && "a" !in c.completedStops && c.completedEvicted.mayContain("a"));
}

// Clearing drops the entries and the filter but keeps the cap.
unittest
{
    import nano.option : some;
    import std.array : replicate;
    CompletedCache c;
    c.completedCap = 1;
    c.record("a", "r", some("cancelled"), some(JSONValue(1)), true);
    c.record("b", "r", noStop, noOutcome, true);
    c.clear();
    assert(c.completedInputs.length == 0 && c.completedStops.length == 0 && c.completedOutcomes.length == 0);
    assert(c.completedOrder.length == 0 && c.completedBytes == 0 && !c.completedEvicted.mayContain("a"));
    assert(c.completedCap == 1);
}
