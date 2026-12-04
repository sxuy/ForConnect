import XCTest
@testable import ForConnectClient

@MainActor final class ProjectChatTests: XCTestCase {
    private func makeStore() throws -> ChatHistoryStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ProjectChatTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return ChatHistoryStore(directory: dir, attachmentsRoot: dir.appendingPathComponent("attachments"))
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
        let config = try XCTUnwrap(sent.last { $0.kind == "modelConfigRead" })
        chat.receive(ChatPacket(kind: "modelConfigResult", request: config.request, voiceConfig: .init(), modelConfig: .init()))
        for tid in ["a", "b"] {
            let req = try XCTUnwrap(sent.last { $0.kind == "syncThread" })
            let line = ChatLine(role: "assistant", text: "缓存", codexTurnID: "turn-\(tid)")
            chat.receive(ChatPacket(kind: "threadDelta", room: req.room, lines: [line], thread: tid,
                                    remoteUpdatedAtMs: 1000, syncRequestID: req.request, pagedHistory: true))
        }
        XCTAssertTrue(chat.hasCompletedInitialSync)
        chat.open(project: "p", thread: "b")
        let visible = UUID()
        chat.showHistory(visible)
        let refresh = try XCTUnwrap(sent.last { $0.kind == "syncThread" })
        chat.receive(ChatPacket(kind: "threadDelta", room: refresh.room, lines: [], thread: "b",
                                remoteUpdatedAtMs: 1000, syncRequestID: refresh.request, pagedHistory: true))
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

