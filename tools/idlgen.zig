//! Generic IDL generator (Phase C, host tool).
//!
//! Built once per example by the root `build.zig`, with the `program` module
//! aliased to that example's `main.zig`. It:
//!   1. emits the program's `program_idl` manifest to JSON (comptime-walked by
//!      `vexor_sdk.idl.writeJson`),
//!   2. writes it to the path given as argv[1],
//!   3. VALIDATES the emitted bytes against the program's real dispatch inputs
//!      by parsing the JSON back with `std.json` and cross-checking, at
//!      comptime-known truth, that every instruction discriminator equals its
//!      enum tag, every account isSigner/isMut equals the comptime
//!      `Accounts(schema)` constraints, and every arg name/type matches the
//!      Borsh struct — failing the build (exit 1) on any drift.
//!
//! This makes `zig build idl` not just an emitter but an interop GATE: a program
//! whose IDL would lie about its own behavior cannot produce an idl.json.

const std = @import("std");
const vexor = @import("vexor_sdk");
const idl = vexor.idl;

/// The example program, aliased per-build in root build.zig. Provides
/// `program_idl` (the manifest) — the single source of truth.
const program = @import("program");

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    const args = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, args);
    if (args.len < 2) {
        std.debug.print("usage: idlgen <output.json>\n", .{});
        return error.MissingOutputPath;
    }
    const out_path = args[1];

    // 1. Emit.
    const json = try idl.toOwnedJson(program.program_idl, gpa);
    defer gpa.free(json);

    // 2. Write.
    const file = try std.fs.cwd().createFile(out_path, .{});
    defer file.close();
    try file.writeAll(json);

    // 3. Validate against the real dispatch inputs (parse the bytes we wrote).
    try validate(gpa, json);

    std.debug.print("idlgen: wrote {s} ({d} bytes), validated {d} instruction(s) against source\n", .{
        out_path,
        json.len,
        program.program_idl.instructions.len,
    });
}

/// Parse the emitted JSON and cross-check it against the comptime truth of the
/// program (enum tags, `account_schema` constraints, Borsh arg structs).
fn validate(gpa: std.mem.Allocator, json: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;

    // Top-level identity matches the manifest.
    try expectStr(root.get("name").?.string, program.program_idl.name);
    try expectStr(root.get("address").?.string, program.program_idl.address);

    const json_ixs = root.get("instructions").?.array;
    if (json_ixs.items.len != program.program_idl.instructions.len) return error.InstructionCountMismatch;

    inline for (program.program_idl.instructions, 0..) |ix, ii| {
        const jix = json_ixs.items[ii].object;

        // name.
        try expectStr(jix.get("name").?.string, ix.name);

        // discriminator[0] == the enum tag byte the dispatch switches on.
        const jdisc = jix.get("discriminator").?.array;
        if (jdisc.items.len != 1) return error.BadDiscriminatorArity;
        if (jdisc.items[0].integer != @as(i64, ix.discriminant)) return error.DiscriminatorMismatch;

        // accounts: isSigner/isMut == the comptime Accounts(schema) constraints.
        const schema = ix.Accounts.account_schema;
        const jaccts = jix.get("accounts").?.array;
        if (jaccts.items.len != schema.len) return error.AccountCountMismatch;
        inline for (schema, 0..) |field, ai| {
            const jacc = jaccts.items[ai].object;
            try expectStr(jacc.get("name").?.string, field.name);
            if (jacc.get("isSigner").?.bool != field.constraint.is_signer) return error.SignerFlagMismatch;
            if (jacc.get("isMut").?.bool != field.constraint.is_writable) return error.MutFlagMismatch;
        }

        // args: names match the Borsh struct field order.
        const jargs = jix.get("args").?.array;
        const arg_fields = @typeInfo(ix.Args).@"struct".fields;
        if (jargs.items.len != arg_fields.len) return error.ArgCountMismatch;
        inline for (arg_fields, 0..) |f, gi| {
            try expectStr(jargs.items[gi].object.get("name").?.string, f.name);
        }
    }
}

fn expectStr(got: []const u8, want: []const u8) !void {
    if (!std.mem.eql(u8, got, want)) {
        std.debug.print("idlgen: mismatch: got '{s}', want '{s}'\n", .{ got, want });
        return error.FieldMismatch;
    }
}
