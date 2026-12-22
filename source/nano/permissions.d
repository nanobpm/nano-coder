/// Permission checks run before every tool call (config `[permissions]`).
/// Port of src/permissions.rs.
///
/// Order: user `deny` rules, then user `allow` rules, then the built-in
/// guards against destructive commands. Deny always wins; an allow rule
/// approves a shell command only when every command in it matches an allow
/// rule. Plan mode (an agent-level gate) blocks every mutating tool.
///
/// These checks catch mistakes, not adversaries: a model can still write a
/// script and run it. The Rust build also holds file writes to the OS
/// sandbox's writable roots; the D port has no sandbox yet (PORTING.md).
///
/// Shell commands are parsed by nano.shell, normalized by nano.cmdexpand
/// (wrappers stripped, nested scripts and loops inspected) and judged by
/// nano.guard. Errors keep the Rust wording.
module nano.permissions;

@safe:
import nano.safeio : jsonText, jsonPretty;

import std.json;
import std.format : format;
import std.regex : regex, matchFirst, Regex;
import std.string : strip, indexOf, indexOfAny, toLower;
import std.algorithm : canFind, any, all, startsWith, endsWith, filter;
import std.array : array, join, replace;
import std.algorithm : map;
import std.sumtype : SumType, match;
import nano.shell : parse, Simple, Word;
import nano.result : orThrow, toOption;
import nano.cmdexpand;
import nano.guard;
import nano.paths;
import nano.sandbox : SandboxConfig, modeName, withinDenied;

enum string blockAdvice = "Do not try to get around this with a different command or a script. "
    ~ "If the action is really needed, stop and tell the user what you want to run and why, so they can run it "
    ~ "themselves or add an allow rule.";


/// A malformed permission rule.
class RuleError : Exception
{
    this(string msg) pure nothrow { super(msg); }
}

enum Subject
{
    /// `Bash(...)`: matched against each command and the whole command line.
    command,
    /// `Read(...)` / `Edit(...)`: matched against the path argument.
    path,
    /// Any other tool name: matched against its JSON arguments.
    arguments,
    /// `WebFetch(domain:example.com)`: matched against the URL's host
    /// (`*.example.com` for its subdomains).
    domain,
}

struct Rule
{
    string source;
    string[] tools;
    Subject subject;
    /// null: every call to the tool.
    string patternSource;
    /// The host pattern of a `domain` rule.
    string domain;
    /// The glob of a command rule as written (`git push *`), null for none.
    string commandPattern;
    Regex!char pattern;

    bool appliesTo(string tool) pure const { return tools.canFind(tool); }

    bool matches(string text) const
    {
        if (subject == Subject.domain)
        {
            import nano.tools.webtext : hostMatches;
            return hostMatches(domain, text);
        }
        if (patternSource is null) return true;
        // A `const` Regex can't be matched with, and copying one out of
        // `const` needs a cast; reuse a per-thread compiled copy instead.
        static Regex!char[string] compiled;
        auto re = patternSource in compiled;
        if (re is null) { compiled[patternSource] = regex(patternSource, "s"); re = patternSource in compiled; }
        return !matchFirst(text, *re).empty;
    }

    /// Whether this rule may match some command whose text starts with
    /// `prefix` and continues with run-time values (a loop command,
    /// issue #617). A command rule matches from the start of the text, so
    /// it can only when its literal lead (up to the first wildcard) and
    /// `prefix` agree where both are defined. Errs towards true.
    bool mayMatchPrefix(string prefix) const
    {
        if (subject != Subject.command || commandPattern is null) return true;
        auto body = commandPattern.endsWith(":*") ? commandPattern[0 .. $ - 2] : commandPattern;
        auto wild = body.indexOfAny("*?");
        auto lead = wild < 0 ? body : body[0 .. wild];
        return lead.startsWith(prefix) || prefix.startsWith(lead);
    }
}

private string quoted(string s) pure { return debugQuote(s); }

/// Parse a rule like `Bash(git push *)`, `Read(**/.env)` or `write_file`.
Rule parseRule(string src)
{
    auto source = src.strip;
    string name, pattern;
    bool hasPattern = false;
    auto open = source.indexOf('(');
    if (open >= 0)
    {
        if (!source.endsWith(")"))
            throw new RuleError(format("permission rule %s is missing its closing )", quoted(source)));
        name = source[0 .. open];
        pattern = source[open + 1 .. $ - 1];
        hasPattern = true;
    }
    else name = source;
    name = name.strip;
    if (!name.length) throw new RuleError(format("permission rule %s has no tool name", quoted(source)));
    Rule r;
    r.source = source;
    switch (name.toLower)
    {
    case "bash", "shell": r.tools = ["bash", "process"]; r.subject = Subject.command; break;
    case "read", "read_file": r.tools = ["read_file", "grep", "glob"]; r.subject = Subject.path; break;
    case "grep": r.tools = ["grep"]; r.subject = Subject.arguments; break;
    case "glob": r.tools = ["glob"]; r.subject = Subject.arguments; break;
    case "edit", "write", "edit_file", "write_file": r.tools = ["write_file", "edit_file"]; r.subject = Subject.path; break;
    case "webfetch", "web_fetch": r.tools = ["web_fetch"]; r.subject = Subject.arguments; break;
    case "websearch", "web_search": r.tools = ["web_search"]; r.subject = Subject.arguments; break;
    default: r.tools = [name]; r.subject = Subject.arguments;
    }
    auto p = pattern.strip;
    if (r.tools == ["web_fetch"] && p.startsWith("domain:"))
    {
        r.subject = Subject.domain;
        r.domain = p["domain:".length .. $].strip;
        if (!r.domain.length) throw new RuleError(format("permission rule %s has an empty domain", quoted(source)));
        return r;
    }
    if (hasPattern && p.length && p != "*" && p != "**")
    {
        r.patternSource = r.subject == Subject.path ? pathGlob(p) : commandGlob(p);
        if (r.subject == Subject.command) r.commandPattern = p;
        try r.pattern = regex(r.patternSource, "s");
        catch (Exception e) throw new RuleError(format("bad pattern %s: %s", quoted(p), e.msg));
    }
    return r;
}

private string escapeChar(dchar c) pure
{
    import std.conv : to;
    if (`\.+*?()|[]{}^$`.canFind(c)) return "\\" ~ c.to!string;
    return c.to!string;
}

/// `*` matches anything (including spaces and `/`); a trailing `:*` matches
/// the prefix alone or followed by arguments (`npm run test:*`).
string commandGlob(string pattern) pure
{
    bool prefix = pattern.endsWith(":*");
    auto body = prefix ? pattern[0 .. $ - 2] : pattern;
    string re = "^";
    foreach (dchar c; body)
        re ~= c == '*' ? ".*" : c == '?' ? "." : escapeChar(c);
    if (prefix) re ~= "(?: .*)?";
    return re ~ "$";
}

