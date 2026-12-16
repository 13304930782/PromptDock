"""Fail closed on a legacy source tree or an unsigned Release executable without daily records."""
from pathlib import Path
import sys, subprocess
root = Path(__file__).resolve().parents[2]
def check(path, markers):
    raw = (root / path).read_text()
    for marker in markers:
        assert marker in raw, f'{path}: missing {marker}'
if '--negative' in sys.argv:
    previous = subprocess.check_output(['git','show','88e3bac:Mobile/CloudCoordinator.swift'],cwd=root)
    assert b'LibrarySync(daily: true)' not in previous
    print('Rejected build 4: legacy singleton without daily transport')
check('Mobile/CloudCoordinator.swift',['static let shared = LibrarySync(daily: true)', 'try await runDaily(context, token: token)', 'let session = try DailyRows(', '#if DEBUG || PD_COORDINATOR_TESTS\n    private func reconcile('])
# The legacy fixture flag belongs only to the two hosted test configurations.
project = (root / 'PromptDockMobile.xcodeproj/project.pbxproj').read_text()
fixture_blocks = [block for block in project.split('isa = XCBuildConfiguration;') if 'PD_COORDINATOR_TESTS' in block]
assert len(fixture_blocks) == 2 and all('PRODUCT_BUNDLE_IDENTIFIER = com.banghequ.PromptDock.MobileTests;' in block.split('};', 1)[0] for block in fixture_blocks), 'unexpected legacy fixture build scope'
check('Mobile/CloudTransport.swift',['#if DEBUG\n    func write(_ library:'])
check('Mobile/CloudDaily.swift',['ModelContext.didSave','store.bootstrapDaily','self.store.capture()', 'let bridge = SixBridge(store:', 'try await bridge.start('])
check('Mobile/CloudSixBridge.swift',['"PDDailyRowV1"','CKSyncEngine(config)', 'config.automaticallySync = true'])
check('Mobile/PromptDetail.swift',['DailyFavorite.toggle(prompt, in: context)'])
check('Mobile/LibraryView.swift',['LibrarySyncObserver('])
check('PromptDock/ViewModels/PromptViewModel.swift',['DailyFavorite.toggle(prompt, in: context)'])
check('PromptDock/Views/MainView.swift',['LibrarySyncObserver('])
for name in sys.argv[1:]:
    if name.startswith('--'): continue
    b = Path(name).read_bytes()
    for marker in [b'CKSyncEngineDelegate',b'nextRecordZoneChangeBatch',b'fetchChanges',b'sendChanges',b'ProbeJournal',b'BackupTree',b'DailyRows',b'SixBridge']:
        assert marker in b, f'missing Release implementation: {marker}'
    for marker in [b'PDBackupPairV5',b'PDMainLabV4',b'BackupRehearsal',b'PDSixRowV1',b'PD-Offline-Six-Samples-v1',b'com.banghequ.PromptDock.SyncLab']:
        assert marker not in b, f'test-only path linked: {marker}'
    print('Release daily records present; no demo or lab identifiers:',Path(name).name)
