//! `woofx3 auth login --device`: getting an API key by showing a code that
//! somebody who is already signed in approves.
//!
//! The code only names the sign-in. Collecting the key takes the verifier,
//! which is sent to nobody but the engine and is never printed.

const std = @import("std");
const date = @import("../date.zig");
const safe_text = @import("../safe_text.zig");
const spec = @import("../cli/spec.zig");
const Client = @import("../rpc/client.zig").Client;
const Credential = @import("../config/credential.zig").Credential;
const EngineUrl = @import("../config/engine_url.zig").EngineUrl;
const Invocation = @import("../cli/invocation.zig").Invocation;
const Allocator = std.mem.Allocator;
const Error = spec.Error;
const safe = safe_text.safe;

const config = .{
    // Protects the engine from one that asks to be polled without a pause.
    .min_poll_interval_ms = 1000,
    // How often in a row the engine may fail to create the key.
    .max_failures = 5,
    .cancel_timeout = std.Io.Duration.fromSeconds(3),
    // How long the engine keeps a code. Used when the two clocks disagree so
    // much that its own expiry makes no sense here.
    .lifetime_ms = 10 * std.time.ms_per_min,
    .max_lifetime_ms = 60 * std.time.ms_per_min,
};

/// Must match `PAIRING_DESCRIPTION_MAX_LENGTH` in the engine's
/// `shared/clients/typescript/api/pairing.ts`, which counts UTF-16 units.
const max_description_units = 64;
const default_description = "woofx3 CLI";
const code_len = 8;

/// Shows a code and waits until it is approved. The engine gives the
/// credential once, so the caller saves it before anything else.
pub fn obtainCredential(ctx: *Invocation, url: EngineUrl, scopes: []const []const u8) Error!Credential {
    const description = try chooseDescription(ctx);
    var seed: [Verifier.seed_len]u8 = undefined;
    ctx.host.io.randomSecure(&seed) catch return ctx.fail("the system has no random numbers to sign in with", .{});
    const verifier: Verifier = .init(seed);

    if (url.is_exposed) {
        try ctx.warn("{s} is not encrypted: others on the network can read the key this gives you", .{url.text});
    }
    // Before the code exists, so that no Ctrl-C can leave one waiting.
    ctx.host.clock.catchInterrupt();
    const login: Login = .{ .ctx = ctx, .engine = try ctx.client(url, null), .verifier = &verifier };
    const pairing = try login.start(description, scopes);
    try showCode(ctx, pairing, scopes);
    return login.waitForKey(pairing);
}

/// A PKCE code verifier (RFC 7636) and its S256 hash.
const Verifier = struct {
    text: [text_len]u8,

    const seed_len = 32;
    const Sha256 = std.crypto.hash.sha2.Sha256;
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const text_len = encoder.calcSize(seed_len);
    const hash_len = encoder.calcSize(Sha256.digest_length);

    fn init(seed: [seed_len]u8) Verifier {
        var verifier: Verifier = .{ .text = undefined };
        _ = encoder.encode(&verifier.text, &seed);
        return verifier;
    }

    fn hash(text: []const u8) [hash_len]u8 {
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(text, &digest, .{});
        var encoded: [hash_len]u8 = undefined;
        _ = encoder.encode(&encoded, &digest);
        return encoded;
    }
};

const Pairing = struct {
    id: []const u8,
    code: []const u8,
    /// On this computer's clock.
    deadline_ms: i64,
    poll_interval_ms: u32,
};