/// `**` crosses directories, `*` and `?` do not. `~/` is the home directory.
string pathGlob(string pattern)
{
    import std.conv : to;
    auto home = homeDir();
    if (pattern.startsWith("~/") && home !is null) pattern = home ~ "/" ~ pattern[2 .. $];
    auto chars = pattern.to!(dchar[]);
    string re = "^";
    size_t i = 0;
    while (i < chars.length)
    {
        if (chars[i] == '*' && i + 1 < chars.length && chars[i + 1] == '*')
        {
            if (i + 2 < chars.length && chars[i + 2] == '/') { re ~= "(?:.*/)?"; i += 3; }
            else { re ~= ".*"; i += 2; }
            continue;
        }
        re ~= chars[i] == '*' ? "[^/]*" : chars[i] == '?' ? "[^/]" : escapeChar(chars[i]);
        ++i;
    }
    return re ~ "$";
}

private bool pathRuleMatches(const Rule rule, string absolute, string cwd)
{
    if (rule.patternSource is null) return true;
    if (rule.matches(absolute)) return true;
    if (startsWithPath(absolute, cwd))
    {
        auto rel = fromComponents(components(absolute)[components(cwd).length .. $]);
        return rule.matches(rel);
    }
    return false;
}

/// Whether a permission-style rule string matches a tool call (hook `if`
/// filters). False when the rule fails to parse or does not apply.
bool ruleMatches(string ruleSrc, string tool, JSONValue args)
{
    Rule rule;
    try rule = parseRule(ruleSrc);
    catch (RuleError) return false;
    if (!rule.appliesTo(tool)) return false;
    auto cwd = currentDir();
    final switch (rule.subject)
    {
    case Subject.command:
        auto c = stringArg(args, "command");
        if (c is null) return false;
        if (rule.matches(c.strip)) return true;
        // Unparsable: only the whole-command match above applies (as in Rust).
        foreach (parsed; parse(c).toOption)
        {
            try
            {
                foreach (cmd; expandAll(parsed))
                    if (rule.matches(commandText(cmd))) return true;
            }
            catch (Exception) {} // unexpandable: likewise only the whole-command match applies
        }
        return false;
    case Subject.path:
        auto path = stringArg(args, "path");
        if (path is null)
        {
            if (tool == "grep" || tool == "glob") path = ".";
            else return false;
        }
        auto joined = joinPath(cwd, expandTilde(path));
        return pathRuleMatches(rule, normalize(joined), cwd) || pathRuleMatches(rule, resolveSymlinks(joined), cwd);
    case Subject.arguments:
        return rule.matches(args.jsonText);
    case Subject.domain:
        return rule.matches(urlHost(args));
    }
}

/// The host of a web_fetch call's `url`, or null when it has none.
private string urlHost(JSONValue args)
{
    import nano.tools.webtext : parseUrl;
    import nano.result : match;
    auto url = stringArg(args, "url");
    if (url is null) return null;
    return parseUrl(url).match!(u => u.host, e => string.init);
}

/// The parse error of a malformed rule, or null.
string validateRule(string ruleSrc)
{
    try parseRule(ruleSrc);
    catch (RuleError e) return e.msg;
    return null;
}

private string stringArg(JSONValue args, string key) pure
{
    if (args.type != JSONType.object) return null;
    auto v = key in args;
    return v !is null && v.type == JSONType.string ? v.str : null;
}

private string currentDir() nothrow
{
    import std.file : getcwd;
    try return getcwd();
    catch (Exception) return "/"; // a deleted cwd: resolve relative paths from /, which no allow rule covers
}

/// Checks tool calls against rules and the built-in guards.
struct Policy
{
    Rule[] allow;
    Rule[] deny;
    bool builtinRules = true;
    string[] protectedBranches = ["main", "master", "trunk", "develop"];
    /// File-tool writes stay inside the sandbox's writable roots.
    SandboxConfig sandbox;

    /// Build from the `[permissions]` table; throws RuleError on a bad rule.
    static Policy fromConfig(JSONValue section)
    {
        Policy p;
        if (section.type != JSONType.object) return p;
        if (auto v = "allow" in section) foreach (r; v.arrayNoRef) p.allow ~= parseRule(r.str);
        if (auto v = "deny" in section) foreach (r; v.arrayNoRef) p.deny ~= parseRule(r.str);
        if (auto v = "builtin_rules" in section) p.builtinRules = v.boolean;
        if (auto v = "protected_branches" in section)
        {
            p.protectedBranches = null;
            foreach (b; v.arrayNoRef) p.protectedBranches ~= b.str;
        }
        return p;
    }

    /// Allow or deny. A call the static checks cannot verify (a shell loop
    /// whose commands are not provably safe) never prompts: with the OS
    /// sandbox active it is allowed (the sandbox confines what it can write),
    /// and without one it is blocked with the usual guidance (Rust #171).
    /// Hard blocks are denied either way. `PermDeny` carries the full message
    /// for the model.
    PermissionDecision decide(string tool, JSONValue args) { return decideIn(tool, args, currentDir()); }

    /// ditto, at `cwd`.
    PermissionDecision decideIn(string tool, JSONValue args, string cwd)
    {
        return verdictIn(tool, args, cwd).match!(
            (PermAllow a) => PermissionDecision(a),
            (PermAsk a) => sandbox.active ? PermissionDecision(PermAllow()) : PermissionDecision(PermDeny(blockedMessage(a.reason))),
            (PermDeny d) => PermissionDecision(d),
        );
    }

    /// The checks' own verdict, before `decide` resolves an unverifiable call
    /// (`PermAsk`) by whether the OS sandbox is active.
    PermissionVerdict verdictIn(string tool, JSONValue args, string cwd)
    {
        string ask;
        auto reason = reasonIn(tool, args, cwd, ask);
        if (reason !is null) return PermissionVerdict(PermDeny(blockedMessage(reason)));
        if (ask !is null) return PermissionVerdict(PermAsk(ask));
        return PermissionVerdict(PermAllow());
    }

    /// Null when the call may run, else the message the model sees.
    string check(string tool, JSONValue args)
    {
        return decide(tool, args).match!(
            (PermAllow _) => string.init,
            (PermDeny d) => d.message,
        );
    }

    /// The bare reason a call is blocked (no advice), or null. An unverifiable
    /// call runs under the sandbox and is blocked with the full guidance
    /// message without it.
    string checkIn(string tool, JSONValue args, string cwd)
    {
        string ask;
        auto reason = reasonIn(tool, args, cwd, ask);
        if (reason !is null) return reason;
        return ask is null || sandbox.active ? null : blockedMessage(ask);
    }

