module Tools

# ============================================================
# Tools — bash, read, write, edit, multi_edit, glob, grep,
#         todo_write, web_fetch, task
# ============================================================
#
# Each tool is dispatched by atom name. Arguments arrive as a
# parsed map (from json_decode on the arguments block of a
# <tool_call>). Each handler returns a string result that gets
# sent back to the model.
#
# Most tools wrap existing swarmrt builtins — shell(), file_read(),
# file_write(), string_replace(), http_get() — which keeps the .sw
# source tiny.
#
# Tools that need session state (todos, permissions, etc.) take an
# `opts` map as the third arg. For simple stateless tools the opts
# argument is ignored.

import Memory
import Skills
import SessionSearch
import Vision
import Background
import Heartbeat
import Telemetry
import Browser
import Mcp
import Util
import TestRunner
import PathGuard
import CommandGuard

export [exec_raw, max_output_bytes, notes_ok, notes_error, notes_missing_sections,
       section_present, COMPACT_MARKER]

# Per-tool output caps. A single 6 KB global cap starved test/build/grep
# output (the failing assertion or the matching line got chopped, hiding the
# exact thing the model needed → a re-run with a narrower command → a burned
# turn). Each tool now gets a cap tuned to its role, mirroring claude-code's
# per-tool limits. truncate_output keeps HEAD+TAIL so the failing tail of a
# log survives the cut. max_output_bytes() stays as the conservative default
# for any caller without a dedicated cap.
fun max_output_bytes() { 6000 }
fun bash_output_cap() { 24000 }
fun run_tests_raw_cap() { 16000 }
fun grep_output_cap() { 16000 }
fun read_output_cap() { 65000 }
fun mcp_output_cap() { 24000 }

# Raw handler dispatch. Permission, context, guardrail, and hook policy
# lives in ToolExecutor; callers outside tests should use that boundary.
fun exec_raw(name, args, opts) {
    if (string_starts_with(to_string(name), "mcp__") == 'true') {
        truncate_output(Mcp.call_tool(to_string(name), args, opts), mcp_output_cap())
    } else {
        handler = find_handler(all_tools(), name)
        if (handler == nil) {
            "error: unknown tool '" ++ to_string(name) ++ "'"
        } else {
            handler(args, opts)
        }
    }
}

# ============================================================
# compact(notes) — the model's own compaction
# ============================================================
# The model writes its notes and the harness rebuilds the context from them
# instead of spending a summarizer call on a second pass. The notes ARE the
# record, so they are validated before anything is dropped: notes missing a
# heading come back naming the missing headings, and the history is left
# untouched — a half-written set of notes must never cost the run its context.
#
# The rebuild itself lives in agent.sw (compact_rebuild): a tool handler runs
# in a short-lived worker process with no view of the conversation, so this
# handler only validates, saves, and hands the notes back to run_turn.
#
# Marker the rebuild looks for — anything else is an ordinary tool result.
fun COMPACT_MARKER() { "SWARM_CODE_COMPACT\n" }

# Every set of notes must carry these (plan decision 3: goal, done, files
# and why, current hypothesis, exact errors with line numbers, next step).
fun notes_sections() {
    ["Goal", "Done", "Files", "Hypothesis", "Errors", "Next"]
}

# Names of the required headings absent from `notes` — [] when complete.
fun notes_missing_sections(notes) {
    missing_loop(notes_sections(), notes, [])
}

fun missing_loop(sections, notes, acc) {
    if (length(sections) == 0) { acc }
    else {
        s = hd(sections)
        rest = tl(sections)
        if (section_present(notes, s) == 'true') { missing_loop(rest, notes, acc) }
        else { missing_loop(rest, notes, list_append(acc, s)) }
    }
}

# The heading text of one line, or nil. Strips '#', spaces and trailing '#',
# so "# Goal" and "## Goal" both count; "## Goal — done" does not, because
# its text is not just the name (a heading is a heading, not a sentence).
fun heading_of(line) {
    if (string_starts_with(line, "#") == 'true') {
        t = string_trim(string_replace(string_replace(line, "#", ""), " ", ""))
        if (string_length(t) == 0) { nil } else { t }
    } else { nil }
}

fun notes_headings(lines, acc) {
    if (length(lines) == 0) { acc }
    else {
        line = heading_of(to_string(hd(lines)))
        rest = tl(lines)
        if (line == nil) { notes_headings(rest, acc) }
        else { notes_headings(rest, list_append(acc, line)) }
    }
}

fun has_heading(notes, section) {
    hs = notes_headings(string_split(to_string(notes), "\n"), [])
    in_list_s(hs, section)
}

# A section is there when a heading line is exactly the name, or starts with
# it followed by a separator — "## Goal", "## Goal — write the endpoint",
# "## Goal: none". Real models write the second form, and rejecting it sent
# them back "missing headings: Goal, Done, Files, …" on notes that named all
# six, so they retried with the same prose and the ceiling kept firing.
fun section_present(notes, section) {
    section_present_from(string_split(to_string(notes), "\n"), section, 0)
}

fun section_present_from(lines, section, i) {
    if (i >= length(lines)) { 'false' }
    else {
        line = to_string(nth_at(lines, i))
        if (head_is_section(line, section) == 'true') { 'true' }
        else { section_present_from(lines, section, i + 1) }
    }
}

fun head_is_section(line, section) {
    if (string_starts_with(line, "#") != 'true') { 'false' }
    else {
        body = string_trim(string_replace(line, "#", ""))
        if (body == section) { 'true' }
        else {
            n = string_length(section)
            if (string_length(body) <= n) { 'false' }
            else {
                pre = string_sub(body, 0, n)
                if (pre != section) { 'false' }
                else {
                    # The separator is the first thing after the name
                    # ("Goal: x") or after one space ("Goal — x").
                    # Real notes use the second form, and that was the shape the
                    # live run's notes had.
                    nxt = string_sub(body, n, 1)
                    rest = if (nxt == " ") { string_sub(body, n + 1, string_length(body) - (n + 1)) }
                           else { string_sub(body, n, string_length(body) - n) }
                    rest = string_trim(rest)
                    if (string_length(rest) == 0) { 'false' }
                    else {
                        # string_sub slices BYTES, so an em-dash needs
                        # starts_with, not a one-character read.
                        if (string_starts_with(rest, ":") == 'true' ||
                            string_starts_with(rest, "-") == 'true' ||
                            string_starts_with(rest, "—") == 'true') { 'true' }
                        else { 'false' }
                    }
                }
            }
        }
    }
}

# A heading with nothing under it — the next non-blank thing is another
# heading or the end of the notes.
fun heading_empty(notes, section) {
    heading_empty_from(string_split(to_string(notes), "\n"), section, 0)
}

fun heading_empty_from(lines, section, i) {
    if (i >= length(lines)) { 'false' }
    else {
        line = to_string(nth_at(lines, i))
        if (heading_of(line) == section) { next_is_content(lines, i + 1) }
        else { heading_empty_from(lines, section, i + 1) }
    }
}

fun next_is_content(lines, i) {
    if (i >= length(lines)) { 'true' }
    else {
        line = to_string(nth_at(lines, i))
        if (string_length(string_trim(line)) == 0) { next_is_content(lines, i + 1) }
        else { if (heading_of(line) == nil) { 'false' } else { 'true' } }
    }
}

fun in_list_s(lst, item) {
    if (length(lst) == 0) { 'false' }
    else { if (hd(lst) == item) { 'true' } else { in_list_s(tl(lst), item) }}
}

# tools.sw had no nth_at; the heading scan needs index access into the split
# notes without walking the list twice.
fun nth_at(lst, i) {
    if (i == 0) { hd(lst) } else { nth_at(tl(lst), i - 1) }
}

# 'true' when every required heading is present AND has content under it.
fun notes_ok(notes) {
    if (string_length(string_trim(to_string(notes))) == 0) { 'false' }
    else {
        missing = notes_missing_sections(notes)
        if (length(missing) > 0) { 'false' }
        else { all_filled(notes_sections(), notes, 'true') }
    }
}

fun all_filled(sections, notes, ok) {
    if (length(sections) == 0) { ok }
    else {
        s = hd(sections)
        if (heading_empty(notes, s) == 'true') { 'false' }
        else { all_filled(tl(sections), notes, ok) }
    }
}

fun empty_sections(sections, notes, acc) {
    if (length(sections) == 0) { acc }
    else {
        s = hd(sections)
        rest = tl(sections)
        if (section_present(notes, s) == 'true' && heading_empty(notes, s) == 'true') {
            empty_sections(rest, notes, list_append(acc, s))
        } else { empty_sections(rest, notes, acc) }
    }
}

# "" when the notes are complete; otherwise an error naming what is wrong,
# so the model can fix them instead of guessing.
fun notes_error(notes) {
    if (string_length(string_trim(to_string(notes))) == 0) {
        "error: compact needs notes. Write them — markdown with a heading for " ++
        "each of Goal, Done, Files, Hypothesis, Errors, Next — and call " ++
        "compact again. Nothing was compacted."
    }
    else {
        missing = notes_missing_sections(notes)
        empties = empty_sections(notes_sections(), notes, [])
        if (length(missing) == 0 && length(empties) == 0) { "" }
        else {
            parts = []
            if (length(missing) > 0) {
                parts = list_append(parts,
                    "missing headings: " ++ join_secs(missing, ", "))
            }
            if (length(empties) > 0) {
                parts = list_append(parts,
                    "headings with nothing under them: " ++ join_secs(empties, ", "))
            }
            "error: your notes are incomplete (" ++ join_secs(parts, "; ") ++
            "). Required headings, each with content under it: Goal, Done, " ++
            "Files, Hypothesis, Errors, Next. Nothing was compacted — the " ++
            "history is unchanged, so fix the notes and call compact again."
        }
    }
}

# Join `lst` with `sep`. The second argument is the separator — the loop used
# to treat it as the running accumulator, so join_secs(parts, "; ") began
# already holding "; ", prefixed its first element with it as well, and the
# notes error read "incomplete (; , missing headings: …)".
fun join_secs(lst, sep) { join_secs_with(lst, sep, "", 'true') }

fun join_secs_with(lst, sep, acc, first) {
    if (length(lst) == 0) { acc }
    else {
        e = to_string(hd(lst))
        rest = tl(lst)
        next_acc = if (first == 'true') { e } else { acc ++ sep ++ e }
        join_secs_with(rest, sep, next_acc, 'false')
    }
}

fun do_compact(args, opts) {
    notes_v = map_get(args, 'notes')
    notes = if (notes_v == nil) { "" } else { to_string(notes_v) }
    err = notes_error(notes)
    if (string_length(err) > 0) { err }
    else {
        saved = save_notes(notes, opts)
        if (saved == nil) {
            "error: compact could not save the notes to the session folder — " ++
            "nothing was compacted."
        } else {
            # The rebuild happens on the main process, where the history
            # lives; run_turn reads this back.
            COMPACT_MARKER() ++ saved ++ "\n" ++ notes
        }
    }
}

# Append the notes to <session>/notes.md, newest last, each block headed by
# its timestamp — the whole compaction history of the card stays readable.
# Returns the notes-file path, or nil when it could not be written.
fun save_notes(notes, opts) {
    dir = notes_dir(opts)
    if (dir == nil) { nil }
    else {
        file_mkdir(dir)
        path = dir ++ "/notes.md"
        prior = if (file_exists(path) == 'true') { file_read(path) } else { nil }
        prior_txt = if (prior == nil) { "" } else { to_string(prior) }
        sep = if (string_length(prior_txt) == 0) { "" } else { "\n\n" }
        block = "# Compaction notes — " ++ to_string(timestamp()) ++ " ms" ++
                " · turn " ++ turn_of(opts) ++ "\n\n" ++
                string_trim(notes) ++ "\n"
        ok = file_write(path, prior_txt ++ sep ++ block)
        if (ok == nil) { nil } else { path }
    }
}

# Where notes.md lives: opts['notes_dir'], then SWARM_CODE_NOTES_DIR (a swarm
# run points it at <run>/cards/<id>/), then the session folder — the same
# precedence session_dir() uses for journals. opts first so a caller (a test,
# a card runner) can point it at its own folder without touching the env.
fun notes_dir(opts) {
    o = map_get(opts, 'notes_dir')
    if (o != nil && string_length(string_trim(to_string(o))) > 0) {
        string_trim(to_string(o))
    } else {
        env = getenv("SWARM_CODE_NOTES_DIR")
        if (env != nil && string_length(string_trim(to_string(env))) > 0) {
            string_trim(to_string(env))
        } else {
            senv = getenv("SWARM_CODE_SESSION_DIR")
            if (senv == nil || string_trim(to_string(senv)) == "") {
                home = getenv("HOME")
                if (home == nil) { nil } else { to_string(home) ++ "/.swarm-code/sessions" }
            } else { string_trim(to_string(senv)) }
        }
    }
}

fun turn_of(opts) {
    counters = map_get(opts, 'run_counters')
    if (counters == nil) { "?" }
    else {
        v = ets_get(counters, 'turns')
        if (v == nil) { "?" } else { to_string(v) }
    }
}

# git diff --stat for the worktree — part of the rebuilt context, so the
# model sees what it changed without rereading anything.
fun git_diff_stat() {
    r = run_sh(git_noninteractive_env() ++ "git diff --stat 2>&1 | head -n 60",
               git_timeout_s() * 1000)
    out = elem(r, 1)
    if (string_length(string_trim(out)) == 0) { "(no diff)" } else { out }
}

fun find_handler(entries, name) {
    if (length(entries) == 0) { nil }
    else {
        e = hd(entries)
        if (map_get(e, 'atom') == name) { map_get(e, 'handler') }
        else { find_handler(tl(entries), name) }
    }
}

# ============================================================
# Tool registry — single source of truth for handler dispatch.
#
# Each entry: %{atom, handler}. Handler is a lambda normalised to
# (args, opts) — wrappers ignore opts for arity-1 do_* fns.
#
# This is what used to be a 50-case if/else in exec(). New tools:
# add ONE entry below and an entry in ToolRegistry.all_tools() —
# atom dispatch is now data, not control flow.
# ============================================================
fun all_tools() {
    [
        %{atom: 'bash',               handler: fun(args, opts) { do_bash(args, opts) }},
        %{atom: 'read',               handler: fun(args, opts) { do_read(args) }},
        %{atom: 'write',              handler: fun(args, opts) { do_write(args, opts) }},
        %{atom: 'edit',               handler: fun(args, opts) { do_edit(args) }},
        %{atom: 'multi_edit',         handler: fun(args, opts) { do_multi_edit(args) }},
        %{atom: 'glob',               handler: fun(args, opts) { do_glob(args) }},
        %{atom: 'grep',               handler: fun(args, opts) { do_grep(args) }},
        %{atom: 'todo_write',         handler: fun(args, opts) { do_todo_write(args, opts) }},
        %{atom: 'compact',            handler: fun(args, opts) { do_compact(args, opts) }},
        %{atom: 'web_fetch',          handler: fun(args, opts) { do_web_fetch(args, opts) }},
        %{atom: 'web_search',         handler: fun(args, opts) { do_web_search(args) }},
        %{atom: 'remember',           handler: fun(args, opts) { do_remember(args, opts) }},
        %{atom: 'recall',             handler: fun(args, opts) { do_recall(args, opts) }},
        %{atom: 'memory_list',        handler: fun(args, opts) { do_memory_list(args, opts) }},
        %{atom: 'forget',             handler: fun(args, opts) { do_forget(args, opts) }},
        %{atom: 'learn_skill',        handler: fun(args, opts) { do_learn_skill(args) }},
        %{atom: 'recall_skill',       handler: fun(args, opts) { do_recall_skill(args) }},
        %{atom: 'forget_skill',       handler: fun(args, opts) { do_forget_skill(args) }},
        %{atom: 'skill_list',         handler: fun(args, opts) { do_skill_list(args) }},
        %{atom: 'session_search',     handler: fun(args, opts) { do_session_search(args) }},
        %{atom: 'read_image',         handler: fun(args, opts) { do_read_image(args, opts) }},
        %{atom: 'background',         handler: fun(args, opts) { do_background(args, opts) }},
        %{atom: 'bg_status',          handler: fun(args, opts) { do_bg_status(args, opts) }},
        %{atom: 'bg_result',          handler: fun(args, opts) { do_bg_result(args, opts) }},
        %{atom: 'bg_server',          handler: fun(args, opts) { do_bg_server(args, opts) }},
        %{atom: 'bg_tail',            handler: fun(args, opts) { do_bg_tail(args, opts) }},
        %{atom: 'bg_kill',            handler: fun(args, opts) { do_bg_kill(args, opts) }},
        %{atom: 'sys_stats',          handler: fun(args, opts) { Telemetry.sys_stats() }},
        %{atom: 'heartbeat_status',   handler: fun(args, opts) { do_heartbeat_status(opts) }},
        %{atom: 'git_status',         handler: fun(args, opts) { do_git_status(args) }},
        %{atom: 'git_diff',           handler: fun(args, opts) { do_git_diff(args) }},
        %{atom: 'git_commit',         handler: fun(args, opts) { do_git_commit(args) }},
        %{atom: 'run_tests',          handler: fun(args, opts) { do_run_tests(args) }},
        %{atom: 'code_search',        handler: fun(args, opts) { do_code_search(args) }},
        %{atom: 'sw_check',           handler: fun(args, opts) { do_sw_check(args) }},
        %{atom: 'log_wait',           handler: fun(args, opts) { do_log_wait(args, opts) }},
        %{atom: 'file_watch',         handler: fun(args, opts) { do_file_watch(args) }},
        %{atom: 'browser_launch',     handler: fun(args, opts) { do_browser_launch(args, opts) }},
        %{atom: 'browser_navigate',   handler: fun(args, opts) { do_browser_navigate(args, opts) }},
        %{atom: 'browser_click',      handler: fun(args, opts) { do_browser_click(args, opts) }},
        %{atom: 'browser_type',       handler: fun(args, opts) { do_browser_type(args, opts) }},
        %{atom: 'browser_screenshot', handler: fun(args, opts) { do_browser_screenshot(args, opts) }},
        %{atom: 'browser_get_text',   handler: fun(args, opts) { do_browser_get_text(args, opts) }},
        %{atom: 'browser_get_html',   handler: fun(args, opts) { do_browser_get_html(args, opts) }},
        %{atom: 'browser_evaluate',   handler: fun(args, opts) { do_browser_evaluate(args, opts) }},
        %{atom: 'browser_close',      handler: fun(args, opts) { do_browser_close(args, opts) }},
        %{atom: 'browser_console',    handler: fun(args, opts) { do_browser_console(args, opts) }}
    ]
}

