const std = @import("std");
const builtin = @import("builtin");
const errors = @import("errors.zig");
const logger = @import("logger.zig");

const build_options = @import("build_options");

const BASE_URL = "https://www.kwtsms.com/API/";
/// Read by test builds only, to point requests at a local server.
pub var test_base_url: ?[]const u8 = null;
/// Longest wait for the reply to a send.
const send_read_timeout_ms = 30_000;
/// Read by test builds only, to shorten that wait.
pub var test_read_timeout_ms: ?u31 = null;

/// Shuts the socket down when a send gets no reply in time, which ends the blocked read.
/// A socket receive timeout is not usable: std treats the resulting EAGAIN as a bug.
const Watchdog = struct {
    done: std.Io.Event = .unset,
    thread: ?std.Thread = null,

    fn start(self: *Watchdog, stream: std.Io.net.Stream) void {
        if (builtin.single_threaded) return;
        const limit: u31 = if (builtin.is_test) test_read_timeout_ms orelse send_read_timeout_ms else send_read_timeout_ms;
        self.thread = std.Thread.spawn(.{}, run, .{ self, stream, limit }) catch null;
    }

    fn run(self: *Watchdog, stream: std.Io.net.Stream, limit_ms: u31) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(limit_ms), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => stream.shutdown(io, .both) catch {},
            error.Canceled => {},
        };
    }

    /// Must run before the connection is closed.
    fn stop(self: *Watchdog) void {
        const thread = self.thread orelse return;
        self.done.set(std.Io.Threaded.global_single_threaded.io());
        thread.join();
    }
};

/// Library version, from build.zig.zon (read by build.zig at build time).
/// added so kwtSMS can count accounts per integration.
pub const version: []const u8 = build_options.version;
/// The library token sent in every User-Agent.
pub const library_token = "kwtsms-zig/" ++ build_options.version;
/// Longest app token kept, in bytes.
pub const app_token_max = 64;
/// Buffer size that holds any User-Agent built by buildUserAgent.
pub const user_agent_max = app_token_max + 1 + library_token.len;

/// Build the User-Agent "[app token ]kwtsms-zig/<version>" into buf and return it.
/// The token is caller input, so control characters (CR/LF would split the header) and
/// non-ASCII bytes are removed, space runs become '-', leading and trailing '-' are trimmed,
/// and it is cut to 64 bytes. Empty gives the library token only.
/// added for per-integration counts.
pub fn buildUserAgent(buf: *[user_agent_max]u8, app_name: []const u8) []const u8 {
    var n: usize = 0;
    var pending_dash = false;
    for (app_name) |c| {
        if (c == ' ') {
            pending_dash = true;
            continue;
        }
        if (c < 0x20 or c >= 0x7f) continue;
        if (n == 0 and c == '-') continue;
        if (pending_dash and n > 0) {
            if (n == app_token_max) break;
            buf[n] = '-';
            n += 1;
        }
        pending_dash = false;
        if (n == app_token_max) break;
        buf[n] = c;
        n += 1;
    }
    while (n > 0 and buf[n - 1] == '-') n -= 1;
    if (n > 0) {
        buf[n] = ' ';
        n += 1;
    }
    @memcpy(buf[n .. n + library_token.len], library_token);
    return buf[0 .. n + library_token.len];
}

/// Make a POST request to the kwtSMS API with the library User-Agent.
/// Returns the parsed ApiResponse. Never panics.
pub fn apiRequest(
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    json_body: []const u8,
    log_file: ?[]const u8,
) !errors.ApiResponse {
    return apiRequestWithUserAgent(allocator, endpoint, json_body, log_file, library_token);
}

