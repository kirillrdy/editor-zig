# editor

A very basic vim-like text editor in Zig. Standard library only, no libc on Linux.

    zig build                      # builds zig-out/bin/editor
    zig build run -- file.txt
    zig build test

`editor file.txt` opens a window with an animated cursor, on Linux with Wayland
and on macOS, detaching from the terminal. Pass `--no-gui` to run in the
terminal. Build with `-Doptimize=fast` to make it quicker. Font, colors and
cursor speed are in `src/gui/config.zig`.

## Keys

| | |
|---|---|
| Move | `h j k l`, arrows, `w b e W B E`, `0 ^ $`, `gg G`, `f F t T`, `%` (matching bracket), `Ctrl-D/U/F/B` |
| Operators | `d c y` + motion, `dd cc yy`, `D C Y S` |
| Edit | `x X s r J`, `p P`, `u`, `Ctrl-R`, `.` |
| Insert | `i a I A o O`, `Esc` to leave |
| Search | `/text`, `*`, `n`, `N` (plain text, not regex) |
| Find | `Space f` files in git, `Space b` opened files, `Space s` symbols (Zig only), `Space d` errors and warnings |
| Search files | `L` as you type (regex), `Ctrl-G` the word at the cursor |
| Completion | Opens by itself; `Up`/`Down` choose, `Tab` or `Enter` accepts, `Ctrl-E` closes, `Ctrl-N` opens |
| Jump | `gd` definition, `gr` references, `gi` implementations, `Ctrl-O` back, `Ctrl-I` forward |
| Commands | `:w [file]`, `:q`, `:wq`, `:x`, `:N` (go to line), `:e [file]` (`:e .` lists a directory), `:cd [dir]`, `:pwd`, `!` to force |
| Window | `Ctrl` with `+ - 0` for text size, `Ctrl-Shift-V` to paste |
| Window on macOS | also `Cmd` with `+ - 0`, `Cmd-V` to paste, `Cmd-S` to save, `Cmd-W` to close |

Most commands take a count, e.g. `3dd` or `d2w`.

In the finder, type to filter, `Up`/`Down` or `Ctrl-P/N` to choose, `Enter` to
open, `Ctrl-U/D` to scroll the preview, and `Esc` twice to close. Start with
`:function:` or `:error:` to see only that kind of symbol or problem.

## Languages

| | Highlighting | Format on save | Language server |
|---|---|---|---|
| Zig | yes | built in | `zls` |
| Nix | yes | `nixfmt` | `nil` |
| Go | | | `gopls` |
| Lua | | | `lua-language-server` |
| TypeScript, JavaScript | | | `typescript-language-server` |

These programs, and `rg` for searching files, must be installed separately.

- Files with syntax errors are saved without formatting.
- zls only finds type errors if `build.zig` has a step called `check`, and after saving.
- Colors need a truecolor terminal.

## Code

Start with `src/main.zig` (terminal and main loop) and `src/Editor.zig` (text and
keys). Each file says at the top what it does. Most of `src/gui/` is from
[terminal-zig](https://github.com/kirillrdy/terminal-zig).
