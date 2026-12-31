const std = @import("std");

pub const phone = @import("phone.zig");
pub const message = @import("message.zig");
pub const errors = @import("errors.zig");
pub const env = @import("env.zig");
pub const request = @import("request.zig");
pub const logger = @import("logger.zig");

// Public re-exports
pub const normalizePhone = phone.normalizePhone;
pub const validatePhoneInput = phone.validatePhoneInput;
pub const cleanMessage = message.cleanMessage;
pub const PhoneValidation = phone.PhoneValidation;
pub const ApiResponse = errors.ApiResponse;
pub const BatchSet = errors.BatchSet;
pub const enrichError = errors.enrichError;
pub const makeError = errors.makeError;
pub const api_errors = errors.api_errors;
// User-Agent version and builder.
pub const version = request.version;
pub const buildUserAgent = request.buildUserAgent;

/// Read by test builds only, to shorten the pause between batches.
pub var test_batch_delay_ms: ?u31 = null;

fn batchDelay() void {
    const ms: u31 = if (@import("builtin").is_test) test_batch_delay_ms orelse 1000 else 1000;
    std.Io.sleep(std.Io.Threaded.global_single_threaded.io(), .fromMilliseconds(ms), .awake) catch {};
}

const client_ref_max_len = 128;
const client_ref_max_entries = 1000;

/// SHA-256 of what a reference was used for.
const ContentHash = [std.crypto.hash.sha2.Sha256.digest_length]u8;

/// What is remembered for one client reference.
const RefEntry = struct {
    hash: ContentHash,
    state: RefState,
};

const RefState = union(enum) {
    pending,
    /// Description of an unknown outcome (static text).
    unknown: []const u8,
    /// Owned copy of the body of an OK reply.
    ok: []u8,

    fn free(self: RefState, allocator: std.mem.Allocator) void {
        if (self == .ok) allocator.free(self.ok);
    }
};

/// InvalidEntry represents a phone number that failed local pre-validation.
pub const InvalidEntry = struct {
    input: []const u8,
    err: []const u8,
};

/// ValidateResult wraps the API response plus locally-rejected numbers.
/// Call deinit(allocator) to free the rejected slice and its error strings.
pub const ValidateResult = struct {
    response: ?ApiResponse,
    rejected: []InvalidEntry,

    pub fn deinit(self: ValidateResult, allocator: std.mem.Allocator) void {
        for (self.rejected) |entry| {
            allocator.free(@constCast(entry.err));
        }
        allocator.free(self.rejected);
    }
};

/// SendResult for single batch (<= 500 numbers).
pub const SendResult = struct {
    response: ApiResponse,
    invalid: []InvalidEntry,
};

/// BulkSendResult for multiple batches (> 500 numbers).
pub const BulkSendResult = struct {
    result: []const u8, // "OK" | "PARTIAL" | "ERROR"
    bulk: bool,
    batches: usize,
    numbers: usize,
    points_charged: f64, // i64 -> f64, keep decimal credits
    balance_after: f64,
    /// UNKNOWN_OUTCOME when no batch was accepted and at least one got no clear answer.
    code: ?[]const u8 = null,
    msg_ids: [][]const u8,
    /// Numbers of all batches that got no SMS because their owner blocked them, or null.
    blocked_numbers: ?[]const []const u8 = null,
    batch_errors: []ApiResponse,
    invalid: []InvalidEntry,

    /// M4 fix: free all heap-allocated fields.
    /// msg_ids entries are duped; batch_errors and invalid slices are allocated.
    /// raw_body pointers inside batch_errors are intentionally NOT freed (owned by ApiResponse).
    pub fn deinit(self: BulkSendResult, allocator: std.mem.Allocator) void {
        for (self.msg_ids) |id| allocator.free(@constCast(id));
        allocator.free(self.msg_ids);
        if (self.blocked_numbers) |numbers| {
            for (numbers) |number| allocator.free(number);
            allocator.free(numbers);
        }
        allocator.free(self.batch_errors);
        allocator.free(self.invalid);
    }
};