    /// The bare deny reason, or null; `ask` is set when a bash command can't
    /// be verified.
    private string reasonIn(string tool, JSONValue args, string cwd, out string ask)
    {
        try
        {
            switch (tool)
            {
            case "bash":
                auto c = stringArg(args, "command");
                if (c !is null) ask = checkCommand(c, cwd);
                return null;
            case "process":
                // A tool-level or argument rule (`deny = ["process"]`) applies
                // to every action first.
                {
                    auto text = args.jsonText;
                    foreach (rule; deny)
                        if (rule.subject == Subject.arguments && rule.appliesTo(tool) && rule.matches(text))
                            return format("rule `%s` denies %s", rule.source, tool);
                }
                // A start runs a shell command: the same checks (and Bash
                // rules) as bash, judged in the directory it will run in.
                if (stringArg(args, "action") == "start")
                    if (auto c = stringArg(args, "command"))
                    {
                        auto runCwd = cwd;
                        if (auto d = stringArg(args, "cwd"))
                            if (d.length) runCwd = normalize(joinPath(cwd, expandTilde(d)));
                        // The session workspace stays the protected one; only
                        // relative paths resolve against the run directory.
                        ask = checkCommand(c, cwd, runCwd);
                    }
                return null;
            case "read_file", "write_file", "edit_file":
                auto path = stringArg(args, "path");
                if (path is null) return null;
                auto joined = joinPath(cwd, expandTilde(path));
                // Every file tool reads what it touches (edits show a diff).
                if (auto why = sandbox.readRefusal(joined, cwd)) return why;
                auto absolute = normalize(joined);
                auto resolved = resolveSymlinks(joined);
                foreach (rule; deny)
                    if (rule.appliesTo(tool)
                        && (pathRuleMatches(rule, absolute, cwd) || pathRuleMatches(rule, resolved, cwd)))
                        return format("rule `%s` denies %s on %s", rule.source, tool, absolute);
                // Check the symlink-resolved target too: `link/../etc/hosts`
                // (link -> /) is lexically inside but writes /etc/hosts.
                if (tool != "read_file" && sandbox.active)
                    foreach (p; [absolute, resolved])
                        if (!sandbox.allowsWrite(p, cwd))
                            return format("%s is outside the %s sandbox's writable directories", p, sandbox.mode.modeName);
                return null;
            case "apply_patch":
                // Every path the patch touches (both ends of a move) passes
                // the same checks as a direct edit of it. A patch that doesn't
                // parse touches nothing; the tool reports the parse error.
                // A tool-level rule (`deny = ["apply_patch"]`) applies first.
                foreach (rule; deny)
                    if (rule.appliesTo(tool) && rule.matches(args.jsonText))
                        return format("rule `%s` denies %s", rule.source, tool);
                auto patch = stringArg(args, "patch");
                if (patch is null) return null;
                import nano.tools : ToolError;
                import nano.tools.files : parsePatch, PatchKind, FilePatch;
                FilePatch[] files;
                try files = parsePatch(patch);
                catch (ToolError) return null; // unparseable: the tool rejects it before touching any path
                foreach (fp; files)
                {
                    // Delete/Update read the existing file (its text lands in
                    // the diff, even on a dry run), so it must be readable too.
                    if (fp.kind != PatchKind.add)
                        if (auto r = reasonIn("read_file", JSONValue(["path": fp.path]), cwd, ask))
                            return r.replace("denies read_file on", "denies apply_patch on");
                    foreach (p; fp.moveTo is null ? [fp.path] : [fp.path, fp.moveTo])
                        if (auto r = reasonIn("edit_file", JSONValue(["path": p]), cwd, ask))
                            return r.replace("denies edit_file on", "denies apply_patch on");
                }
                return null;
            case "web_fetch":
                // Domain rules judge the URL's host; any other rule its arguments.
                auto host = urlHost(args);
                auto text = args.jsonText;
                foreach (rule; deny)
                    if (rule.appliesTo(tool) && (rule.subject == Subject.domain ? host !is null && rule.matches(host)
                            : rule.matches(text)))
                        return format("rule `%s` denies %s of %s", rule.source, tool, stringArg(args, "url"));
                return null;
            case "grep", "glob":
                auto root = stringArg(args, "path");
                if (root is null) root = ".";
                if (auto why = sandbox.readRefusal(joinPath(cwd, expandTilde(root)), cwd)) return why;
                if (auto rule = readDenyRule(expandTilde(root), cwd))
                    return format("rule `%s` denies %s on %s", rule, tool, root);
                auto text = args.jsonText;
                foreach (rule; deny)
                    if (rule.subject == Subject.arguments && rule.appliesTo(tool) && rule.matches(text))
                        return format("rule `%s` denies %s", rule.source, tool);
                return null;
            default:
                auto text = args.jsonText;
                foreach (rule; deny)
                    if (rule.appliesTo(tool) && rule.matches(text))
                        return format("rule `%s` denies %s", rule.source, tool);
                return null;
            }
        }
        catch (Blocked b) return b.msg;
    }

    /// Whether an allow rule approves this call outright (`web_fetch`,
    /// `WebFetch(domain:...)`), so it needn't ask. Deny rules are checked
    /// separately (`decide`) and win.
    bool allows(string tool, JSONValue args)
    {
        auto host = urlHost(args);
        auto text = args.jsonText;
        foreach (rule; allow)
            if (rule.appliesTo(tool) && (rule.subject == Subject.domain ? host !is null && rule.matches(host)
                    : rule.matches(text)))
                return true;
        return false;
    }

    /// Whether a `Read(...)` deny rule covers `path` or any ancestor of it.
    /// The search tools call this for every discovered file.
    bool readDenied(string path, string cwd) { return readDenyRule(path, cwd) !is null; }

    /// The Read-deny rules and resolved working directory, computed once for
    /// a search walk so each entry is judged lexically, with no per-entry
    /// symlink resolution (Rust `read_deny_scan`, #160). False when no
    /// Read-deny rule exists: nothing is hidden and no work is needed.
    bool readDenyScan(string cwd, out ReadDenyScan scan) const
    {
        foreach (ref r; deny)
            if (r.subject == Subject.path && r.appliesTo("read_file")) scan.rules ~= r;
        // The sandbox's denied paths for *this* cwd (#333): generated per
        // search, so a cwd change (ACP) can't leave them aimed at the old one.
        // Compared as normalized absolute paths (#412), like the walked entries.
        foreach (d; sandbox.readDeniedPaths(cwd)) scan.literal ~= normalize(joinPath(cwd, d));
        if (!scan.rules.length && !scan.literal.length) return false;
        scan.cwdNormalized = scan.rootNormalized = normalize(cwd);
        scan.cwdResolved = scan.rootResolved = resolveSymlinks(cwd);
        return true;
    }

    /// The sources of the rules `readDenyScan` uses, so another thread can
    /// rebuild the scan with `readDenyScanFrom` (a `Policy` isn't sendable),
    /// including the sandbox's denied paths for `cwd`. A denied path is
    /// carried literally, prefixed with `literalDenyMark` (a NUL, which no
    /// path or rule contains), so it is never re-parsed as rule text.
    immutable(string)[] readDenySources(string cwd) const
    {
        immutable(string)[] r;
        foreach (ref r_; deny)
            if (r_.subject == Subject.path && r_.appliesTo("read_file")) r ~= r_.source;
        foreach (d; sandbox.readDeniedPaths(cwd)) r ~= literalDenyMark ~ d;
        return r;
    }

