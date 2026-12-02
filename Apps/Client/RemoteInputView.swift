import UIKit
import GameController
import WebRTC
import SwiftUI
import ForConnectCore

struct RemoteDesktopView: UIViewControllerRepresentable {
    @ObservedObject var model: ClientModel
    var sharesWindowWithChat = false
    var chatInputFocused = false
    func makeUIViewController(context: Context) -> RemoteDesktopController { RemoteDesktopController(model: model) }
    func updateUIViewController(_ controller: RemoteDesktopController, context: Context) {
        controller.sharesWindowWithChat = sharesWindowWithChat
        controller.chatInputFocused = chatInputFocused
        controller.update()
    }
}

struct SimulatorControls: UIViewRepresentable {
    let model: ClientModel
    var showsTitles = true

    func makeUIView(context: Context) -> UIStackView {
        func button(_ title: String, symbol: String, label: String, action: @escaping () -> Void) -> UIButton {
            var configuration = UIButton.Configuration.plain()
            configuration.title = showsTitles ? title : nil
            configuration.image = UIImage(systemName: symbol)
            configuration.imagePadding = 5
            configuration.baseForegroundColor = .white
            let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in action() })
            button.accessibilityLabel = label
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            return button
        }
        let home = button("主屏幕", symbol: "house", label: "回到模拟器主屏幕") { model.sendInput(.simulatorHome) }
        let exit = button("退出", symbol: "rectangle.portrait.and.arrow.right", label: "退出沉浸式模拟器") { model.returnToDesktop() }
        let bar = UIStackView(arrangedSubviews: [home, exit])
        bar.backgroundColor = UIColor(white: 0.10, alpha: 0.91)
        bar.layer.cornerRadius = 18
        bar.layer.cornerCurve = .continuous
        return bar
    }

    func updateUIView(_ view: UIStackView, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIStackView, context: Context) -> CGSize? {
        uiView.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
    }
}

