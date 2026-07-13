//! Struct reification for the 0.16 `solana-zig` fork (the on-chain compiler).
//!
//! The 0.16 fork reifies a struct via the `@Struct(layout, backing, names,
//! types, attrs)` builtin and removed `@Type`-for-structs. See `reify_type.zig`
//! for why the 0.15.2 and 0.16 spellings live in separate files selected by
//! `vexor-sdk/build.zig`.

const std = @import("std");

/// Build an `auto`-layout struct whose fields are `names[i]: FieldType`.
pub fn Reify(comptime names: []const [:0]const u8, comptime FieldType: type) type {
    comptime var nm: [names.len][]const u8 = undefined;
    comptime var ty: [names.len]type = undefined;
    inline for (names, 0..) |n, i| {
        nm[i] = n;
        ty[i] = FieldType;
    }
    const attrs = [_]std.builtin.Type.StructField.Attributes{.{}} ** names.len;
    return @Struct(.auto, null, &nm, &ty, &attrs);
}
