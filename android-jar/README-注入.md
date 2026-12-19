# Jar 爬虫源 Android 原生 — workflow 注入说明

仅 Android。iOS/Windows 无 JVM/ART，Dart 侧不要调用本通道
（继续走 jar_hint 提示）。本目录文件需随上传进仓库（路径按仓库实际
位置调整下面 `SRC`，下例假设仓库根下 `android-jar/`）。

## 文件清单

```
android-jar/
  JarSpiderPlugin.kt                     # MethodChannel "sorce/jar_spider"
  stubs/com/github/catvod/crawler/Spider.kt
  stubs/com/github/catvod/crawler/SpiderDebug.kt
  stubs/com/github/catvod/utils/OkHttp.kt   # HttpURLConnection 实现
  stubs/com/github/catvod/utils/Json.kt     # org.json 实现
  stubs/com/github/catvod/utils/Util.kt
  stubs/com/github/catvod/utils/Path.kt
```

桩类只依赖 Android SDK + Kotlin 标准库，不加三方依赖也能编译；
okhttp/gson/jsoup 是给 spider jar 运行时直接引用的（见下）。

## Android job 注入（flutter create 生成平台工程后、build 前，幂等）

```yaml
- name: Jar 爬虫 Android 注入
  run: |
    python3 - <<'EOF'
    import pathlib, shutil

    SRC = pathlib.Path('android-jar')          # 按仓库实际路径改
    KT = pathlib.Path('android/app/src/main/kotlin')

    # 1) 拷贝插件与桩类到对应包路径
    copies = [
        (SRC / 'JarSpiderPlugin.kt',
         KT / 'com/muown/muown_player/JarSpiderPlugin.kt'),
    ]
    for src in (SRC / 'stubs').rglob('*.kt'):
        copies.append((src, KT / src.relative_to(SRC / 'stubs')))
    for src, dst in copies:
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dst)

    # 2) MainActivity 注册插件（不动父类，PiP/后台音乐的
    #    FlutterFragmentActivity / AudioServiceFragmentActivity 保持原样）
    for kt in KT.rglob('MainActivity.kt'):
        s = kt.read_text()
        if 'JarSpiderPlugin' in s:
            continue
        if 'import io.flutter.embedding.engine.FlutterEngine' not in s:
            lines = s.splitlines(True)
            for i, line in enumerate(lines):
                if line.startswith('package '):
                    lines.insert(i + 1, '\nimport io.flutter.embedding.engine.FlutterEngine\n')
                    break
            s = ''.join(lines)
        # 在类体最后一个 } 前插入 configureFlutterEngine
        override = (
            '\n    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {\n'
            '        super.configureFlutterEngine(flutterEngine)\n'
            '        JarSpiderPlugin.register(flutterEngine)\n'
            '    }\n'
        )
        s = s.rstrip()
        if s.endswith('}'):
            # 已有类体：插在最后一个 } 前
            s = s[:s.rfind('}')] + override + '}\n'
        elif s.endswith('()'):
            # flutter create 默认无类体：class MainActivity : XxxActivity()
            s = s + ' {' + override + '}\n'
        else:
            raise SystemExit('MainActivity 结构异常，人工检查: ' + str(kt))
        kt.write_text(s)

    # 3) build.gradle(.kts) 加 spider 运行时常用依赖（幂等）
    deps = [
        'com.squareup.okhttp3:okhttp:4.12.0',
        'com.google.code.gson:gson:2.11.0',
        'org.jsoup:jsoup:1.18.1',
    ]
    for gradle in [pathlib.Path('android/app/build.gradle.kts'),
                   pathlib.Path('android/app/build.gradle')]:
        if not gradle.exists():
            continue
        s = gradle.read_text()
        kts = gradle.suffix == '.kts'
        missing = [d for d in deps if d.split(':')[1] not in s]
        if missing:
            block = ''.join(
                f'    implementation("{d}")\n' if kts
                else f"    implementation '{d}'\n"
                for d in missing)
            if 'dependencies {' in s:
                s = s.replace('dependencies {\n', 'dependencies {\n' + block, 1)
            else:
                s += '\ndependencies {\n' + block + '}\n'
            gradle.write_text(s)

    # 4) proguard keep（仅 release 开 minify 时生效；不开也无害）
    rules = pathlib.Path('android/app/proguard-rules.pro')
    keep = (
        '\n# Jar 爬虫：桩类只被外部 jar 在运行时引用，R8 会误判无用而删/改名\n'
        '-keep class com.github.catvod.** { *; }\n'
        '-keep class com.muown.muown_player.JarSpiderPlugin { *; }\n'
        '-dontwarn okhttp3.**\n'
        '-dontwarn okio.**\n'
        '-dontwarn org.jsoup.**\n'
        '-dontwarn com.google.gson.**\n'
    )
    old = rules.read_text() if rules.exists() else ''
    if 'com.github.catvod' not in old:
        rules.write_text(old + keep)
    EOF
```