const Login = struct {
    ctx: *Invocation,
    engine: Client,
    verifier: *const Verifier,

    fn start(login: Login, description: []const u8, scopes: []const []const u8) Error!Pairing {
        const ctx = login.ctx;
        const request = try ctx.argument(.{
            .kind = "device",
            .description = description,
            .verifierHash = &Verifier.hash(&login.verifier.text),
            .scopes = scopes,
        });
        const value = switch (try login.engine.callGateway(ctx.arena, "startPairing", &.{request})) {
            .ok => |value| value,
            .failure => |failure| return if (failure == .missing_method) failTooOld(ctx) else ctx.failCall(failure),
        };
        const Answer = struct {
            ok: bool,
            code: []const u8 = "",
            @"error": []const u8 = "",
            retryAfterMs: u32 = 0,
            pairing: ?struct { pairingId: []const u8, userCode: []const u8, expiresAt: []const u8, pollIntervalMs: u32 } = null,
        };
        const answer = try ctx.read(Answer, value, "it does not say whether the sign-in started");
        if (!answer.ok) {
            return failRefused(ctx, answer.code, answer.@"error", answer.retryAfterMs);
        }
        const given = answer.pairing orelse return ctx.failCall(.{ .protocol = "the sign-in has no code" });
        if (!isCode(given.userCode)) {
            return ctx.failCall(.{ .protocol = "the sign-in has no usable code" });
        }
        const now_ms = ctx.host.clock.nowMs();
        const expires_ms = date.parseIso(given.expiresAt) orelse {
            return ctx.failCall(.{ .protocol = "the sign-in has no usable expiry" });
        };
        const lifetime_ms = expires_ms - now_ms;
        return .{
            .id = given.pairingId,
            .code = given.userCode,
            .deadline_ms = if (lifetime_ms > 0 and lifetime_ms <= config.max_lifetime_ms) expires_ms else now_ms + config.lifetime_ms,
            .poll_interval_ms = given.pollIntervalMs,
        };
    }

    fn waitForKey(login: Login, pairing: Pairing) Error!Credential {
        const ctx = login.ctx;
        const request = try login.claimRequest(pairing);
        var interval_ms = pairing.poll_interval_ms;
        var failures: u32 = 0;
        var is_unreachable = false;
        while (true) {
            const remaining_ms = pairing.deadline_ms - ctx.host.clock.nowMs();
            if (remaining_ms <= 0) {
                return failExpired(ctx);
            }
            // The last claim is made at the deadline itself.
            const wait_ms = @min(@max(interval_ms, config.min_poll_interval_ms), remaining_ms);
            ctx.host.clock.sleepMs(@intCast(wait_ms)) catch |err| switch (err) {
                error.Canceled => return login.cancel(request),
            };

            const value = switch (try login.engine.callGateway(ctx.arena, "claimPairing", &.{request})) {
                .ok => |value| value,
                .failure => |failure| {
                    if (!failure.isRetryable()) {
                        return ctx.failCall(failure);
                    }
                    if (!is_unreachable) {
                        is_unreachable = true;
                        try ctx.warnStillTrying(failure);
                    }
                    continue;
                },
            };
            is_unreachable = false;
            const Claim = struct {
                status: enum { pending, slow_down, approved, denied, expired, not_found, failed },
                pollIntervalMs: ?u32 = null,
                apiKey: []const u8 = "",
                retryable: bool = false,
                @"error": []const u8 = "",
            };
            const claim = try ctx.read(Claim, value, "it does not say how the sign-in stands");
            switch (claim.status) {
                .pending => failures = 0,
                .slow_down => interval_ms = claim.pollIntervalMs orelse interval_ms,
                .approved => return Credential.fromApiKey(ctx.arena, claim.apiKey) catch |err| switch (err) {
                    error.OutOfMemory => |oom| oom,
                    error.InvalidApiKey => ctx.failCall(.{ .protocol = "the sign-in was approved without a usable API key" }),
                },
                .denied => return ctx.fail("the sign-in was turned away", .{}),
                .expired => return failExpired(ctx),
                .not_found => return ctx.fail("the engine no longer knows this code; it may have restarted. Run the command again for a new one", .{}),
                .failed => {
                    failures += 1;
                    if (!claim.retryable or failures == config.max_failures) {
                        return ctx.fail("the engine could not create the key: {f}", .{safe(claim.@"error")});
                    }
                },
            }
        }
    }

    /// Withdraws the code, so that nobody is asked about it any more. Not being
    /// able to is no failure: the code expires by itself.
    fn cancel(login: Login, request: std.json.Value) Error {
        const ctx = login.ctx;
        var engine = login.engine;
        engine.timeout = config.cancel_timeout;
        _ = try engine.callGateway(ctx.arena, "cancelPairing", &.{request});
        try ctx.note("\ncanceled", .{});
        return error.Interrupted;
    }

    fn claimRequest(login: Login, pairing: Pairing) Error!std.json.Value {
        return login.ctx.argument(.{ .pairingId = pairing.id, .verifier = &login.verifier.text });
    }
};

/// The code goes out unescaped, so it is what an engine makes: letters and digits.
fn isCode(code: []const u8) bool {
    for (code) |byte| {
        if (!std.ascii.isAlphanumeric(byte)) {
            return false;
        }
    }
    return code.len == code_len;
}

