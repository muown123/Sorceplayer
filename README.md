# Muown Player

跨平台播放器空壳（不内置任何源，源由用户自行导入）。
一期：iPhone/iPad（iOS 16+，未签名 IPA 私域分享）+ 安卓 APK + Windows。
支持：TVBox 格式 JSON 订阅（type=1 CMS 站点）、M3U/TXT 直播源、m3u8/mp4 播放。
二期：通用 JS 源引擎（flutter_js 已预留接口）、HTML 嗅探、py 源、猫源。

## 目录结构

- `lib/main.dart` 入口（深色主题、简体中文）
- `lib/models/` 数据模型（订阅/站点/影片/频道）
- `lib/services/` TVBox CMS 客户端、M3U/TXT 解析、本地存储、Spider 接口、嗅探接口
- `lib/screens/` 首页（订阅管理）、站点页、详情选集、播放页、直播页
- `codemagic.yaml` 云编译工作流

注：本仓库只有 Dart 代码与配置，ios/android/windows 平台工程由
`flutter create` 在编译时生成（codemagic.yaml 已包含该步骤）。

## 用 GitHub Actions 编译（推荐，只需 GitHub 账号）

1. 在 GitHub 新建私有仓库，把本目录全部文件上传
   （注意 `.github` 文件夹也要传上去，里面是云编译配置）。
2. 打开仓库的 **Actions** 标签 → 左侧选 **Build** → **Run workflow**。
3. 等十几分钟，点进这次运行记录，底部 **Artifacts** 里下载：
   `MuownPlayer-unsigned-ipa` / `MuownPlayer-android-apk` /
   `MuownPlayer-windows`（实验性，失败不影响前两份）。
4. 私有仓库每月有免费额度，macOS 构建按 10 倍计分钟，
   一次 iOS 构建约耗 100+ 分钟额度，别频繁重复跑；
   失败时把运行日志截图发回来修。

## 用 Codemagic 编译（备选，无需 Mac）

1. 注册 https://codemagic.io （可用 GitHub 账号登录，免费额度每月 500 分钟 macOS 构建）。
2. 把本目录推到一个 GitHub 仓库（私有仓库即可）。
3. Codemagic 里 Add application → 选该仓库 → 选 Flutter App，
   它会自动识别根目录的 `codemagic.yaml`。
4. 选工作流 `iOS 未签名 IPA` 或 `安卓 APK`，点 Start new build。
5. 构建完成后在 Artifacts 下载 `MuownPlayer-unsigned.ipa` / `app-release.apk`。

## 签名与安装（iOS）

未签名 IPA 不能直接装，需要用自己的证书签名：

- 全能签 / 爱思助手 / AltStore / SideStore 等工具导入 IPA，
  用自己的证书（或免费 Apple ID）签名后安装。
- 免费 Apple ID 签名 7 天过期需续签；付费证书按证书有效期。
- 分享给朋友时发未签名 IPA 即可，对方用各自的证书签名，
  不要把自己的证书和 IPA 一起发。

## Windows 客户端

在 Windows 电脑装 Flutter SDK 后：

```
flutter create --platforms=windows --org com.muown --project-name muown_player .
flutter pub get
flutter build windows --release
```

产物在 `build\windows\x64\runner\Release\`。
注意 video_player 的 Windows 支持有限，复杂流可能需要二期换 media_kit(mpv)。

## 已知限制（一期）

- type=3 爬虫源（JS/py）只显示不打开，引擎二期接通。
- 播放地址非直链（需网页嗅探）时提示二期支持。
- XML 型 CMS（type=0）未解析。
