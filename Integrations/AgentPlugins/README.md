# Plugins for AI agents

One plugin connects an agent to the recordings of Pichi Voice. It holds the skill `recordings` (how to search, read and cite) and starts the server `pichivoice mcp` from inside the app. The server reads recordings and, with `get_live_meeting`, the words of a call that is recording now. Its one tool that changes anything, `transcribe_file`, asks the app to transcribe an audio or video file and keep it in the file history. What an agent may read is decided in the app, Settings > AI Agents; the plugin has no permissions of its own.

| Path | What it is |
| --- | --- |
| `source/` | The only place to edit: the skill, the descriptions, the icon, the server's command. |
| `build.py` | Writes `PichiAgentPlugins/` from `source/`. `--check` fails when it is out of date. |
| `PichiAgentPlugins/` | Generated. The app ships this folder as a resource. |
| `Sources/Fluid/Services/AgentPlugins/` | Connects, updates and disconnects agents through their own commands. |
| `Sources/Fluid/UI/AgentPluginList.swift` | The list on the settings page. |

After a change in `source/`, raise `version` in `source/plugin.json`, then:

```bash
python3 -S Integrations/AgentPlugins/build.py
python3 -B -S Tests/test_agent_plugins.py
claude plugin validate --strict Integrations/AgentPlugins/PichiAgentPlugins/marketplace
claude plugin validate --profile directory --strict Integrations/AgentPlugins/PichiAgentPlugins/marketplace/plugins/pichi-voice
npx @anthropic-ai/mcpb validate Integrations/AgentPlugins/PichiAgentPlugins/claude-app/manifest.json
```

Codex has no validator command; installing the plugin with an empty `CODEX_HOME` is the check.

## How it gets into an agent

The app writes the plugin to `Application Support/<app>/AgentPlugins/marketplace`, with the path of its own helper filled in, and asks the agent to install it from there. No network, and always the version of the app. The app never edits an agent's settings.

| Agent (checked December 2026) | What it takes | Connect from the app | Update | Remove |
| --- | --- | --- | --- | --- |
| Claude Code in the terminal and on the Code tab of the Claude app, 2.1.354 | [Plugin](https://code.claude.com/docs/en/plugins/loading): skill and server | One press | The app rewrites the folder, which Claude Code reads in place; a new session sees it | One press |
| Codex in the terminal and in the ChatGPT app, 0.145.0 and 0.180.0-alpha.5 | [Plugin](https://developers.openai.com/codex/plugins/build): skill and server | One press | Repeated `codex plugin add` | One press |
| Chats in the Claude app | [Desktop extension](https://claude.com/docs/connectors/building/mcpb) `.mcpb`: server only, no skill | A press here, then a confirmation in Claude | The same as connecting | By hand in Claude, Settings > Extensions |
| Cowork in the Claude app | [Plugins](https://claude.com/docs/plugins/overview) uploaded as a ZIP or from a Git marketplace | Not possible; plugins of Claude Code do not reach it | By hand | By hand |
| ChatGPT on the web and on a phone | Remote servers only | Not possible: a server on this Mac is out of its reach | | |
| Cursor | Plugin folder or a `cursor://` link that asks for confirmation | Possible, not offered: it could not be checked without the owner's settings | | |
| VS Code | `vscode:mcp/install` link that asks for confirmation | Possible, not offered: not on the test Mac | | |

On the page Claude Code and the chats of the Claude app are one row, Claude, with one switch (`AgentPluginAgent`). When only one of the two is connected, the row says which one is missing and offers to connect it.

What the code relies on:

- An app started from the Dock does not see `CODEX_HOME` or `CLAUDE_CONFIG_DIR` set in a shell profile. It then connects the usual `~/.codex` and `~/.claude`; an agent with another settings folder is connected by hand with its own commands.
- Codex ignores the server of the newer root `plugin.json` format, so the plugin has `.codex-plugin/plugin.json` and `.mcp.json`. Codex does not expand variables there, so the command is an absolute path.
- The server is called `pichi-records` inside the plugin. In Codex a person's own server of the same name silently wins over a plugin's, and `pichi-voice` is a likely name for one.
- `source/plugin.json` names the usual place of the app, so the folder is valid as it is, before the app fills in the real path.

## Publishing (not done; the owner decides)

Installing from the app does not need any of this. A catalog helps people who look for the plugin inside an agent.

1. **A Git marketplace.** Put the contents of `PichiAgentPlugins/marketplace` at the root of a public repository. Then `/plugin marketplace add <owner>/<repo>` works in Claude Code and `codex plugin marketplace add <owner>/<repo>` in Codex. The app must be in `/Applications`. Use another marketplace name than `pichi-voice`: the app keeps that one for its own folder and reports any other as foreign.
2. **Anthropic's directory.** Needs the public repository, a paid plan, the `--profile directory` check above and an install line in the plugin's README, then a [submission](https://claude.com/docs/plugins/submit) with a security scan and a review.
3. **OpenAI's directory.** Needs a verified identity and a ZIP in the [portal](https://developers.openai.com/plugins/deploy/submission). Plugins with a local server are accepted only from selected partners, so ask OpenAI first.
