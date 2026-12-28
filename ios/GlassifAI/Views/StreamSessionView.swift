import MWDATCore
import SwiftUI
import UIKit

struct StreamSessionView: View {
  private let wearablesViewModel: WearablesViewModel?
  @StateObject private var viewModel: StreamSessionViewModel
  @StateObject private var voice = GlassifAIRealtimeSession()
  @StateObject private var camera = GlassifAICamera()
  @AppStorage(CaptureSource.defaultsKey) private var captureSourceRaw = CaptureSource.iPhoneCamera.rawValue
  @State private var glassesAutoStarted = false
  @State private var glassesRegistered = false
  @State private var gestures = GlassesGestureInterpreter()
  @Environment(\.scenePhase) private var scenePhase

  private var captureSource: CaptureSource {
    CaptureSource(rawValue: captureSourceRaw) ?? .iPhoneCamera
  }

  private var glassesPlaceholder: (title: String, caption: String) {
    switch viewModel.glassesIssue {
    case .sdkUnavailable:
      ("Glasses unavailable", "Use the iPhone camera or try again on a supported device.")
    case .permissionNeeded:
      ("Permission needed", "Allow camera access for GlassifAI in the Meta AI app.")
    case .localNetworkPermissionNeeded:
      ("Local network access needed", "Allow Local Network access for GlassifAI in iPhone Settings.")
    case .glassesUpdateNeeded:
      ("Glasses update needed", "Check for glasses and Device Access Toolkit updates in the Meta AI app.")
    case .hingesClosed:
      ("Glasses folded", "Open the hinges to begin seeing through your glasses.")
    case .reconnecting:
      ("Reconnecting", "GlassifAI will show your view as soon as the glasses wake up.")
    case nil:
      ("Waiting for glasses", "Open your glasses and keep them near your iPhone.")
    }
  }

  init(wearables: WearablesInterface?, wearablesVM: WearablesViewModel?) {
    self.wearablesViewModel = wearablesVM
    self._viewModel = StateObject(wrappedValue: StreamSessionViewModel(wearables: wearables))
  }

  var body: some View {
    Group {
      if captureSource == .glasses,
         let wearablesViewModel,
         wearablesViewModel.registrationState != .registered,
         !glassesRegistered,
         !wearablesViewModel.hasMockDevice {
        HomeScreenView(viewModel: wearablesViewModel) {
          glassesRegistered = true
          glassesAutoStarted = false
          Task { await activateCaptureSource() }
        }
      } else {
        GlassifAIExperienceView(
          captureSource: captureSource,
          glassesImage: viewModel.currentVideoFrame,
          glassesPlaceholder: glassesPlaceholder,
          voice: voice,
          camera: camera)
      }
    }
    .task {
      camera.onVisionJPEG = { jpeg in voice.submitVisionJPEG(jpeg) }
      viewModel.onVisionJPEG = { jpeg in voice.submitVisionJPEG(jpeg) }
      glassesRegistered =
        wearablesViewModel?.registrationState == .registered ||
        wearablesViewModel?.hasMockDevice == true
      await activateCaptureSource()
    }
    .onChange(of: captureSourceRaw) { _, _ in
      glassesAutoStarted = false
      gestures.reset()
      Task {
        await voice.stop()
        await activateCaptureSource()
      }
    }
    .onChange(of: voice.isActive) { _, isActive in
      gestures.reset()
      if isActive, captureSource == .glasses, let state = viewModel.cameraStreamState {
        _ = gestures.receive(state)
      }
    }
    .onChange(of: viewModel.cameraStreamState) { _, state in
      guard captureSource == .glasses, voice.isActive, let state else { return }
      switch gestures.receive(state) {
      case .toggleMicrophoneMute:
        voice.toggleMicrophoneMuted()
      case .endCall:
        Task { await voice.stop() }
      case nil:
        break
      }
    }
    .onChange(of: viewModel.hasActiveDevice) { _, available in
      guard available, captureSource == .glasses, !viewModel.isStreaming else { return }
      Task { await activateCaptureSource() }
    }
    .onChange(of: scenePhase) { _, phase in
      guard phase == .active, captureSource == .glasses else { return }
      glassesAutoStarted = false
      Task { await activateCaptureSource() }
    }
    .onDisappear {
      viewModel.stopSession()
      Task {
        await voice.stop()
        await camera.stop()
      }
    }
    .alert("Camera unavailable", isPresented: $viewModel.showError) {
      Button("OK") { viewModel.dismissError() }
    } message: {
      Text(viewModel.errorMessage)
    }
  }

  private func activateCaptureSource() async {
    if captureSource == .iPhoneCamera {
      glassesAutoStarted = false
      viewModel.stopSession()
      await camera.start()
      return
    }

    await camera.stop()
    guard let wearablesViewModel,
          wearablesViewModel.registrationState == .registered ||
            glassesRegistered ||
            wearablesViewModel.hasMockDevice else { return }
    guard !glassesAutoStarted, !viewModel.isStreaming else { return }
    glassesAutoStarted = true
    for _ in 0..<20 {
      guard captureSource == .glasses, !Task.isCancelled else { break }
      await viewModel.handleStartStreaming()
      if viewModel.isStreaming || viewModel.glassesIssue == .glassesUpdateNeeded ||
        viewModel.glassesIssue == .permissionNeeded || viewModel.glassesIssue == .localNetworkPermissionNeeded {
        break
      }
      try? await Task.sleep(nanoseconds: 3_000_000_000)
    }
    glassesAutoStarted = false
  }
}
