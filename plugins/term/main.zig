const std = @import("std");
const a = @import("agent");
comptime {
    _ = a;
}
const F = a.F;
const mem = std.mem;
const alloc = std.heap.wasm_allocator;
const Str = []const u8;
const script = @embedFile("term.sh");
const request = "agl.term:request";
const choices = "agl.term:choices";
const notice = "agl.term:notice";
const query = "agl.term:query";
const names = "agl.term:names";
const Mode = enum { tool, list, open, clean, complete };
var revision: u64 = 0;
var prefix: Str = "";
var candidates: ?Str = null;
fn suggest() void {
    const data = candidates orelse return;
    var it = mem.tokenizeScalar(u8, data, '\n');
    var items: [256]Str = undefined;
    var n: usize = 0;
    while (it.next()) |label| {
        if (!mem.startsWith(u8, label, "agl-")) continue;
        const name = label[4..];
        if (!mem.startsWith(u8, name, prefix)) continue;
        if (eq(name, prefix)) return;
        items[n] = name;
        n += 1;
        if (n == items.len) break;
    }
    if (n != 0) a.dialogs.suggestions(revision, prefix, items[0..n]);
}
fn eq(x: Str, y: Str) bool {
    return mem.eql(u8, x, y);
}

var server = false;
var cwd: Str = "";
var picker: u64 = 0;
fn command(name: Str) void {
    const msg = mem.concat(alloc, u8, &.{ name, "\x00", cwd }) catch return;
    defer alloc.free(msg);
    a.emit_scoped(request, msg, false, .session);
}
fn client(ev: a.Event) void {
    switch (ev.kind) {
        .init, .session => {
            if (ev.kind == .init) {
                a.command("/term", "Pick a background terminal or open /term <name>");
                a.dialogs.autocompleteProvider(true);
                a.subscribe(names);
                a.subscribe(choices);
                a.subscribe(notice);
            }
            if (ev.str(F.cwd).len != 0) {
                alloc.free(cwd);
                cwd = alloc.dupe(u8, ev.str(F.cwd)) catch "";
            }
        },
        .composer => if (ev.is("ui.autocomplete")) {
            const text = ev.str(F.text);
            if (!mem.startsWith(u8, text, "/term ") or text.len != ev.uint(F.index) or mem.indexOfAny(u8, text[6..], " \t\n") != null) {
                revision = 0;
                if (candidates) |old| alloc.free(old);
                candidates = null;
                return;
            }
            if (revision == 0) a.emit_scoped(query, "", false, .session);
            revision = ev.uint(F.seq);
            alloc.free(prefix);
            prefix = alloc.dupe(u8, text[6..]) catch "";
            suggest();
        },
        .command => {
            var words = mem.tokenizeAny(u8, ev.str(F.args), " \n\r\t");
            command(words.next() orelse "");
        },
        .bus => {
            const data = ev.str(F.data);
            if (ev.is(names) and revision != 0) {
                if (candidates) |old| alloc.free(old);
                candidates = alloc.dupe(u8, data) catch null;
                return suggest();
            }
            if (ev.is(notice)) return a.notify(data);
            if (!ev.is(choices)) return;
            var items: [1024]Str = undefined;
            var n: usize = 0;
            var it = mem.tokenizeScalar(u8, data, '\n');
            while (it.next()) |s| {
                items[n] = s;
                n += 1;
                if (n == items.len) break;
            }
            if (n == 0) return a.notify("No agl- terminals. Use /term <name> to start one.");
            picker = a.dialogs.select("Background terminals", items[0..n]);
        },
        .result => if (picker != 0 and picker == ev.uint(F.id)) {
            picker = 0;
            if (ev.uint(F.status) == 0 and ev.str(F.text).len != 0) command(ev.str(F.text));
        },
        else => {},
    }
}

