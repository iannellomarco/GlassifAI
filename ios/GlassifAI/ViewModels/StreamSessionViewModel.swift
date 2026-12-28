/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under the license found in the
 * LICENSE file in the root directory of this source tree.
 */

//
// StreamSessionViewModel.swift
//
// Core view model demonstrating video streaming from Meta wearable devices using the DAT SDK.
// This class showcases the key streaming patterns: device selection, session management,
// video frame handling, photo capture, and error handling.
//

import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import MWDATCamera
import MWDATCore
import SwiftUI
import VideoToolbox

enum StreamingStatus {
  case streaming
  case waiting
  case stopped
}

enum StreamingMode {
  case glasses
  case iPhone
}

@MainActor
class StreamSessionViewModel: ObservableObject {
  @Published var currentVideoFrame: UIImage?
  @Published var hasReceivedFirstFrame: Bool = false
  @Published var streamingStatus: StreamingStatus = .stopped
  @Published var showError: Bool = false
  @Published var errorMessage: String = ""
  @Published var hasActiveDevice: Bool = false
  @Published var streamingMode: StreamingMode = .glasses
  @Published var selectedResolution: StreamingResolution = .high

  var isStreaming: Bool {
    streamingStatus != .stopped
  }

  var resolutionLabel: String {
    switch selectedResolution {
    case .low: return "360x640"
    case .medium: return "504x896"
    case .high: return "720x1280"
    @unknown default: return "Unknown"
    }
  }

  // Photo capture properties
  @Published var capturedPhoto: UIImage?
  @Published var showPhotoPreview: Bool = false

  @Published private(set) var cameraStreamState: StreamState?
  private var deviceSession: DeviceSession?
  private var camera: MWDATCamera.Camera?
  private var sessionTask: Task<Void, Never>?
  private var sessionErrorToken: AnyListenerToken?
  private var permissionRequest: UUID?
  // Listener tokens are used to manage DAT SDK event subscriptions
  private var stateListenerToken: AnyListenerToken?
  private var videoFrameListenerToken: AnyListenerToken?
  private var errorListenerToken: AnyListenerToken?
  private var photoDataListenerToken: AnyListenerToken?
  private let wearables: WearablesInterface?
  private let deviceSelector: AutoDeviceSelector?
  private var deviceMonitorTask: Task<Void, Never>?
  // CPU-based CIContext for rendering decoded pixel buffers in background
  private let cpuCIContext = CIContext(options: [.useSoftwareRenderer: true])
  // VideoDecoder for decompressing HEVC/H.264 frames in background
  private let videoDecoder = VideoDecoder()
  private var backgroundFrameCount = 0
  private var bgDiagLogged = false

  init(wearables: WearablesInterface?) {
    self.wearables = wearables

    if let wearables {
      // Let the SDK auto-select from available devices
      let selector = AutoDeviceSelector(wearables: wearables)
      self.deviceSelector = selector
      // Monitor device availability
      deviceMonitorTask = Task { @MainActor [weak self] in
        for await device in selector.activeDeviceStream() {
          self?.hasActiveDevice = device != nil
        }
      }
    } else {
      self.deviceSelector = nil
    }

    setupVideoDecoder()
  }

  deinit {
    deviceMonitorTask?.cancel()
    sessionTask?.cancel()
    deviceSession?.stop()
  }

  /// Latest glasses view, compressed at most once per second for the
  /// memory-only GlassifAI vision bridge.
  var onVisionJPEG: ((Data) -> Void)?
  private var lastVisionFrameAt = Date.distantPast

  private func setupVideoDecoder() {
    videoDecoder.setFrameCallback { [weak self] decodedFrame in
      Task { @MainActor [weak self] in
        guard let self else { return }
        let pixelBuffer = decodedFrame.pixelBuffer
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        if let cgImage = self.cpuCIContext.createCGImage(ciImage, from: rect) {
          let image = UIImage(cgImage: cgImage)
          self.emitVisionJPEG(image)
          if self.backgroundFrameCount <= 5 || self.backgroundFrameCount % 120 == 0 {
            NSLog("[Stream] Background frame #%d decoded and forwarded (%dx%d)",
                  self.backgroundFrameCount, width, height)
          }
        }
      }
    }
  }

  private func emitVisionJPEG(_ image: UIImage) {
    guard Date().timeIntervalSince(lastVisionFrameAt) >= 1,
          let jpeg = image.jpegData(compressionQuality: 0.58),
          jpeg.count <= 1_500_000 else { return }
    lastVisionFrameAt = Date()
    onVisionJPEG?(jpeg)
  }

