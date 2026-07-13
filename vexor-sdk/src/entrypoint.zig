//! Ergonomic entrypoint wrapper.
//!
//! Hides the raw sBPF input-region plumbing. The user writes a `Program` type
//! with `pub fn process(ctx: *const Context) anyerror!void`, then a one-line
//! exported `entrypoint` that forwards to `run`. `run` parses the input region
//! into a typed `Context` (accounts + instruction data), dispatches, and maps
//! the Zig error union to the sBPF return-code contract:
//!
//!   * success → `0`;
//!   * a program-declared error (`pub const program_errors` on the Program
//!     type, 6000-offset codes) → the native `Custom(code)` encoding (low 32
//!     bits; `Custom(0)` → `1 << 32`);
//!   * an SDK constraint/parse error → the matching native builtin
//!     (`code << 32`, e.g. `MissingRequiredSignature` → `8 << 32`);
//!   * anything unmapped → `INVALID_ARGUMENT` (`2 << 32`).
//!
//! (Phase B returned a flat `1`, which clients decode as a bogus `Custom(1)` —
//! fixed per the framework-compatibility study MUST-FIX #4; see `errors.zig`.)
//! On error the error name is also logged, so a failing program remains
//! self-explaining in the transaction logs.

const std = @import("std");
const sol = @import("solana_program_sdk");
const errors = @import("errors.zig");
const Context = sol.context.Context;
const log = sol.log;

/// Parse the sBPF input region, dispatch to `Program.process`, and return the
/// sBPF status code. Any error is logged by name and mapped per `errors.zig`.
///
/// If `Program` declares `pub const program_errors: []const errors.ErrorCode`
/// (6000-offset codes, the same list its IDL manifest publishes), thrown errors
/// matching those names return the declared `Custom` code.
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
        return errors.INVALID_ARGUMENT;
    };
    Program.process(&ctx) catch |err| {
        log.log(errName(err));
        return errors.toReturnCode(programErrors(Program), err);
    };
    return 0;
}

/// The program's declared custom-error table, or empty if it has none.
fn programErrors(comptime Program: type) []const errors.ErrorCode {
    return if (@hasDecl(Program, "program_errors")) Program.program_errors else &.{};
}

/// Map an error to a stable "<ErrorName>" string without pulling in
/// `std.fmt`. `@errorName` is a compiler-provided constant string, so this is
/// stack-safe on sBPF.
fn errName(err: anyerror) []const u8 {
    return @errorName(err);
}

// ---------------------------------------------------------------------------
// Tests: drive run() end-to-end against a hand-built input region (the exact
// byte layout the sBPF loader hands the program), asserting the error->status
// mapping. Layout for a zero-account instruction:
//   [u64 num_accounts=0][u64 data_len][data bytes][program_id 32 bytes]
// ---------------------------------------------------------------------------

const testing = std.testing;

test "entrypoint: errName maps errors to their compiler-provided names" {
    try testing.expectEqualStrings("MissingInstructionTag", errName(error.MissingInstructionTag));
    try testing.expectEqualStrings("Overflow", errName(error.Overflow));
}

/// Build a no-account input region carrying `data` and a dummy program id.
fn mkInput(comptime data: []const u8) [16 + data.len + 32]u8 {
    var buf: [16 + data.len + 32]u8 align(8) = undefined;
    std.mem.writeInt(u64, buf[0..8], 0, .little); // num_accounts = 0
    std.mem.writeInt(u64, buf[8..16], data.len, .little); // data_len
    @memcpy(buf[16 .. 16 + data.len], data);
    @memset(buf[16 + data.len ..], 0); // program_id = 0
    return buf;
}

test "entrypoint: run returns 0 when process succeeds" {
    const Ok = struct {
        pub fn process(ctx: *const Context) !void {
            // Exercise that the data region was parsed and handed through.
            if (ctx.data.len != 2 or ctx.data[0] != 7) return error.BadData;
        }
    };
    // The sBPF loader hands the program an 8-aligned input region; Context.load
    // relies on that. A by-value array is only 1-aligned, so align the storage.
    var input align(8) = mkInput(&.{ 7, 9 });
    try testing.expectEqual(@as(u64, 0), run(&input, Ok));
}

test "entrypoint: an unmapped error returns INVALID_ARGUMENT, never a bogus Custom" {
    const Fails = struct {
        pub fn process(_: *const Context) !void {
            return error.DeliberateFailure;
        }
    };
    var input align(8) = mkInput(&.{1});
    const code = run(&input, Fails);
    try testing.expectEqual(errors.INVALID_ARGUMENT, code);
    try testing.expectEqual(@as(u32, 0), @as(u32, @truncate(code))); // low 32 empty
}

test "entrypoint: an SDK constraint error returns its native builtin code" {
    const MissingSigner = struct {
        pub fn process(_: *const Context) !void {
            return error.MissingRequiredSignature;
        }
    };
    var input align(8) = mkInput(&.{1});
    try testing.expectEqual(errors.MISSING_REQUIRED_SIGNATURES, run(&input, MissingSigner));
}

test "entrypoint: a declared program error returns its 6000-offset Custom code" {
    const WithErrors = struct {
        pub const program_errors = &[_]errors.ErrorCode{
            .{ .code = 6000, .name = "MissingInstructionTag", .msg = "instruction data was empty" },
            .{ .code = 6002, .name = "CounterPdaMismatch", .msg = "" },
        };
        pub fn process(_: *const Context) !void {
            return error.CounterPdaMismatch;
        }
    };
    var input align(8) = mkInput(&.{1});
    try testing.expectEqual(@as(u64, 6002), run(&input, WithErrors));
}
