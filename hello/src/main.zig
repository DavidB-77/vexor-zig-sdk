const solana = @import("solana_program_sdk");

export fn entrypoint(_: [*]u8) callconv(.c) u64 {
    solana.log.log("Hello world from Zig!");
    return 0;
}
