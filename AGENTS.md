# Agent guide

Instructions for any coding agent (Claude, Codex, Gemini, or others) working in this repository. They apply to every change, however small.

## Repository map

| Path | What it is |
|---|---|
| `CardLedger/` | SwiftUI iOS app (`CardLedger/CardLedger/`). `Engine/` holds reward, benefit and fee logic; `Import/` holds PDF, CSV and OFX/QFX statement parsers; `Sync/` talks to the owner service; `Persistence/` is the SQLCipher store and encrypted archive export/restore; `Views/` is UI. Edit `CardLedger/catalog-src/build_catalog.py` and run it rather than editing `CardLedger/CardLedger/Resources/catalog.json` directly. Tests live in `CardLedger/Tests/`. |
| `owner-service/` | Node (>= 23.6) TypeScript API, run directly with `node` (no build step). Accounts, sign-in factors, Plaid connections, webhooks. Tests live in `owner-service/test/`. |
| `security/` | Semgrep rules and Python scanners run by `.github/workflows/security-scans.yml`. |
| `*.md` at the root | Design notes and reports. |

## Code style

**General**
- Match the style of the file you are editing; do not reformat code you are not changing.
- Keep changes focused on the task. No drive-by refactors, renames or dependency upgrades unless asked.
- Prefer small, named helpers over long functions. Comments explain *why*, not *what*; add one when the reason is not obvious from the code (security choices, issuer quirks, date edge cases).
- No new dependencies without a stated reason. Pin GitHub Actions to a commit SHA with a version comment, as the existing workflows do.
- Never read, print, or modify `owner-service/.env`, `owner-service/data/`, or real bank statements, and never run commands against live AWS, Plaid, or SES resources unless explicitly authorized.

**Swift (`CardLedger`)**
- Follow Swift 6 concurrency rules while the targets use Swift 5 language mode. Keep UI state on the main actor. Use `@unchecked Sendable` or `nonisolated(unsafe)` only with a comment explaining why it is safe.
- Represent calendar dates as UTC-normalized `Date` values using `Day` helpers. Use `Day.toLocal` (local noon) and `Day.fromLocal` for `DatePicker` bindings, `Day.format` for display, and `Day.ymd` with local `DateComponents` for local wall-clock triggers such as reminders.
- Represent monetary amounts with `Money` (signed integer minor units plus `CurrencyCode`). Do not accumulate or compare money in `Double` (round to cents only at ingestion or estimation boundaries such as `Money.dollars`), and never mix currencies in arithmetic or comparisons.
- Parsers must treat unrecognized or ambiguous input (for example `a/b/yyyy` dates where both parts are 12 or less) as unknown and leave it for the owner, never guess.
- Never log—or include in diagnostics reports—transaction descriptions, merchant or card names, amounts, account numbers, emails, or tokens. Keep lock-screen notifications generic (no card, bank, or benefit names, and no amounts).

**TypeScript (`owner-service`)**
- `strict` TypeScript, ES modules, `.ts` import specifiers (`./store.ts`). Must pass `npm run typecheck`.
- Validate expected request body fields, path parameters, and headers explicitly; reject invalid or malformed input with a typed `AuthError` or `HttpError` (4xx), not a 500.
- Seal Plaid access tokens and authenticator seeds at rest with `Sealer` using an owner- and purpose-bound encryption context (`{ purpose, userId, ... }`). Keep them out of logs and keep Plaid access tokens out of client responses. Return a new authenticator seed only to the recently authenticated owner in the HTTPS enrollment response with caching disabled. Use `safeEqual` for direct secret comparisons.
- Adding, changing, or removing a sign-in factor (password, authenticator, passkey) requires a recent sign-in (`recent(claims)`), optimistic concurrency via `saveSecurity`, and advancing the security `epoch` to invalidate all existing sessions before issuing a replacement to the initiating client.
- Rate-limit unauthenticated routes by client address and authenticated routes by account. Preserve additional per-account or per-credential limits on sign-in flows. Read `X-Forwarded-For` only when `TRUST_PROXY=1` and the peer address is loopback (behind the single trusted loopback proxy), and only the rightmost entry that the proxy itself appended.
- Keep the store interface in sync across `store.ts` (memory) and `dynamoStore.ts`.

## Tests

Every behaviour change ships with a test that fails without it. Bug fixes add a regression test for the exact input that broke.

