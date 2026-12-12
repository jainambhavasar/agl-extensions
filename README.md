# AGL Plugins

Every first-party AGL plugin in one bundle:

| Plugin | What it does | Source |
|---|---|---|
| Session manager (`agl.session-manager`) | `/new`, `/resume`, `/session`, `/model`, `/fork`, `/tree` | AGL repository (built in) |
| Plugin manager (`agl.plugin-manager`) | The `/plugins` screen | AGL repository (built in) |
| Providers (`agl.providers`) | `/login`: Sign in with ChatGPT, and custom OpenAI Chat Completions, OpenAI Responses or Anthropic Messages compatible providers with custom headers | [plugins/providers](plugins/providers) |
| MCP (`agl.mcp`) | MCP servers over stdio or HTTP, `/mcp`, OAuth sign-in | [plugins/mcp](plugins/mcp) |
| Bash Codemode (`agl.codemode`) | Lets the model compose agent tools in Bash and filter results; full shell access | [plugins/codemode](plugins/codemode) |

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
