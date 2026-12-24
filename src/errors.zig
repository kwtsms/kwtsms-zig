const std = @import("std");

/// 28 documented kwtSMS API error codes mapped to developer-friendly action messages.
/// ERR014-ERR018 are gaps in the official API documentation and are intentionally omitted.
pub const ApiErrorEntry = struct {
    code: []const u8,
    action: []const u8,
};

pub const api_errors = [_]ApiErrorEntry{
    .{ .code = "ERR001", .action = "API is disabled on this account. Enable it at kwtsms.com -> Account -> API." },
    .{ .code = "ERR002", .action = "A required parameter is missing. Check that username, password, sender, mobile, and message are all provided." },
    .{ .code = "ERR003", .action = "Wrong API username or password. Check KWTSMS_USERNAME and KWTSMS_PASSWORD. These are your API credentials, not your account mobile number." },
    .{ .code = "ERR004", .action = "This account does not have API access. Contact kwtSMS support to enable it." },
    .{ .code = "ERR005", .action = "This account is blocked. Contact kwtSMS support." },
    // ERR006 and ERR025 examples use the 965XXXXXXXX placeholder, the old sample belongs to a real person.
    .{ .code = "ERR006", .action = "No valid phone numbers. Make sure each number includes the country code (e.g., 965XXXXXXXX for Kuwait, not XXXXXXXX)." },
    .{ .code = "ERR007", .action = "Too many numbers in a single request (maximum 200). Split into smaller batches." },
    .{ .code = "ERR008", .action = "This sender ID is banned or not found. Sender IDs are case sensitive (\"Kuwait\" is not the same as \"KUWAIT\"). Check your registered sender IDs at kwtsms.com." },
    .{ .code = "ERR009", .action = "Message is empty. Provide a non-empty message text." },
    .{ .code = "ERR010", .action = "Account balance is zero. Recharge credits at kwtsms.com." },
    .{ .code = "ERR011", .action = "Insufficient balance for this send. Buy more credits at kwtsms.com." },
    .{ .code = "ERR012", .action = "Message is too long (over 7 SMS pages). Shorten your message." },
    .{ .code = "ERR013", .action = "Send queue is full (1000 messages). Wait a moment and try again." },
    .{ .code = "ERR019", .action = "No delivery reports found for this message." },
    .{ .code = "ERR020", .action = "Message ID does not exist. Make sure you saved the msg-id from the send response." },
    .{ .code = "ERR021", .action = "No delivery report available for this message yet." },
    .{ .code = "ERR022", .action = "Delivery reports are not ready yet. Try again after 24 hours." },
    .{ .code = "ERR023", .action = "Unknown delivery report error. Contact kwtSMS support." },
    .{ .code = "ERR024", .action = "Your IP address is not in the API whitelist. Add it at kwtsms.com -> Account -> API -> IP Lockdown, or disable IP lockdown." },
    .{ .code = "ERR025", .action = "Invalid phone number. Make sure the number includes the country code (e.g., 965XXXXXXXX for Kuwait, not XXXXXXXX)." },
    .{ .code = "ERR026", .action = "This country is not activated on your account. Contact kwtSMS support to enable the destination country." },
    .{ .code = "ERR027", .action = "HTML tags are not allowed in the message. Remove any HTML content and try again." },
    // ERR028 is opt-in per account with a per-account window, not a fixed 15 s.
    .{ .code = "ERR028", .action = "Sent to the same number too soon. Duplicate SMS protection is on for this account, so the whole request was rejected and nothing was charged. Wait for the account's window (10 seconds by default) before resending." },
    .{ .code = "ERR029", .action = "Message ID does not exist or is incorrect." },
    .{ .code = "ERR030", .action = "Message is stuck in the send queue with an error. Delete it at kwtsms.com -> Queue to recover credits." },
    .{ .code = "ERR031", .action = "Message rejected: bad language detected." },
    .{ .code = "ERR032", .action = "Message rejected: spam detected." },
    .{ .code = "ERR033", .action = "No active coverage found. Contact kwtSMS support." },
    // ERR034-ERR036 added from the API documentation (#sec-errors).
    .{ .code = "ERR034", .action = "Your IP is a banned proxy or VPN. Send from a normal connection." },
    .{ .code = "ERR035", .action = "Daily international SMS limit reached." },
    .{ .code = "ERR036", .action = "Emoji are not supported." },
    // ERR037 added (HTTPS required).
    .{ .code = "ERR037", .action = "HTTPS required. Use https://www.kwtsms.com/API/ (HTTPS). Plain http is refused from 2027-01-01." },
    .{ .code = "ERR038", .action = "The number does not accept SMS from kwtSMS. Nothing was charged. Do not send to this number again." },
};

/// Look up the action message for a given error code.
/// Returns null if the code is not in the known error table.
pub fn getAction(code: []const u8) ?[]const u8 {
    for (api_errors) |entry| {
        if (std.mem.eql(u8, entry.code, code)) {
            return entry.action;
        }
    }
    return null;
}

