const std = @import("std");
const agent = @import("agent");
const chatgpt = @import("chatgpt.zig");
const claude = @import("claude.zig");
const Status = @import("status.zig").Status;
const json = agent.json;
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

const root = 1000;
const top = 1001;
const title = 1002;
const hint = 1003;
const gap1 = 1004;
const gap2 = 1005;
const detail = 1006;
const bottom = 1007;
const keys = 1008;
const first_row = 1020;
const max_rows = 24;
const row_base = 1100;
const label_base = 1110;
const field_base = 1120;

const APIS = [_]Str{ "openai-chat", "openai-responses", "anthropic" };
const API_NOTES = [_]Str{ "OpenAI-compatible Chat Completions (/chat/completions)", "OpenAI Responses API (/responses)", "Anthropic Messages API (/messages)" };
const LABELS = [_]Str{ "Name", "API", "Base URL", "API key", "Headers", "Models" };
const HINTS = [_]Str{
    "letters, digits, - . _ · models appear in /model as NAME:model",
    "←→ choose",
    "for example https://openrouter.ai/api/v1",
    "or ${ENV_VAR}; leave empty if the server needs no key",
    "optional · Name: value; Other: value",
    "optional, comma separated · empty fetches the server's /models",
};
const NFIELDS = LABELS.len;

const Entry = struct { name: Str, raw: Str };
const Preset = struct { name: Str, label: Str, note: Str, raw: Str };
const PRESETS = [_]Preset{
    .{ .name = "openrouter", .label = "OpenRouter", .note = "API key · hundreds of models", .raw = "{\"api\": \"openai-chat\", \"baseUrl\": \"https://openrouter.ai/api/v1\", \"apiKey\": \"${OPENROUTER_API_KEY}\"}" },
    .{ .name = "anthropic", .label = "Anthropic", .note = "Claude with an API key", .raw = "{\"api\": \"anthropic\", \"baseUrl\": \"https://api.anthropic.com/v1\", \"apiKey\": \"${ANTHROPIC_API_KEY}\"}" },
    .{ .name = "openai", .label = "OpenAI API", .note = "OpenAI models with an API key", .raw = "{\"api\": \"openai-responses\", \"baseUrl\": \"https://api.openai.com/v1\", \"apiKey\": \"${OPENAI_API_KEY}\"}" },
};
const Row = union(enum) { chatgpt, claude, preset: usize, provider: Entry, add };
var default_model: Str = "";

var home: Str = "";
var entries: std.ArrayList(Entry) = .empty;
var signed: std.ArrayList(Str) = .empty;
var mode: enum { closed, list, form } = .closed;
var selected: usize = 0;
var list_req: u64 = 0;
var action_req: u64 = 0;
var after_remove: ?Str = null;
var want_open = false;
var message: Str = "";
var message_role: u32 = 0;
var confirm: Str = "";

var values: [NFIELDS]std.ArrayList(u8) = .{std.ArrayList(u8).empty} ** NFIELDS;
var api_index: usize = 0;
var focus_index: usize = 0;
var editing: Str = "";
var extra: Str = "";

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn cat(parts: []const Str) Str {
    return std.mem.concat(gpa, u8, parts) catch "";
}

fn setMessage(s: Str, role: u32) void {
    message = gpa.dupe(u8, s) catch "";
    message_role = role;
    draw();
}

fn onLogin(status: chatgpt.Status, msg: Str) void {
    setMessage(msg, switch (status) {
        .working => warning,
        .done => success,
        .failed => danger,
    });
    if (status == .done) refresh();
    if (mode == .closed and status != .working) agent.statusLine(msg);
}

fn refresh() void {
    list_req = agent.request("providers.list").send();
}

fn isSigned(name: Str) bool {
    for (signed.items) |s| if (eq(s, name)) return true;
    return false;
}

fn reserved(name: Str) bool {
    return eq(name, "chatgpt") or eq(name, "claude");
}

fn configured(name: Str) bool {
    for (entries.items) |e| if (eq(e.name, name)) return true;
    return false;
}

