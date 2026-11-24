module LLM

import Log
import ToolSchemas
import Markdown
import Hooks
import Config
import UI
import Prompts

# ============================================================
# LLM — OpenAI-compatible chat completions client
# ============================================================
#
# Returns structured %{content, tool_calls, reasoning} maps — never
# stringifies tool calls into the assistant prose. This is the rule
# Claude Code follows (see /Users/sky/claude-code/src/utils/messages.ts
# and /Users/sky/claude-code/src/services/api/claude.ts): a tool call
# is its own structured content block, peer to text, all the way
# through history and back to the API on subsequent turns. No parse
# → stringify → re-parse cycle, no collision risk if the model emits
# prose that happens to look like a tool-call marker.
#
# Two wire formats, selected per-call via opts.tool_format:
#
#   'native' — OpenAI-native function calling. We send the tool
#              schemas in the `tools` request field; the model emits
#              structured `tool_calls`; we keep them structured.
#
#   'inband' — Gemma-4-style protocol. Model emits `call:NAME{JSON}`
#              text inline in its content. We parse the markers ONCE
#              on receive into the same structured form used by
#              native mode. The agent never sees the text markers
#              again; they're rebuilt on demand when we POST history
#              back to an inband-mode server.
#
# Auto-detected in main.sw from endpoint (z.ai, openai.com, groq, …
# → native; local/private → inband). Override via
# SWARM_CODE_TOOL_FORMAT.

export [
    chat, chat_silent, chat_for_subagent,
    build_request_body, chat_completions_url,
    last_prompt_tokens, last_reasoning, last_fail,
    record_usage, record_reasoning, extract_usage, extract_reasoning,
    extract_content, extract_finish_reason,
    last_fail_detail, last_fail_context_overflow, is_context_overflow_msg,
    new_message_system, new_message_user,
    new_message_assistant, new_message_tool,
    parse_inband_tool_calls, inband_assistant_text,
    api_tool_calls_to_internal,
    repair_history, apply_override,
    read_override, apply_override_map, override_applies, effective_override,
    retarget_system_prompt,
    inject_context_status, build_status_string,
    routed_collect, maybe_large_context_hint,
    context_window_tokens, context_budget_tokens, budget_for_window, compact_hint, metrics_url_for,
    compaction_ceiling, ceiling_from_setting,
    response_tools, extract_tool_calls, repair_json_escapes, parse_inband_tool_calls, usage_totals,
    status_line, engine_part, waiting_part, engine_max_context,
    last_completion_tokens, last_latency_ms
]

# ============================================================
# Internal message shape (lives in history + journal):
#
#   %{role: 'system',    content: "..."}
#   %{role: 'user',      content: "..."}
#   %{role: 'assistant', content: "...",
#                        tool_calls: [%{id, name, arguments}, ...] | nil,
#                        reasoning:  "..." | nil}
#   %{role: 'tool',      tool_call_id: "...", content: "..."}
#
# Internal tool_call shape:
#   %{id: "call_abc",  name: "bash",  arguments: "{\"command\":\"ls\"}"}
#
# `arguments` is a JSON-encoded string (OpenAI's wire format). The
# executor json_decodes it at dispatch time.
# ============================================================
fun new_message_system(content)    { %{role: 'system',    content: content} }
fun new_message_user(content)      { %{role: 'user',      content: content} }
fun new_message_assistant(content, tool_calls, reasoning) {
    %{role: 'assistant', content: content,
       tool_calls: tool_calls, reasoning: reasoning}
}
fun new_message_tool(tool_call_id, content) {
    %{role: 'tool', tool_call_id: tool_call_id, content: content}
}

# ------------------------------------------------------------
# Endpoint URL — most OpenAI-compat servers expose
# `/v1/chat/completions`. Some providers (Zhipu / Z.AI GLM) use a
# non-standard path; for those, set SWARM_CODE_ENDPOINT to the full
# URL ending in `/chat/completions` and we'll use it verbatim.
# ------------------------------------------------------------
# ------------------------------------------------------------
# Profile override. /profile NAME and /model NAME write
# ~/.swarm-code/.profile_override ({endpoint, model, api_key, tool_format,
# vision, chat_template_kwargs, profile, session_id}); every LLM call
# consults it before serialising the request. File-based (rather than
# threading opts through main_loop); /profile-clear or deleting the file
# reverts.
#
# Precedence: the file is global and outlives the session that wrote it.
# An override written by THIS session (its session_id is opts.session_id,
# minted per launch in main.sw) is the user's explicit in-session choice and
# beats everything. One left over from an EARLIER session is only a default:
# an env var that is set (SWARM_CODE_MODEL, …) wins over it, per field — a
# stale `/profile qwen3-b` used to silently replace SWARM_CODE_MODEL=test.
# ------------------------------------------------------------
fun apply_override(opts) {
    ov = read_override()
    if (ov == nil) { opts } else { apply_override_map(opts, ov, fn(name) { getenv(name) }) }
}

fun read_override() {
    home = getenv("HOME")
    if (home == nil) { nil }
    else {
        path = home ++ "/.swarm-code/.profile_override"
        if (file_exists(path) == 'false') { nil }
        else {
            raw = file_read(path)
            if (raw == nil) { nil } else { json_decode(raw) }
        }
    }
}

# The env var that pins each overridable field (nil: none).
fun override_env_var(key) {
    if (key == 'endpoint') { "SWARM_CODE_ENDPOINT" }
    else { if (key == 'model') { "SWARM_CODE_MODEL" }
    else { if (key == 'api_key') { "SWARM_CODE_API_KEY" }
    else { if (key == 'tool_format') { "SWARM_CODE_TOOL_FORMAT" }
    else { nil }}}}
}

# Does the override's `key` take effect? It is in the file AND (this session
# wrote it, or no env var pins the field). env_fn: name -> value | nil (the
# real getenv, or a stub in tests).
fun override_applies(opts, ov, key, env_fn) {
    if (map_get(ov, key) == nil) { 'false' }
    else {
        sid = map_get(ov, 'session_id')
        mine = if (sid != nil && to_string(sid) == to_string(map_get(opts, 'session_id'))) { 'true' } else { 'false' }
        var = override_env_var(key)
        if (mine == 'true' || var == nil) { 'true' }
        else { if (env_fn(var) == nil) { 'true' } else { 'false' } }
    }
}

fun apply_override_map(opts, ov, env_fn) {
    a = override_field(opts, ov, 'endpoint', env_fn)
    b = override_field(a, ov, 'model', env_fn)
    c = override_field(b, ov, 'api_key', env_fn)
    d = override_field(c, ov, 'tool_format', env_fn)
    e = override_field(d, ov, 'vision', env_fn)
    # chat_template_kwargs is a map (not a string), so it bypasses
    # override_field's to_string coercion. A /profile swap (the file names its
    # profile) REPLACES it — even with nil, so switching to a profile without
    # thinking-off really clears the launch profile's; the profile's own
    # kwargs are now written to the file (they used to be dropped, so
    # `/profile qwen2` lost enable_thinking:false). A /model-only override
    # leaves it alone.
    ct = map_get(ov, 'chat_template_kwargs')
    f = if (map_get(ov, 'profile') != nil || ct != nil) { map_put(e, 'chat_template_kwargs', ct) } else { e }
    # Re-derive temperature when the model changes — Kimi K2.x rejects any
    # temperature other than 1.0.
    if (override_applies(opts, ov, 'model', env_fn) == 'true') {
        new_model = to_string(map_get(f, 'model'))
        new_temp = if (string_starts_with(new_model, "kimi") == 'true') { 1.0 }
                   else { 0.2 }
        map_put(f, 'temperature', new_temp)
    } else { f }
}

fun override_field(opts, ov, key, env_fn) {
    if (override_applies(opts, ov, key, env_fn) == 'false') { opts }
    else {
        v = map_get(ov, key)
        val = if (key == 'tool_format') {
            s = to_string(v)
            if (s == "native") { 'native' } else { 'inband' }
        } else { to_string(v) }
        map_put(opts, key, val)
    }
}

# The part of an override that takes effect right now, for /model to carry
# forward when it restamps the file as this session's: it changes ONLY the
# model. Keeping env-shadowed fields would promote them over env; dropping the
# active ones silently reverted a /profile's endpoint and api_key (while
# printing "endpoint/api_key unchanged").
fun effective_override(ov, opts) {
    if (ov == nil) { map_new() }
    else {
        env_fn = fn(name) { getenv(name) }
        keep_applying(ov, opts, ['endpoint', 'model', 'api_key', 'tool_format', 'vision',
                                 'chat_template_kwargs', 'profile'], env_fn, map_new())
    }
}

fun keep_applying(ov, opts, keys, env_fn, acc) {
    if (length(keys) == 0) { acc }
    else {
        k = hd(keys)
        next = if (override_applies(opts, ov, k, env_fn) == 'true') { map_put(acc, k, map_get(ov, k)) } else { acc }
        keep_applying(ov, opts, tl(keys), env_fn, next)
    }
}

fun chat_completions_url(endpoint) {
    # Strip any trailing slash so suffix checks are deterministic.
    base = if (string_ends_with(endpoint, "/") == 'true') {
        string_sub(endpoint, 0, string_length(endpoint) - 1)
    } else { endpoint }
    if (string_ends_with(base, "/chat/completions") == 'true') { base }
    else { if (string_ends_with(base, "/v1") == 'true') { base ++ "/chat/completions" }
    else { base ++ "/v1/chat/completions" }}
}

# ============================================================
# repair_history — pre-flight cleanup before every outbound request
# ============================================================
# Three repairs, in order:
#   1. Drop orphan role:'tool' messages whose tool_call_id has no
#      matching assistant.tool_calls entry currently "open". Open set
#      resets at every assistant message (the id space is per-turn).
#   2. Drop a trailing role:'assistant' with non-empty tool_calls that
#      has NO tool messages after it — that's a crashed-mid-turn
#      artifact and would 400 the API ("expected tool results").
#   3. Collapse adjacent role:'user' messages (newline-joined).
#      Only when BOTH contents are strings — multimodal lists are
#      preserved verbatim so image blocks don't get mangled.
# ============================================================
fun repair_history(messages) {
    s1 = drop_orphan_tools(messages, [], [])
    s2 = drop_trailing_unmatched_calls(s1)
    s3 = backfill_missing_tool_results(s2, [])
    collapse_consecutive_users(s3, [])
}

# Every assistant message that announced N tool_calls MUST be followed by one
# role:'tool' per call, or the API 400s. A crash mid-execute_all (results are
# journaled one at a time) leaves a PARTIAL set — assistant(tool_calls=[a,b])
# + tool(a) only. drop_trailing_unmatched_calls misses it (the last message is
# a 'tool', not the assistant), so on reload every request 400s until /reset.
# Here we synthesize a stub result for each unanswered id so the conversation
# stays valid while preserving the completed work + prose.
fun backfill_missing_tool_results(msgs, acc) {
    if (length(msgs) == 0) { acc }
    else {
        m = hd(msgs)
        role = map_get(m, 'role')
        tcs = if (role == 'assistant') { map_get(m, 'tool_calls') } else { nil }
        if (tcs == nil || length(tcs) == 0) {
            backfill_missing_tool_results(tl(msgs), list_append(acc, m))
        } else {
            split = split_following_tools(tl(msgs), [])
            following = elem(split, 0)
            remainder = elem(split, 1)
            answered = tool_msg_ids(following, [])
            announced = tc_ids(tcs, [])
            stubs = stub_tool_msgs(announced, answered, [])
            acc2 = (list_append(acc, m) ++ following) ++ stubs
            backfill_missing_tool_results(remainder, acc2)
        }
    }
}

# Split the leading run of role:'tool' messages off the front → {tools, rest}.
fun split_following_tools(msgs, tools_acc) {
    if (length(msgs) == 0) { {tools_acc, []} }
    else {
        m = hd(msgs)
        if (map_get(m, 'role') == 'tool') {
            split_following_tools(tl(msgs), list_append(tools_acc, m))
        } else { {tools_acc, msgs} }
    }
}

fun tool_msg_ids(tools, acc) {
    if (length(tools) == 0) { acc }
    else {
        t = hd(tools)
        tid = map_get(t, 'tool_call_id')
        tid_s = if (tid == nil) { "" } else { to_string(tid) }
        tool_msg_ids(tl(tools), list_append(acc, tid_s))
    }
}

fun stub_tool_msgs(announced, answered, acc) {
    if (length(announced) == 0) { acc }
    else {
        id = hd(announced)
        next = if (id_in(id, answered) == 'true') { acc }
               else { list_append(acc, new_message_tool(id,
                        "[interrupted before completion — no result captured]")) }
        stub_tool_msgs(tl(announced), answered, next)
    }
}

# Walk forward; `open` is the list of tool_call_ids the most recent
# assistant message announced. Tool messages with ids outside that set
# are dropped silently. Open set is replaced (not appended) on every
# assistant message because OpenAI's wire format scopes ids per turn.
fun drop_orphan_tools(msgs, open, acc) {
    if (length(msgs) == 0) { acc }
    else {
        m = hd(msgs)
        role = map_get(m, 'role')
        if (role == 'assistant') {
            tcs = map_get(m, 'tool_calls')
            new_open = if (tcs == nil) { [] }
                       else { tc_ids(tcs, []) }
            drop_orphan_tools(tl(msgs), new_open, list_append(acc, m))
        }
        else { if (role == 'tool') {
            tcid = map_get(m, 'tool_call_id')
            tcid_s = if (tcid == nil) { "" } else { to_string(tcid) }
            if (id_in(tcid_s, open) == 'true') {
                drop_orphan_tools(tl(msgs), open, list_append(acc, m))
            } else {
                # Skip orphan — don't put it in acc.
                drop_orphan_tools(tl(msgs), open, acc)
            }
        }
        else {
            # system / user / unknown — pass through, leave open set alone.
            drop_orphan_tools(tl(msgs), open, list_append(acc, m))
        }}
    }
}

fun tc_ids(tcs, acc) {
    if (length(tcs) == 0) { acc }
    else {
        tc = hd(tcs)
        id = map_get(tc, 'id')
        id_s = if (id == nil) { "" } else { to_string(id) }
        tc_ids(tl(tcs), list_append(acc, id_s))
    }
}

fun id_in(id, lst) {
    if (length(lst) == 0) { 'false' }
    else { if (hd(lst) == id) { 'true' } else { id_in(id, tl(lst)) }}
}

# If the LAST message is role:'assistant' with non-empty tool_calls,
# drop it — the agent crashed (or compaction landed) before any tool
# results came back. Sending it would 400 the API. The next user turn
# starts cleanly from the prior assistant prose.
fun drop_trailing_unmatched_calls(msgs) {
    n = length(msgs)
    if (n == 0) { msgs }
    else {
        last = nth_safe(msgs, n - 1)
        role = map_get(last, 'role')
        if (role == 'assistant') {
            tcs = map_get(last, 'tool_calls')
            has_tcs = if (tcs == nil) { 'false' }
                      else { if (length(tcs) == 0) { 'false' } else { 'true' }}
            if (has_tcs == 'true') {
                take_first(msgs, n - 1, 0, [])
            } else { msgs }
        } else { msgs }
    }
}

