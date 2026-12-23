import AppKit
import SwiftUI

/// 快速呼出面板的根视图。
///
/// 排版遵循 Apple HIG：
/// - 8pt 网格、统一间距，元素对齐便于快速扫视
/// - 内容层不使用 Liquid Glass（玻璃只留给面板本身和临时提示条）
/// - 行内容简短，避免过高的行
struct ClipPanelView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(ClipStore.self) private var store
    @Environment(ClipSettings.self) private var settings

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @FocusState private var searchFocused: Bool
    /// 在途的「延迟夺焦」任务：重复触发时只留最新的那个。
    @State private var focusTask: Task<Void, Never>?

    /// 展开进度：0 = 完全收起，1 = 完全展开。
    ///
    /// 刻意从**窗口的实际宽度**反推，而不是直接读 `store.previewVisible`：
    /// 展开 / 收起时窗口是逐帧变宽的，内容如果一步到位，动画期间就会比窗口宽
    /// （右边被裁掉）或者比窗口窄（右边露出空白），也就是旧版那种「列表回弹」。
    /// 由宽度反推之后，内容的每一帧都正好等于窗口宽度，两边不需要各自对齐动画参数。
    private func previewProgress(width: CGFloat) -> CGFloat {
        PanelMetrics.previewProgress(windowWidth: width, listWidth: settings.panelWidth)
    }

    /// 宽度不够时分类只显示图标。按展开后的列表宽度判断，
    /// 免得展开动画中途在两种排布之间跳一下。
    private var isCompact: Bool {
        PanelMetrics.expandedListWidth(listWidth: settings.panelWidth) < 620
    }

    var body: some View {
        // 窗口高度由设定固定，只有展开预览时宽度会变；
        // GeometryReader 拿到的就是窗口内容的实时尺寸，展开进度由它算出来。
        GeometryReader { proxy in
            panelBody(width: proxy.size.width)
        }
    }

    private func panelBody(width: CGFloat) -> some View {
        let progress = previewProgress(width: width)
        return VStack(spacing: 0) {
            header
            separator
            HStack(spacing: 0) {
                // 列表宽度随进度从 settings.panelWidth 长到 minListWidth
                // （只有把面板设得比 minListWidth 还窄时才会真的变宽）。
                list
                    .frame(width: PanelMetrics.listWidth(at: progress, listWidth: settings.panelWidth))
                if progress > 0 {
                    // 分隔线会吃掉「窗口宽度 − 列表 − 预览」的余量，正好是 progress（0→1pt），
                    // 于是整行内容每一帧都严丝合缝地等于窗口宽度，不会挤出空白或错位。
                    separator
                    previewPane(progress: progress)
                }
            }
            .frame(maxHeight: .infinity)
            separator
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 动画只挂在提示条自己身上；根视图上没有任何动画修饰符，
        // 避免列表/滚动的布局变化被顺带动画化。
        .overlay(alignment: .bottom) {
            toastLayer
                .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: store.toast)
        }
        .onChange(of: coordinator.panel.isVisible) { _, visible in
            if visible { focusSearch() }
        }
        .onAppear { focusSearch() }
    }

    /// 右侧预览窗格。内容固定 previewWidth 宽、靠左对齐，进度只决定「露出多少」：
    /// 这样展开过程中文字不会重排，窗格也不会被拉伸变形。
    private func previewPane(progress: CGFloat) -> some View {
        PreviewPane(item: store.selectedItem)
            .frame(width: PanelMetrics.previewWidth * progress, alignment: .topLeading)
            .clipped()
            // 刚露头那一小条边缘很硬，配一点淡入会柔和很多。
            .opacity(min(1, progress * 1.5))
    }

    private var separator: some View { ClipSeparator() }

    // MARK: 头部（搜索 + 分类）

    private var header: some View {
        VStack(spacing: PanelMetrics.headerSpacing) {
            searchField
            filterRow
        }
        .padding(.horizontal, PanelMetrics.padding)
        .padding(.top, PanelMetrics.padding)
        .padding(.bottom, PanelMetrics.headerSpacing)
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            ZStack(alignment: .leading) {
                // 占位文字自己画，不用 TextField 自带的：
                // AppKit 的占位色是在绘制时按"当前外观"取的，而玻璃容器会跟着背后内容
                // 自适应翻转明暗，于是这行字会在黑白之间来回跳。
                // 换成 SwiftUI 的 Text 走环境语义色，就和左边的放大镜图标同一套渲染，稳定。
                if store.searchText.isEmpty {
                    Text(L("搜索剪贴板历史"))
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .allowsHitTesting(false)
                }
                TextField("", text: Bindable(store).searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($searchFocused)
                    .accessibilityLabel(L("搜索剪贴板历史"))
            }
            if !store.searchText.isEmpty {
                Button {
                    store.searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
        }
        .padding(.horizontal, 9)
        .frame(height: PanelMetrics.searchHeight)
        .background(
            RoundedRectangle(cornerRadius: PanelMetrics.searchRadius, style: .continuous)
                .fill(Color.primary.opacity(0.07))
        )
    }

    private var filterRow: some View {
        HStack(spacing: 0) {
            // 液态玻璃放在 GlassEffectContainer 里才会正确采样；
            // 融合距离 (3pt) 远小于药丸间距 (8pt)，所以它们不会粘成一团。
            GlassEffectContainer(spacing: PanelMetrics.glassBlendSpacing) {
                HStack(spacing: PanelMetrics.chipSpacing) {
                    ForEach(ClipFilter.allCases) { filter in
                        FilterChip(
                            filter: filter,
                            count: store.filterCounts[filter] ?? 0,
                            isSelected: store.filter == filter,
                            compact: isCompact
                        ) {
                            store.filter = filter
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: 列表

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: PanelMetrics.listRowSpacing) {
                    ForEach(store.visibleItems) { item in
                        ClipRowView(
                            item: item,
                            isSelected: item.id == store.selectedID,
                            showSource: settings.showSourceApp,
                            rowHeight: settings.density.rowHeight
                        )
                        .id(item.id)
                    }
                }
                .padding(.horizontal, PanelMetrics.listPadding)
                .padding(.vertical, PanelMetrics.listPadding)
            }
            // 观察「滚动请求」而不是 selectedID：鼠标点击某行只更新选中态，
            // 绝不能滚动列表——否则行会在鼠标下方移位，接下来的点击就落到别的条目上。
            // 键盘导航 / 程序化定位（选首项、搜索后选中项失效等）才会递增这个计数。
            .onChange(of: store.selectionScrollRequest) { _, _ in
                guard let id = store.selectedID else { return }
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.15)) {
                    // anchor 传 nil：选中行已经可见时不做任何滚动，只有离屏时才滚最小距离。
                    proxy.scrollTo(id, anchor: nil)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if store.visibleItems.isEmpty {
                emptyState
            }
        }
    }

    private var emptyState: some View {
        let searching = !store.searchText.trimmingCharacters(in: .whitespaces).isEmpty
        return EmptyHint(
            title: searching ? L("没有匹配的结果") : L("暂无剪贴板历史"),
            message: searching ? L("换个关键词试试") : L("复制任意内容后，它会出现在这里"),
            symbol: searching ? "magnifyingglass" : "clipboard"
        )
    }

    // MARK: 底部状态栏

    private var footer: some View {
        HStack(spacing: 10) {
            Text(L("%ld 项", store.visibleItems.count))
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)

            Button {
                settings.isMonitoringEnabled.toggle()
            } label: {
                Image(systemName: settings.isMonitoringEnabled ? "pause.circle" : "play.circle.fill")
                    .font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .foregroundStyle(settings.isMonitoringEnabled ? Color.secondary : Color.orange)
            .help(settings.isMonitoringEnabled ? L("暂停记录") : L("继续记录"))

            // 没授权时一直显示，用户点一下就能去系统设置，不会"按了回车没反应"。
            if settings.autoPaste, !coordinator.paste.isTrusted {
                Button {
                    coordinator.paste.requestAccess()
                } label: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .foregroundStyle(.orange)
                .help(L("自动粘贴需要辅助功能权限，点此授权"))
            }

            Spacer(minLength: 6)

            KeyHint(keys: "↵", label: L("粘贴"))
            if isCompact {
                KeyHint(keys: "esc", label: L("关闭"))
                KeyHint(keys: "→", label: L("展开预览"))
            } else {
                KeyHint(keys: "⌥↵", label: L("纯文本"))
                KeyHint(keys: "→", label: L("展开预览"))
                KeyHint(keys: "⌘P", label: L("固定"))
                KeyHint(keys: "⌘⌫", label: L("删除"))
            }

            Spacer(minLength: 6)

            Button {
                coordinator.panel.setPreview(!store.previewVisible)
            } label: {
                Image(systemName: store.previewVisible ? "sidebar.right" : "sidebar.squares.right")
                    .font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .foregroundStyle(store.previewVisible ? Color.accentColor : Color.secondary)
            .help(L("切换预览面板 ⌘Y"))

            Button {
                coordinator.openSettings()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .foregroundStyle(.secondary)
            .help(L("设置 ⌘,"))
        }
        .padding(.horizontal, PanelMetrics.padding)
        .frame(height: PanelMetrics.footerHeight)
    }

    // MARK: 提示条

    @ViewBuilder
    private var toastLayer: some View {
        if let toast = store.toast {
            ToastView(toast: toast)
                .padding(.bottom, PanelMetrics.footerHeight + 10)
                .allowsHitTesting(false)
        }
    }

    /// 把焦点交给搜索框。
    ///
    /// 面板刚 show 出来时窗口还不是 key，SwiftUI 此时的 focus 请求会被丢掉，
    /// 所以要让主线程先跑一轮再设。两条触发路径（onAppear / isVisible 变化）会
    /// 前后脚各调一次，以前每次各起一个不可取消的 50ms 任务：后起的那个把状态
    /// 设成 false，先起的那个 50ms 后又被设成 true——用户刚好在这期间开始输入，
    /// 第一个字符就掉在「刚被重置」的空档里。这里只保留最新一个在途任务。
    private func focusSearch() {
        focusTask?.cancel()
        searchFocused = false
        focusTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
            searchFocused = true
            focusTask = nil
        }
    }
}
