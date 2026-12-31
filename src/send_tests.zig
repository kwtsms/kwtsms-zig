//! Unknown outcome and client reference, against a local server. Nothing leaves this machine.

const std = @import("std");
const kwtsms = @import("kwtsms.zig");
const request = @import("request.zig");

const testing = std.testing;
const KwtSMS = kwtsms.KwtSMS;
const ApiResponse = kwtsms.ApiResponse;

// Response bodies are never freed by the library, so they stay out of the leak checker.
const gpa = std.heap.page_allocator;

const ok_body = "{\"result\":\"OK\",\"msg-id\":\"m1\",\"numbers\":1,\"points-charged\":1,\"balance-after\":9}";
const err_body = "{\"result\":\"ERROR\",\"code\":\"ERR010\",\"description\":\"Zero balance.\"}";

const Reply = union(enum) {
    http: struct { status: u16, body: []const u8 },
    /// Read the whole request, then close without a word.
    close,
    /// Close with the request unread, which resets the connection.
    reset,
    /// Answer OK after a short delay.
    slow,
    /// Send these bytes, then nothing until the client gives up.
    stall: []const u8,
    /// Answer OK once the test sets the event.
    hold: *std.Io.Event,
};

fn http(status: u16, body: []const u8) Reply {
    return .{ .http = .{ .status = status, .body = body } };
}

fn globalIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Serves the replies in order (the last one repeats) and counts the requests.
const Server = struct {
    server: std.Io.net.Server,
    replies: []const Reply,
    count: std.atomic.Value(usize) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    url_buf: [64]u8 = undefined,

    fn start(self: *Server, scheme: []const u8, replies: []const Reply) !void {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.* = .{ .server = try address.listen(globalIo(), .{}), .replies = replies };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        request.test_base_url = try std.fmt.bufPrint(&self.url_buf, "{s}://127.0.0.1:{d}/", .{ scheme, self.server.socket.address.getPort() });
    }

    fn stop(self: *Server) void {
        const io = globalIo();
        self.stopping.store(true, .seq_cst);
        if (self.server.socket.address.connect(io, .{ .mode = .stream })) |wake| wake.close(io) else |_| {}
        self.thread.join();
        self.server.deinit(io);
        request.test_base_url = null;
    }

    fn requests(self: *Server) usize {
        return self.count.load(.seq_cst);
    }

    fn run(self: *Server) void {
        const io = globalIo();
        while (true) {
            const stream = self.server.accept(io) catch return;
            defer stream.close(io);
            if (self.stopping.load(.seq_cst)) return;
            const i = self.count.fetchAdd(1, .seq_cst);
            const reply = self.replies[@min(i, self.replies.len - 1)];
            var read_buf: [16 * 1024]u8 = undefined;
            var reader = stream.reader(io, &read_buf);
            if (reply == .reset) {
                _ = reader.interface.takeByte() catch {};
                continue;
            }
            readRequest(&reader.interface) catch {};
            switch (reply) {
                .http => |h| answer(stream, h.status, h.body),
                .slow => {
                    std.Io.sleep(io, .fromMilliseconds(500), .awake) catch {};
                    answer(stream, 200, ok_body);
                },
                .stall => |bytes| {
                    var write_buf: [256]u8 = undefined;
                    var writer = stream.writer(io, &write_buf);
                    writer.interface.writeAll(bytes) catch {};
                    writer.interface.flush() catch {};
                    _ = reader.interface.takeByte() catch {};
                },
                .hold => |release| {
                    release.waitUncancelable(io);
                    answer(stream, 200, ok_body);
                },
                .close, .reset => {},
            }
        }
    }

    fn readRequest(reader: *std.Io.Reader) !void {
        var length: usize = 0;
        while (true) {
            const line = try reader.takeDelimiterInclusive('\n');
            const header = "content-length:";
            if (std.ascii.startsWithIgnoreCase(line, header)) {
                length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[header.len..], " \r\n"), 10);
            }
            if (line.len <= 2) break;
        }
        try reader.discardAll(length);
    }

    fn answer(stream: std.Io.net.Stream, status: u16, body: []const u8) void {
        var write_buf: [1024]u8 = undefined;
        var writer = stream.writer(globalIo(), &write_buf);
        writer.interface.print("HTTP/1.1 {d} X\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nLocation: /again\r\nConnection: close\r\n\r\n{s}", .{ status, body.len, body }) catch return;
        writer.interface.flush() catch {};
    }
};

