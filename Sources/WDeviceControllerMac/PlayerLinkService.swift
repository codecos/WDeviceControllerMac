import Foundation
import Darwin

/// No Glass Player 的播放器快照，用于 USB/WNDR 这类“只有声音没有元数据”的音源。
struct PlayerLinkSnapshot: Equatable {
    let filePath: String
    let title: String
    let artist: String
    let album: String
    let position: Int
    let duration: Int
    let isPlaying: Bool
    let canControl: Bool
    let canNext: Bool
    let canPrevious: Bool
    let albumID: Int64
    let coverURL: URL?
    /// 输出链路自检结论（WebHost PlayerStateDto.outputWarning）。
    /// 非空表示"在播但可能没声音"，文本已是给用户看的原因。
    let outputWarning: String?
}

/// 通过局域网直连 No Glass Player 的 WebHost。
///
/// Windows 端没有 WebHost，走的是命名管道 HTTP：`/health` 握手后用 `/api/playback/watch`
/// 做长轮询。macOS 这条链路的等价物是 WebHost 的 `WS /ws`（网页端用的就是它）：
/// 连上后服务端主动推 `state`（放歌时每秒一条）与 `queueChanged`，没变化就完全不发包，
/// 等同于 Windows 那条"没变化回 204"的长轮询，但省掉每次重挂的请求开销。
/// 推送静默超过 4 秒（暂停/停止后服务端只在变化时发包，或休眠唤醒后连接假死）才用 `api/state` 兜底。
@MainActor
final class PlayerLinkService {
    var onConnectionChange: ((Bool, String?) -> Void)?
    var onSnapshot: ((PlayerLinkSnapshot?) -> Void)?
    /// 播放命令的结果：nil 表示成功，字符串是被拒绝的原因（WebHost 回 409 + {"error"}）。
    /// 原来 post 是 `try?` fire-and-forget，宿主拒绝等于"点了没反应"。
    var onCommandResult: ((String?) -> Void)?

    private(set) var isConnected = false
    private(set) var nodeName: String?

    /// REST 用（`api/state`、`api/player/queue`、控制指令）。
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 6
        configuration.timeoutIntervalForResource = 10
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    /// 推送通道单独一套：`timeoutIntervalForResource` 限制的是整条连接的总时长，
    /// 复用 REST 那套 10 秒会把 WebSocket 定期掐断，所以这里保留默认值。
    private let streamSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 6
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    private var loopTask: Task<Void, Never>?
    private var baseURL: URL?
    private var latestSnapshot: PlayerLinkSnapshot?
    /// 当前推送连接：`stop()` 里要主动掐断，否则 `receive` 会一直挂在旧连接上。
    private var activeSocket: URLSessionWebSocketTask?

    // 推送驱动的当前值。队列只在换曲时拉，和原来的缓存策略一致。
    private var currentState: PlaybackStateResponse?
    private var currentQueue: QueueResponse?
    private var queueIdentity: String?
    /// 队列拉取失败后的冷却时间，避免按秒重试打爆对端。
    private var queueRetryAfter = Date.distantPast
    private var lastEventAt = Date.distantPast
    private var pushCount = 0
    /// 最近一次真正收到推送的时刻。与 `lastEventAt` 分开：后者会被 REST 兜底刷新，
    /// 用它判"推送是否还活着"会把假死链路一直当成正常，永远退化成轮询。
    private var lastPushAt = Date.distantPast
    /// 生命周期帧的修订号与 WebHost 进程实例：迟到帧丢弃、服务端重开识别都靠它们。
    private var lifecycleRevision: Int64 = 0
    private var webHostInstanceId: String?
    /// 上一次生命周期结论：库与播放所在的服务是否离线。恢复时靠它判断要不要重取。
    private var linkDown = false
    /// 本轮是否至少成功附着过一台节点：用来复位重连退避，
    /// 否则运行几小时后一次短暂断开仍要按最大退避等满。
    private var attachedThisRound = false