The owner-service integration suite starts a loopback mock with synthetic settings and local sealing. Keep its startup isolated from the checkout's `.env`, inherited service and AWS settings, and live services.

```bash
cd owner-service && npm run typecheck && npm test
```

Use `xcrun simctl list devices available` to find the ID of an installed iPhone simulator running iOS 18 or later. Replace `SIMULATOR_ID` in the test command.

```bash
cd CardLedger && xcodebuild test -project CardLedger.xcodeproj -scheme CardLedger -destination 'platform=iOS Simulator,id=SIMULATOR_ID' -onlyUsePackageVersionsFromResolvedFile
```

For a newly created simulator, `xcrun simctl bootstatus SIMULATOR_ID -b` waits for first-boot setup to finish before testing.

When changing `CardLedger/catalog-src/build_catalog.py`, rebuild and validate `catalog.json` with `python3 CardLedger/catalog-src/build_catalog.py`.

```bash
python3 -m unittest discover -s security && python3 security/scan_source.py --offline
```

`scan_source.py` requires the pinned Semgrep environment described in `security/README.md` (do not install unpinned Semgrep globally). When changing npm or Swift dependencies, also run `cd owner-service && npm audit --package-lock-only --ignore-scripts --audit-level=high --include=dev` and `python3 security/scan_swift_dependencies.py`.

Run the suites for every area you touched. If you could not run one, say so in your final message; never claim tests pass without running them.

## Self-review before every commit (required)

Before running `git commit`, read your full staged diff (`git diff --staged`) as a reviewer who did not write it, and work through this list. Fix what you find, then re-run the tests. Do not commit until every item holds.

**Correctness**
- [ ] The change does what was asked, and nothing else.
- [ ] Edge cases are handled: empty input, missing fields, ambiguous dates, time zones and month ends, refunds and negative amounts, duplicate or out-of-order events, cancelled tasks.
- [ ] Every new code path is exercised by a test, and the tests pass.

**Safety and security**
- [ ] No secrets, tokens, keys, real account numbers or personal data in code, tests, fixtures, logs or commit messages.
- [ ] All external input (HTTP bodies, headers, Plaid payloads, imported PDF/CSV/OFX/QFX files, and `.cardledger` archives) is validated before use.
- [ ] Account routes require a valid session and enforce ownership. Public routes expose only intended data. Sign-in and refresh routes verify their own credentials or challenges, and webhooks verify the provider signature before processing input.
- [ ] Session, key and factor changes revoke what they replace.
- [ ] Errors fail closed: a failed check denies access or skips the action, never proceeds.
- [ ] No new network destinations, permissions, entitlements or data leaving the device without a stated reason.
- [ ] Destructive operations (deletes, migrations, overwrites of keys or databases) are guarded and reversible where possible.

**Quality**
- [ ] No dead code, debugging output, commented-out blocks or TODOs without an owner.
- [ ] Names and comments are accurate after the change.
- [ ] Docs (`README.md` files) are updated when setup, commands or behaviour change.

If the review finds a problem you cannot fix within the task, stop and report it instead of committing around it.

## Commits

- Commit only when the user asks. Direct commits to `main` are allowed. Push only when explicitly authorized, review the entire outgoing commit range for changes outside that authorization, and do not push if required checks failed or could not be run without explicit user confirmation. Force-push, rewrite published history, or run destructive Git commands (`git reset --hard`, `git clean`, reverting unrelated local changes) only when explicitly authorized for that action.
- One logical change per commit. Stage specific files; do not commit `.DS_Store`, `node_modules`, `__pycache__`, `.env`, `owner-service/data/`, `*.sqlite*`, `.cardledger` exports, real bank statements, or other local data.
- **Subject:** imperative mood, capitalized, no trailing period, at most about 72 characters, describing the user-visible effect. Examples from history:
  - `Let the owner change a card's product`
  - `Parse Amex Canada PDF statements`
  - `Fix statement payment-due reminder review findings`
- **Body:** blank line after the subject, wrapped at about 72 columns. Explain what changed and why; use `-` bullets for several distinct fixes. Mention added regression tests.
- **Trailers:** use `Co-authored-by` for accurate attribution with the contributor's established identity. A `Signed-off-by` records the named person's attestation that they have the right to submit the contribution. Add it only when that person provides or explicitly authorizes the attestation for the contribution.
