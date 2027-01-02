import MECONReaderAPI
import SwiftUI

/// The open offers to assign a device to the signed-in account, each with Accept and Decline
/// and the state of the user's answer. Shows nothing when there is no offer.
struct MeconBackendOffersSection: View {
  private typealias Strings = L10n.Settings.MeconBackend.Offers

  @Environment(\.appTheme) private var theme
  let model: MeconBackendModel

  var body: some View {
    if model.offersFailed || !model.offers.isEmpty {
      Section {
        if model.offersFailed {
          Text(Strings.failed)
            .foregroundStyle(.secondary)
            .meconIdentifier(.offersFailed)
          Button(L10n.Settings.MeconBackend.Sync.retry) {
            Task { await model.loadOffers() }
          }
          .meconIdentifier(.offersRetry)
        }
        ForEach(model.offers) { item in
          row(item)
        }
      } header: {
        Text(Strings.header)
      } footer: {
        Text(Strings.footer)
      }
      .themedRowBackground(theme)
    }
  }

  private func row(_ item: BackendOffer) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      LabeledContent(item.offer.device.label, value: item.offer.device.role.text)
        .meconIdentifier(.offersDevice, item: item.id)
      Text(Strings.detail(item.offer.offeredBy, item.offer.expiresAt.date.formatted(date: .abbreviated, time: .shortened)))
        .font(.caption)
        .foregroundStyle(.secondary)
        .meconIdentifier(.offersDetail, item: item.id)
      if let status = item.statusText {
        Text(status)
          .font(.caption)
          .foregroundStyle(item.answer?.phase == .done ? Color.primary : Color.secondary)
          .meconIdentifier(.offersStatus, item: item.id)
      }
      HStack(spacing: 20) {
        if item.canAccept {
          Button(Strings.accept) { model.answerOffer(item.id, .accept) }
            .meconIdentifier(.offersAccept, item: item.id)
        }
        if item.canDecline {
          MeconBackendDeclineButton(offer: item.offer) { model.answerOffer(item.id, .decline) }
        }
        if item.canTryAgain {
          Button(L10n.Settings.MeconBackend.Writes.tryAgain) { model.repeatOfferAnswer(item.id) }
            .meconIdentifier(.offersTryAgain, item: item.id)
            // Not on another instance than the one it was posted to.
            .disabled(!model.canRepeatAnswer(to: item))
        }
      }
      .buttonStyle(.borderless)
      // While the sync is paused or stopped nothing would be posted.
      .disabled(model.offersScope == nil)
    }
    .accessibilityElement(children: .contain)
  }
}

/// Decline, which asks first: a decline is final. The question belongs to this one button. On
/// the section it would be given to every row, each presenting it.
private struct MeconBackendDeclineButton: View {
  private typealias Strings = L10n.Settings.MeconBackend.Offers

  let offer: AssignmentOffer
  let decline: @MainActor () -> Void
  @State private var isAsking = false

  var body: some View {
    Button(Strings.decline, role: .destructive) { isAsking = true }
      .meconIdentifier(.offersDecline, item: offer.id)
      .confirmationDialog(Strings.confirmDecline(offer.device.label), isPresented: $isAsking, titleVisibility: .visible) {
        Button(Strings.decline, role: .destructive) { decline() }
          .meconIdentifier(.offersDeclineConfirm)
        Button(L10n.Localizable.Common.cancel, role: .cancel) {}
          .meconIdentifier(.offersDeclineCancel)
      }
  }
}
