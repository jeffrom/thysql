//! Environment maps passed to child processes.

const std = @import("std");

pub fn filteredCopy(allocator: std.mem.Allocator, source: *const std.process.Environ.Map) !std.process.Environ.Map {
    var result = std.process.Environ.Map.init(allocator);
    errdefer result.deinit();

    var entries = source.iterator();
    while (entries.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "OSC7577_TOKEN")) continue;
        try result.put(entry.key_ptr.*, entry.value_ptr.*);
    }

    return result;
}

test "filtered child environment removes only the resume token" {
    var source = std.process.Environ.Map.init(std.testing.allocator);
    defer source.deinit();
    try source.put("OSC7577_TOKEN", "fake-token");
    try source.put("KEEP_ME", "unrelated");

    var child = try filteredCopy(std.testing.allocator, &source);
    defer child.deinit();

    try std.testing.expect(child.get("OSC7577_TOKEN") == null);
    try std.testing.expectEqualStrings("unrelated", child.get("KEEP_ME").?);

    var process = try std.process.spawn(std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "test -z \"$OSC7577_TOKEN\" && test \"$KEEP_ME\" = unrelated" },
        .environ_map = &child,
    });
    switch (try process.wait(std.testing.io)) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.ChildEnvironmentCheckFailed,
    }
}
