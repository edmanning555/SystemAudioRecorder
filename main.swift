import Foundation

private func isMacOSLaunchFlag(_ arg: String) -> Bool {
    arg.hasPrefix("-psn_") ||
        arg.hasPrefix("-NS") ||
        arg.hasPrefix("-Apple") ||
        arg.hasPrefix("-com.apple.")
}

private func extractEffectiveCLIArgs(from rawArgs: [String]) -> [String]? {
    if let first = rawArgs.first, first == "--cli" {
        return Array(rawArgs.dropFirst())
    }
    var remaining: [String] = []
    var i = 0
    while i < rawArgs.count {
        let arg = rawArgs[i]
        if arg.hasPrefix("-psn_") {
            i += 1
            continue
        }
        if isMacOSLaunchFlag(arg) {
            // Standard NSUserDefaults flags take a paired value argument unless another flag immediately follows
            i += 1
            if i < rawArgs.count, !rawArgs[i].hasPrefix("-") {
                i += 1
            }
            continue
        }
        remaining.append(arg)
        i += 1
    }
    return remaining.isEmpty ? nil : remaining
}

let rawArgs = Array(CommandLine.arguments.dropFirst())
if let cliArgs = extractEffectiveCLIArgs(from: rawArgs) {
    runCLI(args: cliArgs)
} else {
    SystemAudioRecorderGUIApp.main()
}
