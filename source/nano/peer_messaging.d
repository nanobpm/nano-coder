/// An agent's session-to-session messaging state (issues #272, #350, #545):
/// whether messaging is on, which peer message (if any) governs the current
/// turn, and the hop and hourly limits its sends must keep. Kept apart from
/// the agent loop so the loop guard is testable without one; it does no I/O
/// and callers pass the time in. The transport is `nano.peers`.
module nano.peer_messaging;
@safe:
pure:

import std.format : format;
import nano.peers : Status;

/// The messaging switches, the turn's origin, and the send limits.
struct PeerMessaging
{
    /// Send messages to other sessions (`session_messages`, issue #272):
    /// offer the `session_send` tool. The listener side lives in the prompt
    /// loop (app.d / acp.d); the agent only sends.
    bool messagesOn;
    /// The messaging state the session log records as wanted (issue #336):
    /// differs from `messagesOn` when a listener failed to start. `/restart`
    /// carries this intent over rather than the live state.
    bool messagesWanted;
    /// The current turn was started by a peer message (set by the prompt
    /// loop via `run(..., fromPeer: true)`): the loop guard — its sends are
    /// one hop further along the thread and stop at `maxHops`, so two agents
    /// can't ping-pong forever. Cleared when the next turn starts.
    bool peerTurn;
    /// The hop count (issue #350) of the peer message that started this
    /// turn (the furthest one it read); 0 when no peer message did. A send
    /// from this turn is hop `inputHop + 1`.
    uint inputHop;
    /// The thread (originating contextId) of that peer message, or null.
    string inputThread;
    /// The full session id of the peer that started this turn (issue
    /// #272), persisted with its input; empty for any other input.
    string inputSender;
    /// The most hops a message thread may take (`session_messages_max_hops`,
    /// issue #350): a send beyond it is refused, so agents replying to each
    /// other stop instead of running up token cost.
    uint maxHops = 6;
    /// The most messages this session may send one target per hour
    /// (`session_messages_max_per_hour`, issue #350; 0: no cap): the
    /// backstop for loops that start fresh threads.
    uint maxSendsPerHour = 10;
    /// How long a message waits for a machine that can't be reached
    /// (`session_messages_queue_hours`, issue #664; 0: not at all).
    uint queueHours = 24;
    /// Recent send times (stdTime) per target id, for `maxSendsPerHour`;
    /// pruned to the last hour on every send, so it stays bounded.
    package long[][string] recentSends; // package: tests seed earlier sends
    /// Messages numbered so far (`nextMessageId`).
    private uint sendCounter;

    /// How many send times are recorded for the rate cap; tests check that
    /// an uncapped agent (`maxSendsPerHour == 0`) records none.
    package size_t recordedSendCount() const pure nothrow
    {
        size_t n;
        foreach (v; recentSends) n += v.length;
        return n;
    }

    /// A turn starts. The loop guard (issues #272, #350): a peer-started
    /// turn's sends count hops along the thread of the message that started
    /// it (`hop` 0: unknown, counts as 1); any other input starts at hop 1,
    /// and its `sender`, `hop` and `thread` are ignored.
    void startTurn(bool fromPeer, string sender, uint hop, string thread) pure nothrow @nogc
    {
        peerTurn = fromPeer;
        inputSender = fromPeer ? sender : null;
        // Issue #350: the hop and thread of the peer message that started
        // this turn; a reply from it is one hop further along the thread.
        inputHop = fromPeer ? (hop ? hop : 1) : 0;
        inputThread = fromPeer ? thread : null;
    }

    /// The started turn resumes one that read a peer message, so it is
    /// peer-started whatever the caller said. `sender` is the peer whose
    /// message was the turn's input (null when it only absorbed a steer);
    /// it fills in a sender the caller didn't give.
    void resumePeerTurn(string sender) pure nothrow @nogc
    {
        peerTurn = true;
        // The hop isn't persisted: a resumed peer turn counts
        // as hop 1 (like a message from an older sender).
        if (!inputHop) inputHop = 1;
        if (!inputSender.length) inputSender = sender;
    }

