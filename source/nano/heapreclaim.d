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

import core.time : Duration, MonoTime, seconds;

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
    /// Minimum time between reclaims, so back-to-back automatic turns don't
    /// each pay a full collection.
    Duration minInterval = 30.seconds;

    private ulong lastTurn;
    private bool ran;
    private MonoTime lastAt;
    private size_t heapAfter;

    /// Whether to reclaim at the end of turn `turn` (a counter that rises
    /// once per turn) at `now`, with the GC heap at `heap` bytes: at most
    /// once per turn and per `minInterval`, and only when the heap grew by
    /// `minGrowth` since the last reclaim left it.
    bool due(ulong turn, MonoTime now, size_t heap) const pure nothrow @nogc
    {
        if (!ran) return heap >= minGrowth;
        if (turn == lastTurn) return false;
        if (now - lastAt < minInterval) return false;
        return heap >= heapAfter + minGrowth;
    }

    /// Record a reclaim at the end of turn `turn` that left the heap at `heap` bytes.
    void record(ulong turn, MonoTime now, size_t heap) pure nothrow @nogc
    {
        ran = true;
        lastTurn = turn;
        lastAt = now;
        heapAfter = heap;
    }
}

/// The current GC heap.
HeapStats heapStats() nothrow @nogc
{
    import core.memory : GC;
    auto s = GC.stats;
    return HeapStats(s.usedSize, s.freeSize);
}

/// Throttled `GC.collect` + `GC.minimize` at the end of a turn.
struct HeapReclaim
{
    /// The throttle (tests shrink its thresholds).
    ReclaimThrottle throttle;
    /// How many reclaims ran (for tests and diagnostics).
    size_t runs;

    /// At the end of turn `turn`: reclaim if due, and return the heap
    /// afterwards (unchanged when not due) for the `turn_end` record.
    HeapStats atQuietPoint(ulong turn) nothrow
    {
        import core.memory : GC;
        import nano.clock : monoNow;
        auto now = monoNow;
        auto before = heapStats;
        if (!throttle.due(turn, now, before.total)) return before;
        GC.collect();
        GC.minimize();
        runs++;
        auto after = heapStats;
        throttle.record(turn, now, after.total);
        return after;
    }
}

unittest // the throttle: once per turn, per interval, and only after growth
{
    ReclaimThrottle t;
    t.minGrowth = 100;
    t.minInterval = 10.seconds;
    auto t0 = MonoTime.zero + 1.seconds;
    assert(!t.due(1, t0, 50), "a small heap is left alone");
    assert(t.due(1, t0, 500));
    t.record(1, t0, 200);
    assert(!t.due(1, t0 + 60.seconds, 10_000), "at most once per turn");
    assert(!t.due(2, t0 + 5.seconds, 10_000), "throttled by the interval");
    assert(!t.due(2, t0 + 60.seconds, 250), "the heap hasn't grown enough");
    assert(t.due(2, t0 + 60.seconds, 300));
}

unittest // reclaim runs at the quiet point under a fake clock, throttled
{
    import nano.clock : FakeClock;
    import std.datetime : SysTime, UTC;
    auto clock = FakeClock.install(SysTime(0, UTC()));
    HeapReclaim r;
    r.throttle.minGrowth = 0;
    r.throttle.minInterval = 30.seconds;
    auto s = r.atQuietPoint(1);
    assert(r.runs == 1);
    assert(s.total > 0);
    r.atQuietPoint(1);
    assert(r.runs == 1, "same turn");
    r.atQuietPoint(2);
    assert(r.runs == 1, "within the interval");
    clock.advance(31.seconds);
    r.atQuietPoint(3);
    assert(r.runs == 2);
}
