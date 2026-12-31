import Foundation
import Reference

/// WriteReference <openapi.yaml> <REFERENCE.md>
let arguments = CommandLine.arguments
guard arguments.count == 3 else {
  FileHandle.standardError.write(Data("usage: WriteReference <openapi.yaml> <REFERENCE.md>\n".utf8))
  exit(2)
}

let contract = try String(contentsOfFile: arguments[1], encoding: .utf8)
try reference(contract).write(toFile: arguments[2], atomically: true, encoding: .utf8)
