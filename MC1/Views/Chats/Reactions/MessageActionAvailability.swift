import MC1Services

/// Which actions the message sheet offers for a given `MessageDTO`.
struct MessageActionAvailability {
  let canReply: Bool
  let canCopy: Bool
  let canSendAgain: Bool
  let canBlockSender: Bool
  let canReport: Bool
  let canSendDM: Bool
  let canShowRepeatDetails: Bool
  let canViewPath: Bool
  let canDelete: Bool
  let canReact: Bool
  /// True when the actions sheet shows the path disclosure.
  let showsPathDetail: Bool

  /// - Parameter isDirectContactBlocked: True when the message is from a direct-chat contact who is
  ///   already blocked; there is nothing left to report then.
  init(message: MessageDTO, isDirectContactBlocked: Bool = false) {
    canReply = !message.isOutgoing
    canCopy = true
    canSendAgain = message.isOutgoing
    let hasChannelSender = message.isChannelMessage
      && !message.isOutgoing
      && !(message.senderNodeName?.isEmpty ?? true)
    canBlockSender = hasChannelSender
    canReport = !message.isOutgoing && !isDirectContactBlocked
      && (!message.isChannelMessage || hasChannelSender)
    canSendDM = hasChannelSender
    canShowRepeatDetails = message.isOutgoing && message.heardRepeats > 0
    canViewPath = !message.isOutgoing
      && message.isFloodRouted
      && !(message.pathNodes?.isEmpty ?? true)
    canDelete = true
    // An outgoing channel row resolves its sender from the connected node when the sheet sends.
    canReact = !message.isChannelMessage || message.isOutgoing
      || message.channelReactionTarget(localNodeName: nil) != nil
    showsPathDetail = canViewPath || canShowRepeatDetails || (!message.isOutgoing && message.heardRepeats > 0)
  }
}
