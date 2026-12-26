# Agent guide — Money app

This file is the **source of truth** for AI agents and contributors working on this repo. Read it before changing auth, DB, or server actions.

## What this app is

Personal finance tracker (Next.js App Router): Bank of Baroda PDF import, transactions, categories, splits/reimbursements, dashboard/net spend. Stack: **Bun**, **Next.js 16**, **Drizzle ORM**, **Neon Postgres** (via `postgres` TCP driver + `drizzle-orm/postgres-js`), **Auth.js v5** (next-auth beta), **Effect** (ingest pipeline).

Multi-tenant by `user_id`: every domain row belongs to a user. One special legacy user id holds pre-auth data (see below).

---

## Auth model (current)

| Topic | Choice |
|-------|--------|
| Provider | Credentials (email + password) |
| Sessions | **JWT** (`session.strategy: "jwt"`) — required for Credentials; DB `session` table exists for future OAuth |
| Adapter | DrizzleAdapter — users/accounts stored; JWT avoids per-request session DB reads on Neon |
| Password hashing | `bcryptjs` cost **12** via [`src/lib/password.ts`](src/lib/password.ts) |
| Revocation | `user.token_version` — JWT embeds version; mismatch forces re-login; bump via [`scripts/bump-token-version.ts`](scripts/bump-token-version.ts) |
| Registration | **Open** — [`src/app/auth/actions.ts`](src/app/auth/actions.ts) `registerUser` + `/register` |
| Route protection | [`middleware.ts`](middleware.ts) exports `auth`; public: `/login`, `/register`, `/api/auth/*`, `/api/mcp` (bearer-only) |

### Legacy owner / seed user (do not break)

Pre-auth, all finance data was keyed to a fixed user:

```ts
SEED_USER_ID = "00000000-0000-0000-0000-000000000001"
```

Defined in [`src/db/constants.ts`](src/db/constants.ts).

**Bootstrap** ([`scripts/bootstrap-owner.ts`](scripts/bootstrap-owner.ts)) sets `email` + `password_hash` on **that same row** — no FK migration, no second user for legacy data. The first human operator logs in as this user and sees all historical transactions/imports.

New users get a **new UUID** via registration; they start with empty data (`ensureDefaultCategories` + `getOrCreateAccountForBank` on first use).

---

## Key files map

### Auth

| File | Role |
|------|------|
| [`src/auth.ts`](src/auth.ts) | NextAuth config, Credentials `authorize`, jwt/session callbacks, `authorized` for middleware |
| [`src/app/api/auth/[...nextauth]/route.ts`](src/app/api/auth/[...nextauth]/route.ts) | GET/POST handlers |
| [`middleware.ts`](middleware.ts) | Re-exports `auth` as middleware |
| [`src/lib/auth/require-current-user.ts`](src/lib/auth/require-current-user.ts) | `requireCurrentUser()` (pages → redirect `/login`), `requireCurrentUserAction()` (actions → throw) |
| [`src/lib/auth/ownership.ts`](src/lib/auth/ownership.ts) | `assertTransactionOwned`, `assertCategoryOwned`, `assertCounterpartyOwned`, `assertSplitParticipantOwned`, `assertTransactionsOwned`, `assertAccountOwned` |
| [`src/lib/auth/forbidden.ts`](src/lib/auth/forbidden.ts) | `ForbiddenError` / `throwForbidden()` |
| [`src/lib/rate-limit.ts`](src/lib/rate-limit.ts) | Upstash login/register limits; **no-op** if `UPSTASH_*` unset (warns in dev) |
| [`src/types/next-auth.d.ts`](src/types/next-auth.d.ts) | `session.user.id` typing |
| [`src/components/SessionProvider.tsx`](src/components/SessionProvider.tsx) | Client wrapper for `signIn`/`signOut` |

### Data access

| File | Role |
|------|------|
| [`src/db/index.ts`](src/db/index.ts) | App DB client (`postgres.js` + `resolveDatabaseUrl`) — has `import "server-only"` |
| [`src/db/connection-url.ts`](src/db/connection-url.ts) | Strips `channel_binding` from `DATABASE_URL` |
| [`src/db/schema.ts`](src/db/schema.ts) | Drizzle schema; Auth.js tables use names `user`, `account`, `session`; domain bank accounts are **`money_account`** |
| [`src/db/money-account.ts`](src/db/money-account.ts) | `getOrCreateAccountForBank(userId, "bob")` |
| [`scripts/lib/db.ts`](scripts/lib/db.ts) | **CLI-only** DB client (no `server-only`) — use in `scripts/*` |
| [`src/lib/mcp/auth.ts`](src/lib/mcp/auth.ts) | Single bearer authentication seam for `/api/mcp` |
| [`src/lib/mcp/server.ts`](src/lib/mcp/server.ts) | Scope-filtered MCP tools; injected actor operations |
| [`src/lib/mcp/token-store.ts`](src/lib/mcp/token-store.ts), [`draft-store.ts`](src/lib/mcp/draft-store.ts) | Tenant-scoped tokens and proposed tag drafts |
| [`src/app/api/mcp/route.ts`](src/app/api/mcp/route.ts) | Stateless Streamable HTTP endpoint |

### Pages (all use auth + tenant scope)

| Route | Notes |
|-------|--------|
| `/` | Dashboard; imports for default period filtered by `account.id` |
| `/transactions` | |
| `/timeline` | Imports for period scoped by account |
| `/reimbursements` | |
| `/connections` | Create and revoke MCP tokens |
| `/import` | **Recent imports** must filter `imports.account_id = account.id` (was a global leak pre-auth) |
| `/login`, `/register` | Public |

Pattern on every protected page:

```ts
const user = await requireCurrentUser();
const account = await getOrCreateAccountForBank(user.id, "bob");
// scope queries with account.id and/or user.id
```