fun nth_safe(lst, i) {
    if (i == 0) { hd(lst) }
    else { nth_safe(tl(lst), i - 1) }
}

fun take_first(lst, k, i, acc) {
    if (i >= k) { acc }
    else { if (length(lst) == 0) { acc }
    else { take_first(tl(lst), k, i + 1, list_append(acc, hd(lst))) }}
}

# Collapse two-or-more consecutive user messages into one. Pairwise
# scan: when prev and cur are both string-content users, emit a merged
# message into acc and continue with cur consumed. Multimodal (list)
# content stays untouched.
fun collapse_consecutive_users(msgs, acc) {
    if (length(msgs) == 0) { acc }
    else {
        cur = hd(msgs)
        rest = tl(msgs)
        if (length(rest) == 0) {
            list_append(acc, cur)
        } else {
            nxt = hd(rest)
            if (map_get(cur, 'role') == 'user' && map_get(nxt, 'role') == 'user') {
                cc = map_get(cur, 'content')
                nc = map_get(nxt, 'content')
                cur_is_list = is_list(cc)
                nxt_is_list = is_list(nc)
                if (cur_is_list == 'true' || nxt_is_list == 'true') {
                    # Multimodal — leave both alone, never merge image blocks.
                    collapse_consecutive_users(rest, list_append(acc, cur))
                } else {
                    merged_content = to_string(cc) ++ "\n" ++ to_string(nc)
                    merged = %{role: 'user', content: merged_content}
                    # Recurse on (merged :: rest_of_rest) so a third
                    # consecutive user collapses into the same message.
                    collapse_consecutive_users(
                        cons(merged, tl(rest)), acc)
                }
            } else {
                collapse_consecutive_users(rest, list_append(acc, cur))
            }
        }
    }
}

fun cons(x, lst) {
    # Prepend a single element to a list — uses ++ for list
    # concatenation (verified working in native_req above).
    [x] ++ lst
}

# ============================================================
# build_request_body — serialize history to OpenAI wire shape
# ============================================================
fun build_request_body(messages, opts) {
    model = map_get(opts, 'model')
    temp = map_get(opts, 'temperature')
    max_tokens = map_get(opts, 'max_tokens')
    tool_format = map_get(opts, 'tool_format')

    # Repair history before serialising — drops orphan tool messages,
    # trailing unmatched tool_calls, and collapses consecutive user
    # messages. Keeps the API from rejecting requests after a crash
    # mid-turn or a journal load that landed mid-conversation.
    repaired = repair_history(retarget_system_prompt(messages, tool_format))

    # Drain any pending image attachments (from read_image) and inject
    # them into the LAST user message as OpenAI multimodal content
    # blocks. Cleared from the queue so each image is sent exactly once.
    pending = Vision.get_pending(opts)
    messages_with_images = if (length(pending) == 0) { repaired }
                          else {
                              Vision.clear(opts)
                              inject_attachments(repaired, pending)
                          }

    # Passive context meter — appends "<context_status>X% room until
    # compaction · …</context_status>" to the LAST user message so the
    # agent always sees how close it is to the auto-compactor without
    # having to call a tool. Cache-safe: the user message wasn't being
    # cached anyway; the static system prompt above it stays cacheable.
    # Skipped when last message isn't role:user (mid-tool, etc) or when
    # the content is a multimodal list (would corrupt image blocks).
    messages_with_status = inject_context_status(messages_with_images, opts)

    msg_maps = if (tool_format == 'native') {
        messages_to_api_native(messages_with_status, [])
    } else {
        messages_to_api_inband(messages_with_status, [])
    }

    base = %{
        model: model,
        temperature: temp,
        max_tokens: max_tokens,
        messages: msg_maps
    }

    # Profile-supplied chat_template_kwargs (e.g. Qwen3.x's enable_thinking:
    # false). Merged in only when present — keeps the wire shape clean for
    # providers that don't recognise the field.
    ct = map_get(opts, 'chat_template_kwargs')
    base_with_ct = if (ct == nil) { base }
                   else { map_put(base, 'chat_template_kwargs', ct) }

    final_req = if (tool_format == 'native') {
        native_req(base_with_ct, opts)
    } else {
        inband_req(base_with_ct)
    }
    json_encode(final_req)
}

# ------------------------------------------------------------
# System prompt ↔ wire format
# ------------------------------------------------------------
# main.sw builds the system prompt ONCE, for the launch tool_format. A
# /profile override, a fallback endpoint or a provider chain can send a
# request in the OTHER format — and a native prompt ("your tools are in this
# request's `tools` array") on an inband request, which carries no tools
# array, left the model with no usable tools at all. Swap the prompt's
# tool-use sections (Prompts.tool_sections — pure text, so an exact replace)
# to match the format this request is actually sent in. The history's system
# message is untouched; only the outbound copy changes.
fun retarget_system_prompt(messages, tool_format) {
    if (length(messages) == 0) { messages }
    else {
        first = hd(messages)
        if (map_get(first, 'role') != 'system') { messages }
        else {
            want = if (tool_format == 'native') { "native" } else { "inband" }
            other = if (want == "native") { "inband" } else { "native" }
            content = to_string(map_get(first, 'content'))
            from = Prompts.tool_sections(other)
            if (string_contains(content, from) == 'false') { messages }
            else {
                fixed = map_put(first, 'content', string_replace(content, from, Prompts.tool_sections(want)))
                [fixed | tl(messages)]
            }
        }
    }
}

# ------------------------------------------------------------
# Attachment injection — turn the last user message in `messages`
# into a multimodal content list, with image_url blocks before the
# text block. Called once per outbound request when Vision.get_pending
# returns a non-empty queue.
# ------------------------------------------------------------
fun inject_attachments(messages, attachments) {
    idx = last_user_idx(messages, length(messages) - 1)
    if (idx < 0) { messages }
    else {
        target = nth(messages, idx)
        replaced = attach_blocks_to(target, attachments)
        replace_at(messages, idx, replaced, 0, [])
    }
}

fun last_user_idx(messages, i) {
    if (i < 0) { 0 - 1 }
    else {
        m = nth(messages, i)
        if (map_get(m, 'role') == 'user') { i }
        else { last_user_idx(messages, i - 1) }
    }
}

fun nth(lst, i) {
    if (i == 0) { hd(lst) }
    else { nth(tl(lst), i - 1) }
}

fun replace_at(lst, idx, new_item, i, acc) {
    if (length(lst) == 0) { acc }
    else {
        item = if (i == idx) { new_item } else { hd(lst) }
        replace_at(tl(lst), idx, new_item, i + 1, list_append(acc, item))
    }
}

fun attach_blocks_to(msg, attachments) {
    text = to_string(map_get(msg, 'content'))
    img_blocks = build_image_blocks(attachments, [])
    text_block = %{type: "text", text: text}
    full_content = list_append(img_blocks, text_block)
    map_put(msg, 'content', full_content)
}

fun build_image_blocks(attachments, acc) {
    if (length(attachments) == 0) { acc }
    else {
        a = hd(attachments)
        block = %{
            type: "image_url",
            image_url: %{url: to_string(map_get(a, 'data_url'))}
        }
        build_image_blocks(tl(attachments), list_append(acc, block))
    }
}

# ------------------------------------------------------------
# inject_context_status — the status line, on every turn
# ------------------------------------------------------------
# Appends a small [ctx 42% · 112k/262k · engine 110 tok/s · you 3 tok/s]
# block to the last user or tool message, so the model is ambient-aware of
# how much room is left and how fast it is going. The agent shouldn't have
# to remember to check its own budget, and mid-turn the newest message is a
# tool result — that is exactly when a long turn needs to see the line.
#
# The percentage is of the engine's real window when /metrics reports one,
# of the compaction budget otherwise.
fun inject_context_status(messages, opts) {
    n = length(messages)
    if (n == 0) { messages }
    else {
        last_idx = n - 1
        last_msg = nth(messages, last_idx)
        role = map_get(last_msg, 'role')
        # 'tool' too: mid-turn the newest thing the model is about to read
        # is a tool result, and that is exactly when a long turn needs to
        # see the status and compact.
        if (role != 'user' && role != 'tool') { messages }
        else {
            content = map_get(last_msg, 'content')
            if (is_list(content) == 'true') { messages }
            else {
                status = build_status_string(messages, opts)
                if (string_length(status) == 0) { messages }
                else {
                    # Bracketed marker (not XML) — avoids any future
                    # JSON-escape weirdness on `<`/`>` and reads cleaner
                    # to humans glancing at the SWARM_CODE_DEBUG body dump.
                    new_content = to_string(content) ++ "\n\n[" ++ status ++ "]"
                    new_msg = map_put(last_msg, 'content', new_content)
                    replace_at(messages, last_idx, new_msg, 0, [])
                }
            }
        }
    }
}

fun build_status_string(messages, opts) { status_line(messages, opts) }

# The status line every turn carries, appended to the last user or tool
# message (plan decision 3): how full the context is, the engine's speed, and
# the agent's own.
#
#   ctx 42% · 112k/262k · engine 110 tok/s (was 40) · you 3 tok/s · waiting 2
#
# The percentages are of the engine's real window when /metrics reports one, of
# the compaction budget otherwise — the point is to be honest about how much
# room is left, and the engine knows better than SWARM_CODE_MAX_TOKENS.
# Every part degrades on its own: a metrics endpoint that is down, slow, or not
# a strata server just leaves its words off the line. The context part is
# computed locally and always shows.
fun status_line(messages, opts) {
    eng = engine_metrics(opts)
    # The denominator is the compaction CEILING, not the budget or the engine's
    # window — it is the number the backstop actually fires on, so ctx 100%
    # means "compact now", the same meter the trigger reads. With the ceiling
    # a low absolute count (30k on a 262k window) a budget denominator would
    # read ctx 15% at the trigger and the model would never see near-full. The
    # engine's real window is still named, because "30k/30k, window 262k" is
    # the whole reason to compact early rather than wait for the harness.
    tok_ceil = compaction_ceiling(context_budget_tokens())
    last_pt = last_prompt_tokens(opts)
    tok_used = if (last_pt != nil) { last_pt } else { rough_token_estimate(messages, 0) }
    tok_used_pct = (tok_used * 100) / tok_ceil
    tok_pos = if (tok_used_pct < 0) { 0 } else { tok_used_pct }
    pct = if (tok_pos > 100) { 100 } else { tok_pos }
    parts = ["ctx " ++ to_string(pct) ++ "% · " ++
             fmt_k(tok_used) ++ "/" ++ fmt_k(tok_ceil)]
    parts = append_if(parts, window_part(eng, tok_ceil))
    parts = append_if(parts, engine_part(eng, opts))
    parts = append_if(parts, own_speed_part(opts))
    parts = append_if(parts, waiting_part(eng))
    parts = append_if(parts, compact_hint(tok_used_pct))
    join_with(parts, " · ")
}

# Past 80% of the ceiling the line says so. Only a hint: the model decides
# when to compact, and nothing is forced before the backstop.
fun compact_hint(pct) {
    if (pct >= 80) { "compact soon: earlier is cheaper" } else { nil }
}

fun append_if(parts, part) {
    if (part == nil) { parts } else { list_append(parts, to_string(part)) }
}

fun join_with(parts, sep) {
    if (length(parts) == 0) { "" }
    else {
        if (length(parts) == 1) { hd(parts) }
        else { hd(parts) ++ sep ++ join_with(tl(parts), sep) }
    }
}

# "engine 110 tok/s (was 40)" — the "(was)" only when it dropped, since that
# is the signal the plan cares about: a stall looks like a slow engine.
fun engine_part(eng, opts) {
    cur = eng_tok_s(eng)
    if (cur == nil) { nil }
    else {
        prev = engine_prev_tok_s(opts)
        # The status line is built BEFORE the request goes out, so an engine
        # that finished the last card and is now idle reports 0 — a true
        # number that reads as a stall. Name the state instead.
        what = if (cur == 0) { "idle" } else { to_string(cur) ++ " tok/s" }
        was = if (prev == nil || prev <= cur) { "" }
              else { " (was " ++ to_string(prev) ++ ")" }
        "engine " ++ what ++ was
    }
}

# "you 3 tok/s" — what this agent got out of the last turn, from the usage the
# server reported. Nil until the first reply has come back.
fun own_speed_part(opts) {
    ct = last_completion_tokens(opts)
    lat = last_latency_ms(opts)
    if (ct == nil || lat == nil || lat <= 0) { nil }
    else { "you " ++ to_string((ct * 1000) / lat) ++ " tok/s" }
}

# "window 262k" — the engine's real context window, when it is known and
# differs from the budget. The gap is room the agent is choosing not to use
# for safety; naming it keeps the budget from looking like a hard wall.
fun window_part(eng, budget) {
    m = engine_max_context(eng)
    if (m == nil || m == budget) { nil } else { "window " ++ fmt_k(m) }
}

# "waiting 2" — requests queued behind this one. Worth naming: it tells the
# model the engine is busy with others, not that it has slowed down.
fun waiting_part(eng) {
    w = eng_waiting(eng)
    if (w == nil || w <= 0) { nil } else { "waiting " ++ to_string(w) }
}

# ------------------------------------------------------------
# Engine metrics — the same /metrics every swarm watch reads
# ------------------------------------------------------------
# A per-agent HTTP call every turn would add a request and its latency to the
# critical path, so the last fetch is cached and refetched only after
# METRICS_TTL_MS. A nil result is still cached: a down endpoint is probed once
# per TTL, not once per turn.
fun METRICS_TTL_MS() { 3000 }

fun engine_metrics(opts) {
    table = metrics_table(opts)
    if (table == nil) { fetch_engine_metrics(opts) }
    else {
        cached = ets_get(table, 'metrics')
        at = ets_get(table, 'metrics_at')
        fresh = if (at == nil) { 'false' }
                else { if (timestamp() - to_int(at) < METRICS_TTL_MS()) { 'true' } else { 'false' }}
        if (fresh == 'true') {
            if (cached == nil) { nil } else { json_decode(to_string(cached)) }
        } else {
            body = fetch_engine_metrics(opts)
            ets_put(table, 'metrics', body)
            ets_put(table, 'metrics_at', timestamp())
            eng = if (body == nil) { nil } else { json_decode(to_string(body)) }
            remember_engine_speed(opts, eng)
            eng
        }
    }
}

# SWARM_CODE_ENGINE_METRICS=0 skips the call entirely — the line then shows
# context and the agent's own speed, which is all that is true without the
# engine.
fun fetch_engine_metrics(opts) {
    if (getenv("SWARM_CODE_ENGINE_METRICS") == "0") { nil }
    else {
        url = metrics_url_for(endpoint_of(opts))
        refused = Config.endpoint_refusal(url)
        if (refused != nil) { nil }
        else {
            # A metrics endpoint that hangs must not hang the turn.
            r = http_request(url, %{method: "GET", timeout_ms: 1000})
            if (is_map(r) == 'true' && map_get(r, 'status') == 200) { map_get(r, 'body') }
            else { nil }
        }
    }
}

fun metrics_table(opts) { map_get(opts, 'llm_stats_table') }

fun endpoint_of(opts) {
    e = map_get(opts, 'endpoint')
    if (e == nil) { "" } else { to_string(e) }
}

