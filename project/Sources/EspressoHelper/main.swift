import Foundation
import Darwin

// Setuid-помощник: умеет только включать/выключать disablesleep через pmset.

/// Версия протокола помощника. Приложение узнаёт её запуском с --protocol и
/// переустанавливает помощника, только если тот старее нужного. Поднимать вместе
/// с requiredHelperProtocol в Sources/Espresso/main.swift — и только когда меняется
/// сам протокол. 1 — исходный: `--disablesleep 0|1`.
let helperProtocolVersion = 1

let args = Array(CommandLine.arguments.dropFirst())
if args == ["--protocol"] {
    print(helperProtocolVersion)
    exit(0)
}
guard args.count == 2, args[0] == "--disablesleep", args[1] == "0" || args[1] == "1" else {
    FileHandle.standardError.write(Data("usage: EspressoHelper --disablesleep 0|1\n".utf8))
    exit(64)
}

var argv: [UnsafeMutablePointer<CChar>?] = [
    strdup("/usr/bin/pmset"),
    strdup("-a"),
    strdup("disablesleep"),
    strdup(args[1]),
    nil
]
defer { argv.forEach { free($0) } }

execv("/usr/bin/pmset", &argv)
perror("execv")
exit(127)
