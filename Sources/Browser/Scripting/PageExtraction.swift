import AppKit
import Automation

/// What `extract` reads from a page, and how the script that asked receives it.
struct PageExtraction {
    /// The enumerators of the dictionary, by their codes.
    enum Content: FourCharCode, CaseIterable {
        case links = 0x4278_4C6B  // BxLk
        case webLinks = 0x4278_5762  // BxWb
        case emailLinks = 0x4278_456D  // BxEm
        case phoneLinks = 0x4278_546C  // BxTl
        case emailAddresses = 0x4278_4561  // BxEa
        case phoneNumbers = 0x4278_506E  // BxPn
        case images = 0x4278_496D  // BxIm
        case media = 0x4278_4D64  // BxMd
        case text = 0x4278_5478  // BxTx
        case source = 0x4278_5372  // BxSr
    }

    var content: Content
    /// Limits the page to what is inside the elements this matches.
    var selector: String?
    var hasDetails = false

    /// A script whose value is text, or a list of `[address, title]` pairs.
    var source: String {
        let scope = selector.flatMap { try? JSONEncoder().encode($0) }.map {
            String(decoding: $0, as: UTF8.self)
        }
        return "(\(Self.collect))(\"\(content)\", \(scope ?? "null"))"
    }

    func descriptor(for value: JSONValue) -> NSAppleEventDescriptor {
        guard let items = value.arrayValue else { return .script(value) }
        var found: [NSAppleEventDescriptor] = []
        var seen = Set<[String]>()
        for item in items {
            let pair = (item.arrayValue ?? []).compactMap(\.stringValue)
            guard pair.count == 2, seen.insert(hasDetails ? pair : [pair[0]]).inserted else { continue }
            let address = NSAppleEventDescriptor(string: pair[0])
            guard hasDetails else {
                found.append(address)
                continue
            }
            let record = NSAppleEventDescriptor.record()
            record.setDescriptor(address, forKeyword: 0x5552_4C20)  // 'URL '
            record.setDescriptor(NSAppleEventDescriptor(string: pair[1]), forKeyword: 0x706E_616D)  // 'pnam'
            found.append(record)
        }
        return .list(of: found)
    }

    private static let collect = #"""
        (content, selector) => {
          const scopes = selector === null
            ? [document.documentElement].filter(Boolean) : [...document.querySelectorAll(selector)];
          const find = css => {
            const found = new Set();
            for (const scope of scopes) {
              if (scope.matches(css)) found.add(scope);
              for (const element of scope.querySelectorAll(css)) found.add(element);
            }
            return [...found];
          };
          const absolute = address => {
            try { return new URL(address, document.baseURI).href; } catch { return ""; }
          };
          const clean = text => (text ?? "").replace(/\s+/g, " ").trim();
          const decode = text => { try { return decodeURIComponent(text); } catch { return text; } };

          if (content === "text") {
            const roots = selector === null ? [document.body].filter(Boolean) : scopes;
            return roots.map(root => root.innerText ?? root.textContent).join("\n");
          }
          if (content === "source") {
            const type = selector === null && document.doctype ? `<!DOCTYPE ${document.doctype.name}>\n` : "";
            return type + scopes.map(scope => scope.outerHTML).join("\n");
          }
          if (content === "images") {
            const images = [];
            for (const element of find("*")) {
              const name = element.localName;
              const title = clean(element.getAttribute("alt") ?? element.getAttribute("aria-label")
                ?? element.getAttribute("title"));
              const add = address => { if (address) images.push([absolute(address), title]); };
              if (name === "img") add(element.currentSrc || element.getAttribute("src"));
              if (name === "image") add(element.getAttribute("href") ?? element.getAttribute("xlink:href"));
              if (name === "input" && element.type === "image") add(element.getAttribute("src"));
              if (name === "video") add(element.getAttribute("poster"));
              const background = getComputedStyle(element).backgroundImage ?? "";
              for (const match of background.matchAll(/url\((?:"((?:[^"\\]|\\.)*)"|'((?:[^'\\]|\\.)*)'|([^)]*))\)/g)) {
                add(match[1] ?? match[2] ?? match[3]);
              }
            }
            return images.filter(image => image[0]);
          }
          if (content === "media") {
            return find("video, audio, video source, audio source")
              .map(element => [element.currentSrc || element.getAttribute("src"),
                clean(element.getAttribute("title") ?? element.getAttribute("aria-label"))])
              .filter(media => media[0])
              .map(([address, title]) => [absolute(address), title]);
          }

          const schemes = {
            webLinks: /^https?:/i, emailLinks: /^mailto:/i, emailAddresses: /^mailto:/i,
            phoneLinks: /^tel:/i, phoneNumbers: /^tel:/i,
          };
          const links = find("a, area").flatMap(element => {
            const address = element.getAttribute("href") ?? element.getAttribute("xlink:href");
            if (address === null) return [];
            const title = clean(element.innerText ?? element.textContent)
              || clean(element.getAttribute("aria-label") ?? element.getAttribute("title")
                ?? element.getAttribute("alt") ?? element.querySelector("img[alt]")?.getAttribute("alt"));
            return [[absolute(address), title]];
          }).filter(([address]) => address && !/^javascript:/i.test(address)
            && (schemes[content] ?? /^/).test(address));
          if (content === "phoneNumbers") {
            return links.map(([address, title]) => [decode(address.slice(4).split(/[;?]/)[0]).trim(), title])
              .filter(([number]) => number);
          }
          if (content === "emailAddresses") {
            return links.flatMap(([address, title]) => address.slice(7).split("?")[0].split(",")
              .map(part => [decode(part).trim(), title])).filter(([email]) => email);
          }
          return links;
        }
        """#
}

extension NSAppleEventDescriptor {
    /// A value of a page as AppleScript has it: objects become records and null `missing value`.
    static func script(_ value: JSONValue) -> NSAppleEventDescriptor {
        switch value {
        case .null: return NSAppleEventDescriptor(typeCode: 0x6D73_6E67)  // 'msng'
        case .bool(let value): return NSAppleEventDescriptor(boolean: value)
        case .int(let value):
            return Int32(exactly: value).map { NSAppleEventDescriptor(int32: $0) }
                ?? NSAppleEventDescriptor(double: Double(value))
        case .double(let value): return NSAppleEventDescriptor(double: value)
        case .string(let value): return NSAppleEventDescriptor(string: value)
        case .array(let values): return list(of: values.map(script))
        case .object(let fields):
            let record = NSAppleEventDescriptor.record()
            let pairs = fields.sorted { $0.key < $1.key }
                .flatMap { [NSAppleEventDescriptor(string: $0.key), script($0.value)] }
            if !pairs.isEmpty { record.setDescriptor(list(of: pairs), forKeyword: 0x7573_7266) }  // 'usrf'
            return record
        }
    }

    static func list(of values: [NSAppleEventDescriptor]) -> NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor.list()
        // Index 0 adds at the end.
        for value in values { list.insert(value, at: 0) }
        return list
    }
}
