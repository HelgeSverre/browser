import CryptoKit
import Foundation
import ImageIO
import Metal

struct Asset: Decodable {
    let path: String
    let sha256: String?
    let fixtureSHA256: String?
}
struct Manifest: Decodable {
    let fixtureDocument, sourceDocument, reference: Asset
    let assets: [Asset]
}

let root = URL(fileURLWithPath:FileManager.default.currentDirectoryPath)
let fixture = root.appending(path:"agent/fixtures/homepage")
let out = root.appending(path:"agent/output/acceptance")
let snapshot = root.appending(path:".build/release/Snapshot")
let hasDevice = MTLCreateSystemDefaultDevice() != nil

func require(_ success: Bool,_ message: String) {
    if !success {
        FileHandle.standardError.write(Data("\(message)\n".utf8))
        exit(1)
    }
}

@discardableResult
func render(_ name: String, input: URL, width: Int, height: Int, flags: [String] = []) throws -> CGImage {
    let url = out.appending(path:name + ".png")
    let process = Process()
    process.executableURL = snapshot
    process.arguments = [input.path,url.path,String(width),String(height)] + flags
    try process.run()
    process.waitUntilExit()
    require(process.terminationStatus == 0,"Snapshot \(name) failed with status \(process.terminationStatus)")
    guard let source = CGImageSourceCreateWithURL(url as CFURL,nil),
          let image = CGImageSourceCreateImageAtIndex(source,0,nil),
          image.width == width, image.height == height else { throw CocoaError(.fileReadCorruptFile) }
    return image
}

try FileManager.default.createDirectory(at:out,withIntermediateDirectories:true)
let manifest = try JSONDecoder().decode(Manifest.self,from:Data(contentsOf:fixture.appending(path:"provenance.json")))
for asset in manifest.assets + [manifest.fixtureDocument,manifest.sourceDocument,manifest.reference] {
    let bytes = try Data(contentsOf:fixture.appending(path:asset.path))
    let checksum = SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined()
    require(checksum == (asset.fixtureSHA256 ?? asset.sha256),"Unexpected fixture drift in \(asset.path)")
}

let document = out.appending(path:"script.html")
try """
<!doctype html><style>body {margin:0} .done {width:100%;height:64px;background:#137348}</style>
<div id="result"></div><script>
let el = document.getElementById("result");
el.className = "done";
</script>
""".write(to:document,atomically:true,encoding:.utf8)
let output = try render("script",input:document,width:64,height:64,flags:["--scripts"])
let space = CGColorSpace(name:CGColorSpace.sRGB)!
let context = CGContext(data:nil,width:64,height:64,bitsPerComponent:8,bytesPerRow:256,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
context.draw(output,in:CGRect(x:0,y:0,width:64,height:64))
let bytes = context.data!.assumingMemoryBound(to:UInt8.self)
for index in stride(from:0,to:64*64*4,by:4) {
    require(bytes[index] == 19 && bytes[index+1] == 115 && bytes[index+2] == 72 && bytes[index+3] == 255,"Script-driven CSS paint failed")
}
let input = fixture.appending(path:manifest.fixtureDocument.path)
try render("mobile",input:input,width:390,height:844)
try render("tablet",input:input,width:1024,height:768)
if hasDevice { try render("metal",input:input,width:1280,height:900,flags:["--metal"]) }
try render("desktop",input:input,width:1280,height:900,
           flags:["--compare",fixture.appending(path:manifest.reference.path).path,out.appending(path:"diff.png").path])