### Server actions (must stay secured)

**Actions use `defineAction`** ([`src/lib/action/`](src/lib/action/)): authentication, input decoding, production-safe results. Money writes then call the shared ledger cores through `fromLedger`. Migration plan: [`docs/plans/effect-tanstack-adoption.md`](docs/plans/effect-tanstack-adoption.md).

```ts
"use server";
import { Effect, Schema } from "effect";
import { defineAction } from "@/lib/action/define-action";
import { fromLedger } from "@/lib/action/ledger";
import { CurrentUser } from "@/lib/action/services";

export const deleteSplit = defineAction("deleteSplit", {
  input: Schema.Struct({ transactionId: Schema.String }), // decodes the raw arg; undeclared fields are dropped
  revalidate: ["/transactions", "/reimbursements", "/"],   // only on success
  handler: Effect.fn("deleteSplit")(function* (input) {
    const user = yield* CurrentUser;                        // from the session, never from input
    const account = yield* Effect.promise(() => getOrCreateAccountForBank(user.id, "bob"));
    return yield* fromLedger(() =>
      deleteSplitForActor({ actor: { userId: user.id, accountId: account.id }, source: "app" }, input),
    );
  }),
});
```

- Returns `ActionResult<T>` = `{ ok: true, data } | { ok: false, code, message, field? }`. **Never `throw new Error(msg)` for an expected failure:** Next replaces thrown messages with a digest in production (verified 2026-11-02). In handlers, fail with `Invalid` / `Conflict` / `NotFound` / `Forbidden` / `Unavailable` from [`errors.ts`](src/lib/action/errors.ts). In ledger cores, throw `LedgerError` with a code; [`fromLedger`](src/lib/action/ledger.ts) maps every `LedgerErrorCode` (exhaustive switch, so a new code fails typecheck until mapped) and `ForbiddenError` → FORBIDDEN. Anything else is a defect: logged, generic message.
- Clients call actions through `callAction()` / `useAction()` and render `result.message`, or `unwrap(result)` where a throw is wanted (assistant `ops.ts`, TanStack Query). Never read `err.message` from a thrown action error.
- No session → `UNAUTHENTICATED` before input is decoded. `definePublicAction` (no `CurrentUser`) is for session-less actions only (registration); `asFormAction` adapts an action for `useActionState` and keeps the no-JS form post working.
- The input schema must never carry `userId` / `accountId`; take them from `CurrentUser`.
- `bun run check:actions` fails on any unwrapped export in a `"use server"` file. Its legacy set is empty. Logic belongs in a server-only `*-handlers.ts` module exporting `ActionSpec` objects; the `"use server"` module only exports `defineAction` wrappers and client-safe type-only re-exports.

**Server action modules (all migrated):** authentication comes from the action layer before decoding. Handlers take the user from `CurrentUser`, then check ownership for every client-supplied id. Never trust `userId` or `accountId` from the client.

| File | Exports |
|------|---------|
| [`src/app/import/actions.ts`](src/app/import/actions.ts) | `uploadStatement` (1) |
| [`src/app/transactions/actions.ts`](src/app/transactions/actions.ts) | 9 (category, counterparty, transfer, review flag, note, candidates, bulk note, autoDetectTransfers, linked preview) |
| [`src/app/transactions/split-actions.ts`](src/app/transactions/split-actions.ts) | 4 (createSplit, deleteSplit, recordSettlement, clearSettlement) |
| [`src/app/transactions/net-event-actions.ts`](src/app/transactions/net-event-actions.ts) | `saveNetEvent`, `deleteNetEvent` |
| [`src/app/reimbursements/actions.ts`](src/app/reimbursements/actions.ts) | Cash settlements and participant writeoffs (4) |
| [`src/app/reimbursements/owed-expense-actions.ts`](src/app/reimbursements/owed-expense-actions.ts) | Create/update/delete owed expenses (3) |
| [`src/app/auth/actions.ts`](src/app/auth/actions.ts) | `registerUser` |
| [`src/app/assistant/actions.ts`](src/app/assistant/actions.ts) | 5, all read-only (bootstrap, turn, card data, blank card, apply-to-all preview) — see Ask Money below |
| [`src/app/assistant/tag-actions.ts`](src/app/assistant/tag-actions.ts) | Tag a month (`suggestTagChunk` is a draft), `applySuggestedTags`, `undoSuggestedTags`, context notes, `rememberPayeeDefault` |
| [`src/app/connections/actions.ts`](src/app/connections/actions.ts) | `listMcpTokens`, `createMcpToken`, `revokeMcpToken`, `listLedgerChanges`, `undoLedgerChange` |
| [`src/app/assistant/proposed-tag-actions.ts`](src/app/assistant/proposed-tag-actions.ts) | `openProposedTagDraft`, `resolveProposedTagDraft` (draft lists come from the bootstrap library reads) |

All exports above return `ActionResult<T>` (registration adapts it to form state). Successful values keep their previous shape without the old `ok` field; revoke, draft resolution, note deletion and ledger Undo return no data. The old `error`/`reason` text is the failure's `message`. Two results stay **success data** on purpose: `rememberPayeeDefault`'s confirmation `{ confirm: true, existingCategoryId, existingCategoryName, nextCategoryName }` (check `data.confirm` before reporting a save), and `listLedgerChanges`'s missing-migration `{ available: false, nextCursor: null, rows: [] }`. Tag apply/undo keep per-row failures in data. Server components read the scoped libraries directly and never call actions.

Transaction-field, payee-default, split, settlement (bank/cash/writeoff), net-event and owed-expense writes use [`src/lib/ledger/`](src/lib/ledger/) after authentication; ownership and stale guards are enforced in the core.

**Middleware does not protect server actions** — each action must authenticate and authorize itself.

---