    /// The turn reads a peer's steer, which makes the rest of it
    /// peer-driven: the loop guard must hold for whatever it asks for.
    void absorbPeerSteer(string sender, uint hop, string thread) pure nothrow @nogc
    {
        peerTurn = true;
        // The furthest hop read this turn governs its replies.
        const h = hop ? hop : 1;
        if (h > inputHop) { inputHop = h; inputThread = thread; }
        else if (!inputThread.length) inputThread = thread;
        // A legacy steer carries no thread: fall back to its sender,
        // as an idle delivery does, so identity is timing-independent.
        if (!inputThread.length) inputThread = sender;
    }

    /// The user said something mid-turn (issue #545): a prompt, a steer,
    /// an answer or an approval. The turn's sends start a new thread at
    /// hop 1, so a user-approved exchange isn't stopped by the loop guard.
    void userSpoke() pure nothrow @nogc
    {
        peerTurn = false;
        inputHop = 0;
        inputThread = null;
    }

    /// Whether a send now continues the incoming thread; `newThread`
    /// (`new_thread: true`, issue #545) opts out.
    private bool continues(bool newThread) const pure nothrow @nogc => peerTurn && !newThread;

    /// The hop of a send made now: 1 on a new thread.
    uint nextHop(bool newThread) const pure nothrow @nogc => sendHop(continues(newThread), inputHop);

    /// The thread of a send made now: a reply continues its thread; a
    /// user-started send, or one with `newThread`, opens one named after the
    /// sending session `ownId` and the message.
    string nextThread(bool newThread, string ownId, string messageId) const pure
    {
        const cont = continues(newThread);
        return cont && inputThread.length ? inputThread
            : cont && inputSender.length ? inputSender : format("%s/%s", ownId, messageId);
    }

    /// A fresh message id. Call it only once every check on the send has
    /// passed: refused sends don't use up a number.
    string nextMessageId() pure => format("msg-%s", ++sendCounter);

    /// The hop of a send (issue #350): 1 from a user-started turn, one more
    /// than the message that started a peer turn.
    static uint sendHop(bool peerTurn, uint inputHop) pure nothrow @nogc
    {
        if (!peerTurn) return 1;
        const h = inputHop ? inputHop : 1;
        return h == uint.max ? uint.max : h + 1; // saturate: a wrapped hop would reset the thread
    }

    /// Why a send at `hop` is refused under `maxHops`, or null.
    static string hopRefusal(uint hop, uint maxHops) pure
    {
        if (hop <= maxHops) return null;
        return format("thread hop limit reached (hop %s > session_messages_max_hops %s). If the exchange is "
            ~ "still making progress toward the user's goal, resend with `new_thread: true` to start a new "
            ~ "thread; otherwise stop.", hop, maxHops);
    }

    /// Why one more send from `sender` to `target` at `now` (stdTime) breaks
    /// the per-pair cap of `maxSendsPerHour` sends an hour (0: no cap), or
    /// null. Prunes every pair's entries older than an hour, so the map
    /// stays bounded.
    string rateRefusal(string sender, string target, long now) pure
    {
        string key = sendKey(sender, target); // not const: `remove` would cast it, which is deprecated
        enum long hourTicks = 3600L * 10_000_000L;
        if (auto times = key in recentSends)
        {
            import std.algorithm : filter;
            import std.array : array;
            *times = (*times).filter!(t => t + hourTicks > now).array;
            if (!times.length) recentSends.remove(key);
        }
        // Drop other targets' stale entries too: a long session talks to many.
        string[] stale;
        foreach (k, v; recentSends)
            if (!v.length || v[$ - 1] + hourTicks <= now) stale ~= k;
        foreach (k; stale) recentSends.remove(k);
        if (!maxSendsPerHour) return null;
        auto times = key in recentSends;
        if (times is null || times.length < maxSendsPerHour) return null;
        return format("rate limit reached: %s messages to session %s in the last hour "
            ~ "(session_messages_max_per_hour); stop, or ask your user", times.length, target);
    }

