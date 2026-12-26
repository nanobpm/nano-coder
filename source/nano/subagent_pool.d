/// The sub-agent pool (issue #654): which sub-agents run, wait or have
/// finished, how each is started, watched and stopped, and which results are
/// still to deliver. Kept apart from the agent loop so its lifecycle is
/// testable without one. It holds no reference to the agent, its log, its
/// usage meter or its events: what an operation needs from the agent while it
/// runs comes in with the call, as a `PoolHost`.
///
/// Everything here runs on the parent agent's thread. The children run on
/// theirs and only send messages (`up`) and take tool replies (`SubSlot.down`).
module nano.subagent_pool;
@safe:

import core.time : MonoTime, seconds;
import std.format : format;
import nano.arith : saturatingSub;
import nano.clock : monoNow, since;
import nano.control : cancelledToolResult, loopStoppedToolResult;
import nano.llm : TokenUsage;
import nano.option : none, Option, some;
import nano.safeio : Chan, Join;
import nano.subagent : SubAbort, SubGate, SubInfo, SubKind, SubMsg, SubProgress, SubResult, SubSlot, SubSpec, ToolReply;
import nano.tools.files : ReadState;

/// What the pool needs from the agent in the middle of an operation, passed
/// in for that call and never stored.
struct PoolHost
{
    /// How many sub-agents run at once (0 counts as 1).
    size_t cap;
    /// Whether the turn is cancelled.
    bool delegate() @safe cancelled;
    /// Start a child's thread. It must send `done` on `up` as its last act.
    Join!SubResult delegate(immutable SubSpec spec, Chan!SubMsg up, Chan!ToolReply down, SubAbort abort) @safe start;
    /// Run a child's forwarded tool call, numbered `callId`, through the
    /// agent's policy and hooks into `rep`; `reads` is the child's own read
    /// state, for `read_file`. A throw is a dispatch failure.
    void delegate(ref const SubMsg call, string callId, Option!ReadState reads, ref ToolReply rep) @safe runTool;
    /// The secrets the agent knows now, for a tool reply.
    typeof(ToolReply.parentKnown) delegate() @safe knownSecrets;
    /// Add usage not counted before, and `lost` requests without any.
    void delegate(TokenUsage added, size_t lost) @safe countUsage;
    /// A child ended (its `result` is in).
    void delegate(ref const SubSlot s) @safe ended;
    /// Show the progress (`SubagentPool.progressRows`).
    void delegate() @safe report;
}

/// The sub-agents an `Agent` holds (issue #654).
struct SubagentPool
{
    /// The current reply's sub-agents, the gate result of its `agent` calls
    /// by call id, and the child logs to reference.
    package SubSlot[] slots;
    /// ditto
    package SubGate[string] gates;
    /// ditto
    package string[string] logs;
    /// The children's messages; made once, since background children outlive
    /// the reply that started them.
    package Chan!SubMsg up;
    private size_t running, callSeq;
    /// The last sub-agent number handed out (`sub-N`, `SubSpec.slot`).
    private size_t lastSeq;

    /// Clear the previous reply's state before a reply's tools run.
    void beginReply()
    {
        // Background sub-agents (issue #266) outlive their reply; the
        // reply's blocking ones were collected by endReply.
        dropSlots((ref const SubSlot s) => !s.background);
        gates = null;
        logs = null;
        if (!up) up = Chan!SubMsg.make;
    }

    /// The next sub-agent's number. Numbers only grow, even over sessions
    /// and when the launch then fails.
    size_t nextSeq() pure nothrow @nogc { return ++lastSeq; }

    /// Queue a sub-agent; `startQueued` starts it when there is room.
    void add(string callId, string task, immutable SubSpec spec, bool background)
    {
        slots ~= SubSlot(callId, task, spec);
        slots[$ - 1].background = background;
        slots[$ - 1].id = format("sub-%s", spec.slot);
    }

    /// Remove the slots `gone` picks (a slot holds an immutable spec, so
    /// it is copied, not moved, into the new array).
    private void dropSlots(scope bool delegate(ref const SubSlot) @safe gone)
    {
        SubSlot[] kept;
        foreach (ref s; slots)
        {
            if (!gone(s)) kept ~= s;
            else archiveSlot(s);
        }
        slots = kept;
    }

