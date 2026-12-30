/// Inter-session messages at the agent level (issue #272): the `session_send`
/// tool (offered only with `session_messages` on), the loop guard (hop
/// limit and per-pair rate cap, issue #350), and delivery into a second
/// in-process session's router.
module nano.agent_peers_test;
@safe:

version (unittest):

import std.algorithm : any, canFind;
import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists;
import std.format : format;
import std.json : JSONValue, parseJSON;
import std.path : buildPath;
import nano.agent;
import nano.control : TurnControl;
import nano.llm;
import nano.option : some, none;
import nano.peer_messaging : PeerMessaging;
import nano.peers;
import nano.permissions : Policy;
import nano.providers.mock : MockClient;
import nano.queue : MessageQueue;
import nano.session : SessionLog;
import nano.tools : ToolRegistry;

private:

LLMResponse call(string id, string name, string args) { return LLMResponse("", "", [ToolCall.fromRaw(id, name, args)]); }

string lastToolResult(MockClient mock)
{
    foreach_reverse (m; mock.seen[$ - 1])
        if (m.role == Role.tool) return m.content;
    return null;
}

/// Two sessions in one sessions dir: the agent's own (live) and a target
/// with a listening router. The peers dir is a sibling.
struct TwoSessions
{
    string root, peers;
    Agent agent;
    SessionLog ownLog;
    PeerRouter targetRouter;
    PeerListener targetListener;
    MessageQueue targetQueue;
    TestPump pump;

    static TwoSessions make(string name, MockClient mock)
    {
        import std.process : environment;
        auto t = TwoSessions("", "", null, null, PeerRouter.init, PeerListener.init, MessageQueue.init, TestPump.init);
        t.root = buildPath(tempDir, name);
        mkdirRecurse(buildPath(t.root, "sessions"));
        // Sockets live in a short sibling directory: macOS caps a socket
        // path at 104 bytes, and its per-user $TMPDIR is already ~65.
        import std.digest.crc : crc32Of;
        import std.digest : toHexString;
        t.peers = buildPath(tempDir, "ap" ~ crc32Of(name).toHexString.idup);
        mkdirRecurse(t.peers);
        environment["NANO_CODER_PEERS"] = t.peers;
        auto reg = new ToolRegistry;
        t.agent = new Agent(mock, reg, Policy.init, "sys");
        t.ownLog = new SessionLog(buildPath(t.root, "sessions"), "mock/m", t.root, "sess-sender");
        t.agent.log = some(t.ownLog);
        t.agent.messaging.messagesOn = true;
        // The target session, listening.
        auto targetLog = new SessionLog(buildPath(t.root, "sessions"), "mock/m", t.root, "sess-target");
        targetLog.input("in-1", "the target session's first prompt");
        targetLog.close();
        import core.atomic : atomicLoad;
        auto control = new shared TurnControl;
        t.targetRouter = PeerRouter.make(atomicLoad(control));
        t.targetQueue = MessageQueue.make;
        t.targetListener = PeerListener.listen(t.peers, "sess-target", t.targetRouter.requests);
        // The prompt loop's routing pass, so a send is answered while the
        // test thread is blocked in agent.run.
        t.pump = TestPump.start(t.targetRouter);
        return t;
    }

    void cleanup()
    {
        import std.process : environment;
        pump.stop();
        targetListener.close();
        ownLog.close();
        environment.remove("NANO_CODER_PEERS");
        rmdirRecurse(root);
        if (exists(peers)) rmdirRecurse(peers);
    }
}

// `session_send` delivers to a listening session; the result names the
// outcome; the tool is offered only with `session_messages` on.
unittest
{
    auto mock = new MockClient([
        call("s1", sendTool, `{"to":"sess-target","text":"hello from the sender"}`), LLMResponse("sent")]);
    auto t = TwoSessions.make("nd-ap", mock);
    scope (exit) t.cleanup();
    assert(t.agent.offeredTools.any!(d => d.name == sendTool), "the tool is offered with messages on");
    // Targets are discoverable before local history is: sessions_list rides with messaging.
    assert(t.agent.offeredTools.any!(d => d.name == "sessions_list"), "sessions_list is offered with messages on");

    t.agent.run("send it", new NullEvents);
    auto result = lastToolResult(mock);
    assert(result.canFind("delivered") || result.canFind("awaiting confirmation"), result);

    // The target's router has the message, labelled with the sender.
    Inbound inbound;
    assert(t.targetRouter.takeWaiting(inbound), "the target received it");
    assert(inbound.labelled.canFind("[from session s-sender"), inbound.labelled);
    assert(inbound.labelled.canFind("hello from the sender"), inbound.labelled);
    settle(inbound, true);

    // Setting off: no tool, and a direct call reports the setting.
    t.agent.messaging.messagesOn = false;
    assert(!t.agent.offeredTools.any!(d => d.name == sendTool), "no session_send with the setting off");
}

