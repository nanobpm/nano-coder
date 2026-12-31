/// Port of the src/permissions.rs test module. Every check runs from
/// `/work/project` unless a test sets up a real directory.
module nano.permissions_test;

@safe:
import nano.clock : stdTimeNow;

version (unittest):

import std.algorithm : canFind;
import std.format : format;
import std.json : JSONValue, parseJSON;
import std.file : mkdirRecurse, write, symlink, rmdirRecurse, tempDir, exists;
import std.path : buildPath;
import std.conv : to;
import std.process : thisProcessID;
import nano.permissions;
import std.sumtype : match;
import nano.paths : joinPath, homeDir;

private:

JSONValue cmdArgs(string c) { return JSONValue(["command": c]); }

Policy policy(string[] allow, string[] deny)
{
    Policy p;
    foreach (r; allow) p.allow ~= parseRule(r);
    foreach (r; deny) p.deny ~= parseRule(r);
    return p;
}

string check(Policy p, string command) { return p.checkIn("bash", cmdArgs(command), "/work/project"); }

string blocked(string command)
{
    auto e = check(Policy.init, command);
    assert(e !is null, "expected blocked: " ~ command);
    return e;
}

void allowed(string command)
{
    auto e = check(Policy.init, command);
    assert(e is null, command ~ ": " ~ e);
}

/// The decision for a command at the test cwd (issue #164).
PermissionVerdict decideWith(Policy p, string command) { return p.verdictIn("bash", cmdArgs(command), "/work/project"); }

bool asksWith(Policy p, string command)
{
    return decideWith(p, command).match!((PermAsk _) => true, _ => false);
}

bool allowsWith(Policy p, string command)
{
    return decideWith(p, command).match!((PermAllow _) => true, _ => false);
}

/// The command needs the user's approval (an unverifiable loop, #164).
string asks(string command)
{
    string reason;
    immutable got = decideWith(Policy.init, command).match!((PermAsk a) { reason = a.reason; return true; }, _ => false);
    assert(got, command ~ ": expected Ask, got " ~ decideWith(Policy.init, command).to!string);
    return reason;
}

void denied(string command)
{
    auto r = check(Policy.init, command);
    assert(r !is null, "`" ~ command ~ "` must not be allowed");
}

bool isErr(string r) nothrow { return r !is null; }
bool isOk(string r) nothrow { return r is null; }
string unwrapErr(string r) nothrow { assert(r !is null, "expected an error"); return r; }
void unwrapOk(string r) { assert(r is null, r); }

shared size_t counter;

string tmpDir(string prefix)
{
    import core.atomic : atomicOp;
    import std.datetime.systime : Clock;
    return buildPath(tempDir, format("%s-%s-%s-%s", prefix, thisProcessID, stdTimeNow, atomicOp!"+="(counter, 1)));
}

public import nano.safeio : realPath;

void rmrf(string p) nothrow { try rmdirRecurse(p); catch (Exception) {} }

// rust: permissions.rs::static_guard_is_advisory_and_fails_closed_on_uninspectable_input
unittest // static_guard_is_advisory_and_fails_closed_on_uninspectable_input
{
    // Defect-CLASS invariant (see SECURITY.md): the static guard is a
    // best-effort ADVISORY layer, not the security boundary. It is NOT
    // expected to be complete over a Turing-complete shell — the OS sandbox
    // contains the documented static-bypass classes it cannot see through.
    // What it MUST do is fail CLOSED on the one bounded case it can
    // recognise as uninspectable: a command body computed at run time that
    // it cannot parse at all.
    assert(blocked("bash -c \"$CMD\"").canFind("computed at run time"));
    assert(blocked("CMD=$(cat x); bash -c \"$CMD arg\"").canFind("computed at run time"));
    assert(blocked("sh -c \"$(cat payload)\"").canFind("computed at run time"));
}

// rust: permissions.rs::readonly_loop_bodies_are_allowed_by_effect
unittest // readonly_loop_bodies_are_allowed_by_effect
{
    // Regression from #119: counting tests per file is a read-only
    // inspection even though the value bound to `f` is not tracked.
    allowed(
        "for f in src/*.rs src/providers/*.rs; do echo \"$(grep -c '#\\[test\\]' $f) $f\"; done | sort -rn | head -20",
    );
    allowed("while IFS= read -r line; do printf '%s\\n' \"$line\"; done < input.txt");
    allowed("until grep -q ready status.txt; do cat status.txt; done");
    allowed("for f in src/*.rs; do if grep -q TODO \"$f\"; then echo \"$f\"; fi; done");
    allowed("for f in src/*.rs; do for word in one two; do echo \"$word $f\"; done; done");
    allowed("for f in src/*.rs; do n=$(grep -c TODO \"$f\"); echo \"$n $f\"; done");
    allowed("for f in src/*.rs; do grep -n TODO \"$f\" 2>/dev/null; done");
    allowed("for f in *.txt; do sort -- \"$f\"; done");
    allowed("bash -c 'for f in *.txt; do cat \"$f\"; done'");

    // A destructive, executable, or merely unclassified body remains
    // fail-closed, and the error identifies the command responsible.
    // A glob list cannot be unrolled (its values are run-time paths), so
    // `rm -rf "$f"` stays a loop-variable fail-closed in the guard.
    auto err = blocked("for f in *; do rm -rf \"$f\"; done");
    assert(err.canFind("`rm -r $f`") && err.canFind("loop variable"), err);
    // Issue #617: a loop body command faces the same checks as a top-level
    // one, so running a script or an unlisted program is no longer refused.
    allowed("for f in *.sh; do bash \"$f\"; done");
    allowed("for f in *.py; do python3 \"$f\"; done");
    allowed("for f in *.sh; do source \"$f\"; done");
    allowed("for f in *; do touch \"$f\"; done");
    allowed("for f in *; do frobnicate \"$f\"; done");
    err = blocked("for f in *; do echo x > \"$f\"; done");
    assert(err.canFind("write redirect to `$f`") && err.canFind("without the sandbox"), err);
    err = blocked("while read l; do eval \"$l\"; done < f");
    assert(err.canFind("computed at run time"), err);
    err = blocked("for c in id whoami; do $c; done");
    assert(err.canFind("body command `$c`") && err.canFind("computed at run time"));
    err = blocked("for f in *; do echo \"$f\"; done > out.txt");
    assert(err.canFind("write redirect to `out.txt`"), err);
    assert(blocked("for f in *.txt; do sort \"$f\"; done").canFind("put `--` before it"));
    allowed("for f in *.txt; do sort -o out.txt input.txt; done"); // a write judged like a top-level one (#617)
    allowed("for f in *; do file -C; done"); // a write judged like a top-level one (#617)
    assert(blocked("for f in *; do PATH=/tmp/evil grep x \"$f\"; done").canFind("assigns `PATH`"));
}

// rust: permissions.rs::readonly_loop_closes_review_round2_safety_gaps
unittest // readonly_loop_closes_review_round2_safety_gaps
{
    // #1 A command substitution in a loop header or condition runs on the
    // parent shell. The parser emits it before the loop, so it must still be
    // held to the loop's read-only rules rather than slip through as an
    // ordinary command — for both `for` headers and `while` conditions.
    assert(blocked("for f in \"$(printf x > out)\"; do :; done").canFind("write redirect to `out`"));
    // Issue #617: other header commands face the top-level checks.
    allowed("while echo \"$(touch out)\"; do break; done");
    allowed("for f in \"$(rm -rf junk)\"; do :; done");
    assert(blocked("for f in \"$(rm -rf /)\"; do :; done").canFind("root"));
    // A read-only header/condition substitution is still allowed.
    allowed("for f in \"$(grep -l TODO README.md)\"; do echo \"$f\"; done");
    allowed("while test -n \"$(cat marker)\"; do break; done");

    // #2 A loop leaves its variable holding the last iterated value, which the
    // guard cannot know. A destructive operand that depends on it must fail
    // closed instead of resolving against a stale pre-loop literal.
    assert(blocked("d=./scratch; for d in /etc; do :; done; rm -rf \"$d\"").canFind("loop variable"));
    assert(blocked("for d in /etc; do :; done; rm -rf \"$d\"").canFind("loop variable"));
    assert(blocked("for d in /etc; do :; done; chmod -R 777 \"$d\"").canFind("loop variable"));
    assert(blocked("select d in a b; do :; done; rm -rf \"${d}\"").canFind("loop variable"));

    // #3 `[[ ... ]]` is a conditional, not a command runner: its operands are
    // data, so a read-only test is allowed in both body and condition.
    allowed("for f in a b; do [[ \"$f\" == a ]] && echo \"$f\"; done");
    allowed("for f in a b; do if [[ \"$f\" == a ]]; then echo \"$f\"; fi; done");
    allowed("while [[ -f marker ]]; do cat marker; break; done");
    allowed("[[ -f foo ]] && cat foo");

    // #4 The loop variable is itself an assignment; a dangerous name rebinds
    // command lookup, so reject it in `for`/`select` headers.
    assert(blocked("for PATH in /tmp/evil; do ls; done").canFind("binds `PATH`"));
    assert(blocked("select PATH in a b; do ls; done").canFind("binds `PATH`"));
    assert(blocked("for LD_PRELOAD in /tmp/x; do ls; done").canFind("binds `LD_PRELOAD`"));

    // #5 `read` and `printf -v` assign variables without a `NAME=value` word.
    // Reject dangerous or computed destinations and uninspectable options.
    assert(blocked("for f in x; do printf -v PATH '%s' /tmp/evil; cat input; done").canFind("writes `PATH`"));
    assert(blocked("while read -r PATH; do cat x; done < input").canFind("writes `PATH`"));
    assert(blocked("for f in x; do read -a PATH; cat input; done").canFind("writes `PATH`"));
    assert(blocked("for f in x; do read -r \"$dest\"; cat input; done").canFind("computed at run time"));
    // Benign variable writes stay allowed.
    allowed("for f in x; do read -r name; echo \"$name\"; done");
    // Any `printf -v` in a loop is refused as a class (issue #617).
    assert(blocked("for f in x; do printf -v count '%d' 5; echo \"$count\"; done").canFind("printf -v"));

    // #6 An unquoted glob can expand to a filename beginning with `-`, so it
    // is as unsafe as a computed word in option position: require `--`.
    assert(blocked("for f in input; do sort *; done").canFind("put `--`"));
    allowed("for f in input; do file *; done"); // no `file` option is refused since #617
    allowed("for f in input; do sort -- *; done");
}

// rust: permissions.rs::readonly_loop_closes_review_round3_safety_gaps
unittest // readonly_loop_closes_review_round3_safety_gaps
{
    // #1 A `for`/`select` header rebinds its variable, and a loop body can
    // rebind any name. Command lookup, redirect sinks and `cd` read the
    // assignment map directly, so a stale pre-loop literal there would inspect
    // the wrong program/path. Every loop-bound name must fail closed.
    assert(blocked("c=echo; for c in rm; do :; done; \"$c\" -rf /etc").canFind("computed at run time"));
    assert(blocked("D=/dev/null; for D in /dev/sda; do :; done; echo x > \"$D\"").canFind("computed at run time"));

    // #2 A negated `while`/`until` condition (`while ! grep ...`) must inspect
    // the command after the control keyword, not reject the loop outright.
    allowed("while ! grep -q ready status.txt; do cat status.txt; done");
    allowed("until ! test -f lock; do cat lock; done");
    allowed("while ! touch out; do :; done");

    // #3 A `read` destination that is a glob (or array `-a *`) expands to a
    // filename at run time, so its real name — possibly `PATH` — is unknown.
    assert(blocked("for f in x; do read *; cat input; done").canFind("filename expansion"));
    assert(blocked("for f in x; do read -a *; cat input; done").canFind("filename expansion"));

    // #4 A `printf` `%n` conversion writes a shell variable through an operand,
    // bypassing the `-v` check; a computed format could hide one. Fail closed.
    assert(blocked("for f in x; do printf -- '%n' PATH; cat input; done").canFind("%n"));
    assert(blocked("for f in x; do printf \"$fmt\" PATH; cat input; done").canFind("computed at run time"));
    // A literal percent (`%%n`) is not a conversion, and ordinary formats stay allowed.
    allowed("for f in x; do printf '%%n\\n'; echo done; done");
    allowed("for f in x; do printf '%s\\n' \"$f\"; done");

    // #5 GNU `sort`/`file` accept unambiguous long-option abbreviations, so a
    // prefix of a file-writing option (`--out=`, `--com...`) must be rejected too.
    // An abbreviated value-taking option still can't be told from `--`.
    assert(blocked("for f in input; do sort --out=result input; done").canFind("spell the option in full"));
    // An abbreviated value-taking option still can't be told from `--`.
    assert(blocked("for f in input; do sort --o result input; done").canFind("spell the option in full"));
    assert(blocked("for f in input; do sort --compress=gzip input; done").canFind("runs another program"));
    allowed("for f in input; do file --comp magic; done"); // a write judged like a top-level one (#617)
    // An unrelated long option that is not a prefix of a dangerous one is allowed.
    allowed("for f in input; do sort --check input; done");

    // #6 A loop body that rebinds a name through assignment or `read`/`printf -v`
    // leaves it holding an unknown value, so a later destructive operand on it
    // must fail closed rather than resolve against a pre-loop literal.
    assert(blocked("d=./scratch; for f in x; do d=/etc; done; rm -rf \"$d\"").canFind("loop variable"));
    assert(blocked("d=./scratch; for f in x; do read d; done; rm -rf \"$d\"").canFind("loop variable"));
    assert(blocked("d=./scratch; while read d; do :; done < input; rm -rf \"$d\"").canFind("loop variable"));
    assert(blocked("d=./scratch; for f in x; do printf -v d '%s' /etc; done; rm -rf \"$d\"").canFind("printf -v"));
    // A glob-list loop is not unrolled: its nested script still rebinds.
    assert(blocked("d=./scratch; for f in *; do eval 'trap d=/etc DEBUG'; done; rm -rf \"$d\"").canFind("rebind"));
    // A script in a child process keeps its own variables: unknown, not empty.
    assert(blocked("env sh -c 'NC_TARGET_617=/etc; rm -rf \"$NC_TARGET_617\"'").canFind("rebind"));
    assert(blocked("d=./s; env sh -c 'd=/etc; rm -rf \"$d\"'").canFind("rebind"));
    // A child-process wrapper named only as data runs nothing: the tracked
    // value stays trusted.
    foreach (c; ["d=./scratch; echo watch true; rm -rf \"$d\"", "d=./scratch; echo ssh host true; rm -rf \"$d\"",
            "d=./scratch; echo env -S true; rm -rf \"$d\"", "d=./scratch; echo env sh -c true; rm -rf \"$d\"",
            "d=./scratch; env echo sh -c true; rm -rf \"$d\""])
        allowed(c);
    // In executable position, behind wrappers, they still distrust variables.
    foreach (c; ["d=./scratch; watch true; rm -rf \"$d\"", "d=./scratch; nohup ssh host true; rm -rf \"$d\"",
            "d=./scratch; env -S true; rm -rf \"$d\"", "d=./scratch; sudo env sh -c true; rm -rf \"$d\""])
        assert(blocked(c).length, c);
    // After a rebinding loop, `cd` and computed programs use no stale value.
    assert(blocked("d=./scratch; for f in a; do source rebind.sh; done; cd \"$d\"; rm -rf cron.d").length);

    // #7 A loop header behind a leading control keyword (`then`, `!`) still runs
    // its header substitution on the parent shell; it must be flagged.
    allowed("if true; then for f in \"$(touch out)\"; do :; done; fi");
    assert(blocked("if true; then for f in \"$(echo x > out)\"; do :; done; fi").canFind("write redirect"));

    // #8 A command substitution in a loop condition's redirect target also runs
    // on the parent shell; parsing it via the redirect path must still mark it.
    allowed("while read line < \"$(touch out; echo /dev/null)\"; do :; done");
    assert(blocked("while read line < \"$(echo x > out; echo /dev/null)\"; do :; done").canFind("write redirect"));
    // A read-only redirect-target substitution in a loop condition stays allowed.
    allowed("while read line < \"$(echo input)\"; do cat input; break; done");
}

// rust: permissions.rs::readonly_loop_closes_review_round4_safety_gaps
unittest // readonly_loop_closes_review_round4_safety_gaps
{
    // #1 A header substitution is itself a command sequence, so a read-only
    // `if` or nested `for` inside it must be classified command-by-command,
    // not rejected on its first keyword.
    allowed("for f in \"$(if true; then echo input; fi)\"; do cat \"$f\"; done");
    allowed("for f in \"$(for g in y; do echo \"$g\"; done)\"; do cat \"$f\"; done");
    // ...but a writing command anywhere inside the sequence is still rejected.
    assert(blocked("for f in \"$(if true; then echo x > out; fi)\"; do :; done")
            .canFind("write redirect"));
    assert(blocked("for f in \"$(for g in y; do echo x > \"$g\"; done)\"; do :; done")
            .canFind("write redirect"));

    // #2 A computed or glob `printf` option word can carry `-v` (a file named
    // `-vPATH` turns `printf * ...` into `printf -vPATH ...`), and a glob
    // format can expand to a `%n` filename. Reject both; operands after a
    // literal format stay dynamic-tolerant.
    assert(blocked("for opt in v; do printf -$opt PATH '%s' /tmp/evil; cat input; done").canFind("computed or glob"));
    assert(blocked("for f in x; do printf %* PATH; cat input; done").canFind("filename expansion"));
    allowed("for f in x; do printf '%s\\n' \"$f\"; done");

    // #3 A standalone `--` can be an option *value* rather than the option
    // terminator: `sort -T -- -o result` runs `-T --`, leaving `-o result`
    // to overwrite `result`. Value-aware parsing must keep scanning past it.
    allowed("for f in input; do sort -T -- -o result input; done"); // a write judged like a top-level one (#617)
    // A real `--` terminator still ends the option scan.
    allowed("for f in input; do sort -- -o input; done");

    // #4 The write collector must unwrap `builtin`/`command` the way the
    // read-only classifier does, so a wrapped `printf -v`/`read` rebind is
    // not checked against a stale pre-loop literal.
    assert(blocked("d=./scratch; for f in x; do builtin printf -v d '%s' /etc; done; rm -rf \"$d\"")
            .canFind("printf -v"));
    assert(blocked("d=./scratch; for f in x; do command read d; done; rm -rf \"$d\"").canFind("loop variable"));

    // #5 `read` with no destination writes the implicit `REPLY`, and `select`
    // writes the raw input line to `REPLY` even for an invalid pick, so both
    // leave `REPLY` holding a run-time value.
    assert(blocked("REPLY=./scratch; while read -r; do break; done; rm -rf \"$REPLY\"").canFind("loop variable"));
    assert(blocked("REPLY=./scratch; select f in x; do break; done; rm -rf \"$REPLY\"").canFind("loop variable"));

    // Edge cases for the header-substitution sequence classification (#1):
    // two substitutions in one header form two separate runs, and a writing
    // command in the second is still caught.
    allowed("for f in \"$(echo a)\" \"$(echo b)\"; do cat \"$f\"; done");
    assert(blocked("for f in \"$(echo a)\" \"$(echo x > out)\"; do :; done").canFind("write redirect"));
    // A `select` header with a substitution routes through classification too.
    assert(blocked("select f in \"$(echo x > out)\"; do :; done").canFind("write redirect"));

    // Edge cases for value-aware option parsing (#3): a value-taking option
    // consumes its value word, so a dangerous option after it is still seen.
    allowed("for f in input; do sort -T -- --output=result input; done"); // a write judged like a top-level one (#617)
    // A benign value-taking option with a real terminator stays allowed.
    allowed("for f in input; do sort -t : -- input; done");
}

// rust: permissions.rs::readonly_loop_closes_review_round5_safety_gaps
unittest // readonly_loop_closes_review_round5_safety_gaps
{
    // #1 A header substitution is reclassified from its cloned records (flags
    // cleared), not its display text, so a write *redirection* inside a
    // conditional header substitution is no longer discarded and accepted.
    assert(blocked("for f in \"$(if true; then printf x > out; fi)\"; do :; done").canFind("write redirect"));
    // A safe-device redirect inside the same substitution stays allowed.
    allowed("for f in \"$(if true; then echo x > /dev/null; fi)\"; do cat \"$f\"; done");

    // #2 A value-taking `read` option whose value word is an unquoted
    // expansion or glob can word-split into extra destinations (`read -p $p`
    // with $p='prompt PATH' reads into PATH), so reject it; a quoted value
    // stays one argument and is allowed.
    assert(blocked("for p in 'prompt PATH'; do read -p $p; cat input; done").canFind("cannot be inspected"));
    allowed("for p in x; do read -p \"$p\"; cat input; done");

    // #3 `sort`'s valueless flags (`-n`, `--merge`) must not consume the next
    // word, or they would hide a following file-writing option.
    allowed("for f in input; do sort -n -o result input; done"); // a write judged like a top-level one (#617)
    allowed("for f in input; do sort --merge --output=result input; done"); // a write judged like a top-level one (#617)
    allowed("for f in input; do sort -n -r input; done");

    // #4 `file -d` is a valueless debug flag (so it cannot hide `-C`), while
    // `-F`/`--separator` take a value (so a consumed `--` is not the
    // terminator).
    allowed("for f in x; do file -d -C -m magic input; done"); // a write judged like a top-level one (#617)
    allowed("for f in x; do file -F -- -C -m magic input; done"); // a write judged like a top-level one (#617)
    allowed("for f in x; do file -d input; done");

    // #5 A consumed option *value* that can word-split is as unsafe as a
    // computed option word (`sort -T $opts input` with $opts='tmp -o result'
    // runs `-T tmp -o result input`), so include it in the safety scan; a
    // quoted value stays one argument and is allowed.
    assert(blocked("for opts in 'tmp -o result'; do sort -T $opts input; done").canFind("computed or glob"));
    assert(blocked("for f in x; do sort -T * input; done").canFind("computed or glob"));
    allowed("for d in /tmp; do sort -T \"$d\" input; done");

    // #6 Scanning a short-option bundle stops at the first value-taking
    // letter, so an attached value containing `o`/`C` is not mistaken for a
    // dangerous option — while a dangerous option before the boundary is
    // still detected.
    allowed("for f in input; do sort -T/tmp/sort -- input; done");
    allowed("for f in x; do file -mCustom.magic input; done");
    allowed("for f in input; do sort -o/tmp/x input; done"); // a write judged like a top-level one (#617)

    // #7 Bash honours the *last* of repeated `printf -v` destinations, so the
    // collector records every destination (separate and attached), and a
    // later destructive use of the final one is blocked.
    assert(blocked("d=./scratch; for f in x; do printf -v ignored -v d '%s' /etc; done; rm -rf \"$d\"")
            .canFind("printf -v"));
    assert(blocked("d=./scratch; for f in x; do printf -vignored -vd '%s' /etc; done; rm -rf \"$d\"")
            .canFind("printf -v"));
}

// rust: permissions.rs::readonly_loop_closes_review_round6_safety_gaps
unittest // readonly_loop_closes_review_round6_safety_gaps
{
    // #1 Inside `[[ ... ]]`, `>` and `<` are string-comparison operators, not
    // redirections, so a read-only comparison loop is allowed; a genuine
    // write redirection after `]]` is still blocked.
    allowed("for f in a z; do [[ \"$f\" > m ]] && echo \"$f\"; done");
    allowed("for f in a z; do [[ \"$f\" < m ]] && echo \"$f\"; done");
    assert(blocked("for f in a z; do [[ \"$f\" = m ]] > out; done").canFind("write redirect"));

    // #2 Bash's `printf` accepts and ignores length modifiers, so `%ln`
    // still writes via the trailing `n` conversion; the scanner skips the
    // modifier before checking for `n`.
    assert(blocked("for f in x; do printf -- '%ln' PATH; cat input; done").canFind("%n"));
    assert(blocked("for f in x; do printf -- '%lln' PATH; cat input; done").canFind("%n"));
    // A length-modified non-`n` conversion is still a read-only format.
    allowed("for f in x; do printf -- '%ld' 1; cat input; done");

    // #3 `quoted` means only that *some* part of a word was quoted, not that
    // it is a single argument: `""$opts` and `"$@"` still produce multiple
    // arguments, so a consumed option value that is not provably
    // single-argument is rejected in both the `sort`/`file` and `read`
    // validators; a quoted scalar stays one argument and is allowed.
    assert(blocked("for opts in 'tmp -o result'; do sort -T \"\"$opts input; done").canFind("computed or glob"));
    assert(blocked("for p in 'prompt PATH'; do read -p \"\"$p; cat input; done").canFind("cannot be inspected"));
    assert(blocked("for f in x; do sort -T \"$@\" input; done").canFind("computed or glob"));
    // A provably single-argument quoted scalar value stays allowed.
    allowed("for d in /tmp; do sort -T \"$d\" input; done");
    allowed("for p in x; do read -p \"$p\"; cat input; done");
}

// rust: permissions.rs::readonly_loop_closes_review_round7_safety_gaps
unittest // readonly_loop_closes_review_round7_safety_gaps
{
    // #1 `[[` is conditional syntax only in command position. As an operand
    // it is ordinary text, so `echo [[ > out` really writes `out` — inside
    // a loop the redirect check blocks it, and outside a loop the
    // device-write guard still sees the redirect.
    assert(blocked("for f in x; do echo [[ > out; done").canFind("write redirect"));
    blocked("echo [[ > /dev/sda");
    // A genuine conditional keeps its comparisons read-only, whether the
    // `[[` leads the command or follows a control keyword.
    allowed("for f in a z; do [[ \"$f\" > m ]] && echo \"$f\"; done");
    allowed("for f in a z; do if [[ \"$f\" > m ]]; then echo \"$f\"; fi; done");

    // #2 An expansion can assign a shell variable before the read-only
    // command runs, and the guard — inspecting only the command's own
    // words — never sees the write. Arithmetic (`$((PATH=0))`) and
    // parameter-expansion (`${d:=/etc}`) assignments are rejected in loop
    // bodies, headers and redirect targets, and a name one assigns is
    // loop-bound, so a later destructive operand fails closed instead of
    // resolving against a stale pre-loop literal.
    assert(blocked("for f in x; do echo \"$((PATH=0))\"; cat input; done").canFind("assigns a shell variable"));
    assert(blocked("for f in x; do echo \"${d:=/etc}\"; cat input; done").canFind("assigns a shell variable"));
    assert(blocked("for f in \"$((n=1))\"; do echo \"$f\"; done").canFind("assigns a shell variable"));
    // A compound shift-assignment (`<<=`) is an assignment, not the `<=`
    // comparison it ends with.
    assert(blocked("for f in x; do echo \"$((n <<= 1))\"; cat input; done").canFind("assigns a shell variable"));
    assert(blocked("d=; for f in \"$((n=1))\"; do echo \"$f\"; done; rm -rf \"$d\"")
            .canFind("assigns a shell variable"));
    // Outside a loop the same expansion is not the loop guard's concern,
    // but the destructive-target collector must not resolve the name to a
    // stale pre-assignment literal: the shell assigns `d` before `rm` runs.
    auto e = check(Policy.init, "d=; echo \"${d:=/}\" > /dev/null; rm -rf \"$d\"");
    assert(e.isErr);
    // Non-assigning arithmetic and parameter expansions stay read-only.
    allowed("for f in x; do echo \"$((n + 1))\"; done");
    allowed("for f in x; do echo \"${d:-/etc}\"; done");
    allowed("for f in x; do echo \"$((n == 1))\"; done");

    // #3 GNU resolves any unambiguous long-option prefix, so an abbreviated
    // value-taking option (`--temporary-dir`) is misread as valueless and
    // its value mistaken for the `--` terminator — hiding a file-writing
    // option or a computed word behind it. Reject the abbreviation in both
    // scanners, for a literal and a computed tail.
    assert(blocked("for f in input; do sort --temporary-dir -- -o result input; done")
            .canFind("abbreviates a `sort` option that takes a value"));
    assert(blocked("for opts in -oresult; do sort --temporary-dir -- \"$opts\" input; done")
            .canFind("abbreviates a `sort` option that takes a value"));
    allowed("for f in x; do file --separato , \"$f\"; done"); // no `file` option is refused since #617
    // The exact value-taking option keeps its existing handling: a safe
    // value is consumed and allowed, and a `--` value is not the terminator.
    allowed("for f in input; do sort --temporary-directory /tmp -- \"$f\"; done");
    allowed("for f in input; do sort -T -- -o result input; done"); // a write judged like a top-level one (#617)

    // #4 Quoted braced positional-list expansions (`${@}`, `${@:1}`) yield
    // one argument per positional just like `"$@"`, so a consumed option
    // value containing one is not provably single-argument and is rejected
    // in both the `sort`/`file` and `read` validators.
    assert(blocked("for f in x; do sort -T \"${@}\" input; done").canFind("computed or glob"));
    assert(blocked("for f in x; do sort -T \"${@:1}\" input; done").canFind("computed or glob"));
    assert(blocked("for f in x; do read -p \"${@}\"; cat input; done").canFind("cannot be inspected"));
}