/// Make a POST request to the kwtSMS API, sending user_agent as the User-Agent.
/// Returns the parsed ApiResponse. Never panics.
/// split from apiRequest (its signature is unchanged) to carry the User-Agent.
pub fn apiRequestWithUserAgent(
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    json_body: []const u8,
    log_file: ?[]const u8,
    user_agent: []const u8,
) !errors.ApiResponse {
    // Build full URL
    var url_buf: [256]u8 = undefined;
    const base_url = if (builtin.is_test) test_base_url orelse BASE_URL else BASE_URL;
    const url = std.fmt.bufPrint(&url_buf, "{s}{s}/", .{ base_url, endpoint }) catch {
        return errors.networkError("URL too long");
    };

    // Parse URI
    const uri = std.Uri.parse(url) catch {
        return errors.networkError("Invalid URL");
    };

    // Create HTTP client
    // Zig 0.17 std.http.Client needs an std.Io; the process-wide blocking
    // single-threaded Io keeps the public API unchanged (no Io parameter for callers).
    var client = std.http.Client{ .allocator = allocator, .io = std.Io.Threaded.global_single_threaded.io() };
    defer client.deinit();

    // Open request
    // client.open()/req.wait() became client.request()/req.receiveHead(); redirects are
    // not followed (HTTPS downgrade hardening, same as the 0.13 behaviour for POST).
    var req = client.request(.POST, uri, .{
        .redirect_behavior = .not_allowed,
        // "kwtsms-zig/<version>", prefixed by the app token when given.
        .headers = .{ .user_agent = .{ .override = user_agent } },
        .extra_headers = &.{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Accept", .value = "application/json" },
        },
    }) catch {
        const err_msg = "Network error: could not connect to API";
        logger.writeLog(log_file, endpoint, json_body, "", false, err_msg);
        return errors.networkError(err_msg);
    };
    defer req.deinit();

    // From here on the request may reach the server: a failed send has an unknown outcome.
    // Everything that fails above this line never left, and stays a network error.
    const is_send = std.mem.eql(u8, endpoint, "send");
    var watchdog: Watchdog = .{};
    defer watchdog.stop(); // runs before req.deinit()
    if (is_send) watchdog.start(req.connection.?.stream_reader.stream);

    // Send body
    // send()/writer()/finish() became sendBody() + a body writer + end().
    req.transfer_encoding = .{ .content_length = json_body.len };
    var send_buf: [1024]u8 = undefined;
    var body_writer = req.sendBody(&send_buf) catch {
        return failed(is_send, log_file, endpoint, json_body, "Failed to send request");
    };
    body_writer.writer.writeAll(json_body) catch {
        return failed(is_send, log_file, endpoint, json_body, "Failed to write request body");
    };
    body_writer.end() catch {
        return failed(is_send, log_file, endpoint, json_body, "Failed to finish request");
    };
    req.connection.?.flush() catch {
        return failed(is_send, log_file, endpoint, json_body, "Failed to finish request");
    };

    // Wait for response
    var redirect_buf: [4096]u8 = undefined;
    var response = req.receiveHead(&redirect_buf) catch {
        return failed(is_send, log_file, endpoint, json_body, "Request timed out or failed");
    };
    const status = @backingInt(response.head.status);

    // Read response body (owned by the returned ApiResponse via raw_body)
    var transfer_buf: [64]u8 = undefined;
    const body_reader = response.reader(&transfer_buf);
    const body = body_reader.allocRemaining(allocator, .limited(1024 * 1024)) catch {
        return failed(is_send, log_file, endpoint, json_body, "Failed to read response body");
    };

    if (is_send and !isClearSendReply(status, body)) {
        allocator.free(body);
        return failed(true, log_file, endpoint, json_body, "No clear result in the reply");
    }

    // Note: body is NOT freed here. It is stored in ApiResponse.raw_body and all
    // parsed string fields (result, code, description, msg_id) point into it.
    var resp = parseResponse(body, log_file, endpoint, json_body);
    if (is_send and resp.isOk()) resp.blocked_numbers = parseBlockedNumbers(allocator, body);
    return resp;
}