    /// The source of the `Read(...)` deny rule covering `path`, or null.
    private string readDenyRule(string path, string cwd)
    {
        bool any_ = false;
        foreach (ref r; deny)
            if (r.subject == Subject.path && r.appliesTo("read_file")) { any_ = true; break; }
        if (!any_) return null;
        auto joined = joinPath(cwd, path);
        auto absolute = normalize(joined);
        auto resolved = resolveSymlinks(joined);
        foreach (ref r; deny)
        {
            if (!(r.subject == Subject.path && r.appliesTo("read_file"))) continue;
            for (string c = absolute; c !is null; c = parent(c))
                if (pathRuleMatches(r, c, cwd)) return r.source;
            for (string c = resolved; c !is null; c = parent(c))
                if (pathRuleMatches(r, c, cwd)) return r.source;
        }
        return null;
    }

    /// Throws Blocked with the reason a shell command is refused; returns the
    /// reason it can't be verified (an unverifiable loop), or null. `cwd` is
    /// the session workspace the guard protects; `base`, when set, is the
    /// directory the command runs in (relative paths resolve against it).
    string checkCommand(string command, string cwd, string base = null)
    {
        string ask;
        try ask = checkCommandIn(command, cwd, base.length ? base : cwd);
        catch (Blocked b) throw namingSubstitution(b, command);
        // The returned loop reason carries the same placeholder.
        return ask is null ? null : namingSubstitution(new Blocked(ask, loopHint), command).reason;
    }

    private string checkCommandIn(string command, string cwd, string base)
    {
        auto denyRules = deny.filter!(r => r.subject == Subject.command).array;
        foreach (r; denyRules)
            if (r.matches(command.strip)) throw new Blocked(format("rule `%s` denies this command", r.source), denyHint);
        Expansion e;
        try e = expandAllChecked(parse(command).orThrow!(m => new Exception(m)));
        catch (Blocked b) throw b;
        catch (Exception ex) throw new Blocked(format("could not inspect this command (%s)", ex.msg), simplifyHint);
        // A line with a directory-changing construct is not judged on the
        // write target's path alone: it goes to a prompt (issue #605).
        string constructAsk;
        auto temps = tempVars(command, e.guardSource);
        // Bash expands an unset or empty `$TMPDIR/dev/sda` to `/dev/sda`.
        {
            import std.process : environment;
            distrustTmpdirUnless(temps, environment.get("TMPDIR", ""));
        }
        // With the OS write sandbox on, it confines a loop's writes; without
        // it, a temp-file target passes and a literal absolute one must
        // resolve inside the workspace or the temp dir (issue #617).
        if (!sandbox.active && e.loopWrites.length)
        {
            Expansion literal = e;
            literal.loopWrites = null;
            foreach (t; e.loopWrites)
            {
                if (isTempTarget(t, temps)) continue;
                if (!isLiteralAbsoluteTarget(t))
                    throw new Blocked(format("cannot allow the loop's write redirect to `%s`: without the sandbox a "
                        ~ "loop may only write to a literal absolute path, `$TMPDIR/...` or a `mktemp` file", t.text),
                        redirectHint(t.text));
                literal.loopWrites ~= t;
            }
            if (literal.loopWrites.length)
            {
                auto why = directoryConstruct(command, e.guardSource ~ e.commands);
                if (why is null) confineLoopWrites(command, literal, cwd, base);
                else constructAsk = format("cannot allow the loop's write redirect to `%s` on its path alone: %s. %s",
                    literal.loopWrites[0].text, why, loopHint);
            }
        }
        auto commands = e.commands;
        foreach (cmd; commands)
        {
            auto text = commandText(cmd);
            foreach (r; denyRules)
                if (r.matches(text)) throw new Blocked(format("rule `%s` denies `%s`", r.source, text), denyHint);
        }
        // An unverified loop command carries run-time arguments: a deny rule
        // that could match it for some value denies the loop (a dynamic or
        // glob word can take any value); an allow rule approves it only when
        // the command has no run-time-dependent word and the rule matches.
        auto allowRules = allow.filter!(r => r.subject == Subject.command).array;
        static bool runtime(const Simple cmd) { return cmd.words.any!(w => w.dynamic || w.glob); }
        foreach (item; e.unverified)
        {
            auto text = commandText(item.command);
            foreach (r; denyRules)
                if (r.matches(text))
                    throw loopBlocked(format("rule `%s` may deny `%s` depending on the loop's values", r.source, text));
            if (!runtime(item.command)) continue;
            // Only the words before the first run-time one are known: a rule
            // whose literal lead disagrees with them can't match any value.
            auto words = item.command.words;
            size_t k = 0;
            while (k < words.length && !words[k].dynamic && !words[k].glob) ++k;
            foreach (start; programStarts(words[0 .. k]))
            {
                auto prefix = commandText(withWords(item.command, words[start .. k]));
                foreach (r; denyRules)
                    if (r.mayMatchPrefix(prefix))
                        throw loopBlocked(format("rule `%s` may deny `%s` depending on the loop's values", r.source,
                            text));
            }
        }
        string ask = constructAsk;
        Guard guard;
        if (builtinRules)
        {
            auto realCwd = resolveSymlinks(cwd);
            // The dataflow comes from the original parsed commands (loop
            // headers and assignments intact), never the executable ones.
            auto loopBound = loopBoundVars(e.guardSource);
            // A loop unrolled away still ran: its variable stays loop-bound.
            foreach (name; e.bound) loopBound[name] = true;
            auto assigned = assignments(e.guardSource);
            foreach (name, _; loopBound) assigned[name] = Known(false, null);
            guard = Guard(realCwd, homeDir(), protectedBranches, assigned, loopBound, resolveSymlinks(base), 0,
                sandbox.active, temps);
            foreach (cmd; commands)
                foreach (r; cmd.redirects)
                    if (writesFile(r)) guard.deviceWrite(r.target);
            // A loop's closing redirect is not in `commands`: check it too,
            // or a construct that sends the line to a prompt would skip the
            // hard device-write denial (issue #605).
            foreach (t; e.loopWrites) guard.deviceWrite(t);
        }
        // An allow rule matching a loop command's placeholder text can't
        // cover every value the loop binds: such a line still faces the
        // built-in guards.
        if (allowRules.length && !e.unverified.any!(item => runtime(item.command)) && commands.all!((cmd) {
                auto text = commandText(cmd);
                // An assignment-only command has no program an allow rule
                // must cover.
                return ((!cmd.words.length || cmd.words.all!(w => isAssignment(w.text))) && !cmd.redirects.length)
                    || allowRules.any!(r => r.matches(text));
            }))
            return ask;
        if (builtinRules)
        {
            // Scan the substituted commands as well as the raw text, so an
            // unrolled loop cannot hide `DROP TABLE` behind its variable.
            auto scan = command ~ "\n" ~ commands.map!(c => commandText(c)).join("\n");
            guard.check(scan, commands);
        }
        return ask;
    }
}