// The loop guard (issue #350): a peer-started turn's plain reply to a
// confirm-off target is delivered as hop 2; a confirm-on target still asks
// its user; `confirm: true` still asks whatever the target's setting.
unittest
{
    auto mock = new MockClient([
        call("s1", sendTool, `{"to":"sess-target","text":"the answer"}`),
        call("s2", sendTool, `{"to":"sess-target","text":"are you sure?","confirm":true}`),
        LLMResponse("done")]);
    auto t = TwoSessions.make("nd-ap-guard", mock);
    scope (exit) t.cleanup();
    t.targetRouter.confirm(false);

    // A peer-started turn (fromPeer: the prompt loop's flag), hop 1.
    t.agent.run("[from session abcd1234] talk to the target", new NullEvents, true, null, true,
        "abcd1234-full-id", 1, "abcd1234-full-id/msg-1");
    {
        import std.algorithm.searching : any;
        assert(t.agent.messages.any!(m => m.role == Role.user && m.fromSession == "abcd1234-full-id"),
            "a peer input keeps its full sender id");
    }
    string[] toolTexts;
    foreach (m; mock.seen[$ - 1])
        if (m.role == Role.tool) toolTexts ~= m.content;
    assert(toolTexts.length == 2, mock.seen[$ - 1].length.stringof);
    assert(toolTexts[0].canFind("delivered"), toolTexts[0]);
    assert(toolTexts[1].canFind("delivered") || toolTexts[1].canFind("awaiting confirmation"), toolTexts[1]);
    Inbound plain, asked;
    assert(t.targetRouter.takeWaiting(plain), "the plain reply arrived");
    assert(!plain.needsConfirm && plain.pm.hop == 2, "a reply is hop 2, unconfirmed");
    assert(plain.pm.thread == "abcd1234-full-id/msg-1", plain.pm.thread);
    assert(t.targetRouter.takeWaiting(asked), "the confirm-marked message arrived");
    assert(asked.needsConfirm, "the target's user is asked even with their confirm off");
    settle(plain, true);
    settle(asked, true);

    // A confirm-on target still asks its user for a peer turn's reply.
    t.targetRouter.confirm(true);
    auto mock2 = new MockClient([call("s3", sendTool, `{"to":"sess-target","text":"again"}`), LLMResponse("ok")]);
    t.agent.client = mock2;
    t.agent.run("[from session abcd1234] more", new NullEvents, true, null, true, "abcd1234-full-id", 1);
    assert(lastToolResult(mock2).canFind("awaiting confirmation"), lastToolResult(mock2));
    Inbound third;
    assert(t.targetRouter.takeWaiting(third) && third.needsConfirm);
    settle(third, false);

    // A user-started turn sends hop 1 and opens its own thread.
    t.targetRouter.confirm(false);
    auto mock3 = new MockClient([call("s4", sendTool, `{"to":"sess-target","text":"fresh"}`), LLMResponse("ok")]);
    t.agent.client = mock3;
    t.agent.run("a normal turn", new NullEvents);
    assert(lastToolResult(mock3).canFind("delivered"), lastToolResult(mock3));
    Inbound fresh;
    assert(t.targetRouter.takeWaiting(fresh) && fresh.pm.hop == 1 && fresh.pm.thread.canFind("sess-sender/"),
        fresh.pm.thread);
    settle(fresh, true);
}

