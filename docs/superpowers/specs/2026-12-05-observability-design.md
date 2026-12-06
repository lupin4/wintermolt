# Observability (OpenClaw parity step 3): design

2026-12-05 · status: draft for approval

## Intent

`docs/OPENCLAW_PARITY.md` step 3. Wintermolt should tell its user what a run
actually costs and how full the model's context is, from the numbers the
providers report, and let them set how hard the model thinks. Today no backend
reads usage at all (`api/sse.zig` mentions it only in a comment) and `/stats`
shows a characters/3 estimate.

Usage is kept as one SQLite row per model call, the way OpenClaw has recorded
it since 2026-12-04 (openclaw #211546, #213468), so totals survive a restart and
the 30-minute idle restart of a pooled chat session.

## Goals

1. Every backend that can report token usage returns it on `protocol.Response`.
2. Each model call writes one row to a `usage` table in the existing database.
3. Four commands: `/status`, `/usage`, `/context`, `/think`.
4. `/think` reaches every backend that takes a thinking setting, and Claude's
   thinking blocks are kept in the history so tool loops stay valid.
5. A 400 that is not a full context stops being treated as one (§1b), since
   the new fields can draw one.
6. `OPENCLAW_PARITY.md` rows updated to what ships.

## Non-goals

The other rows the parity matrix tags as step 3 stay for later: `/compact` that
summarizes, model aliases, failover and auth-profile rotation, `/fork`, `/name`,
`/btw`, `/loop`, `/goal`. Also out: `/reasoning` and `/verbose`, showing
reasoning text, a `/context` card in the web page (the page gets the same text,
since it runs the terminal's commands), and prices for non-Anthropic APIs.

## Anti-goals

- An estimate shown as if it were a reported number. Anything estimated carries
  a `~`.
- A tool loop that breaks because a thinking block was dropped or edited.
- A new dependency.

## Constraints

- Zig 0.16 (README). Work lands on `main` (feature branch merged back, per the
  fleet branch model).
- Wintermolt hand-rolls each API over curl; there is no SDK.
- `storage.zig` creates its schema with `CREATE TABLE IF NOT EXISTS` in
  `runMigrations`; a new table goes in the same string.
- Storage is optional (`AgentLoop.storage` may be null): commands must still
  answer for the current session without it.

## Approaches considered

- **A. In memory, per session.** Smallest. Totals reset on restart and on every
  idle restart of a chat session, so `/usage` cannot answer "how much this
  week".
- **B. One SQLite row per model call (chosen).** A's commands plus totals by day,
  week and model that survive restarts. One table, one insert per call.

A third, usage only where a provider reports it with no local counting, was
dropped: the kernel backend already has exact counts for free.

## Design

### 1. `protocol.Usage`

```zig
pub const Usage = struct {
    input: u64 = 0,        // tokens billed as input, cache reads/writes excluded
    output: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    reported: bool = false, // false: the backend gave no numbers
};
```

`Response` gains `usage: Usage = .{}`. Where each backend gets it:

| Backend | Source |
|---|---|
| Claude (`client.zig` / `sse.zig`) | `message_start` → `message.usage.input_tokens`, `cache_creation_input_tokens`, `cache_read_input_tokens`; `message_delta` → `usage.output_tokens` (cumulative, take the last). |
| OpenAI-compatible (`deepseek.zig` + `openai_sse.zig`, also the OpenAI fallback) | Add `"stream_options":{"include_usage":true}` to the request. The last chunk carries `usage.prompt_tokens`, `completion_tokens`, and when present `prompt_tokens_details.cached_tokens` (OpenAI) or `prompt_cache_hit_tokens` (DeepSeek) as `cache_read`. |
| Ollama (`ollama.zig` / `ndjson.zig`) | The `done:true` line: `prompt_eval_count` → input, `eval_count` → output. |
| kernel (`kernel.zig`) | `n_prompt` → input, `generated` → output. |
| forAI (`forai.zig`) | A stub that returns `ForAIEngineUnavailable`: nothing to do. |

A backend that reports nothing leaves `reported = false`.

`stream_options` is sent to every OpenAI-compatible endpoint. If one answers
400 with a body naming `stream_options`, the client resends once without it and
stops sending it for the rest of the process, so an older server keeps working.

### 1b. Telling a full context from other 400s

Today `client.zig` and `deepseek.zig` turn every 400 or 413 into
`ContextOverflow`. The loop then compacts the history and resends the same
request. A request refused for a field it carries (such as `reasoning_effort` on a
model that does not reason) is compacted and retried pointlessly, and fallback
never runs. This work adds request fields, so it fixes that first:

- `ContextOverflow` only for 413, or a 400 whose body says the prompt is too
  long: Claude's `prompt is too long`, OpenAI's `context_length_exceeded`, or
  DeepSeek's `maximum context length`.
- Any other 400 is `HttpError`, which prints the body and enters the fallback
  chain like other failures.

### 2. The `usage` table

Added to `runMigrations`:

```sql
CREATE TABLE IF NOT EXISTS usage (
  id              INTEGER PRIMARY KEY AUTOINCREMENT,
  created_at      INTEGER NOT NULL,   -- unix seconds
  conversation_id TEXT,               -- null when there is none
  session_key     TEXT NOT NULL,      -- chat session key, or 'repl' / 'web' / 'gateway'
  backend         TEXT NOT NULL,      -- the backend that answered
  model           TEXT NOT NULL,      -- the model that answered
  input_tokens    INTEGER NOT NULL,
  output_tokens   INTEGER NOT NULL,
  cache_read      INTEGER NOT NULL,
  cache_write     INTEGER NOT NULL,
  reported        INTEGER NOT NULL,   -- 0: estimated
  cost_micros     INTEGER             -- millionths of a dollar; null when unpriced
);
CREATE INDEX IF NOT EXISTS idx_usage_time ON usage(created_at);
```

One row per model call, so a turn with three tool rounds writes three rows.
The row names the backend and model that actually answered: when the fallback
chain in `loop.zig` moves from Claude to Ollama, the row says Ollama (OpenClaw
fixed exactly this on 2026-12-06, #213286). When `reported` is false the token
columns hold the characters/3 estimate the history already keeps.

**"Session" means the current conversation:** its `conversation_id`, which `/new`
replaces. A REPL run's session is that run's conversation. A chat session is the
pooled agent's current conversation.

`Storage` gets `saveUsage(row)` and `sumUsage(since: i64, filter)` returning
totals grouped by model, where `filter` is a `conversation_id` (for `session`),
a `session_key` (one chat sender's `today` / `week` / `all`), or nothing
(everything, in the terminal). `AgentLoop` also keeps an in-memory total for the
current conversation, reset by `/new`, so `session` answers when storage is off.

**Subagents count toward their parent.** `spawnSubagent` (`main.zig`) passes the
parent's `conversation_id`, `session_key` and `/think` level to the agent it
builds, so the subagent's rows land in the parent's session.

### 3. Prices

`src/api/prices.zig`: a static table keyed by model-id prefix, with input,
output, cache-read and cache-write dollars per million tokens. Anthropic
first-party list prices only; the cache columns are listed per model, not
derived, because the ratios differ between models. Local backends (Ollama,
kernel) cost 0 and show as "local". Any other model has no price: its rows get
`cost_micros = null` and the commands show tokens with no dollar figure.

### 4. Commands

All four run in the terminal, the full-screen view and the web page (which run
`main.zig`'s dispatch). In chat, `queue.zig` already routes `/status`; `/usage`,
`/context` and `/think` are added there, answering for the sender's session.

**Chat threads.** Chat commands are answered on the reader thread, and only the
main thread touches the agents. The new commands keep that rule:

- After each model call, the main thread publishes a small snapshot per
  session, guarded by a mutex: backend, model, think level, the in-memory
  totals, and the last call's input tokens and context window. `/status` and
  `/context` read the snapshot, so they answer at once, even while a reply is
  running.
- `/usage` reads SQLite through its own read-only connection on the reader
  thread. The database runs in WAL mode, which allows a concurrent reader.
- `/think` changes the agent, so it waits in the queue like `/new`. It replies
  once the level is applied.

- **`/status`** — backend, model, think level, this session's tokens and cost,
  context fill (`/context`'s one-line form), conversation id. In chat it keeps
  today's two facts (working or not, messages waiting) and adds those lines.
  `/stats` becomes an alias, so nobody's habit breaks.
- **`/usage [session|today|week|all]`** — default `today`. One line per model:
  calls, input, output, cache read/write, cost. A total line. Estimated numbers
  carry `~`.
- **`/context`** — the last call's reported input tokens (input + cache read +
  cache write) against the model's context window, as a count and a percent,
  then that total split across system prompt, tool definitions and history in
  proportion to their sizes in characters (the split is an estimate and says
  so). Window: Claude from `prices.zig`'s table (it carries the window too),
  Ollama `ollama_num_ctx`, kernel `ctx_size`, otherwise "unknown" and no percent.
  Before any call in the session, it says no call has been made yet.
- **`/think [off|low|medium|high|xhigh|max]`** — sets the level for this
  session; with no argument it shows the level and what this backend does with
  it. Not remembered across restarts. Default: unset (the backend's own
  default).

### 5. What `/think` sends

| Backend | Set to a level | `off` | Unset |
|---|---|---|---|
| Claude 4.6 and later | `"thinking":{"type":"adaptive"}`, `"output_config":{"effort":<level>}` | Omit both. On models where thinking cannot be turned off it keeps running; `/think` says so and suggests `low`. | Omit both. |
| Claude with the budget form (`claude-3-7-*`, `claude-sonnet-4-*`, `claude-opus-4-2025*`, `claude-opus-4-1*`, and the `-4-5` models) | `"thinking":{"type":"enabled","budget_tokens":N}` with low 2048, medium 8192, high/xhigh/max 16000. No `effort`. | Omit. | Omit. |
| Other `claude-3*` | — `/think` says this model does not think. | | |
| OpenAI-compatible | `"reasoning_effort"`: low/medium/high (xhigh and max send high) | Omit. | Omit. |
| Ollama | `"think":true` (overrides `WINTERMOLT_OLLAMA_THINK`) | `"think":false` | the env var, as today |
| kernel, forAI | — `/think` says this backend takes no thinking setting. | | |

With a level set, the Claude request's `max_tokens` rises from 8192 to 64000 for
4.6 and later (all of them allow 128K output, and the request streams). For the
budget form it is `budget_tokens + 8192`, at most 24192, which fits Opus 4/4.1's
32K output limit. A provider that rejects a field fails as an ordinary
`HttpError` (§1b), not as a full context.

### 6. Claude thinking blocks

`ContentBlock` gains:

```zig
thinking: struct { thinking: []const u8, signature: []const u8 },
redacted_thinking: []const u8, // the block's opaque data
```

- `sse.zig`: `content_block_start` with type `thinking` or `redacted_thinking`
  opens one; `thinking_delta` and `signature_delta` append to it.
- `protocol.serializeMessage` writes them back exactly as received, in their
  original position. Claude requires this in a tool loop, and current models
  check that past thinking was not edited.
- They live in the in-memory history only. `saveMessage` leaves them out of
  `content_json`. Resume (`storage.textTurns`) rebuilds text only anyway, and
  history search runs LIKE over `content_json`, which would otherwise match the
  model's reasoning.
- The OpenAI-compatible and Ollama serializers skip them (they are Claude's).
- Thinking text is not printed (non-goal).

**Trimmed history.** Current Claude models check that the history before each
thinking block is unchanged since the block was written. Wintermolt changes it
in three places, all by dropping the oldest messages: `History.maybeCompact`
(automatic, past about half the budget), `emergencyCompact`, and `/compact`.
Every Claude request that sends `"thinking":{"type":"adaptive"}` therefore also
sends `"block_binding":{"prefix_mismatch_behavior":"drop_block"}` inside
`thinking`, with the header `anthropic-beta: thinking-binding-controls-2026-08-01`.
A trimmed history then loses the invalidated thinking blocks instead of
getting a 400. Without the setting, the request can fail.

The setting is accepted only with `adaptive`, never with `enabled`; the
budget-form models do not run the check. A 4.6-or-later request whose history
holds a thinking block sends `adaptive` with the setting even when `/think` is
unset. Only models that think by default produce blocks with `/think` unset,
and for them `adaptive` is what omitting the field already does.

Making the history append-only, so no block is ever invalidated, is the
summarizing-`/compact` work and stays for later.

### 7. Parity doc

Update `OPENCLAW_PARITY.md`: `/status`, `/usage`, `/context` → Have;
"Usage and cost per response" → Part (non-Anthropic APIs unpriced); `/think` →
Part (no `/reasoning`, `/verbose`). Date the step-3 rows.

## Tests

Zig unit tests in the files they cover, in the existing style:

- `sse.zig`: a stream with `message_start` usage, cache fields, a cumulative
  `message_delta`; a stream with a thinking block, deltas and signature, and a
  redacted block.
- `openai_sse.zig`: a final usage chunk (OpenAI and DeepSeek cache fields);
  a stream without one leaves `reported = false`.
- `ndjson.zig` / `ollama.zig`: the `done` line's counts.
- `protocol.zig`: thinking blocks serialize back byte-for-byte; the `/think`
  request fields per backend and model family, including `block_binding` and
  its header whenever `adaptive` is sent, and never with `enabled`.
- `client.zig` / `deepseek.zig`: 400 bodies sort into `ContextOverflow` or
  `HttpError` as §1b says; a `stream_options` 400 resends once without it.
- `storage.zig`: insert and `sumUsage` by period and session.
- `prices.zig`: cost of a known call; unknown model → null.
- `queue.zig`: the new chat commands parse.

## Left to the builder

- Exact output layout of the four commands, within the content above.
- Where the in-memory session total lives on `AgentLoop`.
- How `session_key` reaches the loop for the REPL, web and gateway paths.
- Whether `prices.zig` matches by prefix or by exact id with a few aliases.
