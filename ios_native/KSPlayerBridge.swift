import Flutter
import KSPlayer
import UIKit

/// KSPlayer 内核原生桥（iOS）：Dart 侧 KernelVideoController
/// 经 MethodChannel `sorce/ksplayer/<id>` 控制，画面经
/// UiKitView `sorce/ksplayer_view` 渲染，状态回推 `state`。
/// 注入方式见 KSPlayer注入说明.md。未注入时 Dart 侧收到
/// MissingPluginException，自动切换 MPV/系统内核。
public class KSPlayerBridgePlugin: NSObject, FlutterPlugin {
    private var players: [Int: KSPlayerHostView] = [:]

    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = KSPlayerBridgePlugin()
        registrar.register(
            KSPlayerViewFactory(plugin: instance),
            withId: "sorce/ksplayer_view")
        instance.registrar = registrar
    }

    private weak var registrar: FlutterPluginRegistrar?

    func hostView(id: Int) -> KSPlayerHostView {
        if let existing = players[id] { return existing }
        let view = KSPlayerHostView(id: id)
        players[id] = view
        if let registrar {
            let channel = FlutterMethodChannel(
                name: "sorce/ksplayer/\(id)",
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
                case "play": view.playerLayer?.play(); result(nil)
                case "pause": view.playerLayer?.pause(); result(nil)
                case "seek":
                    let ms = (call.arguments as? [String: Any])?["positionMs"] as? Int ?? 0
                    view.playerLayer?.player.seek(time: TimeInterval(ms) / 1000) { _ in }
                    result(nil)
                case "setVolume":
                    let v = (call.arguments as? [String: Any])?["volume"] as? Double ?? 1
                    view.playerLayer?.player.volume = Float(v)
                    result(nil)
                case "setRate":
                    let r = (call.arguments as? [String: Any])?["rate"] as? Double ?? 1
                    view.playerLayer?.player.playbackRate = Float(r)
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

private class KSPlayerViewFactory: NSObject, FlutterPlatformViewFactory {
    private weak var plugin: KSPlayerBridgePlugin?
    init(plugin: KSPlayerBridgePlugin) { self.plugin = plugin }
    func create(
        withFrame frame: CGRect,
        viewIdentifier viewId: Int64,
        arguments args: Any?
    ) -> FlutterPlatformView {
        let id = (args as? [String: Any])?["id"] as? Int ?? 0
        return plugin?.hostView(id: id) ?? KSPlayerHostView(id: id)
    }
    func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
        FlutterStandardMessageCodec.sharedInstance()
    }
}

private class KSPlayerHostView: NSObject, FlutterPlatformView, KSPlayerLayerDelegate {
    private let container = UIView()
    var channel: FlutterMethodChannel?
    var playerLayer: KSPlayerLayer?
    private var durationMs = 0
    private var positionMs = 0
    private var isPlaying = false
    private var isBuffering = true
    private var isInitialized = false

    init(id: Int) {
        super.init()
        container.backgroundColor = .black
    }

    func view() -> UIView { container }

    func open(url: String, headers: [String: String], isFile: Bool) {
        shutdown()
        let options = KSOptions()
        // 默认 iPhone UA（云盘 CDN 对陌生 UA 不友好），
        // 调用方 headers 覆盖同名项
        var merged = ["User-Agent":
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
            + "Version/17.0 Mobile/15E148 Safari/604.1"]
        for (k, v) in headers { merged[k] = v }
        options.appendHeader(merged)
        // AVPlayer 解不了的格式自动落 FFmpeg（KSMEPlayer）
        KSOptions.secondPlayerType = KSMEPlayer.self
        let target: URL? = isFile
            ? URL(fileURLWithPath: URL(string: url)?.path ?? url)
            : URL(string: url)
        guard let target else {
            push(error: "KSPlayer 地址无效")
            return
        }
        let layer = KSPlayerLayer(url: target, options: options)
        layer.delegate = self
        layer.frame = container.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        container.layer.addSublayer(layer)
        playerLayer = layer
        layer.prepareToPlay()
    }

    func shutdown() {
        playerLayer?.shutdown()
        playerLayer?.removeFromSuperlayer()
        playerLayer = nil
    }

    private func push(error: String? = nil) {
        let size = playerLayer?.player.naturalSize ?? .zero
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

    // MARK: KSPlayerLayerDelegate
    func player(layer: KSPlayerLayer, state: KSPlayerState) {
        switch state {
        case .readyToPlay, .bufferFinished:
            isInitialized = true
            isBuffering = false
        case .buffering, .preparing:
            isBuffering = true
        case .playedToTheEnd:
            isPlaying = false
            positionMs = durationMs
        case .error:
            push(error: "KSPlayer 播放失败")
            return
        default:
            break
        }
        isPlaying = layer.player.isPlaying
        push()
    }

    func player(layer: KSPlayerLayer, currentTime: TimeInterval, totalTime: TimeInterval) {
        positionMs = Int(currentTime * 1000)
        durationMs = Int(totalTime * 1000)
        if durationMs > 0 { isInitialized = true }
        isPlaying = layer.player.isPlaying
        push()
    }

    func player(layer: KSPlayerLayer, finish error: Error?) {
        if let error {
            push(error: "KSPlayer 播放失败：\(error.localizedDescription)")
        } else {
            isPlaying = false
            positionMs = durationMs
            push()
        }
    }
}