// The hop limit (issues #350, #545): a turn started by a hop-6 message can't
// send hop 7 (default limit 6); the refusal points at `new_thread`, and
// nothing reaches the target.
unittest
{
    import nano.config : Config;
    assert(Config.init.sessionMessagesMaxHops == 6);
    auto mock = new MockClient([call("s1", sendTool, `{"to":"sess-target","text":"hop seven"}`), LLMResponse("done")]);
    auto t = TwoSessions.make("nd-ap-hops", mock);
    scope (exit) t.cleanup();
    t.targetRouter.confirm(false);
    assert(t.agent.messaging.maxHops == 6, "the agent's default limit is 6");
    t.agent.run("[from session abcd1234] reply", new NullEvents, true, null, true, "abcd1234-full-id", 6, "th");
    auto result = lastToolResult(mock);
    assert(result.canFind("thread hop limit reached") && result.canFind("new_thread: true"), result);
    assert(!result.canFind("ask your user"), result);
    Inbound none_;
    assert(!t.targetRouter.takeWaiting(none_), "a refused send never reaches the target");
}

// The per-pair rate cap (issue #350): the 11th send to one target within an
// hour is refused; an hour later it goes through. Times are fake stdTime.
unittest
{
    enum long minute = 60L * 10_000_000L;
    PeerMessaging sent;
    long now = 1_000_000 * minute;
    foreach (i; 0 .. 10)
    {
        assert(sent.rateRefusal("a", "b", now) is null);
        sent.recentSends[PeerMessaging.sendKey("a", "b")] ~= now;
        now += minute;
    }
    auto why = sent.rateRefusal("a", "b", now);
    assert(why.canFind("rate limit reached") && why.canFind("10 messages"), why);
    // The message names only the target: no sender id, no NUL from the key.
    assert(why.canFind("session b ") && !why.canFind("\x00") && !why.canFind("a\x00"), why);
    // Another sender to the same target has its own cap.
    assert(sent.rateRefusal("x", "b", now) is null);
    // Another target is capped separately; 0 means no cap.
    assert(sent.rateRefusal("a", "c", now) is null);
    sent.maxSendsPerHour = 0;
    assert(sent.rateRefusal("a", "b", now) is null);
    sent.maxSendsPerHour = 10;
    // An hour after the first send, its slot frees.
    now = 1_000_000 * minute + 60 * minute;
    assert(sent.rateRefusal("a", "b", now) is null);
    assert(sent.recentSends[PeerMessaging.sendKey("a", "b")].length == 9);
    // Stale targets are pruned: the map stays bounded.
    assert(sent.rateRefusal("a", "z", now + 120 * minute) is null);
    assert(sent.recentSends.length == 0);
    // Hops: user turns send hop 1; a peer turn one more than its input
    // (an older sender's message without a hop counts as hop 1).
    assert(PeerMessaging.sendHop(false, 0) == 1 && PeerMessaging.sendHop(true, 1) == 2 && PeerMessaging.sendHop(true, 0) == 2);
    // A hop at uint.max saturates instead of wrapping to 0 (which would pass the limit).
    assert(PeerMessaging.sendHop(true, uint.max) == uint.max && PeerMessaging.hopRefusal(PeerMessaging.sendHop(true, uint.max), 4) !is null);
    assert(PeerMessaging.hopRefusal(4, 4) is null && PeerMessaging.hopRefusal(5, 4) !is null);
}

// The rate cap in the tool: with a cap of 1 the second send to the same
// target is refused.
unittest
{
    auto both = LLMResponse("", "", [
        ToolCall.fromRaw("s1", sendTool, `{"to":"sess-target","text":"one"}`),
        ToolCall.fromRaw("s2", sendTool, `{"to":"sess-target","text":"two"}`)]);
    auto mock = new MockClient([both, LLMResponse("done")]);
    auto t = TwoSessions.make("nd-ap-rate", mock);
    scope (exit) t.cleanup();
    t.targetRouter.confirm(false);
    t.agent.messaging.maxSendsPerHour = 1;
    t.agent.run("send twice", new NullEvents);
    string[] toolTexts;
    foreach (m; mock.seen[$ - 1])
        if (m.role == Role.tool) toolTexts ~= m.content;
    assert(toolTexts.length == 2);
    assert(toolTexts[0].canFind("delivered"), toolTexts[0]);
    assert(toolTexts[1].canFind("rate limit reached"), toolTexts[1]);
}