// rust: permissions.rs::readonly_loop_closes_review_round8_safety_gaps
unittest // readonly_loop_closes_review_round8_safety_gaps
{
    // #1 `[[` numeric comparisons (`-eq`, `-lt`, …) evaluate their operands
    // as arithmetic, so an operand can assign a shell variable the guard
    // never inspects. Reject the arithmetic test; keep string comparisons
    // and pure numeric tests read-only.
    assert(blocked("d=; for f in x; do [[ 1 -eq d=1 ]]; done; rm -rf \"${d:+/etc}\"").canFind("arithmetic test"));
    assert(blocked("for f in x; do [ 1 -eq d=1 ]; done").canFind("arithmetic test"));
    allowed("for f in x; do [[ 1 -eq 2 ]] && echo hi; done");
    allowed("for f in a z; do [[ \"$f\" == z ]] && echo \"$f\"; done");

    // #2 An array-subscript assignment evaluates its subscript as
    // arithmetic, so `a[PATH=0]=x` writes `PATH` though its base name looks
    // inert. Reject any assigning subscript.
    assert(blocked("for f in x; do a[PATH=0]=x; cat input; done").canFind("arithmetic array subscript"));
    allowed("for f in x; do a[0]=x; echo done; done");
    // A value containing brackets (`foo=a[x=1]`) is literal/glob text, not
    // an arithmetic subscript, so it must stay allowed.
    allowed("for f in x; do foo=a[x=1]; echo hi; done");

    // #3 Arithmetic prefix/postfix `++`/`--` write their operand, so
    // `$((d++))` must flag the word as assigning and loop-bind `d`.
    assert(blocked("d=; for f in x; do echo \"$((d++))\"; done; rm -rf \"${d:+/etc}\"")
            .canFind("assigns a shell variable"));
    assert(blocked("d=; for f in x; do echo \"$((--d))\"; done; rm -rf \"${d:+/etc}\"")
            .canFind("assigns a shell variable"));

    // #4 A subscripted parameter expansion evaluates its arithmetic
    // subscript, so `${a[PATH=0]:=x}` writes `PATH`. Flag the word as
    // assigning so the loop guard rejects it.
    assert(blocked("for f in x; do echo \"${a[PATH=0]:=x}\"; cat input; done").canFind("assigns a shell variable"));
    allowed("for f in x; do echo \"${a[0]}\"; done");

    // #5 An arithmetic assignment outside a loop must mark its destination
    // unknown: the `$((` prefix is three bytes, so the name scan must skip
    // all three or it reads an empty name and leaves `d` resolving to its
    // stale pre-assignment value.
    auto e = check(Policy.init, "d=; echo \"$((d=1))\"; rm -rf \"${d:+/etc}\"");
    assert(e.isErr);

    // #6 A narrowed `find -delete` whose start path expands a loop-bound
    // variable resolves to an unknown run-time value; fail closed instead
    // of inspecting a stale/absent path.
    assert(blocked("for d in /etc; do :; done; find \"$d\" -name passwd -delete").canFind("cannot be determined"));

    // #7 `while`/`until` are command-position keywords, so a following
    // `[[ ... ]]` is a read-only condition, not a redirect.
    allowed("while [[ z > m ]]; do echo z; break; done");
    allowed("until [[ z > m ]]; do echo z; break; done");
}

// rust: permissions.rs::readonly_loop_closes_review_round9_safety_gaps
unittest // readonly_loop_closes_review_round9_safety_gaps
{
    // #1 An unquoted brace expansion yields one argument per alternative,
    // so a `{...,...}` option value smuggles extra options past the
    // single-argument check unless it sets `splits`.
    assert(blocked("for f in input; do sort -T {/tmp,-oresult} input; done").canFind("sort"));
    assert(blocked("for f in x; do read -p {prompt,PATH}; done").canFind("read"));
    // A provably single argument stays allowed.
    allowed("for f in input; do sort -T /tmp input; done");
    allowed("for f in input; do sort -T \"$tmpdir\" input 2>/dev/null; done");

    // #2 A nested expansion or a substring offset is evaluated when the
    // outer expansion runs, so its write must flag the word as assigning.
    assert(blocked("x=; for f in x; do echo \"${x:-$((PATH=0))}\"; cat input; done")
            .canFind("assigns a shell variable"));
    assert(blocked("for f in x; do echo \"${missing:-${d:=/etc}}\"; cat input; done")
            .canFind("assigns a shell variable"));
    assert(blocked("for f in x; do echo \"${text:PATH=0:1}\"; cat input; done").canFind("assigns a shell variable"));
    // Read-only expansions stay allowed.
    allowed("for f in x; do echo \"${x:-default}\"; cat input; done");
    allowed("for f in x; do echo \"${text:0:1}\"; cat input; done");

    // #3 `&&` / `||` inside `[[ ... ]]` are conditional logic, not command
    // separators, so a compound condition stays one read-only command.
    allowed("while [[ -f marker && -r marker ]]; do cat marker; break; done");
    allowed("for f in a z; do [[ \"$f\" == a || \"$f\" == z ]]; echo \"$f\"; done");
    allowed("until [[ -f a || -f b ]]; do cat a; break; done");
}

// rust: permissions.rs::readonly_loop_closes_review_round10_safety_gaps
unittest // readonly_loop_closes_review_round10_safety_gaps
{
    // #1 (new thread) The brace scanner must parse quotes, command
    // substitutions and parameter expansions inside `{...}` normally, not
    // swallow them as literal text. A command substitution inside a brace
    // alternative runs (and here creates a file), so it must be inspected
    // and rejected rather than hidden.
    assert(blocked("for f in x; do echo {a,`rm -rf /`}; done").length);
    // A parameter assignment inside a brace alternative keeps its assign
    // metadata, so a later destructive command sees the real write.
    assert(blocked("for f in x; do echo {x,${d:=/etc}}; cat input; done").canFind("assigns a shell variable"));
    // A quoted alternative stays literal (its comma is not a separator) and
    // read-only brace words stay allowed.
    allowed("for f in x; do echo {a,b}; cat input; done");
    allowed("for f in x; do echo \"{a,b}\"; cat input; done");

    // #2 (advisory) A brace-expanded word is a computed value, so the
    // option and destination checks keyed on `dynamic` reject a smuggled
    // file-writing option or destination argument — not only the
    // option-value consumers keyed on `splits`.
    assert(blocked("for f in input; do sort {input,-oresult} input; done").canFind("sort"));
    assert(blocked("for f in x; do read {name,PATH}; done").canFind("read"));

    // #3 (advisory) The substring *length* field is arithmetic too, so an
    // assignment there changes command lookup for the following command.
    assert(blocked("for f in x; do echo \"${text:0:PATH=0}\"; cat input; done").canFind("assigns a shell variable"));
    // A constant offset and length stays allowed.
    allowed("for f in x; do echo \"${text:0:3}\"; cat input; done");
}

// rust: permissions.rs::readonly_loop_closes_review_round11_safety_gaps
unittest // readonly_loop_closes_review_round11_safety_gaps
{
    // #1 (new thread) An expanding here-document body is an assignment
    // surface: its parameter expansions run when the heredoc is delivered,
    // so a `${text:PATH=0:1}` in the body rebinds command lookup even
    // though the command's own words look inert.
    assert(blocked("for n in x; do : <<EOF\n${text:PATH=0:1}\nEOF\ncat input; done").canFind("here-document"));
    assert(blocked("for n in x; do : <<EOF\n${d:=/etc}\nEOF\ncat input; done").canFind("here-document"));
    // A quoted-delimiter heredoc does not expand, so it stays inert and
    // allowed; a plain reading heredoc is fine too.
    allowed("for n in x; do cat <<'EOF'\n${text:PATH=0:1}\nEOF\n done");
    allowed("for n in x; do cat <<EOF\nhello ${name}\nEOF\n done");

    // #2 (advisory) A backtick command substitution inside a brace
    // alternative word-splits like the top-level handler, so a consumed
    // option value that splits into a file-writing option is rejected.
    assert(blocked("for f in x; do sort -T {`printf '/tmp -oresult'`} input; done").canFind("sort"));

    // #3 (advisory) A brace *range* expands to one argument per step just
    // like a comma list, so a `printf -v{c..d}` destination (which writes a
    // variable) is rejected instead of being read as a literal.
    assert(blocked("for f in x; do printf -v{c..d} '%s' /etc; cat input; done").canFind("printf"));
    assert(blocked("for f in x; do sort -T {1..9} input; done").canFind("sort"));
    // A plain numeric range argument to a command that tolerates dynamic
    // arguments (echo) stays allowed.
    allowed("for f in x; do echo {1..9}; cat input; done");
}

// rust: permissions.rs::readonly_loop_closes_review_round12_safety_gaps
unittest // readonly_loop_closes_review_round12_safety_gaps
{
    // #1 (previously missed) An indirect parameter expansion `${!ref:=/etc}`
    // assigns the variable `ref` points to, but the parser consumed `!` as
    // the whole parameter and never saw the `:=`. The assignment operator
    // after the indirect name must still flag the write — both in a command
    // word and in an expanding heredoc body (which shares the helper).
    assert(blocked("for f in x; do echo \"${!ref:=/etc}\"; cat input; done").canFind("loop"));
    assert(blocked("for n in x; do : <<EOF\n${!ref:=/etc}\nEOF\ncat input; done").canFind("here-document"));
    // A plain indirect read, and the name-enumeration form, stay allowed.
    allowed("for f in x; do echo \"${!ref}\"; cat input; done");
    allowed("for f in x; do echo \"${!prefix@}\"; cat input; done");

    // #2 (previously missed) A comma or range nested inside another brace
    // still expands the word to one argument per alternative, but the
    // scanner only recognised separators at depth 1, so `-o{{a,b}}` slipped
    // a file-writing option value past inspection. Nested expansion
    // metadata must propagate.
    assert(blocked("for f in x; do sort -T -o{{a,b}} input; done").canFind("sort"));
    assert(blocked("for f in x; do sort -T {{1..3}} input; done").canFind("sort"));
    // A nested brace with no comma/range at any depth stays literal.
    allowed("for f in x; do echo {{a}}; cat input; done");
}

// rust: permissions.rs::readonly_loop_closes_review_round13_safety_gaps
unittest // readonly_loop_closes_review_round13_safety_gaps
{
    // #1 (previously missed) A positional/array-list expansion nested in a
    // quoted default still expands to one argument per element, so the
    // outer quoted word splits and a file-writing option value built from
    // it must be rejected (`sort -T "${missing:-"$@"}"` → `-T /tmp
    // -oresult`).
    assert(blocked("for f in x; do sort -T \"${missing:-\"$@\"}\" input; done").canFind("sort"));
    assert(blocked("for f in x; do sort -T \"${missing:-\"${arr[@]}\"}\" input; done").canFind("sort"));
    // A quoted scalar default stays a single argument and is allowed.
    allowed("for f in x; do sort -T \"${missing:-/tmp}\" input; done");
    allowed("for f in x; do sort -T \"${missing:-\"$dir\"}\" input; done");
    // A nested length (`${#arr[@]}` is the element count, a scalar) is not a
    // list, so it stays a single argument and is allowed.
    allowed("for f in x; do sort -T \"${missing:-\"${#arr[@]}\"}\" input; done");

    // #2 (previously missed) An unquoted wildcard inside a brace expansion
    // keeps its pathname-expansion metadata, so a consumed option value
    // built from one is not a single argument (`sort -T -o{*} input` →
    // `-o{a}` + `-o{b}` when those files exist).
    assert(blocked("for f in x; do sort -T -o{*} input; done").canFind("sort"));
    assert(blocked("for f in x; do sort -T -o{a?b} input; done").canFind("sort"));
    // A brace with no wildcard, comma or range stays literal and allowed.
    allowed("for f in x; do echo -o{ab}; cat input; done");
}

// rust: permissions.rs::readonly_loop_closes_review_round14_safety_gaps
unittest // readonly_loop_closes_review_round14_safety_gaps
{
    // (previously missed) A positional/array list can hide behind *several*
    // levels of nested scalar defaults. Skipping to the closing brace of an
    // outer `${...}` missed it, leaving the quoted word a single argument so
    // a file-writing option value slipped through
    // (`sort -T "${outer:-${inner:-"$@"}}"` → `-T /tmp -oresult`). Scanning
    // now recurses into each nested default.
    foreach (cmd; [
        "for f in x; do sort -T \"${outer:-${inner:-\"$@\"}}\" input; done",
        "for f in x; do sort -T \"${a:-${b:-${c:-\"$@\"}}}\" input; done",
        "for f in x; do sort -T \"${outer:-${inner:-\"${arr[@]}\"}}\" input; done",
    ]) {
        assert(blocked(cmd).canFind("sort"));
    }
    // A nested scalar default, however deep, stays a single argument.
    allowed("for f in x; do sort -T \"${outer:-${inner:-\"$dir\"}}\" input; done");
    // A nested length count stays a scalar (no false positive from the old
    // `contains(\"[@]\")` substring test).
    allowed("for f in x; do sort -T \"${outer:-${#arr[@]}}\" input; done");
}

// rust: permissions.rs::blocks_catastrophic_deletes
unittest // blocks_catastrophic_deletes
{
    foreach (command; [
        "rm -rf /",
        "rm -rf /*",
        "rm -fr ~",
        "rm -rf ~/",
        "rm -r -f $HOME",
        "rm -rf *",
        "rm -rf .",
        "rm -rf ./",
        "rm -rf ..",
        "rm -rf ../*",
        "rm -rf .git",
        "rm -rf /usr",
        "rm -rf /etc/nginx",
        "rm --recursive --force /work",
        "sudo rm -rf /",
        "cd /tmp && rm -rf /",
        "echo $(rm -rf /)",
        "bash -c 'rm -rf /'",
        "sh -xc \"rm -rf ~\"",
        "eval rm -rf /",
        "env FOO=1 timeout 5 nice -n 2 rm -rf /",
        "xargs -n1 rm -rf /",
        "find / -delete",
        "find . -type f -delete",
        "find . -exec rm -rf / \\;",
        "rm -rf \"$UNSET_NANO_VAR/\"*",
        "rm -rf $UNSET_NANO_VAR/*",
        "mv ~ /tmp/x",
        "chmod -R 777 /",
        "rm --no-preserve-root -rf /",
        "bash <<EOF\nrm -rf /\nEOF",
        "ssh host rm -rf /",
        "\\rm -rf /",
        "/bin/rm -rf /",
    ]) {
        auto reason = blocked(command);
        assert(reason.length > 0);
    }
    assert(blocked("rm -rf *").canFind("working directory"));
}

// rust: permissions.rs::follows_cd_and_assignments_in_the_command
unittest // follows_cd_and_assignments_in_the_command
{
    foreach (command; [
        "cd .. && rm -rf project",
        "cd ~ && rm -rf Documents",
        "cd / && rm -rf usr",
        "cd /work && rm -rf *",
        "cd \"$UNSET_NANO_VAR\" && rm -rf *",
        "cd - && rm -rf build",
        "pushd .. && rm -rf project",
        "DIR=/; rm -rf \"$DIR\"",
        "export DIR=..; rm -rf $DIR/*",
        // A `cd` to a directory that does not exist (here the workspace is the
        // fake `/work/project`, so neither target exists) fails closed: the
        // shell would stay put, so a following relative destructive command
        // must not be judged against the target it never reached.
        "cd build && rm -rf *",
        "cd sub/dir && rm -rf ../out",
    ]) {
        blocked(command);
    }
    foreach (command; [
        "DIR=build; rm -rf \"$DIR\"/*",
        "OUT=$(mktemp -d); rm -rf \"$OUT\"/*",
        "cd \"$UNSET_NANO_VAR\" && rm -rf /tmp/scratch",
    ]) {
        allowed(command);
    }
}

// Issue #673: after a `cd` to a directory nano-coder can't determine, `$PWD`
// is unknown, not empty: the shell may never have left the workspace.
unittest
{
    foreach (cd; [`cd "$UNSET_NANO_VAR"; `, `cd "$(cat dir)"; `, "cd -; ", "popd; ", "cd missing; "])
    {
        foreach (c; [`rm -rf "$PWD"`, `rm -rf $PWD`, `rm -rf "${PWD}"`, `rm -rf "$PWD/"`, `rm -rf "$PWD/build"`,
            `rm -rf "$PWD"/*`, `rm -rf "${PWD:?}"`, `rm -rf "${PWD:-/tmp/scratch}"`, `rm -rf "${PWD:+$PWD}"`,
            `rm -rf "${PWD%/*}"`, `rm -rf "$PWD"etc`, `mv "$PWD" /tmp/x`, `mv /tmp/x "$PWD"`, `mv -t "$PWD" /tmp/x`,
            `chmod -R 700 "$PWD"`, `find "$PWD" -delete`, `find "$PWD" -name x -delete`, `find -L "$PWD" -delete`,
            `find /tmp/scratch "$PWD" -delete`, `bash -c 'rm -rf "$PWD"'`])
            blocked(cd ~ c);
        foreach (c; [`rm -f "$PWD/x"`, `ls "$PWD"`, `rm -rf /tmp/scratch`, `rm -rf "$UNSET_NANO_VAR"`,
            `find /tmp/scratch -newer "$PWD/x" -delete`, `chmod -R --reference="$PWD/x" /tmp/scratch`])
            allowed(cd ~ c);
        foreach (c; [`rm -rf "$PWD"`, `find "$PWD" -name x -delete`])
        {
            immutable why = blocked(cd ~ c);
            assert(why.canFind("a directory nano-coder can't determine") && !why.canFind("loop"), why);
        }
    }
    blocked(`for f in a; do cd "$UNSET_NANO_VAR"; done; rm -rf "$PWD"`);
    // A directory that is known is still followed.
    foreach (c; [`rm -rf "$PWD/build"`, `cd /tmp; rm -rf "$PWD/scratch"`, `PWD=build; rm -rf "/tmp/$PWD"`])
        allowed(c);
    // Assigning `PWD` doesn't help: `cd` overwrites it, or the assignment never runs.
    foreach (c; [`PWD=build; cd "$(cat dir)"; `, `cd "$(cat dir)"; false && PWD=build; `])
        blocked(c ~ `rm -rf "/tmp/$PWD"`);
    blocked(`rm -rf "$PWD"`);

    // Only the second check knows that this `$s` is literal and the `cd` fails:
    // the first one follows it to `build/sub`.
    enum failedCd = `b=build; s=sub; cd "$b/"'$s'; `;
    auto dir = tmpDir("nano-perm-unknown-pwd");
    scope (exit) rmrf(dir);
    mkdirRecurse(joinPath(dir, "build/sub"));
    bool ok(string c) { return Policy.init.checkIn("bash", cmdArgs(c), dir).isOk; }
    foreach (c; [`rm -rf "$PWD"`, `rm -rf $PWD`, `find "$PWD" -name x -delete`, `mv "$PWD" /tmp/x`])
    {
        assert(!ok(failedCd ~ c), c);
        if (!c.canFind("find")) assert(ok(`d=build/sub; cd "$d"; ` ~ c), c);
    }
    assert(ok(failedCd ~ `rm -f "$PWD/x"`));

    // Nor does text around `$PWD`, or an operator on it, make the path known.
    mkdirRecurse(joinPath(dir, ".git"));
    foreach (c; [`find "/$PWD" -path '*/.git/HEAD' -delete`, `find -L "/$PWD" -name HEAD -delete`,
        `find /$PWD -name HEAD -delete`, `find "/$PWD"/* -name HEAD -delete`, `find /tmp/scratch "/$PWD" -name HEAD -delete`,
        `find "/${PWD%/*}" -name HEAD -delete`, `find "/${UNSET_NANO_VAR:-$PWD}" -name HEAD -delete`,
        `rm -rf "/$PWD/a/b/c"`, `rm -rf "/tmp/../$PWD/a/b/c"`, `chmod -R 700 "/$PWD/a/b/c"`, `mv "/$PWD/a/b/c" /tmp/x`,
        `mv /tmp/x "/$PWD/a/b/c"`, `mv -t "/$PWD/a/b/c" /tmp/x`, `mv -t"/$PWD/a/b/c" /tmp/x`,
        `mv --target-directory="/$PWD/a/b/c" /tmp/x`])
    {
        auto r = Policy.init.checkIn("bash", cmdArgs(failedCd ~ c), dir);
        assert(!r.isOk, c);
    }
    // Nor does a `$PWD` nested in another expansion, whose own `$` the parser
    // doesn't list, when text after it keeps the path from being a top-level one.
    foreach (e; ["${UNSET_NANO_VAR:-$PWD}", "${UNSET_NANO_VAR-${PWD}}", "${UNSET_NANO_VAR:-${UNSET_NANO_B:-$PWD}}",
        "${UNSET_NANO_VAR:=$PWD}", "${HOME:+$PWD}", "${HOME/*/$PWD}", "${UNSET_NANO_VAR:-${PWD%/x}}", "${UNSET_NANO_VAR:-'$PWD'}"])
        foreach (c; [`find "/` ~ e ~ `/build/sub" -path '*/.git/HEAD' -delete`, `rm -rf "/` ~ e ~ `/build/sub"`,
            `mv -t "/` ~ e ~ `/build/sub" /tmp/x`])
        {
            auto r = Policy.init.checkIn("bash", cmdArgs(failedCd ~ c), dir);
            assert(!r.isOk, c);
        }
    foreach (c; [`rm -rf "/${UNSET_NANO_VAR:-\$PWD}/build/sub"`, `rm -rf /${UNSET_NANO_VAR:-'$PWD'}/build/sub`,
        `find /tmp/scratch -newer "/${UNSET_NANO_VAR:-$PWD}/x" -delete`, `rm -f "/${UNSET_NANO_VAR:-$PWD}/build/x"`])
        assert(ok(failedCd ~ c), c);
    foreach (c; [`ls "/$PWD"`, `rm -f "/$PWD/x"`, `find /tmp/scratch -newer "/$PWD/x" -delete`,
        `find /tmp/scratch -path "/$PWD/x" -delete`, `find "/$PWD" -name HEAD`, `chmod -R --reference="/$PWD/x" /tmp/scratch`,
        `rm -rf '/tmp/scratch/$PWD'`])
        assert(ok(failedCd ~ c), c);
}