/// The "blocked-numbers" array of a reply, or null when there is none. The slice is
/// allocated; the numbers point into body. Out of memory gives null, so that an accepted
/// send is never turned into an error.
pub fn parseBlockedNumbers(allocator: std.mem.Allocator, body: []const u8) ?[]const []const u8 {
    const needle = "\"blocked-numbers\":";
    const idx = std.mem.indexOf(u8, body, needle) orelse return null;
    const rest = std.mem.trimStart(u8, body[idx + needle.len ..], " \t\r\n");
    if (rest.len == 0 or rest[0] != '[') return null;
    const end = std.mem.indexOfScalar(u8, rest, ']') orelse return null;

    var numbers: std.ArrayList([]const u8) = .empty;
    defer numbers.deinit(allocator);
    // Every second part is between quotes.
    var parts = std.mem.splitScalar(u8, rest[1..end], '"');
    _ = parts.next();
    while (parts.next()) |number| {
        numbers.append(allocator, number) catch return null;
        _ = parts.next();
    }
    if (numbers.items.len == 0) return null;
    return numbers.toOwnedSlice(allocator) catch null;
}

/// Log a failed request and build its response.
fn failed(
    is_send: bool,
    log_file: ?[]const u8,
    endpoint: []const u8,
    json_body: []const u8,
    description: []const u8,
) errors.ApiResponse {
    logger.writeLog(log_file, endpoint, json_body, "", false, description);
    return if (is_send) errors.unknownOutcome(description) else errors.networkError(description);
}

/// True when the reply to a send says what happened: an ERR code that does not claim OK,
/// or an OK or ERROR result below HTTP 500. A redirect or a null result says nothing.
fn isClearSendReply(status: u16, body: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, body, .{}) catch return false;
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |o| o,
        else => return false,
    };
    if (status >= 300 and status < 400) return false;
    const reported = object.get("result");
    if (reported) |r| {
        if (r == .null) return false;
    }
    const says_ok = if (reported) |r| r == .string and std.mem.eql(u8, r.string, "OK") else false;
    if (object.get("code")) |code| {
        if (!says_ok and code == .string and std.mem.startsWith(u8, code.string, "ERR")) return true;
    }
    const result = reported orelse return false;
    if (result != .string or status >= 500) return false;
    return std.mem.eql(u8, result.string, "OK") or std.mem.eql(u8, result.string, "ERROR");
}

/// Parse a JSON response body into an ApiResponse.
pub fn parseResponse(
    body: []const u8,
    log_file: ?[]const u8,
    endpoint: []const u8,
    request_body: []const u8,
) errors.ApiResponse {
    // Validate JSON structure before manual parsing.
    // H4 fix: call deinit() to free the parsed tree instead of discarding it.
    var parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, body, .{}) catch {
        logger.writeLog(log_file, endpoint, request_body, body, false, "Invalid JSON response");
        return errors.networkError("Invalid JSON response from API");
    };
    parsed.deinit();

    var resp = errors.ApiResponse{
        .result = "ERROR",
        .raw_body = body,
    };

    // Extract "result" field
    if (jsonGetString(body, "result")) |result_val| {
        resp.result = result_val;
    }

    // Extract common fields
    resp.code = jsonGetString(body, "code");
    resp.description = jsonGetString(body, "description");
    resp.msg_id = jsonGetString(body, "msg-id");

    // Extract numeric fields
    resp.numbers = jsonGetInt(body, "numbers");
    // prefer *-exact credit fields: the *-exact field wins when present and numeric, else the plain field
    resp.points_charged = jsonGetFloat(body, "points-charged-exact") orelse jsonGetFloat(body, "points-charged"); // jsonGetInt -> jsonGetFloat, keep decimal credits
    resp.balance_after = jsonGetFloat(body, "balance-after-exact") orelse jsonGetFloat(body, "balance-after");
    resp.unix_timestamp = jsonGetInt(body, "unix-timestamp");
    resp.available = jsonGetFloat(body, "available-exact") orelse jsonGetFloat(body, "available");
    resp.purchased = jsonGetFloat(body, "purchased-exact") orelse jsonGetFloat(body, "purchased");

    // Enrich errors with action
    errors.enrichError(&resp);

    const ok = resp.isOk();
    logger.writeLog(log_file, endpoint, request_body, body, ok, if (!ok) resp.description else null);

    return resp;
}

