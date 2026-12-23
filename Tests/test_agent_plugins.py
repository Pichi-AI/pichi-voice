#!/usr/bin/env python3
"""The plugin for AI agents: one source, valid manifests, and nothing private or stale in the shipped copy."""

import contextlib
import importlib.util
import io
import json
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
HERE = ROOT / "Integrations/AgentPlugins"
SPEC = importlib.util.spec_from_file_location("agent_plugins_build", HERE / "build.py")
BUILD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BUILD)
SHIPPED = HERE / BUILD.FOLDER
PLUGIN = SHIPPED / BUILD.PLUGIN


def read(path):
    return json.loads(path.read_text())


class AgentPluginsTests(unittest.TestCase):
    def run_build(self, arguments, here):
        with contextlib.redirect_stderr(io.StringIO()) as errors:
            return BUILD.main(arguments, here=here), errors.getvalue()

    def test_shipped_copy_is_built_from_the_source(self):
        self.assertEqual(self.run_build(["--check"], HERE), (0, ""))

    def test_no_file_of_the_plugin_is_lost_to_gitignore(self):
        ignored = subprocess.run(["git", "ls-files", "--others", "--ignored", "--exclude-standard", "--", "source", BUILD.FOLDER],
                                 cwd=HERE, capture_output=True, text=True, check=True).stdout.split("\n")
        self.assertEqual([name for name in ignored if name and not name.endswith(".DS_Store")], [])

    def test_check_names_a_changed_a_missing_and_an_extra_file_and_build_repairs_them(self):
        with tempfile.TemporaryDirectory() as temporary:
            here = pathlib.Path(temporary)
            shutil.copytree(HERE / "source", here / "source")
            self.assertEqual(self.run_build([], here)[0], 0)
            skill = here / BUILD.FOLDER / BUILD.PLUGIN / "skills/recordings/SKILL.md"
            skill.write_text("edited by hand")
            (here / BUILD.FOLDER / BUILD.PLUGIN / ".mcp.json").unlink()
            (here / BUILD.FOLDER / "old.json").write_text("{}")
            code, errors = self.run_build(["--check"], here)
            self.assertEqual(code, 1)
            for expected in ("changed: ", "missing: ", "unexpected: ", "SKILL.md", ".mcp.json", "old.json"):
                self.assertIn(expected, errors)
            self.assertEqual(self.run_build([], here)[0], 0)
            self.assertEqual(self.run_build(["--check"], here), (0, ""))

    def test_every_agent_gets_the_same_plugin(self):
        manifests = [read(PLUGIN / ".claude-plugin/plugin.json"), read(PLUGIN / ".codex-plugin/plugin.json"),
                     read(SHIPPED / "claude-app/manifest.json")]
        self.assertEqual({(m["name"], m["version"], m["description"]) for m in manifests},
                         {("pichi-voice", manifests[0]["version"], manifests[0]["description"])})
        self.assertRegex(manifests[0]["version"], r"^\d+\.\d+\.\d+$")
        for marketplace in (".claude-plugin/marketplace.json", ".agents/plugins/marketplace.json"):
            listed = read(SHIPPED / "marketplace" / marketplace)
            self.assertEqual((listed["name"], [p["name"] for p in listed["plugins"]]), ("pichi-voice", ["pichi-voice"]))

    def test_the_server_is_the_helper_in_the_app_under_a_name_of_its_own(self):
        servers = read(PLUGIN / ".mcp.json")["mcpServers"]
        # A person's own server called "pichi-voice" silently wins over a plugin's in Codex.
        self.assertEqual(list(servers), ["pichi-records"])
        launch = {"command": "/Applications/Pichi Voice.app/Contents/Helpers/pichivoice", "args": ["mcp"]}
        self.assertEqual(servers["pichi-records"], launch)
        self.assertEqual(read(SHIPPED / "claude-app/manifest.json")["server"]["mcp_config"], launch)

    def test_the_skill_has_the_form_agents_require(self):
        text = (PLUGIN / "skills/recordings/SKILL.md").read_text()
        front = re.match(r"---\nname: (\S+)\ndescription: (.+)\n---\n", text)
        self.assertIsNotNone(front)
        self.assertEqual(front[1], "recordings")
        self.assertLessEqual(len(front[2]), 1024)
        self.assertLess(len(text.splitlines()), 500)

    def test_no_shipped_text_holds_a_person_s_folder_or_a_typographic_dash(self):
        for path in SHIPPED.rglob("*"):
            if path.is_file() and path.suffix != ".png":
                self.assertNotRegex(path.read_text(), "/Users/|[\u2013\u2014]", str(path))


if __name__ == "__main__":
    unittest.main()
