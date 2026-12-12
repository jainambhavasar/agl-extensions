const std = @import("std");
const a = @import("agent");
comptime {
    _ = a;
}
const F = a.F;
const Str = []const u8;
const mem = std.mem;
const alloc = std.heap.wasm_allocator;

const prefix = "agl-";

const description = "Run a long-lived interactive program in a named tmux session. The call returns immediately. Read output later and send keys without attaching.";

const schema =
    \\{"type":"object","properties":{"action":{"type":"string","enum":["start","read","send","list","kill","open"]},"name":{"type":"string","description":"Session name. Stored as agl-<name>."},"command":{"type":"string","description":"Command to type into a new session. Ignored if the session exists."},"cwd":{"type":"string","description":"Working directory for a new session. Defaults to the project cwd."},"input":{"type":"string","description":"Text to type for action send."},"submit":{"type":"boolean","description":"Press Enter after input. Default true."},"lines":{"type":"number","description":"Scrollback lines to capture. Default 200."}},"required":["action"]}
;

const guide =
    \\Terminal tool (term): Start, read, type into, list, or stop a background tmux terminal
    \\- Use term instead of bash when a command must keep running after the call returns, such as flutter run, a dev server, a REPL, or a log stream.
    \\- Use term action read to inspect a session. Do not assume the first read contains the final result.
    \\- Use term action send to type into a session. Never tmux attach from bash; attach blocks and dies when the tool call ends.
    \\- Do not start a new command in a session that already exists. term start reports the existing session instead of restarting it.
;

const find_tmux =
    \\T=
    \\for c in "${TMUX_BIN:-}" /opt/homebrew/bin/tmux /usr/local/bin/tmux tmux; do
    \\  if [ -n "$c" ] && "$c" -V >/dev/null 2>&1; then T=$c; break; fi
    \\done
    \\
;

const need_tmux =
    \\[ -n "$T" ] || { echo "tmux is not installed. Install it with: brew install tmux"; exit 2; }
    \\
;

const no_session =
    \\"$T" has-session -t "$s" 2>/dev/null || { echo "No session $s"; exit 1; }
    \\
;

const viewer =
    \\if [ "$(uname)" != Darwin ]; then echo "run in another terminal: tmux attach -t $s"; exit 0; fi
    \\mkdir -p "$d" || exit 1
    \\f="$d/attach-$s.sh"
    \\printf '%s\n' '#!/bin/zsh' 'export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"' "exec tmux attach -t \"$s\"" >"$f" || exit 1
    \\chmod 755 "$f" || exit 1
    \\if open -na Ghostty.app --args -e "$f" >/dev/null 2>&1; then echo "opened Ghostty on $s"; exit 0; fi
    \\osascript -e "tell application \"Terminal\" to do script \"export PATH=\\\"/opt/homebrew/bin:\$PATH\\\"; tmux attach -t $s\"" >/dev/null || exit 1
    \\echo "opened Terminal on $s"
    \\
;

const Kind = enum { start, read, send, kill, list, open, cmd_list, cmd_open, complete, pid, quiet };

const Job = struct {
    job: u64 = 0,
    hook: u64 = 0,
    kind: Kind = .quiet,
    target: Str = "",
    extra: Str = "",
    seq: u64 = 0,
};

const Owner = struct { session: Str, pid: Str };

var jobs = [_]Job{.{}} ** 32;
var owners: std.ArrayList(Owner) = .empty;
var is_server = false;
var home: Str = "";
var session: Str = "";
var cwd: Str = "";
var pid: Str = "";
var picker: u64 = 0;
var sh: std.ArrayList(u8) = .empty;

fn dup(s: Str) Str {
    return alloc.dupe(u8, s) catch "";
}

fn free(s: Str) void {
    if (s.len > 0) alloc.free(s);
}

fn set(slot: *Str, value: Str) void {
    const copy = dup(value);
    free(slot.*);
    slot.* = copy;
}

fn w(s: Str) void {
    sh.appendSlice(alloc, s) catch {};
}

fn q(s: Str) void {
    w("'");
    for (s) |c| {
        if (c == '\'') w("'\\''") else sh.append(alloc, c) catch {};
    }
    w("'");
}

fn begin(target: Str) void {
    sh.clearRetainingCapacity();
    w(find_tmux);
    w(need_tmux);
    w("s=");
    q(target);
    w("\n");
}

fn newSession(dir: Str, owner: Str, sid: Str) void {
    w("\"$T\" new-session -d -s \"$s\" -c ");
    q(dir);
    w(" || exit 1\n");
    if (owner.len > 0) {
        w("\"$T\" set-option -t \"$s\" @agl_owner ");
        q(owner);
        w(" || exit 1\n");
    }
    if (sid.len > 0) {
        w("\"$T\" set-option -t \"$s\" @agl_session ");
        q(sid);
        w(" >/dev/null 2>&1\n");
    }
}