fn rowAt(index: usize) Row {
    if (index == 0) return .chatgpt;
    if (index == 1) return .claude;
    var i = index - 2;
    for (PRESETS, 0..) |p, k| {
        if (configured(p.name)) continue;
        if (i == 0) return .{ .preset = k };
        i -= 1;
    }
    for (entries.items) |e| {
        if (reserved(e.name)) continue;
        if (i == 0) return .{ .provider = e };
        i -= 1;
    }
    return .add;
}

fn rowCount() usize {
    var n: usize = 3;
    for (PRESETS) |p| {
        if (!configured(p.name)) n += 1;
    }
    for (entries.items) |e| {
        if (!reserved(e.name)) n += 1;
    }
    return @min(n, max_rows);
}

fn load(ev: agent.Event) void {
    entries.clearRetainingCapacity();
    signed.clearRetainingCapacity();
    var cursor: usize = 0;
    while (ev.nextField(F.item, &cursor)) |item| {
        const tab = std.mem.indexOfScalar(u8, item, '\t') orelse continue;
        entries.append(gpa, .{ .name = gpa.dupe(u8, item[0..tab]) catch "", .raw = gpa.dupe(u8, item[tab + 1 ..]) catch "" }) catch {};
    }
    cursor = 0;
    while (ev.nextField(F.args, &cursor)) |name| signed.append(gpa, gpa.dupe(u8, name) catch "") catch {};
    default_model = gpa.dupe(u8, ev.str(F.text)) catch "";
    selected = @min(selected, rowCount() - 1);
}

fn add(parent: u64, id: u64, kind: agent.Kind, h: u32) void {
    agent.create(id, kind).width(fill).height(fixed(h)).wrap(false).done();
    agent.insert(parent, id);
}

fn frame(heading: Str, help: Str) void {
    agent.create(root, .column).width(fill).done();
    agent.create(top, .divider).fg(accent).done();
    agent.insert(root, top);
    agent.create(title, .text).text(heading).attrs(agent.Attr.bold).done();
    agent.insert(root, title);
    agent.create(hint, .text).fg(dim).wrap(false).text(help).done();
    agent.insert(root, hint);
    add(root, gap1, .spacer, 1);
}

fn finish() void {
    add(root, gap2, .spacer, 1);
    agent.create(detail, .text).width(fill).fg(muted).done();
    agent.insert(root, detail);
    agent.create(bottom, .divider).fg(accent).done();
    agent.insert(root, bottom);
    agent.mount(root, "overlay");
}

fn openList() void {
    if (mode != .closed) agent.remove(root);
    mode = .list;
    confirm = "";
    frame("Providers", "↑↓ select · enter sign in / edit / add · ctrl+d remove · esc close");
    for (0..max_rows) |i| add(root, first_row + i, .text, 0);
    finish();
    agent.create(keys, .text).width(fill).height(fixed(0)).focusable(true).shortcut("up").shortcut("down").shortcut("enter").shortcut("ctrl+d").done();
    agent.insert(root, keys);
    agent.focus(keys);
    draw();
}

fn apiOf(raw: Str) Str {
    const a = json.str(gpa, json.get(raw, "api") orelse json.get(raw, "type"));
    return if (a.len > 0) a else "openai-chat";
}

fn modelsOf(raw: Str) usize {
    var n: usize = 0;
    var it = json.Items.init(json.get(raw, "models") orelse "[]");
    while (it.next()) |_| n += 1;
    return n;
}

fn draw() void {
    switch (mode) {
        .closed => return,
        .list => drawList(),
        .form => drawForm(),
    }
}

