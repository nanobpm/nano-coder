/// Shadow events (issue #672): a reminder that was eligible but suppressed
/// leaves a record of why, so the harm of muting it or switching it off can
/// be measured. Also the randomized holdout, which holds back a share of the
/// reminders so shown and suppressed moments differ only by chance.
module nano.shadow;
@safe:
pure:

/// Why an eligible reminder did not reach the model.
enum ShadowReason
{
    muted, /// a memory recalled often and never used
    disabled, /// switched off in the config, or by the host
    holdout, /// held back at random (`reminders.holdout`)
    entityOnly, /// a memory only its entity matched, under `memory_recall = "anchor"`
}

/// The log name of a reason.
string reasonName(ShadowReason r) pure nothrow @nogc
{
    final switch (r)
    {
        case ShadowReason.muted: return "muted";
        case ShadowReason.disabled: return "disabled";
        case ShadowReason.holdout: return "holdout";
        case ShadowReason.entityOnly: return "entity_only";
    }
}

/// Whether the reminder `key` (a memory id or a kind's name) is held back in
/// `session` at `probability`. A hash of the two rather than a drawn number:
/// one session treats a reminder the same way throughout, also after a
/// resume, with nothing to store.
bool heldOut(string session, string key, double probability) pure
{
    import std.bitmanip : bigEndianToNative;
    import std.digest.sha : sha256Of;
    if (!(probability > 0)) return false; // NaN too
    if (probability >= 1) return true;
    const digest = sha256Of("nano-holdout\0", session, "\0", key);
    ubyte[4] head = digest[0 .. 4];
    return bigEndianToNative!uint(head) / 4_294_967_296.0 < probability;
}

unittest // the bounds are exact
{
    import std.conv : to;
    foreach (i; 0 .. 200)
    {
        assert(!heldOut("sess-" ~ i.to!string, "plan_nudge", 0) && !heldOut("sess-" ~ i.to!string, "plan_nudge", double.nan));
        assert(heldOut("sess-" ~ i.to!string, "plan_nudge", 1));
    }
}

unittest // the choice is stable, close to the probability, and independent per session and per key
{
    import std.conv : to;
    size_t bySession, byKey;
    foreach (i; 0 .. 2000)
    {
        auto s = "sess-" ~ i.to!string;
        assert(heldOut(s, "mem-1", 0.2) == heldOut(s, "mem-1", 0.2));
        assert(!heldOut(s, "mem-1", 0.2) || heldOut(s, "mem-1", 0.5), "a higher probability only adds");
        bySession += heldOut(s, "mem-1", 0.2);
        byKey += heldOut("sess-x", "mem-" ~ i.to!string, 0.2);
    }
    assert(bySession > 320 && bySession < 480, bySession.to!string);
    assert(byKey > 320 && byKey < 480, byKey.to!string);
}
