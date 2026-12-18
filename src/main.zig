// Bootstrap only. No command dispatch until the execution boundary is present.
pub fn main() void {
    @import("std").debug.print("IZhyll | bootstrap only | execution disabled\n", .{});
}

test {
    _ = @import("contracts.zig");
}
