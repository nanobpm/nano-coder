/// Refuse to run a worker job in an unprovisioned workspace (#408).
///
/// A job worker (nano-supervisor / c8ctl-nano) checks out the job's
/// repository, then starts nano-coder in it with `AGENT_JOB_TYPE`,
/// `AGENT_WORKSPACE` and `AGENT_REPO_*` set. When provisioning was skipped or
/// failed silently, the agent was started in an empty directory with those
/// variables unset, and it spent a model round-trip discovering that and
/// escalating to a human. Failing fast with a non-zero exit instead lets the
/// worker fail the job, so the engine retries it or raises an incident that
/// names the cause.
module nano.jobguard;
@safe:

import nano.option : Option, none, some, unwrap;

/// Why a worker job must not start, or `none` when it may. `jobType` is
/// `$AGENT_JOB_TYPE` (empty outside a worker: the guard never applies to an
/// interactive or ad-hoc run), `workspace` is `$AGENT_WORKSPACE`, and
/// `cwdEmpty` says whether the working directory has no entries at all.
/// Only the incident's shape is refused (no workspace variable AND an empty
/// directory), so a job whose worker provisions no repository on purpose but
/// still names its workspace keeps running.
Option!string unprovisionedReason(string jobType, string workspace, bool cwdEmpty) pure nothrow
{
    if (!jobType.length || workspace.length || !cwdEmpty) return Option!string(none);
    return some("worker job " ~ jobType ~ " has no provisioned workspace: AGENT_WORKSPACE is unset and "
        ~ "the working directory is empty. The worker's checkout failed or was skipped; "
        ~ "refusing to run the agent in an empty directory so the job fails and can be retried.");
}

unittest
{
    import std.algorithm : canFind;
    // The incident: a worker job, no AGENT_WORKSPACE, empty directory.
    auto r = unprovisionedReason("senior:pr-review", "", true);
    assert(r.isSome && r.unwrap("checked").canFind("senior:pr-review"));
    // Not a worker job: never refused.
    assert(!unprovisionedReason("", "", true).isSome);
    // Provisioned: workspace named, or files present.
    assert(!unprovisionedReason("senior:pr-review", "/w", true).isSome);
    assert(!unprovisionedReason("senior:pr-review", "", false).isSome);
}

/// Whether `dir` exists and has no entries; false when it can't be read
/// (an unreadable directory is not evidence of a skipped checkout).
bool isEmptyDir(string dir)
{
    import std.exception : collectException;
    import std.file : dirEntries, SpanMode;
    bool empty;
    // Unreadable or missing: `empty` stays false, so the guard stays out of the way.
    collectException({ empty = dirEntries(dir, SpanMode.shallow).empty; }());
    return empty;
}

unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.conv : to;
    import std.process : thisProcessID;
    auto d = buildPath(tempDir, "nano-jobguard-" ~ thisProcessID.to!string);
    mkdirRecurse(d);
    scope (exit) rmdirRecurse(d);
    assert(isEmptyDir(d));
    write(buildPath(d, "f"), "x");
    assert(!isEmptyDir(d));
    assert(!isEmptyDir(buildPath(d, "missing")));
}
