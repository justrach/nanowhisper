//! The window's colors: Codegraff Light and Codegraff Dark, the palettes of
//! the Harness desktop app (its apps/nano/themes.json), so the two apps
//! look like one family. Warm paper, a warmer shell behind it, ink for what
//! is pressed, ochre for your own voice.
//!
//! `apply` gives nanoui's theme those colors, light or dark as the system
//! is; `roles` has the ones a theme has no name for.
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const Color = ui.Color;

pub const Roles = struct {
    /// Behind everything: the sidebar sits on it.
    shell: Color,
    /// The page: a rounded panel on the shell.
    paper: Color,
    /// A card on the page, and what is raised above a card.
    card: Color,
    raised: Color,
    /// The soft outer shell a meeting's card sits in.
    tray: Color,
    border: Color,
    hairline: Color,
    text: Color,
    muted: Color,
    /// Your side of a call, as a mark and as words; the other side is `muted`.
    you: Color,
    you_text: Color,
    danger: Color,
    danger_wash: Color,
    danger_edge: Color,
    danger_text: Color,
    success: Color,
    success_wash: Color,
    success_edge: Color,
    success_text: Color,
};

pub const light: Roles = .{
    .shell = .hex(0xeae5dc),
    .paper = .hex(0xfaf8f3),
    .card = .hex(0xf4efe6),
    .raised = .hex(0xfffdf8),
    .tray = .hex(0xf1ece2),
    .border = .hex(0xded7ca),
    .hairline = .hex(0xe4ddd0),
    .text = .hex(0x29251f),
    .muted = .hex(0x635a4e),
    .you = .hex(0xb57931),
    .you_text = .hex(0x865a24),
    .danger = .hex(0xb14228),
    .danger_wash = .hex(0xf6e3db),
    .danger_edge = .hex(0xe8cac0),
    .danger_text = .hex(0x8b3a25),
    .success = .hex(0x4e753c),
    .success_wash = .hex(0xe4ecdc),
    .success_edge = .hex(0xc9d8bd),
    .success_text = .hex(0x3d5c2f),
};

pub const dark: Roles = .{
    .shell = .hex(0x24211d),
    .paper = .hex(0x1c1a17),
    .card = .hex(0x302b25),
    .raised = .hex(0x3a342d),
    .tray = .hex(0x24211d),
    .border = .hex(0x40392f),
    .hairline = .hex(0x40392f),
    .text = .hex(0xf2ece2),
    .muted = .hex(0xc1b6a5),
    .you = .hex(0xd3a464),
    .you_text = .hex(0xdfbd8f),
    .danger = .hex(0xdc8068),
    .danger_wash = .hex(0x3a2620),
    .danger_edge = .hex(0x5c3a30),
    .danger_text = .hex(0xe29e8a),
    .success = .hex(0x94b77d),
    .success_wash = .hex(0x27301f),
    .success_edge = .hex(0x3d4d33),
    .success_text = .hex(0xacc496),
};

pub fn roles(is_dark: bool) Roles {
    return if (is_dark) dark else light;
}

/// Gives the frame's theme the palette, keeping whether it is dark. What is
/// pressed (a primary button, a switch that is on) is ink, as Harness has it.
pub fn apply(c: *ui.Context) void {
    const k = roles(c.theme.dark);
    var t = c.theme;
    t.background = k.paper;
    t.surface = k.card;
    t.surface_hover = if (t.dark) .hex(0x3a342d) else .hex(0xe9e3d8);
    t.text = k.text;
    t.muted = k.muted;
    t.border = k.border;
    t.accent = if (t.dark) .hex(0xeee5d8) else .hex(0x29251f);
    t.accent_hover = if (t.dark) .hex(0xffffff) else .hex(0x3d362d);
    t.accent_text = if (t.dark) .hex(0x1c1a17) else .white;
    t.track = k.border;
    t.knob = if (t.dark) k.text else .white;
    t.danger = k.danger;
    t.success = k.success;
    t.shadow = .{ .a = if (t.dark) 0.4 else 0.1 };
    c.theme = t;
}