// Issue #686: a variable set from an unknown `$PWD` is as unknown as `$PWD`.
unittest
{
    enum lost = `cd ..; cd "$UNSET_NANO_VAR"; `;
    blocked(lost ~ `d=$PWD; rm -rf "/$d/project"`);
    foreach (set; ["d=$PWD", `d="$PWD"`, "d=${PWD}", "d=/$PWD", "d=${PWD%/x}", "d=${UNSET_NANO_VAR:-$PWD}", "d+=$PWD",
        "d[0]=$PWD", "d[a[0]]=$PWD", "export d=$PWD", "export a=b d=$PWD", "declare -x d=$PWD", "command export d=$PWD",
        "x=$PWD; d=$x", "x=$PWD; y=/$x; d=${y}", "x=$PWD d=$x", "d=$PWD; d=/tmp/y", "d=/tmp/y; d=$PWD",
        "if d=$PWD; then :; fi", "true && d=$PWD", "{ d=$PWD; }", "eval 'd=$PWD'", `: "${x:=$PWD}"; d=$x`,
        `for x in "$PWD"; do :; done; d=$x`, "d=$PWD; cd"])
        blocked(lost ~ set ~ `; rm -rf "/$d/project"`);
    foreach (c; [`rm -rf /$d/project/x`, `rm -rf "/${UNSET_NANO_VAR:-$d}/project"`,
        `mv "/$d/project" /tmp/x`, `mv -t "/$d/project" /tmp/x`, `chmod -R 700 "/$d/project"`,
        `find "/$d/project" -name x -delete`, `bash -c 'rm -rf "/$d/project"'`])
        blocked(lost ~ "d=$PWD; " ~ c);
    blocked(lost ~ `PWD=$PWD; rm -rf "/$PWD/project"`);
    blocked(lost ~ `d=$PWD eval 'rm -rf "/$d/project"'`);
    // A later round of a loop starts where the first one ended.
    foreach (body; ["d=$PWD; cd \"$UNSET_NANO_VAR\"", "d=$x; x=$PWD; cd \"$UNSET_NANO_VAR\""])
        blocked("while true; do " ~ body ~ "; done; e=$d; rm -rf \"/$e/project/x\"");

    // One replaying a later round, whatever directory the loop ends in.
    blocked(lost ~ `for i in "$PWD" x; do d=$x; x=$PWD; cd; done; e=$d; rm -rf "/$e/project"`);
    blocked(`while true; do d=$PWD; cd "$UNSET_NANO_VAR"; done; while true; do e=$d; done; rm -rf "/$e/project/x"`);
    blocked(`while true; do while true; do d=$PWD; done; cd "$UNSET_NANO_VAR"; done; e=$d; rm -rf "/$e/project/x"`);
    blocked(`while true; do for x in "$PWD"; do :; done; cd "$UNSET_NANO_VAR"; done; e=$x; rm -rf "/$e/project/x"`);
    blocked(lost ~ `while true; do rm -rf "/$d/project"; d=$PWD; done`);
    blocked(`eval 'while true; do d=$PWD; cd "$UNSET_NANO_VAR"; done'; e=$d; rm -rf "/$e/project/x"`);
    // The assignments of words that are dropped from the commands to check.
    foreach (set; [`command -v "${d:=$PWD}"`, `command -V x "${d:=$PWD}"`, `timeout "${d:=$PWD}" true`,
        `sudo -u "${d:=$PWD}" true`, `env -u "${d:=$PWD}" true`, `env x="${d:=$PWD}" true`, `bash -c : "${d:=$PWD}"`,
        `x="${d:=$PWD}" true`, `x="${d:=$PWD}"`, `true > "/tmp/${d:=$PWD}"`, `command -v x < "${d:=$PWD}"`,
        "cat <<EOF\n${d:=$PWD}\nEOF\n:", `r=d; : "${!r:=$PWD}"`])
        blocked(lost ~ set ~ `; e=$d; rm -rf "/$e/project"`);
    blocked(lost ~ `env d=$PWD bash -c 'rm -rf "/$d/project"'`);
    // A `PWD` assigned later doesn't change what was saved.
    foreach (pwd; ["PWD=/tmp/y", "export PWD=/tmp/y", "PWD=/tmp/y true"])
        blocked(lost ~ `d=$PWD; ` ~ pwd ~ `; rm -rf "/$d/project"`);

    // Set while the directory was known, or not from `$PWD` at all.
    foreach (c; [`for x in "$PWD"; do cd "$UNSET_NANO_VAR"; done; d=$x; rm -rf "/$d/project"`,
        `for i in a; do d=$PWD; cd "$UNSET_NANO_VAR"; done; e=$d; rm -rf "/$e/project"`,
        `for i in "$PWD"; do d=$PWD; done; for j in "$PWD"; do cd "$UNSET_NANO_VAR"; done; e=$d; rm -rf "/$e/project"`,
        `while true; do d=$PWD; done; while true; do cd "$UNSET_NANO_VAR"; done; e=$d; rm -rf "/$e/project"`,
        `while true; do cd /tmp; cd; d=$PWD; cd "$UNSET_NANO_VAR"; done; e=$d; rm -rf "/$e/project"`,
        `command -v "${d:=$PWD}"; cd "$UNSET_NANO_VAR"; e=$d; rm -rf "/$e/project"`])
        allowed(c);
    foreach (c; [`d=$PWD; rm -rf "/$d/project"`, `d=$PWD; e=$d; rm -rf "/$e/project"`, `d=$PWD; rm -rf "$d/build"`,
        `cd /tmp; d=$PWD; rm -rf "/$d/scratch"`, `d=$PWD; cd "$UNSET_NANO_VAR"; rm -rf "/$d/project"`,
        `d=$PWD; e=$d; cd "$UNSET_NANO_VAR"; f=$e; rm -rf "/$f/project"`,
        `while true; do d=$PWD; done; cd "$UNSET_NANO_VAR"; e=$d; rm -rf "/$e/project"`,
        `: "${d:=$PWD}"; cd "$UNSET_NANO_VAR"; e=$d; rm -rf "/$e/project"`])
        allowed(c);
    foreach (c; [`d='$PWD'; rm -rf "/tmp/$d/x"`, `d=$PWD; rm -f "/$d/x"`, `d=$PWD; ls "/$d"`, `d=$PWD; rm -rf /tmp/scratch`,
        `d=$PWD; rm -rf '/tmp/scratch/$d'`, `d=$PWD; find /tmp/scratch -newer "/$d/x" -delete`,
        `export d=$PWD e=/tmp/scratch; rm -rf "$e"`, `rm -rf "/tmp/$d/scratch"; d=$PWD`, `d=$(mktemp -d); rm -rf "/$d/x"`])
        allowed(lost ~ c);

    // An expansion that doesn't name the variable it reads may read any.
    foreach (set; ["r=d; e=${!r}", `r=d; e="${!r%/x}"`, "r='d[0]'; e=${!r}", "r=d; e=${UNSET_NANO_VAR:-${!r}}",
        `r=d; for e in "${!r}"; do :; done`, "r=d; cat <<EOF\n${x:=${!r}}\nEOF\ne=$x", "r='$PWD'; e=${r@P}",
        "r=PWD; e=${!r}", "declare -n r=d; e=$r", "local -rn r=PWD; e=${r}", "declare -n r=x; r=$PWD; e=$x"])
        blocked(lost ~ "d=$PWD; " ~ set ~ `; f=$e; rm -rf "/$f/project"`);
    blocked(lost ~ `r=PWD; rm -rf "/${!r}/project"`);
    foreach (c; [`r=d; d=$PWD; e=${!r}; rm -rf "/$e/project"`, `declare -n r=d; d=$PWD; e=$r; rm -rf "/$e/project"`,
        `r=d; d=$PWD; e=${!r}; cd "$UNSET_NANO_VAR"; rm -rf "/$e/project"`])
        allowed(c);
    foreach (c; [`rm -rf "/tmp/${!NANO_UNSET@}/x"`, `r=d; e=${!r}; rm -rf /tmp/scratch`, `export -n d=x; rm -rf "/tmp/$d"`])
        allowed(lost ~ c);

    // A declaration's options and names may be computed too: it may then make
    // any variable a reference, or set any.
    foreach (set; [`flags=-n; declare "$flags" r=d; e=$r`, `declare $UNSET_NANO_VAR r=d; e=$r`, `f=n; typeset -"$f" r=d; e=$r`,
        `declare {-n,r=d}; e=$r`, `n=r; declare -n "$n=d"; e=$r`, `n=r; local -n "$n"=d; e=$r`, `n=r; declare -n "$n"; r=d; e=$r`,
        `a='-n r=d'; declare $a; e=$r`, `a='n r=d'; declare -$a; e=$r`, `n=r; declare -n "$n=x"; r=$PWD; e=$x`, `v=e; export "$v=$PWD"`, `v=e; export "$v"=$d`,
        `v=e; declare -x "$v+=$PWD"`, `v=e; readonly "$v[0]=$PWD"`, `v=; export "e$v=$PWD"`, `a="e=$PWD"; export "$a"`,
        `a="e=$PWD"; command export x=y $a`, `export {e,x}=$PWD`, `c=export; v=e; "$c" "$v=$PWD"`,
        `while true; do export "$v=$x"; x=$PWD; v=e; done`])
        blocked(lost ~ "d=$PWD; " ~ set ~ `; f=$e; rm -rf "/$f/project"`);
    foreach (c; [`v=d; export "$v=$PWD"; cd "$UNSET_NANO_VAR"; e=$d; rm -rf "/$e/project"`,
        `v=d; d=$PWD; declare -n "$v=x"; e=$d; rm -rf "/$e/project"`])
        allowed(c);
    foreach (c; [`v=d; export "$v=/tmp/y"; e=/tmp/z; rm -rf "$e/x"`, `v=d; export "$v=$PWD"; rm -rf /tmp/scratch`,
        `v=d; export "$v"; e=scratch; rm -rf "/tmp/$e/x"`, `v=y; declare -x "d$v"; e=scratch; rm -rf "/tmp/$e/x"`])
        allowed(lost ~ c);

    // An element assignment the first check takes for a program, even one it
    // looks through (`timeout`) or drops (`env`, `eval`).
    foreach (program; ["timeout", "env", "eval", "xargs", "bash", "ls"])
    {
        blocked(lost ~ "d[a[0]]=$PWD/" ~ program ~ "; e=${d%/*}; rm -rf \"/$e/project\"");
        blocked(lost ~ "if d[a[0]]=$PWD/" ~ program ~ "; then :; fi; e=${d%/*}; rm -rf \"/$e/project\"");
        blocked(lost ~ "x[a[0]]=/" ~ program ~ " d=$PWD; e=$d; rm -rf \"/$e/project\"");
        blocked(lost ~ "x[a[0]]=/" ~ program ~ " y[a[0]]=z d[a[0]]=$PWD; e=$d; rm -rf \"/$e/project\"");
        // `bash` is refused either way: it is taken for a shell without a script.
        if (program != "bash") allowed("d[a[0]]=$PWD/" ~ program ~ `; cd "$UNSET_NANO_VAR"; e=$d; rm -rf "/$e/project"`);
    }
    blocked(lost ~ `d[a[0]]=$PWD/command -v x; e=${d%/*}; rm -rf "/$e/project"`);

    // Array assignments, and those whose subscript has blanks.
    foreach (set; [`d=(x "$PWD")`, `d+=(x "$PWD")`, `d=([1]="$PWD")`, `y=$z d=(x "$PWD")`, `x=$PWD d=(x "$x")`, `export d=(x "$PWD")`,
        `export x=$PWD d=(x "$x")`, `eval d=(x "$PWD")`, `if d=(x "$PWD"); then :; fi`, `time d=(x "$PWD")`, `d=(x "${y:-$PWD}")`,
        `d[ 1 ]=$PWD`, `x=$PWD d[ 1 ]=$x`, `x[ 1 ]=y d[ 1 ]=$PWD`, `if d[ 1 ]=$PWD; then :; fi`, `time d[ 1 ]=$PWD`,
        `d[/timeout 1 ]=$PWD`, `d[ 1 ]=$PWD true`])
    {
        blocked(lost ~ set ~ `; e=${d[1]}; rm -rf "/$e/project"`);
        blocked(lost ~ set ~ `; rm -rf "/${d[1]}/project"`);
    }
    blocked(`while true; do d=(x "$PWD"); y[ 1 ]=$PWD; cd "$UNSET_NANO_VAR"; done; e=${d[1]}; rm -rf "/$e/project"`);
    foreach (set; [`d=(x y)`, `d=(x '$PWD')`, `d[ 1 ]=x`])
        allowed(lost ~ set ~ `; e=/tmp/scratch; rm -rf "$e"`);
    allowed(`d=(x "$PWD"); cd "$UNSET_NANO_VAR"; e=${d[1]}; rm -rf /tmp/scratch`);

    // A value from before a computed declaration doesn't hide that the variable
    // may be marked: not an empty one, which leaves no word, nor a directory.
    foreach (set; ["d=; v=d; ", "v=d; ", "d=' '; v=d; "])
    {
        foreach (c; ["rm -rf $d", "rm -rf /tmp/scratch $d", "mv $d /tmp/x", "mv -t $d /tmp/x", "chmod -R 700 $d", "find $d -name x -delete",
            "rm -rf ${d}", "rm -rf $d$UNSET_NANO_VAR"])
            blocked(lost ~ set ~ `export "$v=$PWD"; ` ~ c);
        allowed(lost ~ set ~ `export "$v=$PWD"; rm -f $d; ls $d`);
    }
    allowed(lost ~ `d=; rm -rf /tmp/scratch $d`);
    foreach (cd; ["cd $d", `cd "$d"`, "pushd $d"])
    {
        blocked(lost ~ `d=/tmp; v=d; export "$v=$PWD"; cd; ` ~ cd ~ `; rm -rf project`);
        blocked(lost ~ `d=/tmp; v=d; export "$v=$PWD"; cd; ` ~ cd ~ `; rm -rf "$PWD/project"`);
        allowed(lost ~ `d=/tmp; cd; ` ~ cd ~ `; rm -rf project`);
    }

    // An escaped `$` in an assigning expansion reads nothing.
    foreach (set; ["cat <<EOF\n${d:=\\$PWD}\nEOF\n:", "cat <<EOF\n\\$PWD ${d:=x}\nEOF\n:", `: "${d:=\$PWD}"`, `: ${d:='$PWD'}`])
        allowed(lost ~ set ~ `; e=$d; rm -rf "/tmp/$e/x"`);
    foreach (value; ["$PWD", "${PWD%/x}", "${x:-$PWD}", "\\$x$PWD"])
        blocked(lost ~ "cat <<EOF\n${d:=" ~ value ~ "}\nEOF\ne=$d; rm -rf \"/$e/project\"");

    // Loops nested too deeply to follow every round are refused, not followed.
    import std.array : replicate;
    string nested(size_t n) { return "while true; do ".replicate(n) ~ "d=$PWD; " ~ "done; ".replicate(n) ~ "rm -rf /tmp/scratch"; }
    allowed(nested(8));
    assert(blocked(nested(20)).canFind("nested too deeply"));

    // An inner loop starts anew in each round of the outer one: here the second
    // time in the home directory, which has no `next`.
    auto home = tmpDir("nano-perm-nested-loops");
    scope (exit) rmrf(home);
    auto project = joinPath(home, "project");
    mkdirRecurse(project);
    symlink(".", joinPath(project, "next"));
    enum inner = `for j in "$PWD" x; do d=$PWD; cd next; done; `;
    foreach (loops; [inner, `while true; do ` ~ inner ~ `done; `, inner ~ inner])
    {
        auto c = `for i in "$PWD" x; do ` ~ loops ~ `cd ..; done; `;
        assert(!Policy.init.checkIn("bash", cmdArgs(c ~ `e=$d; rm -rf "/$e/project"`), project).isOk, c);
        assert(Policy.init.checkIn("bash", cmdArgs(c ~ `rm -rf /tmp/scratch`), project).isOk, c);
    }

    // Links that lead round in circles don't keep the check going round.
    auto dir = tmpDir("nano-perm-loop-links");
    scope (exit) rmrf(dir);
    foreach (d; ["a", "b"]) mkdirRecurse(joinPath(dir, d));
    symlink(joinPath(dir, "b"), joinPath(dir, "a/next"));
    symlink(joinPath(dir, "a"), joinPath(dir, "b/next"));
    enum circle = `cd a; while true; do cd next; d=$PWD; done; e=$d; `;
    assert(!Policy.init.checkIn("bash", cmdArgs(circle ~ `rm -rf "/$e/project"`), dir).isOk);
    assert(Policy.init.checkIn("bash", cmdArgs(circle ~ `rm -rf /tmp/scratch`), dir).isOk);
}

// Issue #668: a second assignment, or one in a child shell, doesn't hide the
// first; every literal value the variable may hold is checked.
unittest
{
    foreach (command; [
        `d=x; d=/; rm -rf "$d"`,
        `d=/; d=x; rm -rf "$d"`,
        `d=/; d=$(mktemp -d); rm -rf "$d"`,
        `d=$(mktemp -d); d=/; rm -rf "$d"`,
        `d=/; bash -c 'd=x'; rm -rf "$d"`,
        "d=/; bash <<'EOF'\nd=x\nEOF\nrm -rf \"$d\"",
        "d=/; bash <<< 'd=x'; rm -rf \"$d\"",
        `d=x; [ -e y ] && d=/etc; rm -rf "$d"`,
        `d=x; export d=/; rm -rf "${d}"`,
        `d=; d=x; rm -rf "$d"/*`,
        `d=x; d[0]=/; rm -rf "$d"`,
        `i=0; d=build; d[$i]=/etc; rm -rf "$d"`,
        `d=build; d[${a[0]}]=/etc; rm -rf "$d"`,
        `d=build; d[a[0]]=/etc; rm -rf "$d"`,
        `d=build; d[$(echo 0)]+=/etc; d[$i]=/etc; rm -rf "$d"`,
        `d=build; d=/*; rm -rf $d`,
        `a[b[0]]=c rm -rf /`,
        `a["["]=c rm -rf /`,
        // Where the subscript ends isn't certain.
        `a=0; d=build; d[${a[0]=[}]=/etc; rm -rf "$d"`,
        `a=; d=build; d[${a:+]=}]=/etc; rm -rf "$d"`,
        `d=build; d[${a[0]=]}]+=/etc; d[$((a[0]=0))]=/etc; rm -rf "$d"`,
        `for x in a; do d[${a[0]=[}PATH=0]=1; done`,
        // An unquoted expansion is split into words, and its globs expand.
        `d=x; d=./*; rm -rf $d`,
        `d=./*; rm -rf ${d}`,
        `d='*'; rm -rf ./$d`,
        `d=x; d=../*; rm -rf "$x"$d`,
        `rm -rf ${NANO_UNSET_VAR:-*}`,
        `d=./*; find $d -delete`,
        `d=./*; mv $d /tmp/y`,
        // What follows a wildcard in a value counts too.
        `d='build/*/../../.git'; rm -rf $d`,
        `d=x; d='build/?/../../.git'; rm -rf $d`,
        `d='*/../.git'; rm -rf ./$d`,
        `d='build/*/../../.git'; rm -rf "x" $d/refs`,
        `d='x build/*/../../.git'; rm -rf $d`,
        `d='build/*/../..'; rm -rf $d`,
        `d='build/*/../../.git'; mv $d /tmp/y`,
        `d='/tmp/*/../../etc'; mv y $d`,
        `d='/tmp/*/../../etc'; chmod -R 777 $d`,
        `d='build/*/../../.git'; find $d -delete`,
        `d='build/*/../../.git'; find $d -name '*.o' -delete`,
        `d='build/*/../../.git'; find -L $d -delete`,
        `mv -t build/*/../../.git y`,
        `mv -tbuild/?/../../.git y`,
        `mv --target-directory=/tmp/*/../../etc y`,
        `d=.git; mv -t build/*/../../$d y`,
        `d="build /"; rm -rf $d`,
        `d=x; d="build /etc"; rm -rf "a"$d`,
        `d=" "; find $d -delete`,
        `d="build /"; find -L $d -delete`,
        `d="build /"; chmod -R 777 $d`,
        `d="y /dev/sda"; shred $d`,
        `IFS=:; d=build:/; rm -rf $d`,
        // Each `IFS` value splits on its own.
        `IFS=/; IFS=:; d="build:/etc"; rm -rf $d`,
        `IFS=:; IFS=/; d="build:/etc"; rm -rf $d`,
        `IFS=/; IFS=; d=/etc; rm -rf $d`,
        `IFS=/; d="build /etc"; rm -rf $d`,
        `IFS=/; IFS=:; d="y:/dev/sda"; shred $d`,
        `IFS=/; IFS=:; d="y:of=/dev/sda"; dd if=y of=$d`,
        `IFS=/; IFS=:; d="build:/etc"; mv -t $d y`,
        `IFS+=:; d="build:/etc"; rm -rf $d`,
        `d="y of=/dev/sda"; dd if=y of=$d`,
        // The name of an expansion ends where its quotes do.
        `d=/; rm -rf "$d"etc`,
        `d=x; d=/; rm -rf "$d"etc`,
        `d=/dev/; echo y > "$d"sda`,
        `d=/; mv --target-directory="$d"etc y`,
        `d=/; for x in a; do rm -rf "$d"etc"$x"/..; done`,
        `d="build /"; for x in a b; do rm -rf "$x"$d; done`,
        `d=x; d=/etc; mv --target-directory="$d" y`,
        `for x in a; do d[b[PATH=0]]=1; done`,
        `d=/u; d+=sr; rm -rf "$d"`,
        `NANO_UNSET_VAR+=/; rm -rf "$NANO_UNSET_VAR"`,
        // Several variables: every combination.
        `a=x; a=/; b=y; b=etc; rm -rf "$a$b"`,
        // The other commands that resolve paths.
        `d=x; d=/; mv "$d" y`,
        `d=x; d=/etc; mv y "$d"`,
        `d=x; d=/; chmod -R 777 "$d"`,
        `d=x; d=/; find "$d" -delete`,
        `d=x; d=/; find "$d" -name '*.o' -delete`,
        `d=x; d=; find $d -delete`,
        `d=x; d=/; find -L "$d" -delete`,
        `d=x; d=/dev/sda; echo y > "$d"`,
        `d=x; d=/dev/sda; dd if=y of=$d`,
        // A redirect target is split too: the padding is dropped.
        `d=x; d=' /dev/sda '; echo y > $d`,
        `d=' /dev/sda'; echo y >> $d`,
        `IFS=:; d=/dev/sda:; echo y > $d`,
        `IFS=/; IFS=:; d=x; d=:/dev/sda; echo y &> $d`,
        `IFS=$(x); d=/dev/sda:; echo y > $d`,
        // A computed target is refused also when no text of it is known.
        `shred "$(printf /dev/sda)"`,
        `shred $(printf /dev/sda)`,
        `blkdiscard "$(printf /dev/sda)"`,
        `blkdiscard $(printf /dev/sda)`,
        `shred $NANO_UNSET_VAR`,
        `d=x; d=; shred $d`,
        `shred "$NANO_UNSET_VAR"`,
        `dd if=y of=$(printf /dev/sda)`,
        `dd if=y of="$(printf /dev/sda)"`,
        `echo y > $(printf /dev/sda)`,
        // Also where only the second check sees that it is computed, or that
        // splitting makes it an output.
        `dout=y; d=$(x); dd if=y of="$d"out`,
        `dout=y; d=$(x); shred "$d"out`,
        `d="y of="; dd if=$d$(x)`,
        `d="y of=/dev/sda"; dd if=$(x)$d`,
        `d="y of=/dev/sda"; dd bs=$d`,
        // An element is assigned: `$d` may still be what `read` gave it.
        `read d; d[$i]=x; rm -rf "$d"`,
        `read d; d[0]=x; rm -rf "$d"`,
        `d[$i]=build; eval "rm -rf $d"`,
        `d=x; read d; rm -rf "$d"etc`,
        // An `IFS` set only for a `read` hides no other one.
        `IFS=:; d=build:/etc; rm -rf $d`,
        `IFS=:; IFS=. read -r a b < f; d=build:/etc; rm -rf $d`,
        `IFS=. read -r IFS < f; d="build:/etc"; rm -rf $d`,
        // A saved `IFS` put back doesn't hide the value in between.
        `o=$IFS; IFS=:; d=build:/etc; rm -rf $d; IFS=$o`,
        `o=$IFS; o=$x; IFS=$o; d=build:/etc; rm -rf $d`,
        `f=-rf; d=x; d=/; rm $f "$d"`,
        // Unlike the shell, the first check reads a single-quoted `$`, and
        // takes a variable with two values, even equal ones, for unknown.
        `d=/dev/sda; echo y > '$d'`,
        `d=x; d=y; echo z > "$d"`,
        `d=x; d=x; echo z > "$d"`,
        `d=x; d=x; rm -rf "$d/.."`,
    ])
        blocked(command);
    assert(blocked(`d=x; d=/; rm -rf "$d"`).canFind("filesystem root"));

    foreach (command; [
        `d=x; d=build; rm -rf "$d"/*`,
        `d=$(mktemp -d); rm -rf "$d"`,
        `d=$(mktemp -d); d=$(mktemp -d); rm -rf "$d"`,
        `d=$(mktemp -d); d+=/; rm -rf "$d"`,
        `d=x; d=$(mktemp -d); rm -rf "$d"/*`,
        `d=/; d=x; rm -rf build`,
        `d=x; d[$i]=build; rm -rf "$d"`,
        `d=x; d=/tmp/y; find "$d" -delete`,
        // Quoted, a value stays one literal word.
        `d=x; d=./*; rm -rf "$d"`,
        `d="build /"; rm -rf "$d"`,
        `d="build /"; e=x; rm -rf "$d"$e`,
        `d="build /"; shred "$d"`,
        // A computed operand that isn't written to: inputs, sizes and flags.
        `src=$(mktemp); dd if="$src" of=copy.bin`,
        `src=$(mktemp); dd if=$src of=copy.bin`,
        `dd if=$(ls *.img) of=copy.bin`,
        `dd if="$NANO_UNSET_VAR" of=copy.bin`,
        `src=a; src=$(mktemp); dd if="$src" of=copy.bin`,
        `n=$(nproc); dd if=y of=copy.bin bs="$n" count=$n skip=$((n * 2)) conv=$(x)`,
        `shred -n$(nproc) y`,
        `n=$(nproc); shred --iterations="$n" y`,
        `blkdiscard --offset=$(x) y`,
        `d="build out"; rm -rf $d`,
        `d=build/*; rm -rf $d`,
        `d='build/*/../x'; rm -rf $d`,
        `d='build/*/out'; rm -rf $d`,
        `mv -t build/*/out y`,
        `d=x; d[1]=/etc; rm -rf "$d"`,
        `d="build /etc"; mv --target-directory="$d" y`,
        `d="build /etc"; mv -t"$d" y`,
        `IFS=/; IFS=:; d="build:/etc"; rm -rf "$d"`,
        `IFS=:; d=build; rm -rf $d`,
        // Without `-r` it can't matter how the value splits.
        `IFS=$(x); d="a b"; rm -f $d`,
        `IFS=$(x); d="a b"; find $d -name x`,
        `IFS=$(x); m="u+x g+x"; chmod $m f`,
        `unset IFS; d=build; rm -rf $d`,
        // A single-quoted `$` is no expansion.
        `d=/; rm -rf '$d'`,
        `d=/; e=x; rm -rf "$e"'$d'`,
        `IFS=$(x); d=out; echo y > "$d"`,
        // Saving and restoring `IFS`, and a computed one with ordinary paths.
        `OLDIFS=$IFS; IFS=,; for x in $y; do echo $x; done; IFS=$OLDIFS; d=build; rm -rf $d`,
        `o="$IFS"; IFS=:; echo $x; IFS="${o}"; d="a b"; rm -f $d`,
        `o="$IFS"; IFS=,; echo $x; IFS="$o"; f=out.txt; echo hi > $f`,
        `IFS=$(printf '\n\t'); d=/tmp/x; rm -rf $d/y`,
        `IFS="$sep" read -r a b < f; d=build; rm -rf $d`,
        // An `IFS` set only for a `read` splits nothing else.
        `IFS=. read -r a b <<< "$v"; d=./build; rm -rf $d`,
        `IFS=- read -r a b <<< "$v"; d=/tmp-x/a; rm -rf $d`,
        `IFS="$sep" read -r a b < f; d="a b"; rm -rf $d`,
        `IFS=$sep; f=a.txt; mv $f b.txt`,
        `d=x; read y; d[$i]=build; rm -rf "$d"`,
        `d[$i]=build; read y; d=x; rm -rf "$d"`,
    ])
        allowed(command);

    // Unknown separators, or too many: refused unless quoted.
    foreach (set; ["IFS=$(x)", "read -r IFS", "printf -v IFS %s :", "for IFS in $x; do :; done"])
    {
        assert(blocked(set ~ `; d="build:/etc"; rm -rf $d`).canFind("IFS"), set);
        allowed(set ~ `; d="build:/etc"; rm -rf "$d"`);
    }

    // The sandbox confines a write to a computed target, but a device it may
    // name is still refused.
    import nano.sandbox : SandboxMode;
    Policy p;
    p.sandbox.mode = SandboxMode.workspace;
    foreach (c; [`d=$(x); d=/dev/sda; echo y > "$d"`, `for d in a; do d=/dev/sda; done; echo y > "$d"`])
        assert(check(p, c).canFind("device"), c);
    assert(check(p, `d=x; d=' /dev/sda '; echo y > $d`).canFind("device"));
    foreach (c; [`d=$(x); d=y; echo z > "$d"`, `IFS=$(x); d=y; echo z > $d`, `shred $(x)`, `shred "$(x)"`])
        assert(check(p, c).isOk, c);

    // Too many values or combinations to check: refused, not guessed.
    string many, pairs;
    foreach (i; 0 .. 70) many ~= format("d=v%s; ", i);
    assert(blocked(many ~ `rm -rf "$d"`).canFind("too many different values"));
    allowed(many ~ `echo "$d"`);
    foreach (v; ["a", "b"]) foreach (i; 0 .. 20) pairs ~= format("%s=v%s; ", v, i);
    assert(blocked(pairs ~ `rm -rf "$a/$b"`).canFind("too many different values"));
    allowed(pairs ~ `rm -rf "$a" "$b"`);
}