fn drawList() void {
    const n = rowCount();
    for (0..max_rows) |i| {
        if (i >= n) {
            agent.set(first_row + i).height(fixed(0)).done();
            continue;
        }
        const sel = i == selected;
        var row = agent.set(first_row + i).height(fixed(1)).span(if (sel) "→ " else "  ", accent, 0);
        const r = rowAt(i);
        if (r == .chatgpt) {
            const on = isSigned("chatgpt");
            row = row.span("ChatGPT", if (sel) accent else agent.role(.fg), agent.Attr.bold)
                .span("  ", 0, 0)
                .span(if (on) "signed in" else "sign in with your ChatGPT Plus or Pro plan", if (on) success else muted, 0);
        } else if (r == .claude) {
            const on = isSigned("claude");
            row = row.span("Claude", if (sel) accent else agent.role(.fg), agent.Attr.bold)
                .span("  ", 0, 0)
                .span(if (on) "signed in" else "sign in with your Claude Pro or Max plan", if (on) success else muted, 0);
        } else if (r == .preset) {
            const p = PRESETS[r.preset];
            row = row.span(p.label, if (sel) accent else agent.role(.fg), agent.Attr.bold)
                .span("  ", 0, 0)
                .span(p.note, muted, 0);
        } else if (r == .add) {
            row = row.span("+ Add custom provider", if (sel) accent else agent.role(.fg), 0);
        } else {
            const e = r.provider;
            const is_default = std.mem.startsWith(u8, default_model, e.name) and default_model.len > e.name.len and default_model[e.name.len] == ':';
            var nb: [24]u8 = undefined;
            const count = modelsOf(e.raw);
            const base = json.str(gpa, json.get(e.raw, "baseUrl") orelse json.get(e.raw, "base_url"));
            row = row.span(e.name, if (sel) accent else agent.role(.fg), agent.Attr.bold)
                .span("  ", 0, 0)
                .span(apiOf(e.raw), muted, 0)
                .span(" · ", muted, 0)
                .span(base, muted, 0)
                .span(" · ", muted, 0)
                .span(if (count > 0) cat(&.{ json.itoa(&nb, count), " models" }) else "models from /models", muted, 0)
                .span(if (is_default) " · default" else "", success, 0);
        }
        row.done();
    }
    const cur = rowAt(selected);
    const info = if (message.len > 0) message else switch (cur) {
        .chatgpt => "Uses OpenAI's Sign in with ChatGPT; requests are billed to your ChatGPT plan",
        .claude => "Uses your Claude Pro or Max subscription; requests are billed to it",
        .preset => "enter opens a prefilled form; the key can stay as an ${ENV_VAR}",
        .add => "OpenAI Chat Completions, OpenAI Responses or Anthropic Messages compatible servers",
        .provider => if (default_model.len > 0) cat(&.{ "enter edits · ctrl+d removes · default model: ", default_model }) else "enter edits · ctrl+d removes · no default model yet, pick one with /model",
    };
    agent.set(detail).height(agent.Dim.fit()).wrap(true).fg(if (message.len > 0) message_role else muted).text(info).done();
}

fn setValue(i: usize, s: Str) void {
    values[i].clearRetainingCapacity();
    values[i].appendSlice(gpa, s) catch {};
}

fn prefill(e: Entry, is_new: bool) void {
    for (0..NFIELDS) |i| values[i].clearRetainingCapacity();
    api_index = 0;
    editing = if (is_new) "" else e.name;
    extra = "";
    if (e.name.len == 0) return;
    setValue(0, e.name);
    const api = apiOf(e.raw);
    for (APIS, 0..) |x, i| {
        if (eq(x, api) or (i == 0 and (eq(api, "openai") or eq(api, "chat"))) or (i == 1 and eq(api, "responses")) or (i == 2 and eq(api, "anthropic-messages"))) api_index = i;
    }
    setValue(2, json.str(gpa, json.get(e.raw, "baseUrl") orelse json.get(e.raw, "base_url")));
    setValue(3, json.str(gpa, json.get(e.raw, "apiKey") orelse json.get(e.raw, "api_key")));
    var f = json.Fields.init(json.get(e.raw, "headers") orelse "{}");
    while (f.next()) |p| {
        if (values[4].items.len > 0) values[4].appendSlice(gpa, "; ") catch {};
        values[4].appendSlice(gpa, p.key) catch {};
        values[4].appendSlice(gpa, ": ") catch {};
        values[4].appendSlice(gpa, json.str(gpa, p.value)) catch {};
    }
    var it = json.Items.init(json.get(e.raw, "models") orelse "[]");
    while (it.next()) |m| {
        const id = if (m.len > 0 and m[0] == '{') json.str(gpa, json.get(m, "id")) else json.str(gpa, m);
        if (id.len == 0) continue;
        if (values[5].items.len > 0) values[5].appendSlice(gpa, ", ") catch {};
        values[5].appendSlice(gpa, id) catch {};
    }
    var rest: std.ArrayList(u8) = .empty;
    var all = json.Fields.init(e.raw);
    while (all.next()) |p| {
        const managed = [_]Str{ "api", "type", "baseUrl", "base_url", "apiKey", "api_key", "headers", "models" };
        var skip = false;
        for (managed) |m| if (eq(p.key, m)) {
            skip = true;
        };
        if (skip) continue;
        rest.appendSlice(gpa, ", ") catch {};
        json.quote(gpa, &rest, p.key);
        rest.appendSlice(gpa, ": ") catch {};
        rest.appendSlice(gpa, p.value) catch {};
    }
    extra = rest.items;
}

