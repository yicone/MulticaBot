import SwiftUI
import WidgetKit

/// Entry point of the `MulticaBotWidgets` Widget Extension, which hosts the run Live Activity.
@main
struct MulticaBotWidgetBundle: WidgetBundle {
    var body: some Widget {
        MulticaRunLiveActivity()
    }
}
