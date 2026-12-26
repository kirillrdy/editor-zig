# zvi

A very basic vim-like text editor in Zig. Standard library only, no libc on Linux.

    zig build                      # builds zig-out/bin/zvi
    zig build run -- file.txt
    zig build test

## Keys

| | |
|---|---|
| Move | `h j k l`, arrows, `w b e W B E`, `0 ^ $`, `gg G`, `f F t T`, `Ctrl-D/U/F/B` |
| Operators | `d c y` + motion, `dd cc yy`, `D C Y S` |
| Edit | `x X s r J`, `p P`, `u`, `Ctrl-R`, `.` |
| Insert | `i a I A o O`, `Esc` to leave |
| Search | `/text`, `n`, `N` (plain text, not regex) |
| Commands | `:w [file]`, `:q`, `:wq`, `:x`, `:N` (go to line), `!` to force |

Most commands take a count, e.g. `3dd` or `d2w`.

Line numbers are relative to the cursor; the cursor's own line shows its real number.

## Layout

- `src/Editor.zig`: text, undo, key handling, files. Independent of the terminal.
- `src/display.zig`: character widths and drawing.
- `src/input.zig`: terminal bytes to keys.
- `src/main.zig`: raw mode and the main loop.