// A target with messages off (no listener) reports `not running`; an unknown
// session is an error listing how to find ids.
unittest
{
    auto both = LLMResponse("", "", [
        ToolCall.fromRaw("s1", sendTool, `{"to":"sess-target","text":"hi"}`),
        ToolCall.fromRaw("s2", sendTool, `{"to":"sess-nope","text":"hi"}`)]);
    auto mock = new MockClient([both, LLMResponse("done")]);
    auto t = TwoSessions.make("nd-ap-off", mock);
    scope (exit) t.cleanup();
    t.targetListener.close(); // the target turned messages off

    t.agent.run("send both", new NullEvents);
    auto results = mock.seen[$ - 1];
    string[] toolTexts;
    foreach (m; results)
        if (m.role == Role.tool) toolTexts ~= m.content;
    assert(toolTexts.length == 2, mock.seen[$ - 1].length.stringof);
    assert(toolTexts[0].canFind("not running"), toolTexts[0]);
    assert(toolTexts[1].canFind("no session matches"), toolTexts[1]);
}

import std.conv : to;

// Resuming an interrupted peer-input turn (its id redelivered with no
// sender) re-arms the loop guard and restores the full sender id from the
// persisted message; the hop isn't persisted, so its reply is hop 2.
unittest
{
    import nano.session : PendingInput;
    auto mock = new MockClient([call("s1", sendTool, `{"to":"sess-target","text":"pong"}`), LLMResponse("done")]);
    auto t = TwoSessions.make("nd-ap-resume", mock);
    scope (exit) t.cleanup();
    auto um = Message.user("[from session abcd1234] talk to the target");
    um.fromSession = "abcd1234-full-id";
    t.agent.messages ~= um;
    t.agent.hasPending = true;
    t.agent.pending = PendingInput("in-peer", um.content, t.agent.messages.length - 1);

    t.agent.run(um.content, new NullEvents, true, "in-peer");
    assert(t.agent.messaging.peerTurn, "the resumed peer turn keeps the loop guard");
    assert(t.agent.messaging.inputSender == "abcd1234-full-id", t.agent.messaging.inputSender);
    auto result = lastToolResult(mock);
    assert(result.canFind("delivered") || result.canFind("awaiting confirmation"), result);
    Inbound inbound;
    assert(t.targetRouter.takeWaiting(inbound) && inbound.pm.hop == 2);
    settle(inbound, true);
}

// A legacy steer from a peer with no thread (issue #350): the turn's reply
// continues a thread named after the steer's sender, as an idle delivery does.
unittest
{
    auto mock = new MockClient([call("s1", sendTool, `{"to":"sess-target","text":"reply"}`), LLMResponse("ok")]);
    auto t = TwoSessions.make("nd-ap-ls", mock);
    scope (exit) t.cleanup();
    t.targetRouter.confirm(false);
    t.agent.control.steerWithId("[from session legacy] hi", 1, true, "legacy-sender-id", 1, null);
    t.agent.run("a normal turn", new NullEvents, false);
    assert(lastToolResult(mock).canFind("delivered"), lastToolResult(mock));
    Inbound got;
    assert(t.targetRouter.takeWaiting(got), "the reply arrived");
    assert(got.pm.thread == "legacy-sender-id", got.pm.thread);
    assert(got.pm.hop == 2, "a reply to a peer steer is one hop further");
    settle(got, true);
}

// Uncapped (`maxSendsPerHour == 0`): sends record no timestamps, so the map
// can't grow over a long session.
unittest
{
    auto mock = new MockClient([
        call("s1", sendTool, `{"to":"sess-target","text":"one"}`),
        call("s2", sendTool, `{"to":"sess-target","text":"two"}`), LLMResponse("ok")]);
    auto t = TwoSessions.make("nd-ap-uc", mock);
    scope (exit) t.cleanup();
    t.targetRouter.confirm(false);
    t.agent.messaging.maxSendsPerHour = 0;
    t.agent.run("send twice", new NullEvents);
    Inbound a, b;
    assert(t.targetRouter.takeWaiting(a) && t.targetRouter.takeWaiting(b), "both sends arrived");
    settle(a, true);
    settle(b, true);
    assert(t.agent.messaging.recordedSendCount == 0, "no timestamps recorded when uncapped");

    // Capped: the same sends are recorded.
    auto mock2 = new MockClient([call("s3", sendTool, `{"to":"sess-target","text":"three"}`), LLMResponse("ok")]);
    t.agent.client = mock2;
    t.agent.messaging.maxSendsPerHour = 10;
    t.agent.run("send once", new NullEvents);
    Inbound c;
    assert(t.targetRouter.takeWaiting(c));
    settle(c, true);
    assert(t.agent.messaging.recordedSendCount == 1);
}