# ------------------------------------------------------------
# Timeout infrastructure
# ------------------------------------------------------------
# Every tool that shells out runs through `shell_managed(cmd, ms)` (a swarmrt
# builtin): it runs the command in its OWN process group, enforces the timeout
# in C, and on timeout/ESC kills the WHOLE process group (TERM→KILL) — so a hung
# command (tail -f, stuck DNS, unresponsive git remote, or a leaked grandchild)
# can never pin the agent. The old perl-`alarm` `with_timeout` wrapper was
# removed: it only SIGALRM'd the direct child (leaking grandchildren) and left
# swarmrt's shell() polling for an exit file that never arrived → a multi-minute
# wedge. These constants supply the per-tool budgets in SECONDS; callers pass
# `* 1000` to shell_managed. Helper pipelines go through run_sh (stdin from
# /dev/null — a child must never read the terminal or the MCP server's
# JSON-RPC stream); bash runs Util.noninteractive_wrap. Timeouts mirror Claude Code:
#   bash:       120s default, 600s max, overridable via timeout_ms arg
#   git/search: 30s · web_fetch: 45s · read-probes: 5s
# ------------------------------------------------------------
fun bash_default_timeout_s() { 120 }
fun bash_max_timeout_s() { 600 }
fun search_timeout_s() { 30 }
fun git_timeout_s() { 30 }
fun fetch_timeout_s() { 45 }

# Extract a host label from a URL for the web_fetch pre-flight line.
# "https://github.com/a/b?x=1" → "github.com". Falls back to "web_fetch"
# when the URL is empty or yields no host. Pure string ops, no parsing libs.
fun fetch_host_label(url) {
    s = to_string(url)
    after_scheme = if (string_contains(s, "://") == 'true') {
        elem_or(string_split(s, "://"), 1, s)
    } else { s }
    host_and_more = elem_or(string_split(after_scheme, "/"), 0, after_scheme)
    # Drop any userinfo (user:pass@host) and trailing port.
    host = if (string_contains(host_and_more, "@") == 'true') {
        elem_or(string_split(host_and_more, "@"), 1, host_and_more)
    } else { host_and_more }
    bare = elem_or(string_split(host, ":"), 0, host)
    if (string_length(bare) == 0) { "web_fetch" } else { bare }
}

# Safe 0-indexed list access with a fallback when out of range.
fun elem_or(xs, i, fallback) {
    if (length(xs) == 0) { fallback }
    else { if (i <= 0) { hd(xs) }
    else { elem_or(tl(xs), i - 1, fallback) } }
}
fun read_probe_timeout_s() { 5 }

# Prefix that makes git non-interactive: never prompt for credentials,
# make any askpass call fail-fast (empty), and force ssh batch mode so a
# host-key/passphrase prompt errors out instead of blocking on a dead tty.
# Uses `export ...;` (NOT a leading `VAR=val cmd` assignment list) so the
# vars persist across the WHOLE `sh -c` — every git in an `&&` chain
# (add && commit && rev-parse), not just the first command.
fun git_noninteractive_env() {
    "export GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=true GIT_SSH_COMMAND='ssh -oBatchMode=yes'; "
}

# Format a result from shell_managed (a {code, output, interrupted} 3-tuple).
# When interrupted == 'true' the whole process GROUP was SIGKILLed — either
# by the wall-clock timeout (exit 124) or a user ESC/Ctrl-C (exit 130) — so
# any partial output is all we have. We distinguish the two so the model
# knows whether to retry with a bigger budget or to stop entirely.
fun format_managed_result(code, out, seconds, interrupted) {
    if (interrupted == 'true') {
        banner = if (code == 130) {
            "[stopped by user (ESC/Ctrl-C) — process group killed]\n"
        } else {
            "[timed out after " ++ to_string(seconds) ++ "s — process group killed]\n"
        }
        banner ++
        "(partial output below; the whole process tree was terminated. Retry with\n" ++
        " a larger timeout_ms, a tighter command, or run long jobs in the background.)\n\n" ++
        out
    } else {
        "[exit " ++ to_string(code) ++ "]\n" ++ out
    }
}

# Clamp a millisecond timeout into [1000, bash_max_timeout_s() * 1000]
# and convert to seconds. Handles the model passing nil, a string, or
# a silly number. Returns a positive integer seconds count.
fun resolve_bash_timeout_s(timeout_ms_raw) {
    if (timeout_ms_raw == nil) { bash_default_timeout_s() }
    else {
        ms = to_string(timeout_ms_raw)
        parsed = parse_int_safe(ms, bash_default_timeout_s() * 1000)
        max_ms = bash_max_timeout_s() * 1000
        clamped = if (parsed <= 0) { bash_default_timeout_s() * 1000 }
                  else { if (parsed > max_ms) { max_ms } else { parsed } }
        # Floor division to seconds, minimum 1s.
        s = clamped / 1000
        if (s < 1) { 1 } else { s }
    }
}

fun parse_int_safe(s, fallback) {
    parse_int_safe_loop(s, 0, 0, fallback, 'false')
}

fun parse_int_safe_loop(s, i, acc, fallback, saw_digit) {
    if (i >= string_length(s)) {
        if (saw_digit == 'true') { acc } else { fallback }
    } else {
        ch = string_sub(s, i, 1)
        d = digit_of(ch)
        if (d < 0) {
            if (saw_digit == 'true') { acc } else { fallback }
        } else {
            parse_int_safe_loop(s, i + 1, acc * 10 + d, fallback, 'true')
        }
    }
}

fun digit_of(ch) {
    if (ch == "0") { 0 } else { if (ch == "1") { 1 }
    else { if (ch == "2") { 2 } else { if (ch == "3") { 3 }
    else { if (ch == "4") { 4 } else { if (ch == "5") { 5 }
    else { if (ch == "6") { 6 } else { if (ch == "7") { 7 }
    else { if (ch == "8") { 8 } else { if (ch == "9") { 9 }
    else { 0 - 1 }}}}}}}}}}
}

# ------------------------------------------------------------
# bash
# ------------------------------------------------------------
# Output is capped at BOTH 100 lines and 6KB. Commands like `ls -R`
# on large trees produce 400+ short lines that fit under the byte
# cap but blow the model's effective context anyway. The truncation
# marker tells the model to use a tighter query next time.
#
# Accepts an optional `timeout_ms` (1000..600000, default 120000) that
# bounds the classic foreground path: a hung command has its whole
# process group killed by shell_managed and the model is told to retry
# with a larger budget.
#
# Claude-Code-style auto-background: in an interactive session (bg_table
# present, not headless / subagent / mcp_server) a command that is still
# running after `background_after_ms` (default 15000; 0 = never) is
# detached into a Background task and control returns to the model with a
# task id + log path — a heartbeat `bg_done` wake fires when it finishes.
# ESC during the foreground wait kills the whole process group. In that
# auto-background path `timeout_ms` is SUPERSEDED: the task is NOT killed
# at timeout, it is backgrounded and keeps running; the 600s foreground
# ceiling only applies to the shell_managed (foreground) path. Pass
# `run_in_background: true` to detach immediately without waiting.
#
# Non-interactive by default. Every command runs with:
#   * stdin redirected from /dev/null (no tool can read from a tty)
#   * CI=1, DEBIAN_FRONTEND=noninteractive, NO_COLOR=1 in env
# This prevents scaffolders like `npm create vite`, `cargo new`,
# `yarn create`, and apt from hanging on prompts that would never
# be answered. CI=1 also makes most tools skip interactive wizards.
fun do_bash(args, opts) {
    cmd = map_get(args, 'command')
    if (cmd == nil) {
        "error: missing 'command' argument"
    } else {
        cmd_s = to_string(cmd)
        refusal = sudo_refusal(cmd_s)
        if (refusal != nil) { refusal }
        else {
            bg_table = map_get(opts, 'bg_table')
            run_bg = bash_run_in_background(args)
            after_ms = bash_background_after_ms(args)
            eligible = bash_auto_bg_eligible(opts, bg_table)
            # Explicit detach wins: return a task id immediately.
            if (run_bg == 'true' && bg_table != nil) {
                bash_launch_bg(bg_table, cmd_s)
            } else {
                # Auto-background only in an interactive session and only when
                # the caller didn't set background_after_ms=0 (which pins the
                # classic blocking path). Otherwise: EXACTLY the old foreground.
                auto = if (eligible == 'true' && after_ms > 0) { 'true' } else { 'false' }
                if (auto == 'true') {
                    bash_auto_bg(bg_table, cmd_s, after_ms)
                } else {
                    bash_foreground(cmd_s, map_get(args, 'timeout_ms'))
                }
            }
        }
    }
}

# Sudo guard — outright block unless explicitly enabled. The model has no
# safe way to enter a sudo password, and the ambient setuid escalation risk
# is too high to gate behind only a prompt (which the dangerous-command gate
# already does). Token-aware (CommandGuard: `sudo<TAB>ls`, `env sudo …`,
# `$(sudo …)` all count; the word "sudo" inside an echo'd string doesn't),
# and applied to every command-running tool, not just bash.
# Set SWARM_CODE_ALLOW_SUDO=1 to opt back in. Returns nil or the error.
fun sudo_refusal(cmd_s) {
    if (getenv("SWARM_CODE_ALLOW_SUDO") == "1") { nil }
    else { if (CommandGuard.uses_sudo(cmd_s) == 'true') {
        "error: sudo is disabled — set SWARM_CODE_ALLOW_SUDO=1 to enable (acknowledge that an agent running sudo is high-risk)"
    } else { nil }}
}

# Classic blocking path: run under shell_managed with the resolved timeout.
# shell_managed runs the command in its own process group, enforces the
# timeout in C, killpg's the WHOLE tree on timeout, and lets a user ESC stop
# a hung command mid-run. This is byte-for-byte the pre-auto-bg behaviour.
fun bash_foreground(user_cmd, timeout_raw) {
    t_s = resolve_bash_timeout_s(timeout_raw)
    noninteractive = noninteractive_wrap(user_cmd)
    r = shell_managed(noninteractive, t_s * 1000)
    code = elem(r, 0)
    out = elem(r, 1)
    interrupted = elem(r, 2)
    line_capped = truncate_output_lines(out, bash_max_lines())
    byte_capped = truncate_output(line_capped, bash_output_cap())
    format_managed_result(code, byte_capped, t_s, interrupted)
}

# run_in_background arrives from JSON as atom 'true'/'false' OR a "true"
# string — belt-and-braces both (the atom/string trap that shipped a bug).
fun bash_run_in_background(args) {
    b = map_get(args, 'run_in_background')
    if (b == 'true') { 'true' }
    else { if (to_string(b) == "true") { 'true' } else { 'false' } }
}

# background_after_ms: nil → 15000; 0 → disables auto-bg (blocking path);
# otherwise clamped to [500, 600000]. Non-numeric junk falls back to default.
fun bash_background_after_ms(args) {
    raw = map_get(args, 'background_after_ms')
    if (raw == nil) { 15000 }
    else {
        parsed = parse_int_safe(to_string(raw), 15000)
        if (parsed == 0) { 0 }
        else { if (parsed < 500) { 500 }
        else { if (parsed > 600000) { 600000 } else { parsed } } }
    }
}

# Auto-bg is interactive-only: needs a bg_table and must NOT be headless,
# a subagent, or the mcp_server context. execution_context is a STRING —
# compare via to_string (atom 'x' == "x" is always false, silently).
fun bash_auto_bg_eligible(opts, bg_table) {
    if (bg_table == nil) { 'false' }
    else { if (map_get(opts, 'headless') == 'true') { 'false' }
    else { if (map_get(opts, 'is_subagent') == 'true') { 'false' }
    else { if (to_string(map_get(opts, 'execution_context')) == "mcp_server") { 'false' }
    else { 'true' } } } }
}

# First ~40 chars of the command as a human label.
fun bash_label(cmd_s) {
    if (string_length(cmd_s) <= 40) { cmd_s } else { string_sub(cmd_s, 0, 40) }
}

# Explicit detach — launch and return a task id immediately, no wait.
fun bash_launch_bg(bg_table, cmd_s) {
    id = Background.launch_cmd(bg_table, noninteractive_wrap(cmd_s), cmd_s, bash_label(cmd_s))
    # launch returns an "error: ..." STRING if shell_detached failed — surface
    # it directly instead of treating the error string as a task id.
    if (string_starts_with(to_string(id), "error") == 'true') { id }
    else {
        "[backgrounded] task " ++ id ++ " — log: " ++ Background.log_path_for(bg_table, id) ++
            "\n(bg_tail / bg_result / bg_kill to manage; you'll get a bg_done wake when it finishes)"
    }
}

