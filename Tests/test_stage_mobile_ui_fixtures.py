"""Check the mobile UI fixture staging tool against fake simulator containers."""
from contextlib import redirect_stderr, redirect_stdout
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import re
import tempfile
import unittest
import wave

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'scripts' / 'dev' / 'stage-mobile-ui-fixtures.py'
UI_TESTS = ROOT / 'Tests' / 'MobileUITests'
FIXTURES = UI_TESTS / 'Fixtures'
DEVICE = '0A1B2C3D-0000-4000-8000-00000000D001'
APP = '0A1B2C3D-0000-4000-8000-00000000A001'

_spec = importlib.util.spec_from_file_location('stage_mobile_ui_fixtures', SCRIPT)
stage = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(stage)


class StageMobileUIFixturesTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.base = Path(os.path.realpath(temporary.name))
        self.applications = self.base / 'CoreSimulator' / 'Devices' / DEVICE / 'data' / 'Containers' / 'Data' / 'Application'
        self.container = self.applications / APP
        (self.container / 'Library').mkdir(parents=True)
        self.write_metadata(self.container, 'ai.pichi.voice')
        self.support = self.container / 'Library' / 'Application Support'
        self.meetings = self.support / 'ai.pichi.voice' / 'Meetings'

    @staticmethod
    def write_metadata(container, identifier):
        with open(container / stage.CONTAINER_METADATA, 'wb') as metadata:
            plistlib.dump({'MCMMetadataIdentifier': identifier}, metadata, fmt=plistlib.FMT_BINARY)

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
        # The deletion test computes its ids from a format and its loop indices, so read them the same way.
        deletion = (UI_TESTS / 'MobileRecordingDeletionUITests.swift').read_text()
        formats = re.findall(r'String\(format: "(F0000000-0000-4000-8000-%012d)", index \* 2 \+ (\d)\)', deletion)
        indices = re.findall(r'\((\d), "(?:ru|en)", "(?:dark|light)"\)', deletion)
        computed = {form % (int(index) * 2 + int(offset)) for form, offset in formats for index in indices}
        self.assertEqual(len(computed), 4, 'MobileRecordingDeletionUITests changed how it names its four recordings')
        self.assertEqual(set(stage.build_plan(str(ROOT), ['deletion']).session_ids), computed)
        for name, (_, _, variables, _) in stage.SETS.items():
            with self.subTest(set=name):
                values = {}
                for variable in variables:
                    key, _, value = variable.partition('=')
                    self.assertIn('"%s"' % key, sources)
                    values[key] = value
                plan = stage.build_plan(str(ROOT), [name])
                for value in values.values():
                    if re.fullmatch(stage.UUID, value):
                        self.assertIn(value, plan.session_ids, 'a runner variable names a session the set does not stage')
                for identifier in plan.session_ids:
                    self.assertTrue(identifier in sources or identifier in values.values() or identifier in computed,
                                    identifier)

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

    def test_only_an_app_container_of_the_bundle_is_accepted(self):
        device_data = self.applications.parents[2]
        (device_data / 'Library').mkdir()
        other = self.applications / '0A1B2C3D-0000-4000-8000-00000000A002'
        (other / 'Library').mkdir(parents=True)
        self.write_metadata(other, 'com.example.other')
        unlabelled = self.applications / '0A1B2C3D-0000-4000-8000-00000000A003'
        (unlabelled / 'Library').mkdir(parents=True)
        malformed = self.applications / '0A1B2C3D-0000-4000-8000-00000000A004'
        (malformed / 'Library').mkdir(parents=True)
        (malformed / stage.CONTAINER_METADATA).write_bytes(b'<?xml version="1.0"?><plist><dict>')
        for container in (device_data, other, unlabelled, malformed):
            with self.subTest(container=container.name):
                with self.assertRaises(SystemExit):
                    self.stage('--set', 'location', container=container)
                self.assertFalse((container / 'Library' / 'Application Support').exists())

    def test_a_planted_link_at_a_temporary_name_is_not_followed(self):
        elsewhere = self.base / 'elsewhere'
        elsewhere.mkdir()
        session = self.session_file('LocationMeeting.json')
        session.parent.mkdir(parents=True)
        (session.parent / 'session.json.staging-tmp').symlink_to(elsewhere / 'captured')
        code, _ = self.stage('--set', 'location')
        self.assertEqual(code, 0)
        self.assertEqual(session.read_bytes(), (FIXTURES / 'LocationMeeting.json').read_bytes())
        self.assertEqual(list(elsewhere.iterdir()), [])
        self.assertEqual(sorted(path.name for path in session.parent.iterdir()), ['session.json', 'session.json.staging-tmp'])

    def test_recording_audio_matches_its_persisted_chunk(self):
        for name, fixture in (('retained-recovery', 'RetainedRecoveryMeeting.json'), ('playback', 'SavedPlaybackMeeting.json')):
            with self.subTest(set=name):
                self.stage('--set', name)
                session = json.loads(self.session_file(fixture).read_text())
                chunk = session['audioTracks'][0]['chunks'][0]
                audio = (self.session_file(fixture).parent / chunk['relativeFilePath']).read_bytes()
                self.assertEqual(len(audio), chunk['byteCount'])
                self.assertEqual(hashlib.sha256(audio).hexdigest(), chunk['sha256'])

    def test_audio_only_export_keeps_the_sound_and_leaves_playback_untouched(self):
        code, output = self.stage('--set', 'audio-only', '--set', 'playback')
        self.assertEqual(code, 0)
        self.assertIn('TEST_RUNNER_PICHI_AUDIO_ONLY_FIXTURE_STAGED=1', output)
        folder = self.meetings / stage.sid(124)
        session = json.loads((folder / 'session.json').read_text())
        self.assertEqual(session['transcriptSegments'], [])
        self.assertEqual(session['state'], 'completed')
        chunk = session['audioTracks'][0]['chunks'][0]
        self.assertEqual(chunk['finalizationState'], 'finalized')
        self.assertEqual(hashlib.sha256((folder / chunk['relativeFilePath']).read_bytes()).hexdigest(), chunk['sha256'])
        self.assertEqual(self.stage('--set', 'audio-only', '--clean')[0], 0)
        self.assertFalse(folder.exists())
        self.assertEqual(self.session_file('SavedPlaybackMeeting.json').read_bytes(), (FIXTURES / 'SavedPlaybackMeeting.json').read_bytes())

    def test_listening_rows_stay_inside_their_sound(self):
        self.stage('--set', 'listening')
        for number in (122, 123):
            with self.subTest(recording=number):
                folder = self.session_file('SavedPlaybackMeeting.json').parent.parent / ('F0000000-0000-4000-8000-000000000%d' % number)
                session = json.loads((folder / 'session.json').read_text())
                self.assertEqual(session['id'], folder.name)
                chunk = session['audioTracks'][0]['chunks'][0]
                self.assertEqual(hashlib.sha256((folder / chunk['relativeFilePath']).read_bytes()).hexdigest(), chunk['sha256'])
                rows = session['transcriptSegments']
                self.assertEqual(len({row['id'] for row in rows}), len(rows))
                times = [(row[edge]['value'] / row[edge]['timescale']) for row in rows for edge in ('start', 'end')]
                self.assertEqual(times, sorted(times))
                self.assertLessEqual(times[-1], chunk['presentationEnd']['value'] / chunk['presentationEnd']['timescale'])
                # The player shows how loud the recording is: every word is heard, and nothing after a speaker has ended.
                with wave.open(str(folder / chunk['relativeFilePath']), 'rb') as audio:
                    frames = memoryview(audio.readframes(audio.getnframes())).cast('h')
                self.assertEqual(len(frames), chunk['presentationEnd']['value'])
                if number == 122:  # The other recording has the same sound under other paragraphs.
                    self.assertTrue(all(max(frames[int(start * 16000):int(end * 16000)]) > 800 for start, end in zip(times[::2], times[1::2])))
                    self.assertFalse(any(frames[int(9.1 * 16000):int(9.4 * 16000)]))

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

    def test_clean_keeps_what_the_app_or_a_person_changed_or_added(self):
        self.stage('--set', 'navigation', '--set', 'playback', '--set', 'debug-audio', '--allow-debug-audio-root')
        playback = self.session_file('SavedPlaybackMeeting.json')
        changed = json.loads(playback.read_text())
        changed['title'] = 'Renamed in the app'
        playback.write_text(json.dumps(changed))
        note = self.session_file('NavigationMeeting.json').parent / 'notes.txt'
        note.write_text('added by hand')
        debug = self.support / 'DebugAudioInput' / 'meeting.wav'
        debug.write_bytes(b'own recording')
        with redirect_stderr(io.StringIO()) as errors:
            code, output = self.stage('--set', 'navigation', '--set', 'playback', '--set', 'debug-audio',
                                      '--allow-debug-audio-root', '--clean')
        self.assertEqual(code, 1)
        self.assertIn('kept 4 item(s)', errors.getvalue())
        self.assertEqual(json.loads(playback.read_text())['title'], 'Renamed in the app')
        self.assertEqual(sorted(path.name for path in playback.parent.iterdir()), ['session.json'])
        self.assertFalse(self.session_file('NavigationMeeting.json').exists())
        self.assertEqual(note.read_text(), 'added by hand')
        self.assertEqual(debug.read_bytes(), b'own recording')
        self.assertEqual(output.count('kept '), 4)

    def test_a_folder_in_place_of_a_staged_file_is_refused_and_kept(self):
        self.stage('--set', 'location')
        session = self.session_file('LocationMeeting.json')
        session.unlink()
        session.mkdir()
        with self.assertRaises(SystemExit):
            self.stage('--set', 'location')
        with redirect_stderr(io.StringIO()):
            code, output = self.stage('--set', 'location', '--clean')
        self.assertEqual(code, 1)
        self.assertTrue(session.is_dir())
        self.assertIn('kept ', output)

    def test_title_variables_carry_the_checkout_revision(self):
        code, output = self.stage('--set', 'title')
        self.assertEqual(code, 0)
        self.assertNotIn(stage.REVISION, output)
        revision = stage.git_revision(str(ROOT))
        if revision:
            self.assertIn('TEST_RUNNER_PICHI_TEST_REVISION=' + revision, output)
        else:
            self.assertIn('is not a git checkout', output)
        variables, notes = stage.runner_variables(['title'], str(self.base))
        self.assertEqual([variable for variable in variables if 'PICHI_TEST_REVISION' in variable], [])
        self.assertEqual(len(notes), 1)

    def test_unknown_sets_and_missing_arguments_are_rejected(self):
        with self.assertRaises(SystemExit):
            self.stage('--set', 'no-such-set')
        with self.assertRaises(SystemExit), redirect_stderr(io.StringIO()):
            stage.main(['--repo', str(ROOT), '--set', 'navigation'])


if __name__ == '__main__':
    unittest.main()