    /// Finished sub-agents no longer in `slots`, for `/subagents`
    /// (issue #267): metadata only, at most `keepHistory`.
    private SubInfo[] history;
    /// Sub-agents dropped from `history` past its cap.
    private size_t forgotten;

    /// Remember a slot leaving `slots` (its metadata, not its result).
    private void archiveSlot(ref const SubSlot s)
    {
        import nano.subagent : keepHistory;
        history ~= infoOf(s);
        if (history.length > keepHistory)
        {
            forgotten += saturatingSub(history.length, keepHistory);
            history = history[$ - keepHistory .. $].dup;
        }
    }

    private static SubInfo infoOf(ref const SubSlot s)
    {
        import nano.subagent : firstLine;
        SubInfo i;
        i.id = s.id;
        i.seq = s.spec.slot;
        i.model = s.spec.model;
        i.state = s.state;
        i.task = firstLine(s.task);
        i.turns = s.turns;
        i.tokens = s.finished ? s.result.inputTokens + s.result.outputTokens : s.tokens;
        i.elapsedSecs = s.started ? (s.finished ? s.result.durationMs / 1000 : since(s.start).total!"seconds") : 0;
        i.background = s.background;
        i.logPath = s.logPath.length ? s.logPath : s.result.logPath;
        return i;
    }

    /// Every sub-agent of this session, oldest first; `forgottenCount` counts
    /// the earliest ones no longer remembered. Handles no message, so it is
    /// safe to call while one is handled (`PoolHost.report`).
    SubInfo[] snapshot(out size_t forgottenCount) const
    {
        import std.algorithm : sort;
        forgottenCount = forgotten;
        auto all = history.dup;
        foreach (ref s; slots) all ~= infoOf(s);
        // Slots leave `slots` as they finish, not in launch order, so the
        // archive alone is not oldest first: sort the combination on the
        // launch sequence.
        sort!((a, b) => a.seq < b.seq)(all);
        return all;
    }

    /// The position in `slots` of sub-agent number `seq`, or `size_t.max`.
    package size_t slotOf(size_t seq) pure const nothrow
    {
        foreach (i, ref s; slots) if (s.spec.slot == seq) return i;
        return size_t.max;
    }

    /// Whether a sub-agent is running or queued (the UI shows activity).
    bool active() pure const nothrow
    {
        foreach (ref s; slots) if (!s.finished) return true;
        return false;
    }

    /// Start waiting sub-agents while there is room (none once cancelled).
    /// True when one started (the caller reports it).
    bool startQueued(scope ref const PoolHost host)
    {
        bool any;
        auto cap = host.cap ? host.cap : 1;
        foreach (i; 0 .. slots.length)
        {
            if (slots[i].started || slots[i].finished) continue;
            if (host.cancelled())
            {
                cancelUnstarted(slots[i]);
                continue;
            }
            if (running >= cap) break;
            slots[i].down = Chan!ToolReply.make;
            slots[i].abort = SubAbort.make;
            slots[i].handle = host.start(slots[i].spec, up, slots[i].down, slots[i].abort);
            slots[i].started = true;
            slots[i].start = monoNow;
            running++;
            any = true;
        }
        return any;
    }

    /// Wait for one message from a running sub-agent and handle it.
    private void serveNext(scope ref const PoolHost host)
    {
        SubMsg m;
        // Every child sends `done` (even on failure) and nothing closes the
        // channel, so a take ends only with a message.
        if (!up.take(m)) assert(0, "the sub-agent channel closed");
        handle(m, host);
    }

    /// Serve the sub-agents' waiting messages without blocking: background
    /// ones run while this agent is between steps or idle (issue #266).
    void poll(scope ref const PoolHost host)
    {
        SubMsg m;
        while (running && up && up.tryTake(m)) handle(m, host);
    }

    /// Wait for a sub-agent message until `deadline`, polling (the clock
    /// may be fake in tests). False when the deadline passed first.
    private bool serveUntil(MonoTime deadline, scope ref const PoolHost host)
    {
        import nano.clock : sleepFor;
        import core.time : msecs;
        SubMsg m;
        // The deadline is checked before every take: a steady stream of
        // sibling messages must not keep a wait running past it.
        for (;;)
        {
            if (monoNow >= deadline) return false;
            if (up.tryTake(m)) break;
            sleepFor(5.msecs);
        }
        handle(m, host);
        return true;
    }