@MainActor final class RemoteDesktopController: UIViewController {
    let model: ClientModel
    let canvas = DesktopCanvas()
    let textInput: RemoteTextInput
    private let hardwareKeyboardAvailable: () -> Bool
    private let suppressedKeyboard = UIView(frame: .zero)
    private var lastSoftwareKeyboard: Bool?
    private var lastHardwareKeyboard: Bool?
    private var observers: [NSObjectProtocol] = []
    private var keyboardUpdateScheduled = false
    var sharesWindowWithChat = false
    var chatInputFocused = false
    private var keyboardFocusAllowed = false
    private var requestedSoftwareFocus = false
    init(model: ClientModel, textInput: RemoteTextInput? = nil,
         hardwareKeyboardAvailable: @escaping () -> Bool = { GCKeyboard.coalesced != nil }) {
        self.model = model; self.textInput = textInput ?? RemoteTextInput(); self.hardwareKeyboardAvailable = hardwareKeyboardAvailable
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    override func loadView() {
        view = UIView(); view.backgroundColor = .black
        canvas.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(canvas)
        NSLayoutConstraint.activate([canvas.leadingAnchor.constraint(equalTo: view.leadingAnchor), canvas.trailingAnchor.constraint(equalTo: view.trailingAnchor), canvas.topAnchor.constraint(equalTo: view.topAnchor), canvas.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
        textInput.translatesAutoresizingMaskIntoConstraints = false
        textInput.font = .preferredFont(forTextStyle: .body)
        textInput.layer.cornerRadius = 8
        textInput.autocorrectionType = .no; textInput.autocapitalizationType = .none; textInput.spellCheckingType = .no
        textInput.smartQuotesType = .no; textInput.smartDashesType = .no; textInput.smartInsertDeleteType = .no
        textInput.inputAssistantItem.leadingBarButtonGroups = []; textInput.inputAssistantItem.trailingBarButtonGroups = []
        textInput.accessibilityLabel = "远程 Mac 键盘输入"
        view.addSubview(textInput)
        NSLayoutConstraint.activate([
            textInput.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8),
            textInput.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -8),
            textInput.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -4),
            textInput.heightAnchor.constraint(equalToConstant: 52)
        ])
        textInput.onInput = { [weak model] in model?.sendInput($0) }
        textInput.onPaste = { [weak model] in model?.pasteFromKeyboard() }
        textInput.onShortcut = { [weak model] hid, modifiers in model?.shortcut(hid: hid, modifiers: modifiers) }
        textInput.onDismissKeyboard = { [weak model] in model?.showKeyboard = false }
        canvas.onInput = { [weak model] in model?.sendInput($0) }
        canvas.onGestureEnded = { [weak model] in model?.flushPointer() }
        canvas.onInteract = { [weak self] in
            guard let self, self.model.showKeyboard || self.hardwareKeyboardAvailable() else { return }
            self.textInput.becomeFirstResponder()
        }
        for name in [Notification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.updateKeyboard() } })
        }
        update()
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        keyboardFocusAllowed = true
        if !sharesWindowWithChat && UIDevice.current.userInterfaceIdiom == .pad && !model.showingSimulator { view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) }
        updateKeyboard()
    }
    override func viewWillDisappear(_ animated: Bool) {
        keyboardFocusAllowed = false
        super.viewWillDisappear(animated); textInput.releaseHeldKeys(); model.releaseInputs()
    }
    override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); model.updateViewport(canvas.bounds.size) }
    func update() {
        let generation = model.connectionState.generation
        canvas.onFirstFrame = { [weak model] in
            guard let model, model.connectionState.accepts(generation) else { return }
            model.firstVideoFrame()
        }
        canvas.setCaptureSurface(model.captureSurface)
        canvas.setTrack(model.video); canvas.setCursor(model.cursor)
        model.desktopSurface = canvas.surface
        canvas.configureTouch(trackpad: !model.showingSimulator && model.trackpadMode, sensitivity: model.pointerSensitivity, naturalScrolling: model.naturalScrolling, tapToClick: model.tapToClick)
        updateKeyboard()
    }
    private func updateKeyboard() {
        // SwiftUI calls update() inside its AttributeGraph transaction. UIKit
        // focus changes re-enter that graph, so coalesce them on the next turn.
        guard !keyboardUpdateScheduled else { return }
        keyboardUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.keyboardUpdateScheduled = false
            self.applyKeyboardState()
        }
    }
    private func applyKeyboardState() {
        let software = model.showKeyboard, hardware = !model.showingSimulator && hardwareKeyboardAvailable()
        // Cursor updates arrive many times per second. Reloading UIKit's keyboard
        // on each one interrupts composition and wastes work during gestures.
        if lastSoftwareKeyboard != software || lastHardwareKeyboard != hardware {
            lastSoftwareKeyboard = software; lastHardwareKeyboard = hardware
            textInput.backgroundColor = software ? .secondarySystemBackground : .clear
            textInput.textColor = software ? .label : .clear
            textInput.tintColor = software ? .systemBlue : .clear
            textInput.isDraftVisible = software
            textInput.accessibilityElementsHidden = !software
            textInput.inputView = software ? nil : suppressedKeyboard
            textInput.inputAccessoryView = software ? textInput.dismissBar : nil
            textInput.reloadInputViews()
        }
        if !software { requestedSoftwareFocus = false }
        if !chatInputFocused && (software || hardware) {
            guard keyboardFocusAllowed, textInput.window != nil else { return }
            // In a shared iPad window, a desktop tap claims hardware keys.
            // Cursor refreshes must leave the chat field or sidebar search focused.
            if !textInput.isFirstResponder && (!sharesWindowWithChat || (software && !requestedSoftwareFocus)) {
                textInput.becomeFirstResponder()
            }
            requestedSoftwareFocus = software && (requestedSoftwareFocus || textInput.isFirstResponder)
        } else if textInput.isFirstResponder { textInput.resignFirstResponder() }
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }
}