/// kwtSMS API client.
/// Thread-safe: uses mutex for cached balance.
pub const KwtSMS = struct {
    allocator: std.mem.Allocator,
    username: []const u8,
    password: []const u8,
    // C1 fix: holds ownership of strings loaded from a .env file (via fromEnv).
    // Null when using init() with caller-owned string literals.
    _env_config: ?env.EnvConfig = null,
    sender_id: []const u8,
    test_mode: bool,
    log_file: ?[]const u8,
    cached_balance: ?f64,
    cached_purchased: ?f64,
    // std.Thread.Mutex removed; std.Io.Mutex locked with the process-wide blocking Io
    mutex: std.Io.Mutex,
    // User-Agent "[app token ]kwtsms-zig/<version>"; empty (len 0) = library token only.
    _ua_buf: [request.user_agent_max]u8 = undefined,
    _ua_len: usize = 0,
    // Client references of sendWithRef, oldest first. Memory only, never sent to the API.
    _refs: std.StringArrayHashMapUnmanaged(RefEntry) = .empty,

    /// Put the calling app's product token (e.g. "kwtsms-wordpress/3.5.2") in front of the library
    /// token in the User-Agent. The token is sanitized and copied, so app_name may be freed after.
    /// added for per-integration counts.
    pub fn setAppName(self: *KwtSMS, app_name: []const u8) void {
        self._ua_len = request.buildUserAgent(&self._ua_buf, app_name).len;
    }

    /// The User-Agent this client sends. Points into the client: valid while it lives.
    /// added for per-integration counts.
    pub fn userAgent(self: *const KwtSMS) []const u8 {
        if (self._ua_len == 0) return request.library_token;
        return self._ua_buf[0..self._ua_len];
    }

    /// Free resources. Call it when the client was created via fromEnv() or used sendWithRef().
    pub fn deinit(self: *KwtSMS) void {
        for (self._refs.keys(), self._refs.values()) |key, entry| {
            entry.state.free(self.allocator);
            self.allocator.free(key);
        }
        self._refs.deinit(self.allocator);
        self._refs = .empty;
        if (self._env_config) |cfg| cfg.deinit(self.allocator);
        self._env_config = null;
    }

    /// Create a new KwtSMS client.
    pub fn init(
        allocator: std.mem.Allocator,
        username: []const u8,
        password: []const u8,
        sender_id: ?[]const u8,
        test_mode: bool,
        log_file: ?[]const u8,
    ) KwtSMS {
        return KwtSMS{
            .allocator = allocator,
            .username = username,
            .password = password,
            .sender_id = sender_id orelse "KWT-SMS",
            .test_mode = test_mode,
            .log_file = log_file orelse "",
            .cached_balance = null,
            .cached_purchased = null,
            .mutex = .init,
        };
    }

    /// Create a KwtSMS client from environment variables / .env file.
    /// C1 fix: config strings that came from the .env file are heap-duped by loadConfig.
    /// We store the EnvConfig in _env_config so they stay alive as long as the client does.
    /// Call client.deinit() when done to free them.
    // added the environ parameter (Zig 0.16+ has no global process environment; pass main's init.environ)
    pub fn fromEnv(allocator: std.mem.Allocator, environ: std.process.Environ, env_file: ?[]const u8) !KwtSMS {
        const config = try env.loadConfig(allocator, environ, env_file orelse ".env");
        return KwtSMS{
            .allocator = allocator,
            .username = config.username orelse "",
            .password = config.password orelse "",
            .sender_id = config.sender_id orelse "KWT-SMS",
            .test_mode = config.test_mode,
            .log_file = config.log_file orelse "",
            .cached_balance = null,
            .cached_purchased = null,
            .mutex = .init,
            ._env_config = config, // keeps duped strings alive
        };
    }

    /// Verify credentials and return balance.
    /// Returns (ok, balance, error_message). Never panics.
    pub fn verify(self: *KwtSMS) !struct { ok: bool, balance: ?f64, err: ?[]const u8 } {
        var buf: [512]u8 = undefined;
        const body = request.buildAuthBody(&buf, self.username, self.password) orelse {
            return .{ .ok = false, .balance = null, .err = "Failed to build request" };
        };

        const resp = try request.apiRequestWithUserAgent(self.allocator, "balance", body, self.log_file, self.userAgent());

        if (resp.isOk()) {
            self.mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
            defer self.mutex.unlock(std.Io.Threaded.global_single_threaded.io());
            self.cached_balance = resp.available;
            self.cached_purchased = resp.purchased;
            return .{ .ok = true, .balance = resp.available, .err = null };
        }

        return .{ .ok = false, .balance = null, .err = resp.description };
    }

    /// Get current balance. Returns cached value on API failure.
    pub fn balance(self: *KwtSMS) !?f64 {
        const result = try self.verify();
        if (result.ok) {
            return result.balance;
        }
        // Return cached value if available
        self.mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.mutex.unlock(std.Io.Threaded.global_single_threaded.io());
        return self.cached_balance;
    }

    /// Get cached balance (no API call).
    pub fn cachedBalance(self: *KwtSMS) ?f64 {
        self.mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.mutex.unlock(std.Io.Threaded.global_single_threaded.io());
        return self.cached_balance;
    }

    /// Get cached purchased credits (no API call).
    pub fn cachedPurchased(self: *KwtSMS) ?f64 {
        self.mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.mutex.unlock(std.Io.Threaded.global_single_threaded.io());
        return self.cached_purchased;
    }

    /// Send a batch of already-validated numbers as comma-separated string (internal).
    fn sendBatchRaw(self: *KwtSMS, mobile_csv: []const u8, msg: []const u8, sender: []const u8) !ApiResponse {
        // Escaped JSON needs at most 6 bytes for 1 byte of text; the numbers are digits and commas.
        const body_buf = try self.allocator.alloc(u8, mobile_csv.len + 6 * (msg.len + sender.len + self.username.len + self.password.len) + 256);
        defer self.allocator.free(body_buf);
        const body = request.buildSendBody(
            body_buf,
            self.username,
            self.password,
            sender,
            mobile_csv,
            msg,
            self.test_mode,
        ) orelse {
            return errors.networkError("Request body too large");
        };

        const resp = try request.apiRequestWithUserAgent(self.allocator, "send", body, self.log_file, self.userAgent());

        // Cache balance from response
        if (resp.balance_after) |bal| {
            self.mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
            defer self.mutex.unlock(std.Io.Threaded.global_single_threaded.io());
            self.cached_balance = bal;
        }

        return resp;
    }

    /// Validate, normalize, and deduplicate phone numbers. Returns owned slices.
    fn prepareNumbers(self: *KwtSMS, mobiles: []const []const u8) !struct {
        valid: std.ArrayList([]const u8),
        seen: std.StringHashMap(void),
    } {
        // ArrayList is unmanaged in 0.15+ (.empty, allocator per call)
        var valid_numbers: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (valid_numbers.items) |n| self.allocator.free(@constCast(n));
            valid_numbers.deinit(self.allocator);
        }

        var seen = std.StringHashMap(void).init(self.allocator);
        errdefer seen.deinit();

        for (mobiles) |mobile| {
            const validation = try validatePhoneInput(self.allocator, mobile);

            if (!validation.valid) {
                if (validation.normalized.len > 0) {
                    self.allocator.free(@constCast(validation.normalized));
                }
                if (validation.err_allocated) {
                    if (validation.err) |e| self.allocator.free(@constCast(e));
                }
                continue; // Skip invalid numbers
            }

            // Free allocated format errors on valid path too (err is null for valid numbers,
            // but guard anyway)
            if (validation.err_allocated) {
                if (validation.err) |e| self.allocator.free(@constCast(e));
            }

            // Deduplicate
            if (seen.contains(validation.normalized)) {
                self.allocator.free(@constCast(validation.normalized));
                continue;
            }

            // M2 fix: append before put so that if seen.put fails (OOM), we can undo
            // the append and free the normalized string cleanly. This closes the window
            // where normalized would be in seen but not in valid_numbers, leaking on error.
            try valid_numbers.append(self.allocator, validation.normalized);
            seen.put(validation.normalized, {}) catch |err| {
                _ = valid_numbers.pop();
                self.allocator.free(@constCast(validation.normalized));
                return err;
            };
        }

        return .{ .valid = valid_numbers, .seen = seen };
    }

    /// Build comma-separated string from a slice of numbers.
    fn buildMobileCsv(self: *KwtSMS, numbers: []const []const u8) ![]u8 {
        // ArrayList is unmanaged in 0.15+ (.empty, allocator per call)
        var mobile_buf: std.ArrayList(u8) = .empty;
        errdefer mobile_buf.deinit(self.allocator);
        for (numbers, 0..) |num, idx| {
            if (idx > 0) try mobile_buf.append(self.allocator, ',');
            try mobile_buf.appendSlice(self.allocator, num);
        }
        return try mobile_buf.toOwnedSlice(self.allocator);
    }

    /// Send SMS to one or more phone numbers.
    /// Automatically validates/normalizes numbers and cleans the message.
    /// For >500 numbers, auto-splits into batches with 1s delay. If only some batches were
    /// accepted the result is PARTIAL: unanswered_batches and failed_batches list the others
    /// (index 0 is batch 1, up to 1024 batches). Do not send the accepted ones again.
    /// If a request may have reached kwtSMS but no clear answer came back, the result has
    /// code UNKNOWN_OUTCOME. Check your account before you send again. It is never retried.
    pub fn send(self: *KwtSMS, mobiles: []const []const u8, msg: []const u8, sender: ?[]const u8) !ApiResponse {
        return self.sendInner(mobiles, msg, sender, null);
    }

    /// Same as send(), with your own reference for this message.
    ///
    /// client_ref (1 to 128 characters, for up to 500 numbers) is kept in the memory of this
    /// client only and never sent to the API. A repeat after an OK or UNKNOWN_OUTCOME result
    /// returns that result and sends nothing (already_sent is true after OK). While the first
    /// send runs the repeat returns SEND_IN_PROGRESS. After any other error the reference is
    /// free again. The same reference with other numbers, message, sender or test mode returns
    /// REFERENCE_REUSED and nothing is sent. The last 1000 references are kept; one whose send
    /// is still running is never dropped. A reference with more than 500 numbers is an input
    /// error and nothing is sent. Call deinit() to free the references.
    pub fn sendWithRef(
        self: *KwtSMS,
        mobiles: []const []const u8,
        msg: []const u8,
        sender: ?[]const u8,
        client_ref: []const u8,
    ) !ApiResponse {
        const length = std.unicode.utf8CountCodepoints(client_ref) catch client_ref.len;
        if (length == 0 or length > client_ref_max_len) {
            return makeError("ERR_INVALID_INPUT", "client_ref must be 1 to 128 characters. Nothing was sent.");
        }
        return self.sendInner(mobiles, msg, sender, client_ref);
    }

    /// Claim a reference. Returns a response to hand back (nothing is sent), or null to go ahead.
    fn refBegin(self: *KwtSMS, client_ref: []const u8, hash: ContentHash) !?ApiResponse {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (self._refs.get(client_ref)) |entry| {
            if (!std.mem.eql(u8, &entry.hash, &hash)) return ApiResponse{
                .result = "ERROR",
                .code = "REFERENCE_REUSED",
                .description = "This client reference was already used for a different message.",
                .action = "Use a new reference for each new message.",
            };
            switch (entry.state) {
                .pending => return ApiResponse{
                    .result = "ERROR",
                    .code = "SEND_IN_PROGRESS",
                    .description = "A send with this client_ref is still running. Nothing was sent.",
                    .action = "Wait for the first send to finish before you use this client_ref again.",
                },
                .unknown => |description| return errors.unknownOutcome(description),
                .ok => |stored| {
                    // A fresh copy, owned by the caller like any other raw_body.
                    const body = try self.allocator.dupe(u8, stored);
                    var resp = request.parseResponse(body, null, "send", "");
                    resp.already_sent = true;
                    resp.blocked_numbers = request.parseBlockedNumbers(self.allocator, body);
                    return resp;
                },
            }
        }

        const key = try self.allocator.dupe(u8, client_ref);
        errdefer self.allocator.free(key);
        try self._refs.put(self.allocator, key, .{ .hash = hash, .state = .pending });
        // Drop the oldest finished ones; a running send keeps its reference.
        var index: usize = 0;
        while (self._refs.count() > client_ref_max_entries and index < self._refs.count()) {
            if (self._refs.values()[index].state == .pending) {
                index += 1;
                continue;
            }
            const oldest = self._refs.keys()[index];
            self._refs.values()[index].state.free(self.allocator);
            self._refs.orderedRemoveAt(index);
            self.allocator.free(oldest);
        }
        return null;
    }

    /// Keep an OK or unknown response for the reference; forget it otherwise (null = no response).
    fn refEnd(self: *KwtSMS, client_ref: []const u8, response: ?ApiResponse) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const index = self._refs.getIndex(client_ref) orelse return;
        if (response) |resp| {
            const unknown = resp.code != null and std.mem.eql(u8, resp.code.?, "UNKNOWN_OUTCOME");
            if (resp.isOk() or unknown) {
                const slot = &self._refs.values()[index].state;
                slot.free(self.allocator);
                if (unknown) {
                    slot.* = .{ .unknown = resp.description.? };
                } else if (self.allocator.dupe(u8, resp.raw_body orelse "")) |body| {
                    slot.* = .{ .ok = body };
                } else |_| {
                    // Out of memory after the send: still never send it twice.
                    slot.* = .{ .unknown = "Sent, but the result could not be kept" };
                }
                return;
            }
        }
        const key = self._refs.keys()[index];
        self._refs.values()[index].state.free(self.allocator);
        self._refs.orderedRemoveAt(index);
        self.allocator.free(key);
    }

    /// Hash of one send. Number order does not matter; the numbers are already unique.
    fn contentHash(self: *KwtSMS, numbers: []const []const u8, msg: []const u8, sender: []const u8) !ContentHash {
        const sorted = try self.allocator.dupe([]const u8, numbers);
        defer self.allocator.free(sorted);
        std.mem.sort([]const u8, sorted, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        var sha = std.crypto.hash.sha2.Sha256.init(.{});
        for (sorted) |number| {
            sha.update(number);
            sha.update(",");
        }
        for ([_][]const u8{ msg, sender }) |part| {
            sha.update(std.mem.asBytes(&part.len));
            sha.update(part);
        }
        sha.update(&.{@intFromBool(self.test_mode)});
        var hash: ContentHash = undefined;
        sha.final(&hash);
        return hash;
    }

    fn sendInner(
        self: *KwtSMS,
        mobiles: []const []const u8,
        msg: []const u8,
        sender: ?[]const u8,
        client_ref: ?[]const u8,
    ) !ApiResponse {
        const effective_sender = sender orelse self.sender_id;

        // Clean message
        const cleaned = try cleanMessage(self.allocator, msg);
        defer self.allocator.free(cleaned);

        // Check for empty message after cleaning
        const trimmed_msg = std.mem.trim(u8, cleaned, " \t\r\n");
        if (trimmed_msg.len == 0) {
            return makeError("ERR009", "Message is empty after cleaning (original may have contained only emojis or special characters)");
        }

        // Validate and normalize phone numbers
        var prepared = try self.prepareNumbers(mobiles);
        defer {
            for (prepared.valid.items) |n| self.allocator.free(@constCast(n));
            prepared.valid.deinit(self.allocator);
            prepared.seen.deinit();
        }

        if (prepared.valid.items.len == 0) {
            return makeError("ERR_INVALID_INPUT", "No valid phone numbers provided");
        }

        if (client_ref != null and prepared.valid.items.len > 500) {
            return makeError("ERR_INVALID_INPUT", "A client_ref covers at most 500 numbers. Nothing was sent.");
        }

        // Single batch (≤500 numbers)
        if (prepared.valid.items.len <= 500) {
            const csv = try self.buildMobileCsv(prepared.valid.items);
            defer self.allocator.free(csv);
            const ref = client_ref orelse return self.sendBatchRaw(csv, trimmed_msg, effective_sender);
            const hash = try self.contentHash(prepared.valid.items, trimmed_msg, effective_sender);
            if (try self.refBegin(ref, hash)) |earlier| return earlier;
            const resp = self.sendBatchRaw(csv, trimmed_msg, effective_sender) catch |err| {
                self.refEnd(ref, null);
                return err;
            };
            self.refEnd(ref, resp);
            return resp;
        }

        // Bulk: split into batches of 500 with 1s delay
        var last_resp: ApiResponse = makeError("ERR_INVALID_INPUT", "No batches sent");
        var total_numbers: i64 = 0;
        var total_points: f64 = 0; // i64 -> f64, keep decimal credits
        var batch_count: usize = 0;
        var lost: ?ApiResponse = null; // a batch with an unknown outcome
        var refused: ?ApiResponse = null; // a batch in which every number is blocked
        var blocked: std.ArrayList([]const u8) = .empty;
        defer blocked.deinit(self.allocator);
        var unanswered: errors.BatchSet = .empty;
        var failed: errors.BatchSet = .empty;
        var accepted: usize = 0;
        var last_balance: ?f64 = null;
        const total_batches = std.math.divCeil(usize, prepared.valid.items.len, 500) catch unreachable;

        var offset: usize = 0;
        while (offset < prepared.valid.items.len) {
            const end = @min(offset + 500, prepared.valid.items.len);
            const batch = prepared.valid.items[offset..end];

            if (batch_count > 0) {
                batchDelay();
            }

            const csv = try self.buildMobileCsv(batch);
            defer self.allocator.free(csv);

            const resp = try self.sendBatchRaw(csv, trimmed_msg, effective_sender);

            if (resp.isOk()) {
                accepted += 1;
                if (resp.numbers) |n| total_numbers += n;
                if (resp.points_charged) |p| total_points += p;
                if (resp.balance_after) |b| last_balance = b;
                if (resp.blocked_numbers) |numbers| {
                    defer self.allocator.free(numbers);
                    // Out of memory must not hide what was already sent.
                    blocked.appendSlice(self.allocator, numbers) catch {};
                }
            }

            last_resp = resp;
            batch_count += 1;

            // A lost batch does not stop the rest, and must show in the final result.
            if (resp.code != null and std.mem.eql(u8, resp.code.?, "UNKNOWN_OUTCOME")) {
                lost = resp;
                if (batch_count <= unanswered.capacity()) unanswered.set(batch_count - 1);
            } else if (resp.code != null and std.mem.eql(u8, resp.code.?, "ERR038")) {
                // Only these numbers are refused; the next batches still go.
                refused = resp;
                if (batch_count <= failed.capacity()) failed.set(batch_count - 1);
            } else if (resp.isError()) {
                // This batch and all after it were not accepted.
                // The sets stop at their capacity; a later batch must not invert the range.
                for (@min(batch_count - 1, failed.capacity())..@min(total_batches, failed.capacity())) |i| failed.set(i);
                break;
            }
            offset = end;
        }

        // Return aggregated response
        if (lost) |resp| {
            last_resp = resp;
        } else if (refused) |resp| {
            if (last_resp.isOk()) last_resp = resp;
        }
        last_resp.blocked_numbers = if (blocked.items.len == 0) null else blocked.toOwnedSlice(self.allocator) catch null;
        last_resp.numbers = total_numbers;
        last_resp.points_charged = total_points;
        last_resp.batches = total_batches;
        last_resp.batches_accepted = accepted;
        last_resp.unanswered_batches = unanswered;
        last_resp.failed_batches = failed;
        last_resp.batches_not_listed = total_batches -| failed.capacity();
        // Some accepted, some not: a resend of all numbers would send twice.
        if (accepted > 0 and accepted < total_batches) {
            last_resp.result = "PARTIAL";
            last_resp.balance_after = last_balance;
            last_resp.description = "Part of this send was accepted. Do not send the accepted batches again. See unanswered_batches (no clear answer) and failed_batches (not accepted).";
        }
        return last_resp;
    }

    /// Send SMS to multiple numbers with detailed per-batch results.
    /// Returns BulkSendResult with individual msg_ids for each batch.
    /// For >500 numbers, auto-splits into batches of 500 with 1s delay.
    pub fn sendBulk(self: *KwtSMS, mobiles: []const []const u8, msg: []const u8, sender: ?[]const u8) !BulkSendResult {
        const effective_sender = sender orelse self.sender_id;

        // Clean message
        const cleaned = try cleanMessage(self.allocator, msg);
        defer self.allocator.free(cleaned);

        const trimmed_msg = std.mem.trim(u8, cleaned, " \t\r\n");
        if (trimmed_msg.len == 0) {
            return BulkSendResult{
                .result = "ERROR",
                .bulk = false,
                .batches = 0,
                .numbers = 0,
                .points_charged = 0,
                .balance_after = 0,
                .msg_ids = try self.allocator.alloc([]const u8, 0),
                .batch_errors = try self.allocator.alloc(ApiResponse, 0),
                .invalid = try self.allocator.alloc(InvalidEntry, 0),
            };
        }

        // Validate and normalize phone numbers
        var prepared = try self.prepareNumbers(mobiles);
        defer {
            for (prepared.valid.items) |n| self.allocator.free(@constCast(n));
            prepared.valid.deinit(self.allocator);
            prepared.seen.deinit();
        }

        if (prepared.valid.items.len == 0) {
            return BulkSendResult{
                .result = "ERROR",
                .bulk = false,
                .batches = 0,
                .numbers = 0,
                .points_charged = 0,
                .balance_after = 0,
                .msg_ids = try self.allocator.alloc([]const u8, 0),
                .batch_errors = try self.allocator.alloc(ApiResponse, 0),
                .invalid = try self.allocator.alloc(InvalidEntry, 0),
            };
        }

        // Split into batches of 500
        const batch_size: usize = 500;
        // ArrayList is unmanaged in 0.15+ (.empty, allocator per call)
        var msg_ids: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (msg_ids.items) |id| self.allocator.free(@constCast(id));
            msg_ids.deinit(self.allocator);
        }
        // ArrayList is unmanaged in 0.15+ (.empty, allocator per call)
        var batch_errors: std.ArrayList(ApiResponse) = .empty;
        errdefer batch_errors.deinit(self.allocator);
        var blocked: std.ArrayList([]const u8) = .empty;
        defer {
            for (blocked.items) |number| self.allocator.free(number);
            blocked.deinit(self.allocator);
        }

        var total_numbers: usize = 0;
        var total_points: f64 = 0; // i64 -> f64, keep decimal credits
        var last_balance: f64 = 0;
        var all_ok = true;
        var any_ok = false;
        var batch_count: usize = 0;

        var offset: usize = 0;
        while (offset < prepared.valid.items.len) {
            const end = @min(offset + batch_size, prepared.valid.items.len);
            const batch = prepared.valid.items[offset..end];

            // Delay between batches (1 second)
            if (batch_count > 0) {
                batchDelay();
            }

            const csv = try self.buildMobileCsv(batch);
            defer self.allocator.free(csv);

            const resp = try self.sendBatchRaw(csv, trimmed_msg, effective_sender);

            if (resp.isOk()) {
                any_ok = true;
                if (resp.msg_id) |id| {
                    try msg_ids.append(self.allocator, try self.allocator.dupe(u8, id));
                }
                if (resp.numbers) |n| total_numbers += @intCast(n);
                if (resp.points_charged) |p| total_points += p;
                if (resp.balance_after) |b| last_balance = b;
                if (resp.blocked_numbers) |numbers| {
                    defer self.allocator.free(numbers);
                    for (numbers) |number| try blocked.append(self.allocator, try self.allocator.dupe(u8, number));
                }
            } else {
                all_ok = false;
                var item = resp;
                item.batch = batch_count + 1;
                try batch_errors.append(self.allocator, item);
            }

            batch_count += 1;
            offset = end;
        }

        const result_str: []const u8 = if (all_ok and any_ok) "OK" else if (any_ok) "PARTIAL" else "ERROR";

        var code: ?[]const u8 = null;
        for (batch_errors.items) |e| {
            if (!any_ok and e.code != null and std.mem.eql(u8, e.code.?, "UNKNOWN_OUTCOME")) code = "UNKNOWN_OUTCOME";
        }

        return BulkSendResult{
            .result = result_str,
            .bulk = batch_count > 1,
            .batches = batch_count,
            .numbers = total_numbers,
            .points_charged = total_points,
            .balance_after = last_balance,
            .code = code,
            .blocked_numbers = if (blocked.items.len == 0) null else try blocked.toOwnedSlice(self.allocator),
            .msg_ids = try msg_ids.toOwnedSlice(self.allocator),
            .batch_errors = try batch_errors.toOwnedSlice(self.allocator),
            .invalid = try self.allocator.alloc(InvalidEntry, 0),
        };
    }

    /// Send SMS to a single phone number (convenience wrapper).
    pub fn sendOne(self: *KwtSMS, mobile: []const u8, msg: []const u8, sender: ?[]const u8) !ApiResponse {
        const mobiles = [_][]const u8{mobile};
        return self.send(&mobiles, msg, sender);
    }

    /// Validate phone numbers via the API.
    /// Returns a ValidateResult containing the API response and any locally-rejected numbers.
    /// Call result.deinit(allocator) when done.
    pub fn validate(self: *KwtSMS, phones: []const []const u8) !ValidateResult {
        // ArrayList is unmanaged in 0.15+ (.empty, allocator per call)
        var valid_numbers: std.ArrayList([]const u8) = .empty;
        defer {
            for (valid_numbers.items) |n| self.allocator.free(@constCast(n));
            valid_numbers.deinit(self.allocator);
        }

        // L3 fix: collect rejected numbers instead of silently discarding them.
        // ArrayList is unmanaged in 0.15+ (.empty, allocator per call)
        var rejected: std.ArrayList(InvalidEntry) = .empty;
        errdefer {
            for (rejected.items) |entry| self.allocator.free(@constCast(entry.err));
            rejected.deinit(self.allocator);
        }

        for (phones) |p| {
            const validation = try validatePhoneInput(self.allocator, p);
            if (validation.valid) {
                try valid_numbers.append(self.allocator, validation.normalized);
            } else {
                // Dupe the error string so InvalidEntry always owns it.
                const err_str = if (validation.err) |e| e else "invalid phone number";
                const owned_err = try self.allocator.dupe(u8, err_str);
                // Free original if it was heap-allocated
                if (validation.err_allocated) {
                    if (validation.err) |e| self.allocator.free(@constCast(e));
                }
                // normalized may be empty for totally unparseable input; free if allocated
                if (validation.normalized.len > 0) {
                    self.allocator.free(@constCast(validation.normalized));
                }
                try rejected.append(self.allocator, InvalidEntry{ .input = p, .err = owned_err });
            }
        }

        const rejected_slice = try rejected.toOwnedSlice(self.allocator);

        if (valid_numbers.items.len == 0) {
            return ValidateResult{
                .response = makeError("ERR_INVALID_INPUT", "No valid phone numbers to validate"),
                .rejected = rejected_slice,
            };
        }

        // Build comma-separated mobile string
        // ArrayList is unmanaged in 0.15+ (.empty, allocator per call)
        var mobile_buf: std.ArrayList(u8) = .empty;
        defer mobile_buf.deinit(self.allocator);
        for (valid_numbers.items, 0..) |num, idx| {
            if (idx > 0) try mobile_buf.append(self.allocator, ',');
            try mobile_buf.appendSlice(self.allocator, num);
        }

        const body_buf = try self.allocator.alloc(u8, mobile_buf.items.len + 6 * (self.username.len + self.password.len) + 256);
        defer self.allocator.free(body_buf);
        const body = request.buildValidateBody(
            body_buf,
            self.username,
            self.password,
            mobile_buf.items,
        ) orelse {
            // Free rejected_slice before returning error
            for (rejected_slice) |entry| self.allocator.free(@constCast(entry.err));
            self.allocator.free(rejected_slice);
            return error.OutOfMemory;
        };

        const resp = try request.apiRequestWithUserAgent(self.allocator, "validate", body, self.log_file, self.userAgent());
        return ValidateResult{ .response = resp, .rejected = rejected_slice };
    }

    /// List registered sender IDs.
    pub fn senderids(self: *KwtSMS) !ApiResponse {
        var buf: [512]u8 = undefined;
        const body = request.buildAuthBody(&buf, self.username, self.password) orelse {
            return errors.networkError("Failed to build request");
        };
        return try request.apiRequestWithUserAgent(self.allocator, "senderid", body, self.log_file, self.userAgent());
    }

    /// List active country prefixes for coverage.
    pub fn coverage(self: *KwtSMS) !ApiResponse {
        var buf: [512]u8 = undefined;
        const body = request.buildAuthBody(&buf, self.username, self.password) orelse {
            return errors.networkError("Failed to build request");
        };
        return try request.apiRequestWithUserAgent(self.allocator, "coverage", body, self.log_file, self.userAgent());
    }

    /// Check message status.
    pub fn status(self: *KwtSMS, msg_id: []const u8) !ApiResponse {
        // M3 fix: 1024 bytes comfortably fits username(64) + password(64) + msg_id(up to ~400)
        // plus JSON framing. The old 512-byte buffer would overflow with long msg_ids.
        var buf: [1024]u8 = undefined;
        const body = request.buildMsgIdBody(&buf, self.username, self.password, msg_id) orelse {
            return errors.networkError("Failed to build request");
        };
        return try request.apiRequestWithUserAgent(self.allocator, "status", body, self.log_file, self.userAgent());
    }

    /// Get delivery report (international numbers only).
    pub fn dlr(self: *KwtSMS, msg_id: []const u8) !ApiResponse {
        // M3 fix: same 1024-byte buffer as status().
        var buf: [1024]u8 = undefined;
        const body = request.buildMsgIdBody(&buf, self.username, self.password, msg_id) orelse {
            return errors.networkError("Failed to build request");
        };
        return try request.apiRequestWithUserAgent(self.allocator, "dlr", body, self.log_file, self.userAgent());
    }
};

