<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/assets/readme-header-dark.png">
  <img alt="kwtSMS for Zig: SMS and OTP through kwtSMS" src=".github/assets/readme-header-light.png">
</picture>

# kwtSMS Zig Client

[![CI](https://github.com/kwtsms/kwtsms-zig/actions/workflows/ci.yml/badge.svg)](https://github.com/kwtsms/kwtsms-zig/actions/workflows/ci.yml)
[![Release](https://github.com/kwtsms/kwtsms-zig/actions/workflows/release.yml/badge.svg)](https://github.com/kwtsms/kwtsms-zig/actions/workflows/release.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Zig](https://img.shields.io/badge/Zig-0.17%2B-orange.svg)](https://ziglang.org/)
[![GitHub release](https://img.shields.io/github/v/release/kwtsms/kwtsms-zig)](https://github.com/kwtsms/kwtsms-zig/releases)

Zig client for the [kwtSMS API](https://www.kwtsms.com). Send SMS, check balance, validate numbers, list sender IDs, check coverage, get delivery reports.

## About kwtSMS

kwtSMS is a Kuwaiti SMS gateway trusted by top businesses to deliver messages anywhere in the world, with private Sender ID, free API testing, non-expiring credits, and competitive flat-rate pricing. Secure, simple to integrate, built to last. Open a free account in under 1 minute, no paperwork or payment required. [Click here to get started](https://www.kwtsms.com/cportal/signup/?utm_source=zig&utm_medium=readme&utm_campaign=integrations)

## Prerequisites

You need **Zig 0.17+** to compile and run (0.13 users: stay on v0.5.0). Zero runtime dependencies.

### Step 1: Check if Zig is installed

```bash
zig version
```

If you see a version number, you're ready. If not, install Zig:

- **All platforms (recommended):** Download from [ziglang.org/download](https://ziglang.org/download/)
- **macOS:** `brew install zig`
- **Ubuntu/Debian:** Download the tarball from [ziglang.org](https://ziglang.org/download/) and add to PATH
- **Windows:** Download the zip from [ziglang.org](https://ziglang.org/download/) and add to PATH

### Step 2: Install kwtsms-zig

Add to your `build.zig.zon`:

```zig
.dependencies = .{
    .kwtsms = .{
        .url = "https://github.com/kwtsms/kwtsms-zig/archive/refs/tags/v0.7.1.tar.gz",
        .hash = "...", // run `zig fetch --save` to populate this automatically
    },
},
```

Then in your `build.zig`:

```zig
const kwtsms_dep = b.dependency("kwtsms", .{});
exe.root_module.addImport("kwtsms", kwtsms_dep.module("kwtsms"));
```

## Quick Start

```zig
const std = @import("std");
const kwtsms = @import("kwtsms");

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.page_allocator;

    // Load credentials from environment variables / .env file.
    // Call client.deinit() when done if you use fromEnv() - it frees heap-owned strings.
    // When using KwtSMS.init() with string literals, deinit() is not needed.
    var client = try kwtsms.KwtSMS.fromEnv(allocator, init.environ, null);
    defer client.deinit();

    // Verify credentials
    const verify_result = try client.verify();
    if (verify_result.ok) {
        std.debug.print("Balance: {d:.2}\n", .{verify_result.balance.?});
    }

    // Send SMS
    const resp = try client.sendOne("965XXXXXXXX", "Hello from Zig!", null);
    if (resp.isOk()) {
        std.debug.print("Sent. msg-id: {s}\n", .{resp.msg_id.?});
    }
}
```

## CLI

Looking for a CLI tool? Use [kwtsms-cli](https://github.com/kwtsms/kwtsms-cli), the dedicated command-line client for kwtSMS.

## Setup / Configuration

Create a `.env` file or set these environment variables:

```ini
KWTSMS_USERNAME=zig_username
KWTSMS_PASSWORD=zig_password
KWTSMS_SENDER_ID=YOUR-SENDER
KWTSMS_TEST_MODE=1                # 1, true, yes or on (any case, spaces ignored) = test mode; any other value or unset = live
KWTSMS_LOG_FILE=
```

Or pass credentials directly:

```zig
var client = kwtsms.KwtSMS.init(
    allocator,
    "zig_username",
    "zig_password",
    "YOUR-SENDER",  // null defaults to "KWT-SMS"
    true,           // test mode
    null,   // log file path; null or "" = no log file
);
```

`KwtSMS.fromEnv(allocator, environ, env_file)` takes the process environment (`init.environ` from `main`) and reads environment variables first, falls back to `.env` file.

## Credential Management

**Never hardcode credentials.** Use one of these approaches:

1. **Environment variables / .env file** (default): `KwtSMS.fromEnv(allocator, init.environ, null)` loads from env vars, then `.env` file. The file is `.gitignore`d and editable without redeployment.

2. **Constructor injection**: `KwtSMS.init(allocator, username, password, ...)` for custom config systems or remote config.

3. **Secrets manager**: Load from AWS Secrets Manager, HashiCorp Vault, Google Secret Manager, or your own config API, then pass to the constructor.

4. **Admin settings UI** (for web apps): Store credentials in your database with a settings page. Include a "Test Connection" button that calls `verify()`.

## All Methods

### Verify Credentials

```zig
const result = try client.verify();
if (result.ok) {
    std.debug.print("Balance: {d:.2}\n", .{result.balance.?});
} else {
    std.debug.print("Error: {s}\n", .{result.err.?});
}
```

### Send SMS

```zig
// Single number
const resp = try client.sendOne("965XXXXXXXX", "Hello!", null);

// Multiple numbers
const mobiles = [_][]const u8{ "965XXXXXXXX", "+96512345678", "0096587654321" };
const resp = try client.send(&mobiles, "Bulk message", null);

// Custom sender ID
const resp = try client.sendOne("965XXXXXXXX", "Hello!", "MY-SENDER");

resp.result;        // "OK" or "ERROR"
resp.msg_id;        // message ID (save this!)
resp.numbers;       // count of numbers sent
resp.points_charged; // credits deducted
resp.balance_after; // balance after send (save this!)
resp.code;          // error code (e.g., "ERR003")
resp.description;   // error description
resp.action;        // developer-friendly action message
```

Credit values (`points_charged`, `balance_after`, `available`, `purchased`) use the exact decimal values when the API sends them.

### Bulk Send (detailed per-batch results)

Use `sendBulk()` instead of `send()` when you need individual `msg_id` per batch or want to distinguish which batches succeeded or failed:

```zig
const mobiles = [_][]const u8{ "965XXXXXXXX", "+96512345678" /* ... */ };
const result = try client.sendBulk(&mobiles, "Hello!", null);
defer result.deinit(client.allocator); // always call deinit to free slices

std.debug.print("Batches: {d}, Total: {d}, Charged: {d}\n", .{
    result.batches, result.numbers, result.points_charged,
});
for (result.msg_ids) |id| {
    std.debug.print("msg-id: {s}\n", .{id});
}
for (result.batch_errors) |err_resp| {
    std.debug.print("Batch error: {s}\n", .{err_resp.code.?});
}
// result.result is "OK", "PARTIAL" (some batches failed), or "ERROR"
```

### Check Balance

```zig
// API call: fetches live balance and caches it
const bal = try client.balance();
if (bal) |b| {
    std.debug.print("Balance: {d:.2}\n", .{b});
}

// No API call: returns last cached value (from verify/send/balance responses)
const cached = client.cachedBalance();
const purchased = client.cachedPurchased();
```

### Validate Numbers

```zig
const phones = [_][]const u8{ "965XXXXXXXX", "invalid", "+96512345678" };
const resp = try client.validate(&phones);
```

### Sender IDs

```zig
const resp = try client.senderids();
```

### Coverage

```zig
const resp = try client.coverage();
```

### Message Status

```zig
const resp = try client.status("f4c841adee210f31307633ceaebff2ec");
```

### Delivery Report (international only)

```zig
const resp = try client.dlr("f4c841adee210f31307633ceaebff2ec");
```

## Utility Functions

```zig
const kwtsms = @import("kwtsms");

// Normalize phone number
const normalized = try kwtsms.normalizePhone(allocator, "+965 XXXX-XXXX");
defer allocator.free(normalized);
// normalized = "965XXXXXXXX"

// Validate phone input
const result = try kwtsms.validatePhoneInput(allocator, "user@example.com");
// result.valid = false, result.err = "This looks like an email address, not a phone number"

// Clean message text
const cleaned = try kwtsms.cleanMessage(allocator, "Hello \xF0\x9F\x98\x80 <b>bold</b>");
defer allocator.free(cleaned);
// cleaned = "Hello  bold"
```

## Input Sanitization

`cleanMessage()` is called automatically by `send()` before every API call. It prevents the #1 cause of "message sent but not received" support tickets:

| Content | Effect without cleaning | What cleanMessage() does |
|---------|------------------------|--------------------------|
| Emojis | Stuck in queue, credits wasted, no error | Stripped |
| Hidden control characters (BOM, zero-width space, soft hyphen) | Spam filter rejection or queue stuck | Stripped |
| Arabic/Hindi numerals in body | OTP codes render inconsistently | Converted to Latin digits |
| HTML tags | ERR027, message rejected | Stripped |
| Directional marks (LTR, RTL) | May cause display issues | Stripped |

Arabic letters and Arabic text are fully supported and never stripped.

## User-Agent

Every API request carries the User-Agent `kwtsms-zig/<version>`: the library name and version only, no
personal or customer data. Call `setAppName()` to put your own product token in front:

```zig
var client = kwtsms.KwtSMS.init(allocator, "zig_username", "zig_password", "MY-SENDER", false, null);
client.setAppName("my-shop/2.1.0");
// User-Agent: my-shop/2.1.0 kwtsms-zig/0.8.0
```

## Error Handling

Every ERROR response includes an `action` field with a developer-friendly fix:

```zig
const resp = try client.sendOne("965XXXXXXXX", "Test", null);
if (resp.isError()) {
    std.debug.print("[{s}] {s}\n", .{ resp.code.?, resp.description.? });
    if (resp.action) |action| {
        std.debug.print("Fix: {s}\n", .{action});
    }
}
```

Numbers blocked by their owner get no SMS and cost nothing: an OK result lists them in `blocked_numbers` (`null` when none; free the slice with your allocator, `BulkSendResult.deinit()` does it for you), and when all are blocked the code is `ERR038`.

### Unknown outcome and client reference

- If a send may have reached kwtSMS but the answer was lost (no reply within 30 seconds, connection reset or closed, HTTP 5xx, empty or non-JSON reply), the result has code `UNKNOWN_OUTCOME`. Check the Sending Queue or message reports in your account before you send again. It is never retried automatically. A failure before the request left (name lookup, connection refused, TLS handshake) is still `NETWORK`.
- A bulk send goes on after a lost batch. `sendBulk()` lists it in `batch_errors`; `send()` answers `PARTIAL` with code `UNKNOWN_OUTCOME`, the totals of the accepted batches, and the batches without a clear answer in `unanswered_batches` and the refused or unsent ones in `failed_batches` (index 0 is batch 1; a batch is 200 of your valid numbers after duplicates are removed). The two sets hold 1024 batches; `batches_not_listed` is the number of later batches, which are in neither set whatever happened to them (`batches_accepted` still counts the accepted ones). Do not send the accepted batches again. Each item of `sendBulk()`'s `batch_errors` has its batch number in `batch`. When no batch was accepted and at least one was lost, `sendBulk()` also sets `code` to `UNKNOWN_OUTCOME`.
- `sendWithRef()` takes an optional client reference (max 128 characters, up to 200 numbers per call, kept in the memory of this client only, never sent to the API). A reference with more than 200 numbers is an input error and nothing is sent. The same reference after an OK or unknown result returns that result and sends nothing. While the first send is running it returns `SEND_IN_PROGRESS`. Any other error does not keep the reference. The same reference with other numbers, message, sender ID or test mode returns `REFERENCE_REUSED` and nothing is sent, also while the first send is running (the order of the numbers and duplicates do not count): use a new reference for each new message. Only the last 1000 references are remembered; the oldest finished ones are dropped, and one whose send is still running is always kept. Call `client.deinit()` to free them.

```zig
const resp = try client.sendWithRef(&.{"965XXXXXXXX"}, "Your OTP for MYAPP is: 123456", null, "order-1042-otp");
if (resp.code) |code| {
    if (std.mem.eql(u8, code, "UNKNOWN_OUTCOME")) {
        std.debug.print("{s}\n", .{resp.action.?}); // check the account before you send again
    }
}
```

### User-facing error mapping

Raw API errors should never be shown to end users. Map them:

| Situation | API error | Show to user |
|-----------|----------|--------------|
| Invalid phone number | ERR006, ERR025 | "Please enter a valid phone number in international format (e.g., +965 XXXX XXXX)." |
| Wrong credentials | ERR003 | "SMS service is temporarily unavailable. Please try again later." (log + alert admin) |
| No balance | ERR010, ERR011 | "SMS service is temporarily unavailable. Please try again later." (alert admin) |
| Country not supported | ERR026 | "SMS delivery to this country is not available." |
| Rate limited | ERR028 | "Please wait a moment before requesting another code." |
| Message rejected | ERR031, ERR032 | "Your message could not be sent. Please try again with different content." |
| Queue full | ERR013 | "SMS service is busy. Please try again in a few minutes." (library retries automatically) |
| Network error | Connection timeout | "Could not connect to SMS service." |

### Error Codes

| Code | Description | Action |
|------|-------------|--------|
| ERR001 | API disabled | Enable at kwtsms.com -> Account -> API |
| ERR003 | Wrong credentials | Check KWTSMS_USERNAME / KWTSMS_PASSWORD |
| ERR006 | No valid numbers | Include country code (e.g., 965XXXXXXXX) |
| ERR008 | Sender ID banned | Use a different registered sender ID |
| ERR009 | Empty message | Provide non-empty message text |
| ERR010 | Zero balance | Recharge at kwtsms.com |
| ERR013 | Queue full | Wait and retry |
| ERR024 | IP not whitelisted | Add IP at kwtsms.com -> API -> IP Lockdown |
| ERR025 | Invalid number | Include country code |
| ERR026 | Country not active | Contact kwtSMS support |
| ERR028 | Sent to the same number too soon. | Duplicate SMS protection is on for the account: wait for its window (10 seconds by default) before resending |
| ERR038 | Number does not accept SMS from kwtSMS | Nothing was charged. Do not send to this number again |

All documented error codes are mapped. Use `kwtsms.errors.getAction("ERR003")` to look up any code.

## Phone Number Formats

All formats are accepted and normalized automatically:

| Input | Normalized | Valid? |
|-------|-----------|--------|
| `965XXXXXXXX` | `965XXXXXXXX` | Yes |
| `+965XXXXXXXX` | `965XXXXXXXX` | Yes |
| `00965XXXXXXXX` | `965XXXXXXXX` | Yes |
| `965 XXXX XXXX` | `965XXXXXXXX` | Yes |
| `965-XXXX-XXXX` | `965XXXXXXXX` | Yes |
| `(965) XXXXXXXX` | `965XXXXXXXX` | Yes |
| `٩٦٥XXXXXXXX` | `965XXXXXXXX` | Yes |
| `۹۶۵XXXXXXXX` | `965XXXXXXXX` | Yes |
| `+٩٦٥XXXXXXXX` | `965XXXXXXXX` | Yes |
| `٠٠٩٦٥XXXXXXXX` | `965XXXXXXXX` | Yes |
| `٩٦٥ XXXX XXXX` | `965XXXXXXXX` | Yes |
| `٩٦٥-XXXX-XXXX` | `965XXXXXXXX` | Yes |
| `965` + Arabic-Indic local digits | `965XXXXXXXX` | Yes |
| `123456` (too short) | rejected | No |
| `user@gmail.com` | rejected | No |

### Test Numerals

Use these for copy-paste testing of Arabic/Persian digit normalization:

| Script | Digits | Example Phone |
|--------|--------|---------------|
| Latin | `0123456789` | `965XXXXXXXX` |
| Arabic-Indic | `٠١٢٣٤٥٦٧٨٩` | `٩٦٥XXXXXXXX` |
| Extended Arabic-Indic (Persian/Urdu) | `۰۱۲۳۴۵۶۷۸۹` | `۹۶۵۱۲۳۴۵۶۷۸` |
| Mixed (Arabic-Indic + Latin) | | `٩٦٥` + Latin local digits |

All variants normalize to Latin digits before sending.

## Test Mode

**Test mode** (`KWTSMS_TEST_MODE=1`) sends your message to the kwtSMS queue but does NOT deliver it to the handset. Its credits are held until you delete it from the Sending Queue in your kwtsms.com account. Use this during development.

**Live mode** (`KWTSMS_TEST_MODE=0`) delivers the message for real and deducts credits. Always develop in test mode and switch to live only when ready for production.

## Sender ID

A **Sender ID** is the name that appears as the sender on the recipient's phone (e.g., "MY-APP" instead of a random number).

| | Promotional | Transactional |
|--|-------------|---------------|
| **Use for** | Bulk SMS, marketing, offers | OTP, alerts, notifications |
| **Delivery to DND numbers** | Blocked/filtered, credits lost | Bypasses DND (whitelisted) |
| **Speed** | May have delays | Priority delivery |
| **Cost** | 10 KD one-time | 15 KD one-time |

`KWT-SMS` is a shared test sender. It causes delivery delays, is blocked on Virgin Kuwait, and should never be used in production. Register your own private Sender ID through your kwtSMS account. For OTP/authentication messages, you need a **Transactional** Sender ID to bypass DND (Do Not Disturb) filtering. Sender ID is **case sensitive**.

## Best Practices

### Always save msg-id and balance-after

```zig
if (resp.isOk()) {
    // Save immediately: you need msg-id for status/DLR, and balance-after
    // eliminates the need to call balance() separately
    db.save(resp.msg_id.?, resp.balance_after.?);
}
```

### Validate locally before calling the API

```zig
const validation = try kwtsms.validatePhoneInput(allocator, user_input);
if (!validation.valid) {
    // Return error to user without hitting the API
    return validation.err.?;
}
```

### OTP requirements

- Always include app/company name: `"Your OTP for APPNAME is: 123456"`
- Resend timer: minimum 3-4 minutes (KNET standard is 4 minutes)
- OTP expiry: 3-5 minutes
- New code on resend: always generate a fresh code, invalidate previous
- Use Transactional Sender ID for OTP (not Promotional, not KWT-SMS)
- One number per OTP request: never batch OTP sends

### Thread safety

The `KwtSMS` client is thread-safe. Cached balance uses `std.Thread.Mutex` for synchronization. Create one instance and share it across threads.

## Timestamps

`unix-timestamp` values in API responses are in **GMT+3 (Asia/Kuwait)** server time, not UTC. Convert when storing or displaying.

## Security Checklist

Before going live:

- [ ] Bot protection enabled (CAPTCHA for web)
- [ ] Rate limit per phone number (max 3-5/hour)
- [ ] Rate limit per IP address (max 10-20/hour)
- [ ] Rate limit per user/session if authenticated
- [ ] Monitoring/alerting on abuse patterns
- [ ] Admin notification on low balance
- [ ] Test mode OFF (`KWTSMS_TEST_MODE=0`)
- [ ] Private Sender ID registered (not `KWT-SMS`)
- [ ] Transactional Sender ID for OTP (not promotional)

## What's Handled Automatically

- **Phone normalization**: `+`, `00`, spaces, dashes, dots, parentheses stripped. Arabic-Indic digits converted. Leading zeros removed.
- **Duplicate phone removal**: If the same number appears multiple times (in different formats), it is sent only once.
- **Message cleaning**: Emojis removed (codepoint-safe). Hidden control characters (BOM, zero-width spaces, directional marks) removed. HTML tags stripped. Arabic-Indic digits in message body converted to Latin.
- **Batch splitting**: More than 200 numbers are automatically split into batches of 200 with 1s delay between batches.
- **Error enrichment**: Every API error response includes an `action` field with a developer-friendly fix hint.
- **Credential masking**: Passwords are always masked as `***` in log files. Never exposed.
- **Balance caching**: Balance is cached from every `verify()` and `send()` response. `balance()` falls back to the cached value on API failure.

## Examples

See the [`examples/`](examples/) directory:

| Example | Description |
|---------|-------------|
| [00_raw_api](examples/00_raw_api.zig) | Raw HTTP calls to every API endpoint (no library, copy-paste ready) |
| [01_basic_usage](examples/01_basic_usage.zig) | Verify credentials, send SMS, check balance |
| [02_otp_flow](examples/02_otp_flow.zig) | Validate phone, send OTP with best practices |
| [03_bulk_sms](examples/03_bulk_sms.zig) | Bulk send with >200 number batching |
| [04_error_handling](examples/04_error_handling.zig) | All error paths, user-facing message mapping |
| [05_otp_production](examples/05_otp_production.zig) | Production OTP: rate limiting, expiry, secure code generation |

Build and run an example: `zig build example-00`

## Testing

```bash
# Unit tests (no credentials needed)
zig build test

# Integration tests (real API, test mode: not delivered; delete the queued test messages from the Sending Queue to release their held credits)
ZIG_USERNAME=zig_username ZIG_PASSWORD=zig_password zig build test-integration
```

## Logging

No log file is written by default. To keep one, set `log_file` or `KWTSMS_LOG_FILE` to a full path outside any web folder: it holds phone numbers and message texts. JSONL format, one line per API call. Password is always masked as `***`.

```json
{"ts":"2026-03-06T12:00:00Z","endpoint":"send","request":{...},"response":{...},"ok":true,"error":null}
```

## FAQ

**1. My message was sent successfully (result: OK) but the recipient didn't receive it. What happened?**

Check the **Sending Queue** at [kwtsms.com](https://www.kwtsms.com/login/). If your message is stuck there, it was accepted by the API but not dispatched. Common causes are emoji in the message, hidden characters from copy-pasting, or spam filter triggers. Delete it from the queue to recover your credits. Also verify that `test` mode is off (`KWTSMS_TEST_MODE=0`). Test messages are queued but never delivered.

**2. What is the difference between Test mode and Live mode?**

**Test mode** (`KWTSMS_TEST_MODE=1`) sends your message to the kwtSMS queue but does NOT deliver it to the handset. Its credits are held until you delete it from the Sending Queue in your kwtsms.com account. Use this during development. **Live mode** (`KWTSMS_TEST_MODE=0`) delivers the message for real and deducts credits. Always develop in test mode and switch to live only when ready for production.

**3. What is a Sender ID and why should I not use "KWT-SMS" in production?**

A **Sender ID** is the name that appears as the sender on the recipient's phone (e.g., "MY-APP" instead of a random number). `KWT-SMS` is a shared test sender. It causes delivery delays, is blocked on Virgin Kuwait, and should never be used in production. Register your own private Sender ID through your kwtSMS account. For OTP/authentication messages, you need a **Transactional** Sender ID to bypass DND (Do Not Disturb) filtering.

**4. I'm getting ERR003 "Authentication error". What's wrong?**

You are using the wrong credentials. The API requires your **API username and API password**, NOT your account mobile number. Log in to [kwtsms.com](https://www.kwtsms.com/login/), go to Account, and check your API credentials. Also make sure you are using POST (not GET) and `Content-Type: application/json`.

**5. Can I send to international numbers (outside Kuwait)?**

Yes, to about 200 countries. On new accounts international sending is off. Ask kwtSMS support to open the countries you need. International sending has a daily limit; over it, the API returns ERR035. The countries and prices are on https://www.kwtsms.com/coverage/.

Rules in short:
- Transactional messages only (OTP, payment links). No bulk or promotional messages.
- The Sender ID abroad is KWT-SMS. You can register your own Sender ID in a country only if you hold an active business license in that country (same name as in Kuwait).
- Many networks abroad filter messages with links, and the credits are still deducted.
- International traffic has limits (share of your traffic, warnings and a daily maximum). International coverage also raises your exposure to bot abuse, so protect your OTP and sign-up forms (CAPTCHA, rate limits).

Current rules, limits and credits per country: https://www.kwtsms.com/faq/send-international-sms-messages.html

**6. Why does my message show "KWT-SMS" as the sender abroad?**

Outside Kuwait, messages are sent with the Sender ID KWT-SMS. Your own Sender ID works in another country only if you hold an active business licence in that country (same name as in Kuwait). Inside Kuwait, your own Sender ID shows as usual.

<div dir="rtl">

**لماذا يظهر اسم المرسل "KWT-SMS" عند الإرسال إلى خارج الكويت؟**

خارج الكويت تُرسل الرسائل باسم المرسل KWT-SMS. لا يعمل اسم المرسل الخاص بكم في دولة أخرى إلا إذا كان لديكم ترخيص تجاري ساري في تلك الدولة (بنفس الاسم المستخدم في الكويت). داخل الكويت يظهر اسم المرسل الخاص بكم كالمعتاد.

</div>

## Help & Support

- **[kwtSMS FAQ](https://www.kwtsms.com/faq/)**: Answers to common questions about credits, sender IDs, OTP, and delivery
- **[kwtSMS Support](https://www.kwtsms.com/support.html)**: Open a support ticket or browse help articles
- **[Contact kwtSMS](https://www.kwtsms.com/#contact)**: Reach the kwtSMS team directly for Sender ID registration and account issues
- **[API Documentation (PDF)](https://www.kwtsms.com/doc/KwtSMS.com_API_Documentation_v41.pdf)**: kwtSMS REST API v4.1 full reference
- **[Best Practices](https://www.kwtsms.com/articles/sms-api-implementation-best-practices.html)**: SMS API implementation best practices
- **[Integration Test Checklist](https://www.kwtsms.com/articles/sms-api-integration-test-checklist.html)**: Pre-launch testing checklist
- **[Sender ID Help](https://www.kwtsms.com/sender-id-help.html)**: How to register, whitelist, and troubleshoot sender IDs
- **[kwtSMS Dashboard](https://www.kwtsms.com/login/)**: Recharge credits, buy Sender IDs, view message logs, manage coverage
- **[Other Integrations](https://www.kwtsms.com/integrations.html)**: Plugins and integrations for other platforms and languages

## License

[MIT](LICENSE)
