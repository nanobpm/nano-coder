/// Memory-seconds of a foreground command tree (issue #601).
///
/// Peak RSS (`wait4`'s `maxRssBytes`) cannot tell a brief spike from
/// sustained load. While a foreground bash command runs, its tool samples
/// the summed resident size of every process in the command's tree at a
/// bounded cadence and feeds the samples here, which integrates them over
/// monotonic time with the trapezoid rule. The result goes out as
/// `_meta.resources.memorySample` on ACP; nothing but the aggregate is kept
/// (no sample stream, pids, paths or arguments).
///
/// Honesty rules: a gap longer than `maxGapFactor` intervals (the poll loop
/// stalled, the machine slept) is not integrated and makes the result
/// `partial`; so does a sample that could not read every member, and an
/// unsampled head or tail longer than one gap. Fewer than two samples, or no
/// integrated interval at all, means there is nothing usable: the result is
/// absent rather than a guess. Peak is never multiplied by duration.
module nano.memsample;

@safe:
pure:
nothrow:

import nano.option : Option, some, none, unwrap;

/// One sample: when it was taken (monotonic microseconds since the command
/// started), the summed RSS of the tree's members in bytes, and whether
/// every member could be read.
struct RssSample
{
    long atUs;
    long rssBytes;
    bool complete = true;
}

/// The most bytes of unconsumed samples the sampler thread may queue for
/// the lifecycle loop. If the loop stalls (it never should; it drains every
/// 1-20 ms), the oldest samples are dropped so memory stays bounded.
enum size_t maxQueuedSampleBytes = 4096;

/// The result of `pushBounded`: the new queue and how many old samples
/// were dropped to keep it under the cap.
struct Pushed
{
    RssSample[] queue;
    size_t dropped;
}

/// Append `s` to the unconsumed queue `q`, dropping the oldest samples
/// while the queue would exceed `capBytes` bytes (at least one sample is
/// always kept). The first sample kept after a drop is marked incomplete,
/// so the integrated result is reported `partial` rather than silently
/// bridging the lost readings. The queue is rebuilt, never grown in place,
/// so a stalled consumer can't pin a growing backing array.
Pushed pushBounded(const(RssSample)[] q, RssSample s, size_t capBytes = maxQueuedSampleBytes)
{
    immutable cap = capBytes / RssSample.sizeof > 0 ? capBytes / RssSample.sizeof : 1;
    immutable total = q.length + 1;
    import nano.arith : saturatingSub;
    immutable drop = saturatingSub(total, cap);
    auto r = new RssSample[total - drop];
    r[0 .. $ - 1] = q[drop .. $];
    r[$ - 1] = s;
    if (drop) r[0].complete = false;
    return Pushed(r, drop);
}

unittest // a stalled consumer: the queue stays under its byte cap and counts drops
{
    RssSample[] q;
    size_t dropped;
    foreach (i; 0 .. 100_000)
    {
        auto p = pushBounded(q, RssSample(i, 1, true), 256);
        q = p.queue;
        dropped += p.dropped;
    }
    assert(q.length * RssSample.sizeof <= 256);
    assert(dropped == 100_000 - q.length);
    assert(q[$ - 1].atUs == 99_999 && !q[0].complete);
    auto one = pushBounded(null, RssSample(1, 1, true));
    assert(one.dropped == 0 && one.queue.length == 1 && one.queue[0].complete);
}

/// The reported aggregate, `resources.memorySample` version 1.
struct MemorySample
{
    /// Integral of summed resident bytes over time, in MiB·ms (divide by
    /// 1_024_000 for GiB·s).
    long rssMiBMs;
    /// Milliseconds of the command's run the integral covers.
    long coveredMs;
    long sampleCount;
    /// The configured sampling interval, ms (positive).
    long intervalMs;
    /// Some of the run is not covered, or some member could not be read.
    bool partial;
}

/// A gap longer than this many intervals is skipped, not integrated.
enum long maxGapFactor = 3;
/// A gap longer than this many intervals means a sample was missed.
enum long missedFactor = 2;
/// The largest exact integer a JSON number (an IEEE double) holds.
enum long maxSafeInteger = (1L << 53) - 1;
/// Bytes·µs per MiB·ms.
private enum double bytesUsPerMiBMs = 1024.0 * 1024.0 * 1000.0;

/// Integrates samples as they arrive. Holds a few numbers, never the samples.
struct MemoryIntegrator
{
pure nothrow:
    private long intervalUs;
    private double byteUs = 0;
    private long coveredUs;
    private long count;
    private bool havePrev;
    private RssSample prev;
    private long firstUs;
    private bool partial;