# http://host:8124/v1/chat/completions → http://host:8124/metrics
# http://host:8124/v1 → http://host:8124/metrics (SWARM_CODE_ENDPOINT is often the
# bare base: the srt1-r2 agents asked for /v1/metrics, got a 404 and never saw
# the engine's speed)
fun metrics_url_for(u) {
    k = string_index_of(u, "/v1/")
    if (k >= 0) { string_sub(u, 0, k) ++ "/metrics" }
    else { if (string_ends_with(u, "/v1") == 'true') { string_sub(u, 0, string_length(u) - 3) ++ "/metrics" }
    else { u ++ "/metrics" }}
}

# The numbers live at hardware.tok_s and live.waiting on a strata server. A
# vLLM server answers /metrics with Prometheus text, which json_decode rejects,
# so these return nil and the line simply omits them.
fun eng_tok_s(eng) {
    if (eng == nil) { nil }
    else {
        hw = map_get(eng, 'hardware')
        if (hw == nil) { nil } else { to_int_or_nil(map_get(hw, 'tok_s')) }
    }
}

fun eng_waiting(eng) {
    if (eng == nil) { nil }
    else {
        live = map_get(eng, 'live')
        if (live == nil) { nil } else { to_int_or_nil(map_get(live, 'waiting')) }
    }
}

fun engine_max_context(eng) {
    if (eng == nil) { nil }
    else {
        e = map_get(eng, 'engine')
        if (e == nil) { nil }
        else {
            m = to_int_or_nil(map_get(e, 'max_context'))
            if (m != nil && m > 0) { m } else { nil }
        }
    }
}

# The speed the line showed on its previous fetch, so a drop reads as
# "(was 40)" instead of a bare number.
fun engine_prev_tok_s(opts) {
    table = metrics_table(opts)
    if (table == nil) { nil }
    else {
        v = ets_get(table, 'engine_tok_s_prev')
        if (v == nil) { nil } else { to_int_or_nil(v) }
    }
}

fun remember_engine_speed(opts, eng) {
    table = metrics_table(opts)
    cur = eng_tok_s(eng)
    if (table == nil || cur == nil) { 'ok' }
    else { ets_put(table, 'engine_tok_s_prev', cur) }
}

# A JSON null is nil and a float is a float; to_int on either must not trap.
fun to_int_or_nil(v) {
    if (v == nil) { nil }
    else { to_int(v) }
}

fun last_completion_tokens(opts) {
    table = map_get(opts, 'llm_stats_table')
    if (table == nil) { nil } else { to_int_or_nil(ets_get(table, 'completion_tokens')) }
}

fun last_latency_ms(opts) {
    table = map_get(opts, 'llm_stats_table')
    if (table == nil) { nil } else { to_int_or_nil(ets_get(table, 'last_latency_ms')) }
}

# ------------------------------------------------------------
# Context budget — the ONE definition (Agent's compaction trigger and the
# context meter above both use it; agent.sw imports llm.sw, not the reverse).
# ------------------------------------------------------------
# budget = window − output reserve − compaction buffer. The reserve (16384,
# Kimi's max output) and buffer (52000) defaults are sized for a 262K window;
# subtracted from a small one they drove the budget NEGATIVE — at
# SWARM_CODE_MAX_TOKENS=32768 it was −35,616, so every step read "context at
# ~1197 / -35616 tokens, compacting" and paid a summarizer call. Each is now
# capped at a quarter of the window (explicit env values too), so the budget
# is always at least half the window: 8K→4096, 32K→16384, 128K→81920,
# 262K→193760 (unchanged). Floor of 1 for a degenerate window.
fun context_window_tokens() { parse_env_int_local("SWARM_CODE_MAX_TOKENS", 262144) }

fun context_budget_tokens() {
    budget_for_window(context_window_tokens(),
                      parse_env_int_local("SWARM_CODE_OUTPUT_RESERVE", 16384),
                      parse_env_int_local("SWARM_CODE_COMPACT_BUFFER", 52000))
}

fun budget_for_window(window, reserve_cfg, buffer_cfg) {
    quarter = window / 4
    reserve = if (reserve_cfg < quarter) { reserve_cfg } else { quarter }
    buffer = if (buffer_cfg < quarter) { buffer_cfg } else { quarter }
    b = window - reserve - buffer
    if (b < 1) { 1 } else { b }
}

# The compaction ceiling in TOKENS — the one number the backstop fires on
# and the status meter reads against. SWARM_CODE_COMPACT_AT reads two
# ways, matching the plan's wording for this trigger (a hard ceiling,
# for example 200k; the ceiling lowered to 30k): a value over 100 is an
# absolute token count, capped at the budget so it can never sit above
# what the size guard already trims; a value of 1..100 is a percent of
# the budget. Unset, empty, or unparsable is 150k tokens (capped at the
# budget): the model compacts itself well before it. An absolute ceiling
# under 100 tokens is meaningless, so the percent band owns 1..100.
fun compaction_ceiling(budget) {
    ceiling_from_setting(getenv("SWARM_CODE_COMPACT_AT"), budget)
}

# The pure rule, so a test can exercise the token-vs-percent split without
# touching the process env. raw is the env string or nil.
fun DEFAULT_CEILING() { 150000 }

fun default_ceiling(budget) { if (DEFAULT_CEILING() > budget) { budget } else { DEFAULT_CEILING() } }

fun ceiling_from_setting(raw, budget) {
    if (raw == nil) { default_ceiling(budget) }
    else {
        n = parse_positive_int_local(raw, 0, 0, 'false')
        if (n < 1) { default_ceiling(budget) }
        else { if (n > 100) { if (n > budget) { budget } else { n } }
        else { (budget * n) / 100 }}
    }
}

# Estimate token count from char count (≈4 chars/token) for use on
# the first turn before the server has reported usage. Multimodal
# content lists are skipped (images aren't text-counted).
fun rough_token_estimate(msgs, acc) {
    if (length(msgs) == 0) { acc / 4 }
    else {
        m = hd(msgs)
        c = map_get(m, 'content')
        n_chars = if (c == nil) { 0 }
                  else { if (is_list(c) == 'true') { 0 }
                  else { string_length(to_string(c)) }}
        rough_token_estimate(tl(msgs), acc + n_chars)
    }
}

fun fmt_k(n) {
    if (n < 1000) { to_string(n) }
    else { to_string(n / 1000) ++ "k" }
}

# Local env-int parser — duplicated from agent.sw to keep llm.sw
# free of agent.sw dependencies (agent imports llm, so the reverse
# would be a cycle).
fun parse_env_int_local(name, fallback) {
    env = getenv(name)
    if (env == nil) { fallback }
    else {
        parsed = parse_positive_int_local(env, 0, 0, 'false')
        if (parsed < 0) { fallback } else { parsed }
    }
}

fun parse_positive_int_local(s, i, acc, saw_digit) {
    if (i >= string_length(s)) {
        if (saw_digit == 'true') { acc } else { 0 - 1 }
    } else {
        ch = string_sub(s, i, 1)
        d = if (ch == "0") { 0 } else { if (ch == "1") { 1 }
            else { if (ch == "2") { 2 } else { if (ch == "3") { 3 }
            else { if (ch == "4") { 4 } else { if (ch == "5") { 5 }
            else { if (ch == "6") { 6 } else { if (ch == "7") { 7 }
            else { if (ch == "8") { 8 } else { if (ch == "9") { 9 }
            else { 0 - 1 }}}}}}}}}}
        if (d < 0) {
            if (saw_digit == 'true') { acc } else { 0 - 1 }
        } else {
            parse_positive_int_local(s, i + 1, acc * 10 + d, 'true')
        }
    }
}

# True when the only content the model produced is the C-side truncation
# marker — a reasoning-only turn that hit max_tokens. Lets the recovery
# surface the reasoning instead of showing a near-blank turn.
fun is_truncation_marker_only(prose) {
    t = string_trim(to_string(prose))
    marker = "[Response truncated at max_tokens"
    if (string_contains(t, marker) == 'false') { 'false' }
    else {
        before = string_before_first(t, marker)
        if (string_length(string_trim(before)) == 0) { 'true' } else { 'false' }
    }
}

# inband mode fallback: pull the text block out of a multimodal
# content list. Images are dropped silently — inband protocol
# (Gemma 4 in-band tool calls) is text-only.
fun extract_text_block(content_list) {
    if (length(content_list) == 0) { "" }
    else {
        b = hd(content_list)
        if (map_get(b, 'type') == "text") { to_string(map_get(b, 'text')) }
        else { extract_text_block(tl(content_list)) }
    }
}

fun native_req(base, opts) {
    mcp_schemas = map_get(opts, 'mcp_schemas')
    builtins = ToolSchemas.all_schemas()
    tools = if (mcp_schemas == nil) { builtins }
            else { if (length(mcp_schemas) == 0) { builtins }
            else { builtins ++ mcp_schemas }}
    a = map_put(base, 'tools', tools)
    b = map_put(a, 'tool_choice', "auto")
    c = map_put(b, 'stream', 'true')
    map_put(c, 'stream_options', %{include_usage: 'true'})
}

fun inband_req(base) {
    a = map_put(base, 'stream', 'true')
    map_put(a, 'stream_options', %{include_usage: 'true'})
}

# ------------------------------------------------------------
# History → OpenAI native wire shape. Assistant messages with
# tool_calls re-emit them as a structured `tool_calls` array; tool
# results become role:"tool" messages with their tool_call_id intact.
# This is the lossless roundtrip — what the server sent us, we send
# back, with no text parsing in between.
# ------------------------------------------------------------
fun messages_to_api_native(messages, acc) {
    if (length(messages) == 0) { acc }
    else {
        msg = hd(messages)
        api_msg = one_msg_native(msg)
        messages_to_api_native(tl(messages), list_append(acc, api_msg))
    }
}

fun one_msg_native(msg) {
    role = map_get(msg, 'role')
    if (role == 'system') {
        %{role: "system", content: to_string(map_get(msg, 'content'))}
    }
    else { if (role == 'user') {
        # User content may have been transformed by inject_attachments
        # into a list of multimodal content blocks. Pass it through so
        # the wire format is [{type:"image_url", …}, {type:"text", …}].
        # Plain string content stays a string.
        c = map_get(msg, 'content')
        if (is_list(c) == 'true') { %{role: "user", content: c} }
        else { %{role: "user", content: to_string(c)} }
    }
    else { if (role == 'assistant') {
        build_api_assistant_native(msg)
    }
    else { if (role == 'tool') {
        tcid = map_get(msg, 'tool_call_id')
        %{
            role: "tool",
            tool_call_id: if (tcid == nil) { "" } else { to_string(tcid) },
            content: to_string(map_get(msg, 'content'))
        }
    }
    else {
        %{role: to_string(role), content: to_string(map_get(msg, 'content'))}
    }}}}
}

fun build_api_assistant_native(msg) {
    content = map_get(msg, 'content')
    tool_calls = map_get(msg, 'tool_calls')
    content_str = if (content == nil) { "" } else { to_string(content) }
    has_tcs = if (tool_calls == nil) { 'false' }
              else { if (length(tool_calls) == 0) { 'false' } else { 'true' }}
    if (has_tcs == 'false') {
        %{role: "assistant", content: content_str}
    } else {
        api_tcs = tool_calls_to_api(tool_calls, [])
        # Kimi K2 thinking-mode requires reasoning_content on any
        # assistant message carrying tool_calls. Round-trip stored
        # reasoning when we have it; otherwise stamp a short placeholder.
        reasoning = map_get(msg, 'reasoning')
        rc = if (reasoning == nil) { "Executing tool call." }
             else {
                 rs = to_string(reasoning)
                 if (string_length(rs) == 0) { "Executing tool call." } else { rs }
             }
        %{
            role: "assistant",
            content: content_str,
            reasoning_content: rc,
            tool_calls: api_tcs
        }
    }
}

fun tool_calls_to_api(tcs, acc) {
    if (length(tcs) == 0) { acc }
    else {
        tc = hd(tcs)
        api_tc = %{
            id: to_string(map_get(tc, 'id')),
            type: "function",
            function: %{
                name: to_string(map_get(tc, 'name')),
                arguments: to_string(map_get(tc, 'arguments'))
            }
        }
        tool_calls_to_api(tl(tcs), list_append(acc, api_tc))
    }
}

# ------------------------------------------------------------
# History → inband wire shape. Inband servers don't understand
# OpenAI's structured tool_calls field, so assistant messages get
# re-flattened: prose followed by `\ncall:NAME{json}` markers
# reconstructed from the stored tool_calls. Tool results flatten
# back to user-role messages wrapped in <tool_result>…</tool_result>
# the way Gemma-style models expect.
# ------------------------------------------------------------
fun messages_to_api_inband(messages, acc) {
    if (length(messages) == 0) { acc }
    else {
        msg = hd(messages)
        api_msg = one_msg_inband(msg)
        messages_to_api_inband(tl(messages), list_append(acc, api_msg))
    }
}

fun one_msg_inband(msg) {
    role = map_get(msg, 'role')
    if (role == 'system') {
        %{role: "system", content: to_string(map_get(msg, 'content'))}
    }
    else { if (role == 'user') {
        # Inband mode is text-only (Gemma 4 in-band tool protocol can't
        # carry images). If content is a multimodal list, flatten to
        # just the text block — images are silently dropped. Use a
        # vision-capable profile (kimi) if you need image input.
        c = map_get(msg, 'content')
        text_only = if (is_list(c) == 'true') { extract_text_block(c) }
                    else { to_string(c) }
        %{role: "user", content: text_only}
    }
    else { if (role == 'assistant') {
        %{role: "assistant", content: inband_assistant_text(msg)}
    }
    else { if (role == 'tool') {
        %{
            role: "user",
            content: "<tool_result>\n" ++ to_string(map_get(msg, 'content')) ++ "\n</tool_result>"
        }
    }
    else {
        %{role: to_string(role), content: to_string(map_get(msg, 'content'))}
    }}}}
}

# Rebuild the inband assistant string from stored content + tool_calls.
# This is the canonical form an inband model would have emitted.
fun inband_assistant_text(msg) {
    content = map_get(msg, 'content')
    tool_calls = map_get(msg, 'tool_calls')
    base = if (content == nil) { "" } else { to_string(content) }
    if (tool_calls == nil) { base }
    else { if (length(tool_calls) == 0) { base }
    else {
        appended = inband_tc_loop(tool_calls, "")
        if (string_length(base) == 0) {
            # Trim the leading "\n" — no prose to separate from.
            if (string_length(appended) > 0 && string_sub(appended, 0, 1) == "\n") {
                string_sub(appended, 1, string_length(appended) - 1)
            } else { appended }
        } else { base ++ appended }
    }}
}

fun inband_tc_loop(tcs, acc) {
    if (length(tcs) == 0) { acc }
    else {
        tc = hd(tcs)
        line = "\ncall:" ++ to_string(map_get(tc, 'name')) ++
               to_string(map_get(tc, 'arguments'))
        inband_tc_loop(tl(tcs), acc ++ line)
    }
}