    /// Handle one message: run the child's tool call (through the agent's
    /// policy and hooks), note its progress, or collect its result.
    private void handle(ref const SubMsg m, scope ref const PoolHost host)
    {
        import nano.subagent : forwardable, argSummary, recentCalls;
        auto i = slotOf(m.slot);
        assert(i != size_t.max, "a message from a forgotten sub-agent");
        final switch (m.kind)
        {
            case SubKind.started:
                slots[i].logPath = m.args;
                break;
            case SubKind.tool:
                ToolReply rep;
                rep.isError = true;
                if (host.cancelled()) rep.text = cancelledToolResult;
                else if (slots[i].abort.aborted) rep.text = loopStoppedToolResult;
                else if (!forwardable(m.name)) rep.text = format("%s is not available to a read-only sub-agent", m.name);
                else
                {
                    slots[i].recent ~= m.name ~ "(" ~ argSummary(m.args) ~ ")";
                    if (slots[i].recent.length > recentCalls) slots[i].recent = slots[i].recent[1 .. $].dup;
                    auto callId = format("%s.%s", slots[i].callId, ++callSeq);
                    // A child's read_file runs on its own ReadState: the
                    // parent's registry would record the read, letting a
                    // later parent write pass the read-before-write check on
                    // a file the parent model never saw. It still goes
                    // through the parent's permission rules and hooks, as
                    // every forwarded tool does.
                    const reads = m.name == "read_file";
                    if (reads && slots[i].readState.isNone) slots[i].readState = some(new ReadState);
                    // A dispatch failure (a hook cannot start, the
                    // registry throws) must still wake the child: close
                    // its reply channel so its `down.take` ends instead
                    // of blocking cleanup forever.
                    try host.runTool(m, callId, reads ? slots[i].readState : Option!ReadState.init, rep);
                    catch (Exception e)
                    {
                        slots[i].down.close();
                        rep.text = format("%s failed: %s", m.name, e.msg);
                    }
                }
                // The child masks the reply with the union of its mask
                // and the parent's current one: a secret resolved since its
                // launch must not reach its context unmasked (issue #491).
                rep.parentKnown = host.knownSecrets();
                // After a dispatch failure the channel is closed: the child
                // still takes this reply, and no later take blocks.
                slots[i].down.put(rep);
                break;
            case SubKind.progress:
                slots[i].toolCalls = m.toolCalls;
                slots[i].turns = m.turns;
                slots[i].tokens = m.tokens;
                // A running child's usage counts as it is spent (issue
                // #340): fold in what this snapshot adds to the last one.
                size_t lost;
                auto added = slots[i].fold.advance(m.spent, m.aicReports, m.uncounted, lost);
                host.countUsage(added, lost);
                host.report();
                break;
            case SubKind.done:
                slots[i].result = slots[i].handle.join();
                slots[i].finished = true;
                slots[i].toolCalls = slots[i].result.toolCalls;
                slots[i].turns = slots[i].result.turns;
                if (slots[i].result.logPath.length) slots[i].logPath = slots[i].result.logPath;
                running--;
                // Usage rolls up into this session's totals (status line, /cost).
                // Only what the progress snapshots didn't already add.
                size_t lost;
                auto added = slots[i].fold.advance(slots[i].result.usage, slots[i].result.aicReports,
                    slots[i].result.uncountedRequests, lost);
                host.countUsage(added, lost);
                host.ended(slots[i]);
                // Start the replacements first, so the one report shows
                // them running (a child sends no progress during its first
                // model request).
                startQueued(host);
                host.report();
                break;
        }
    }

    /// Wait for the reply's sub-agent `seq` to end, serving the others.
    /// Returns its position.
    size_t awaitEnd(size_t seq, scope ref const PoolHost host)
    {
        for (;;)
        {
            auto i = slotOf(seq);
            if (slots[i].finished) return i;
            if (!slots[i].started && startQueued(host)) host.report();
            if (!slots[slotOf(seq)].finished && running) serveNext(host);
        }
    }

    /// Wait until all of `seqs` ended, the turn is cancelled, or
    /// `timeoutSecs` (at most `maxWaitSecs`) passed.
    void awaitAll(const size_t[] seqs, long timeoutSecs, scope ref const PoolHost host)
    {
        import nano.subagent : maxWaitSecs;
        import std.algorithm : min;
        auto deadline = monoNow + min(timeoutSecs, maxWaitSecs).seconds;
        while (!allEnded(seqs) && !host.cancelled() && serveUntil(deadline, host)) {}
    }

