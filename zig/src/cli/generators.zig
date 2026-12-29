//! Single-table help, shell completion (`bash|zsh|fish|powershell|elvish`),
//! and roff man-page (`pakmap(1)`) generators.
//! Driven exclusively by `cli/spec.zig` so help, completions, and man never drift.
const std = @import("std");
const Io = std.Io;
const spec = @import("spec.zig");
const version = @import("../version.zig");

pub fn renderHelp(w: *Io.Writer) !void {
    try w.print(
        \\Fast search for Arch/Artix official repos + AUR
        \\
        \\Usage: pakmap [OPTIONS] [QUERY]
        \\       pakmap <COMMAND>
        \\
        \\Commands:
        \\
    , .{});
    for (spec.subcommands) |sub| {
        try w.print("  {s:<12} {s}\n", .{ sub.name, sub.about });
    }
    try w.writeAll("\nArguments:\n  [QUERY]  Search query (substring, case-insensitive). Use -x/--regex for regex.\n\nOptions:\n");
    for (spec.options) |opt| {
        if (opt.short) |sh| {
            try w.print("  -{c}, --{s}", .{ sh, opt.long });
        } else {
            try w.print("      --{s}", .{opt.long});
        }
        var col: usize = 8 + opt.long.len;
        if (opt.value_name) |vn| {
            try w.print(" <{s}>", .{vn});
            col += 3 + vn.len;
        }
        const pad = if (col < 34) 34 - col else 2;
        for (0..pad) |_| try w.writeByte(' ');
        try w.print("{s}\n", .{opt.help});
    }
    try w.print("\npakmap {s}\n", .{version.pakmap_version});
}

pub fn generateCompletions(shell: spec.Shell, w: *Io.Writer) !void {
    switch (shell) {
        .bash => try generateBash(w),
        .zsh => try generateZsh(w),
        .fish => try generateFish(w),
        .powershell => try generatePowershell(w),
        .elvish => try generateElvish(w),
    }
}

fn generateBash(w: *Io.Writer) !void {
    try w.writeAll(
        \\_pakmap() {
        \\    local i cur prev opts cmd
        \\    COMPREPLY=()
        \\    cur="${COMP_WORDS[COMP_CWORD]}"
        \\    prev="${COMP_WORDS[COMP_CWORD-1]}"
        \\    cmd=""
        \\    opts="
    );
    for (spec.options) |opt| {
        if (opt.short) |sh| try w.print("-{c} ", .{sh});
        try w.print("--{s} ", .{opt.long});
    }
    for (spec.subcommands) |sub| {
        try w.print("{s} ", .{sub.name});
    }
    try w.writeAll(
        \\"
        \\
        \\    case "${prev}" in
        \\        --source|-s)
        \\            COMPREPLY=( $(compgen -W "all repo aur flatpak" -- "${cur}") )
        \\            return 0
        \\            ;;
        \\        --by)
        \\            COMPREPLY=( $(compgen -W "name name-desc maintainer depends makedepends optdepends checkdepends" -- "${cur}") )
        \\            return 0
        \\            ;;
        \\        --sort)
        \\            COMPREPLY=( $(compgen -W "relevance name votes popularity version" -- "${cur}") )
        \\            return 0
        \\            ;;
        \\        --generate-completions)
        \\            COMPREPLY=( $(compgen -W "bash zsh fish powershell elvish" -- "${cur}") )
        \\            return 0
        \\            ;;
        \\        --config)
        \\            COMPREPLY=( $(compgen -f -- "${cur}") )
        \\            return 0
        \\            ;;
        \\    esac
        \\
        \\    if [[ "${COMP_WORDS[1]}" == "config" ]]; then
        \\        COMPREPLY=( $(compgen -W "list get set unset validate path docs --config --json --strict --origin --section --target --yes" -- "${cur}") )
        \\        return 0
        \\    fi
        \\    if [[ "${COMP_WORDS[1]}" == "appimage" ]]; then
        \\        COMPREPLY=( $(compgen -W "install integrate list remove --config --sha256 --allow-unverified --name --json --yes" -- "${cur}") )
        \\        return 0
        \\    fi
        \\
        \\    COMPREPLY=( $(compgen -W "${opts}" -- "${cur}") )
        \\    return 0
        \\}
        \\complete -F _pakmap -o bashdefault -o default pakmap
        \\
    );
}