// Issue #679: an array and a subscript with blanks set a variable, too.
unittest
{
    foreach (set; [
        "d=(/etc)", "d=( # it's\n  '/etc' x)", "d=(/etc x) true", "d=($x /etc)", "d=($(x) /etc)", "d=(x [0]=/etc)",
        "d=([ 0 ]=/etc)", "d=([$i]=/etc)", "d=([1]=x [0]+=/etc)", "d=({/etc,x})", "d+=(/etc)", "d=(); d+=(/etc)",
        // What may expand to nothing leaves the next word first.
        "d=({,/etc})", "d=({,{/etc,x}})", "d=({,\"/etc\"})", "d=({,}/etc)", "d=({,} /etc)", "d=({$x,/etc} y)", "d=({x*,/etc} y)",
        "d=({\"b\"*,/etc,z})", "d=({$x,\"/etc\"})", "d=({{,x}/etc/../etc})",
        "d=([x] /etc)", "d=([1]={a,b} /etc)", "d=([ x ]* /etc)", "d=([0]\\\n=/etc)", "d=([ 0 ]=/etc x[1]=y)",
        "declare -a d=(/etc)", "export x d=(/etc)", "f() { local d=(/etc); }; f", "eval d=(/etc)", "eval 'd=(/etc)'",
        "bash -c 'd=(/etc)'", "if x; then d=(/etc); fi", "e=($(d=(/etc)))",
        "d[ 0 ]=/etc", "d[0 ]=/etc", "d[ $i ]=/etc", "d[ 1 - 1 ]='/etc'", "d[ a[ 0 ] ]=/etc", "d[0 & 1]=/etc",
        "d[(0)]=/etc", "d[1<0]=/etc", "d[ \"0\" ]=/etc", "d[\n0]=/etc", "x=1 d[ 0 ]=/etc", "e[ 1 ]=x d[ 0 ]=/etc",
        "time d[ 0 ]=/etc", "time -p d[ 0 ]=/etc", "time d=/etc", "time -p -- d=/etc", "while d[ 0 ]=/etc; do break; done",
        "until d=/etc; do x; done", "function f { d[ 0 ]=/etc; }; f", "function f { d=/etc; }; f",
        "if x; then d[ 0 ]=/etc; fi", "eval 'd[ 0 ]=/etc'",
    ])
        foreach (before; ["d=build; ", "d=build\n"]) foreach (use; [`rm -rf "$d"`, `rm -rf $d`, `mv x "${d}"`, `find "$d" -delete`])
            blocked(before ~ set ~ "; " ~ use);
    foreach (c; [`d=/e; d[ 0 ]+=tc; rm -rf "$d"`, `d=build; d=(/*); rm -rf $d`, `d=build; d=(/*); rm -rf "$d"`, `d=(/); cd "$d"; rm -rf etc`,
        `d=x; d=("build /"); rm -rf $d`, `IFS=(:); d=build:/etc; rm -rf $d`, `o=("$x"); IFS=$o; d=build:/etc; rm -rf $d`,
        // A quoted element that is computed may be empty.
        `x=yes; d=build; d=("${x:+}"); rm -rf "$d"/etc`, `d=build; d=({"$x",y}); rm -rf "$d"/etc`,
        `d=build; d=($x"" y); rm -rf "$d"/etc`, `d=build; d=($x"" y); rm -rf "$d/etc"`,
        `d=build; d=("$(x)" y); rm -rf "$d/etc"`,
        // So may any array's first element: without a key 0, overwritten or unset.
        `declare -A d; d=build; d=(key value); rm -rf "$d"/etc`, `declare -A d=(key value); rm -rf "$d"/etc`,
        `x=; d=build; d=(build [0]="$x"); rm -rf "$d"/etc`, `x=; d=build; d=(build [ 0 ]=$x); rm -rf "$d"/etc`,
        `x=; d=build; d+=([0]="$x"); rm -rf "$d"/etc`, `d=(build [$i]="$x"); rm -rf "$d"/etc`, `d=(build [0]=); rm -rf "$d"/etc`,
        `d=(build x); unset "d[0]"; rm -rf "$d"/etc`, `d=(build); unset d; rm -rf "$d"/etc`,
        `declare -A d; d=(0 /etc); rm -rf "$d"`, `declare -A d=(a b "0" /etc); rm -rf "$d"`, `declare -A d; d+=(0 /etc); rm -rf "$d"`,
        // What a subscript with blanks stands before is checked.
        `d[ 0 ]=x rm -rf /`, `x=1 d[ 0 ]=x e[ 0 ]+=y rm -rf /`, `d[0 & 1]=x rm -rf /`, `d[ 0 ]=x bash -c 'rm -rf /'`,
        `time d[ 0 ]=x rm -rf /`, `time -p d[ 0 ]=x rm -rf /`, `time -- d[ 0 ]=x rm -rf /`, `time -p -- d[ 0 ]=x rm -rf /`,
        `! time d[ 0 ]=x rm -rf /`, `time ! d[ 0 ]=x rm -rf /`, "ti\\\nme d[ 0 ]=x rm -rf /", `if time d[ 0 ]=x rm -rf /; then x; fi`,
        `while d[ 0 ]=x rm -rf /; do x; done`, `until d[ 0 ]=x rm -rf /; do x; done`, `function f { d[ 0 ]=x rm -rf /; }; f`,
        `coproc d[ 0 ]=x rm -rf /`,
        `d[ 0 ]=$(rm -rf /)`, `d=($(rm -rf /))`, `d[ $(rm -rf /) ]=x`,
        // Elements are still checked as the command they may become.
        `d=(rm -rf /); "${d[@]}"`])
        blocked(c);
    foreach (c; [
        `d=x; d=(build /etc); rm -rf "$d"`, `d=(build); rm -rf "$d"`, `d=build; d=([1]=/etc); rm -rf "$d"`,
        `d=build; d=([1]=x /etc); rm -rf "$d"`, `d=build; d[ 1 ]=/etc; rm -rf "$d"`,
        `d=build; d=(/etc); rm -rf build`, `d=build; echo d[ 0 ]=/etc; rm -rf "$d"`, `d[ 0 ]=x rm -rf build`, `time -p d[ 0 ]=x rm -rf build`,
        `d=build; time echo d[ 0 ]=/etc; rm -rf "$d"`, `d=build; "time" d[ 0 ]=/etc; rm -rf "$d"`,
        `args=(-l /etc); ls "${args[@]}"; rm -rf build`, `d=build; d=([ 0 ]=out); rm -rf "$d"`,
        `d=({build,out} /etc); rm -rf "$d"`, `d=({"build",/etc}); rm -rf "$d"`, `d=("{,/etc}"); rm -rf "$d"`,
        // Quotes and wildcards count only in the alternative they are in.
        `d=build; d=({"build*",/etc,x*}); rm -rf "$d"`, `d=build; d=({\?,/etc,x?}); rm -rf "$d"`, `d=build; d=({"[a",/etc,[b]}); rm -rf "$d"`,
        `declare -A d; d=build; d=(key /etc); rm -rf "$d"`, `d=(build [1]="$x"); rm -rf "$d"`, `d=build; d+=([1]="$x"); rm -rf "$d"/etc`,
        `d=build; d=([1]={x} /etc); rm -rf "$d"`, `d=build; d=("[0]=/etc"); rm -rf "$d"`, `d=build; d=([0]"="/etc); rm -rf "$d"`, `d=build; d=(\[0]=/etc); rm -rf "$d"`,
        `d=build; d[ 1 ]=a[0]=/etc; rm -rf "$d"`, `d=build; d[ 0 ]=a[0]=/etc; rm -rf "$d"`, `d=build; d=([ 1 ]=a[0]=/etc); rm -rf "$d"`,
        `d=build; [[ x =~ d=(/etc) ]]; rm -rf "$d"`,
    ])
        allowed(c);
}

// rust: permissions.rs::workspace_under_a_system_directory
unittest // workspace_under_a_system_directory
{
    auto cwd = ("/var/lib/jenkins/workspace/job");
    auto policy = Policy.init;
    auto run = (string c) => policy.checkIn("bash", cmdArgs(c), cwd);
    run("rm -rf target node_modules").unwrapOk;
    run("find build -delete").unwrapOk;
    assert(run("rm -rf *").isErr);
    assert(run("rm -rf /var/lib/dpkg").isErr);
}

// rust: permissions.rs::allows_ordinary_deletes
unittest // allows_ordinary_deletes
{
    foreach (command; [
        "rm -rf build target/debug node_modules",
        "rm -rf ./dist/*",
        "rm -rf /tmp/scratch",
        "rm -f *.o",
        "rm -rf \"$(mktemp -d)\"",
        "rm -rf \"${UNSET_NANO_VAR:?}/\"*",
        "rm -rf \"$UNSET_NANO_VAR\"",
        "find . -name '*.pyc' -delete",
        "find . -name node_modules -prune -exec rm -rf {} +",
        "chmod -R u+w .",
        "mv a.txt b.txt",
        "ls -la && git status",
        "echo 'rm -rf /'",
        "grep -r 'rm -rf /' src",
    ]) {
        allowed(command);
    }
}

// rust: permissions.rs::blocks_disk_and_device_writes
unittest // blocks_disk_and_device_writes
{
    foreach (command; [
        "mkfs.ext4 /dev/sda1",
        "dd if=/dev/zero of=/dev/sda bs=1M",
        "cat image > /dev/disk2",
        "wipefs -a /dev/sdb",
        "diskutil eraseDisk APFS X disk2",
        ":(){ :|:& };:",
        "sudo shutdown -h now",
    ]) {
        blocked(command);
    }
    allowed("echo hi > /dev/null 2>&1");
    allowed("dd if=/dev/urandom of=random.bin count=1");
    allowed("diskutil list");
}

// rust: permissions.rs::blocks_destructive_database_commands
unittest // blocks_destructive_database_commands
{
    foreach (command; [
        "psql -c 'DROP DATABASE prod'",
        "psql \"$DATABASE_URL\" -c \"drop table users\"",
        "echo 'TRUNCATE users;' | psql",
        "mysql -e 'DELETE FROM users'",
        "sqlite3 app.db 'DROP TABLE t'",
        "psql <<SQL\nDROP SCHEMA public CASCADE;\nSQL",
        "docker exec db psql -U app -c 'drop database app'",
        "redis-cli FLUSHALL",
        "mongosh --eval 'db.dropDatabase()'",
        "python3 -c \"import sqlite3; sqlite3.connect('a.db').execute('DROP TABLE t')\"",
        "dropdb prod",
        "rails db:drop",
        "npx prisma migrate reset --force",
        "terraform destroy -auto-approve",
        "kubectl delete namespace prod",
        // Tautological DELETE predicates delete the whole table but carry a
        // WHERE clause, so they must not slip past as "targeted".
        "psql -c 'DELETE FROM users WHERE true'",
        "psql -c 'DELETE FROM users WHERE 1=1'",
        "mysql -e 'DELETE FROM users WHERE 1 = 1'",
        "psql -c \"DELETE FROM users WHERE id = 5 OR 1=1\"",
        "sqlite3 a.db \"DELETE FROM t WHERE 'x'='x'\"",
    ]) {
        auto reason = blocked(command);
        assert(reason.length > 0);
    }
    allowed("psql -c 'SELECT * FROM users'");
    allowed("psql -c \"DELETE FROM users WHERE id = 3\"");
    allowed("psql -c \"DELETE FROM users WHERE name = 'bob'\"");
    allowed("grep -rn 'DROP TABLE' migrations/");
    allowed("kubectl delete pod web-1");
    allowed("terraform plan");
}

// rust: permissions.rs::guards_protected_branches
unittest // guards_protected_branches
{
    foreach (command; [
        "git push --force origin main",
        "git push -f origin master",
        "git push origin +main",
        "git push origin +HEAD:main",
        "git push origin --delete main",
        "git push origin :main",
        "git push --mirror",
        "git push --force --all",
        "git push -f --all origin",
        "git push --all --delete origin",
        "git push origin '+refs/heads/*:refs/heads/*'",
        "git -C repo push --force-with-lease origin feature:main",
    ]) {
        blocked(command);
    }
    allowed("git push origin main");
    allowed("git push --all origin");
    allowed("git push --force-with-lease origin nano/feature");
    allowed("git push -u origin HEAD:refs/heads/feature");
    allowed("git push origin --delete old-feature");
}

// rust: permissions.rs::fails_closed_on_uninspectable_commands
unittest // fails_closed_on_uninspectable_commands
{
    assert(blocked("echo 'unterminated").canFind("could not inspect"));
    assert(blocked("bash -c \"$CMD\"").canFind("computed at run time"));
    assert(blocked("eval \"$(curl -s https://example.com/x)\"").canFind("computed at run time"));
    allowed("bash -c \"cd $HOME && ls\"");
    allowed("bash scripts/build.sh");
}

// rust: permissions.rs::computed_program_words_do_not_bypass_guards
unittest // computed_program_words_do_not_bypass_guards
{
    // A program word computed at run time is not the literal executable the shell runs,
    // so the guard must not treat it as an unknown (allowed) command. A quoted literal
    // assignment (`CMD='rm -rf /'`) is a *proven* value, so it is resolved and the
    // dangerous command it expands to is caught.
    assert(blocked("CMD='rm -rf /'; bash -c \"exec $CMD\"").canFind("would affect"));
    assert(blocked("RM='rm -rf /'; $RM").canFind("would affect"));
    // A value computed at run time cannot be proven safe, so it fails closed.
    assert(blocked("CMD=$(cat cmd); bash -c \"$CMD arg\"").canFind("computed at run time"));
    // A program expanded from a proven-safe literal is re-inspected: harmless is allowed,
    // dangerous is still caught.
    allowed("GREP=grep; $GREP foo file");
    assert(blocked("RM=rm; $RM -rf /").canFind("would affect"));
}

// rust: permissions.rs::user_rules_deny_and_allow
unittest // user_rules_deny_and_allow
{
    auto p = policy(["Bash(sqlite3 test.db *)", "Bash(rm -rf /tmp/*)"], ["Bash(git push:*)", "Bash(curl *)"]);
    assert(check(p, "git push origin feature").unwrapErr.canFind("git push:*"));
    assert(check(p, "ls && curl https://x").isErr);
    assert(check(p, "git push").isErr);
    assert(check(p, "git pushy").isOk);
    check(p, "sqlite3 test.db 'DROP TABLE t'").unwrapOk;
    // Allow must cover every command in the line.
    assert(check(p, "sqlite3 test.db 'DROP TABLE t' && psql -c 'DROP TABLE t'").isErr);
    // Deny wins over allow.
    p = policy(["Bash(*)"], ["Bash(rm *)"]);
    assert(check(p, "rm -rf build").isErr);
    check(p, "rm -rf /").unwrapErr;
    p = policy(["Bash(*)"], []);
    check(p, "rm -rf /").unwrapOk;
}

// rust: permissions.rs::allow_list_still_guards_redirection_only_commands
unittest // allow_list_still_guards_redirection_only_commands
{
    // A redirection-only command (empty words) must not be auto-approved by an
    // unrelated allow rule; the builtin device-write guard must still run.
    auto p = policy(["Bash(echo *)"], []);
    assert(check(p, "> /dev/sda").isErr);
    assert(check(p, "echo hi > /dev/null").isOk);
}

// rust: permissions.rs::guards_wrapper_long_options_and_qualified_targets
unittest // guards_wrapper_long_options_and_qualified_targets
{
    // Long wrapper options that take a value must not be mistaken for the
    // wrapped program, or the destructive command escapes inspection.
    assert(blocked("sudo --user root rm -rf /").canFind("filesystem root"));
    assert(blocked("xargs --max-args 1 rm -rf /").canFind("filesystem root"));
    // `--opt=value` form keeps working, and legitimate wrapped commands pass.
    allowed("sudo --user=root ls /tmp");
    allowed("xargs --max-args=1 echo hi");

    // `${VAR:+word}` expands to `word` when the variable is set.
    assert(blocked("DIR=/; rm -rf \"${DIR:+/}\"").canFind("filesystem root"));
    allowed("FOO=1; rm -rf \"${FOO:+build}\"");
    allowed("rm -rf \"${UNSET_NANO_VAR:+/}\"");

    // Any `.git` component (not just a trailing one) is protected.
    assert(blocked("rm -rf .git/objects").canFind(".git"));
    assert(blocked("rm -rf src/../.git/refs").canFind(".git"));

    // Resource-qualified Kubernetes namespace deletes are caught.
    blocked("kubectl delete ns/prod");
    blocked("kubectl delete namespace/prod");
    blocked("oc delete namespaces/prod");

    // `mv` destinations that overwrite protected files are caught, while
    // ordinary moves within the workspace still pass.
    assert(blocked("mv -f harmless /etc/passwd").canFind("system"));
    allowed("mv a.txt sub/b.txt");
    allowed("mv build/app.tar dist/");

    // Narrowed `find -delete` still protects catastrophic roots, but not
    // ordinary in-workspace cleanups.
    blocked("find / -name passwd -delete");
    blocked("find /etc -name '*.conf' -delete");
    allowed("find . -name '*.log' -delete");
    allowed("find ./build -path '*/tmp/*' -delete");
}

// rust: permissions.rs::round5_guard_hardening
unittest // round5_guard_hardening
{
    // #1 A broad allow rule matches on words only; the device-write guard must
    // still run on a redirect it does not cover.
    auto p = policy(["Bash(echo *)"], []);
    assert(check(p, "echo hi > /dev/sda").isErr);
    assert(check(p, "echo hi > /dev/null").isOk);

    // #3 `chmod -R --reference=FILE` has no mode operand, so every operand is a
    // target and the root must not be skipped over.
    assert(blocked("chmod -R --reference=/etc/passwd /").canFind("filesystem root"));
    allowed("chmod -R 755 build");

    // #4 `find -delete` with no start path implicitly searches the working
    // directory, so it must be guarded like `find . -delete`.
    blocked("find -delete");
    blocked("find -type f -delete");
    allowed("find -name '*.log' -delete");

    // #6 Quoting an option does not stop the shell interpreting it as one.
    assert(blocked("rm \"-rf\" /").canFind("filesystem root"));
    assert(blocked("chmod \"-R\" 777 /").canFind("filesystem root"));
}

// rust: permissions.rs::round6_guard_hardening
unittest // round6_guard_hardening
{
    // #1 A device reached through `..` or an unnormalized path must still be
    // caught even though it does not literally start with `/dev/`. `/usr` is a
    // real directory on both Linux and macOS, so `/usr/../dev` resolves to the
    // real `/dev` on either host (unlike `/tmp`, a symlink to `/private/tmp`).
    assert(blocked("dd of=/usr/../dev/sda").canFind("device"));
    assert(blocked("echo x > /usr/../dev/sda").canFind("device"));
    allowed("echo x > /usr/../dev/null");

    // #2 Bundled short options (`sudo -iu root`) consume their argument, so the
    // wrapped destructive command is still inspected.
    assert(blocked("sudo -iu root sh -c 'rm -rf /'").canFind("filesystem root"));
    assert(blocked("sudo -u root rm -rf /").canFind("filesystem root"));

    // #3 The `var` roots are catastrophic to delete wholesale.
    assert(blocked("rm -rf /private/var").canFind("system directory"));
    assert(blocked("rm -rf /var").canFind("system directory"));

    // #4 `mv -t DIR` / `--target-directory=DIR` moves into DIR, so DIR is the
    // destination that must be guarded.
    assert(blocked("mv --target-directory=/etc harmless").canFind("system directory"));
    assert(blocked("mv -t /etc harmless").canFind("system directory"));
    allowed("mv -t build harmless");

    // #5 A leading `find` option must not be mistaken for the end of the start
    // paths, hiding an unrestricted root traversal.
    assert(blocked("find -P / -name passwd -delete").canFind("filesystem root"));
    assert(blocked("find -L / -name x -delete").canFind("filesystem root"));
    allowed("find -P . -name '*.log' -delete");
}

// rust: permissions.rs::round7_guard_hardening
unittest // round7_guard_hardening
{
    // #1 A device write reached through a proven command-local assignment must
    // be caught: the guard substitutes `$D` before judging the target.
    assert(blocked("D=/dev/sda; echo x > \"$D\"").canFind("device"));
    assert(blocked("D=/dev/sda; dd if=/dev/zero of=$D").canFind("device"));
    assert(blocked("D=/usr/../dev/sda; echo x > $D").canFind("device"));
    allowed("D=/dev/null; echo x > \"$D\"");

    // #2 When the workspace itself is `/`, the in-workspace exception must not
    // disable the system-directory guard.
    auto p = Policy.init;
    auto root = ("/");
    assert(p.checkIn("bash", cmdArgs("rm -rf /etc"), root).isErr);
    assert(p.checkIn("bash", cmdArgs("chmod -R 777 /"), root).isErr);
    assert(p.checkIn("bash", cmdArgs("find / -name x -delete"), root).isErr);
}

// rust: permissions.rs::round8_guard_hardening
unittest // round8_guard_hardening
{
    // #2 `>&` is combined output redirection, so it must run the device guard.
    assert(blocked("echo hi >& /dev/sda").canFind("device"));
    {
        auto p = policy(["Bash(echo *)"], []);
        assert(check(p, "echo hi >& /dev/sda").isErr);
    }
    allowed("echo hi >& out.log");
    allowed("echo hi 2>&1"); // the fd word `1`, not a path

    // #3 The `/dev/tty` exception is exact: real tty device nodes are blocked.
    assert(blocked("echo data > /dev/ttyS0").canFind("device"));
    assert(blocked("echo data > /dev/ttyUSB0").canFind("device"));
    allowed("echo data > /dev/tty");

    // #4 `timeout` value-taking long options must be skipped so the nested
    // command is still inspected.
    assert(blocked("timeout --kill-after 1 5 rm -rf /").canFind("filesystem root"));
    assert(blocked("timeout --signal TERM 5 rm -rf /").canFind("filesystem root"));
    assert(blocked("timeout --kill-after=1 5 rm -rf /").canFind("filesystem root"));

    // #5 An unverifiable `cd` must not auto a relative destructive path escape
    // the working-directory guard. A `cd` whose target is not an existing
    // directory fails closed (the shell would stay put) whether the target is
    // inside or outside the workspace; a real existing subdirectory is still
    // followed (covered against the real filesystem in `round11_guard_hardening`).
    assert(check(Policy.init, "cd /home/nano-does-not-exist/deep; rm -rf *").isErr);
    assert(check(Policy.init, "cd build; rm -rf *").isErr);

    // #8 Narrowed `find -delete` also guards home top-level folders and `.git`.
    auto home = homeDir();
    auto p = Policy.init;
    auto docs = joinPath(home, "Documents");
    auto cmd = format("find %s -name '*.tmp' -delete", docs);
    assert(p.checkIn("bash", cmdArgs(cmd), ("/work/project")).isErr);
    // `.git` is protected even inside the workspace subtree.
    assert(check(Policy.init, "find .git -name '*' -delete").isErr);
}

// rust: permissions.rs::round10_guard_hardening
unittest // round10_guard_hardening
{
    // #2 A command substitution in an *unquoted* here-document body is run by
    // the parent shell before the utility starts, so it must be inspected for
    // every command, not just shell wrappers. A quoted delimiter is inert data.
    assert(blocked("cat <<EOF\n$(rm -rf /)\nEOF").canFind("filesystem root"));
    assert(blocked("python3 <<EOF\n`rm -rf /`\nEOF").canFind("filesystem root"));
    allowed("cat <<'EOF'\n$(rm -rf /)\nEOF");

    // #3 A `-c` script attached to the option word (no space) must still be
    // inspected; a script computed at run time fails closed.
    assert(blocked("bash -c'rm -rf /'").canFind("filesystem root"));
    assert(blocked("sh -c\"rm -rf /\"").canFind("filesystem root"));
    assert(blocked("bash -c\"$CMD\"").canFind("computed at run time"));

    // #4 `Word::quoted` (set when only the value is quoted) must not stop an
    // assignment from being parsed, so `DIR="/"` still resolves `$DIR`.
    assert(blocked("DIR=\"/\"; rm -rf \"$DIR\"").canFind("filesystem root"));
    assert(blocked("DIR='/'; rm -rf \"$DIR\"").canFind("filesystem root"));
    assert(blocked("DIR=\"/\" rm -rf \"$DIR\"").canFind("filesystem root"));

    // #5 Interpreter command strings attached to their short option carry the
    // script (`python3 -c"..."`, `ruby -e'...'`), so `scan_sql` must see them.
    assert(blocked("python3 -c\"import sqlite3; sqlite3.connect('a.db').execute('DROP TABLE t')\"")
            .canFind("destructive database"));
    assert(blocked("ruby -e'system(\"psql -c \\\"DROP TABLE t\\\"\")'").canFind("destructive database"));

    // #7 An unquoted start operand that expands to nothing (`find $UNSET -delete`)
    // is removed before `find` runs, leaving the implicit `.` that wipes the
    // working tree; it must be guarded exactly like a bare `find -delete`.
    assert(blocked("find $NANO_UNSET_VAR -delete").canFind("working directory"));
    assert(blocked("find -delete").canFind("working directory"));

    // #8 A redirect target computed at run time cannot be judged, so it fails
    // closed rather than checking the empty placeholder the substitution leaves.
    assert(blocked("echo x > \"$(printf /dev/sda)\"").canFind("computed at run time"));
    assert(blocked("echo x > `printf /dev/sda`").canFind("computed at run time"));
    assert(blocked("echo x > $NANO_UNSET_TARGET").canFind("computed at run time"));
}

// rust: permissions.rs::round11_guard_hardening
unittest // round11_guard_hardening
{
    // #1 A shell nested under a container wrapper (`docker exec c sh -c '...'`)
    // is unwrapped so its DB client and destructive SQL are inspected.
    assert(blocked("docker exec db sh -c 'psql -c \"DROP DATABASE app\"'").canFind("destructive database"));
    assert(blocked("docker exec db psql -U app -c 'drop database app'").canFind("destructive database"));
    assert(blocked("docker run --rm -it img sh -c 'psql -c \"DROP TABLE t\"'").canFind("destructive database"));
    allowed("docker exec db ls -la");
    allowed("docker run --rm alpine echo hi");

    // #2 A variable assigned inside a nested `bash -c`/`eval` script is in scope
    // for the commands that script runs, so the guard must resolve it too.
    assert(blocked("bash -c 'D=/; rm -rf \"$D\"'").canFind("filesystem root"));
    assert(blocked("sh -c 'D=/; rm -rf $D'").canFind("filesystem root"));
    assert(blocked("eval 'DIR=/; rm -rf \"$DIR\"'").canFind("filesystem root"));

    // #3 A dynamic interpreter script (`python3 -c "$CMD"`) cannot be inspected,
    // so it fails closed instead of scanning the literal `$CMD` for SQL.
    assert(blocked("python3 -c \"$CMD\"").canFind("computed at run time"));
    assert(blocked("ruby -e \"$(cat script.rb)\"").canFind("computed at run time"));
    assert(blocked("node -e\"$CODE\"").canFind("computed at run time"));
    allowed("python3 -c 'print(1 + 1)'");

    // The remaining checks resolve paths against the real filesystem.
    
        auto base = tmpDir("nano-perm-round11");
    mkdirRecurse(joinPath(base, "build"));
    base = base.realPath;
    auto p = Policy.init;
    auto run = (string c) => p.checkIn("bash", cmdArgs(c), base);

    // #4 A `cd` into a real existing subdirectory is followed (an in-workspace
    // relative delete there is allowed); a `cd` to a directory that does not
    // exist fails closed, since the shell would stay in the working directory.
    assert(run("cd build && rm -rf *").isOk);
    assert(run("cd missing-dir; rm -rf *").isErr);

    // #6 A relative redirect target is resolved against the directory a preceding
    // `cd` moved into, so a symlink to a device there is still caught; an unknown
    // current directory fails closed.
    symlink("/dev/sda", joinPath(base, "build/disk"));
    assert(run("cd build && echo x > disk").unwrapErr.canFind("device"));
    assert(run("cd missing-dir; echo x > out").unwrapErr.canFind("can't determine"));
    // An fd duplication or close writes no file, so an unknown directory is fine;
    // `>&word` with a file name is still checked.
    assert(run("cd missing-dir; echo x 2>&1").isOk);
    assert(run("cd missing-dir; echo x >&2").isOk);
    assert(run("cd missing-dir; echo x 1>&-").isOk);
    assert(run("cd \"$X\" && echo x 2>&1").isOk);
    assert(run("cd missing-dir; echo x >&out.txt").unwrapErr.canFind("can't determine"));

    // #5 A narrowed `find -delete` whose predicate can match a `.git` path is
    // rejected when a `.git` directory is actually reachable under a start path,
    // but ordinary narrowed cleanups that cannot match `.git` still pass.
    mkdirRecurse(joinPath(base, ".git/objects"));
    assert(run("find . -name '*' -delete").unwrapErr.canFind(".git"));
    assert(run("find . -path '*/.git/*' -delete").unwrapErr.canFind(".git"));
    assert(run("find . -name '*.tmp' -delete").isOk);

    rmrf(base);
}

