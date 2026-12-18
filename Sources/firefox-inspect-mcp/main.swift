import Dispatch
import FirefoxInspectCore
import Foundation

let configuration = Configuration.parse(Array(CommandLine.arguments.dropFirst()))
let inspector = FirefoxInspector(executable: configuration.firefoxPath)

var signalSources: [DispatchSourceSignal] = []
for signalNumber in [SIGTERM, SIGINT] {
    signal(signalNumber, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .global())
    source.setEventHandler {
        Task {
            await inspector.shutdown()
            exit(0)
        }
    }
    source.resume()
    signalSources.append(source)
}

await InspectMCPServer.run(inspector: inspector)
await inspector.shutdown()
