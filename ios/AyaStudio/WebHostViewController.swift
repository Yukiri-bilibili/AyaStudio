import UIKit
import WebKit
import UniformTypeIdentifiers

/// 唯一的界面：一个全屏 WKWebView + 一个悬浮菜单。
///
/// 职责：
///   1. 起本地 HTTP 源（LocalHTTPServer），拿到带 COOP/COEP 的 URL 再加载页面；
///   2. 注入 ios-shim.js（指针锁垫片 + 虚拟鼠标 + 桌面档）；
///   3. 桥接文件：网页里的 Blob 下载 → 原生保存/分享；文档选择器 → AyaStudio.openPlace；
///   4. 悬浮菜单：打开工程、重载、切虚拟鼠标、切桌面/移动档。
final class WebHostViewController: UIViewController {

    // MARK: - 状态

    private var webView: WKWebView!
    private var server: LocalHTTPServer?
    private var shimSource = ""

    private let placesDirectory: URL
    private let downloadsDirectory: URL

    private var pendingFiles: [String: PendingFile] = [:]
    private var downloadDestinations: [ObjectIdentifier: URL] = [:]

    private var menuButton: UIButton!
    private var bootLabel: UILabel!
    private var hideMenuWorkItem: DispatchWorkItem?

    private struct PendingFile {
        let name: String
        let total: Int
        var received: Int
        let handle: FileHandle
        let url: URL
    }

    // MARK: - 初始化

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        placesDirectory = documents.appendingPathComponent("Places", isDirectory: true)
        downloadsDirectory = documents.appendingPathComponent("Downloads", isDirectory: true)
        super.init(nibName: nil, bundle: nil)
        try? FileManager.default.createDirectory(at: placesDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - 生命周期

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        shimSource = Self.loadShim()
        configureWebView()

        bootLabel = UILabel()
        bootLabel.text = "正在启动本地运行时…"
        bootLabel.textColor = UIColor(white: 0.65, alpha: 1)
        bootLabel.font = .systemFont(ofSize: 13, weight: .medium)
        bootLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bootLabel)
        NSLayoutConstraint.activate([
            bootLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            bootLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])

