import Foundation
import Darwin

// Setuid-помощник: умеет только включать/выключать disablesleep через pmset.

let args = Array(CommandLine.arguments.dropFirst())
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
