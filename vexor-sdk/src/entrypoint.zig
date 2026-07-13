//! Ergonomic entrypoint wrapper.
//!
//! Hides the raw sBPF input-region plumbing. The user writes a `Program` type
//! with `pub fn process(ctx: *const Context) anyerror!void`, then a one-line
//! exported `entrypoint` that forwards to `run`. `run` parses the input region
//! into a typed `Context` (accounts + instruction data), dispatches, and maps
//! the Zig error union to the sBPF return-code contract (0 == success, non-zero
//! == failure). On error it logs the error name so a failing program is
//! self-explaining in the transaction logs.

const std = @import("std");
const sol = @import("solana_program_sdk");
const Context = sol.context.Context;
const log = sol.log;

/// Parse the sBPF input region, dispatch to `Program.process`, and return the
/// sBPF status code. Any error is logged by name and mapped to `1`.
///
/// Usage:
/// ```zig
/// export fn entrypoint(input: [*]u8) callconv(.c) u64 {
///     return vexor.entrypoint.run(input, MyProgram);
/// }
/// ```
pub fn run(input: [*]u8, comptime Program: type) u64 {
    const ctx = Context.load(input) catch {
        log.log("vexor: failed to parse input region");
        return 1;
    };
    Program.process(&ctx) catch |err| {
        log.log(errName(err));
        return 1;
    };
    return 0;
}

/// Map an error to a stable "vexor: <ErrorName>" string without pulling in
/// `std.fmt`. `@errorName` is a compiler-provided constant string, so this is
/// stack-safe on sBPF.
fn errName(err: anyerror) []const u8 {
    return @errorName(err);
}
