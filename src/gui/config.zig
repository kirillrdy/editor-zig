pub const font_size = 14;
pub const fonts = [_][]const u8{
    "adwaita mono", "jetbrains mono",   "jetbrainsmono nerd font mono", "jetbrainsmono nfm",
    "fira code",    "dejavu sans mono", "liberation mono",              "noto sans mono",
    "menlo",
};
pub const fallback_fonts = [_][]const u8{ "dejavu sans mono", "dejavu sans", "noto sans mono cjk jp", "freemono", "unifont", "menlo", "apple symbols", "hiragino sans gb" };
pub const emoji_fonts = [_][]const u8{ "noto color emoji", "apple color emoji" };

pub const columns = 110;
pub const rows = 36;
pub const lines_per_wheel_click = 3;

pub const foreground = 0xDCD7BA;
pub const background = 0x1F1F28;
pub const cursor = foreground;
pub const blue = 0x7E9CD8;

pub const cursor_animation = 0.150;
pub const cursor_short_animation = 0.04;
pub const cursor_trail = 1.0;
