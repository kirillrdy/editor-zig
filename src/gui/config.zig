//! Settings of the window. The names match terminal-zig, where much of the
//! code in this directory comes from.

pub const font_size = 14; // points
/// The first of these that is installed is used.
pub const fonts = [_][]const u8{
    "adwaita mono",     "jetbrains mono",  "jetbrainsmono nerd font mono", "fira code",
    "dejavu sans mono", "liberation mono", "noto sans mono",
};
/// Tried first, in this order, for characters which the font lacks.
pub const fallback_fonts = [_][]const u8{ "dejavu sans mono", "dejavu sans", "noto sans mono cjk jp", "freemono", "unifont" };
pub const emoji_font = "noto color emoji";

pub const columns = 110;
pub const rows = 36;
pub const lines_per_wheel_click = 3;

// Kanagawa (wave).
pub const foreground = 0xDCD7BA;
pub const background = 0x1F1F28;
pub const cursor = foreground;
/// What `ESC [ 34 m` stands for.
pub const blue = 0x7E9CD8;

/// How long the cursor takes to arrive, in seconds. Zero turns that off.
/// These are neovide's defaults.
pub const cursor_animation = 0.150;
/// The same for steps of a character or two, as in typing.
pub const cursor_short_animation = 0.04;
/// How much the back of the cursor lags behind its front, from 0 to 1.
pub const cursor_trail = 1.0;
