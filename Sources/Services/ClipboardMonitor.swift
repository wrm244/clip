import AppKit
import Foundation
import os

/// 轮询系统剪贴板。macOS 没有剪贴板变更通知，只能比较 changeCount；
/// 0.4s 的间隔加上 0.2s 的容差，空闲时几乎不占 CPU。
@MainActor
final class ClipboardMonitor {
    private var timer: Timer?
    private var lastChangeCount: Int
    /// 最近一个「非 Clip」的前台应用。
    ///
    /// 面板弹出 / 设置窗激活时前台应用是 Clip 自己，但内容往往正是用户刚从原应用
    /// 复制、随后立刻呼出面板的。采集时若发现前台是 Clip，就用这个值标注来源，
    /// 避免把来源记成 Clip 自己。
    private var lastExternalApp: NSRunningApplication?
    /// 采集任务队列。多个 changeCount 事件必须按观察到顺序提交，否则两个内容的
    /// 哈希任务完成顺序不同，会让旧内容反而成为“最近使用”。
    private var ingestTask: Task<Void, Never>?
    private var ingestGeneration: UInt64 = 0
    private let store: ClipStore
    private let settings: ClipSettings

    init(store: ClipStore, settings: ClipSettings) {
        self.store = store
        self.settings = settings
        lastChangeCount = NSPasteboard.general.changeCount
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            lastExternalApp = front
        }
    }

    func start() {
        guard timer == nil else { return }
        // 不在这里重置 `lastChangeCount`：`start()` 是在 `store.load()` 之后调用的，
        // 历史越大这个窗口越长；如果此刻把当前值记成「已处理」，用户在这段时间里
        // 复制的东西就会被当成没有变化而永远漏采。`init` 里已经拍过一次快照，
        // 从那时到现在的内容变化就该补采。
        // 用未调度的 Timer 再手动加入 .common 模式：
        // 之前是 scheduledTimer（已加入 .default）又 add(.common)，同一个定时器
        // 被登记两次；改为只登记一次，意图也更清楚（.common 能在菜单追踪 /
        // 滚动时继续触发）。
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// 等待已经排队的采集任务结束（退出前调用）。
    /// 不取消任务：最后一个剪贴板内容可能还在后台做哈希或图片转码，取消会把
    /// 用户刚复制的内容直接丢掉。
    func drain() async {
        while true {
            let generation = ingestGeneration
            guard let task = ingestTask else { return }
            await task.value
            if ingestGeneration == generation { return }
        }
    }

    private func poll() {
        // 每轮都记一下最近的非 Clip 前台应用（轮询很便宜，只是读一个属性）。
        // 不能用 `clipIsFrontmost` 来推迟采集：那是「自己写的」的过时假设，真正的
        // 自写内容已经由粘贴板 marker 排除；而「复制后马上按热键呼出面板」时
        // Clip 会在下一次轮询前变成前台应用，旧逻辑会把这次外部复制推迟 25 轮
        //（约 10 秒）才采集，期间面板里看不到刚复制的内容，甚至会被之后的粘贴动作
        // 覆盖掉，表现为「有时候复制了但没记上」。
        let frontmost = NSWorkspace.shared.frontmostApplication
        let clipIsFrontmost = frontmost?.bundleIdentifier == Bundle.main.bundleIdentifier
        if !clipIsFrontmost, let frontmost {
            lastExternalApp = frontmost
        }

        let pasteboard = NSPasteboard.general
        let changeCount = pasteboard.changeCount
        guard changeCount != lastChangeCount else { return }

        // 只认本次启动生成的令牌，别人打上同名类型不算（否则采集可被任意压制）。
        let hasMarker = PasteboardReader.hasOwnMarker(pasteboard)
        let concealed = settings.ignoreConcealed && PasteboardReader.isConcealed(pasteboard)

        if !settings.isMonitoringEnabled {
            lastChangeCount = changeCount
            return
        }
        if hasMarker {
            lastChangeCount = changeCount
            Log.monitor.debug("内容来自 Clip 自身的粘贴动作，已跳过")
            return
        }
        if concealed {
            lastChangeCount = changeCount
            Log.monitor.debug("剪贴板内容被标记为敏感 / 临时，已跳过")
            return
        }
        let sourceApp = clipIsFrontmost ? lastExternalApp : frontmost
        guard let draft = PasteboardReader.read(
            pasteboard,
            maxItemBytes: settings.maxItemBytes,
            sourceApp: sourceApp
        ) else {
            lastChangeCount = changeCount
            Log.monitor.debug("剪贴板内容无法识别，已跳过")
            return
        }
        lastChangeCount = changeCount
        Log.monitor.debug("采集到 \(draft.kind.rawValue, privacy: .public) 内容，\(draft.byteCount) 字节")
        enqueueIngest(draft)
    }

    /// 将采集串行成一条链：哈希/图片转码可以并行准备，但真正进入 store
    /// 的顺序必须和 poll 观察到的顺序一致。
    private func enqueueIngest(_ draft: ClipDraft) {
        let previous = ingestTask
        ingestGeneration &+= 1
        let generation = ingestGeneration
        ingestTask = Task { @MainActor [weak self] in
            // 先等上一笔完全提交，避免两条内容互相覆盖/乱序 bump。
            await previous?.value
            guard !Task.isCancelled, let self else { return }
            // 哈希是 O(内容长度) 的。传值 draft 到 detached task，避免占用主线程。
            let finalized = await Task.detached(priority: .utility) {
                PasteboardReader.finalizeHash(draft)
            }.value
            guard !Task.isCancelled else { return }
            await self.store.ingest(finalized)
            // 只有队尾任务可以清空引用；否则会把后来排入的任务误置 nil。
            if self.ingestGeneration == generation {
                self.ingestTask = nil
            }
        }
    }
}