# Auto-background: launch detached, then wait up to after_ms in the
# foreground. Three outcomes: finished within budget (format like the
# foreground contract), ESC (kill the whole pgroup, return partial tail),
# or budget exhausted (leave it running so the heartbeat's bg_done fires).
fun bash_auto_bg(bg_table, cmd_s, after_ms) {
    # Same wrapped script as the foreground path, so a command behaves the
    # same whichever way it ends up running (CI=1 env, comments, heredocs).
    id = Background.launch_cmd(bg_table, noninteractive_wrap(cmd_s), cmd_s, bash_label(cmd_s))
    # launch returns an "error: ..." STRING if shell_detached failed — surface
    # it directly (no task exists to wait on, claim, or release).
    if (string_starts_with(to_string(id), "error") == 'true') { id }
    else {
        # Claim the task so the heartbeat's poll_loop won't finalize it out from
        # under us and fire a spurious bg_done: this foreground wait owns the
        # result until we return it or hand the task off to the heartbeat.
        Background.fg_claim(bg_table, id)
        deadline = timestamp() + after_ms
        outcome = bash_wait_loop(bg_table, id, deadline)
        if (outcome == 'esc') {
            # kill_task already fired inside the loop; release + hand back tail.
            Background.fg_release(bg_table, id)
            "[interrupted] bash stopped by user (ESC)\n" ++
                Background.tail_log(bg_table, id, 40)
        } else {
            if (outcome == 'pending') {
                # Budget exhausted → hand off to the heartbeat: release the claim
                # so poll_loop can finalize it and fire bg_done on completion.
                Background.fg_release(bg_table, id)
                path = Background.log_path_for(bg_table, id)
                "[backgrounded after " ++ to_string(after_ms / 1000) ++ "s] still running — task " ++
                    id ++ ", log: " ++ path ++ "\n\nlast output:\n" ++
                    Background.tail_log(bg_table, id, 20) ++
                    "\n(bg_tail " ++ id ++ " to watch; bg_kill to stop; a bg_done wake fires on completion)"
            } else {
                # done / error (natural completion) → we finalized it ourselves in
                # bash_wait_loop, so release the claim (poll_loop skips non-pending
                # tasks anyway) and match the foreground contract: "[exit N]\n" ++
                # log, capped by lines then bytes exactly like bash_foreground.
                Background.fg_release(bg_table, id)
                exit_code = ets_get(bg_table, id ++ "/exit")
                log_out = Background.tail_log(bg_table, id, 400)
                line_capped = truncate_output_lines(log_out, bash_max_lines())
                byte_capped = truncate_output(line_capped, bash_output_cap())
                "[exit " ++ to_string(exit_code) ++ "]\n" ++ byte_capped
            }
        }
    }
}

# Self-tail-recursive foreground wait (deadline carried as an arg so it's a
# pure self tail-call — mutual recursion isn't TCO'd). Each round: finalize
# the task ourselves (no bg_done — we own the result if it finished here);
# if it left 'pending', drain any buffered stdin — a bare ESC / Ctrl-C aborts
# and kills the task, every other byte is captured as type-ahead (read_key is
# a no-op nil when not interactive) — then honour the deadline and sleep.
fun bash_wait_loop(bg_table, id, deadline) {
    st = Background.finalize_if_done(bg_table, id)
    if (st != 'pending') { st }
    else {
        drained = drain_stdin_keys()
        if (drained == 'esc') {
            Background.kill_task(bg_table, id)
            'esc'
        } else {
            if (timestamp() >= deadline) { 'pending' }
            else {
                sleep(150)
                bash_wait_loop(bg_table, id, deadline)
            }
        }
    }
}

# Drain ALL currently-buffered stdin bytes in one non-blocking pass (read_key(0)
# returns nil the instant the buffer empties). A bare ESC / Ctrl-C returns 'esc'
# to abort the wait; every other byte is type-ahead — deposited into the runtime
# pending-input ring so the next read_line seeds it instead of dropping it. This
# is a drain LOOP rather than one read per 150ms tick, so a queued ESC sitting
# behind other type-ahead isn't delayed a full poll-slice per preceding byte.
# Self-tail-recursive; returns the moment an interrupt byte is seen or the
# buffer empties ('none').
fun drain_stdin_keys() {
    k = read_key(0)
    if (k == nil) { 'none' }
    else { if (k == 27 || k == 3) { 'esc' }
    else {
        stdin_pending_push(bytes_to_string(byte(k)))
        drain_stdin_keys()
    }}
}

# Wrap a user command so that it:
#   - runs with CI=1 and friends exported (so every child process,
#     including npm/cargo/pip subcommands, sees them)
#   - reads stdin from /dev/null (closes the tty ghost)
#   - merges stderr into stdout for capture — INCLUDING sh's own syntax
#     errors, so the model sees why a command didn't parse
# The command goes in on its own lines (see Util.noninteractive_wrap), so a
# trailing `# comment` or a final heredoc terminator can't eat the wrapper.
fun noninteractive_wrap(user_cmd) {
    root = getenv("SWARM_CODE_ROOT")
    root_env = if (root == nil || string_trim(to_string(root)) == "") { "" }
               else { "cd " ++ Util.shell_q(to_string(root)) ++ " && " }
    Util.noninteractive_wrap(root_env ++ to_string(user_cmd))
}

fun bash_max_lines() { 100 }

# ------------------------------------------------------------
# read
# ------------------------------------------------------------
fun do_read(args) {
    p = resolve_path_arg(args)
    # offset is 1-based line number to start at (Claude Code semantics).
    # limit is max lines to return. Both optional; defaults match CC.
    offset_raw = map_get(args, 'offset')
    limit_raw = map_get(args, 'limit')
    # parse_int_safe, not to_int: the to_int BUILTIN returns nil for junk
    # like "abc", which then leaked into the line numbers as "nil".
    offset_n = if (offset_raw == nil) { 1 } else { parse_int_safe(to_string(offset_raw), 1) }
    limit_n = if (limit_raw == nil) { 2000 } else { parse_int_safe(to_string(limit_raw), 2000) }
    offset = if (offset_n < 1) { 1 } else { offset_n }
    limit = if (limit_n < 1) { 2000 } else { limit_n }
    if (p == nil) {
        "error: missing 'path' argument"
    } else {
        rguard = PathGuard.validate_read(to_string(p))
        if (rguard != "ok") { rguard }
        else {
            read_file_capped(p, offset, limit)
        }
    }
}

fun read_file_capped(path, offset, limit) {
    pq = Util.shell_q(to_string(path))
    # Regular-file guard FIRST. `test -f` is false for FIFOs, char/block
    # devices, sockets, and directories. Reading any of those (e.g. a named
    # pipe with no writer, or /dev/stdin) blocks FOREVER — `file`, `wc -c`,
    # and `head -c` would all hang, freezing the tool worker. Refuse before
    # touching the path. Every probe below is also timeout-guarded as a
    # backstop (a path on a dead NFS mount can hang even `test`).
    rf_r = run_sh(
        "if test -f " ++ pq ++ "; then echo reg; elif test -e " ++ pq ++
        "; then echo nonreg; else echo missing; fi", read_probe_timeout_s() * 1000)
    rf = string_trim(elem(rf_r, 1))
    if (elem(rf_r, 2) == 'true') {
        # Probe was killed by timeout/ESC (e.g. a dead NFS mount) — say so
        # rather than misreporting the path as a non-regular file.
        "error: read of " ++ to_string(path) ++ " was interrupted (timeout or ESC) " ++
        "before the file could be classified — the path may be on an unresponsive filesystem."
    } else { if (rf == "missing") {
        "error: file not found — " ++ to_string(path) ++
        "\n(Check the path; glob finds files by name.)"
    } else { if (rf != "reg") {
        "error: not a regular file — " ++ to_string(path) ++
        "\n(FIFOs, devices, sockets, and directories are refused to avoid a hang. " ++
        "Use bash with an explicit, bounded reader if you really need to.)"
    } else {
        # Check if file is binary before reading — binary content poisons the
        # model's context and causes empty responses. Binary means a NUL byte
        # in the first 8KB (git's heuristic). MIME types misclassify text —
        # libmagic reports .js/.ts as application/javascript — and `file` is
        # missing from many slim container images.
        nul_r = run_sh("head -c 8192 " ++ pq ++ " | tr -dc '\\000' | wc -c",
                              read_probe_timeout_s() * 1000)
        nul_count = parse_int_safe(string_trim(elem(nul_r, 1)), 0)
        if (nul_count == 0) {
            # Size guard: file_read() pulls the WHOLE file into memory (and
            # refuses anything over 1MB), so only files within that cap are
            # read in-process. Bigger ones are windowed by LINE with sed —
            # the old code loaded just `head -c 65000` and THEN applied
            # offset/limit, so offset 15000 of a 20,000-line file came back
            # empty with no marker. Either way the OUTPUT is capped.
            st = file_stat(to_string(path))
            size = if (st == nil) { 0 } else { map_get(st, 'size') }
            if (size == 0) {
                "[empty file] " ++ to_string(path) ++ " exists but has no content."
            } else { if (size <= file_read_cap()) {
                content = file_read(path)
                if (content == nil) {
                    "error: could not read " ++ path
                } else { if (string_length(content) != size) {
                    # A NUL byte past the first 8KB: file_read stopped at it.
                    read_window_streamed(path, pq, offset, limit,
                        "\n[note: this file contains NUL bytes after the first 8KB; they are not shown]")
                } else {
                    read_window_from_content(path, content, offset, limit)
                }}
            } else {
                read_window_streamed(path, pq, offset, limit, "")
            }}
        } else {
            # Best-effort label; `file` may not be installed.
            ft_r = run_sh("file --brief --mime-type " ++ pq ++ " 2>/dev/null",
                                 read_probe_timeout_s() * 1000)
            ft = string_trim(to_string(elem(ft_r, 1)))
            label = if (string_length(ft) == 0) { "binary" } else { "binary, " ++ ft }
            hint = if (string_starts_with(ft, "image/") == 'true') {
                "\nUse read_image to look at an image."
            } else {
                "\nUse bash with hexdump, xxd, strings, or file to inspect binary files."
            }
            "error: " ++ label ++ " file — " ++ to_string(path) ++ hint
        }
    } } }
}

# file_read's in-process cap (the runtime returns nil above it).
fun file_read_cap() { 1048576 }

# Window [offset, offset+limit) of an in-memory file (1-based offset).
fun read_window_from_content(path, content, offset, limit) {
    parts = string_split(content, "\n")
    # A final newline ends the last line; it doesn't start an empty one
    # (a 6-line file used to read back as 7 lines).
    lines = if (string_ends_with(content, "\n") == 'true' && length(parts) > 1) {
        take_first_lines(parts, length(parts) - 1, [])
    } else { parts }
    total = length(lines)
    if (offset > total) { read_past_eof(path, offset, total) }
    else {
        window = take_first_lines(drop_first_n(lines, offset - 1), limit, [])
        render_read_window(window, offset, total)
    }
}

# Window of a big file, selected by line number with sed (bounded: sed quits
# after the last wanted line, head -c caps the bytes). The first output line
# is the file's line count (wc -l, +1 when the last line has no newline).
fun read_window_streamed(path, pq, offset, limit, note) {
    last = offset + limit - 1
    cmd = "n=$(wc -l < " ++ pq ++ "); [ -n \"$(tail -c 1 " ++ pq ++ ")\" ] && n=$((n+1)); echo \"$n\"; " ++
          "sed -n '" ++ to_string(offset) ++ "," ++ to_string(last) ++ "p;" ++ to_string(last) ++ "q' " ++ pq ++
          " | head -c " ++ to_string(read_output_cap() + 1)
    r = run_sh(cmd, search_timeout_s() * 1000)
    if (elem(r, 2) == 'true') {
        "error: read of " ++ to_string(path) ++ " timed out after " ++ to_string(search_timeout_s()) ++
        "s (a very large file?) — use bash with sed -n 'A,Bp' for a specific range."
    } else {
        out = elem(r, 1)
        nl = string_index_of(out, "\n")
        total = if (nl < 0) { parse_int_safe(string_trim(out), 0) } else { parse_int_safe(string_trim(string_sub(out, 0, nl)), 0) }
        body = if (nl < 0) { "" } else { string_sub(out, nl + 1, string_length(out) - nl - 1) }
        if (offset > total) { read_past_eof(path, offset, total) }
        else {
            parts = string_split(body, "\n")
            lines = if (string_ends_with(body, "\n") == 'true' && length(parts) > 1) {
                take_first_lines(parts, length(parts) - 1, [])
            } else { parts }
            render_read_window(lines, offset, total) ++ note
        }
    }
}

fun read_past_eof(path, offset, total) {
    "error: offset " ++ to_string(offset) ++ " is past the end of " ++ to_string(path) ++
    " (" ++ to_string(total) ++ " lines) — use a smaller offset."
}

# Prefix each window line with its 1-based file line number + a tab —
# `N\t<content>`, the cat -n shape claude-code's Read emits (the edit /
# multi_edit prose tells the model to strip it before using a line as
# old_string). Numbers are ABSOLUTE file lines, so anchors stay right for a
# windowed read. The output is capped at read_output_cap() on a LINE
# boundary, and every cut says where to continue:
#   [output capped at N bytes — lines A-K of T shown; continue with offset=K+1]
#   [lines A-B of T shown — continue with offset=B+1]      (limit reached)
fun render_read_window(window, start, total) {
    r = cap_numbered_lines(window, start, read_output_cap(), [], 0)
    parts = elem(r, 0)
    last = elem(r, 1)
    capped = elem(r, 2)
    body = Util.join_all(parts)
    shown = to_string(start) ++ "-" ++ to_string(last) ++ " of " ++ to_string(total)
    if (capped == 'true') {
        body ++ "\n[output capped at " ++ to_string(read_output_cap()) ++ " bytes — lines " ++ shown ++
        " shown; continue with offset=" ++ to_string(last + 1) ++ "]"
    } else { if (last < total) {
        body ++ "\n[lines " ++ shown ++ " shown — continue with offset=" ++ to_string(last + 1) ++ "]"
    } else { body }}
}

# → {parts, last_line_number_included, capped}. A single line longer than
# the whole budget is cut (and flagged) rather than dropped.
fun cap_numbered_lines(lines, lineno, budget, acc, used) {
    if (length(lines) == 0) { {acc, lineno - 1, 'false'} }
    else {
        piece = to_string(lineno) ++ "\t" ++ hd(lines)
        sep = if (length(acc) == 0) { "" } else { "\n" }
        need = used + string_length(sep) + string_length(piece)
        if (need > budget) {
            if (length(acc) == 0) {
                {[string_sub(piece, 0, budget) ++ "…[line " ++ to_string(lineno) ++ " is " ++
                  to_string(string_length(hd(lines))) ++ " bytes — cut here; use bash (cut -c / head -c) for the rest]"],
                 lineno, 'true'}
            } else { {acc, lineno - 1, 'true'} }
        } else {
            cap_numbered_lines(tl(lines), lineno + 1, budget, list_append(acc, sep ++ piece), need)
        }
    }
}

fun drop_first_n(lst, n) {
    if (n <= 0) { lst }
    else { if (length(lst) == 0) { lst }
    else { drop_first_n(tl(lst), n - 1) }}
}

fun to_int(v) {
    s = to_string(v)
    parse_int_safe(s, 0)
}

# Count non-overlapping occurrences of `sub` in `s`. Used by edit /
# multi_edit to enforce "old_string must be unique in the file" without
# the false-positive bug of post-replace inspection (which fires when
# new_string itself contains old_string, e.g. "foo" → "foobar").
fun count_substrings(s, sub) {
    if (string_length(sub) == 0) { 0 }
    else {
        parts = string_split(s, sub)
        length(parts) - 1
    }
}

# ------------------------------------------------------------
# write
# ------------------------------------------------------------
# Create all parent directories of a file path (like `mkdir -p $(dirname path)`).
# file_mkdir is single-level POSIX mkdir, so we walk the path and create each
# ancestor in turn (EEXIST is harmless). Without this the FIRST write into any
# new project dir fails — the model then has to mkdir+retry, burning a full turn.
fun ensure_parent_dirs(path) {
    mkdir_walk(to_string(path), 0, "")
}

fun mkdir_walk(p, i, acc) {
    if (i >= string_length(p)) { 'ok' }
    else {
        ch = Util.char_at(p, i)   # whole UTF-8 char: a 1-byte cut of one is ""
        if (ch == "/") {
            if (string_length(acc) > 0) { file_mkdir(acc) }
            mkdir_walk(p, i + 1, acc ++ "/")
        } else {
            mkdir_walk(p, i + string_length(ch), acc ++ ch)
        }
    }
}

fun do_write(args, opts) {
    path = resolve_path_arg(args)
    content = map_get(args, 'content')
    if (path == nil) {
        "error: missing path"
    } else {
        if (content == nil) {
            "error: missing content"
        } else {
            guard = PathGuard.validate_write(to_string(path))
            if (guard != "ok") { guard }
            else {
                # Before clobbering an existing file, stash its prior bytes
                # so the caller can show a real overwrite diff. Display-only
                # (headless suppresses the render). Skipped for files ≥64KB —
                # a large paste isn't worth diffing in the preview.
                capture_write_prior(opts, to_string(raw_path_arg(args)), to_string(path))
                ensure_parent_dirs(to_string(path))
                rc = file_write(path, content)
                if (rc == 'ok') {
                    "ok: wrote " ++ to_string(string_length(content)) ++ " bytes to " ++ path
                } else {
                    "error: file_write failed for " ++ path
                }
            }
        }
    }
}