fn openForm(e: Entry, is_new: bool) void {
    prefill(e, is_new);
    if (mode != .closed) agent.remove(root);
    mode = .form;
    focus_index = 0;
    message = "";
    frame(if (!is_new) "Edit provider" else if (e.name.len > 0) "Add provider" else "Add custom provider", "↑↓ move · ←→ change API · enter next · ctrl+s save · esc cancel");
    for (0..NFIELDS) |i| {
        agent.create(row_base + i, .row).width(fill).height(fixed(1)).done();
        agent.insert(root, row_base + i);
        agent.create(label_base + i, .text).width(fixed(12)).wrap(false).text(LABELS[i]).done();
        agent.insert(row_base + i, label_base + i);
        if (i == 1) {
            agent.create(field_base + i, .text).width(fill).wrap(false).focusable(true).shortcut("up").shortcut("down").shortcut("left").shortcut("right").shortcut("enter").shortcut("ctrl+s").done();
        } else {
            agent.create(field_base + i, .text_field).width(fill).text(values[i].items).shortcut("up").shortcut("down").shortcut("ctrl+s").done();
        }
        agent.insert(row_base + i, field_base + i);
    }
    finish();
    agent.focus(field_base);
    draw();
}

fn drawForm() void {
    for (0..NFIELDS) |i| {
        agent.set(label_base + i).fg(if (i == focus_index) accent else muted).attrs(if (i == focus_index) agent.Attr.bold else 0).done();
    }
    agent.set(field_base + 1).span("‹ ", dim, 0).span(APIS[api_index], if (focus_index == 1) accent else agent.role(.fg), agent.Attr.bold).span(" ›  ", dim, 0).span(API_NOTES[api_index], muted, 0).done();
    const info = if (message.len > 0) message else HINTS[focus_index];
    agent.set(detail).height(agent.Dim.fit()).wrap(true).fg(if (message.len > 0) message_role else muted).text(info).done();
}

fn moveFocus(delta: i32) void {
    const n: i32 = NFIELDS;
    focus_index = @intCast(@mod(@as(i32, @intCast(focus_index)) + delta, n));
    message = "";
    agent.focus(field_base + focus_index);
    draw();
}

fn validName(s: Str) bool {
    if (s.len == 0 or s.len > 48) return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
    return true;
}

fn trim(s: Str) Str {
    return std.mem.trim(u8, s, " \t");
}

