const std = @import("std");
const bpf = @import("bpf.zig");
const syscall = @import("syscall.zig");

pub inline fn log(message: []const u8) void {
    if (bpf.is_bpf_program) {
        const Syscall = struct {
            const sol_log_ = syscall.bind("sol_log_", fn (ptr: [*]const u8, len: u64) callconv(.c) void);
        };
        Syscall.sol_log_(message.ptr, message.len);
    } else {
        std.debug.print("{s}\n", .{message});
    }
}

pub fn print(comptime format: []const u8, args: anytype) void {
    if (!bpf.is_bpf_program) {
        return std.debug.print(format ++ "\n", args);
    }

    if (args.len == 0) {
        return log(format);
    }

    var buffer: [1024]u8 = undefined;
    const message = std.fmt.bufPrint(&buffer, format, args) catch return;
    return log(message);
}

pub inline fn logComputeUnits() void {
    if (bpf.is_bpf_program) {
        const Syscall = struct {
            const sol_log_compute_units_ = syscall.bind("sol_log_compute_units_", fn () callconv(.c) void);
        };
        Syscall.sol_log_compute_units_();
    } else {
        std.debug.print("Compute units not available\n");
    }
}

pub inline fn logData(data: []const []const u8) void {
    if (bpf.is_bpf_program) {
        const Syscall = struct {
            const sol_log_data = syscall.bind("sol_log_data", fn (ptr: [*]const []const u8, len: u64) callconv(.c) void);
        };
        Syscall.sol_log_data(data.ptr, data.len);
    } else {
        // TODO base64 encoding
        std.debug.print("{s}\n", .{data});
    }
}