    /// Count a send made at `now` towards the hourly cap, unless it never
    /// reached the target's session (`status`) or there is no cap.
    void recordSend(string sender, string target, long now, Status status) pure nothrow
    {
        if (maxSendsPerHour && status != Status.notRunning && status != Status.refused)
            recentSends[sendKey(sender, target)] ~= now; // keyed per sender/target pair
    }

    /// The `recentSends` key of a sender/target pair; never shown to the model.
    static string sendKey(string sender, string target) pure nothrow
    {
        return sender ~ "\x00" ~ target;
    }
}

version (unittest) private enum long hour = 3600L * 10_000_000L;

// A user turn sends hop 1 on its own thread and ignores the peer arguments;
// a peer turn sends one hop further on the incoming thread, a missing hop
// counting as 1 and the last one saturating.
unittest
{
    PeerMessaging m;
    m.startTurn(false, "peer", 4, "th");
    assert(!m.peerTurn && m.inputHop == 0 && m.inputThread is null && m.inputSender is null);
    assert(m.nextHop(false) == 1 && m.nextThread(false, "me", "msg-1") == "me/msg-1");
    m.startTurn(true, "peer", 4, "th");
    assert(m.peerTurn && m.inputSender == "peer");
    assert(m.nextHop(false) == 5 && m.nextThread(false, "me", "msg-1") == "th");
    m.startTurn(true, "peer", 0, "th");
    assert(m.inputHop == 1 && m.nextHop(false) == 2);
    m.startTurn(true, "peer", uint.max, "th");
    assert(m.nextHop(false) == uint.max);
    // The next user turn starts clean.
    m.startTurn(false, null, 1, null);
    assert(m.nextHop(false) == 1 && m.inputSender is null);
}

// Only a hop past the limit is refused, and the text is the model's.
unittest
{
    assert(PeerMessaging.init.maxHops == 6);
    assert(PeerMessaging.hopRefusal(6, 6) is null);
    assert(PeerMessaging.hopRefusal(7, 6) == "thread hop limit reached (hop 7 > session_messages_max_hops 6). "
        ~ "If the exchange is still making progress toward the user's goal, resend with `new_thread: true` to "
        ~ "start a new thread; otherwise stop.");
}

// `new_thread` starts at hop 1 on a new thread without ending the peer turn.
unittest
{
    PeerMessaging m;
    m.startTurn(true, "peer", 6, "th");
    assert(m.nextHop(true) == 1 && m.nextThread(true, "me", "msg-2") == "me/msg-2");
    assert(m.nextHop(false) == 7 && m.nextThread(false, "me", "msg-2") == "th");
}

// A continuing send without a thread uses the sender's id, and without
// either opens a new thread.
unittest
{
    PeerMessaging m;
    m.startTurn(true, "peer", 1, null);
    assert(m.nextThread(false, "me", "msg-1") == "peer");
    m.startTurn(true, null, 1, null);
    assert(m.nextThread(false, "me", "msg-1") == "me/msg-1");
}

// A resumed peer turn is peer-started whatever the caller said, at hop 1
// when none is known; what the caller did give is kept.
unittest
{
    PeerMessaging m;
    m.startTurn(false, null, 1, null);
    m.resumePeerTurn("peer");
    assert(m.peerTurn && m.inputHop == 1 && m.inputSender == "peer" && m.nextHop(false) == 2);
    m.startTurn(true, "given", 3, "th");
    m.resumePeerTurn("peer");
    assert(m.inputHop == 3 && m.inputSender == "given" && m.inputThread == "th");
    // Only a steer came from a peer: the sender stays unknown.
    m.startTurn(false, null, 1, null);
    m.resumePeerTurn(null);
    assert(m.peerTurn && !m.inputSender.length);
}