fn save() void {
    if (action_req != 0) return;
    const name = trim(values[0].items);
    const base = std.mem.trimRight(u8, trim(values[2].items), "/");
    if (!validName(name)) return setMessage("Name must use letters, digits, - . or _", danger);
    if (reserved(name)) return setMessage(cat(&.{ name, " is reserved for its subscription sign-in" }), danger);
    if (!std.mem.startsWith(u8, base, "http://") and !std.mem.startsWith(u8, base, "https://")) return setMessage("Base URL must start with http:// or https://", danger);
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(gpa, "{\"api\": ") catch {};
    json.quote(gpa, &out, APIS[api_index]);
    out.appendSlice(gpa, ", \"baseUrl\": ") catch {};
    json.quote(gpa, &out, base);
    const key = trim(values[3].items);
    if (key.len > 0) {
        out.appendSlice(gpa, ", \"apiKey\": ") catch {};
        json.quote(gpa, &out, key);
    }
    const headers = trim(values[4].items);
    if (headers.len > 0) {
        out.appendSlice(gpa, ", \"headers\": {") catch {};
        var it = std.mem.splitScalar(u8, headers, ';');
        var n: usize = 0;
        while (it.next()) |part| {
            const colon = std.mem.indexOfScalar(u8, part, ':') orelse {
                if (trim(part).len > 0) return setMessage("Headers must look like Name: value; Other: value", danger);
                continue;
            };
            const hk = trim(part[0..colon]);
            if (hk.len == 0) continue;
            if (n > 0) out.appendSlice(gpa, ", ") catch {};
            n += 1;
            json.quote(gpa, &out, hk);
            out.appendSlice(gpa, ": ") catch {};
            json.quote(gpa, &out, trim(part[colon + 1 ..]));
        }
        out.append(gpa, '}') catch {};
    }
    const models = trim(values[5].items);
    if (models.len > 0) {
        out.appendSlice(gpa, ", \"models\": [") catch {};
        var it = std.mem.splitScalar(u8, models, ',');
        var n: usize = 0;
        while (it.next()) |m| {
            const id = trim(m);
            if (id.len == 0) continue;
            if (n > 0) out.appendSlice(gpa, ", ") catch {};
            n += 1;
            json.quote(gpa, &out, id);
        }
        out.append(gpa, ']') catch {};
    }
    out.appendSlice(gpa, extra) catch {};
    out.append(gpa, '}') catch {};
    const saved_name = gpa.dupe(u8, name) catch "";
    pending_name = saved_name;
    if (editing.len > 0 and !eq(editing, name)) {
        after_remove = out.items;
        action_req = agent.request("providers.remove").str(F.title, editing).send();
        return;
    }
    action_req = agent.request("providers.set").str(F.title, name).str(F.data, out.items).send();
    setMessage("Saving…", warning);
}

var pending_name: Str = "";
var default_step: ?Str = null;

fn firstModel() Str {
    var it = std.mem.splitScalar(u8, values[5].items, ',');
    while (it.next()) |m| {
        const id = trim(m);
        if (id.len > 0) return gpa.dupe(u8, id) catch "";
    }
    return "";
}

fn removeSelected() void {
    if (action_req != 0 or chatgpt.busy() or claude.busy()) return;
    const r = rowAt(selected);
    if (r == .add or r == .preset) return;
    const sub = r == .chatgpt or r == .claude;
    const target: Str = if (r == .chatgpt) "chatgpt" else if (r == .claude) "claude" else r.provider.name;
    if (sub and !isSigned(target)) return setMessage(cat(&.{ "Not signed in to ", if (r == .claude) "Claude" else "ChatGPT" }), muted);
    if (!eq(confirm, target)) {
        confirm = target;
        return setMessage(cat(&.{ "Press ctrl+d again to ", if (sub) cat(&.{ "sign out of ", if (r == .claude) "Claude" else "ChatGPT" }) else cat(&.{ "remove ", target }) }), warning);
    }
    confirm = "";
    if (r == .chatgpt) {
        action_req = chatgpt.signOut();
    } else if (r == .claude) {
        action_req = claude.signOut();
    } else {
        if (isSigned(target)) _ = agent.request("auth.remove").str(F.title, target).send();
        action_req = agent.request("providers.remove").str(F.title, target).send();
    }
}

fn activate() void {
    confirm = "";
    switch (rowAt(selected)) {
        .chatgpt => chatgpt.start(),
        .claude => claude.start(),
        .preset => |k| openForm(.{ .name = PRESETS[k].name, .raw = PRESETS[k].raw }, true),
        .add => openForm(.{ .name = "", .raw = "" }, true),
        .provider => |e| openForm(e, false),
    }
}

