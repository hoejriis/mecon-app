@testable import MECONReaderAPI
import MECONReaderClient

/// Lists reach the app through the generated client only. The tests decode them from the fixtures as well.
extension Page: Decodable where Item: ReaderAPIAnswer {
  private enum CodingKeys: CodingKey { case items }

  public init(from decoder: Decoder) throws {
    let items = try decoder.container(keyedBy: CodingKeys.self).decode([Item.Answer].self, forKey: .items)
    try self.init(Components.Schemas.ListMeta(from: decoder), items)
  }
}