## Database & migrations

### Schema highlights

`user` table (Auth.js name `"user"`):

- `password_hash` — nullable (OAuth users later); Credentials users must have it
- `token_version` — integer, default 0

`assistant_context_note` (migration `0012_assistant_context_note`): standing notes for Ask Money, scoped by `user_id`. **Run `0012` before deploying** the build that reads this table. Ask Money reads it on every turn. A missing table is treated as no notes, the same way a missing `ai_connection` table is tolerated, so the panel still opens. Saving a note stays unavailable until the migration has run. The model only receives rows that pass `modelSafeText`. A note the user saves that would be filtered shows a warning and is still stored. A note the model proposes is a pending card; the row is inserted when the user applies. Every note add, edit and delete from the panel or an agent goes through the logged cores in [`src/lib/ledger/standing-notes.ts`](src/lib/ledger/standing-notes.ts), so it appears in Recent changes on `/connections` with Undo. The panel still trims and shortens a note to 500 characters where an agent gets a refusal. Undo refuses to bring a note back past the 40-note limit.

### `db:push` vs `db:migrate`

This project may have been created with **`bun run db:push`**, leaving tables in place but **`drizzle.__drizzle_migrations` empty**. Then **`bun run db:migrate` fails** trying to re-run `0000` (`CREATE TABLE` already exists).

**Fix for existing push-created DBs:**

```bash
bun run baseline-migrations   # marks 0000–0002 as applied
bun run db:migrate            # applies 0003+ only (e.g. password_hash, token_version)
```

**Fresh DB:** `bun run db:migrate` from scratch is fine.

**Quick dev sync (no journal):** `bun run db:push` — OK for local only; prefer migrate + baseline for prod.

Migration journal: [`drizzle/migrations/meta/_journal.json`](drizzle/migrations/meta/_journal.json).

### CLI scripts and `server-only`

**Never import** [`src/auth.ts`](src/auth.ts) or [`src/db/index.ts`](src/db/index.ts) from Bun CLI scripts — they pull `server-only` and crash.

| Script | Purpose |
|--------|---------|
| [`scripts/bootstrap-owner.ts`](scripts/bootstrap-owner.ts) | Set email/password on `SEED_USER_ID` |
| [`scripts/baseline-migrations.ts`](scripts/baseline-migrations.ts) | Fix push/migrate mismatch |
| [`scripts/bump-token-version.ts`](scripts/bump-token-version.ts) | Invalidate all JWTs for a user |
| [`scripts/lib/db.ts`](scripts/lib/db.ts) + [`src/lib/password.ts`](src/lib/password.ts) | Script-safe DB + hashing |

---

## Environment variables

Copy [`.env.example`](.env.example).

| Variable | Required | Purpose |
|----------|----------|---------|
| `DATABASE_URL` | Yes | Neon Postgres |
| `AUTH_SECRET` | Yes | JWT signing (`openssl rand -base64 32`) |
| `AUTH_URL` | Prod | Canonical URL |
| `BOOTSTRAP_EMAIL` | Once | Seed owner login email |
| `BOOTSTRAP_PASSWORD` | Once | Seed owner password (≥12 chars) |
| `UPSTASH_REDIS_REST_URL` | Prod recommended | Rate limits |
| `UPSTASH_REDIS_REST_TOKEN` | Prod recommended | Rate limits |
| `SKIP_AUTH_BOOTSTRAP_CHECK` | Optional | Skip prod instrumentation gate |
| `AI_ALLOWED_USER_IDS` | Optional | Comma-separated user ids allowed AI in the Ask Money panel (empty = off) |
| `AI_TOKEN_ENCRYPTION_KEY` | With AI | 32-byte base64 key sealing ChatGPT tokens; same value locally and in Vercel |
| `MONEY_AI_MODEL` | Optional | Model slug on the ChatGPT Codex backend (default `gpt-6-luna`) |

---

## Deploy / first-time setup order

1. `bun install`
2. Set env (see above)
3. If DB was push-created: `bun run baseline-migrations`
4. `bun run db:migrate` (or `db:push` on empty dev DB). Migrations `0012_assistant_context_note`, `0013_mcp_token_and_draft` and `0014_ledger_change` must be applied before deploying Ask Money and MCP writes.
5. `bun run bootstrap-owner` — **before** serving traffic in prod
6. `bun run build` / deploy only after step 4 has finished on that database
7. Log in at `/login` with `BOOTSTRAP_EMAIL` — confirm legacy data on dashboard
8. Optional: register a second user at `/register` — must see **empty** tenant

Production: [`src/instrumentation.ts`](src/instrumentation.ts) fails fast if seed row has no `password_hash` (unless `SKIP_AUTH_BOOTSTRAP_CHECK=1`).

---

## Security checklist (when adding features)

- [ ] New page: `requireCurrentUser()` + scope queries by `account.id` / `user.id`
- [ ] New server action: `defineAction(...)` with an input `Schema`; ownership checked on every id from the client (in the ledger core, or `owns.*`); expected failures returned, never thrown
- [ ] Never accept `accountId` / `userId` from FormData for authorization — resolve from session
- [ ] Import/upload: bind to `getOrCreateAccountForBank(sessionUser.id, "bob")` only
- [ ] Credentials `authorize`: fail closed if `!passwordHash`
- [ ] Do not reintroduce runtime seed-user inserts; resolve the user with `requireCurrentUser()` / `requireCurrentUserAction()`

---

## Supply-chain security (do not weaken)

On 2026-09-25 a config-injection worm force-pushed an obfuscated payload into every branch and Vercel built it (see [`docs/security/2026-09-25-polinrider-incident.md`](docs/security/2026-09-25-polinrider-incident.md)).