const Job = struct {
    mode: Mode = .clean,
    pending: u64 = 0,
    handle: u64 = 0,
    hook: u64 = 0,
    sid: Str = "",
    list: bool = false,
    buf: std.ArrayList(u8) = .empty,
    truncated: bool = false,
    fn done(j: *Job, output: Str, status: u64) void {
        const text = mem.trimEnd(u8, output, "\n\r");
        switch (j.mode) {
            .tool => a.reply(j.hook, if (j.list and text.len == 0 and status == 0) "No agl- terminals." else text, status, ""),
            .list, .open => a.emit_to(if (j.mode == .list and status == 0) choices else notice, text, false, .session, j.sid),
            .complete => a.emit_to(names, if (status == 0) text else "", false, .session, j.sid),
            .clean => {},
        }
        alloc.free(j.sid);
        j.buf.deinit(alloc);
        j.* = .{};
    }
};
var jobs = [_]Job{.{}} ** 16;
fn launch(mode: Mode, hook: u64, sid: Str, dir: Str, action: Str, name: Str, args: Str) void {
    var j = Job{ .mode = mode, .hook = hook, .sid = alloc.dupe(u8, sid) catch return, .list = eq(action, "list") };
    const work = a.json.str(alloc, a.json.get(args, "cwd"));
    defer alloc.free(work);
    const cmd = a.json.str(alloc, a.json.get(args, "command"));
    defer alloc.free(cmd);
    const input = a.json.str(alloc, a.json.get(args, "input"));
    defer alloc.free(input);
    const submit = a.json.get(args, "submit") orelse "true";
    var num: [24]u8 = undefined;
    const lines = a.json.itoa(&num, @intCast(@max(1, a.json.int(a.json.get(args, "lines")) orelse 200)));
    if (mode == .tool) {
        var valid = false;
        for ([_]Str{ "start", "list", "read", "send", "open", "kill" }) |s| if (eq(action, s)) {
            valid = true;
        };
        if (!valid) return j.done("Unknown terminal action", 1);
    }
    const argv = [_]Str{ "/bin/bash", "--noprofile", "--norc", "-c", script, "term", action, sid, name, work, cmd, input, submit, lines };
    for (argv) |s| if (mem.indexOfScalar(u8, s, 0) != null) return j.done("Invalid NUL in argument", 1);
    for (&jobs) |*slot| {
        if (slot.pending != 0 or slot.handle != 0) continue;
        j.pending = a.procStart(&argv, &.{}, dir);
        slot.* = j;
        return;
    }
    j.done("Terminal plugin busy", 1);
}

pub fn onEvent(ev: a.Event) void {
    if (ev.kind == .init) server = a.is_server(ev);
    if (!server) return client(ev);
    const sid = ev.str(F.session);
    const id = ev.uint(F.id);
    switch (ev.kind) {
        .init => {
            a.tool("term", "Use instead of bash for long-lived dev servers, watchers, REPLs and interactive programs. Start returns immediately and never restarts an existing terminal. Read again to check progress. Send literal input, optionally without Enter. Never attach from bash; open launches a viewer for the user.",
                \\{"type":"object","properties":{"action":{"type":"string","enum":["start","read","send","list","kill","open"]},"name":{"type":"string","description":"Required except for list. Stored as agl-<name>."},"command":{"type":"string","description":"Only run on new start"},"cwd":{"type":"string","description":"Defaults to project directory"},"input":{"type":"string"},"submit":{"type":"boolean","default":true},"lines":{"type":"integer","default":200}},"required":["action"]}
            );
            a.subscribe(request);
            a.subscribe(query);
            a.hook("session_shutdown", 0);
            launch(.clean, 0, "", "", "orphans", "", "");
        },
        .bus => if (ev.is(query) and sid.len != 0) {
            launch(.complete, 0, sid, "", "list", "", "");
        } else if (ev.is(request) and sid.len != 0) {
            const data = ev.str(F.data);
            const sep = mem.indexOfScalar(u8, data, 0) orelse return;
            launch(if (sep == 0) .list else .open, 0, sid, data[sep + 1 ..], if (sep == 0) "list" else "open", data[0..sep], "");
        },
        .hook => {
            const event = ev.str(F.event);
            if (eq(event, "session_shutdown")) return launch(.clean, 0, sid, "", "cleanup", "", "");
            if (eq(event, "cancel")) {
                for (&jobs) |*j| if (j.hook == id and id != 0) {
                    if (j.handle != 0) a.procKill(j.handle);
                    j.mode = .clean;
                    j.hook = 0;
                };
                return;
            }
            if (!ev.is("term")) return;
            const args = ev.str(F.args);
            const action = a.json.str(alloc, a.json.get(args, "action"));
            defer alloc.free(action);
            const name = a.json.str(alloc, a.json.get(args, "name"));
            defer alloc.free(name);
            launch(.tool, id, sid, ev.str(F.cwd), action, name, args);
        },
        .result => for (&jobs) |*j| {
            if (id == 0 or j.pending != id) continue;
            if (ev.uint(F.status) != 0) return j.done(ev.str(F.text), 1);
            j.pending = 0;
            j.handle = ev.uint(F.handle);
            return;
        },
        .proc => for (&jobs) |*j| {
            if (j.handle == 0 or j.handle != ev.uint(F.handle)) continue;
            if (eq(ev.str(F.event), "exit")) {
                if (j.truncated) j.buf.appendSlice(alloc, "\n[truncated]") catch {};
                return j.done(j.buf.items, ev.uint(F.status));
            }
            const chunk = ev.str(F.data);
            const n = @min(chunk.len, 48000 - j.buf.items.len);
            j.buf.appendSlice(alloc, chunk[0..n]) catch return j.done("Out of memory", 1);
            if (n < chunk.len) j.truncated = true;
            return;
        },
        else => {},
    }
}