    /// `intervalMs` is the sampling cadence (positive).
    this(long intervalMs)
    {
        intervalUs = intervalMs > 0 ? intervalMs * 1000 : 1000;
    }

    /// The configured interval in ms.
    long intervalMs() const { return intervalUs / 1000; }

    /// Add a sample. Samples out of order (not after the previous one) are
    /// dropped. Negative RSS means no reading was possible: the sample
    /// makes the result partial and no interval touching it is integrated.
    void add(RssSample s)
    {
        if (havePrev && s.atUs <= prev.atUs) return;
        count++;
        immutable unavailable = s.rssBytes < 0;
        if (unavailable || !s.complete) partial = true;
        if (!havePrev) firstUs = s.atUs;
        else
        {
            immutable dt = s.atUs - prev.atUs;
            // A gap past `missedFactor` intervals means at least one sample
            // was missed (normal scheduling jitter stays below it): partial,
            // though still integrated up to `maxGapFactor`.
            if (dt > missedFactor * intervalUs) partial = true;
            if (dt <= maxGapFactor * intervalUs && !unavailable && prev.rssBytes >= 0)
            {
                byteUs += (0.5 * prev.rssBytes + 0.5 * s.rssBytes) * dt;
                coveredUs += dt;
            }
        }
        prev = s;
        havePrev = true;
    }

    /// The aggregate for a run that ended at `endUs` (monotonic µs since
    /// start), or none when no interval was integrated.
    Option!MemorySample finish(long endUs) const
    {
        if (coveredUs <= 0) return Option!MemorySample(none);
        bool p = partial;
        immutable slack = maxGapFactor * intervalUs;
        if (firstUs > slack || endUs - prev.atUs > slack) p = true;
        import std.math : round;
        immutable mib = round(byteUs / bytesUsPerMiBMs);
        return some(MemorySample(clampSafe(mib), clampSafe(coveredUs / 1000), clampSafe(count),
            intervalUs / 1000, p));
    }
}

private long clampSafe(double v)
{
    if (!(v > 0)) return 0;
    import core.math : rndtol;
    return v >= maxSafeInteger ? maxSafeInteger : rndtol(v);
}

private long clampSafe(long v)
{
    return v < 0 ? 0 : v > maxSafeInteger ? maxSafeInteger : v;
}

/// The sampling interval to use for a configured `bash_memory_sample_ms`:
/// 0 or less disables sampling (none), else clamped to [100, 60000] ms so
/// the overhead stays bounded.
Option!long memorySampleIntervalMs(long configured)
{
    if (configured <= 0) return Option!long(none);
    return some(configured < 100 ? 100L : configured > 60_000 ? 60_000L : configured);
}

unittest // varying RSS over irregular intervals integrates by trapezoid, in MiB·ms
{
    enum MiB = 1024L * 1024;
    auto m = MemoryIntegrator(100);
    m.add(RssSample(0, 10 * MiB));
    m.add(RssSample(100_000, 30 * MiB)); // 100 ms at mean 20 MiB = 2000
    m.add(RssSample(150_000, 30 * MiB)); // 50 ms at 30 MiB = 1500
    m.add(RssSample(370_000, 10 * MiB)); // 220 ms at mean 20 MiB = 4400
    auto r = m.finish(370_000).unwrap("covered intervals");
    assert(r.rssMiBMs == 7900, "got wrong integral");
    assert(r.coveredMs == 370 && r.sampleCount == 4 && r.intervalMs == 100);
    assert(r.partial, "the 220 ms gap missed a 100 ms sample");
    // Units: 1 GiB held for 1 s is 1_024_000 MiB·ms.
    auto g = MemoryIntegrator(500);
    g.add(RssSample(0, 1024 * MiB));
    g.add(RssSample(500_000, 1024 * MiB));
    g.add(RssSample(1_000_000, 1024 * MiB));
    assert(g.finish(1_000_000).unwrap("covered").rssMiBMs == 1_024_000);
}

unittest // a spike is not mistaken for sustained load (peak × duration is never used)
{
    enum MiB = 1024L * 1024;
    auto m = MemoryIntegrator(100);
    foreach (i; 0 .. 11) m.add(RssSample(i * 100_000, i == 5 ? 1000 * MiB : 10 * MiB));
    auto r = m.finish(1_000_000).unwrap("covered");
    // 1000 ms at 10 MiB plus two triangles of 100 ms × 990 MiB / 2.
    assert(r.rssMiBMs == 10_000 + 99_000);
    assert(r.rssMiBMs < 1000 * 1000);
}

