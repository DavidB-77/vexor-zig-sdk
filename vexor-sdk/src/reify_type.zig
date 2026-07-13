//! Struct reification for vanilla Zig 0.15.2 (the host-test compiler).
//!
//! Zig 0.15.2 reifies a struct type from field metadata via `@Type`. The 0.16
//! `solana-zig` fork replaced that with the `@Struct` builtin and removed
//! `@Type`-for-structs entirely, so the two spellings are mutually exclusive and
//! cannot coexist in one source file (the invalid-builtin error fires at AstGen,
//! even in an untaken comptime branch). `vexor-sdk/build.zig` therefore selects
//! this file OR `reify_struct.zig` by the building compiler's version and wires
//! it in as the `account_reify` module — `accounts.zig` imports one name and
//! stays version-agnostic.

const std = @import("std");

/// Build an `auto`-layout struct whose fields are `names[i]: FieldType`.
pub fn Reify(comptime names: []const [:0]const u8, comptime FieldType: type) type {
    var fields: [names.len]std.builtin.Type.StructField = undefined;
    inline for (names, 0..) |n, i| {
        fields[i] = .{
            .name = n,
            .type = FieldType,
            .default_value_ptr = null,
            .is_comptime = false,
            .alignment = @alignOf(FieldType),
        };
    }
    return @Type(.{ .@"struct" = .{
        .layout = .auto,
        .fields = &fields,
        .decls = &.{},
        .is_tuple = false,
    } });
}
