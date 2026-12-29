//! CLI module: option/subcommand spec, zero-dependency parser, and help/completions/man generators.
pub const spec = @import("spec.zig");
pub const parser = @import("parser.zig");
pub const generators = @import("generators.zig");

pub const Cli = spec.Cli;
pub const Shell = spec.Shell;
pub const Command = spec.Command;
pub const ConfigCmd = spec.ConfigCmd;
pub const ConfigTarget = spec.ConfigTarget;
pub const AppImageCmd = spec.AppImageCmd;

test {
    _ = spec;
    _ = parser;
    _ = generators;
}