fn generateZsh(w: *Io.Writer) !void {
    try w.writeAll(
        \\#compdef pakmap
        \\
        \\_pakmap() {
        \\    local -a commands
        \\    commands=(
        \\
    );
    for (spec.subcommands) |sub| {
        try w.print("        '{s}:{s}'\n", .{ sub.name, sub.about });
    }
    try w.writeAll(
        \\    )
        \\    _arguments -s -S \
        \\
    );
    for (spec.options) |opt| {
        if (opt.value_name) |vn| {
            if (opt.choices.len > 0) {
                try w.print("        '--{s}[{s}]:{s}:(", .{ opt.long, opt.help, vn });
                for (opt.choices, 0..) |ch, idx| {
                    if (idx > 0) try w.writeByte(' ');
                    try w.writeAll(ch);
                }
                try w.writeAll(")' \\\n");
            } else {
                try w.print("        '--{s}[{s}]:{s}:' \\\n", .{ opt.long, opt.help, vn });
            }
        } else {
            try w.print("        '--{s}[{s}]' \\\n", .{ opt.long, opt.help });
        }
    }
    try w.writeAll(
        \\        '1:command or query:->cmd' \
        \\        '*::arg:->args'
        \\}
        \\
        \\_pakmap "$@"
        \\
    );
}

fn generateFish(w: *Io.Writer) !void {
    for (spec.subcommands) |sub| {
        try w.print("complete -c pakmap -n '__fish_use_subcommand' -a '{s}' -d '{s}'\n", .{ sub.name, sub.about });
    }
    for (spec.options) |opt| {
        try w.writeAll("complete -c pakmap");
        if (opt.short) |sh| try w.print(" -s {c}", .{sh});
        try w.print(" -l {s}", .{opt.long});
        if (opt.choices.len > 0) {
            try w.writeAll(" -x -a '");
            for (opt.choices, 0..) |ch, idx| {
                if (idx > 0) try w.writeByte(' ');
                try w.writeAll(ch);
            }
            try w.writeByte('\'');
        } else if (opt.value_name != null) {
            try w.writeAll(" -r");
        }
        try w.print(" -d '{s}'\n", .{opt.help});
    }
}

fn generatePowershell(w: *Io.Writer) !void {
    try w.writeAll(
        \\using namespace System.Management.Automation
        \\using namespace System.Management.Automation.Language
        \\
        \\Register-ArgumentCompleter -Native -CommandName 'pakmap' -ScriptBlock {
        \\    param($wordToComplete, $commandAst, $cursorPosition)
        \\    $completions = @(
        \\
    );
    for (spec.options) |opt| {
        try w.print("        [CompletionResult]::new('--{s}', '--{s}', [CompletionResultType]::ParameterName, '{s}')\n", .{ opt.long, opt.long, opt.help });
    }
    for (spec.subcommands) |sub| {
        try w.print("        [CompletionResult]::new('{s}', '{s}', [CompletionResultType]::ParameterValue, '{s}')\n", .{ sub.name, sub.name, sub.about });
    }
    try w.writeAll(
        \\    )
        \\    $completions | Where-Object { $_.CompletionText -like "$wordToComplete*" }
        \\}
        \\
    );
}

fn generateElvish(w: *Io.Writer) !void {
    try w.writeAll(
        \\use builtin;
        \\use str;
        \\
        \\set edit:completion:arg-completer[pakmap] = {|@words|
        \\    var cand = [
        \\
    );
    for (spec.options) |opt| {
        try w.print("        &--{s}='{s}'\n", .{ opt.long, opt.help });
    }
    for (spec.subcommands) |sub| {
        try w.print("        &{s}='{s}'\n", .{ sub.name, sub.about });
    }
    try w.writeAll(
        \\    ]
        \\    keys $cand | each {|k| edit:complex-candidate $k &display=$k' ('$cand[$k]')' }
        \\}
        \\
    );
}

fn writeRoffEscaped(w: *Io.Writer, text: []const u8) !void {
    for (text) |ch| {
        switch (ch) {
            '-' => try w.writeAll("\\-"),
            '\\' => try w.writeAll("\\e"),
            else => try w.writeByte(ch),
        }
    }
}