// test-only helper for the KWTSMS_TEST_NUMBER phone number.
const test_number = @import("test_number");

// Pull in all module tests
comptime {
    _ = phone;
    _ = message;
    _ = errors;
    _ = env;
    _ = request;
    _ = logger;
    if (@import("builtin").is_test) _ = @import("send_tests.zig");
}

// -- Client unit tests --
test "KwtSMS.init: creates client with defaults" {
    const allocator = std.testing.allocator;
    const client = KwtSMS.init(allocator, "user", "pass", null, false, null);
    try std.testing.expectEqualStrings("user", client.username);
    try std.testing.expectEqualStrings("pass", client.password);
    try std.testing.expectEqualStrings("KWT-SMS", client.sender_id);
    try std.testing.expect(!client.test_mode);
    try std.testing.expectEqualStrings("", client.log_file.?);
    try std.testing.expect(client.cached_balance == null);
}

test "KwtSMS.init: creates client with custom values" {
    const allocator = std.testing.allocator;
    const client = KwtSMS.init(allocator, "myuser", "mypass", "MY-SENDER", true, "custom.log");
    try std.testing.expectEqualStrings("myuser", client.username);
    try std.testing.expectEqualStrings("MY-SENDER", client.sender_id);
    try std.testing.expect(client.test_mode);
    try std.testing.expectEqualStrings("custom.log", client.log_file.?);
}