- [`scripts/security/preflight.mjs`](scripts/security/preflight.mjs) runs **before** `next dev` / `next build` (`package.json`, `vercel.json`) and in CI ([`.github/workflows/security-preflight.yml`](.github/workflows/security-preflight.yml)). Keep `dev`/`build` starting with `node scripts/security/preflight.mjs &&` — the guard itself fails if they don't.
- It blocks: payload markers / heavy obfuscation in code, hidden or overlong lines and process/eval APIs in `*.config.*`, fonts or images that are really JavaScript, `.vscode` tasks that run on folder open, `temp_auto_push.bat`, a `.gitignore` that stops ignoring `.env*` / statements / `.vscode`, and new install hooks.
- If it fails: **do not** open the folder in an editor with automatic tasks, and do not "fix" it by editing the guard. Compare against the last known-good commit.
- Never commit `.vscode/tasks.json` with `runOn: folderOpen`. Config files stay short and declarative.
- The guard file must not contain the literal campaign marker strings (public scanners search for them) — write patterns as regexes.

## Common commands

```bash
bun run dev
bun run security:check   # supply-chain preflight (also runs before dev/build)
bun run typecheck
bun run lint   # oxlint (rules-of-hooks errors; other hooks rules warn)
bun run check:actions
DATABASE_URL="$(cat ~/.money-scratch/ledger-test/dburl)" bun run test:actions-db   # server actions on the local Docker test DB; skipped on any other DB
bun run build
bun run db:generate    # after schema.ts changes
bun run db:migrate
bun run db:push
bun run baseline-migrations
bun run bootstrap-owner
bun run db:studio
```

---

## Ask Money assistant (floating panel, ⌘/Ctrl+J)

Mounted in [`AppShell`](src/components/AppShell.tsx) → [`src/components/assistant/`](src/components/assistant/). Server entry points: [`src/app/assistant/actions.ts`](src/app/assistant/actions.ts) (`assistantTurn`, `getAssistantBootstrap`, `loadAssistantTxns`, `prepareAssistantOp`, `prepareApplyToAll`) and [`src/app/assistant/tag-actions.ts`](src/app/assistant/tag-actions.ts). Agent: [`src/lib/assistant/agent.ts`](src/lib/assistant/agent.ts). Month tagging and standing notes: [`actor-ops.ts`](src/lib/assistant/actor-ops.ts) is the callable core. It takes a `MoneyActor` (`userId` + `accountId`) the caller has already authenticated. `loadTagMonth` selects the month, `draftTagChunk` builds the suggestion list (model guesses are an optional input; the function does not call a model), `applyTagDraft` / `undoTagDraft` write through `setCategoryForActor`, and `readStandingNotes` / `proposeStandingNote` read and propose notes. The Ask Money tool definitions and the React panel are wrappers. The remote MCP server uses the same authenticated actor pattern. There is no CLI in this app. [`tag-batch.ts`](src/lib/assistant/tag-batch.ts) holds the pure draft rules, [`tag-suggest.ts`](src/lib/assistant/tag-suggest.ts) is the one model call per chunk, [`tag-store.ts`](src/lib/assistant/tag-store.ts) is the account-scoped read, and [`TagReview.tsx`](src/components/assistant/TagReview.tsx) is the review modal.