    private bool allEnded(const size_t[] seqs) pure const nothrow
    {
        foreach (q; seqs) if (!slots[slotOf(q)].finished) return false;
        return true;
    }

    /// After a reply's tools ran: stop and collect its sub-agents still
    /// running (a cancel or a loop stop skipped their calls).
    void endReply(scope ref const PoolHost host)
    {
        import std.algorithm : any;
        // Esc Esc stops background sub-agents too.
        bool all = host.cancelled();
        stopNow(all);
        while (slots.any!(s => !s.background && !s.finished) || (all && running)) serveNext(host);
        dropSlots((ref const SubSlot s) => !s.background);
        gates = null;
    }

    /// Stop every sub-agent, background ones included, and wait for them.
    /// Each background result not yet delivered goes to `undelivered`, and
    /// all of them then become history.
    void stopAll(scope ref const PoolHost host, scope void delegate(ref const SubSlot) @safe undelivered)
    {
        stopNow(true);
        while (running) serveNext(host);
        deliverFinished(undelivered);
        foreach (ref s; slots) archiveSlot(s);
        slots = null;
    }

    /// Forget the finished sub-agents `snapshot` lists.
    void forgetHistory() pure nothrow @nogc
    {
        history = null;
        forgotten = 0;
    }

    /// Abort the running sub-agents and cancel the queued ones (the blocking
    /// ones only, unless `all`), without waiting for any.
    private void stopNow(bool all)
    {
        foreach (ref s; slots)
            if ((all || !s.background) && s.started && !s.finished) s.abort.abort();
        foreach (ref s; slots) if ((all || !s.background) && !s.started) cancelUnstarted(s);
    }

    /// Ask the sub-agents `seqs` for a final report and wait up to one grace
    /// period for all of them, then cut off the rest. Queued ones are
    /// cancelled. The caller sets the final reason.
    private void windDown(const size_t[] seqs, string reason, scope ref const PoolHost host)
    {
        import nano.subagent : cancelGraceSecs;
        foreach (q; seqs)
        {
            auto i = slotOf(q);
            slots[i].cancelReason = reason;
            if (!slots[i].started) cancelUnstarted(slots[i]);
            else slots[i].abort.wrapUp();
        }
        auto deadline = monoNow + cancelGraceSecs.seconds;
        size_t[] cut;
        while (!allEnded(seqs))
        {
            if (cut.length) serveNext(host);
            else if (!serveUntil(deadline, host))
                foreach (q; seqs)
                    if (!slots[slotOf(q)].finished)
                    {
                        cut ~= q;
                        slots[slotOf(q)].abort.abort();
                    }
        }
        foreach (q; cut)
            slots[slotOf(q)].result.report =
                format("(no report: it did not report within %ss and was cut off)", cancelGraceSecs);
    }

    /// `agent_cancel` of an unfinished sub-agent: its result is the tool's
    /// answer, so it counts as delivered.
    void cancel(size_t seq, string reason, scope ref const PoolHost host)
    {
        const started = slots[slotOf(seq)].started;
        windDown([seq], reason, host);
        auto i = slotOf(seq);
        // A queued one keeps `cancelUnstarted`'s reason.
        if (started) markCancelled(slots[i], "cancelled by the parent: " ~ reason);
        slots[i].delivered = true;
    }

    /// The unfinished sub-agents `which` (an id or `all`) names, for
    /// `/subagents stop`; when there are none, `why` says so.
    size_t[] stoppable(string which, out string why) const
    {
        if (which == "all")
        {
            size_t[] seqs;
            foreach (ref s; slots) if (!s.finished) seqs ~= s.spec.slot;
            if (!seqs.length) why = "No sub-agent is running.";
            return seqs;
        }
        foreach (ref s; slots)
            if (s.id == which)
            {
                if (!s.finished) return [s.spec.slot];
                why = format("%s already ended (%s); nothing to stop.", which, s.state);
                return null;
            }
        foreach (ref h; history)
            if (h.id == which)
            {
                why = format("%s already ended (%s); nothing to stop.", which, h.state);
                return null;
            }
        why = format("No sub-agent %s (/subagents lists them).", which);
        return null;
    }

