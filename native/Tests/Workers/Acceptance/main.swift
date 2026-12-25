import Foundation
import Kernel
import Workers

private struct Measurement: Encodable {
    var transcript: Transcript
    var text: String
    var workerPeakRSSBytes: Int
    var ticksPerSecond: Ticks
}

@main struct Acceptance {
    static func main() async throws {
        let paths = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
        guard paths.count == 6 else { fatalError("expected python models worker-directory ffmpeg media work") }
        let config = Transcriber.Configuration(python: paths[0], models: paths[1], workerDirectory: paths[2], ffmpeg: paths[3])
        let result = try await Transcriber(configuration: config).transcribe(paths[4], in: paths[5]) { completed in
            FileHandle.standardError.write(Data("已完成 \(completed / TimeBase.perSecond) 秒素材\n".utf8))
        }
        guard let rss = result.workerPeakRSSBytes else { fatalError("acceptance must start a real worker") }
        let measurement = Measurement(transcript: result.transcript, text: result.transcript.text,
                                      workerPeakRSSBytes: rss, ticksPerSecond: TimeBase.perSecond)
        FileHandle.standardOutput.write(try JSONEncoder().encode(measurement))
    }
}
