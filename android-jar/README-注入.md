# Jar 爬虫源 Android 原生 — workflow 注入说明

仅 Android。iOS/Windows 无 JVM/ART，Dart 侧不要调用本通道
（继续走 jar_hint 提示）。本目录文件需随上传进仓库（假设仓库根下
`android-jar/`，脚本会自动定位并校验，找不到当场 fail）。

> **build39 编译失败修复（2026-12-19）**：① `Unresolved catvod/Path`
> ——桩类包名本身正确（`com.github.catvod.utils`），是注入时 stubs
> 没拷进 `android/app/src/main/kotlin/com/github/catvod/...`；旧脚本
> 用 rglob 静默遍历，stubs 路径不对时一个都不拷也不报错。现脚本改
> 显式 7 文件清单 + 拷贝后验包声明 + 缺失当场 fail，MainActivity
> 包名不同时补 import。② `JarSpiderPlugin.kt:254` 类型不匹配
> ——`arrayOf(context, ext)` 推断 `Array<Any>` 与声明 `Array<Any?>`
> 因 Array 不变性不匹配，已显式写 `arrayOf<Any?>(...)` /
> `arrayOf<Class<*>>(...)`。**重新打包前必须重传
> `android-jar/JarSpiderPlugin.kt`，并按新脚本改仓库 build.yml 的
> Jar 注入 step（整段替换），确认 stubs 在仓库里是
> `android-jar/stubs/com/github/catvod/...` 没被拍平。**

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
    import pathlib, re, shutil, sys

    KT = pathlib.Path('android/app/src/main/kotlin')
    if not KT.is_dir():
        sys.exit(f'找不到 {KT}（注入必须在 flutter create 之后、build 之前，'
                 '且在 Android job 里）')

    # 1) 定位 android-jar 源目录。build39 失败教训：旧脚本对
    #    (SRC/'stubs').rglob('*.kt') 静默遍历，stubs 没传到预期路径时
    #    一个桩类都不拷也不报错，直到编译才 Unresolved catvod/Path。
    #    现改为：找不到就当场 fail 并列出仓库里实际位置。
    def has_stubs(d):
        return (d / 'JarSpiderPlugin.kt').is_file() and \
            (d / 'stubs/com/github/catvod/utils/Path.kt').is_file()

    SRC = next((d for d in [pathlib.Path('android-jar')] if has_stubs(d)), None)
    if SRC is None:
        found = [f.parent for f in pathlib.Path('.').rglob('JarSpiderPlugin.kt')
                 if 'android/app' not in str(f)]
        SRC = next((d for d in found if has_stubs(d)), None)
        if SRC is None:
            sys.exit('android-jar 源不完整：需要 JarSpiderPlugin.kt + '
                     'stubs/com/github/catvod/{crawler,utils}/*.kt 共 7 个 kt；'
                     f'仓库里 JarSpiderPlugin.kt 实际位置: {found}。'
                     '检查上传时 stubs 子目录有没有被拍平。')
    print('android-jar SRC =', SRC)

    # 2) 显式清单拷贝（不 rglob 猜）：插件包名 com.muown.muown_player
    #    与 applicationId 一致；桩类拷到 com/github/catvod/... 包路径。
    copies = [
        (SRC / 'JarSpiderPlugin.kt',
         KT / 'com/muown/muown_player/JarSpiderPlugin.kt',
         'com.muown.muown_player'),
        (SRC / 'stubs/com/github/catvod/crawler/Spider.kt',
         KT / 'com/github/catvod/crawler/Spider.kt',
         'com.github.catvod.crawler'),
        (SRC / 'stubs/com/github/catvod/crawler/SpiderDebug.kt',
         KT / 'com/github/catvod/crawler/SpiderDebug.kt',
         'com.github.catvod.crawler'),
        (SRC / 'stubs/com/github/catvod/utils/OkHttp.kt',
         KT / 'com/github/catvod/utils/OkHttp.kt',
         'com.github.catvod.utils'),
        (SRC / 'stubs/com/github/catvod/utils/Json.kt',
         KT / 'com/github/catvod/utils/Json.kt',
         'com.github.catvod.utils'),
        (SRC / 'stubs/com/github/catvod/utils/Util.kt',
         KT / 'com/github/catvod/utils/Util.kt',
         'com.github.catvod.utils'),
        (SRC / 'stubs/com/github/catvod/utils/Path.kt',
         KT / 'com/github/catvod/utils/Path.kt',
         'com.github.catvod.utils'),
    ]
    for src, dst, pkg in copies:
        if not src.is_file():
            sys.exit(f'缺源文件: {src}')
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dst)
        # 拷完当场验：文件在、包声明对（防拍平/拷错位再次静默）
        text = dst.read_text()
        if not re.search(rf'^package {re.escape(pkg)}\s*$', text, re.M):
            sys.exit(f'{dst} 包声明不是 {pkg}，人工检查')
        print('copied', src, '->', dst)

    # 3) MainActivity 注册插件（不动父类，PiP/后台音乐的
    #    FlutterFragmentActivity / AudioServiceFragmentActivity 保持原样）。
    #    MainActivity 包名与插件包名不同时补 import，否则同样 Unresolved。
    mains = list(KT.rglob('MainActivity.kt'))
    if not mains:
        sys.exit(f'{KT} 下找不到 MainActivity.kt')
    for kt in mains:
        s = kt.read_text()
        pkg_m = re.search(r'^package ([\w.]+)', s, re.M)
        main_pkg = pkg_m.group(1) if pkg_m else ''
        imports = []
        if 'import io.flutter.embedding.engine.FlutterEngine' not in s:
            imports.append('import io.flutter.embedding.engine.FlutterEngine')
        if main_pkg != 'com.muown.muown_player' and \
                'import com.muown.muown_player.JarSpiderPlugin' not in s:
            imports.append('import com.muown.muown_player.JarSpiderPlugin')
        if imports and pkg_m:
            s = s[:pkg_m.end()] + '\n\n' + '\n'.join(imports) + s[pkg_m.end():]
        if 'JarSpiderPlugin.register' not in s:
            override = (
                '\n    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {\n'
                '        super.configureFlutterEngine(flutterEngine)\n'
                '        JarSpiderPlugin.register(flutterEngine)\n'
                '    }\n'
            )
            s = s.rstrip()
            if s.endswith('}'):
                s = s[:s.rfind('}')] + override + '}\n'
            elif s.endswith('()'):
                s = s + ' {' + override + '}\n'
            else:
                sys.exit('MainActivity 结构异常，人工检查: ' + str(kt))
        kt.write_text(s)
        print('MainActivity patched:', kt, 'package =', main_pkg)

    # 4) build.gradle(.kts) 加 spider 运行时常用依赖（幂等）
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

    # 5) proguard keep（仅 release 开 minify 时生效；不开也无害）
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
    print('Jar 注入完成')
    EOF
```

注意第 4 步5 步：若 release 开了 `minifyEnabled = true`，还要确认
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