fn onKey(ev: agent.Event) bool {
    const key = ev.uint(F.key);
    const code = ev.uint(F.code);
    const ch = ev.uint(F.ch);
    if (mode == .list and key == keys) {
        if (!(code == K.char and ch == 'd')) confirm = "";
        const n = rowCount();
        switch (code) {
            K.up => selected = if (selected == 0) n - 1 else selected - 1,
            K.down => selected = if (selected + 1 >= n) 0 else selected + 1,
            K.enter => activate(),
            K.char => if (ch == 'd') removeSelected(),
            else => {},
        }
        if (!(code == K.char and ch == 'd') and !chatgpt.busy() and !claude.busy()) message = "";
        draw();
        return true;
    }
    if (mode == .form and key >= field_base and key < field_base + NFIELDS) {
        switch (code) {
            K.up => moveFocus(-1),
            K.down => moveFocus(1),
            K.left, K.right => if (key == field_base + 1) {
                api_index = (api_index + (if (code == K.left) APIS.len - 1 else 1)) % APIS.len;
                draw();
            },
            K.enter => moveFocus(1),
            K.char => if (ch == 's') save(),
            else => {},
        }
        return true;
    }
    return false;
}

fn onWidget(ev: agent.Event) bool {
    const key = ev.uint(F.key);
    const action = ev.str(F.event);
    if (key == root and eq(action, "close")) {
        mode = .closed;
        return true;
    }
    if (mode != .form or key < field_base or key >= field_base + NFIELDS) return false;
    const i: usize = @intCast(key - field_base);
    if (eq(action, "change")) {
        setValue(i, ev.str(F.text));
    } else if (eq(action, "submit")) {
        if (i == NFIELDS - 1) save() else moveFocus(1);
    }
    return true;
}

fn onResult(ev: agent.Event) bool {
    const id = ev.uint(F.id);
    if (id == 0) return false;
    if (id == list_req) {
        list_req = 0;
        load(ev);
        if (want_open) {
            want_open = false;
            openList();
        }
        draw();
        return true;
    }
    if (id != action_req) return false;
    action_req = 0;
    if (ev.uint(F.status) != 0) {
        after_remove = null;
        setMessage(ev.str(F.text), danger);
        return true;
    }
    if (after_remove) |body| {
        after_remove = null;
        action_req = agent.request("providers.set").str(F.title, pending_name).str(F.data, body).send();
        return true;
    }
    if (default_step) |model| {
        default_step = null;
        _ = agent.request("model.set").str(F.model, model).uint(F.value, 1).send();
        refresh();
        return true;
    }
    if (mode == .form) {
        const first_model = firstModel();
        const msg = if (default_model.len == 0 and first_model.len > 0)
            cat(&.{ "Saved ", pending_name, " · default model is now ", pending_name, ":", first_model })
        else
            cat(&.{ "Saved ", pending_name, " · its models are in /model as ", pending_name, ":…" });
        agent.statusLine(msg);
        selected = 0;
        message = msg;
        message_role = success;
        openList();
        if (default_model.len == 0 and first_model.len > 0) {
            const model = cat(&.{ pending_name, ":", first_model });
            default_step = model;
            action_req = agent.request("providers.default").str(F.model, model).send();
            return true;
        }
        if (default_model.len == 0) {
            agent.remove(root);
            mode = .closed;
            agent.composerSet("/model", true);
        }
    } else {
        setMessage("Removed", success);
    }
    refresh();
    return true;
}

pub fn onEvent(ev: agent.Event) void {
    switch (ev.kind) {
        .init => {
            home = gpa.dupe(u8, ev.str(F.home)) catch "";
            chatgpt.init(home);
            chatgpt.report = onLogin;
            claude.init(home);
            claude.report = onLogin;
            agent.command("/login", "sign in with ChatGPT or add a custom model provider");
            agent.command("/logout", "sign out or remove a model provider");
        },
        .command => if (ev.is("/login") or ev.is("/logout")) {
            want_open = true;
            message = "";
            refresh();
        },
        .result => {
            if (chatgpt.onResult(ev)) return;
            if (claude.onResult(ev)) return;
            _ = onResult(ev);
        },
        .key => _ = onKey(ev),
        .widget => _ = onWidget(ev),
        else => {},
    }
}

comptime {
    _ = agent;
}
