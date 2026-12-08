const sys = @import("vexor_sdk").sys;

export fn entrypoint(_: [*]u8) callconv(.c) u64 {
    sys.sol_log_64_(1, 2, 3, 4, 5);
    return 0;
}