/// Set of batch numbers of a send to more than 200 numbers: index 0 is batch 1.
pub const BatchSet = std.StaticBitSet(1024);

/// Result type for all API responses.
pub const ApiResponse = struct {
    result: []const u8,
    code: ?[]const u8 = null,
    description: ?[]const u8 = null,
    action: ?[]const u8 = null,
    // Send fields
    msg_id: ?[]const u8 = null,
    numbers: ?i64 = null,
    points_charged: ?f64 = null, // ?i64 -> ?f64, keep decimal credits
    balance_after: ?f64 = null,
    unix_timestamp: ?i64 = null,
    /// Numbers that got no SMS and cost nothing because their owner blocked them, or null.
    /// The slice is allocated with the client's allocator (free the slice only); after send()
    /// to up to 200 numbers or a repeated reference the numbers point into raw_body.
    blocked_numbers: ?[]const []const u8 = null,
    // Balance fields
    available: ?f64 = null,
    purchased: ?f64 = null,
    // Validate fields (stored as raw JSON strings for flexibility)
    raw_body: ?[]const u8 = null,
    /// Set when a client reference returned an earlier OK result and nothing was sent.
    already_sent: bool = false,
    /// 1-based batch number of an item in BulkSendResult.batch_errors.
    batch: ?usize = null,
    // send() to more than 200 numbers: what happened to each batch of 200.
    batches: ?usize = null,
    batches_accepted: ?usize = null,
    /// Batches that got no clear answer. They may have been accepted.
    unanswered_batches: BatchSet = .empty,
    /// Batches that were refused or never sent.
    failed_batches: BatchSet = .empty,
    /// Batches past the capacity of the two sets (1024): they are in neither of them, whatever happened to them.
    batches_not_listed: usize = 0,

    pub fn isOk(self: ApiResponse) bool {
        return std.mem.eql(u8, self.result, "OK");
    }

    pub fn isError(self: ApiResponse) bool {
        return std.mem.eql(u8, self.result, "ERROR");
    }
};

/// What to do after a send that may or may not have been accepted.
pub const unknown_outcome_action = "The message may have been accepted. Check the Sending Queue or message reports in your kwtSMS account before you send it again.";

/// Create the response for a send that got no clear answer.
pub fn unknownOutcome(description: []const u8) ApiResponse {
    return .{
        .result = "ERROR",
        .code = "UNKNOWN_OUTCOME",
        .description = description,
        .action = unknown_outcome_action,
    };
}

/// Enrich an error response with an action field.
pub fn enrichError(response: *ApiResponse) void {
    if (response.code) |code| {
        if (getAction(code)) |action| {
            response.action = action;
        }
    }
}

/// Create a local error response (for pre-validation failures).
pub fn makeError(code: []const u8, description: []const u8) ApiResponse {
    var resp = ApiResponse{
        .result = "ERROR",
        .code = code,
        .description = description,
    };
    enrichError(&resp);
    return resp;
}

/// Create a network error response.
pub fn networkError(description: []const u8) ApiResponse {
    return ApiResponse{
        .result = "ERROR",
        .code = "NETWORK",
        .description = description,
        .action = "Check your network connection and try again.",
    };
}

// -- Tests --
test "getAction returns action for known codes" {
    const action = getAction("ERR003");
    try std.testing.expect(action != null);
    try std.testing.expect(std.mem.indexOf(u8, action.?, "Wrong API username") != null);
}

test "getAction: ERR038 text" {
    try std.testing.expectEqualStrings("The number does not accept SMS from kwtSMS. Nothing was charged. Do not send to this number again.", getAction("ERR038").?);
}

test "getAction returns null for unknown codes" {
    const action = getAction("ERR999");
    try std.testing.expect(action == null);
}

test "enrichError adds action to response" {
    var resp = ApiResponse{
        .result = "ERROR",
        .code = "ERR010",
        .description = "Balance is zero",
    };
    enrichError(&resp);
    try std.testing.expect(resp.action != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.action.?, "kwtsms.com") != null);
}

test "enrichError does not crash on unknown code" {
    var resp = ApiResponse{
        .result = "ERROR",
        .code = "ERR999",
        .description = "Unknown error",
    };
    enrichError(&resp);
    try std.testing.expect(resp.action == null);
}

test "makeError creates error with action" {
    const resp = makeError("ERR009", "Message is empty");
    try std.testing.expect(resp.isError());
    try std.testing.expect(resp.action != null);
}

test "networkError creates network error" {
    const resp = networkError("Connection refused");
    try std.testing.expect(resp.isError());
    try std.testing.expect(std.mem.eql(u8, resp.code.?, "NETWORK"));
}

test "all documented error codes have actions" {
    for (api_errors) |entry| {
        try std.testing.expect(entry.action.len > 0);
        try std.testing.expect(entry.code.len > 0);
    }
}