fn openScript(target: Str, dir: Str, owner: Str, sid: Str) void {
    begin(target);
    w("if ! \"$T\" has-session -t \"$s\" 2>/dev/null; then\n");
    newSession(dir, owner, sid);
    w("fi\nd=");
    q(if (home.len > 0) home else "/tmp");
    w("/agl-term\n");
    w(viewer);
}

fn listScript() void {
    sh.clearRetainingCapacity();
    w(find_tmux);
    w("[ -n \"$T\" ] || exit 0\n\"$T\" list-sessions -F '#{session_name}' 2>/dev/null\nexit 0\n");
}

fn spawn(j: Job) bool {
    for (&jobs) |*slot| {
        if (slot.job != 0) continue;
        slot.* = j;
        slot.job = a.spawn(sh.items);
        return true;
    }
    return false;
}

fn validName(name: Str) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    }
    return true;
}

fn targetFor(name: Str) Str {
    if (mem.startsWith(u8, name, prefix)) return dup(name);
    return mem.concat(alloc, u8, &.{ prefix, name }) catch "";
}

fn invalid(name: Str) Str {
    return mem.concat(alloc, u8, &.{ "Invalid terminal name \"", name, "\". Use letters, digits, \"-\" and \"_\" only." }) catch "invalid name";
}

fn ownerOf(sid: Str) Str {
    for (owners.items) |o| {
        if (mem.eql(u8, o.session, sid)) return o.pid;
    }
    return "";
}

fn trimEnd(s: Str) Str {
    return mem.trimRight(u8, s, " \t\r\n");
}

fn paneText(target: Str, out: Str) Str {
    const text = trimEnd(out);
    if (mem.trim(u8, text, " \t\r\n").len > 0) return dup(text);
    return mem.concat(alloc, u8, &.{ "(", target, " is empty)" }) catch "";
}

fn sessions(out: Str) std.ArrayList(Str) {
    var list: std.ArrayList(Str) = .empty;
    var it = mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        const name = mem.trim(u8, line, " \t\r");
        if (mem.startsWith(u8, name, prefix)) list.append(alloc, name) catch {};
    }
    return list;
}

fn json(args: Str, key: Str) Str {
    return a.json.str(alloc, a.json.get(args, key));
}

fn toolCall(id: u64, args: Str, session_cwd: Str, sid: Str) void {
    const action = json(args, "action");
    defer free(action);
    const name = json(args, "name");
    defer free(name);
    const kinds = [_]Str{ "start", "read", "send", "kill", "list", "open" };
    var kind: ?Kind = null;
    inline for (kinds, 0..) |k, i| {
        if (mem.eql(u8, action, k)) kind = @enumFromInt(i);
    }
    const k = kind orelse return a.reply(id, "action must be one of start, read, send, list, kill, open", 1, "");
    if (k == .list) {
        listScript();
        if (!spawn(.{ .hook = id, .kind = .list })) a.reply(id, "too many terminal operations", 1, "");
        return;
    }
    if (name.len == 0) return a.reply(id, "name is required", 1, "");
    if (!validName(name)) {
        const msg = invalid(name);
        defer free(msg);
        return a.reply(id, msg, 1, "");
    }
    const target = targetFor(name);
    var extra: Str = "";
    begin(target);
    switch (k) {
        .start => {
            const given = json(args, "cwd");
            defer free(given);
            const dir = if (given.len == 0) dup(session_cwd) else if (given[0] == '/') dup(given) else mem.concat(alloc, u8, &.{ session_cwd, "/", given }) catch "";
            defer free(dir);
            const command = json(args, "command");
            w("if \"$T\" has-session -t \"$s\" 2>/dev/null; then echo E; \"$T\" capture-pane -p -t \"$s\" -S -80 || exit 1; exit 0; fi\n");
            newSession(dir, ownerOf(sid), sid);
            if (mem.trim(u8, command, " \t\r\n").len > 0) {
                w("\"$T\" send-keys -t \"$s\" -l -- ");
                q(command);
                w(" || exit 1\n\"$T\" send-keys -t \"$s\" Enter || exit 1\n");
            }
            w("echo S\n");
            extra = command;
        },
        .read => {
            const raw = a.json.int(a.json.get(args, "lines")) orelse 200;
            const lines: u64 = @intCast(@max(raw, 1));
            var buf: [24]u8 = undefined;
            w(no_session);
            w("\"$T\" capture-pane -p -t \"$s\" -S -");
            w(a.json.itoa(&buf, lines));
            w(" || exit 1\n");
        },
        .send => {
            const input = json(args, "input");
            defer free(input);
            const submit = a.json.get(args, "submit");
            const enter = !(submit != null and mem.eql(u8, submit.?, "false"));
            w(no_session);
            if (input.len > 0) {
                w("\"$T\" send-keys -t \"$s\" -l -- ");
                q(input);
                w(" || exit 1\n");
            }
            if (enter) w("\"$T\" send-keys -t \"$s\" Enter || exit 1\n");
            w("\"$T\" capture-pane -p -t \"$s\" -S -40 || exit 1\n");
        },
        .kill => w("\"$T\" kill-session -t \"$s\" || exit 1\n"),
        .open => openScript(target, session_cwd, ownerOf(sid), sid),
        .list => unreachable,
        else => {},
    }
    if (!spawn(.{ .hook = id, .kind = k, .target = target, .extra = extra })) {
        a.reply(id, "too many terminal operations", 1, "");
        free(target);
        free(extra);
    }
}

