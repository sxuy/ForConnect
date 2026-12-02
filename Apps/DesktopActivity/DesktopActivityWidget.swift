import ActivityKit
import SwiftUI
import WidgetKit

@main struct DesktopActivityBundle: WidgetBundle {
    var body: some Widget { DesktopActivityWidget() }
}
struct DesktopActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DesktopActivityAttributes.self) { context in
            HStack {
                Image(systemName: "desktopcomputer").font(.title2)
                VStack(alignment: .leading) {
                    Text("ForConnect 远程桌面").font(.headline)
                    Text(context.state.paused || context.isStale ? "视频已暂停 · 点按恢复连接" : "远程桌面已连接 · 点按返回")
                        .font(.caption)
                }
                Spacer()
                Image(systemName: "arrow.up.forward.app")
            }.padding().widgetURL(context.attributes.resumeURL)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Image(systemName: "desktopcomputer") }
                DynamicIslandExpandedRegion(.center) { Text("远程桌面") }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(context.state.paused || context.isStale ? "视频已暂停 · 点按恢复连接" : "点按返回远程桌面")
                }
            } compactLeading: { Image(systemName: "desktopcomputer") }
              compactTrailing: { Image(systemName: context.state.paused || context.isStale ? "pause.fill" : "arrow.up.forward") }
              minimal: { Image(systemName: "desktopcomputer") }
                .widgetURL(context.attributes.resumeURL)
        }
    }
}