fn showCode(ctx: *Invocation, pairing: Pairing, scopes: []const []const u8) Error!void {
    const first = pairing.code[0 .. code_len / 2];
    const second = pairing.code[code_len / 2 ..];
    const minutes: u64 = @intCast(@divFloor(pairing.deadline_ms - ctx.host.clock.nowMs() + std.time.ms_per_min - 1, std.time.ms_per_min));
    try ctx.note(
        \\Your sign-in code is {s}-{s}
        \\
        \\Open your woofx3 dashboard, go to Admin > Integrations > API keys, choose 'Approve a sign-in code'
        \\and enter this code. Or on a machine already signed in: woofx3 pairing approve {s}-{s}
        \\
        \\It asks for: {s}
        \\Waiting for approval. The code expires in {d} minute{s}; Ctrl-C cancels it.
    , .{ first, second, first, second, try std.mem.join(ctx.arena, ", ", scopes), minutes, if (minutes == 1) "" else "s" });
    try ctx.host.stderr.flush();
}

fn failRefused(ctx: *Invocation, code: []const u8, reason: []const u8, retry_after_ms: u32) Error {
    const Code = enum { not_available, origin_refused, invalid_request, rate_limited, too_many_pending };
    return switch (std.meta.stringToEnum(Code, code) orelse {
        return ctx.fail("the engine refused the sign-in: {f}", .{safe(if (reason.len > 0) reason else code)});
    }) {
        // This tool sends no Origin, which only an engine that lets nothing but
        // browsers in by code refuses.
        .not_available, .origin_refused => failTooOld(ctx),
        .invalid_request => ctx.fail("the engine did not accept the sign-in request: {f}", .{safe(reason)}),
        .rate_limited => ctx.fail("too many sign-ins were started just now; try again in {d} seconds", .{
            std.math.divCeil(u32, @max(retry_after_ms, 1), std.time.ms_per_s) catch unreachable, // the divisor is above 0
        }),
        .too_many_pending => ctx.fail("too many sign-ins are waiting for approval; approve one or turn it away, or try again in a few minutes", .{}),
    };
}

fn failTooOld(ctx: *Invocation) Error {
    return ctx.fail("this engine does not support signing in with a code yet; use --key-stdin or --registration-token-stdin", .{});
}

fn failExpired(ctx: *Invocation) Error {
    return ctx.fail("the code expired before it was approved; run the command again for a new one", .{});
}

/// What the approver sees, and the name of the key afterwards.
fn chooseDescription(ctx: *Invocation) Error![]const u8 {
    if (ctx.args.flag("description")) |text| {
        return try fitDescription(ctx.arena, text) orelse ctx.failUsage("--description needs some text", .{});
    }
    const host_name = ctx.host.host_name orelse return default_description;
    const text = try std.fmt.allocPrint(ctx.arena, default_description ++ " on {s}", .{host_name});
    return try fitDescription(ctx.arena, text) orelse default_description;
}

/// `text` as the engine accepts a description: without control characters and
/// cut to its limit. Null when nothing readable is left.
fn fitDescription(arena: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    const view = std.unicode.Utf8View.init(text) catch return null;
    var fitted: std.ArrayList(u8) = .empty;
    var units: usize = 0;
    var iterator = view.iterator();
    while (iterator.nextCodepointSlice()) |slice| {
        const codepoint = std.unicode.utf8Decode(slice) catch unreachable; // validated above
        if (safe_text.isControl(codepoint)) {
            continue;
        }
        units += std.unicode.utf16CodepointSequenceLength(codepoint) catch unreachable; // a valid code point
        if (units > max_description_units) {
            break;
        }
        try fitted.appendSlice(arena, slice);
    }
    const trimmed = std.mem.trim(u8, fitted.items, " ");
    return if (trimmed.len > 0) trimmed else null;
}

const testing = std.testing;
const store = @import("../config/store.zig");
const Harness = @import("../testing/harness.zig").Harness;
const Reply = @import("../rpc/transport.zig").Transport.Reply;
const test_url = "https://engine.example.com";
const test_id: [32]u8 = @splat('a');
const test_secret: [64]u8 = @splat('b');
const test_key = "wx3_" ++ test_id ++ "_" ++ test_secret;
const login_argv = [_][]const u8{ "auth", "login", "--engine-url", test_url, "--device" };

fn reply(comptime json: []const u8) Reply {
    return .{ .messages = "[\"resolve\",1," ++ json ++ "]" };
}

