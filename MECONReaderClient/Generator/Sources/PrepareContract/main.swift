import Adaptation
import Foundation

/// PrepareContract <openapi.yaml> <config.yaml> <directory>: writes the adapted contract and the generator's configuration for it.
let arguments = CommandLine.arguments
guard arguments.count == 4 else {
  FileHandle.standardError.write(Data("usage: PrepareContract <openapi.yaml> <config.yaml> <directory>\n".utf8))
  exit(2)
}

do {
  let adapted = try adapt(String(contentsOfFile: arguments[1], encoding: .utf8))
  let config = try configuration(String(contentsOfFile: arguments[2], encoding: .utf8), for: adapted)
  try adapted.write(toFile: arguments[3] + "/openapi.yaml", atomically: true, encoding: .utf8)
  try config.write(toFile: arguments[3] + "/config.yaml", atomically: true, encoding: .utf8)
} catch {
  FileHandle.standardError.write(Data("error: \(error)\n".utf8))
  exit(1)
}