# Stash an about-to-be-overwritten file's prior content into the
# 'write_diff_table' ETS (keyed by the RAW path arg, matching
# resolve_path_key in agent.sw — `path` is the ~-expanded file), so show_edit_diff can render a real
# overwrite diff. No table (subagent / test opts) → no-op. Only for an
# existing file under 64KB; a fresh create or a huge blob is left alone.
fun capture_write_prior(opts, key, path) {
    wd = if (opts == nil) { nil } else { map_get(opts, 'write_diff_table') }
    if (wd == nil) { 'ok' }
    else {
        if (file_exists(path) == 'true') {
            prior = file_read(path)
            # file_read stops at a NUL byte: a length that disagrees with the
            # on-disk size means binary content — no (bogus) diff for that.
            st = file_stat(path)
            disk = if (st == nil) { 0 - 1 } else { map_get(st, 'size') }
            if (prior != nil && string_length(prior) < 65536 && string_length(prior) == disk) {
                ets_put(wd, key, prior)
            } else {
                # ≥64KB (or unreadable): clear any stale prior from an
                # earlier write to the same path so show_edit_diff doesn't
                # render a bogus diff against outdated content.
                ets_delete(wd, key)
            }
        } else {
            # Fresh create: same stale-entry guard (the path may have been
            # written before, then deleted out-of-band).
            ets_delete(wd, key)
        }
    }
}

# ------------------------------------------------------------
# edit — exact string replacement (single occurrence required)
# ------------------------------------------------------------
fun do_edit(args) {
    path = resolve_path_arg(args)
    old_s = map_get(args, 'old_string')
    new_s = map_get(args, 'new_string')
    replace_all = is_truthy(map_get(args, 'replace_all'))
    if (path == nil) { "error: missing path" }
    else {
        if (old_s == nil) { "error: missing old_string" }
        else {
            if (new_s == nil) { "error: missing new_string" }
            else { do_edit_impl(path, old_s, new_s, replace_all) }
        }
    }
}

# Coerce a JSON-decoded flag to a sw boolean atom. json_decode yields the
# atoms 'true'/'false' for JSON booleans, but a model may also send the
# strings "true"/"1" — accept all of them so a correctly-intended
# replace_all isn't silently dropped.
fun is_truthy(v) {
    if (v == 'true' || v == "true" || v == "1" || v == 1) { 'true' } else { 'false' }
}

# Replace EVERY occurrence of `old` in `s` with `new`, built from
# string_split + join so it is correct regardless of string_replace's
# all-vs-first semantics. Empty `old` is a no-op (caller guards against it).
fun replace_all_occ(s, old, new) {
    if (string_length(old) == 0) { s }
    else { join_with(string_split(s, old), new, "") }
}

fun join_with(parts, sep, acc) {
    if (length(parts) == 0) { acc }
    else {
        h = hd(parts)
        rest = tl(parts)
        piece = if (length(rest) == 0) { h } else { h ++ sep }
        join_with(rest, sep, acc ++ piece)
    }
}

fun do_edit_impl(path, old_s, new_s, replace_all) {
    guard = PathGuard.validate_write(to_string(path))
    if (guard != "ok") { guard }
    else { do_edit_impl_inner(path, old_s, new_s, replace_all) }
}

# Load a file for edit / multi_edit → {'ok', content} | {'missing', nil} |
# {'error', message}. file_read is C-string based with a 1MB cap: it stops at
# the first NUL byte (an edit then wrote back the truncated prefix and said
# "ok") and returns nil above 1MB (edit then took the file for MISSING, so
# old_string="" overwrote it with new_string). Comparing the loaded length
# with the on-disk size catches both — the whole file, not just a prefix.
fun load_for_edit(path) {
    p = to_string(path)
    st = file_stat(p)
    if (st == nil) { {'missing', nil} }
    else { if (map_get(st, 'is_dir') == 'true') { {'error', "error: " ++ p ++ " is a directory"} }
    else {
        size = map_get(st, 'size')
        if (size == 0) { {'ok', ""} }
        else { if (size > file_read_cap()) {
            {'error', "error: " ++ p ++ " is " ++ to_string(size) ++ " bytes — too large to edit safely " ++
                      "(edit/multi_edit handle files up to 1MB). Use bash (sed -i, python) for this file."}
        } else {
            c = file_read(p)
            if (c == nil) { {'error', "error: could not read " ++ p} }
            else { if (string_length(c) != size) {
                {'error', "error: " ++ p ++ " contains NUL bytes (binary data) — edit works on text and would " ++
                          "truncate it at the first NUL. The file was not modified; use bash/python for binary files."}
            } else { {'ok', c} }}
        }}
    }}
}

fun do_edit_impl_inner(path, old_s, new_s, replace_all) {
    loaded = load_for_edit(path)
    if (elem(loaded, 0) == 'error') { elem(loaded, 1) }
    else { do_edit_loaded(path, elem(loaded, 1), old_s, new_s, replace_all) }
}

fun do_edit_loaded(path, original, old_s, new_s, replace_all) {
    if (original == nil) {
        # Missing file. Empty old_string = create it with new_string.
        if (string_length(old_s) == 0) {
            # Same as write: create missing parent directories first.
            ensure_parent_dirs(to_string(path))
            rc_c = file_write(path, new_s)
            if (rc_c == 'ok') {
                "ok: created " ++ path ++ " (" ++ to_string(string_length(new_s)) ++ " bytes)"
            } else { "error: could not create " ++ path }
        } else {
            "error: file " ++ path ++ " does not exist. Use write to create it, or call edit with old_string=\"\" to initialize it with new_string."
        }
    } else {
        if (string_length(original) == 0) {
            # Empty file. Empty old_string = initialize. Non-empty = can't match.
            if (string_length(old_s) == 0) {
                rc_i = file_write(path, new_s)
                if (rc_i == 'ok') {
                    "ok: initialized " ++ path ++ " (" ++ to_string(string_length(new_s)) ++ " bytes)"
                } else { "error: could not write " ++ path }
            } else {
                "error: file " ++ path ++ " is empty. Use write to replace it, or edit with old_string=\"\" to populate it."
            }
        } else {
            if (string_length(old_s) == 0) {
                # Empty old_string on non-empty file = append new_string
                rc_a = file_write(path, original ++ new_s)
                if (rc_a == 'ok') {
                    "ok: appended " ++ to_string(string_length(new_s)) ++ " bytes to " ++ path
                } else { "error: could not write " ++ path }
            } else {
                # Count occurrences in the ORIGINAL — checking the
                # post-replace buffer would falsely fire whenever
                # new_string contains old_string as a substring.
                eol = crlf_adapt(original, old_s, new_s)
                old_s = elem(eol, 0)
                new_s = elem(eol, 1)
                occ = count_substrings(original, old_s)
                if (occ == 0) {
                    # Exact miss. Before failing, retry against normalized
                    # copies (curly→straight quotes, trailing-whitespace
                    # stripped) — most near-misses are a quote or a stray
                    # trailing space, not a real mismatch. Same transform is
                    # applied to new_string so the splice stays consistent.
                    norm = normalized_edit(original, old_s, new_s, replace_all)
                    if (norm == nil) {
                        "error: old_string not found in " ++ path ++ ":\n--- old_string ---\n" ++ old_s ++ "\n--- end ---\nCheck for trailing spaces, tabs-vs-spaces, or curly quotes, then copy the exact bytes from a fresh read."
                    } else {
                        rc_n = file_write(path, norm)
                        if (rc_n == 'ok') { "ok: edited " ++ path ++ " (matched after folding curly quotes)" }
                        else { "error: could not write " ++ path }
                    }
                } else { if (occ > 1 && replace_all == 'false') {
                    "error: old_string appears " ++ to_string(occ) ++ " times in " ++ path ++ " — add more context to make it unique, or pass replace_all=true to replace every occurrence"
                } else {
                    # occ == 1, OR occ > 1 with replace_all: replace_all_occ
                    # rewrites every match (it is a no-op past the first when
                    # occ == 1), so one path covers both cases.
                    edited = replace_all_occ(original, old_s, new_s)
                    rc_r = file_write(path, edited)
                    if (rc_r == 'ok') {
                        if (occ > 1) { "ok: edited " ++ path ++ " (" ++ to_string(occ) ++ " occurrences replaced)" }
                        else { "ok: edited " ++ path }
                    } else {
                        "error: could not write " ++ path
                    }
                }}
            }
        }
    }
}

# Models send LF-only strings, so a multi-line old_string never matched a
# CRLF file. When the file uses CRLF and the LF form isn't found, match and
# write with CRLF instead ({old, new}); an exact match always wins, so files
# with mixed line endings are left alone.
fun crlf_adapt(buffer, old_s, new_s) {
    if (string_contains(buffer, "\r\n") == 'true' &&
        string_contains(old_s, "\n") == 'true' &&
        string_contains(old_s, "\r") == 'false' &&
        count_substrings(buffer, old_s) == 0) {
        {to_crlf(old_s), to_crlf(new_s)}
    } else { {old_s, new_s} }
}

fun to_crlf(s) {
    if (string_contains(s, "\r") == 'true') { s }
    else { replace_all_occ(s, "\n", "\r\n") }
}

# ------------------------------------------------------------
# Edit normalization fallback (F7)
# ------------------------------------------------------------
# When an exact old_string match fails, retry with curly→straight quote
# folding — the single highest-hit-rate near-miss. CRITICAL: this is
# LOCATE-ONLY. We fold a COPY of the buffer purely to find the unique region
# that matches the folded old_string, then map that match's byte offsets back
# to the ORIGINAL buffer and splice ONLY that region with new_string. We never
# write back a globally-folded buffer (an earlier version did, which silently
# rewrote every other curly quote in the file). new_string is written exactly
# as the model supplied it.
#
# Only a UNIQUE folded match is accepted (occ != 1 → nil). Trailing-whitespace
# auto-normalization was deliberately dropped: stripping it correctly requires
# a region-local splice it can't do safely (a whole-file strip corrupts
# Markdown hard line-breaks and diff fixtures), and the exact-miss error
# already tells the model to check for stray trailing spaces.
fun normalized_edit(original, old_s, new_s, replace_all) {
    nold = fold_quotes(old_s)
    if (string_length(nold) == 0) { nil }
    else {
        nbuf = fold_quotes(original)
        occ = count_substrings(nbuf, nold)
        # Unique-only. Fuzzy + replace_all (multi-region splice) is intentionally
        # unsupported — too risky to splice several fuzzily-matched regions.
        if (occ != 1) { nil }
        else {
            pos_n = string_index_of(nbuf, nold)
            if (pos_n < 0) { nil }
            else {
                end_n = pos_n + string_length(nold)
                orig_start = map_norm_to_orig(original, pos_n)
                orig_end   = map_norm_to_orig(original, end_n)
                olen = string_length(original)
                # Exact bytes: string_sub snaps a cut to a UTF-8 boundary
                # (swarmrt #170), so in a non-UTF-8 file (a Latin-1 0xB0
                # right after the match) the tail would lose that byte.
                Util.byte_sub(original, 0, orig_start) ++ new_s ++
                    Util.byte_sub(original, orig_end, olen - orig_end)
            }
        }
    }
}

# Map a BYTE offset in fold_quotes(original) back to the BYTE offset in the
# ORIGINAL buffer. fold_quotes only ever rewrites a curly-quote char (>1 byte)
# to a 1-byte ASCII quote; every other char is byte-identical. We walk original
# char by char, accumulating the normalized byte length, and return the original
# byte offset the instant the normalized length reaches `target`. old_s is whole
# characters, so a match boundary always lands exactly on a char boundary.
fun map_norm_to_orig(original, target) {
    map_norm_to_orig_loop(string_chars(original), 0, 0, target)
}

fun map_norm_to_orig_loop(chars, orig_off, norm_off, target) {
    if (norm_off >= target) { orig_off }
    else { if (length(chars) == 0) { orig_off }
    else {
        c = hd(chars)
        ob = string_length(c)
        fb = string_length(fold_quote_char(c))
        map_norm_to_orig_loop(tl(chars), orig_off + ob, norm_off + fb, target)
    }}
}

# Fold the common curly quotes to their straight ASCII equivalents.
# string_chars is UTF-8 aware so each curly quote is one list element.
fun fold_quotes(s) {
    join_chars(map(fun(c) { fold_quote_char(c) }, string_chars(s)), "")
}

fun fold_quote_char(c) {
    if (c == "‘" || c == "’" || c == "ʼ" || c == "′") { "'" }
    else { if (c == "“" || c == "”" || c == "″") { "\"" }
    else { c }}
}

fun join_chars(lst, acc) {
    if (length(lst) == 0) { acc }
    else { join_chars(tl(lst), acc ++ hd(lst)) }
}

# ------------------------------------------------------------
# glob — find files by pattern (shell-backed)
# ------------------------------------------------------------
fun do_glob(args) {
    pattern = map_get(args, 'pattern')
    path = opt_path_arg(args, 'path')
    if (pattern == nil) {
        "error: missing 'pattern'"
    } else {
        base = if (path == nil || string_length(string_trim(to_string(path))) == 0) { "." }
               else { to_string(path) }
        pat = to_string(pattern)
        pat_q = Util.shell_q(pat)
        base_q = Util.shell_q(base)
        # ripgrep `--files -g` gives real glob semantics, but rg is
        # often unavailable to a plain /bin/sh (e.g. when it's only a
        # shell function, not a real binary). So the `find` fallback
        # below MUST be correct on its own.
        #
        # Glob → find conversion:
        #   `**/`  collapses to nothing — find's `-path` treats `*` as
        #          matching across `/`, and `**` means "zero or more"
        #          dirs, so `src/**/*.sw` must also match `src/x.sw`.
        #          Replacing `**/`→`*/` would have forced ≥1 dir.
        #   `**`   (leftover, no slash) → `*`.
        #   slash present → `-path '*<pat>'` (whole-path match).
        #   no slash      → `-name '<pat>'` (basename, any depth).
        pat_nogs = string_replace(pat, "**/", "")
        pat_find = string_replace(pat_nogs, "**", "*")
        find_expr = if (string_contains(pat_find, "/") == 'true') {
            "-path " ++ Util.shell_q("*" ++ pat_find)
        } else {
            "-name " ++ Util.shell_q(pat_find)
        }
        # The search root is ALWAYS passed explicitly (`.` by default): rg
        # with no path searches its STDIN whenever stdin isn't a tty. Both
        # rg and find then print `./`-prefixed paths for `.`, so one
        # `sed s|^\./||` gives clean relative paths either way (anchored
        # globs like `src/**/*.sw` still match — rg globs are relative to
        # the search root). stderr (a bad glob) goes to a private file and
        # is reported, instead of leaking onto the user's terminal.
        errf = search_errfile()
        cmd = "if command -v rg >/dev/null 2>&1; then " ++
              "rg --files --hidden --no-messages -g " ++ pat_q ++ " " ++ base_q ++ "; " ++
              "else find " ++ base_q ++ " -type f " ++ find_expr ++ " 2>/dev/null; fi 2>" ++ errfile_redirect(errf) ++
              " | sed 's|^\\./||' | head -n 101"
        result = run_sh(cmd, search_timeout_s() * 1000)
        out = elem(result, 1)
        interrupted = elem(result, 2)
        err = take_errfile(errf)
        if (interrupted == 'true') {
            "[timed out after " ++ to_string(search_timeout_s()) ++ "s on " ++ base ++ " — narrow the path]"
        } else {
            if (string_length(string_trim(out)) == 0) {
                if (string_length(err) > 0) { "error: glob failed: " ++ err }
                else { "(no matches)" }
            }
            else { glob_cap_notice(out) }
        }
    }
}

# The pipe fetches 101 lines: a 101st line means "more than 100 matched".
# Show 100 and SAY the list is capped — the old silent cap made big
# trees look smaller than they are.
fun glob_cap_notice(out) {
    lines = string_split(string_trim(out), "\n")
    if (length(lines) <= 100) { out }
    else {
        join_first_n(lines, 100, "") ++
        "\n[results capped at 100 — narrow the pattern or path]"
    }
}

