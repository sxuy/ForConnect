import XCTest
@testable import ForConnectClient

@MainActor final class ProjectChatTests: XCTestCase {
    private func makeStore() throws -> ChatHistoryStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ProjectChatTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return ChatHistoryStore(directory: dir)
    }

    func testHistoryPagesAreRequestedOnDemandAndCommittedOnlyOnce() throws {
        let store = try makeStore()
        let chat = ProjectChatClient(store: store)
        var sent: [ChatPacket] = []
        chat.bindLocal(hostID: "pages") { sent.append($0) }
        chat.open(project: "p", thread: "t")
        let room = try XCTUnwrap(chat.room)
        let all = (1...45).map { i in
            ChatLine(role: "assistant", text: "消息 \(i)", date: Date(timeIntervalSince1970: Double(i)),
                     codexTurnID: "turn-\((i - 1) / 30)", turnSequence: i)
        }
        func request() throws -> ChatPacket { try XCTUnwrap(sent.last { $0.kind == "syncThread" }) }
        func cursor(_ i: Int) -> ChatHistoryCursor {
            ChatHistoryCursor(batch: "batch", turn: all[i].codexTurnID!, role: all[i].role, sequence: i + 1)
        }
        func deliver(_ req: ChatPacket, _ range: Range<Int>, next: ChatHistoryCursor?, more: Bool = false) {
            chat.receive(ChatPacket(kind: "threadDelta", room: room, lines: Array(all[range]), thread: "t",
                                    lastTurnID: all[range].last?.codexTurnID, hasMoreHistory: more,
                                    syncRequestID: req.request, pagedHistory: true, historyCursor: next))
        }
        let head = try request()
        XCTAssertEqual(head.pagedHistory, true)
        XCTAssertNil(head.historyCursor)
        deliver(head, 25..<35, next: nil, more: true)
        XCTAssertTrue(chat.lines.isEmpty)
        deliver(head, 35..<45, next: cursor(24))
        XCTAssertEqual(chat.lines.map(\.id), all.suffix(20).map(\.id))
        XCTAssertTrue(chat.hasOlderHistory)
        XCTAssertEqual(try request().request, head.request)
        chat.loadOlderHistory()
        let middle = try request()
        XCTAssertEqual(middle.historyCursor, cursor(24))
        chat.loadOlderHistory()
        XCTAssertEqual(try request().request, middle.request)
        deliver(middle, 5..<25, next: cursor(4))
        deliver(middle, 5..<25, next: cursor(4))
        XCTAssertEqual(chat.lines.map(\.id), all.suffix(40).map(\.id))
        XCTAssertEqual(try store.room(room, host: "pages")?.lastSyncedTurnID, all.last?.codexTurnID)
        chat.loadOlderHistory()
        let last = try request()
        XCTAssertEqual(last.historyCursor, cursor(4))
        deliver(last, 0..<5, next: nil)
        XCTAssertEqual(chat.lines.map(\.id), all.map(\.id))
        XCTAssertFalse(chat.hasOlderHistory)
        chat.loadOlderHistory()
        XCTAssertEqual(sent.filter { $0.kind == "syncThread" }.count, 3)

        let cold = ProjectChatClient(store: store)
        cold.activateLocalStorage(hostID: "pages")
        XCTAssertEqual(cold.lines.map(\.id), all.suffix(20).map(\.id))
        cold.receive(ChatPacket(kind: "lines", room: room, lines: [all[0]], thread: "t"))
        XCTAssertEqual(cold.lines.map(\.id), all.suffix(20).map(\.id))
        cold.loadOlderHistory()
        XCTAssertEqual(cold.lines.map(\.id), all.suffix(40).map(\.id))
        cold.loadOlderHistory()
        XCTAssertEqual(cold.lines.map(\.id), all.map(\.id))
        XCTAssertFalse(cold.hasOlderHistory)
        cold.open(room: room)
        XCTAssertEqual(cold.lines.count, 20)
        cold.clearCurrentRoomLocalCache()
        XCTAssertFalse(cold.hasOlderHistory)
        XCTAssertEqual(try store.room(room, host: "pages")?.lines, [])
    }

    func testReentryDiscardsAnOlderRequestAndAHeadRefreshBridgesMissedMessages() throws {
        let chat = ProjectChatClient(store: try makeStore())
        var sent: [ChatPacket] = []
        chat.bindLocal(hostID: "gap") { sent.append($0) }
        chat.open(project: "p", thread: "t")
        let room = try XCTUnwrap(chat.room)
        func lines(_ range: ClosedRange<Int>) -> [ChatLine] {
            range.map { ChatLine(role: "user", text: String($0), date: Date(timeIntervalSince1970: Double($0)),
                                 codexTurnID: String($0)) }
        }
        func reply(_ batch: [ChatLine], next: Int?, request: UUID) {
            let cursor = next.map { ChatHistoryCursor(turn: String($0), role: "user", sequence: 0) }
            chat.receive(ChatPacket(kind: "threadDelta", room: room, lines: batch, thread: "t", syncRequestID: request,
                                    pagedHistory: true, historyCursor: cursor))
        }
        reply(lines(1...20), next: 0, request: try XCTUnwrap(sent.last?.request))
        chat.loadOlderHistory()
        let stale = try XCTUnwrap(sent.last?.request)
        chat.open(room: room)
        let refresh = try XCTUnwrap(sent.last { $0.kind == "syncThread" })
        XCTAssertNil(refresh.historyCursor)
        reply(lines(-19...0), next: nil, request: stale)
        XCTAssertEqual(chat.lines.count, 20)
        reply(lines(41...60), next: 40, request: refresh.request)
        chat.loadOlderHistory()
        let missing = try XCTUnwrap(sent.last { $0.kind == "syncThread" })
        XCTAssertEqual(missing.historyCursor?.turn, "40")
        XCTAssertEqual(chat.lines.first?.text, "41")
        reply(lines(21...40), next: 20, request: missing.request)
        XCTAssertEqual(chat.lines.map(\.text), (21...60).map(String.init))
    }

    func testFailedPageRetriesTheSameCursorAndPreservesEqualTimestampOrder() throws {
        let store = try makeStore()
        let chat = ProjectChatClient(store: store)
        var packets: [ChatPacket] = []
        chat.bindLocal(hostID: "retry") { packets.append($0) }
        chat.open(project: "p", thread: "t")
        let room = try XCTUnwrap(chat.room)
        let all = (0..<40).map { i in
            ChatLine(role: "user", text: String(i), date: Date(timeIntervalSince1970: 42), codexTurnID: String(i))
        }
        let cursor = ChatHistoryCursor(turn: "19", role: "user", sequence: 0)
        chat.receive(ChatPacket(kind: "threadDelta", room: room, lines: Array(all.suffix(20)), thread: "t",
                                syncRequestID: try XCTUnwrap(packets.last?.request), pagedHistory: true, historyCursor: cursor))
        chat.loadOlderHistory()
        let failed = try XCTUnwrap(packets.last?.request)
        chat.receive(ChatPacket(kind: "error", request: failed, room: room, text: "重试", thread: "t", syncRequestID: failed))
        chat.loadOlderHistory()
        let retry = try XCTUnwrap(packets.last)
        XCTAssertNotEqual(retry.request, failed)
        XCTAssertEqual(retry.historyCursor, cursor)
        chat.receive(ChatPacket(kind: "threadDelta", room: room, lines: Array(all.prefix(20)), thread: "t",
                                syncRequestID: retry.request, pagedHistory: true))
        XCTAssertEqual(chat.lines.map(\.id), all.map(\.id))
        let cold = ProjectChatClient(store: store)
        cold.activateLocalStorage(hostID: "retry")
        XCTAssertEqual(cold.lines.map(\.id), all.suffix(20).map(\.id))
        cold.loadOlderHistory()
        XCTAssertEqual(cold.lines.map(\.id), all.map(\.id))
    }

    func testCatalogRefreshLeavesBackgroundRoomHistoryOnDemand() throws {
        let chat = ProjectChatClient(store: try makeStore())
        var sent: [ChatPacket] = []
        chat.bindLocal(hostID: "catalog") { sent.append($0) }
        let sessions = ["a", "b"].map { CatalogSessionSummary(threadID: $0, title: $0, updatedAtMs: 1000) }
        let node = CatalogProjectNode(projectID: "p", name: "项目", sessions: sessions)
        chat.receive(ChatPacket(kind: "syncCatalog", catalogNodes: [node], includeAll: true))
        chat.applySyncSelection(projectIDs: ["p"], excludedThreadIDs: [])
        for tid in ["a", "b"] {
            chat.open(project: "p", thread: tid)
            let req = try XCTUnwrap(sent.last { $0.kind == "syncThread" })
            let line = ChatLine(role: "assistant", text: "缓存", codexTurnID: "turn-\(tid)")
            chat.receive(ChatPacket(kind: "threadDelta", room: req.room, lines: [line], thread: tid,
                                    remoteUpdatedAtMs: 1000, syncRequestID: req.request, pagedHistory: true))
        }
        let visible = UUID()
        chat.showHistory(visible)
        var changed = node
        for i in changed.sessions.indices { changed.sessions[i].updatedAtMs += 1000 }
        sent.removeAll()
        chat.receive(ChatPacket(kind: "syncCatalog", catalogNodes: [changed], includeAll: false))
        XCTAssertEqual(sent.filter { $0.kind == "syncThread" }.compactMap(\.thread), ["b"])
        chat.hideHistory(visible)
        sent.removeAll()
        chat.receive(ChatPacket(kind: "syncCatalog", catalogNodes: [changed], includeAll: false))
        XCTAssertTrue(sent.isEmpty)
    }

    func testLegacyRoomMigratesWithoutDecodingAllMessagesOnSubsequentReads() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = ChatHistoryStore(directory: dir)
        let id = UUID()
        let all = (0..<53).map { ChatLine(role: "assistant", text: String($0), date: Date(timeIntervalSince1970: Double($0))) }
        let old = CachedChatRoom(id: id, project: "p", title: "旧会话", thread: "t", lines: all,
                                 draft: "草稿", clientInitiatedTurnIDs: ["x"])
        try store.save(CachedChatHost(selected: id), host: "legacy")
        let folder = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first)
        let legacy = folder.appendingPathComponent(id.uuidString + ".json")
        try JSONEncoder().encode(old).write(to: legacy)
        let head = try XCTUnwrap(store.room(id, host: "legacy"))
        XCTAssertEqual(head.draft, old.draft)
        XCTAssertEqual(head.clientInitiatedTurnIDs, ["x"])
        XCTAssertEqual(head.lines.map(\.id), all.suffix(20).map(\.id))
        XCTAssertTrue(head.hasOlderLocalLines)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        let page = try store.olderLines(in: id, host: "legacy", before: head.lines[0].id)
        XCTAssertEqual(page.lines.map(\.id), all[13..<33].map(\.id))
        let last = try store.olderLines(in: id, host: "legacy", before: page.lines[0].id)
        XCTAssertEqual(last.lines.map(\.id), all.prefix(13).map(\.id))
        XCTAssertFalse(last.hasMore)
    }

    func testRemoteModelSelectionNeedsHostConfirmationAndStaysOutOfChat() async throws {
        let store = try makeStore()
        let client = ProjectChatClient(store: store)
        let model = "provider/test"
        let config = CodexModelConfigSummary(selectedModel: model, selectedEffort: "high",
            availableModels: [.init(id: model, displayName: "Test", efforts: ["high"], defaultEffort: "high")])
        var requests: [String] = []
        client.bindLocal(hostID: "fixture") { packet in
            requests.append(packet.kind)
            XCTAssertEqual(packet.modelID, packet.kind == "modelConfigSet" ? model : nil)
            XCTAssertEqual(packet.reasoningEffort, packet.kind == "modelConfigSet" ? "high" : nil)
            client.receive(ChatPacket(kind: "modelConfigResult", request: UUID(), modelConfig: .init(selectedModel: "stale")))
            XCTAssertNotEqual(client.modelConfig.selectedModel, "stale")
            let result = packet.kind == "modelConfigSet" ? config : CodexModelConfigSummary()
            client.receive(ChatPacket(kind: "modelConfigResult", request: packet.request, modelConfig: result))
        }
        _ = try await client.requestModelConfig()
        let saved = try await client.requestModelConfig(model: model, effort: "high")
        XCTAssertEqual(saved, config)
        XCTAssertEqual(try store.host("fixture")?.modelConfig, config)
        XCTAssertEqual(requests, ["modelConfigRead", "modelConfigSet"])
        XCTAssertTrue(client.lines.isEmpty)
        client.receive(ChatPacket(kind: "catalog"))
        do {
            _ = try await client.requestModelConfig(model: model, effort: "high")
            XCTFail("旧版 Host 应立即提示更新")
        } catch { XCTAssertTrue(error.localizedDescription.contains("更新")) }
        XCTAssertEqual(requests.count, 2)
    }

    func testOpenSyncDedupAndScopedCall() {
        let client = ProjectChatClient()
        var sent: [ChatPacket] = []
        client.ready = true
        client.localSend = { sent.append($0) }
        let room = UUID(), other = UUID()
        client.open(room: room)
        let request = sent.last!.request
        client.receive(ChatPacket(kind: "opened", request: UUID(), room: other))
        XCTAssertNil(client.room)
        client.receive(ChatPacket(kind: "opened", request: request, room: room, project: "p"))
        XCTAssertEqual(client.room, room)
        let line = ChatLine(role: "assistant", text: "hello")
        let batch = ChatPacket(kind: "lines", room: room, project: "p", lines: [line], thread: "t-1")
        client.receive(batch); client.receive(batch)
        XCTAssertEqual(client.lines.count, 1)
        XCTAssertEqual(client.thread, "t-1")
        XCTAssertEqual(sent.filter { $0.kind == "lineAck" }.count, 2)
        XCTAssertTrue(sent.filter { $0.kind == "sync" }.isEmpty)
        client.dial("p")
        let id = client.callID
        client.dial("p")
        XCTAssertEqual(sent.filter { $0.kind == "dial" }.count, 1)
        client.receive(ChatPacket(kind: "ended", text: "旧通话", call: other))
        XCTAssertEqual(client.callID, id)
        client.receive(ChatPacket(kind: "ended", text: "结束", call: id))
        XCTAssertNil(client.callID)
    }

    func testDialCurrentRoomAndExistingThread() {
        let client = ProjectChatClient()
        var sent: [ChatPacket] = []
        client.ready = true
        client.localSend = { sent.append($0) }
        let room = UUID()

        client.loadDialThreads("proj-a")
        XCTAssertEqual(sent.last?.kind, "threads")
        client.receive(ChatPacket(kind: "threads", project: "proj-a", choices: [.init(id: "t-1", name: "Existing Thread")]))
        XCTAssertEqual(client.dialThreads.map(\.id), ["t-1"])

        client.dial("proj-a", room: room)
        let call1 = client.callID
        XCTAssertEqual(sent.last?.kind, "dial")
        XCTAssertEqual(sent.last?.room, room)
        XCTAssertEqual(sent.last?.project, "proj-a")
        XCTAssertNil(sent.last?.thread)
        client.receive(ChatPacket(kind: "ended", text: "结束", call: call1))

        client.dial("proj-a", thread: "t-1")
        XCTAssertEqual(sent.last?.kind, "dial")
        XCTAssertNil(sent.last?.room)
        XCTAssertEqual(sent.last?.project, "proj-a")
        XCTAssertEqual(sent.last?.thread, "t-1")
    }

    func testDesktopContinuationMatchesTheRequestAndMergesALateReply() throws {
        let client = ProjectChatClient(store: try makeStore())
        client.activateLocalStorage(hostID: "desktop-continuation")
        client.ready = true
        var sent: [ChatPacket] = []
        client.localSend = { sent.append($0) }
        client.open(project: "project")
        let room = try XCTUnwrap(client.room)
        client.post("继续")
        client.post("继续")
        let ids = sent.filter { $0.kind == "text" }.map(\.request)
        XCTAssertEqual(ids.count, 2)
        let user = ChatLine(id: ids[1], role: "user", text: "继续", origin: .host, codexTurnID: "turn")
        let reply = ChatLine(role: "assistant", text: "完成", origin: .host, codexTurnID: "turn", turnSequence: 1)
        for batch in [[user], [user, reply], [user, reply]] {
            client.receive(ChatPacket(kind: "threadDelta", room: room, project: "project", lines: batch, thread: "thread", lastTurnID: "turn"))
        }
        XCTAssertNil(client.lines.first { $0.id == ids[0] }?.codexTurnID)
        XCTAssertEqual(client.lines.first { $0.id == ids[1] }?.codexTurnID, "turn")
        XCTAssertEqual(client.lines.filter { $0.role == "assistant" }.map(\.text), ["完成"])
    }

    func testBusyRejectionRestoresTheSendingRoomsDraft() throws {
        let store = try makeStore()
        let client = ProjectChatClient(store: store)
        client.activateLocalStorage(hostID: "busy-desktop")
        client.ready = true
        var sent: [ChatPacket] = []
        client.localSend = { sent.append($0) }
        client.open(project: "first")
        let first = try XCTUnwrap(client.room)
        client.post("继续之前的任务")
        let request = try XCTUnwrap(sent.last { $0.kind == "text" }?.request)
        client.open(project: "second")
        client.updateDraft("另一条草稿", immediate: true)
        client.receive(ChatPacket(kind: "rejected", request: request, room: first))
        XCTAssertEqual(client.draft, "另一条草稿")
        XCTAssertEqual(try store.room(first, host: "busy-desktop")?.draft, "继续之前的任务")
    }

    func testProgressIsUpdatedInPlaceAndReconnectRecoversTheWholeReply() throws {
        let store = try makeStore()
        let first = ProjectChatClient(store: store)
        var sent: [ChatPacket] = []
        first.bindLocal(hostID: "progress-host") { sent.append($0) }
        first.open(project: "p", thread: "t")
        first.showHistory(UUID())
        let room = try XCTUnwrap(first.room)
        let initial = try XCTUnwrap(sent.last { $0.kind == "syncThread" })
        let progress = ChatLine(role: "progress", text: "已检查", origin: .host, codexTurnID: "turn")
        first.receive(ChatPacket(kind: "threadDelta", room: room, lines: [progress], thread: "t", lastTurnID: "turn",
                                 syncRequestID: initial.request, needsTurnRefresh: true))
        first.receive(ChatPacket(kind: "pong", room: room, thread: "t"))
        let follow = try XCTUnwrap(sent.last { $0.kind == "syncThread" })
        XCTAssertNotEqual(initial.request, follow.request)
        XCTAssertEqual(follow.afterTurnID, "turn")
        var revised = progress
        revised.text += "两个项目"
        first.receive(ChatPacket(kind: "threadDelta", room: room, lines: [revised], thread: "t",
                                 hasMoreHistory: true, syncRequestID: follow.request))
        first.receive(ChatPacket(kind: "threadDelta", room: room, lines: [progress], thread: "t", syncRequestID: initial.request))
        XCTAssertEqual(first.lines.map(\.text), [revised.text])
        let final = ChatLine(role: "assistant", text: String(repeating: "完整答复🙂\n", count: 2400),
                             origin: .host, codexTurnID: "turn", turnSequence: 1)
        let packet = ChatPacket(kind: "threadDelta", room: room, lines: [final], thread: "t", lastTurnID: "turn",
                                hasMoreHistory: false, syncRequestID: follow.request, needsTurnRefresh: false)
        let parts = packet.splittingLongSyncLine()
        XCTAssertGreaterThan(parts.count, 2)
        first.receive(parts[0])
        XCTAssertEqual(first.lines.map(\.text), [revised.text])
        let next = ProjectChatClient(store: store)
        next.bindLocal(hostID: "progress-host") { sent.append($0) }
        next.open(room: room)
        let resync = try XCTUnwrap(sent.last { $0.kind == "syncThread" })
        XCTAssertEqual(resync.afterTurnID, "turn")
        next.receive(parts[1])
        var recovered = packet
        recovered.syncRequestID = resync.request
        for part in recovered.splittingLongSyncLine() {
            let data = try JSONEncoder().encode(part)
            XCTAssertLessThan(data.count, 64 * 1024)
            next.receive(try JSONDecoder().decode(ChatPacket.self, from: data))
        }
        XCTAssertEqual(next.lines.map(\.text), [revised.text, final.text])
        let displayed = ChatTimelineBuilder.build(lines: next.lines).compactMap { entry -> String? in
            if case .line(let line, _) = entry { return line.text }
            return nil
        }
        XCTAssertEqual(displayed, [revised.text, final.text])
    }

    func testRepeatedDirectTurnNoticesAndHistoryKeepOneReplyAndTheRightUser() throws {
        let client = ProjectChatClient(store: try makeStore())
        var sent: [ChatPacket] = []
        client.bindLocal(hostID: "direct") { sent.append($0) }
        client.open(project: "p")
        let room = try XCTUnwrap(client.room)
        client.post("第一问")
        let first = try XCTUnwrap(sent.last { $0.kind == "text" }?.request)
        client.post("第二问")
        client.receive(ChatPacket(kind: "thread", room: room, thread: "t", turnID: "turn", clientMessageID: first))
        client.receive(ChatPacket(kind: "thread", room: room, thread: "t", turnID: "turn"))
        var preview = ChatLine(role: "assistant", text: "预览", codexTurnID: "turn")
        preview.isReplyPreview = true
        let live = ChatPacket(kind: "lines", room: room, lines: [preview], thread: "t", turnID: "turn")
        client.receive(live)
        let final = ChatLine(role: "assistant", text: "原会话完整答复", codexTurnID: "turn", turnSequence: 1)
        client.receive(ChatPacket(kind: "threadDelta", room: room, lines: [final], thread: "t"))
        client.receive(live)
        XCTAssertEqual(client.lines.filter { $0.role == "assistant" }.map(\.text), [final.text])
        XCTAssertEqual(client.lines.first { $0.id == first }?.codexTurnID, "turn")
        XCTAssertNil(client.lines.first { $0.text == "第二问" }?.codexTurnID)
    }

    func testLocalHistoryLoadsImmediatelyOfflineAndPreservesDraftAndScroll() throws {
        let store = try makeStore()
        let hostID = "host-1"
        let first = ProjectChatClient(store: store)
        var sent: [ChatPacket] = []
        first.activateLocalStorage(hostID: hostID)
        first.ready = true
        first.localSend = { sent.append($0) }
        first.receive(ChatPacket(kind: "catalog", choices: [.init(id: "proj-a", name: "Alpha")]))

        first.open(project: "proj-a")
        let room1 = try XCTUnwrap(first.room)
        first.post("第一条指令")
        XCTAssertEqual(first.lines.map(\.text), ["第一条指令"])
        XCTAssertEqual(sent.last?.kind, "text")
        XCTAssertEqual(sent.last?.project, "proj-a")

        let reply = ChatLine(role: "assistant", text: "已完成")
        first.receive(ChatPacket(kind: "lines", room: room1, project: "proj-a", lines: [reply], thread: "thread-alpha"))
        first.updateDraft("未发出的草稿", immediate: true)
        first.updateScrollID(reply.id.uuidString)
        first.flushPendingRoomPersist()

        // Cold-start a brand-new client instance while offline.
        let reloaded = ProjectChatClient(store: store)
        reloaded.activateLocalStorage(hostID: hostID)
        XCTAssertFalse(reloaded.ready)
        XCTAssertEqual(reloaded.projects.map(\.name), ["Alpha"])
        XCTAssertEqual(reloaded.room, room1)
        XCTAssertEqual(reloaded.project, "proj-a")
        XCTAssertEqual(reloaded.thread, "thread-alpha")
        XCTAssertEqual(reloaded.lines.map(\.text), ["第一条指令", "已完成"])
        XCTAssertEqual(reloaded.draft, "未发出的草稿")
        XCTAssertEqual(reloaded.scrollID, reply.id.uuidString)
    }

    func testBackgroundRoomReplyPersistsAndCatalogDoesNotOverwriteLocalRooms() throws {
        let store = try makeStore()
        let hostID = "host-2"
        let client = ProjectChatClient(store: store)
        var sent: [ChatPacket] = []
        client.activateLocalStorage(hostID: hostID)
        client.ready = true
        client.localSend = { sent.append($0) }
        client.receive(ChatPacket(kind: "catalog", choices: [.init(id: "proj-a", name: "Alpha")]))

        client.open(project: "proj-a")
        let room1 = try XCTUnwrap(client.room)
        client.post("任务 1")

        client.open(project: "proj-a")
        let room2 = try XCTUnwrap(client.room)
        XCTAssertNotEqual(room1, room2)

        // Reply for room1 arrives while user is viewing room2.
        let bgReply = ChatLine(role: "assistant", text: "后台任务 1 完成")
        client.receive(ChatPacket(kind: "lines", room: room1, project: "proj-a", lines: [bgReply], thread: "t-room1"))
        XCTAssertTrue(client.lines.isEmpty, "Current room2 must not show room1 lines")

        // Catalog refresh from Host must not wipe local room list.
        client.receive(ChatPacket(kind: "catalog", choices: [.init(id: "proj-a", name: "Alpha")]))
        XCTAssertEqual(Set(client.rooms.map(\.id)), Set([room1.uuidString, room2.uuidString]))

        // Switching back to room1 offline immediately shows persisted lines.
        client.ready = false
        client.open(room: room1)
        XCTAssertEqual(client.room, room1)
        XCTAssertEqual(client.thread, "t-room1")
        XCTAssertEqual(client.lines.map(\.text), ["任务 1", "后台任务 1 完成"])
    }

    func testDialIncludesThreadAndBoundedRecentContextAndDeleteCleansUp() throws {
        let store = try makeStore()
        let hostID = "host-3"
        let client = ProjectChatClient(store: store)
        var sent: [ChatPacket] = []
        client.activateLocalStorage(hostID: hostID)
        client.ready = true
        client.localSend = { sent.append($0) }
        client.receive(ChatPacket(kind: "catalog", choices: [.init(id: "proj-a", name: "Alpha")]))
        client.open(project: "proj-a")
        let room1 = try XCTUnwrap(client.room)
        let many = (0..<15).map { ChatLine(role: $0 % 2 == 0 ? "user" : "assistant", text: "msg-\($0)") }
        client.receive(ChatPacket(kind: "lines", room: room1, project: "proj-a", lines: many, thread: "t-voice"))

        client.dial("proj-a", room: room1)
        let dialPacket = try XCTUnwrap(sent.last { $0.kind == "dial" })
        XCTAssertEqual(dialPacket.thread, "t-voice")
        XCTAssertEqual(dialPacket.lines?.count, 12)
        XCTAssertEqual(dialPacket.lines?.first?.text, "msg-3")
        XCTAssertEqual(dialPacket.lines?.last?.text, "msg-14")

        client.deleteRoom(room1)
        XCTAssertNil(client.room)
        XCTAssertTrue(client.rooms.isEmpty)
        XCTAssertNil(try store.room(room1, host: hostID))

        client.clearHistory(for: hostID)
        XCTAssertNil(try store.host(hostID))
    }

    func testDeliveryAckUpgradesCheckmarkAndUpdatesHostPreview() throws {
        let store = try makeStore()
        let hostID = "host-delivery"
        let client = ProjectChatClient(store: store)
        client.activateLocalStorage(hostID: hostID)
        client.ready = true
        client.receive(ChatPacket(kind: "catalog", choices: [.init(id: "proj-a", name: "Alpha")]))

        let msgID = UUID()
        let roomID = try XCTUnwrap(client.appendLocalAttachmentMessage(
            id: msgID,
            text: "发送图片测试",
            attachment: ChatAttachmentMeta(kind: "photo", names: ["img.jpg"], totalBytes: 1024),
            delivered: false
        ))
        XCTAssertEqual(client.lines.last?.delivery, .sending)
        XCTAssertEqual(client.hostPreview(for: hostID)?.delivery, .sending)

        client.receive(ChatPacket(kind: "ack", request: msgID, room: roomID))
        XCTAssertEqual(client.lines.last?.delivery, .delivered)
        XCTAssertEqual(client.hostPreview(for: hostID)?.delivery, .delivered)

        client.updateDraft("待发送草稿", immediate: true)
        let draftPreview = try XCTUnwrap(client.hostPreview(for: hostID))
        XCTAssertTrue(draftPreview.isDraft)
        XCTAssertEqual(draftPreview.text, "待发送草稿")
    }

    func testStandaloneTerminalSessionIsolatedFromChatLines() throws {
        let store = try makeStore()
        let client = ProjectChatClient(store: store)
        var sent: [ChatPacket] = []
        client.activateLocalStorage(hostID: "host-term")
        client.ready = true
        client.localSend = { sent.append($0) }
        client.receive(ChatPacket(kind: "catalog", choices: [.init(id: "proj-a", name: "Alpha")]))
        client.open(project: "proj-a")

        let window = try XCTUnwrap(client.openTerminal(hostName: "Mac", initialCommand: "pwd"))
        XCTAssertEqual(sent.map(\.kind).suffix(2), ["shellOpen", "shellExec"])
        XCTAssertTrue(client.lines.isEmpty, "Terminal commands must never pollute chat room lines")
        XCTAssertEqual(window.entries.count, 1)
        let reqID = try XCTUnwrap(window.entries.first?.id)

        client.receive(ChatPacket(kind: "shellState", text: "Test Mac", cwd: "~/Projects/example"))
        XCTAssertEqual(window.hostLabel, "Test Mac")
        XCTAssertEqual(window.cwd, "~/Projects/example")

        client.receive(ChatPacket(
            kind: "shellOutput",
            request: reqID,
            text: "\u{001B}[32m/workspace/example\u{001B}[0m\n",
            exitCode: 0,
            cwd: "/workspace/example"
        ))
        XCTAssertEqual(window.entries.first?.output, "/workspace/example\n")
        XCTAssertEqual(window.entries.first?.exitCode, 0)
        XCTAssertEqual(window.entries.first?.running, false)
        XCTAssertEqual(window.cwd, "/workspace/example")
        XCTAssertTrue(client.lines.isEmpty)

        client.closeTerminal(window)
        XCTAssertTrue(client.terminalWindows.isEmpty)
        XCTAssertEqual(sent.last?.kind, "shellClose")
    }

    func testTerminalWindowsKeepTheirProjectDraftAndProcessIdentity() throws {
        let chat = ProjectChatClient(store: try makeStore())
        var sent: [ChatPacket] = []
        chat.bindLocal(hostID: "host") { sent.append($0) }
        chat.receive(ChatPacket(kind: "catalog", supportsTerminalWindows: true))
        chat.project = "first"
        let a = try XCTUnwrap(chat.openTerminal(hostName: "Mac", initialCommand: "pwd"))
        let requestA = try XCTUnwrap(a.entries.last?.id)
        a.draft = "unfinished"
        chat.project = "second"
        let b = try XCTUnwrap(chat.openTerminal(hostName: "Mac", initialCommand: "pwd"))
        let requestB = try XCTUnwrap(b.entries.last?.id)
        XCTAssertNotEqual(a.id, b.id)
        chat.receive(ChatPacket(kind: "shellOutput", request: requestA, text: "A", exitCode: 0, cwd: "/a", terminalID: a.id))
        XCTAssertTrue(b.entries[0].running)
        let count = sent.count
        chat.bringTerminalToFront(a)
        XCTAssertEqual(sent.count, count)
        XCTAssertEqual(a.draft, "unfinished")
        chat.runTerminalCommand("pwd", in: a)
        XCTAssertEqual(sent.last?.project, "first")
        XCTAssertEqual(sent.last?.terminalID, a.id)
        chat.closeTerminal(a)
        XCTAssertEqual(sent.last?.kind, "shellClose")
        XCTAssertEqual(sent.last?.terminalID, a.id)
        chat.receive(ChatPacket(kind: "shellOutput", request: requestA, text: "late", cwd: "/late", terminalID: a.id))
        XCTAssertEqual(chat.terminalWindows.map(\.id), [b.id])
        XCTAssertEqual(b.cwd, "~")
        chat.receive(ChatPacket(kind: "shellOutput", request: requestB, text: "B", exitCode: 0, cwd: "/b", terminalID: b.id))
        XCTAssertEqual(b.entries[0].output, "B")
        XCTAssertEqual(b.cwd, "/b")
    }

    func testLegacyHostReusesItsOnlyShellAndOfflineCloseWaitsForTheRightHost() throws {
        let chat = ProjectChatClient(store: try makeStore())
        var sent: [ChatPacket] = []
        chat.bindLocal(hostID: "A") { sent.append($0) }
        let first = try XCTUnwrap(chat.openTerminal(hostName: "A"))
        XCTAssertTrue(first === chat.openTerminal(hostName: "A"))
        chat.bindLocal(hostID: "B") { sent.append($0) }
        let b = try XCTUnwrap(chat.openTerminal(hostName: "B"))
        let count = sent.count
        chat.closeTerminal(first)
        XCTAssertEqual(sent.count, count)
        chat.receive(ChatPacket(kind: "catalog"))
        XCTAssertEqual(sent.count, count)
        chat.bindLocal(hostID: "A") { sent.append($0) }
        chat.receive(ChatPacket(kind: "catalog"))
        XCTAssertEqual(sent.last?.kind, "shellClose")
        XCTAssertEqual(sent.last?.terminalID, first.id)
        XCTAssertEqual(chat.terminalWindows.map(\.id), [b.id])
    }

    func testSyncSelectionAppliesProjectsExcludesThreadsAndTracksNewHostSessions() throws {
        let store = try makeStore()
        let client = ProjectChatClient(store: store)
        var sent: [ChatPacket] = []
        client.activateLocalStorage(hostID: "host-sync")
        client.ready = true
        client.localSend = { sent.append($0) }

        let nodeA = CatalogProjectNode(
            projectID: "proj-a",
            name: "Alpha",
            sessions: [
                CatalogSessionSummary(threadID: "t-1", title: "Session 1", updatedAtMs: 1_700_000_000_000),
                CatalogSessionSummary(threadID: "t-2", title: "Session 2", updatedAtMs: 1_700_000_100_000)
            ]
        )
        let nodeB = CatalogProjectNode(
            projectID: "proj-b",
            name: "Beta",
            sessions: [
                CatalogSessionSummary(threadID: "t-3", title: "Session 3", updatedAtMs: 1_700_000_200_000)
            ]
        )
        client.receive(ChatPacket(kind: "syncCatalog", catalogNodes: [nodeA, nodeB], includeAll: true))
        XCTAssertTrue(client.showSyncSelectionSheet)

        client.applySyncSelection(projectIDs: ["proj-a"], excludedThreadIDs: ["t-2"])
        XCTAssertFalse(client.showSyncSelectionSheet)
        XCTAssertEqual(client.projectGroups.map(\.projectID), ["proj-a"])
        XCTAssertEqual(client.projectGroups.first?.sessions.compactMap(\.threadID), ["t-1"])

        // Later host catalog introduces a new session t-4 under synced proj-a; t-2 stays excluded.
        let nodeA2 = CatalogProjectNode(
            projectID: "proj-a",
            name: "Alpha",
            sessions: nodeA.sessions + [
                CatalogSessionSummary(threadID: "t-4", title: "Session 4", updatedAtMs: 1_700_000_300_000)
            ]
        )
        client.receive(ChatPacket(kind: "syncCatalog", catalogNodes: [nodeA2, nodeB], includeAll: false))
        let threads = Set(client.projectGroups.first?.sessions.compactMap(\.threadID) ?? [])
        XCTAssertEqual(threads, ["t-1", "t-4"])
    }

    func testPinsSurviveReloadAndRestoreCatalogAndActivityOrder() throws {
        let store = try makeStore()
        let client = ProjectChatClient(store: store)
        client.activateLocalStorage(hostID: "test-host")
        let older = CatalogSessionSummary(threadID: "old", title: "Older", updatedAtMs: 1000)
        let newer = CatalogSessionSummary(threadID: "new", title: "Newer", updatedAtMs: 2000)
        let z = CatalogProjectNode(projectID: "z", name: "Z", sessions: [])
        let a = CatalogProjectNode(projectID: "a", name: "A", sessions: [older, newer])
        client.receive(ChatPacket(kind: "syncCatalog", catalogNodes: [z, a], includeAll: true))
        client.applySyncSelection(projectIDs: ["a", "z"], excludedThreadIDs: [])
        XCTAssertEqual(client.projectGroups.map(\.id), ["z", "a"])
        XCTAssertEqual(client.projectGroups.last?.sessions.compactMap(\.threadID), ["new", "old"])
        let room = try XCTUnwrap(client.projectGroups.last?.sessions.last?.id)
        client.toggleRoomPin(room)
        client.toggleProjectPin("a")

        let offline = ProjectChatClient(store: store)
        offline.activateLocalStorage(hostID: "test-host")
        XCTAssertEqual(offline.projectGroups.map(\.id), ["a", "z"])
        XCTAssertTrue(offline.projectGroups[0].isPinned)
        XCTAssertEqual(offline.projectGroups[0].sessions.compactMap(\.threadID), ["old", "new"])
        XCTAssertTrue(offline.projectGroups[0].sessions[0].isPinned)
        offline.toggleProjectPin("a")
        offline.toggleRoomPin(room)
        XCTAssertEqual(offline.projectGroups.map(\.id), ["z", "a"])
        XCTAssertEqual(offline.projectGroups[1].sessions.compactMap(\.threadID), ["new", "old"])

        var active = a
        active.sessions[0].updatedAtMs = 3000
        offline.receive(ChatPacket(kind: "syncCatalog", choices: [.init(id: "a", name: "A"), .init(id: "z", name: "Z")],
                                   catalogNodes: [active], includeAll: false))
        offline.open(room: room)
        XCTAssertEqual(offline.projectGroups.map(\.id), ["a", "z"])
        XCTAssertEqual(offline.projectGroups[0].sessions.compactMap(\.threadID), ["old", "new"])
        XCTAssertEqual(offline.projectGroups[0].sessions[0].updatedAt.timeIntervalSince1970, 3)
    }

    func testThreadDeltaMergesHostTurnsByTimestampDeduplicatesAndBuildsHostCapsule() throws {
        let store = try makeStore()
        let client = ProjectChatClient(store: store)
        client.activateLocalStorage(hostID: "host-delta")
        client.ready = true
        client.localSend = { _ in }
        client.receive(ChatPacket(kind: "catalog", choices: [.init(id: "proj-a", name: "Alpha")]))
        client.open(project: "proj-a")
        let roomID = try XCTUnwrap(client.room)

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = Date(timeIntervalSince1970: 1_700_000_060)
        let t2 = Date(timeIntervalSince1970: 1_700_000_120)
        let clientLine = ChatLine(role: "user", text: "手机提问", date: t0, origin: .client)
        let hostUserLine = ChatLine(
            id: ChatLine.deterministicID(threadID: "th-1", turnID: "turn-host-1", sequence: 0, role: "user"),
            role: "user",
            text: "Mac 提问",
            date: t1,
            origin: .host,
            codexTurnID: "turn-host-1",
            turnSequence: 0
        )
        let hostReplyLine = ChatLine(
            id: ChatLine.deterministicID(threadID: "th-1", turnID: "turn-host-1", sequence: 1, role: "assistant"),
            role: "assistant",
            text: "Mac 回复",
            date: t2,
            origin: .host,
            codexTurnID: "turn-host-1",
            turnSequence: 1
        )
        client.receive(ChatPacket(kind: "lines", room: roomID, project: "proj-a", lines: [clientLine], thread: "th-1"))
        client.receive(ChatPacket(kind: "threadDelta", room: roomID, project: "proj-a", lines: [hostUserLine, hostReplyLine], thread: "th-1", remoteUpdatedAtMs: Int64(t2.timeIntervalSince1970 * 1000), hasMoreHistory: false))
        // Receive duplicate delta to verify idempotency.
        client.receive(ChatPacket(kind: "threadDelta", room: roomID, project: "proj-a", lines: [hostUserLine, hostReplyLine], thread: "th-1", remoteUpdatedAtMs: Int64(t2.timeIntervalSince1970 * 1000), hasMoreHistory: false))

        XCTAssertEqual(client.lines.map(\.text), ["手机提问", "Mac 提问", "Mac 回复"])

        let entries = ChatTimelineBuilder.build(lines: client.lines, now: t2)
        let hostCapsules = entries.compactMap { entry -> String? in
            if case .capsule(_, _, let text, let isFromHost) = entry, isFromHost { return text }
            return nil
        }
        XCTAssertEqual(hostCapsules.count, 1)
        XCTAssertTrue(hostCapsules.first?.hasSuffix("· 来自 host") == true)
    }

    func testDialInterceptedWhenThirdPartyVoiceNeedsHostSetup() {
        let client = ProjectChatClient()
        var sent: [ChatPacket] = []
        client.ready = true
        client.localSend = { sent.append($0) }
        client.receive(ChatPacket(
            kind: "voiceConfig",
            voiceConfig: VoiceConfigSummary(mode: .thirdPartyRealtime, configured: false, providerName: "OpenAI Realtime")
        ))
        XCTAssertTrue(client.voiceConfig.needsHostSetup)

        client.dial("proj-a")
        XCTAssertTrue(sent.filter { $0.kind == "dial" }.isEmpty)
        XCTAssertNil(client.callID)
        XCTAssertTrue(client.showVoiceSetupGuide)
    }
}