        configureMenuButton()
        startServer()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        webView.becomeFirstResponder()
        scheduleMenuAutoHide()
    }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .allButUpsideDown }
    override var canBecomeFirstResponder: Bool { true }

    // MARK: - WebView

    private func configureWebView() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()            // Cache Storage 里要存 300MB+ 的运行时
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.userContentController.add(self, name: "ayastudio")

        if !shimSource.isEmpty {
            // atDocumentStart：必须早于页面自己的脚本，matchMedia 补丁才生效
            let script = WKUserScript(source: shimSource,
                                      injectionTime: .atDocumentStart,
                                      forMainFrameOnly: true)
            config.userContentController.addUserScript(script)
        }

        webView = WKWebView(frame: .zero, configuration: config)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.isOpaque = true
        webView.backgroundColor = .black
        webView.scrollView.bounces = false
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.maximumZoomScale = 1
        webView.scrollView.minimumZoomScale = 1

        view.insertSubview(webView, at: 0)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    private func startServer() {
        guard let webRoot = Bundle.main.url(forResource: "Web", withExtension: nil) else {
            bootLabel.text = "资源缺失：App 内没有 Web 目录"
            return
        }
        let server = LocalHTTPServer(root: webRoot,
                                     userDirectory: placesDirectory,
                                     injectScript: shimSource)
        self.server = server
        server.start { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                guard let url = server.baseURL else { return }
                self.bootLabel.text = nil
                self.webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60))
            case .failure(let error):
                self.bootLabel.text = "本地服务器启动失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - 悬浮菜单

    private func configureMenuButton() {
        menuButton = UIButton(type: .system)
        menuButton.translatesAutoresizingMaskIntoConstraints = false
        let symbol = UIImage(systemName: "ellipsis.circle.fill",
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: 26, weight: .medium))
        menuButton.setImage(symbol, for: .normal)
        menuButton.tintColor = UIColor(white: 1, alpha: 0.55)
        menuButton.showsMenuAsPrimaryAction = true
        menuButton.menu = buildMenu()
        menuButton.alpha = 0.4
        view.addSubview(menuButton)
        NSLayoutConstraint.activate([
            menuButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 10),
            menuButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
            menuButton.widthAnchor.constraint(equalToConstant: 44),
            menuButton.heightAnchor.constraint(equalToConstant: 44)
        ])
    }

    private func buildMenu() -> UIMenu {
        let open = UIAction(title: "打开工程 (.rbxl / .rbxlx)", image: UIImage(systemName: "folder")) { [weak self] _ in
            self?.presentDocumentPicker()
        }
        let reload = UIAction(title: "重新加载 Studio", image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
            self?.webView.reload()
        }
        let mouse = UIAction(title: "切换 虚拟鼠标 / 直触", image: UIImage(systemName: "computermouse")) { [weak self] _ in
            self?.toggleVirtualMouse()
        }
        let desk = UIAction(title: "切换 桌面 / 移动 界面档", image: UIImage(systemName: "rectangle.on.rectangle")) { [weak self] _ in
            self?.toggleDesktopProfile()
        }
        let about = UIAction(title: "关于与已知限制", image: UIImage(systemName: "info.circle")) { [weak self] _ in
            self?.presentAbout()
        }
        return UIMenu(title: "Aya Studio", children: [open, reload, mouse, desk, about])
    }

    private func scheduleMenuAutoHide() {
        hideMenuWorkItem?.cancel()
        menuButton.alpha = 0.4
        let item = DispatchWorkItem { [weak self] in
            UIView.animate(withDuration: 0.4) { self?.menuButton.alpha = 0.12 }
        }
        hideMenuWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: item)
    }

    private func toggleVirtualMouse() {
        webView.evaluateJavaScript("""
        (function(){
          var api = window.__ayaIOS;
          if (!api || !api.vm) return 'none';
          var on = !(api.vm.state && api.vm.state.enabled);
          api.setVirtualMouse(on);
          return on ? 'on' : 'off';
        })();
        """) { _, _ in }
    }

    private func toggleDesktopProfile() {
        webView.evaluateJavaScript("window.__ayaIOS && window.__ayaIOS.setDesktopProfile(!window.__ayaIOS.desktop);")
    }

    private func presentAbout() {
        let alert = UIAlertController(
            title: "Aya Studio on iOS",
            message: """
            这是 Aya Studio（Roblox Studio 2016 的 WASM 移植）的 iOS 外壳，不是官方 App。

            · 相机旋转：按住「右键」后拖动（指针锁由垫片模拟）
            · 虚拟鼠标：屏幕右侧按钮切换 鼠标/触摸
            · 外接键鼠：蓝牙键盘直接可用，鼠标触发悬停与右键
            · 内存：运行时约需 1.2–2GB，建议 8GB 内存的 iPad；iPhone 可能被系统回收
            """,
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }

    // MARK: - 打开工程

    private func presentDocumentPicker() {
        var types: [UTType] = [.data]
        for ext in ["rbxl", "rbxlx"] {
            if let type = UTType(filenameExtension: ext) { types.append(type) }
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = self
        present(picker, animated: true)
    }

    private func openPlace(at url: URL) {
        let name = url.lastPathComponent
        let target = placesDirectory.appendingPathComponent(name)
        do {
            if FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.removeItem(at: target)
            }
            try FileManager.default.copyItem(at: url, to: target)
        } catch {
            presentToast("导入失败：\(error.localizedDescription)")
            return
        }

        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        let js = """
        (function(){
          var name = '\(name.replacingOccurrences(of: "'", with: "\\'"))';
          var url = '/user/\(encoded)';
          var tries = 0;
          function go(){
            var api = window.AyaStudio;
            if (api && api.isReady && api.isReady()) {
              api.openPlace(url, { name: name }).catch(function(e){
                console.error('[iOS] openPlace failed', e);
              });
              return;
            }
            if (tries++ < 600) setTimeout(go, 500);
          }
          go();
        })();
        """
        webView.evaluateJavaScript(js) { [weak self] _, error in
            if let error {
                self?.presentToast("注入失败：\(error.localizedDescription)")
            } else {
                self?.presentToast("正在打开 \(name)…")
            }
        }
    }

    // MARK: - 保存下载

    private func beginFile(id: String, name: String, total: Int) {
        let safeName = name.replacingOccurrences(of: "/", with: "_")
        var target = downloadsDirectory.appendingPathComponent(safeName)
        var index = 1
        while FileManager.default.fileExists(atPath: target.path) {
            let base = (safeName as NSString).deletingPathExtension
            let ext = (safeName as NSString).pathExtension
            let candidate = ext.isEmpty ? "\(base)-\(index)" : "\(base)-\(index).\(ext)"
            target = downloadsDirectory.appendingPathComponent(candidate)
            index += 1
        }
        FileManager.default.createFile(atPath: target.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: target) else { return }
        pendingFiles[id] = PendingFile(name: target.lastPathComponent, total: total, received: 0, handle: handle, url: target)
    }

    private func appendChunk(id: String, base64: String) {
        guard var pending = pendingFiles[id], let data = Data(base64Encoded: base64) else { return }
        try? pending.handle.write(contentsOf: data)
        pending.received += 1
        pendingFiles[id] = pending
        if pending.received >= pending.total {
            try? pending.handle.close()
            pendingFiles.removeValue(forKey: id)
            presentShareSheet(for: pending.url)
        }
    }

    private func presentShareSheet(for url: URL) {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.sourceView = menuButton
            popover.sourceRect = menuButton.bounds
        }
        present(controller, animated: true)
    }

    private func presentToast(_ text: String) {
        let label = UILabel()
        label.text = text
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.backgroundColor = UIColor(white: 0.1, alpha: 0.85)
        label.textAlignment = .center
        label.numberOfLines = 0
        label.layer.cornerRadius = 12
        label.clipsToBounds = true
        label.alpha = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -28),
            label.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.7)
        ])
        UIView.animate(withDuration: 0.2) { label.alpha = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            UIView.animate(withDuration: 0.35, animations: { label.alpha = 0 }) { _ in label.removeFromSuperview() }
        }
    }

    // MARK: - 工具

    private static func loadShim() -> String {
        if let url = Bundle.main.url(forResource: "ios-shim", withExtension: "js", subdirectory: "Web/inject"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        if let url = Bundle.main.url(forResource: "ios-shim", withExtension: "js"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        return ""
    }
}

// MARK: - WKScriptMessageHandler

extension WebHostViewController: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let payload = message.body as? [String: Any],
              let type = payload["type"] as? String else { return }

        switch type {
        case "fileStart":
            guard let id = payload["id"] as? String,
                  let name = payload["name"] as? String,
                  let total = payload["total"] as? Int else { return }
            beginFile(id: id, name: name, total: total)
        case "fileChunk":
            guard let id = payload["id"] as? String,
                  let data = payload["data"] as? String else { return }
            appendChunk(id: id, base64: data)
        case "log":
            print("[js] \((payload["level"] as? String) ?? "log"): \((payload["message"] as? String) ?? "")")
        default:
            break
        }
    }
}

