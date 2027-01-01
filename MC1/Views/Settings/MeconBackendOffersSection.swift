import MECONReaderAPI
import SwiftUI

/// The open offers to assign a device to the signed-in account, each with Accept and Decline
/// and the state of the user's answer. Shows nothing when there is no offer.
struct MeconBackendOffersSection: View {
  private typealias Strings = L10n.Settings.MeconBackend.Offers

  @Environment(\.appTheme) private var theme
  let model: MeconBackendModel
  /// The offer whose Decline was tapped, waiting for confirmation: a decline is final.
  @State private var declining: BackendOffer?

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
      .confirmationDialog(
        declining.map { Strings.confirmDecline($0.offer.device.label) } ?? "",
        isPresented: Binding(get: { declining != nil }, set: { if !$0 { declining = nil } }),
        titleVisibility: .visible,
        presenting: declining
      ) { item in
        Button(Strings.decline, role: .destructive) {
          model.answerOffer(item.id, .decline)
        }
        .meconIdentifier(.offersDeclineConfirm)
        Button(L10n.Localizable.Common.cancel, role: .cancel) {}
          .meconIdentifier(.offersDeclineCancel)
      }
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
          Button(Strings.decline, role: .destructive) { declining = item }
            .meconIdentifier(.offersDecline, item: item.id)
        }
        if item.canTryAgain {
          Button(L10n.Settings.MeconBackend.Writes.tryAgain) { model.repeatOfferAnswer(item.id) }
            .meconIdentifier(.offersTryAgain, item: item.id)
        }
      }
      .buttonStyle(.borderless)
    }
    .accessibilityElement(children: .contain)
  }
}
