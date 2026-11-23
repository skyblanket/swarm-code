module ToolGuardrails

# ============================================================
# ToolGuardrails — per-turn loop / failure brakes
# ============================================================
#
# Tracks tool-call patterns within a single user turn so the agent
# can't burn through cost on a runaway loop.
#
# Three thresholds — these catch *pathological* behaviour, not normal
# exploration:
#   1. identical-call:  5  consecutive calls with the same name+args
#   2. same-tool-fail:  8  consecutive failing results from the same tool
#                          ("error: …", a non-zero "[exit N]", "[timed out …")
#   3. same-result:     5  calls with the same name+args AND the same
#                          result anywhere in the turn — other calls may
#                          be interleaved. Sets 'repeat_notice', a message
#                          run_turn injects (re-armed at every 5th
#                          occurrence), telling the model to stop that call
#                          and change approach. Threshold 1 alone was
#                          escaped by a real swarm that burned ~1400 turns
#                          alternating one grep with one identical failing
#                          bash — the streak reset every time. A per-signature
#                          count keyed on name+args+result can't be.
#
# The earlier "no-progress" check (5 consecutive idempotent reads
# without a mutation) was removed after it kept firing on legitimate
# research turns — reading 5 different files to understand a feature
# is not a loop, it's how the agent gathers context. The identical-call
# check is still the right catch for real loops (same tool + same
# args repeated), and the failure-halt covers cascading errors.
#
# State is an ETS table created by init() and stashed on
# opts['guardrails_table'] at boot in main.sw. Keys:
#   'last_sig'    — signature of prior call ("name|args_json") | nil
#   'sig_count'   — consecutive identical-sig count
#   'last_tool'   — last tool name string | nil
#   'fail_count'  — consecutive failures of last_tool
#   'halt_reason' — string if a fatal halt fired (cleared on next turn)
#   'rep_map'     — map sig -> count, sig = "name|args|result-prefix|len"
#                   (one entry per distinct call+result pair this turn, so
#                   interleaved calls don't reset each other's counts)
#   'repeat_notice'  — message for run_turn to inject (cleared once
#                      injected; nil when nothing to say; re-arms at
#                      every 5th occurrence of a signature)
#
# Public entry points:
#   init()                                     → ets table
#   observe_before(opts, name_str, args_raw)   → 'ok' | error_string
#   observe_after(opts, name_str, result_str)  → 'ok'
#   reset(opts)                                → 'ok' (call per turn)

export [init, observe_before, observe_after, reset, in_list]

fun init() { ets_new() }

fun threshold_identical()    { 5 }
fun threshold_same_failure() { 8 }
fun threshold_repeat()       { 5 }

# Called BEFORE dispatching a tool. Returns 'ok' or an error string
# describing which guardrail tripped. agent.sw should turn a non-ok
# return into a synthetic tool_result and SKIP the actual dispatch.
fun observe_before(opts, name_str, args_raw) {
    table = map_get(opts, 'guardrails_table')
    if (table == nil) { 'ok' }
    else {
        sig = to_string(name_str) ++ "|" ++ to_string(args_raw)
        last_sig = ets_get(table, 'last_sig')
        sig_count = ets_get(table, 'sig_count')
        new_count = if (sig == last_sig) {
            if (sig_count == nil) { 2 } else { sig_count + 1 }
        } else { 1 }
        ets_put(table, 'last_sig', sig)
        ets_put(table, 'sig_count', new_count)

        if (new_count >= threshold_identical()) {
            "error: guardrail — you've called " ++ to_string(name_str) ++
            " with identical args " ++ to_string(new_count) ++
            " times in a row. Stop, reflect on whether the call is achieving anything, and try a different approach or report findings to the user."
        }
        else { 'ok' }
    }
}