// `new_thread: true` at the cap (issue #545): the same hop-6 turn sends at
// hop 1 on a new thread (a new contextId).
unittest
{
    auto mock = new MockClient([call("s1", sendTool, `{"to":"sess-target","text":"go on","new_thread":true}`),
        LLMResponse("done")]);
    auto t = TwoSessions.make("nd-ap-newthread", mock);
    scope (exit) t.cleanup();
    t.targetRouter.confirm(false);
    t.agent.run("[from session abcd1234] reply", new NullEvents, true, null, true, "abcd1234-full-id", 6, "th");
    assert(lastToolResult(mock).canFind("delivered"), lastToolResult(mock));
    Inbound got;
    assert(t.targetRouter.takeWaiting(got) && got.pm.hop == 1, "a new thread starts at hop 1");
    assert(got.pm.thread != "th" && got.pm.thread.canFind("sess-sender/"), got.pm.thread);
    settle(got, true);
}

// A user steer mid-turn (issue #545) resets the hop count of a hop-6 peer
// turn: the next send goes out at hop 1 without `new_thread`.
unittest
{
    auto mock = new MockClient([call("s1", sendTool, `{"to":"sess-target","text":"approved"}`), LLMResponse("done")]);
    auto t = TwoSessions.make("nd-ap-steer-reset", mock);
    scope (exit) t.cleanup();
    t.targetRouter.confirm(false);
    t.agent.control.startTurn();
    t.agent.control.steer("yes, go ahead and tell it");
    t.agent.run("[from session abcd1234] reply", new NullEvents, false, null, true, "abcd1234-full-id", 6, "th");
    assert(lastToolResult(mock).canFind("delivered"), lastToolResult(mock));
    Inbound got;
    assert(t.targetRouter.takeWaiting(got) && got.pm.hop == 1 && got.pm.thread != "th", got.pm.thread);
    settle(got, true);
}

// An answer to the `question` tool mid-turn (issue #545) resets the hop
// count of a hop-6 peer turn too.
unittest
{
    import nano.question : Answer, Answered, QuestionBroker, questionDefinition = definition;
    import nano.safeio : spawn;
    import nano.clock : sleepFor;
    import std.datetime : msecs;
    auto mock = new MockClient([call("q1", "question", `{"questions":[{"question":"Relay it?"}]}`),
        call("s1", sendTool, `{"to":"sess-target","text":"approved"}`), LLMResponse("done")]);
    auto t = TwoSessions.make("nd-ap-answer-reset", mock);
    scope (exit) t.cleanup();
    t.targetRouter.confirm(false);
    auto questions = QuestionBroker.make;
    questions.interactive = true;
    t.agent.questions = questions;
    t.agent.tools.register(questionDefinition, (JSONValue a) => questions.run(a));
    static void answer(QuestionBroker b)
    {
        while (b.pending is null) sleepFor(1.msecs);
        b.resolve(Answer(Answered(["yes"])));
    }
    auto th = spawn(&answer, questions);
    t.agent.run("[from session abcd1234] reply", new NullEvents, true, null, true, "abcd1234-full-id", 6, "th");
    th.join();
    assert(lastToolResult(mock).canFind("delivered"), lastToolResult(mock));
    Inbound got;
    assert(t.targetRouter.takeWaiting(got) && got.pm.hop == 1 && got.pm.thread != "th", got.pm.thread);
    settle(got, true);
}

// The same reset applies when `question` and `session_send` come in one
// model response (issue #545): the answer counts before the send's hop.
unittest
{
    import nano.question : Answer, Answered, QuestionBroker, questionDefinition = definition;
    import nano.safeio : spawn;
    import nano.clock : sleepFor;
    import std.datetime : msecs;
    auto mock = new MockClient([LLMResponse("", "", [
        ToolCall.fromRaw("q1", "question", `{"questions":[{"question":"Relay it?"}]}`),
        ToolCall.fromRaw("s1", sendTool, `{"to":"sess-target","text":"approved"}`)]),
        LLMResponse("done")]);
    auto t = TwoSessions.make("nd-ap-answer-same", mock);
    scope (exit) t.cleanup();
    t.targetRouter.confirm(false);
    auto questions = QuestionBroker.make;
    questions.interactive = true;
    t.agent.questions = questions;
    t.agent.tools.register(questionDefinition, (JSONValue a) => questions.run(a));
    static void answer(QuestionBroker b)
    {
        while (b.pending is null) sleepFor(1.msecs);
        b.resolve(Answer(Answered(["yes"])));
    }
    auto th = spawn(&answer, questions);
    t.agent.run("[from session abcd1234] reply", new NullEvents, true, null, true, "abcd1234-full-id", 6, "th");
    th.join();
    string[] texts;
    foreach (m; mock.seen[$ - 1])
        if (m.role == Role.tool) texts ~= m.content;
    assert(texts.length == 2 && texts[1].canFind("delivered"), texts.to!string);
    Inbound got;
    assert(t.targetRouter.takeWaiting(got) && got.pm.hop == 1 && got.pm.thread != "th", got.pm.thread);
    settle(got, true);
}

