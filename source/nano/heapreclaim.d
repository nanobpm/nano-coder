/// Hands freed GC heap back to the OS at a quiet point (issue #431).
///
/// druntime returns an empty pool to the OS (`GC.minimize`) only after a
/// collection a large allocation triggers, or when memory runs low, so a
/// session that once grew (a resume, a large tool output) kept that
/// high-water mark for days. The agent calls `HeapReclaim.atQuietPoint` when
/// a turn ends: it collects and minimizes, throttled so it costs nothing on
/// hot paths, and reports `GC.stats` for the session log's `turn_end` record.
module nano.heapreclaim;
@safe:

import core.time : Duration, MonoTime, minutes, seconds;
import nano.option : NotNull;
import nano.safeio : Locked;

/// The GC heap at a quiet point: live bytes and free bytes the GC still holds.
struct HeapStats
{
    /// Bytes in live (or not yet collected) allocations.
    size_t used;
    /// Bytes in pools the GC holds but has not handed out.
    size_t free;

    /// The heap the process holds: `used + free`.
    size_t total() const pure nothrow @nogc { return used + free; }
}

/// When a reclaim is due. Pure: the caller passes the clock and heap size.
struct ReclaimThrottle
{
    /// Growth (bytes) of the heap since the last reclaim that makes another due.
    size_t minGrowth = 4 << 20;
    /// Minimum time between reclaims, so back-to-back turns (of this agent
    /// or of sub-agents sharing the process) don't each pay a collection.
    Duration minInterval = 30.seconds;
    /// After this long, a heap of at least `minGrowth` is reclaimed again even
    /// without growth: garbage freed since the last reclaim stays counted as
    /// `used` until a collection, so a shrinking live set is invisible to the
    /// growth check. Bounds the retained high-water mark.
    Duration retryInterval = 10.minutes;

    private bool ran;
    private MonoTime lastAt;
    private size_t heapAfter;

    /// Whether to reclaim at `now` with the GC heap at `heap` bytes: at most
    /// once per `minInterval`, and only when the heap grew by `minGrowth`
    /// since the last reclaim left it or `retryInterval` passed.
    bool due(MonoTime now, size_t heap) const pure nothrow @nogc
    {
        if (heap < minGrowth) return false;
        if (!ran) return true;
        if (now - lastAt < minInterval) return false;
        return heap >= heapAfter + minGrowth || now - lastAt >= retryInterval;
    }

    /// Reserve a reclaim starting at `now` (so a concurrent caller sees it as
    /// recent); `record` sets the heap it left.
    void start(MonoTime now) pure nothrow @nogc
    {
        ran = true;
        lastAt = now;
    }

    /// Record that the last reclaim left the heap at `heap` bytes.
    void record(size_t heap) pure nothrow @nogc { heapAfter = heap; }
}

/// The current GC heap.
HeapStats heapStats() nothrow @nogc
{
    import core.memory : GC;
    auto s = GC.stats;
    return HeapStats(s.usedSize, s.freeSize);
}

/// Throttled `GC.collect` + `GC.minimize` at a quiet point. A collection
/// pauses the whole process, so every agent (sub-agents too) shares one
/// throttle: copies of a `HeapReclaim` share its state.
struct HeapReclaim
{
    private NotNull!(shared Locked!ReclaimThrottle) state;

    /// The process-wide reclaimer every agent uses.
    static HeapReclaim process()
    {
        import core.atomic : atomicLoad;
        return HeapReclaim(NotNull!(shared Locked!ReclaimThrottle)(atomicLoad(processState)));
    }

    /// A private reclaimer with `throttle` (for tests).
    static HeapReclaim make(ReclaimThrottle throttle = ReclaimThrottle.init)
    {
        return HeapReclaim(NotNull!(shared Locked!ReclaimThrottle)(new shared Locked!ReclaimThrottle(throttle)));
    }

    /// Reclaim if due, and return the heap afterwards (unchanged when not due).
    /// Returns whether it ran through `ran`.
    HeapStats atQuietPoint(out bool ran)
    {
        import core.memory : GC;
        import nano.clock : monoNow;
        auto now = monoNow;
        auto before = heapStats;
        ran = state.update((ref ReclaimThrottle t) {
            if (!t.due(now, before.total)) return false;
            t.start(now);
            return true;
        });
        if (!ran) return before;
        // Outside the lock: a collection stops the world anyway.
        GC.collect();
        GC.minimize();
        auto after = heapStats;
        state.update((ref ReclaimThrottle t) { t.record(after.total); });
        return after;
    }

    /// As above, ignoring whether it ran.
    HeapStats atQuietPoint()
    {
        bool ran;
        return atQuietPoint(ran);
    }
}

private shared Locked!ReclaimThrottle processState;

shared static this()
{
    processState = new shared Locked!ReclaimThrottle(ReclaimThrottle.init);
}

unittest // the throttle: per interval, only after growth or a retry interval
{
    ReclaimThrottle t;
    t.minGrowth = 100;
    t.minInterval = 10.seconds;
    t.retryInterval = 100.seconds;
    auto t0 = MonoTime.zero + 1.seconds;
    assert(!t.due(t0, 50), "a small heap is left alone");
    assert(t.due(t0, 500));
    t.start(t0);
    t.record(200);
    assert(!t.due(t0 + 5.seconds, 10_000), "throttled by the interval");
    assert(!t.due(t0 + 60.seconds, 250), "the heap hasn't grown enough");
    assert(t.due(t0 + 60.seconds, 300));
}

unittest // a shrinking live set with an unchanged total heap is retried
{
    ReclaimThrottle t;
    t.minGrowth = 100;
    t.minInterval = 10.seconds;
    t.retryInterval = 100.seconds;
    auto t0 = MonoTime.zero + 1.seconds;
    t.start(t0);
    t.record(1000);
    assert(!t.due(t0 + 50.seconds, 1000));
    assert(t.due(t0 + 100.seconds, 1000), "bounded retry without growth");
    assert(!t.due(t0 + 100.seconds, 50), "but never for a small heap");
}

unittest // reclaim runs at the quiet point under a fake clock, throttled
{
    import nano.clock : FakeClock;
    import std.datetime : SysTime, UTC;
    auto clock = FakeClock.install(SysTime(0, UTC()));
    ReclaimThrottle t;
    t.minGrowth = 0;
    t.minInterval = 30.seconds;
    auto r = HeapReclaim.make(t);
    bool ran;
    auto s = r.atQuietPoint(ran);
    assert(ran);
    assert(s.total > 0);
    r.atQuietPoint(ran);
    assert(!ran, "within the interval");
    clock.advance(31.seconds);
    r.atQuietPoint(ran);
    assert(ran);
}

unittest // copies share one throttle, as agents and sub-agents do
{
    import nano.clock : FakeClock;
    import std.datetime : SysTime, UTC;
    auto clock = FakeClock.install(SysTime(0, UTC()));
    ReclaimThrottle t;
    t.minGrowth = 0;
    auto parent = HeapReclaim.make(t);
    auto child = parent;
    bool ran;
    parent.atQuietPoint(ran);
    assert(ran);
    child.atQuietPoint(ran);
    assert(!ran, "a sub-agent can't collect again within the interval");
}