unittest // samples at 0 and 300 ms on a 100 ms cadence missed two readings
{
    auto m = MemoryIntegrator(100);
    m.add(RssSample(0, 1024 * 1024));
    m.add(RssSample(300_000, 1024 * 1024));
    auto r = m.finish(300_000).unwrap("integrated");
    assert(r.partial && r.coveredMs == 300);
    auto j = MemoryIntegrator(100); // jitter below two intervals is not a miss
    j.add(RssSample(0, 1));
    j.add(RssSample(150_000, 1));
    j.add(RssSample(260_000, 1));
    assert(!j.finish(260_000).unwrap("integrated").partial);
}

unittest // a missed interval is skipped and reported partial
{
    auto m = MemoryIntegrator(100);
    m.add(RssSample(0, 1 << 20));
    m.add(RssSample(100_000, 1 << 20));
    m.add(RssSample(900_000, 1 << 20)); // 800 ms gap > 3 intervals
    m.add(RssSample(1_000_000, 1 << 20));
    auto r = m.finish(1_000_000).unwrap("covered");
    assert(r.coveredMs == 200 && r.rssMiBMs == 200 && r.partial && r.sampleCount == 4);
}

unittest // an unreadable member or an unsampled tail is partial
{
    auto m = MemoryIntegrator(100);
    m.add(RssSample(0, 1 << 20));
    m.add(RssSample(100_000, 1 << 20, false));
    assert(m.finish(100_000).unwrap("covered").partial);
    auto t = MemoryIntegrator(100);
    t.add(RssSample(0, 1 << 20));
    t.add(RssSample(100_000, 1 << 20));
    assert(!t.finish(150_000).unwrap("covered").partial);
    assert(t.finish(2_000_000).unwrap("covered").partial, "a cancelled run's unsampled tail");
    auto h = MemoryIntegrator(100);
    h.add(RssSample(900_000, 1 << 20));
    h.add(RssSample(1_000_000, 1 << 20));
    assert(h.finish(1_000_000).unwrap("covered").partial, "a late first sample");
}

unittest // no samples, one sample or only gaps: absent, not a guess
{
    auto m = MemoryIntegrator(100);
    assert(m.finish(5).isNone);
    m.add(RssSample(0, 1 << 30));
    assert(m.finish(5_000).isNone, "a short command has no interval");
    m.add(RssSample(10_000_000, 1 << 30));
    assert(m.finish(10_000_000).isNone, "a gap only");
}

unittest // out-of-order and negative samples are not integrated
{
    auto m = MemoryIntegrator(100);
    m.add(RssSample(100_000, 1 << 20));
    m.add(RssSample(50_000, 1 << 30));
    m.add(RssSample(200_000, 1 << 20));
    m.add(RssSample(300_000, -1));
    auto r = m.finish(300_000).unwrap("covered");
    assert(r.sampleCount == 3 && r.rssMiBMs == 100 && r.coveredMs == 100 && r.partial);
}

unittest // unavailable readings never integrate as zero usage
{
    auto m = MemoryIntegrator(500);
    m.add(RssSample(0, -1));
    m.add(RssSample(500_000, -1));
    assert(m.finish(500_000).isNone, "two failed enumerations are no measurement");
    auto k = MemoryIntegrator(100);
    k.add(RssSample(0, 1 << 20));
    k.add(RssSample(100_000, -1));
    k.add(RssSample(200_000, 1 << 20));
    k.add(RssSample(300_000, 1 << 20));
    auto r = k.finish(300_000).unwrap("one usable interval");
    assert(r.coveredMs == 100 && r.rssMiBMs == 100 && r.partial);
}

unittest // a run unreadable after its first sample is no measurement
{
    auto m = MemoryIntegrator(100);
    m.add(RssSample(0, 1 << 20));
    foreach (i; 1 .. 6) m.add(RssSample(i * 100_000, -1));
    assert(m.finish(500_000).isNone);
}

unittest // fields stay nonnegative safe integers
{
    auto m = MemoryIntegrator(60_000);
    m.add(RssSample(0, long.max));
    m.add(RssSample(60_000_000, long.max));
    auto r = m.finish(60_000_000).unwrap("covered");
    assert(r.rssMiBMs == maxSafeInteger && r.coveredMs >= 0 && r.intervalMs == 60_000);
}

unittest // the interval is bounded and 0 disables
{
    assert(memorySampleIntervalMs(0).isNone && memorySampleIntervalMs(-5).isNone);
    assert(memorySampleIntervalMs(1).unwrap("on") == 100);
    assert(memorySampleIntervalMs(500).unwrap("on") == 500);
    assert(memorySampleIntervalMs(10_000_000).unwrap("on") == 60_000);
}