// Answers and peer steers apply in arrival order (issue #545): a hop-6
// peer steer queued while `question` waits, then the user's answer, leaves
// the turn reset, so the next send goes out at hop 1.
unittest
{
    import nano.question : Answer, Answered, QuestionBroker, questionDefinition = definition;
    import nano.safeio : spawn;
    import nano.clock : sleepFor;
    import std.datetime : msecs;
    auto mock = new MockClient([call("q1", "question", `{"questions":[{"question":"Relay it?"}]}`),
        call("s1", sendTool, `{"to":"sess-target","text":"approved"}`), LLMResponse("done")]);
    auto t = TwoSessions.make("nd-ap-answer-order", mock);
    scope (exit) t.cleanup();
    t.targetRouter.confirm(false);
    auto questions = QuestionBroker.make;
    questions.interactive = true;
    t.agent.questions = questions;
    t.agent.tools.register(questionDefinition, (JSONValue a) => questions.run(a));
    static void answer(QuestionBroker b, shared TurnControl c)
    {
        while (b.pending is null) sleepFor(1.msecs);
        c.steerWithId("[from session abcd1234] more", 1, true, "abcd1234-full-id", 6, "th");
        b.resolve(Answer(Answered(["yes"])));
    }
    auto th = spawn(&answer, questions, t.agent.control.nonNull);
    t.agent.run("relay to the target", new NullEvents);
    th.join();
    assert(lastToolResult(mock).canFind("delivered"), lastToolResult(mock));
    Inbound got;
    assert(t.targetRouter.takeWaiting(got) && got.pm.hop == 1 && got.pm.thread != "th", got.pm.thread);
    settle(got, true);
}

// A hop-6 peer steer queued before an answer that a same-response
// `session_send` consumed (issue #545) is still reset by that answer when
// applied at the next call: a second send in the next response goes at hop 1.
unittest
{
    import nano.question : Answer, Answered, QuestionBroker, questionDefinition = definition;
    import nano.safeio : spawn;
    import nano.clock : sleepFor;
    import std.datetime : msecs;
    auto mock = new MockClient([LLMResponse("", "", [
        ToolCall.fromRaw("q1", "question", `{"questions":[{"question":"Relay it?"}]}`),
        ToolCall.fromRaw("s1", sendTool, `{"to":"sess-target","text":"first"}`)]),
        call("s2", sendTool, `{"to":"sess-target","text":"second"}`), LLMResponse("done")]);
    auto t = TwoSessions.make("nd-ap-answer-consumed", mock);
    scope (exit) t.cleanup();
    t.targetRouter.confirm(false);
    auto questions = QuestionBroker.make;
    questions.interactive = true;
    t.agent.questions = questions;
    t.agent.tools.register(questionDefinition, (JSONValue a) => questions.run(a));
    static void answer(QuestionBroker b, shared TurnControl c)
    {
        while (b.pending is null) sleepFor(1.msecs);
        c.steerWithId("[from session abcd1234] more", 1, true, "abcd1234-full-id", 6, "th");
        b.resolve(Answer(Answered(["yes"])));
    }
    auto th = spawn(&answer, questions, t.agent.control.nonNull);
    t.agent.run("relay to the target", new NullEvents);
    th.join();
    assert(lastToolResult(mock).canFind("delivered"), lastToolResult(mock));
    foreach (i; 0 .. 2)
    {
        Inbound got;
        assert(t.targetRouter.takeWaiting(got) && got.pm.hop == 1 && got.pm.thread != "th", got.pm.thread);
        settle(got, true);
    }
}