  /// Use the selected resolution the next time the camera starts.
  func updateResolution(_ resolution: StreamingResolution) {
    guard !isStreaming, deviceSelector != nil else { return }
    selectedResolution = resolution
    NSLog("[Stream] Resolution changed to %@", resolutionLabel)
  }

  private func attachListeners(to stream: MWDATCamera.Stream) {
    stateListenerToken = stream.statePublisher.listen { [weak self, weak stream] state in
      Task { @MainActor [weak self, weak stream] in
        guard let self, let stream, self.camera?.stream === stream else { return }
        if state == .stopped {
          if stream.state == .stopped { self.endSession(reportingStop: true) }
        } else {
          self.updateStatusFromState(state)
        }
      }
    }

    // Subscribe to video frames from the device camera
    // This callback fires whether the app is in the foreground or background,
    // enabling continuous streaming even when the screen is locked.
    videoFrameListenerToken = stream.videoFramePublisher.listen { [weak self, weak stream] videoFrame in
      Task { @MainActor [weak self, weak stream] in
        guard let self, let stream, self.camera?.stream === stream else { return }

        let isInBackground = UIApplication.shared.applicationState == .background

        if !isInBackground {
          self.backgroundFrameCount = 0
          self.bgDiagLogged = false
          if let image = videoFrame.makeUIImage() {
            self.currentVideoFrame = image
            self.emitVisionJPEG(image)
            if !self.hasReceivedFirstFrame {
              self.hasReceivedFirstFrame = true
            }
          }
        } else {
          // In background: makeUIImage() uses VideoToolbox GPU rendering which iOS suspends.
          // Instead, use our VideoDecoder (VTDecompressionSession) to decode compressed
          // frames into pixel buffers, then convert via CPU CIContext.
          self.backgroundFrameCount += 1

          let sampleBuffer = videoFrame.sampleBuffer
          let hasCompressedData = CMSampleBufferGetDataBuffer(sampleBuffer) != nil

          if hasCompressedData {
            // Compressed frame (HEVC/H.264) - decode via VTDecompressionSession
            do {
              try self.videoDecoder.decode(sampleBuffer)
            } catch {
              if self.backgroundFrameCount <= 5 || self.backgroundFrameCount % 120 == 0 {
                NSLog("[Stream] Background frame #%d decode error: %@",
                      self.backgroundFrameCount, String(describing: error))
              }
            }
          } else if let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            // Raw pixel buffer - convert directly via CPU CIContext
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            let rect = CGRect(x: 0, y: 0, width: width, height: height)
            if let cgImage = self.cpuCIContext.createCGImage(ciImage, from: rect) {
              let image = UIImage(cgImage: cgImage)
              self.emitVisionJPEG(image)
            }
            self.videoDecoder.invalidateSession()
          }
        }
      }
    }

    // Subscribe to streaming errors
    errorListenerToken = stream.errorPublisher.listen { [weak self, weak stream] error in
      Task { @MainActor [weak self, weak stream] in
        guard let self, let stream, self.camera?.stream === stream else { return }
        // One voice: glasses-state conditions render as placeholder text on
        // the call screen, never as alert dialogs. Sleeping/absent glasses are
        // a plain wait; everything else maps to a typed issue.
        switch error {
        case .deviceNotConnected, .deviceNotFound:
          self.glassesIssue = nil
        case .hingesClosed:
          self.glassesIssue = .hingesClosed
        case .permissionDenied:
          self.glassesIssue = .permissionNeeded
        case .localNetworkPermissionDenied:
          self.glassesIssue = .localNetworkPermissionNeeded
        default:
          self.glassesIssue = .reconnecting
        }
      }
    }

