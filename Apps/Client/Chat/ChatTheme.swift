import SwiftUI
import UIKit
import ForConnectCore

/// Telegram-like palette, drawn independently with SwiftUI.
enum ChatTheme {
    static let accent = Color(red: 0.16, green: 0.53, blue: 0.93)
    static let online = Color(red: 0.20, green: 0.78, blue: 0.35)
    static let callGreen = Color(red: 0.20, green: 0.72, blue: 0.38)
    static func outgoing(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.17, green: 0.32, blue: 0.47) : Color(red: 0.88, green: 1.0, blue: 0.78)
    }
    static func incoming(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.11, green: 0.15, blue: 0.20) : .white
    }
    static func meta(_ scheme: ColorScheme, outgoing: Bool) -> Color {
        if scheme == .dark { return .white.opacity(0.5) }
        return outgoing ? Color(red: 0.30, green: 0.62, blue: 0.27) : Color.black.opacity(0.4)
    }
    static func checkmarkColor(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.44, green: 0.82, blue: 1.0) : Color(red: 0.25, green: 0.69, blue: 0.29)
    }
    static func avatarColors(_ seed: String) -> [Color] {
        let palettes: [[Color]] = [
            [Color(red: 1.0, green: 0.52, blue: 0.40), Color(red: 0.95, green: 0.31, blue: 0.36)],
            [Color(red: 1.0, green: 0.76, blue: 0.33), Color(red: 0.97, green: 0.56, blue: 0.20)],
            [Color(red: 0.64, green: 0.55, blue: 1.0), Color(red: 0.47, green: 0.37, blue: 0.93)],
            [Color(red: 0.51, green: 0.85, blue: 0.43), Color(red: 0.25, green: 0.70, blue: 0.33)],
            [Color(red: 0.36, green: 0.84, blue: 0.86), Color(red: 0.18, green: 0.64, blue: 0.80)],
            [Color(red: 0.38, green: 0.72, blue: 1.0), Color(red: 0.20, green: 0.50, blue: 0.95)],
            [Color(red: 1.0, green: 0.55, blue: 0.75), Color(red: 0.92, green: 0.33, blue: 0.56)],
        ]
        let hash = seed.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palettes[hash % palettes.count]
    }
}

struct ChatWallpaper: View {
    static let patternSymbols: [String] = [
        "point.3.connected.trianglepath.dotted",
        "paperclip",
        "poweroutlet.type.b",
        "phone.bubble",
        "macstudio",
        "play.circle",
        "desktopcomputer",
        "laptopcomputer",
        "terminal",
        "cpu",
        "headphones",
        "gamecontroller",
        "camera",
        "keyboard",
        "wifi",
        "paperplane",
        "folder",
        "doc.text",
        "waveform",
        "mic",
        "video",
        "bubble.left.and.bubble.right",
        "cloud",
        "moon.stars",
        "sun.max",
        "sparkles",
        "star",
        "heart",
        "bolt",
        "umbrella",
        "cup.and.saucer",
        "music.note",
        "guitars",
        "airplane",
        "bicycle",
        "leaf",
        "flame",
        "drop",
        "bell",
        "gift",
        "crown",
        "lightbulb",
        "wand.and.stars",
        "puzzlepiece",
        "paintbrush",
        "globe",
        "binoculars",
        "graduationcap",
        "hourglass",
    ]

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground)
            Color.primary
                .opacity(scheme == .dark ? 0.09 : 0.075)
                .mask(ChatWallpaperPattern())
        }
        .ignoresSafeArea()
    }
}

/// Seamless tiled SF-symbol mosaic pattern modeled after TelegramPrototype's ChatWallpaperPattern.
struct ChatWallpaperPattern: View {
    private static let layoutSide: CGFloat = 360
    private static let patternScale: CGFloat = 1.6
    static let tileSide = layoutSide * patternScale

    static let cachedTile: UIImage = renderTile()

    var body: some View {
        Image(uiImage: Self.cachedTile)
            .resizable(resizingMode: .tile)
            .accessibilityHidden(true)
    }