fun join_first_n(lines, n, acc) {
    if (n <= 0 || length(lines) == 0) { acc }
    else {
        h = hd(lines)
        next = if (string_length(acc) == 0) { h } else { acc ++ "\n" ++ h }
        join_first_n(tl(lines), n - 1, next)
    }
}

# ------------------------------------------------------------
# grep — content search (shell-backed, ripgrep if available, 30s)
# ------------------------------------------------------------
fun do_grep(args) {
    pattern = map_get(args, 'pattern')
    if (pattern == nil) { "error: missing 'pattern'" }
    else {
        path = opt_path_arg(args, 'path')
        glob_arg = map_get(args, 'glob')
        mode = map_get(args, 'output_mode')
        hl = map_get(args, 'head_limit')
        base = if (path == nil || string_length(string_trim(to_string(path))) == 0) { "." }
               else { to_string(path) }
        pat_q = Util.shell_q(to_string(pattern))
        base_q = Util.shell_q(base)

        # Optional glob filter (rg --glob / mirrors Claude Code's Grep).
        glob_flag = if (glob_arg == nil) { "" }
                    else { " -g " ++ Util.shell_q(to_string(glob_arg)) }

        # output_mode: 'content' (default — file:line:text), 'count'
        # (-c), 'files_with_matches' (-l). Earlier do_grep ignored this
        # arg entirely even though the schema advertised it.
        rg_mode = if (mode == "files_with_matches") { " -l" }
                  else { if (mode == "count") { " -c" }
                  else { " -n --no-heading" }}
        grep_mode = if (mode == "files_with_matches") { " -rl" }
                    else { if (mode == "count") { " -rc" }
                    else { " -rn" }}

        # head_limit caps the result lines (digit-validated; default 100).
        head_n = if (hl == nil) { 100 }
                 else {
                     hs = to_string(hl)
                     if (is_digits_only(hs) == 'true') { parse_int_safe(hs, 100) }
                     else { 100 }
                 }

        # `if/then/else` (not `rg || grep`) so an rg run that finds
        # nothing doesn't fall through and re-run grep over the whole
        # tree. --hidden so dotfiles aren't skipped; -e so a pattern
        # starting with `-` isn't read as a flag. The fallback uses -E so
        # the regex dialect matches rg's (ERE-style groups/alternation).
        #
        # The search path is ALWAYS explicit (`.` by default): with no path
        # rg searches its STDIN when stdin isn't a tty — in --mcp-server
        # mode that is the JSON-RPC stream, so it blocked for 30s and
        # swallowed the client's next request. `sed s|^\./||` strips the
        # `./` prefix that `.` adds so `path:line:text` stays clean (the
        # model hands those paths back to read).
        #
        # stderr goes to a private file, not through the pipe: that's where
        # an invalid regex (`foo(`) is reported, and the old `… | head 2>&1`
        # sent it to the user's terminal while the model saw "(no matches)".
        # --no-messages / -s keep unreadable-file noise out of it.
        errf = search_errfile()
        cmd = "if command -v rg >/dev/null 2>&1; then " ++
              "rg --color=never --hidden --no-messages" ++ rg_mode ++ glob_flag ++
              " -e " ++ pat_q ++ " " ++ base_q ++ "; " ++
              "else grep -s -E" ++ grep_mode ++ " --color=never -e " ++ pat_q ++ " " ++ base_q ++ "; fi" ++
              " 2>" ++ errfile_redirect(errf) ++
              " | sed 's|^\\./||' | head -n " ++ to_string(head_n)
        result = run_sh(cmd, search_timeout_s() * 1000)
        out = elem(result, 1)
        interrupted = elem(result, 2)
        err = take_errfile(errf)
        if (interrupted == 'true') {
            "[timed out after " ++ to_string(search_timeout_s()) ++ "s on " ++ base ++ " — narrow the path]"
        } else {
            trimmed = truncate_output(out, grep_output_cap())
            if (string_length(string_trim(trimmed)) == 0) {
                if (string_length(err) > 0) {
                    "error: grep failed: " ++ err ++
                    "\n(For an invalid regex, escape literal ( ) [ ] { } . * + ? | with a backslash.)"
                } else { "(no matches)" }
            } else {
                if (string_length(err) > 0) { trimmed ++ "\n[grep stderr: " ++ err ++ "]" }
                else { trimmed }
            }
        }
    }
}

# Private temp file for a search pipeline's stderr (mkstemp → 0600, unique
# per call). nil if the temp dir is unusable — the command then discards
# stderr instead of leaking it onto the terminal.
fun search_errfile() {
    file_temp(tmp_dir() ++ "/swarm-code-search-")
}

fun errfile_redirect(errf) {
    if (errf == nil) { "/dev/null" } else { Util.shell_q(errf) }
}

# Read (capped, trimmed) and delete a search_errfile. "" when there was none.
fun take_errfile(errf) {
    if (errf == nil) { "" }
    else {
        raw = file_read(errf)
        file_delete(errf)
        if (raw == nil) { "" }
        else { string_trim(string_truncate(raw, 2000)) }
    }
}

fun tmp_dir() {
    t = getenv("TMPDIR")
    if (t == nil || string_length(to_string(t)) == 0) { "/tmp" }
    else {
        ts = to_string(t)
        if (string_ends_with(ts, "/") == 'true' && string_length(ts) > 1) {
            string_sub(ts, 0, string_length(ts) - 1)
        } else { ts }
    }
}

# shell_managed for the harness's own helper pipelines: stdin is /dev/null
# (Util.no_stdin). shell_managed children otherwise inherit swarm-code's
# stdin — the terminal, or the MCP server's JSON-RPC pipe.
fun run_sh(cmd, timeout_ms) {
    shell_managed(Util.no_stdin(cmd), timeout_ms)
}

# ------------------------------------------------------------
# helpers
# ------------------------------------------------------------

# Accept either 'path' or 'file_path' (Claude Code uses file_path), with a
# leading `~` / `~/` expanded to $HOME (see expand_home).
fun resolve_path_arg(args) {
    p = raw_path_arg(args)
    if (p == nil) { nil } else { expand_home(p) }
}

fun raw_path_arg(args) {
    p = map_get(args, 'path')
    if (p != nil) { p } else { map_get(args, 'file_path') }
}

# `~` / `~/…` → $HOME. Tool paths never pass through a shell unquoted, so
# nothing expanded them: `read ~/.bashrc` said "file not found" and
# `write ~/x` created a literal `./~/` directory in the cwd. (`~user` is
# left alone.)
fun expand_home(p) {
    s = to_string(p)
    home = getenv("HOME")
    if (home == nil) { s }
    else { if (s == "~") { to_string(home) }
    else { if (string_starts_with(s, "~/") == 'true') {
        to_string(home) ++ string_sub(s, 1, string_length(s) - 1)
    } else { s }}}
}

# An optional directory/file arg for search/wait tools: nil stays nil.
fun opt_path_arg(args, key) {
    v = map_get(args, key)
    if (v == nil) { nil } else { expand_home(v) }
}

# Truncate long output to prevent context blowup.
#
# Old version kept ONLY the head — exactly wrong for long builds where
# the useful bits (errors, final status) land at the END. New version
# keeps both ends: 40% from the head (setup context) + 60% from the
# tail (where the action is), separated by a `[N bytes elided]` marker.
fun truncate_output(s, cap) {
    n = string_length(s)
    if (n <= cap) { s }
    else {
        head_bytes = cap * 4 / 10
        tail_bytes = cap - head_bytes
        elided = n - head_bytes - tail_bytes
        head_part = string_sub(s, 0, head_bytes)
        tail_part = string_sub(s, n - tail_bytes, tail_bytes)
        head_part ++
        "\n\n...[" ++ to_string(elided) ++ " bytes elided — " ++
        "use a tighter query (grep/head/tail/sed) for a specific slice]...\n\n" ++
        tail_part
    }
}

# Truncate output to a maximum number of lines. Keeps the first 30%
# and last 70% with an elision marker between — the tail usually has
# the error / final status from a long build.
fun truncate_output_lines(s, max_lines) {
    lines = string_split(s, "\n")
    total = length(lines)
    if (total <= max_lines) { s }
    else {
        head_lines = max_lines * 3 / 10
        tail_lines = max_lines - head_lines
        elided = total - head_lines - tail_lines
        head_part = take_first_lines(lines, head_lines, [])
        tail_part = take_last_lines(lines, tail_lines)
        join_lines(head_part, "") ++
        "\n...[" ++ to_string(elided) ++ " more lines elided — " ++
        "tail kept for error/status context]...\n" ++
        join_lines(tail_part, "")
    }
}

# Take the last `n` items from a list. O(len) but called once per
# truncation so the cost is negligible.
fun take_last_lines(lst, n) {
    total = length(lst)
    if (n >= total) { lst }
    else { drop_first(lst, total - n) }
}

fun drop_first(lst, n) {
    if (n <= 0 || length(lst) == 0) { lst }
    else { drop_first(tl(lst), n - 1) }
}

fun take_first_lines(lst, n, acc) {
    if (n <= 0) { acc }
    else {
        if (length(lst) == 0) { acc }
        else { take_first_lines(tl(lst), n - 1, list_append(acc, hd(lst))) }
    }
}

fun join_lines(lst, acc) {
    if (length(lst) == 0) { acc }
    else {
        h = hd(lst)
        sep = if (string_length(acc) == 0) { "" } else { "\n" }
        join_lines(tl(lst), acc ++ sep ++ h)
    }
}

# Proper shell single-quote wrap. Each embedded single quote is replaced
# with '\'' — close the current single-quoted string, insert an escaped
# single quote, reopen the single-quoted string. Handles Python source
# with raw strings, jq filters, anything.
# Whitelist check: lowercase letters only. Used to vet things we
# splice into shell as flags (rg --type=<lang>) where the value must
# never be a shell metachar.
fun is_simple_word(s) {
    if (string_length(s) == 0) { 'false' }
    else { is_simple_word_loop(s, 0) }
}

fun is_simple_word_loop(s, i) {
    if (i >= string_length(s)) { 'true' }
    else {
        ch = string_sub(s, i, 1)
        ok = if (ch == "a") { 'true' } else { if (ch == "b") { 'true' }
            else { if (ch == "c") { 'true' } else { if (ch == "d") { 'true' }
            else { if (ch == "e") { 'true' } else { if (ch == "f") { 'true' }
            else { if (ch == "g") { 'true' } else { if (ch == "h") { 'true' }
            else { if (ch == "i") { 'true' } else { if (ch == "j") { 'true' }
            else { if (ch == "k") { 'true' } else { if (ch == "l") { 'true' }
            else { if (ch == "m") { 'true' } else { if (ch == "n") { 'true' }
            else { if (ch == "o") { 'true' } else { if (ch == "p") { 'true' }
            else { if (ch == "q") { 'true' } else { if (ch == "r") { 'true' }
            else { if (ch == "s") { 'true' } else { if (ch == "t") { 'true' }
            else { if (ch == "u") { 'true' } else { if (ch == "v") { 'true' }
            else { if (ch == "w") { 'true' } else { if (ch == "x") { 'true' }
            else { if (ch == "y") { 'true' } else { if (ch == "z") { 'true' }
            else { 'false' }}}}}}}}}}}}}}}}}}}}}}}}}}
        if (ok == 'false') { 'false' }
        else { is_simple_word_loop(s, i + 1) }
    }
}

# Pure digit check — used to vet numeric args we splice into shell.
fun is_digits_only(s) {
    if (string_length(s) == 0) { 'false' }
    else { is_digits_loop(s, 0) }
}

fun is_digits_loop(s, i) {
    if (i >= string_length(s)) { 'true' }
    else {
        ch = string_sub(s, i, 1)
        d = digit_of(ch)
        if (d < 0) { 'false' }
        else { is_digits_loop(s, i + 1) }
    }
}

# ------------------------------------------------------------
# remember — save a memory crumb at ~/.swarm-code/memory/<slug>.md
# ------------------------------------------------------------
# Schema matches Claude Code: each memory has a name (title), a
# one-line description used for retrieval decisions, a type tag
# (user | feedback | project | reference), and a content body.
fun do_remember(args, opts) {
    name = map_get(args, 'name')
    desc = map_get(args, 'description')
    type_ = map_get(args, 'type')
    # Canonical key is `content`; also accept `body` — an earlier schema
    # named it that, and the mismatch silently saved empty memories
    # (frontmatter only, no body).
    content = map_get(args, 'content')
    body_alt = map_get(args, 'body')
    if (name == nil) {
        # Back-compat: accept the old {key, value} shape too.
        old_key = map_get(args, 'key')
        old_val = map_get(args, 'value')
        if (old_key == nil || old_val == nil) {
            "error: remember needs 'name', 'description', 'type', 'content'"
        } else {
            Memory.save(to_string(old_key),
                        "(legacy entry)",
                        "user",
                        to_string(old_val),
                        opts)
        }
    } else {
        d = if (desc == nil) { "(no description)" } else { to_string(desc) }
        t = if (type_ == nil) { "user" } else { to_string(type_) }
        c = if (content != nil) { to_string(content) }
            else { if (body_alt != nil) { to_string(body_alt) } else { "" } }
        Memory.save(to_string(name), d, t, c, opts)
    }
}

# ------------------------------------------------------------
# recall — read one memory file by slug or name
# ------------------------------------------------------------
fun do_recall(args, opts) {
    k = map_get(args, 'slug')
    k2 = if (k == nil) { map_get(args, 'key') } else { k }
    k3 = if (k2 == nil) { map_get(args, 'name') } else { k2 }
    if (k3 == nil) { "error: recall needs 'slug' (or 'name')" }
    else {
        v = Memory.recall(to_string(k3), opts)
        if (v == nil) { "error: no memory named '" ++ to_string(k3) ++ "'" }
        else { to_string(v) }
    }
}

# ------------------------------------------------------------
# memory_list — show the full MEMORY.md index
# ------------------------------------------------------------
fun do_memory_list(args, opts) {
    idx = Memory.list_index()
    if (string_length(string_trim(idx)) == 0) { "(no memories yet)" }
    else { idx }
}

# ------------------------------------------------------------
# forget — delete a memory file
# ------------------------------------------------------------
fun do_forget(args, opts) {
    k = map_get(args, 'slug')
    k2 = if (k == nil) { map_get(args, 'name') } else { k }
    if (k2 == nil) { "error: forget needs 'slug' (or 'name')" }
    else { Memory.forget(to_string(k2)) }
}

# ------------------------------------------------------------
# background — kick off an async shell task
# ------------------------------------------------------------
fun do_background(args, opts) {
    cmd = map_get(args, 'command')
    label = map_get(args, 'label')
    bg_table = map_get(opts, 'bg_table')
    if (cmd == nil) { "error: background needs 'command'" }
    else {
        if (bg_table == nil) { "error: background system not initialized" }
        else { if (sudo_refusal(to_string(cmd)) != nil) { sudo_refusal(to_string(cmd)) }
        else {
            label_str = if (label == nil) { to_string(cmd) } else { to_string(label) }
            id = Background.launch_cmd(bg_table, noninteractive_wrap(to_string(cmd)), to_string(cmd), label_str)
            if (string_starts_with(to_string(id), "error") == 'true') { id }
            else { "launched " ++ id ++ ": " ++ label_str ++
                "\n(use bg_status and bg_result to check progress)" }
        }}
    }
}

fun do_bg_status(args, opts) {
    id = map_get(args, 'task_id')
    bg_table = map_get(opts, 'bg_table')
    if (id == nil) { "error: bg_status needs 'task_id'" }
    else {
        if (bg_table == nil) { "error: background system not initialized" }
        else {
            s = Background.status(bg_table, to_string(id))
            to_string(s)
        }
    }
}

fun do_bg_result(args, opts) {
    id = map_get(args, 'task_id')
    bg_table = map_get(opts, 'bg_table')
    if (id == nil) { "error: bg_result needs 'task_id'" }
    else {
        if (bg_table == nil) { "error: background system not initialized" }
        else { Background.result(bg_table, to_string(id)) }
    }
}

# ------------------------------------------------------------
# heartbeat_status — query the pulse
# ------------------------------------------------------------
fun do_heartbeat_status(opts) {
    hb_table = map_get(opts, 'heartbeat_table')
    Heartbeat.format_status(hb_table)
}