# Called AFTER dispatch. Two jobs:
#   * fail-streak: 8 consecutive failing results from the same tool sets
#     'halt_reason' (a hard stop, checked by run_turn before the next LLM call)
#   * repeat counter: 5 completed calls with the SAME name+args+result —
#     anywhere in the turn, interleaving tolerated — set 'repeat_notice'
#     once. The result is fingerprinted by its first 400 chars plus its
#     length (a full-result hash would bloat the ETS table on big reads).
fun observe_after(opts, name_str, args_raw, result_str) {
    table = map_get(opts, 'guardrails_table')
    if (table == nil) { 'ok' }
    else {
        is_err = is_failure(to_string(result_str))
        last_tool = ets_get(table, 'last_tool')
        fail_count = ets_get(table, 'fail_count')
        if (is_err == 'true') {
            new_fc = if (to_string(name_str) == to_string(last_tool)) {
                if (fail_count == nil) { 2 } else { fail_count + 1 }
            } else { 1 }
            ets_put(table, 'last_tool', to_string(name_str))
            ets_put(table, 'fail_count', new_fc)
            if (new_fc >= threshold_same_failure()) {
                ets_put(table, 'halt_reason',
                    "tool '" ++ to_string(name_str) ++ "' failed " ++
                    to_string(new_fc) ++ " consecutive times. Halting the turn to prevent runaway cost.")
                'ok'
            } else { 'ok' }
        } else {
            ets_put(table, 'last_tool', to_string(name_str))
            ets_put(table, 'fail_count', 0)
            'ok'
        }
        res = to_string(result_str)
        sig = to_string(name_str) ++ "|" ++ cap_sig(to_string(args_raw)) ++
              "|" ++ cap_sig(res) ++ "|len" ++ to_string(string_length(res))
        rep_map = ets_get(table, 'rep_map')
        counts = if (rep_map == nil) { map_new() } else { rep_map }
        prev = map_get(counts, sig)
        new_rc = if (prev == nil) { 1 } else { prev + 1 }
        ets_put(table, 'rep_map', map_put(counts, sig, new_rc))
        if (new_rc >= threshold_repeat() && new_rc % threshold_repeat() == 0) {
            ets_put(table, 'repeat_notice',
                "[repeat notice] You've called '" ++ to_string(name_str) ++ "' " ++
                to_string(new_rc) ++ " times with the same arguments and the " ++
                "same result. Repeating it won't change anything. Stop that " ++
                "call: re-read its output, then change approach — different " ++
                "arguments, a different command, a different tool — or report " ++
                "the blocker and what you've learned.")
        } else { "" }
        'ok'
    }
}

# Truncate before hashing a signature: args and results can be megabytes.
fun cap_sig(s) {
    if (string_length(s) > 400) { string_sub(s, 0, 400) } else { s }
}

# A failing tool result: the "error:" sentinel most tools use, a non-zero
# "[exit N]" banner (how bash / the auto-background path report failure —
# the brake never fired for bash before), or a "[timed out" banner.
fun is_failure(s) {
    if (string_starts_with(s, "error:") == 'true') { 'true' }
    else { if (string_starts_with(s, "[exit ") == 'true' && string_starts_with(s, "[exit 0]") == 'false') { 'true' }
    else { string_starts_with(s, "[timed out") }}
}

# Clear all per-turn counters. Called at the start of each user
# message in route_input — guardrails are per-turn, not per-session.
fun reset(opts) {
    table = map_get(opts, 'guardrails_table')
    if (table == nil) { 'ok' }
    else {
        ets_put(table, 'last_sig', nil)
        ets_put(table, 'sig_count', 0)
        ets_put(table, 'last_tool', nil)
        ets_put(table, 'fail_count', 0)
        ets_put(table, 'halt_reason', nil)
        ets_put(table, 'rep_map', map_new())
        ets_put(table, 'repeat_notice', nil)
        'ok'
    }
}

# Linear-scan list membership. Exported so agent.sw can reuse it for
# subagent_blocked without redefining.
fun in_list(lst, item) {
    if (length(lst) == 0) { 'false' }
    else {
        if (hd(lst) == item) { 'true' }
        else { in_list(tl(lst), item) }
    }
}