注意第 4 步：若 release 开了 `minifyEnabled = true`，还要确认
build.gradle 的 release buildType 引用了 proguard-rules.pro
（Flutter 模板默认 `proguardFiles(getDefaultProguardFile(...), "proguard-rules.pro")`
在开启 minify 的模板里有；没开 minify 时 keep 规则不生效也无需生效）。

## minSdk 说明

- 本插件最低要求 API 21（`codeCacheDir`），现有注入已把 minSdk
  抬到 26（画中画），无需再改。
- Android 14（API 34）+ 动态加载 dex/jar 文件必须只读，插件在
  init 时对 jar 文件 `setReadOnly()`。副作用：jar 更新不能原地
  覆盖写——Dart 侧下载新版 jar 时先删旧文件再写，或用带版本号
  的新文件名（如 `spider_<md5>.jar`，顺带天然避开实例缓存串版）。

## Dart 侧调用契约（供 lib/ 接入时照此写）

```dart
const channel = MethodChannel('sorce/jar_spider');
// jarPath: 已下载到本地的 jar 绝对路径；className: csp_ 后面的类名
// （如 "AList"），也可传全限定名；ext: 订阅里该站的 ext（字符串原样传）
await channel.invokeMethod('init', {
  'jarPath': jarPath, 'className': className, 'ext': ext,
});
final homeJson   = await channel.invokeMethod<String>('home');
final listJson   = await channel.invokeMethod<String>(
    'category', {'tid': tid, 'page': page});          // page int/String 均可
final detailJson = await channel.invokeMethod<String>('detail', {'id': id});
final searchJson = await channel.invokeMethod<String>('search', {'key': key});
final playJson   = await channel.invokeMethod<String>(
    'play', {'flag': flag, 'id': id});
await channel.invokeMethod('destroy');                 // 不带参销毁全部
```

- home/category/detail/search/play 不带 jarPath+className 时用最近
  一次 init 成功的实例；多站并存时每 call 带上
  `jarPath`+`className` 精确指定（实例按 jarPath+className 缓存）。
- 返回均为 catvod JSON 字符串，Dart 侧按现有 Spider 接口解析。
- 失败抛 PlatformException，code 有：`BAD_ARGS` / `JAR_NOT_FOUND` /
  `JAR_EMPTY` / `LOAD_FAILED` / `CLASS_NOT_FOUND` /
  `INSTANTIATE_FAILED` / `NOT_INITIALIZED` / `NO_METHOD` /
  `SPIDER_ERROR` / `NO_CONTEXT`，message 为可读中文原因，可直接提示。

## 兼容边界（不是 100%，提示文案别承诺全支持）

- **能跑的**：标准 catvod spider，只用 Spider 基类方法 +
  OkHttp.string/get/post（String 返回）+ org.json / 自带解析的，
  依赖 okhttp/gson/jsoup 的（已加进 App，父 classLoader 提供）。
- **跑不了/可能失败的**：
  - 依赖宿主本地代理（`Proxy` 类 / 播放地址走 127.0.0.1 本地
    服务）：未实现代理服务，`proxyLocal` 桩返回 null。
  - 按 catvod 原签名调用 `OkHttp.get/post` 返回 okhttp3.Response、
    `Json.parse` 返回 gson JsonElement 的 spider：本桩签名不同，
    会 NoSuchMethodError（message 会明说）。要支持需把桩换成
    真 okhttp/gson 实现。
  - 引用其他宿主类（`com.github.catvod.bean.*`、宿主 App 单例、
    弹幕/网盘 SDK 等）：未提供桩，报缺少类。
  - jar 内带 native .so（`System.loadLibrary`）：插件未解压
    .so、librarySearchPath 为 null，报 native 库加载失败。
  - 强混淆/加固 jar、需要宿主预置文件或账号态的 spider。
- **安全**：jar 是第三方代码，在 App 进程内以 App 权限运行，
  能读 App 私有目录、联网。只加载用户订阅里的 jar，提示用户
  来源自担；不要预置/分发来路不明的 jar。
- 每次 init 同一 jarPath+className 复用实例；ext 变化只重调
  spider.init 不重载 dex。jar 文件内容换了但路径不变时，必须
  先 destroy 再 init（或换文件名），否则仍是旧代码。

## 真机验证点

1. 拿一个已知可用的订阅 spider jar：init → home 出分类 →
   category 出列表 → detail 出播放线路 → play 出地址 → 播放。
2. Android 14/15 真机各验一次（只读 dex 限制）；jar 更新
   （删旧下新）后能重新 init。
3. 故意给错 className / 损坏 jar：应得到可读 PlatformException，
   App 不崩。
4. 切到 iOS 包确认 Dart 侧未调用通道（无 MissingPluginException）。
