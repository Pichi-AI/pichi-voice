#!/usr/bin/env python3
"""Reuse production identity declarations with an optional synthetic storage namespace."""
from pathlib import Path
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from run_meeting_backup_refresh_tests import declaration

source = Path('Sources/Fluid/Account/AccountDomain.swift').read_text()
types = '\n'.join(declaration(source, marker) for marker in [
    'nonisolated struct AccountIdentity:', 'nonisolated struct AccountContext:',
    'nonisolated enum AccountError:'])
if '--archive-carriers' in sys.argv:
    if '--archive-only' in sys.argv:
        types = ''
    archive = Path('Sources/Fluid/Persistence/DictionaryCorrectionArchive.swift').read_text()
    types += '\n' + '\n'.join(declaration(archive, marker) for marker in [
        'nonisolated struct DictionaryCorrectionArchiveAdmission:',
        'nonisolated struct DictionaryCorrectionRecording:',
        'nonisolated struct DictionaryCorrectionExample:'])
if '--operation-owner' in sys.argv:
    service = Path('Sources/Fluid/Account/PrivateProfileService.swift').read_text()
    types += '\n' + declaration(service, '@MainActor protocol PrivateProfileTransitionParticipant:')
    types += '\n' + declaration(service, '@MainActor protocol PrivateProfileOutsideWork:')
    # Keep the real weak registration contract without starting account services.
    types += '\n@MainActor final class PrivateProfileService {\n'
    types += '    static let shared = PrivateProfileService()\n'
    types += declaration(service, '    private struct WeakParticipant') + '\n'
    types += '    private var participants: [WeakParticipant] = []\n'
    types += declaration(service, '    func register(') + '\n}\n'
if '--synthetic-brand' in sys.argv:
    types += '''\nnonisolated enum AppBrand {
        static let storageNamespace = "local.voice.synthetic-profile-test"
        static let keychainService = "local.voice.synthetic-profile-test"
        static func logsDirectory(in base: URL, storageNamespace: String) -> URL {
            applicationSupportDirectory.appendingPathComponent("GuestLogs")
        }
        static let applicationSupportDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("SyntheticPrivateProfile-" + String(ProcessInfo.processInfo.processIdentifier))
        static let temporaryDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(AppBrand.storageNamespace, isDirectory: true)
    }\n'''
Path(sys.argv[1]).write_text('import Foundation\n' + types)