    static func renderTile(scale: CGFloat = 3.0) -> UIImage {
        let side = layoutSide
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: tileSide, height: tileSide), format: format)
        let symbols = ChatWallpaper.patternSymbols
        let compactSymbols: [String] = [
            "star", "heart", "bolt", "sparkles", "music.note",
            "paperplane", "cloud", "drop", "leaf", "bell",
            "lightbulb", "paperclip", "play.circle", "moon.stars",
            "sun.max", "crown", "gift", "flame",
        ]

        struct PlacedItem {
            var x: CGFloat
            var y: CGFloat
            var radius: CGFloat
        }

        struct SplitMix64 {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E3779B97F4A7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
                return z ^ (z >> 31)
            }
            mutating func unit() -> CGFloat {
                CGFloat(next() >> 11) / CGFloat(1 << 53)
            }
            mutating func range(_ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
                lower + (upper - lower) * unit()
            }
        }

        var rng = SplitMix64(state: 0x466F72436F6E6E65)
        var placed: [PlacedItem] = []
        placed.reserveCapacity(280)

        func canPlace(x: CGFloat, y: CGFloat, radius: CGFloat, gap: CGFloat) -> Bool {
            for item in placed {
                var dx = abs(x - item.x)
                if dx > side * 0.5 { dx = side - dx }
                var dy = abs(y - item.y)
                if dy > side * 0.5 { dy = side - dy }
                let limit = radius + item.radius + gap
                if dx * dx + dy * dy < limit * limit {
                    return false
                }
            }
            return true
        }

        var iconCache: [String: UIImage] = [:]
        func resolveSymbol(_ name: String, pointSize: CGFloat, weight: UIImage.SymbolWeight) -> UIImage? {
            let rounded = Int((pointSize * 2).rounded())
            let key = "\(name)-\(rounded)-\(weight.rawValue)"
            if let hit = iconCache[key] { return hit }
            let config = UIImage.SymbolConfiguration(pointSize: CGFloat(rounded) * 0.5, weight: weight)
            guard let img = UIImage(systemName: name, withConfiguration: config)?
                .withTintColor(.black, renderingMode: .alwaysOriginal) else {
                return nil
            }
            iconCache[key] = img
            return img
        }

        return renderer.image { context in
            let cg = context.cgContext
            cg.scaleBy(x: patternScale, y: patternScale)

            func drawTiled(x: CGFloat, y: CGFloat, extent: CGFloat, radians: CGFloat, drawBlock: (CGContext) -> Void) {
                for ox in [-side, 0, side] {
                    for oy in [-side, 0, side] {
                        let px = x + ox
                        let py = y + oy
                        guard px + extent > 0, px - extent < side,
                              py + extent > 0, py - extent < side else {
                            continue
                        }
                        cg.saveGState()
                        cg.translateBy(x: px, y: py)
                        cg.rotate(by: radians)
                        drawBlock(cg)
                        cg.restoreGState()
                    }
                }
            }

            func populateSymbolLayer(
                pool: [String],
                attempts: Int,
                minSize: CGFloat,
                maxSize: CGFloat,
                weight: UIImage.SymbolWeight,
                radiusScale: CGFloat,
                gap: CGFloat
            ) {
                var cursor = Int(rng.next() % UInt64(max(1, pool.count)))
                for _ in 0..<attempts {
                    let name = pool[cursor % pool.count]
                    cursor += 1
                    let ptSize = rng.range(minSize, maxSize)
                    guard let icon = resolveSymbol(name, pointSize: ptSize, weight: weight) else { continue }
                    let drawSize = icon.size
                    let radius = max(drawSize.width, drawSize.height) * radiusScale
                    let x = rng.range(0, side)
                    let y = rng.range(0, side)
                    guard canPlace(x: x, y: y, radius: radius, gap: gap) else { continue }
                    placed.append(PlacedItem(x: x, y: y, radius: radius))
                    let radians = rng.range(-32, 32) * .pi / 180.0
                    let extent = hypot(drawSize.width, drawSize.height) * 0.55
                    drawTiled(x: x, y: y, extent: extent, radians: radians) { _ in
                        icon.draw(in: CGRect(
                            x: -drawSize.width * 0.5,
                            y: -drawSize.height * 0.5,
                            width: drawSize.width,
                            height: drawSize.height
                        ))
                    }
                }
            }

            // Multi-scale collage: hero outline illustrations -> medium icons -> small icons -> micro doodle accents.
            populateSymbolLayer(pool: symbols, attempts: 280, minSize: 23, maxSize: 30, weight: .thin, radiusScale: 0.43, gap: 1.8)
            populateSymbolLayer(pool: symbols, attempts: 620, minSize: 15, maxSize: 21, weight: .light, radiusScale: 0.44, gap: 1.5)
            populateSymbolLayer(pool: compactSymbols, attempts: 800, minSize: 10, maxSize: 14, weight: .regular, radiusScale: 0.45, gap: 1.4)

            cg.setStrokeColor(UIColor.black.cgColor)
            cg.setFillColor(UIColor.black.cgColor)
            for index in 0..<1100 {
                let kind = index % 5
                let r: CGFloat = (kind == 4) ? rng.range(1.1, 1.8) : rng.range(2.2, 4.2)
                let x = rng.range(0, side)
                let y = rng.range(0, side)
                guard canPlace(x: x, y: y, radius: r, gap: 2.2) else { continue }
                placed.append(PlacedItem(x: x, y: y, radius: r))
                let angle = rng.range(0, .pi * 2)
                drawTiled(x: x, y: y, extent: r + 2, radians: angle) { ctx in
                    ctx.setLineWidth(1.1)
                    switch kind {
                    case 0, 1:
                        ctx.strokeEllipse(in: CGRect(x: -r, y: -r, width: r * 2, height: r * 2))
                    case 2:
                        let path = UIBezierPath()
                        path.move(to: CGPoint(x: 0, y: -r))
                        path.addQuadCurve(to: CGPoint(x: r, y: 0), controlPoint: .zero)
                        path.addQuadCurve(to: CGPoint(x: 0, y: r), controlPoint: .zero)
                        path.addQuadCurve(to: CGPoint(x: -r, y: 0), controlPoint: .zero)
                        path.addQuadCurve(to: CGPoint(x: 0, y: -r), controlPoint: .zero)
                        path.lineWidth = 1.0
                        path.stroke()
                    case 3:
                        ctx.move(to: CGPoint(x: -r * 0.85, y: 0))
                        ctx.addLine(to: CGPoint(x: r * 0.85, y: 0))
                        ctx.move(to: CGPoint(x: 0, y: -r * 0.85))
                        ctx.addLine(to: CGPoint(x: 0, y: r * 0.85))
                        ctx.strokePath()
                    default:
                        ctx.fillEllipse(in: CGRect(x: -r, y: -r, width: r * 2, height: r * 2))
                    }
                }
            }
        }
    }
}

