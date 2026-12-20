import AetherEngine
import Combine
import Flutter
import UIKit

/// AetherEngine 内核原生桥（iOS 17.4+）：Dart 侧
/// KernelVideoController 经 MethodChannel `sorce/aether/<id>`
/// 控制，画面经 UiKitView `sorce/aether_view` 渲染，状态回推
/// `state`（与 KSPlayer 桥同协议）。注入方式见
/// AetherEngine注入说明.md。未注入时 Dart 侧收到
/// MissingPluginException，自动切换 MPV/系统内核。
/// 引擎按官方要求全 App 单例复用。
public class AetherEngineBridgePlugin: NSObject, FlutterPlugin {
    private var players: [Int: AetherHostView] = [:]
    private weak var registrar: FlutterPluginRegistrar?

    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = AetherEngineBridgePlugin()
        registrar.register(
            AetherViewFactory(plugin: instance),
            withId: "sorce/aether_view")
        instance.registrar = registrar
    }

    func hostView(id: Int) -> AetherHostView {
        if let existing = players[id] { return existing }
        let view = AetherHostView(id: id)
        players[id] = view
        if let registrar {
            let channel = FlutterMethodChannel(
                name: "sorce/aether/\(id)",
                binaryMessenger: registrar.messenger())
            view.channel = channel
            channel.setMethodCallHandler { [weak self, weak view] call, result in
                guard let view else { result(nil); return }
                switch call.method {
                case "open":
                    let args = call.arguments as? [String: Any] ?? [:]
                    view.open(
                        url: args["url"] as? String ?? "",
                        headers: args["headers"] as? [String: String] ?? [:],
                        isFile: args["isFile"] as? Bool ?? false)
                    result(nil)
                case "play": view.engine?.play(); result(nil)
                case "pause": view.engine?.pause(); result(nil)
                case "seek":
                    let ms = (call.arguments as? [String: Any])?["positionMs"] as? Int ?? 0
                    Task { await view.engine?.seek(to: TimeInterval(ms) / 1000) }
                    result(nil)
                case "setVolume":
                    let v = (call.arguments as? [String: Any])?["volume"] as? Double ?? 1
                    view.engine?.volume = Float(v)
                    result(nil)
                case "setRate":
                    // 官方上限：视频 2x（setRate 内部钳制）
                    let r = (call.arguments as? [String: Any])?["rate"] as? Double ?? 1
                    view.engine?.setRate(r)
                    result(nil)
                case "dispose":
                    view.shutdown()
                    self?.players.removeValue(forKey: id)
                    result(nil)
                default:
                    result(FlutterMethodNotImplemented)
                }
            }
        }
        return view
    }
}

private class AetherViewFactory: NSObject, FlutterPlatformViewFactory {
    private weak var plugin: AetherEngineBridgePlugin?
    init(plugin: AetherEngineBridgePlugin) { self.plugin = plugin }
    func create(
        withFrame frame: CGRect,
        viewIdentifier viewId: Int64,
        arguments args: Any?
    ) -> FlutterPlatformView {
        let id = (args as? [String: Any])?["id"] as? Int ?? 0
        return plugin?.hostView(id: id) ?? AetherHostView(id: id)
    }
    func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
        FlutterStandardMessageCodec.sharedInstance()
    }
}

private class AetherHostView: NSObject, FlutterPlatformView {
    private let container = UIView()
    var channel: FlutterMethodChannel?
    private(set) var engine: AetherEngine?
    private var cancellables: Set<AnyCancellable> = []
    private var durationMs = 0
    private var positionMs = 0
    private var isPlaying = false
    private var isBuffering = true
    private var isInitialized = false

    private static var sharedEngine: AetherEngine?

    init(id: Int) {
        super.init()
        container.backgroundColor = .black
    }

    func view() -> UIView { container }

    func open(url: String, headers: [String: String], isFile: Bool) {
        guard #available(iOS 17.4, *) else {
            push(error: "AetherEngine 内核需 iOS 17.4 以上，已自动切换其他内核")
            return
        }
        shutdown()
        let target: URL? = isFile
            ? URL(fileURLWithPath: URL(string: url)?.path ?? url)
            : URL(string: url)
        guard let target else {
            push(error: "AetherEngine 地址无效")
            return
        }
        do {
            let engine: AetherEngine
            if let shared = Self.sharedEngine {
                engine = shared
            } else {
                engine = try AetherEngine()
                Self.sharedEngine = engine
            }
            self.engine = engine
            let surface = AetherPlayerView()
            surface.frame = container.bounds
            surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(surface)
            engine.bind(view: surface)
            engine.$state
                .receive(on: DispatchQueue.main)
                .sink { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .playing:
                        isPlaying = true
                        isBuffering = false
                        isInitialized = true
                    case .paused:
                        isPlaying = false
                        isBuffering = false
                        isInitialized = true
                    case .loading, .seeking:
                        isBuffering = true
                    case .ended:
                        isPlaying = false
                        positionMs = durationMs
                    case .error(let message):
                        push(error: "AetherEngine 播放失败：\(message)")
                        return
                    case .idle:
                        break
                    @unknown default:
                        break
                    }
                    push()
                }
                .store(in: &cancellables)
            engine.$duration
                .receive(on: DispatchQueue.main)
                .sink { [weak self] duration in
                    guard let self else { return }
                    durationMs = Int(duration * 1000)
                    if durationMs > 0 { isInitialized = true }
                    push()
                }
                .store(in: &cancellables)
            engine.clock.$currentTime
                .receive(on: DispatchQueue.main)
                .sink { [weak self] time in
                    guard let self else { return }
                    positionMs = Int(time * 1000)
                    push()
                }
                .store(in: &cancellables)
            Task { [weak self] in
                do {
                    try await engine.load(
                        url: target,
                        options: LoadOptions(
                            httpHeaders: headers,
                            autoplay: false))
                    self?.isInitialized = true
                    self?.isBuffering = false
                    self?.push()
                } catch is CancellationError {
                    // 被更新的 load 替换，不是失败
                } catch {
                    self?.push(
                        error: "AetherEngine 播放失败：\(error.localizedDescription)")
                }
            }
        } catch {
            push(error: "AetherEngine 初始化失败：\(error.localizedDescription)")
        }
    }

    func shutdown() {
        cancellables.removeAll()
        engine?.stop()
        container.subviews.forEach { $0.removeFromSuperview() }
        isPlaying = false
        isInitialized = false
        durationMs = 0
        positionMs = 0
    }

    private func push(error: String? = nil) {
        // 原生路径可从 AVPlayerItem 拿画面尺寸；软件路径拿不到给 0，
        // Dart 侧按 16:9 兜底（竖屏软件路径比例可能不对，待真机看）
        let size = engine?.currentAVPlayer?.currentItem?.presentationSize
            ?? .zero
        channel?.invokeMethod("state", arguments: [
            "durationMs": durationMs,
            "positionMs": positionMs,
            "isPlaying": isPlaying,
            "isBuffering": isBuffering,
            "isInitialized": isInitialized,
            "width": Double(size.width),
            "height": Double(size.height),
            "error": error as Any,
        ])
    }
}