    /// 推送静默多久走一次 REST 兜底：暂停/停止后服务端不再按秒推，必须靠它对齐。
    private static let silentTimeout: TimeInterval = 4
    /// 播放中推送彻底不来多久判假死。播放时服务端约每秒一条 state，
    /// 15 秒仍为空只能是这条 socket 已不通（REST 通只说明另一条 TCP 还活着）。
    private static let deadPushTimeout: TimeInterval = 15
    private static let watchdogInterval: UInt64 = 1_000_000_000
    private static let discoveryInterval: TimeInterval = 5
    /// 同一节点连续失败多少次才放弃、回到"重新发现"（对端 IP 可能已经变了）。
    private static let maxStreamRetries = 3

    // MARK: - 生命周期

    func start() {
        guard loopTask == nil else { return }
        loopTask = Task { [weak self] in
            await self?.run()
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
        // URLSession 的 `receive` 不会因为 Task 取消而返回，必须显式掐掉连接。
        activeSocket?.cancel(with: .goingAway, reason: nil)
        activeSocket = nil
        markDisconnected()
    }

    func rediscover() {
        stop()
        start()
    }

    // MARK: - 主循环

    private func run() async {
        var backoff: TimeInterval = 1

        while !Task.isCancelled {
            let nodes: [DiscoveredPlayerNode]
            if let fixed = Self.configuredBaseURL {
                nodes = [DiscoveredPlayerNode(urlString: fixed, name: "No Glass Player", nodeID: fixed)]
            } else {
                nodes = await PlayerDiscovery.discover(timeout: 0.9)
            }

            guard !nodes.isEmpty else {
                markDisconnected()
                try? await Task.sleep(nanoseconds: UInt64(Self.discoveryInterval * 1_000_000_000))
                continue
            }

            var attached = false
            for node in nodes {
                do {
                    try await attachAndStream(node)
                    attached = true
                    backoff = 1
                    break
                } catch {
                    // 同一网段可能有多个节点（或旧版本不兼容），逐个尝试。
                    continue
                }
            }

            // 已被 stop()/新的 rediscover 取代的这一轮不要再动状态，否则会把新连接的界面抹掉。
            guard !Task.isCancelled else { break }

            // attachAndStream 只有流断了才返回，所以上面的 attached 永远是 false。
            // 用"这一轮曾经连上过"复位退避，否则长时间稳定后一次短暂断开还是要等满 8 秒；
            // 但断线本身仍要照实上报，不能因为曾经连上过就假装还在线。
            if attachedThisRound {
                attachedThisRound = false
                backoff = 1
            }

            if !attached { markDisconnected() }

            try? await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
            backoff = min(backoff * 2, 8)
        }
    }

    private func attachAndStream(_ node: DiscoveredPlayerNode) async throws {
        guard let base = URL(string: node.urlString), base.scheme != nil else {
            throw PlayerLinkError.badURL
        }

        let health: HealthResponse = try await get(base, "api/health")
        guard health.ok else {
            throw PlayerLinkError.notReady(health.errorMessage ?? health.errorCode ?? L("WebHost 未就绪", "WebHost not ready"))
        }
        guard health.authRequired != true else {
            throw PlayerLinkError.notReady(L("该节点需要鉴权", "This node requires authentication"))
        }
        guard Self.webSocketURL(base) != nil else {
            throw PlayerLinkError.badURL
        }
        // 握手期间已经被 stop() 取代：不要再覆盖新一轮连接的状态。
        try Task.checkCancellation()

        baseURL = base
        nodeName = health.nodeName ?? node.displayName
        currentState = nil
        currentQueue = nil
        queueIdentity = nil
        lastEventAt = .distantPast
        latestSnapshot = nil

        setConnected(true, name: nodeName)
        attachedThisRound = true
        onSnapshot?(nil)

        // 先取一份 REST 快照：推送要等连接建立才有，界面不必空等这一拍。
        try await refreshFromREST(base)

        try await stream(base)
    }

    // MARK: - 推送通道

    /// 维持一条 `/ws` 连接，把服务端的 `state` / `queueChanged` 落到快照上。
    /// 断线先在同一个节点上重连几次，仍不成功才抛给上层重新发现。
    private func stream(_ base: URL) async throws {
        guard let url = Self.webSocketURL(base) else { throw PlayerLinkError.badURL }

        var failures = 0

        while !Task.isCancelled {
            let task = streamSession.webSocketTask(with: url)
            task.resume()
            activeSocket = task
            // 新连接从此刻开始计"推送新鲜度"：否则 lastPushAt 还停在很久以前，
            // 播放态下会被立刻判成假死，刚建好的连接被自己掐掉。
            lastPushAt = Date()

            let before = pushCount

            // 静默兜底与接收循环并行：服务端暂停后不再按秒推，得有人去 REST 对齐。
            let watchdog = Task { [weak self] in
                await self?.watchSilence(base, task: task)
            }

            do {
                try await receiveLoop(task)
            } catch {
                // 对端关闭、网络中断、取消都走这里，统一按断线处理。
            }

            watchdog.cancel()
            task.cancel(with: .goingAway, reason: nil)
            if activeSocket === task { activeSocket = nil }

            guard !Task.isCancelled else { return }

            // 断线前还在收推送，说明连接本身是好的（对端重启之类），失败计数从 0 重来。
            if pushCount != before { failures = 0 }
            failures += 1
            guard failures <= Self.maxStreamRetries else { throw PlayerLinkError.disconnected }

            try? await Task.sleep(nanoseconds: UInt64(1 << (failures - 1)) * 250_000_000)
        }
    }

    private func receiveLoop(_ task: URLSessionWebSocketTask) async throws {
        while !Task.isCancelled {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await task.receive()
            } catch {
                throw PlayerLinkError.disconnected
            }

            switch message {
            case .string(let text): handlePush(Data(text.utf8))
            case .data(let data): handlePush(data)
            @unknown default: break
            }
        }
    }