// A user steer queued during a tool batch (issue #545) resets the hop of a
// later `session_send` in the same batch, before the turn reads its text.
unittest
{
    auto mock = new MockClient([LLMResponse("", "", [
        ToolCall.fromRaw("p1", "poke", `{}`),
        ToolCall.fromRaw("s1", sendTool, `{"to":"sess-target","text":"approved"}`)]),
        LLMResponse("done")]);
    auto t = TwoSessions.make("nd-ap-steer-batch", mock);
    scope (exit) t.cleanup();
    t.targetRouter.confirm(false);
    auto control = t.agent.control;
    t.agent.tools.register(ToolDefinition("poke", "queue a user steer", parseJSON(`{"type":"object"}`)),
        (JSONValue _) { control.steer("yes, tell it"); return "ok"; });
    t.agent.run("[from session abcd1234] reply", new NullEvents, true, null, true, "abcd1234-full-id", 6, "th");
    string[] texts;
    foreach (m; mock.seen[$ - 1])
        if (m.role == Role.tool) texts ~= m.content;
    assert(texts.length == 2 && texts[1].canFind("delivered"), texts.to!string);
    Inbound got;
    assert(t.targetRouter.takeWaiting(got) && got.pm.hop == 1 && got.pm.thread != "th", got.pm.thread);
    settle(got, true);
}

// `new_thread` sends count toward the hourly per-target cap (issue #545):
// after nine earlier sends this hour, the 10th (a new thread) goes out and
// the 11th to the same target is refused.
unittest
{
    import nano.clock : stdTimeNow;
    auto mock = new MockClient([LLMResponse("", "", [
        ToolCall.fromRaw("s1", sendTool, `{"to":"sess-target","text":"ten","new_thread":true}`),
        ToolCall.fromRaw("s2", sendTool, `{"to":"sess-target","text":"eleven","new_thread":true}`)]),
        LLMResponse("done")]);
    auto t = TwoSessions.make("nd-ap-newthread-rate", mock);
    scope (exit) t.cleanup();
    t.targetRouter.confirm(false);
    t.agent.messaging.maxSendsPerHour = 10;
    foreach (i; 0 .. 9) t.agent.messaging.recentSends[PeerMessaging.sendKey("sess-sender", "sess-target")] ~= stdTimeNow;
    t.agent.run("[from session abcd1234] reply", new NullEvents, true, null, true, "abcd1234-full-id", 6, "th");
    string[] texts;
    foreach (m; mock.seen[$ - 1])
        if (m.role == Role.tool) texts ~= m.content;
    assert(texts.length == 2, texts.length.to!string);
    assert(texts[0].canFind("delivered"), texts[0]);
    assert(texts[1].canFind("rate limit reached") && texts[1].canFind("ask your user"), texts[1]);
    Inbound got;
    assert(t.targetRouter.takeWaiting(got) && got.pm.hop == 1);
    settle(got, true);
}

// A message for a machine that can't be reached (issue #664) is kept, in
// order, and the sender is told until when; the hourly cap counts it. Without
// the queue, or for a machine nobody configured, the send fails.
unittest
{
    import nano.outbox : lease, waitingFor;
    import nano.remote_proto : Remote;
    import nano.remotes : Site;
    LLMResponse[] calls;
    foreach (i, to; ["perf@away", "perf@away", "perf@away", "perf@typo", "docs@away"])
        calls ~= call(format("s%s", i), sendTool, format(`{"to":"%s","text":"text %s"}`, to, i));
    auto mock = new MockClient(calls ~ LLMResponse("done"));
    auto t = TwoSessions.make("nd-ap-away", mock);
    scope (exit) t.cleanup();
    t.agent.site = some(Site(t.peers, buildPath(t.root, "sessions"), "here", "test", [Remote("away", "away", false)].idup));
    t.agent.messaging.maxSendsPerHour = 2;
    t.agent.run("send", new NullEvents, true, null, true, "sess-peer", 3, "th");
    string[] texts;
    foreach (m; mock.seen[$ - 1]) if (m.role == Role.tool) texts ~= m.content;
    assert(texts.length == 5);
    assert(texts[0].canFind("queued: machine offline: away: not linked. The message is kept on this machine until 20"), texts[0]);
    assert(texts[0].canFind("couldn't be checked") && texts[0].canFind("Don't resend"), texts[0]);
    assert(texts[1].canFind("queued: away: earlier messages are still waiting"), texts[1]);
    assert(texts[2].canFind("rate limit reached"), texts[2]);
    assert(texts[3].canFind("unreachable: typo: no machine"), texts[3]);
    assert(texts[4].canFind("queued"), texts[4]);
    const kept = lease(t.peers, "away");
    assert(kept.length == 3 && kept[0].pm.text == "text 0" && kept[1].pm.text == "text 1" && kept[2].to == "docs");
    assert(kept[0].pm.hop == 4 && kept[0].pm.thread == "th" && kept[0].pm.keep == 25 * 3600);
    assert(kept[0].pm.messageId.length > 32 && kept[0].pm.messageId != kept[1].pm.messageId);
    assert(waitingFor(t.peers, "typo") == 0);

    t.agent.client = new MockClient([call("z", sendTool, `{"to":"x@gone","text":"no"}`), LLMResponse("done")]);
    t.agent.site = some(Site(t.peers, buildPath(t.root, "sessions"), "here", "test", [Remote("gone", "gone", false)].idup));
    t.agent.messaging.queueHours = 0;
    t.agent.run("send", new NullEvents);
    assert(waitingFor(t.peers, "gone") == 0);
}