**Ask Money agent contract — do not weaken (MCP write scope is separate):**
- **Read tools run; write tools only propose.** `search_transactions` / `get_open_balances` / `query` / `describe_table` / `show_transactions` execute against the session user's account. `propose_note|split|itemized_split|category|net_settle|context_note` return a draft rendered as a pending card; nothing is written until the user presses Apply, which calls the **existing** server actions (`setTransactionNote`, `createSplit`, `setTransactionCategory`, `saveNetEvent`, or `addContextNote`) with the user's edited values. `suggest_tags` only opens a review draft. Never give the model a tool that writes.
- **Tag a month.** "Tag June" (or the **Tag &lt;month&gt;** button, defaulting to the latest month that still has uncategorized rows) drafts categories for that month's uncategorized payments. The server selects the rows and hands out `T1…` refs. History and the user's own notes decide a row when they can; the model only suggests a category, a short reason, and high/medium/low/none for the rest, in chunks of 12 so a month stays inside the 12-step / 120-second turn limits. The draft never writes. High confidence is pre-selected only when it came from history (two or more earlier payments to that payee, one category) or from a note that names one category. A model-only guess is never pre-selected. Low confidence is labelled "needs your input". If the same payee was already tagged in two categories, the row lists both and does not pick. Rows that already have a category are skipped, including transfers that are already categorized. Uncategorized rows flagged as transfers stay in the draft and are marked as transfers. A generic payee label (`Payee`, `Self`, `Unknown`, `Opening Balance`) does not count as the same payee. Apply and Undo run in chunks of 50 with no database transaction per chunk. If the server saves a chunk but the browser never gets the reply, the UI shows those rows as 'Not saved' and Undo does not cover them. Undo state lives only in browser memory, so a page reload loses it. Each call runs `applyTagDraft`, which loops `setCategoryForActor` with `expectedCurrentCategoryId` (the same stale guard as `setTransactionCategory`). One stale row does not roll back the others. The review shows which rows saved and which did not. Undo covers the saved rows the browser still has and writes back the `isTransfer` flag recorded at apply. `TagDraftRow.kind` is `"suggest"` today and `"needs_answer"` is reserved for a later questions step. There is no saved-rule control. After apply, the panel may offer to set `counterparty.default_category_id` when that payee has none. If a default already exists, the offer names the old and new categories and the write waits for that confirmation. The Tag button reloads its default month after apply and undo. No new env var. `MONEY_TAG_SUGGEST_STUB=1` fills model-only rows in `next dev` and is ignored when `NODE_ENV` is production.
- **Preview everything.** Every change — including the card's category dropdown and "apply to all from this payee" — opens a pending card first. The panel never writes on a single click.
- **Refs, not ids.** The model sees transactions as `T1…`/`CURRENT` handed out by the server in that turn. `CURRENT` (the focus id from the browser) is re-checked against the account every turn. A ref from a search with several matches is refused until the user picks. A ref found only by `query` can be shown (`show_transactions`) but not proposed on in that turn — SQL isn't grounded in the user's words the way a search is; once shown it becomes `CURRENT` for the next message.
- **Query sandbox** ([`query-tables.ts`](src/lib/assistant/query-tables.ts), [`query-sandbox.ts`](src/lib/assistant/query-sandbox.ts)). `query` runs the model's SQL on a throwaway in-memory SQLite copy of the user's data, never on Neon. The copy holds only the columns in `QUERY_TABLES` (same model view as below, refs instead of ids), loaded by `loadQueryData` scoped to the account/user. It runs in a separate `node --permission` process with an empty environment (no secrets, no files, no child processes); SQLite's authorizer allows only reading those tables and `QUERY_FUNCTIONS` (no writes, PRAGMA, ATTACH, schema reads, recursion); `query_only`, size limits, one statement, 100-row cap; a slow query is stopped by killing the process (SQLite can't be interrupted from JS). Needs Node 24.10+ for the authorizer — without it the sandbox refuses to start. Money columns ending in `_paise` are turned into rupees by code before the model sees them. Keep the brief in the instructions short (every step resends it); details go in `describe_table`.
- **Ask, don't guess.** Split participants and the net-settle person must be names the user actually wrote in the chat ([`namedByUser`](src/lib/assistant/find-intent.ts)); otherwise the tool returns an error and the model asks.
- **What the model sees** ([`model-view.ts`](src/lib/assistant/model-view.ts)): date, amount, direction, a payee name (display name → purpose → bank payee name; never a UPI handle or any part of one, nothing with 5+ digits), the user's notes, category names, split status, known person names, open amounts owed between the user and a named person, and standing notes that pass `modelSafeText`. Auto display names copied from a UPI handle and handle-shaped payee tokens are never sent. A standing note or transaction note that contains `@` or 5+ digits is omitted entirely. Never raw bank descriptions, ref ids, account balances or DB ids. Amounts and dates on the tag review come from the database.
- **Exact money.** Amounts/dates the model passes are re-read by the server ([`groundIntent`](src/lib/assistant/find-intent.ts)): anything not in the user's own words is dropped (small models invent years). Card math is integer paise ([`card-math.ts`](src/lib/assistant/card-math.ts)); the split dialog, the cards and MCP `equal:true` all divide with [`equalShares`](src/lib/ledger/rules/equal-split.ts), and remainder paise go to the user. Itemised bills: the model copies each price, its count and who had it ([`groundBillItems`](src/lib/assistant/find-intent.ts) refuses any price the user didn't write, so the model can't total or divide); `itemizedShares` pools items with the same people and divides once, and the card lists the items and flags any gap between them and the payment rather than folding it into a share.
- **Stale/duplicate safety.** Apply passes guards: `createSplit({ expectNoExistingSplit })`, `setTransactionNote({ expectedCurrentNote })`, `setTransactionCategory({ expectedCurrentCategoryId })`; `saveNetEvent` refuses a second event on the same transaction and returns `{ netEventId }` for Undo; `deleteSplit({ expectNoSettlements })` for split Undo. `applySuggestedTags` uses the same category guard per row and returns applied, skipped, and failed counts. The panel blocks double-clicks per card and flags a reload mid-save instead of retrying.
- **Undo** reverses through existing actions (`deleteSplit` only when nothing was settled since, `deleteNetEvent`, previous note/category).
- **Data vs inference.** Trace lines ("Looked up in your Money data"), cards and "why it matched" reasons are Money data; the reply text carries an "✦ AI" or "Built-in" tag.

**Model access** is the owner's own ChatGPT plan via the Codex "Sign in with ChatGPT" OAuth flow — not an API key. Unofficial and undocumented; it can break at any time. Every failure degrades to the AI-free reader ([`rules-intent.ts`](src/lib/assistant/rules-intent.ts), find-only) with the reason from [`src/lib/ai/failure.ts`](src/lib/ai/failure.ts). Wire format mirrors codex-rs: `store: false`, output items replayed verbatim, `include: ["reasoning.encrypted_content"]` ([`responses.ts`](src/lib/ai/chatgpt/responses.ts)).

- **Never** run one user's requests on another user's ChatGPT connection. Access = listed in `AI_ALLOWED_USER_IDS` **and** has their own `ai_connection` row.
- **Tokens**: `ai_connection` stores AES-GCM–sealed tokens bound to `${userId}:chatgpt`. Refresh tokens are single-use — refresh only inside [`getChatgptAccess`](src/lib/ai/chatgpt/token-store.ts) (row lock). Never log tokens or send them to the browser.
- **Connect / disconnect**: `bun run connect-chatgpt [--email …] [--disconnect]` on your machine (needs a browser and port 1455). Don't copy `~/.codex/auth.json` — shared refresh tokens log each other out.

## Shared settlement policy

[`src/lib/ledger/rules/settlement-policy.ts`](src/lib/ledger/rules/settlement-policy.ts) owns browser-safe allocation, inflow explanation, append refusal, receipt and cash amount rules. `recordSettlement` and `recordCashSettlement` are Effect cores using `Actor`/`Db`. The app yields them directly; MCP uses `runCore`. `runRelationalChangeEffect` reuses the promise relational helper's single transaction for locking, snapshot rechecks, writes, logging and idempotency; failed or interrupted Effects roll back.