// Simple JSON field extraction helpers (avoid full parsing overhead for known fields)

fn jsonGetString(json: []const u8, key: []const u8) ?[]const u8 {
    // Search for "key":"value" or "key": "value" (handles optional whitespace)
    var search_buf: [128]u8 = undefined;
    const needle = std.fmt.bufPrint(&search_buf, "\"{s}\":", .{key}) catch return null;

    const idx = std.mem.indexOf(u8, json, needle) orelse return null;
    var start = idx + needle.len;

    // Skip whitespace after colon
    while (start < json.len and (json[start] == ' ' or json[start] == '\t')) : (start += 1) {}

    // Expect opening quote
    if (start >= json.len or json[start] != '"') return null;
    start += 1;

    const value_end = std.mem.indexOfPos(u8, json, start, "\"") orelse return null;
    return json[start..value_end];
}

fn jsonGetInt(json: []const u8, key: []const u8) ?i64 {
    var search_buf: [128]u8 = undefined;
    const needle = std.fmt.bufPrint(&search_buf, "\"{s}\":", .{key}) catch return null;

    const idx = std.mem.indexOf(u8, json, needle) orelse return null;
    var start = idx + needle.len;

    // Skip whitespace
    while (start < json.len and (json[start] == ' ' or json[start] == '\t')) : (start += 1) {}
    if (start >= json.len or json[start] == '"') return null; // It's a string, not a number

    // Find end of number
    var end = start;
    while (end < json.len and (json[end] >= '0' and json[end] <= '9' or json[end] == '-')) : (end += 1) {}

    return std.fmt.parseInt(i64, json[start..end], 10) catch null;
}

fn jsonGetFloat(json: []const u8, key: []const u8) ?f64 {
    var search_buf: [128]u8 = undefined;
    const needle = std.fmt.bufPrint(&search_buf, "\"{s}\":", .{key}) catch return null;

    const idx = std.mem.indexOf(u8, json, needle) orelse return null;
    var start = idx + needle.len;

    // Skip whitespace
    while (start < json.len and (json[start] == ' ' or json[start] == '\t')) : (start += 1) {}
    if (start >= json.len or json[start] == '"') return null;

    // Find end of number
    var end = start;
    while (end < json.len and (json[end] >= '0' and json[end] <= '9' or json[end] == '-' or json[end] == '.')) : (end += 1) {}

    return std.fmt.parseFloat(f64, json[start..end]) catch null;
}

/// Write s as a JSON string value (no surrounding quotes). Escapes special chars.
/// H3 fix: prevents JSON injection via user-controlled credential/message fields.
fn writeJsonEscaped(writer: anytype, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            // Other control chars not already matched above
            0x00...0x08, 0x0B...0x0C, 0x0E...0x1F => try writer.print("\\u{X:0>4}", .{@as(u32, c)}),
            else => try writer.writeByte(c),
        }
    }
}