pub fn generateMan(w: *Io.Writer) !void {
    try w.print(
        \\.ie \n(.g .ds Aq \(aq
        \\.el .ds Aq '
        \\.TH pakmap 1  "pakmap {s}"
        \\.ie \n(.g .ds Aq \(aq
        \\.el .ds Aq '
        \\.SH NAME
        \\pakmap \- Fast search for Arch/Artix official repos + AUR
        \\.SH SYNOPSIS
        \\\fBpakmap\fR
    , .{version.pakmap_version});
    for (spec.options) |opt| {
        try w.writeAll(" [\\fB");
        if (opt.short) |sh| {
            try w.print("\\-{c}\\fR|\\fB", .{sh});
        }
        try w.writeAll("\\-\\-");
        try writeRoffEscaped(w, opt.long);
        try w.writeAll("\\fR");
        if (opt.value_name) |vn| {
            try w.print(" <{s}>", .{vn});
        }
        try w.writeByte(']');
    }
    try w.writeAll(" [\\fIQUERY\\fR]\n.SH DESCRIPTION\nSearch both official pacman repositories (via libalpm) and the AUR (via RPC v5) in one command.\n.SH OPTIONS\n");

    for (spec.options) |opt| {
        try w.writeAll(".TP\n\\fB");
        if (opt.short) |sh| {
            try w.print("\\-{c}\\fR, \\fB", .{sh});
        }
        try w.writeAll("\\-\\-");
        try writeRoffEscaped(w, opt.long);
        try w.writeAll("\\fR");
        if (opt.value_name) |vn| {
            try w.print("=\\fI{s}\\fR", .{vn});
        }
        try w.writeByte('\n');
        try writeRoffEscaped(w, opt.help);
        try w.writeByte('\n');
    }

    try w.writeAll(".SH SUBCOMMANDS\n");
    for (spec.subcommands) |sub| {
        try w.print(".TP\n\\fBpakmap\\-{s}\\fR(1)\n", .{sub.name});
        try writeRoffEscaped(w, sub.about);
        try w.writeByte('\n');
    }

    try w.writeAll(
        \\.SH ENVIRONMENT
        \\.TP
        \\\fBPAKMAP_NOCONFIRM\fR
        \\Bypass interactive confirmation prompts for scripts.
        \\.TP
        \\\fBPAKMAP_TRUST_PROJECT\fR
        \\Set to 1 to allow [behavior] keys from project\-local pakmap.toml.
        \\.TP
        \\\fBNO_COLOR\fR
        \\Disable ANSI color sequences in human output.
        \\.SH EXIT STATUS
        \\.TP
        \\\fB0\fR
        \\Success.
        \\.TP
        \\\fB1\fR
        \\Runtime failure or package not found (\-\-info).
        \\.TP
        \\\fB2\fR
        \\Invalid arguments, strict config error, readonly refusal, or non\-TTY confirmation refusal.
        \\
    );
}

test "shell completions and man page match tests/generators.rs contracts" {
    const gpa = std.testing.allocator;

    // bash
    {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try generateCompletions(.bash, &out.writer);
        const s = out.written();
        try std.testing.expect(std.mem.indexOf(u8, s, "_pakmap") != null);
        try std.testing.expect(std.mem.indexOf(u8, s, "--no-tui") != null);
        try std.testing.expect(std.mem.indexOf(u8, s, "--sort") != null);
    }
    // zsh
    {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try generateCompletions(.zsh, &out.writer);
        try std.testing.expect(std.mem.startsWith(u8, out.written(), "#compdef pakmap"));
    }
    // fish
    {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try generateCompletions(.fish, &out.writer);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "complete -c pakmap") != null);
    }
    // powershell & elvish
    {
        var ps: std.Io.Writer.Allocating = .init(gpa);
        defer ps.deinit();
        try generateCompletions(.powershell, &ps.writer);
        try std.testing.expect(std.mem.indexOf(u8, ps.written(), "Register-ArgumentCompleter") != null);

        var el: std.Io.Writer.Allocating = .init(gpa);
        defer el.deinit();
        try generateCompletions(.elvish, &el.writer);
        try std.testing.expect(std.mem.indexOf(u8, el.written(), "arg-completer[pakmap]") != null);
    }
    // man page
    {
        var man: std.Io.Writer.Allocating = .init(gpa);
        defer man.deinit();
        try generateMan(&man.writer);
        const s = man.written();
        try std.testing.expect(std.mem.indexOf(u8, s, ".TH pakmap 1") != null);
        try std.testing.expect(std.mem.indexOf(u8, s, "\\-\\-tui") != null);
        try std.testing.expect(std.mem.indexOf(u8, s, "\\-\\-sort") != null);
    }
}
