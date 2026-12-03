import Flutter
import UIKit

// Required since iOS 27 betas started hard-crashing apps that never adopt the
// UIScene lifecycle (EXC_BREAKPOINT in
// _UIApplicationEvaluateRuntimeIssueForNoSceneLifecycleAdoption, confirmed on
// device for build 1.1.2+63, 2026-12-03). FlutterSceneDelegate is the engine's
// own default implementation: it owns `window` and creates/attaches the
// FlutterEngine the same way AppDelegate used to.
class SceneDelegate: FlutterSceneDelegate {
}