test "KwtSMS.cachedBalance: returns null initially" {
    const allocator = std.testing.allocator;
    var client = KwtSMS.init(allocator, "user", "pass", null, false, null);
    try std.testing.expect(client.cachedBalance() == null);
    try std.testing.expect(client.cachedPurchased() == null);
}

test "makeError with ERR_INVALID_INPUT" {
    const resp = makeError("ERR_INVALID_INPUT", "No valid phone numbers");
    try std.testing.expect(resp.isError());
    try std.testing.expectEqualStrings("ERR_INVALID_INPUT", resp.code.?);
}

test "cleanMessage integration: emoji-only returns empty" {
    const allocator = std.testing.allocator;
    const cleaned = try cleanMessage(allocator, "\xF0\x9F\x98\x80\xF0\x9F\x98\x82");
    defer allocator.free(cleaned);
    const trimmed = std.mem.trim(u8, cleaned, " \t\r\n");
    try std.testing.expect(trimmed.len == 0);
}

test "normalizePhone integration: strips and converts" {
    const allocator = std.testing.allocator;
    // number from KWTSMS_TEST_NUMBER (skipped when unset), variant built
    // at runtime, compared with mem.eql so failures never print it.
    const n = try test_number.get(allocator);
    defer allocator.free(n);
    const input = try std.fmt.allocPrint(allocator, "+{s} {s}-{s}", .{ n[0..3], n[3..7], n[7..] });
    defer allocator.free(input);
    const result = try normalizePhone(allocator, input);
    defer allocator.free(result);
    try std.testing.expect(std.mem.eql(u8, n, result));
}

