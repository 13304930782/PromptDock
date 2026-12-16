"""Materialize a stand-alone, Debug-only Xcode project. No business app source or stores."""
import plistlib,uuid,pathlib,os
from pathlib import Path
os.chdir(Path(__file__).resolve().parent)
def plist(path,items): Path(path).write_bytes(plistlib.dumps(items))
run=Path('Run.plist')
if not run.exists(): plist(run,{'run':uuid.uuid4().hex})
key=plistlib.loads(run.read_bytes())['run']
assert uuid.UUID(key).hex==key
for mobile in [True,False]:
    name='Phone' if mobile else 'Mac'
    ent={'com.apple.developer.icloud-container-identifiers':['iCloud.com.banghequ.PromptDock'],'com.apple.developer.icloud-services':['CloudKit'],'com.apple.developer.icloud-container-environment':'Development', ('aps-environment' if mobile else 'com.apple.developer.aps-environment'):'development'}
    info=dict(CFBundleDisplayName='PD 开发验证',CFBundleIdentifier='$(PRODUCT_BUNDLE_IDENTIFIER)',CFBundleName='$(PRODUCT_NAME)',CFBundleExecutable='$(EXECUTABLE_NAME)',CFBundlePackageType='APPL',CFBundleVersion='1',CFBundleShortVersionString='1.0',CFBundleInfoDictionaryVersion='6.0',PDRun=key)
    if mobile:info.update(UIBackgroundModes=['remote-notification'],UILaunchScreen={},UIApplicationSceneManifest={'UIApplicationSupportsMultipleScenes':False},UISupportedInterfaceOrientations=['UIInterfaceOrientationPortrait'])
    else:
        ent.update({'com.apple.security.app-sandbox':True,'com.apple.security.network.client':True}); info.update(NSPrincipalClass='NSApplication',LSMinimumSystemVersion='$(MACOSX_DEPLOYMENT_TARGET)')
    plist(name+'.entitlements',ent);plist(name+'.plist',info)
proj=Path('PDProbe.xcodeproj');schemes=proj/'xcshareddata/xcschemes';schemes.mkdir(parents=True,exist_ok=True)
obj=[]
def id(i):return f'D{i:023X}'
def put(i,s):obj.append(id(i)+' = { '+s+' };')
put(1,f'isa = PBXProject; attributes = {{ TargetAttributes = {{ {id(2)} = {{ ProvisioningStyle = Automatic; }}; }}; }}; buildConfigurationList = {id(3)}; compatibilityVersion = "Xcode 14.0"; developmentRegion = en; knownRegions = (en, Base); mainGroup = {id(5)}; productRefGroup = {id(6)}; projectDirPath = ""; targets = ({id(2)},);')
put(2,f'isa = PBXNativeTarget; buildConfigurationList = {id(4)}; buildPhases = ({id(8)},); buildRules = (); dependencies = (); name = PDProbe; productName = PDProbe; productReference = {id(7)}; productType = "com.apple.product-type.application";')
for i in (3,4):put(i,f'isa = XCConfigurationList; buildConfigurations = ({id(i+6)},); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug;')
put(5,f'isa = PBXGroup; children = ({id(11)}, {id(12)}, {id(6)},); sourceTree = "<group>";')
put(6,f'isa = PBXGroup; children = ({id(7)},); name = Products; sourceTree = "<group>";')
put(7,'isa = PBXFileReference; explicitFileType = wrapper.application; path = PDProbe.app; sourceTree = BUILT_PRODUCTS_DIR;')
put(8,f'isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({id(13)}, {id(14)},); runOnlyForDeploymentPostprocessing = 0;')
put(9,'isa = XCBuildConfiguration; buildSettings = { SWIFT_VERSION = 5.0; SWIFT_OPTIMIZATION_LEVEL = "-Onone"; SWIFT_ACTIVE_COMPILATION_CONDITIONS = "DEBUG PD_DEVELOPMENT_PROBE"; ONLY_ACTIVE_ARCH = YES; CLANG_ENABLE_MODULES = YES; }; name = Debug;')
put(10,'''isa = XCBuildConfiguration; buildSettings = {
 PRODUCT_NAME = PDProbe; DEVELOPMENT_TEAM = DRTX2F64JT; CODE_SIGN_STYLE = Automatic; CODE_SIGN_IDENTITY = "Apple Development";
 SDKROOT = auto; SUPPORTED_PLATFORMS = "iphoneos macosx"; SUPPORTS_MACCATALYST = NO; TARGETED_DEVICE_FAMILY = 1;
 IPHONEOS_DEPLOYMENT_TARGET = 17.0; MACOSX_DEPLOYMENT_TARGET = 14.0;
 "PRODUCT_BUNDLE_IDENTIFIER[sdk=iphoneos*]" = com.banghequ.PromptDock; "PRODUCT_BUNDLE_IDENTIFIER[sdk=macosx*]" = com.banghequ.PromptDock.Direct;
 "CODE_SIGN_ENTITLEMENTS[sdk=iphoneos*]" = Phone.entitlements; "CODE_SIGN_ENTITLEMENTS[sdk=macosx*]" = Mac.entitlements;
 "INFOPLIST_FILE[sdk=iphoneos*]" = Phone.plist; "INFOPLIST_FILE[sdk=macosx*]" = Mac.plist;
 }; name = Debug;''')
for i,n in enumerate(['ProbeApp.swift','ProbeEngine.swift'],11):
    assert Path(n).is_file()
    put(i,f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = {n}; sourceTree = "<group>";');put(i+2,f'isa = PBXBuildFile; fileRef = {id(i)};')
(proj/'project.pbxproj').write_text('// !$*UTF8*$!\n{ archiveVersion = 1; classes = {}; objectVersion = 56; objects = {\n'+'\n'.join(obj)+'\n}; rootObject = '+id(1)+'; }\n')
(schemes/'PDProbe.xcscheme').write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme version="1.7"><BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="NO" buildForRunning="YES" buildForProfiling="NO" buildForArchiving="NO" buildForAnalyzing="YES"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{id(2)}" BuildableName="PDProbe.app" BlueprintName="PDProbe" ReferencedContainer="container:PDProbe.xcodeproj"/></BuildActionEntry></BuildActionEntries></BuildAction></Scheme>''')
print('已生成同一轮开发验证工程，未签名、未安装。')