    /// 解析一条推送。协议与网页端一致：`{type, ...}`，`state` / `queueChanged` 的载荷
    /// 就是 REST 那两份 JSON 的同一份，所以解码结构可以直接复用。
    private func handlePush(_ data: Data) {
        struct TypeOnly: Decodable { let type: String? }
        guard let header = try? JSONDecoder().decode(TypeOnly.self, from: data),
              let type = header.type else { return }

        lastEventAt = Date()
        lastPushAt = Date()
        pushCount &+= 1

        switch type {
        case "state":
            guard let push = try? JSONDecoder().decode(StatePush.self, from: data) else { return }
            currentState = push.state
            publish()
            refreshQueueIfNeeded()

        case "queueChanged":
            guard let push = try? JSONDecoder().decode(QueuePush.self, from: data) else { return }
            applyQueuePush(push.queue)

        case "queueDisconnected":
            currentQueue = nil
            queueIdentity = nil
            publish()
            refreshQueueIfNeeded()

        case "hostExited", "hostLifecycle":
            // 宿主退出/重启时位置与队列的权威值都作废：按停止收起（快照随之为 nil），
            // 重启完成后再拉一次真实状态。
            let push = try? JSONDecoder().decode(LifecyclePush.self, from: data)

            // 先判 WebHost 进程、再判修订号：修订号只在同一个进程内单调，
            // 服务端重开后从 1 重新数；顺序反了会把新进程的第一帧当迟到帧丢掉，
            // "复活"就永远传不到本端。
            var instanceChanged = false
            if let incoming = push?.webHostInstanceId {
                if let known = webHostInstanceId, known != incoming {
                    instanceChanged = true
                    lifecycleRevision = 0
                    // 换进程 = 旧实例的一切内存快照作废，队列必须重取。
                    currentQueue = nil
                    queueIdentity = nil
                }
                webHostInstanceId = incoming
            }

            if let revision = push?.revision, revision > 0 {
                if revision < lifecycleRevision { return }
                lifecycleRevision = revision
            }

            // state 指 WebHost 自身，coreHost.state 指库与播放所在的服务。
            // 只读顶层 state 会把"WebHost 还活着、CoreHost 已经没了"当成在线。
            let coreState = push?.coreHost?.state ?? push?.state

            if type == "hostExited" || coreState == "down" {
                linkDown = true
                currentState?.status = "stopped"
                currentState?.positionMs = 0
                publish()
            } else if coreState == "up" || push?.state == "up" {
                // 换实例、换进程、或刚从停机状态恢复，都要重取一份权威快照。
                // 只认 restarted 不够：服务端在一个帧之后就会把 restarted 复位，
                // 晚连上的客户端永远看不到它。
                let wasDown = linkDown
                linkDown = false
                if push?.restarted == true || instanceChanged || wasDown {
                    refreshFromRESTInBackground()
                }
            }

        case "snapshotComplete":
            // 服务端在每条新连接上先补快照再发这条收口标记，到了这里才算真正对齐。
            // 之前是离线态（WebHost 重开过）就补一次 REST，否则手里还是旧实例的快照。
            if linkDown || currentState == nil {
                linkDown = false
                refreshFromRESTInBackground()
            }

        default:
            break
        }
    }