/// Build a JSON request body for sending to the API.
/// H3 fix: all user-supplied strings are JSON-escaped to prevent injection.
pub fn buildSendBody(
    buf: []u8,
    username: []const u8,
    password: []const u8,
    sender: []const u8,
    mobile: []const u8,
    message: []const u8,
    test_mode: bool,
) ?[]const u8 {
    // std.io.fixedBufferStream removed; std.Io.Writer.fixed
    var fbs = std.Io.Writer.fixed(buf);
    const w = &fbs;
    w.writeAll("{\"username\":\"") catch return null;
    writeJsonEscaped(w, username) catch return null;
    w.writeAll("\",\"password\":\"") catch return null;
    writeJsonEscaped(w, password) catch return null;
    w.writeAll("\",\"sender\":\"") catch return null;
    writeJsonEscaped(w, sender) catch return null;
    w.writeAll("\",\"mobile\":\"") catch return null;
    writeJsonEscaped(w, mobile) catch return null;
    w.writeAll("\",\"message\":\"") catch return null;
    writeJsonEscaped(w, message) catch return null;
    w.writeAll("\",\"test\":\"") catch return null;
    w.writeAll(if (test_mode) "1" else "0") catch return null;
    w.writeAll("\"}") catch return null;
    return fbs.buffered();
}

/// Build a JSON request body for auth-only endpoints (balance, senderid, coverage).
/// H3 fix: credentials are JSON-escaped.
pub fn buildAuthBody(
    buf: []u8,
    username: []const u8,
    password: []const u8,
) ?[]const u8 {
    // std.io.fixedBufferStream removed; std.Io.Writer.fixed
    var fbs = std.Io.Writer.fixed(buf);
    const w = &fbs;
    w.writeAll("{\"username\":\"") catch return null;
    writeJsonEscaped(w, username) catch return null;
    w.writeAll("\",\"password\":\"") catch return null;
    writeJsonEscaped(w, password) catch return null;
    w.writeAll("\"}") catch return null;
    return fbs.buffered();
}

/// Build a JSON request body for validate endpoint.
/// H3 fix: credentials are JSON-escaped.
pub fn buildValidateBody(
    buf: []u8,
    username: []const u8,
    password: []const u8,
    mobile: []const u8,
) ?[]const u8 {
    // std.io.fixedBufferStream removed; std.Io.Writer.fixed
    var fbs = std.Io.Writer.fixed(buf);
    const w = &fbs;
    w.writeAll("{\"username\":\"") catch return null;
    writeJsonEscaped(w, username) catch return null;
    w.writeAll("\",\"password\":\"") catch return null;
    writeJsonEscaped(w, password) catch return null;
    w.writeAll("\",\"mobile\":\"") catch return null;
    writeJsonEscaped(w, mobile) catch return null;
    w.writeAll("\"}") catch return null;
    return fbs.buffered();
}

/// Build a JSON request body for status/dlr endpoint.
/// H3 fix: credentials are JSON-escaped.
pub fn buildMsgIdBody(
    buf: []u8,
    username: []const u8,
    password: []const u8,
    msg_id: []const u8,
) ?[]const u8 {
    // std.io.fixedBufferStream removed; std.Io.Writer.fixed
    var fbs = std.Io.Writer.fixed(buf);
    const w = &fbs;
    w.writeAll("{\"username\":\"") catch return null;
    writeJsonEscaped(w, username) catch return null;
    w.writeAll("\",\"password\":\"") catch return null;
    writeJsonEscaped(w, password) catch return null;
    w.writeAll("\",\"msgid\":\"") catch return null;
    writeJsonEscaped(w, msg_id) catch return null;
    w.writeAll("\"}") catch return null;
    return fbs.buffered();
}

// -- Tests --
// buildSendBody tests pass the mobile through unchanged, so they use the
// 965XXXXXXXX placeholder instead of a real-looking number.
const tn = @import("test_number");

test "jsonGetString: extracts string value" {
    const json = "{\"result\":\"OK\",\"msg-id\":\"abc123\"}";
    try std.testing.expectEqualStrings("OK", jsonGetString(json, "result").?);
    try std.testing.expectEqualStrings("abc123", jsonGetString(json, "msg-id").?);
}

test "jsonGetString: returns null for missing key" {
    const json = "{\"result\":\"OK\"}";
    try std.testing.expect(jsonGetString(json, "missing") == null);
}