# ------------------------------------------------------------
# bg_server — launch a detached server, get a task id + log file
# ------------------------------------------------------------
fun do_bg_server(args, opts) {
    cmd = map_get(args, 'command')
    label = map_get(args, 'label')
    bg_table = map_get(opts, 'bg_table')
    if (cmd == nil) { "error: bg_server needs 'command'" }
    else {
        if (bg_table == nil) { "error: background system not initialized" }
        else { if (sudo_refusal(to_string(cmd)) != nil) { sudo_refusal(to_string(cmd)) }
        else {
            label_str = if (label == nil) { to_string(cmd) } else { to_string(label) }
            id = Background.launch_cmd(bg_table, noninteractive_wrap(to_string(cmd)), to_string(cmd), label_str)
            if (string_starts_with(to_string(id), "error") == 'true') { id }
            else {
                log_file = Background.log_path_for(bg_table, id)
                "launched detached server " ++ id ++ ": " ++ label_str ++
                    "\nlog: " ++ log_file ++
                    "\n(use bg_tail to read log, bg_kill to stop)"
            }
        }}
    }
}

fun do_bg_tail(args, opts) {
    id = map_get(args, 'task_id')
    n_arg = map_get(args, 'lines')
    bg_table = map_get(opts, 'bg_table')
    # Coerce `lines` to a clean positive integer so it can't carry shell
    # payload into Background.tail_log (which splices it into a `tail -n
    # N path` command). Anything non-numeric → default 40.
    n = if (n_arg == nil) { 40 }
        else {
            ns = to_string(n_arg)
            if (is_digits_only(ns) == 'true') {
                parse_int_safe(ns, 40)
            } else { 40 }
        }
    if (id == nil) { "error: bg_tail needs 'task_id'" }
    else {
        if (bg_table == nil) { "error: background system not initialized" }
        else { Background.tail_log(bg_table, to_string(id), n) }
    }
}

fun do_bg_kill(args, opts) {
    id = map_get(args, 'task_id')
    bg_table = map_get(opts, 'bg_table')
    if (id == nil) { "error: bg_kill needs 'task_id'" }
    else {
        if (bg_table == nil) { "error: background system not initialized" }
        else { Background.kill_task(bg_table, to_string(id)) }
    }
}

# ------------------------------------------------------------
# web_search — DuckDuckGo HTML search (matches mally's primary path)
# ------------------------------------------------------------
# We shell out to a tiny Python script (python3 is always on macOS) that
# POSTs to html.duckduckgo.com with urlencoded query, parses the result
# HTML with the same regex approach as mally's web.ex, and prints JSON to
# stdout. sw then json_decodes and formats for the model.
#
# Free, no API key, no dependency on the Otonomy proxy. If DDG ever blocks
# or changes format, we can fall back to a Tavily/Otonomy-proxy path here.
fun do_web_search(args) {
    q = map_get(args, 'query')
    if (q == nil) { "error: web_search needs 'query'" }
    else {
        max_n = map_get(args, 'max_results', 5)
        # Python script: read query from env var to avoid shell-quote hell.
        py_script = ddg_python_script()
        cmd = "SWC_WSQ=" ++ Util.shell_q(to_string(q)) ++
              " SWC_WSN=" ++ Util.shell_q(to_string(max_n)) ++
              " python3 -c " ++ Util.shell_q(py_script)
        # stderr → /dev/null (NOT 2>&1): per-tier diagnostics now travel in
        # the JSON "diag" field, but python itself can still emit warnings /
        # SSL chatter on stderr. Folding stderr into stdout would prepend
        # that text and break json_decode of an otherwise-good result.
        result = run_sh(cmd ++ " 2>/dev/null", fetch_timeout_s() * 1000)
        code = elem(result, 0)
        out = elem(result, 1)
        interrupted = elem(result, 2)
        if (interrupted == 'true') {
            "error: web_search timed out after " ++ to_string(fetch_timeout_s()) ++ "s (process group killed)"
        } else { if (code != 0) {
            "error: web_search failed (exit " ++ to_string(code) ++ "):\n" ++ out
        } else {
            decoded = json_decode(string_trim(out))
            if (decoded == nil) {
                "error: web_search returned unparseable output:\n" ++ truncate_output(out, 300)
            } else { if (is_map(decoded) == 'true') {
                # New shape: {"results": [...], "diag": "per-tier one-liners"}.
                # When every tier came up empty, surface the diag so the model
                # can tell "bot-blocked" from "genuinely no hits" and pivot.
                results = map_get(decoded, 'results')
                diag = to_string(map_get(decoded, 'diag'))
                rl = if (results == nil) { [] } else { results }
                if (length(rl) == 0) {
                    "(no results — " ++ diag ++ ")\n" ++
                    "Hint: try web_fetch on a likely URL (github.com/<owner>/<repo>, docs site) instead."
                } else {
                    format_search_results(rl, 0, "")
                }
            } else {
                # Legacy shape: bare JSON list (older embedded script).
                format_search_results(decoded, 0, "")
            }}
        }}
    }
}

# The web-search script — embedded as a single sw string literal.
#
# As of July 2026, DuckDuckGo serves a bot-detection "anomaly-modal" CAPTCHA
# page (0 result blocks) from many residential/consumer IPs, on BOTH
# html.duckduckgo.com and lite.duckduckgo.com, and Bing often serves a
# JS-challenge shell with no <li class="b_algo"> blocks. So the script walks
# a tier list — DDG html → DDG lite → Bing → Startpage → Wikipedia — stopping
# at the first tier with >0 results, and records a one-liner per tier tried
# (e.g. "ddg-html: bot-blocked; ddg-lite: bot-blocked; startpage: 5 hits").
# Output is a JSON OBJECT: {"results": [{title,url,snippet}...], "diag": "..."}
# — do_web_search still accepts the legacy bare-list shape for compat.
# Every tier fetch gets an 8s timeout so five tiers can never exceed the
# 45s shell_managed kill budget in do_web_search.
fun ddg_python_script() {
    "import os,sys,json,re,gzip\n" ++
    "import urllib.request,urllib.parse\n" ++
    "from html import unescape as _unesc\n" ++
    "q=os.environ.get('SWC_WSQ','')\n" ++
    "n=int(os.environ.get('SWC_WSN','5'))\n" ++
    "if not q:\n" ++
    "  print('{\"results\": [], \"diag\": \"empty query\"}'); sys.exit(0)\n" ++
    "UA='Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'\n" ++
    "BH={'User-Agent':UA,\n" ++
    "    'Accept':'text/html,application/xhtml+xml,application/xml;q=0.9,image/webp,*/*;q=0.8',\n" ++
    "    'Accept-Language':'en-US,en;q=0.5',\n" ++
    "    'Accept-Encoding':'gzip, deflate',\n" ++
    "    'Connection':'keep-alive',\n" ++
    "    'Upgrade-Insecure-Requests':'1'}\n" ++
    "def fetch(url,headers=None,data=None,timeout=15):\n" ++
    "  req=urllib.request.Request(url,headers=headers or {},data=data)\n" ++
    "  resp=urllib.request.urlopen(req,timeout=timeout)\n" ++
    "  raw=resp.read()\n" ++
    "  if resp.headers.get('Content-Encoding')=='gzip':\n" ++
    "    raw=gzip.decompress(raw)\n" ++
    "  return raw.decode('utf-8',errors='ignore')\n" ++
    "def strip(s):\n" ++
    "  return re.sub(r'\\s+',' ',_unesc(re.sub(r'<[^>]+>',' ',s))).strip()\n" ++
    "def ddg_html_search(query):\n" ++
    "  url='https://html.duckduckgo.com/html/?'+urllib.parse.urlencode({'q':query,'kl':'us-en'})\n" ++
    "  h=dict(BH); h['Referer']='https://duckduckgo.com/'\n" ++
    "  html=fetch(url,headers=h,timeout=8)\n" ++
    "  if 'anomaly-modal' in html:\n" ++
    "    return None,'ddg-html: bot-blocked'\n" ++
    "  blocks=re.split(r'class=\"[^\"]*result[^\"]*results_links[^\"]*\"',html)[1:]\n" ++
    "  if not blocks:\n" ++
    "    blocks=re.split(r'class=\"[^\"]*web-result[^\"]*\"',html)[1:]\n" ++
    "  out=[]\n" ++
    "  for b in blocks[:n]:\n" ++
    "    um=re.search(r'class=\"result__a\"[^>]*href=\"([^\"]*)\"',b)\n" ++
    "    if not um: continue\n" ++
    "    url2=um.group(1)\n" ++
    "    if url2.startswith('//'): url2='https:'+url2\n" ++
    "    try:\n" ++
    "      p=urllib.parse.urlparse(url2); qs=urllib.parse.parse_qs(p.query)\n" ++
    "      if 'uddg' in qs: url2=qs['uddg'][0]\n" ++
    "    except: pass\n" ++
    "    tm=re.search(r'class=\"result__a\"[^>]*>(.*?)</a>',b,re.S)\n" ++
    "    sm=re.search(r'class=\"result__snippet\"[^>]*>(.*?)</a>',b,re.S)\n" ++
    "    title=strip(tm.group(1)) if tm else 'No title'\n" ++
    "    snip=strip(sm.group(1))[:300] if sm else ''\n" ++
    "    out.append({'title':title,'url':url2,'snippet':snip})\n" ++
    "  if not out:\n" ++
    "    return None,'ddg-html: 0 hits'\n" ++
    "  return out,'ddg-html: '+str(len(out))+' hits'\n" ++
    "def ddg_lite_search(query):\n" ++
    "  url='https://lite.duckduckgo.com/lite/?'+urllib.parse.urlencode({'q':query})\n" ++
    "  h=dict(BH); h['Referer']='https://lite.duckduckgo.com/'\n" ++
    "  html=fetch(url,headers=h,timeout=8)\n" ++
    "  if 'anomaly-modal' in html:\n" ++
    "    return None,'ddg-lite: bot-blocked'\n" ++
    "  out=[]\n" ++
    "  for m in re.finditer(r'<a ([^>]*?)href=\"([^\"]+)\"([^>]*?)>(.*?)</a>',html,re.S):\n" ++
    "    attrs=m.group(1)+m.group(3)\n" ++
    "    if 'result-link' not in attrs: continue\n" ++
    "    url2=m.group(2); title=strip(m.group(4))\n" ++
    "    if url2.startswith('//'): url2='https:'+url2\n" ++
    "    if not title: continue\n" ++
    "    out.append({'title':title,'url':url2,'snippet':''})\n" ++
    "    if len(out)>=n: break\n" ++
    "  snips=re.findall(r'class=\"result-snippet\"[^>]*>(.*?)</td>',html,re.S)\n" ++
    "  for i in range(len(out)):\n" ++
    "    if i<len(snips): out[i]['snippet']=strip(snips[i])[:300]\n" ++
    "  if not out:\n" ++
    "    return None,'ddg-lite: 0 hits'\n" ++
    "  return out,'ddg-lite: '+str(len(out))+' hits'\n" ++
    "def bing_search(query):\n" ++
    "  url='https://www.bing.com/search?'+urllib.parse.urlencode({'q':query})\n" ++
    "  html=fetch(url,headers=BH,timeout=8)\n" ++
    "  blocks=re.split(r'<li class=\"b_algo',html)[1:]\n" ++
    "  out=[]\n" ++
    "  for b in blocks[:n]:\n" ++
    "    hm=re.search(r'<h2[^>]*>\\s*<a[^>]*href=\"([^\"]+)\"[^>]*>(.*?)</a>',b,re.S)\n" ++
    "    if not hm: continue\n" ++
    "    url2=hm.group(1); title=strip(hm.group(2))\n" ++
    "    sm=re.search(r'<p[^>]*>(.*?)</p>',b,re.S)\n" ++
    "    snip=strip(sm.group(1))[:300] if sm else ''\n" ++
    "    out.append({'title':title,'url':url2,'snippet':snip})\n" ++
    "  if not out:\n" ++
    "    if 'b_algo' not in html:\n" ++
    "      return None,'bing: blocked/js-shell'\n" ++
    "    return None,'bing: 0 hits'\n" ++
    "  return out,'bing: '+str(len(out))+' hits'\n" ++
    "def startpage_search(query):\n" ++
    "  url='https://www.startpage.com/sp/search?'+urllib.parse.urlencode({'query':query})\n" ++
    "  html=fetch(url,headers=BH,timeout=8)\n" ++
    "  if 'captcha' in html.lower() or 'g-recaptcha' in html:\n" ++
    "    return None,'startpage: captcha'\n" ++
    "  out=[]; seen=set()\n" ++
    "  for m in re.finditer(r'<a class=\"result-title[^\"]*\" href=\"([^\"]+)\"(.*?)</a>',html,re.S):\n" ++
    "    url2=m.group(1)\n" ++
    "    if url2 in seen: continue\n" ++
    "    seen.add(url2)\n" ++
    "    tm=re.search(r'<h2[^>]*>(.*?)</h2>',m.group(2),re.S)\n" ++
    "    title=strip(tm.group(1)) if tm else strip(m.group(2))\n" ++
    "    tail=html[m.end():m.end()+3000]\n" ++
    "    sm=re.search(r'<p class=\"description[^\"]*\">(.*?)</p>',tail,re.S)\n" ++
    "    snip=strip(sm.group(1))[:300] if sm else ''\n" ++
    "    out.append({'title':title,'url':url2,'snippet':snip})\n" ++
    "    if len(out)>=n: break\n" ++
    "  if not out:\n" ++
    "    return None,'startpage: 0 hits'\n" ++
    "  return out,'startpage: '+str(len(out))+' hits'\n" ++
    "def wiki_search(query):\n" ++
    "  url='https://en.wikipedia.org/w/api.php?'+urllib.parse.urlencode({'action':'query','list':'search','srsearch':query,'format':'json','srlimit':n,'utf8':'1'})\n" ++
    "  html=fetch(url,headers={'User-Agent':'swarm-code/0.1 (https://swarm-code.local)'},timeout=8)\n" ++
    "  data=json.loads(html)\n" ++
    "  out=[]\n" ++
    "  for r in data.get('query',{}).get('search',[])[:n]:\n" ++
    "    title=r.get('title','')\n" ++
    "    snip=strip(r.get('snippet',''))[:300]\n" ++
    "    url2='https://en.wikipedia.org/wiki/'+urllib.parse.quote(title.replace(' ','_'))\n" ++
    "    out.append({'title':title,'url':url2,'snippet':snip})\n" ++
    "  if not out:\n" ++
    "    return None,'wiki: 0 hits'\n" ++
    "  return out,'wiki: '+str(len(out))+' hits'\n" ++
    "results=[]; diags=[]\n" ++
    "for fn in (ddg_html_search,ddg_lite_search,bing_search,startpage_search,wiki_search):\n" ++
    "  try:\n" ++
    "    r,d=fn(q)\n" ++
    "  except Exception as e:\n" ++
    "    diags.append(fn.__name__.replace('_search','').replace('_','-')+': err '+str(e)[:60]); continue\n" ++
    "  diags.append(d)\n" ++
    "  if r:\n" ++
    "    results=r; break\n" ++
    "print(json.dumps({'results':results,'diag':'; '.join(diags)}))\n"
}