struct BotAvatar: View {
    var name: String
    var hardwareModel: String?
    var size: CGFloat = 44
    var online: Bool? = nil
    var body: some View {
        let colors = ChatTheme.avatarColors(name)
        Circle()
            .fill(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom))
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: DeviceIcon.symbol(for: hardwareModel))
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .overlay(alignment: .bottomTrailing) {
                if online == true {
                    Circle().fill(ChatTheme.online)
                        .frame(width: size * 0.28, height: size * 0.28)
                        .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: max(1.5, size * 0.05)))
                }
            }
            .accessibilityHidden(true)
    }
}

/// Bubble with a small corner on the sender side, like a Telegram tail.
struct BubbleShape: Shape {
    var outgoing: Bool
    var tail: Bool
    func path(in rect: CGRect) -> Path {
        let big: CGFloat = 17, small: CGFloat = tail ? 5 : 8
        return UnevenRoundedRectangle(topLeadingRadius: big, bottomLeadingRadius: outgoing ? big : small,
                                      bottomTrailingRadius: outgoing ? small : big, topTrailingRadius: big,
                                      style: .continuous).path(in: rect)
    }
}

/// Telegram-style single (`✓`) and overlapping double (`✓✓`) delivery checkmarks.
struct TelegramCheckmark: View {
    var state: ChatDeliveryState
    var color: Color
    var height: CGFloat = 10

