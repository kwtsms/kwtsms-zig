const std = @import("std");

/// Write a JSONL log entry. Never crashes the main flow.
/// Fields: ts (UTC ISO-8601), endpoint, request (password masked), response, ok, error.
pub fn writeLog(
    log_file: ?[]const u8,
    endpoint: []const u8,
    request_body: []const u8,
    response_body: []const u8,
    ok: bool,
    err_msg: ?[]const u8,
) void {
    const path = log_file orelse return;
    if (path.len == 0) return;

    writeLogInner(path, endpoint, request_body, response_body, ok, err_msg) catch {
        // Logging must never crash the main flow
    };
}

fn writeLogInner(
    path: []const u8,
    endpoint: []const u8,
    request_body: []const u8,
    response_body: []const u8,
    ok: bool,
    err_msg: ?[]const u8,
) !void {
    // file IO moved to Io.Dir/Io.File (io argument); append = seek the writer to the current length,
    // process-wide blocking Io keeps writeLog's signature.
    const io = std.Io.Threaded.global_single_threaded.io();
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
    defer file.close(io);
    const file_len = try file.length(io);

    var buf: [64]u8 = undefined;
    const ts = getUtcTimestamp(&buf);

    // The request is written in 2 parts around the password: no buffer, so no request is too large to mask.
    const secret = passwordValue(request_body);

    // File.writer(io, buffer) replaces file.writer(); flush before close.
    var fw_buf: [1024]u8 = undefined;
    var fw = file.writer(io, &fw_buf);
    try fw.seekTo(file_len);
    const writer = &fw.interface;
    try writer.print("{{\"ts\":\"{s}\",\"endpoint\":\"{s}\",\"request\":{s}{s}{s},\"response\":{s},\"ok\":{},\"error\":", .{
        ts,
        endpoint,
        request_body[0..secret.start],
        if (secret.found) "***" else "",
        request_body[secret.end..],
        if (response_body.len > 0) response_body else "null",
        ok,
    });

    // M1 fix: properly JSON-quote the error string so the output is valid JSONL.
    // Previously written as bare text, breaking any downstream JSONL parser.
    if (err_msg) |e| {
        try writer.writeByte('"');
        try writeJsonEscaped(writer, e);
        try writer.writeByte('"');
    } else {
        try writer.writeAll("null");
    }

    try writer.writeAll("}\n");
    try writer.flush();
}

/// Write s as a JSON string value (no surrounding quotes). Escapes special chars.
fn writeJsonEscaped(writer: anytype, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x00...0x08, 0x0B...0x0C, 0x0E...0x1F => try writer.print("\\u{X:0>4}", .{@as(u32, c)}),
            else => try writer.writeByte(c),
        }
    }
}

fn getUtcTimestamp(buf: []u8) []const u8 {
    // std.time.timestamp removed; Io.Clock.real
    const epoch = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toSeconds();
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(epoch) };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();

    const result = std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,
        @as(u32, @backingInt(md.month)) + 1,
        @as(u32, md.day_index) + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    }) catch return "1970-01-01T00:00:00Z";

    return result;
}

const Secret = struct { start: usize, end: usize, found: bool };

/// Position of the password value in a JSON request body. A quotation mark inside the password is escaped (\\") and
/// does not end it. Without a closing quotation mark all the rest counts as the password.
fn passwordValue(body: []const u8) Secret {
    const needle = "\"password\":\"";
    const at = std.mem.indexOf(u8, body, needle) orelse return .{ .start = body.len, .end = body.len, .found = false };
    const start = at + needle.len;
    var end = start;
    while (end < body.len and body[end] != '"') : (end += 1) {
        if (body[end] == '\\') end += 1;
    }
    return .{ .start = start, .end = @min(end, body.len), .found = true };
}

// -- Tests --
/// Log one request to a file and give the text of the file back.
fn loggedRequest(path: []const u8, body: []const u8) ![]u8 {
    writeLog(path, "send", body, "{}", true, null);
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(64 * 1024));
}

test "writeLog: the password is masked, the rest stays" {
    const path = "/tmp/kwtsms_test_logger_mask";
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, path) catch {};
    const text = try loggedRequest(path, "{\"username\":\"user\",\"password\":\"secret123\",\"test\":\"1\"}");
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "{\"username\":\"user\",\"password\":\"***\",\"test\":\"1\"}") != null);
}

test "writeLog: a request without a password stays as it is" {
    const path = "/tmp/kwtsms_test_logger_nopass";
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, path) catch {};
    const text = try loggedRequest(path, "{\"username\":\"user\"}");
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"request\":{\"username\":\"user\"},") != null);
}

test "writeLog: a quotation mark or a backslash in the password does not show the rest of it" {
    const path = "/tmp/kwtsms_test_logger_quote";
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, path) catch {};
    const text = try loggedRequest(path, "{\"password\":\"ab\\\"tail\\\\\",\"mobile\":\"1\"}");
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "tail") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"***\",\"mobile\":\"1\"}") != null);
}

test "writeLog: the password is masked in a request of any size" {
    const path = "/tmp/kwtsms_test_logger_large";
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, path) catch {};
    const head = "{\"username\":\"user\",\"password\":\"supersecretpassword\",\"mobile\":\"";
    const digits: [20000]u8 = @splat('9');
    const body = head ++ digits ++ "\"}";
    const text = try loggedRequest(path, body);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "supersecretpassword") == null);
    try std.testing.expect(text.len > 20000);
}

test "getUtcTimestamp: returns valid format" {
    var buf: [64]u8 = undefined;
    const ts = getUtcTimestamp(&buf);
    try std.testing.expect(ts.len > 0);
    try std.testing.expect(ts[ts.len - 1] == 'Z');
    try std.testing.expect(ts[4] == '-');
}

test "writeLog: does not crash with null path" {
    writeLog(null, "send", "{}", "{}", true, null);
}

test "writeLog: does not crash with empty path" {
    writeLog("", "send", "{}", "{}", true, null);
}

test "writeLog: error field is valid JSON (quoted string)" {
    // M1 fix verification: error messages must be JSON-quoted, not bare text.
    const tmp_path = "/tmp/kwtsms_test_logger_jsonl";
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, tmp_path) catch {};

    writeLog(tmp_path, "send", "{}", "{}", false, "Authentication error, check credentials");

    // Read the log and verify it contains a properly quoted error field
    const allocator = std.testing.allocator;
    const content = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, tmp_path, allocator, .limited(4096));
    defer allocator.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "\"error\":\"Authentication error") != null);
    // Must NOT be bare text (old bug: "error":Authentication error...)
    try std.testing.expect(std.mem.indexOf(u8, content, "\"error\":Authentication") == null);
}

test "writeLog: error field with special chars is properly escaped" {
    // M1 fix: error messages containing quotes must be escaped
    const tmp_path = "/tmp/kwtsms_test_logger_escape";
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, tmp_path) catch {};

    writeLog(tmp_path, "send", "{}", "{}", false, "Error: \"invalid\" response");

    const allocator = std.testing.allocator;
    const content = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, tmp_path, allocator, .limited(4096));
    defer allocator.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "\\\"invalid\\\"") != null);
}

test "writeLog: null error field writes null" {
    const tmp_path = "/tmp/kwtsms_test_logger_null_err";
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, tmp_path) catch {};

    writeLog(tmp_path, "balance", "{}", "{}", true, null);

    const allocator = std.testing.allocator;
    const content = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, tmp_path, allocator, .limited(4096));
    defer allocator.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "\"error\":null") != null);
}