fn newClient() KwtSMS {
    return KwtSMS.init(gpa, "zig_username", "zig_password", null, true, null);
}

/// Numbers for mock sends, built at run time.
fn number(buf: []u8, i: usize) []const u8 {
    return std.fmt.bufPrint(buf, "9655{d:0>7}", .{i}) catch unreachable;
}

fn send(client: *KwtSMS) !ApiResponse {
    var buf: [16]u8 = undefined;
    return client.send(&.{number(&buf, 1)}, "Hello", null);
}

fn sendRef(client: *KwtSMS, ref: []const u8) !ApiResponse {
    var buf: [16]u8 = undefined;
    return client.sendWithRef(&.{number(&buf, 1)}, "Hello", null, ref);
}

fn expectCode(expected: []const u8, resp: ApiResponse) !void {
    try testing.expectEqualStrings(expected, resp.code orelse "(none)");
}

fn expectUnknown(reply: Reply) !void {
    var server: Server = undefined;
    try server.start("http", &.{reply});
    defer server.stop();
    var client = newClient();

    const resp = try send(&client);
    try testing.expect(resp.isError());
    try expectCode("UNKNOWN_OUTCOME", resp);
    try testing.expectEqualStrings(kwtsms.errors.unknown_outcome_action, resp.action.?);
    try testing.expect(resp.description.?.len > 0);
    try std.Io.sleep(globalIo(), .fromMilliseconds(100), .awake);
    try testing.expectEqual(@as(usize, 1), server.requests());
}

test "send: closed or reset connection is an unknown outcome" {
    try expectUnknown(.close);
    try expectUnknown(.reset);
}

test "send: a read timeout is an unknown outcome" {
    request.test_read_timeout_ms = 300;
    defer request.test_read_timeout_ms = null;
    // No reply at all, then a reply that stops inside the body.
    try expectUnknown(.{ .stall = "" });
    try expectUnknown(.{ .stall = "HTTP/1.1 200 OK\r\nContent-Length: 90\r\n\r\n{\"result\":" });
}

test "send: unclear replies are an unknown outcome" {
    try expectUnknown(http(500, "<html>oops</html>"));
    try expectUnknown(http(502, ""));
    try expectUnknown(http(503, "{\"result\":\"ERROR\"}"));
    try expectUnknown(http(500, ok_body));
    try expectUnknown(http(200, ""));
    try expectUnknown(http(200, "not json"));
    try expectUnknown(http(200, "{}"));
    try expectUnknown(http(200, "[1]"));
    try expectUnknown(http(403, "blocked"));
    try expectUnknown(http(307, ""));
}

test "send: an API error code stays, also with HTTP 4xx and 5xx" {
    for ([_]u16{ 200, 403, 500 }) |status| {
        var server: Server = undefined;
        try server.start("http", &.{http(status, err_body)});
        defer server.stop();
        var client = newClient();
        try expectCode("ERR010", try send(&client));
    }
}

test "send: a failure before the request left stays a network error" {
    var client = newClient();
    defer request.test_base_url = null;

    // Nothing listens on the discard port; the .invalid name never resolves.
    for ([_][]const u8{ "http://127.0.0.1:9/", "http://no-such-host.invalid/" }) |url| {
        request.test_base_url = url;
        try expectCode("NETWORK", try send(&client));
    }

    // TLS handshake against a server that does not speak TLS.
    var server: Server = undefined;
    try server.start("https", &.{.close});
    defer server.stop();
    try expectCode("NETWORK", try send(&client));
}

test "other calls keep their codes" {
    var server: Server = undefined;
    try server.start("http", &.{.close});
    defer server.stop();
    var client = newClient();
    const verified = try client.verify();
    try testing.expect(!verified.ok);
    try expectCode("NETWORK", try client.status("m1"));
}

test "sendWithRef: an empty or long reference sends nothing" {
    var server: Server = undefined;
    try server.start("http", &.{http(200, ok_body)});
    defer server.stop();
    var client = newClient();
    client.allocator = testing.allocator;
    defer client.deinit();

    try expectCode("ERR_INVALID_INPUT", try sendRef(&client, ""));
    try expectCode("ERR_INVALID_INPUT", try sendRef(&client, &@as([129]u8, @splat('x'))));
    try testing.expectEqual(@as(usize, 0), server.requests());
}