/// The software keyboard edits a visible draft. Physical keys always go to the
/// remote Mac, including letters, Option combinations and IME navigation keys.
class RemoteTextInput: UITextView {
    var isDraftVisible = true
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        isDraftVisible && super.point(inside: point, with: event)
    }
    var onInput: ((InputEvent) -> Void)?
    var onPaste: (() -> Void)?
    var onShortcut: ((UInt16, KeyModifiers) -> Void)?
    var onDismissKeyboard: (() -> Void)?
    lazy var dismissBar: UIToolbar = {
        let bar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        let space = UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil)
        let hide = UIBarButtonItem(title: "收起键盘", style: .done, target: self, action: #selector(dismissKeyboard))
        let send = UIBarButtonItem(title: "发送输入", style: .done, target: self, action: #selector(commitDraft))
        let clear = UIBarButtonItem(title: "清空", style: .plain, target: self, action: #selector(clearDraft))
        bar.items = [send, clear, space, hide]
        return bar
    }()
    @objc private func dismissKeyboard() { onDismissKeyboard?() }
    private var held = Set<UInt16>()
    private static let commands: [(String, UInt16)] = [("c",6),("v",25),("x",27),("a",4),("z",29),("s",22),("f",9),("w",26),("t",23),("n",17),("r",21),("p",19),("q",20)]
    override var keyCommands: [UIKeyCommand]? {
        Self.commands.flatMap { input, _ in
            [UIKeyModifierFlags.command, [.command, .shift]].map { modifiers in
                let command = UIKeyCommand(input: input, modifierFlags: modifiers, action: #selector(sendCommand(_:)))
                command.wantsPriorityOverSystemBehavior = true
                return command
            }
        }
    }
    @objc private func sendCommand(_ command: UIKeyCommand) {
        guard let entry = Self.commands.first(where: { $0.0 == command.input }) else { return }
        if entry.0 == "v", !command.modifierFlags.contains(.shift) { onPaste?() }
        else { onShortcut?(entry.1, modifiers(command.modifierFlags)) }
    }
    @objc func clearDraft() { text = "" }
    @objc func commitDraft() {
        // Let UIKit commit its candidate before reading the draft; unmarking alone
        // never transmits text, so candidate selection cannot duplicate a send.
        if markedTextRange != nil { super.unmarkText() }
        let value = text ?? ""
        guard !value.isEmpty else { return }
        text = ""
        var chunk = ""
        for character in value {
            if chunk.utf8.count + String(character).utf8.count > 4096, !chunk.isEmpty { onInput?(.text(chunk)); chunk = "" }
            chunk.append(character)
        }
        if !chunk.isEmpty { onInput?(.text(chunk)) }
    }
    override func deleteBackward() {
        if markedTextRange != nil || !text.isEmpty { super.deleteBackward(); return }
        onShortcut?(42, [])
    }
    override func paste(_ sender: Any?) { onPaste?() }
    override func copy(_ sender: Any?) { if !text.isEmpty { super.copy(sender) } else { onShortcut?(6, .command) } }
    override func cut(_ sender: Any?) { if !text.isEmpty { super.cut(sender) } else { onShortcut?(27, .command) } }
    override func selectAll(_ sender: Any?) { if !text.isEmpty { super.selectAll(sender) } else { onShortcut?(4, .command) } }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if [#selector(paste(_:)), #selector(copy(_:)), #selector(cut(_:)), #selector(selectAll(_:))].contains(action) { return true }
        return super.canPerformAction(action, withSender: sender)
    }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var remaining = Set<UIPress>()
        for press in presses {
            guard let key = press.key else { remaining.insert(press); continue }
            let hid = UInt16(key.keyCode.rawValue), flags = modifiers(key.modifierFlags)
            let commandHandled = key.modifierFlags.contains(.command) && Self.commands.contains(where: { $0.1 == hid })
            if commandHandled { remaining.insert(press); continue }
            hardwareKey(hid: hid, down: true, modifiers: flags)
        }
        if !remaining.isEmpty { super.pressesBegan(remaining, with: event) }
    }
    func hardwareKey(hid: UInt16, down: Bool, modifiers: KeyModifiers) {
        let repeated = held.contains(hid)
        if down { held.insert(hid) } else { held.remove(hid) }
        onInput?(.key(hid: hid, down: down, modifiers: modifiers, isRepeat: down && repeated))
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var remaining = Set<UIPress>()
        for press in presses {
            guard let key = press.key, held.remove(UInt16(key.keyCode.rawValue)) != nil else { remaining.insert(press); continue }
            onInput?(.key(hid: UInt16(key.keyCode.rawValue), down: false, modifiers: modifiers(key.modifierFlags), isRepeat: false))
        }
        if !remaining.isEmpty { super.pressesEnded(remaining, with: event) }
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { releaseHeldKeys(); super.pressesCancelled(presses, with: event) }
    func releaseHeldKeys() { held.removeAll(); onInput?(.releaseAll) }
    private func modifiers(_ flags: UIKeyModifierFlags) -> KeyModifiers {
        var value: KeyModifiers = []
        if flags.contains(.shift) { value.insert(.shift) }; if flags.contains(.control) { value.insert(.control) }
        if flags.contains(.alternate) { value.insert(.option) }; if flags.contains(.command) { value.insert(.command) }
        if flags.contains(.alphaShift) { value.insert(.capsLock) }; return value
    }
}

final class DesktopCanvas: UIView, UIPointerInteractionDelegate, UIGestureRecognizerDelegate {
    private(set) var surface: DesktopVideoSurface?
    private let videoClip = UIView()
    private let fingerPad = VirtualTrackpadSurface()
    private var directGestures: [UIGestureRecognizer] = []
    private let cursorView = UIImageView(image: UIImage(systemName: "cursorarrow"))
    private var captureSurface: CaptureSurface?
    private var hasVideoSize = false
    private var track: RTCVideoTrack?
    private var desktopSize = CGSize(width: 1366, height: 1024)
    private var point = NormalizedPoint(x: 0.5, y: 0.5)
    private var hotSpot = CGPoint.zero
    private var cursorSize = CGSize(width: 20, height: 24)
    private var cursorImageData: Data?
    private var zoom: CGFloat = 1
    private var zoomOffset = CGPoint.zero

    private var simulatorFingers: [UITouch] = []
    private var ignoringRemainingFinger = false
    private var directTouch: UITouch?
    private var pressing = false
    private var indirectButton: Int?
    var onInput: ((InputEvent) -> Void)?
    var onFirstFrame: (() -> Void)?
    var onInteract: (() -> Void)?
    var onGestureEnded: (() -> Void)?
    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true; backgroundColor = .black; isMultipleTouchEnabled = true
        videoClip.clipsToBounds = true; videoClip.isUserInteractionEnabled = false
        addSubview(videoClip)
        addSubview(fingerPad); fingerPad.isHidden = true
        fingerPad.currentPoint = { [weak self] in self?.point ?? .init(x: 0.5, y: 0.5) }
        fingerPad.onInput = { [weak self] event in
            guard let self else { return }
            if case .move(let point) = event { self.point = point; self.layoutCursor() }
            self.onInteract?(); self.onInput?(event)
        }
        fingerPad.onGestureEnded = { [weak self] in self?.onGestureEnded?() }
        cursorView.tintColor = .white; cursorView.isUserInteractionEnabled = false
        cursorView.layer.shadowColor = UIColor.black.cgColor; cursorView.layer.shadowOpacity = 0.8; cursorView.layer.shadowRadius = 1; addSubview(cursorView)
        addInteraction(UIPointerInteraction(delegate: self))
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hover(_:))); addGestureRecognizer(hover)
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(trackpadScroll(_:)))
        scroll.allowedScrollTypesMask = .all; scroll.allowedTouchTypes = []; scroll.cancelsTouchesInView = false; addGestureRecognizer(scroll)
        let right = UITapGestureRecognizer(target: self, action: #selector(rightTap(_:))); right.numberOfTouchesRequired = 2; right.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]; right.delaysTouchesBegan = false; addGestureRecognizer(right)
        let two = UIPanGestureRecognizer(target: self, action: #selector(fingerScroll(_:))); two.minimumNumberOfTouches = 2; two.maximumNumberOfTouches = 2; two.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]; two.delaysTouchesBegan = false; two.cancelsTouchesInView = false; addGestureRecognizer(two)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:))); pinch.delegate = self; addGestureRecognizer(pinch)
        directGestures = [right, two, pinch]
        accessibilityLabel = "远程 Mac 桌面"
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    private var visibleRegion: CGRect {
        captureSurface?.deviceScreen ?? CGRect(x: 0, y: 0, width: 1, height: 1)
    }
    private var videoRect: CGRect {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        let region = visibleRegion
        let width = desktopSize.width * region.width, height = desktopSize.height * region.height
        let scale = min(bounds.width / width, bounds.height / height) * zoom
        let size = CGSize(width: width * scale, height: height * scale)
        return CGRect(x: (bounds.width - size.width) / 2 + zoomOffset.x, y: (bounds.height - size.height) / 2 + zoomOffset.y, width: size.width, height: size.height)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        videoClip.frame = videoRect
        let region = visibleRegion
        let w = videoClip.bounds.width / region.width, h = videoClip.bounds.height / region.height
        surface?.frame = CGRect(x: -region.minX * w, y: -region.minY * h, width: w, height: h)
        fingerPad.frame = bounds
        layoutCursor()
    }
    func setCaptureSurface(_ next: CaptureSurface?) {
        guard captureSurface != next else { return }
        // Even two different iPhones can have identical frame dimensions.
        // Discard the old renderer and wait for a frame on the new surface.
        setTrack(nil)
        pressing = false; directTouch = nil; indirectButton = nil
        simulatorFingers = []; ignoringRemainingFinger = false
        zoom = 1; zoomOffset = .zero
        captureSurface = next
        cursorView.isHidden = next?.simulator == true
        accessibilityLabel = next?.simulator == true ? "远程模拟器" : "远程 Mac 桌面"
        updateSurfaceVisibility()
        setNeedsLayout()
    }
    private func updateSurfaceVisibility() {
        let matches = captureSurface.map {
            hasVideoSize && abs((desktopSize.width / desktopSize.height) / (CGFloat($0.width) / CGFloat($0.height)) - 1) < 0.02
        } ?? true
        isUserInteractionEnabled = matches
        surface?.isHidden = !matches
    }
    func configureTouch(trackpad: Bool, sensitivity: Double, naturalScrolling: Bool, tapToClick: Bool) {
        if fingerPad.isHidden == trackpad { releasePress(); fingerPad.endDrag(); fingerPad.isHidden = !trackpad }
        directGestures.forEach { $0.isEnabled = !trackpad && captureSurface?.simulator != true }
        fingerPad.sensitivity = sensitivity; fingerPad.naturalScrolling = naturalScrolling; fingerPad.tapToClick = tapToClick
        fingerPad.desktopAspectRatio = Double(desktopSize.width / max(1, desktopSize.height))
    }
    func setTrack(_ next: RTCVideoTrack?) {
        guard track !== next else { return }
        if let surface { track?.remove(surface.sink); surface.removeFromSuperview() }
        track = next; hasVideoSize = false
        surface = nil
        guard let next else { return }
        let view = DesktopVideoSurface(frame: videoRect)
        view.sizeChanged = { [weak self, weak view] size in
            guard let view, self?.surface === view else { return }
            self?.hasVideoSize = true
            self?.desktopSize = size
            self?.updateSurfaceVisibility()
            self?.setNeedsLayout()
        }
        view.onFirstPicture = { [weak self] in self?.onFirstFrame?() }
        videoClip.addSubview(view)
        setNeedsLayout()
        surface = view
        updateSurfaceVisibility()
        next.add(view.sink)
    }
    func setCursor(_ value: CursorState) {
        guard captureSurface?.simulator != true, value.point.isValid, value.width.isFinite, value.height.isFinite, value.hotX.isFinite, value.hotY.isFinite else { return }
        point = value.point
        if let data = value.imagePNG, data != cursorImageData, let image = UIImage(data: data) {
            cursorImageData = data; cursorView.image = image
        }
        hotSpot = CGPoint(x: value.hotX, y: value.hotY)
        cursorSize = CGSize(width: min(96, max(1, value.width)), height: min(96, max(1, value.height))); layoutCursor()
    }
    private func layoutCursor() {
        let rect = videoRect
        cursorView.frame = CGRect(x: rect.minX + point.x * rect.width - hotSpot.x, y: rect.minY + point.y * rect.height - hotSpot.y, width: cursorSize.width, height: cursorSize.height)
    }
    private func normalized(_ location: CGPoint, clamp: Bool = false) -> NormalizedPoint? {
        let rect = videoRect; guard rect.width > 0, rect.height > 0 else { return nil }
        var value = NormalizedPoint(x: (location.x - rect.minX) / rect.width, y: (location.y - rect.minY) / rect.height)
        if clamp { value.x = min(1, max(0, value.x)); value.y = min(1, max(0, value.y)) }
        return value.isValid ? value : nil
    }
    private func move(_ next: NormalizedPoint) { point = next; layoutCursor(); onInput?(.move(next)) }
    private func click(_ location: CGPoint, button: Int = 0, count: Int = 1) {
        onInteract?()
        guard let value = normalized(location, clamp: true) else { return }
        move(value)
        onInput?(.button(index: button, down: true, point: point, clicks: count))
        onInput?(.button(index: button, down: false, point: point, clicks: count))
    }
    @objc private func hover(_ gesture: UIHoverGestureRecognizer) { if let value = normalized(gesture.location(in: self)) { move(value) } }
    @objc private func trackpadScroll(_ gesture: UIPanGestureRecognizer) {
        let delta = gesture.translation(in: self); gesture.setTranslation(.zero, in: self)
        if delta != .zero { onInput?(.scroll(dx: Double(delta.x), dy: Double(delta.y), phase: gesture.state == .ended ? 3 : 2)) }
    }
    @objc private func rightTap(_ gesture: UITapGestureRecognizer) { releasePress(); click(gesture.location(in: self), button: 1) }
    @objc private func fingerScroll(_ gesture: UIPanGestureRecognizer) {
        releasePress()
        let delta = gesture.translation(in: self); gesture.setTranslation(.zero, in: self)
        if zoom > 1 { zoomOffset.x += delta.x; zoomOffset.y += delta.y; setNeedsLayout() }
        else { onInput?(.scroll(dx: Double(delta.x), dy: Double(delta.y), phase: gesture.state == .ended ? 3 : 2)) }
    }
    @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
        zoom = min(3, max(1, zoom * gesture.scale)); gesture.scale = 1
        if zoom == 1 { zoomOffset = .zero }; setNeedsLayout()
    }
    private func releasePress() {
        guard pressing || indirectButton != nil else { return }
        pressing = false; directTouch = nil
        onInput?(.button(index: indirectButton ?? 0, down: false, point: point, clicks: 1))
        indirectButton = nil
    }
    private func directTouches(in touches: Set<UITouch>, event: UIEvent?) -> [UITouch] {
        let pool = event?.allTouches ?? touches
        return pool.filter { $0.type == .direct || $0.type == .pencil }
    }
    private func sendSimulatorFingers(_ phase: SimulatorTouchPhase) {
        let region = visibleRegion
        let points = simulatorFingers.compactMap { normalized($0.location(in: self), clamp: true) }.map {
            NormalizedPoint(x: min(1, region.minX + $0.x * region.width), y: min(1, region.minY + $0.y * region.height))
        }
        guard let first = points.first else { return }
        onInput?(.simulatorTouch(phase, first, points.dropFirst().first))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if captureSurface?.simulator == true {
            if directTouches(in: touches, event: event).count > 2 {
                if !simulatorFingers.isEmpty { sendSimulatorFingers(.ended) }
                simulatorFingers = []; ignoringRemainingFinger = false
                return
            }
            guard !ignoringRemainingFinger else { return }
            let added = touches.filter { $0.type == .direct && normalized($0.location(in: self)) != nil }
                .sorted { $0.timestamp < $1.timestamp }.prefix(2 - simulatorFingers.count)
            guard !added.isEmpty else { return }
            if !simulatorFingers.isEmpty { sendSimulatorFingers(.ended) }
            simulatorFingers.append(contentsOf: added)
            sendSimulatorFingers(.began)
            return
        }
        let direct = directTouches(in: touches, event: event)
        if direct.count > 1 { releasePress(); super.touchesBegan(touches, with: event); return }
        if let touch = touches.first(where: { $0.type == .direct || $0.type == .pencil }), let value = normalized(touch.location(in: self), clamp: captureSurface?.simulator != true) {
            onInteract?(); directTouch = touch; pressing = true; move(value)
            onInput?(.button(index: 0, down: true, point: value, clicks: min(3, max(1, touch.tapCount))))
            return
        }
        guard let touch = touches.first(where: { $0.type == .indirectPointer }), let value = normalized(touch.location(in: self)) else { super.touchesBegan(touches, with: event); return }
        onInteract?(); move(value)
        let button = event?.buttonMask.contains(.secondary) == true ? 1 : 0
        pressing = button == 0; indirectButton = button
        onInput?(.button(index: button, down: true, point: value, clicks: min(3, max(1, touch.tapCount))))
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if captureSurface?.simulator == true {
            if !ignoringRemainingFinger, simulatorFingers.contains(where: touches.contains) { sendSimulatorFingers(.moved) }
            return
        }
        if directTouches(in: touches, event: event).count > 1 { releasePress(); super.touchesMoved(touches, with: event); return }
        if let touch = directTouch, touches.contains(touch), let value = normalized(touch.location(in: self), clamp: true) { move(value); return }
        if let touch = touches.first(where: { $0.type == .indirectPointer }), let value = normalized(touch.location(in: self), clamp: true) { move(value) }
        else { super.touchesMoved(touches, with: event) }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if captureSurface?.simulator == true {
            guard simulatorFingers.contains(where: touches.contains) else { return }
            if !ignoringRemainingFinger { sendSimulatorFingers(.ended) }
            simulatorFingers.removeAll(where: touches.contains)
            ignoringRemainingFinger = !simulatorFingers.isEmpty
            return
        }
        if let touch = directTouch, touches.contains(touch) {
            onInput?(.button(index: 0, down: false, point: point, clicks: 1))
            directTouch = nil; pressing = false
            return
        }
        if let button = indirectButton, touches.contains(where: { $0.type == .indirectPointer }) {
            onInput?(.button(index: button, down: false, point: point, clicks: 1)); pressing = false; indirectButton = nil
        } else { super.touchesEnded(touches, with: event) }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        simulatorFingers = []; ignoringRemainingFinger = false
        releasePress(); onInput?(.releaseAll)
    }
    func pointerInteraction(_ interaction: UIPointerInteraction, regionFor request: UIPointerRegionRequest, defaultRegion: UIPointerRegion) -> UIPointerRegion? { UIPointerRegion(rect: videoRect) }
    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? { .hidden() }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { gestureRecognizer is UIPinchGestureRecognizer }
    deinit { if let surface { track?.remove(surface.sink) } }

}

