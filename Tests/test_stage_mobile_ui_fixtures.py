"""Check the mobile UI fixture staging tool against fake simulator containers."""
from contextlib import redirect_stderr, redirect_stdout
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
import wave

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'scripts' / 'dev' / 'stage-mobile-ui-fixtures.py'
UI_TESTS = ROOT / 'Tests' / 'MobileUITests'
FIXTURES = UI_TESTS / 'Fixtures'

_spec = importlib.util.spec_from_file_location('stage_mobile_ui_fixtures', SCRIPT)
stage = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(stage)


class StageMobileUIFixturesTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.base = Path(os.path.realpath(temporary.name))
        self.container = self.base / 'CoreSimulator' / 'Devices' / 'D' / 'data' / 'Containers' / 'Data' / 'Application' / 'A'
        (self.container / 'Library').mkdir(parents=True)
        self.support = self.container / 'Library' / 'Application Support'
        self.meetings = self.support / 'ai.pichi.voice' / 'Meetings'

    def stage(self, *arguments, container=None):
        output = io.StringIO()
        with redirect_stdout(output):
            code = stage.main(['--repo', str(ROOT), '--container', str(container or self.container), *arguments])
        return code, output.getvalue()

    def session_file(self, fixture):
        identifier = json.loads((FIXTURES / fixture).read_text())['id']
        return self.meetings / identifier / 'session.json'

    def test_every_set_builds_from_the_checked_in_fixtures(self):
        for name in stage.SETS:
            with self.subTest(set=name):
                plan = stage.build_plan(str(ROOT), stage.expand([name]))
                self.assertTrue(plan.files or plan.debug_files)
                for identifier in plan.session_ids:
                    session = [data for _, path, data in plan.files if path == 'Meetings/%s/session.json' % identifier]
                    self.assertEqual(json.loads(session[0])['id'], identifier)

    def test_sessions_and_runner_variables_match_the_ui_tests(self):
        sources = '\n'.join(path.read_text() for path in UI_TESTS.glob('*.swift'))
        for name, (_, _, variables, _) in stage.SETS.items():
            with self.subTest(set=name):
                for variable in variables:
                    self.assertIn('"%s"' % variable.split('=')[0], sources)
                plan = stage.build_plan(str(ROOT), [name])
                for identifier in plan.session_ids:
                    named = identifier in sources or any(identifier in variable for variable in variables)
                    derived = identifier.startswith('F0000000-0000-4000-8000-')
                    self.assertTrue(named or derived, identifier)

    def test_staging_writes_sessions_once_and_lists_the_runner_variables(self):
        code, output = self.stage('--set', 'deletion')
        self.assertEqual(code, 0)
        navigation = self.session_file('NavigationMeeting.json')
        self.assertEqual(navigation.read_bytes(), (FIXTURES / 'NavigationMeeting.json').read_bytes())
        for number in range(1, 5):
            derived = json.loads((self.meetings / stage.sid(number) / 'session.json').read_text())
            self.assertEqual(derived['id'], stage.sid(number))
            self.assertEqual(derived['title'], 'Swipe deletion fixture %d' % number)
        self.assertIn('TEST_RUNNER_PICHI_NAVIGATION_FIXTURE_STAGED=1', output)
        self.assertIn('TEST_RUNNER_PICHI_RECORDING_DELETION_FIXTURE_STAGED=1', output)
        code, output = self.stage('--set', 'deletion')
        self.assertEqual(code, 0)
        self.assertNotIn('staged ', output)
        self.assertEqual(output.count('unchanged '), 5)

    def test_a_different_existing_file_stops_the_run_before_anything_is_written(self):
        navigation = self.session_file('NavigationMeeting.json')
        navigation.parent.mkdir(parents=True)
        navigation.write_bytes(b'{}')
        with self.assertRaises(SystemExit):
            self.stage('--set', 'location', '--set', 'navigation')
        self.assertEqual(navigation.read_bytes(), b'{}')
        self.assertFalse(self.session_file('LocationMeeting.json').exists())

    def test_symlinks_and_containers_outside_simulators_are_refused(self):
        elsewhere = self.base / 'elsewhere'
        elsewhere.mkdir()
        self.meetings.parent.mkdir(parents=True)
        self.meetings.symlink_to(elsewhere)
        with self.assertRaises(SystemExit):
            self.stage('--set', 'location')
        self.assertEqual(list(elsewhere.iterdir()), [])

        self.meetings.unlink()
        self.meetings.parent.rmdir()
        self.meetings.parent.symlink_to(elsewhere)
        with self.assertRaises(SystemExit):
            self.stage('--set', 'location')
        self.assertEqual(list(elsewhere.iterdir()), [])

        outside = self.base / 'Library-owner' / 'Containers' / 'A'
        (outside / 'Library').mkdir(parents=True)
        with self.assertRaises(SystemExit):
            self.stage('--set', 'location', container=outside)
        self.assertFalse((outside / 'Library' / 'Application Support').exists())

    def test_recording_audio_matches_its_persisted_chunk(self):
        for name, fixture in (('retained-recovery', 'RetainedRecoveryMeeting.json'), ('playback', 'SavedPlaybackMeeting.json')):
            with self.subTest(set=name):
                self.stage('--set', name)
                session = json.loads(self.session_file(fixture).read_text())
                chunk = session['audioTracks'][0]['chunks'][0]
                audio = (self.session_file(fixture).parent / chunk['relativeFilePath']).read_bytes()
                self.assertEqual(len(audio), chunk['byteCount'])
                self.assertEqual(hashlib.sha256(audio).hexdigest(), chunk['sha256'])

    def test_debug_audio_needs_explicit_permission_for_its_folder(self):
        with self.assertRaises(SystemExit):
            self.stage('--set', 'debug-audio')
        debug = self.support / 'DebugAudioInput' / 'meeting.wav'
        self.assertFalse(debug.exists())
        self.stage('--set', 'debug-audio', '--allow-debug-audio-root')
        with wave.open(str(debug), 'rb') as audio:
            self.assertEqual((audio.getnchannels(), audio.getsampwidth(), audio.getframerate()), (1, 2, 16000))
            self.assertEqual(audio.getnframes(), 120 * 16000)

    def test_clean_removes_only_the_named_sets(self):
        self.stage('--set', 'navigation', '--set', 'location')
        code, _ = self.stage('--set', 'location', '--clean')
        self.assertEqual(code, 0)
        self.assertFalse(self.session_file('LocationMeeting.json').parent.exists())
        self.assertTrue(self.session_file('NavigationMeeting.json').exists())

    def test_unknown_sets_and_missing_arguments_are_rejected(self):
        with self.assertRaises(SystemExit):
            self.stage('--set', 'no-such-set')
        with self.assertRaises(SystemExit), redirect_stderr(io.StringIO()):
            stage.main(['--repo', str(ROOT), '--set', 'navigation'])


if __name__ == '__main__':
    unittest.main()