test "sendWithRef: the same reference after OK or unknown is not sent again" {
    var server: Server = undefined;
    try server.start("http", &.{ http(200, ok_body), .close });
    defer server.stop();
    var client = newClient();
    defer client.deinit();

    const first = try sendRef(&client, &@as([128]u8, @splat('x')));
    const again = try sendRef(&client, &@as([128]u8, @splat('x')));
    try testing.expect(!first.already_sent);
    try testing.expect(again.isOk() and again.already_sent);
    try testing.expectEqualStrings(first.msg_id.?, again.msg_id.?);

    try expectCode("UNKNOWN_OUTCOME", try sendRef(&client, "b"));
    try expectCode("UNKNOWN_OUTCOME", try sendRef(&client, "b"));
    try testing.expectEqual(@as(usize, 2), server.requests());
}

test "sendWithRef: the reference is free after an API or network error" {
    var server: Server = undefined;
    try server.start("http", &.{ http(200, err_body), http(200, ok_body) });
    var client = newClient();
    defer client.deinit();

    try expectCode("ERR010", try sendRef(&client, "a"));
    try testing.expect((try sendRef(&client, "a")).isOk());
    try testing.expectEqual(@as(usize, 2), server.requests());
    server.stop();

    request.test_base_url = "http://127.0.0.1:9/";
    defer request.test_base_url = null;
    try expectCode("NETWORK", try sendRef(&client, "n"));
    try expectCode("NETWORK", try sendRef(&client, "n"));
}

test "sendWithRef: the same reference while the first send runs" {
    var server: Server = undefined;
    try server.start("http", &.{.slow});
    defer server.stop();
    var client = newClient();
    defer client.deinit();

    var first: ApiResponse = undefined;
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(c: *KwtSMS, out: *ApiResponse) void {
            out.* = sendRef(c, "a") catch unreachable;
        }
    }.run, .{ &client, &first });
    try std.Io.sleep(globalIo(), .fromMilliseconds(150), .awake);
    const second = try sendRef(&client, "a");
    thread.join();

    try expectCode("SEND_IN_PROGRESS", second);
    try testing.expect(first.isOk());
    try testing.expectEqual(@as(usize, 1), server.requests());
}

test "sendWithRef: only the last 1000 references are kept" {
    var server: Server = undefined;
    try server.start("http", &.{http(200, ok_body)});
    defer server.stop();
    var client = newClient();
    defer client.deinit();

    var buf: [8]u8 = undefined;
    for (0..1001) |i| _ = try sendRef(&client, try std.fmt.bufPrint(&buf, "{d}", .{i}));
    try testing.expect((try sendRef(&client, "1000")).already_sent);
    try testing.expect(!(try sendRef(&client, "0")).already_sent);
    try testing.expectEqual(@as(usize, 1002), server.requests());
}

test "sendWithRef: more than 500 numbers sends nothing" {
    var server: Server = undefined;
    try server.start("http", &.{http(200, ok_body)});
    defer server.stop();
    var client = newClient();
    defer client.deinit();
    var storage: [1050][16]u8 = undefined;
    var mobiles: [1050][]const u8 = undefined;
    numbers1050(&storage, &mobiles);

    try expectCode("ERR_INVALID_INPUT", try client.sendWithRef(mobiles[0..501], "Hello", null, "a"));
    try testing.expectEqual(@as(usize, 0), server.requests());
    try testing.expect((try client.sendWithRef(mobiles[0..500], "Hello", null, "a")).isOk());
}

test "bulk: nothing confirmed is an unknown outcome" {
    var storage: [1050][16]u8 = undefined;
    var mobiles: [1050][]const u8 = undefined;
    numbers1050(&storage, &mobiles);
    var client = newClient();
    {
        var server: Server = undefined;
        try server.start("http", &.{ .close, http(200, err_body) });
        defer server.stop();
        try expectCode("UNKNOWN_OUTCOME", try client.send(&mobiles, "Hello", null));
    }
    {
        var server: Server = undefined;
        try server.start("http", &.{ .close, http(200, err_body) });
        defer server.stop();
        const result = try client.sendBulk(&mobiles, "Hello", null);
        defer result.deinit(gpa);
        try testing.expectEqualStrings("ERROR", result.result);
        try testing.expectEqualStrings("UNKNOWN_OUTCOME", result.code orelse "(none)");
    }
}

fn numbers1050(storage: *[1050][16]u8, out: *[1050][]const u8) void {
    for (0..1050) |i| out[i] = number(&storage[i], i + 1);
}