/// Refuse a loop's write redirect unless its literal absolute target,
/// with every symlink followed (dangling ones included), lands inside the
/// working directory or the real temp dir (issue #420). The line fails
/// closed when anything before the write could change what it means: a
/// `cd`/`pushd`/`popd`, or a subshell or substitution (any `(` or
/// backtick, so `read x <<< "`ln -s ...`"` cannot plant a symlink).
/// A relative target resolves against `base`, the directory the command
/// runs in (the working directory when unset), never this process's cwd.
void confineLoopWrites(string command, const Expansion e, string cwd, string base = null)
{
    import std.path : isAbsolute;
    import std.file : tempDir;
    Blocked refuse(string target, string why)
    {
        return new Blocked(format("cannot allow the loop's write redirect to `%s`: %s", target, why),
            redirectHint(target));
    }
    // A failure caused by another command on the line, not by the target:
    // moving the target can't fix it, expanding the loop can.
    Blocked refuseContext(string target, string why)
    {
        return new Blocked(format("cannot allow the loop's write redirect to `%s`: %s", target, why),
            loopHint);
    }
    auto first = e.loopWrites[0].text;
    // The confinement below reads the filesystem before the line runs, so
    // any command on the same line that could create, move or replace a
    // path (a symlink in particular) would change what the write resolves
    // to. Fail closed: every program on the line must be a literal name on
    // a short list of commands that cannot touch the filesystem by name
    // (an exact match, so `python3.12`, `/bin/ln`, `$X` and `awk` are out).
    static immutable keywords = ["do", "done", "then", "else", "elif", "fi", "if", "while", "until", "!", "{",
        "}", "esac"];
    static immutable safe = ["echo", "printf", "cat", "true", "false", "test", "[", "[[", "]]", "read", ":",
        "seq"];
    foreach (cmd; e.guardSource)
    {
        size_t i;
        while (i < cmd.words.length && keywords.canFind(cmd.words[i].text)) i++;
        if (i < cmd.words.length && ["for", "select", "case"].canFind(cmd.words[i].text)) continue;
        while (i < cmd.words.length && isAssignment(cmd.words[i].text)) i++;
        if (i == cmd.words.length) continue;
        auto prog = cmd.words[i].text;
        if (!safe.canFind(prog))
            throw refuseContext(first, format("`%s` on the same line could change the path before the write",
                prog));
    }
    string[] roots;
    foreach (root; [cwd, tempDir])
    {
        auto r = resolveFully(root);
        if (r !is null && r != "/") roots ~= r;
    }
    foreach (w; e.loopWrites)
    {
        auto t = w.text;
        auto real_ = resolveFully(t.isAbsolute ? t : joinPath(base.length ? base : cwd, t));
        if (real_ is null) throw refuse(t, "its symlinks loop");
        if (!roots.any!(r => real_.startsWith(r ~ "/")))
            throw refuse(t, format("it resolves to %s, outside the working directory and the temp dir",
                real_));
    }
}

/// Where the effective program of a command may start within its static
/// lead `words` (issue #617): after leading assignments, and, once a
/// wrapper (`command`, `env`, `timeout`, ...) appears, at every later word,
/// since the wrapper's options are not modeled here. Errs towards more
/// starts, so a deny rule's prefix check fails closed.
size_t[] programStarts(const Word[] words)
{
    static immutable wrappers = ["command", "builtin", "exec", "env", "nohup", "nice", "timeout", "stdbuf", "setsid",
        "sudo", "doas", "ionice", "chrt", "time", "caffeinate", "unbuffer", "busybox", "xargs"];
    size_t i = 0;
    while (i < words.length && isAssignment(words[i].text)) ++i;
    size_t[] starts = [i];
    // After a wrapper, the program may follow any run of wrappers, options,
    // option values, assignments and durations (`nice -n 5 touch`).
    if (i >= words.length || !wrappers.canFind(basename(words[i].text))) return starts;
    foreach (j; i + 1 .. words.length + 1)
    {
        auto prev = words[j - 1].text;
        bool optionValue = j >= 2 && words[j - 2].text.startsWith("-");
        bool lead = wrappers.canFind(basename(prev)) || isAssignment(prev) || prev.startsWith("-") || optionValue
            || (prev.length && prev[0] >= '0' && prev[0] <= '9');
        if (!lead) break;
        starts ~= j;
    }
    return starts;
}

unittest
{
    static Word w(string t) { Word r; r.text = t; return r; }
    assert(programStarts([w("touch"), w("a")]) == [0]);
    assert(programStarts([w("X=1"), w("touch")]) == [1]);
    assert(programStarts([w("command"), w("touch")]) == [0, 1]);
    assert(programStarts([w("command"), w("cat"), w("x")]) == [0, 1]);
    assert(programStarts([w("X=1"), w("env"), w("-i"), w("touch")]) == [1, 2, 3, 4]);
    assert(programStarts([w("nice"), w("-n"), w("5"), w("touch"), w("x")]) == [0, 1, 2, 3]);
    assert(programStarts([w("timeout"), w("5")]) == [0, 1, 2]);
    assert(programStarts([]) == [0]);
}

/// Mark `TMPDIR` untrusted in `temps` unless the inherited value `env` is
/// nonempty: Bash expands an unset or empty `$TMPDIR/dev/sda` to
/// `/dev/sda` (issue #617).
void distrustTmpdirUnless(ref bool[string] temps, string env) pure
{
    if (!env.length) temps["TMPDIR"] = false;
}

unittest
{
    bool[string] t;
    distrustTmpdirUnless(t, "");
    assert(!t.get("TMPDIR", true));
    bool[string] u;
    distrustTmpdirUnless(u, "/tmp");
    assert(u.get("TMPDIR", true));
}

/// Shell variables Bash rebinds by itself (`read` without a name sets
/// `REPLY`, every command sets `_`): never trusted as temp files.
private immutable autoBound = ["REPLY", "_", "MAPFILE", "OPTARG", "OPTIND", "COPROC", "PIPESTATUS", "RANDOM",
    "SECONDS", "LINENO", "HISTCMD", "SRANDOM", "EPOCHSECONDS", "EPOCHREALTIME", "BASHPID", "IFS", "PWD", "OLDPWD"];

/// Builtins that can assign a variable whose name they compute at run time.
private immutable assigningBuiltins = ["read", "mapfile", "readarray", "getopts", "printf", "declare", "typeset",
    "local", "export", "readonly", "eval", "let", "unset", "source", ".", "wait"];

/// Whether `commands` may bind a variable named only at run time: an
/// assigning builtin with a computed argument (`read -r "$(...)"`). For
/// `printf` only an option or a computed first argument counts (`-v`).
bool bindsComputedName(const Simple[] commands)
{
    foreach (cmd; commands)
        foreach (i, w; cmd.words)
        {
            if (w.dynamic || !assigningBuiltins.canFind(w.text)) continue;
            auto args = cmd.words[i + 1 .. $];
            if (w.text == "printf"
                    ? args.length && (args[0].dynamic || args[0].glob
                        || args.any!(a => a.text.startsWith("-") && a.text.length > 1))
                    : args.any!(a => a.dynamic || a.glob))
                return true;
        }
    return false;
}

