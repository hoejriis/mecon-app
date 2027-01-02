import Adaptation
import Foundation

/// PrepareContract <openapi.yaml> <config.yaml> <directory> [coverage]: writes the adapted contract and the generator's configuration for it.
/// `coverage` says that it is the coverage ingestion contract and not the Reader API's.
let arguments = CommandLine.arguments
guard arguments.count == 4 || (arguments.count == 5 && arguments[4] == "coverage") else {
  FileHandle.standardError.write(Data("usage: PrepareContract <openapi.yaml> <config.yaml> <directory> [coverage]\n".utf8))
  exit(2)
}

do {
  let contract = try String(contentsOfFile: arguments[1], encoding: .utf8)
  let adapted = try arguments.count == 5
    ? adapt(contract, openEnums: coverageOpenEnums, clearable: [], onlyRequired: coverageOnlyRequired) : adapt(contract, handChecked: handChecked)
  let config = try configuration(String(contentsOfFile: arguments[2], encoding: .utf8), for: adapted)
  try adapted.write(toFile: arguments[3] + "/openapi.yaml", atomically: true, encoding: .utf8)
  try config.write(toFile: arguments[3] + "/config.yaml", atomically: true, encoding: .utf8)
} catch {
  FileHandle.standardError.write(Data("error: \(error)\n".utf8))
  exit(1)
}
