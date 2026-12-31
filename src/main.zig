// Zig runs the tests of the files a test block names, so a new file with tests
// is added here.
pub fn main() void {}

test {
    _ = @import("config/credential.zig");
    _ = @import("config/engine_url.zig");
    _ = @import("config/store.zig");
    _ = @import("config/target.zig");
    _ = @import("date.zig");
    _ = @import("rpc/client.zig");
    _ = @import("rpc/failure.zig");
    _ = @import("rpc/http_transport.zig");
    _ = @import("rpc/wire.zig");
    _ = @import("safe_text.zig");
}