# ============================================================
# chat_with_providers — try each provider in order, falling back on nil
# ============================================================
# providers is a list of maps: [{endpoint, model, api_key, tool_format}, ...]
# idx is the current provider index (0-based).
# Builds per-provider opts by overlaying provider fields onto base opts,
# then calls chat_native_retry/chat_inband_retry. On nil, advances to idx+1.
fun chat_with_providers(messages, opts, providers, idx) {
    plen = length(providers)
    if (idx >= plen) {
        diag(opts, "  " ++ UI.warn_text("✗ all " ++ to_string(plen) ++ " providers failed"))
        nil
    } else {
        p = nth_safe(providers, idx)
        p_ep  = map_get(p, 'endpoint')
        p_mod = map_get(p, 'model')
        p_key = map_get(p, 'api_key')
        p_tf  = map_get(p, 'tool_format')
        p_opts0 = if (p_ep  != nil) { map_put(opts,   'endpoint',    to_string(p_ep))  } else { opts   }
        p_opts1 = if (p_mod != nil) { map_put(p_opts0, 'model',       to_string(p_mod)) } else { p_opts0 }
        p_opts2 = if (p_key != nil) { map_put(p_opts1, 'api_key',     to_string(p_key)) } else { p_opts1 }
        p_opts3 = if (p_tf  != nil) {
                      tfs = to_string(p_tf)
                      tf_atom = if (tfs == "native") { 'native' } else { 'inband' }
                      map_put(p_opts2, 'tool_format', tf_atom)
                  } else { p_opts2 }
        # Show which provider we are trying (1-based display)
        ep_display = if (p_ep != nil) { to_string(p_ep) } else { to_string(map_get(opts, 'endpoint')) }
        if (idx > 0) {
            print("  " ++ UI.dim_text("↳ provider " ++ to_string(idx + 1) ++ "/" ++ to_string(plen) ++ ": " ++ ep_display))
        }
        eff = apply_override(p_opts3)
        tf = map_get(eff, 'tool_format')
        result = if (tf == 'native') { chat_native_retry(messages, eff, 0) }
                 else { chat_inband_retry(messages, eff, 0) }
        if (result == nil) {
            chat_with_providers(messages, opts, providers, idx + 1)
        } else {
            result
        }
    }
}

# ============================================================
# chat — public entry, dispatches on tool_format
# ============================================================
fun chat(messages, opts) {
    providers = map_get(opts, 'providers')
    if (providers != nil && length(providers) > 0) {
        chat_with_providers(messages, opts, providers, 0)
    } else {
        eff = apply_override(opts)
        model = map_get(eff, 'model')
        Hooks.run_pre_llm(model, length(messages), eff)
        start_ms = timestamp()
        tool_format = map_get(eff, 'tool_format')
        result = if (tool_format == 'native') {
            chat_native_retry(messages, eff, 0)
        } else {
            chat_inband_retry(messages, eff, 0)
        }
        latency = timestamp() - start_ms
        tokens = if (result == nil) { 0 }
                 else {
                     table = map_get(eff, 'llm_stats_table')
                     tt = if (table == nil) { nil } else { ets_get(table, 'total_tokens') }
                     if (tt == nil) { 0 } else { tt }
                 }
        Hooks.run_post_llm(model, tokens, latency, eff)
        result
    }
}

# ------------------------------------------------------------
# Retry on transient failures (5xx, dropped connection, half-decoded
# body). User-interrupted streams (ESC) are NOT retried — record_fail
# marks them and chat_*_retry honors that.
# ------------------------------------------------------------
fun record_fail(opts, reason) {
    table = map_get(opts, 'llm_stats_table')
    if (table == nil) { 'ok' }
    else { ets_put(table, 'fail_reason', reason) }
}

fun last_fail(opts) {
    table = map_get(opts, 'llm_stats_table')
    if (table == nil) { nil } else { ets_get(table, 'fail_reason') }
}

# The server's message for the last FATAL rejection ("" when none) — lets the
# agent tell "the context is too long" (recoverable: compact and retry) from
# any other 4xx.
fun record_fail_detail(opts, msg) {
    table = map_get(opts, 'llm_stats_table')
    if (table == nil) { 'ok' }
    else { ets_put(table, 'fail_detail', to_string(msg)) }
}

fun last_fail_detail(opts) {
    table = map_get(opts, 'llm_stats_table')
    v = if (table == nil) { nil } else { ets_get(table, 'fail_detail') }
    if (v == nil) { "" } else { v }
}

# Did the last fatal rejection say the prompt exceeds the model's context?
fun last_fail_context_overflow(opts) {
    if (last_fail(opts) != 'fatal') { 'false' }
    else { is_context_overflow_msg(last_fail_detail(opts)) }
}

# Wording used by OpenAI-compatible servers (OpenAI / vLLM "maximum context
# length", "context_length_exceeded"), Anthropic ("prompt is too long"),
# llama.cpp ("exceeds the available context size") and others.
fun is_context_overflow_msg(msg) {
    low = string_lower(to_string(msg))
    if (string_contains(low, "maximum context length") == 'true') { 'true' }
    else { if (string_contains(low, "context_length_exceeded") == 'true') { 'true' }
    else { if (string_contains(low, "too many tokens") == 'true') { 'true' }
    else { if (string_contains(low, "prompt is too long") == 'true') { 'true' }
    else { if (string_contains(low, "exceeds the available context size") == 'true') { 'true' }
    else { if (string_contains(low, "context window") == 'true' &&
               string_contains(low, "exceed") == 'true') { 'true' }
    else { 'false' }}}}}}
}

fun retry_delay_ms(attempt) {
    base = if (attempt == 0) { 1000 }
           else { if (attempt == 1) { 2000 }
           else { if (attempt == 2) { 4000 }
           else { 8000 }}}
    # Deterministic pseudo-jitter: 0..400ms range keyed on attempt number.
    # Provides reproducible spread without needing a PRNG — each attempt
    # gets a fixed offset so a fleet of agents retrying attempt 0 all at
    # the same ms won't collide on a single delay value.
    jitter = (attempt * 7919 + 3571) % 401
    base + jitter
}

fun max_chat_retries() { 3 }

fun chat_native_retry(messages, opts, attempt) {
    result = chat_native(messages, opts)
    if (result != nil) { result }
    else {
        # A user interrupt (ESC) is NOT retried: the C stream returns a
        # NON-nil partial response (carrying a "[Request interrupted by user]"
        # marker), so we never reach this nil branch on interrupt — only a
        # genuine failure (nil) does. (The old `last_fail == "interrupted"`
        # guard here was dead code: record_fail is never called with that value.)
        #
        # F1: a FATAL request error (4xx / parse-error body / structured error
        # object) must NOT be retried — re-sending the byte-identical poisoned
        # body just re-fails 4× then dies. chat_native already surfaced it; stop
        # here and let the agent layer recover (drop the failing turn). The
        # fallback endpoint is still worth one shot (different server may accept).
        if (last_fail(opts) == 'fatal') {
            fb = map_get(opts, 'fallback_endpoint')
            if (fb != nil) {
                print("  [llm] request rejected — trying fallback endpoint once...")
                fb_key   = map_get(opts, 'fallback_key')
                fb_model = map_get(opts, 'fallback_model')
                fb_tf    = map_get(opts, 'fallback_tool_format')
                fb_opts  = map_put(opts, 'endpoint', to_string(fb))
                fb_opts2 = if (fb_model != nil) { map_put(fb_opts,  'model',       to_string(fb_model)) } else { fb_opts  }
                fb_opts3 = if (fb_key   != nil) { map_put(fb_opts2, 'api_key',     to_string(fb_key))   } else { fb_opts2 }
                fb_opts4 = if (fb_tf    != nil) { map_put(fb_opts3, 'tool_format', fb_tf)               } else { fb_opts3 }
                fb_format = map_get(fb_opts4, 'tool_format')
                if (fb_format == 'inband') { chat_inband(messages, fb_opts4) }
                else { chat_native(messages, fb_opts4) }
            } else { nil }
        } else { if (attempt >= max_chat_retries()) {
            fb = map_get(opts, 'fallback_endpoint')
            if (fb != nil) {
                print("  [llm] retrying on fallback endpoint...")
                fb_key   = map_get(opts, 'fallback_key')
                fb_model = map_get(opts, 'fallback_model')
                fb_tf    = map_get(opts, 'fallback_tool_format')
                fb_opts  = map_put(opts, 'endpoint', to_string(fb))
                fb_opts2 = if (fb_model != nil) { map_put(fb_opts,  'model',       to_string(fb_model)) } else { fb_opts  }
                fb_opts3 = if (fb_key   != nil) { map_put(fb_opts2, 'api_key',     to_string(fb_key))   } else { fb_opts2 }
                fb_opts4 = if (fb_tf    != nil) { map_put(fb_opts3, 'tool_format', fb_tf)               } else { fb_opts3 }
                # Re-dispatch through chat_native/chat_inband based on the fallback's tool_format,
                # not the primary's — prevents sending a native request to an inband endpoint.
                fb_format = map_get(fb_opts4, 'tool_format')
                if (fb_format == 'inband') { chat_inband(messages, fb_opts4) }
                else { chat_native(messages, fb_opts4) }
            } else {
                diag(opts, "  " ++ UI.err_text("✗ llm call failed after " ++
                      to_string(max_chat_retries() + 1) ++ " attempts"))
                nil
            }
        } else {
            # Honor a server-supplied Retry-After (429/503) when it's longer
            # than our backoff; otherwise use the exponential schedule.
            ra = last_retry_after(opts)
            base_d = retry_delay_ms(attempt)
            d = if (ra > base_d) { ra } else { base_d }
            diag(opts, "  " ++ UI.warn_text("↻ llm call failed (transient) — retrying in " ++
                  to_string(d / 1000) ++ "s (attempt " ++
                  to_string(attempt + 2) ++ "/" ++
                  to_string(max_chat_retries() + 1) ++ ")"))
            sleep(d)
            chat_native_retry(messages, opts, attempt + 1)
        }}
    }
}

fun chat_inband_retry(messages, opts, attempt) {
    result = chat_inband(messages, opts)
    # F1: a FATAL request error (4xx / parse-error body) must not be retried.
    # chat_inband already surfaced it; never re-send the identical poisoned body.
    fatal = if (result == nil && last_fail(opts) == 'fatal') { 'true' } else { 'false' }
    needs_retry = if (fatal == 'true') { 'false' }
                  else { if (result == nil) { 'true' }
                  else {
                      content = to_string(map_get(result, 'content'))
                      is_transport_truncated(content)
                  }}
    if (fatal == 'true') {
        # Fatal — try the fallback endpoint once (a different server may
        # accept), else surface nil to the agent layer for turn-drop recovery.
        fb = map_get(opts, 'fallback_endpoint')
        if (fb != nil) {
            print("  [llm] request rejected — trying fallback endpoint once...")
            fb_key   = map_get(opts, 'fallback_key')
            fb_model = map_get(opts, 'fallback_model')
            fb_tf    = map_get(opts, 'fallback_tool_format')
            fb_opts  = map_put(opts, 'endpoint', to_string(fb))
            fb_opts2 = if (fb_model != nil) { map_put(fb_opts,  'model',       to_string(fb_model)) } else { fb_opts  }
            fb_opts3 = if (fb_key   != nil) { map_put(fb_opts2, 'api_key',     to_string(fb_key))   } else { fb_opts2 }
            fb_opts4 = if (fb_tf    != nil) { map_put(fb_opts3, 'tool_format', fb_tf)               } else { fb_opts3 }
            fb_format = map_get(fb_opts4, 'tool_format')
            if (fb_format == 'native') { chat_native(messages, fb_opts4) }
            else { chat_inband(messages, fb_opts4) }
        } else { nil }
    } else { if (needs_retry == 'true' && attempt < max_chat_retries()) {
        ra = last_retry_after(opts)
        base_d = retry_delay_ms(attempt)
        d = if (ra > base_d) { ra } else { base_d }
        print("")
        diag(opts, "  " ++ UI.warn_text("↻ transport failure — retrying in " ++
              to_string(d / 1000) ++ "s (attempt " ++
              to_string(attempt + 2) ++ "/" ++
              to_string(max_chat_retries() + 1) ++ ")"))
        sleep(d)
        chat_inband_retry(messages, opts, attempt + 1)
    } else {
        if (needs_retry == 'true') {
            fb = map_get(opts, 'fallback_endpoint')
            if (fb != nil) {
                print("  [llm] retrying on fallback endpoint...")
                fb_key   = map_get(opts, 'fallback_key')
                fb_model = map_get(opts, 'fallback_model')
                fb_tf    = map_get(opts, 'fallback_tool_format')
                fb_opts  = map_put(opts, 'endpoint', to_string(fb))
                fb_opts2 = if (fb_model != nil) { map_put(fb_opts,  'model',       to_string(fb_model)) } else { fb_opts  }
                fb_opts3 = if (fb_key   != nil) { map_put(fb_opts2, 'api_key',     to_string(fb_key))   } else { fb_opts2 }
                fb_opts4 = if (fb_tf    != nil) { map_put(fb_opts3, 'tool_format', fb_tf)               } else { fb_opts3 }
                fb_format = map_get(fb_opts4, 'tool_format')
                if (fb_format == 'native') { chat_native(messages, fb_opts4) }
                else { chat_inband(messages, fb_opts4) }
            } else { result }
        } else { result }
    }}
}

fun is_transport_truncated(content) {
    if (string_contains(content, "[Response cut off by transport timeout") == 'true') { 'true' }
    else { 'false' }
}

# unwrap_stream — http_post_stream returns {'ok', json_str} or {'error, reason}.
# Old swarmrt returned a bare string; new builds return a 2-tuple.
# This helper normalises both forms to a bare JSON string (or nil on error).
# Kept for chat_for_subagent (which doesn't classify); the main paths use
# classify_stream/3 below so they can distinguish fatal vs transient failures.
fun unwrap_stream(raw) {
    if (raw == nil) { nil }
    else {
        tag = elem(raw, 0)
        if (tag == 'ok') { elem(raw, 1) }
        else {
            # Error tuple. Current contract: {'error, status_int, body}. elem(raw,1)
            # is the STATUS code, elem(raw,2) the body — log the BODY (the useful
            # part), prefixed with the status, not the bare status int.
            status = elem(raw, 1)
            body = elem(raw, 2)
            if (status == nil) { raw }
            else {
                detail = if (body != nil) { "HTTP " ++ to_string(status) ++ ": " ++ to_string(body) }
                         else { "HTTP " ++ to_string(status) }
                Log.llm_error("stream error", detail)
                nil
            }
        }
    }
}