Bank settlement defaults to `replace` (app, explicit rows); MCP uses `append`, preserving existing rows and computing oldest-first under locks when requested. Optional `expected.allocations` compares the exact multiset of locked plain allocations and refuses stale saves. The action accepts optional `expectedAllocations`; the dialog does not send it yet. Both cores return integer-paise receipts in `value`: bank includes applied rows, unallocated money, open money on touched shares and leftover disposition; cash includes `appliedPaise`/`leftPaise`. Cash refuses zero, negative, fractional/unsafe paise, a closed share or an amount above outstanding, without capping or rounding. Undo's log format is unchanged.

## Domain / ingest (unchanged by auth)

- PDF parsing: [`src/domain/adapters/bob/parser.ts`](src/domain/adapters/bob/parser.ts), [`src/domain/pdf/`](src/domain/pdf/). Three Bank of Baroda layouts are detected from the text: the older bob World export (`bobWorld`), the emailed e-Statement (`eStatement`) and the statement downloaded inside the bob World app (`bobWorldApp`, dates like `04 Sep 2026`). The app layout refuses a file whose running balance does not follow row by row. Never commit a real statement; parser tests use made-up text.
- Ingest: [`src/domain/ingest/pipeline.ts`](src/domain/ingest/pipeline.ts) — receives `accountId` from trusted server action only
- Transfers: [`src/domain/transfers/detect.ts`](src/domain/transfers/detect.ts)

---

## Out of scope (v1 — do not assume implemented)

- Email verification
- OAuth (schema ready via DrizzleAdapter)
- Change-password UI (use `bump-token-version` + manual hash update for now)
- Multi-bank account picker UI (only implicit `"bob"` per user)
- DB session strategy

---

## Troubleshooting

| Symptom | Cause | Fix |
|---------|--------|-----|
| `db:migrate` exits 1, tables exist | Push-created DB, empty migration journal | `baseline-migrations` then `db:migrate` |
| `server-only` error in bootstrap script | Imported `src/auth` or `src/db/index` from CLI | Use `scripts/lib/db` + `src/lib/password` |
| Login works but empty dashboard for bootstrap user | Wrong user / new account | Confirm session `user.id === SEED_USER_ID`; re-run bootstrap |
| All imports visible to every user | Missing `account_id` filter on import list | Filter by current user's BoB account |
| Rate limit never triggers | Upstash env missing | Set `UPSTASH_*` or accept dev no-op |

---

## History (for context)

- App originally used a single seed user (`owner@local`) with no login — all server actions were effectively public.
- Auth added: JWT Credentials, open registration, in-place bootstrap on `SEED_USER_ID` to preserve finance FKs, ownership checks on 13 server actions, tenant-scoped pages.

When in doubt: **preserve `SEED_USER_ID` data**, **authenticate every server action**, **scope every query by the current user's account**.

## MCP server (`/api/mcp`)

POST, GET and DELETE authenticate by bearer token, independently of session cookies. Cross-host Origin headers are refused. The endpoint uses the Node runtime, stateless Streamable HTTP, a 256 KiB body limit and `Cache-Control: no-store`.