    private var width: CGFloat {
        state == .delivered ? height * 1.62 : height * 1.15
    }

    var body: some View {
        Canvas { context, size in
            let stroke = StrokeStyle(lineWidth: max(1.35, size.height * 0.145), lineCap: .round, lineJoin: .round)
            let h = size.height

            var first = Path()
            first.move(to: CGPoint(x: h * 0.10, y: h * 0.56))
            first.addLine(to: CGPoint(x: h * 0.38, y: h * 0.84))
            first.addLine(to: CGPoint(x: h * 0.98, y: h * 0.18))
            context.stroke(first, with: .color(color), style: stroke)

            if state == .delivered {
                let shift = h * 0.46
                var second = Path()
                second.move(to: CGPoint(x: shift + h * 0.22, y: h * 0.68))
                second.addLine(to: CGPoint(x: shift + h * 0.38, y: h * 0.84))
                second.addLine(to: CGPoint(x: shift + h * 0.98, y: h * 0.18))
                context.stroke(second, with: .color(color), style: stroke)
            }
        }
        .frame(width: width, height: height)
        .accessibilityLabel(state == .delivered ? "已送达" : "发送中")
    }
}

/// Foundation parses CommonMark/GFM into attributed runs. Keep the inline attributes
/// while giving each block its own SwiftUI layout inside the chat bubble.
struct ChatMarkdownBlock: Identifiable {
    enum Kind {
        case paragraph, heading(Int), code(String?), rule, table
    }
    let id: Int
    var kind: Kind = .paragraph
    var text = AttributedString()
    var listDepth = 0
    var marker: String?
    var quoted = false
    var rows: [[AttributedString]] = []

    var acceptsTimestamp: Bool {
        if case .paragraph = kind { return !quoted && listDepth == 0 }
        return false
    }

    static func parse(_ source: String) -> [Self] {
        let fallback = [Self(id: 0, text: AttributedString(source))]
        guard let document = try? AttributedString(markdown: source) else { return fallback }
        var blocks: [Self] = []
        var seenItems: Set<Int> = []
        for (intent, range) in document.runs[\.presentationIntent] {
            let parts = intent?.components ?? []
            var content = AttributedString()
            for run in document[range].runs {
                if run.inlinePresentationIntent?.contains(.softBreak) == true {
                    content += AttributedString("\n")
                } else {
                    var span = AttributedString(document[run.range])
                    if run.inlinePresentationIntent?.contains(.code) == true {
                        span.font = .body.monospaced()
                        span.backgroundColor = Color.secondary.opacity(0.12)
                    }
                    content += span
                }
            }
            content.presentationIntent = nil
            var block = Self(id: parts.first?.identity ?? 0, text: content)
            var item: (id: Int, ordinal: Int)?
            var ordered = false
            var tableID: Int?, row = 0, column = 0, columns = 0
            for part in parts { // Innermost first, including all enclosing lists and quotes.
                switch part.kind {
                case .header(let level): block.kind = .heading(level)
                case .codeBlock(let languageHint): block.kind = .code(languageHint)
                case .thematicBreak: block.kind = .rule
                case .blockQuote: block.quoted = true
                case .listItem(let ordinal):
                    if item == nil { item = (part.identity, ordinal) }
                case .orderedList, .unorderedList:
                    if block.listDepth == 0, case .orderedList = part.kind { ordered = true }
                    block.listDepth += 1
                case .table(let descriptors): tableID = part.identity; columns = descriptors.count
                case .tableRow(let index): row = index
                case .tableCell(let index): column = index
                default: break
                }
            }
            if let item, seenItems.insert(item.id).inserted { block.marker = ordered ? "\(item.ordinal)." : "•" }
            if let tableID {
                if blocks.last?.id != tableID {
                    blocks.append(Self(id: tableID, kind: .table, listDepth: block.listDepth,
                                       marker: block.marker, quoted: block.quoted))
                }
                let last = blocks.count - 1
                while blocks[last].rows.count <= row {
                    blocks[last].rows.append(Array(repeating: AttributedString(), count: columns))
                }
                if column < columns { blocks[last].rows[row][column] = content }
            } else {
                blocks.append(block)
            }
        }
        return blocks.isEmpty ? fallback : blocks
    }
}