# ------------------------------------------------------------
# run_tests  parse and gate on test output from any framework
# ------------------------------------------------------------
# args: {"repo_path": "/path/to/repo", "command": "npm test" (optional),
#        "timeout_ms": 300000 (optional, 1000..600000)}
fun do_run_tests(args) {
    repo = map_get(args, 'repo_path')
    cmd = map_get(args, 'command')
    if (repo == nil) { "error: run_tests needs 'repo_path'" }
    else { if (cmd != nil && sudo_refusal(to_string(cmd)) != nil) { sudo_refusal(to_string(cmd)) }
    else {
        command = if (cmd == nil) { "" } else { to_string(cmd) }
        t_raw = map_get(args, 'timeout_ms')
        t_s = if (t_raw == nil) { TestRunner.default_timeout_ms() / 1000 } else { resolve_bash_timeout_s(t_raw) }
        result = TestRunner.run_tests_timed(expand_home(repo), command, t_s * 1000)
        fw = map_get(result, 'framework')
        passed = map_get(result, 'passed')
        failed = map_get(result, 'failed')
        total = map_get(result, 'total')
        exit_code = map_get(result, 'exit_code')
        raw = map_get(result, 'raw')
        timed_out = map_get(result, 'timed_out')
        banner = if (timed_out == 'true') {
            if (exit_code == 130) { "[stopped by user (ESC/Ctrl-C) — test process group killed]\n" }
            else { "[timed out after " ++ to_string(t_s) ++ "s — test process group killed; pass a larger timeout_ms or a narrower command]\n" }
        } else { "" }
        summary = banner ++
                  "Framework: " ++ fw ++ "\n" ++
                  "Passed: " ++ to_string(passed) ++ "\n" ++
                  "Failed: " ++ to_string(failed) ++ "\n" ++
                  "Total: " ++ to_string(total) ++ "\n" ++
                  "Exit code: " ++ to_string(exit_code)
        # Show the output tail whenever something went wrong — failed tests,
        # a non-zero exit with nothing parsed (compile error, missing tool),
        # or a timeout — not only when the parser counted failures.
        if (failed > 0 || exit_code != 0 || timed_out == 'true') {
            cap = run_tests_raw_cap()
            tail = if (string_length(raw) > cap) {
                string_sub(raw, string_length(raw) - cap, cap)
            } else {
                raw
            }
            summary ++ "\n\n--- raw output (last " ++ to_string(cap) ++ " chars — failing tail kept) ---\n" ++ tail
        } else {
            summary
        }
    }}
}

# ------------------------------------------------------------
# git_status — porcelain status of the current repo  (30s timeout)
# ------------------------------------------------------------
fun do_git_status(args) {
    cwd_arg = map_get(args, 'cwd')
    cwd_part = if (cwd_arg == nil) { "" } else { "-C " ++ Util.shell_q(to_string(cwd_arg)) ++ " " }
    cmd = git_noninteractive_env() ++ "git " ++ cwd_part ++ "status --porcelain --branch 2>&1 | head -n 100"
    r = run_sh(cmd, git_timeout_s() * 1000)
    code = elem(r, 0)
    out = elem(r, 1)
    interrupted = elem(r, 2)
    if (interrupted == 'true') {
        "[timed out after " ++ to_string(git_timeout_s()) ++ "s]\n" ++ out
    } else {
        if (string_length(out) == 0) { "(clean)" } else { out }
    }
}

# ------------------------------------------------------------
# git_diff — staged + unstaged changes (truncated, 30s timeout)
# ------------------------------------------------------------
fun do_git_diff(args) {
    cwd_arg = map_get(args, 'cwd')
    staged = map_get(args, 'staged')
    cwd_part = if (cwd_arg == nil) { "" } else { "-C " ++ Util.shell_q(to_string(cwd_arg)) ++ " " }
    flag = if (staged == 'true') { "--staged " } else { "" }
    cmd = git_noninteractive_env() ++ "git " ++ cwd_part ++ "diff " ++ flag ++ "--no-color 2>&1"
    r = run_sh(cmd, git_timeout_s() * 1000)
    code = elem(r, 0)
    out = elem(r, 1)
    interrupted = elem(r, 2)
    if (interrupted == 'true') {
        "[timed out after " ++ to_string(git_timeout_s()) ++ "s]\n" ++ out
    } else {
        truncated = truncate_output(out, max_output_bytes())
        if (string_length(truncated) == 0) { "(no changes)" } else { truncated }
    }
}

# ------------------------------------------------------------
# git_commit — stage files + commit + return hash  (30s timeout)
# ------------------------------------------------------------
# args: {"files": ["path1", "path2"] (optional, default "."),
#        "message": "commit message",
#        "cwd": "/path/to/repo" (optional)}
fun do_git_commit(args) {
    msg = map_get(args, 'message')
    files = map_get(args, 'files')
    cwd_arg = map_get(args, 'cwd')
    if (msg == nil) { "error: git_commit needs 'message'" }
    else {
        stage_list = if (files == nil) { "." } else { join_files(files, "") }
        cwd_part = if (cwd_arg == nil) { "" } else { "-C " ++ Util.shell_q(to_string(cwd_arg)) ++ " " }
        # Group the add && commit && rev-parse chain in { …; } 2>&1 so stderr
        # from ALL three git invocations is captured (a leading per-segment
        # 2>&1 would only fold one). The group exits with the chain's last
        # status, preserving the code==0 success check.
        cmd =
            git_noninteractive_env() ++
            "{ git " ++ cwd_part ++ "add " ++ stage_list ++
            " && git " ++ cwd_part ++ "commit -m " ++ Util.shell_q(to_string(msg)) ++
            " && git " ++ cwd_part ++ "rev-parse --short HEAD ; } 2>&1"
        r = run_sh(cmd, git_timeout_s() * 1000)
        code = elem(r, 0)
        out = elem(r, 1)
        interrupted = elem(r, 2)
        if (interrupted == 'true') {
            "error: git commit timed out after " ++ to_string(git_timeout_s()) ++ "s\n" ++ out
        } else { if (code == 0) {
            "ok: committed\n" ++ out
        } else {
            "error: git commit failed\n" ++ out
        }}
    }
}

# Join a list of file path strings into shell-quoted args.
fun join_files(files, acc) {
    if (length(files) == 0) { acc }
    else {
        f = hd(files)
        quoted = Util.shell_q(to_string(f))
        new_acc = if (string_length(acc) == 0) { quoted } else { acc ++ " " ++ quoted }
        join_files(tl(files), new_acc)
    }
}

# ------------------------------------------------------------
# code_search — ripgrep-backed symbol search
# ------------------------------------------------------------
# args: {"pattern": "symbolName",
#        "kind": "def|ref|type" (optional, default ref),
#        "path": "/path" (optional, default .),
#        "lang": "rust|swift|python|go|..." (optional)}
fun do_code_search(args) {
    pat = map_get(args, 'pattern')
    if (pat == nil) { "error: code_search needs 'pattern'" }
    else {
        kind = map_get(args, 'kind')
        path = opt_path_arg(args, 'path')
        lang = map_get(args, 'lang')
        k = if (kind == nil) { "ref" } else { to_string(kind) }
        base = if (path == nil) { "." } else { to_string(path) }
        p = to_string(pat)

        # Build a regex that matches the kind:
        #   def: look for definition-style patterns (fn/def/function/class/struct/let/var)
        #   ref: word-boundary match
        #   type: class/struct/type/interface/enum
        rgx = if (k == "def") {
            "\\b(fn|def|function|func|class|struct|impl|type|let|var|pub\\s+fn)\\s+" ++ p ++ "\\b"
        } else { if (k == "type") {
            "\\b(class|struct|type|interface|enum|typealias)\\s+" ++ p ++ "\\b"
        } else {
            "\\b" ++ p ++ "\\b"
        }}

        # Lang flag is constrained to ripgrep's known set; allow only
        # [a-z]+ characters before injecting. Anything else is dropped.
        lang_flag = if (lang == nil) { "" }
                    else {
                        ls = to_string(lang)
                        if (is_simple_word(ls) == 'true') { "--type " ++ ls ++ " " }
                        else { "" }
                    }
        base_q = Util.shell_q(base)
        # Prefer rg (ripgrep) for speed. Fall back to grep -rn if not installed.
        cmd =
            "(command -v rg >/dev/null && rg -n --no-heading --color=never " ++ lang_flag ++
            Util.shell_q(rgx) ++ " " ++ base_q ++
            " || grep -rn --color=never -E " ++ Util.shell_q(rgx) ++ " " ++ base_q ++
            ") 2>&1 | head -n 80"
        r = run_sh(cmd, search_timeout_s() * 1000)
        code = elem(r, 0)
        out = elem(r, 1)
        interrupted = elem(r, 2)
        if (interrupted == 'true') {
            "[timed out after " ++ to_string(search_timeout_s()) ++ "s on " ++ base ++ " — narrow the path]"
        } else {
            truncated = truncate_output(out, grep_output_cap())
            if (string_length(truncated) == 0) { "(no matches)" } else { truncated }
        }
    }
}

# ------------------------------------------------------------
# log_wait — block until a pattern appears in a log file
# ------------------------------------------------------------
# args: {"task_id": "bg-0" OR "path": "/tmp/x.log",
#        "pattern": "server ready",
#        "timeout_sec": 60 (optional, default 60)}
# Returns as soon as the pattern is found, or "timeout" after timeout_sec.
fun do_log_wait(args, opts) {
    pat = map_get(args, 'pattern')
    if (pat == nil) { "error: log_wait needs 'pattern'" }
    else {
        task_id = map_get(args, 'task_id')
        path_arg = opt_path_arg(args, 'path')
        timeout_n = clamp_wait_timeout_s(map_get(args, 'timeout_sec'))

        # Resolve log path: explicit path, or task_id's log file (in this
        # session's private background directory).
        bg_table = map_get(opts, 'bg_table')
        log_path = if (path_arg != nil) { to_string(path_arg) }
                   else {
                       if (task_id == nil || bg_table == nil) { "" }
                       else {
                           lp = Background.log_path_for(bg_table, to_string(task_id))
                           if (lp == nil) { "" } else { lp }
                       }
                   }
        if (string_length(log_path) == 0) {
            "error: log_wait needs either 'task_id' or 'path'"
        } else {
            # Shell poll loop with grep -q, run via shell_managed so the timeout
            # is enforced in C and the whole process group (the sleep loop) is
            # killed on timeout/ESC — no GNU `timeout` dependency, no orphan.
            # Quote BOTH the pattern and the log path — both reach us from the model.
            inner = "until grep -q " ++ Util.shell_q(to_string(pat)) ++
                    " " ++ Util.shell_q(log_path) ++ " 2>/dev/null; do sleep 0.5; done"
            # shell_managed (not the perl alarm) so a user ESC can stop the
            # wait, and so the `sleep` poll-loop's whole process group dies on
            # timeout. Timeout/interrupt surface via the interrupted flag now,
            # not exit 142.
            r = run_sh(inner, timeout_n * 1000)
            code = elem(r, 0)
            interrupted = elem(r, 2)
            if (interrupted == 'true') {
                "timeout: pattern not found within " ++ to_string(timeout_n) ++ "s (or stopped)"
            } else { if (code == 0) {
                "ok: pattern found in " ++ log_path
            } else {
                "error: log_wait failed (exit " ++ to_string(code) ++ ")"
            }}
        }
    }
}

# log_wait / file_watch `timeout_sec`: default 60, clamped to [1, 600].
# Unclamped, 0 reached shell_managed as "no timeout" — a 600s wedge headless,
# unbounded on a TTY. Non-numeric junk falls back to the default.
fun clamp_wait_timeout_s(raw) {
    if (raw == nil) { 60 }
    else {
        n = parse_int_safe(to_string(raw), 60)
        if (n < 1) { 1 } else { if (n > 600) { 600 } else { n } }
    }
}

# ------------------------------------------------------------
# file_watch — block until a file changes (mtime/size), appears, or vanishes
# ------------------------------------------------------------
# args: {"path": "/path/to/file", "timeout_sec": 60}
# Returns when the file's signature changes, or on timeout.
fun do_file_watch(args) {
    path_arg = opt_path_arg(args, 'path')
    if (path_arg == nil) { "error: file_watch needs 'path'" }
    else {
        path = to_string(path_arg)
        timeout_n = clamp_wait_timeout_s(map_get(args, 'timeout_sec'))

        # Capture an initial signature, then poll every 0.5s until it changes.
        # Run via shell_managed so the timeout is enforced in C and the poll
        # loop's process group is killed on timeout/ESC (no GNU `timeout` dep).
        #
        # The path is single-quoted with Util.shell_q: it comes from the model,
        # and the old double-quote escaping ran `$(…)` / backticks in it.
        # The signature is mtime (full resolution where GNU stat has it) +
        # size, so two writes in the same second still differ. GNU and BSD
        # stat disagree on flags — GNU `stat -f` is --file-system, which
        # printed ever-changing free-space counters and fired "changed" in
        # 0.5s on an untouched file — so pick the flavour once, up front.
        inner =
            "p=" ++ Util.shell_q(path) ++ "\n" ++
            "if stat -c %Y / >/dev/null 2>&1; then " ++
            "sig() { stat -c '%y %s' \"$p\" 2>/dev/null || echo missing; }; " ++
            "else sig() { stat -f '%m %z' \"$p\" 2>/dev/null || echo missing; }; fi\n" ++
            "initial=$(sig)\n" ++
            "while :; do " ++
            "current=$(sig); " ++
            "if [ \"$current\" != \"$initial\" ]; then echo \"changed: $initial -> $current\"; exit 0; fi; " ++
            "sleep 0.5; " ++
            "done"
        r = run_sh(inner, timeout_n * 1000)
        code = elem(r, 0)
        out = string_trim(elem(r, 1))
        interrupted = elem(r, 2)
        if (interrupted == 'true') {
            "timeout: no change to " ++ path ++ " in " ++ to_string(timeout_n) ++ "s"
        } else { if (code == 0) { "ok: " ++ out }
        else {
            "error: file_watch failed (exit " ++ to_string(code) ++ "): " ++ out
        }}
    }
}

# ------------------------------------------------------------
# sw_check — compile-verify a .sw file and surface the loud
# compiler errors so the model can self-fix.
#
# sw's compiler is the single best correction signal you have when
# writing sw: it points at the exact src/<Module>.sw:LINE and emits
# did-you-mean hints ("filter is a global builtin — write filter(fn,
# list), not Std.filter", "use ++ to concatenate", "unknown function
# 'Main_fn' — fn is not a keyword"). The eval proved that an agent
# which compiles what it writes and fixes on the error beats one that
# single-shots. This tool is the loop primitive.
#
# We run `swc emit` (full parse + typecheck + codegen to /dev/null)
# rather than `build` — no cc invocation, so it's fast and isolates
# *sw-level* errors. Exit 0 ⇒ the sw is valid; non-zero ⇒ return the
# stderr verbatim (it already names the file:line and the fix).
#
# args: {"path": "src/foo.sw" (the .sw file to verify)}
# Resolves the swc binary from: SWARM_CODE_SWC env → swc on PATH →
# ../swarmrt/bin/swc relative to cwd (swarm-code's sibling layout).
fun do_sw_check(args) {
    path_arg = map_get(args, 'path')
    if (path_arg == nil) { "error: sw_check needs 'path' (the .sw file to verify)" }
    else {
        path = to_string(path_arg)
        if (file_exists(path) == 'false') {
            "error: no such file: " ++ path
        } else {
            swc = resolve_swc()
            # `swc emit` writes generated C to STDOUT and diagnostics to STDERR.
            # We only want the diagnostics, so stdout → /dev/null and stderr →
            # a temp file we read back. One emit run; the temp file is filtered
            # of the harmless auto-import / cannot-open chatter swc always prints.
            errf = "/tmp/swc-check-" ++ to_string(timestamp()) ++ ".err"
            cmd = swc ++ " emit " ++ Util.shell_q(path) ++
                  " >/dev/null 2>" ++ Util.shell_q(errf) ++ "; S=$?; " ++
                  "grep -v 'auto-imported\\|cannot open' " ++ Util.shell_q(errf) ++
                  "; rm -f " ++ Util.shell_q(errf) ++ "; exit $S"
            r = run_sh(cmd, 60 * 1000)
            code = elem(r, 0)
            out = string_trim(elem(r, 1))
            interrupted = elem(r, 2)
            if (interrupted == 'true') {
                "[timed out after 60s while compiling " ++ path ++ "]"
            } else { if (code == 0) {
                "OK: " ++ path ++ " compiles clean (parse + typecheck + codegen passed)."
            } else {
                "COMPILE ERROR in " ++ path ++ " (exit " ++ to_string(code) ++ "):\n" ++
                out ++
                "\n\nFix the line the compiler names, then call sw_check again. " ++
                "The error message tells you the idiom — trust it."
            }}
        }
    }
}

# Resolve the swc compiler binary. swarm-code ships beside swarmrt
# (../swarmrt/bin/swc); allow an explicit override via env, then fall
# back to PATH, then the sibling-repo path.
fun resolve_swc() {
    override = getenv("SWARM_CODE_SWC")
    if (override != nil) { to_string(override) }
    else {
        r = run_sh("command -v swc 2>/dev/null", read_probe_timeout_s() * 1000)
        found = string_trim(elem(r, 1))
        if (string_length(found) > 0) { found }
        else { "../swarmrt/bin/swc" }
    }
}

