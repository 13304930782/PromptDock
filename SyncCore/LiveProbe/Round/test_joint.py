import sys, unittest
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0,str(Path(__file__).resolve().parent.parent))
import joint as j

class JointTests(unittest.TestCase):
    def setUp(self):
        self.phone={'hardwareProperties':{'deviceType':'iPhone','udid':'fixture'},'deviceProperties':{'developerModeStatus':'enabled'},'connectionProperties':{'pairingState':'paired','transportType':'wired'}}
    def test_device(self):self.assertEqual(j.choose([self.phone],['fixture']),'fixture')
    def test_wrong_phone(self):self.assertRaises(j.v.Rejected,j.choose,[self.phone],['other'])
    def test_multiple(self):self.assertRaises(j.v.Rejected,j.choose,[self.phone,self.phone],['fixture'])
    def test_unpaired(self):
        self.phone['connectionProperties']['pairingState']='unpaired';self.assertRaises(j.v.Rejected,j.choose,[self.phone],['fixture'])
    def test_wireless(self):
        self.phone['connectionProperties']['transportType']='network';self.assertRaises(j.v.Rejected,j.choose,[self.phone],['fixture'])
    def test_developer_mode(self):
        self.phone['deviceProperties']={};self.assertRaises(j.v.Rejected,j.choose,[self.phone],['fixture'])
    def test_original_untouched(self):
        self.assertNotEqual(j.sign.PHONE,j.v.PHONE_ID)
        with patch.object(j,'matches',return_value=True),patch.object(j.v,'check_profile'),patch.object(j.v,'capture',return_value=j.plistlib.dumps({'ProvisionedDevices':['fixture']})),patch.object(j,'device_json',side_effect=[{'devices':[self.phone]},{'apps':[{'bundleIdentifier':j.v.PHONE_ID}]},{'devices':[self.phone]},{'apps':[{'bundleIdentifier':j.sign.PHONE}]}]):
            self.assertEqual(j.target('fixture'),'fixture');self.assertRaises(j.v.Rejected,j.target,'fixture')