struct MessageText: View {
    let blocks: [ChatMarkdownBlock]
    var size: CGFloat = 16.5
    var color: Color = .primary

    init(text: String, size: CGFloat = 16.5, color: Color = .primary) {
        self.init(blocks: ChatMarkdownBlock.parse(text), size: size, color: color)
    }
    init(blocks: [ChatMarkdownBlock], size: CGFloat = 16.5, color: Color = .primary) {
        self.blocks = blocks
        self.size = size
        self.color = color
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(blocks) { block in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let marker = block.marker {
                        Text(verbatim: marker).monospacedDigit().foregroundStyle(.secondary)
                    }
                    blockBody(block)
                }
                .padding(.leading, CGFloat(max(0, block.listDepth - (block.marker == nil ? 0 : 1))) * 16)
                .padding(.leading, block.quoted ? 10 : 0)
                .overlay(alignment: .leading) {
                    if block.quoted { Capsule().fill(color.opacity(0.3)).frame(width: 3) }
                }
                .padding(.top, block.id == blocks.first?.id ? 0 : (block.listDepth > 0 ? 4 : 9))
            }
        }
        .font(.system(size: size))
        .foregroundStyle(color)
        .tint(ChatTheme.accent)
    }

    @ViewBuilder private func blockBody(_ block: ChatMarkdownBlock) -> some View {
        switch block.kind {
        case .paragraph:
            Text(block.text)
        case .heading(let level):
            Text(block.text)
                .font(.system(size: size * (level == 1 ? 1.5 : level == 2 ? 1.25 : 1.05), weight: .semibold))
                .accessibilityAddTraits(.isHeader)
        case .rule:
            Divider()
        case .code(let language):
            let code = String(block.text.characters).removingTrailingNewline
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(verbatim: language ?? "代码").font(.caption.monospaced())
                    Spacer()
                    Button { UIPasteboard.general.string = code } label: {
                        Image(systemName: "doc.on.doc").padding(6)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("复制代码")
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                Divider()
                ScrollView(.horizontal) {
                    Text(verbatim: code).font(.system(size: size * 0.86, design: .monospaced))
                        .fixedSize().padding(9)
                }
            }
            .background(color.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
        case .table:
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    ForEach(block.rows.indices, id: \.self) { row in
                        GridRow {
                            ForEach(block.rows[row].indices, id: \.self) { col in
                                Text(block.rows[row][col])
                                    .fontWeight(row == 0 ? .semibold : .regular)
                                    .padding(.horizontal, 9).padding(.vertical, 6)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .background(row == 0 ? color.opacity(0.06) : .clear)
                        Divider().gridCellUnsizedAxes(.horizontal)
                    }
                }
            }
            .font(.system(size: size * 0.92))
        }
    }
}

private extension String {
    var removingTrailingNewline: String { hasSuffix("\n") ? String(dropLast()) : self }
}

/// Translucent capsule used for dates and service messages.
struct ServiceCapsule: View {
    var text: String
    var isFromHost: Bool = false
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(spacing: 4) {
            if isFromHost {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 11, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 13.0, weight: .medium))
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(isFromHost ? .white : (scheme == .dark ? .white.opacity(0.88) : .white))
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(
            (isFromHost
                ? ChatTheme.accent.opacity(0.68)
                : (scheme == .dark ? Color(uiColor: .secondarySystemGroupedBackground).opacity(0.95) : Color.black.opacity(0.28))),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .frame(maxWidth: .infinity)
    }
}

/// Bridges SwiftUI's underlying UIScrollView so chat timelines:
/// 1) Always land at the exact bottom on any room entry (even across LazyVStack virtualization).
/// 2) Align sparse message lists to the bottom and push historical messages upward when new messages arrive.
/// 3) Push messages upward in lockstep when the keyboard or input bar resizes, while respecting manual upward drags.
struct ChatScrollKeeper: UIViewRepresentable {
    var snapToken: UInt64
    var animateToken: UInt64
    var viewportHeight: CGFloat
    var autoFollowGrowth: Bool = true