fn cleanup(sid: Str) void {
    sh.clearRetainingCapacity();
    w(find_tmux);
    w("[ -n \"$T\" ] || exit 0\nme=");
    q(sid);
    w("\n\"$T\" list-sessions -F '#{session_name} #{@agl_session}' 2>/dev/null | while read -r n o; do\n");
    w("  case $n in agl-*) [ \"$o\" = \"$me\" ] && \"$T\" kill-session -t \"$n\" 2>/dev/null ;; esac\ndone\nexit 0\n");
    _ = spawn(.{ .kind = .quiet });
}

fn sweep() void {
    sh.clearRetainingCapacity();
    w(find_tmux);
    w("[ -n \"$T\" ] || exit 0\nme=");
    q(pid);
    w("\n\"$T\" list-sessions -F '#{session_name} #{@agl_owner}' 2>/dev/null | while read -r n o; do\n");
    w("  case $n in agl-*) ;; *) continue ;; esac\n  case $o in ''|*[!0-9]*) continue ;; esac\n");
    w("  [ \"$o\" = \"$me\" ] && continue\n  ps -p \"$o\" >/dev/null 2>&1 || \"$T\" kill-session -t \"$n\" 2>/dev/null\ndone\nexit 0\n");
    _ = spawn(.{ .kind = .quiet });
}

fn announce() void {
    if (pid.len == 0 or session.len == 0) return;
    a.emit_scoped("agl.term:owner", pid, true, .session);
    sweep();
}

fn openFromClient(name: Str) void {
    if (!validName(name)) {
        const msg = invalid(name);
        defer free(msg);
        return a.notify(msg);
    }
    const target = targetFor(name);
    openScript(target, cwd, pid, session);
    if (!spawn(.{ .kind = .cmd_open, .target = target })) free(target);
}

fn onCommand(args: Str) void {
    var it = mem.tokenizeAny(u8, args, " \t\r\n");
    const name = it.next() orelse "";
    if (name.len > 0) return openFromClient(name);
    listScript();
    _ = spawn(.{ .kind = .cmd_list });
}

fn complete(ev: a.Event) void {
    const text = ev.str(F.text);
    const at: usize = @intCast(@min(ev.uint(F.index), text.len));
    const before = text[0..at];
    if (!mem.startsWith(u8, before, "/term ")) return;
    const arg = before[6..];
    if (mem.indexOfAny(u8, arg, " \t\n") != null) return;
    listScript();
    _ = spawn(.{ .kind = .complete, .seq = ev.uint(F.seq), .extra = dup(arg) });
}

fn output(ev: a.Event) Str {
    const handle = ev.uint(F.handle);
    if (handle == 0) return dup(ev.str(F.text));
    defer a.release(handle);
    const size: usize = @intCast(ev.uint(F.size));
    const buf = alloc.alloc(u8, size) catch return "";
    if (a.read_handle(handle, 0, buf) != @as(i64, @intCast(size))) {
        alloc.free(buf);
        return "";
    }
    return buf;
}