unittest
{
    static Simple[] p(string s) { return parse(s).orThrow!(m => new Exception(m)); }
    foreach (c; ["read -r \"$(printf F)\"", "\"read\" -r \"$(printf F)\"", "printf -v \"$n\" x", "printf \"$fmt\" x", "declare \"$n=1\"",
            "while read \"$n\"; do :; done", "read -r *", "printf * x", "export *"])
        assert(bindsComputedName(p(c)), c);
    foreach (c; ["read -r line", "printf '%s' \"$x\"", "cat \"$F\""])
        assert(!bindsComputedName(p(c)), c);
}

/// The variables a redirect may write to as fresh temp files (issue #617):
/// those set by the leading statements of `command`, each exactly
/// `NAME=$(mktemp ...)` (or a backticked `mktemp`) ended by `;` or a newline,
/// and never mentioned again except as a plain `$NAME` / `${NAME}` reference.
/// Leading and unconditional, such an assignment runs before every later
/// redirect in the parent shell; any other mention (a second assignment, a
/// loop variable, `read`, `export`, `printf -v`, quoted or not) fails closed.
/// Maps `TMPDIR` to false when the line may rebind it.
bool[string] tempVars(string command, const Simple[] commands)
{
    import std.regex : ctRegex, matchFirst;
    bool[string] out_;
    if (mentionsVar(commands, "TMPDIR", size_t.max)) out_["TMPDIR"] = false;
    // A name computed at run time could be any of them, `TMPDIR` included.
    if (bindsComputedName(commands))
    {
        out_["TMPDIR"] = false;
        return out_;
    }
    enum opts = `(?:\s+-[dtq]+)*(?:\s+[A-Za-z0-9_./-]*X{3,}[A-Za-z0-9_.-]*)?\s*`;
    static re = ctRegex!(`^[ \t]*([A-Za-z_][A-Za-z0-9_]*)=(?:"\$\(\s*mktemp` ~ opts ~ `\)"|\$\(\s*mktemp` ~ opts
        ~ `\)|\x60\s*mktemp` ~ opts ~ `\x60)[ \t]*(?:;|\n)`);
    auto rest = command;
    size_t k = 0;
    for (auto m = matchFirst(rest, re); !m.empty; m = matchFirst(rest, re))
    {
        auto name = m[1];
        rest = rest[m.hit.length .. $];
        // The parse must agree: `mktemp ...` lifted out of the substitution,
        // then the assignment alone.
        if (commands.length < k + 2) break;
        auto sub = commands[k], assign = commands[k + 1];
        if (!sub.words.length || sub.words[0].text != "mktemp" || sub.words.any!(w => w.dynamic || w.glob)
                || sub.redirects.length || sub.heredocs.length || assign.words.length != 1
                || assign.words[0].text != name ~ "=$(...)" || assign.redirects.length || assign.heredocs.length)
            break;
        if (name != "TMPDIR" && !autoBound.canFind(name) && !mentionsVar(commands, name, k + 1)
                && !mayReplacePath(commands, name))
            out_[name] = true;
        k += 2;
    }
    return out_;
}

/// Programs that only read a path argument: passing `$name` to any other
/// command may replace the temp file (`rm "$F"; ln -s /dev/sda "$F"`).
private immutable pathReaders = ["cat", "head", "tail", "wc", "grep", "egrep", "fgrep", "sort", "uniq", "diff",
    "cmp", "test", "[", "echo", "printf", "ls", "stat", "file", "jq", "md5sum", "sha256sum", "shasum", "true", ":"];

/// Whether a command whose program is not a known path reader takes a
/// reference to `name` as an argument before (or with) the last redirect
/// to it, so the temp file it names may be removed or replaced first
/// (issue #617). Fails closed on any other program; cleanup after the last
/// redirect (`rm "$F"`) cannot redirect a write.
bool mayReplacePath(const Simple[] commands, string name)
{
    import std.regex : regex, matchFirst;
    auto refs = regex(`\$` ~ name ~ `(?![A-Za-z0-9_])|\$\{` ~ name ~ `\}`);
    size_t last = 0;
    bool any_ = false;
    foreach (j, cmd; commands)
        if (cmd.redirects.any!(r => !matchFirst(r.target.text, refs).empty)) { last = j; any_ = true; }
    if (!any_) return false;
    foreach (cmd; commands[0 .. last + 1])
    {
        size_t i = 0;
        while (i < cmd.words.length && isAssignment(cmd.words[i].text)) ++i;
        if (i >= cmd.words.length) continue;
        if (!cmd.words[i + 1 .. $].any!(w => !matchFirst(w.text, refs).empty)) continue;
        if (cmd.words[i].dynamic || !pathReaders.canFind(cmd.words[i].text)) return true;
    }
    return false;
}

/// Whether any command but `commands[skip]` mentions variable `name` other
/// than as a plain `$name` / `${name}` reference: in a word, a redirect
/// target or a here-document body. Errs towards a mention, to fail closed.
bool mentionsVar(const Simple[] commands, string name, size_t skip)
{
    import std.regex : regex, replaceAll, matchFirst;
    auto refs = regex(`\$` ~ name ~ `(?![A-Za-z0-9_])|\$\{` ~ name ~ `\}`);
    // Bare, or attached to an option (`printf -vNAME`, `read -raNAME`).
    auto bare = regex(`(?:^|[^A-Za-z0-9_])(?:-[A-Za-z]*)?` ~ name ~ `(?![A-Za-z0-9_])`);
    bool hit(string text) { return !matchFirst(replaceAll(text, refs, ""), bare).empty; }
    foreach (i, cmd; commands)
    {
        if (i == skip) continue;
        if (cmd.words.any!(w => hit(w.text)) || cmd.redirects.any!(r => hit(r.target.text))
                || cmd.heredocs.any!(h => hit(h.body)))
            return true;
    }
    return false;
}

unittest
{
    static Simple[] p(string s) { return parse(s).orThrow!(m => new Exception(m)); }
    foreach (c; ["F=$(mktemp); cat > $F", "F=$(mktemp -d); x > $F/a", "F=`mktemp`; echo > $F",
            "F=\"$(mktemp /tmp/x.XXXXXX)\"; echo > \"$F\"", "F=$(mktemp)\necho > ${F}",
            "G=$(mktemp); F=$(mktemp); echo > $F; echo > $G", "F=$(mktemp); cat > $F <<'EOF'\nbody\nEOF\ncat $F"])
        assert("F" in tempVars(c, p(c)), c);
    foreach (c; ["F=$(mktemp); F=/etc/passwd; echo > $F", "F=$(mktemp); read F; echo > $F",
            "F=$(mktemp); read -r \"F\" <<< /dev/sda; echo x > \"$F\"", "F=$(mktemp); printf -vF x; echo > $F",
            "for F in a; do :; done; F=$(mktemp); echo > $F", "F=$(mktemp)$X; echo > $F", "F=$(mktemp; id)",
            "cat > \"$F\"; F=$(mktemp)", "echo \"F=$(mktemp)\"; echo > $F", "true || F=$(mktemp); echo > $F",
            "F=$(mktemp) & echo > $F", "( F=$(mktemp) ); echo > $F", "F=$(mktemp) cat > $F",
            "F=$(mktemp); echo ${F=x} > $F", "F=$(mktemp); export F; echo > $F",
            "F=$(mktemp); rm \"$F\"; ln -s /dev/sda \"$F\"; echo x > \"$F\"", "F=$(mktemp); mv x $F; echo > $F"])
        assert("F" !in tempVars(c, p(c)), c);
    foreach (c; ["TMPDIR=/dev; echo > $TMPDIR/sda", "read TMPDIR; echo > $TMPDIR/sda"])
        assert(!tempVars(c, p(c)).get("TMPDIR", true), c);
}