    func makeUIView(context: Context) -> ChatScrollProbeView {
        let view = ChatScrollProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.apply(snapToken: snapToken, animateToken: animateToken, viewportHeight: viewportHeight, autoFollowGrowth: autoFollowGrowth)
        return view
    }

    func updateUIView(_ uiView: ChatScrollProbeView, context: Context) {
        uiView.apply(snapToken: snapToken, animateToken: animateToken, viewportHeight: viewportHeight, autoFollowGrowth: autoFollowGrowth)
    }
}

final class ChatScrollProbeView: UIView {
    private weak var scrollView: UIScrollView?
    private var contentSizeObs: NSKeyValueObservation?
    private var boundsObs: NSKeyValueObservation?
    private var lastViewportHeight: CGFloat = 0
    private var lastSnapToken: UInt64 = 0
    private var lastAnimateToken: UInt64 = 0
    private var forceBottomUntil: CFTimeInterval = 0
    private var followingTail = true
    private var autoFollowGrowth = true
    private var isAdjusting = false
    private var lastBoundsSize: CGSize = .zero
    private var lastContentHeight: CGFloat = 0

    override func didMoveToWindow() {
        super.didMoveToWindow()
        attachIfNeeded()
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        attachIfNeeded()
    }

    func apply(snapToken: UInt64, animateToken: UInt64, viewportHeight: CGFloat, autoFollowGrowth: Bool = true) {
        attachIfNeeded()
        self.autoFollowGrowth = autoFollowGrowth
        // UIKit does not consistently issue a bounds KVO notification when
        // SwiftUI resizes this scroll view during keyboard layout.
        let resized = lastViewportHeight > 0 && abs(viewportHeight - lastViewportHeight) > 0.5
        lastViewportHeight = viewportHeight
        if resized && followingTail {
            forceBottomUntil = CACurrentMediaTime() + 0.25
            scheduleEntryPasses()
        }

        if snapToken != lastSnapToken {
            lastSnapToken = snapToken
            lastAnimateToken = animateToken
            followingTail = true
            forceBottomUntil = CACurrentMediaTime() + 0.45
            performSnapToBottom()
            scheduleEntryPasses()
            return
        }

        if animateToken != lastAnimateToken {
            lastAnimateToken = animateToken
            guard followingTail else { return }
            if CACurrentMediaTime() <= forceBottomUntil {
                performSnapToBottom()
            } else {
                performAnimatedScrollToBottom()
            }
            return
        }
    }

    private func attachIfNeeded() {
        guard window != nil else { return }
        var candidate: UIView? = superview
        while let current = candidate {
            if let found = current as? UIScrollView {
                if scrollView !== found {
                    observe(found)
                }
                return
            }
            candidate = current.superview
        }
    }