# ============================================================
# F1 — classify the HTTP stream result (CROSS-SLICE CONTRACT)
# ============================================================
# The streaming builtin (threaded through slice C) returns one of:
#   {'ok',    body_string}              — success
#   {'error, status_int, body_string}  — failure; status_int is the HTTP
#                                        code, or 0 for connection-refused /
#                                        timeout / no-response.
# classify_stream/1 normalises BOTH that shape AND the legacy shapes
# ({'ok,body} / {'error,reason} / bare-string / nil) into a 3-way tag:
#   {'ok',        body}        — proceed
#   {'fatal',     status, msg} — DO NOT retry (4xx, esp 400, or a body that
#                               is not parseable JSON). Re-sending the same
#                               body would just re-fail; surface it.
#   {'transient', status, msg} — backoff-retry (status 0 / 408 / 429 / 5xx,
#                               or an unclassifiable/legacy failure).
# A bare nil (oldest runtime, no tagged tuples) is treated as transient but
# bounded by max_chat_retries() — the safe fallback the contract requires.
fun classify_stream(raw) {
    if (raw == nil) { {'transient', 0, "no response"} }
    else {
        tag = elem(raw, 0)
        if (tag == 'ok') {
            body = elem(raw, 1)
            # A present-but-unparseable body is a FATAL request error (a 400
            # error page, an HTML 502 from a proxy mislabeled 'ok, …): retrying
            # the identical body can't fix it. Empty/nil body → transient.
            if (body == nil) { {'transient', 0, "empty ok body"} }
            else { if (json_decode(to_string(body)) == nil) {
                {'fatal', 200, "response body was not valid JSON"}
            } else { {'ok', to_string(body)} }}
        } else {
            # Error tuple. New shape: {'error, status, body}. Legacy: {'error, reason}.
            second = elem(raw, 1)
            third  = elem(raw, 2)
            if (second == nil) {
                # Not a tagged tuple at all — bare JSON string from an old
                # runtime. Re-classify it as if it had been {'ok', raw}.
                if (json_decode(to_string(raw)) == nil) {
                    {'fatal', 200, "response body was not valid JSON"}
                } else { {'ok', to_string(raw)} }
            } else { if (third == nil) {
                # Legacy {'error, reason} — no status available. Treat as
                # transient (bounded by the retry cap) per the safe fallback.
                {'transient', 0, to_string(second)}
            } else {
                status = to_int_safe(second)
                msg = to_string(third)
                if (is_transient_status(status) == 'true') {
                    {'transient', status, msg}
                } else {
                    {'fatal', status, msg}
                }
            }}
        }
    }
}

# Coerce a possibly-string/possibly-int status to an int. 0 on garbage.
fun to_int_safe(v) {
    if (v == nil) { 0 }
    else {
        s = to_string(v)
        n = parse_positive_int_local(s, 0, 0, 'false')
        if (n < 0) { 0 } else { n }
    }
}

# Transient = retry-worthy: connection-level (0), request-timeout (408),
# rate-limit (429), or any 5xx. Everything else (4xx, esp 400) is fatal.
fun is_transient_status(status) {
    if (status == 0) { 'true' }
    else { if (status == 408) { 'true' }
    else { if (status == 429) { 'true' }
    else { if (status >= 500 && status <= 599) { 'true' }
    else { 'false' }}}}
}

# Parse a Retry-After hint (seconds) embedded in the error body by the C
# stream as `retry-after: N` (case-insensitive-ish, we lower first). Returns
# milliseconds, or 0 when absent. Honored by chat_native_retry for 429/503.
fun parse_retry_after_ms(msg) {
    low = string_lower(to_string(msg))
    marker = "retry-after:"
    if (string_contains(low, marker) == 'false') { 0 }
    else {
        tail = string_after_first(low, marker)
        secs = parse_leading_int(string_trim(tail), 0, 0, 'false')
        if (secs <= 0) { 0 } else { secs * 1000 }
    }
}

# Prefix-aware leading-int parser: stops at the first non-digit. Used for
# Retry-After where the value may be followed by other text.
fun parse_leading_int(s, i, acc, saw) {
    if (i >= string_length(s)) { if (saw == 'true') { acc } else { 0 } }
    else {
        ch = string_sub(s, i, 1)
        d = if (ch == "0") { 0 } else { if (ch == "1") { 1 }
            else { if (ch == "2") { 2 } else { if (ch == "3") { 3 }
            else { if (ch == "4") { 4 } else { if (ch == "5") { 5 }
            else { if (ch == "6") { 6 } else { if (ch == "7") { 7 }
            else { if (ch == "8") { 8 } else { if (ch == "9") { 9 }
            else { 0 - 1 }}}}}}}}}}
        if (d < 0) { if (saw == 'true') { acc } else { 0 } }
        else { parse_leading_int(s, i + 1, acc * 10 + d, 'true') }
    }
}

# Substring after the first occurrence of marker ("" if not present).
fun string_after_first(s, marker) {
    if (string_contains(s, marker) == 'false') { "" }
    else {
        sentinel = "\x01\x02SWAFTER\x02\x01"
        replaced = string_replace(s, marker, sentinel)
        parts = string_split(replaced, sentinel)
        if (length(parts) < 2) { "" } else { hd(tl(parts)) }
    }
}

# Stash/read a pending Retry-After delay (ms) on the stats table so the
# retry loop can honor it without re-plumbing return shapes.
fun record_retry_after(opts, ms) {
    table = map_get(opts, 'llm_stats_table')
    if (table == nil) { 'ok' } else { ets_put(table, 'retry_after_ms', ms) }
}

fun last_retry_after(opts) {
    table = map_get(opts, 'llm_stats_table')
    if (table == nil) { 0 }
    else {
        v = ets_get(table, 'retry_after_ms')
        if (v == nil) { 0 } else { v }
    }
}

# ============================================================
# Live-wait feedback — turn the silent TTFT spinner into a real signal
# ============================================================
# The swarmrt C runtime owns the terminal line during http_post_stream
# (spinner + streamed tokens land there). The only window sw controls is
# BEFORE that call, so we print one dim-grey status line stating the
# request size and, when we have it, the speed learned from the PREVIOUS
# turn (latency + completion_tokens already live in llm_stats_table).
# No disk read, no C-runtime change. First turn degrades to a size-only
# line — still strictly more than a blank spinner.
fun wait_hint(opts, body_chars, model) {
    table = map_get(opts, 'llm_stats_table')
    kb = body_chars / 1024
    base = "↑ " ++ to_string(model) ++ " · " ++
           to_string(kb) ++ " KB request"
    txt = if (table == nil) { base ++ " · waiting for first token…" }
           else {
        last_ms = ets_get(table, 'last_latency_ms')
        last_ct = ets_get(table, 'last_completion_tokens')
        if (last_ms == nil || last_ct == nil || last_ms == 0 || last_ct == 0) {
            base ++ " · waiting for first token…"
        } else {
            # tok/s from the prior turn (latency is ms).
            tps = (last_ct * 1000) / last_ms
            if (tps == 0) {
                # sub-1 tok/s turn — show the warning without a bogus "~0 tok/s".
                base ++ " · slow model, this can take a while"
            } else {
                slow = if (tps < 40) { " · slow model, this can take a while" } else { "" }
                base ++ " · ~" ++ to_string(tps) ++ " tok/s last turn" ++ slow
            }
        }
    }
    # Clip to one terminal row: routed mode prints this via print_inline and
    # overwrites it with \r\e[K — a WRAPPED hint would leave its first row as
    # permanent residue above the response on narrow terminals.
    max_txt = UI.term_width() - 4
    clipped = if (max_txt < 12) { txt }
              else { if (string_length(txt) <= max_txt) { txt }
              else { string_sub(txt, 0, max_txt) ++ "…" }}
    "  " ++ UI.dim_text(clipped)
}

# Persist this turn's observed speed so the NEXT wait_hint reflects real
# throughput. completion_tokens may be omitted by some servers on
# truncation — nil-guard skips the update and the prior value stands.
fun record_turn_speed(opts, latency, ct) {
    table = map_get(opts, 'llm_stats_table')
    if (table == nil) { 'ok' }
    else {
        if (latency != nil && latency > 0) { ets_put(table, 'last_latency_ms', latency) }
        if (ct != nil && ct > 0) { ets_put(table, 'last_completion_tokens', ct) }
        'ok'
    }
}

# Operator diagnostics (retries, provider/transport failures). swc has no
# stderr builtin, so these go through print — but stdout is the captured
# RESULT in headless `-p` and the JSON-RPC stream under --mcp-server, so
# suppress there (failure is signalled by exit 1 / the --json status).
# Interactive (TTY) keeps the colored diagnostics.
fun diag(opts, msg) {
    if (map_get(opts, 'headless') == 'true') { 'ok' }
    else { if (map_get(opts, 'execution_context') == "mcp_server") { 'ok' }
    # Wake turns run while the Reader is pinned in read_line — a plain
    # print would scribble over the prompt. print_above wipes the input
    # line, prints, and redraws the prompt below.
    else { if (map_get(opts, 'wake_turn') == 'true') { print_above(msg) }
    else { print(msg) } } }
}

# ============================================================
# Wave-1A — worker-routed streaming (docs/TUI_UX_REVIEW_2026-07-06.md)
# ============================================================
# stream_call replaces the bare 3-arg http_post_stream at the two main
# call sites (chat_native / chat_inband). Three modes:
#
#   routed — interactive main agent: spawn a worker that runs the
#       5-arg http_post_stream (C paints nothing; every content chunk
#       arrives as {'stream_chunk', name, text}, reasoning as
#       {'stream_reason', name, text}, then {'stream_done', name} —
#       tags/arity confirmed against swarmrt_builtins_studio.h
#       _stream_out_send_tagged). THIS process sits in a selective
#       receive and renders INCREMENTALLY (Wave-1B): chunks go through
#       Markdown.stream_feed, which returns a fully-rendered block at
#       each block boundary (blank line / fence toggle-close /
#       heading); the loop clears the ticker line and prints it. A
#       spawned ~1s UI.stream_ticker owns the transient status line
#       (phase-aware: "waiting for first token · N KB sent" before any
#       chunk, "thinking · Nk" during pure-reasoning, "N tok" once
#       content flows — reasoning chunks print NOTHING, they only
#       bump the ETS counter). No post-stream repaint on this path:
#       every block was already rendered by the same Markdown.render
#       the repaint would use. ESC rides the reader watch handshake
#       (mirrors exec_tool_isolated); an inactivity timeout closes
#       prior #19 (hung connection blocked the turn forever). The
#       ticker is stopped + the feed state flushed on EVERY exit path
#       (done / result / interrupt / timeout). Env hatch:
#       SW_STREAM_ROUTED=0 forces the old sync path.
#
#   wake — autonomous wake turns (bg_done / bg_stalled / pulse chains,
#       opts 'wake_turn'='true'): SYNChronous 5-arg call routed to
#       self(), so the C paints nothing while the Reader is pinned in
#       read_line. The queued chunk messages are drained after the
#       call returns; the final output is rendered via print_above by
#       post_stream_render. No worker, no reader watch (the reader is
#       busy in read_line and could not watch anyway).
#
#   sync — headless / subagent / mcp_server / SW_STREAM_ROUTED=0:
#       the classic 3-arg call, byte-identical behaviour to before.
#
# The raw return shape is IDENTICAL in all three modes ({'ok', body} /
# {'error', status, body}) so classify_stream and everything after it
# is untouched.
# ============================================================
fun use_routed_stream(opts) {
    if (getenv("SW_STREAM_ROUTED") == "0") { 'false' }
    else { if (map_get(opts, 'headless') == 'true') { 'false' }
    else { if (map_get(opts, 'is_subagent') == 'true') { 'false' }
    # execution_context is a STRING ("main" / "mcp_server" / "subagent")
    else { if (map_get(opts, 'execution_context') == "mcp_server") { 'false' }
    # Piped/redirected stdout (swarm-code | tee): the ticker's \r\e[K frames
    # and per-block clears would litter the captured bytes — fall back to the
    # sync path, whose spinner is already tty-gated in the C. Wake turns stay
    # routed regardless: they paint nothing mid-stream by design.
    else { if (map_get(opts, 'wake_turn') != 'true' && stdout_is_tty() != 'true') { 'false' }
    # The stream-mode bookkeeping lives on the stats table — without it
    # post_stream_render could not dispatch, so stay sync.
    else { if (map_get(opts, 'llm_stats_table') == nil) { 'false' }
    # Part B renders through the stream_state_table (feed buffers +
    # ticker counters) — without it, stay sync.
    else { if (map_get(opts, 'stream_state_table') == nil) { 'false' }
    else { 'true' }}}}}}}
}

# Network-isolation gate at the point of dial. main.sw's startup check
# only sees the primary endpoint; the fallback, providers[] and
# .profile_override endpoints are chosen later, so every URL the LLM
# layer contacts is re-checked here (Config.endpoint_refusal). Returns
# nil when the URL may be dialed; otherwise prints the reason (diag() is
# silent in headless) and returns it.
fun dial_refusal(url) {
    reason = Config.endpoint_refusal(url)
    if (reason != nil) { eprint("  " ++ UI.warn_text("⚠ " ++ reason)) }
    reason
}

fun stream_call(url, hdrs, body, opts) {
    routed_ok = use_routed_stream(opts)
    # A refused URL surfaces as a FATAL (4xx) failure: never retried; the
    # fallback / next provider still gets its own (gated) attempt.
    if (dial_refusal(url) != nil) {
        {'error', 403, "blocked by network isolation (see above)"}
    } else { if (map_get(opts, 'wake_turn') == 'true' && routed_ok == 'true') {
        wake_sync_stream(url, hdrs, body, opts)
    } else { if (routed_ok == 'true') {
        routed_stream(url, hdrs, body, opts)
    } else {
        record_stream_mode(opts, 'sync', "")
        http_post_stream(url, hdrs, body)
    }}}
}

# Which mode the JUST-COMPLETED stream used + what it painted. Read by
# post_stream_render in the same call frame, so the single-slot ETS
# stash is safe (main's LLM calls never overlap in one process).
fun record_stream_mode(opts, mode, printed) {
    table = map_get(opts, 'llm_stats_table')
    if (table == nil) { 'ok' }
    else {
        ets_put(table, 'stream_mode', mode)
        ets_put(table, 'stream_printed', printed)
        'ok'
    }
}

fun last_stream_mode(opts) {
    table = map_get(opts, 'llm_stats_table')
    if (table == nil) { 'sync' }
    else {
        v = ets_get(table, 'stream_mode')
        if (v == nil) { 'sync' } else { v }
    }
}

# ------------------------------------------------------------
# Routed mode — worker + selective receive in the caller.
# ------------------------------------------------------------
fun routed_stream(url, hdrs, body, opts) {
    # Unique per-dispatch token, mirrored from exec_tool_isolated: it is
    # both the stream NAME (so chunk messages self-identify) and the
    # interrupt/result correlation token. A stale message from an earlier
    # interrupted/timed-out call carries a different token and is dropped.
    token = "llm-" ++ to_string(timestamp()) ++ "-" ++ to_string(random_int(1, 1000000000))
    reader_pid = map_get(opts, 'reader_pid')
    if (reader_pid != nil) { send(reader_pid, {'watch_interrupt', token}) }
    # Wave-1B: incremental block rendering + live ticker. Discard-flush
    # first — resets any feed state a crashed earlier turn left behind
    # (normal exits leave it clean). Ticker start zeroes the tok/think
    # counters and spawns the ~1s frame process.
    tbl = map_get(opts, 'stream_state_table')
    Markdown.stream_flush(tbl)
    UI.stream_ticker_start(tbl)
    # Ticker context: the request size rides the stream table so the
    # pre-first-token frames say what was uploaded ("waiting for first
    # token · 361 KB sent") instead of a dead "0 tok", and the zero-chunk
    # timeout diag below can name it. ticker_start just zeroed the slot.
    if (tbl != nil) {
        req_kb = string_length(body) / 1024
        ets_put(tbl, 'stream_req_kb', req_kb)
        maybe_large_context_hint(opts, tbl, req_kb)
    }
    w = spawn(routed_stream_worker(self(), token, url, hdrs, body))
    idle_ms = Config.llm_timeout_ms(opts)
    r = routed_collect(w, token, tbl, "", idle_ms, timestamp() + idle_ms)
    if (reader_pid != nil) { send(reader_pid, {'stop_watch'}) }
    record_stream_mode(opts, 'routed', elem(r, 1))
    elem(r, 0)
}

