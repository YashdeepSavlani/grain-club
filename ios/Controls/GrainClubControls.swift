import WidgetKit
import SwiftUI
import AppIntents

/// A button for the Lock Screen and Control Center that opens Grain Club.
@main
struct GrainClubControls: WidgetBundle {
    var body: some Widget {
        OpenCameraControl()
    }
}

struct OpenCameraControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.yashdeep.grainclub.open") {
            ControlWidgetButton(action: OpenGrainClubIntent()) {
                Label("Grain Club", systemImage: "camera.aperture")
            }
        }
        .displayName("Grain Club")
        .description("Open Grain Club's film camera.")
    }
}
