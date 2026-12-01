//! What happens to a transcript between the model and the paste: the
//! model's stage directions come out ("[BLANK_AUDIO]", "(music)"), the
//! spacing is put right, and the words you asked to be written another
//! way are written that way. Pure functions of text.
const std = @import("std");

/// The model's words, ready to paste: no stage directions, single spaces,
/// no space at either end. Empty when nothing was said. Caller frees.
pub fn tidy(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (c == '[' or c == '(' or c == '*') {
            if (direction(raw[i..])) |len| {
                i += len;
                continue;
            }
        }
        if (isSpace(c)) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(gpa, ' ');
        } else try out.append(gpa, c);
        i += 1;
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
    // Punctuation alone is what a model writes for a cough.
    var said = false;
    for (out.items) |c| {
        if (std.ascii.isAlphanumeric(c) or c >= 0x80) said = true;
    }
    if (!said) out.clearRetainingCapacity();
    return out.toOwnedSlice(gpa);
}

/// The length of a stage direction starting `s`, if it starts one:
/// anything in square brackets, and what Whisper puts in parentheses or
/// asterisks for sounds that are not speech.
fn direction(s: []const u8) ?usize {
    const close: u8 = switch (s[0]) {
        '[' => ']',
        '(' => ')',
        else => '*',
    };
    const end = std.mem.findScalar(u8, s[1..], close) orelse return null;
    const inside = std.mem.trim(u8, s[1 .. 1 + end], " ");
    if (inside.len == 0 or inside.len > 40) return null;
    if (s[0] == '[') return end + 2;
    const sounds = [_][]const u8{
        "music",                        "silence",  "blank_audio", "blank audio", "inaudible",         "applause", "laughter",
        "laughs",                       "laughing", "sighs",       "sigh",        "coughs",            "coughing", "noise",
        "background noise",             "no audio", "no speech",   "breathing",   "clears throat",     "static",   "beep",
        "speaking in foreign language", "foreign",  "wind",        "typing",      "keyboard clicking", "click",    "clicking",
    };
    for (sounds) |name| if (std.ascii.eqlIgnoreCase(inside, name)) return end + 2;
    return null;
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\t' or c == '\r';
}

/// Words to write another way: `from` as heard, `to` as wanted ("" drops it).
pub const Replacement = struct {
    from: []const u8,
    to: []const u8,
};

