# Observability (OpenClaw parity step 3) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Wintermolt reports what each model call costs and how full the context is (`/status`, `/usage`, `/context`), lets the user set thinking (`/think`), and stops paying full price for repeated Claude prompt prefixes.

**Architecture:** Each backend client fills a new `protocol.Usage` on its `Response`, and names itself and its model. `AgentLoop.sendToBackend` is the single place every model call passes through: it writes one SQLite row per call, adds to an in-memory session total and publishes a snapshot for chat. The four commands format from `agent/usage.zig`, shared by the terminal and chat. Claude requests gain thinking blocks, the `/think` fields, and three prompt-cache breakpoints over a tool list that holds still for the whole conversation.

**Tech Stack:** Zig 0.16 (`C:/_zig/current`), libcurl and system SQLite through hand-written externs. No SDK, no new dependency.

**Spec:** `docs/superpowers/specs/2026-12-05-observability-design.md` (approved; §8 added 2026-12-06, commit `55b549f`).

## Global Constraints

- Zig 0.16. No new dependency (anti-goal).
- Work on a branch `observability` cut from `main`; merge back to `main` at the end. Commit as `8500545+lupin4@users.noreply.github.com` (already this repo's `user.email`).
- An estimated number is printed with a leading `~`. A reported number never is (anti-goal).
- A tool loop must never break because a thinking block was dropped or edited (anti-goal).
- `AgentLoop.storage` may be null: every command still answers for the current session.
- Chat: only the main thread touches agents. The reader thread reads only the snapshot board and its own read-only SQLite connection.
- Thinking blocks stay in memory: never in `content_json`, never sent to a non-Claude backend, never printed.
- Prices are millidollars per million tokens, `u32`. Costs are `u64` micro-dollars. No floats in money.
- Run every test with `zig build test` from `C:\_git\wintermolt`. It also runs `src/chat_tests.zig`, which links SQLite and is where storage tests run. A file whose tests are new to the unit root gets a `_ = @import(...)` line in `src/main.zig`'s `test { }` block (line ~2141).

## Review Focus

1. **A Claude error body that ends in a newline.** The SSE parser clears its line buffer on every newline, so today the body can vanish before anyone reads it. "prompt is too long" must still classify as `ContextOverflow` (test in Task 1).
2. **A fallback answer.** When Claude fails and Ollama answers, the row and `/status` name Ollama and its model at cost 0, not the configured Claude model (test in Task 7).
3. **A thinking model's tool loop across an automatic trim.** Every adaptive request carries `block_binding` and the beta header, including one sent with `/think` unset because history holds a thinking block (test in Task 10).
4. **`/usage` with history off.** It answers `session` from memory and says the other periods need history. It never errors and never prints zeros as if they were real (test in Task 11).
5. **Dated and aliased model ids.** `claude-sonnet-4-20250514` prices as Sonnet 4 and `claude-sonnet-4-6` as Sonnet 4.6. Haiku 5.5 switches tier above 100,000 prompt tokens (test in Task 6).

---

### Task 1: Tell a full context from other 400s

**Files:**
- Modify: `src/api/protocol.zig` (new fn + tests)
- Modify: `src/api/sse.zig` (keep the raw body head, as `openai_sse.zig` does)
- Modify: `src/api/client.zig:188-204`, `src/api/deepseek.zig:172-181`

**Interfaces:**
- Produces: `pub fn isContextOverflow(http_code: c_long, body: []const u8) bool` in `protocol.zig`.
- Produces: `StreamParser.raw_head: ArrayList(u8)` (first 4096 bytes as received, cleared by `reset`) and `pub fn httpErrorText(self: *const StreamParser) []const u8` in `sse.zig`. Both mirror `OpenAiStreamParser.raw_head`/`httpErrorText`.

- [ ] **Step 0: Branch.** `git switch -c observability main`

- [ ] **Step 1: Write the failing tests** in `protocol.zig`:

```zig
test "isContextOverflow: 413, or a 400 that says the prompt is too long" {
    try std.testing.expect(isContextOverflow(413, ""));
    try std.testing.expect(isContextOverflow(400, "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"prompt is too long: 210000 tokens > 200000 maximum\"}}"));
    try std.testing.expect(isContextOverflow(400, "{\"error\":{\"code\":\"context_length_exceeded\"}}"));
    try std.testing.expect(isContextOverflow(400, "This model's maximum context length is 65536 tokens"));
    try std.testing.expect(!isContextOverflow(400, "{\"error\":{\"message\":\"Unrecognized request argument supplied: reasoning_effort\"}}"));
    try std.testing.expect(!isContextOverflow(400, ""));
    try std.testing.expect(!isContextOverflow(500, "prompt is too long"));
}
```

And in `sse.zig`:

```zig
test "http error body: kept even when it ends in a newline" {
    var parser = StreamParser.init(std.testing.allocator, null);
    defer parser.deinit();
    try parser.feed("{\"type\":\"error\",\"error\":{\"message\":\"prompt is too long: 1 tokens > 0 maximum\"}}\n");
    try std.testing.expect(std.mem.indexOf(u8, parser.httpErrorText(), "prompt is too long") != null);
}
```

- [ ] **Step 2: Run** `zig build test`. Expected: compile error, `isContextOverflow` / `httpErrorText` not found.

- [ ] **Step 3: Implement.** In `isContextOverflow`, 413 is always true. A 400 is true only when the body contains `prompt is too long`, `context_length_exceeded` or `maximum context length`. In `client.zig`, print and classify with `parser.httpErrorText()` in place of `getAccumulatedText()`. Then the order is: `isContextOverflow` → `ContextOverflow`, 429 → `RateLimited`, anything else → `HttpError`. `deepseek.zig` does the same with its `httpErrorText()`.

- [ ] **Step 4: Run** `zig build test`. Expected: exit 0.

- [ ] **Step 5: Commit** `fix(api): only a prompt-too-long 400 is a full context; other 400s fall back`

---

### Task 2: `protocol.Usage`, who answered, and Claude's usage events

**Files:**
- Modify: `src/api/protocol.zig` (`Usage`, `Response` fields)
- Modify: `src/api/sse.zig` (`findJsonUint`, `message_start` / `message_delta` usage)
- Modify: `src/api/client.zig` (stamp backend/model)

**Interfaces:**
- Produces in `protocol.zig`: `pub const Usage = struct { input: u64 = 0, output: u64 = 0, cache_read: u64 = 0, cache_write: u64 = 0, reported: bool = false };`. `input` excludes cache reads and writes. `Response` gains `usage: Usage = .{}`, `backend: []const u8 = ""` and `model: []const u8 = ""` (borrowed, never freed).
- Produces in `sse.zig`: `pub fn findJsonUint(json: []const u8, key: []const u8) ?u64`. It reads the integer after `"key":`, and returns null for `null` or a missing key. It is shared by every parser below.
- Every client's successful `sendMessage` sets `resp.backend` to a literal and `resp.model = self.model`. Claude's literal is `"claude"`.

- [ ] **Step 1: Write the failing test** in `sse.zig`:

```zig
test "usage: message_start input and cache fields, message_delta's last output count" {
    var parser = StreamParser.init(std.testing.allocator, null);
    defer parser.deinit();
    try parser.feed("event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":25,\"cache_creation_input_tokens\":100,\"cache_read_input_tokens\":4000,\"output_tokens\":1}}}\n\n" ++
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":7}}\n\n" ++
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{},\"usage\":{\"output_tokens\":15}}\n\n");
    var resp = try parser.toResponse();
    defer resp.deinit();
    try std.testing.expectEqual(protocol.Usage{ .input = 25, .output = 15, .cache_read = 4000, .cache_write = 100, .reported = true }, resp.usage);
}

test "usage: a stream without usage events leaves reported false" {
    var parser = StreamParser.init(std.testing.allocator, null);
    defer parser.deinit();
    try parser.feed("event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n");
    var resp = try parser.toResponse();
    defer resp.deinit();
    try std.testing.expect(!resp.usage.reported);
}
```

- [ ] **Step 2: Run** `zig build test`. Expected: compile error, no `usage` field on `Response`.
- [ ] **Step 3: Implement.** `message_start` sets `input`, `cache_write` and `cache_read`, and sets `reported`. `message_delta` overwrites `output` whenever it carries one. `reset` zeroes the usage. The `toResponse` that `test "usage..."` reads must not change the content it returns today. (`"input_tokens":` does not match inside `"cache_creation_input_tokens":`, because the needle starts with a quote.)
- [ ] **Step 4: Run** `zig build test`. Expected: exit 0.
- [ ] **Step 5: Commit** `feat(api): Claude usage and cache counts on Response`

---

### Task 3: Prompt-cache breakpoints on Claude requests (spec §8)

**Files:**
- Modify: `src/api/protocol.zig:136-189` (`serializeRequest`, `serializeMessage`)

**Interfaces:**
- `serializeRequest` keeps its signature. `serializeMessage(w, msg, cache_tail: bool)` is private. Port of Wintermute `3cd67a2` (`C:\_git\_wt-wm-main\src\api\protocol.zig`), plus Wintermute's system-prompt and last-tool markers.

- [ ] **Step 1: Write the failing tests** in `protocol.zig`. Copy Wintermute's two `prompt caching:` tests (they pass `&.{}` for tools and `""` for system, so they hold as written), and add:

```zig
test "prompt caching: a long system prompt and the last tool each carry a breakpoint" {
    const alloc = std.testing.allocator;
    var msg = try Message.initUser(alloc, "hi");
    defer msg.deinit(alloc);
    const long = "s" ** 2049;
    const tools = [_]ToolDefinition{ .{ .name = "a", .description = "", .input_schema_json = "{}" }, .{ .name = "b", .description = "", .input_schema_json = "{}" } };
    const body = try serializeRequest(alloc, "m", long, &.{msg}, &tools, 64);
    defer alloc.free(body);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, body, "cache_control"));
    try std.testing.expect(std.mem.indexOf(u8, body, "\"system\":[{\"type\":\"text\",\"text\":\"" ++ long ++ "\",\"cache_control\":{\"type\":\"ephemeral\"}}]") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "{\"name\":\"b\",\"description\":\"\",\"input_schema\":{},\"cache_control\":{\"type\":\"ephemeral\"}}]") != null);
}

test "prompt caching: a short system prompt stays a plain string" {
    const alloc = std.testing.allocator;
    var msg = try Message.initUser(alloc, "hi");
    defer msg.deinit(alloc);
    const body = try serializeRequest(alloc, "m", "be brief", &.{msg}, &.{}, 64);
    defer alloc.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, ",\"system\":\"be brief\"") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "cache_control"));
}
```

- [ ] **Step 2: Run** `zig build test`. Expected: the four new tests FAIL.
- [ ] **Step 3: Implement** as Wintermute does. Each block arm leaves its object open; after the switch, the loop writes the marker if `cache_tail` and this is the last block, then `}`. A system prompt over 2048 bytes goes as the one-block array. The last tool gets the marker.
- [ ] **Step 4: Run** `zig build test`. Expected: only `claude request: a user image goes as a base64 image block before the text` still fails: its text block is now the last block and carries the marker. Update its `want` to end `"what is this?\",\"cache_control\":{\"type\":\"ephemeral\"}}]"` and run again. Expected: exit 0.
- [ ] **Step 5: Commit** `feat(api): Claude prompt caching: tools, system prompt and history breakpoints`

---

### Task 4: A tool list that holds still for the conversation (spec §8)

**Files:**
- Modify: `src/agent/tools.zig:245-333`
- Modify: `src/agent/loop.zig` (field, the call at :359-362, resets in `archiveAndReset` and `resumeConversation`)

**Interfaces:**
- Produces in `tools.zig`: `pub const StickySet = struct { catalog: [tool_definitions.len]bool = @splat(false), skills: bool = false, pub fn clear(self: *StickySet) void };`
- Produces: `pub fn getStickyDefinitions(sticky: *StickySet, user_text: []const u8, has_image: bool) []const protocol.ToolDefinition`. It marks the core and keyword-matched tools (the same rules as `getRelevantDefinitions`) in `sticky`, then returns every marked catalog tool in catalog order, then the runtime skill tools if `sticky.skills`. It uses `filtered_buf`.
- `AgentLoop` gains `sticky_tools: tools.StickySet = .{}`. `processInputImage` calls `getStickyDefinitions(&self.sticky_tools, ...)` in place of `getRelevantDefinitions`. `archiveAndReset` and `resumeConversation` call `self.sticky_tools.clear()`.

- [ ] **Step 1: Write the failing test** in `tools.zig`. `browser_control` comes before `tailscale` in `tool_definitions`; their keywords include `chrome` and `tailscale`:

```zig
test "sticky tools: a later message adds its tool and keeps the earlier one, in catalog order" {
    var sticky: StickySet = .{};
    const first = getStickyDefinitions(&sticky, "is tailscale up", false);
    try std.testing.expect(hasTool(first, "tailscale") and !hasTool(first, "browser_control"));
    const second = getStickyDefinitions(&sticky, "open chrome", false);
    try std.testing.expect(hasTool(second, "browser_control") and hasTool(second, "tailscale"));
    try std.testing.expect(indexOfTool(second, "browser_control").? < indexOfTool(second, "tailscale").?);
    const third = getStickyDefinitions(&sticky, "nothing matches here", false);
    try std.testing.expectEqual(second.len, third.len);
    sticky.clear();
    try std.testing.expect(!hasTool(getStickyDefinitions(&sticky, "nothing matches here", false), "tailscale"));
}
```

`hasTool` and `indexOfTool` are small test helpers in the same file.

- [ ] **Step 2: Run** `zig build test`. Expected: compile error, `StickySet` not found. (`tools.zig` tests run under the unit root only if it is imported in `main.zig`'s test block; add it.)
- [ ] **Step 3: Implement** and wire the loop as stated in Interfaces.
- [ ] **Step 4: Run** `zig build test`. Expected: exit 0.
- [ ] **Step 5: Commit** `feat(agent): the tool list grows within a conversation instead of changing per message`

---

### Task 5: Usage from the OpenAI-compatible, Ollama and kernel backends

**Files:**
- Modify: `src/api/openai_sse.zig` (parse the usage chunk), `src/api/deepseek.zig` (`stream_options`, the one-time retry, stamp)
- Modify: `src/api/ndjson.zig` (the `done` line), `src/api/ollama.zig` (stamp)
- Modify: `src/api/kernel.zig:274-300` (counts, stamp)

**Interfaces:**
- `OpenAiStreamParser.toResponse` sets `usage`. `input = prompt_tokens - cache_read`. `cache_read` is `prompt_tokens_details.cached_tokens`, else `prompt_cache_hit_tokens`, else 0. `output = completion_tokens`. A chunk with `"usage":null` is skipped.
- `serializeOpenAiRequest` gains a final parameter `include_usage: bool`. When true it writes `,"stream_options":{"include_usage":true}` after `"stream":true`.
- In `deepseek.zig`: module-level `var stream_options_ok: bool = true;` (process-wide, because fallback clients are built per call; agents run on one thread) and `pub fn rejectsStreamOptions(http_code: c_long, body: []const u8) bool`, which is a 400 whose body contains `stream_options`. On that, `sendMessage` sets `stream_options_ok = false`, re-serializes without the field and resends once.
- `NdjsonParser`: on the `done:true` line, `output = eval_count` and `input = prompt_eval_count orelse 0`, with `reported` set when `eval_count` is present.
- kernel: `resp.usage = .{ .input = n_prompt, .output = generated, .reported = true }`.
- Stamps: DeepSeek uses `self.label`, Ollama `"ollama"`, kernel `"kernel"`. Each also sets `resp.model = self.model`.

- [ ] **Step 1: Write the failing tests.** `openai_sse.zig`:

```zig
test "usage: OpenAI's final chunk, cached tokens split out of the prompt" {
    var p = OpenAiStreamParser.init(std.testing.allocator, null);
    defer p.deinit();
    try p.feed("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"},\"finish_reason\":\"stop\"}],\"usage\":null}\n\n" ++
        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":1200,\"completion_tokens\":30,\"prompt_tokens_details\":{\"cached_tokens\":1024}}}\n\ndata: [DONE]\n\n");
    var r = p.toResponse();
    defer r.deinit();
    try std.testing.expectEqual(protocol.Usage{ .input = 176, .output = 30, .cache_read = 1024, .reported = true }, r.usage);
}

test "usage: DeepSeek's cache-hit field" {
    var p = OpenAiStreamParser.init(std.testing.allocator, null);
    defer p.deinit();
    try p.feed("data: {\"choices\":[],\"usage\":{\"prompt_tokens\":500,\"completion_tokens\":9,\"prompt_cache_hit_tokens\":384,\"prompt_cache_miss_tokens\":116}}\n\n");
    var r = p.toResponse();
    defer r.deinit();
    try std.testing.expectEqual(@as(u64, 384), r.usage.cache_read);
    try std.testing.expectEqual(@as(u64, 116), r.usage.input);
}

test "usage: no usage chunk, reported stays false" { ... feed one content chunk and [DONE]; expect !r.usage.reported ... }
```

`deepseek.zig`:

```zig
test "stream_options: sent when asked, and a 400 naming it is recognised" {
    // serialize with include_usage true and false; expect the field present and absent
    try std.testing.expect(rejectsStreamOptions(400, "{\"error\":{\"message\":\"Unrecognized request argument supplied: stream_options\"}}"));
    try std.testing.expect(!rejectsStreamOptions(400, "{\"error\":{\"message\":\"bad model\"}}"));
    try std.testing.expect(!rejectsStreamOptions(500, "stream_options"));
}
```

`ndjson.zig`: feed `{"message":{"content":"ok"},"done":false}\n{"done":true,"prompt_eval_count":812,"eval_count":40}\n` and expect `input == 812`, `output == 40` and `reported`. Add `ndjson.zig` to `main.zig`'s test block.

- [ ] **Step 2: Run** `zig build test`. Expected: the new tests FAIL, or fail to compile on the new parameter.
- [ ] **Step 3: Implement** as in Interfaces. Pass `stream_options_ok` as `include_usage` in `sendMessage`.
- [ ] **Step 4: Run** `zig build test`. Expected: exit 0.
- [ ] **Step 5: Commit** `feat(api): usage from OpenAI-compatible, Ollama and kernel backends`

---

### Task 6: Prices

**Files:**
- Create: `src/api/prices.zig`; add it to `main.zig`'s test block

**Interfaces:**
- Produces:
  - `pub const Price = struct { input: u32, output: u32, cache_write: u32, cache_read: u32, window: u64 };` Prices are millidollars per million tokens.
  - `pub fn lookup(model: []const u8, prompt_tokens: u64) ?Price` picks the longest matching prefix. `claude-haiku-5-5` takes its higher tier when `prompt_tokens > 100_000`.
  - `pub fn costMicros(model: []const u8, u: protocol.Usage) ?u64` returns `(input*pi + output*po + cache_write*pw + cache_read*pr) / 1000`, with `prompt_tokens = input + cache_read + cache_write`, or null when `lookup` is null.
  - `pub fn window(model: []const u8) ?u64`.
- Table: exactly spec §3's rows, in millidollars (8 → 8000, 0.125 → 125, 18.75 → 18750). One comment line gives the date the prices were read: 2026-12-06.

- [ ] **Step 1: Write the failing tests**

```zig
test "costMicros: the default Sonnet 4 snapshot at list price" {
    try std.testing.expectEqual(@as(?u64, 18_000_000), costMicros("claude-sonnet-4-20250514", .{ .input = 1_000_000, .output = 1_000_000, .reported = true }));
}
test "lookup: the longest prefix wins" {
    try std.testing.expectEqual(@as(?u64, 200_000), window("claude-sonnet-4-20250514"));
    try std.testing.expectEqual(@as(?u64, 1_000_000), window("claude-sonnet-4-6"));
    try std.testing.expectEqual(@as(u32, 15_000), lookup("claude-opus-4-20250514", 0).?.input);
    try std.testing.expectEqual(@as(u32, 5_000), lookup("claude-opus-4-8", 0).?.input);
    try std.testing.expectEqual(@as(u32, 1_000), lookup("claude-haiku-4-5-20251001", 0).?.input);
}
test "costMicros: cache reads at the model's own rate" {
    try std.testing.expectEqual(@as(?u64, 200_000), costMicros("claude-opus-5-5", .{ .cache_read = 1_000_000, .reported = true }));
    try std.testing.expectEqual(@as(?u64, 100_000), costMicros("claude-sonnet-5-5", .{ .cache_read = 1_000_000, .reported = true }));
}
test "costMicros: Haiku 5.5 changes tier above 100,000 prompt tokens" {
    try std.testing.expectEqual(@as(?u64, 10_000), costMicros("claude-haiku-5-5", .{ .input = 100_000, .reported = true }));
    // 100,001 prompt tokens: $0.50 input; the one cache-read token rounds away.
    try std.testing.expectEqual(@as(?u64, 50_000), costMicros("claude-haiku-5-5", .{ .input = 100_000, .cache_read = 1, .reported = true }));
}
test "costMicros: an unpriced model is null" {
    try std.testing.expectEqual(@as(?u64, null), costMicros("gpt-4o", .{ .input = 10, .reported = true }));
}
```

- [ ] **Step 2: Run** `zig build test`. Expected: FAIL, the file doesn't exist.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `zig build test`. Expected: exit 0.
- [ ] **Step 5: Commit** `feat(api): Anthropic list prices and context windows (read 2026-12-06)`

---

### Task 7: The usage module and the `usage` table

**Files:**
- Create: `src/agent/usage.zig`. Add it to `main.zig`'s test block and to `src/chat_tests.zig`.
- Modify: `src/agent/storage.zig` (`initAt`, `openReadOnlyAt`, `openReadOnly`, table, `saveUsage`, `sumUsage`)

**Interfaces (produced in `usage.zig`; `storage.zig` imports it, and it imports only `protocol.zig` and `prices.zig`):**
- `pub const Row = struct { created_at: i64, conversation_id: ?[]const u8, session_key: []const u8, backend: []const u8, model: []const u8, u: protocol.Usage, cost_micros: ?u64 };`
- `pub fn isLocal(backend: []const u8) bool` is true for `ollama`, `kernel` and `forai`.
- `pub fn makeRow(now: i64, conversation_id: ?[]const u8, session_key: []const u8, resp_backend: []const u8, resp_model: []const u8, u: protocol.Usage) Row` sets `cost_micros` to 0 for a local backend and to `prices.costMicros` otherwise.
- `pub const Totals = struct { calls: u64 = 0, input: u64 = 0, output: u64 = 0, cache_read: u64 = 0, cache_write: u64 = 0, cost_micros: u64 = 0, unpriced_calls: u64 = 0, estimated_calls: u64 = 0, pub fn add(self: *Totals, row: Row) void };`
- `pub const ModelTotals = struct { backend: []u8, model: []u8, t: Totals };`, with the strings owned by whoever returns it.
- `pub const Filter = union(enum) { all, conversation: []const u8, session_key: []const u8 };`
- `pub const Period = enum { session, today, week, all, pub fn parse(arg: []const u8) ?Period, pub fn since(self: Period, now: i64) i64 };` The empty string parses to `today`. `today` starts at UTC midnight, `week` is `now - 7*86400`, and `all` and `session` are 0.
- In `storage.zig`:
  - `pub fn initAt(alloc, path: []const u8) !Storage`; `init` becomes `initAt(getDbPath)`.
  - `pub fn openReadOnlyAt(alloc, path: []const u8) !Storage` uses `sqlite3_open_v2` with `SQLITE_OPEN_READONLY` (0x1) and runs no migrations. `openReadOnly(alloc)` is the same for the default path.
  - `pub fn saveUsage(self: *Storage, row: usage.Row) !void`
  - `pub fn sumUsage(self: *Storage, alloc: Allocator, since: i64, filter: usage.Filter) ![]usage.ModelTotals` groups by backend and model, most expensive first.
  - `pub fn freeModelTotals(alloc: Allocator, items: []usage.ModelTotals) void`.
- The table and index go verbatim from spec §2 into `runMigrations`' schema string.

- [ ] **Step 1: Write the failing tests.** `usage.zig`:

```zig
test "makeRow: the backend that answered, local at no cost" {
    const r = makeRow(100, "c1", "repl", "ollama", "qwen3:8b", .{ .input = 900, .output = 40, .reported = true });
    try std.testing.expectEqualStrings("ollama", r.backend);
    try std.testing.expectEqual(@as(?u64, 0), r.cost_micros);
    try std.testing.expectEqual(@as(?u64, null), makeRow(100, null, "repl", "openai", "gpt-4o", .{}).cost_micros);
}
test "Totals.add counts unpriced and estimated calls" { ... add a priced reported row, an unpriced row, an estimated row; expect calls 3, unpriced_calls 1, estimated_calls 1, cost the priced row's ... }
test "Period.parse and since" { expect parse("") == .today, parse("week") == .week, parse("bogus") == null, Period.today.since(90_000) == 86_400 }
```

`storage.zig` (runs under `chat_tests.zig`; use `std.testing.tmpDir` for a real file, because a read-only second connection cannot open `:memory:`):

```zig
test "usage table: rows sum by period, conversation and session key, read back read-only" {
    // initAt(tmp/"h.db"); saveUsage x3: (t=1000, conv "a", key "k1", claude, sonnet, 10/5, cost 7),
    // (t=1000, conv "a", key "k1", claude, sonnet, 20/5, cost 3), (t=10, conv "b", key "k2", ollama, qwen, 1/1, cost 0)
    // sumUsage(since 500, .all) -> one ModelTotals: calls 2, input 30, cost 10
    // sumUsage(0, .{ .session_key = "k2" }) -> one row, backend "ollama"
    // sumUsage(0, .{ .conversation = "a" }) -> calls 2
    // openReadOnlyAt(same path).sumUsage(0, .all) -> 2 ModelTotals; its saveUsage returns an error
}
```

- [ ] **Step 2: Run** `zig build test`. Expected: FAIL, no such file or functions.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `zig build test`. Expected: exit 0.
- [ ] **Step 5: Commit** `feat(agent): usage rows in SQLite, totals by period and session`

---

### Task 8: Record every model call

**Files:**
- Modify: `src/agent/loop.zig` (fields; `sendToBackend` at :573; `archiveAndReset`, `resumeConversation`; the fallback client builders at :665 and :685; `snapshot`)
- Modify: `src/agent/subagent.zig` (`SubagentManager.parent: usage.Context`)
- Modify: `src/main.zig:1708` `spawnSubagent`

**Interfaces:**
- Produces in `protocol.zig`: `pub const ThinkLevel = enum { off, low, medium, high, xhigh, max, pub fn parse(s: []const u8) ?ThinkLevel };`, where `parse` takes the tag names. Task 10 builds on it.
- New `AgentLoop` fields:
  - `think: ?protocol.ThinkLevel = null`
  - `session_key_owned: ?[]u8 = null`, with `pub fn sessionKey(self) []const u8`, which returns it or `"repl"`, and `pub fn setSessionKey(self, key: []const u8) !void`, which dupes the key and frees the old one in `deinit`.
  - `usage_conversation_id: ?[]const u8 = null`, borrowed from a parent agent. When null, rows use `conversation_id`.
  - `session_totals: usage.Totals = .{}`
  - `last_call: usage.LastCall = .{}`
  - `usage_board: ?*usage.Board = null`
- Produced in `usage.zig`:
  - `pub const Context = struct { conversation_id: ?[]const u8 = null, session_key: []const u8 = "repl", think: ?protocol.ThinkLevel = null };`
  - `pub const LastCall = struct { made: bool = false, input_total: u64 = 0, reported: bool = false, system_chars: usize = 0, tool_chars: usize = 0, history_chars: usize = 0, window: ?u64 = null };`
  - `pub const Snapshot = struct { ... }`. It holds copies, in fixed buffers, of backend, model and conversation id, plus `think`, `totals: Totals` and `last: LastCall`. It has accessors `backend()`, `model()` and `conversationId()`.
  - `pub const Board = struct { pub fn init(alloc) Board, pub fn deinit(self), pub fn publish(self: *Board, session_key: []const u8, snap: Snapshot) void, pub fn get(self: *Board, session_key: []const u8) ?Snapshot }`. It locks the same mutex type `chat/queue.zig` uses.
- `sendToBackend` keeps its signature. Its current body becomes the private `sendToBackendRaw`, and `sendToBackend` calls it and then `self.recordUsage(&resp, system_prompt, messages, tool_defs)` on success. When `resp.usage.reported` is false, the estimate is `input = system_prompt.len/3 + tool_defs.len*200/3 + self.history.approx_tokens` and `output` = the response's text and tool-input bytes / 3. `recordUsage` then does four things:
  - saves the row, ignoring a storage error, the way `saveMessage` does;
  - adds to `session_totals`;
  - fills `last_call`: `input_total = input + cache_read + cache_write`, and the window from `prices.window`, or `config.ollama_num_ctx` for ollama, or the kernel's context size;
  - publishes `self.snapshot()` to `usage_board` under `sessionKey()` when one is set.
- `archiveAndReset` and `resumeConversation` zero `session_totals` and `last_call`.
- `SubagentManager` gains `parent: usage.Context = .{}`, which the loop sets right after its `tools.setSubagentManager(mgr, self.depth)` call (:351). `spawnSubagent` copies it into the child (`usage_conversation_id` and `setSessionKey`) before `processInputCapture`. Task 10 adds the think level.

- [ ] **Step 1: Write the failing test** in `usage.zig`:

```zig
test "Board: get returns the published copy, independent of the publisher's memory" {
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    var model_buf = "claude-sonnet-4-6".*;
    var snap: Snapshot = .{};
    snap.setStrings("claude", &model_buf, "conv-1");
    snap.totals.calls = 2;
    board.publish("k1", snap);
    model_buf[0] = 'X';
    const got = board.get("k1").?;
    try std.testing.expectEqualStrings("claude-sonnet-4-6", got.model());
    try std.testing.expectEqual(@as(u64, 2), got.totals.calls);
    try std.testing.expect(board.get("k2") == null);
}
```

(`setStrings(backend, model, conversation_id)` is the snapshot's copy-in helper. It truncates silently to its buffers: backend 16, model 96, conversation id 36.)

- [ ] **Step 2: Run** `zig build test`. Expected: FAIL.
- [ ] **Step 3: Implement** the board, the fields and `recordUsage`, the subagent context, and `AgentLoop.snapshot`.
- [ ] **Step 4: Run** `zig build test`, then `zig build`. Expected: both exit 0.
- [ ] **Step 5: Commit** `feat(agent): one usage row per model call; subagents count toward their parent`

---

### Task 9: Claude thinking blocks kept and sent back (spec §6)

**Files:**
- Modify: `src/api/protocol.zig` (`ContentBlock`, `serializeMessage`, `hasThinking`)
- Modify: `src/api/sse.zig` (parse; `toResponse` in stream order)
- Modify: every exhaustive `switch` over `ContentBlock` the compiler points at. Known so far: `src/agent/history.zig` (count `len/3` as text does, and deep-copy like text), `src/agent/storage.zig` `serializeContentBlocks` (skip), `src/api/deepseek.zig` and `src/api/ollama.zig` serializers (skip).

**Interfaces:**
- `ContentBlock` gains `thinking: Thinking` with `pub const Thinking = struct { thinking: []const u8, signature: []const u8 };`, and `redacted_thinking: []const u8` (the block's `data`).
- `pub fn hasThinking(messages: []const Message) bool` is true for either variant.
- `toResponse` emits blocks in the order their `content_block_start` arrived. Today it puts all text before all tool calls.

- [ ] **Step 1: Write the failing tests.** `sse.zig`:

```zig
test "thinking: thinking, text and a tool call come back in stream order, signature joined" {
    // feed: block 0 thinking (start, thinking_delta "Let me ", thinking_delta "check.", signature_delta "EqQB"),
    //       block 1 text "Looking.", block 2 tool_use id t1 name ls with input_json_delta "{}"
    // expect resp.content.items: [0] .thinking {thinking "Let me check.", signature "EqQB"}, [1] .text "Looking.", [2] .tool_use "ls"
}
test "thinking: a redacted block keeps its data" {
    // content_block_start {"type":"redacted_thinking","data":"ZW5jcnlwdGVk"} -> .redacted_thinking "ZW5jcnlwdGVk"
}
```

`protocol.zig`:

```zig
test "thinking: serialized back as received, before the tool call" {
    // assistant message [thinking{"a \"q\"", "sig"}, redacted "ZZ", tool_use t1]
    // expect substring {"type":"thinking","thinking":"a \"q\"","signature":"sig"},{"type":"redacted_thinking","data":"ZZ"},{"type":"tool_use"
    // and hasThinking == true; hasThinking of a text-only history == false
}
```

`deepseek.zig`: an assistant message `[thinking, text "ok"]` serializes with no `thinking` key and with the text.

- [ ] **Step 2: Run** `zig build test`. Expected: FAIL.
- [ ] **Step 3: Implement.** Thinking text is never passed to `text_cb`.
- [ ] **Step 4: Run** `zig build test` and `zig build`. Expected: both exit 0.
- [ ] **Step 5: Commit** `feat(api): keep Claude thinking blocks in the tool loop`

---

### Task 10: `/think` on the wire (spec §5)

**Files:**
- Modify: `src/api/protocol.zig` (level, form, wire, `serializeRequest` gains `thinking`)
- Modify: `src/api/client.zig` (field, max_tokens, beta header)
- Modify: `src/api/deepseek.zig` (`reasoning_effort`)
- Modify: `src/agent/loop.zig` (`setThink`, re-applied by `switchBackend` and given to the fallback clients)

**Interfaces (produced in `protocol.zig`; `ThinkLevel` comes from Task 8):**
- `pub const ClaudeThinkForm = enum { adaptive, budget, none };` and `pub fn claudeThinkForm(model: []const u8) ClaudeThinkForm`. The result is `budget` for spec §5's exact prefixes, `none` for any other `claude-3`, and `adaptive` for the rest.
- `pub const ThinkingWire = struct { kind: enum { none, adaptive, budget } = .none, effort: ?ThinkLevel = null, budget_tokens: u32 = 0 };`
- `pub fn claudeThinking(model: []const u8, level: ?ThinkLevel, history_has_thinking: bool) ThinkingWire`:
  - adaptive with a level from low to max gives `{adaptive, level}`;
  - adaptive with null or off gives `{adaptive, null}` if history has thinking, else `none`;
  - budget with a level gives `{budget, 2048 | 8192 | 16000}` (low, medium, high and up), and otherwise `none`;
  - the none form always gives `none`.
- `pub fn claudeMaxTokens(base: u32, wire: ThinkingWire) u32` is 64000 for adaptive with an effort, `budget_tokens + 8192` for budget, and `base` otherwise.
- `serializeRequest(alloc, model, system_prompt, messages, tools, max_tokens, thinking: ThinkingWire)` writes, after `"stream":true`:
  - adaptive: `,"thinking":{"type":"adaptive","block_binding":{"prefix_mismatch_behavior":"drop_block"}}`, and `,"output_config":{"effort":"<tag>"}` when there is an effort;
  - budget: `,"thinking":{"type":"enabled","budget_tokens":N}`.
- `Client.think: ?ThinkLevel = null`. `sendMessage` computes the wire from `self.model`, `self.think` and `hasThinking(messages)`, sends `claudeMaxTokens(self.max_tokens, wire)`, and adds the header `anthropic-beta: thinking-binding-controls-2026-08-01` exactly when `wire.kind == .adaptive`.
- `DeepSeekClient.reasoning_effort: ?ThinkLevel = null` writes `,"reasoning_effort":"low|medium|high"` (xhigh and max write `high`), and nothing for null or off.
- `pub const ThinkReply = enum { applied, applied_may_still_think, model_does_not_think, backend_takes_none };` in `usage.zig`, so the terminal and chat format the same reply, and `pub fn setThink(self: *AgentLoop, level: ?protocol.ThinkLevel) usage.ThinkReply` in `loop.zig`:
  - stores the level and pushes it to the live backend: claude → `think`; openai → `reasoning_effort`; ollama → `think` = `level != .off`, and for null re-read `parseThink(WINTERMOLT_OLLAMA_THINK)`;
  - returns `applied_may_still_think` for `off` on an adaptive Claude model, `model_does_not_think` for the none form, and `backend_takes_none` for kernel and forAI.
  - `switchBackend` ends by re-applying `self.think`. The fallback Ollama and OpenAI clients get it when they are built. `spawnSubagent` calls `child.setThink(mgr.parent.think)`.

- [ ] **Step 1: Write the failing tests** in `protocol.zig`:

```zig
test "claudeThinkForm: budget only for the listed older ids" {
    try std.testing.expectEqual(ClaudeThinkForm.budget, claudeThinkForm("claude-sonnet-4-20250514"));
    try std.testing.expectEqual(ClaudeThinkForm.budget, claudeThinkForm("claude-haiku-4-5-20251001"));
    try std.testing.expectEqual(ClaudeThinkForm.adaptive, claudeThinkForm("claude-sonnet-4-6"));
    try std.testing.expectEqual(ClaudeThinkForm.adaptive, claudeThinkForm("claude-opus-5-5"));
    try std.testing.expectEqual(ClaudeThinkForm.none, claudeThinkForm("claude-3-5-haiku-20241022"));
}
test "/think wire: adaptive carries effort, block_binding and 64000; budget never carries block_binding" {
    // claudeThinking("claude-sonnet-4-6", .high, false) -> body has "thinking":{"type":"adaptive","block_binding":{"prefix_mismatch_behavior":"drop_block"}} and "output_config":{"effort":"high"}; claudeMaxTokens(8192, w) == 64000
    // claudeThinking("claude-sonnet-4-20250514", .medium, false) -> "thinking":{"type":"enabled","budget_tokens":8192}, no "block_binding", no "output_config"; max 16384
    // claudeThinking("claude-opus-4-1", .max, false).budget_tokens == 16000; max 24192
}
test "/think wire: unset with thinking in history still sends adaptive and block_binding" {
    // claudeThinking("claude-opus-5-5", null, true) -> kind adaptive, effort null; body has block_binding, no output_config; max == base
    // claudeThinking("claude-opus-5-5", null, false).kind == .none; body has no "thinking"
}
```

`deepseek.zig`: `reasoning_effort` `.xhigh` serializes as `"reasoning_effort":"high"`, and null or `.off` as nothing.

- [ ] **Step 2: Run** `zig build test`. Expected: FAIL.
- [ ] **Step 3: Implement.** Update the existing callers of `serializeRequest`: `client.zig`, and the tests, which pass `.{}`.
- [ ] **Step 4: Run** `zig build test` and `zig build`. Expected: both exit 0.
- [ ] **Step 5: Commit** `feat: /think levels on Claude, OpenAI-compatible and Ollama`

---

### Task 11: The four commands, in the terminal and in chat

**Files:**
- Modify: `src/agent/usage.zig` (formatters)
- Modify: `src/main.zig`:
  - `dispatchCommand` at :631; `handleStats` at :1559 becomes `handleStatus`;
  - `printHelp` at :2031;
  - the chat reader's `chat_queue.command` switch at :907;
  - `runChatJob`: it sets `usage_board` and `setSessionKey(job.session_key)` on the pooled agent and answers `is_think`;
  - the web and gateway agent setup calls `setSessionKey("web")` / `setSessionKey("gateway")`.
- Modify: `src/chat/queue.zig` (`Command` gains `usage`, `context` and `think`; the parse table; `help_text`; `Fields.is_think: bool = false`)

**Interfaces (produced in `usage.zig`; `w` is anything with `writeAll`/`print`):**
- `pub fn writeStatus(w, snap: Snapshot) !void` writes backend, model, think level (or `default`), the session's calls, tokens and cost, `writeContextLine`, and the conversation id.
- `pub fn writeContextLine(w, snap: Snapshot) !void` is one line, for example `context 41,230 / 200,000 (21%)`; before any call it says `context: no call yet`.
- `pub fn writeContext(w, snap: Snapshot) !void` writes the context line, then the split by `system_chars : tool_chars : history_chars`, prefixed `~` and labeled as an estimate. With the window unknown it prints the count and no percent.
- `pub fn writeUsage(w, label: []const u8, rows: []const ModelTotals) !void` writes one line per model (calls, input, output, cache read, cache write, cost) and a total line:
  - cost is `local` for a local backend and `n/a` when the row is unpriced;
  - token numbers are prefixed `~` when `estimated_calls > 0`;
  - an empty list prints `no calls`.
- `pub fn writeThinkReply(w, level: ?protocol.ThinkLevel, reply: ThinkReply) !void`
- `pub fn writeUsageNoHistory(w, period: Period, totals: Totals) !void` prints the session's totals as one row. For any period but `session` it first prints `history is off; only this session is counted:`.
- Terminal: `/status` and `/stats` → `handleStatus`; `/usage [period]` and `/context`; `/think` with no argument shows the level; `/think <level>` calls `setThink`, and `/think default` passes null. `/usage`:
  - with storage, it is `sumUsage(period.since(now), session → .{ .conversation = current id } else .all)`;
  - without storage, `writeUsageNoHistory(w, period, session_totals)`.
- Chat reader thread: `/status` keeps today's two facts, then calls `writeStatus` on `board.get(session_key)`; with no snapshot yet it adds `no call yet`. `/context` calls `writeContext` on the snapshot. `/usage` uses a read-only `Storage` the reader opens once, lazily (`openReadOnly`); `session` filters by the snapshot's conversation id and the other periods by `.{ .session_key = session_key }`, and when the open fails it falls back to the snapshot's totals for `session`. `/think` queues with `is_think = true`; `runChatJob` parses the argument from `job.text`, calls `agent.setThink` and replies through `writeThinkReply`.

- [ ] **Step 1: Write the failing tests.** `queue.zig`:

```zig
test "the observability commands parse by first word" {
    try testing.expectEqual(Command.usage, command("/usage week").?);
    try testing.expectEqual(Command.context, command("/context").?);
    try testing.expectEqual(Command.think, command("/think high").?);
    try testing.expect(command("/thinking") == null);
}
```

`usage.zig`:

```zig
test "writeUsage: local, unpriced and estimated rows read as such" {
    // rows: {ollama, qwen, calls 2, est 1} ; {openai, gpt-4o, unpriced 1} ; {claude, sonnet, cost 12_340}
    // expect output contains "local", "n/a", "~" before the ollama tokens, "$0.0123", and a total line
}
test "writeContext: no call yet, and an unknown window prints no percent" { ... }
test "writeStatus: think level shows 'default' when unset" { ... }
```

Also in `usage.zig`: `writeUsageNoHistory(w, .week, t)` prints `history is off` and the row, and `.session` prints the row without it. In `protocol.zig`: `ThinkLevel.parse("bogus") == null`, `parse("xhigh") == .xhigh`. `/stats` routing to `handleStatus` is one `or` in `dispatchCommand`; no test.

- [ ] **Step 2: Run** `zig build test`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `zig build test` and `zig build`. Expected: both exit 0.
- [ ] **Step 5: Manual check (costs a few cents; ask first).** Run `zig build run`, then `/model claude claude-haiku-4-5`, send two messages, and run `/usage session` and `/context`. In the second call, cache read should be above 0 (§8). `/think high` followed by a message should answer.
- [ ] **Step 6: Commit** `feat: /status, /usage, /context and /think in the terminal, web and chat`

---

### Task 12: Parity doc, then merge

**Files:**
- Modify: `docs/OPENCLAW_PARITY.md`

- [ ] **Step 1:** Per spec §7:
  - `/status`, `/usage`, `/context` → Have;
  - "Usage and cost per response" → Part (non-Anthropic APIs unpriced);
  - `/think` → Part (no `/reasoning`, `/verbose`);
  - add a row "Prompt caching (Anthropic)" → Have.
  Date the rows 2026-12-06 or the merge date.
- [ ] **Step 2:** `zig build test` and `zig build`, both exit 0.
- [ ] **Step 3: Commit** `docs: parity step 3 rows`. Merge `observability` into `main` with `--no-ff`, fetch, and push `main`.
