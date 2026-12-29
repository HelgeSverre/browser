import Darwin
import Foundation
import Network

@main
enum Server {
    static func main() throws {
        let pages = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "pages")
        let files = try FileManager.default.contentsOfDirectory(
            at: pages,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        )
        let listener = try loopbackListener(on: 8422)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: print("Serving \(pages.path) on http://127.0.0.1:8422/")
            case .failed(let error):
                FileHandle.standardError.write(Data("Cannot serve pages: \(error)\n".utf8))
                exit(1)
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            serve(connection, on: .main, limit: 8192, pause: nil, stalledPath: nil) { line, _, _ in
                let parts = line.split(separator: " ")
                guard parts.count == 3 else { return ("400 Bad Request", nil) }
                guard parts[0] == "GET" || parts[0] == "HEAD" else { return ("501 Not Implemented", nil) }
                let (status, type, body) = response(for: String(parts[1]), files: files)
                print(line.debugDescription, status)
                let headers = "\(status)\r\nContent-Type: \(type)"
                if parts[0] == "HEAD" { return ("\(headers)\r\nContent-Length: \(body.count)", nil) }
                return (headers, body)
            }
        }
        listener.start(queue: .main)
        withExtendedLifetime(listener) { dispatchMain() }
    }

    static func response(for target: String, files: [URL]) -> (String, String, Data) {
        let path = target.prefix { $0 != "?" }
        let name = path == "/" ? "/index.html" : path.removingPercentEncoding
        // Match only regular files in pages. Never turn a request into a filesystem path.
        if let file = files.first(where: { "/" + $0.lastPathComponent == name }),
            let type = contentTypes[file.pathExtension],
            let data = try? readFixture(file)
        {
            return ("200 OK", type, data)
        }
        if path.hasSuffix(".json"),
            let json = try? JSONSerialization.data(
                withJSONObject: [
                    "error": "not found", "path": target, "hints": ["check the name", 1, true],
                ],
                options: .withoutEscapingSlashes
            )
        {
            return ("404 Not Found", "application/json", json)
        }
        return ("404 Not Found", "text/html", Data("<h1>Not Found</h1>".utf8))
    }

    static func readFixture(_ file: URL) throws -> Data? {
        let fd = open(file.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return try handle.readToEnd() ?? Data()
    }

    static let contentTypes = [
        "html": "text/html", "css": "text/css", "js": "text/javascript", "json": "application/json",
        "png": "image/png",
    ]
}