/// `text` with each `from` written as its `to`: whole words only, in any
/// capitals, the longest match winning where two overlap. A phrase
/// replaced by nothing takes its space with it. Caller frees.
pub fn replace(gpa: std.mem.Allocator, text: []const u8, list: []const Replacement) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < text.len) {
        if (i == 0 or !isWord(text[i - 1])) {
            if (longest(text[i..], list)) |r| {
                if (r.to.len == 0) {
                    // "so, um, yes" → "so, yes": the gap goes too.
                    if (out.items.len > 0 and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
                    i += r.from.len;
                    const last: u8 = if (out.items.len > 0) out.items[out.items.len - 1] else '.';
                    const opens = last == '.' or last == '!' or last == '?';
                    // Its comma goes with it where one already stands, or nothing does.
                    if (i < text.len and text[i] == ',' and (opens or last == ',' or last == ';' or last == ':')) i += 1;
                    if (out.items.len == 0) while (i < text.len and text[i] == ' ') : (i += 1) {};
                    // What now starts the sentence starts it with a capital.
                    if (opens) {
                        var j = i;
                        while (j < text.len and text[j] == ' ') : (j += 1) {}
                        if (j < text.len and std.ascii.isLower(text[j])) {
                            try out.appendSlice(gpa, text[i..j]);
                            try out.append(gpa, std.ascii.toUpper(text[j]));
                            i = j + 1;
                        }
                    }
                    continue;
                }
                try out.appendSlice(gpa, r.to);
                i += r.from.len;
                continue;
            }
        }
        try out.append(gpa, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

fn longest(at: []const u8, list: []const Replacement) ?Replacement {
    var best: ?Replacement = null;
    for (list) |r| {
        if (r.from.len == 0 or r.from.len > at.len) continue;
        if (!std.ascii.eqlIgnoreCase(at[0..r.from.len], r.from)) continue;
        if (r.from.len < at.len and isWord(at[r.from.len]) and isWord(r.from[r.from.len - 1])) continue;
        if (best == null or r.from.len > best.?.from.len) best = r;
    }
    return best;
}

/// Part of a word: letters, digits, an apostrophe inside one, and every
/// byte of a non-ASCII letter.
fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '\'' or c >= 0x80;
}

/// What the model is told came before, so it spells `words` (one a line)
/// as given: "Glossary: Zig, nanoui, Rach." Empty without words. Caller frees.
pub fn glossary(gpa: std.mem.Allocator, words: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var lines = std.mem.tokenizeAny(u8, words, "\n\r");
    var count: usize = 0;
    // Whisper reads about 224 tokens of prompt: the first words win.
    while (lines.next()) |line| {
        const word = std.mem.trim(u8, line, " \t,");
        if (word.len == 0) continue;
        if (out.items.len + word.len > 600) break;
        try out.appendSlice(gpa, if (count == 0) "Glossary: " else ", ");
        try out.appendSlice(gpa, word);
        count += 1;
    }
    if (count > 0) try out.append(gpa, '.');
    return out.toOwnedSlice(gpa);
}

/// Replacements as kept in settings: one "heard => written" a line.
/// Slices point into `lines`; the list is the caller's to free.
pub fn parseReplacements(gpa: std.mem.Allocator, lines: []const u8) ![]Replacement {
    var list: std.ArrayList(Replacement) = .empty;
    errdefer list.deinit(gpa);
    var it = std.mem.tokenizeAny(u8, lines, "\n\r");
    while (it.next()) |line| {
        const cut = std.mem.find(u8, line, "=>") orelse continue;
        const from = std.mem.trim(u8, line[0..cut], " \t");
        if (from.len == 0) continue;
        try list.append(gpa, .{ .from = from, .to = std.mem.trim(u8, line[cut + 2 ..], " \t") });
    }
    return list.toOwnedSlice(gpa);
}

/// "No final period": the text without its trailing `. , ; :`, unless it
/// trails off in an ellipsis; `?` and `!` stay. A slice of `text`.
pub fn withoutFinalPeriod(text: []const u8) []const u8 {
    if (std.mem.endsWith(u8, text, "...") or std.mem.endsWith(u8, text, "…")) return text;
    var end = text.len;
    while (end > 0 and (text[end - 1] == '.' or text[end - 1] == ',' or text[end - 1] == ';' or text[end - 1] == ':')) end -= 1;
    return text[0..end];
}

/// "Lowercase": every ASCII capital lowered, in place.
pub fn lowercase(text: []u8) void {
    for (text) |*c| c.* = std.ascii.toLower(c.*);
}

/// A dictation that follows another with nothing typed or clicked in
/// between, made to read on from it: a space before it (unless it starts
/// with closing punctuation or `prev` ends in an opening one), a capital
/// if `prev` ended its sentence, and a small letter for a joining word
/// (and, but, so, ...) if it did not. Caller frees.
pub fn joined(gpa: std.mem.Allocator, prev: []const u8, next: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (prev.len == 0 or next.len == 0) {
        try out.appendSlice(gpa, next);
        return out.toOwnedSlice(gpa);
    }
    const last = prev[prev.len - 1];
    const first = next[0];
    const spaced = isSpace(last) or isSpace(first) or std.mem.findScalar(u8, "([{", last) != null or
        std.mem.findScalar(u8, ",.?!;:)]}", first) != null;
    if (!spaced) try out.append(gpa, ' ');
    try out.appendSlice(gpa, next);
    const word_at = out.items.len - next.len;
    if (endsSentence(prev)) {
        out.items[word_at] = std.ascii.toUpper(out.items[word_at]);
    } else {
        var end: usize = 0;
        while (end < next.len and std.ascii.isAlphabetic(next[end])) end += 1;
        for (joining_words) |w| if (std.ascii.eqlIgnoreCase(next[0..end], w)) {
            out.items[word_at] = std.ascii.toLower(out.items[word_at]);
        };
    }
    return out.toOwnedSlice(gpa);
}

const joining_words = [_][]const u8{ "a", "an", "and", "as", "because", "but", "for", "if", "nor", "or", "so", "the", "then", "though", "to", "when", "while", "yet" };

/// Whether `text` ends a sentence, closing quotes and brackets aside.
fn endsSentence(text: []const u8) bool {
    var end = text.len;
    while (end > 0 and (isSpace(text[end - 1]) or std.mem.findScalar(u8, "\"')]}", text[end - 1]) != null)) end -= 1;
    return end > 0 and std.mem.findScalar(u8, ".?!", text[end - 1]) != null;
}

const testing = std.testing;

fn expectTidy(want: []const u8, raw: []const u8) !void {
    const got = try tidy(testing.allocator, raw);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "tidy: spacing, and the model's stage directions" {
    try expectTidy("Hello there, world.", " Hello there,\n world. ");
    try expectTidy("", " [BLANK_AUDIO]");
    try expectTidy("", "(music)  [ Silence ]");
    try expectTidy("So it works.", "[MUSIC] So it  works. *sighs*");
    // Parentheses someone dictated stay.
    try expectTidy("Call f(x) (twice).", "Call f(x) (twice).");
    try expectTidy("", " . ");
    try expectTidy("Grüße", " Grüße ");
}

fn expectReplace(want: []const u8, text: []const u8, list: []const Replacement) !void {
    const got = try replace(testing.allocator, text, list);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "replace: whole words, any capitals, the longest match" {
    const list = [_]Replacement{
        .{ .from = "nano ui", .to = "nanoui" },
        .{ .from = "nano", .to = "Nano" },
        .{ .from = "um", .to = "" },
    };
    try expectReplace("I use nanoui and Nano.", "I use Nano UI and nano.", &list);
    // Not inside a word.
    try expectReplace("nanometer, summer", "nanometer, summer", &list);
    try expectReplace("So, yes.", "So, um, yes.", &list[2..3].*);
    try expectReplace("Yes", "Um Yes", &list);
    try expectReplace("Yes. It works.", "Um, yes. Um, it works.", &list);
}

test "glossary and the settings' lines" {
    const gpa = testing.allocator;
    const g = try glossary(gpa, "Zig\n nanoui \n\nRach\n");
    defer gpa.free(g);
    try testing.expectEqualStrings("Glossary: Zig, nanoui, Rach.", g);
    const none = try glossary(gpa, " \n");
    defer gpa.free(none);
    try testing.expectEqualStrings("", none);

    const list = try parseReplacements(gpa, "nano ui => nanoui\num =>\nno arrow here\n => x\n");
    defer gpa.free(list);
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqualStrings("nano ui", list[0].from);
    try testing.expectEqualStrings("nanoui", list[0].to);
    try testing.expectEqualStrings("", list[1].to);
}

test "output steps: no final period, lowercase" {
    try testing.expectEqualStrings("See you at five", withoutFinalPeriod("See you at five."));
    try testing.expectEqualStrings("Really?", withoutFinalPeriod("Really?"));
    try testing.expectEqualStrings("Well...", withoutFinalPeriod("Well..."));
    try testing.expectEqualStrings("One, two", withoutFinalPeriod("One, two,;"));
    var buf = "Send it to Sam, OK?".*;
    lowercase(&buf);
    try testing.expectEqualStrings("send it to sam, ok?", &buf);
}

fn expectJoined(want: []const u8, prev: []const u8, next: []const u8) !void {
    const got = try joined(testing.allocator, prev, next);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "a dictation that follows another reads on from it" {
    // After a finished sentence: a space and a capital.
    try expectJoined(" It works.", "I tried it.", "it works.");
    try expectJoined(" Then we left.", "\"Done.\"", "Then we left.");
    // Mid-sentence: a space, and a joining word loses its capital.
    try expectJoined(" and then some", "I wanted more", "And then some");
    try expectJoined(" Sam said so", "I think", "Sam said so");
    // No space before closing punctuation or after an opening bracket.
    try expectJoined(", though", "It works", ", though");
    try expectJoined("see below", "Details (", "see below");
    // Nothing before it: as it is.
    try expectJoined("Hello.", "", "Hello.");
}