# Format the parsed results list as a readable string for the model.
fun format_search_results(results, i, acc) {
    if (length(results) == 0) {
        if (string_length(acc) == 0) { "(no results)" } else { acc }
    } else {
        entry = hd(results)
        title = to_string(map_get(entry, 'title'))
        url = to_string(map_get(entry, 'url'))
        snip = to_string(map_get(entry, 'snippet'))
        block = "[" ++ to_string(i + 1) ++ "] " ++ title ++ "\n" ++
                "    " ++ url ++ "\n" ++
                "    " ++ snip ++ "\n\n"
        format_search_results(tl(results), i + 1, acc ++ block)
    }
}

# ------------------------------------------------------------
# multi_edit — apply a sequence of edits atomically to one file
# ------------------------------------------------------------
# args: {"path": "...", "edits": [{"old_string": ..., "new_string": ...}, ...]}
# Semantics: load file once, apply edits in order, write result once.
# Each edit's old_string must match exactly once in the current buffer
# (checked via string_contains before/after replace). If any edit fails
# the whole operation aborts and the file is not modified.
fun do_multi_edit(args) {
    path = resolve_path_arg(args)
    edits = map_get(args, 'edits')
    if (path == nil) { "error: missing path" }
    else {
        if (edits == nil) { "error: missing edits list" }
        else {
            guard = PathGuard.validate_write(to_string(path))
            if (guard != "ok") { guard }
            else {
                loaded = load_for_edit(path)
                tag = elem(loaded, 0)
                if (tag == 'error') { elem(loaded, 1) }
                else { if (tag == 'missing') {
                    "error: could not read " ++ path ++ " (no such file — use write to create it)"
                } else {
                    apply_edits(path, elem(loaded, 1), edits, 0, length(edits))
                }}
            }
        }
    }
}

fun apply_edits(path, buffer, edits, count, total) {
    if (length(edits) == 0) {
        rc = file_write(path, buffer)
        if (rc == 'ok') {
            "ok: applied " ++ to_string(count) ++ " edits to " ++ path
        } else {
            "error: could not write " ++ path
        }
    } else {
        edit_map = hd(edits)
        old_s = map_get(edit_map, 'old_string')
        new_s = map_get(edit_map, 'new_string')
        replace_all = is_truthy(map_get(edit_map, 'replace_all'))
        # 1-based for messages so "edit 1 of N" matches how a human counts.
        idx = to_string(count + 1) ++ " of " ++ to_string(total)
        if (old_s == nil) { "error: edit " ++ idx ++ " missing old_string" }
        else {
            if (new_s == nil) { "error: edit " ++ idx ++ " missing new_string" }
            else {
                # Count in the CURRENT buffer (pre-replace) — using
                # the post-replace check produced false positives when
                # new_string contained old_string as a substring.
                eol = crlf_adapt(buffer, old_s, new_s)
                old_s = elem(eol, 0)
                new_s = elem(eol, 1)
                occ = count_substrings(buffer, old_s)
                if (occ == 0) {
                    # Exact miss — retry against normalized copies (quotes /
                    # trailing whitespace) before aborting the batch.
                    norm = normalized_edit(buffer, old_s, new_s, replace_all)
                    if (norm == nil) {
                        "error: edit " ++ idx ++ " — old_string not found in " ++ path ++ ":\n--- old_string ---\n" ++ old_s ++ "\n--- end ---\nCheck trailing spaces, tabs-vs-spaces, or curly quotes. Edits apply in order; an earlier edit may have changed this text."
                    } else {
                        apply_edits(path, norm, tl(edits), count + 1, total)
                    }
                } else { if (occ > 1 && replace_all == 'false') {
                    "error: edit " ++ idx ++ " — old_string appears " ++ to_string(occ) ++ " times; add surrounding context to make it unique, or set replace_all=true on this edit"
                } else {
                    # occ == 1, OR occ > 1 with replace_all on this edit.
                    replaced = replace_all_occ(buffer, old_s, new_s)
                    apply_edits(path, replaced, tl(edits), count + 1, total)
                }}
            }
        }
    }
}

# ------------------------------------------------------------
# todo_write — manage the session todo list
# ------------------------------------------------------------
# args: {"todos": [{"content": "...", "status": "pending|in_progress|completed", "id": "..."}, ...]}
# We store the list as a JSON string in an ETS entry keyed by 'todos_list'.
# The ETS table id lives in opts['todos_table'].
fun do_todo_write(args, opts) {
    todos = map_get(args, 'todos')
    table = map_get(opts, 'todos_table')
    if (todos == nil) { "error: missing 'todos' argument" }
    else {
        if (table == nil) { "error: todo state not initialised" }
        else {
            # Re-encode the list to preserve as a JSON string.
            encoded = json_encode(todos)
            ets_put(table, 'todos_list', encoded)
            # Render the checklist to the terminal and return a
            # compact confirmation to the model.
            print("")
            print(UI.todo_list_render(todos))
            print("")
            "ok: " ++ UI.todo_summary(todos)
        }
    }
}

# Read current todo list as raw JSON (for system prompt injection).
fun todo_read_json(opts) {
    table = map_get(opts, 'todos_table')
    if (table == nil) {
        "[]"
    } else {
        stored = ets_get(table, 'todos_list')
        if (stored == nil) { "[]" } else { stored }
    }
}

# Read and render the todo list for /todos display.
fun todo_read(opts) {
    table = map_get(opts, 'todos_table')
    if (table == nil) { nil }
    else {
        stored = ets_get(table, 'todos_list')
        if (stored == nil) { nil }
        else {
            parsed = json_decode(stored)
            if (parsed == nil) { nil }
            else { parsed }
        }
    }
}

# ------------------------------------------------------------
# web_fetch — http_get a URL and return plain text
# ------------------------------------------------------------
# args: {"url": "...", "prompt": "optional, instruction for summarization"}
# v1 strips HTML tags via a sed-backed shell command and caps output.
# When prompt is provided we append an instruction block to the body —
# the model can then summarize on its next turn.
fun do_web_fetch(args, opts) {
    url = map_get(args, 'url')
    if (url == nil) { "error: missing 'url'" }
    else {
        # Pre-flight feedback: http_get is a single blocking builtin (0-45s,
        # ESC-interruptible upstream) with no poll loop to hang a heartbeat on.
        # Print one dim grey line before it and clear right after, gated off
        # in headless/subagent runs.
        show_wait = if (map_get(opts, 'headless') == 'true') { 'false' }
                    else { if (map_get(opts, 'is_subagent') == 'true') { 'false' }
                    # mcp_server mode reserves stdout for JSON-RPC — never print there.
                    else { if (map_get(opts, 'execution_context') == "mcp_server") { 'false' } else { 'true' } } }
        if (show_wait == 'true') {
            print_inline("\r\e[K  " ++ UI.dim_text("⋯ fetching " ++ fetch_host_label(url) ++ "…"))
        }
        # http_get(url, headers) → response body string, or nil on failure
        body = http_get(url, [])
        if (show_wait == 'true') { UI.tool_progress_clear() }
        if (body == nil) {
            "error: fetch failed for " ++ url
        } else {
            # Strip HTML by writing to a tmp file and running a shell pipeline.
            # This avoids needing a native HTML parser in .sw.
            tmp_path = "/tmp/swarm_code_fetch.html"
            file_write(tmp_path, body)
            strip_cmd = "cat " ++ tmp_path ++
                        " | sed -e 's/<script[^>]*>[^<]*<\\/script>//g'" ++
                        " -e 's/<style[^>]*>[^<]*<\\/style>//g'" ++
                        " -e 's/<[^>]*>//g'" ++
                        " -e 's/&nbsp;/ /g' -e 's/&amp;/\\&/g'" ++
                        " -e 's/&lt;/</g' -e 's/&gt;/>/g'" ++
                        " -e 's/&quot;/\"/g' | tr -s ' \\n' | head -c 30000"
            result = run_sh(strip_cmd ++ " 2>&1", fetch_timeout_s() * 1000)
            text = elem(result, 1)
            file_delete(tmp_path)
            "fetched " ++ url ++ " (" ++ to_string(string_length(text)) ++
                " chars after strip)\n\n" ++ text
        }
    }
}

# ------------------------------------------------------------
# browser_* — CDP browser control via swarmrt's wsc_* / chrome_launch
# ------------------------------------------------------------
# A single session is held in opts['browser_table'] (an ETS table).
# First call to browser_launch lazy-creates it. Subsequent calls
# reuse — chrome stays warm across the whole REPL session.

fun ensure_browser(opts) {
    table = map_get(opts, 'browser_table')
    if (table == nil) { nil }
    else {
        sess = ets_get(table, 'session')
        if (sess == nil) { nil }
        else {
            # If the prior session's WS was flagged dead (transport failure or
            # an unresponsive CDP call in cdp_call_with_timeout), transparently
            # relaunch rather than operating on a stale handle. Chrome usually
            # stays warm on :9222, so this is a fast re-attach, not a cold start.
            if (ets_get(sess, 'dead') == 'true') {
                Browser.close(sess)
                fresh = Browser.init('true')
                if (fresh == nil) {
                    ets_delete(table, 'session')
                    nil
                } else {
                    ets_put(table, 'session', fresh)
                    fresh
                }
            } else { sess }
        }
    }
}

fun do_browser_launch(args, opts) {
    table = map_get(opts, 'browser_table')
    if (table == nil) { "error: browser table not initialised in opts" }
    else {
        existing = ets_get(table, 'session')
        if (existing != nil) {
            "ok: browser already launched (reusing session)"
        } else {
            headless_v = map_get(args, 'headless')
            # Default to a VISIBLE browser (real WebGL, you can watch it) — only
            # go headless if the caller explicitly asks for it.
            headless = if (headless_v == 'true' || headless_v == "true") { 'true' } else { 'false' }
            sess = Browser.init(headless)
            if (sess == nil) {
                "error: chrome_launch failed — is Chrome / Chromium installed? checked /Applications and /usr/bin"
            } else {
                ets_put(table, 'session', sess)
                "ok: browser launched (headless=" ++ to_string(headless) ++ ")"
            }
        }
    }
}

fun do_browser_navigate(args, opts) {
    sess = ensure_browser(opts)
    url = map_get(args, 'url')
    if (sess == nil) { "error: no browser session — call browser_launch first" }
    else { if (url == nil) { "error: navigate requires 'url'" }
    else { Browser.navigate(sess, url, opts) }}
}

fun do_browser_click(args, opts) {
    sess = ensure_browser(opts)
    sel = map_get(args, 'selector')
    if (sess == nil) { "error: no browser session — call browser_launch first" }
    else { if (sel == nil) { "error: click requires 'selector'" }
    else { Browser.click(sess, sel, opts) }}
}

fun do_browser_type(args, opts) {
    sess = ensure_browser(opts)
    sel = map_get(args, 'selector')
    text = map_get(args, 'text')
    if (sess == nil) { "error: no browser session — call browser_launch first" }
    else { if (sel == nil) { "error: type requires 'selector'" }
    else { if (text == nil) { "error: type requires 'text'" }
    else { Browser.type_text(sess, sel, text, opts) }}}
}

fun do_browser_screenshot(args, opts) {
    sess = ensure_browser(opts)
    path_v = map_get(args, 'path')
    path = if (path_v == nil) { "/tmp/swc-page.png" } else { to_string(path_v) }
    if (sess == nil) { "error: no browser session — call browser_launch first" }
    else { Browser.screenshot(sess, path, opts) }
}

fun do_browser_get_text(args, opts) {
    sess = ensure_browser(opts)
    sel = map_get(args, 'selector')
    if (sess == nil) { "error: no browser session — call browser_launch first" }
    else { Browser.get_text(sess, sel, opts) }
}

fun do_browser_get_html(args, opts) {
    sess = ensure_browser(opts)
    if (sess == nil) { "error: no browser session — call browser_launch first" }
    else { Browser.get_html(sess, opts) }
}

fun do_browser_evaluate(args, opts) {
    sess = ensure_browser(opts)
    expr = map_get(args, 'expression')
    if (sess == nil) { "error: no browser session — call browser_launch first" }
    else { if (expr == nil) { "error: evaluate requires 'expression'" }
    else { Browser.evaluate(sess, expr, opts) }}
}

fun do_browser_close(args, opts) {
    table = map_get(opts, 'browser_table')
    if (table == nil) { "ok: no browser to close" }
    else {
        sess = ets_get(table, 'session')
        if (sess == nil) { "ok: no browser session to close" }
        else {
            Browser.close(sess)
            ets_delete(table, 'session')
            "ok: browser session closed (chrome still running for fast re-launch)"
        }
    }
}

fun do_browser_console(args, opts) {
    sess = ensure_browser(opts)
    if (sess == nil) { "error: no browser session — call browser_launch first" }
    else {
        logs = Browser.console_logs(sess)
        if (logs == nil || logs == "[]" || logs == "") {
            "ok: no console output/errors captured yet — navigate (or reload) the page; " ++
            "the capture records console + JS errors from page load onward"
        } else {
            "console output + JS errors (most recent last):\n" ++ logs
        }
    }
}

# ============================================================
# Skills — Hermes-style reusable procedures
# ============================================================
# Wraps the Skills module so the agent can author, look up, and
# delete its own playbooks. Skills live as SKILL.md files under
# ~/.swarm-code/skills/<slug>/ — see skills.sw for the layout.

fun do_learn_skill(args) {
    name = map_get(args, 'name')
    desc = map_get(args, 'description')
    triggers = map_get(args, 'triggers')
    instr = map_get(args, 'instructions')
    if (name == nil || string_length(to_string(name)) == 0) {
        "error: learn_skill requires 'name'"
    }
    else { if (instr == nil || string_length(to_string(instr)) == 0) {
        "error: learn_skill requires 'instructions'"
    }
    else {
        d = if (desc == nil) { "" } else { to_string(desc) }
        t = if (triggers == nil) { "" } else { to_string(triggers) }
        Skills.save(to_string(name), d, t, to_string(instr))
    }}
}

fun do_recall_skill(args) {
    slug = map_get(args, 'slug')
    if (slug == nil) { "error: recall_skill requires 'slug'" }
    else { Skills.recall(to_string(slug)) }
}

fun do_forget_skill(args) {
    slug = map_get(args, 'slug')
    if (slug == nil) { "error: forget_skill requires 'slug'" }
    else { Skills.forget(to_string(slug)) }
}

fun do_skill_list(args) {
    Skills.list_index()
}

# ============================================================
# session_search — FTS5 over every past conversation turn
# ============================================================
fun do_session_search(args) {
    q = map_get(args, 'query')
    if (q == nil || string_length(to_string(q)) == 0) {
        "error: session_search requires 'query'"
    } else {
        limit_v = map_get(args, 'limit')
        # Cap at 30 so a fishing-expedition match doesn't flood the context.
        cap = if (limit_v == nil) { 10 }
              else {
                  n = limit_v
                  if (n > 30) { 30 } else { if (n < 1) { 1 } else { n }}
              }
        SessionSearch.search_render(to_string(q), cap)
    }
}

# ============================================================
# read_image — attach an image to the next user-message turn
# ============================================================
# The model calls this when the user references a local image path.
# The handler base64-encodes the file and enqueues it in the
# session attachment table. On the NEXT outbound request, llm.sw
# transforms the user message into a multimodal content array.
fun do_read_image(args, opts) {
    if (Vision.supports(opts) == 'false') {
        "error: this profile doesn't support vision — switch to one " ++
        "with vision:true in settings.json (e.g. kimi), or set " ++
        "SWARM_CODE_VISION=1 to force"
    }
    else {
        path = map_get(args, 'path')
        if (path == nil || string_length(to_string(path)) == 0) {
            "error: read_image requires 'path'"
        }
        else {
            entry = Vision.attach(opts, to_string(path))
            if (entry == nil) {
                "error: could not read or encode " ++ to_string(path) ++
                " (file missing, unsupported MIME, or base64 failed)"
            }
            else {
                "ok: image attached — it will appear in your NEXT " ++
                "request. Continue the turn with your question."
            }
        }
    }
}