    /// `/subagents stop`: stop `seqs` as `agent_cancel` does, by the user. A
    /// background one's result is still to deliver. Returns their ids.
    string[] stopByUser(const size_t[] seqs, string reason, scope ref const PoolHost host)
    {
        windDown(seqs, reason, host);
        string[] ids;
        foreach (q; seqs)
        {
            auto i = slotOf(q);
            markCancelled(slots[i], "cancelled by the user");
            ids ~= slots[i].id;
        }
        return ids;
    }

    private static void markCancelled(ref SubSlot s, string reason) pure nothrow @nogc
    {
        s.result.cancelled = s.result.truncated = true;
        s.result.truncatedReason = reason;
    }

    /// End a sub-agent that never started.
    private static void cancelUnstarted(ref SubSlot s)
    {
        s.finished = true;
        s.result.report = "(cancelled before the sub-agent started)";
        s.result.truncated = s.result.cancelled = true;
        s.result.truncatedReason = "cancelled";
    }

    /// Whether a finished background result waits for delivery.
    bool resultsReady() pure const nothrow
    {
        foreach (ref s; slots) if (s.background && s.finished && !s.delivered) return true;
        return false;
    }

    /// Hand each finished, undelivered background result to `deliver`, once
    /// only: it is marked delivered first.
    void deliverFinished(scope void delegate(ref const SubSlot) @safe deliver)
    {
        foreach (ref s; slots)
            if (s.background && s.finished && !s.delivered)
            {
                s.delivered = true;
                deliver(s);
            }
    }

    /// What `agent_wait` says of sub-agent `seq`. A result not delivered
    /// before counts as delivered now and goes to `deliver` first.
    string claim(size_t seq, scope void delegate(ref const SubSlot) @safe deliver)
    {
        auto i = slotOf(seq);
        if (!slots[i].finished) return "still running: " ~ statusLine(slots[i]);
        if (slots[i].delivered) return slots[i].id ~ ": its result was already delivered. " ~ statusLine(slots[i]);
        slots[i].delivered = true;
        deliver(slots[i]);
        return resultText(slots[i]);
    }

    /// A background result as the model gets it.
    static string resultText(const ref SubSlot s)
    {
        import std.string : lineSplitter;
        import std.range : front, empty;
        auto first = s.task.lineSplitter;
        return format("Background sub-agent %s (%s) %s:\n%s", s.id, first.empty ? "" : first.front,
            s.state == "done" ? "finished" : "ended: " ~ s.state, s.result.toolText);
    }

    /// Forget delivered background sub-agents beyond the most recent few.
    void prune()
    {
        import nano.subagent : keepDelivered;
        import std.algorithm : count;
        // A delivered result lives on in the conversation and the log:
        // keep only the status metadata here.
        foreach (ref s; slots)
            if (s.background && s.delivered)
            {
                s.result.report = null;
                s.recent = null;
                s.readState = none;
            }
        auto n = slots.count!(s => s.background && s.delivered);
        if (n <= keepDelivered) return;
        auto drop = saturatingSub(n, keepDelivered);
        dropSlots((ref const SubSlot s) {
            if (drop && s.background && s.delivered) { drop--; return true; }
            return false;
        });
    }

    /// One sub-agent's line in `agent_status`.
    static string statusLine(const ref SubSlot s)
    {
        import std.array : join;
        auto tokens = s.finished ? s.result.inputTokens + s.result.outputTokens : s.tokens;
        auto el = s.started ? (s.finished ? s.result.durationMs / 1000 : since(s.start).total!"seconds") : 0;
        auto o = format("%s [%s%s] %s: %s turns, %s tool calls, %s tokens, %ss", s.id, s.state,
            s.background ? (s.delivered ? ", delivered" : "") : ", blocking", s.spec.model, s.turns, s.toolCalls, tokens, el);
        if (s.recent.length) o ~= "; last: " ~ s.recent.join("; ");
        return o;
    }

    /// A row for every started sub-agent; a finished one's last row comes once.
    SubProgress[] progressRows()
    {
        SubProgress[] all;
        foreach (i, ref s; slots)
        {
            if (!s.started || s.reportedDone) continue;
            SubProgress p;
            p.callId = s.callId;
            p.handle = s.id;
            p.task = s.task;
            p.index = i;
            p.toolCalls = s.toolCalls;
            p.tokens = s.finished ? s.result.inputTokens + s.result.outputTokens : s.tokens;
            p.elapsed = since(s.start);
            p.done = s.finished;
            p.truncated = s.result.truncated;
            if (s.finished) s.reportedDone = true;
            all ~= p;
        }
        return all;
    }
}
