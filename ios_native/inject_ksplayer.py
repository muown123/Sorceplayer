#!/usr/bin/env python3
"""CI 条件注入 KSPlayer（iOS job，flutter create 后、build 前）。

用法: python3 ios_native/inject_ksplayer.py [工程根目录，默认 .]

流程:
1. 克隆 kingslay/KSPlayer（main）到 /tmp，查
   Sources/KSPlayer.xcframework/Info.plist 的 AvailableLibraries。
   GPL 版官方表: KSPlayer 模块 Dynamic Binary 仅
   macOS/iSimulator/tvOS —— 真机 ios-arm64 slice 大概率缺失。
   缺失 -> 打印 KSPLAYER_SKIP 并 exit 0（不注入、保出包，
   Dart 侧 KS 快速失败回退 MPV）；存在 -> 继续注入。
2. 拷 ios_native/KSPlayerBridge.swift -> ios/Runner/，
   patch project.pbxproj: 文件引用/BuildFile/Sources 阶段 +
   XCRemoteSwiftPackageReference(kingslay/KSPlayer, main) +
   XCSwiftPackageProductDependency(KSPlayer) 挂 Runner target
   (packageProductDependencies + Frameworks 阶段)。
3. patch AppDelegate.swift 注册 KSPlayerBridgePlugin。
幂等: 已注入直接 exit 0。锚点找不到 -> exit 1 报错（不假装）。
iOS 兼容: KSPlayer Package.swift platforms iOS 13+，Sorce
deployment target 16 不用抬。swift-tools 6.2 需较新 Xcode，
CI 日志为准。
"""
import pathlib
import plistlib
import shutil
import subprocess
import sys

ROOT = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else '.').resolve()
PBX = ROOT / 'ios/Runner.xcodeproj/project.pbxproj'
APP = ROOT / 'ios/Runner/AppDelegate.swift'
BRIDGE_SRC = ROOT / 'ios_native/KSPlayerBridge.swift'
BRIDGE_DST = ROOT / 'ios/Runner/KSPlayerBridge.swift'

# 确定性 UUID（24 位 hex，pbxproj 风格）
U_FILE = 'A1B2C3D42E5F60718293A4B5'
U_BUILD = 'A1B2C3D42E5F60718293A4B6'
U_PKG = 'A1B2C3D42E5F60718293A4B7'
U_PROD = 'A1B2C3D42E5F60718293A4B8'
U_PROD_BUILD = 'A1B2C3D42E5F60718293A4B9'


def has_device_slice() -> bool:
    clone = pathlib.Path('/tmp/KSPlayer-check')
    if clone.exists():
        shutil.rmtree(clone)
    r = subprocess.run(
        ['git', 'clone', '--depth', '1',
         'https://github.com/kingslay/KSPlayer.git', str(clone)],
        capture_output=True, text=True)
    if r.returncode != 0:
        print('KSPLAYER_SKIP clone 失败:', r.stderr[-500:])
        return False
    plist = clone / 'Sources/KSPlayer.xcframework/Info.plist'
    if not plist.exists():
        print('KSPLAYER_SKIP 无 KSPlayer.xcframework（包形态变了）')
        return False
    libs = plistlib.loads(plist.read_bytes()).get('AvailableLibraries', [])
    ids = [lib.get('LibraryIdentifier', '') for lib in libs]
    print('KSPlayer.xcframework slices:', ids)
    ok = any(i.startswith('ios-arm64') and 'simulator' not in i
             for i in ids)
    if not ok:
        print('KSPLAYER_SKIP GPL 版无 ios-arm64 真机 slice，'
              '不注入（需 LGPL 付费版源码才有全平台）')
    return ok