fun routed_stream_worker(caller, token, url, hdrs, body) {
    raw = http_post_stream(url, hdrs, body, caller, token)
    send(caller, {'llm_result', token, raw})
}

# ONE-SHOT per session: the live stall pattern is payload-proportional
# (Moonshot-class providers throttle-queue ~360KB requests), so the
# FIRST time a turn's request crosses 300KB, name the fix. The latch
# lives on the stream_state_table — stream_ticker_start never resets it,
# so it survives every later turn of the session. Returns 'shown'/'skip'
# so the once-latch is unit-testable without capturing stdout. Only
# reachable from routed_stream, i.e. interactive main sessions (headless
# / subagent / mcp_server never route) — and diag() re-gates + stays
# print_above-safe on wake turns anyway.
fun maybe_large_context_hint(opts, tbl, kb) {
    if (tbl == nil || kb < 300) { 'skip' }
    else { if (ets_get(tbl, 'large_ctx_hint_shown') == 'true') { 'skip' }
    else {
        ets_put(tbl, 'large_ctx_hint_shown', 'true')
        # The wait_hint was just print_inline'd (no trailing newline) —
        # clear that row so the hint doesn't concatenate onto it; the
        # ticker repaints the cleared row (with the same KB) ~1s later.
        print_inline("\r\e[K")
        diag(opts, "  " ++ UI.dim_text("context is large (" ++ to_string(kb) ++
             " KB/turn) — /compact will speed up turns and reduce provider stalls"))
        'shown'
    }}
}

# The receive loop. SELF-tail-recursive only (swarmrt TCO's nothing
# else). Inactivity window: every arriving message FOR THIS STREAM
# (token-matched) re-arms the deadline to now + idle_ms; stale messages
# from an earlier killed/timed-out call recurse WITHOUT re-arming, so a
# still-draining zombie can never keep a hung new stream alive. There is
# deliberately NO separate total deadline: a healthy long generation
# keeps producing matched chunks and runs to completion (the C-side
# --max-time 1800s is the true backstop) — the old 3x cap killed
# actively-streaming slow-model responses at 15 min and burned
# full-length retries.
# Returns {raw_result_or_error_tuple, printed_content_text} — `printed`
# still accumulates the RAW content (interrupt result body + stream
# bookkeeping); the terminal shows the RENDERED blocks instead.
fun routed_collect(worker, token, tbl, printed, idle_ms, deadline) {
    win = deadline - timestamp()
    win2 = if (win < 1) { 1 } else { win }
    step = receive {
        {'stream_chunk', cn, chunk} ->
            if (cn == token) {
                c = to_string(chunk)
                bump_stream_counter(tbl, 'stream_tok', 1)
                rendered = Markdown.stream_feed(tbl, c)
                if (rendered != nil) {
                    # ONE write: clear the ticker/hint line + print the
                    # rendered block(s) atomically, so a ticker frame
                    # can't interleave between the clear and the text.
                    print_inline("\r\e[K" ++ to_string(rendered) ++ "\n")
                }
                {'rearm', printed ++ c}
            } else { {'more', printed} }
        {'stream_reason', rn, rchunk} ->
            if (rn == token) {
                # Silent — the ticker's "thinking · Nk" is the feedback.
                # NOT accumulated into `printed` (content region only).
                bump_stream_counter(tbl, 'stream_think',
                    string_length(to_string(rchunk)))
                {'rearm', printed}
            } else { {'more', printed} }
        {'stream_err', en, etext} ->
            if (en == token) {
                # Transport/HTTP failure or truncation marker from the C —
                # STATUS, not content: paint a gated ⚠ line (sync-path
                # parity) instead of feeding the markdown/prose pipeline.
                et = string_trim(to_string(etext))
                if (string_length(et) > 0) {
                    print_inline("\r\e[K")
                    print("  " ++ UI.warn_text("⚠ " ++ et))
                }
                {'rearm', printed}
            } else { {'more', printed} }
        {'stream_done', dn} ->
            if (dn == token) {
                # Render the unterminated remainder, then drop the
                # ticker — the llm_result follows within milliseconds.
                flush_stream_render(tbl)
                UI.stream_ticker_stop(tbl)
                {'rearm', printed}
            } else { {'more', printed} }
        {'llm_result', rt, raw} ->
            if (rt == token) { {'ok', raw} } else { {'more', printed} }
        {'interrupt', itok} ->
            if (itok == token) { {'interrupted', printed} }
            else { {'more', printed} }
        after win2 {
            {'timeout', printed}
        }
    }
    tag = elem(step, 0)
    if (tag == 'rearm') {
        routed_collect(worker, token, tbl, elem(step, 1), idle_ms,
                       timestamp() + idle_ms)
    } else { if (tag == 'more') {
        routed_collect(worker, token, tbl, elem(step, 1), idle_ms, deadline)
    } else { if (tag == 'ok') {
        # Normally stream_done already flushed + stopped the ticker and
        # these are no-ops. They matter when the C returns a result
        # WITHOUT a stream_done (transport/HTTP error mid-stream).
        flush_stream_render(tbl)
        UI.stream_ticker_stop(tbl)
        {elem(step, 1), printed}
    } else { if (tag == 'interrupted') {
        # Kill the worker. NOTE: the worker is blocked inside the C
        # builtin, so the kill lands when the builtin returns — until the
        # C-side stall guards / stream end fire, its late chunks keep
        # arriving and are dropped by the token filter here and by
        # main_loop's _other arm.
        exit_proc(worker, 'kill')
        UI.stream_ticker_stop(tbl)
        # Show what had arrived of the in-flight block before the
        # interrupt marker, so the screen matches the history entry.
        flush_stream_render(tbl)
        print("")
        print("  " ++ UI.warn_text("⏸ interrupted by user"))
        {interrupted_stream_result(elem(step, 1)), elem(step, 1)}
    } else {
        # timeout — the inactivity window expired with no matched message.
        # exit_proc's kill_flag is honoured INSIDE the C stream loop now
        # (swarmrt_builtins_studio.h), so the curl child dies within ~one
        # tick instead of generating for up to --max-time.
        exit_proc(worker, 'kill')
        UI.stream_ticker_stop(tbl)
        # Snapshot BEFORE the flush resets it: were rendered blocks already
        # printed? The transient retry re-streams the whole response, so
        # tell the user the text above will appear again (we can't unprint
        # scrollback).
        emitted = if (tbl == nil) { nil } else { ets_get(tbl, 'md_emitted') }
        # Discard (don't print) the partial block — the transient retry
        # re-streams the whole response — but ALWAYS reset feed state.
        Markdown.stream_flush(tbl)
        if (emitted == 'true') {
            print("  " ++ UI.warn_text("⚠ stream went quiet mid-response — " ++
                  "retrying (the partial output above will print again)"))
        }
        # Phase-aware diag: zero chunks of ANY kind means the server never
        # started answering — telemetry showed the same request normally
        # answers in seconds, so name the stall (and the upload size)
        # instead of the generic quiet-stream line.
        tok0 = stream_counter(tbl, 'stream_tok')
        think0 = stream_counter(tbl, 'stream_think')
        msg = if (tok0 == 0 && think0 == 0) {
            "no first token in " ++ to_string(idle_ms / 1000) ++
                "s — server stalled/queued; retrying (large request: " ++
                to_string(stream_counter(tbl, 'stream_req_kb')) ++ " KB)"
        } else {
            "llm stream produced no activity for " ++ to_string(idle_ms) ++
                "ms (hung connection?)"
        }
        # status 0 → classify_stream marks it 'transient → retry/backoff.
        {{'error', 0, msg}, elem(step, 1)}
    }}}}
}

# Flush the incremental renderer and print the remainder (if any) —
# same atomic clear+print contract as the chunk arm.
fun flush_stream_render(tbl) {
    rem = Markdown.stream_flush(tbl)
    if (rem != nil) { print_inline("\r\e[K" ++ to_string(rem) ++ "\n") }
    'ok'
}

# Ticker counters (read by UI.stream_ticker_frame every ~1s).
fun bump_stream_counter(tbl, key, delta) {
    if (tbl != nil) {
        v = ets_get(tbl, key)
        n = if (v == nil) { 0 } else { v }
        ets_put(tbl, key, n + delta)
    }
}

# Nil-safe counter read — sync-path calls run with tbl == nil, and a
# never-bumped key reads back nil, so both degrade to 0.
fun stream_counter(tbl, key) {
    if (tbl == nil) { 0 }
    else {
        v = ets_get(tbl, key)
        if (v == nil) { 0 } else { v }
    }
}

# The C-side sync interrupt returns {'ok', body} whose content carries
# the "[Request interrupted by user]" marker (studio.h trunc_marker) —
# produce the IDENTICAL shape so the downstream flow (classify → decode
# → history append, NO retry) is indistinguishable from the C path.
fun interrupted_stream_result(printed) {
    content = printed ++ "\n\n[Request interrupted by user]"
    {'ok', json_encode(%{
        choices: [%{message: %{role: "assistant", content: content}}]
    })}
}

# ------------------------------------------------------------
# Wake mode — silent, worker-routed, inactivity-bounded.
#
# Was a synchronous self-routed 5-arg call, which closed the paint
# problem but re-opened prior #19 for wake turns: a hung connection
# during a bg_done/pulse wake blocked main_loop for up to the C guards
# (2-30 min) with queued user_input unprocessed. Now the same worker
# shape as routed mode, with a silent collect loop: matched stream
# messages only re-arm the inactivity deadline (nothing is painted —
# post_stream_render emits the final text via print_above), and a
# timeout kills the worker (the C stream loop honours kill_flag) and
# returns the transient {'error', 0, ...} shape for the retry path.
# ------------------------------------------------------------
fun wake_sync_stream(url, hdrs, body, opts) {
    record_stream_mode(opts, 'wake', "")
    name = "wake-" ++ to_string(timestamp()) ++ "-" ++ to_string(random_int(1, 1000000000))
    w = spawn(routed_stream_worker(self(), name, url, hdrs, body))
    idle_ms = Config.llm_timeout_ms(opts)
    raw = wake_collect(w, name, idle_ms, timestamp() + idle_ms)
    # Drain any chunk messages still queued in OUR mailbox so they can't
    # leak into main_loop's next receive.
    drain_wake_stream(name)
    raw
}

fun wake_collect(worker, name, idle_ms, deadline) {
    win = deadline - timestamp()
    win2 = if (win < 1) { 1 } else { win }
    step = receive {
        {'stream_chunk', cn, _cc} ->
            if (cn == name) { 'rearm' } else { 'stale' }
        {'stream_reason', rn, _rc} ->
            if (rn == name) { 'rearm' } else { 'stale' }
        {'stream_err', en, _ec} ->
            if (en == name) { 'rearm' } else { 'stale' }
        {'stream_done', dn} ->
            if (dn == name) { 'rearm' } else { 'stale' }
        {'llm_result', rt, raw} ->
            if (rt == name) { {'done', raw} } else { 'stale' }
        after win2 { 'timeout' }
    }
    if (step == 'rearm') { wake_collect(worker, name, idle_ms, timestamp() + idle_ms) }
    else { if (step == 'stale') { wake_collect(worker, name, idle_ms, deadline) }
    else { if (step == 'timeout') {
        exit_proc(worker, 'kill')
        # Reader is pinned in read_line during wake turns — print_above only.
        print_above("  " ++ UI.warn_text("⚠ wake turn: llm stream idle for " ++
            to_string(idle_ms) ++ "ms — aborted"))
        {'error', 0, "wake llm stream produced no activity for " ++
            to_string(idle_ms) ++ "ms (hung connection?)"}
    } else { elem(step, 1) }}}
}

fun drain_wake_stream(name) {
    step = receive {
        {'stream_chunk', _cn, _cc} -> 'more'
        {'stream_reason', _rn, _rc} -> 'more'
        {'stream_err', _en, _ec} -> 'more'
        {'stream_done', dn} ->
            if (dn == name) { 'stop' } else { 'more' }
        after 0 { 'stop' }
    }
    if (step == 'stop') { 'ok' } else { drain_wake_stream(name) }
}

# ------------------------------------------------------------
# Post-stream re-render dispatch (replaces the direct
# Markdown.repaint_streamed_prose calls in chat_native/chat_inband).
#
#   sync   — classic repaint (Markdown.repaint_streamed_prose); the C
#            painted raw tokens and recorded the physical row count
#            (stream_content_rows), so markdown.sw clears exactly it.
#            Still the live path for headless / subagent / mcp_server /
#            SW_STREAM_ROUTED=0.
#   routed — NOTHING (Wave-1B repaint retirement). The receive loop
#            already rendered every block through Markdown.render at
#            its boundary and flushed the remainder at stream_done;
#            a repaint would clear rendered output only to reprint the
#            identical text.
#   wake   — nothing was painted during the stream; ALWAYS emit the
#            final render via print_above so it lands above the pinned
#            prompt (even when tool calls follow — the sync path would
#            have painted that prose live).
# ------------------------------------------------------------
fun post_stream_render(opts, prose, had_tools) {
    mode = last_stream_mode(opts)
    if (mode == 'wake') {
        wake_render_above(prose)
    } else { if (had_tools != 'false') { 'noop' }
    else { if (mode == 'routed') {
        'noop'
    } else {
        Markdown.repaint_streamed_prose(prose)
    }}}
}

fun wake_render_above(prose) {
    p = string_trim(to_string(prose))
    if (string_length(p) == 0) { 'noop' }
    else {
        rendered = Markdown.render(to_string(prose), UI.term_width())
        print_lines_above(string_split(rendered, "\n"))
        print_above("")
    }
}

fun print_lines_above(lines) {
    if (length(lines) == 0) { 'ok' }
    else {
        print_above(hd(lines))
        print_lines_above(tl(lines))
    }
}

