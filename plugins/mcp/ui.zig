const std = @import("std");
const agent = @import("agent");
const F = agent.F;
const K = agent.Key;
const Str = []const u8;
const gpa = std.heap.wasm_allocator;
const accent = agent.role(.accent);
const muted = agent.role(.muted);
const dim = agent.role(.dim);
const success = agent.role(.success);
const warning = agent.role(.warning);
const danger = agent.role(.danger);
const fill = agent.Dim.fill(1);
const fixed = agent.Dim.fixed;

const root = 700;
const top = 701;
const gap1 = 702;
const title = 703;
const hint = 704;
const gap2 = 705;
const keys = 706;
const detail = 707;
const gap3 = 708;
const bottom = 709;
const first = 720;
const max_rows = 32;

const Row = struct { name: Str, state: Str, tools: Str, exposure: Str, scope: Str, err: Str, list: Str };

var status: Str = "";
var rows: [max_rows]Row = undefined;
var count: usize = 0;
var selected: usize = 0;
var expanded = false;
var active = false;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn parse() void {
    count = 0;
    var lines = std.mem.splitScalar(u8, status, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or eq(line, "-") or count == max_rows) continue;
        var f = std.mem.splitScalar(u8, line, '\t');
        rows[count] = .{
            .name = f.next() orelse "",
            .state = f.next() orelse "",
            .tools = f.next() orelse "0",
            .exposure = f.next() orelse "",
            .scope = f.next() orelse "",
            .err = f.next() orelse "",
            .list = f.next() orelse "",
        };
        count += 1;
    }
    selected = @min(selected, count -| 1);
}

fn add(id: u64, kind: agent.Kind, h: u32) void {
    agent.create(id, kind).width(fill).height(fixed(h)).wrap(false).done();
    agent.insert(root, id);
}

fn open() void {
    parse();
    if (count == 0) return agent.statusLine("No MCP servers configured · add them to ~/.agent/mcp.json or .agent/mcp.json");
    active = true;
    expanded = false;
    agent.create(root, .column).width(fill).done();
    agent.create(top, .divider).fg(accent).done();
    agent.insert(root, top);
    add(gap1, .spacer, 1);
    agent.create(title, .text).text("MCP Servers").attrs(agent.Attr.bold).done();
    agent.insert(root, title);
    agent.create(hint, .text).fg(dim).wrap(false).text("↑↓ select · enter show tools · ctrl+r reconnect · ctrl+l sign in · esc close").done();
    agent.insert(root, hint);
    add(gap2, .spacer, 1);
    for (0..max_rows) |i| add(first + i, .text, 0);
    agent.create(detail, .text).width(fill).fg(muted).done();
    agent.insert(root, detail);
    add(gap3, .spacer, 1);
    agent.create(bottom, .divider).fg(accent).done();
    agent.insert(root, bottom);
    agent.create(keys, .text).width(fill).height(fixed(0)).focusable(true).shortcut("up").shortcut("down").shortcut("enter").shortcut("ctrl+r").shortcut("ctrl+l").done();
    agent.insert(root, keys);
    agent.mount(root, "overlay");
    agent.focus(keys);
    draw();
}

fn stateColor(s: Str) u32 {
    if (eq(s, "ready")) return success;
    if (eq(s, "failed")) return danger;
    if (eq(s, "disabled")) return dim;
    return warning;
}

fn stateLabel(s: Str) Str {
    if (eq(s, "ready")) return "connected";
    if (eq(s, "idle")) return "not started";
    if (eq(s, "auth")) return "needs sign-in";
    return s;
}

fn draw() void {
    if (!active) return;
    for (0..max_rows) |i| {
        if (i >= count) {
            agent.set(first + i).height(fixed(0)).done();
            continue;
        }
        const r = rows[i];
        const sel = i == selected;
        const meta = std.mem.concat(gpa, u8, &.{ "  ", r.tools, " tools · ", r.exposure, if (r.scope.len > 0) " · project" else "" }) catch "";
        agent.set(first + i).height(fixed(1))
            .span(if (sel) "→ " else "  ", accent, 0)
            .span("● ", stateColor(r.state), 0)
            .span(r.name, if (sel) accent else agent.role(.fg), agent.Attr.bold)
            .span("  ", 0, 0)
            .span(stateLabel(r.state), stateColor(r.state), 0)
            .span(meta, muted, 0).done();
    }
    if (count == 0) return;
    const r = rows[selected];
    var text: std.ArrayList(u8) = .empty;
    if (r.err.len > 0) text.appendSlice(gpa, r.err) catch {};
    if (expanded and r.list.len > 0) {
        if (text.items.len > 0) text.append(gpa, '\n') catch {};
        var it = std.mem.splitScalar(u8, r.list, ',');
        while (it.next()) |t| {
            text.appendSlice(gpa, "\n  ") catch {};
            text.appendSlice(gpa, t) catch {};
        }
    }
    agent.set(detail).height(if (text.items.len > 0) agent.Dim.fit() else fixed(0)).text(text.items).done();
}

pub fn onEvent(ev: agent.Event) void {
    switch (ev.kind) {
        .init => {
            agent.command("/mcp", "show MCP servers, their tools, and reconnect them");
            agent.subscribe("agl.mcp:status");
        },
        .command => if (ev.is("/mcp")) {
            if (!active) open();
        },
        .bus => if (eq(ev.str(F.name), "agl.mcp:status")) {
            if (status.len > 0) gpa.free(status);
            status = gpa.dupe(u8, ev.str(F.data)) catch "";
            if (active) {
                parse();
                draw();
            }
        },
        .key => {
            if (!active or ev.uint(F.key) != keys) return;
            switch (ev.uint(F.code)) {
                K.up => selected = if (selected == 0) count -| 1 else selected - 1,
                K.down => selected = if (selected + 1 >= count) 0 else selected + 1,
                K.enter => expanded = !expanded,
                K.char => if (ev.uint(F.ch) == 'r' and count > 0) {
                    agent.emit_scoped("agl.mcp:reconnect", rows[selected].name, false, .global);
                    agent.statusLine("Reconnecting MCP server…");
                } else if (ev.uint(F.ch) == 'l' and count > 0) {
                    agent.emit_scoped("agl.mcp:login", rows[selected].name, false, .global);
                    agent.statusLine("Opening sign-in in your browser…");
                },
                else => {},
            }
            draw();
        },
        .widget => if (active and ev.uint(F.key) == root and eq(ev.str(F.event), "close")) {
            active = false;
        },
        else => {},
    }
}

pub fn afterEvents() void {}
