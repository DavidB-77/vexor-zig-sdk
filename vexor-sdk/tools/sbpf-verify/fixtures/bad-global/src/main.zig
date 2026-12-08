const sys = @import("vexor_sdk").sys;

var counter: u64 = 7;
var scratch: [64]u8 = undefined;

export fn entrypoint(_: [*]u8) callconv(.c) u64 {
    counter += 1;
    scratch[0] = @truncate(counter);
    sys.sol_log_64_(counter, scratch[0], 0, 0, 0);
    return 0;
}
