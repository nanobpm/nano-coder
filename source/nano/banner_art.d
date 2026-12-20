/// The ASCII-art logo above the interactive startup banner (issue #593).
///
/// `app.d` passes the facts (new session or resume, terminal, width, colour,
/// the `banner_art` setting) and gets back the lines to put above the info
/// lines, or none. Keeping the decision here keeps it pure and tested.
module nano.banner_art;
@safe:
pure:
nothrow:

/// The logo: `nano-coder` in a figlet "small"-style font. Plain ASCII, rows
/// aligned in a monospaced font, no trailing spaces.
immutable string[] artLines = [
    ` _ _  __ _ _ _  ___   __ ___  __| |___ _ _`,
    `| ' \/ _' | ' \/ _ \ / _/ _ \/ _' / -_) '_|`,
    `|_||_\__,_|_||_\___/ \__\___/\__,_\___|_|`,
];

/// The widest row of `artLines`, in columns (all ASCII, so bytes).
size_t artWidth()
{
    size_t w;
    foreach (l; artLines) if (l.length > w) w = l.length;
    return w;
}

/// What the startup banner knows when it decides whether to draw the art.
struct ArtFacts
{
    bool enabled;     /// the `banner_art` config key
    bool resumed;     /// `--resume` / `--fork`: the replayed transcript follows
    bool terminal;    /// interactive with stdout a terminal (not headless, ACP or piped)
    size_t width;     /// terminal columns available for the banner text
    bool color;       /// `console.color` (false under NO_COLOR)
}

/// The lines to print above the banner info lines: the logo, in one subtle
/// accent colour when `color` is on, or nothing when it should not show.
string[] bannerArt(ArtFacts f)
{
    if (!f.enabled || f.resumed || !f.terminal || f.width < artWidth) return null;
    string[] out_;
    foreach (l; artLines) out_ ~= f.color ? "\x1b[36m" ~ l ~ "\x1b[0m" : l;
    return out_;
}

unittest
{
    auto ok = ArtFacts(true, false, true, 120, false);
    assert(bannerArt(ok) == artLines);
    auto f = ok; f.enabled = false; assert(bannerArt(f) is null, "banner_art = false");
    f = ok; f.resumed = true; assert(bannerArt(f) is null, "--resume");
    f = ok; f.terminal = false; assert(bannerArt(f) is null, "headless, ACP or piped");
    f = ok; f.width = artWidth - 1; assert(bannerArt(f) is null, "narrow terminal");
    f = ok; f.width = artWidth; assert(bannerArt(f) == artLines, "exactly fits");
    f = ok; f.color = true;
    auto c = bannerArt(f);
    assert(c.length == artLines.length && c[0] == "\x1b[36m" ~ artLines[0] ~ "\x1b[0m");
}

unittest
{
    assert(artWidth <= 45);
    foreach (l; artLines)
    {
        assert(l.length && l[$ - 1] != ' ', "no trailing spaces");
        foreach (char c; l) assert(c >= 0x20 && c < 0x7f, "plain ASCII");
    }
}