    func testConfigurationBroadcastWinsOverAnOlderSaveReceiptAndIsScopedToTheHost() async throws {
        let store = try makeStore()
        let editor = ProjectChatClient(store: store)
        let viewer = ProjectChatClient(store: try makeStore())
        let previous = CodexModelConfigSummary(selectedModel: "a", version: "one")
        let latest = CodexModelConfigSummary(selectedModel: "b", selectedEffort: "high",
            access: .init(selected: ":workspace", approval: "on-request",
                          profiles: [.init(id: ":workspace", description: nil, allowed: true)], approvals: ["on-request"], namedProfiles: true),
            version: "two")
        let broadcast = ChatPacket(kind: "modelConfigChanged", modelConfig: latest, configRevision: 9)
        viewer.bindLocal(hostID: "mac") { _ in }
        editor.bindLocal(hostID: "mac") { p in
            guard p.kind == "modelConfigSet" else { return }
            XCTAssertEqual(p.configEdit?.expectedVersion, "one")
            editor.receive(broadcast)
            viewer.receive(broadcast)
            editor.receive(ChatPacket(kind: "modelConfigResult", request: p.request, modelConfig: previous, configRevision: 8))
        }
        editor.receive(ChatPacket(kind: "catalog", supportsModelConfig: true, workspaceTools: true))
        let result = try await editor.requestModelConfig(edit: .init(access: ":workspace", expectedVersion: "one"))
        XCTAssertEqual(result, latest)
        viewer.receive(ChatPacket(kind: "modelConfigChanged", modelConfig: previous, configRevision: 7))
        XCTAssertEqual(viewer.modelConfig, latest)
        XCTAssertTrue(viewer.lines.isEmpty)
        editor.ready = false
        XCTAssertEqual(editor.modelConfig, latest)
        do { _ = try await editor.requestModelConfig(); XCTFail("离线写入不能排队") } catch {}
        editor.bindLocal(hostID: "other-mac") { _ in }
        XCTAssertNil(editor.modelConfig.selectedModel)
        editor.bindLocal(hostID: "mac") { _ in }
        XCTAssertEqual(editor.modelConfig, latest)
        editor.receive(ChatPacket(kind: "modelConfigChanged", modelConfig: previous, configRevision: 1))
        XCTAssertEqual(editor.modelConfig, previous)
        let old = Data(#"{"availableModels":[{"id":"a","displayName":"A","description":"","efforts":[],"defaultEffort":"","isDefault":true}]}"#.utf8)
        let decoded = try JSONDecoder().decode(CodexModelConfigSummary.self, from: old)
        XCTAssertNil(decoded.access)
        XCTAssertTrue(try XCTUnwrap(decoded.effectiveModelOption).supportsImageInput)
    }

    func testTurnChangesSurviveFragmentationReplayAndLateHistoricalPatches() throws {
        let client = ProjectChatClient(store: try makeStore())
        client.bindLocal(hostID: "changes") { _ in }
        client.open(project: "p", thread: "t")
        let room = try XCTUnwrap(client.room)
        let id = ChatLine.deterministicID(threadID: "t", turnID: "turn", sequence: 0, role: "changes")
        let patch = ChatPatch.preview(String(repeating: "+内容\n", count: 18_000))
        let line = ChatLine(id: id, role: "changes", text: patch, origin: .host, codexTurnID: "turn", changeRevision: 2)
        let packet = ChatPacket(kind: "turnChanges", room: room, project: "p", lines: [line], thread: "t")
        let bytes = try JSONEncoder().encode(packet)
        XCTAssertGreaterThan(bytes.count, 64 * 1024)
        let parts = ChatPacketFragment.packets(for: bytes)
        client.receive(parts[1])
        XCTAssertTrue(client.lines.isEmpty)
        for part in parts {
            let wire = try JSONEncoder().encode(part)
            XCTAssertLessThan(wire.count, 48 * 1024)
            client.receive(try JSONDecoder().decode(ChatPacket.self, from: wire))
        }
        let older = ChatLine(id: id, role: "changes", text: "早期文件片段", codexTurnID: "turn")
        client.receive(ChatPacket(kind: "threadDelta", room: room, project: "p", lines: [older], thread: "t"))
        XCTAssertEqual(client.lines.map(\.text), [patch])
        var clear = line
        clear.text = ""; clear.changeRevision = 3
        client.receive(ChatPacket(kind: "turnChanges", room: room, project: "wrong", lines: [clear], thread: "t"))
        XCTAssertEqual(client.lines.map(\.text), [patch])
        client.receive(ChatPacket(kind: "turnChanges", room: room, project: "p", lines: [clear], thread: "t"))
        client.receive(packet)
        XCTAssertEqual(client.lines.map(\.text), [""])
        XCTAssertEqual(client.lines.first?.changeRevision, 3)
    }

    func testGitRepliesAndApprovalAnswersStayWithTheirRoom() async throws {
        let client = ProjectChatClient(store: try makeStore())
        var answers = [ChatPacket]()
        client.bindLocal(hostID: "git") { p in
            if p.kind == "approvalAnswer" { answers.append(p) }
            if p.kind == "gitOperation" {
                client.receive(ChatPacket(kind: "gitResult", request: p.request, room: UUID(), project: p.project, gitResult: .init(diff: "other room")))
            }
        }
        client.open(project: "p")
        let scope = try XCTUnwrap(client.workspaceScope)
        client.receive(ChatPacket(kind: "catalog", workspaceTools: true))
        do { _ = try await client.requestGit(.init(action: .status), in: scope); XCTFail("应丢弃其他房间的结果") }
        catch { XCTAssertTrue(error.localizedDescription.contains("聊天室")) }
        let prompt = ChatApproval(room: scope.room, title: "审批", detail: "在项目根目录运行测试")
        client.receive(ChatPacket(kind: "approvalRequest", approval: prompt))
        client.answerApproval(prompt, accepted: true)
        XCTAssertEqual(answers.first?.request, prompt.id)
        client.open(project: "other")
        client.answerApproval(prompt, accepted: true)
        XCTAssertEqual(answers.count, 1)
        client.ready = false
        XCTAssertTrue(client.approvals.isEmpty)
    }

    func testSyncedAttachmentKeepsLocalCopiesAfterLiveDeliveryAndHistoryReplay() async throws {
        let client = ProjectChatClient(store: try makeStore())
        client.bindLocal(hostID: "attachments") { _ in }
        client.open(project: "p", thread: "t")
        let scope = try XCTUnwrap(client.workspaceScope)
        let id = UUID()
        let meta = ChatAttachmentMeta(kind: "file", names: ["note.txt"], totalBytes: 3, transferID: id)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: source) }
        try Data("abc".utf8).write(to: source)
        let line = ChatLine(id: id, role: "user", text: "看附件", attachment: meta, origin: .host, codexTurnID: "turn")
        let delivery = ChatPacket(kind: "lines", room: scope.room, project: scope.project, lines: [line], thread: "t")
        client.receive(delivery)
        await client.cacheAttachment([source], message: id, in: scope)
        client.receive(delivery)
        client.receive(ChatPacket(kind: "threadDelta", room: scope.room, project: scope.project, lines: [line], thread: "t"))
        XCTAssertEqual(client.lines.count, 1)
        let stored = try XCTUnwrap(client.lines.first?.attachment?.localFiles?.first)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(client.attachmentFileURL(stored))), Data("abc".utf8))
        XCTAssertTrue(SyncedUserContent(line).badges.isEmpty)
        let reference = ChatAttachmentReference(room: scope.room, message: id)
        let frame = FileChannelFrame.control(.pullChatAttachment(id: UUID(), reference: reference))
        XCTAssertEqual(try FileChannelWire.decode(FileChannelWire.encode(frame)), frame)
    }

    func testAttachmentBytesCanBeRetrievedOverASeparateWebRTCChannel() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("附件.txt")
        let payload = Data(String(repeating: "内容\n", count: 18_000).utf8)
        try payload.write(to: source)
        let client = FileTransferEngine(initiator: true, iceServers: [])
        let host = FileTransferEngine(connectionID: client.connectionID, initiator: false, iceServers: [])
        defer { client.close(); host.close() }
        client.onSignal = { host.receiveSignal($0) }
        host.onSignal = { client.receiveSignal($0) }
        client.startOffer()
        try await client.waitUntilOpen(timeoutSeconds: 12)
        let reference = ChatAttachmentReference(room: UUID(), message: UUID())
        var installed = [URL]()
        let purpose = FileTransferPurposeWire.chat(requestID: reference.message, roomID: reference.room, project: "p", thread: "t", caption: "请查看")
        host.onInstallInbound = { _, urls, value in
            XCTAssertEqual(value, purpose)
            installed = try FileChannelWire.saveUniqueFiles(urls, in: root.appendingPathComponent("mac"))
            return installed
        }
        _ = try await client.sendFiles([source], purpose: purpose)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(installed.first)), payload)
        let pulled = expectation(description: "取回相同内容")
        let pullID = UUID()
        client.onInstallInbound = { id, urls, value in
            XCTAssertEqual(id, pullID)
            XCTAssertEqual(value, .downloads)
            let local = try FileChannelWire.saveUniqueFiles(urls, in: root.appendingPathComponent("phone"))
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(local.first)), payload)
            return local
        }
        host.onPullAttachment = { id, requested in
            XCTAssertEqual(requested, reference)
            Task {
                do { _ = try await host.sendFiles(installed, transferID: id, purpose: .downloads) }
                catch { XCTFail(error.localizedDescription) }
                pulled.fulfill()
            }
        }
        try client.requestRemoteSelection(pullID, attachment: reference)
        await fulfillment(of: [pulled], timeout: 12)
    }

    func testFileChannelOpenWaitEndsOnTimeout() async {
        let channel = FileTransferEngine(initiator: false, iceServers: [])
        defer { channel.close() }
        do { try await channel.waitUntilOpen(timeoutSeconds: 0.05); XCTFail("离线等待应当超时") }
        catch { XCTAssertTrue(error.localizedDescription.contains("超时")) }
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
        XCTAssertTrue(client.showSyncSelectionSheet)
        XCTAssertFalse(client.hasCompletedInitialSync)
        let config = try XCTUnwrap(sent.last { $0.kind == "modelConfigRead" })
        client.receive(ChatPacket(kind: "modelConfigResult", request: config.request, voiceConfig: .init(), modelConfig: .init()))
        let head = try XCTUnwrap(sent.last { $0.kind == "syncThread" })
        XCTAssertEqual(head.thread, "t-1")
        let newest = ChatLine(role: "assistant", text: "最新消息")
        let cursor = ChatHistoryCursor(turn: "previous", role: "user", sequence: 0)
        client.receive(ChatPacket(kind: "threadDelta", room: head.room, lines: [newest], thread: head.thread,
                                  syncRequestID: head.request, pagedHistory: true, historyCursor: cursor))
        XCTAssertFalse(try XCTUnwrap(store.host("host-sync")).hasCompletedInitialSync)
        let older = try XCTUnwrap(sent.last { $0.kind == "syncThread" })
        XCTAssertEqual(older.historyCursor, cursor)
        let first = ChatLine(role: "user", text: "较早消息", date: .distantPast)
        client.receive(ChatPacket(kind: "threadDelta", room: older.room, lines: [first], thread: older.thread,
                                  syncRequestID: older.request, pagedHistory: true))
        XCTAssertTrue(try XCTUnwrap(store.host("host-sync")).hasCompletedInitialSync)
        XCTAssertEqual(try store.room(XCTUnwrap(head.room), host: "host-sync")?.lines.map(\.id), [first.id, newest.id])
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

    func testFirstSyncRestoresEveryPageAndConfigurationOffline() throws {
        let store = try makeStore()
        let client = ProjectChatClient(store: store)
        var sent: [ChatPacket] = []
        client.bindLocal(hostID: "bootstrap") { sent.append($0) }
        let node = CatalogProjectNode(projectID: "p", name: "项目", sessions: [
            CatalogSessionSummary(threadID: "t", title: "历史", updatedAtMs: 1000)
        ])
        client.receive(ChatPacket(kind: "syncCatalog", catalogNodes: [node], includeAll: true))
        client.applySyncSelection(projectIDs: ["p"], excludedThreadIDs: [])
        let config = try XCTUnwrap(sent.last)
        let voice = VoiceConfigSummary(mode: .thirdPartyRealtime, configured: true, providerName: "测试配置")
        let model = CodexModelConfigSummary(selectedModel: "test-model")
        client.receive(ChatPacket(kind: "modelConfigResult", request: config.request, voiceConfig: voice, modelConfig: model))
        let all = (0..<45).map { index in
            ChatLine(role: "assistant", text: String(index), date: Date(timeIntervalSince1970: Double(index)),
                     codexTurnID: "turn", turnSequence: index)
        }
        for range in [25..<45, 5..<25, 0..<5] {
            let page = try XCTUnwrap(sent.last)
            XCTAssertFalse(client.hasCompletedInitialSync)
            let cursor = range.lowerBound == 0 ? nil : ChatHistoryCursor(turn: "turn", role: "assistant", sequence: range.lowerBound - 1)
            client.receive(ChatPacket(kind: "threadDelta", room: page.room, lines: Array(all[range]), thread: "t",
                                      syncRequestID: page.request, pagedHistory: true, historyCursor: cursor))
        }
        let offline = ProjectChatClient(store: store)
        offline.activateLocalStorage(hostID: "bootstrap")
        XCTAssertTrue(offline.hasCompletedInitialSync)
        XCTAssertEqual(offline.modelConfig, model)
        XCTAssertEqual(offline.voiceConfig, voice)
        offline.loadOlderHistory()
        offline.loadOlderHistory()
        XCTAssertEqual(offline.lines.map(\.id), all.map(\.id))
    }

    func testInterruptedBootstrapKeepsSelectionAndRejectsLatePages() throws {
        let store = try makeStore()
        let client = ProjectChatClient(store: store)
        var sent: [ChatPacket] = []
        client.bindLocal(hostID: "interrupted") { sent.append($0) }
        let node = CatalogProjectNode(projectID: "p", name: "项目", sessions: [
            CatalogSessionSummary(threadID: "thread", title: "会话", updatedAtMs: 1000)
        ])
        client.receive(ChatPacket(kind: "syncCatalog", catalogNodes: [node], includeAll: true))
        client.applySyncSelection(projectIDs: ["p"], excludedThreadIDs: [])
        let config = try XCTUnwrap(sent.last)
        client.receive(ChatPacket(kind: "modelConfigResult", request: config.request, voiceConfig: .init(), modelConfig: .init()))
        let page = try XCTUnwrap(sent.last)
        client.ready = false
        client.receive(ChatPacket(kind: "threadDelta", room: page.room, lines: [], thread: page.thread,
                                  syncRequestID: page.request, pagedHistory: true))
        XCTAssertTrue(client.showSyncSelectionSheet)
        XCTAssertNotNil(client.initialSyncError)
        XCTAssertNil(client.initialSyncProgress)
        let saved = try XCTUnwrap(store.host("interrupted"))
        XCTAssertFalse(saved.hasCompletedInitialSync)
        XCTAssertTrue(saved.hasSavedSyncSelection)
        XCTAssertEqual(saved.syncedProjectIDs, ["p"])
        client.ready = true
        client.receive(ChatPacket(kind: "syncCatalog", catalogNodes: [node], includeAll: true))
        client.applySyncSelection(projectIDs: ["p"], excludedThreadIDs: [])
        let retry = try XCTUnwrap(sent.last)
        client.receive(ChatPacket(kind: "modelConfigResult", request: retry.request, voiceConfig: .init(), modelConfig: .init()))
        let current = try XCTUnwrap(sent.last)
        client.receive(ChatPacket(kind: "threadDelta", room: page.room, lines: [], thread: page.thread,
                                  syncRequestID: page.request, pagedHistory: true))
        XCTAssertFalse(client.hasCompletedInitialSync)
        client.receive(ChatPacket(kind: "threadDelta", room: current.room, lines: [], thread: current.thread,
                                  syncRequestID: current.request, pagedHistory: true))
        XCTAssertTrue(client.hasCompletedInitialSync)
    }

    func testLegacyCatalogOnlySyncRestoresSelectionForBootstrap() throws {
        let data = Data(#"{"hasCompletedInitialSync":true,"syncedProjectIDs":["p"],"excludedThreadIDs":["skip"]}"#.utf8)
        let cache = try JSONDecoder().decode(CachedChatHost.self, from: data)
        XCTAssertFalse(cache.hasCompletedInitialSync)
        XCTAssertTrue(cache.hasSavedSyncSelection)
        XCTAssertEqual(cache.syncedProjectIDs, ["p"])
        XCTAssertEqual(cache.excludedThreadIDs, ["skip"])
    }

    func testPinsSurviveReloadAndRestoreCatalogAndActivityOrder() throws {
        let store = try makeStore()
        let client = ProjectChatClient(store: store)
        client.activateLocalStorage(hostID: "test-host")
        var sent: [ChatPacket] = []
        client.bindLocal(hostID: "test-host") { sent.append($0) }
        let older = CatalogSessionSummary(threadID: "old", title: "Older", updatedAtMs: 1000)
        let newer = CatalogSessionSummary(threadID: "new", title: "Newer", updatedAtMs: 2000)
        let z = CatalogProjectNode(projectID: "z", name: "Z", sessions: [])
        let a = CatalogProjectNode(projectID: "a", name: "A", sessions: [older, newer])
        client.receive(ChatPacket(kind: "syncCatalog", catalogNodes: [z, a], includeAll: true))
        client.applySyncSelection(projectIDs: ["a", "z"], excludedThreadIDs: [])
        let config = try XCTUnwrap(sent.last { $0.kind == "modelConfigRead" })
        client.receive(ChatPacket(kind: "modelConfigResult", request: config.request, voiceConfig: .init(), modelConfig: .init()))
        for _ in 0..<2 {
            let page = try XCTUnwrap(sent.last { $0.kind == "syncThread" })
            client.receive(ChatPacket(kind: "threadDelta", room: page.room, lines: [], thread: page.thread,
                                      syncRequestID: page.request, pagedHistory: true))
        }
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

    func testStreamDeltasMergeIntoSingleAssistantLineAndReplaceWithFinalLine() throws {
        let client = ProjectChatClient()
        client.ready = true
        client.localSend = { _ in }
        client.receive(ChatPacket(kind: "catalog", choices: [.init(id: "proj-a", name: "Alpha")], supportsLiveStream: true))
        client.open(project: "proj-a")
        let roomID = try XCTUnwrap(client.room)

        client.receive(ChatPacket(
            kind: "streamDelta",
            room: roomID,
            project: "proj-a",
            thread: "th-live",
            turnID: "turn-1",
            streamDelta: ChatStreamDeltaPayload(turnID: "turn-1", itemID: "item-msg-1", seq: 1, target: .finalMessage, delta: "你好，")
        ))
        client.receive(ChatPacket(
            kind: "streamDelta",
            room: roomID,
            project: "proj-a",
            thread: "th-live",
            turnID: "turn-1",
            streamDelta: ChatStreamDeltaPayload(turnID: "turn-1", itemID: "item-msg-1", seq: 2, target: .finalMessage, delta: "世界！")
        ))
        let streamingAssistants = client.lines.filter { $0.role == "assistant" }
        XCTAssertEqual(streamingAssistants.count, 1)
        XCTAssertEqual(streamingAssistants.first?.text, "你好，世界！")
        XCTAssertEqual(streamingAssistants.first?.isStreaming, true)

        let finalLine = ChatLine(
            id: ChatLine.deterministicID(threadID: "th-live", turnID: "turn-1", sequence: 1, role: "assistant"),
            role: "assistant",
            text: "你好，世界！（终稿）",
            origin: .host,
            codexTurnID: "turn-1",
            turnSequence: 1,
            codexItemID: "item-msg-1",
            isStreaming: false
        )
        client.receive(ChatPacket(kind: "lines", room: roomID, project: "proj-a", lines: [finalLine], thread: "th-live", turnID: "turn-1"))
        let finalAssistants = client.lines.filter { $0.role == "assistant" }
        XCTAssertEqual(finalAssistants.count, 1)
        XCTAssertEqual(finalAssistants.first?.text, "你好，世界！（终稿）")
        XCTAssertEqual(finalAssistants.first?.isStreaming, false)
    }

    func testTraceAutoCollapsesAfterFinalAnswerAndPreservesManualExpansion() throws {
        let client = ProjectChatClient()
        client.ready = true
        client.localSend = { _ in }
        client.receive(ChatPacket(kind: "catalog", choices: [.init(id: "proj-a", name: "Alpha")], supportsLiveStream: true))
        client.open(project: "proj-a")
        let roomID = try XCTUnwrap(client.room)

        client.receive(ChatPacket(
            kind: "streamDelta",
            room: roomID,
            project: "proj-a",
            thread: "th-trace",
            turnID: "turn-trace-1",
            streamDelta: ChatStreamDeltaPayload(turnID: "turn-trace-1", itemID: "r1", seq: 1, target: .reasoningSummary, delta: "正在分析文件结构")
        ))
        let runningTrace = try XCTUnwrap(client.lines.first(where: { $0.role == "trace" })?.turnTrace)
        XCTAssertFalse(runningTrace.collapsedByDefault)

        client.receive(ChatPacket(
            kind: "streamDelta",
            room: roomID,
            project: "proj-a",
            thread: "th-trace",
            turnID: "turn-trace-1",
            streamDelta: ChatStreamDeltaPayload(turnID: "turn-trace-1", itemID: "msg-1", seq: 2, target: .finalMessage, delta: "已完成分析。")
        ))
        let collapsedTrace = try XCTUnwrap(client.lines.first(where: { $0.role == "trace" })?.turnTrace)
        XCTAssertTrue(collapsedTrace.collapsedByDefault)

        // User manually expands the collapsed trace.
        client.toggleTraceExpansion(turnID: collapsedTrace.turnID, trace: collapsedTrace)
        XCTAssertEqual(client.traceManualExpansion[collapsedTrace.turnID], true)

        // Subsequent traceUpdated packets must not reset manual expansion.
        var updatedTrace = collapsedTrace
        updatedTrace.markCompleted(status: .completed, completedAtMs: 1_700_000_999_000)
        client.receive(ChatPacket(kind: "traceUpdated", room: roomID, project: "proj-a", thread: "th-trace", turnID: "turn-trace-1", turnTrace: updatedTrace))
        XCTAssertEqual(client.traceManualExpansion[collapsedTrace.turnID], true)
        XCTAssertEqual(client.lines.first(where: { $0.role == "trace" })?.turnTrace?.turnStatus, .completed)
    }

    func testCodexItemNormalizerCoversReasoningCommandCommentaryAndFinalMessage() {
        let reasoningRaw: [String: Any] = [
            "type": "reasoning",
            "id": "r-1",
            "summary_text": ["检查 Swift 依赖", "定位编译错误"]
        ]
        if case .traceStep(let step) = CodexItemNormalizer.normalize(reasoningRaw).kind {
            XCTAssertEqual(step.kind, .reasoning)
            XCTAssertEqual(step.title, "检查 Swift 依赖")
            XCTAssertTrue(step.detail.contains("定位编译错误"))
        } else {
            XCTFail("Expected reasoning traceStep")
        }

        let cmdRaw: [String: Any] = [
            "type": "commandExecution",
            "id": "c-1",
            "command": "/bin/zsh -lc 'swift test'",
            "cwd": "/tmp/repo",
            "aggregatedOutput": "All tests passed",
            "exitCode": 0,
            "status": "completed"
        ]
        if case .traceStep(let step) = CodexItemNormalizer.normalize(cmdRaw).kind {
            XCTAssertEqual(step.kind, .commandExecution)
            XCTAssertEqual(step.status, .completed)
            XCTAssertEqual(step.title, "swift test")
            XCTAssertEqual(step.detail, "$ swift test\nAll tests passed")
            XCTAssertEqual(step.exitCode, 0)
            XCTAssertEqual(step.cwd, "/tmp/repo")
        } else {
            XCTFail("Expected commandExecution traceStep")
        }

        let searchCmdRaw: [String: Any] = [
            "type": "commandExecution",
            "id": "c-search",
            "command": "/bin/zsh -lc 'rg -n ChatTurnTraceView Apps/Shared'",
            "commandActions": [
                ["type": "search", "query": "ChatTurnTraceView", "path": "/repo/Apps/Shared"]
            ],
            "aggregatedOutput": "Apps/Shared/ChatTurnTrace.swift:1098",
            "exitCode": 0,
            "status": "completed"
        ]
        if case .traceStep(let step) = CodexItemNormalizer.normalize(searchCmdRaw).kind {
            XCTAssertEqual(step.kind, .commandExecution)
            XCTAssertEqual(step.title, "已在 Shared 中搜索“ChatTurnTraceView”")
            XCTAssertTrue(step.detail.hasPrefix("$ rg -n ChatTurnTraceView Apps/Shared\n"))
        } else {
            XCTFail("Expected search commandExecution traceStep")
        }

        let oversizedOutput = "$ swift test --filter Trace\n" + String(repeating: "a", count: 300) + "TAIL_END_MARKER"
        let trimmedOutput = ChatTraceStep.trimOutput(oversizedOutput, maxUTF8Bytes: 120)
        XCTAssertTrue(trimmedOutput.hasPrefix("$ swift test --filter Trace\n…（已省略较早输出）\n"))
        XCTAssertTrue(trimmedOutput.hasSuffix("TAIL_END_MARKER"))

        let commentaryRaw: [String: Any] = [
            "type": "agentMessage",
            "id": "m-commentary",
            "phase": "commentary",
            "text": "先检查单元测试"
        ]
        if case .commentaryMessage(let id, let text) = CodexItemNormalizer.normalize(commentaryRaw).kind {
            XCTAssertEqual(id, "m-commentary")
            XCTAssertEqual(text, "先检查单元测试")
        } else {
            XCTFail("Expected commentaryMessage")
        }

        let finalRaw: [String: Any] = [
            "type": "agentMessage",
            "id": "m-final",
            "phase": "final_answer",
            "text": "修复已完成。"
        ]
        if case .finalAssistantMessage(let id, let text) = CodexItemNormalizer.normalize(finalRaw).kind {
            XCTAssertEqual(id, "m-final")
            XCTAssertEqual(text, "修复已完成。")
        } else {
            XCTFail("Expected finalAssistantMessage")
        }
    }

    func testQueueUpdatedAndThreadForkedRebindRoomThread() throws {
        let client = ProjectChatClient()
        client.ready = true
        client.localSend = { _ in }
        client.receive(ChatPacket(kind: "catalog", choices: [.init(id: "proj-a", name: "Alpha")], supportsLiveStream: true))
        client.open(project: "proj-a")
        let roomID = try XCTUnwrap(client.room)
        client.receive(ChatPacket(kind: "opened", room: roomID, project: "proj-a", text: "Alpha", thread: "th-old"))

        let queued = [ChatQueuedSubmissionItem(id: "q-1", clientMessageID: "c-1", text: "补一下测试")]
        client.receive(ChatPacket(kind: "queueUpdated", room: roomID, project: "proj-a", thread: "th-old", queueItems: queued))
        XCTAssertEqual(client.currentQueuedItems, queued)

        client.receive(ChatPacket(kind: "threadForked", room: roomID, project: "proj-a", text: "桌面会话已暂停，已无缝分叉继续", thread: "th-new"))
        XCTAssertEqual(client.thread, "th-new")
        XCTAssertEqual(client.toast, "桌面会话已暂停，已无缝分叉继续")
    }

    func testInlineReviewCommentBuildPromptFormat() {
        let comments = [
            ChatInlineReviewComment(filePath: "Apps/Host/HostCodexBroker.swift", startLine: 42, endLine: 42, snippet: "let timeout = 10", comment: "改成常量配置"),
            ChatInlineReviewComment(filePath: "Apps/Shared/ChatGitView.swift", startLine: 100, endLine: 105, snippet: "", comment: "补一个空状态提示")
        ]
        let prompt = ChatInlineReviewComment.buildReviewPrompt(comments)
        XCTAssertTrue(prompt.contains("1. `Apps/Host/HostCodexBroker.swift` (L42)"))
        XCTAssertTrue(prompt.contains("意见：改成常量配置"))
        XCTAssertTrue(prompt.contains("let timeout = 10"))
        XCTAssertTrue(prompt.contains("2. `Apps/Shared/ChatGitView.swift` (L100-L105)"))
        XCTAssertTrue(prompt.contains("意见：补一个空状态提示"))
    }

    func testDecisionApprovalAnswerSendsApprovalDecisionField() throws {
        let client = ProjectChatClient()
        var sent: [ChatPacket] = []
        client.ready = true
        client.localSend = { sent.append($0) }
        client.receive(ChatPacket(kind: "catalog", choices: [.init(id: "proj-a", name: "Alpha")]))
        client.open(project: "proj-a")
        let roomID = try XCTUnwrap(client.room)

        let approval = ChatApproval(
            room: roomID,
            title: "执行命令审批",
            detail: "$ swift test",
            decisions: [
                .init(id: "accept", label: "本次允许"),
                .init(id: "acceptForSession", label: "本会话允许"),
                .init(id: "decline", label: "拒绝", destructive: true)
            ]
        )
        client.receive(ChatPacket(kind: "approvalRequest", room: roomID, approval: approval))
        XCTAssertEqual(client.approvals.count, 1)

        client.answerApproval(approval, decision: "acceptForSession", accepted: true)
        let answerPacket = try XCTUnwrap(sent.last(where: { $0.kind == "approvalAnswer" }))
        XCTAssertEqual(answerPacket.request, approval.id)
        XCTAssertEqual(answerPacket.approvalDecision, "acceptForSession")
        XCTAssertEqual(answerPacket.accepted, true)
        XCTAssertTrue(client.approvals.isEmpty)
    }

    func testNormalizerHandlesRolloutDictFileChangesAndShellCommandArray() {
        let fileChangeRaw: [String: Any] = [
            "type": "FileChange",
            "id": "toolu_patch_1",
            "changes": [
                "/repo/Apps/Host/HostCodexBroker.swift": [
                    "type": "update",
                    "unified_diff": "@@ -1,1 +1,1 @@\n-old\n+new"
                ]
            ]
        ]
        if case .traceStep(let step) = CodexItemNormalizer.normalize(fileChangeRaw).kind {
            XCTAssertEqual(step.kind, .fileChange)
            XCTAssertEqual(step.title, "修改 HostCodexBroker.swift")
            XCTAssertTrue(step.detail.contains("/repo/Apps/Host/HostCodexBroker.swift"))
            XCTAssertTrue(step.detail.contains("+new"))
        } else {
            XCTFail("Expected fileChange traceStep")
        }

        let cmdRaw: [String: Any] = [
            "type": "CommandExecution",
            "id": "toolu_cmd_1",
            "command": ["/bin/zsh", "-lc", "swift test --filter Sync"],
            "aggregated_output": "Test Suite passed",
            "exit_code": 0
        ]
        if case .traceStep(let step) = CodexItemNormalizer.normalize(cmdRaw).kind {
            XCTAssertEqual(step.kind, .commandExecution)
            XCTAssertEqual(step.title, "swift test --filter Sync")
            XCTAssertTrue(step.detail.contains("$ swift test --filter Sync"))
            XCTAssertTrue(step.detail.contains("Test Suite passed"))
        } else {
            XCTFail("Expected commandExecution traceStep")
        }

        XCTAssertTrue(ChatPacketFragment.kinds.contains("threadDelta"))
    }

    func testSameThreadRealtimeSyncAndMidStreamUnifiedSend() throws {
        let client = ProjectChatClient()
        var sent: [ChatPacket] = []
        client.ready = true
        client.localSend = { sent.append($0) }
        client.receive(ChatPacket(kind: "catalog", choices: [.init(id: "proj-a", name: "Alpha")], supportsLiveStream: true))
        client.open(project: "proj-a")
        let roomID = try XCTUnwrap(client.room)
        client.receive(ChatPacket(kind: "opened", room: roomID, project: "proj-a", text: "Alpha", thread: "th-shared"))

        // Host starts a turn and streams user message + reasoning + assistant output to Client.
        let hostUserID = UUID()
        client.receive(ChatPacket(
            kind: "turnStateChanged",
            room: roomID,
            project: "proj-a",
            thread: "th-shared",
            turnID: "turn-1",
            threadSettings: ChatThreadLiveSettings(threadID: "th-shared", activeTurnID: "turn-1", ownerKind: "desktop")
        ))
        XCTAssertTrue(client.isCurrentTurnRunning)

        client.receive(ChatPacket(
            kind: "lines",
            room: roomID,
            project: "proj-a",
            lines: [ChatLine(id: hostUserID, role: "user", text: "桌面端发出的问题", origin: .host, codexTurnID: "turn-1", turnSequence: 0)],
            thread: "th-shared",
            turnID: "turn-1"
        ))
        client.receive(ChatPacket(
            kind: "streamDelta",
            room: roomID,
            project: "proj-a",
            thread: "th-shared",
            turnID: "turn-1",
            streamDelta: ChatStreamDeltaPayload(turnID: "turn-1", itemID: "rs-1", seq: 1, target: .reasoningText, delta: "正在定位代码路径")
        ))
        client.receive(ChatPacket(
            kind: "streamDelta",
            room: roomID,
            project: "proj-a",
            thread: "th-shared",
            turnID: "turn-1",
            streamDelta: ChatStreamDeltaPayload(turnID: "turn-1", itemID: "msg-1", seq: 2, target: .finalMessage, delta: "已同步流式回复")
        ))

        XCTAssertTrue(client.lines.contains(where: { $0.id == hostUserID && $0.role == "user" && $0.text == "桌面端发出的问题" }))
        XCTAssertTrue(client.lines.contains(where: { $0.role == "trace" && $0.turnTrace?.steps.first?.detail.contains("正在定位代码路径") == true }))
        XCTAssertTrue(client.lines.contains(where: { $0.role == "assistant" && $0.text == "已同步流式回复" && $0.isStreaming == true }))

        // Client can send directly while Host turn is running, staying on the same thread.
        client.post("中途追加一个要求")
        let textPacket = try XCTUnwrap(sent.last(where: { $0.kind == "text" }))
        XCTAssertEqual(textPacket.thread, "th-shared")
        XCTAssertEqual(textPacket.text, "中途追加一个要求")
        XCTAssertEqual(client.thread, "th-shared")

        // Turn completes and trace automatically collapses by default.
        client.receive(ChatPacket(
            kind: "turnStateChanged",
            room: roomID,
            project: "proj-a",
            text: "completed",
            thread: "th-shared",
            turnID: nil,
            threadSettings: ChatThreadLiveSettings(threadID: "th-shared", activeTurnID: nil, ownerKind: "ours")
        ))
        XCTAssertFalse(client.isCurrentTurnRunning)
        let traceLine = try XCTUnwrap(client.lines.first(where: { $0.role == "trace" }))
        XCTAssertEqual(traceLine.turnTrace?.collapsedByDefault, true)
    }

    func testSegmentedTraceAndCommentaryInterleavedOrdering() throws {
        let client = ProjectChatClient()
        client.ready = true
        client.localSend = { _ in }
        client.receive(ChatPacket(kind: "catalog", choices: [.init(id: "proj-a", name: "Alpha")], supportsLiveStream: true))
        client.open(project: "proj-a")
        let roomID = try XCTUnwrap(client.room)
        client.receive(ChatPacket(kind: "opened", room: roomID, project: "proj-a", text: "Alpha", thread: "th-seg"))

        let turnID = "turn-seg-1"
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let userLine = ChatLine(
            id: ChatLine.deterministicID(threadID: "th-seg", turnID: turnID, sequence: 0, role: "user"),
            role: "user",
            text: "请排查分段过程卡片顺序",
            date: baseDate,
            origin: .host,
            codexTurnID: turnID,
            turnSequence: 0
        )
        client.receive(ChatPacket(kind: "lines", room: roomID, project: "proj-a", lines: [userLine], thread: "th-seg", turnID: turnID))

        let traceSeg0 = ChatTurnTrace(
            turnID: turnID,
            segmentIndex: 0,
            turnSequence: 1,
            steps: [
                ChatTraceStep(
                    id: "step-read-1",
                    kind: .commandExecution,
                    status: .completed,
                    title: "已读取 ProjectChat.swift",
                    detail: "$ sed -n '1,80p' Apps/Shared/ProjectChat.swift",
                    startedAtMs: 1_700_000_000_100,
                    completedAtMs: 1_700_000_000_300
                )
            ],
            startedAtMs: 1_700_000_000_100,
            turnStatus: .running,
            hasFinalAnswer: false
        )
        client.receive(ChatPacket(kind: "traceUpdated", room: roomID, project: "proj-a", thread: "th-seg", turnID: turnID, turnTrace: traceSeg0))

        client.receive(ChatPacket(
            kind: "streamDelta",
            room: roomID,
            project: "proj-a",
            thread: "th-seg",
            turnID: turnID,
            streamDelta: ChatStreamDeltaPayload(
                turnID: turnID,
                itemID: "c1",
                seq: 1,
                target: .commentary,
                delta: "已定位到渲染逻辑，下面运行测试确认。",
                startedAtMs: 1_700_000_000_400,
                segmentIndex: 0,
                turnSequence: 2
            )
        ))
        let commentaryLine = ChatLine(
            id: ChatLine.deterministicID(threadID: "th-seg", turnID: turnID, sequence: 2, role: "assistant"),
            role: "assistant",
            text: "已定位到渲染逻辑，下面运行测试确认。",
            date: baseDate.addingTimeInterval(0.4),
            origin: .host,
            codexTurnID: turnID,
            turnSequence: 2,
            codexItemID: "c1",
            isStreaming: false
        )
        client.receive(ChatPacket(kind: "lines", room: roomID, project: "proj-a", lines: [commentaryLine], thread: "th-seg", turnID: turnID))

        let traceSeg1 = ChatTurnTrace(
            turnID: turnID,
            segmentIndex: 1,
            turnSequence: 3,
            steps: [
                ChatTraceStep(
                    id: "step-cmd-2",
                    kind: .commandExecution,
                    status: .completed,
                    title: "swift test",
                    detail: "$ swift test\nExecuted 10 tests, with 0 failures",
                    exitCode: 0,
                    startedAtMs: 1_700_000_000_500,
                    completedAtMs: 1_700_000_000_800
                )
            ],
            startedAtMs: 1_700_000_000_500,
            turnStatus: .running,
            hasFinalAnswer: false
        )
        client.receive(ChatPacket(kind: "traceUpdated", room: roomID, project: "proj-a", thread: "th-seg", turnID: turnID, turnTrace: traceSeg1))

        client.receive(ChatPacket(
            kind: "streamDelta",
            room: roomID,
            project: "proj-a",
            thread: "th-seg",
            turnID: turnID,
            streamDelta: ChatStreamDeltaPayload(
                turnID: turnID,
                itemID: "f1",
                seq: 2,
                target: .finalMessage,
                delta: "全部测试通过，修复完成。",
                startedAtMs: 1_700_000_000_900,
                segmentIndex: 1,
                turnSequence: 4
            )
        ))
        let finalLine = ChatLine(
            id: ChatLine.deterministicID(threadID: "th-seg", turnID: turnID, sequence: 4, role: "assistant"),
            role: "assistant",
            text: "全部测试通过，修复完成。",
            date: baseDate.addingTimeInterval(0.9),
            origin: .host,
            codexTurnID: turnID,
            turnSequence: 4,
            codexItemID: "f1",
            isStreaming: false
        )
        client.receive(ChatPacket(kind: "lines", room: roomID, project: "proj-a", lines: [finalLine], thread: "th-seg", turnID: turnID))

        XCTAssertEqual(client.lines.count, 5)
        XCTAssertEqual(client.lines.map(\.role), ["user", "trace", "assistant", "trace", "assistant"])
        XCTAssertEqual(client.lines.map(\.turnSequence), [0, 1, 2, 3, 4])
        XCTAssertEqual(client.lines[0].text, "请排查分段过程卡片顺序")

        let firstTrace = try XCTUnwrap(client.lines[1].turnTrace)
        XCTAssertEqual(firstTrace.segmentIndex, 0)
        XCTAssertEqual(firstTrace.steps.map(\.id), ["step-read-1"])
        XCTAssertTrue(firstTrace.collapsedByDefault)

        XCTAssertEqual(client.lines[2].codexItemID, "c1")
        XCTAssertEqual(client.lines[2].text, "已定位到渲染逻辑，下面运行测试确认。")
        XCTAssertEqual(client.lines[2].isStreaming, false)

        let secondTrace = try XCTUnwrap(client.lines[3].turnTrace)
        XCTAssertEqual(secondTrace.segmentIndex, 1)
        XCTAssertEqual(secondTrace.steps.map(\.id), ["step-cmd-2"])
        XCTAssertTrue(secondTrace.collapsedByDefault)

        XCTAssertEqual(client.lines[4].codexItemID, "f1")
        XCTAssertEqual(client.lines[4].text, "全部测试通过，修复完成。")
        XCTAssertEqual(client.lines[4].isStreaming, false)
    }

    func testRecentSessionListSyncsRunningStateAndClearsOnDisconnect() throws {
        let client = ProjectChatClient(store: try makeStore())
        var sent: [ChatPacket] = []
        client.bindLocal(hostID: "host-running-sync") { sent.append($0) }
        defer { client.localSend = nil }

        let initialNode = CatalogProjectNode(
            projectID: "proj-a",
            name: "Alpha",
            sessions: [
                CatalogSessionSummary(threadID: "th-run-1", title: "运行中任务", updatedAtMs: 1_700_000_200_000, isRunning: true),
                CatalogSessionSummary(threadID: "th-idle-2", title: "空闲会话", updatedAtMs: 1_700_000_100_000, isRunning: false)
            ]
        )
        client.receive(ChatPacket(kind: "syncCatalog", catalogNodes: [initialNode], includeAll: true))
        client.applySyncSelection(projectIDs: ["proj-a"], excludedThreadIDs: [])
        let config = try XCTUnwrap(sent.last { $0.kind == "modelConfigRead" })
        client.receive(ChatPacket(kind: "modelConfigResult", request: config.request, voiceConfig: .init(), modelConfig: .init()))
        for _ in 0..<2 {
            let req = try XCTUnwrap(sent.last { $0.kind == "syncThread" })
            let tid = try XCTUnwrap(req.thread)
            client.receive(ChatPacket(
                kind: "threadDelta",
                room: req.room,
                lines: [ChatLine(role: "assistant", text: "历史回复 \(tid)", codexTurnID: "turn-init-\(tid)")],
                thread: tid,
                remoteUpdatedAtMs: 1_700_000_200_000,
                syncRequestID: req.request,
                pagedHistory: true
            ))
        }

        func sessionRow(_ threadID: String) -> SessionRowItem? {
            client.projectGroups.flatMap(\.sessions).first(where: { $0.threadID == threadID })
        }

        let initialRunRow = try XCTUnwrap(sessionRow("th-run-1"))
        let initialIdleRow = try XCTUnwrap(sessionRow("th-idle-2"))
        XCTAssertTrue(initialRunRow.isRunning)
        XCTAssertFalse((initialRunRow.runningStatusText ?? "").isEmpty)
        XCTAssertFalse(initialIdleRow.isRunning)
        XCTAssertNil(initialIdleRow.runningStatusText)

        // Global turnStateChanged (thread + turnID only) toggles running state for th-idle-2.
        client.receive(ChatPacket(kind: "turnStateChanged", thread: "th-idle-2", turnID: "turn-global-2"))
        let startedIdleRow = try XCTUnwrap(sessionRow("th-idle-2"))
        XCTAssertTrue(startedIdleRow.isRunning)
        XCTAssertFalse((startedIdleRow.runningStatusText ?? "").isEmpty)

        client.receive(ChatPacket(kind: "turnStateChanged", text: "completed", thread: "th-idle-2", turnID: nil))
        let finishedIdleRow = try XCTUnwrap(sessionRow("th-idle-2"))
        XCTAssertFalse(finishedIdleRow.isRunning)
        XCTAssertNil(finishedIdleRow.runningStatusText)
        XCTAssertTrue(try XCTUnwrap(sessionRow("th-run-1")).isRunning)

        // Disconnecting clears residual running indicators across all session rows.
        client.ready = false
        let disconnectedRunRow = try XCTUnwrap(sessionRow("th-run-1"))
        let disconnectedIdleRow = try XCTUnwrap(sessionRow("th-idle-2"))
        XCTAssertFalse(disconnectedRunRow.isRunning)
        XCTAssertNil(disconnectedRunRow.runningStatusText)
        XCTAssertFalse(disconnectedIdleRow.isRunning)
        XCTAssertNil(disconnectedIdleRow.runningStatusText)
    }
}