const started = reply(
    \\{"ok":true,"pairing":{"pairingId":"p1","userCode":"BCSKQBCB","expiresAt":"2026-12-31T00:10:00.000Z","pollIntervalMs":5000}}
);
const pending = reply("{\"status\":\"pending\"}");
const approved = reply("{\"status\":\"approved\",\"kind\":\"device\",\"apiKey\":\"" ++ test_key ++ "\"}");
const failed = reply("{\"status\":\"failed\",\"retryable\":true,\"error\":\"try again\"}");
const canceled = reply("{\"ok\":true}");
const accepted: Reply = .{ .messages = "[\"resolve\",2,{\"version\":\"v1.2.3\"}]" };

fn savedSecret(harness: *Harness) !?[]const u8 {
    const saved: store.Store = .{ .io = testing.io, .dir_path = harness.env.get("WOOFX3_CONFIG_DIR").? };
    var diagnostic: store.Diagnostic = .{};
    const credentials = try saved.loadCredentials(harness.arena(), &diagnostic);
    return if (credentials.find("default")) |credential| credential.client_secret else null;
}

test Verifier {
    const cases = [_]struct { seed: [32]u8, text: []const u8 }{
        .{ .seed = @splat(0), .text = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" },
        .{ .seed = @splat(0xff), .text = "__________________________________________8" },
        // RFC 7636, appendix B.
        .{
            .seed = .{
                116, 24,  223, 180, 151, 153, 224, 37,  79, 250, 96, 125, 216, 173, 187, 186,
                22,  212, 37,  77,  105, 214, 191, 240, 91, 88,  5,  88,  83,  132, 141, 121,
            },
            .text = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
        },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case.text, &Verifier.init(case.seed).text);
    }
    const hashes = [_]struct { text: []const u8, expected: []const u8 }{
        .{ .text = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", .expected = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM" },
        .{ .text = "", .expected = "47DEQpj8HBSa-_TImW-5JCeuQeRkm5NMpJWZG3hSuFU" },
    };
    for (hashes) |case| {
        try testing.expectEqualStrings(case.expected, &Verifier.hash(case.text));
    }
}

test fitDescription {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const full: [max_description_units]u8 = @splat('x');
    const cases = [_]struct { text: []const u8, expected: ?[]const u8 }{
        .{ .text = "  Studio PC ", .expected = "Studio PC" },
        .{ .text = "a\x1b[2J\nb\u{9b}", .expected = "a[2Jb" },
        .{ .text = full ++ "y", .expected = &full },
        .{ .text = full[1..] ++ "\u{1f43a}", .expected = full[1..] }, // two UTF-16 units
        .{ .text = full[2..] ++ "\u{1f43a}", .expected = full[2..] ++ "\u{1f43a}" },
        .{ .text = " \t", .expected = null },
        .{ .text = "", .expected = null },
        .{ .text = "\xff", .expected = null },
    };
    for (cases) |case| {
        try testing.expectEqualDeep(case.expected, try fitDescription(arena_state.allocator(), case.text));
    }
}

test "an approved code signs in with the key it brings" {
    var harness: Harness = undefined;
    const slow_down = reply("{\"status\":\"slow_down\",\"pollIntervalMs\":10000}");
    try harness.init(&.{ started, pending, slow_down, pending, .{ .failure = .timeout }, .{ .failure = .timeout }, failed, approved, accepted });
    defer harness.deinit();
    harness.sleeps_left = 7;
    const began_ms = harness.now_ms;
    try harness.run(.ok, &(login_argv ++ .{ "--scope", "engine:read", "--scope", "stream:read", "--verbose" }));

    const requests = harness.engine.requests.items;
    const start = "[\"push\",[\"pipeline\",0,[\"startPairing\"],[{\"kind\":\"device\",\"description\":\"woofx3 CLI on laptop\",\"verifierHash\":\"";
    try testing.expectStringStartsWith(requests[0], start);
    const hash = requests[0][start.len..][0..Verifier.hash_len];
    try testing.expectEqualStrings("\",\"scopes\":[[\"engine:read\",\"stream:read\"]]}]]]\n[\"pull\",1]", requests[0][start.len + hash.len ..]);
    const claim = "[\"push\",[\"pipeline\",0,[\"claimPairing\"],[{\"pairingId\":\"p1\",\"verifier\":\"";
    try testing.expectStringStartsWith(requests[1], claim);
    const verifier = requests[1][claim.len..][0..Verifier.text_len];
    try testing.expectEqualStrings(hash, &Verifier.hash(verifier));

    try testing.expectEqual(2 * 5_000 + 5 * 10_000, harness.now_ms - began_ms);
    try testing.expect(harness.catches_interrupt);
    try testing.expectEqualStrings(&test_secret, (try savedSecret(&harness)).?);
    try testing.expectEqualStrings(
        \\Your sign-in code is BCSK-QBCB
        \\
        \\Open your woofx3 dashboard, go to Admin > Integrations > API keys, choose 'Approve a sign-in code'
        \\and enter this code. Or on a machine already signed in: woofx3 pairing approve BCSK-QBCB
        \\
        \\It asks for: engine:read, stream:read
        \\Waiting for approval. The code expires in 10 minutes; Ctrl-C cancels it.
        \\warning: the engine did not answer in time; still trying
        \\approved; the sign-in is saved
        \\signed in to https://engine.example.com as context 'default'
        \\it may: engine:read, stream:read
        \\
    , harness.stderr.written());
    try harness.expectStdout("");
}

