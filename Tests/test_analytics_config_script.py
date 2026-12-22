"""Portable checks of the build input written by scripts/dev/analytics-config.sh."""
import json
import os
import pathlib
import shutil
import stat
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
ANALYTICS = {'POSTHOG_KEY': 'phc_testfixture', 'POSTHOG_HOST': 'https://eu.i.posthog.com'}
LOGS = {
    'GRAFANA_LOKI_URL': 'https://logs.synthetic.invalid/loki/api/v1/push',
    'GRAFANA_LOKI_USER': '123456',
    'GRAFANA_LOKI_TOKEN': 'glc_secret///fixture=',
}
FAKE_INFISICAL = '''#!/usr/bin/env python3
import json, os, sys
stored = json.loads(os.environ['FAKE_SECRETS'])
names = [name for name in sys.argv[3:] if not name.startswith('--')]
if any(name not in stored for name in names):
    sys.exit(1)
print(json.dumps([{'secretKey': name, 'secretValue': stored[name]} for name in names]))
'''


class AnalyticsConfigScriptTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        base = pathlib.Path(temporary.name)
        primary, self.root = base / 'primary', base / 'task'
        git = ['git', '-c', 'user.name=Test', '-c', 'user.email=test@synthetic.invalid', '-C', str(primary)]
        subprocess.run(['git', 'init', '-q', str(primary)], check=True)
        subprocess.run([*git, 'commit', '-q', '--allow-empty', '-m', 'base'], check=True)
        subprocess.run([*git, 'worktree', 'add', '-q', '-b', 'task', str(self.root)], check=True)
        (self.root / 'scripts/dev').mkdir(parents=True)
        for name in ('analytics-config.sh', 'assert-worktree.sh'):
            shutil.copy(ROOT / 'scripts/dev' / name, self.root / 'scripts/dev' / name)
        self.bin = base / 'bin'
        self.bin.mkdir()
        (self.bin / 'infisical').write_text(FAKE_INFISICAL)
        (self.bin / 'infisical').chmod(0o755)
        self.output = self.root / '.build/private/pichi-posthog.xcconfig'

    def prepare(self, mode, values):
        environment = {key: value for key, value in os.environ.items()
                       if not key.startswith(('PICHI_', 'POSTHOG_', 'GRAFANA_', 'GIT_'))}
        if mode == 'env':
            environment.update(values)
        else:
            environment.update({
                'FAKE_SECRETS': json.dumps(values),
                'PICHI_INFISICAL_DOMAIN': 'https://infisical.synthetic.invalid',
                'PICHI_INFISICAL_PROJECT_ID': '00000000-0000-0000-0000-000000000000',
            })
        environment['PATH'] = f"{self.bin}{os.pathsep}{environment['PATH']}"
        return subprocess.run(['bash', 'scripts/dev/analytics-config.sh', mode], cwd=self.root, env=environment,
                              capture_output=True, text=True, check=False)

    def settings(self):
        lines = [line for line in self.output.read_text().splitlines() if not line.startswith('//')]
        for line in lines:
            self.assertNotIn('//', line, 'xcconfig would cut the value at a comment')
        return {key: value.replace('$()', '') for key, value in (line.split(' = ', 1) for line in lines)}

    def testLogDestinationIsWrittenPrivatelyAndNeverPrinted(self):
        for mode in ('env', 'infisical'):
            with self.subTest(mode=mode):
                result = self.prepare(mode, ANALYTICS | LOGS)
                self.assertEqual(result.returncode, 0, result.stderr)
                settings = self.settings()
                self.assertEqual(settings['PICHI_POSTHOG_PROJECT_TOKEN'], ANALYTICS['POSTHOG_KEY'])
                self.assertEqual(settings['PICHI_GRAFANA_LOKI_URL'], 'https://logs.synthetic.invalid')
                self.assertEqual(settings['PICHI_GRAFANA_LOKI_USER'], '123456')
                self.assertEqual(settings['PICHI_GRAFANA_LOKI_TOKEN'], LOGS['GRAFANA_LOKI_TOKEN'])
                self.assertEqual(stat.S_IMODE(self.output.stat().st_mode), 0o600)
                self.assertNotIn('glc_', result.stdout + result.stderr)
                self.assertEqual(json.loads(result.stdout)['meetingLogsHost'], 'https://logs.synthetic.invalid')

    def testAnalyticsWithoutLogKeysStaysAvailable(self):
        for mode in ('env', 'infisical'):
            with self.subTest(mode=mode):
                result = self.prepare(mode, ANALYTICS)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertFalse([key for key in self.settings() if 'GRAFANA' in key])
                self.assertIsNone(json.loads(result.stdout)['meetingLogsHost'])

    def testIncompleteOrAdministrativeLogKeysRemoveThePreviousConfiguration(self):
        for change in ({'GRAFANA_LOKI_USER': ''}, {'GRAFANA_LOKI_TOKEN': 'glsa_admin'},
                       {'GRAFANA_LOKI_URL': 'http://logs.synthetic.invalid'}):
            with self.subTest(change=change):
                self.assertEqual(self.prepare('env', ANALYTICS | LOGS).returncode, 0)
                result = self.prepare('env', ANALYTICS | LOGS | change)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.output.exists())
                self.assertNotIn('glsa_admin', result.stdout + result.stderr)


if __name__ == '__main__':
    unittest.main()