def patch_pbxproj() -> None:
    s = PBX.read_text()
    if 'KSPlayerBridge.swift' in s:
        print('pbxproj 已注入，跳过')
        return

    def need(anchor: str) -> None:
        if anchor not in s:
            sys.exit(f'注入失败: pbxproj 找不到锚点 {anchor!r}')

    # PBXBuildFile 段
    need('/* Begin PBXBuildFile section */')
    s = s.replace(
        '/* Begin PBXBuildFile section */',
        '/* Begin PBXBuildFile section */\n'
        f'\t\t{U_BUILD} /* KSPlayerBridge.swift in Sources */ = '
        f'{{isa = PBXBuildFile; fileRef = {U_FILE} '
        f'/* KSPlayerBridge.swift */; }};\n'
        f'\t\t{U_PROD_BUILD} /* KSPlayer in Frameworks */ = '
        f'{{isa = PBXBuildFile; productRef = {U_PROD} '
        f'/* KSPlayer */; }};', 1)
    # PBXFileReference 段
    need('/* Begin PBXFileReference section */')
    s = s.replace(
        '/* Begin PBXFileReference section */',
        '/* Begin PBXFileReference section */\n'
        f'\t\t{U_FILE} /* KSPlayerBridge.swift */ = '
        '{isa = PBXFileReference; lastKnownFileType = '
        'sourcecode.swift; path = KSPlayerBridge.swift; '
        'sourceTree = "<group>"; };', 1)
    # Runner group children: 挂在 AppDelegate.swift 引用后
    need('AppDelegate.swift */,')
    s = s.replace(
        'AppDelegate.swift */,',
        f'AppDelegate.swift */,\n\t\t\t\t{U_FILE} '
        '/* KSPlayerBridge.swift */,', 1)
    # Sources 构建阶段 files
    need('/* AppDelegate.swift in Sources */,')
    s = s.replace(
        '/* AppDelegate.swift in Sources */,',
        f'/* AppDelegate.swift in Sources */,\n\t\t\t\t{U_BUILD} '
        '/* KSPlayerBridge.swift in Sources */,', 1)
    # Frameworks 构建阶段 files（可能为空列表）
    need('/* Frameworks */ = {')
    idx = s.index('/* Frameworks */ = {')
    fidx = s.index('files = (', idx)
    end = s.index(');', fidx)
    s = (s[:end] + f'\t\t\t\t{U_PROD_BUILD} '
         '/* KSPlayer in Frameworks */,\n\t\t\t' + s[end:])
    # Runner target packageProductDependencies
    if 'packageProductDependencies' in s:
        idx = s.index('packageProductDependencies = (')
        end = s.index(');', idx)
        s = (s[:end] + f'\t\t\t\t{U_PROD} /* KSPlayer */,\n\t\t\t'
             + s[end:])
    else:
        need('productName = Runner;')
        s = s.replace(
            'productName = Runner;',
            'packageProductDependencies = (\n'
            f'\t\t\t\t{U_PROD} /* KSPlayer */,\n\t\t\t);\n'
            '\t\t\tproductName = Runner;', 1)
    # project packageReferences
    if 'packageReferences' in s:
        idx = s.index('packageReferences = (')
        end = s.index(');', idx)
        s = (s[:end] + f'\t\t\t\t{U_PKG} '
             '/* XCRemoteSwiftPackageReference "KSPlayer" */,\n\t\t\t'
             + s[end:])
    else:
        need('projectDirPath = "";')
        s = s.replace(
            'projectDirPath = "";',
            'packageReferences = (\n'
            f'\t\t\t\t{U_PKG} /* XCRemoteSwiftPackageReference '
            '"KSPlayer" */,\n\t\t\t);\n\t\t\tprojectDirPath = "";', 1)
    # 新增 section（文件尾 /* End PBXProject section */ 后追加）
    s += (
        '\n/* Begin XCRemoteSwiftPackageReference section */\n'
        f'\t\t{U_PKG} /* XCRemoteSwiftPackageReference "KSPlayer" */ = {{\n'
        '\t\t\tisa = XCRemoteSwiftPackageReference;\n'
        '\t\t\trepositoryURL = "https://github.com/kingslay/KSPlayer.git";\n'
        '\t\t\trequirement = {\n'
        '\t\t\t\tkind = branch;\n'
        '\t\t\t\tbranch = main;\n'
        '\t\t\t};\n'
        '\t\t};\n'
        '/* End XCRemoteSwiftPackageReference section */\n'
        '/* Begin XCSwiftPackageProductDependency section */\n'
        f'\t\t{U_PROD} /* KSPlayer */ = {{\n'
        '\t\t\tisa = XCSwiftPackageProductDependency;\n'
        f'\t\t\tpackage = {U_PKG} '
        '/* XCRemoteSwiftPackageReference "KSPlayer" */;\n'
        '\t\t\tproductName = KSPlayer;\n'
        '\t\t};\n'
        '/* End XCSwiftPackageProductDependency section */\n')
    PBX.write_text(s)
    print('pbxproj 注入完成')


def patch_appdelegate() -> None:
    s = APP.read_text()
    if 'KSPlayerBridgePlugin' in s:
        print('AppDelegate 已注册，跳过')
        return
    anchor = 'GeneratedPluginRegistrant.register(with: self)'
    if anchor not in s:
        sys.exit('注入失败: AppDelegate 找不到 GeneratedPluginRegistrant 锚点')
    s = s.replace(
        anchor,
        anchor + '\n    if let registrar = self.registrar('
        'forPlugin: "KSPlayerBridge") {\n'
        '      KSPlayerBridgePlugin.register(with: registrar)\n'
        '    }', 1)
    APP.write_text(s)
    print('AppDelegate 注册完成')


def main() -> None:
    if not PBX.exists():
        sys.exit(f'注入失败: {PBX} 不存在（先 flutter create）')
    if not has_device_slice():
        return  # exit 0，保出包
    shutil.copy(BRIDGE_SRC, BRIDGE_DST)
    patch_pbxproj()
    patch_appdelegate()
    print('KSPLAYER_INJECTED')


if __name__ == '__main__':
    main()