# ============================================================
# Native streaming path — structured tool_calls preserved end-to-end
# ============================================================
fun chat_native(messages, opts) {
    endpoint = map_get(opts, 'endpoint')
    api_key = map_get(opts, 'api_key')
    model = map_get(opts, 'model')
    url = chat_completions_url(endpoint)
    body = build_request_body(messages, opts)
    body_chars = string_length(body)

    file_mkdir(getenv("HOME") ++ "/.swarm-code")
    dump_last_body(body)
    Log.llm_request(to_string(model), length(messages), body_chars)
    # Substantive live-wait line shown for the whole TTFT window.
    # Suppressed on wake turns — the Reader is pinned in read_line and
    # a plain print would scribble over the prompt. Routed mode prints
    # it WITHOUT a trailing newline so the ticker's first \r frame
    # overwrites it in place (and the exit-path \r\e[K leaves no
    # residue); sync mode keeps the newline — the C spinner renders on
    # its own line beneath and tokens stream in after.
    if (map_get(opts, 'headless') != 'true' && map_get(opts, 'wake_turn') != 'true') {
        if (use_routed_stream(opts) == 'true') {
            print_inline(wait_hint(opts, body_chars, model))
        } else {
            print(wait_hint(opts, body_chars, model))
        }
    }
    start_ms = timestamp()

    base_hdrs = [{"Content-Type", "application/json"}]
    hdrs = if (api_key == nil) { base_hdrs }
           else { list_append(base_hdrs, {"Authorization", "Bearer " ++ api_key}) }

    record_fail(opts, "fail")
    record_fail_detail(opts, "")
    record_retry_after(opts, 0)
    cls = classify_stream(stream_call(url, hdrs, body, opts))
    latency = timestamp() - start_ms

    cls_tag = elem(cls, 0)
    resp = if (cls_tag == 'ok') { elem(cls, 1) } else { nil }

    if (resp == nil) {
        # F1: classify the failure so chat_native_retry can decide whether to
        # re-send. 'fatal (4xx / parse-error body) → STOP (re-sending the same
        # body just re-fails). 'transient (0 / 408 / 429 / 5xx) → backoff-retry,
        # honoring any Retry-After the server sent.
        if (cls_tag == 'fatal') {
            f_status = elem(cls, 1)
            f_msg = elem(cls, 2)
            record_fail(opts, 'fatal')
            record_fail_detail(opts, f_msg)
            diag(opts, "  " ++ UI.err_text("✗ request rejected (HTTP " ++
                  to_string(f_status) ++ ") — not retrying: " ++ to_string(f_msg)))
            Log.llm_error("fatal request error " ++ to_string(f_status), to_string(f_msg))
            nil
        } else {
            t_status = elem(cls, 1)
            t_msg = elem(cls, 2)
            record_fail(opts, 'transient')
            record_retry_after(opts, parse_retry_after_ms(t_msg))
            Log.llm_error("http_post_stream transient (native, HTTP " ++
                  to_string(t_status) ++ ")", to_string(t_msg))
            nil
        }
    } else {
        decoded = json_decode(resp)
        if (decoded == nil) {
            # classify_stream already guarantees resp parses, but keep the
            # belt-and-braces nil-guard; a parse failure here is fatal.
            record_fail(opts, 'fatal')
            Log.llm_error("json_decode failed (native)", resp)
            nil
        } else {
            err = map_get(decoded, 'error')
            if (err != nil) {
                em = map_get(err, 'message')
                # A structured error object is a request-level rejection
                # (bad params, context overflow, auth) — re-sending the
                # identical body just re-fails. Mark fatal so the retry
                # loop stops instead of hammering the same poisoned body.
                record_fail(opts, 'fatal')
                record_fail_detail(opts, to_string(em) ++ " " ++ to_string(map_get(err, 'code')))
                diag(opts, "  " ++ UI.err_text("[llm error] " ++ to_string(em)))
                Log.llm_error("server error", to_string(em))
                nil
            } else {
                usage = extract_usage(resp)
                record_usage(opts, usage)
                reason_text = extract_reasoning(resp)
                record_reasoning(opts, reason_text)

                choices = map_get(decoded, 'choices')
                if (choices == nil || length(choices) == 0) {
                    Log.llm_error("no choices (native)", resp)
                    nil
                } else {
                    record_fail(opts, nil)
                    choice0 = hd(choices)
                    msg_obj = map_get(choice0, 'message')
                    raw_content = map_get(msg_obj, 'content')
                    # Content is used verbatim: the runtime already decodes \uXXXX
                    # escapes. (A u003c -> "<" "repair" pass left over from an old
                    # runtime bug turned "\u003c" in code into "\<" and mangled
                    # prose that mentions such escapes.)
                    prose_raw = if (raw_content == nil) { "" } else { to_string(raw_content) }
                    # Format-agnostic receive — the structured channel when
                    # the server sends it, text markers otherwise. The
                    # truncation/interrupt checks below stay on raw_content,
                    # the runtime's marker-bearing string.
                    parsed = response_tools(resp, prose_raw)
                    prose_raw = map_get(parsed, 'content')
                    tool_calls = map_get(parsed, 'tool_calls')
                    # Length-truncation recovery: when the server stops on
                    # max_tokens with an empty content but populated
                    # reasoning_content (Kimi K2 thinking mid-stream), we'd
                    # otherwise hand the user a blank turn. Surface the
                    # reasoning with a clear marker so it's at least actionable.
                    # Length-truncation recovery. The C stream appends a
                    # "[Response truncated at max_tokens …]" marker to content
                    # but never emits a finish_reason field — so the old
                    # `finish_reason == "length"` test was unreachable, AND the
                    # appended marker meant prose_raw was never empty either.
                    # Detect the marker directly: if the model streamed ONLY
                    # that marker (reasoning-only turn), surface the reasoning
                    # so the user doesn't get a near-blank turn.
                    prose = if (reason_text != nil
                                && is_truncation_marker_only(prose_raw)) {
                        "[truncated due to length — model's reasoning surfaced below]\n\n" ++
                            to_string(reason_text) ++ "\n\n" ++ string_trim(to_string(prose_raw))
                    } else { prose_raw }

                    # F4: signal length-truncation to the agent layer. With slice
                    # C threading the body out, finish_reason may now be present;
                    # also catch the C-appended marker. run_turn uses this to
                    # escalate max_tokens / inject a smaller-edits recovery nudge.
                    fin = extract_finish_reason(resp)
                    truncated = if (fin == "length") { 'true' }
                                else { if (string_contains(to_string(raw_content),
                                          "[Response truncated at max_tokens") == 'true') { 'true' }
                                else { 'false' }}
                    # ESC landed mid-stream (the runtime appends the marker; the
                    # sync path still hands back the tool calls streamed so far,
                    # arguments possibly cut mid-string). run_turn must not run them.
                    interrupted = stream_interrupted(raw_content)

                    had_tools = if (length(tool_calls) > 0) { 'true' } else { 'false' }
                    Log.llm_response(latency, string_length(prose), had_tools)
                    # Feed the learned-speed signal for the next wait_hint.
                    record_turn_speed(opts, latency,
                        if (usage == nil) { nil } else { map_get(usage, 'completion_tokens') })

                    # Post-stream re-render: wipe the streamed prose and
                    # reprint it formatted with the 2-col gutter. Mode-
                    # dispatched (sync/routed/wake) — see post_stream_render.
                    # Skipped when tool_calls is non-empty because tool
                    # headers will render immediately after and a clean
                    # re-render mid-turn would clobber them (wake mode is
                    # the exception: nothing was painted live, so its prose
                    # is always emitted via print_above).
                    post_stream_render(opts, to_string(prose), had_tools)

                    %{
                        content: prose,
                        tool_calls: tool_calls,
                        reasoning: reason_text,
                        truncated: truncated,
                        interrupted: interrupted
                    }
                }
            }
        }
    }
}

# The user stopped this stream (ESC/Ctrl-C): the runtime — and routed mode's
# interrupted_stream_result — append "[Request interrupted by user]" to the
# content. Checked on the RAW content: inband parsing cuts the prose at the
# first call marker, which would drop the marker along with it.
fun stream_interrupted(raw) {
    if (string_ends_with(string_trim(to_string(raw)), "[Request interrupted by user]") == 'true') { 'true' }
    else { 'false' }
}

# Convert OpenAI tool_calls → internal flat shape.
# Wire shape:    [%{id, type:"function", function:%{name, arguments: <json_string>}}, ...]
# Internal flat: [%{id, name, arguments: <json_string>}, ...]
fun api_tool_calls_to_internal(raw, acc) {
    if (raw == nil) { acc }
    else { if (length(raw) == 0) { acc }
    else {
        tc = hd(raw)
        fn = map_get(tc, 'function')
        name_v = if (fn == nil) { map_get(tc, 'name') } else { map_get(fn, 'name') }
        args_v = if (fn == nil) { map_get(tc, 'arguments') } else { map_get(fn, 'arguments') }
        id_v = map_get(tc, 'id')
        # Synthesize an id when the server omits one — tool_call_id is the
        # pairing key between assistant.tool_calls[N] and the role:tool
        # response. Without a stable id the next-turn API request can't
        # match results to calls.
        id_str = if (id_v == nil) {
            "swc_synth_" ++ to_string(timestamp()) ++ "_" ++ to_string(length(acc))
        } else { to_string(id_v) }
        internal = %{
            id: id_str,
            name: if (name_v == nil) { "" } else { to_string(name_v) },
            arguments: if (args_v == nil) { "{}" } else { to_string(args_v) }
        }
        api_tool_calls_to_internal(tl(raw), list_append(acc, internal))
    }}
}

# Debug-only copy of the outbound request body — it carries the whole
# conversation (prompts, tool output, any secrets in them), so it is
# written only with SWARM_CODE_DEBUG=1 and never world-readable: mkstemp
# (file_temp) creates the file 0600 and the rename keeps that mode.
# Nothing reads it back; it is for a human debugging a request.
fun dump_last_body(body) {
    home = getenv("HOME")
    if (getenv("SWARM_CODE_DEBUG") != "1" || home == nil) { 'skip' }
    else {
        dir = home ++ "/.swarm-code"
        file_mkdir(dir)
        tmp = file_temp(dir ++ "/.last-body.")
        if (tmp == nil) { 'skip' }
        else {
            file_write(tmp, body)
            file_rename(tmp, dir ++ "/last-body.json")
        }
    }
}

# ============================================================
# Inband streaming path — parse markers ONCE into structured form
# ============================================================
fun chat_inband(messages, opts) {
    endpoint = map_get(opts, 'endpoint')
    api_key = map_get(opts, 'api_key')
    model = map_get(opts, 'model')
    url = chat_completions_url(endpoint)
    body = build_request_body(messages, opts)
    body_chars = string_length(body)

    dump_last_body(body)
    Log.llm_request(to_string(model), length(messages), body_chars)
    # Same live-wait line for the inband (Gemma-style) path. Suppressed
    # on wake turns (Reader pinned in read_line); newline-less in
    # routed mode so the ticker overwrites it — see chat_native.
    if (map_get(opts, 'headless') != 'true' && map_get(opts, 'wake_turn') != 'true') {
        if (use_routed_stream(opts) == 'true') {
            print_inline(wait_hint(opts, body_chars, model))
        } else {
            print(wait_hint(opts, body_chars, model))
        }
    }
    start_ms = timestamp()

    base_hdrs = [{"Content-Type", "application/json"}]
    hdrs = if (api_key == nil) { base_hdrs }
           else { list_append(base_hdrs, {"Authorization", "Bearer " ++ api_key}) }

    record_fail(opts, "fail")
    record_fail_detail(opts, "")
    record_retry_after(opts, 0)
    cls = classify_stream(stream_call(url, hdrs, body, opts))
    latency = timestamp() - start_ms

    cls_tag = elem(cls, 0)
    resp = if (cls_tag == 'ok') { elem(cls, 1) } else { nil }

    if (resp == nil) {
        # F1: same classification as chat_native — fatal request errors stop the
        # retry loop (chat_inband_retry checks last_fail), transient ones retry.
        if (cls_tag == 'fatal') {
            record_fail(opts, 'fatal')
            record_fail_detail(opts, elem(cls, 2))
            diag(opts, "  " ++ UI.err_text("✗ request rejected (HTTP " ++
                  to_string(elem(cls, 1)) ++ ") — not retrying: " ++ to_string(elem(cls, 2))))
            Log.llm_error("fatal request error (inband, HTTP " ++ to_string(elem(cls, 1)) ++ ")", to_string(elem(cls, 2)))
        } else {
            record_fail(opts, 'transient')
            record_retry_after(opts, parse_retry_after_ms(elem(cls, 2)))
            Log.llm_error("http_post transient (inband, HTTP " ++ to_string(elem(cls, 1)) ++ ")", to_string(elem(cls, 2)))
        }
        nil
    } else {
        raw_content = extract_content(resp)
        if (raw_content == nil) {
            Log.llm_error("extract_content returned nil (inband)", resp)
            nil
        } else {
            usage = extract_usage(resp)
            record_usage(opts, usage)
            reason_text = extract_reasoning(resp)
            record_reasoning(opts, reason_text)

            # Format-agnostic receive: an endpoint auto-detected as inband
            # can still answer on the structured tool_calls channel (see
            # response_tools). Text markers stay the fallback, decoded
            # verbatim like chat_native: the runtime already decoded \uXXXX,
            # so a JSON escape the model put INSIDE call:NAME{...} arguments
            # (\u003c for "<") is decoded once, by the arguments' own parse.
            parsed = response_tools(resp, raw_content)
            prose_raw = map_get(parsed, 'content')
            tool_calls = map_get(parsed, 'tool_calls')

            # Length-truncation recovery: see chat_native for rationale.
            # Inband mode rarely reports finish_reason: "length" (Gemma
            # servers usually fold it into truncated prose) but we apply
            # the same rule for safety so users never stare at a blank turn.
            # Same length-truncation recovery as chat_native: detect the
            # appended truncation marker rather than a (never-emitted)
            # finish_reason field, and surface reasoning on a marker-only turn.
            prose = if (reason_text != nil
                        && is_truncation_marker_only(to_string(prose_raw))) {
                "[truncated due to length — model's reasoning surfaced below]\n\n" ++
                    to_string(reason_text) ++ "\n\n" ++ string_trim(to_string(prose_raw))
            } else { prose_raw }

            had_tools = if (length(tool_calls) > 0) { 'true' } else { 'false' }
            Log.llm_response(latency, string_length(to_string(prose)), had_tools)
            # Feed the learned-speed signal for the next wait_hint.
            record_turn_speed(opts, latency,
                if (usage == nil) { nil } else { map_get(usage, 'completion_tokens') })

            # Sick-server detection: empty response in <500ms with a
            # small body = fingerprint of a wedged / OOM'd serving
            # process. NOT context exhaustion, NOT a bad prompt.
            empty = string_length(string_trim(to_string(prose))) == 0
                    && length(tool_calls) == 0
            if (empty == 'true' && latency < 500 && body_chars < 30000) {
                print("")
                diag(opts, "  " ++ UI.warn_text("⚠ server at " ++ to_string(endpoint) ++
                      " returned empty in " ++ to_string(latency) ++ "ms"))
                print("  " ++ UI.dim_text("(fingerprint of a wedged / OOM'd serving process. " ++
                      "Try restarting vllm on the host.)"))
                print("")
            }

            # Post-stream re-render (same rationale as chat_native):
            # wipe the raw streamed prose and reprint via Markdown so
            # bold/headers/lists/code render properly with a 2-col
            # gutter. Mode-dispatched (sync/routed/wake) — see
            # post_stream_render.
            post_stream_render(opts, to_string(prose), had_tools)

            # F4: same length-truncation signal as chat_native. Tested on the RAW
            # content: when calls were parsed, prose_raw ends at the first call
            # marker and the runtime's truncation/interrupt marker (appended at
            # the very end) is no longer in it.
            fin = extract_finish_reason(resp)
            truncated = if (fin == "length") { 'true' }
                        else { if (string_contains(to_string(raw_content),
                                  "[Response truncated at max_tokens") == 'true') { 'true' }
                        else { 'false' }}

            %{
                content: prose,
                tool_calls: tool_calls,
                reasoning: reason_text,
                truncated: truncated,
                interrupted: stream_interrupted(raw_content)
            }
        }
    }
}

