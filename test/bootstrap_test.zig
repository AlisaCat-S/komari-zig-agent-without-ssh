const std = @import("std");
const version = @import("version");

test "default version is available without an update repository" {
    try std.testing.expectEqualStrings("1.0.0", version.current);
}