struct VirtualTrackpad: UIViewRepresentable {
    @ObservedObject var model: ClientModel
    func makeUIView(context: Context) -> VirtualTrackpadSurface {
        let pad = VirtualTrackpadSurface()
        pad.currentPoint = { [weak model] in model?.cursor.point ?? .init(x: 0.5, y: 0.5) }
        pad.onInput = { [weak model] in model?.sendInput($0) }
        pad.onGestureEnded = { [weak model] in model?.flushPointer() }
        return pad
    }
    func updateUIView(_ view: VirtualTrackpadSurface, context: Context) {
        view.sensitivity = model.pointerSensitivity
        view.naturalScrolling = model.naturalScrolling
        view.tapToClick = model.tapToClick
        view.desktopAspectRatio = model.desktopAspectRatio
    }
    static func dismantleUIView(_ view: VirtualTrackpadSurface, coordinator: ()) { view.endDrag() }
}

private final class TrackpadDisplayLinkTarget: NSObject {
    weak var owner: VirtualTrackpadSurface?
    @objc func tick(_ link: CADisplayLink) { owner?.momentumTick(link.timestamp) }
}

final class VirtualTrackpadSurface: UIView {
    var currentPoint: () -> NormalizedPoint = { .init(x: 0.5, y: 0.5) }
    var onInput: ((InputEvent) -> Void)?
    var onGestureEnded: (() -> Void)?
    var sensitivity = 1.0
    var naturalScrolling = true
    var tapToClick = true
    var desktopAspectRatio = 16.0 / 9
    private var motion = TrackpadMotion()
    private var gesture = TrackpadGesture()
    private var momentum = TrackpadMomentum()
    private var ids: [ObjectIdentifier: Int] = [:]
    private var nextID = 0
    private var heldButton: (index: Int, clicks: Int)?
    private var holdTask: Task<Void, Never>?
    private var displayLink: CADisplayLink?
    private let linkTarget = TrackpadDisplayLinkTarget()
    private let feedback = UIImpactFeedbackGenerator(style: .light)
    private var momentumBegan = false
    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true; linkTarget.owner = self
        accessibilityLabel = "虚拟触控板"
        accessibilityHint = "单指移动，轻点点击，双指滚动或右键，双击后按住或长按拖拽"
        NotificationCenter.default.addObserver(self, selector: #selector(cancelForBackground), name: UIApplication.willResignActiveNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    deinit { holdTask?.cancel(); displayLink?.invalidate(); NotificationCenter.default.removeObserver(self) }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if event?.allTouches?.contains(where: { $0.type == .indirectPointer }) == true { return nil }
        return super.hitTest(point, with: event)
    }
    override func didMoveToWindow() { super.didMoveToWindow(); if window == nil { endDrag() } }
    @objc private func cancelForBackground() { endDrag() }
    func movePointer(by delta: CGPoint, elapsed: Double = 1.0 / 60) {
        let next = motion.move(from: currentPoint(), delta: .init(x: delta.x, y: delta.y), elapsed: elapsed, aspect: desktopAspectRatio, sensitivity: sensitivity)
        onInput?(.move(next))
    }
    func click(button: Int = 0, count: Int = 1) {
        emit([.button(index: button, down: true, clicks: count), .button(index: button, down: false, clicks: count)])
    }
    func beginDrag() { if heldButton == nil { emit([.button(index: 0, down: true, clicks: 1)]) } }
    func endDrag() {
        holdTask?.cancel(); holdTask = nil
        emit(gesture.cancel()); stopMomentum()
        if let held = heldButton { emit([.button(index: held.index, down: false, clicks: held.clicks)]) }
        ids.removeAll(); motion.reset(); onGestureEnded?()
    }
    private func emit(_ actions: [TrackpadAction]) {
        for action in actions {
            switch action {
            case .move(let delta, let elapsed): movePointer(by: CGPoint(x: delta.x, y: delta.y), elapsed: elapsed)
            case .button(let index, let down, let clicks):
                if down { heldButton = (index, clicks) } else { heldButton = nil }
                onInput?(.button(index: index, down: down, point: currentPoint(), clicks: clicks))
            case .scroll(let amount, let phase):
                onInput?(.scroll(dx: min(4096, max(-4096, amount.x)), dy: min(4096, max(-4096, amount.y)), phase: phase, point: currentPoint()))
            case .momentum(let velocity):
                momentum.start(velocity: velocity, time: CACurrentMediaTime()); momentumBegan = false
                displayLink?.invalidate()
                let link = CADisplayLink(target: linkTarget, selector: #selector(TrackpadDisplayLinkTarget.tick(_:)))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
                link.add(to: .main, forMode: .common); displayLink = link
            case .feedback: feedback.impactOccurred(intensity: 0.45)
            }
        }
    }
    fileprivate func momentumTick(_ time: Double) {
        guard let delta = momentum.step(time: time) else { stopMomentum(); return }
        onInput?(.scroll(dx: delta.x, dy: delta.y, phase: 0, momentum: momentumBegan ? 2 : 1, point: currentPoint()))
        momentumBegan = true
        if !momentum.active { stopMomentum() }
    }
    private func stopMomentum() {
        if momentumBegan { onInput?(.scroll(dx: 0, dy: 0, phase: 0, momentum: 3, point: currentPoint())) }
        momentum.stop(); momentumBegan = false; displayLink?.invalidate(); displayLink = nil
    }
    private func positions(_ touches: Set<UITouch>) -> [Int: TrackpadPoint] {
        var result: [Int: TrackpadPoint] = [:]
        for touch in touches where touch.type == .direct || touch.type == .pencil {
            let key = ObjectIdentifier(touch)
            if ids[key] == nil { nextID += 1; ids[key] = nextID }
            let location = touch.location(in: self)
            result[ids[key]!] = .init(x: location.x, y: location.y)
        }
        return result
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let now = CACurrentMediaTime()
        stopMomentum()
        if !gesture.active { motion.reset() }
        gesture.tapToClick = tapToClick; gesture.naturalScrolling = naturalScrolling
        emit(gesture.begin(positions(touches), time: now))
        holdTask?.cancel()
        if let deadline = gesture.holdDeadline {
            holdTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(0, deadline - now)))
                guard !Task.isCancelled, let self else { return }
                self.emit(self.gesture.advance(time: CACurrentMediaTime()))
            }
        }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        emit(gesture.update(positions(touches), time: CACurrentMediaTime()))
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let ended = Set(touches.compactMap { ids[ObjectIdentifier($0)] })
        emit(gesture.end(ended, time: CACurrentMediaTime()))
        touches.forEach { ids.removeValue(forKey: ObjectIdentifier($0)) }
        holdTask?.cancel(); holdTask = nil
        if !gesture.active { onGestureEnded?() }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { endDrag() }
}