test "bulk: a lost batch does not stop the rest" {
    var storage: [1050][16]u8 = undefined;
    var mobiles: [1050][]const u8 = undefined;
    numbers1050(&storage, &mobiles);
    var client = newClient();

    {
        var server: Server = undefined;
        try server.start("http", &.{ http(200, ok_body), .close, http(200, ok_body) });
        defer server.stop();
        const resp = try client.send(&mobiles, "Hello", null);
        try expectCode("UNKNOWN_OUTCOME", resp);
        try testing.expectEqual(@as(i64, 2), resp.numbers.?);
        try testing.expectEqual(@as(usize, 3), server.requests());
        try testing.expectEqualStrings("PARTIAL", resp.result);
        try testing.expectEqual(@as(usize, 3), resp.batches.?);
        try testing.expectEqual(@as(usize, 2), resp.batches_accepted.?);
        try testing.expect(resp.unanswered_batches.isSet(1));
        try testing.expectEqual(@as(usize, 1), resp.unanswered_batches.count());
        try testing.expectEqual(@as(usize, 0), resp.failed_batches.count());
        try testing.expect(std.mem.indexOf(u8, resp.description.?, "Do not send the accepted") != null);
    }
    {
        var server: Server = undefined;
        try server.start("http", &.{ http(200, ok_body), .close, http(200, ok_body) });
        defer server.stop();
        const result = try client.sendBulk(&mobiles, "Hello", null);
        defer result.deinit(gpa);
        try testing.expectEqualStrings("PARTIAL", result.result);
        try testing.expect(result.code == null);
        try testing.expectEqual(@as(usize, 3), result.batches);
        try testing.expectEqual(@as(usize, 2), result.msg_ids.len);
        try testing.expectEqual(@as(usize, 1), result.batch_errors.len);
        try expectCode("UNKNOWN_OUTCOME", result.batch_errors[0]);
        try testing.expectEqual(@as(?usize, 2), result.batch_errors[0].batch);
        try testing.expectEqual(@as(usize, 3), server.requests());
    }
}

test "bulk: batches refused after an accepted one are listed" {
    var storage: [1050][16]u8 = undefined;
    var mobiles: [1050][]const u8 = undefined;
    numbers1050(&storage, &mobiles);
    var client = newClient();
    var server: Server = undefined;
    try server.start("http", &.{ http(200, ok_body), http(200, "{\"result\":\"ERROR\",\"code\":\"ERR010\",\"description\":\"zero\"}") });
    defer server.stop();
    const resp = try client.send(&mobiles, "Hello", null);
    try testing.expectEqualStrings("PARTIAL", resp.result);
    try testing.expectEqual(@as(usize, 1), resp.batches_accepted.?);
    try testing.expectEqual(@as(usize, 0), resp.unanswered_batches.count());
    try testing.expectEqual(@as(usize, 2), resp.failed_batches.count());
    try testing.expect(!resp.failed_batches.isSet(0));
}

const blocked_reply = "{\"result\":\"ERROR\",\"code\":\"ERR038\",\"description\":\"blocked\"}";

fn okBlocked(comptime blocked: []const u8) []const u8 {
    return "{\"result\":\"OK\",\"msg-id\":\"m1\",\"blocked-numbers\":[" ++ blocked ++ "],\"numbers\":1,\"new-field\":1}";
}

test "send: ERR038 is final and frees the reference" {
    var server: Server = undefined;
    try server.start("http", &.{ http(406, blocked_reply), http(200, ok_body) });
    defer server.stop();
    var client = newClient();
    defer client.deinit();

    const resp = try sendRef(&client, "a");
    try testing.expect(resp.isError());
    try expectCode("ERR038", resp);
    try testing.expectEqualStrings("blocked", resp.description.?);
    try testing.expectEqualStrings(kwtsms.errors.getAction("ERR038").?, resp.action.?);
    try testing.expectEqual(@as(usize, 1), server.requests());
    try testing.expect((try sendRef(&client, "a")).isOk());
    try testing.expectEqual(@as(usize, 2), server.requests());
}