// MARK: - WKNavigationDelegate

extension WebHostViewController: WKNavigationDelegate {

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 preferences: WKWebpagePreferences,
                 decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download, preferences)
            return
        }
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow, preferences)
            return
        }
        if url.scheme == "http", url.host == "127.0.0.1" {
            decisionHandler(.allow, preferences)
            return
        }
        if url.scheme == "about" || url.scheme == "blob" || url.scheme == "data" {
            decisionHandler(.allow, preferences)
            return
        }
        UIApplication.shared.open(url)
        decisionHandler(.cancel, preferences)
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if !navigationResponse.canShowMIMEType {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.becomeFirstResponder()
        scheduleMenuAutoHide()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        presentToast("加载失败：\(error.localizedDescription)")
    }
}

// MARK: - WKUIDelegate

extension WebHostViewController: WKUIDelegate {

    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            completionHandler(alert.textFields?.first?.text)
        })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }
}

// MARK: - UIDocumentPickerDelegate

extension WebHostViewController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        openPlace(at: url)
    }
}

// MARK: - WKDownloadDelegate

extension WebHostViewController: WKDownloadDelegate {

    func download(_ download: WKDownload,
                  decideDestinationUsing response: URLResponse,
                  suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        var target = downloadsDirectory.appendingPathComponent(suggestedFilename)
        var index = 1
        while FileManager.default.fileExists(atPath: target.path) {
            let base = (suggestedFilename as NSString).deletingPathExtension
            let ext = (suggestedFilename as NSString).pathExtension
            let candidate = ext.isEmpty ? "\(base)-\(index)" : "\(base)-\(index).\(ext)"
            target = downloadsDirectory.appendingPathComponent(candidate)
            index += 1
        }
        downloadDestinations[ObjectIdentifier(download)] = target
        completionHandler(target)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let url = downloadDestinations.removeValue(forKey: ObjectIdentifier(download)) else { return }
        presentShareSheet(for: url)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloadDestinations.removeValue(forKey: ObjectIdentifier(download))
        presentToast("下载失败：\(error.localizedDescription)")
    }
}
