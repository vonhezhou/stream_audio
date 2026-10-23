#!/usr/bin/env python3
"""构建独立 iOS 中断辅助 App；临时 Xcode 工程和签名产物均位于 build/。"""

import argparse
import json
from pathlib import Path
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    destination = parser.add_mutually_exclusive_group(required=True)
    destination.add_argument("--device", help="已连接 iPhone 的 UDID")
    destination.add_argument("--simulator", action="store_true", help="仅构建模拟器产物")
    parser.add_argument("--team", help="真机构建使用的 Apple development team ID")
    parser.add_argument("--output", type=Path, help="产物目录，默认 build/m9/ios-helper")
    args = parser.parse_args()
    if args.device and not args.team:
        parser.error("真机签名需要 --team")
    source = Path(__file__).resolve().parent
    output = (args.output or source.parents[2] / "build/m9/ios-helper").resolve()
    project = output / "Interrupter.xcodeproj"
    project.mkdir(parents=True, exist_ok=True)
    # 工程仅一个 Swift 源文件，无 Flutter/CocoaPods 或第三方工程生成器依赖。
    project_text = '''// !$*UTF8*$!
{ archiveVersion = 1; classes = {}; objectVersion = 54; objects = {
  A00000000000000000000001 = { isa = PBXProject;
    buildConfigurationList = A00000000000000000000002; compatibilityVersion = "Xcode 14.0";
    mainGroup = A00000000000000000000003; productRefGroup = A00000000000000000000004;
    projectDirPath = ""; projectRoot = ""; targets = (A00000000000000000000005,);
    attributes = { LastUpgradeCheck = 1600; }; };
  A00000000000000000000002 = { isa = XCConfigurationList;
    buildConfigurations = (A00000000000000000000006,); defaultConfigurationIsVisible = 0;
    defaultConfigurationName = Debug; };
  A00000000000000000000003 = { isa = PBXGroup; sourceTree = "<group>";
    children = (A00000000000000000000007,A00000000000000000000004,); };
  A00000000000000000000004 = { isa = PBXGroup; name = Products; sourceTree = "<group>";
    children = (A00000000000000000000008,); };
  A00000000000000000000005 = { isa = PBXNativeTarget; name = Interrupter;
    productName = Interrupter; productReference = A00000000000000000000008;
    productType = "com.apple.product-type.application";
    buildConfigurationList = A00000000000000000000009;
    buildPhases = (A00000000000000000000010,A00000000000000000000011,);
    buildRules = (); dependencies = (); };
  A00000000000000000000006 = { isa = XCBuildConfiguration; name = Debug;
    buildSettings = { SDKROOT = iphoneos; IPHONEOS_DEPLOYMENT_TARGET = 15.0;
      CLANG_ENABLE_MODULES = YES; SWIFT_VERSION = 5.0; }; };
  A00000000000000000000007 = { isa = PBXFileReference; lastKnownFileType = sourcecode.swift;
    path = SOURCE_PATH; sourceTree = "<absolute>"; };
  A00000000000000000000008 = { isa = PBXFileReference; explicitFileType = wrapper.application;
    path = Interrupter.app; sourceTree = BUILT_PRODUCTS_DIR; };
  A00000000000000000000009 = { isa = XCConfigurationList;
    buildConfigurations = (A00000000000000000000012,); defaultConfigurationIsVisible = 0;
    defaultConfigurationName = Debug; };
  A00000000000000000000010 = { isa = PBXSourcesBuildPhase;
    buildActionMask = 2147483647; files = (A00000000000000000000013,); runOnlyForDeploymentPostprocessing = 0; };
  A00000000000000000000011 = { isa = PBXFrameworksBuildPhase;
    buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; };
  A00000000000000000000012 = { isa = XCBuildConfiguration; name = Debug;
    buildSettings = { PRODUCT_NAME = Interrupter; PRODUCT_BUNDLE_IDENTIFIER = dev.streamaudio.interrupter;
      INFOPLIST_FILE = PLIST_PATH; GENERATE_INFOPLIST_FILE = NO;
      CODE_SIGN_STYLE = Automatic; TARGETED_DEVICE_FAMILY = "1,2";
      SWIFT_OPTIMIZATION_LEVEL = "-Onone"; SWIFT_ACTIVE_COMPILATION_CONDITIONS = DEBUG;
      LD_RUNPATH_SEARCH_PATHS = "$(inherited) @executable_path/Frameworks"; }; };
  A00000000000000000000013 = { isa = PBXBuildFile; fileRef = A00000000000000000000007; };
}; rootObject = A00000000000000000000001; }
'''
    # JSON 字符串转义与 OpenStep plist 的路径字符串兼容。
    project_text = project_text.replace("SOURCE_PATH", json.dumps(str(source / "Interrupter.swift")))
    project_text = project_text.replace("PLIST_PATH", json.dumps(str(source / "Info.plist")))
    (project / "project.pbxproj").write_text(project_text)
    sdk = "iphonesimulator" if args.simulator else "iphoneos"
    command = ["xcodebuild", "-project", str(project), "-target", "Interrupter",
               "-configuration", "Debug", "-sdk", sdk,
               "SYMROOT=" + str(output / "products"), "OBJROOT=" + str(output / "intermediates")]
    if args.simulator:
        command += ["CODE_SIGNING_ALLOWED=NO"]
    else:
        command += ["-destination", "id=" + args.device, "-allowProvisioningUpdates",
                    "DEVELOPMENT_TEAM=" + args.team]
    subprocess.run(command, check=True)
    print(output / "products" / ("Debug-" + sdk) / "Interrupter.app")


if __name__ == "__main__":
    main()