/// Why the line may not be judged on a write target's path alone, or null
/// when it may (issue #605). A literal absolute target can't move, but
/// these constructs change what the line does in ways the guard does not
/// model: `cd`/`pushd`/`popd` in any form, a write to HOME, CDPATH, OLDPWD
/// or PWD (an assignment, `export`, `read`, `unset`, ...), `eval`, `source`
/// or `.`, and a subshell, substitution or function definition. Any of them
/// sends the line to the full judgement (a prompt). Fails closed: a word
/// merely naming one of the variables counts.
string directoryConstruct(string command, const Simple[] commands) pure
{
    if (command.canFind('(') || command.canFind('`'))
        return "the command uses a subshell or substitution, or defines a function";
    static immutable dirVars = ["HOME", "CDPATH", "OLDPWD", "PWD"];
    foreach (cmd; commands)
    {
        // Every name the command can write, attached forms included
        // (`printf -vHOME`, `read -aHOME`), as the loop guard sees them.
        bool[string] written;
        foreach (i, w; cmd.words)
        {
            auto rest = cmd.words[i + 1 .. $];
            if (w.text == "read") collectReadDestinations(rest, written);
            else if (w.text == "printf") collectPrintfDestination(rest, written);
        }
        foreach (v; dirVars)
            if (v in written) return format("the command sets `%s`", v);
        foreach (i, w; cmd.words)
        {
            // `${CDPATH:=/etc}`, `$((HOME=1))`: the guard does not track
            // which name an expansion assigns, so any assignment prompts.
            if (w.assigns) return "the command assigns a shell variable through an expansion";
            if (["cd", "pushd", "popd"].canFind(w.text))
                return format("the command changes directory with `%s`", w.text);
            if (["eval", "source", "."].canFind(w.text))
                return format("the command runs `%s`", w.text);
            if (w.text == "function") return "the command defines a function";
            foreach (v; dirVars)
                if (w.text == v || w.text.startsWith(v ~ "=") || w.text.startsWith(v ~ "+=")
                        || w.text.startsWith(v ~ "["))
                    return format("the command sets `%s`", v);
        }
    }
    return null;
}

unittest
{
    static Simple[] p(string s) { return parse(s).orThrow!(m => new Exception(m)); }
    assert(directoryConstruct("echo x > /a", p("echo x > /a")) is null);
    foreach (c; ["cd -- /etc", "cd -", "cd", "pushd /x", "popd", "HOME=/etc", "export CDPATH=/x", "OLDPWD=/etc",
            "PWD=/x", "HOME[0]=/etc", "CDPATH[1]+=/x", "read HOME", "read -aHOME", "read -r -a CDPATH", "printf -vHOME %s /etc",
            "printf -v PWD %s /x", ": \"${CDPATH:=/etc}\"", "unset OLDPWD", "eval x", "source f", ". f", "(true)", "f() { true; }", "function f { true; }"])
        assert(directoryConstruct(c, p(c)) !is null, c);
}

/// `b` with its hint naming the real command substitution from `command`:
/// the parsed words only keep a `$(...)` placeholder, so a hint built from
/// them can't say which command to run first. With several substitutions
/// on the line the placeholder hint is kept, since naming one could name
/// the wrong command.
Blocked namingSubstitution(Blocked b, string command) pure
{
    import std.array : replace;
    // The placeholder may fill a whole fragment or sit inside a script,
    // program name or redirect path (`echo $(...)`): replace it anywhere.
    if (!b.hint.canFind("$(...)") && !b.reason.canFind("$(...)")) return b;
    auto sub = onlySubstitution(command);
    if (sub is null) return b;
    auto real_ = "$(" ~ sub ~ ")";
    auto hint = b.hint.startsWith("Run the command inside") ? computedHint(real_)
        : b.hint.replace("$(...)", real_);
    return new Blocked(b.reason.replace("$(...)", real_), hint);
}

/// The message a blocked call returns to the model.
string blockedMessage(string reason) pure
{
    return format("Blocked by nano-coder permissions: %s. %s", reason, blockAdvice);
}

/// Outcome of `Policy.decide`.
struct PermAllow {}
/// The checks could not verify the call; the reason why (`Policy.verdictIn`).
struct PermAsk { string reason; }
/// Blocked; the full message for the model.
struct PermDeny { string message; }
/// ditto
alias PermissionDecision = SumType!(PermAllow, PermDeny);
/// The checks' verdict, with unverifiable calls still unresolved.
alias PermissionVerdict = SumType!(PermAllow, PermAsk, PermDeny);

unittest
{
    Policy p;
    JSONValue cmd(string c) { return JSONValue(["command": c]); }
    assert(p.check("bash", cmd("ls -la")) is null);
    // A background process start gets the same checks, in its own cwd.
    JSONValue proc(string c, string d = null)
    {
        auto j = JSONValue(["action": "start", "command": c]);
        if (d !is null) j["cwd"] = d;
        return j;
    }
    assert(p.check("process", proc("git push --force origin main")) !is null);
    assert(p.check("process", proc("rm -rf build")) is null);
    assert(p.checkIn("process", proc("rm -rf build", "/"), currentDir()) !is null);
    // A different run directory still protects the session workspace, and
    // relative paths resolve against the run directory.
    {
        auto ws = currentDir();
        assert(p.checkIn("process", proc("rm -rf " ~ ws, "/tmp"), ws) !is null);
        assert(p.checkIn("bash", cmd("cd /tmp && rm -rf " ~ ws), ws) !is null);
        assert(p.checkIn("process", proc("rm -rf ..", "."), ws) !is null);
        // A relative loop write resolves against the run directory too.
        assert(p.checkIn("process", proc("for i in 1; do echo x > passwd; done", "/etc"), ws) !is null);
        assert(!p.checkIn("bash", cmd("for i in 1; do echo x > out.txt; done"), ws).canFind("outside"));
    }
    assert(p.check("bash", cmd("cd /tmp && rm -rf /")) !is null);
    assert(p.check("bash", cmd("rm -rf build")) is null);
    assert(p.check("bash", cmd("git push --force origin main")) !is null);
    assert(p.check("bash", cmd("git push origin feature/x")) is null);
    p.deny = [parseRule("Bash(git push:*)"), parseRule("Edit(**/.env)")];
    assert(p.check("bash", cmd("echo hi; git push origin main")) !is null);
    // A user Bash rule covers a background process start too.
    assert(p.check("process", proc("git push origin feature/x")) !is null);
    assert(parseRule("Bash(git push:*)").appliesTo("process"));
    // A tool-level deny disables the process tool, every action.
    {
        Policy q;
        q.deny = [parseRule("process")];
        assert(q.check("process", proc("ls")) !is null);
        assert(q.check("process", JSONValue(["action": "list"])) !is null);
    }
    assert(p.check("edit_file", JSONValue(["path": "/x/y/.env"])) !is null);
    assert(p.check("edit_file", JSONValue(["path": "/x/y/env.d"])) is null);
    // A tool-level deny of apply_patch blocks it outright, not only per path.
    auto patch = JSONValue(["patch": "*** Begin Patch\n*** Add File: /x/ok.txt\n+a\n*** End Patch\n"]);
    assert(p.check("apply_patch", patch) is null);
    p.deny ~= parseRule("apply_patch");
    assert(p.check("apply_patch", patch) !is null);
    // A rule naming the removed wait_for tool (issue #586) still parses and
    // matches nothing else.
    p.deny ~= parseRule("wait_for");
    assert(p.check("bash", cmd("ls")) is null);
}

