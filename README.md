# zvi

A very basic vim-like text editor in Zig. Standard library only, no libc on Linux.

    zig build                      # builds zig-out/bin/zvi
    zig build run -- file.txt
    zig build test

## Window

`zvi --gui file.txt` opens a window instead of using the terminal, with a cursor
that glides to where it goes, like in neovide. It needs Linux with Wayland, and
draws everything itself. `zig build -Doptimize=fast` makes it noticeably quicker.

Besides the keys below there are `Ctrl` with `+`, `-` and `0` for the size of the
text, and `Ctrl-Shift-V` to paste. Whatever is copied or deleted also goes to the
clipboard. Font, colors and the speed of the cursor are in `src/gui/config.zig`.

## Keys

| | |
|---|---|
| Move | `h j k l`, arrows, `w b e W B E`, `0 ^ $`, `gg G`, `f F t T`, `Ctrl-D/U/F/B` |
| Operators | `d c y` + motion, `dd cc yy`, `D C Y S` |
| Edit | `x X s r J`, `p P`, `u`, `Ctrl-R`, `.` |
| Insert | `i a I A o O`, `Esc` to leave |
| Search | `/text`, `n`, `N` (plain text, not regex) |
| Files | `Space f` fuzzy-finds files tracked by git |
| Buffers | `Space b` fuzzy-finds files that were opened before, and returns to the same line |
| Search files | `L` searches as you type (regex), `Ctrl-G` finds the word at the cursor; both need `rg` |
| Symbols | `Space s` fuzzy-finds declarations in the current Zig file |
| Errors | `Space d` fuzzy-finds errors and warnings in the current file |
| Completion | Opens by itself; `Up`/`Down` choose, `Tab` or `Enter` accepts, `Ctrl-E` closes, `Ctrl-N` opens |
| Jump | `gd` to the definition, `gr` lists references, `gi` implementations (if the server can), `Ctrl-O` back, `Ctrl-I` forward again |
| Commands | `:w [file]`, `:q`, `:wq`, `:x`, `:N` (go to line), `!` to force |

Most commands take a count, e.g. `3dd` or `d2w`.

New lines keep the indentation. In Zig files they go one level deeper after an
opening bracket, and a closing bracket lines up with its opening line. Pasted
text is inserted unchanged.

Saving a Zig or Nix file formats it first, like `zig fmt` or with `nixfmt`, which
must be installed. `u` takes that back. Files with syntax errors are saved as they
are. So are copies (`:w other-file`).

Errors and warnings from the language server are underlined and marked with a
sign; the message shows on the cursor's line. zls only finds real compile errors
(such as type errors) if `build.zig` has a step called `check`, and after saving.

Line numbers are relative to the cursor; the cursor's own line shows its real number.

## Layout

- `src/Editor.zig`: text, undo, key handling, files. Independent of the terminal.
- `src/Picker.zig`, `src/fzy.zig`: the file finder and its ranking.
- `src/Grep.zig`: runs ripgrep to search files.
- `src/symbols.zig`: finds declarations in Zig source.
- `src/Lsp.zig`: language server client (zls, nil, gopls, lua-language-server,
  typescript-language-server).
- `src/Completion.zig`: the completion menu.
- `src/Diagnostics.zig`: errors and warnings.
- `src/format.zig`: formatting on save.
- `src/syntax.zig`, `src/nix.zig`: Zig and Nix syntax highlighting (kanagawa colors, needs a truecolor terminal).
- `src/display.zig`: character widths and drawing.
- `src/input.zig`: terminal bytes to keys.
- `src/main.zig`: raw mode and the main loop.
- `src/Gui.zig`: the main loop for the window.
- `src/gui/`: `Cursor.zig` animates the cursor, `Grid.zig` holds the characters, and
  `Renderer.zig` draws both. The rest (Wayland, keyboard layouts, fonts) is from
  [terminal-zig](https://github.com/kirillrdy/terminal-zig), unchanged except for `config.zig`.

## Finder

`Space f` behaves like Telescope's `git_files`: type to filter, `Up`/`Down` or
`Ctrl-P/N` to choose, `Enter` to open, `Ctrl-U/D` to scroll the preview (shown
from 120 columns). `Esc` switches to normal mode (`j k gg G`, `i`), and a second
`Esc` closes.

`Space s` works the same way for symbols, like `lsp_document_symbols`, but uses
Zig's own parser instead of a language server. Start with `:function:` to see
only functions; the other kinds are `constant`, `variable`, `field`,
`enummember` and `method` (tests).

`Space d` lists errors and warnings, like `diagnostics`, the most severe first.
Start with `:error:` or `:warning:` to see only those.