    /// `queueChanged` 推送里只有摘要（`items` 是空数组），完整的曲目列表得回 REST 取。
    /// 直接拿它覆盖会把正在显示的曲名/艺术家清掉，退化成文件名。
    private func applyQueuePush(_ pushed: QueueResponse) {
        let identity = Self.identity(currentState)
        let incoming = pushed.items ?? []

        if !incoming.isEmpty {
            currentQueue = pushed
            queueIdentity = identity
        } else if let existing = currentQueue, queueIdentity == identity {
            // 同一首曲子的摘要推送：只更新翻页能力，列表沿用已拉到的完整队列。
            //
            // 队列通道是 10 秒挂起上限的长轮询：没有变更时宿主也会回一份同版本视图，
            // 转成 queueChanged 帧后与手里的完全一致。翻页能力也没变就直接返回 ——
            // 重建 QueueResponse 再走 publish() 只是白做一次比较，没有任何可显示的差异。
            if existing.canNext == pushed.canNext, existing.canPrevious == pushed.canPrevious {
                return
            }
            currentQueue = QueueResponse(
                items: existing.items,
                canNext: pushed.canNext,
                canPrevious: pushed.canPrevious
            )
        } else {
            // 没有可用列表（刚换曲/刚连上）：清掉旧曲目的信息，让下面去 REST 补全。
            currentQueue = nil
            queueIdentity = nil
        }

        publish()
        refreshQueueIfNeeded()
    }

    /// 换曲才拉队列：位置每秒都在变，队列只在会话/专辑/曲目变化时才有意义。
    private func refreshQueueIfNeeded() {
        guard let base = baseURL else { return }
        let identity = Self.identity(currentState)
        guard identity != queueIdentity else { return }
        // 失败后 5 秒再试，避免每秒一条 state 推送都去打一次取不到的接口。
        guard Date() >= queueRetryAfter else { return }
        Task { [weak self] in
            await self?.loadQueue(base, identity: identity)
        }
    }

    private func loadQueue(_ base: URL, identity: String) async {
        let queue: QueueResponse? = try? await get(base, "api/player/queue")
        // 拉取期间已经换曲：这份队列过期了，丢掉等下一次。
        guard Self.identity(currentState) == identity else { return }

        if let queue, !(queue.items?.isEmpty ?? true) {
            currentQueue = queue
            queueIdentity = identity
        } else {
            queueRetryAfter = Date().addingTimeInterval(5)
        }
        publish()
    }