fn finish(j: Job, status: u64, out: Str) void {
    const failed = status != 0;
    const err: Str = if (trimEnd(out).len > 0) trimEnd(out) else "tmux failed";
    switch (j.kind) {
        .quiet => {},
        .pid => {
            set(&pid, mem.trim(u8, out, " \r\n"));
            announce();
        },
        .list, .cmd_list, .complete => {
            var list = sessions(out);
            defer list.deinit(alloc);
            if (j.kind == .complete) {
                var items: std.ArrayList(Str) = .empty;
                defer items.deinit(alloc);
                for (list.items) |s| {
                    const short = s[prefix.len..];
                    if (mem.startsWith(u8, short, j.extra)) items.append(alloc, short) catch {};
                }
                if (items.items.len > 0) a.dialogs.suggestions(j.seq, j.extra, items.items);
            } else if (j.kind == .cmd_list) {
                if (list.items.len == 0) return a.notify("No agl- terminals. Ask the agent to term start one.");
                picker = a.dialogs.select("Background terminals", list.items);
            } else if (list.items.len == 0) {
                a.reply(j.hook, "No agl- terminals.", 0, "");
            } else {
                const text = mem.join(alloc, "\n", list.items) catch "";
                defer free(text);
                a.reply(j.hook, text, 0, "");
            }
        },
        .cmd_open => a.notify(if (failed) err else trimEnd(out)),
        else => {
            if (failed) return a.reply(j.hook, err, 1, "");
            const text: Str = switch (j.kind) {
                .start => if (mem.startsWith(u8, out, "E\n") or mem.eql(u8, trimEnd(out), "E")) blk: {
                    const pane = paneText(j.target, if (out.len > 2) out[2..] else "");
                    defer free(pane);
                    break :blk mem.concat(alloc, u8, &.{ "exists ", j.target, "\n", pane }) catch "";
                } else if (mem.trim(u8, j.extra, " \t\r\n").len > 0)
                    mem.concat(alloc, u8, &.{ "started ", j.target, "\n$ ", j.extra }) catch ""
                else
                    mem.concat(alloc, u8, &.{ "started ", j.target }) catch "",
                .read => paneText(j.target, out),
                .send => blk: {
                    const pane = paneText(j.target, out);
                    defer free(pane);
                    break :blk mem.concat(alloc, u8, &.{ "sent to ", j.target, "\n\n", pane }) catch "";
                },
                .kill => mem.concat(alloc, u8, &.{ "killed ", j.target }) catch "",
                else => dup(trimEnd(out)),
            };
            defer free(text);
            a.reply(j.hook, text, 0, "");
        },
    }
}

fn result(ev: a.Event) void {
    const id = ev.uint(F.id);
    if (id != 0 and id == picker) {
        picker = 0;
        if (ev.uint(F.status) != 0) return;
        const picked = ev.str(F.text);
        return openFromClient(if (mem.startsWith(u8, picked, prefix)) picked[prefix.len..] else picked);
    }
    for (&jobs) |*slot| {
        if (slot.job == 0 or slot.job != id) continue;
        const j = slot.*;
        slot.* = .{};
        const out = output(ev);
        defer free(out);
        finish(j, ev.uint(F.status), out);
        free(j.target);
        free(j.extra);
        return;
    }
}

fn serverEvent(ev: a.Event) void {
    switch (ev.kind) {
        .hook => {
            const id = ev.uint(F.id);
            const event = ev.str(F.event);
            if (mem.eql(u8, event, "cancel")) {
                for (&jobs) |*slot| {
                    if (slot.hook == id) slot.kind = .quiet;
                }
                return;
            }
            if (mem.eql(u8, event, "system")) return a.reply(id, guide, 0, "");
            if (mem.eql(u8, event, "session_shutdown")) return cleanup(ev.str(F.session));
            if (ev.is("term")) toolCall(id, ev.str(F.args), ev.str(F.cwd), ev.str(F.session));
        },
        .bus => if (ev.is("agl.term:owner")) {
            const sid = ev.str(F.session);
            for (owners.items) |*o| {
                if (mem.eql(u8, o.session, sid)) return set(&o.pid, ev.str(F.data));
            }
            owners.append(alloc, .{ .session = dup(sid), .pid = dup(ev.str(F.data)) }) catch {};
        },
        .result => result(ev),
        else => {},
    }
}

pub fn onEvent(ev: a.Event) void {
    if (ev.kind == .init) {
        is_server = a.is_server(ev);
        if (is_server) {
            set(&home, ev.str(F.cwd));
            a.tool("term", description, schema);
            a.hook("system", 60);
            a.hook("session_shutdown", 60);
            a.subscribe("agl.term:owner");
            return;
        }
        set(&home, ev.str(F.home));
        set(&session, ev.str(F.session));
        set(&cwd, ev.str(F.cwd));
        a.command("/term", "List background terminals, or open one in Ghostty: /term <name>");
        a.dialogs.autocompleteProvider(true);
        sh.clearRetainingCapacity();
        w("echo $PPID\n");
        _ = spawn(.{ .kind = .pid });
        return;
    }
    if (is_server) return serverEvent(ev);
    switch (ev.kind) {
        .command => if (ev.is("/term")) onCommand(ev.str(F.args)),
        .composer => if (ev.is("ui.autocomplete")) complete(ev),
        .session => if (mem.eql(u8, ev.str(F.event), "opened")) {
            set(&session, ev.str(F.session));
            set(&cwd, ev.str(F.cwd));
            announce();
        },
        .result => result(ev),
        else => {},
    }
}
