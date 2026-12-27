const std = @import("std");
const graft = @import("graft");

pub fn main(init: std.process.Init) !void {
    graft.cli.run(init) catch |err| switch (err) {
        error.InvalidArguments => std.process.exit(2),
        else => return err,
    };
}
