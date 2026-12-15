import Foundation
import ImageIO
import PixelTest
import Rendering
import Web

@main
enum Snapshot {
    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count >= 5, let width = Int(arguments[3]), let height = Int(arguments[4]),
              (1...8192).contains(width),(1...8192).contains(height),width * height <= 16_777_216 else {
            print("Snapshot <file-or-url> <output.png> <width> <height> [--metal] [--scripts] [--trace] [--compare reference.png diff.png]")
            exit(2)
        }
        let url = URL(string:arguments[1]).flatMap { $0.scheme == nil ? nil : $0 } ?? URL(fileURLWithPath:arguments[1])
        let page = try await Page.load(url,scripting:arguments.contains("--scripts"))
        for message in page.diagnostics { print(message.prefix(250)) }
        let result = page.layout(viewport:CGSize(width:width,height:height))
        print("\(page.title) · \(result.frames.count) boxes · \(result.displayList.commands.count) commands · \(page.images.count) images · \(page.fonts.keys.sorted()) · height \(result.contentHeight)")
        if arguments.contains("--trace") {
            for node in page.document.descendants where node.tag != "#text" {
                if let frame = result.frames[ObjectIdentifier(node)] {
                    print(node.tag, node["class"] ?? "", frame)
                }
            }
        }
        let image = try arguments.contains("--metal") ? MetalRenderer().render(result.displayList) : SoftwareRenderer.render(result.displayList)
        try write(image,to:arguments[2])
        if let index = arguments.firstIndex(of:"--compare") {
            guard index + 2 < arguments.count,
                  let source = CGImageSourceCreateWithURL(URL(fileURLWithPath:arguments[index+1]) as CFURL,nil),
                  let reference = CGImageSourceCreateImageAtIndex(source,0,nil) else { throw CocoaError(.fileReadCorruptFile) }
            let delta = try PixelDifference(reference,image)
            try write(delta.image,to:arguments[index+2])
            print("\(delta.count) of \(width * height) pixels differ")
            if delta.count > 0 { exit(3) }
        }
    }

    static func write(_ image:CGImage,to path:String) throws {
        guard let target = CGImageDestinationCreateWithURL(URL(fileURLWithPath:path) as CFURL,"public.png" as CFString,1,nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(target,image,nil)
        guard CGImageDestinationFinalize(target) else { throw CocoaError(.fileWriteUnknown) }
    }
}