// The furthest steer governs with its thread; one that isn't further only
// fills in a missing thread; one without a thread falls back to its sender.
unittest
{
    PeerMessaging m;
    m.startTurn(false, null, 1, null);
    m.absorbPeerSteer("a", 3, "ta");
    assert(m.peerTurn && m.inputHop == 3 && m.inputThread == "ta" && !m.inputSender.length);
    m.absorbPeerSteer("b", 3, "tb");
    m.absorbPeerSteer("b", 2, "tb");
    assert(m.inputHop == 3 && m.inputThread == "ta");
    m.absorbPeerSteer("c", 4, "tc");
    assert(m.inputHop == 4 && m.inputThread == "tc");
    m.absorbPeerSteer("d", 5, null);
    assert(m.inputHop == 5 && m.inputThread == "d");

    m.startTurn(true, "peer", 5, null);
    m.absorbPeerSteer("a", 2, "ta");
    assert(m.inputHop == 5 && m.inputThread == "ta", "a missing thread is filled in");

    m.startTurn(false, null, 1, null);
    m.absorbPeerSteer("old", 0, null);
    assert(m.inputHop == 1 && m.inputThread == "old", "a missing hop counts as 1");
}

// The user speaking resets the turn's hops and thread but not its sender,
// and a later peer steer arms the guard again.
unittest
{
    PeerMessaging m;
    m.startTurn(true, "peer", 6, "th");
    m.userSpoke();
    assert(!m.peerTurn && m.inputHop == 0 && m.inputThread is null && m.inputSender == "peer");
    assert(m.nextHop(false) == 1 && m.nextThread(false, "me", "msg-1") == "me/msg-1");
    m.absorbPeerSteer("a", 2, "ta");
    assert(m.nextHop(false) == 3 && m.nextThread(false, "me", "msg-1") == "ta");
}

// The hourly cap counts per sender and target over the last hour.
unittest
{
    PeerMessaging m;
    assert(m.maxSendsPerHour == 10);
    m.maxSendsPerHour = 2;
    immutable t0 = 100 * hour;
    m.recordSend("me", "b", t0, Status.delivered);
    assert(m.rateRefusal("me", "b", t0 + 1) is null);
    m.recordSend("me", "b", t0 + 1, Status.delivered);
    assert(m.rateRefusal("me", "b", t0 + 2) == "rate limit reached: 2 messages to session b in the last hour "
        ~ "(session_messages_max_per_hour); stop, or ask your user");
    assert(m.rateRefusal("me", "c", t0 + 2) is null && m.rateRefusal("other", "b", t0 + 2) is null);
    // The first send's slot frees exactly an hour later.
    assert(m.rateRefusal("me", "b", t0 + hour - 1) !is null);
    assert(m.rateRefusal("me", "b", t0 + hour) is null && m.recordedSendCount == 1);
}

// Every status but `notRunning` and `refused` counts, and nothing does
// without a cap.
unittest
{
    import std.traits : EnumMembers;
    foreach (s; [EnumMembers!Status])
    {
        PeerMessaging m;
        m.recordSend("me", "b", hour, s);
        assert(m.recordedSendCount == (s == Status.notRunning || s == Status.refused ? 0 : 1), s);
        PeerMessaging uncapped;
        uncapped.maxSendsPerHour = 0;
        uncapped.recordSend("me", "b", hour, s);
        assert(uncapped.recordedSendCount == 0);
    }
}

// A check prunes every target's old entries, even when there is no cap.
unittest
{
    PeerMessaging m;
    foreach (t; ["a", "b", "c"]) m.recordSend("me", t, hour, Status.queued);
    m.recordSend("me", "d", 2 * hour, Status.queued);
    m.maxSendsPerHour = 0;
    assert(m.rateRefusal("me", "a", 2 * hour) is null);
    assert(m.recentSends.length == 1 && m.recordedSendCount == 1);
}

// Message ids count up from 1.
unittest
{
    PeerMessaging m;
    assert(m.nextMessageId == "msg-1" && m.nextMessageId == "msg-2");
}
