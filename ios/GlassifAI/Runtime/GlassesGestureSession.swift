import MWDATCamera

enum GlassesGestureAction: Equatable {
  case toggleMicrophoneMute
  case endCall
}

struct GlassesGestureInterpreter {
  private var previousState: StreamState?
  private var becameActive = false

  mutating func receive(_ state: StreamState) -> GlassesGestureAction? {
    let previous = previousState
    previousState = state

    switch state {
    case .streaming:
      becameActive = true
      return previous == .paused ? .toggleMicrophoneMute : nil
    case .paused:
      becameActive = true
      return previous == .streaming ? .toggleMicrophoneMute : nil
    case .stopped:
      guard becameActive else { return nil }
      becameActive = false
      return .endCall
    case .waitingForDevice, .starting, .stopping:
      return nil
    }
  }

  mutating func reset() {
    previousState = nil
    becameActive = false
  }
}