test "send: blocked numbers are readable, also on a repeated reference" {
    var server: Server = undefined;
    try server.start("http", &.{ http(200, okBlocked("\"96550000002\", \"96550000003\"")), http(200, ok_body) });
    defer server.stop();
    var client = newClient();
    defer client.deinit();

    for ([_]bool{ false, true }) |repeated| {
        const resp = try sendRef(&client, "a");
        try testing.expect(resp.isOk());
        try testing.expectEqual(repeated, resp.already_sent);
        try testing.expectEqual(@as(i64, 1), resp.numbers.?);
        try testing.expectEqual(@as(usize, 2), resp.blocked_numbers.?.len);
        try testing.expectEqualStrings("96550000002", resp.blocked_numbers.?[0]);
        try testing.expectEqualStrings("96550000003", resp.blocked_numbers.?[1]);
    }
    try testing.expect((try send(&client)).blocked_numbers == null);
}

test "bulk: blocked numbers of all batches are joined" {
    var storage: [1050][16]u8 = undefined;
    var mobiles: [1050][]const u8 = undefined;
    numbers1050(&storage, &mobiles);
    var client = newClient();
    kwtsms.test_batch_delay_ms = 0;
    defer kwtsms.test_batch_delay_ms = null;
    const replies = [_]Reply{ http(200, okBlocked("\"96550000001\"")), http(200, ok_body), http(200, okBlocked("\"96550000401\"")) };
    {
        var server: Server = undefined;
        try server.start("http", &replies);
        defer server.stop();
        const resp = try client.send(&mobiles, "Hello", null);
        try testing.expectEqualStrings("OK", resp.result);
        try testing.expectEqual(@as(usize, 2), resp.blocked_numbers.?.len);
        try testing.expectEqualStrings("96550000001", resp.blocked_numbers.?[0]);
        try testing.expectEqualStrings("96550000401", resp.blocked_numbers.?[1]);
    }
    {
        var server: Server = undefined;
        try server.start("http", &replies);
        defer server.stop();
        const result = try client.sendBulk(&mobiles, "Hello", null);
        defer result.deinit(gpa);
        try testing.expectEqualStrings("OK", result.result);
        try testing.expectEqual(@as(usize, 2), result.blocked_numbers.?.len);
        try testing.expectEqualStrings("96550000401", result.blocked_numbers.?[1]);
    }
}

test "bulk: a fully blocked batch does not stop the rest" {
    var storage: [1050][16]u8 = undefined;
    var mobiles: [1050][]const u8 = undefined;
    numbers1050(&storage, &mobiles);
    var client = newClient();
    kwtsms.test_batch_delay_ms = 0;
    defer kwtsms.test_batch_delay_ms = null;
    var server: Server = undefined;
    try server.start("http", &.{ http(200, ok_body), http(406, blocked_reply), http(200, ok_body) });
    defer server.stop();

    const resp = try client.send(&mobiles, "Hello", null);
    try testing.expectEqualStrings("PARTIAL", resp.result);
    try expectCode("ERR038", resp);
    try testing.expectEqual(@as(usize, 2), resp.batches_accepted.?);
    try testing.expect(resp.failed_batches.isSet(1));
    try testing.expectEqual(@as(usize, 1), resp.failed_batches.count());
    try testing.expectEqual(@as(usize, 3), server.requests());
}

fn expectReused(resp: ApiResponse) !void {
    try expectCode("REFERENCE_REUSED", resp);
    try testing.expectEqualStrings("This client reference was already used for a different message.", resp.description.?);
    try testing.expectEqualStrings("Use a new reference for each new message.", resp.action.?);
}

test "sendWithRef: a finished reference with other content is refused" {
    var server: Server = undefined;
    try server.start("http", &.{ http(200, ok_body), .close });
    defer server.stop();
    var client = newClient();
    defer client.deinit();

    const one: []const []const u8 = &.{"96550000001"};
    try testing.expect((try client.sendWithRef(one, "Hello", null, "a")).isOk());
    try expectReused(try client.sendWithRef(one, "Another code", null, "a"));
    try expectReused(try client.sendWithRef(&.{"96550000002"}, "Hello", null, "a"));
    try expectReused(try client.sendWithRef(one, "Hello", "OTHER", "a"));
    client.test_mode = false;
    try expectReused(try client.sendWithRef(one, "Hello", null, "a"));
    client.test_mode = true;
    // The refusals left the first result in place.
    try testing.expect((try client.sendWithRef(one, "Hello", null, "a")).already_sent);
    try testing.expectEqual(@as(usize, 1), server.requests());

    // The same holds for a reference with an unknown outcome.
    try expectCode("UNKNOWN_OUTCOME", try client.sendWithRef(one, "Hello", null, "b"));
    try expectReused(try client.sendWithRef(one, "Another code", null, "b"));
    try testing.expectEqual(@as(usize, 2), server.requests());
}

