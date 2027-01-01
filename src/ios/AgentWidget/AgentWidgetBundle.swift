import SwiftUI
import WidgetKit

@main
struct AgentWidgetBundle: WidgetBundle {
    var body: some Widget {
        ChatsWidget()
        DailyUsageWidget()
        if #available(iOSApplicationExtension 16.2, *) {
            AgentLiveActivityWidget()
        }
        if #available(iOSApplicationExtension 16.1, *) {
            R29CallActivityWidget()
        }
    }
}
