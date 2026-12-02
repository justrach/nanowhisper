//! Your words against theirs. A sentence of the other side's that the
//! microphone heard too comes out of the model much as theirs did, at
//! the same time: runs of words in the same order are taken out of yours
//! (`withoutTheirs`), and `overlap` says how much of yours is theirs at all.
const std = @import("std");

/// A word of `text`: where it is, and where what follows it (its
/// punctuation, the space) ends.
pub const Word = struct { start: usize, end: usize, next: usize };

pub fn words(gpa: std.mem.Allocator, text: []const u8) ![]Word {
    var list: std.ArrayList(Word) = .empty;
    errdefer list.deinit(gpa);
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and !letter(text[i])) i += 1;
        if (i == text.len) break;
        const start = i;
        while (i < text.len and (letter(text[i]) or (text[i] == '\'' and i + 1 < text.len and letter(text[i + 1])))) i += 1;
        const end = i;
        while (i < text.len and !letter(text[i])) i += 1;
        try list.append(gpa, .{ .start = start, .end = end, .next = i });
    }
    return list.toOwnedSlice(gpa);
}

fn letter(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c >= 0x80;
}

/// Whether two words are the same one heard twice: alike but for capitals,
/// or three letters and more with few enough of them different.
pub fn same(a: []const u8, b: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(a, b)) return true;
    if (a.len < 3 or b.len < 3 or a.len > 32 or b.len > 32) return false;
    // Edit distance, a row at a time.
    var row: [33]u8 = undefined;
    for (0..b.len + 1) |j| row[j] = @intCast(j);
    for (a, 1..) |ca, i| {
        var diagonal = row[0];
        row[0] = @intCast(i);
        for (b, 1..) |cb, j| {
            const above = row[j];
            const change = diagonal + @intFromBool(std.ascii.toLower(ca) != std.ascii.toLower(cb));
            row[j] = @min(change, @min(above, row[j - 1]) + 1);
            diagonal = above;
        }
    }
    const longest: f32 = @floatFromInt(@max(a.len, b.len));
    return 1 - @as(f32, @floatFromInt(row[b.len])) / longest >= 0.6;
}

/// How many words `text` has.
pub fn count(gpa: std.mem.Allocator, text: []const u8) !usize {
    const w = try words(gpa, text);
    defer gpa.free(w);
    return w.len;
}

/// How much of `mine` is words that `theirs` has too, 0 to 1.
pub fn overlap(gpa: std.mem.Allocator, mine: []const u8, theirs: []const u8) !f32 {
    const a = try words(gpa, mine);
    defer gpa.free(a);
    const b = try words(gpa, theirs);
    defer gpa.free(b);
    if (a.len == 0) return 0;
    var found: usize = 0;
    for (a) |x| {
        for (b) |y| {
            if (same(mine[x.start..x.end], theirs[y.start..y.end])) {
                found += 1;
                break;
            }
        }
    }
    return @as(f32, @floatFromInt(found)) / @as(f32, @floatFromInt(a.len));
}

/// `mine` without the runs of `run` words and more that `theirs` has in the
/// same order: the other side's sentence, heard by the microphone too. The
/// caller frees the result.
pub fn withoutTheirs(gpa: std.mem.Allocator, mine: []const u8, theirs: []const u8, run: usize) ![]u8 {
    const a = try words(gpa, mine);
    defer gpa.free(a);
    const b = try words(gpa, theirs);
    defer gpa.free(b);
    if (a.len < run or b.len < run) return gpa.dupe(u8, mine);
    // For each word of mine, the longest run from it found anywhere in theirs.
    const longest = try gpa.alloc(u16, a.len);
    defer gpa.free(longest);
    @memset(longest, 0);
    const row = try gpa.alloc(u16, b.len + 1);
    defer gpa.free(row);
    @memset(row, 0);
    var i = a.len;
    while (i > 0) {
        i -= 1;
        var after: u16 = 0; // what row[j + 1] was for the word after this one
        var j = b.len;
        while (j > 0) {
            j -= 1;
            const was = row[j];
            row[j] = if (same(mine[a[i].start..a[i].end], theirs[b[j].start..b[j].end])) after + 1 else 0;
            after = was;
            longest[i] = @max(longest[i], row[j]);
        }
    }
    const gone = try gpa.alloc(bool, a.len);
    defer gpa.free(gone);
    @memset(gone, false);
    i = 0;
    while (i < a.len) {
        if (longest[i] >= run) {
            @memset(gone[i..][0..longest[i]], true);
            i += longest[i];
        } else i += 1;
    }
    // A word between two such runs was theirs too, heard differently.
    for (1..a.len -| 1) |k| {
        if (gone[k - 1] and gone[k + 1]) gone[k] = true;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, mine[0..a[0].start]);
    for (a, gone) |w, g| {
        if (!g) try out.appendSlice(gpa, mine[w.start..w.next]);
    }
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

test "the other side's sentence is taken out of yours; your own words stay" {
    const gpa = testing.allocator;
    const theirs = "Hello from Nano Whisper, hold a key, speak, and the words are pasted where your cursor is.";
    const mine = "Okay, hello from nano whisper, hold the key, speak and the words are pasted where your cursor is. Sounds good to me.";
    const left = try withoutTheirs(gpa, mine, theirs, 4);
    defer gpa.free(left);
    try testing.expectEqualStrings("Okay, Sounds good to me.", left);
    try testing.expect(try overlap(gpa, mine, theirs) > 0.6);
    try testing.expect(try overlap(gpa, "Sounds good to me", theirs) < 0.3);

    // Three words alike are not a sentence heard twice.
    const short = try withoutTheirs(gpa, "I think the words are fine", theirs, 4);
    defer gpa.free(short);
    try testing.expectEqualStrings("I think the words are fine", short);
    // Words heard a little differently are still the same words.
    try testing.expect(same("whisper", "Whispers") and same("cursor", "curser") and !same("key", "kite") and !same("is", "in"));
}
