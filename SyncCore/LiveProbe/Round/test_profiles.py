"""Synthetic records only. Never call macOS tools, sign, launch or install."""
from datetime import datetime
import hashlib
import plistlib
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import sign_verify as s
v = s.v


class ProfileTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.directory = self.root / 'Library/MobileDevice/Provisioning Profiles'
        self.directory.mkdir(parents=True)
        self.identities = {hashlib.sha1(b'fixture').hexdigest().upper()}
        def fake(reason, executable, *args):
            self.assertEqual(executable, s.SECURITY)
            self.assertEqual(args[:3], ('cms', '-D', '-i'))
            return args[-1].read_bytes()
        for mock in [patch.object(s.Path, 'home', return_value=self.root), patch.object(v, 'capture', side_effect=fake)]:
            mock.start(); self.addCleanup(mock.stop)

    def fixture(self, bundle=s.PHONE, ent=None, **values):
        mac = bundle == v.MAC_ID
        fields = {'com.apple.developer.team-identifier':v.TEAM, v.APP_IDS[mac]:v.TEAM+'.'+bundle,
                  v.APS[mac]:'development', v.CLOUD_IDS:[v.CONTAINER], v.SERVICES:'*',
                  v.CLOUD_ENV:['Development','Production'], 'get-task-allow':True}
        fields.update(ent or {})
        obj = dict(TeamIdentifier=[v.TEAM], Platform=['OSX' if mac else 'iOS'],
                   DeveloperCertificates=[b'fixture'], ProvisionedDevices=['example'],
                   ExpirationDate=datetime(2099,1,1), Entitlements=fields)
        obj.update(values)
        path = self.directory / (str(len(list(self.directory.iterdir())))+'.mobileprovision')
        path.write_bytes(plistlib.dumps(obj))
        return path.read_bytes()

    def select(self, bundle=s.PHONE):
        return s.profile_for(bundle, None, self.identities, self.root/'snapshot')

    def reject(self, level):
        with self.assertRaises(s.ProfileProblem) as err: self.select()
        self.assertEqual(err.exception.level, level)
        self.assertEqual(str(err.exception), 'iPhone：'+s.ProfileProblem.messages[level])
        self.assertFalse((self.root/'Signed').exists())

    def test_no_local_file(self): self.reject(0)
    def test_original_only(self): self.fixture(v.PHONE_ID); self.reject(0)
    def test_unreadable(self):
        (self.directory/'bad.mobileprovision').write_bytes(b'broken'); self.reject(1)
    def test_bad_push(self): self.fixture(ent={v.APS[0]:'production'}); self.reject(2)
    def test_production_only(self): self.fixture(ent={v.CLOUD_ENV:['Production']}); self.reject(2)
    def test_wrong_container(self): self.fixture(ent={v.CLOUD_IDS:['other']}); self.reject(2)
    def test_expired(self): self.fixture(ExpirationDate=datetime(2000,1,1)); self.reject(2)
    def test_no_devices(self): self.fixture(ProvisionedDevices=[]); self.reject(2)
    def test_wrong_certificate(self): self.fixture(DeveloperCertificates=[b'other']); self.reject(3)
    def test_mixed(self):
        self.fixture(DeveloperCertificates=[b'other']); self.fixture(ent={v.SERVICES:[]}); self.reject(3)
    def test_valid_pair(self):
        self.fixture(v.PHONE_ID); self.fixture(DeveloperCertificates=[b'other'])
        for bundle in (s.PHONE, v.MAC_ID):
            expected = self.fixture(bundle)
            self.assertEqual(self.select(bundle), (next(iter(self.identities)), expected))

if __name__ == '__main__': unittest.main()