    private func observe(_ sv: UIScrollView) {
        contentSizeObs?.invalidate()
        boundsObs?.invalidate()
        scrollView = sv
        lastBoundsSize = sv.bounds.size
        lastContentHeight = sv.contentSize.height
        forceBottomUntil = max(forceBottomUntil, CACurrentMediaTime() + 0.45)

        contentSizeObs = sv.observe(\.contentSize, options: [.old, .new]) { [weak self] sv, change in
            guard let self, !self.isAdjusting else { return }
            let oldH = change.oldValue?.height ?? self.lastContentHeight
            let newH = change.newValue?.height ?? sv.contentSize.height
            guard abs(newH - oldH) > 0.5 else { return }
            self.lastContentHeight = newH
            let oldMaxY = self.maxOffsetY(for: sv, contentHeight: oldH, boundsHeight: sv.bounds.height)
            let wasNearBottom = (oldMaxY - sv.contentOffset.y) <= 44
            self.handleGeometryMutation(sv, shouldKeepBottom: self.autoFollowGrowth && wasNearBottom && newH > oldH)
        }

        boundsObs = sv.observe(\.bounds, options: [.old, .new]) { [weak self] sv, change in
            guard let self, !self.isAdjusting else { return }
            let oldSize = change.oldValue?.size ?? self.lastBoundsSize
            let newSize = change.newValue?.size ?? sv.bounds.size
            if abs(newSize.height - oldSize.height) > 0.5 || abs(newSize.width - oldSize.width) > 0.5 {
                self.lastBoundsSize = newSize
                let oldMaxY = self.maxOffsetY(for: sv, contentHeight: sv.contentSize.height, boundsHeight: oldSize.height)
                let previousY = change.oldValue?.origin.y ?? sv.contentOffset.y
                let wasNearBottom = oldMaxY - previousY <= 44
                if wasNearBottom && !sv.isTracking && !sv.isDragging {
                    self.forceBottomUntil = CACurrentMediaTime() + 0.35
                    self.scheduleEntryPasses()
                }
                if self.followingTail || wasNearBottom {
                    self.handleGeometryMutation(sv, shouldKeepBottom: true)
                    // SwiftUI can update its offset again later in the same resize pass.
                    self.forceBottomUntil = CACurrentMediaTime() + 0.25
                    self.scheduleEntryPasses()
                }
                return
            }
            if sv.isTracking || sv.isDragging || sv.isDecelerating {
                self.followingTail = self.maxOffsetY(for: sv) - sv.contentOffset.y <= 44
                self.forceBottomUntil = 0
            }
        }

        performSnapToBottom()
        scheduleEntryPasses()
    }

    private func maxOffsetY(for sv: UIScrollView, contentHeight: CGFloat? = nil, boundsHeight: CGFloat? = nil) -> CGFloat {
        let minOffset = -sv.adjustedContentInset.top
        let cH = contentHeight ?? sv.contentSize.height
        let bH = boundsHeight ?? sv.bounds.height
        let rawMax = cH + sv.adjustedContentInset.bottom - bH
        return max(minOffset, rawMax)
    }

    private func handleGeometryMutation(_ sv: UIScrollView, shouldKeepBottom: Bool) {
        isAdjusting = true
        defer { isAdjusting = false }

        let userActive = sv.isTracking || sv.isDragging
        let inForceWindow = CACurrentMediaTime() <= forceBottomUntil

        if inForceWindow && !userActive {
            let targetY = maxOffsetY(for: sv)
            if abs(sv.contentOffset.y - targetY) > 0.5 {
                sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: targetY), animated: false)
            }
            return
        }

        if shouldKeepBottom && !userActive {
            let targetY = maxOffsetY(for: sv)
            if abs(sv.contentOffset.y - targetY) > 0.5 {
                sv.contentOffset = CGPoint(x: sv.contentOffset.x, y: targetY)
            }
        }
    }

    private func performSnapToBottom() {
        guard let sv = scrollView, sv.bounds.height > 0 else { return }
        isAdjusting = true
        defer { isAdjusting = false }
        for _ in 0..<3 {
            let targetY = maxOffsetY(for: sv)
            if abs(sv.contentOffset.y - targetY) > 0.5 {
                sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: targetY), animated: false)
            }
            sv.layoutIfNeeded()
        }
    }

    private func performAnimatedScrollToBottom() {
        guard let sv = scrollView, sv.bounds.height > 0 else { return }
        let targetY = maxOffsetY(for: sv)
        guard abs(sv.contentOffset.y - targetY) > 0.5 else { return }
        UIView.animate(
            withDuration: 0.20,
            delay: 0,
            options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
        ) { [weak self, weak sv] in
            guard let self, let sv else { return }
            self.isAdjusting = true
            sv.contentOffset = CGPoint(x: sv.contentOffset.x, y: self.maxOffsetY(for: sv))
            self.isAdjusting = false
        }
    }

    private func scheduleEntryPasses() {
        for delay in [0.02, 0.08, 0.22] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, CACurrentMediaTime() <= self.forceBottomUntil else { return }
                guard let sv = self.scrollView, !sv.isTracking, !sv.isDragging else { return }
                self.performSnapToBottom()
            }
        }
    }
}
