import XCTest
import UIKit
import SwiftUI
import WebRTC
import CryptoKit
import ForConnectCore
@testable import ForConnectClient

@MainActor final class KeyboardTests: XCTestCase {
    func testTerminalWorkspacePresentsNonDismissibleBottomSheet() async throws {
        struct OpenTerminal: View {
            @Environment(\.openTerminalWindow) var open
            var body: some View { Color.clear.task { open("Test Mac", nil) } }
        }
        let chat = ProjectChatClient()
        chat.bindLocal(hostID: "test-terminal") { _ in }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let root = UIHostingController(rootView: OpenTerminal().terminalWorkspace(chat))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        for _ in 0..<40 where root.presentedViewController?.viewIfLoaded?.window == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        let terminal = try XCTUnwrap(root.presentedViewController)
        let sheet = try XCTUnwrap(terminal.sheetPresentationController)
        XCTAssertTrue(sheet.detents.contains { $0.identifier == .medium })
        XCTAssertTrue(sheet.detents.contains { $0.identifier == .large })
        XCTAssertTrue(terminal.isModalInPresentation || sheet.delegate?.presentationControllerShouldDismiss?(sheet) == false)
    }

    func testTerminalKeepsReturnFocusAndLatestOutputVisibleAfterRestore() async throws {
        let chat = ProjectChatClient()
        chat.bindLocal(hostID: "test-terminal") { _ in }
        let session = try XCTUnwrap(chat.openTerminal(hostName: "Test Mac"))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let parent = UIViewController()
        window.rootViewController = parent
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        func present() async throws -> UIViewController {
            let controller = UIHostingController(rootView: TerminalSessionSheet(chat: chat, window: session, minimize: {}, close: {}))
            controller.modalPresentationStyle = .pageSheet
            controller.sheetPresentationController?.detents = [.medium(), .large()]
            parent.present(controller, animated: false)
            try await Task.sleep(for: .milliseconds(500))
            return controller
        }
        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
        func field(in controller: UIViewController) throws -> UITextField {
            try XCTUnwrap(descendants(controller.view).compactMap { $0 as? UITextField }.first)
        }
        func transcript(in controller: UIViewController) throws -> UIScrollView {
            try XCTUnwrap(descendants(controller.view).compactMap { $0 as? UIScrollView }
                .first { $0.contentSize.height > $0.bounds.height + 20 && $0.bounds.height > 0 })
        }
        func assertAtBottom(_ scroll: UIScrollView, file: StaticString = #filePath, line: UInt = #line) {
            let gap = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height - scroll.contentOffset.y
            XCTAssertLessThanOrEqual(abs(gap), 2, file: file, line: line)
        }

        let controller = try await present()
        let input = try field(in: controller)
        XCTAssertTrue(input.isFirstResponder)
        session.draft = "pwd"
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(input.delegate?.textFieldShouldReturn?(input), false)
        let request = try XCTUnwrap(session.entries.last?.id)
        let output = (0..<180).map { "line " + String($0) }.joined(separator: "\n")
        chat.receive(ChatPacket(kind: "shellOutput", request: request, text: output, exitCode: 0, terminalID: session.id))
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(input.isFirstResponder)
        XCTAssertEqual(input.text, "")
        let scroll = try transcript(in: controller)
        assertAtBottom(scroll)
        XCTAssertLessThanOrEqual(scroll.convert(scroll.bounds, to: window).maxY, input.convert(input.bounds, to: window).minY)
        scroll.setContentOffset(.zero, animated: false)
        chat.runTerminalCommand("pwd", in: session)
        try await Task.sleep(for: .milliseconds(200))
        assertAtBottom(scroll)
        session.draft = "unsent"
        controller.dismiss(animated: false)
        try await Task.sleep(for: .milliseconds(100))
        let restored = try await present()
        let restoredInput = try field(in: restored)
        XCTAssertTrue(restoredInput.isFirstResponder)
        XCTAssertEqual(restoredInput.text, "unsent")
        assertAtBottom(try transcript(in: restored))
    }

