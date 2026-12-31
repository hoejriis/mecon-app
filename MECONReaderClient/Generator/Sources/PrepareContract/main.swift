import Adaptation
import Foundation

/// PrepareContract <openapi.yaml> <adapted.yaml>
let arguments = CommandLine.arguments
guard arguments.count == 3 else {
  FileHandle.standardError.write(Data("usage: PrepareContract <openapi.yaml> <adapted.yaml>\n".utf8))
  exit(2)
}

do {
  let contract = try String(contentsOfFile: arguments[1], encoding: .utf8)
  try adapt(contract).write(toFile: arguments[2], atomically: true, encoding: .utf8)
} catch {
  FileHandle.standardError.write(Data("error: \(error)\n".utf8))
  exit(1)
}
