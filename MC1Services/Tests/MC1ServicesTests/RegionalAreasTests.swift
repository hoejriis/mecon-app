import Foundation
@testable import MC1Services
import Testing

@Suite("RegionalAreas")
struct RegionalAreasTests {
  /// Display names are localised; these expectations are English, whatever the machine's locale.
  static let english = Locale(identifier: "en_US")

  @Test
  func `continents and countries cover the same set of country codes`() {
    let continentKeys = Set(RegionalAreas.continents.keys)
    let countryIDs = Set(RegionalAreas.countries.map(\.id))
    #expect(continentKeys == countryIDs)
  }

  @Test(arguments: [
    ("US", "ca", "US-CA"),
    ("US", "pennsylvania", "US-PA"),
    ("US", "zz", nil),
    ("US", "pr", nil),
    ("US", nil, nil),
    ("AU", "qld", "AU-QLD"),
    ("AU", "victoria", "AU-VIC"),
    ("CA", "pei", "CA-PE"),
    ("CA", "nwt", "CA-NT"),
    ("CA", "newfoundland", "CA-NL"),
    ("CA", "yukon territory", "CA-YT")
  ])
  func `matchSubdivision resolves codes, names, and geocoder aliases`(
    country: String,
    normalized: String?,
    expected: String?
  ) {
    #expect(RegionalAreas.matchSubdivision(country: country, normalized: normalized) == expected)
  }

  struct CountyCase: Sendable {
    let country: String
    let state: String?
    let normalized: String
    let expected: String?
  }

  @Test(arguments: [
    CountyCase(country: "US", state: "US-CA", normalized: "los angeles", expected: "los angeles"),
    CountyCase(country: "US", state: "US-CA", normalized: "sacramento", expected: nil),
    CountyCase(country: "US", state: "US-PA", normalized: "philadelphia", expected: nil),
    CountyCase(country: "CA", state: "CA-ON", normalized: "york", expected: nil),
    CountyCase(country: "US", state: nil, normalized: "los angeles", expected: nil)
  ])
  func `matchCounty gates on US state and known counties`(testCase: CountyCase) {
    #expect(
      RegionalAreas.matchCounty(
        country: testCase.country,
        state: testCase.state,
        normalized: testCase.normalized
      ) == testCase.expected
    )
  }

  @Test
  func `displayName formats US and CA short names, AU disambiguated names, and country fallback`() {
    let ca = RegionSelection(countryCode: "US", administrativeAreaCode: "US-CA", source: .manual)
    #expect(RegionalAreas.displayName(for: ca, locale: Self.english) == "California")

    let bc = RegionSelection(countryCode: "CA", administrativeAreaCode: "CA-BC", source: .manual)
    #expect(RegionalAreas.displayName(for: bc, locale: Self.english) == "British Columbia")

    let qld = RegionSelection(countryCode: "AU", administrativeAreaCode: "AU-QLD", source: .manual)
    let qldName = RegionalAreas.displayName(for: qld, locale: Self.english)
    #expect(qldName.contains("Queensland"))
    #expect(qldName.contains("Australia"))

    let us = RegionSelection(countryCode: "US", source: .manual)
    #expect(RegionalAreas.displayName(for: us, locale: Locale(identifier: "en_US")) == "United States")
  }

  @Test
  func `administrativeAreaKind is state for US and AU, province for Canada`() {
    #expect(RegionalAreas.administrativeAreaKind(for: "US") == .state)
    #expect(RegionalAreas.administrativeAreaKind(for: "AU") == .state)
    #expect(RegionalAreas.administrativeAreaKind(for: "CA") == .province)
    #expect(RegionalAreas.administrativeAreaKind(for: "PT") == .state)
  }

  @Test
  func `showsSubdivisionPicker is true for US, AU, and CA, false for PT and nil`() {
    #expect(RegionalAreas.showsSubdivisionPicker(for: "US"))
    #expect(RegionalAreas.showsSubdivisionPicker(for: "AU"))
    #expect(RegionalAreas.showsSubdivisionPicker(for: "CA"))
    #expect(!RegionalAreas.showsSubdivisionPicker(for: "PT"))
    #expect(!RegionalAreas.showsSubdivisionPicker(for: nil))
  }
}