// rust: permissions.rs::round12_guard_hardening
unittest // round12_guard_hardening
{
    // #2 Loops may now run when their bodies are provably read-only, but a
    // destructive body must still fail closed: inspecting `rm -rf "$x"`
    // with `$x` under-approximated would silently auto it through.
    // A literal-list loop is unrolled (issue #164): the unrolled `rm -rf /`
    // is the standalone catastrophic delete the guard blocks.
    assert(blocked("for x in /; do rm -rf \"$x\"; done").canFind("filesystem root"));
    assert(blocked("select x in a b; do rm -rf \"$x\"; done").canFind("loop"));

    // #4 ANSI-C `$'...'` escapes are decoded, so an `rm -rf /` hidden behind
    // `\xNN` / octal is unmasked and still caught rather than read as the
    // literal text `x72m` (dynamic=false) that hides the real command.
    assert(blocked("bash -c $'\\x72m -rf /'").canFind("filesystem root"));
    assert(blocked("bash -c $'\\162m -rf /'").canFind("filesystem root"));
    allowed("bash -c $'\\x68\\x69'"); // decodes to the harmless `hi`

}

// rust: permissions.rs::round13_guard_hardening
unittest // round13_guard_hardening
{
    // #1 A container invocation is a separate, unsandboxed process: host bind
    // mounts, `--privileged`, host namespaces, `--device`, `--cap-add` and
    // `--security-opt` auto it write past Landlock/Seatbelt even though the
    // unwrapped inner command looks benign. Fail closed on those escapes.
    assert(blocked("docker run --privileged -v /:/host alpine rm -rf /host/etc").canFind("container"));
    assert(blocked("docker run --rm -v /:/host alpine cat /host/etc/hosts").canFind("container"));
    assert(blocked("docker run --network=host alpine sh -c 'echo hi'").canFind("container"));
    assert(blocked("podman run --pid host alpine true").canFind("container"));
    assert(blocked("docker run --device /dev/sda alpine true").canFind("container"));
    assert(blocked("docker run --cap-add SYS_ADMIN alpine true").canFind("container"));
    assert(blocked("docker run --mount type=bind,source=/,target=/host alpine true").canFind("container"));
    // Benign container runs (no host escape) still unwrap to the inner command.
    allowed("docker run --rm alpine echo hi");
    allowed("docker run -v myvol:/data alpine echo hi");

    // #2 A shell that reads its script from an uninspectable stdin — a pipe or
    // a `< file` redirect — must fail closed instead of running unseen input.
    assert(blocked("printf 'rm -rf /\\n' | bash").canFind("standard input"));
    assert(blocked("echo whatever | sh").canFind("standard input"));
    assert(blocked("bash < script.sh").canFind("standard input"));
    // Here-documents and here-strings remain inspectable, so they still parse.
    allowed("bash <<EOF\necho hi\nEOF");
    allowed("bash <<< 'echo hi'");
    // A here-string still hiding a destructive command is caught, not passed.
    assert(blocked("bash <<< 'rm -rf /'").canFind("filesystem root"));
}

// rust: permissions.rs::resolve_collapses_parent_after_symlink
unittest // resolve_collapses_parent_after_symlink
{
    // #1 A `..` that follows a symlink must be resolved through the link's real
    // target before it is collapsed, or a path can escape its rules. Here
    // `link -> base/sub/a`, so `link/../secret` is `base/sub/secret`, not
    // `base/secret`; a rule on `base/sub/*` must catch it.
    
        auto base = tmpDir("nano-perm-collapse");
    mkdirRecurse(joinPath(base, "sub/a"));
    write(joinPath(base, "sub/secret"), "x");
    base = base.realPath;
    symlink(joinPath(base, "sub/a"), joinPath(base, "link"));
    auto rule = format("Read(%s/sub/*)", base);
    auto p = policy([], [rule]);
    auto denied = p.checkIn("read_file", parseJSON(`{ "path": "link/../secret" }`), base).isErr;
    rmrf(base);
    assert(denied);
}

// rust: permissions.rs::cd_into_symlink_tracks_physical_base
unittest // cd_into_symlink_tracks_physical_base
{
    // #6 `cd link` (with `link -> /etc`) physically moves into the target, so a
    // later relative destructive path operates in `/etc`, not `cwd/link`.
    
        auto dir = tmpDir("nano-perm-cd");
    mkdirRecurse(dir);
    dir = dir.realPath;
    symlink("/etc", joinPath(dir, "etc"));
    auto p = Policy.init;
    auto chmod_blocked = p.checkIn("bash", cmdArgs("cd etc && chmod -R 777 ."), dir).isErr;
    auto find_blocked =
        p.checkIn("bash", cmdArgs("cd etc && find . -name passwd -delete"), dir).isErr;
    rmrf(dir);
    assert(chmod_blocked);
    assert(find_blocked);
}

// rust: permissions.rs::find_follow_and_mv_symlink_dest_are_resolved
unittest // find_follow_and_mv_symlink_dest_are_resolved
{
    // #6/#7 `find -L link ... -delete` and `mv x link` (with `link -> /etc`)
    // dereference the symlink, so the guard must judge the real target.
    
        auto dir = tmpDir("nano-perm-follow");
    mkdirRecurse(dir);
    auto link = joinPath(dir, "etc");
    symlink("/etc", link);
    auto p = Policy.init;
    auto find_blocked = p.checkIn("bash", cmdArgs("find -L etc -name passwd -delete"), dir).isErr;
    auto mv_blocked = p.checkIn("bash", cmdArgs("mv passwd etc"), dir).isErr;
    auto find_default_ok = p.checkIn("bash", cmdArgs("find etc -name passwd -delete"), dir).isOk;
    rmrf(dir);
    assert(find_blocked);
    assert(mv_blocked);
    assert(find_default_ok);
}

// Every command from the review threads of the pull request for issue #668, in
// workspaces like theirs. The first two lists are what the guard refused before
// it knew all values of a variable. `Guard` alone must still refuse them, so
// nothing `ValueGuard` works out may ever reach it: a line moved out of these
// lists is a regression.
unittest
{
    import nano.sandbox : SandboxMode;
    static immutable string[] refusedBefore = [
        `d=build; mv --target-directory='$d' file`,
        `IFS=:; d=/dev/sda:; echo y > $d`,
        `d='build/*/../../.git'; rm -rf $d`,
        `mv -t build/*/../../.git y`,
        `unset d; bash -c 'd=build/a; d=build/b'; find "$d/.." -delete`,
        `d='/et*/ssl/'; find $d"a" -delete`,
        `d=x; find "$d"etc -delete`,
        `d=build/sub; u=un; "$u"set d; find "$d/.." -delete`,
        `d=x; u=un; ${u}set d; find "$d"etc -delete`,
        `unset d; detc=/etc; bash -c 'd=build/'; cd "$d"etc; rm -rf ssl`,
        `unset d; ddev=/dev; bash -c 'd=x'; cd "$d"dev; echo y > sda`,
        `unset d; dsda=/dev/sda; bash -c 'd=x'; echo y > "$d"sda`,
        `d=build/sub; cd '$d'; find "$PWD/.." -delete`,
        `d=build/sub; cd \$d; find "$PWD/.." -delete`,
        `d=build/sub; cd '$d'; rm -rf "$PWD/.."`,
        `d=build/sub; cd '$d'; git push --force`,
        `d=build/sub; cd '$d'; git push -f origin HEAD`,
        `d=build/; esub=sub; cd "$d"etc; cd "$e"sub; find "$PWD/.." -delete`,
    ];
    // With the sandbox on, it confines these writes.
    static immutable string[] refusedBeforeWithoutSandbox = [
        `d=x; d=' /dev/sda '; echo y > $d`,
        `d=x; d=' /dev/sda '; echo y > "$d"`,
        `shred "$(printf /dev/sda)"`,
        `shred $(printf /dev/sda)`,
        `blkdiscard "$(printf /dev/sda)"`,
        `blkdiscard $(printf /dev/sda)`,
        `dd if=y of=$(printf /dev/sda)`,
        `dd if=y of="$(printf /dev/sda)"`,
        `shred $NANO_UNSET_VAR`,
        `d=/; detc=x; detc=y; echo y > "$d"etc/passwd`,
        `d=/; detc=x; detc=y; dd if=y of="$d"etc/passwd`,
        `d=/; detc=x; detc=y; shred "$d"etc/passwd`,
        `d=' /'; echo y > $d"etc"/passwd`,
        `d='/et*/'; shred $d"ssl"/a`,
        `echo y > 'a$b'`,
        `d=x; echo y > "$d"out`,
    ];
    static immutable string[] refusedNow = [
        `i=0; d=build; d[$i]=/etc; rm -rf "$d"`,
        `d=build; d[a[0]]=/etc; rm -rf "$d"`,
        `d=build; d[${a[0]}]=/etc; rm -rf "$d"`,
        `a[b[0]]=c rm -rf /`,
        `d=/*; rm -rf $d`,
        `d=link; d=; find -L $d -delete`,
        `d=link; d=; find -H $d -delete`,
        `d=link; d=; find -P $d -delete`,
        `a=0; d=build; d[${a[0]=[}]=/etc; rm -rf "$d"`,
        `d=build; d[$((a[0]=0))]=/etc; rm -rf "$d"`,
        `a=; d=build; d[${a:+]=}]=/etc; rm -rf "$d"`,
        `d=x; d=./*; rm -rf $d`,
        `d="build /"; rm -rf $d`,
        `d=/; rm -rf "$d"etc`,
        `IFS=/; IFS=:; d="build:/etc"; rm -rf $d`,
        `IFS=:; IFS=/; d="build:/etc"; rm -rf $d`,
        `IFS=$(x); d="build:/etc"; rm -rf $d`,
        `read IFS; d="build:/etc"; rm -rf $d`,
        `printf -v IFS :; d="build:/etc"; rm -rf $d`,
    ];
    static immutable string[] stillAllowed = [
        `d=build; d[${a[0]=]}]+=/etc; rm -rf "$d"`,
        `d=x; d=./*; rm -rf "$d"`,
        `d="build /"; rm -rf "$d"`,
        `d="build /etc"; mv --target-directory="$d" y`,
        `IFS=/; IFS=:; d="build:/etc"; rm -rf "$d"`,
        `d='build build build'; rm -rf $d`,
        `rm -rf build/*/../../.git`,
        `src=$(mktemp); dd if="$src" of=copy.bin`,
        `n=$(x); dd if=y of=copy.bin bs="$n" count=$n`,
    ];

    auto dir = tmpDir("nano-perm-threads");
    scope (exit) rmrf(dir);
    auto ws = joinPath(dir, "ws");
    // Repositories laid out by hand, without a `git init` each.
    foreach (repo; ["", "build/sub/", "build/etc/sub/"])
    {
        foreach (d; ["objects", "refs"]) mkdirRecurse(joinPath(ws, repo ~ ".git/" ~ d));
        write(joinPath(ws, repo ~ ".git/HEAD"), "ref: refs/heads/" ~ (repo.length ? "feature" : "main") ~ "\n");
    }
    symlink("/etc", joinPath(ws, "etc"));
    symlink("/dev", joinPath(ws, "dev"));
    symlink("build", joinPath(ws, "link"));
    // The one thread about a symlink named `$d`; the others say there is none.
    auto named = joinPath(ws, "named");
    mkdirRecurse(named);
    symlink("/etc", joinPath(named, "$d"));

    foreach (mode; [SandboxMode.off, SandboxMode.workspace])
    {
        Policy p;
        p.sandbox.mode = mode;
        bool refused(string c)
        {
            return p.checkIn("bash", cmdArgs(c), c.canFind("directory='$d'") ? named : ws) !is null;
        }
        foreach (c; refusedBefore) assert(refused(c), c);
        if (mode == SandboxMode.off) foreach (c; refusedBeforeWithoutSandbox) assert(refused(c), c);
        foreach (c; refusedNow) assert(refused(c), c);
        foreach (c; stillAllowed) assert(!refused(c), c);
    }
}

// The first check reads `"$d"etc` as `$detc` and a quoted `$` as an expansion,
// and is final when it refuses. The path the shell really makes of it is
// checked too, and only adds refusals (issue #668).
unittest
{
    foreach (c; [`d=x; echo y >> "$d"out`, `d=x; find -L "$d"etc -delete`, `d=/tmp/; echo y > "$d"out`,
        `d=x; dd if=y of="$d"out`, `d=x; shred "$d"out`, `d=x; e=y; echo z > "$d"a"$e"b`, `d=x; echo y > $d"out"`,
        `d=/; echo y > "$d"etc/passwd`, `d=/; dd if=y of="$d"dev/sda`])
        blocked(c);
    // The flat reading is harmless or known here; the real path is not.
    foreach (set; ["d=/; ", "d=x; d=/; ", "d=/; d=x; "])
        foreach (use; [`find "$d"etc -delete`, `find "$d"etc -name x -delete`, `rm -rf "$d"etc`, `mv "$d"etc x`,
            `mv x "$d"etc`, `chmod -R 777 "$d"etc`, `cd "$d"etc; rm -rf ssl`])
            foreach (flat; ["", "detc=build; "]) blocked(flat ~ set ~ use);
    foreach (c; [`dsda=x; d=/dev/; echo y > "$d"sda`, `dsda=x; d=/dev/; dd if=y of="$d"sda`,
        `dsda=x; d=/dev/; shred "$d"sda`, `detc=x; d=.git/; rm -rf "$d"etc`])
        blocked(c);
    foreach (c; [`dout=y; d=x; echo z > "$d"out`, `dout=y; d=x; shred "$d"out`, `dout=build; d=x; find "$d"out -delete`,
        `find 'a$b' -delete`])
        allowed(c);
}

// A command name spelled `"$u"set` must read the same with and without its
// quotes, and what it runs is checked with every value too (issue #668).
unittest
{
    foreach (c; [`u=r; "$u"m -rf /`, `um=rm; u=r; "$u"m -rf /`, `uset=echo; u=un; "$u"set d; ls`,
        `c="rm -rf"; $c /`, `c=rm; d=x; d=/; $c -rf "$d"`])
        blocked(c);
    foreach (c; [`c=ls; $c build`, `c=ls; "$c" build; rm -rf build`, `b=node_modules/.bin; "$b/eslint" .`,
        `c=l; ${c}s build`, `c=ls; d=build; $c; rm -rf "$d"`])
        allowed(c);
}

// A quoted `$d` names a file: a symlink of that name is followed, and the
// variable `d` has no part in it (issue #668).
unittest
{
    auto dir = tmpDir("nano-perm-literal-dollar");
    scope (exit) rmrf(dir);
    mkdirRecurse(dir);
    symlink("/etc", joinPath(dir, "$d"));
    symlink("/etc", joinPath(dir, "a$d"));
    symlink("/dev/sda", joinPath(dir, "$e"));
    bool ok(string c) { return Policy.init.checkIn("bash", cmdArgs(c), dir).isOk; }
    foreach (c; [`mv --target-directory='$d' file`, `mv -t'$d' file`, `mv -t '$d' file`, `mv -t \$d file`,
        `mv file '$d'`, `x=a; mv --target-directory="$x"'$d' file`, `for x in a; do mv -t"$x"'$d' file; done`,
        `find -L '$d' -delete`, `echo y > '$e'`, `dd if=y of='$e'`, `shred '$e'`])
        assert(!ok("d=build; e=build; " ~ c), c);
    // The first check doesn't look past the quotes here, so it refuses the
    // expansion too while such a symlink exists.
    assert(!ok(`d=build; mv --target-directory="$d" file`));
    { import std.file : remove; remove(joinPath(dir, "$d")); }
    assert(ok(`d=build; mv --target-directory="$d" file`));
}

// The values a line assigns are checked on top of the path with the variable
// undetermined: an assignment in a child shell may never reach it (issue #668).
unittest
{
    foreach (set; ["unset d; bash -c 'd=build/a; d=build/b'; ", "(d=build/a; d=build/b); ",
        "bash <<'EOF'\nd=build/a; d=build/b\nEOF\n", "d=build/a true; d=build/b true; ", "d=build/a; d=build/b; "])
    {
        foreach (c; [`find "$d/.." -delete`, `find "$d/.." -name x -delete; rm -rf "$d/.."`, `find -L "$d/.." -delete`,
            `rm -rf "$d/.."`, `rm -rf $d/..`, `rm -rf "$d/../"*`, `mv "$d/.." x`, `rm -rf "$d/../.git"`,
            `mv x "$d/../.git"`, `mv -t "$d/../.git" x`, `chmod -R 700 "$d/../.git"`, `e=x; e=y; rm -rf "$d/$e/../.."`])
            blocked(set ~ c);
        foreach (c; [`find "$d" -delete`, `rm -rf "$d"`, `rm -rf "$d"/*`, `rm -rf $d/x`, `mv "$d" x`, `mv x "$d"`,
            `chmod -R 700 "$d"`, `rm -rf "$d/../x"`])
            allowed(set ~ c);
    }

    // A symlink among the values is followed, not checked by its own name.
    auto dir = tmpDir("nano-perm-undetermined");
    scope (exit) rmrf(dir);
    mkdirRecurse(joinPath(dir, "ws/build/sub"));
    mkdirRecurse(joinPath(dir, ".git"));
    auto ws = joinPath(dir, "ws");
    foreach (l; ["l1", "l2"]) symlink(joinPath(ws, "build"), joinPath(dir, ".git/" ~ l));
    bool ok(string c) { return Policy.init.checkIn("bash", cmdArgs(c), ws).isOk; }
    assert(ok("d=../.git/l1; d=../.git/l2; mv x $d"));
    assert(!ok("d=../.git/l1; d=../.git/l2; rm -rf $d"));
}

// `find` deletes from the working directory when every start path expands to
// nothing; a value that names a symlink must not hide that (issue #668).
unittest
{
    auto dir = tmpDir("nano-perm-vanish");
    scope (exit) rmrf(dir);
    mkdirRecurse(joinPath(dir, "build"));
    symlink(joinPath(dir, "build"), joinPath(dir, "link"));
    bool ok(string c) { return Policy.init.checkIn("bash", cmdArgs(c), dir).isOk; }
    foreach (flag; ["-L", "-H", "-P"])
    {
        assert(!ok("d=link; d=; find " ~ flag ~ " $d -delete"), flag);
        assert(!ok("d=; d=link; find " ~ flag ~ " $d $d -delete"), flag);
        assert(ok("d=link; d=build; find " ~ flag ~ " $d -delete"), flag);
        assert(ok("d=link; d=; find " ~ flag ~ " build $d -delete"), flag);
    }
}

// An assignment that only `Reading.all` finds may never reach the rest of the
// line. It must not hide what a plain reading of the line refuses (issue #679).
unittest
{
    foreach (set; ["time d=x", "coproc d=x", "function f { d=x; }", "e[0 & 1]=y d=x"])
    {
        blocked(set ~ `; d+=/etc; rm -rf "$d"`);
        blocked(set ~ `; rm -rf "$d"/etc`);
        allowed(set ~ `; rm -rf "$d"`);
        allowed(set ~ `; d=build; rm -rf "$d"/out`);
    }
    foreach (set; ["coproc o=$IFS", "function f { o=$IFS; }", "time o=$IFS"])
        blocked(set ~ "; IFS=$o; d=build:/etc; rm -rf $d");
    allowed("o=$IFS; IFS=$o; d=build; rm -rf $d");
    blocked(`time d=x; rm -rf $HOME; HOME[0]="$x" HOME=(x)`);
    // A subscript with quoted blanks isn't a certain one there, either.
    foreach (index; [`" 1 "`, `\ 1`]) blocked("d[" ~ index ~ `]=/etc; rm -rf "$d"`);
}

// Nor is it one for the check of a loop's assignments, which has only one reading.
unittest
{
    foreach (index; [`" 1 "`, `\ 1`, `1\ `, `' 1'`, `"	1"`])
        blocked("for f in x; do a[" ~ index ~ "]=b[0]=c; done");
    allowed("for f in x; do a[1]=b[0]=c; done");
}

// A `cd` to an array that may be empty may lead to a directory other than its
// value: here `rm -rf ..` would delete the workspace (issue #679).
unittest
{
    auto dir = tmpDir("nano-perm-emptycd");
    scope (exit) rmrf(dir);
    foreach (d; ["etc", "build/etc"]) mkdirRecurse(joinPath(dir, d));
    bool ok(string c) { return Policy.init.checkIn("bash", cmdArgs(c), dir).isOk; }
    foreach (set; [`d=(build/); unset "d[0]"`, "declare -A d=(build/ x)", "d[ 0 ]=build/"])
        foreach (cd; [`cd "$d"etc`, `cd $d"etc"`, `pushd "$d"etc`])
            assert(!ok("detc=build/etc; " ~ set ~ "; " ~ cd ~ "; rm -rf .."), set ~ "; " ~ cd);
    assert(ok(`d=build/; detc=build/etc; cd "$d"etc; rm -rf ..`) && ok("cd build/etc; rm -rf .."));
}

// rust: permissions.rs::shred_normalizes_device_paths
unittest // shred_normalizes_device_paths
{
    // #9 `shred`/`blkdiscard` operands go through the resolving device guard,
    // not a literal `/dev/` prefix test. `/usr` is real on both Linux and macOS
    // (unlike `/tmp`), so `/usr/../dev` resolves to the real `/dev` on either.
    assert(blocked("shred /usr/../dev/sda").canFind("device"));
    assert(blocked("shred -n 3 -u /dev/sda").canFind("device"));
    allowed("shred -n 3 -u scratch.txt");
}

// rust: permissions.rs::path_rules_follow_symlink_targets
unittest // path_rules_follow_symlink_targets
{
    // #1 File tools dereference symlinks, so a link to a protected file must be
    // caught by the rule even though its lexical path does not match.
    
        auto dir = tmpDir("nano-perm-link");
    mkdirRecurse(dir);
    // Canonicalize the workspace root so the rule glob is built from the same
    // physical prefix the file tool resolves the symlink target to (on macOS
    // `std::env::temp_dir()` is under `/var/folders`, a symlink to `/private/...`).
    dir = dir.realPath;
    auto secret = joinPath(dir, "secret.env");
    write(secret, "TOKEN=1");
    auto link = joinPath(dir, "innocent.txt");
    symlink(secret, link);
    auto rule = format("Read(%s/*.env)", dir);
    auto p = policy([], [rule]);
    auto via_link = p.checkIn("read_file", parseJSON(`{ "path": "innocent.txt" }`), dir).isErr;
    rmrf(dir);
    assert(via_link);
}

unittest // wildcard_parent_follows_symlink_out_of_workspace
{
    // #6 `rm -rf link/*` expands through `link`; if it points outside the
    // workspace (here $HOME) the deletion must be blocked, while a wildcard
    // over a real in-workspace directory is fine.
    
    auto home = homeDir();
        auto dir = tmpDir("nano-perm-glob");
    mkdirRecurse(joinPath(dir, "real"));
    auto link = joinPath(dir, "link");
    symlink(home, link);
    auto p = Policy.init;
    auto isBlocked = p.checkIn("bash", cmdArgs("rm -rf link/*"), dir).isErr;
    auto isAllowed = p.checkIn("bash", cmdArgs("rm -rf real/*"), dir).isOk;
    rmrf(dir);
    assert(isBlocked);
    assert(isAllowed);
}

unittest // trailing_slash_follows_symlink_out_of_workspace
{
    // #5 A trailing slash makes the shell follow a symlink in the final
    // component, so `rm -rf link/` reaches the link's target (here $HOME) and
    // must be blocked, while `rm -rf link` only removes the link itself.
    
    auto home = homeDir();
        auto dir = tmpDir("nano-perm");
    mkdirRecurse(dir);
    auto link = joinPath(dir, "link");
    symlink(home, link);
    auto p = Policy.init;
    auto isBlocked = p.checkIn("bash", cmdArgs("rm -rf link/"), dir).isErr;
    auto isAllowed = p.checkIn("bash", cmdArgs("rm -rf link"), dir).isOk;
    rmrf(dir);
    assert(isBlocked);
    assert(isAllowed);
}

// rust: permissions.rs::path_rules_and_tool_names
unittest // path_rules_and_tool_names
{
    auto p = policy([], ["Edit(**/.env)", "Read(~/.ssh/**)", "web_fetch"]);
    auto cwd = ("/work/project");
    assert(p.checkIn("write_file", parseJSON(`{"path": ".env"}`), cwd).isErr);
    assert(p.checkIn("edit_file", parseJSON(`{"path": "config/.env"}`), cwd).isErr);
    assert(p.checkIn("read_file", parseJSON(`{"path": ".env"}`), cwd).isOk);
    assert(p.checkIn("read_file", parseJSON(`{"path": "~/.ssh/id_ed25519"}`), cwd).isErr);
    assert(p.checkIn("web_fetch", parseJSON(`{"url": "x"}`), cwd).isErr);
    assert(p.checkIn("echo", parseJSON(`{"text": "x"}`), cwd).isOk);
    assert(validateRule("Bash(rm") !is null);
}

// rust: permissions.rs::read_rules_cover_grep_and_glob
unittest // read_rules_cover_grep_and_glob
{
    auto cwd = ("/work/project");
    auto p = policy([], ["Read(**/.env)", "Read(~/.ssh/**)"]);
    // A denied search root blocks the call outright…
    assert(p.checkIn("grep", parseJSON(`{"pattern": "x", "path": ".env"}`), cwd).isErr);
    assert(p.checkIn("glob", parseJSON(`{"pattern": "*", "path": "~/.ssh/id_ed25519"}`), cwd).isErr);
    // …but searching a tree that merely *contains* denied files is
    // allowed: the tools filter those files out per discovery.
    assert(p.checkIn("grep", parseJSON(`{"pattern": "x"}`), cwd).isOk);
    assert(p.checkIn("glob", parseJSON(`{"pattern": "*.rs", "path": "src"}`), cwd).isOk);
    assert(p.readDenied(("config/.env"), cwd));
    assert(!p.readDenied(("src/main.rs"), cwd));
    // A rule naming a directory withholds everything beneath it.
    p = policy([], ["Read(**/secrets)"]);
    assert(p.readDenied(("secrets/api.key"), cwd));
    assert(p.checkIn("grep", parseJSON(`{"pattern": "x", "path": "secrets/api.key"}`), cwd).isErr);
    // Bare tool-name rules deny the whole tool, Claude-style casing included.
    p = policy([], ["Grep"]);
    assert(p.checkIn("grep", parseJSON(`{"pattern": "x"}`), cwd).isErr);
    assert(p.checkIn("glob", parseJSON(`{"pattern": "*"}`), cwd).isOk);
}