test "jsonGetInt: extracts integer value" {
    const json = "{\"numbers\":5,\"points-charged\":3}";
    try std.testing.expectEqual(@as(i64, 5), jsonGetInt(json, "numbers").?);
    try std.testing.expectEqual(@as(i64, 3), jsonGetInt(json, "points-charged").?);
}

// offline: a decimal points-charged is kept by the float reader
test "points-charged: decimal value is kept" {
    const json = "{\"result\":\"OK\",\"numbers\":1,\"points-charged\":1.5,\"balance-after\":10.5}";
    try std.testing.expectEqual(@as(f64, 1.5), jsonGetFloat(json, "points-charged").?);
}

test "jsonGetFloat: extracts float value" {
    const json = "{\"balance-after\":150.5,\"available\":200.0}";
    try std.testing.expectApproxEqAbs(@as(f64, 150.5), jsonGetFloat(json, "balance-after").?, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 200.0), jsonGetFloat(json, "available").?, 0.01);
}

test "buildAuthBody: creates valid JSON" {
    var buf: [512]u8 = undefined;
    const body = buildAuthBody(&buf, "user", "pass").?;
    try std.testing.expect(std.mem.indexOf(u8, body, "\"username\":\"user\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"password\":\"pass\"") != null);
}

test "buildAuthBody: JSON-escapes quotes in credentials" {
    var buf: [512]u8 = undefined;
    // A credential containing a double quote must be escaped, not break JSON structure
    const body = buildAuthBody(&buf, "user\"name", "pa\\ss").?;
    try std.testing.expect(std.mem.indexOf(u8, body, "\\\"") != null); // escaped quote present
    try std.testing.expect(std.mem.indexOf(u8, body, "user\"name") == null); // raw quote absent
    try std.testing.expect(std.mem.indexOf(u8, body, "\\\\") != null); // escaped backslash present
}

test "buildSendBody: creates valid JSON" {
    var buf: [4096]u8 = undefined;
    const body = buildSendBody(&buf, "user", "pass", "KWT-SMS", tn.placeholder, "Hello", false).?;
    try std.testing.expect(std.mem.indexOf(u8, body, "\"test\":\"0\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"mobile\":\"" ++ tn.placeholder ++ "\"") != null);
}

test "buildSendBody: test mode sets test=1" {
    var buf: [4096]u8 = undefined;
    const body = buildSendBody(&buf, "user", "pass", "KWT-SMS", tn.placeholder, "Hello", true).?;
    try std.testing.expect(std.mem.indexOf(u8, body, "\"test\":\"1\"") != null);
}

test "buildSendBody: JSON-escapes message content" {
    var buf: [4096]u8 = undefined;
    // A message with a double quote must be escaped
    const body = buildSendBody(&buf, "u", "p", "S", tn.placeholder, "Hello \"World\"", false).?;
    try std.testing.expect(std.mem.indexOf(u8, body, "Hello \\\"World\\\"") != null);
    // Raw unescaped quotes must not appear inside the message value
    try std.testing.expect(std.mem.indexOf(u8, body, "Hello \"World\"") == null);
}

test "buildSendBody: returns null when buffer too small" {
    var buf: [10]u8 = undefined;
    const body = buildSendBody(&buf, "user", "pass", "KWT-SMS", tn.placeholder, "Hello", false);
    try std.testing.expect(body == null);
}

test "parseResponse: parses OK send response" {
    const body = "{\"result\":\"OK\",\"msg-id\":\"abc123\",\"numbers\":1,\"points-charged\":1,\"balance-after\":150,\"unix-timestamp\":1684763355}";
    const resp = parseResponse(body, null, "send", "{}");
    try std.testing.expect(resp.isOk());
    try std.testing.expectEqualStrings("abc123", resp.msg_id.?);
    try std.testing.expectEqual(@as(i64, 1), resp.numbers.?);
}

