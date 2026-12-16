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

class DeviceOutput(unittest.TestCase):
    def run_case(self,status,body,expected,stderr=b'',cmd=('list','devices')):
        def mock(args,**kw):
            args[-1].write_text(body)
            return j.subprocess.CompletedProcess(args,status,b'',stderr)
        with patch.object(j.subprocess,'run',side_effect=mock),self.assertRaisesRegex(j.v.Rejected,expected) as caught:
            j.device_json(*cmd)
        self.assertNotIn('private',str(caught.exception))
    def test_missing_tool(self): self.run_case(72,'','找不到完整 Xcode',b'unable to find utility private')
    def test_command(self): self.run_case(2,'','设备列表：命令失败',b'private')
    def test_apps(self): self.run_case(1,'{}','手机应用列表：命令失败',cmd=('device','info','apps'))
    def test_no_device(self): self.run_case(1,'{"error":{"domain":"com.apple.dt.CoreDeviceError","code":1000,"userInfo":"private"}}','未找到目标设备')
    def test_bad_json(self): self.run_case(0,'not-json','无法解析')
    def test_bad_fields(self): self.run_case(0,'{"result":{"devices":{"private":true}}}','格式不符')
    def test_timeout(self):
        with patch.object(j.subprocess,'run',side_effect=j.subprocess.TimeoutExpired('private',60)),self.assertRaisesRegex(j.v.Rejected,'超时'):j.device_json('list','devices')
    def test_readonly(self):
        with patch.object(j.sys,'argv',['joint.py','--check']),patch.object(j.sys,'platform','darwin'),patch.object(j,'approved_profile',return_value='fake'),patch.object(j,'target'),patch.object(j.sign,'main') as sign,patch.object(j.subprocess,'Popen') as launch:
            self.assertEqual(j.main(),0);sign.assert_not_called();launch.assert_not_called()
    def test_old_deployment_disabled(self):
        with patch.object(j.sys, 'argv', ['joint.py']), patch.object(j.sign, 'main') as sign, \
             patch.object(j, 'target') as target, patch.object(j.subprocess, 'Popen') as launch:
            self.assertEqual(j.main(), 1)
            sign.assert_not_called(); target.assert_not_called(); launch.assert_not_called()