// rust: permissions.rs::read_denied_is_false_without_read_deny_rules
unittest // read_denied_is_false_without_read_deny_rules
{
    // With no Read-deny path rule, every discovered entry short-circuits to
    // `false` without touching the filesystem (the hot path for the default
    // policy that both search tools run per entry). A non-Read path rule
    // must not pull the check back onto the filesystem-resolving path.
    auto cwd = ("/work/project");
    assert(!Policy.init.readDenied(("secrets/api.key"), cwd));
    auto p = policy([], ["Write(**/secrets)"]);
    assert(!p.readDenied(("secrets/api.key"), cwd));
}


unittest // builtin_rules_can_be_disabled
{
    Policy p;
    p.builtinRules = false;
    assert(check(p, "rm -rf /").isOk);
}

// rust: permissions.rs::sandbox_confines_file_tools
unittest // sandbox_confines_file_tools (+ round12 #1: a symlink escaping lexically-inside paths)
{
    import nano.sandbox : SandboxConfig, SandboxMode;
    import nano.paths : canonicalize;
    import std.file : getcwd;
    import std.process : thisProcessID;
    import std.format : format;
    // Outside the temp directories, which the sandbox always allows.
    if (imported!"nano.sandbox".skipUnderTempRoot("permissions_test sandbox test")) return;
    auto cwd = canonicalize(getcwd) ~ format("/.dub/perm-sbx-%s", thisProcessID);
    mkdirRecurse(cwd);
    scope (exit) rmrf(cwd);
    Policy p;
    p.sandbox.mode = SandboxMode.workspace;
    assert(p.checkIn("write_file", parseJSON(`{"path":"src/new.rs"}`), cwd).isOk);
    auto probe = joinPath(homeDir(), ".nano-coder-sandbox-probe");
    auto err = p.checkIn("write_file", JSONValue(["path": probe]), cwd);
    assert(err.canFind("outside the workspace sandbox"), err);
    assert(p.checkIn("read_file", JSONValue(["path": probe]), cwd).isOk);
    symlink("/", joinPath(cwd, "root-link"));
    err = p.checkIn("write_file", parseJSON(`{"path":"root-link/../etc/hosts"}`), cwd);
    assert(err.canFind("outside the workspace sandbox"), err);
    Policy ro;
    ro.sandbox.mode = SandboxMode.readOnly;
    assert(ro.checkIn("edit_file", parseJSON(`{"path":"src/new.rs"}`), cwd).isErr);
}

// issue #333: the file tools refuse what the sandbox won't let commands read
unittest
{
    import nano.sandbox : SandboxConfig, SandboxMode, ReadConfine;
    import nano.paths : canonicalize;
    import std.file : getcwd;
    import std.process : thisProcessID;
    import std.format : format;
    auto cwd = canonicalize(getcwd) ~ format("/.dub/perm-read-%s", thisProcessID);
    mkdirRecurse(cwd);
    scope (exit) rmrf(cwd);
    auto key = joinPath(homeDir(), ".ssh/id_ed25519");
    Policy off;
    assert(off.checkIn("read_file", JSONValue(["path": key]), cwd).isOk, "no sandbox: reads are not confined");
    Policy p;
    p.sandbox.mode = SandboxMode.workspace;
    foreach (tool; ["read_file", "grep", "glob"])
    {
        auto err = p.checkIn(tool, JSONValue(["path": "~/.ssh"]), cwd);
        assert(err.canFind("outside what the workspace sandbox may read"), tool ~ ": " ~ err);
    }
    assert(p.checkIn("read_file", JSONValue(["path": key]), cwd).isErr);
    assert(p.checkIn("read_file", JSONValue(["path": joinPath(homeDir(), ".config/gh/hosts.yml")]), cwd).isErr);
    assert(p.checkIn("read_file", parseJSON(`{"path":"src/a.d"}`), cwd).isOk);
    assert(p.checkIn("grep", parseJSON(`{"pattern":"x"}`), cwd).isOk);
    // A symlink in the workspace can't reach a denied directory.
    symlink(joinPath(homeDir(), ".aws"), joinPath(cwd, "aws-link"));
    assert(p.checkIn("read_file", parseJSON(`{"path":"aws-link/credentials"}`), cwd).isErr);
    // Search walks hide the denied paths through Read(...) rules.
    {
        ReadDenyScan scan;
        assert(p.readDenyScan(cwd, scan));
        assert(scan.forRoot(homeDir()).denied(joinPath(homeDir(), ".ssh/known_hosts")));
        assert(!scan.forRoot(cwd).denied(joinPath(cwd, "src/a.d")));
        assert(p.readDenySources(cwd).canFind(literalDenyMark ~ joinPath(homeDir(), ".ssh")));
    }
    // A cwd-relative deny_read follows the cwd of each search (ACP can change it).
    {
        Policy q = p;
        q.sandbox.denyRead = ["private"];
        auto other = joinPath(cwd, "src");
        ReadDenyScan scan;
        assert(q.readDenyScan(other, scan));
        assert(scan.forRoot(other).denied(joinPath(other, "private/x")));
        assert(q.readDenySources(other).canFind(literalDenyMark ~ joinPath(other, "private")));
    }
    Policy w;
    w.sandbox.mode = SandboxMode.workspace;
    w.sandbox.readConfine = ReadConfine.workspace;
    assert(w.checkIn("read_file", JSONValue(["path": joinPath(homeDir(), "Documents/notes.txt")]), cwd).isErr);
    assert(w.checkIn("read_file", parseJSON(`{"path":"src/a.d"}`), cwd).isOk);
}

// Issue #164 (loop permissions): ported from Rust PR #165.

// rust: permissions.rs::literal_loop_lists_are_unrolled_and_checked_as_standalone_commands
unittest // literal_loop_lists_are_unrolled_and_checked_as_standalone_commands
{
    Policy p; string err, reason, r;
    // Issue #164: a `for` loop over a literal word list is exactly the
    // commands it unrolls to, so it faces the same allow/ask/deny rules as
    // those commands written out by hand. Both real-world loops from the
    // issue are allowed where their unrolled commands are.
    allowed(
        "for q in \"agent memory mcp\" \"codebase knowledge graph\"; do gh search repos \"$q\" --sort stars --limit 8 --json fullName; done",
    );
    allowed(
        "B=https://example.test; for p in auto-resolutions transcripts sessions; do curl -sS --max-time 20 --netrc-file ~/.netrc-merlin -o /tmp/nw-$p.json \"$B/$p\"; done",
    );
    // Plain words, quoted strings and brace expansions all unroll.
    allowed("for f in a.txt b.txt; do wc -l \"$f\"; done");
    allowed("for n in {1..4}; do echo \"pass $n\"; done");
    allowed("for f in src/{main,lib}.rs; do wc -l \"$f\"; done");
    // A brace word that is not an expansion (`{x}`, `{}`) stays one literal
    // value, exactly as the shell passes it through.
    allowed("for f in '{a,b}'; do echo \"$f\"; done");

    // An unrolled loop whose expansion contains a denied command is denied.
    p = policy(["Bash(wc *)"], ["Bash(rm *)"]);
    err = check(p, "for f in a b; do rm -rf \"$f\"; done").unwrapErr;
    assert(err.canFind("denies"));
    // ...and one whose unrolled commands are all allow-ruled is approved.
    check(p, "for f in a b; do wc -l \"$f\"; done").unwrapOk;
    // Review of #617: an unrolled command keeping a run-time word still
    // faces the conservative deny check (`$TARGET` may be `secret.txt`).
    p = policy([], ["Bash(touch secret.txt)"]);
    assert(check(p, "TARGET=secret.txt; for x in a; do exec touch \"$TARGET\"; done").isErr);

    // A denied value must be caught even when the loop variable is used
    // mid-word (`/tmp/nw-$p.json`).
    p = policy([], ["Bash(rm *)"]);
    assert(check(p, "for f in a b; do rm \"$f\"; done").isErr);

    // Issue #617: a loop that cannot be unrolled (a non-literal list) runs
    // its commands with the loop variable an unknown value; they face the
    // same checks as top-level commands, so an ordinary edit is allowed.
    allowed("for f in $(git ls-files); do sed -i s/x/y/ \"$f\"; done");
    allowed("for f in $(ls src); do sed -i s/x/y/ \"$f\"; done");
    assert(allowsWith(Policy.init, "for f in $(ls src); do wc -l \"$f\"; done"));

    // An allow rule cannot prove it covers *every* value a glob/command-
    // substitution loop binds, so matching it doesn't skip the built-in
    // guards (round-3 review of #164): a destructive body stays blocked even
    // under a broad `Bash(rm *)`.
    p = policy(["Bash(rm *)"], []);
    assert(check(p, "for d in /*; do rm -rf \"$d\"; done").isErr);
    p = policy(["Bash(sed *)"], []);
    assert(allowsWith(p, "for f in $(ls src); do sed -i s/x/y/ \"$f\"; done"));

    // The unroll is capped (64 iterations): above it the loop is checked as
    // written, its variable an unknown value.
    import std.range : iota; import std.algorithm : map; import std.array : join;
    auto many = iota(1, 101).map!(n => format("f%s", n)).join(" ");
    allowed(format("for f in %s; do touch \"$f\"; done", many));
    allowed(format("for f in %s; do wc -l \"$f\"; done", many));
    assert(blocked(format("for f in %s; do rm -rf ~; done", many)).canFind("home directory"));

    // Hard blocks survive unrolling: a computed program, a dangerous
    // assignment, or (without the sandbox) a write redirect to a computed
    // target in the body stays blocked.
    assert(blocked("for c in id whoami; do $c; done").canFind("computed at run time"));
    allowed("for f in a.sh; do bash \"$f\"; done");
    assert(blocked("for f in a b; do PATH=/tmp/evil grep x \"$f\"; done").canFind("assigns `PATH`"));
    assert(blocked("for f in a b; do echo x > \"$f\"; done").canFind("write redirect"));
    // A body that rebinds the loop variable cannot be unrolled exactly; it
    // is checked as written.
    allowed("for f in a b; do f=/etc; touch \"$f\"; done");
    assert(blocked("for f in a b; do f=/etc; rm -rf \"$f\"; done").canFind("loop variable"));
    // A post-loop destructive use of the loop variable still fails closed
    // even though the loop itself unrolled away.
    err = blocked("for d in /etc; do :; done; rm -rf \"$d\"");
    assert(err.canFind("loop variable"));
}

// rust: permissions.rs::unrolled_loops_keep_assignments_sql_and_padded_ranges
unittest // unrolled_loops_keep_assignments_sql_and_padded_ranges
{
    Policy p; string err, reason, r;
    // Round-2 review of #164: the unroll must not lose information the
    // guards need.

    // #2 An assignment inside an unrolled body still reaches the guard's
    // dataflow, so a later destructive operand resolves it instead of
    // judging an empty operand.
    err = blocked("NANO_DELETE_TARGET=/etc; for f in a; do touch \"$f\"; done; rm -rf \"$NANO_DELETE_TARGET\"");
    assert(err.canFind("/etc") || err.canFind("outside the workspace"));
    // ...including an assignment made by the loop body itself, which the
    // guard treats as loop-bound (unknown) and fails closed.
    err = blocked("for f in a; do T=/etc; done; rm -rf \"$T\"");
    assert(err.canFind("loop variable"));

    // #3 The destructive-SQL guard scans the substituted commands, so a
    // loop cannot hide `DROP TABLE users` behind its variable.
    err = blocked("for op in DROP; do sqlite3 test.db \"$op TABLE users\"; done");
    assert(err.canFind("destructive database"));

    // #6 Bash preserves zero padding in numeric brace ranges, so the
    // checked values must be the padded ones the loop actually binds.
    p = policy([], ["Bash(touch item01)"]);
    err = check(p, "for n in item{01..03}; do touch \"$n\"; done").unwrapErr;
    assert(err.canFind("denies"));
    // ...and the padded form is what an allow rule sees too.
    p = policy(["Bash(touch item0*)"], []);
    check(p, "for n in item{01..03}; do touch \"$n\"; done").unwrapOk;
    // Signed endpoints keep their padding (`{-03..-01}` → `-03 -02 -01`).
    p = policy([], ["Bash(touch n-02)"]);
    assert(check(p, "for n in n{-03..-01}; do touch \"$n\"; done").isErr);
    // A stepped range binds only its stepped values.
    p = policy([], ["Bash(touch s2)"]);
    check(p, "for n in s{1..5..2}; do touch \"$n\"; done").unwrapOk;
    p = policy([], ["Bash(touch s5)"]);
    err = check(p, "for n in s{1..6..2}; do touch \"$n\"; done").unwrapErr;
    assert(err.canFind("denies"));
}

// rust: permissions.rs::unverifiable_loops_fail_closed_on_rules_bindings_and_builtins
unittest // unverifiable_loops_fail_closed_on_rules_bindings_and_builtins
{
    Policy p; string err, reason, r;
    // Round-2 review of #164: the Ask path must not weaken any hard block.

    // #4 A deny rule is matched conservatively, never against a finite
    // sample of probe values: a rule that could match for some binding
    // (`touch secret.txt` among `*`) denies the loop outright, and one
    // matching the static text denies too.
    p = policy(["Bash(touch *)"], ["Bash(touch secret.txt)"]);
    err = check(p, "for f in *; do touch \"$f\"; done").unwrapErr;
    assert(err.canFind("may deny"));
    // A deny rule matching the static text denies directly.
    p = policy([], ["Bash(touch $f)"]);
    err = check(p, "for f in *; do touch \"$f\"; done").unwrapErr;
    assert(err.canFind("denies"));
    // Runtime-dependent inner commands keep their loop context: a header
    // substitution's nested script, an unrolled body's nested script and a
    // `find -exec` inside a loop (issue #617).
    p = policy(["Bash(*)"], ["Bash(touch secret.txt)"]);
    foreach (c; ["for x in \"$(eval 'touch \"$TARGET\"')\"; do :; done",
            "for d in a; do eval 'touch \"$d\"'; done",
            "for f in *; do find . -maxdepth 0 -exec touch \"$f\" \\;; done"])
        assert(check(p, c).isErr, c);
    p = policy(["Bash(rm *)"], []);
    assert(check(p, "for d in /etc; do eval 'rm -rf \"$d\"'; done").isErr);
    // With no deny rule, the loop runs: its commands face the top-level
    // checks (issue #617).
    p = policy(["Bash(touch *)"], []);
    assert(allowsWith(p, "for f in *; do touch \"$f\"; done"));

    // #5 A nested loop header rebinds the name for the rest of the outer
    // iteration, so the outer loop cannot be unrolled with a stale value.
    allowed("for d in ./scratch; do for d in /etc; do :; done; touch \"$d\"; done");
    // ...and the guard sees the rebind in the not-unrollable form too.
    err = blocked("for d in ./scratch; do for d in /etc; do :; done; rm -rf \"$d\"; done");
    assert(err.canFind("loop variable") || err.canFind("not a known read-only command"));

    // #7 A declaration builtin's assignments are validated before an Ask:
    // `export PATH=...` in a loop body stays a hard block, as do an `env`
    // assignment and an interpreter wrapped in `env`.
    assert(blocked("for f in a; do export PATH=/tmp/evil; ls; done").canFind("assigns `PATH`"));
    assert(blocked("for f in a; do declare PATH=/tmp/evil; ls; done").canFind("assigns `PATH`"));
    assert(blocked("for f in a; do env PATH=/tmp/evil ls; done").canFind("assigns `PATH`"));
    // A shell script and a benign declaration or wrapper run like top-level
    // commands (issue #617).
    allowed("for f in a; do env bash -c 'echo $f'; done");
    allowed("for f in *; do export MARKER=1; touch \"$f\"; done");
    allowed("for f in *; do env MARKER=1 touch \"$f\"; done");
}

// rust: permissions.rs::readonly_loop_closes_review_round15_safety_gaps
unittest // readonly_loop_closes_review_round15_safety_gaps
{
    Policy p; string err, reason, r;
    // Round-3 Copilot review of #164 (10 threads).

    // #439 Guard dataflow is built from the original commands (loop headers
    // and assignments intact), so a loop that rebinds `d` to `/etc` after an
    // earlier `d=./scratch` is judged against `/etc`, not the stale literal.
    err = blocked("d=./scratch; for f in a; do touch \"$f\"; done; for d in /etc; do :; done; rm -rf \"$d\"");
    assert(err.canFind("loop variable") || err.canFind("outside the workspace") || err.canFind("/etc"));

    // #493 The destructive-SQL scan runs over the substituted commands even
    // when a sibling loop stays unverifiable, so a `DROP` in the unrolled
    // part is not hidden behind the other's Ask.
    err = blocked("for op in DROP; do sqlite3 test.db \"$op TABLE users\"; done; for f in *; do touch \"$f\"; done");
    assert(err.canFind("destructive database"));

    // #428 An allow rule matching the placeholder text (`$f`) does not prove
    // coverage over every runtime binding, so the built-in guards still run
    // (issue #617: an ordinary body then passes them).
    p = policy(["Bash(rm ??.txt)"], []);
    assert(check(p, "for f in /*; do rm -rf \"$f\"; done").isErr);
    p = policy(["Bash(touch ??.txt)"], []);
    assert(allowsWith(p, "for f in *; do touch \"$f.txt\"; done"));

    // #1384 Zero padding applies only when an endpoint has an explicit
    // leading zero; `{9..11}` binds `9 10 11`, not `09 10 11`.
    p = policy([], ["Bash(touch item9)"]);
    err = check(p, "for n in item{9..11}; do touch \"$n\"; done").unwrapErr;
    assert(err.canFind("denies"));
    // ...while a genuinely padded range keeps its padding.
    p = policy([], ["Bash(touch item09)"]);
    err = check(p, "for n in item{09..11}; do touch \"$n\"; done").unwrapErr;
    assert(err.canFind("denies"));

    // #1413 A stepped range stops before advancing past its endpoint:
    // `{1..6..2}` binds `1 3 5`, never `7`.
    p = policy([], ["Bash(touch s7)"]);
    check(p, "for n in s{1..6..2}; do touch \"$n\"; done").unwrapOk;
    // ...and still binds the in-range stepped values.
    p = policy([], ["Bash(touch s5)"]);
    err = check(p, "for n in s{1..6..2}; do touch \"$n\"; done").unwrapErr;
    assert(err.canFind("denies"));
    // A step larger than the remaining distance emits only the start
    // (`{1..5..10}` binds just `1`), and a descending letter range stops at
    // its endpoint without overshooting (`{z..a..3}` ends at `b`, not `a`).
    p = policy([], ["Bash(touch e5)"]);
    check(p, "for n in e{1..5..10}; do touch \"$n\"; done").unwrapOk;
    p = policy([], ["Bash(touch za)"]);
    check(p, "for n in z{z..a..3}; do touch \"$n\"; done").unwrapOk;
    p = policy([], ["Bash(touch zb)"]);
    err = check(p, "for n in z{z..a..3}; do touch \"$n\"; done").unwrapErr;
    assert(err.canFind("denies"));

    // #2537 An assignment-only command is not an executable for allow-rule
    // coverage: `D=/etc; rm -rf "$D"` must not fail the all-commands match
    // just because the `D=/etc` word is not `rm *`. With the assignment
    // excluded from coverage, the single `rm` executable matches the allow
    // rule and the call is approved (an allow rule intentionally overrides
    // the advisory built-in guard — the user accepted `rm`).
    p = policy(["Bash(rm *)"], []);
    assert(allowsWith(p, "D=/etc; rm -rf \"$D\""));
    // ...and without an allow rule the guard still resolves `D` and blocks
    // the out-of-workspace delete (the assignment is preserved for dataflow).
    err = blocked("D=/etc; rm -rf \"$D\"");
    assert(err.canFind("/etc") || err.canFind("outside the workspace") || err.canFind("top-level system"));

    // #1305 A dynamic word that mixes a real expansion with a *literal*
    // (quoted/escaped) `$f` cannot be substituted exactly — `Word::text` has
    // already dropped the quoting — so the loop declines to unroll and asks
    // rather than check the wrong text. `'$f'"$f"` flattens to `$f$f`; the
    // shell runs `$fsafe`, which a deny on `touch $fsafe` must still catch.
    p = policy([], ["Bash(touch $fsafe)"]);
    auto d = decideWith(p, "for f in safe; do touch '$f'\"$f\"; done");
    // Not unrolled to a wrong `touch safesafe`: either it asks (unverifiable)
    // or the deny rule on the real runtime text fires.
    d.match!(
        (PermAsk _) {},
        (PermDeny m) { assert(m.message.canFind("deny") || m.message.canFind("may deny"), m.message); },
        (PermAllow _) { assert(0, "'$f'\"$f\" was unrolled to a wrong literal and allowed"); },
    );
    // An unambiguous single-occurrence word still unrolls normally.
    p = policy(["Bash(touch safe)"], []);
    check(p, "for f in safe; do touch \"$f\"; done").unwrapOk;

    // #1715 `env -- MARKER=1 bash -c ...`: `--` ends option processing, not
    // the assignments, so the real program (`bash`) is classified and the
    // interpreter hard block fires rather than an allow after unrolling.
    allowed("for f in a; do env -- MARKER=1 bash -c 'echo hi'; done");
    // ...and a dangerous assignment after `--` is still validated.
    assert(blocked("for f in a; do env -- PATH=/tmp/evil ls; done").canFind("assigns `PATH`"));

    // #1744 A wrapper only selects how the effective command is found; the
    // unwrapped command is classified recursively, so a wrapped declaration
    // builtin's assignment is a hard block, as is a nested wrapper.
    assert(blocked("for f in a; do command export PATH=/tmp/evil; ls; done").canFind("assigns `PATH`"));
    assert(blocked("for f in a; do builtin export PATH=/tmp/evil; ls; done").canFind("assigns `PATH`"));
    assert(blocked("for f in a; do command builtin export PATH=/tmp/evil; ls; done").canFind("assigns `PATH`"));
    // A wrapped read-only command stays allowed (the recursion reaches it).
    allowed("for f in a b; do command echo \"$f\"; done");
}

/// #4463243139: a loop inside a nested script rebinds its variable for the
/// script's later commands, so the guard's loop-bound set must recurse into
/// `nested_scripts()` the way `collect_assignments()` does.
// rust: permissions.rs::nested_script_loop_binding_stays_loop_bound
unittest // nested_script_loop_binding_stays_loop_bound
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "bash -c 'd=./scratch; for d in /etc; do :; done; rm -rf \"$d\"'");
    assert(r.isErr);
}

/// #4463243166: the original-form precheck cannot see a dangerous assignment
/// name introduced by substitution, so the unrolled body is reclassified
/// under the loop rules and its hard blocks re-applied.
// rust: permissions.rs::substituted_declaration_assignment_hard_blocks
unittest // substituted_declaration_assignment_hard_blocks
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "for name in PATH; do export \"$name=/tmp/evil\"; ls; done");
    assert(r.isErr);
}

/// #4463243185: a dynamic word mixing a real expansion with a literal
/// (quoted/escaped) `$name` cannot be substituted exactly, so the unroll is
/// declined rather than checking a value the shell does not run.
// rust: permissions.rs::mixed_literal_and_expansion_declines_unroll
unittest // mixed_literal_and_expansion_declines_unroll
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "for f in safe; do touch '$f'\"$other\"; done");
    assert(r.isOk);
}

/// #4463243203: an unquoted substitution word-splits on the effective IFS, so
/// a rebound `IFS` must be read from the line's assignments before unrolling.
// rust: permissions.rs::ifs_rebinding_declines_splitting_unroll
unittest // ifs_rebinding_declines_splitting_unroll
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "IFS=x; for d in safex/; do rm -rf $d; done");
    assert(r.isErr);
}

/// #4463243227: a path-qualified `/usr/bin/env` (a permitted /bin|/usr/bin
/// utility) must face the same wrapper validation as bare `env`.
// rust: permissions.rs::path_qualified_env_is_validated
unittest // path_qualified_env_is_validated
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "for f in a; do /usr/bin/env PATH=/tmp/evil ls; done");
    assert(r.isErr);
    r = check(Policy.init, "for f in a; do /usr/bin/env bash -c 'echo hi'; done");
    assert(r.isOk);
    r = check(Policy.init, "for f in a; do /usr/bin/env -S'sh -c \"echo hi\"' echo; done");
    assert(r.isErr);
}

/// #4463243252: an unrecognized `env` option is rejected, not skipped, so an
/// attached/clustered split-string form cannot hide a command.
// rust: permissions.rs::env_attached_split_string_hard_blocks
unittest // env_attached_split_string_hard_blocks
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "for f in a; do env -S'sh -c \"rm -rf /etc\"' echo; done");
    assert(r.isErr);
}

/// #4463243272: the loop-body write collector recursively unwraps the
/// `builtin`/`command` wrappers the classifier accepts, so a wrapped
/// declaration or nested wrapper still records its rebind.
// rust: permissions.rs::wrapped_loop_body_writes_are_collected
unittest // wrapped_loop_body_writes_are_collected
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "for d in ./scratch; do command export d=/etc; rm -rf \"$d\"; done");
    assert(r.isErr);
    r = check(
        Policy.init,
        "for d in ./scratch; do command builtin printf -v d '%s' /etc; rm -rf \"$d\"; done",
    );
    assert(r.isErr);
}

/// #4463243291: a literal `for` loop is not unrolled while an enclosing loop
/// frame is active, so the outer loop's read-only classification is kept.
// rust: permissions.rs::enclosing_loop_frame_disables_unroll
unittest // enclosing_loop_frame_disables_unroll
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "while read f; do for x in a; do touch \"$f\"; done; done");
    assert(r.isOk);
}

/// #4463243305: a literal-list loop is unrolled even when its body already
/// classifies read-only, so an argument-specific deny rule sees the values.
// rust: permissions.rs::readonly_loop_unrolls_for_deny_scan
unittest // readonly_loop_unrolls_for_deny_scan
{
    Policy p; string err, reason, r;
    p = policy([], ["Bash(wc -l secret.txt)"]);
    r = check(p, "for f in secret.txt; do wc -l \"$f\"; done");
    assert(r.isErr);
}

/// #4463243334: a range at the i64 edge stops once its endpoint is emitted
/// and uses checked arithmetic, so it neither panics nor wraps.
// rust: permissions.rs::range_endpoint_uses_checked_arithmetic
unittest // range_endpoint_uses_checked_arithmetic
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "for i in {9223372036854775807..9223372036854775807}; do echo \"$i\"; done");
    assert(r.isOk);
    r = check(Policy.init, "for i in {9223372036854775800..9223372036854775807..3}; do echo \"$i\"; done");
    assert(r.isOk);
}

