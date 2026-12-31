import Foundation
import Network

/// Observes the phone's CarPlay control service. Discovery is diagnostic until a
/// service can be matched to the intended phone; never triggers unrelated peers.
final class CarPlayControlBrowser {
    private var browser: NWBrowser?
    private var generation = 0
    private var rebuilds = 0
    var onLog: ((String) -> Void)?
    func start() {
        stop()
        generation += 1
        rebuilds = 0
        launch(generation: generation)
    }
    private func launch(generation run: Int) {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_carplay-ctrl._tcp", domain: nil), using: .tcp)
        self.browser = browser
        browser.stateUpdateHandler = { [weak self] state in
            guard let self, self.generation == run else { return }
            switch state {
            case .ready:
                self.rebuilds = 0
            case .failed(let error):
                // 发现失败 / -65569 只原地重建发现，不影响 CarPlay 会话。
                self.rebuilds += 1
                self.onLog?(CWL("CarPlay 控制服务发现失败：{1}；原地重建发现（第 {2} 次）",
                                [String(describing: error.localizedDescription),
                                 String(describing: self.rebuilds)]))
                browser.cancel()
                guard self.rebuilds <= 10 else { return }
                let delay = min(0.5 * Double(self.rebuilds), 3.0)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.generation == run, self.browser === browser else { return }
                    self.launch(generation: run)
                }
            default: break
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.onLog?(CWL("发现 {1} 个 CarPlay 控制服务", [String(describing: results.count)]))
            for result in results { self?.onLog?(CWL("CarPlay 控制端点：{1}", [String(describing: result.endpoint)])) }
        }
        browser.start(queue: .main)
    }
    func stop() { generation += 1; browser?.cancel(); browser = nil }
}