test "the key is saved before it is tried" {
    var harness: Harness = undefined;
    try harness.init(&.{ started, approved, .{ .failure = .timeout } });
    defer harness.deinit();
    harness.sleeps_left = 1;
    try harness.run(.failure, &login_argv);
    try testing.expectEqualStrings(&test_secret, (try savedSecret(&harness)).?);
    try testing.expect(std.mem.find(u8, harness.stderr.written(), &test_secret) == null);
    try testing.expect(std.mem.find(u8, harness.engine.requests.items[0], "[[\"engine:read\",\"logs:read\",") != null);
    try testing.expect(std.mem.find(u8, harness.engine.requests.items[0], "stream:control") == null);
}

test "a code that is not approved ends the sign-in" {
    const cases = [_]struct { reply: Reply, count: usize = 1, reason: []const u8 }{
        .{ .reply = reply("{\"status\":\"denied\"}"), .reason = "error: the sign-in was turned away\n" },
        .{ .reply = reply("{\"status\":\"expired\"}"), .reason = "error: the code expired before it was approved; run the command again for a new one\n" },
        .{ .reply = reply("{\"status\":\"not_found\"}"), .reason = "error: the engine no longer knows this code" },
        .{ .reply = reply("{\"status\":\"failed\",\"retryable\":false,\"error\":\"no\\u001b\"}"), .reason = "error: the engine could not create the key: no?\n" },
        .{ .reply = failed, .count = config.max_failures, .reason = "error: the engine could not create the key: try again\n" },
        .{ .reply = reply("{\"status\":\"new_status\"}"), .reason = "it does not say how the sign-in stands" },
        .{ .reply = reply("{\"status\":\"approved\",\"kind\":\"device\",\"apiKey\":\"wx3_odd\"}"), .reason = "approved without a usable API key" },
        .{ .reply = .{ .failure = .{ .host_refused = 403 } }, .reason = "HTTP 403" },
        // Never decided: 10 minutes at 5 seconds each.
        .{ .reply = pending, .count = 120, .reason = "error: the code expired before it was approved" },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.reason});
        var replies: [121]Reply = @splat(case.reply);
        replies[0] = started;
        var harness: Harness = undefined;
        try harness.init(replies[0 .. case.count + 1]);
        defer harness.deinit();
        harness.sleeps_left = case.count;
        try harness.run(.failure, &login_argv);
        try harness.expectStderrHas(case.reason);
        try testing.expect(std.mem.find(u8, harness.stderr.written(), "wx3_odd") == null);
        try testing.expectEqual(case.count + 1, harness.engine.requests.items.len);
        try testing.expectEqual(null, try savedSecret(&harness));
    }
}

test "a clock far from the engine's does not end the wait" {
    var harness: Harness = undefined;
    try harness.init(&.{ started, pending, approved, accepted });
    defer harness.deinit();
    harness.now_ms += 24 * std.time.ms_per_hour;
    harness.sleeps_left = 2;
    try harness.run(.ok, &login_argv);
    try harness.expectStderrHas("expires in 10 minutes");
}