test "sendWithRef: number order and duplicates are the same content" {
    var server: Server = undefined;
    try server.start("http", &.{http(200, ok_body)});
    defer server.stop();
    var client = newClient();
    defer client.deinit();

    try testing.expect((try client.sendWithRef(&.{ "96550000001", "96550000002" }, "Hello", null, "a")).isOk());
    const again = try client.sendWithRef(&.{ "96550000002", "+96550000001", "96550000002" }, "Hello", null, "a");
    try testing.expect(again.already_sent);
    try expectReused(try client.sendWithRef(&.{"96550000001"}, "Hello", null, "a"));
    try testing.expectEqual(@as(usize, 1), server.requests());
}

test "sendWithRef: a running reference is compared and never dropped" {
    var release: std.Io.Event = .unset;
    var slow: Server = undefined;
    try slow.start("http", &.{.{ .hold = &release }});
    defer slow.stop();
    var client = newClient();
    defer client.deinit();

    var first: ApiResponse = undefined;
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(c: *KwtSMS, out: *ApiResponse) void {
            out.* = sendRef(c, "a") catch unreachable;
        }
    }.run, .{ &client, &first });
    var joined = false;
    defer if (!joined) {
        release.set(globalIo());
        thread.join();
    };
    while (slow.requests() == 0) try std.Io.sleep(globalIo(), .fromMilliseconds(10), .awake);

    var fast: Server = undefined;
    try fast.start("http", &.{http(200, ok_body)});
    defer fast.stop();
    try expectReused(try client.sendWithRef(&.{"96550000001"}, "Another code", null, "a"));
    var buf: [8]u8 = undefined;
    for (0..1000) |i| _ = try sendRef(&client, try std.fmt.bufPrint(&buf, "{d}", .{i}));
    try expectCode("SEND_IN_PROGRESS", try sendRef(&client, "a"));
    // The oldest finished reference made room instead.
    try testing.expect(!(try sendRef(&client, "0")).already_sent);
    try testing.expectEqual(@as(usize, 1001), fast.requests());

    release.set(globalIo());
    thread.join();
    joined = true;
    try testing.expect(first.isOk());
}

test "send: an API error after batch 1025 keeps the record of the sent batches" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const total = 1027 * 500;
    const mobiles = try a.alloc([]const u8, total);
    for (mobiles, 0..) |*m, i| m.* = try std.fmt.allocPrint(a, "9655{d:0>7}", .{i});
    const replies = try a.alloc(Reply, 1026);
    @memset(replies, http(200, ok_body));
    replies[1025] = http(200, err_body);

    kwtsms.test_batch_delay_ms = 0;
    defer kwtsms.test_batch_delay_ms = null;
    var server: Server = undefined;
    try server.start("http", replies);
    defer server.stop();
    var client = newClient();
    client.allocator = a;

    const resp = try client.send(mobiles, "Hello", null);
    try testing.expectEqualStrings("PARTIAL", resp.result);
    try expectCode("ERR010", resp);
    try testing.expectEqual(@as(usize, 1027), resp.batches.?);
    try testing.expectEqual(@as(usize, 1025), resp.batches_accepted.?);
    try testing.expectEqual(@as(usize, 0), resp.failed_batches.count());
    try testing.expectEqual(@as(usize, 3), resp.batches_not_listed);
    try testing.expectEqual(@as(usize, 1026), server.requests());
}

test "send: a redirect, a null result or a 5xx without an ERR code is unknown" {
    try expectUnknown(http(300, "{\"result\":\"ERROR\",\"code\":\"ERR010\",\"description\":\"x\"}"));
    try expectUnknown(http(307, "{\"result\":\"ERROR\",\"code\":\"ERR010\",\"description\":\"x\"}"));
    try expectUnknown(http(307, "{\"result\":\"OK\",\"msg-id\":\"m1\",\"numbers\":1,\"points-charged\":1,\"balance-after\":9}"));
    try expectUnknown(http(200, "{\"result\":null,\"code\":\"ERR010\"}"));
    try expectUnknown(http(500, "{\"result\":null,\"code\":\"ERR010\"}"));
    try expectUnknown(http(200, "{\"result\":null}"));
    try expectUnknown(http(500, "{\"result\":\"OK\",\"msg-id\":\"m1\",\"numbers\":1,\"points-charged\":1,\"balance-after\":9}"));
    try expectUnknown(http(503, "{\"result\":\"ERROR\",\"code\":\"X1\"}"));
}