test "KwtSMS.fromEnv: strings from .env file are valid after return (C1 fix)" {
    const allocator = std.testing.allocator;

    const tmp_path = "/tmp/kwtsms_test_fromenv_uaf";
    {
        // test file IO moved to Io.Dir with std.testing.io
        const f = try std.Io.Dir.cwd().createFile(std.testing.io, tmp_path, .{});
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "KWTSMS_USERNAME=envuser\nKWTSMS_PASSWORD=envpass\nKWTSMS_SENDER_ID=ENVSENDER\n");
    }
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, tmp_path) catch {};

    var client = try KwtSMS.fromEnv(allocator, std.testing.environ, tmp_path);
    defer client.deinit();

    // These must be valid strings (not dangling pointers into freed env_map memory)
    try std.testing.expectEqualStrings("envuser", client.username);
    try std.testing.expectEqualStrings("envpass", client.password);
    try std.testing.expectEqualStrings("ENVSENDER", client.sender_id);
}

test "BulkSendResult.deinit: frees without crash (M4 fix)" {
    const allocator = std.testing.allocator;

    // Allocate a minimal BulkSendResult and verify deinit frees correctly
    const msg_ids = try allocator.alloc([]const u8, 2);
    msg_ids[0] = try allocator.dupe(u8, "msgid1");
    msg_ids[1] = try allocator.dupe(u8, "msgid2");
    const batch_errors = try allocator.alloc(ApiResponse, 0);
    const invalid = try allocator.alloc(InvalidEntry, 0);

    const result = BulkSendResult{
        .result = "OK",
        .bulk = false,
        .batches = 1,
        .numbers = 2,
        .points_charged = 2,
        .balance_after = 100.0,
        .msg_ids = msg_ids,
        .batch_errors = batch_errors,
        .invalid = invalid,
    };

    result.deinit(allocator); // Must free msg_ids[0], msg_ids[1], msg_ids slice, batch_errors, invalid
}

