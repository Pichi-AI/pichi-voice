#!/usr/bin/env python3
"""Writes PichiAgentPlugins/, the plugin every agent installs, from the one source in source/.

    python3 -S Integrations/AgentPlugins/build.py           write PichiAgentPlugins/
    python3 -S Integrations/AgentPlugins/build.py --check   fail when PichiAgentPlugins/ is out of date

The app ships PichiAgentPlugins/ as a resource and changes only the helper's path when it installs it.
"""

import json
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
# The folder keeps this name inside the app.
FOLDER = "PichiAgentPlugins"
PLUGIN = "marketplace/plugins/pichi-voice"


def encoded(value):
    return (json.dumps(value, ensure_ascii=False, indent=2) + "\n").encode()


def package(source_dir):
    source = json.loads((source_dir / "plugin.json").read_text())
    skill = (source_dir / "SKILL.md").read_bytes()
    readme = (source_dir / "README.md").read_bytes()
    icon = (source_dir / "icon.png").read_bytes()
    server = source["server"]
    launch = {"command": server["command"], "args": server["arguments"]}
    shared = {key: source[key] for key in ("name", "version", "description", "author", "homepage", "license", "keywords")}
    return {
        # Claude Code, in the terminal and in the Claude app.
        "marketplace/.claude-plugin/marketplace.json": encoded({
            "name": source["name"],
            "description": source["description"],
            "owner": source["author"],
            "plugins": [{"name": source["name"], "source": "./plugins/pichi-voice", "description": source["description"]}],
        }),
        f"{PLUGIN}/.claude-plugin/plugin.json": encoded({**shared, "displayName": source["displayName"]}),
        # Codex, in the terminal and in the ChatGPT app. Codex 0.145 to 0.180 ignore the MCP server of the newer
        # root plugin.json format, so the plugin keeps the one they read.
        "marketplace/.agents/plugins/marketplace.json": encoded({
            "name": source["name"],
            "interface": {"displayName": source["displayName"]},
            "plugins": [{
                "name": source["name"],
                "source": {"source": "local", "path": "./plugins/pichi-voice"},
                "policy": {"installation": "AVAILABLE", "authentication": "ON_INSTALL"},
                "category": source["category"],
            }],
        }),
        f"{PLUGIN}/.codex-plugin/plugin.json": encoded({
            **shared,
            "skills": "./skills/",
            "mcpServers": "./.mcp.json",
            "interface": {
                "displayName": source["displayName"],
                "shortDescription": source["description"],
                "longDescription": source["longDescription"],
                "developerName": source["author"]["name"],
                "category": source["category"],
                "capabilities": ["Read", "Write"],
                "websiteURL": source["homepage"],
                "defaultPrompt": source["defaultPrompt"],
                "composerIcon": "./assets/icon.png",
                "logo": "./assets/icon.png",
            },
        }),
        # Shared by both.
        f"{PLUGIN}/.mcp.json": encoded({"mcpServers": {server["name"]: launch}}),
        f"{PLUGIN}/skills/recordings/SKILL.md": skill,
        f"{PLUGIN}/README.md": readme,
        f"{PLUGIN}/assets/icon.png": icon,
        # Chats in the Claude app: a desktop extension. Its format carries the server, not the skill.
        "claude-app/manifest.json": encoded({
            "manifest_version": "0.3",
            "name": source["name"],
            "display_name": source["displayName"],
            "version": source["version"],
            "description": source["description"],
            "long_description": source["longDescription"],
            "author": source["author"],
            "homepage": source["homepage"],
            "license": source["license"],
            "keywords": source["keywords"],
            "icon": "icon.png",
            "server": {"type": "binary", "entry_point": "README.md", "mcp_config": launch},
            "compatibility": {"platforms": ["darwin"]},
        }),
        "claude-app/README.md": readme,
        "claude-app/icon.png": icon,
    }


def differences(expected, folder):
    present = {str(path.relative_to(folder)) for path in folder.rglob("*") if path.is_file()} if folder.is_dir() else set()
    changed = [name for name, data in expected.items() if name in present and (folder / name).read_bytes() != data]
    return sorted(changed), sorted(set(expected) - present), sorted(present - set(expected))


def main(arguments, here=HERE):
    expected = package(here / "source")
    folder = here / FOLDER
    changed, missing, extra = differences(expected, folder)
    if arguments == ["--check"]:
        for label, names in (("changed", changed), ("missing", missing), ("unexpected", extra)):
            for name in names:
                print(f"{label}: {FOLDER}/{name}", file=sys.stderr)
        if changed or missing or extra:
            print("Run python3 -S Integrations/AgentPlugins/build.py", file=sys.stderr)
            return 1
        return 0
    if arguments:
        print(__doc__, file=sys.stderr)
        return 2
    for name in extra:
        (folder / name).unlink()
    for name in changed + missing:
        target = folder / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(expected[name])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