test "Ctrl-C withdraws the code" {
    for ([_]Reply{ canceled, .{ .failure = .timeout } }) |canceling| {
        var harness: Harness = undefined;
        try harness.init(&.{ started, pending, canceling });
        defer harness.deinit();
        harness.sleeps_left = 1;
        try harness.run(.interrupted, &login_argv);
        const claim = harness.engine.requests.items[1];
        const expected = try std.mem.replaceOwned(u8, harness.arena(), claim, "claimPairing", "cancelPairing");
        try testing.expectEqualStrings(expected, harness.engine.requests.items[2]);
        try testing.expect(std.mem.endsWith(u8, harness.stderr.written(), "\ncanceled\n"));
        try testing.expectEqual(null, try savedSecret(&harness));
    }
}

test "a refused start is put in words" {
    const too_old = "error: this engine does not support signing in with a code yet; use --key-stdin or --registration-token-stdin\n";
    const cases = [_]struct { reply: Reply, reason: []const u8 }{
        .{ .reply = reply("{\"ok\":false,\"code\":\"not_available\",\"error\":\"no\"}"), .reason = too_old },
        .{ .reply = reply("{\"ok\":false,\"code\":\"origin_refused\",\"error\":\"no\"}"), .reason = too_old },
        .{ .reply = .{ .messages = "[\"reject\",1,[\"error\",\"TypeError\",\"'startPairing' is not a function.\"]]" }, .reason = too_old },
        .{ .reply = reply("{\"ok\":false,\"code\":\"invalid_request\",\"error\":\"bad scope\"}"), .reason = "did not accept the sign-in request: bad scope\n" },
        .{ .reply = reply("{\"ok\":false,\"code\":\"rate_limited\",\"error\":\"no\",\"retryAfterMs\":30001}"), .reason = "try again in 31 seconds\n" },
        .{ .reply = reply("{\"ok\":false,\"code\":\"too_many_pending\",\"error\":\"no\"}"), .reason = "too many sign-ins are waiting for approval" },
        .{ .reply = reply("{\"ok\":false,\"code\":\"new_code\"}"), .reason = "the engine refused the sign-in: new_code\n" },
        .{ .reply = reply("{\"ok\":true}"), .reason = "the sign-in has no code" },
        .{
            .reply = reply("{\"ok\":true,\"pairing\":{\"pairingId\":\"p1\",\"userCode\":\"\\u001b[2JBCSK\",\"expiresAt\":\"\",\"pollIntervalMs\":1}}"),
            .reason = "the sign-in has no usable code",
        },
        .{
            .reply = reply("{\"ok\":true,\"pairing\":{\"pairingId\":\"p1\",\"userCode\":\"BCSKQBCB\",\"expiresAt\":\"soon\",\"pollIntervalMs\":1}}"),
            .reason = "the sign-in has no usable expiry",
        },
    };
    for (cases) |case| {
        var harness: Harness = undefined;
        try harness.init(&.{case.reply});
        defer harness.deinit();
        try harness.run(.failure, &login_argv);
        try harness.expectStderrHas(case.reason);
    }
}

test "the description names the computer when it has a name" {
    const cases = [_]struct { flags: []const []const u8 = &.{}, host_name: ?[]const u8, expected: []const u8 }{
        .{ .host_name = null, .expected = "\"description\":\"woofx3 CLI\"" },
        .{ .host_name = "desk\x07", .expected = "\"description\":\"woofx3 CLI on desk\"" },
        .{ .host_name = "desk", .flags = &.{ "--description", "Studio" }, .expected = "\"description\":\"Studio\"" },
    };
    for (cases) |case| {
        var harness: Harness = undefined;
        try harness.init(&.{ started, canceled });
        defer harness.deinit();
        harness.host_name = case.host_name;
        try harness.run(.interrupted, try std.mem.concat(harness.arena(), []const u8, &.{ &login_argv, case.flags }));
        try testing.expect(std.mem.find(u8, harness.engine.requests.items[0], case.expected) != null);
    }
}

test "a sign-in saved while waiting is kept" {
    var harness: Harness = undefined;
    try harness.init(&.{ started, approved, accepted });
    defer harness.deinit();
    harness.sleeps_left = 1;
    // The wait is where another run of the tool gets to save.
    harness.during_sleep = signInElsewhere;
    try harness.run(.ok, &(login_argv ++ .{ "--context", "default" }));
    try testing.expect(try savedSecret(&harness) != null);
    try harness.run(.ok, &.{ "context", "list" });
    try testing.expect(std.mem.find(u8, harness.stdout.written(), "other") != null);
}

fn signInElsewhere(harness: *Harness) anyerror!void {
    try harness.signIn("other", "https://other.example.com");
}