- **No held streams.** The server advertises `tools.listChanged: false`, so `subscriptions/listen` ends at once, and the route sets `maxDuration = 60`. Do not turn it on: idle agents then hold a function open around the clock. That preceded the Hobby shutdown on 2026-11-27.
- **Scopes and writes.** Scopes nest: `read` < `propose` < `write`. All scopes see read tools; `propose_tags` remains draft-only. Only `write` tokens see `update_transactions`, `set_payee_default`, `list_changes` and `undo_change`. Updates accept 1–100 refs and are all-or-nothing. Bad rows return structured errors; a stale row includes its `current_rev`. Every transaction view includes `rev`, `needs_review` and the full `payee_default` name used to confirm default changes. The opaque HMAC revision covers every editable field, including the full note. MCP edits and undo use the same ownership, row-lock and stale guards as app edits.
- **Relational writes (phase 4).** `write` also exposes `create_split` / `delete_split`, `record_settlement` / `clear_settlement`, `record_cash_settlement`, `write_off_share` / `undo_write_off`, `net_settle`, owed-expense add/update/delete, `rename_payee` and `add_standing_note`. Each requires an idempotency key, accepts a reason (≤200 characters), and returns a summary, change id and affected opaque refs. Decimal rupees are parsed to exact integer paise; more than two decimals are refused. Splits require a current transaction rev, exact trimmed/case-insensitive person names or explicit `create_person:true`, and refuse replacement/deletion with settlements; equal-split odd paise go to the owner. MCP split details, payment summaries and SQL `splits` rows include `split_rev` (`none` when unsplit); delete and confirmed replacement require it alongside transaction `rev`. It binds the split total, owner share and sorted participant ids/names/amounts, and is rechecked under locks; stale errors return `current_split_rev`. Bank allocations preserve earlier allocations and default to oldest bill date then split creation order, with a partial final share. Incoming credits cannot repay `owed_ref` payables; use net offsets. `record_settlement` accepts an optional `leftover` (`owed_back`, `kept` or `written_off`) that marks everything left on the credit, once; `allocations: []` marks it without allocating more. Cash uses the server date (no backdating). Net legs use the app's builder/invariant and combined per-target caps; owed edits refuse amounts below existing settlements and recheck sourced-inflow capacity under locks, excluding the expense being edited. The core rechecks the adapter's relational snapshot under locks. Rename guards the current display name; standing notes keep the 500-character/40-note rules without MCP redaction. Both support stale-guarded undo; notes return `nte_` refs. No migration or Ask Money behavior change.
- **People links and review (phase 5).** Run migration `0015_counterparty_person` before deploying this build. `link_person` (write scope) confirms or clears 1–50 payee/person links atomically with current-person guards, idempotency, logging and Undo. Exact person names are tenant-scoped; new people require `create_person:true`. `list_people` separates confirmed `linked_payees` from computed `suggested_payees` (settlement counts or similar stems/name tokens); suggestions never drive matching. Transaction/payee views expose confirmed `person`; balances, payment search and MCP SQL distinguish confirmed (`via: linked`) from learned (`via: seen`) evidence. `suggest_categories` returns deterministic default/history/note suggestions, sure flags, conflicts and largest-first unsure groups; use `update_transactions` for sure rows and ask about the rest. `review_period` returns counts/refs for uncategorized rows, open bill shares, unexplained known-person inflows and unexplained repeated amounts. Ask Money is unchanged.
- **Cores and undo.** MCP tools only call actor-scoped ledger cores for finance writes. App transaction-field actions, payee defaults, splits, settlements, net events and owed expenses call the same cores. Relational cores log row snapshots (including original ids and dependent rows), serialize actor writes and lock rows in stable order; undo restores cascaded rows and residual acknowledgements and refuses changed dependencies. They check ownership, lock rows, check guards, write and log before/after values in one transaction. Recent changes on `/connections` shows app and agent changes with confirmed Undo, 20 at a time with **Show older changes**. `listChanges` returns `nextCursor` (null on the last page) for both the page and `list_changes`. Undo refuses the entire change if any target differs from its recorded after-values. Undo of an undo restores its before-values.
- **Idempotency.** Every MCP write requires an 8–80 character `idempotency_key` (letters, digits, `_`, `-`). The same user, key and canonical request hash replays the saved result; a different request returns `idempotency_conflict`. The result and finance writes commit together. No-op agent requests store an empty receipt for replay and return `change_id: null`; no-op app edits do not log. Failed requests do not reserve keys.
- **Tokens.** Plaintext is `mny_` plus 43 base64url characters from 32 random bytes, returned once. Store only SHA-256 of the full token and an eight-character display hint. Names are 1–40 trimmed characters; each user can hold ten unrevoked tokens. `read` exposes read tools; `propose` also exposes `propose_tags`; `write` also exposes direct writes and change history. Revocation and a changed `user.token_version` invalidate tokens. Limit each token to 60 requests per minute: Upstash sliding window when configured, otherwise a best-effort fixed window per process. `last_used_at` updates at most once per minute.
- **Authentication seam.** [`authenticateMcpRequest`](src/lib/mcp/auth.ts) alone turns an HTTP request into an actor, scope, token id and label. OAuth in v2 plugs in here; tools receive an authenticated actor and never inspect bearer headers.
- **Model view.** MCP returns the account's own data without redaction: full payee display name (else parsed purpose, counterparty key, bank label), UPI handle, raw bank description, parsed purpose, note, category and payee default, plus exact rupee strings, dates, refs/revs and flags. It never returns database ids. The bank truncates the owner's UPI remarks to 1–4 letters; do not infer meaning from `purpose`. Payee filtering is a case-insensitive substring over payee, handle and raw description, including digits. Categories, standing notes and change-history text are unfiltered. **Ask Money keeps its existing redaction and model view unchanged.**
- **Repayments aren't spend.** A debit that is a net settlement's `outflow_transaction_id` counts as zero in `netSelfExpr`, `yourShareDebitExpr` and `personalDebitGrossExpr` (`src/domain/spend/net.ts`), because the owed expense it repays was already counted when incurred. Raw bank totals still include it, and deleting or undoing the net event makes it count again.
- **Read periods and overview.** Call `get_overview` first for oldest-first monthly and all-time totals, open split shares and people balances. `list_transactions` and `get_period_summary` accept a full calendar `month` OR inclusive `from`/`to` (either bound may be omitted); no range means all time. Never combine month with date bounds. Uncategorized means bank rows with `category_id` null, including credits and transfers and excluding owed expenses, matching the app's attention filter and spend triage. `open_shares` subtracts all settlements (including writeoffs), regardless of their date, from participants' expected amounts, clamped at zero per share. Owed expenses are user-scoped and separate from split shares.
- **Whole-model reads.** Every scope can call `get_transactions` (splits, shares, settlements, net event and sourced owed expenses), `list_people`, `get_open_balances`, `list_payees` and ranked `find_payments`. People names group case-insensitively after trim. `seen_handles` / `seen_person` are learned from distinct settlement inflows, not confirmed links. Open balances include all settlement methods; unlinked credits have no settlement, net event, sourced owed expense or fully acknowledged kept/written-off residual. Partial residual acknowledgements retain the existing full-credit amount; partial allocations remain excluded. `find_payments` requires amount, text or person; one clear candidate can be used and named, several close ones require asking the owner.
- **MCP SQL.** `query` / `describe_table` use MCP-only unredacted tables in [`src/lib/mcp/query-tables.ts`](src/lib/mcp/query-tables.ts): transactions, payees, people, splits, shares, settlements, net_events, owed, categories and standing_notes. Only the locked-down engine is shared with Ask Money; its tables, redaction and agent remain unchanged. SQL money is integer `_paise`; result money columns become exact rupee strings. Query refs work in the other tools.
- **Refs.** [`refs.ts`](src/lib/mcp/refs.ts) derives an HMAC key from `AUTH_SECRET`. Missing secret fails closed. Transaction refs bind the user and transaction without revealing ids. Additional deterministic refs `shr_` (split participant), `owe_` (owed expense) and `stl_` (settlement) use the same key with domain-separated input binding user, account and entity; splits use their transaction ref. Resolve refs only by recomputing over actor-scoped rows, never by decoding them. Rotating `AUTH_SECRET` changes refs and revisions; drafts and change logs store internal ids and survive rotation.
- **Drafts and migration.** Migration `0013_mcp_token_and_draft` creates only `mcp_token` and `mcp_tag_draft` plus indexes, checks and foreign keys. Run it before deploying. Missing tables read as no tokens or no drafts; creation/proposal returns a migration message. Stored JSON is decoded row by row with Effect Schema. A user can have twenty pending drafts. Resolving a draft changes its status only; proposed tag drafts still require Apply in the app. Migration `0014_ledger_change` adds the write scope and change log. MCP writes refuse until it is applied; app transaction-field edits still work without logging before that migration.

