#!/usr/bin/env python3
"""Generate VoiceBridge.xcodeproj deterministically."""

import hashlib
import os
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PROJ_DIR = ROOT / "VoiceBridge.xcodeproj"
SCHEMES_DIR = PROJ_DIR / "xcshareddata" / "xcschemes"


def make_id(seed: str) -> str:
    return hashlib.sha1(seed.encode("utf-8")).hexdigest()[:24].upper()


def pbx_quote(value: str) -> str:
    if value == "" or any(c in value for c in " /-+@{}()$=;,\t\n"):
        escaped = value.replace("\\", "\\\\").replace('"', '\\"')
        return f'"{escaped}"'
    return value


def main() -> None:
    PROJ_DIR.mkdir(parents=True, exist_ok=True)
    SCHEMES_DIR.mkdir(parents=True, exist_ok=True)

    mac_sources = [
        "MacApp/VoiceBridgeMacApp.swift",
        "MacApp/AppState.swift",
        "MacApp/Audio/CoreAudioSinkWriter.swift",
        "MacApp/Audio/DriverManager.swift",
        "MacApp/Network/USBMuxClient.swift",
        "MacApp/Network/WiFiAudioServer.swift",
        "MacApp/Network/BridgeConnectionManager.swift",
        "MacApp/Views/LevelMeterView.swift",
        "MacApp/Views/MenuBarPopoverView.swift",
    ]

    mac_support_files = [
        "MacApp/Info.plist",
        "MacApp/VoiceBridgeMac.entitlements",
        "MacApp/Assets.xcassets",
    ]

    ios_sources = [
        "iOSApp/VoiceBridgeiOSApp.swift",
        "iOSApp/AppState.swift",
        "iOSApp/Audio/AudioCaptureEngine.swift",
        "iOSApp/Network/USBServer.swift",
        "iOSApp/Network/WiFiClient.swift",
        "iOSApp/Network/iOSTransportManager.swift",
        "iOSApp/Views/ContentView.swift",
    ]

    ios_support_files = [
        "iOSApp/Info.plist",
        "iOSApp/Assets.xcassets",
    ]

    driver_files = [
        "Driver/VoiceBridgeDriver.c",
        "Driver/Info.plist",
    ]

    config_files = [
        "Config/Base.xcconfig",
        "Config/Local.xcconfig.example",
    ]

    resource_files = [
        "Resources/AppIcon.svg",
    ]

    # Object IDs
    ids = {
        "project": make_id("project"),
        "mainGroup": make_id("mainGroup"),
        "productsGroup": make_id("productsGroup"),
        "macGroup": make_id("macGroup"),
        "iosGroup": make_id("iosGroup"),
        "driverGroup": make_id("driverGroup"),
        "configGroup": make_id("configGroup"),
        "resourcesGroup": make_id("resourcesGroup"),
        "packagesGroup": make_id("packagesGroup"),
        "sharedPkgRef": make_id("sharedPkgRef"),
        "sharedPkgFolderRef": make_id("sharedPkgFolderRef"),
        "macTarget": make_id("macTarget"),
        "iosTarget": make_id("iosTarget"),
        "macProduct": make_id("macProduct"),
        "iosProduct": make_id("iosProduct"),
        "macSharedDep": make_id("macSharedDep"),
        "iosSharedDep": make_id("iosSharedDep"),
        "macSharedFrameworkBuild": make_id("macSharedFrameworkBuild"),
        "iosSharedFrameworkBuild": make_id("iosSharedFrameworkBuild"),
        "macSourcesPhase": make_id("macSourcesPhase"),
        "macFrameworksPhase": make_id("macFrameworksPhase"),
        "macResourcesPhase": make_id("macResourcesPhase"),
        "macDriverScriptPhase": make_id("macDriverScriptPhase"),
        "iosSourcesPhase": make_id("iosSourcesPhase"),
        "iosFrameworksPhase": make_id("iosFrameworksPhase"),
        "iosResourcesPhase": make_id("iosResourcesPhase"),
        "projConfigList": make_id("projConfigList"),
        "projDebug": make_id("projDebug"),
        "projRelease": make_id("projRelease"),
        "macConfigList": make_id("macConfigList"),
        "macDebug": make_id("macDebug"),
        "macRelease": make_id("macRelease"),
        "iosConfigList": make_id("iosConfigList"),
        "iosDebug": make_id("iosDebug"),
        "iosRelease": make_id("iosRelease"),
    }

    file_refs = {}
    build_files = {}

    for path in mac_sources + mac_support_files + ios_sources + ios_support_files + driver_files + config_files + resource_files:
        file_refs[path] = make_id(f"fileref:{path}")
    for path in mac_sources:
        build_files[("mac", path)] = make_id(f"buildfile:mac:{path}")
    for path in ios_sources:
        build_files[("ios", path)] = make_id(f"buildfile:ios:{path}")
    build_files[("mac_res", "MacApp/Assets.xcassets")] = make_id("buildfile:mac_res:MacApp/Assets.xcassets")
    build_files[("ios_res", "iOSApp/Assets.xcassets")] = make_id("buildfile:ios_res:iOSApp/Assets.xcassets")

    def file_type(path: str) -> str:
        if path.endswith(".swift"):
            return "sourcecode.swift"
        if path.endswith(".c"):
            return "sourcecode.c.c"
        if path.endswith(".plist"):
            return "text.plist.xml"
        if path.endswith(".entitlements"):
            return "text.plist.entitlements"
        if path.endswith(".xcconfig"):
            return "text.xcconfig"
        if path.endswith(".xcassets"):
            return "folder.assetcatalog"
        return "text"

    lines = ["// !$*UTF8*$!", "{", "\tarchiveVersion = 1;", "\tclasses = {", "\t};", "\tobjectVersion = 56;", "\tobjects = {"]

    # PBXBuildFile
    lines.append("\n/* Begin PBXBuildFile section */")
    for path in mac_sources:
        bf_id = build_files[("mac", path)]
        fr_id = file_refs[path]
        name = Path(path).name
        lines.append(f"\t\t{bf_id} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {fr_id} /* {name} */; }};")
    for path in ios_sources:
        bf_id = build_files[("ios", path)]
        fr_id = file_refs[path]
        name = Path(path).name
        lines.append(f"\t\t{bf_id} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {fr_id} /* {name} */; }};")
    lines.append(f"\t\t{build_files[('mac_res', 'MacApp/Assets.xcassets')]} /* Assets.xcassets in Resources */ = {{isa = PBXBuildFile; fileRef = {file_refs['MacApp/Assets.xcassets']} /* Assets.xcassets */; }};")
    lines.append(f"\t\t{build_files[('ios_res', 'iOSApp/Assets.xcassets')]} /* Assets.xcassets in Resources */ = {{isa = PBXBuildFile; fileRef = {file_refs['iOSApp/Assets.xcassets']} /* Assets.xcassets */; }};")
    lines.append(f"\t\t{ids['macSharedFrameworkBuild']} /* VoiceBridgeShared in Frameworks */ = {{isa = PBXBuildFile; productRef = {ids['macSharedDep']} /* VoiceBridgeShared */; }};")
    lines.append(f"\t\t{ids['iosSharedFrameworkBuild']} /* VoiceBridgeShared in Frameworks */ = {{isa = PBXBuildFile; productRef = {ids['iosSharedDep']} /* VoiceBridgeShared */; }};")
    lines.append("/* End PBXBuildFile section */")

    # PBXFileReference
    lines.append("\n/* Begin PBXFileReference section */")
    lines.append(f"\t\t{ids['macProduct']} /* VoiceBridgeMac.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = VoiceBridgeMac.app; sourceTree = BUILT_PRODUCTS_DIR; }};")
    lines.append(f"\t\t{ids['iosProduct']} /* VoiceBridgeiOS.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = VoiceBridgeiOS.app; sourceTree = BUILT_PRODUCTS_DIR; }};")
    lines.append(f"\t\t{ids['sharedPkgFolderRef']} /* VoiceBridgeShared */ = {{isa = PBXFileReference; lastKnownFileType = wrapper; name = VoiceBridgeShared; path = Packages/VoiceBridgeShared; sourceTree = \"<group>\"; }};")
    for path in mac_sources + mac_support_files + ios_sources + ios_support_files + driver_files + config_files + resource_files:
        fr_id = file_refs[path]
        name = Path(path).name
        ft = file_type(path)
        lines.append(f"\t\t{fr_id} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = {ft}; name = {pbx_quote(name)}; path = {pbx_quote(path)}; sourceTree = \"<group>\"; }};")
    lines.append("/* End PBXFileReference section */")

    # PBXFrameworksBuildPhase
    lines.append("\n/* Begin PBXFrameworksBuildPhase section */")
    lines.append(f"\t\t{ids['macFrameworksPhase']} /* Frameworks */ = {{")
    lines.append("\t\t\tisa = PBXFrameworksBuildPhase;")
    lines.append("\t\t\tbuildActionMask = 2147483647;")
    lines.append("\t\t\tfiles = (")
    lines.append(f"\t\t\t\t{ids['macSharedFrameworkBuild']} /* VoiceBridgeShared in Frameworks */,")
    lines.append("\t\t\t);")
    lines.append("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    lines.append("\t\t};")
    lines.append(f"\t\t{ids['iosFrameworksPhase']} /* Frameworks */ = {{")
    lines.append("\t\t\tisa = PBXFrameworksBuildPhase;")
    lines.append("\t\t\tbuildActionMask = 2147483647;")
    lines.append("\t\t\tfiles = (")
    lines.append(f"\t\t\t\t{ids['iosSharedFrameworkBuild']} /* VoiceBridgeShared in Frameworks */,")
    lines.append("\t\t\t);")
    lines.append("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    lines.append("\t\t};")
    lines.append("/* End PBXFrameworksBuildPhase section */")

    # PBXGroup
    lines.append("\n/* Begin PBXGroup section */")
    lines.append(f"\t\t{ids['mainGroup']} = {{")
    lines.append("\t\t\tisa = PBXGroup;")
    lines.append("\t\t\tchildren = (")
    lines.append(f"\t\t\t\t{ids['macGroup']} /* MacApp */,")
    lines.append(f"\t\t\t\t{ids['iosGroup']} /* iOSApp */,")
    lines.append(f"\t\t\t\t{ids['driverGroup']} /* Driver */,")
    lines.append(f"\t\t\t\t{ids['configGroup']} /* Config */,")
    lines.append(f"\t\t\t\t{ids['resourcesGroup']} /* Resources */,")
    lines.append(f"\t\t\t\t{ids['packagesGroup']} /* Packages */,")
    lines.append(f"\t\t\t\t{ids['productsGroup']} /* Products */,")
    lines.append("\t\t\t);")
    lines.append("\t\t\tsourceTree = \"<group>\";")
    lines.append("\t\t};")

    def emit_group(gid: str, name: str, paths: list[str]) -> None:
        lines.append(f"\t\t{gid} /* {name} */ = {{")
        lines.append("\t\t\tisa = PBXGroup;")
        lines.append("\t\t\tchildren = (")
        for p in paths:
            lines.append(f"\t\t\t\t{file_refs[p]} /* {Path(p).name} */,")
        lines.append("\t\t\t);")
        lines.append(f"\t\t\tname = {name};")
        lines.append("\t\t\tsourceTree = \"<group>\";")
        lines.append("\t\t};")

    emit_group(ids["macGroup"], "MacApp", mac_sources + mac_support_files)
    emit_group(ids["iosGroup"], "iOSApp", ios_sources + ios_support_files)
    emit_group(ids["driverGroup"], "Driver", driver_files)
    emit_group(ids["configGroup"], "Config", config_files)
    emit_group(ids["resourcesGroup"], "Resources", resource_files)

    lines.append(f"\t\t{ids['packagesGroup']} /* Packages */ = {{")
    lines.append("\t\t\tisa = PBXGroup;")
    lines.append("\t\t\tchildren = (")
    lines.append(f"\t\t\t\t{ids['sharedPkgFolderRef']} /* VoiceBridgeShared */,")
    lines.append("\t\t\t);")
    lines.append("\t\t\tname = Packages;")
    lines.append("\t\t\tsourceTree = \"<group>\";")
    lines.append("\t\t};")

    lines.append(f"\t\t{ids['productsGroup']} /* Products */ = {{")
    lines.append("\t\t\tisa = PBXGroup;")
    lines.append("\t\t\tchildren = (")
    lines.append(f"\t\t\t\t{ids['macProduct']} /* VoiceBridgeMac.app */,")
    lines.append(f"\t\t\t\t{ids['iosProduct']} /* VoiceBridgeiOS.app */,")
    lines.append("\t\t\t);")
    lines.append("\t\t\tname = Products;")
    lines.append("\t\t\tsourceTree = \"<group>\";")
    lines.append("\t\t};")
    lines.append("/* End PBXGroup section */")

    # PBXNativeTarget
    lines.append("\n/* Begin PBXNativeTarget section */")
    lines.append(f"\t\t{ids['macTarget']} /* VoiceBridgeMac */ = {{")
    lines.append("\t\t\tisa = PBXNativeTarget;")
    lines.append(f"\t\t\tbuildConfigurationList = {ids['macConfigList']} /* Build configuration list for PBXNativeTarget \"VoiceBridgeMac\" */;")
    lines.append("\t\t\tbuildPhases = (")
    lines.append(f"\t\t\t\t{ids['macSourcesPhase']} /* Sources */,")
    lines.append(f"\t\t\t\t{ids['macFrameworksPhase']} /* Frameworks */,")
    lines.append(f"\t\t\t\t{ids['macResourcesPhase']} /* Resources */,")
    lines.append(f"\t\t\t\t{ids['macDriverScriptPhase']} /* Build and Bundle VoiceBridgeDriver */,")
    lines.append("\t\t\t);")
    lines.append("\t\t\tbuildRules = ();")
    lines.append("\t\t\tdependencies = ();")
    lines.append("\t\t\tname = VoiceBridgeMac;")
    lines.append("\t\t\tpackageProductDependencies = (")
    lines.append(f"\t\t\t\t{ids['macSharedDep']} /* VoiceBridgeShared */,")
    lines.append("\t\t\t);")
    lines.append("\t\t\tproductName = VoiceBridgeMac;")
    lines.append(f"\t\t\tproductReference = {ids['macProduct']} /* VoiceBridgeMac.app */;")
    lines.append("\t\t\tproductType = \"com.apple.product-type.application\";")
    lines.append("\t\t};")

    lines.append(f"\t\t{ids['iosTarget']} /* VoiceBridgeiOS */ = {{")
    lines.append("\t\t\tisa = PBXNativeTarget;")
    lines.append(f"\t\t\tbuildConfigurationList = {ids['iosConfigList']} /* Build configuration list for PBXNativeTarget \"VoiceBridgeiOS\" */;")
    lines.append("\t\t\tbuildPhases = (")
    lines.append(f"\t\t\t\t{ids['iosSourcesPhase']} /* Sources */,")
    lines.append(f"\t\t\t\t{ids['iosFrameworksPhase']} /* Frameworks */,")
    lines.append(f"\t\t\t\t{ids['iosResourcesPhase']} /* Resources */,")
    lines.append("\t\t\t);")
    lines.append("\t\t\tbuildRules = ();")
    lines.append("\t\t\tdependencies = ();")
    lines.append("\t\t\tname = VoiceBridgeiOS;")
    lines.append("\t\t\tpackageProductDependencies = (")
    lines.append(f"\t\t\t\t{ids['iosSharedDep']} /* VoiceBridgeShared */,")
    lines.append("\t\t\t);")
    lines.append("\t\t\tproductName = VoiceBridgeiOS;")
    lines.append(f"\t\t\tproductReference = {ids['iosProduct']} /* VoiceBridgeiOS.app */;")
    lines.append("\t\t\tproductType = \"com.apple.product-type.application\";")
    lines.append("\t\t};")
    lines.append("/* End PBXNativeTarget section */")

    # PBXProject
    lines.append("\n/* Begin PBXProject section */")
    lines.append(f"\t\t{ids['project']} /* Project object */ = {{")
    lines.append("\t\t\tisa = PBXProject;")
    lines.append("\t\t\tattributes = {")
    lines.append("\t\t\t\tBuildIndependentTargetsInParallel = 1;")
    lines.append("\t\t\t\tLastSwiftUpdateCheck = 1600;")
    lines.append("\t\t\t\tLastUpgradeCheck = 1600;")
    lines.append("\t\t\t};")
    lines.append(f"\t\t\tbuildConfigurationList = {ids['projConfigList']} /* Build configuration list for PBXProject \"VoiceBridge\" */;")
    lines.append("\t\t\tcompatibilityVersion = \"Xcode 14.0\";")
    lines.append("\t\t\tdevelopmentRegion = en;")
    lines.append("\t\t\thasScannedForEncodings = 0;")
    lines.append("\t\t\tknownRegions = (en, Base);")
    lines.append(f"\t\t\tmainGroup = {ids['mainGroup']};")
    lines.append("\t\t\tpackageReferences = (")
    lines.append(f"\t\t\t\t{ids['sharedPkgRef']} /* XCLocalSwiftPackageReference \"Packages/VoiceBridgeShared\" */,")
    lines.append("\t\t\t);")
    lines.append(f"\t\t\tproductRefGroup = {ids['productsGroup']} /* Products */;")
    lines.append("\t\t\tprojectDirPath = \"\";")
    lines.append("\t\t\tprojectRoot = \"\";")
    lines.append("\t\t\ttargets = (")
    lines.append(f"\t\t\t\t{ids['macTarget']} /* VoiceBridgeMac */,")
    lines.append(f"\t\t\t\t{ids['iosTarget']} /* VoiceBridgeiOS */,")
    lines.append("\t\t\t);")
    lines.append("\t\t};")
    lines.append("/* End PBXProject section */")

    # PBXResourcesBuildPhase
    lines.append("\n/* Begin PBXResourcesBuildPhase section */")
    lines.append(f"\t\t{ids['macResourcesPhase']} /* Resources */ = {{")
    lines.append("\t\t\tisa = PBXResourcesBuildPhase;")
    lines.append("\t\t\tbuildActionMask = 2147483647;")
    lines.append("\t\t\tfiles = (")
    lines.append(f"\t\t\t\t{build_files[('mac_res', 'MacApp/Assets.xcassets')]} /* Assets.xcassets in Resources */,")
    lines.append("\t\t\t);")
    lines.append("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    lines.append("\t\t};")
    lines.append(f"\t\t{ids['iosResourcesPhase']} /* Resources */ = {{")
    lines.append("\t\t\tisa = PBXResourcesBuildPhase;")
    lines.append("\t\t\tbuildActionMask = 2147483647;")
    lines.append("\t\t\tfiles = (")
    lines.append(f"\t\t\t\t{build_files[('ios_res', 'iOSApp/Assets.xcassets')]} /* Assets.xcassets in Resources */,")
    lines.append("\t\t\t);")
    lines.append("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    lines.append("\t\t};")
    lines.append("/* End PBXResourcesBuildPhase section */")

    # PBXShellScriptBuildPhase
    driver_script_raw = (
        '"${SRCROOT}/Scripts/build-driver.sh"\n'
        'mkdir -p "${BUILT_PRODUCTS_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}"\n'
        'rm -rf "${BUILT_PRODUCTS_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/VoiceBridgeDriver.driver"\n'
        'cp -R "${SRCROOT}/build/VoiceBridgeDriver.driver" "${BUILT_PRODUCTS_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/VoiceBridgeDriver.driver"'
    )
    driver_script = (
        driver_script_raw
        .replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\n", "\\n")
    )
    lines.append("\n/* Begin PBXShellScriptBuildPhase section */")
    lines.append(f"\t\t{ids['macDriverScriptPhase']} /* Build and Bundle VoiceBridgeDriver */ = {{")
    lines.append("\t\t\tisa = PBXShellScriptBuildPhase;")
    lines.append("\t\t\talwaysOutOfDate = 1;")
    lines.append("\t\t\tbuildActionMask = 2147483647;")
    lines.append("\t\t\tfiles = ();")
    lines.append("\t\t\tinputFileListPaths = ();")
    lines.append("\t\t\tinputPaths = ();")
    lines.append("\t\t\tname = \"Build and Bundle VoiceBridgeDriver\";")
    lines.append("\t\t\toutputFileListPaths = ();")
    lines.append("\t\t\toutputPaths = ();")
    lines.append("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    lines.append("\t\t\tshellPath = /bin/bash;")
    lines.append(f"\t\t\tshellScript = \"{driver_script}\";")
    lines.append("\t\t};")
    lines.append("/* End PBXShellScriptBuildPhase section */")

    # PBXSourcesBuildPhase
    lines.append("\n/* Begin PBXSourcesBuildPhase section */")
    lines.append(f"\t\t{ids['macSourcesPhase']} /* Sources */ = {{")
    lines.append("\t\t\tisa = PBXSourcesBuildPhase;")
    lines.append("\t\t\tbuildActionMask = 2147483647;")
    lines.append("\t\t\tfiles = (")
    for p in mac_sources:
        lines.append(f"\t\t\t\t{build_files[('mac', p)]} /* {Path(p).name} in Sources */,")
    lines.append("\t\t\t);")
    lines.append("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    lines.append("\t\t};")

    lines.append(f"\t\t{ids['iosSourcesPhase']} /* Sources */ = {{")
    lines.append("\t\t\tisa = PBXSourcesBuildPhase;")
    lines.append("\t\t\tbuildActionMask = 2147483647;")
    lines.append("\t\t\tfiles = (")
    for p in ios_sources:
        lines.append(f"\t\t\t\t{build_files[('ios', p)]} /* {Path(p).name} in Sources */,")
    lines.append("\t\t\t);")
    lines.append("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    lines.append("\t\t};")
    lines.append("/* End PBXSourcesBuildPhase section */")

    # XCBuildConfiguration
    lines.append("\n/* Begin XCBuildConfiguration section */")
    for cfg_key, cfg_name, is_debug in (("projDebug", "Debug", True), ("projRelease", "Release", False)):
        lines.append(f"\t\t{ids[cfg_key]} /* {cfg_name} */ = {{")
        lines.append("\t\t\tisa = XCBuildConfiguration;")
        lines.append("\t\t\tbuildSettings = {")
        lines.append("\t\t\t\tALWAYS_SEARCH_USER_PATHS = NO;")
        lines.append("\t\t\t\tCLANG_ENABLE_MODULES = YES;")
        lines.append("\t\t\t\tENABLE_STRICT_OBJC_MSGSEND = YES;")
        lines.append("\t\t\t\tSWIFT_VERSION = 5.0;")
        if is_debug:
            lines.append("\t\t\t\tGCC_OPTIMIZATION_LEVEL = 0;")
            lines.append("\t\t\t\tONLY_ACTIVE_ARCH = YES;")
            lines.append("\t\t\t\tSWIFT_OPTIMIZATION_LEVEL = \"-Onone\";")
            lines.append("\t\t\t\tSWIFT_ACTIVE_COMPILATION_CONDITIONS = DEBUG;")
        else:
            lines.append("\t\t\t\tSWIFT_OPTIMIZATION_LEVEL = \"-O\";")
        lines.append("\t\t\t};")
        lines.append(f"\t\t\tname = {cfg_name};")
        lines.append("\t\t};")

    base_xcconfig_ref = file_refs["Config/Base.xcconfig"]

    for cfg_key, cfg_name in (("macDebug", "Debug"), ("macRelease", "Release")):
        lines.append(f"\t\t{ids[cfg_key]} /* {cfg_name} */ = {{")
        lines.append("\t\t\tisa = XCBuildConfiguration;")
        lines.append(f"\t\t\tbaseConfigurationReference = {base_xcconfig_ref} /* Base.xcconfig */;")
        lines.append("\t\t\tbuildSettings = {")
        lines.append("\t\t\t\tARCHS = arm64;")
        lines.append("\t\t\t\tASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;")
        lines.append("\t\t\t\tCODE_SIGN_ENTITLEMENTS = MacApp/VoiceBridgeMac.entitlements;")
        lines.append("\t\t\t\tCODE_SIGN_STYLE = Automatic;")
        lines.append("\t\t\t\tCOMBINE_HIDPI_IMAGES = YES;")
        lines.append("\t\t\t\tCURRENT_PROJECT_VERSION = 1;")
        lines.append("\t\t\t\tDEVELOPMENT_TEAM = \"$(VOICEBRIDGE_TEAM_ID)\";")
        lines.append("\t\t\t\tENABLE_HARDENED_RUNTIME = NO;")
        lines.append("\t\t\t\tGENERATE_INFOPLIST_FILE = NO;")
        lines.append("\t\t\t\tINFOPLIST_FILE = MacApp/Info.plist;")
        lines.append("\t\t\t\tLD_RUNPATH_SEARCH_PATHS = (\"$(inherited)\", \"@executable_path/../Frameworks\");")
        lines.append("\t\t\t\tMACOSX_DEPLOYMENT_TARGET = 14.0;")
        lines.append("\t\t\t\tMARKETING_VERSION = 1.0.0;")
        lines.append("\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = \"$(VOICEBRIDGE_BUNDLE_PREFIX).mac\";")
        lines.append("\t\t\t\tPRODUCT_NAME = \"$(TARGET_NAME)\";")
        lines.append("\t\t\t\tSDKROOT = macosx;")
        lines.append("\t\t\t\tSWIFT_VERSION = 5.0;")
        lines.append("\t\t\t};")
        lines.append(f"\t\t\tname = {cfg_name};")
        lines.append("\t\t};")

    for cfg_key, cfg_name in (("iosDebug", "Debug"), ("iosRelease", "Release")):
        lines.append(f"\t\t{ids[cfg_key]} /* {cfg_name} */ = {{")
        lines.append("\t\t\tisa = XCBuildConfiguration;")
        lines.append(f"\t\t\tbaseConfigurationReference = {base_xcconfig_ref} /* Base.xcconfig */;")
        lines.append("\t\t\tbuildSettings = {")
        lines.append("\t\t\t\tASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;")
        lines.append("\t\t\t\tCODE_SIGN_STYLE = Automatic;")
        lines.append("\t\t\t\tCURRENT_PROJECT_VERSION = 1;")
        lines.append("\t\t\t\tDEVELOPMENT_TEAM = \"$(VOICEBRIDGE_TEAM_ID)\";")
        lines.append("\t\t\t\tGENERATE_INFOPLIST_FILE = NO;")
        lines.append("\t\t\t\tINFOPLIST_FILE = iOSApp/Info.plist;")
        lines.append("\t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = 16.0;")
        lines.append("\t\t\t\tLD_RUNPATH_SEARCH_PATHS = (\"$(inherited)\", \"@executable_path/Frameworks\");")
        lines.append("\t\t\t\tMARKETING_VERSION = 1.0.0;")
        lines.append("\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = \"$(VOICEBRIDGE_BUNDLE_PREFIX).ios\";")
        lines.append("\t\t\t\tPRODUCT_NAME = \"$(TARGET_NAME)\";")
        lines.append("\t\t\t\tSDKROOT = iphoneos;")
        lines.append("\t\t\t\tSUPPORTED_PLATFORMS = \"iphoneos iphonesimulator\";")
        lines.append("\t\t\t\tSWIFT_VERSION = 5.0;")
        lines.append("\t\t\t\tTARGETED_DEVICE_FAMILY = \"1,2\";")
        lines.append("\t\t\t};")
        lines.append(f"\t\t\tname = {cfg_name};")
        lines.append("\t\t};")
    lines.append("/* End XCBuildConfiguration section */")

    # XCConfigurationList
    lines.append("\n/* Begin XCConfigurationList section */")
    for list_key, dbg_key, rel_key, label in (
        ("projConfigList", "projDebug", "projRelease", 'PBXProject "VoiceBridge"'),
        ("macConfigList", "macDebug", "macRelease", 'PBXNativeTarget "VoiceBridgeMac"'),
        ("iosConfigList", "iosDebug", "iosRelease", 'PBXNativeTarget "VoiceBridgeiOS"'),
    ):
        lines.append(f"\t\t{ids[list_key]} /* Build configuration list for {label} */ = {{")
        lines.append("\t\t\tisa = XCConfigurationList;")
        lines.append("\t\t\tbuildConfigurations = (")
        lines.append(f"\t\t\t\t{ids[dbg_key]} /* Debug */,")
        lines.append(f"\t\t\t\t{ids[rel_key]} /* Release */,")
        lines.append("\t\t\t);")
        lines.append("\t\t\tdefaultConfigurationIsVisible = 0;")
        lines.append("\t\t\tdefaultConfigurationName = Release;")
        lines.append("\t\t};")
    lines.append("/* End XCConfigurationList section */")

    # XCLocalSwiftPackageReference
    lines.append("\n/* Begin XCLocalSwiftPackageReference section */")
    lines.append(f"\t\t{ids['sharedPkgRef']} /* XCLocalSwiftPackageReference \"Packages/VoiceBridgeShared\" */ = {{")
    lines.append("\t\t\tisa = XCLocalSwiftPackageReference;")
    lines.append("\t\t\trelativePath = \"Packages/VoiceBridgeShared\";")
    lines.append("\t\t};")
    lines.append("/* End XCLocalSwiftPackageReference section */")

    # XCSwiftPackageProductDependency
    lines.append("\n/* Begin XCSwiftPackageProductDependency section */")
    for dep_key in ("macSharedDep", "iosSharedDep"):
        lines.append(f"\t\t{ids[dep_key]} /* VoiceBridgeShared */ = {{")
        lines.append("\t\t\tisa = XCSwiftPackageProductDependency;")
        lines.append("\t\t\tproductName = VoiceBridgeShared;")
        lines.append("\t\t};")
    lines.append("/* End XCSwiftPackageProductDependency section */")

    lines.append("\t};")
    lines.append(f"\trootObject = {ids['project']} /* Project object */;")
    lines.append("}")

    (PROJ_DIR / "project.pbxproj").write_text("\n".join(lines) + "\n", encoding="utf-8")

    # Shared Schemes
    def write_scheme(target_name: str, target_id: str, product_name: str) -> None:
        scheme_xml = f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme
   LastUpgradeVersion = "1600"
   version = "1.7">
   <BuildAction
      parallelizeBuildables = "YES"
      buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry
            buildForTesting = "YES"
            buildForRunning = "YES"
            buildForProfiling = "YES"
            buildForArchiving = "YES"
            buildForAnalyzing = "YES">
            <BuildableReference
               BuildableIdentifier = "primary"
               BlueprintIdentifier = "{target_id}"
               BuildableName = "{product_name}"
               BlueprintName = "{target_name}"
               ReferencedContainer = "container:VoiceBridge.xcodeproj">
            </BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <LaunchAction
      buildConfiguration = "Debug"
      selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
      selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
      launchStyle = "0"
      useCustomWorkingDirectory = "NO"
      ignoresPersistentStateOnLaunch = "NO"
      debugDocumentVersioning = "YES"
      debugServiceExtension = "internal"
      allowLocationSimulation = "YES">
      <BuildableProductRunnable
         runnableDebuggingMode = "0">
         <BuildableReference
            BuildableIdentifier = "primary"
            BlueprintIdentifier = "{target_id}"
            BuildableName = "{product_name}"
            BlueprintName = "{target_name}"
            ReferencedContainer = "container:VoiceBridge.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </LaunchAction>
</Scheme>
"""
        (SCHEMES_DIR / f"{target_name}.xcscheme").write_text(scheme_xml, encoding="utf-8")

    write_scheme("VoiceBridgeMac", ids["macTarget"], "VoiceBridgeMac.app")
    write_scheme("VoiceBridgeiOS", ids["iosTarget"], "VoiceBridgeiOS.app")
    print(f"Generated {PROJ_DIR}")


if __name__ == "__main__":
    main()
