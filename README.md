# AGL Plugins

Every first-party AGL plugin in one bundle:

| Plugin | What it does | Source |
|---|---|---|
| Session manager (`agl.session-manager`) | `/new`, `/resume`, `/session`, `/model`, `/fork`, `/tree` | AGL repository (built in) |
| Plugin manager (`agl.plugin-manager`) | The `/plugins` screen | AGL repository (built in) |
| Providers (`agl.providers`) | `/login`: Sign in with ChatGPT or Claude (Pro/Max subscription), and custom OpenAI Chat Completions, OpenAI Responses or Anthropic Messages compatible providers with custom headers | [plugins/providers](plugins/providers) |
| MCP (`agl.mcp`) | MCP servers over stdio or HTTP, `/mcp`, OAuth sign-in | [plugins/mcp](plugins/mcp) |
| Bash Codemode (`agl.codemode`) | Lets the model compose agent tools in Bash and filter results; full shell access | [plugins/codemode](plugins/codemode) |
| Background terminals (`agl.term`) | `/term` picker and `term` tool for interactive programs | [plugins/term](plugins/term) |

## Background terminals

Install `tmux` (`brew install tmux` or `apt install tmux`). Run `/term web` to create or reopen `agl-web`, or `/term` to pick a running terminal. Tab completes names. macOS uses Ghostty with Terminal.app as a fallback; elsewhere the plugin prints an attach command.

This is a port of Pi's `pi-term`. The model can `start`, `read`, `send`, `list`, `open` and `kill` terminals, which are named `agl-<name>`. `start` never reruns a command in an existing terminal. `send` accepts `submit: false` for individual keys. Terminals belong to the chat that started them: quitting the chat window or switching it to another session kills them, while `/reload` and `agent restart` keep them. A chat window that starts up removes terminals whose owning window has died. Terminals without an owner tag are never removed automatically.

## Install

```sh
agent install github:jainambhavasar/agl-plugins
```

`/plugins` shows everything in one **AGL Plugins** folder. Enable, disable or remove the whole bundle or any plugin in it. `agent update` installs the latest release and keeps individually removed plugins removed; `agent install` again restores them.

The session manager and plugin manager are built into AGL, so `agent` works offline without this bundle. The bundle's copy of a built-in plugin is used only when its version is newer than the built-in one; otherwise AGL keeps its built-in copy. Removing the bundle never removes the built-in plugins.

## Build

With an AGL checkout at `../agl` (or `make AGL=/path/to/agl`), `make` builds AGL, builds every plugin under `plugins/`, and packs `agl-plugins.bundle` from [bundle](bundle) together with AGL's built-in plugins. Publish it as a release asset; AGL downloads `REPO.bundle` from the latest release:

```sh
gh release create v0.2.0 agl-plugins.bundle
```