    /// 推送静默的兜底：暂停/停止后服务端只在变化时发包，休眠唤醒后连接也可能假死。
    /// 静默超过 4 秒用一次 `api/state` 对齐；REST 也取不到就掐断连接让接收循环去重连。
    private func watchSilence(_ base: URL, task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: Self.watchdogInterval)
            guard !Task.isCancelled else { return }

            let now = Date()

            // 播放中推送彻底不来：REST 通只说明 HTTP 那条 TCP 还活着，socket 可能已经假死
            // （NAT 老化、对端重启）。不掐断的话会永远退化成每 4 秒轮询，进度与按钮再也不会实时。
            // 只在播放态判：暂停/停止时服务端本来就不推送，那是正常静默。
            if (currentState?.status ?? "").lowercased() == "playing",
               now.timeIntervalSince(lastPushAt) >= Self.deadPushTimeout {
                task.cancel(with: .goingAway, reason: nil)
                return
            }

            guard now.timeIntervalSince(lastEventAt) >= Self.silentTimeout else { continue }

            guard let state: PlaybackStateResponse = try? await get(base, "api/state") else {
                task.cancel(with: .goingAway, reason: nil)
                return
            }

            currentState = state
            lastEventAt = Date()
            publish()
            refreshQueueIfNeeded()
        }
    }

    /// 一次性 REST 快照（刚连上、宿主重启后）。
    private func refreshFromREST(_ base: URL) async throws {
        let state: PlaybackStateResponse = try await get(base, "api/state")
        currentState = state
        lastEventAt = Date()
        // 拿到权威快照就等于重新对齐过一次，之前那条"离线"结论不再成立。
        linkDown = false
        if let queue: QueueResponse = try? await get(base, "api/player/queue"), !(queue.items?.isEmpty ?? true) {
            currentQueue = queue
            queueIdentity = Self.identity(state)
        }
        publish()
        refreshQueueIfNeeded()
    }

    private func refreshFromRESTInBackground() {
        guard let base = baseURL else { return }
        Task { [weak self] in
            try? await self?.refreshFromREST(base)
        }
    }

    private func publish() {
        guard let state = currentState, let base = baseURL else { return }
        let snapshot = makeSnapshot(state: state, queue: currentQueue, base: base)
        guard snapshot != latestSnapshot else { return }
        latestSnapshot = snapshot
        onSnapshot?(snapshot)
    }

    private func makeSnapshot(state: PlaybackStateResponse, queue: QueueResponse?, base: URL) -> PlayerLinkSnapshot? {
        // 停止态不代表"还挂着一首歌"：宿主退出后 state 里的 filePath/duration 仍会留着
        // （WebHost 若还在跑，`api/state` 兜底也会把这条残留再拉回来），
        // 卡片就会停在上一首的 0:00 上，看起来像播放器根本没关。
        guard (state.status ?? "").caseInsensitiveCompare("stopped") != .orderedSame else { return nil }

        let filePath = state.filePath ?? ""
        let currentItem = queue?.items?.first(where: { $0.isCurrent == true })
            ?? queue?.items?.first(where: { ($0.filePath ?? "") == filePath })

        let hasTrack = !filePath.isEmpty || currentItem != nil
        guard hasTrack else { return nil }

        let fallbackTitle = Self.fileName(filePath)
        let title = Self.nonEmpty(currentItem?.title) ?? Self.nonEmpty(fallbackTitle) ?? ""
        guard !title.isEmpty else { return nil }

        let albumID = state.albumId ?? -1
        var coverURL: URL?
        if albumID > 0 {
            // `w` 由 MainViewModel 按屏幕缩放补上（168pt × scale × 2），这里不写死像素宽度。
            coverURL = URL(string: "\(Self.trimmedBase(base.absoluteString))/api/albums/\(albumID)/cover?sharpen=1")
        }

        return PlayerLinkSnapshot(
            filePath: filePath,
            title: title,
            artist: currentItem?.artistName ?? "",
            album: currentItem?.albumName ?? "",
            position: Int(((state.positionMs ?? 0) / 1000).rounded(.down)),
            duration: Int(((state.durationMs ?? 0) / 1000).rounded()),
            isPlaying: (state.status ?? "").caseInsensitiveCompare("playing") == .orderedSame,
            canControl: state.canControl ?? false,
            canNext: queue?.canNext ?? true,
            canPrevious: queue?.canPrevious ?? true,
            albumID: albumID,
            coverURL: coverURL,
            // 原样透传：这是"在播但可能没声音"的唯一信号，不能在这里丢。
            outputWarning: Self.nonEmpty(state.outputWarning)
        )
    }

    // MARK: - 播放控制

    func setPlaying(_ playing: Bool) {
        post(playing ? "api/player/resume" : "api/player/pause")
    }

    func next() {
        guard latestSnapshot?.canNext ?? true else { return }
        post("api/player/next")
    }

    /// 与播放器自身的“上一首”约定一致：播放超过 3 秒先回到本曲开头。
    func previous(position: Int) {
        if position > 3 {
            seek(toMilliseconds: 0)
            return
        }
        guard latestSnapshot?.canPrevious ?? true else { return }
        post("api/player/previous")
    }

    func seek(toMilliseconds milliseconds: Int) {
        post("api/player/seek", body: ["positionMs": milliseconds])
    }

    private func post(_ path: String, body: [String: Int]? = nil) {
        guard let baseURL else { return }
        Task { [weak self] in
            var request = URLRequest(url: baseURL.appendingPathComponent(path))
            request.httpMethod = "POST"
            request.timeoutInterval = 6
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            }

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { return }
                guard (200..<300).contains(http.statusCode) else {
                    // 宿主明确拒绝（例如 AirPlay 没选设备）：把 error 文本原样交给 UI。
                    // 其余状态码也给一句可读结果，避免"点了没反应"。
                    let reason = Self.errorText(from: data)
                        ?? "No Glass Player 拒绝了这条命令（HTTP \(http.statusCode)）"
                    // 整个类是 @MainActor：Task 继承隔离，直接回调即可。
                    self?.onCommandResult?(reason)
                    return
                }

                self?.onCommandResult?(nil)
            } catch {
                // 传输层失败只影响这条联动，不打扰设备控制；连接状态由推送链路自己报。
                return
            }
        }
    }

    /// 宿主错误体统一是 `{"error": "..."}`。
    private static func errorText(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let text = (object["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (text?.isEmpty ?? true) ? nil : text
    }

    // MARK: - HTTP

    private func get<T: Decodable>(_ base: URL, _ path: String) async throws -> T {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "GET"
        request.timeoutInterval = 6
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PlayerLinkError.badResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw PlayerLinkError.http(http.statusCode)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw PlayerLinkError.badPayload
        }
    }

    // MARK: - 状态

    private func setConnected(_ connected: Bool, name: String?) {
        isConnected = connected
        nodeName = name
        onConnectionChange?(connected, name)
    }

    private func markDisconnected() {
        baseURL = nil
        currentState = nil
        currentQueue = nil
        queueIdentity = nil
        lastEventAt = .distantPast
        lastPushAt = .distantPast
        latestSnapshot = nil
        if isConnected || nodeName != nil {
            setConnected(false, name: nil)
        }
        onSnapshot?(nil)
    }

    /// 队列是否还有意义的判定键：换会话、换专辑、换曲都会变，位置变化不算。
    private static func identity(_ state: PlaybackStateResponse?) -> String {
        guard let state else { return "" }
        return "\(state.playbackSessionId ?? 0)|\(state.albumId ?? -1)|\(state.filePath ?? "")"
    }

    /// 兜底曲名：服务端给的是 Windows 路径，用 `/` 切会连盘符一起显示出来。
    private static func fileName(_ path: String) -> String {
        guard let separator = path.lastIndex(where: { $0 == "/" || $0 == "\\" }) else { return path }
        return String(path[path.index(after: separator)...])
    }

    /// 把 WebHost 的 `http(s)://host:port[/]` 换成 `ws(s)://host:port/ws`。
    private static func webSocketURL(_ base: URL) -> URL? {
        // 先按路径拼好再换协议：`URLComponents.path` 直接写相对形式会拼出非法 URL。
        guard var components = URLComponents(
            url: base.appendingPathComponent("ws"),
            resolvingAgainstBaseURL: false
        ) else { return nil }

        switch components.scheme?.lowercased() {
        case "https", "wss": components.scheme = "wss"
        default: components.scheme = "ws"
        }
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private static func nonEmpty(_ value: String?) -> String? {
        let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func trimmedBase(_ value: String) -> String {
        value.hasSuffix("/") ? String(value.dropLast()) : value
    }

    /// 调试/固定地址入口：UserDefaults `ngpBaseURL` 或环境变量 `NGP_BASE_URL`。
    private static var configuredBaseURL: String? {
        if let value = ProcessInfo.processInfo.environment["NGP_BASE_URL"], !value.isEmpty {
            return value
        }
        if let value = UserDefaults.standard.string(forKey: "ngpBaseURL"), !value.isEmpty {
            return value
        }
        return nil
    }
}

// MARK: - 契约

private struct HealthResponse: Decodable {
    let ok: Bool
    let nodeId: String?
    let nodeName: String?
    let apiVersion: String?
    let coreHostReady: Bool?
    let authRequired: Bool?
    let errorCode: String?
    let errorMessage: String?
}

private struct PlaybackStateResponse: Decodable {
    // status / positionMs 会被 `hostExited` 推送就地改成停止态，其余字段只读。
    var status: String?
    var positionMs: Double?
    let filePath: String?
    let durationMs: Double?
    let playbackSessionId: Int64?
    let albumId: Int64?
    let canControl: Bool?
    /// 输出链路自检结论：与桌面/Web/Uno/SwiftUI 同一字段。
    let outputWarning: String?
}

private struct QueueItemResponse: Decodable {
    let title: String?
    let artistName: String?
    let albumName: String?
    let filePath: String?
    let isCurrent: Bool?
}

private struct QueueResponse: Decodable {
    let items: [QueueItemResponse]?
    let canNext: Bool?
    let canPrevious: Bool?
}

// MARK: - 推送载荷（`/ws` 的 `{type, ...}` 消息）

private struct StatePush: Decodable {
    let state: PlaybackStateResponse
}

private struct QueuePush: Decodable {
    let queue: QueueResponse
}

private struct LifecyclePush: Decodable {
    struct CoreHostState: Decodable {
        let state: String?
        let instanceId: String?
    }

    /// `hostLifecycle` 的 state 是 "up"/"down"（WebHost 自身）；`hostExited` 没有这个字段。
    let state: String?
    let restarted: Bool?
    /// 同一个 WebHost 进程内单调；服务端重开后从 1 重新计数。
    let revision: Int64?
    /// 每次 WebHost 启动都换：变了说明服务端重开过，旧快照全部作废。
    let webHostInstanceId: String?
    /// 库与播放所在的服务（CoreHost）；旧服务端没有这个字段，缺失时退回顶层 state。
    let coreHost: CoreHostState?
}

private enum PlayerLinkError: LocalizedError {
    case badURL
    case badResponse
    case badPayload
    case http(Int)
    case notReady(String)
    case disconnected

    var errorDescription: String? {
        switch self {
        case .badURL: return L("播放器地址无效", "Invalid player URL")
        case .badResponse: return L("播放器响应异常", "Unexpected player response")
        case .badPayload: return L("播放器数据格式不兼容", "Unsupported player data format")
        case .http(let code): return LF("播放器返回 HTTP %ld", "Player returned HTTP %ld", code)
        case .notReady(let reason): return reason
        case .disconnected: return L("播放器连接已断开", "Player connection lost")
        }
    }
}

// MARK: - 局域网发现

struct DiscoveredPlayerNode {
    let urlString: String
    let name: String
    let nodeID: String
    var displayName: String { name }
}

private struct DiscoveryPacket: Decodable {
    let url: String?
    let name: String?
    let nodeId: String?
    let nodeName: String?
}

private enum PlayerDiscovery {
    static let port: UInt16 = 5218
    static let probeToken = "NGP_WEB_DISCOVER_V1"

    static func discover(timeout: TimeInterval = 0.9) async -> [DiscoveredPlayerNode] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: run(timeout: timeout))
            }
        }
    }

    private static func run(timeout: TimeInterval) -> [DiscoveredPlayerNode] {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [] }
        defer { close(fd) }

        var broadcastOn: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcastOn, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 0, tv_usec: 150_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let payload = Array(probeToken.utf8)
        // 逐个发送目标：只发 255.255.255.255 时，探测只会从默认路由那张网卡出去，
        // 多网卡 / 代理 TUN 环境下另一侧的播放器永远收不到（表现为"一直未联动"）。
        var sentAny = false
        for broadcastAddress in broadcastTargets() {
            var target = sockaddr_in()
            target.sin_family = sa_family_t(AF_INET)
            target.sin_port = port.bigEndian
            target.sin_addr = broadcastAddress

            let sent = payload.withUnsafeBytes { raw -> Int in
                withUnsafePointer(to: &target) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                        sendto(fd, raw.baseAddress, payload.count, 0, address,
                               socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if sent == payload.count { sentAny = true }
        }
        guard sentAny else { return [] }

        var results: [String: DiscoveredPlayerNode] = [:]
        var buffer = [UInt8](repeating: 0, count: 4096)
        let decoder = JSONDecoder()
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            var from = sockaddr_in()
            var fromLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received = buffer.withUnsafeMutableBytes { raw -> Int in
                withUnsafeMutablePointer(to: &from) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                        recvfrom(fd, raw.baseAddress, raw.count, 0, address, &fromLength)
                    }
                }
            }

            if received <= 0 {
                usleep(10_000)
                continue
            }

            let data = Data(buffer[0..<received])
            guard let packet = try? decoder.decode(DiscoveryPacket.self, from: data),
                  let url = packet.url, !url.isEmpty else {
                continue
            }

            let key = packet.nodeId ?? url
            results[key] = DiscoveredPlayerNode(
                urlString: url,
                name: packet.nodeName ?? packet.name ?? url,
                nodeID: key
            )
        }

        return Array(results.values)
    }

    /// 广播目标：全局广播 + 每张已启用 IPv4 网卡的子网广播地址。
    /// 子网地址由「本机地址 | ~掩码」算出，跳过回环、未启用与没有掩码的接口。
    private static func broadcastTargets() -> [in_addr] {
        var targets = [in_addr(s_addr: INADDR_BROADCAST)]

        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, head != nil else { return targets }
        defer { freeifaddrs(head) }

        var cursor = head
        while let entry = cursor {
            cursor = entry.pointee.ifa_next

            guard let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }

            let flags = entry.pointee.ifa_flags
            guard flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            guard let mask = entry.pointee.ifa_netmask else { continue }

            let local = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr.s_addr
            }
            let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr.s_addr
            }
            let subnet = local | ~netmask
            if !targets.contains(where: { $0.s_addr == subnet }) {
                targets.append(in_addr(s_addr: subnet))
            }
        }

        return targets
    }
}