// A crash between logging a message and removing the file that kept it: the
// resumed session doesn't get it again, and it isn't logged as undelivered. A
// message that only the input record names was never in the conversation: that
// one comes back.
unittest
{
    import nano.clock : FakeClock, wallNow;
    import nano.outbox : giveUpTaken, remember, takenIn, takenName;
    import nano.peers : PeerMessage, PeerRequest, ReplyCell, readOwnSmall, replaceRegistryFile;
    import nano.safeio : Shared;
    import core.atomic : atomicLoad;
    import core.time : hours;
    import std.file : SpanMode, dirEntries, readText, write;
    auto root = buildPath(tempDir, "nd-ap-crash"), peers = buildPath(root, "peers"), sessions = buildPath(root, "sessions");
    if (root.exists) rmdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    assert(ensureDir(peers));
    mkdirRecurse(sessions);
    assert(replaceRegistryFile(peers, buildPath(peers, "sess-t.dir"), sessions ~ "\n"));
    auto agent = new Agent(new MockClient([LLMResponse("one"), LLMResponse("two")]), new ToolRegistry, Policy.init, "sys");
    auto log = new SessionLog(sessions, "mock/m", root, "sess-t");
    agent.log = some(log);
    scope (exit) log.close();

    // The file of a new message, and where it is.
    string take(string id, out string path)
    {
        auto pm = PeerMessage("s@laptop", "t", "text " ~ id, id);
        pm.keep = 7200;
        string file;
        assert(!remember(peers, [pm], "sess-t", file).isNone);
        foreach (e; dirEntries(buildPath(peers, "remotes"), "*.taken", SpanMode.shallow)) path = e.name;
        return file;
    }
    // Whether a resumed session gets what is left.
    bool comesBack()
    {
        auto router = PeerRouter.make(atomicLoad(new shared TurnControl));
        router.confirm(false);
        auto req = PeerRequest(PeerMessage("sess-t"), Shared!ReplyCell.make, null, peers);
        req.unread = true;
        router.requests.put(req);
        auto queue = MessageQueue.make;
        router.routePending(queue);
        Inbound got;
        return router.takeWaiting(got);
    }

    foreach (steered; [false, true])
    {
        string path;
        immutable file = take(steered ? "m2" : "m1", path), content = readText(path);
        if (steered) agent.control.steerWithId("[from session x] steer", 7, true, "s@laptop", 1, null, file);
        else agent.takenInput = file;
        agent.run("[from session x] go", new NullEvents, false, null, !steered, steered ? null : "s@laptop");
        assert(!path.exists, "removed once it is logged");
        write(path, content); // the crash came first
        assert(!comesBack() && !path.exists, "it was read");
        write(path, content);
        auto clock = FakeClock.install(wallNow);
        clock.advance(3.hours); // nobody resumed it in time
        assert(giveUpTaken(peers, takenIn(peers)[0]) && !path.exists);
        assert(!buildPath(peers, "remotes", "undelivered.log").exists, "it did arrive");
    }

    string path;
    take("m3", path);
    log.input("in-x", "text m3", "s@laptop");
    assert(comesBack() && path.exists);
}