test "ValidateResult.deinit: frees rejected entries without crash (L3 fix)" {
    const allocator = std.testing.allocator;

    const rejected = try allocator.alloc(InvalidEntry, 2);
    rejected[0] = .{ .input = "bad1", .err = try allocator.dupe(u8, "too short") };
    rejected[1] = .{ .input = "bad2", .err = try allocator.dupe(u8, "unknown country code") };

    const vr = ValidateResult{ .response = null, .rejected = rejected };
    vr.deinit(allocator);
}

test "ValidateResult: all-invalid input returns rejected entries" {
    const allocator = std.testing.allocator;
    var client = KwtSMS.init(allocator, "user", "pass", null, false, null);

    const phones = [_][]const u8{ "abc", "123" };
    var result = try client.validate(&phones);
    defer result.deinit(allocator);

    // All inputs are locally invalid, so rejected must be non-empty
    try std.testing.expect(result.rejected.len > 0);
    // Response is an error makeError result (no API call made)
    try std.testing.expect(result.response != null);
    try std.testing.expect(result.response.?.isError());
}

test "ValidateResult: mixed input returns rejected slice for bad numbers" {
    // page_allocator: apiRequest allocates raw_body which is intentionally never freed (by design).
    const allocator = std.heap.page_allocator;
    // log_file "" = no log, so this test never writes the test number to disk
    // (it calls the validate endpoint).
    var client = KwtSMS.init(allocator, "user", "pass", null, false, "");

    // One valid (Kuwait number), one garbage
    // valid number from KWTSMS_TEST_NUMBER (skipped when unset).
    const n = try test_number.get(allocator);
    defer allocator.free(n);
    const phones = [_][]const u8{ n, "notaphone" };
    var result = try client.validate(&phones);
    defer result.deinit(allocator);

    // "notaphone" must appear in rejected
    try std.testing.expect(result.rejected.len == 1);
    try std.testing.expectEqualStrings("notaphone", result.rejected[0].input);
    try std.testing.expect(result.rejected[0].err.len > 0);
}

