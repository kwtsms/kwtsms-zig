# Changelog

All notable changes to kwtsms-zig are documented here.

Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Versioning follows [Semantic Versioning](https://semver.org/).

---

## [Unreleased]

### Changed
- One API call takes up to 500 numbers, before 200. A longer list is split into groups of 500.
- The list of error codes matches the API documentation: ERR005 and ERR034 are gone.

### Fixed
- A local number of 9 digits or less keeps its 0 when it starts like a foreign country code (98000000).
- `validate()` works with lists of any length.

## [0.8.1] - 2026-12-31

### Changed
- If you use a log file: after the update, delete the log files that older versions wrote.

### Fixed
- Bug fixes.

## [0.8.0] - 2026-12-30

### Added
- `UNKNOWN_OUTCOME` result code: a send that may have reached kwtSMS but got no clear answer is now reported as such and is never retried automatically. Check your account before you send it again.
- `sendWithRef()`: give a send your own reference so that a repeat of it is not sent twice (up to 200 numbers per call; more is refused).
- `REFERENCE_REUSED` result code: a reference used again for a different message is refused and nothing is sent.
- `ApiResponse.already_sent`: set when a reference returned an earlier OK result.
- A send now gives up after 30 seconds without a reply.
- A send to more than 200 numbers now says which batches got no answer or were not accepted, so you do not send the accepted ones again.
- `BulkSendResult.code`: `UNKNOWN_OUTCOME` when no batch was confirmed and at least one got no clear answer.

### Changed
- Message cleaning keeps text such as "1 < 2", and phone numbers with digits other than 0-9, Arabic or Persian are refused.

### Fixed
- Bug fixes.

## [0.7.1] - 2026-12-24

### Changed
- The client writes a log file only when you give it a path. If you want a log, use a full path outside any web folder. A path that you already set in `KWTSMS_LOG_FILE` stays in use. Delete any `kwtsms.log` that an older version left in your project folder.

## [0.7.0] - 2026-12-20

### Added
- Error codes ERR034, ERR035, ERR036, ERR037 (HTTPS required).

### Changed
- Breaking: credit values keep decimals: `ApiResponse.points_charged` is `?f64` (was `?i64`), `BulkSendResult.points_charged` is `f64` (was `i64`).
- Credit values use the exact decimal values when the API sends them.
- KWTSMS_TEST_MODE accepts 1, true, yes or on, in any case, like the other kwtSMS libraries.

### Fixed
- Bug fixes.

## [0.6.0] - 2026-11-17

This release needs Zig 0.17 or later. On an older Zig, stay on 0.5.0.

### Changed

- Requires Zig 0.17 (was 0.13). `build.zig.zon` now has an enum-literal name and a fingerprint, and `minimum_zig_version` is 0.17.0. CI and release builds use Zig 0.17.1.
- `KwtSMS.fromEnv(allocator, environ, env_file)` and `env.loadConfig(allocator, environ, env_file)` take the process environment as a new second argument (Zig 0.16+ has no global environment); pass `init.environ` from `main(init: std.process.Init.Minimal)`. Environment lookup is POSIX only.

## [0.5.0] - 2026-11-06

### Added

- Client identifies itself with its name and version; `client.setAppName()` for your app.

### Changed

- Package author and license holder are now kwtSMS.

---

## [0.4.0] - 2026-03-13

### Changed
- Bug fixes.

---

## [0.3.0] - 2026-03-13

### Added
- `ValidateResult` reports locally rejected numbers.
- Cleanup methods for bulk results and `.env` configuration.

### Changed
- Bug fixes.

---

## [0.2.0] - 2026-03-07

### Added
- Country-specific phone number validation (60+ countries).
- Trunk prefix handling.

### Changed
- Zig 0.13 compatibility.

---

## [0.1.0] - 2026-03-06

### Added
- Initial release of the kwtSMS Zig client library.
- Full API coverage: send, bulk send, validate, balance, sender IDs, coverage, status, delivery reports.
- Phone and message cleaning utilities.
- Cached balance, JSONL logging and `.env` support.
- Error codes with recommended actions.
- Number deduplication.
- CLI tool and six runnable examples.
- CI and release workflows.
- Zero external dependencies.
