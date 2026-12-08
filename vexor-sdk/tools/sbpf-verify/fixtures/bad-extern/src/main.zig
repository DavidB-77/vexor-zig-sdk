extern fn sol_log_(ptr: [*]const u8, len: u64) callconv(.c) void;
export fn entrypoint(_: [*]u8) callconv(.c) u64 {
    sol_log_("x", 1);
    return 0;
}