# Parse inband `\ncall:NAME{json}` markers out of content. Returns
# %{content: prose_only_no_markers, tool_calls: [%{id, name, arguments}, ...]}.
# Synthesizes ids since the inband protocol carries none.
fun parse_inband_tool_calls(text) {
    # A backslash that starts no JSON escape (C's '\0' in an edit's
    # new_string) is dropped by the parser without a word: the file got '0'.
    # Every such backslash is doubled first; valid JSON is unchanged by it.
    fixed = if (string_contains(to_string(text), "call:") == 'true') {
        parse_gemma_calls(repair_json_escapes(to_string(text)))
    } else { nil }
    raw_calls = if (fixed != nil && length(fixed) > 0) { fixed } else { parse_gemma_calls(text) }
    if (raw_calls == nil || length(raw_calls) == 0) {
        %{content: text, tool_calls: []}
    } else {
        prose = strip_before_call_marker(text)
        tcs = inband_calls_to_internal(raw_calls, 0, [])
        %{content: prose, tool_calls: tcs}
    }
}

# Double every backslash that does not start a JSON escape (\" \\ \/ \b \f
# \n \r \t \u); valid escapes and escaped backslashes are kept as they are.
fun repair_json_escapes(text) {
    parts = string_split(text, "\\")
    if (length(parts) < 2) { text }
    else { rje_loop(tl(parts), hd(parts)) }
}

fun rje_loop(parts, acc) {
    if (length(parts) == 0) { acc }
    else {
        p = hd(parts)
        if (p == "") {
            # "\\": this backslash and the next one are one escaped backslash.
            rest = tl(parts)
            if (length(rest) == 0) { acc ++ "\\\\" }
            else { rje_loop(tl(rest), acc ++ "\\\\" ++ hd(rest)) }
        } else {
            c = string_sub(p, 0, 1)
            ok = c == "\"" || c == "/" || c == "b" || c == "f" || c == "n" || c == "r" || c == "t" || c == "u"
            if (ok) { rje_loop(tl(parts), acc ++ "\\" ++ p) }
            else { rje_loop(tl(parts), acc ++ "\\\\" ++ p) }
        }
    }
}

# Strip prose at the first inband tool-call marker. parse_gemma_calls accepts
# `call:` preceded by ANY non-word char (".call:" / " call:" / "\ncall:", the
# GLM-5.1 cases), but the old split on the literal "\ncall:" missed the
# punctuation/space-prefixed forms — leaking the raw marker into stored content
# and DUPLICATING it on the next request. Match the same boundary here.
fun strip_before_call_marker(text) {
    idx = find_call_marker(text, 0)
    if (idx < 0) { text }
    else { string_sub(text, 0, idx) }
}

fun find_call_marker(s, i) {
    slen = string_length(s)
    if (i + 5 > slen) { 0 - 1 }
    else {
        if (string_sub(s, i, 5) == "call:") {
            prev = if (i == 0) { "\n" } else { string_sub(s, i - 1, 1) }
            if (is_word_char(prev) == 'false') {
                # Also require a '{' somewhere after the name — this gates out
                # prose phrases like "call: read the file" which parse_gemma_calls
                # also rejects (a 'call:' with no following '{' is not a tool call).
                if (has_brace_after(s, i + 5, slen) == 'true') { i }
                else { find_call_marker(s, i + 1) }
            } else { find_call_marker(s, i + 1) }
        } else { find_call_marker(s, i + 1) }
    }
}

fun has_brace_after(s, from, slen) {
    if (from >= slen) { 'false' }
    else {
        ch = string_sub(s, from, 1)
        if (ch == "{") { 'true' }
        else { if (ch == "\n") { 'false' }
        else { has_brace_after(s, from + 1, slen) }}
    }
}

fun is_word_char(ch) {
    if ((ch >= "a" && ch <= "z") || (ch >= "A" && ch <= "Z")
        || (ch >= "0" && ch <= "9") || ch == "_") { 'true' }
    else { 'false' }
}

fun inband_calls_to_internal(raw, idx, acc) {
    if (length(raw) == 0) { acc }
    else {
        tc = hd(raw)
        name = elem(tc, 0)
        args = elem(tc, 1)
        args_str = json_encode(args)
        id = "swc_inband_" ++ to_string(timestamp()) ++ "_" ++ to_string(idx)
        internal = %{
            id: id,
            name: to_string(name),
            arguments: args_str
        }
        inband_calls_to_internal(tl(raw), idx + 1, list_append(acc, internal))
    }
}

# Prefix of s up to (not including) the first occurrence of marker.
# If marker isn't found, returns s unchanged. Used to strip inband
# tool-call markers from prose so they don't sit in stored content.
fun string_before_first(s, marker) {
    if (string_contains(s, marker) == 'false') { s }
    else {
        sentinel = "\x01\x02SWPROSE\x02\x01"
        replaced = string_replace(s, marker, sentinel)
        parts = string_split(replaced, sentinel)
        hd(parts)
    }
}

# ============================================================
# chat_silent — non-streaming, used by compaction + daemon pulse.
# Returns just the content string. Tool calls would not be useful
# for compaction (it's a summarisation prompt) and the pulse path
# does its own inband-only parse via parse_inband_tool_calls.
# ============================================================
fun chat_silent(messages, opts) {
    opts = apply_override(opts)
    endpoint = map_get(opts, 'endpoint')
    api_key = map_get(opts, 'api_key')
    url = chat_completions_url(endpoint)
    body = build_request_body_silent(messages, opts)

    base_hdrs = [{"Content-Type", "application/json"}]
    hdrs = if (api_key == nil) { base_hdrs }
           else { list_append(base_hdrs, {"Authorization", "Bearer " ++ api_key}) }

    resp = if (dial_refusal(url) != nil) { nil } else { http_post(url, hdrs, body) }
    if (resp == nil) { nil }
    else {
        usage = extract_usage(resp)
        record_usage(opts, usage)
        extract_content_quiet(resp)
    }
}

# Silent path: stream:false + no tools array. We send via the inband
# walker (`messages_to_api_inband`) which flattens both formats to
# straight prose — the silent call never benefits from server-side
# tool_choice anyway.
fun build_request_body_silent(messages, opts) {
    model = map_get(opts, 'model')
    temp = map_get(opts, 'temperature')
    max_tokens = map_get(opts, 'max_tokens')
    msg_maps = messages_to_api_inband(messages, [])
    req = %{
        model: model,
        temperature: temp,
        max_tokens: max_tokens,
        stream: 'false',
        messages: msg_maps
    }
    json_encode(req)
}

# ============================================================
# chat_for_subagent — streaming with per-chunk routing to a parent.
# Same structured return shape as chat() so a subagent's run-loop is
# uniform with main's.
# ============================================================
fun chat_for_subagent(messages, opts, target_pid, name) {
    opts = apply_override(opts)
    endpoint = map_get(opts, 'endpoint')
    api_key = map_get(opts, 'api_key')
    model = map_get(opts, 'model')
    url = chat_completions_url(endpoint)
    body = build_request_body(messages, opts)
    body_chars = string_length(body)

    Log.llm_request(to_string(model), length(messages), body_chars)
    start_ms = timestamp()

    base_hdrs = [{"Content-Type", "application/json"}]
    hdrs = if (api_key == nil) { base_hdrs }
           else { list_append(base_hdrs, {"Authorization", "Bearer " ++ api_key}) }

    resp = if (dial_refusal(url) != nil) { nil }
           else { unwrap_stream(http_post_stream(url, hdrs, body, target_pid, name)) }
    latency = timestamp() - start_ms

    if (resp == nil) {
        Log.llm_error("http_post returned nil (subagent " ++ name ++ ")", "")
        nil
    } else {
        decoded = json_decode(resp)
        if (decoded == nil) {
            Log.llm_error("subagent json_decode failed", resp)
            nil
        } else {
            usage = extract_usage(resp)
            record_usage(opts, usage)
            reason_text = extract_reasoning(resp)
            record_reasoning(opts, reason_text)

            choices = map_get(decoded, 'choices')
            if (choices == nil || length(choices) == 0) { nil }
            else {
                choice0 = hd(choices)
                msg_obj = map_get(choice0, 'message')
                raw_content = map_get(msg_obj, 'content')
                prose_raw = if (raw_content == nil) { "" } else { to_string(raw_content) }
                # Same format-agnostic receive as chat/chat_inband — a
                # subagent's reply is not format-gated.
                result_map = response_tools(resp, prose_raw)
                tcs_len = length(map_get(result_map, 'tool_calls'))
                had_tools = if (tcs_len > 0) { 'true' } else { 'false' }
                Log.llm_response(latency, string_length(prose_raw), had_tools)
                map_put(result_map, 'reasoning', reason_text)
            }
        }
    }
}

# ============================================================
# Response extraction helpers
# ============================================================
fun extract_content(resp_body) {
    extract_content_impl(resp_body, 'false')
}

fun extract_content_quiet(resp_body) {
    extract_content_impl(resp_body, 'true')
}

fun extract_content_impl(resp_body, silent) {
    decoded = json_decode(resp_body)
    if (decoded == nil) { nil }
    else {
        err = map_get(decoded, 'error')
        if (err != nil) {
            if (silent != 'true') {
                err_msg = map_get(err, 'message')
                print("[llm error] " ++ to_string(err_msg))
            }
            nil
        } else {
            choices = map_get(decoded, 'choices')
            if (choices == nil) { nil }
            else { if (length(choices) == 0) { nil }
            else {
                choice0 = hd(choices)
                msg_obj = map_get(choice0, 'message')
                if (msg_obj == nil) { nil }
                else { map_get(msg_obj, 'content') }
            }}
        }
    }
}

# Format-agnostic receive. opts.tool_format (main.sw auto-detects it from
# the endpoint, SWARM_CODE_TOOL_FORMAT overrides it) picks the SENDING side
# only: a `tools` array plus native tool docs, or prose tool docs. The
# RECEIVING side is a fact in the reply, not a guess — a local server can
# answer on either channel, and edge0 switches with prompt length (inband
# markers on a short prompt, native tool_calls on a long card prompt).
# Reading only `content` in inband mode dropped every call: the agent saw a
# silent turn, and a headless card exited {"status":"error"} after one LLM
# call with all of its work sitting unread in the response. So: take the
# structured channel whenever the reply carries it; text markers are the
# fallback.
fun response_tools(resp_body, raw_content) {
    raw = extract_tool_calls(resp_body)
    if (raw != nil && length(raw) > 0) {
        %{content: to_string(raw_content), tool_calls: api_tool_calls_to_internal(raw, [])}
    } else {
        parse_inband_tool_calls(to_string(raw_content))
    }
}

# choices[0].message.tool_calls as the server sent it — nil when absent.
fun extract_tool_calls(resp_body) {
    decoded = json_decode(resp_body)
    if (decoded == nil) { nil }
    else {
        choices = map_get(decoded, 'choices')
        if (choices == nil) { nil }
        else { if (length(choices) == 0) { nil }
        else {
            msg_obj = map_get(hd(choices), 'message')
            if (msg_obj == nil) { nil }
            else { map_get(msg_obj, 'tool_calls') }
        }}
    }
}

fun extract_reasoning(resp_body) {
    decoded = json_decode(resp_body)
    if (decoded == nil) { nil }
    else {
        choices = map_get(decoded, 'choices')
        if (choices == nil) { nil }
        else { if (length(choices) == 0) { nil }
        else {
            choice0 = hd(choices)
            msg_obj = map_get(choice0, 'message')
            if (msg_obj == nil) { nil }
            else {
                rc = map_get(msg_obj, 'reasoning_content')
                if (rc == nil) { nil }
                else { if (string_length(to_string(rc)) == 0) { nil } else { rc } }
            }
        }}
    }
}

fun extract_finish_reason(resp_body) {
    decoded = json_decode(resp_body)
    if (decoded == nil) { "" }
    else {
        choices = map_get(decoded, 'choices')
        if (choices == nil) { "" }
        else { if (length(choices) == 0) { "" }
        else {
            choice0 = hd(choices)
            fr = map_get(choice0, 'finish_reason')
            if (fr == nil) { "" } else { to_string(fr) }
        }}
    }
}

fun extract_usage(resp_body) {
    decoded = json_decode(resp_body)
    if (decoded == nil) { nil }
    else {
        map_get(decoded, 'usage', nil)
    }
}

fun record_usage(opts, usage) {
    table = map_get(opts, 'llm_stats_table')
    if (table == nil) { 'ok' }
    else {
        if (usage == nil) {
            # Stream omitted usage (some OpenAI-compat servers drop it on
            # truncation). RETAIN the last-known counts instead of wiping
            # them — a recent real server count is a far better budget/
            # compaction proxy than falling back to the 4-chars/token guess.
            'ok'
        } else {
            pt = map_get(usage, 'prompt_tokens')
            ct = map_get(usage, 'completion_tokens')
            tt = map_get(usage, 'total_tokens')
            ets_put(table, 'prompt_tokens', pt)
            ets_put(table, 'completion_tokens', ct)
            ets_put(table, 'total_tokens', tt)
            Log.usage(pt, ct)
            # Running sum over every reply this process received — the
            # single keys above hold the LAST reply (that is what the
            # context meter reads). Headless --json reports the sum: a
            # card's real cost, not its last turn.
            ets_put(table, 'usage_prompt_sum',
                    run_of(ets_get(table, 'usage_prompt_sum')) + usage_of(pt))
            ets_put(table, 'usage_completion_sum',
                    run_of(ets_get(table, 'usage_completion_sum')) + usage_of(ct))
            ets_put(table, 'usage_total_sum',
                    run_of(ets_get(table, 'usage_total_sum')) + usage_of(tt))
            'ok'
        }
    }
}

fun last_prompt_tokens(opts) {
    table = map_get(opts, 'llm_stats_table')
    if (table == nil) { nil } else { ets_get(table, 'prompt_tokens') }
}

# The server's usage summed over every reply this process received.
# prompt_tokens per reply already includes the whole prior context, so this
# grows quadratically over a long run — that is what a server charges, and
# what the swarm layer paces on. Zero for a reply whose usage the server
# dropped (some OpenAI-compat servers do on truncation), never estimated.
fun usage_totals(opts) {
    table = map_get(opts, 'llm_stats_table')
    if (table == nil) {
        %{prompt_tokens: 0, completion_tokens: 0, total_tokens: 0}
    } else {
        %{prompt_tokens: run_of(ets_get(table, 'usage_prompt_sum')),
          completion_tokens: run_of(ets_get(table, 'usage_completion_sum')),
          total_tokens: run_of(ets_get(table, 'usage_total_sum'))}
    }
}

# An int, or 0 for nil / a non-number a server might send.
fun run_of(v) {
    n = to_int(v)
    if (n == nil) { 0 } else { n }
}

# A usage field as an int (a server can send null for one of them).
fun usage_of(v) { run_of(v) }

fun record_reasoning(opts, reason_text) {
    table = map_get(opts, 'llm_stats_table')
    if (table == nil) { 'ok' }
    else {
        if (reason_text == nil) { ets_put(table, 'last_reasoning', nil) }
        else { ets_put(table, 'last_reasoning', to_string(reason_text)) }
        'ok'
    }
}

fun last_reasoning(opts) {
    table = map_get(opts, 'llm_stats_table')
    if (table == nil) { nil } else { ets_get(table, 'last_reasoning') }
}