unittest
{
    // A path read_file may not show can't be read through apply_patch either
    // (a dry-run Delete/Update would put its text in the diff), but a
    // read-denied path may still be created by Add File.
    Policy p;
    p.deny = [parseRule("Read(**/.env)")];
    JSONValue pt(string body_) { return JSONValue(["patch": "*** Begin Patch\n" ~ body_ ~ "*** End Patch\n"]); }
    assert(p.check("apply_patch", pt("*** Delete File: /x/.env\n")) !is null);
    assert(p.check("apply_patch", pt("*** Update File: /x/.env\n@@\n-a\n+b\n")) !is null);
    assert(p.check("apply_patch", pt("*** Move File: /x/.env -> /x/b\n")) !is null);
    assert(p.check("apply_patch", pt("*** Add File: /x/.env\n+a\n")) is null);
    assert(p.check("apply_patch", pt("*** Delete File: /x/ok\n")) is null);
}

unittest // web rules: WebFetch(domain:...) by host, web_search and web_fetch by name
{
    Policy p;
    JSONValue url(string u) { return JSONValue(["url": u]); }
    p.deny = [parseRule("WebFetch(domain:*.evil.com)"), parseRule("WebFetch(domain:bad.org)")];
    assert(p.check("web_fetch", url("https://x.evil.com/a")) !is null);
    assert(p.check("web_fetch", url("https://bad.org/")) !is null);
    assert(p.check("web_fetch", url("https://bad.org./")) !is null); // a trailing dot is the same host
    assert(p.check("web_fetch", url("https://x.evil.com./a")) !is null);
    assert(p.check("web_fetch", url("https://evil.com/")) is null); // the subdomain pattern only
    assert(p.check("web_fetch", url("https://good.org/?q=bad.org")) is null); // the host, not the query
    p.allow = [parseRule("WebFetch(domain:docs.example.com)")];
    assert(p.allows("web_fetch", url("https://docs.example.com/x")));
    assert(!p.allows("web_fetch", url("https://example.com/x")));
    p.allow = [parseRule("web_fetch")];
    assert(p.allows("web_fetch", url("https://anything.net/")));
    assert(!p.allows("web_search", JSONValue(["query": "x"])));
    p.deny ~= parseRule("WebSearch");
    assert(p.check("web_search", JSONValue(["query": "x"])) !is null);
    assert(validateRule("WebFetch(domain:)") !is null);
    assert(ruleMatches("WebFetch(domain:*.github.com)", "web_fetch", url("https://api.github.com/")));
    assert(!ruleMatches("WebFetch(domain:*.github.com)", "web_fetch", url("https://github.com.evil/")));
}

/// Marks a literal denied path in `Policy.readDenySources`.
enum string literalDenyMark = "\0";

/// Rebuilds, on any thread, the scan `Policy.readDenyScan` makes, from the
/// text of `Policy.readDenySources`. False when nothing is denied.
bool readDenyScanFrom(string cwd, const(string)[] sources, out ReadDenyScan scan)
{
    Policy p;
    string[] literal;
    foreach (src; sources)
        if (src.startsWith(literalDenyMark)) literal ~= normalize(joinPath(cwd, src[literalDenyMark.length .. $]));
        else p.deny ~= parseRule(src);
    p.readDenyScan(cwd, scan);
    scan.literal ~= literal;
    // With only literal paths `readDenyScan` returned early: still judge
    // relative entries against `cwd` (#412).
    if (!scan.cwdNormalized.length && literal.length)
    {
        scan.cwdNormalized = scan.rootNormalized = normalize(cwd);
        scan.cwdResolved = scan.rootResolved = resolveSymlinks(cwd);
    }
    return scan.rules.length || scan.literal.length;
}

/// Read-deny rules prepared for judging many walked paths (`Policy.readDenyScan`).
/// Walked paths never pass through a symlink (the walker doesn't follow
/// them), so only the search root and working directory need resolving: a
/// path under a symlinked root is also judged at its resolved location.
struct ReadDenyScan
{
    private const(Rule)[] rules;
    // The sandbox's denied paths, matched literally with `withinDenied`.
    private const(string)[] literal;
    private string cwdNormalized, cwdResolved, rootNormalized, rootResolved;

    /// The scan for a walk under `root` (which may be a symlink).
    ReadDenyScan forRoot(string root) const
    {
        ReadDenyScan s;
        s.rules = rules;
        s.literal = literal;
        s.cwdNormalized = cwdNormalized;
        s.cwdResolved = cwdResolved;
        s.rootNormalized = normalize(joinPath(cwdNormalized, root));
        s.rootResolved = resolveSymlinks(joinPath(cwdNormalized, root));
        return s;
    }

    /// Whether a Read-deny rule hides `path` (absolute or cwd-relative).
    bool denied(string path) const
    {
        auto absolute = normalize(joinPath(cwdNormalized, path));
        string[] candidates = [absolute];
        if (rootResolved != rootNormalized && startsWithPath(absolute, rootNormalized))
        {
            auto rest = fromComponents(components(absolute)[components(rootNormalized).length .. $]);
            candidates ~= normalize(joinPath(rootResolved, rest));
        }
        foreach (d; literal)
            foreach (base; candidates)
                if (withinDenied(base, d)) return true;
        bool matches(const ref Rule r, string c)
        {
            if (r.matches(c)) return true;
            if (startsWithPath(c, cwdNormalized)
                && r.matches(fromComponents(components(c)[components(cwdNormalized).length .. $])))
                return true;
            return cwdResolved != cwdNormalized && startsWithPath(c, cwdResolved)
                && r.matches(fromComponents(components(c)[components(cwdResolved).length .. $]));
        }
        foreach (ref r; rules)
        {
            if (r.patternSource is null) return true;
            foreach (base; candidates)
                for (string c = base; c !is null; c = parent(c))
                    if (matches(r, c)) return true;
        }
        return false;
    }
}