test "parseResponse: parses ERROR response with enrichment" {
    const body = "{\"result\":\"ERROR\",\"code\":\"ERR003\",\"description\":\"Authentication error\"}";
    const resp = parseResponse(body, null, "send", "{}");
    try std.testing.expect(resp.isError());
    try std.testing.expect(resp.action != null);
}

// prefer *-exact credit fields
test "parseResponse: send answer prefers points-charged-exact and balance-after-exact" {
    const body = "{\"result\":\"OK\",\"msg-id\":\"e0ee\",\"numbers\":1,\"points-charged\":3,\"balance-after\":44,\"unix-timestamp\":1796814663,\"points-charged-exact\":2.5,\"balance-after-exact\":44.5}";
    const resp = parseResponse(body, null, "send", "{}");
    try std.testing.expectEqual(@as(f64, 2.5), resp.points_charged.?);
    try std.testing.expectEqual(@as(f64, 44.5), resp.balance_after.?);
}

// prefer *-exact credit fields
test "parseResponse: balance answer prefers available-exact and purchased-exact" {
    const body = "{\"result\":\"OK\",\"available\":44,\"purchased\":0,\"available-exact\":44.5,\"purchased-exact\":0}";
    const resp = parseResponse(body, null, "balance", "{}");
    try std.testing.expectEqual(@as(f64, 44.5), resp.available.?);
    try std.testing.expectEqual(@as(f64, 0.0), resp.purchased.?);
}

// prefer *-exact credit fields
test "parseResponse: answers without *-exact keys keep the plain values" {
    const body = "{\"result\":\"OK\",\"numbers\":1,\"points-charged\":3,\"balance-after\":44,\"available\":44,\"purchased\":100}";
    const resp = parseResponse(body, null, "send", "{}");
    try std.testing.expectEqual(@as(f64, 3.0), resp.points_charged.?);
    try std.testing.expectEqual(@as(f64, 44.0), resp.balance_after.?);
    try std.testing.expectEqual(@as(f64, 44.0), resp.available.?);
    try std.testing.expectEqual(@as(f64, 100.0), resp.purchased.?);
}

test "parseResponse: unknown error code has no action" {
    const body = "{\"result\":\"ERROR\",\"code\":\"ERR999\",\"description\":\"Unknown\"}";
    const resp = parseResponse(body, null, "send", "{}");
    try std.testing.expect(resp.isError());
    try std.testing.expect(resp.action == null);
}

test "writeJsonEscaped: escapes double quote" {
    var buf: [64]u8 = undefined;
    // std.io.fixedBufferStream removed; std.Io.Writer.fixed
    var fbs = std.Io.Writer.fixed(&buf);
    try writeJsonEscaped(&fbs, "say \"hi\"");
    try std.testing.expectEqualStrings("say \\\"hi\\\"", fbs.buffered());
}

test "writeJsonEscaped: escapes backslash" {
    var buf: [64]u8 = undefined;
    // std.io.fixedBufferStream removed; std.Io.Writer.fixed
    var fbs = std.Io.Writer.fixed(&buf);
    try writeJsonEscaped(&fbs, "C:\\path");
    try std.testing.expectEqualStrings("C:\\\\path", fbs.buffered());
}

test "writeJsonEscaped: escapes newline" {
    var buf: [64]u8 = undefined;
    // std.io.fixedBufferStream removed; std.Io.Writer.fixed
    var fbs = std.Io.Writer.fixed(&buf);
    try writeJsonEscaped(&fbs, "line1\nline2");
    try std.testing.expectEqualStrings("line1\\nline2", fbs.buffered());
}

test "writeJsonEscaped: passes through safe characters" {
    var buf: [64]u8 = undefined;
    // std.io.fixedBufferStream removed; std.Io.Writer.fixed
    var fbs = std.Io.Writer.fixed(&buf);
    try writeJsonEscaped(&fbs, "hello world 123");
    try std.testing.expectEqualStrings("hello world 123", fbs.buffered());
}