// User-Agent identifies the library and the calling app.
fn isLibToken(s: []const u8) bool {
    const prefix = "kwtsms-zig/";
    if (!std.mem.startsWith(u8, s, prefix) or s.len == prefix.len) return false;
    const v = s[prefix.len..];
    if (!std.ascii.isDigit(v[0])) return false;
    for (v) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '+' or c == '-')) return false;
    }
    return true;
}

test "userAgent: default is the library token" {
    const client = KwtSMS.init(std.testing.allocator, "zig_username", "zig_password", null, true, "");
    try std.testing.expectEqualStrings("kwtsms-zig/" ++ version, client.userAgent());
    try std.testing.expect(isLibToken(client.userAgent()));
}

test "userAgent: app token prepended" {
    var client = KwtSMS.init(std.testing.allocator, "zig_username", "zig_password", null, true, "");
    client.setAppName("kwtsms-wordpress/3.5.2");
    try std.testing.expectEqualStrings("kwtsms-wordpress/3.5.2 kwtsms-zig/" ++ version, client.userAgent());
}

test "buildUserAgent: removes CR/LF and non-ASCII, limits length" {
    var buf: [request.user_agent_max]u8 = undefined;
    const ua = buildUserAgent(&buf, "my app\r\nX-Injected: 1");
    try std.testing.expect(std.mem.indexOfAny(u8, ua, "\r\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, ua, " X-Injected") == null);
    try std.testing.expectEqualStrings("my-appX-Injected:-1 kwtsms-zig/" ++ version, ua);
    // the `**` array repeat operator was removed in Zig 0.17; @splat
    const long_name: [200]u8 = @splat('a');
    const long = buildUserAgent(&buf, &long_name);
    try std.testing.expectEqual(@as(usize, 64), std.mem.indexOfScalar(u8, long, ' ').?);
    try std.testing.expectEqualStrings("kwtsms-zig/" ++ version, buildUserAgent(&buf, " \r\n "));
    try std.testing.expectEqualStrings("shop/1.0 kwtsms-zig/" ++ version, buildUserAgent(&buf, "\u{0643}\u{0648}shop/1.0"));
    try std.testing.expectEqualStrings("a-b kwtsms-zig/" ++ version, buildUserAgent(&buf, "-- a   b --"));
}