    func testNativeClipboardTransfersActualFileContents() async throws {
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        let content = ClipboardContent.files([.init(name: "中文.txt", data: Data("中文文件内容".utf8)),
                                              .init(name: "data.bin", data: Data([0, 1, 255]))])
        let urls = try ClipboardBridge.install(content, on: board)
        defer { if let root = urls.first?.deletingLastPathComponent() { try? FileManager.default.removeItem(at: root) } }
        let restored = try await ClipboardBridge.read(from: board)
        XCTAssertEqual(restored, content)
        XCTAssertEqual(urls.count, 2)
        XCTAssertEqual(board.items[1]["public.data"] as? Data, Data([0, 1, 255]), "Other apps must be able to read the binary payload directly")
        try ClipboardBridge.install(.text("剪贴板文字"), on: board)
        let text = try await ClipboardBridge.read(from: board)
        XCTAssertEqual(text, .text("剪贴板文字"))
    }
    func testDisconnectReleasesSignalingWithoutRetainingCredentials() async throws {
        let model = ClientModel(), key = P256.Signing.PrivateKey()
        let offer = RelayPairing(service: URL(string: "https://127.0.0.1:1")!,
                                 host: .init(name: "Isolated lifetime test", publicKey: key.publicKey.x963Representation),
                                 token: String(repeating: "a", count: 43), expiresAt: Date().addingTimeInterval(60))
        for _ in 0..<30 {
            // No saved pairing is changed and the canceled worker never opens a socket.
            XCTAssertTrue(try model.debugConnect(to: offer))
            weak var transport = model.debugSignalTransport
            weak var session = model.debugSignalSession
            XCTAssertNotNil(transport); XCTAssertNotNil(session)
            model.disconnect()
            await Task.yield()
            XCTAssertNil(session); XCTAssertNil(transport)
        }
    }
    func testDesktopNavigationPersistsThroughBackgroundBeforeFirstFrame() async throws {
        let model = ClientModel(), key = P256.Signing.PrivateKey()
        let offer = RelayPairing(service: URL(string: "https://127.0.0.1:1")!,
                                 host: .init(name: "Navigation test", publicKey: key.publicKey.x963Representation),
                                 token: String(repeating: "a", count: 43), expiresAt: Date().addingTimeInterval(60))
        XCTAssertTrue(try model.debugConnect(to: offer))
        defer { model.disconnect() }
        let controller = UIHostingController(rootView: ClientRoot(model: model))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func containsDesktop(_ view: UIView) -> Bool {
            view is DesktopCanvas || view.subviews.contains(where: containsDesktop)
        }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(containsDesktop(controller.view), "The desktop must be mounted while signaling is still pending")
        XCTAssertNil(model.video)
        XCTAssertTrue(model.presentsDesktop)
        model.sceneChanged(.background)
        XCTAssertTrue(model.presentsDesktop)
        XCTAssertEqual(model.connectionState.phase, .paused)
        model.sceneChanged(.active)
        XCTAssertTrue(model.presentsDesktop)
        XCTAssertEqual(model.connectionState.phase, .connecting)
        model.disconnect()
        model.sceneChanged(.active)
        XCTAssertFalse(model.presentsDesktop)
    }
    func testCompactLandscapeReservesBottomBarWithAccessibilityText() async throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom != .phone, "Phone navigation is validated on the iPhone simulator.")
        try await assertSessionLayout(size: CGSize(width: 667, height: 320), largeText: true)
    }
    func testTabletOpensDesktopAndSimulatorBesideWiderChatRoom() async throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom != .pad)
        let model = ClientModel()
        let host = SavedHost(address: "localhost", name: "Layout Mac", port: 443, fingerprint: "layout", hostID: "layout")
        model.hosts = [host]
        model.chatHost = host.id
        model.chat.room = UUID()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let root = UIHostingController(rootView: ClientRoot(model: model))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; model.video = nil }
        let factory = RTCPeerConnectionFactory()
        model.video = factory.videoTrack(with: factory.videoSource(), trackId: "column-layout")

        func controllers(_ vc: UIViewController) -> [UIViewController] { [vc] + vc.children.flatMap(controllers) }
        for simulator in [false, true] {
            if simulator {
                model.displayCaptureSurface(.init(id: UUID(), simulator: true, width: 390, height: 844))
            }
            try await Task.sleep(for: .milliseconds(800))
            root.view.layoutIfNeeded()
            let split = try XCTUnwrap(controllers(root).compactMap { $0 as? UISplitViewController }.first)
            XCTAssertEqual(split.style, .doubleColumn)
            XCTAssertEqual(split.displayMode, .secondaryOnly)
            let desktop = try XCTUnwrap(controllers(root).compactMap { $0 as? RemoteDesktopController }.first)
            let bounds = desktop.canvas.convert(desktop.canvas.bounds, to: window)
            XCTAssertEqual(bounds.midX / window.bounds.width, 0.8, accuracy: 0.06)
            XCTAssertEqual(bounds.width / window.bounds.width, 0.4, accuracy: 0.08)
            if simulator {
                func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
                let buttons = descendants(root.view).compactMap { $0 as? UIButton }
                for label in ["回到模拟器主屏幕", "退出沉浸式模拟器"] {
                    let button = try XCTUnwrap(buttons.first { $0.accessibilityLabel == label })
                    let rect = button.convert(button.bounds, to: window)
                    XCTAssertGreaterThanOrEqual(rect.minX, bounds.minX)
                    XCTAssertLessThanOrEqual(rect.maxX, bounds.maxX + 1)
                    let hit = window.hitTest(CGPoint(x: rect.midX, y: rect.midY), with: nil)
                    XCTAssertTrue(hit === button || hit?.isDescendant(of: button) == true)
                }
            }
        }
    }

    func testTabletSidebarTilesBesideRoomWhenExpanded() async throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom != .pad)
        final class Layout: ObservableObject {
            @Published var showsList = false
        }
        struct Screen: View {
            @ObservedObject var layout: Layout
            var body: some View {
                TabletDesktopWorkspace(showsList: layout.showsList) {
                    Text("列表")
                } room: {
                    NavigationStack { Text("聊天室") }
                } desktop: {
                    Color.black
                }
            }
        }
        let layout = Layout()
        let root = UIHostingController(rootView: Screen(layout: layout))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(500))
        layout.showsList = true
        try await Task.sleep(for: .milliseconds(700))
        func controllers(_ vc: UIViewController) -> [UIViewController] { [vc] + vc.children.flatMap(controllers) }
        let split = try XCTUnwrap(controllers(root).compactMap { $0 as? UISplitViewController }.first)
        XCTAssertEqual(split.displayMode, .oneBesideSecondary)
        let list = try XCTUnwrap(split.viewController(for: .primary)?.view)
        let room = try XCTUnwrap(split.viewController(for: .secondary)?.view)
        let listBounds = list.convert(list.bounds, to: window)
        let roomBounds = room.convert(room.safeAreaLayoutGuide.layoutFrame, to: window)
        XCTAssertGreaterThan(listBounds.maxX, 100)
        XCTAssertGreaterThan(roomBounds.width, 200)
        XCTAssertLessThanOrEqual(listBounds.maxX, roomBounds.minX + 1)
        XCTAssertGreaterThan(window.bounds.width - roomBounds.maxX, 200)
        layout.showsList = false
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(split.displayMode, .secondaryOnly)
        XCTAssertEqual(split.view.bounds.width / window.bounds.width, 0.6, accuracy: 0.02)
    }

    func testTabletKeepsDesktopAndKeyboardCompositionAvailable() async throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom != .pad, "Tablet layout is validated on the iPad simulator.")
        let model = ClientModel(), factory = RTCPeerConnectionFactory()
        model.video = factory.videoTrack(with: factory.videoSource(), trackId: "ipad-layout")
        let controller = RemoteDesktopController(model: model, hardwareKeyboardAvailable: { true })
        controller.loadViewIfNeeded()
        controller.view.frame = .init(x: 0, y: 0, width: 1366, height: 1024)
        controller.view.layoutIfNeeded()
        XCTAssertEqual(controller.canvas.bounds.width, 1366)
        XCTAssertEqual(controller.canvas.bounds.height, 1024)
        controller.textInput.setMarkedText("zhongwen", selectedRange: .init(location: 8, length: 0))
        model.cursor.point = .init(x: 0.8, y: 0.8); controller.update()
        XCTAssertNotNil(controller.textInput.markedTextRange)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertNotNil(controller.textInput.inputView)
        model.video = nil
    }
    func testCursorUpdatesDoNotReloadKeyboardOrDiscardComposition() async throws {
        final class CountingInput: RemoteTextInput {
            var reloads = 0
            override func reloadInputViews() { reloads += 1; super.reloadInputViews() }
        }
        let model = ClientModel(), input = CountingInput()
        model.showKeyboard = true
        var hardware = false
        let controller = RemoteDesktopController(model: model, textInput: input, hardwareKeyboardAvailable: { hardware })
        controller.loadViewIfNeeded()
        try await Task.sleep(for: .milliseconds(20))
        let initial = input.reloads
        input.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0))
        for index in 0..<100 {
            model.cursor.point = .init(x: Double(index) / 100, y: 0.5); controller.update()
        }
        XCTAssertEqual(input.reloads, initial)
        XCTAssertNotNil(input.markedTextRange)
        hardware = true; model.showKeyboard = false; controller.update()
        XCTAssertEqual(input.reloads, initial, "UIKit keyboard work must not re-enter the SwiftUI update")
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(input.reloads, initial + 1)
        XCTAssertNotNil(input.inputView, "Hardware keyboard keeps focus without presenting software keys")
        XCTAssertNil(input.inputAccessoryView)
        controller.update()
        XCTAssertEqual(input.reloads, initial + 1)
    }
    func testLandscapeReservesBottomBar() async throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom != .phone, "Phone navigation is validated on the iPhone simulator.")
        try await assertSessionLayout(size: CGSize(width: 844, height: 390), largeText: false)
    }
    func testFittedFramesFillCanvasAfterRotation() async throws {
        let factory = RTCPeerConnectionFactory()
        let track = factory.videoTrack(with: factory.videoSource(), trackId: "fit-rotation")
        let canvas = DesktopCanvas()
        canvas.setTrack(track)
        defer { canvas.setTrack(nil) }
        let surface = try XCTUnwrap(canvas.surface)
        let viewports = [CGSize(width: 730, height: 390), CGSize(width: 390, height: 742),
                         CGSize(width: 1366, height: 960)]
        for (index, viewport) in viewports.enumerated() {
            canvas.bounds = CGRect(origin: .zero, size: viewport)
            let size = RemoteDesktopResolution.fit.logicalSize(in: viewport)
            var pixelBuffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, Int(size.width), Int(size.height),
                                               kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                               [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
                                               &pixelBuffer), kCVReturnSuccess)
            let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: try XCTUnwrap(pixelBuffer)),
                                      rotation: ._0, timeStampNs: Int64(index + 1) * 33_333_333)
            surface.sink.renderFrame(frame)
            // The sink presents on the main queue before this layout check.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            canvas.layoutIfNeeded()
            XCTAssertEqual(surface.frame.width, viewport.width, accuracy: 1)
            XCTAssertEqual(surface.frame.height, viewport.height, accuracy: 1)
        }
    }
    func testNativeWindowShowsOnlyDeviceScreenAndFitsAfterRotation() throws {
        let factory = RTCPeerConnectionFactory()
        let track = factory.videoTrack(with: factory.videoSource(), trackId: "simulator-window")
        let canvas = DesktopCanvas()
        let region = CGRect(x: 0.1, y: 0.125, width: 0.8, height: 0.75)
        canvas.setCaptureSurface(.init(id: UUID(), simulator: true, width: 500, height: 800, deviceScreen: region))
        canvas.setTrack(track)
        defer { canvas.setTrack(nil) }
        let surface = try XCTUnwrap(canvas.surface)
        surface.sizeChanged?(CGSize(width: 1000, height: 1600))
        for size in [CGSize(width: 400, height: 600), CGSize(width: 800, height: 300)] {
            canvas.frame = CGRect(origin: .zero, size: size)
            canvas.layoutIfNeeded()
            let clip = try XCTUnwrap(surface.superview)
            let device = surface.convert(CGRect(x: region.minX * surface.bounds.width, y: region.minY * surface.bounds.height,
                                                width: region.width * surface.bounds.width, height: region.height * surface.bounds.height), to: clip)
            XCTAssertEqual(device, clip.bounds)
            XCTAssertTrue(clip.clipsToBounds)
            XCTAssertEqual(clip.frame.midX, canvas.bounds.midX)
            XCTAssertEqual(clip.frame.midY, canvas.bounds.midY)
            XCTAssertEqual(clip.bounds.width / clip.bounds.height, 2.0 / 3, accuracy: 0.001)
            XCTAssertEqual(clip.bounds.height, size.height)
        }
    }

    func testDeviceFitUsesCanvasOrientationAndHostLogicalLimits() throws {
        for viewport in [CGSize(width: 730, height: 390), CGSize(width: 390, height: 742),
                         CGSize(width: 1366, height: 960), CGSize(width: 1024, height: 1300)] {
            let size = RemoteDesktopResolution.fit.logicalSize(in: viewport)
            XCTAssertEqual(size.width / size.height, viewport.width / viewport.height, accuracy: 0.003)
            XCTAssertNoThrow(try DisplayConfiguration(logicalWidth: Int(size.width), logicalHeight: Int(size.height)).validate())
            if viewport.width >= 640 && viewport.height >= 480 { XCTAssertEqual(size, viewport) }
        }
        XCTAssertEqual(RemoteDesktopResolution.fit.placement, .extend)
        XCTAssertEqual(RemoteDesktopResolution.mainDisplay.placement, .mirror)
        XCTAssertEqual(RemoteDesktopResolution.compactHD.logicalSize(in: CGSize(width: 390, height: 742)),
                       CGSize(width: 1280, height: 720))
    }
    func testPortraitReservesBottomBar() async throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom != .phone, "Phone navigation is validated on the iPhone simulator.")
        try await assertSessionLayout(size: CGSize(width: 390, height: 844), largeText: false)
    }
    func testCompactSimulatorUsesFullClientInBothOrientations() async throws {
        let portrait = CGSize(width: 390, height: 844)
        for size in [portrait, CGSize(width: portrait.height, height: portrait.width)] {
            try await assertSessionLayout(size: size, largeText: size == portrait, simulator: true)
        }
    }
    private func assertSessionLayout(size: CGSize, largeText: Bool, simulator: Bool = false) async throws {
        let model = ClientModel(), factory = RTCPeerConnectionFactory()
        model.video = factory.videoTrack(with: factory.videoSource(), trackId: "phone-stack")
        model.connected = true
        if simulator {
            model.displayCaptureSurface(.init(id: UUID(), simulator: true, width: Int(size.width), height: Int(size.height)))
        }
        let root = ClientRoot(model: model).environment(\.sizeCategory, largeText ? .accessibilityExtraExtraExtraLarge : .large)
        let controller = UIHostingController(rootView: root)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        // A fixed-size child exercises the real navigation destination without
        // relying on the simulator window accepting a requested rotation.
        let parent = UIViewController()
        window.rootViewController = parent
        window.makeKeyAndVisible()
        defer { window.isHidden = true; model.video = nil }
        parent.addChild(controller)
        controller.traitOverrides.verticalSizeClass = size.width > size.height ? .compact : .regular
        if simulator { controller.traitOverrides.horizontalSizeClass = .compact }
        controller.safeAreaRegions = []
        if simulator {
            controller.additionalSafeAreaInsets = size.width > size.height
                ? UIEdgeInsets(top: 0, left: 32, bottom: 18, right: 32)
                : UIEdgeInsets(top: 40, left: 0, bottom: 22, right: 0)
        }
        controller.view.frame = CGRect(origin: .zero, size: size)
        parent.view.addSubview(controller.view)
        controller.didMove(toParent: parent)
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        func controllers(_ vc: UIViewController) -> [UIViewController] { [vc] + vc.children.flatMap(controllers) }
        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
        XCTAssertTrue(controllers(controller).contains { $0 is UINavigationController }, "Desktop session must use a NavigationStack")
        XCTAssertFalse(controllers(controller).contains { $0 is UISplitViewController }, "The full-screen canvas must not use a split view")
        let canvas = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? DesktopCanvas }.first)
        let bounds = canvas.convert(canvas.bounds, to: controller.view)
        let safe = controller.view.safeAreaLayoutGuide.layoutFrame
        if simulator {
            XCTAssertEqual(bounds.origin.x, 0, accuracy: 1)
            XCTAssertEqual(bounds.origin.y, 0, accuracy: 1)
            XCTAssertEqual(bounds.width, size.width, accuracy: 1)
            XCTAssertEqual(bounds.height, size.height, accuracy: 1)
            func control(_ label: String) throws -> UIButton {
                try XCTUnwrap(descendants(controller.view).compactMap { $0 as? UIButton }.first { $0.accessibilityLabel == label })
            }
            for label in ["回到模拟器主屏幕", "退出沉浸式模拟器"] {
                _ = try control(label)
            }
            // Cover the old four-second auto-hide, without needing a decoded frame or a gesture.
            try await Task.sleep(for: .milliseconds(4200))
            for label in ["回到模拟器主屏幕", "退出沉浸式模拟器"] {
                let button = try control(label)
                let rect = button.convert(button.bounds, to: controller.view)
                XCTAssertGreaterThanOrEqual(rect.height, 44)
                XCTAssertGreaterThanOrEqual(rect.width, 44)
                XCTAssertTrue(safe.contains(rect))
                let hit = controller.view.hitTest(CGPoint(x: rect.midX, y: rect.midY), with: nil)
                XCTAssertTrue(hit === button || hit?.isDescendant(of: button) == true)
            }
            try control("退出沉浸式模拟器").sendActions(for: .primaryActionTriggered)
            XCTAssertFalse(model.showingSimulator)
        } else {
            XCTAssertEqual(bounds.maxY, safe.maxY - 52, accuracy: 1)
            XCTAssertGreaterThanOrEqual(bounds.width, safe.width - 1)
        }
    }
    func testTrackpadMovesRelativelyAndClampsToDesktop() {
        let pad = VirtualTrackpadSurface(frame: CGRect(x: 0, y: 0, width: 240, height: 160))
        pad.currentPoint = { .init(x: 0.8, y: 0.2) }
        var events: [InputEvent] = []; pad.onInput = { events.append($0) }
        pad.movePointer(by: CGPoint(x: 48, y: 32))
        guard case .move(let point) = events[0] else { return XCTFail("No motion") }
        XCTAssertGreaterThan(point.x, 0.8); XCTAssertGreaterThan(point.y, 0.2)
        pad.movePointer(by: CGPoint(x: 10000, y: -10000))
        XCTAssertEqual(events.last, .move(.init(x: 1, y: 0)))
    }
    func testTrackpadCollapseReleasesDragOnlyOnce() {
        let pad = VirtualTrackpadSurface()
        var events: [InputEvent] = []; pad.onInput = { events.append($0) }
        pad.beginDrag(); pad.beginDrag()
        VirtualTrackpad.dismantleUIView(pad, coordinator: ())
        pad.endDrag()
        let point = NormalizedPoint(x: 0.5, y: 0.5)
        XCTAssertEqual(events, [.button(index: 0, down: true, point: point, clicks: 1), .button(index: 0, down: false, point: point, clicks: 1)])
    }
    func testCommittedChineseTextIsSentOnce() {
        let input = RemoteTextInput()
        var events: [InputEvent] = []
        input.onInput = { events.append($0) }
        input.insertText("中文输入")
        input.unmarkText()
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(input.text, "中文输入")
        input.commitDraft(); input.commitDraft()
        XCTAssertEqual(events, [.text("中文输入")])
        XCTAssertEqual(input.text, "")
    }
    func testMarkedPinyinIsNotSentBeforeCommit() {
        let input = RemoteTextInput()
        var events: [InputEvent] = []
        input.onInput = { events.append($0) }
        input.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0))
        XCTAssertTrue(events.isEmpty)
        input.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0))
        input.unmarkText()
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(input.text, "中文")
        input.commitDraft()
        XCTAssertEqual(events, [.text("中文")])
        input.unmarkText()
        XCTAssertEqual(events.count, 1)
    }
    func testRepeatedIdenticalCommitsAreNotDeduplicated() {
        let input = RemoteTextInput()
        var events: [InputEvent] = []
        input.onInput = { events.append($0) }
        input.insertText("哈"); input.commitDraft(); input.insertText("哈"); input.commitDraft()
        XCTAssertEqual(events, [.text("哈"), .text("哈")])
    }
    func testHardwareLettersAndOptionUseRemoteIMEWithoutChangingDraft() {
        let input = RemoteTextInput()
        input.insertText("待确认")
        var events: [InputEvent] = []
        input.onInput = { events.append($0) }
        input.hardwareKey(hid: 4, down: true, modifiers: .option)
        input.hardwareKey(hid: 4, down: true, modifiers: .option)
        input.hardwareKey(hid: 4, down: false, modifiers: .option)
        input.releaseHeldKeys()
        XCTAssertEqual(events, [.key(hid: 4, down: true, modifiers: .option, isRepeat: false),
                                .key(hid: 4, down: true, modifiers: .option, isRepeat: true),
                                .key(hid: 4, down: false, modifiers: .option, isRepeat: false), .releaseAll])
        XCTAssertEqual(input.text, "待确认")
    }
    func testSoftwareKeyboardShowsEditableDraftAboveKeyboard() async throws {
        let model = ClientModel(); model.showKeyboard = true
        let controller = RemoteDesktopController(model: model, hardwareKeyboardAvailable: { false })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller; window.makeKeyAndVisible()
        controller.loadViewIfNeeded(); controller.textInput.insertText("今天下午三点见，确认后发送。")
        try await Task.sleep(for: .milliseconds(400))
        controller.view.layoutIfNeeded()
        XCTAssertGreaterThan(controller.textInput.bounds.width, 200)
        XCTAssertGreaterThanOrEqual(controller.textInput.bounds.height, 44)
        XCTAssertEqual(controller.textInput.textColor, .label)
        XCTAssertNotNil(controller.textInput.inputAccessoryView)
        XCTAssertLessThanOrEqual(controller.textInput.frame.maxY, controller.view.keyboardLayoutGuide.layoutFrame.minY)
        XCTAssertGreaterThanOrEqual(controller.textInput.frame.minY, 0)
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.layer.render(in: UIGraphicsGetCurrentContext()!) }
        let attachment = XCTAttachment(image: image); attachment.name = "keyboard-draft-preview"; attachment.lifetime = .keepAlways
        add(attachment)
        window.isHidden = true
    }
    func testEmptyBackspaceSendsMacDelete() {
        let input = RemoteTextInput()
        var commands: [UInt16] = []
        input.onShortcut = { hid, _ in commands.append(hid) }
        input.deleteBackward()
        XCTAssertEqual(commands, [42])
    }
}