# Learning more about Effect

This repository uses the Effect Typescript library.

It is on Effect 4 (`effect@4.1.1`, pinned exactly in package.json, bun.lock and pnpm-lock.yaml): ingest uses `Result` instead of `Either` and `Effect.result` instead of `Effect.either`.

Before writing any Effect code, first read `node_modules/effect/AGENTS.md`
**completely**, and follow the links in the file when required.

If you need to learn more about particular Effect apis and concepts that the
guide doesn't cover, search through the source code in `node_modules/effect/src`.

House rules on top of that guide:

- Errors are `Schema.TaggedError` (see [`src/lib/action/errors.ts`](src/lib/action/errors.ts), [`src/lib/ledger/context.ts`](src/lib/ledger/context.ts)); services are `Context.Service` with an id like `"money/lib/action/Db"`.
- Reusable effect-returning functions use `Effect.fn("name")` / `Effect.fnUntraced`, not a plain function wrapping `Effect.gen`.
- Untrusted input is decoded with `Schema` (`defineAction`'s `input`), never hand-parsed.
- Effect runs on the server. Client components use [`result.ts`](src/lib/action/result.ts) / [`use-action.ts`](src/lib/action/use-action.ts) (no Effect import). Planned exception: forms may import an action's input `Schema` (via `Schema.toStandardSchemaV1`); check route sizes in `next build` when adding one.
- Skills: [`.claude/skills/effect-ts`](.claude/skills/effect-ts/SKILL.md) and [`.claude/skills/effect-v3-to-v4`](.claude/skills/effect-v3-to-v4/SKILL.md), vendored from `Effect-TS/skills` (see `.claude/skills/EFFECT-SKILLS-SOURCE.md`).
- Upgrading Effect: bump the exact pinned version, update both lockfiles (Vercel installs with pnpm, frozen lockfile), re-read `node_modules/effect/AGENTS.md`, then `bun run typecheck && bun test && bun run build`.

<!-- BEGIN:nextjs-agent-rules -->

# This is NOT the Next.js you know

This version has breaking changes — APIs, conventions, and file structure may all differ from your training data. Read the relevant guide in `node_modules/next/dist/docs/` (resolved from this file's directory; in monorepos the `next` package may not be visible from the repo root) before writing any code. Heed deprecation notices.

This block is written and re-added by `next dev` — verify at `node_modules/next/dist/server/lib/generate-agent-files.js`. Removing it from a diff only re-creates the uncommitted change; committing it with your work keeps the tree clean.

<!-- END:nextjs-agent-rules -->

## Shared people balances

Pure money and grouping rules live in `src/lib/ledger/rules/balances.ts`: every settlement method reduces outstanding, clamped per target. Unsafe integer inputs/aggregates return null. Group by person id when present, otherwise trimmed lowercase name; distinct ids never merge by spelling. Saved person names win; historical-only groups use the latest date/order spelling (lexical spelling breaks ties). `src/lib/ledger/read/balances.ts` loads actor-scoped balances and confirmed payee links. `src/lib/ledger/services.ts` owns the shared Db tag, query/transaction helpers and Actor; action/services re-exports the same Db identity and retains CurrentUser. Promise adapters use `src/lib/ledger/run.ts` (`runLedger`); action effects can provide Actor and yield the read directly.

## Capability register

`src/lib/ledger/capabilities.ts` records financial capabilities, their cores, app actions, MCP tools, guards and refresh areas. A class B/C/D change (capability, business logic or door change) updates the register in the same PR. New cores must use Effect; `LEGACY_PROMISE_CORES` freezes today's promise implementations.

`refreshPaths(id)` unions `AREA_PATHS` for the capability. Both doors use it; preserve every existing refreshed page when changing areas. Handler imports support the shared refresh values; business handlers stay unchanged.

Run `node scripts/check-capabilities.mjs` (Node 24+) or `bun --no-env-file run check:capabilities`, and `bun test --no-env-file src/lib/ledger/capabilities.test.ts`. CI installs nothing.

### Net settlement rules (move 2b)

`net.save` is an Effect core on `runRelationalChangeEffect`; app and MCP share its locked guards and undo snapshots. Receivable and payable legs support cash. Cash cannot link any bank row and uses today's **Asia/Kolkata** date: omission means today; a different supplied date is refused, never overwritten. Inflows must be credits, outflows debits; split-bill outflows and already allocated/explained inflows are refused. Editing excludes the event's own rows. Per-target combined caps and optional app `expectedOutstandingPaise` guards are checked under locks; conflicting duplicate previews are refused.

The result preserves `netEventId` and adds `receipt`: event id/date, legs with kind, target, method, exact integer amount/remaining paise, and bank inflow/outflow paise. MCP renders target refs and exact rupee strings, retaining `change_id` and `refs`. **Breaking MCP schema:** every `net_settle` receivable/payable now requires `expected_outstanding`, copied from `get_open_balances.left`. Optional per-line `method` supports cash; when using explicit methods, supply one on every line. Optional `date` follows the cash rule above.

Browser-safe planners live in `src/lib/ledger/rules/net-settlement-plan.ts`. Leg builders return `{ ok: true, legs }` or `{ ok: false, code, message }`; they never throw. `personBalanceKey` owns grouping. `savedBillAmounts` and `equalOffsetAmounts` take a UI formatter; no display formatter lives in the rules. `read/settlement-payments.ts` uses Actor/Db and independently scopes account ownership, counterparties and people. It shares `inflowExplanation` with MCP; MCP retains its existing partially acknowledged unlinked-credit behavior.