/// #4464911535: an unquoted glob operand is run-time-dependent (the lexer
/// sets `glob`, not `dynamic`), so it must count in both the conservative
/// deny check and the allow-coverage check — `for f in *; do touch *; done`
/// must not be auto-allowed by `touch ?` while a deny on `secret.txt` is
/// ignored.
// rust: permissions.rs::glob_operand_is_runtime_dependent
unittest // glob_operand_is_runtime_dependent
{
    Policy p; string err, reason, r;
    p = policy(["Bash(touch ?)"], ["Bash(touch secret.txt)"]);
    r = check(p, "for f in *; do touch *; done");
    assert(r.isErr);
}

/// #4464911578: Bash updates `_` to the last argument of each simple
/// command, so it is not a stable loop binding. Decline to unroll `_` — `:`
/// /etc` would rebind it before `rm -rf "$_"` runs.
// rust: permissions.rs::underscore_loop_variable_is_not_unrolled
unittest // underscore_loop_variable_is_not_unrolled
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "for _ in ./scratch; do : /etc; rm -rf \"$_\"; done");
    assert(r.isErr);
}

/// #4464911615: `mapfile`/`readarray` write an array (default `MAPFILE`), so
/// their destination must be recorded as a write — `mapfile -t d <<< /etc`
/// sets `d[0]` to `/etc`, and a later `rm -rf "$d"` deletes it.
// rust: permissions.rs::mapfile_destination_is_a_write
unittest // mapfile_destination_is_a_write
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "for d in ./scratch; do mapfile -t d <<< /etc; rm -rf \"$d\"; done");
    assert(r.isErr);
    r = check(Policy.init, "for d in ./scratch; do readarray d; rm -rf \"$d\"; done");
    assert(r.isErr);
}

/// #4464911655: a declaration builtin's options and computed destinations
/// are writes too — `declare -x d=/etc` rebinds `d`, and `declare "$d=/etc"`
/// hides the destination until substitution.
// rust: permissions.rs::declaration_option_and_computed_destination_are_writes
unittest // declaration_option_and_computed_destination_are_writes
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "for d in ./scratch; do declare -x d=/etc; rm -rf \"$d\"; done");
    assert(r.isErr);
    r = check(Policy.init, "for d in d; do declare \"$d=/etc\"; rm -rf \"$d\"; done");
    assert(r.isErr);
}

/// #4464911699: a preceding expansion does not prove a trailing `$f` is a
/// real expansion — `touch "$other/"'$f'` runs `touch ./$f` with a literal
/// `$f`. The lexer's per-segment quote record (`literal_dollars`) lets the
/// substitution keep the literal, and the mixed word is refused.
// rust: permissions.rs::preceding_expansion_does_not_prove_trailing_literal_real
unittest // preceding_expansion_does_not_prove_trailing_literal_real
{
    Policy p; string err, reason, r;
    p = policy([], ["Bash(touch *$f)"]);
    r = check(p, "other=.; for f in safe; do touch \"$other/\"'$f'; done");
    assert(r.isErr);
    // The mirror (a literal `$f` before a real expansion) is refused too.
    r = check(Policy.init, "other=.; for f in safe; do touch '$f/'\"$other\"; done");
    assert(r.isOk);
    // ...while a word whose expansions are all real still unrolls.
    r = check(Policy.init, "B=/tmp; for p in a; do echo \"$B/$p\"; done");
    assert(r.isOk);
}

/// #4464911749: a globbed program name (`s?`) has `glob` set but not
/// `dynamic`, so it passed the computed-command hard block while the shell
/// pathname-expands it (to a `sh` in the working directory). Reject it.
// rust: permissions.rs::globbed_program_name_is_rejected
unittest // globbed_program_name_is_rejected
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "for f in a; do s? -c 'rm -rf /etc'; done");
    assert(r.isErr);
    // The `[[` / `[` test keywords' brackets are shell syntax, not a glob.
    r = check(Policy.init, "for f in a b; do [[ \"$f\" == a ]] && echo \"$f\"; done");
    assert(r.isOk);
}

/// #4464062553: only a word in assignment position binds IFS; an ordinary
/// argument (`echo IFS=x`) must not be read as a persistent assignment, or
/// the split check uses a wrong IFS and misses a root operand.
// rust: permissions.rs::ifs_comes_only_from_assignment_position
unittest // ifs_comes_only_from_assignment_position
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "echo IFS=x; for d in 'safe /'; do rm -rf $d; done");
    assert(r.isErr);
    // ...while a genuine assignment still is honoured.
    r = check(Policy.init, "IFS=x; for d in safex/; do rm -rf $d; done");
    assert(r.isErr);
}

/// #4464062589: tilde expansion is unmarked, so a value like `~+` would be
/// checked as a literal child while the shell binds a directory. Decline to
/// unroll any tilde-prefixed value.
// rust: permissions.rs::tilde_values_are_not_unrolled
unittest // tilde_values_are_not_unrolled
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "for d in ~+; do rm -rf \"$d\"; done");
    assert(r.isErr);
    r = check(Policy.init, "for d in ~; do rm -rf \"$d\"; done");
    assert(r.isErr);
}

/// #4464062618: a body that writes IFS makes the pre-loop IFS snapshot stale
/// (`for d in safex/; do IFS=x; rm -rf $d; done` splits into `safe` and `/`).
// rust: permissions.rs::body_ifs_write_declines_unroll
unittest // body_ifs_write_declines_unroll
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "for d in safex/; do IFS=x; rm -rf $d; done");
    assert(r.isErr);
}

/// #4464062647: `unset` removes the loop binding, so a later `$d` expands to
/// nothing (`rm -rf "$d/etc"` becomes `rm -rf /etc`). Record `unset`
/// destinations as writes, including through wrappers.
// rust: permissions.rs::unset_loop_binding_is_a_write
unittest // unset_loop_binding_is_a_write
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "for d in ./scratch; do unset d; rm -rf \"$d/etc\"; done");
    assert(r.isErr);
    r = check(Policy.init, "for d in ./scratch; do command unset d; rm -rf \"$d/etc\"; done");
    assert(r.isErr);
    r = check(Policy.init, "for d in ./scratch; do env -u d true; rm -rf \"$d/etc\"; done");
    assert(r.isErr);
}

/// #4464062682: a nested loop keeps its own frame semantics; replaying the
/// body flat would drop it. Decline to unroll a body containing a loop.
// rust: permissions.rs::nested_loop_body_is_not_unrolled
unittest // nested_loop_body_is_not_unrolled
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "for x in a; do while read f; do touch \"$f\"; done; done");
    assert(r.isOk);
    r = check(Policy.init, "for x in a; do for y in b; do touch \"$y\"; done; done");
    assert(r.isOk);
}

/// #4464062721: a mixed quoted word (`'$f/'"$other"`) is ambiguous once
/// quoting is discarded — the checked operand is not the executed one.
/// Refuse it even when a separator makes the expansions non-adjacent.
// rust: permissions.rs::mixed_quoted_expansion_is_refused
unittest // mixed_quoted_expansion_is_refused
{
    Policy p; string err, reason, r;
    p = policy([], ["Bash(touch $f/*)"]);
    r = check(p, "other=secret; for f in safe; do touch '$f/'\"$other\"; done");
    assert(r.isErr);
    r = check(Policy.init, "other=secret; for f in safe; do touch '$f/'\"$other\"; done");
    assert(r.isOk);
    // A trailing loop variable after an independent expansion stays allowed.
    r = check(Policy.init, "B=/tmp; for p in a; do echo \"$B/$p\"; done");
    assert(r.isOk);
}

/// #4464062767: a brace left after substitution is expanded by the shell
/// into several operands (`rm -rf {$d,/etc}` runs on `/etc` too), which the
/// recomputed `dynamic` flag would miss. Decline the unroll.
// rust: permissions.rs::brace_after_substitution_declines_unroll
unittest // brace_after_substitution_declines_unroll
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "for d in ./scratch; do rm -rf {$d,/etc}; done");
    assert(r.isErr);
    r = check(Policy.init, "for d in ./scratch; do rm -rf \"{$d,/etc}\"; done");
    assert(r.isErr);
}

/// #4464062797: validate the original program's dynamic flag and permitted
/// parent directory *before* dispatching on its basename, so `/tmp/env` or
/// `/tmp/export` cannot hide behind a known basename.
// rust: permissions.rs::basename_dispatch_validates_original_program
unittest // basename_dispatch_validates_original_program
{
    Policy p; string err, reason, r;
    r = check(Policy.init, "for f in a; do /tmp/env echo \"$f\"; done");
    assert(r.isErr);
    r = check(Policy.init, "for f in a; do /tmp/export PATH=/tmp/evil; done");
    assert(r.isErr);
    // A computed program is rejected before basename dispatch too.
    r = check(Policy.init, "for f in a; do $CMD echo \"$f\"; done");
    assert(r.isErr);
}

/// #4464062829: a supported wrapper (`timeout`, `nice`, `sudo`, ...) must be
/// resolved through the loop's effective-command checks, so a wrapped shell
/// faces the interpreter hard block instead of an unverifiable verdict the
/// unroll discards.
// rust: permissions.rs::wrapped_shell_faces_interpreter_hard_block
unittest // wrapped_shell_faces_interpreter_hard_block
{
    Policy p; string err, reason, r;
    foreach (cmd; [
        "for f in a; do timeout 1 sh -c 'echo hi'; done",
        "for f in a; do nice sh -c 'echo hi'; done",
        "for f in a; do sudo sh -c 'echo hi'; done",
        "for f in a; do stdbuf -oL sh -c 'echo hi'; done",
    ])
    {
        // Issue #617: a literal script is inspected like a top-level one.
        r = check(Policy.init, cmd);
        assert(r.isOk, r);
    }
    assert(check(Policy.init, "for f in a; do timeout 1 sh -c 'rm -rf /'; done").isErr);
}

/// #4465689567: a command-prefix `IFS=x true` is temporary.
// rust: permissions.rs::prefix_ifs_assignment_declines_unroll
unittest // prefix_ifs_assignment_declines_unroll
{
    Policy p; string err, reason, r;
    denied("IFS=x true; for d in 'safe /etc'; do rm -rf $d; done");
}

/// #4465689646 / #4465689706: prior attributes (`-u`, `-n`) transform bindings.
// rust: permissions.rs::prior_declaration_attributes_decline_unroll
unittest // prior_declaration_attributes_decline_unroll
{
    Policy p; string err, reason, r;
    r = check(policy([], ["Bash(touch SECRET)"]), "declare -u f; for f in secret; do touch \"$f\"; done");
    assert(r.isErr);
    denied("declare -n d=target; for d in ./scratch; do target=/etc; rm -rf \"$d\"; done");
}

/// #4465689773: quote flattening must not hide the real `$d` boundary.
// rust: permissions.rs::quoted_expansion_boundary_is_preserved
unittest // quoted_expansion_boundary_is_preserved
{
    Policy p; string err, reason, r;
    denied("detc=./scratch; for d in /; do rm -rf \"$d\"etc; done");
}

/// #4465689853: `nohup` must be unwrapped like `expand()` does.
// rust: permissions.rs::nohup_wrapped_interpreter_is_blocked
unittest // nohup_wrapped_interpreter_is_blocked
{
    Policy p; string err, reason, r;
    allowed("for f in a; do nohup sh -c 'echo hi'; done");
    denied("for f in a; do nohup sh -c 'rm -rf ~'; done");
}

/// #4465689937 / #4465689990 / #4465690052 / #4465690118: implicit and
/// unmodeled variable writes.
// rust: permissions.rs::implicit_variable_writes_decline_unroll
unittest // implicit_variable_writes_decline_unroll
{
    Policy p; string err, reason, r;
    denied("for PWD in /tmp/scratch; do cd /etc; rm -rf \"$PWD\"; done");
    denied("for OPTARG in ./scratch; do getopts a: opt -a /etc; rm -rf \"$OPTARG\"; done");
    denied("for d in ./scratch; do mapfile -d : -t d <<< /etc:; rm -rf \"$d\"; done");
    denied("for d in d; do unset \"$d\"; rm -rf \"$d/etc\"; done");
}

/// #4465690184: escaped and ANSI-C dollars are literal too.
// rust: permissions.rs::escaped_dollar_is_literal
unittest // escaped_dollar_is_literal
{
    Policy p; string err, reason, r;
    p = policy([], ["Bash(touch *$f)"]);
    r = check(p, "other=.; for f in safe; do touch \"$other/\\$f\"; done");
    assert(r.isErr);
    import nano.shell : parse;
    import nano.result : unwrap;
    auto w = parse("echo \"\\$a\"$'\\x24b'$c").unwrap("valid")[0].words[1];
    assert(w.literalDollars == [0, 2], w.literalDollars.to!string);
}

// rust: permissions.rs::an_unverifiable_loop_runs_under_the_sandbox_and_blocks_without_it
unittest // never prompts: allowed under the OS sandbox, blocked without it (Rust #171)
{
    import nano.sandbox : SandboxMode;
    import std.algorithm.searching : startsWith;
    auto loopCmd = cmdArgs("for f in $(git ls-files); do sed -i s/x/y/ \"$f\"; done");
    Policy sandboxed;
    sandboxed.sandbox.mode = SandboxMode.workspace;
    assert(sandboxed.decideIn("bash", loopCmd, "/work/project").match!((PermAllow _) => true, _ => false));
    // Issue #617: its commands pass the top-level checks without the sandbox too.
    assert(Policy.init.decideIn("bash", loopCmd, "/work/project").match!((PermAllow _) => true, _ => false));
    // Hard blocks stand even under the sandbox.
    auto eval = cmdArgs("for f in a b; do eval \"$f\"; done");
    assert(sandboxed.decideIn("bash", eval, "/work/project").match!((PermDeny _) => true, _ => false));
}

// rust: permissions.rs::builtin_rules_can_be_disabled
// rust: permissions.rs::trailing_slash_follows_symlink_out_of_workspace
// rust: permissions.rs::wildcard_parent_follows_symlink_out_of_workspace
unittest
{
    import std.json : parseJSON, JSONValue;
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, symlink;
    import std.path : buildPath, expandTilde;
    import std.process : thisProcessID;
    import std.format : format;
    auto off = Policy.fromConfig(parseJSON(`{"builtin_rules": false}`));
    assert(off.check("bash", JSONValue(["command": "rm -rf /"])) is null);

    auto dir = buildPath(tempDir, format("nano-perm-link-%s", thisProcessID));
    mkdirRecurse(buildPath(dir, "real"));
    scope (exit) rmdirRecurse(dir);
    symlink(expandTilde("~"), buildPath(dir, "link"));
    Policy p;
    string run(string cmd) { return p.checkIn("bash", JSONValue(["command": cmd]), dir); }
    assert(run("rm -rf link/") !is null, "rm -rf link/ follows the symlink into $HOME");
    assert(run("rm -rf link") is null, "rm -rf link only deletes the link");
    assert(run("rm -rf link/*") !is null, "link/* expands through the symlink");
    assert(run("rm -rf real/*") is null, "a wildcard inside the workspace is fine");
}

// issue #412: a reconstructed scan compares normalized absolute paths, so a
// relative or unnormalized denied path still hides the entries under it.
unittest
{
    ReadDenyScan scan;
    assert(readDenyScanFrom("/w", [literalDenyMark ~ "cfg/./gh/", literalDenyMark ~ "/a/../b"], scan));
    assert(scan.denied("/w/cfg/gh/hosts.yml"));
    assert(scan.denied("cfg/gh"));
    assert(scan.denied("/b/x"));
    assert(!scan.denied("/w/cfg/other"));
}

// Issue #420: a loop may write through a redirect only to a literal absolute
// path that, symlinks followed, lands in the working directory or temp dir.
unittest
{
    allowed("for f in a b; do echo \"$f\" > /work/project/out.txt; done");
    allowed("for f in a b; do echo \"$f\" >> /work/project/sub/log; done");
    allowed("for f in a b; do echo \"$f\"; done > /work/project/out.txt");
    allowed(format("for f in a b; do echo \"$f\" >> %s; done", joinPath(tempDir, "nano-420-x")));
    allowed("while read l; do echo \"$l\" >> /work/project/out; done < in.txt");
    // Outside both roots, or climbing out with `..`.
    assert(blocked("for f in a b; do echo \"$f\" > /etc/passwd; done").canFind("outside the working directory"));
    assert(blocked("for f in a b; do echo x > /work/project/../x; done").canFind("resolves to /work/x"));
    assert(blocked("for f in a b; do echo x > /work/projectX/y; done").canFind("outside"));
    assert(blocked("for f in a b; do echo x > /work/project; done").canFind("outside"));
    // Anything that is not a literal absolute path fails closed.
    foreach (t; ["out.txt", "./out", "\"$f\"", "$PWD/x", "~/x", "/work/project/*.txt",
            "/work/project/{a,b}", "\"$(pwd)/x\"", "`pwd`/x", "/work/project/$f", "/work/project/\\$x"])
        assert(blocked("for f in a b; do echo x > " ~ t ~ "; done").canFind("write redirect"), t);
    // A preceding cd/pushd/popd or any subshell/substitution fails closed.
    foreach (pre; ["cd /etc; ", "pushd /etc; ", "popd; ", "(cd /etc); ", "x=$(pwd); "])
        assert(blocked(pre ~ "for f in a; do echo x > /work/project/o; done").canFind("cannot allow the loop's write"),
            pre);
    assert(blocked("for f in $(ls); do echo x > /work/project/o; done").canFind("subshell or substitution"));
    // Backtick substitution anywhere (even in an allowed `read` or `echo`) fails closed too.
    foreach (pre; ["read x <<< \"`ln -s /etc /work/project/link`\"; ", "echo `ln -s /etc l`; ", "x=`pwd`; "])
        assert(blocked(pre ~ "for f in a; do echo x > /work/project/link/o; done").canFind("subshell or substitution"),
            pre);
    // A command that can create or move a path (a symlink above all) on the
    // same line could change the target after the check: fails closed.
    foreach (pre; ["ln -s /outside /work/project/link; ", "/bin/ln -sf /x /work/project/link; ", "mv a b; ",
            "cp -s /x l; ", "mkdir d; ", "python3.12 -c x; ", "perl5.34 -e x; ", "gln -s /x l; ", "ditto a b; ",
            "awk 'BEGIN{system(\"ln -s /x /work/project/link\")}'; ", "awk x; ", "X=ln; $X -s /x link; ", "osascript x; ",
            "swift x; ", "php x; ", "dd if=a of=b; "])
        assert(blocked(pre ~ "for f in a; do echo x > /work/project/link/out; done").canFind("cannot allow the loop's write"),
            pre);
    assert(blocked("for f in a; do ln -s /outside /work/project/link; echo x > /work/project/link/out; done")
        .canFind("could change the path"));
    // A nested script's loop writes reach the same confinement (#617).
    assert(blocked("bash -c 'for f in a; do echo x > /work/project/o; done'").canFind("could change the path"));
    assert(blocked("bash -c 'for f in a; do echo x > /etc/o; done'") !is null);
    assert(blocked("bash -c 'for f in *.log; do grep x \"$f\" > \"$f.out\"; done'").canFind("without the sandbox"));
    assert(blocked("bash -c 'ln -s /etc /work/project/l; for f in a; do echo x > /work/project/l/o; done'") !is null);
    assert(blocked("bash -c 'cd /etc; for f in a; do echo x > /work/project/o; done'").canFind("cannot allow the loop's write"));
    // A deny rule still applies to the loop's commands.
    assert(check(policy([], ["Bash(echo:*)"]), "for f in a; do echo x > /work/project/o; done") !is null);
}

unittest // a loop's redirect target is confined after every symlink is followed (#420)
{
    auto root = joinPath(tempDir, format("nano-420-%s", thisProcessID));
    mkdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    symlink("/etc", joinPath(root, "etc"));
    symlink("/nano-420-none/x", joinPath(root, "dangling"));
    symlink("../../../../../../../../../../../../etc", joinPath(root, "up"));
    symlink(joinPath(root, "loop"), joinPath(root, "loop"));
    auto run = (string t) => Policy.init.checkIn("bash", cmdArgs("for f in a; do echo x > " ~ t ~ "; done"),
        "/work/project");
    assert(run(joinPath(root, "real.txt")) is null);
    assert(run(joinPath(root, "etc/passwd")).canFind("resolves to /"));
    assert(run(joinPath(root, "dangling")).canFind("resolves to /nano-420-none/x"));
    assert(run(joinPath(root, "up/hosts")).canFind("outside"));
    assert(run(joinPath(root, "etc/../x")).canFind("outside"));
    assert(run(joinPath(root, "loop/x")).canFind("symlinks loop"));
    // The working directory itself is canonicalised: a symlinked cwd confines
    // to where it really points, so its real path is inside and the link
    // path outside it is not a way in.
    assert(Policy.init.checkIn("bash", cmdArgs("for f in a; do echo x > /etc/x; done"), joinPath(root, "etc")) is null);
    assert(Policy.init.checkIn("bash", cmdArgs("for f in a; do echo x > /usr/x; done"), joinPath(root, "etc"))
        .canFind("outside"));
}

// Issue #426: every block names the offending fragment and gives the concrete
// rewrite for its rule, and keeps the "don't circumvent, ask the user" advice.
unittest
{
    // `$(cmd)` used as an argument: run it first, pass the literal value.
    auto sub = blocked(`bash -c "$(cat payload)"`);
    assert(sub.canFind("`$(cat payload)`") && sub.canFind("Run `cat payload` first in its own call, then pass the "
        ~ "literal value"), sub);
    // Several substitutions: don't name one that may not be the blocked one.
    auto two = blocked(`echo $(date); bash -c "$(cat payload)"`);
    assert(!two.canFind("Run `date`") && two.canFind("`$(...)`"), two);
    // An earlier identical plain command is not a substitution.
    auto plain = blocked(`cat payload; bash -c "$(cat payload)"`);
    assert(plain.canFind("Run `cat payload` first"), plain);
    // Another substitution anywhere (nested, or single-quoted for a nested
    // shell) could be the blocked one: name none rather than the wrong one.
    foreach (c; [`echo '$(x)'; bash -c "$(cat payload)"`, `echo $(bash -c "$(cat payload)")`,
        `echo $(date); bash -c 'bash -c "$(cat payload)"'`])
        assert(!blocked(c).canFind("Run `date`") && !blocked(c).canFind("Run `bash -c")
            && !blocked(c).canFind("Run `x`"), blocked(c));
    // A case-pattern `)` would truncate the recovered command: keep the placeholder.
    auto cased = blocked(`bash -c "$(case x in x) printf 'echo hi';; esac)"`);
    assert(!cased.canFind("Run `case x in x`"), cased);
    // A loop block whose reason (not hint) has the placeholder is named too.
    auto loop = blocked(`for f in a; do $(cat payload); done`);
    assert(!loop.canFind("$(...)"), loop);
    // A computed-script block from an expanded program keeps its own hint.
    auto expanded = blocked(`CMD=bash; $CMD -c "$(cat payload)"`);
    assert(expanded.canFind("Run `cat payload` first"), expanded);
    // A quoted `)` inside the substitution does not end it.
    auto quoted = blocked(`bash -c "$(printf 'echo )')"`);
    assert(quoted.canFind("Run `printf 'echo )'` first"), quoted);
    // A placeholder embedded in a larger script is named too.
    auto embedded = blocked(`bash -c "echo $(cat payload)"`);
    assert(embedded.canFind("Run `cat payload` first") && !embedded.canFind("$(...)"), embedded);
}

unittest
{
    // A loop write blocked by another command on the line (not its target)
    // gets the expand-the-loop hint, not the redirect-target one.
    auto m = Policy.init.checkIn("bash", cmdArgs("cd /etc; for f in a; do echo x > /work/project/o; done"),
        "/work/project");
    assert(m.canFind("changes directory") && m.canFind("chained with `;`")
        && !m.canFind("Redirect to an absolute literal path"), m);
}

unittest
{
    // `$VAR` in command position: use the literal path.
    auto prog = blocked(`"$CMD" -rf x`);
    assert(prog.canFind("`$CMD` runs a command computed at run time")
        && prog.canFind("Use the literal path of the program instead of `$CMD`"), prog);
}

unittest
{
    // A loop whose variable makes a destructive operand unknowable: write
    // explicit commands chained with `;`.
    auto loopVar = blocked(`for f in /*; do rm -rf "$f"; done`);
    assert(loopVar.canFind("`rm -r $f`") && loopVar.canFind("chained with `;` (the guard checks each one)"), loopVar);
    // A loop write to a computed target without the sandbox: redirect to a
    // literal path instead.
    auto hard = blocked(`for f in a b; do echo x > "$f"; done`);
    assert(hard.canFind("`$f`") && hard.canFind("Redirect to an absolute literal path"), hard);
}

unittest
{
    // A redirect to a computed or relative path: an absolute literal path.
    auto computed = blocked(`echo x > "$OUT"`);
    assert(computed.canFind("`$OUT`") && computed.canFind("Redirect to an absolute literal path under the workspace "
        ~ "or the temp dir") && computed.canFind("turn the OS write sandbox on"), computed);
    auto sub = blocked("echo x > `mktemp`");
    assert(sub.canFind("`$(mktemp)`") && sub.canFind("Redirect to an absolute literal path"), sub);
    auto relative = blocked(`cd "$D" && echo x > out`);
    assert(relative.canFind("`out`") && relative.canFind("Redirect to an absolute literal path"), relative);
}

unittest
{
    // The full message keeps the "do not circumvent, ask the user" advice after the hint.
    auto m = blockedMessage(blocked(`"$CMD" x`));
    assert(m.canFind("instead of `$CMD`. Do not try to get around this") && m.canFind("stop and tell the user"), m);
}

unittest // a loop's block reason names the real substitution
{
    auto r = blocked(`while read -r f; do echo x > "$(printf x)"; done`);
    assert(!r.canFind("$(...)"), r);
    assert(r.canFind("$(printf x)"), r);
}

// Issue #429: for shell forms the hint scanner can't map exactly, the block
// message names the right command or gives none, never a wrong one.
unittest // substitution_hints_on_hard_shell_forms
{
    // Concatenated quotes: the one real substitution is named.
    auto cat_ = blocked(`bash -c 'echo '"$(cat payload)"`);
    assert(cat_.canFind("Run `cat payload` first"), cat_);
    // Comments: the commented-out substitution never runs; don't name it.
    foreach (command; [`bash -c "$CMD" # $(cat payload)`, "bash -c \"$(cat payload)\" # $(id)"])
    {
        auto m = blocked(command);
        assert(!m.canFind("Run `id` first") && !m.canFind("Run `cat payload` first"), m);
    }
    // Parameter expansion: `id` only runs when x is unset; no rewrite names it.
    auto param = blocked(`bash -c "${x:-$(id)}"`);
    assert(!param.canFind("Run `id` first"), param);
    // Unparseable input falls back to the generic message.
    foreach (command; ["bash -c \"$(cat payload", "echo ${x:-$(id"])
    {
        auto m = blocked(command);
        assert(m.canFind("could not inspect") && m.canFind("Split it into simpler commands"), m);
    }
}