    // Subscribe to photo capture events
    photoDataListenerToken = stream.photoDataPublisher.listen { [weak self, weak stream] photoData in
      Task { @MainActor [weak self, weak stream] in
        guard let self, let stream, self.camera?.stream === stream else { return }
        guard let uiImage = UIImage(data: photoData.data) else { return }
        self.capturedPhoto = uiImage
        self.showPhotoPreview = true
      }
    }
  }

  /// Glasses-state conditions the call screen's placeholder can name --
  /// the app's own voice, replacing the sample's alert dialogs.
  enum GlassesIssue: Equatable {
    case sdkUnavailable
    case permissionNeeded
    case localNetworkPermissionNeeded
    case glassesUpdateNeeded
    case hingesClosed
    case reconnecting
  }

  @Published var glassesIssue: GlassesIssue?

  func handleStartStreaming() async {
    guard deviceSession == nil, permissionRequest == nil, !Task.isCancelled else { return }
    glassesIssue = nil
    guard let wearables else {
      glassesIssue = .sdkUnavailable
      return
    }
    let request = UUID()
    permissionRequest = request
    defer {
      if permissionRequest == request { permissionRequest = nil }
    }

    do {
      var status = try await wearables.checkPermissionStatus(.camera)
      guard permissionRequest == request, !Task.isCancelled else { return }
      if status != .granted {
        status = try await wearables.requestPermission(.camera)
        guard permissionRequest == request, !Task.isCancelled else { return }
      }
      if status == .granted { startSession() }
      else { glassesIssue = .permissionNeeded }
    } catch {
      guard permissionRequest == request, !Task.isCancelled else { return }
      // Sleeping or out-of-range glasses are a wait state, not an error.
      let text = String(describing: error).lowercased()
      if text.contains("powered off") || text.contains("disconnected") || text.contains("no device") {
        NSLog("[Stream] glasses unavailable, waiting: %@", String(describing: error))
        glassesIssue = nil
      } else {
        glassesIssue = .reconnecting
      }
    }
  }

  private func startSession() {
    guard let wearables, let deviceSelector, deviceSession == nil else { return }
    do throws(DeviceSessionError) {
      let session = try wearables.createSession(deviceSelector: deviceSelector)
      deviceSession = session
      streamingStatus = .waiting
      let states = session.stateStream()
      sessionTask = Task { @MainActor [weak self, weak session] in
        for await state in states {
          guard let self, let session, self.deviceSession === session else { return }
          switch state {
          case .started:
            self.startCamera(on: session)
          case .stopped:
            self.endSession(reportingStop: true)
            return
          case .idle, .starting, .paused, .stopping:
            continue
          }
        }
      }
      sessionErrorToken = session.errorPublisher.listen { [weak self, weak session] error in
        Task { @MainActor [weak self, weak session] in
          guard let self, let session, self.deviceSession === session else { return }
          self.handleSessionError(error)
        }
      }
      try session.start()
    } catch {
      handleSessionError(error)
    }
  }

  private func startCamera(on session: DeviceSession) {
    guard camera == nil else { return }
    let configuration = StreamConfiguration(
      videoCodec: .raw, resolution: selectedResolution, frameRate: 24)
    do {
      guard let camera = try session.addCamera(config: configuration) else {
        glassesIssue = .reconnecting
        endSession(reportingStop: true)
        return
      }
      self.camera = camera
      attachListeners(to: camera.stream)
      camera.stream.start()
    } catch {
      handleSessionError(error)
    }
  }

  private func handleSessionError(_ error: DeviceSessionError) {
    NSLog("[Stream] Glasses session failed: %@", error.description)
    switch error {
    case .noEligibleDevice, .deviceNotWorn:
      glassesIssue = nil
    case .datAppOnTheGlassesUpdateRequired, .insufficientSDKVersion, .dwaOutOfStuRange:
      glassesIssue = .glassesUpdateNeeded
    default:
      glassesIssue = .reconnecting
    }
    endSession(reportingStop: true)
  }

  func stopSession() {
    endSession(reportingStop: false)
  }

  private func endSession(reportingStop: Bool) {
    permissionRequest = nil
    sessionTask?.cancel()
    sessionTask = nil
    sessionErrorToken = nil
    stateListenerToken = nil
    videoFrameListenerToken = nil
    errorListenerToken = nil
    photoDataListenerToken = nil
    camera?.stop()
    camera = nil
    deviceSession?.stop()
    deviceSession = nil
    cameraStreamState = reportingStop ? .stopped : nil
    currentVideoFrame = nil
    hasReceivedFirstFrame = false
    streamingStatus = .stopped
    videoDecoder.invalidateSession()
  }

  func dismissError() {
    showError = false
    errorMessage = ""
  }

  func capturePhoto() {
    camera?.stream.capturePhoto(format: .jpeg)
  }

  func dismissPhotoPreview() {
    showPhotoPreview = false
    capturedPhoto = nil
  }

  private func updateStatusFromState(_ state: StreamState) {
    NSLog("[GlassifAI] glasses stream state: %@", String(describing: state))
    cameraStreamState = state
    switch state {
    case .stopped:
      currentVideoFrame = nil
      streamingStatus = .stopped
    case .waitingForDevice, .starting, .stopping, .paused:
      streamingStatus = .waiting
    case .streaming:
      streamingStatus = .streaming
      glassesIssue = nil
    }
  }

}
