extension NotchContentState {
    /// The warm bottom panel shares the notch's countdown but must not draw it while parked.
    func bottomOverlaySendIndicatorState(spokenSendEnabled: Bool) -> SpokenSendIndicatorState {
        guard self.isBottomOverlayPresented else { return .hidden }
        return self.sendIndicatorState(spokenSendEnabled: spokenSendEnabled)
    }
}