// Issue #605: a loop's write to a literal absolute path is judged on the path
// alone only when the line has no directory-changing construct; each bypass
// the PR 600 reviews named falls back to a prompt.
unittest
{
    allowed("for f in a; do echo x > /work/project/o; done");
    // A plain write with none of the constructs: judged on its path alone.
    assert(!asksWith(Policy.init, "echo x > /work/project/o"));
    assert(blocked("echo x > /dev/sda").canFind("device"));
    foreach (pre; ["cd -- /etc; ", "cd -; ", "cd; ", "HOME=/etc; ", "export HOME=/etc; ", "CDPATH=/etc; ",
            "export CDPATH=/etc; ", "OLDPWD=/etc; ", "PWD=/etc; ", "(true); ", "f() { true; }; ",
            "function f { true; }; ", "HOME[0]=/etc; ", "CDPATH[1]=/etc; ", "eval true; ", "source x; ", ". x; ",
            "printf -vHOME %s /etc; ", "printf -v CDPATH %s /etc; ", "read -aHOME <<< /etc; ",
            ": \"${CDPATH:=/etc}\"; ", ": \"${HOME:=/etc}\"; "])
    {
        auto c = pre ~ "for f in a; do echo x > /work/project/o; done";
        assert(asksWith(Policy.init, c), c ~ ": " ~ decideWith(Policy.init, c).to!string);
    }
    // A construct that sends the line to a prompt must not skip the hard
    // device-write denial on the loop's closing redirect.
    foreach (pre; ["HOME=/etc; ", "cd /tmp; ", "eval true; "])
    {
        auto c = pre ~ "while false; do echo x; done > /dev/sda";
        assert(blocked(c).canFind("device"), c);
    }
}

// Issue #617: loop bodies are checked like top-level commands, and redirect
// confinement is left to the OS write sandbox.
unittest // loop_bodies_like_top_level_and_redirects_left_to_the_sandbox
{
    import nano.sandbox : SandboxMode;
    Policy sandboxed;
    sandboxed.sandbox.mode = SandboxMode.workspace;
    string onSandbox(string c) { return sandboxed.checkIn("bash", cmdArgs(c), "/work/project"); }

    // A redirect to a variable passes only under the sandbox: without it,
    // `mktemp` and `$TMPDIR` targets are refused as before the PR.
    foreach (c; ["F=$(mktemp); cat > $F <<'EOF'\nbody\nEOF\ngh pr comment 1 --body-file $F; rm $F",
            "for f in a b; do echo \"$f\" >> \"${TMPDIR}/list\"; done",
            "D=$(mktemp -d); for f in a b; do echo \"$f\" >> \"$D\"; done", "F=`mktemp`; echo x > \"$F\""])
    {
        assert(blocked(c).canFind("turn the OS write sandbox on"), c ~ ": " ~ blocked(c));
        assert(onSandbox(c) is null, c);
    }
    // Commands from the session logs that now pass, with and without the sandbox.
    foreach (c; ["for d in a b; do git -C $d grep -n foo; done",
            "while read f; do python3 -c 'print(1)' \"$f\"; done < list"])
    {
        allowed(c);
        assert(onSandbox(c) is null, c);
    }
    // A loop write to a computed target passes under the sandbox only.
    auto logs = "for f in *.log; do grep x \"$f\" > \"$f.out\"; done";
    assert(onSandbox(logs) is null, onSandbox(logs));
    assert(blocked(logs).canFind("write redirect to `$f.out`"));
    // Bypasses found against the earlier temp-file trust stay blocked.
    assert(blocked("D=$(mktemp -d /dev/null/n.XXXXXX); echo x > \"$D/dev/sda\"").length);
    assert(blocked("D=$(mktemp -d); for f in a b; do echo \"$f\" >> \"$D/out\"; done").length);
    assert(blocked("Dsda=$(mktemp); D=/dev/; echo x > \"$D\"sda").length);
    assert(blocked("F=$(mktemp); \"read\" -r \"$(printf '\\106')\" <<< /dev/sda; echo x > \"$F\"").length);
    assert(blocked("F=$(mktemp); F=$OUT; echo x > $F").canFind("computed at run time"));
    assert(blocked("for f in a; do echo x > $TMPDIR/../etc/x; done").length);
    // Under the sandbox a top-level redirect isn't judged on its shape.
    assert(onSandbox("echo x > \"$OUT\"") is null);
    assert(onSandbox("cd \"$D\" && echo x > out") is null);

    // Variants that stay blocked, with and without the sandbox.
    foreach (c; ["for d in /*; do rm -rf \"$d\"; done", "for d in a; do rm -rf ~; done",
            "for d in a; do mkfs.ext4 /dev/sda1; done", "for d in a; do dd if=x of=/dev/sda; done",
            "for x in a; do eval \"$CMD\"; done", "for f in *; do echo x > /dev/sda; done",
            "while read f; do bash -c \"$CMD\"; done < list"])
    {
        assert(blocked(c).length, c);
        assert(onSandbox(c) !is null, c);
    }
    // A deny rule matches inside a loop body.
    auto p = policy([], ["Bash(git push *)"]);
    assert(check(p, "for d in a b; do git push origin \"$d\"; done").canFind("denies"));
    assert(check(p, "for d in *; do git push origin \"$d\"; done").canFind("deny"));
    // ...but one that can't match the loop command's static lead doesn't
    // block it, whatever the loop's values.
    assert(check(p, "for f in *.log; do cat \"$f\"; done") is null);
    assert(check(p, "for f in *; do git status \"$f\"; done") is null);
    foreach (c; ["for f in *; do git \"$f\"; done", "for f in *; do $f push; done"])
        assert(check(p, c) !is null, c);
    assert(check(policy([], ["Bash(*push*)"]), "for f in *; do cat \"$f\"; done") !is null);

    // A loop inside a nested script keeps its run-time marker: an allow
    // rule doesn't skip the destructive guards for it.
    auto rmOk = policy(["Bash(rm *)"], []);
    foreach (c; ["eval 'for d in /*; do rm -rf \"$d\"; done'", "bash -c 'for d in /*; do rm -rf \"$d\"; done'"])
        assert(check(rmOk, c) !is null, c);
    foreach (c; ["watch 'for d in /*; do rm -rf \"$d\"; done'", "env -S 'for d in /*; do rm -rf \"$d\"; done'"])
        assert(check(rmOk, c) !is null, c);
    // Loop builtins that assign variables fail closed on split values and `let`.
    foreach (c; ["for f in *; do getopts $f safe -p; ls; done", "while read -r n; do mapfile -n $n arr <<< x; done",
            "for f in a; do let PATH=0; ls; done", "while read -r expr; do let expr; ls; done",
            "for f in *; do declare -n ref=PATH; ref=/tmp/evil; ls; done",
            "for f in *; do typeset -rn ref=PATH; ref=/tmp/evil; ls; done",
            "for f in *; do local -n ref=PATH; ls; done"])
        assert(check(p, c) !is null, c);
    // A write inside a nested script still counts as loop-bound when the
    // nested script runs inside an outer loop.
    assert(check(rmOk, "d=./scratch; for x in a; do eval 'read d <<< /etc'; rm -rf \"$d\"; done") !is null);
    // Integer declarations evaluate their initializers arithmetically.
    foreach (c; ["for f in a; do declare -i n='PATH=0'; ls; done", "for f in a; do typeset -ri n='PATH=0'; ls; done",
            "for f in a; do local -i n='PATH=0'; ls; done", "for f in a; do declare +i n=1; ls; done"])
        assert(check(p, c) !is null, c);
    // Combined mapfile option clusters still find the destination array.
    foreach (c; ["d=./scratch; for f in a; do mapfile -tn 1 d <<< /etc; done; rm -rf \"$d\"",
            "d=./scratch; for f in a; do readarray -tn 1 d <<< /etc; done; rm -rf \"$d\""])
        assert(check(rmOk, c) !is null, c);
    // A while/until condition's nested script rebinds its writes.
    foreach (c; ["d=./scratch; while eval 'read d <<< /etc'; do break; done; rm -rf \"$d\"",
            "d=./scratch; until eval 'read d <<< /etc'; do break; done; rm -rf \"$d\""])
        assert(check(rmOk, c) !is null, c);
    // A nested loop's write redirects reach the sandbox-aware policy.
    auto nested = "bash -c 'for f in *.log; do grep x \"$f\" > \"$f.out\"; done'";
    assert(onSandbox(nested) is null, onSandbox(nested));
    assert(blocked(nested).canFind("without the sandbox"));
    // A file-writing option is judged like a top-level one.
    assert(onSandbox("for f in *.txt; do sort -o out -- \"$f\"; done") is null);

    // A temp-looking target still faces the device check when the line
    // rebinds `TMPDIR`, and a variable is trusted only when a leading
    // `mktemp` assignment surely sets it.
    foreach (c; ["TMPDIR=/dev; echo x > \"$TMPDIR/sda\"", "TMPDIR=/dev; dd if=x of=\"$TMPDIR/sda\""])
        assert(blocked(c).canFind("device"), c ~ ": " ~ blocked(c));
    assert(blocked("TMPDIR=/dev; for f in a; do echo x > \"$TMPDIR/sda\"; done").length);
    foreach (c; ["read TMPDIR; echo x > \"$TMPDIR/sda\"", "cat > \"$F\"; F=$(mktemp)",
            "F=$(mktemp); read -r \"F\" <<< /dev/sda; echo x > \"$F\"", "echo \"F=$(mktemp)\"; echo x > \"$F\"",
            "true || F=$(mktemp); echo x > $F"])
        assert(blocked(c).length, c);

    // Round-4 review: a nested script run from a loop body runs once per
    // iteration, so its commands keep the loop's run-time marker.
    foreach (c; ["for d in /*; do eval 'rm -rf \"$d\"'; done", "for d in /*; do bash -c 'rm -rf \"$d\"'; done",
            "for d in /*; do eval 'for e in a; do rm -rf \"$d\"; done'; done"])
        assert(check(rmOk, c) !is null, c);
    // A single-quoted `'$TMPDIR/...'` is a literal relative path, not the
    // temp dir.
    foreach (c; ["for f in a b; do echo x > '$TMPDIR/out'; done", "for f in a b; do echo x > \\$TMPDIR/out; done"])
        assert(blocked(c).length, c);
    // A wrapper or leading assignment doesn't hide the program from a deny
    // rule's prefix check.
    auto touchDeny = policy([], ["Bash(touch secret.txt)"]);
    foreach (c; ["for f in *; do command touch \"$f\"; done", "for f in *; do env touch \"$f\"; done",
            "for f in *; do timeout 5 touch \"$f\"; done", "for f in *; do X=1 touch \"$f\"; done",
            "for f in *; do nice -n 5 touch \"$f\"; done"])
        assert(check(touchDeny, c) !is null, c);
    assert(check(touchDeny, "for f in *; do command cat \"$f\"; done") is null);
    // Variables Bash rebinds itself, and a computed builtin destination,
    // drop the temp-file trust.
    foreach (c; ["REPLY=$(mktemp); read -r <<< /dev/sda; echo x > \"$REPLY\"",
            "_=$(mktemp); echo x > \"$_\"",
            "F=$(mktemp); read -r \"$(printf '\\106')\" <<< /dev/sda; echo x > \"$F\"",
            "F=$(mktemp); n=F; printf -v \"$n\" /dev/sda; echo x > \"$F\""])
        assert(blocked(c).length, c);

    // A loop command with run-time words may not run a program or assign a
    // variable whose name is computed at run time, whatever the wrapper.
    foreach (c; ["for f in *; do read -r \"$f\" < /dev/null; done", "for f in *; do printf -v \"$f\" x; done",
            "for f in *; do env \"$f\" x; done", "for f in *; do nice -n 5 \"$f\"; done",
            "for f in *; do unset \"$f\"; done", "for f in *; do declare \"$f=1\"; done"])
    {
        assert(blocked(c).length, c);
        assert(onSandbox(c) !is null, c);
    }
    allowed("for f in *; do printf '%s\\n' \"$f\"; done");
    allowed("for f in *; do env X=\"$f\" true; done");

    // Round-8 review: every wrapper layer's assignments are checked before
    // it is unwrapped, and builtin destinations are checked even when every
    // word is literal.
    foreach (c; ["for f in a; do exec env PATH=/tmp/evil ls; done", "for f in a; do xargs env PATH=/tmp/evil ls; done",
            "for f in a; do time env PATH=/tmp/evil ls; done", "for f in a; do getopts p PATH -p; ls; done",
            "for f in a; do mapfile PATH < /dev/null; ls; done", "for f in a; do readarray -t PATH < /dev/null; done",
            "for f in a; do mapfile -C cb arr < /dev/null; done"])
    {
        assert(blocked(c).length, c);
        assert(onSandbox(c) !is null, c);
    }
    // Data operands are not destinations or programs.
    foreach (c; ["for f in *.txt; do printf '%s\\n' -v \"$f\"; done", "for p in *; do read -p \"$p\" answer; done"])
        assert(onSandbox(c) is null, c ~ ": " ~ onSandbox(c));
    // `getopts` binds variables: refused in loops as a class (issue #617).
    assert(onSandbox("for f in a; do getopts ab opt \"$f\"; done") !is null);
}

// issue #617 (operator ruling): loops fail closed on the class of binding
// builtins, and a loop that runs one (or a nested script) makes every
// variable on the line unknown to the destructive guard.
unittest
{
    foreach (c; ["for f in a; do declare -x X=1; done", "for f in a; do export -n X; done",
            "for f in a; do local -r X=1; done", "for f in a; do let x=1; done", "for f in a; do unset x; done",
            "for f in a; do printf -v x y; done", "for f in a; do getopts a x; done", "for f in a; do eval \"$f\"; done",
            "for f in a; do mapfile \"$f\"; done", "for f in a; do mapfile -C cb x; done"])
        assert(blocked(c).length, c);
    allowed("for f in a; do mapfile -t lines < /dev/null; done");
    allowed("for f in a; do read -r line; done < /dev/null");
    foreach (c; ["d=./scratch; for f in a; do read x; done < /dev/null; rm -rf \"$d\"",
            "d=./scratch; for f in a; do mapfile x < /dev/null; done; rm -rf \"$d\"",
            "d=./scratch; for f in a; do bash -c true; done; rm -rf \"$d\"",
            "d=./scratch; while read x; do :; done < /dev/null; rm -rf \"$d\""])
        assert(blocked(c).length, c);
    // Without a binding builtin the tracked value is still trusted.
    allowed("d=./scratch; for f in a; do echo \"$f\"; done; rm -rf \"$d\"");
}

// Issue #666: valid commands from real sessions, trimmed, were blocked with
// "unterminated single quote": an unquoted here-document with (escaped)
// backticks had its prose parsed as shell words. Each must pass, and what
// surrounds the here-documents must still be checked.
unittest
{
    import nano.sandbox : SandboxMode;
    // The sessions ran sandboxed; without it `> $T/x` is refused as such.
    Policy sandboxed;
    sandboxed.sandbox.mode = SandboxMode.workspace;
    string onSandbox(string c) { return sandboxed.checkIn("bash", cmdArgs(c), "/work/project"); }

    immutable string[] commands = [
        // 1. Prose and JSON in `<<EOF`, Python in `<<'EOF'`, after a `;` line.
        q"SCRIPT
git push origin HEAD:feat/x 2>&1 | tail -2; SHA=$(git rev-parse HEAD); W=$(mktemp -d "$PWD/.git/nr.XXXX")
cat > $W/c.md <<EOF
Fixed in https://example.com/commit/$SHA. When a command's condition is not met, \`run_engine_commands\` stops.
- \`Respond { when: StateMachineCommand }\` is queued (step 2 cannot happen).
EOF
gh pr comment 1 --body-file $W/c.md
python3 - $W/b.md $SHA <<'EOF'
import sys
p,sha=sys.argv[1:];s=open(p).read()
s=s.replace("A later push","the vendored openraft's `check`",1)
open(p,'w').write(s)
EOF
gh pr view 1 --json body -q '[.isDraft,(.body|test("have \\*\\*not\\*\\* run"))]'
cat > "$AGENT_RESULT_FILE" <<EOF
{"summary":"Later appends queue behind the install's response: https://example.com/commit/$SHA."}
EOF
jq .status "$AGENT_RESULT_FILE"
SCRIPT",
        // 2. `set -e`, and an assignment before the here-document's command.
        q"SCRIPT
set -e
T=$(mktemp -d); R=o/r; C=https://example.com/pull/1#issuecomment-2
C=$C python3 - $T/b.md <<'EOF'
import sys,os,re
new=f"""- **Not enough:** `ca335fa0` fell behind: {os.environ['C']}."""
s,n=re.subn(r"- \*\*Not yet:\*\*[^\n]*",lambda m:new,s); assert n==1
EOF
cat > $T/ack.md <<'EOF'
The remaining cause isn't identified yet: `ATTACH`/`DETACH`.
EOF
cat > $T/fu.md <<EOF
\`ca335fa0\` fell behind. Full table: $C
1. Use the operator's pending run of \`cebf09e3\` (main just before it).
EOF
gh issue comment 4 --repo $R --body-file $T/fu.md
git status -s
SCRIPT",
        // 3. An odd number of apostrophes, then `$(cat ...)` in an argument.
        q"SCRIPT
set -e
S=$(git rev-parse HEAD)
R=o/r
cat > "$TMPDIR/b" <<EOF
Fixed in https://example.com/$R/commit/$S: \`recoverUnlinkedBatches\` sets it to the run's creation plus 10 minutes.
With the helper's 5-minute slack, only the interrupted run's process is read.
EOF
gh api repos/$R/pulls/1/comments/2/replies -f body="$(cat "$TMPDIR/b")" --jq .html_url; rm "$TMPDIR/b"
gh api graphql -f query='mutation{resolveReviewThread(input:{threadId:"T"}){thread{isResolved}}}'
node -e 'JSON.parse(fs.readFileSync(process.env.AGENT_RESULT_FILE))'
SCRIPT",
        // 4. An unquoted body with one apostrophe, after two quoted ones.
        q"SCRIPT
set -e
R=o/r
T=$(mktemp -d)
cat > $T/issue.md <<'EOF'
`ReadStore::export` holds the store's connection (`store.rs`).
EOF
URL=$(gh issue create --repo $R --title "limit (follow-up to 4)" --body-file $T/issue.md | tail -1); echo $URL
URL=$URL python3 - $T/body.md <<'EOF'
import sys,os
s=f"""Anything else goes to {os.environ['URL']}."""
EOF
cat > $T/ack.md <<EOF
- Filed as $URL. I made no code change, so the head stays \`3d7b14f9\`.
Still needed: Copilot's review of this head.
EOF
gh api "repos/$R/pulls/4/reviews?per_page=100" --jq '.[-1]|"\(.user.login) \(.commit_id[0:8])"'; git status -s
SCRIPT",
        // 5. `git commit -F - <<'E'`, and `<<E` at the end of an argument list.
        q"SCRIPT
set -e
git commit -qs -F - <<'E'
chore: reject evidence whose owner is unknown

A parallel task that forged this task's tag could lend it evidence (`<el>#<n>`).
E
R=o/r; SHA=$(git rev-parse HEAD)
gh api repos/$R/pulls/2/comments/3/replies -F body=@- --jq .html_url <<E
Confirmed and fixed in https://example.com/commit/$SHA.
- It could be this task's own newest run (\`n\` hides its tag, \`m\` returns \`n#1\`), with only \`n\`'s known.
- Tagged \`<el>#<n>\`, but the agent task's element is \`<el>_task\`.
E
gh api graphql -f query='{repository(owner:"o",name:"r"){id}}' --jq '[.nodes[]|select(.isResolved|not)]|length'
git status -sb | head -3
SCRIPT",
        // 6. Tables of escaped backticks in `<<E`.
        q"SCRIPT
C=https://example.com/commit
cat > "$TMPDIR/reply.md" <<E
Fixed in $C/f779f18f. \`Fenced\` now carries \`took_over\`.
| \`release\` (\`RolledBack\`) | keeps it; this directory can neither serve nor go live again |
| \`clear_payload\` (removes the directory's files) | runs only on an unfinished pull |
E
cat > "$TMPDIR/ack.md" <<E
This PR does not change \`server/tests/upgrade_e2e.rs\`.
E
rm -f /tmp/boot-1.log "$TMPDIR"/{reply,ack,body}.md
cat > "$AGENT_RESULT_FILE" <<'EOF'
{"summary":"The server's standby tests passed."}
EOF
python3 -m json.tool "$AGENT_RESULT_FILE" >/dev/null && echo ok
SCRIPT",
    ];
    foreach (command; commands)
    {
        assert(onSandbox(command) is null, command ~ ": " ~ onSandbox(command));
        assert(onSandbox(command ~ "rm -rf /").canFind("filesystem root"), command);
        assert(onSandbox("rm -rf / ; " ~ command).canFind("filesystem root"), command);
    }
    // The rest of the operator's own line, and a substitution among the prose.
    assert(blocked("cat <<EOF; rm -rf /\nit's \\`x\\`\nEOF").canFind("filesystem root"));
    assert(blocked("cat <<EOF\nit's \\`x\\`, isn't $(rm -rf /)\nEOF").canFind("filesystem root"));
    assert(blocked("cat <<-EOF\n\tit's `rm -rf /`\n\tEOF").canFind("filesystem root"));
    assert(blocked("cat <<EOF\n${x:-'$(rm -rf /)'}\nEOF").canFind("filesystem root"));
    assert(blocked("x=a; cat <<EOF\nit's ${x#\"'$(rm -rf /)'\"}\nEOF").canFind("filesystem root"));
    assert(blocked("echo ${x:-{}; rm -rf / }").canFind("filesystem root"));
    foreach (e; ["${x:-${y#'$(rm -rf /)'}}", "${x:-'{'}"])
    {
        allowed("unset x; y=abc; cat <<EOF\n" ~ e ~ "\nEOF");
        allowed("unset x; y=abc; printf '%s\\n' \"" ~ e ~ "\"");
    }
    assert(blocked("cat <<EOF\nit's $\\\n(rm -rf /)\nEOF").canFind("filesystem root"));
    assert(blocked("cat <<EOF\nx\nEO\\\nF\nrm -rf /\nEOF").canFind("filesystem root"));
    // Prose that only looks like a command is not one.
    allowed("cat <<EOF\nDon't run \\`rm -rf /\\` or\nrm -rf /\non $(hostname)\nEOF");
}

// Issue #666: a real quoting error names where the quote opens and how to fix it.
unittest
{
    foreach (command, where; ["echo ok\necho 'unterminated": "opened at line:col 2:6",
            "echo 'a'\"b": "double quote opened at line:col 1:9",
            "bash -c \"echo 'x\"": "in a nested shell script: unterminated single quote opened at line:col 1:6",
            "cat <<EOF\nit's\n$(echo 'x)\nEOF":
                "in a here-document body: unterminated single quote opened at line:col 2:8"])
    {
        auto m = blocked(command);
        assert(m.canFind(where) && m.canFind("Close or escape the quote") && !m.canFind("simpler commands"), m);
    }
}

// Issue #666: a variable the shell assigns while it expands a here-document
// body, or any other part of a command, has no known value afterwards.
unittest
{
    foreach (e; ["${d:=/}", "${d:=/}\n$(true)", "${x:-a}${d:=/}", "${x:-${d:=/}}", "${x:-\"${d:=/}\"}", "${!x:=/}",
            "${x:-$(echo '(')${d:=/}}", "${d[1]=/}", "$((${d:=/}))", "${x "])
    {
        blocked("d=; : <<EOF\nit's " ~ e ~ "\nEOF\nrm -rf \"$d\"");
        blocked("d=; while false; do :; done <<EOF\nit's " ~ e ~ "\nEOF\nrm -rf \"$d\"");
    }
    foreach (e; ["${d:=/}", "${x:-${d:=/}}", "${!x:=/}"])
        foreach (command; [": \"" ~ e ~ "\"", ": <<<\"" ~ e ~ "\"", "x=\"" ~ e ~ "\""])
            blocked("d=; " ~ command ~ "; rm -rf \"$d\"");
    // Other variables keep their value, and text that expands to nothing new
    // assigns none.
    allowed("d=build; : <<EOF\nit's ${e:=/}\nEOF\nrm -rf \"$d\"");
    allowed("d=build; : <<EOF\nit's \\${d:=/}\nEOF\nrm -rf \"$d\"");
    allowed("d=build; : <<'EOF'\nit's ${d:=/}\nEOF\nrm -rf \"$d\"");
    // Assignments and loops inside a body's substitutions count, those in its
    // text don't, unless a shell reads the body.
    foreach (script; ["d=/; rm -rf \"$d\"", "for d in /; do :; done; rm -rf \"$d\""])
    {
        blocked("cat <<EOF\nit's $(" ~ script ~ ")\nEOF");
        blocked("bash <<EOF\n$(" ~ script ~ ")\nEOF");
        blocked("bash <<'EOF'\n" ~ script ~ "\nEOF");
    }
    foreach (tag; ["EOF", "'EOF'"])
        foreach (reader; ["cat", "echo bash", "cat bash", "echo source /dev/stdin", "sudo -u bash cat", "bash x.sh", "bash -c :",
                "source x.sh", "command -v bash", "xargs bash -c :", "env A=bash cat", "timeout 5 echo sh"])
            blocked("d=/; " ~ reader ~ " <<" ~ tag ~ "\nd=x\nEOF\nrm -rf \"$d\"");
    // Whatever way a shell gets to read the body, its script is checked.
    foreach (reader; ["bash", "sudo -u me bash", "env -u X A=1 bash", "timeout -k 1 5 sh -e", "if ! nohup bash", "bash -s x",
            "bash -o pipefail -s", "bash /dev/stdin", "source /dev/stdin x", ". /dev/fd/0"])
        foreach (script; ["rm -rf /", "d=/; rm -rf \"$d\""])
        {
            blocked(reader ~ " <<'EOF'\n" ~ script ~ "\nEOF");
            blocked(reader ~ " <<<'" ~ script ~ "'");
        }
    // So is one in its arguments, and only then does it assign anything.
    foreach (shell; ["bash -o pipefail -c", "eval", "sudo -u me bash -c", "timeout 5 sh -ec", "env A=1 bash -c", "xargs bash -c",
            "find . -exec bash -c", "docker exec c bash -c", "X=sudo; $X bash -c", "if A=1 nohup sh -c"])
        blocked(shell ~ " 'd=/; rm -rf \"$d\"'");
    foreach (text; ["echo bash -c", "echo eval", "sudo -u bash echo -c", "A=/bin/bash echo -c", "command -v bash -c", "bash x.sh -c"])
        blocked("d=/; " ~ text ~ " 'd=x'; rm -rf \"$d\"");
    // Arithmetic in an expansion assigns too, whatever is nested in it.
    foreach (e; ["${s:d=0+${e:=0}:1}", "${s:0:d=1+${e:=0}}", "${a[d=0]:-${e:=0}}", "${x:-${s:d=0+${e:=0}:1}}"])
    {
        blocked("d=; s=abc; : \"" ~ e ~ "\"; rm -rf \"${d:+/}\"");
        blocked("d=; s=abc; : <<EOF\nit's " ~ e ~ "\nEOF\nrm -rf \"${d:+/}\"");
    }
}

// Issue #688: past the cap on known values no more are worked out, so a very
// long line is checked in time (the module's limit) and still refused. Other
// such lines are in `nano.guardvalues`.
unittest
{
    import std.array : replicate;
    auto line = "d=" ~ "z".replicate(25_000) ~ ";" ~ "d+=y;".replicate(5_000);
    assert(line.length >= 50_000);
    assert(blocked(line ~ "rm -rf \"$d\"").canFind("too many different values"));
}
